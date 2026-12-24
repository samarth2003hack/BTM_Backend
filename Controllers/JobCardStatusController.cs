using EMSAPI.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using System.Data;
using System.Globalization;
using System.Text.Json;

namespace EMSAPI.Controllers
{
    /// <summary>
    /// Job Card Status — EMSSoft/Modules/Production/JobCardStatus.html.
    /// The production entries of a job card: which route step ran on which
    /// machine (and die), when, and how many pieces came out.
    ///
    ///     GetDetailsList?MTransNo                    the job card's live entries
    ///     SaveDtlData { mTransNo, entries[] }        REPLACES the whole entry set
    ///     RecDelete?MTransNo&amp;UserNo&amp;mReason         clears every entry
    ///
    /// The set is validated as a whole, so step progress and die usage are
    /// recomputed, never added twice:
    ///   - each entry's step belongs to the job card's route and its machine is
    ///     mapped to the step's operation;
    ///   - a die must be of the job card's part and grade (Die Type is a
    ///     description only), is recorded on the forging step alone (SQL 77), and
    ///     its lifetime capacity (opening + every job card's use) is never exceeded;
    ///   - a Completed job card is locked: only an ADMIN or MANAGER may change
    ///     or clear its entries, with a reason that goes to the AuditLog;
    ///   - partial flow: a step's cumulative qty never exceeds the previous step's
    ///     (step 1 is capped by the job card qty);
    ///   - pieces already inspected must stay covered at the inspection step;
    ///   - job cards of the same product may run together, one operation each per
    ///     machine: an operation on a machine stays with the job card that
    ///     started it until that job card processes the operation's full qty.
    ///     At the forging step the die is held instead (on any hammer). Job cards
    ///     with two different dies stay independent. Only an ADMIN or a MANAGER
    ///     may override, with a reason that goes to the AuditLog;
    ///   - an entry's rejected qty is between 0 and its processed qty.
    /// SQL 89 — stage-wise job cards (QCMode 'S', every job card made after SQL 89):
    ///   - after an operation with QA, the next operation can take only what QA
    ///     passed OK there (Job Card Inspection), not what was processed;
    ///   - an operation with QA keeps at least the pieces QA already inspected;
    ///   - the operator no longer enters rejects (QA does), so rejected qty is 0.
    ///   Old job cards (QCMode 'L') keep every rule above unchanged.
    /// Validation and write run in one transaction with the job card row locked.
    /// </summary>
    [Route("api/[controller]")]
    public class JobCardStatusController : JobCardControllerBase
    {
        public JobCardStatusController(EMSContext context) : base(context) { }

        [HttpGet("GetDetailsList")]
        public Task<IActionResult> GetDetailsList([FromQuery] int MTransNo) =>
            RunQuery(@"
                SELECT  e.TransSlNo                         AS transSlNo,
                        e.SlNo                              AS slNo,
                        e.StepSlNo                          AS stepSlNo,
                        e.OperationNo                       AS operationNo,
                        op.MasterName                       AS operationName,
                        e.MachineNo                         AS machineNo,
                        m.MachineCode                       AS machineCode,
                        m.MachineName                       AS machineName,
                        ISNULL(e.DieNo, 0)                  AS dieNo,
                        dp.PartCode                         AS dieCode,
                        dp.PartName                         AS dieName,
                        CONVERT(char(10), e.EntryDate, 23)  AS entryDate,
                        e.StartTime                         AS startTime,
                        e.EndTime                           AS endTime,
                        e.SettingMin                        AS settingMin,
                        e.IdleMin                           AS idleMin,
                        e.Qty                               AS qty,
                        e.Remarks                           AS remarks,
                        ISNULL(e.Operator, '')              AS operator,
                        ISNULL(e.Shift, '')                 AS shift,
                        ISNULL(e.IdleReason, '')            AS idleReason,
                        ISNULL(e.RejectedQty, 0)            AS rejectedQty
                  FROM  dbo.JobCardEntry e
                  LEFT JOIN dbo.OtherMaster op ON op.MTransNo = e.OperationNo
                  LEFT JOIN dbo.MachineMst  m  ON m.MTransNo  = e.MachineNo
                  LEFT JOIN dbo.DieMst      d  ON d.MTransNo  = e.DieNo
                  LEFT JOIN dbo.PartMaster  dp ON dp.MTransNo = d.PartNo
                 WHERE  e.MTransNo = @MTransNo AND e.DeleteStatus = 'N'
                 ORDER  BY e.StepSlNo, e.EntryDate, e.StartTime, e.TransSlNo",
                Int("@MTransNo", MTransNo));

        [HttpPost("SaveDtlData")]
        public async Task<IActionResult> SaveDtlData([FromBody] JobCardEntrySaveRequest r)
        {
            if (r == null || r.MTransNo <= 0) return BadRequestResult("Invalid job card.");
            var entries = r.Entries ?? new List<JobCardEntryInput>();
            var userNo = r.UserNo > 0 ? r.UserNo : entries.Select(e => e.UserNo).FirstOrDefault(u => u > 0);
            if (userNo <= 0) return BadRequestResult("Invalid user.");

            try
            {
                await using var tx = await db.Database.BeginTransactionAsync(IsolationLevel.ReadCommitted);

                // Lock the job card for the whole validate-and-write.
                var jc = await QueryOne(@"
                    SELECT j.MTransNo, j.JobCardNo, j.PartNo, j.GradeNo, j.Grade, j.Qty, j.SubscID,
                           ISNULL(j.DieNo, 0) AS DieNo,
                           CASE WHEN j.QCMode = 'S' THEN 'S' ELSE 'L' END AS QCMode,
                           p.PartCode,
                           (SELECT COUNT(*) FROM dbo.JobCardEntry e
                             WHERE e.MTransNo = j.MTransNo AND e.DeleteStatus = 'N') AS EntryCount
                      FROM dbo.JobCardMst j WITH (UPDLOCK, ROWLOCK)
                      LEFT JOIN dbo.PartMaster p      ON p.MTransNo = j.PartNo
                     WHERE j.MTransNo = @M AND j.DeleteStatus = 'N'",
                    Int("@M", r.MTransNo));
                if (jc == null) return NotFoundResult("Job card not found.");
                if (r.SubscID > 0 && r.SubscID != I(jc, "SubscID")) return NotFoundResult("Job card not found.");

                // ── A Completed job card is locked ────────────────────────
                var lockErr = await CompletedLockError(r.MTransNo, S(jc, "JobCardNo"), userNo, r.EditReason, "Edit entries", I(jc, "SubscID"));
                if (lockErr != null) return ConflictResult(lockErr);

                var subscID = I(jc, "SubscID");
                var jobNo = S(jc, "JobCardNo");
                var jobQty = D(jc, "Qty");
                var stageQC = S(jc, "QCMode") == "S";   // SQL 89

                // ── Reference data ────────────────────────────────────────
                var steps = await Query(@"
                    SELECT v.SlNo, v.OperationNo, v.OperationName, v.IsInspection, v.OKQty, v.InspectedQty
                      FROM dbo.VW_JobCardStep v WHERE v.JobCardTransNo = @M ORDER BY v.SlNo",
                    Int("@M", r.MTransNo));
                var machines = (await Query(@"
                    SELECT MTransNo, MachineCode, ISNULL(Operation, '') AS Operation
                      FROM dbo.MachineMst WHERE SubscID = @S AND DeleteStatus = 'N'",
                    Int("@S", subscID))).ToDictionary(m => I(m, "MTransNo"));
                var dies = (await Query(@"
                    SELECT d.MTransNo, d.PartNo, d.GradeNo,
                           ISNULL(d.MaxQty, 0) AS MaxQty, ISNULL(d.OpeningQty, 0) AS OpeningQty,
                           COALESCE(NULLIF(di.PartCode, ''), NULLIF(d.DieCode, ''), p.PartCode, CONCAT('Die ', d.MTransNo)) AS DieCode,
                           ISNULL((SELECT SUM(e.Qty) FROM dbo.JobCardEntry e
                                    WHERE e.DieNo = d.MTransNo AND e.DeleteStatus = 'N' AND e.MTransNo <> @M
                                      AND e.StepSlNo = dbo.FN_JobCardForgeStep(e.MTransNo)), 0) AS OtherUse,
                           (SELECT TOP (1) g.Grade FROM dbo.MaterialGrade g
                             WHERE g.PartNo = d.PartNo AND g.GradeNo = d.GradeNo AND g.DeleteStatus = 'N') AS Grade
                      FROM dbo.DieMst d
                      LEFT JOIN dbo.PartMaster p ON p.MTransNo = d.PartNo
                      LEFT JOIN dbo.PartMaster di ON di.MTransNo = d.DieItemNo
                     WHERE d.SubscID = @S AND d.DeleteStatus = 'N'",
                    Int("@S", subscID), Int("@M", r.MTransNo))).ToDictionary(d => I(d, "MTransNo"));

                // The step the job card forges on — the only step a die is recorded on.
                var forgeSlNo = I(await QueryOne("SELECT ISNULL(dbo.FN_JobCardForgeStep(@M), 0) AS s", Int("@M", r.MTransNo)), "s");

                // ── Each entry ────────────────────────────────────────────
                var rows = new List<object>();

                // Operation + machine + die already saved on this job card: it
                // holds those already, so carrying on is never refused.
                var held = (await Query(@"
                    SELECT StepSlNo, MachineNo, ISNULL(DieNo, 0) AS DieNo FROM dbo.JobCardEntry
                     WHERE MTransNo = @M AND DeleteStatus = 'N'", Int("@M", r.MTransNo)))
                    .Select(x => (I(x, "StepSlNo"), I(x, "MachineNo"), I(x, "DieNo"))).ToHashSet();
                var busy = new List<string>();

                for (var i = 0; i < entries.Count; i++)
                {
                    var e = entries[i];
                    var label = $"Entry {i + 1}";
                    var st = steps.FirstOrDefault(s => I(s, "SlNo") == e.StepSlNo);
                    if (st == null) return ConflictResult($"{label}: select an operation of this route.");
                    var opNo = I(st, "OperationNo");
                    var opName = S(st, "OperationName");

                    if (!machines.TryGetValue(e.MachineNo, out var mc) ||
                        !S(mc, "Operation").Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                            .Contains(opNo.ToString(CultureInfo.InvariantCulture)))
                        return ConflictResult($"{label}: the machine is not mapped to {opName}.");

                    if (e.DieNo > 0)
                    {
                        if (!dies.TryGetValue(e.DieNo, out var die)) return ConflictResult($"{label}: the die no longer exists.");
                        // A die forges one part: it must be this job card's part (Die Type no longer decides).
                        if (I(die, "PartNo") != I(jc, "PartNo"))
                            return ConflictResult($"{label}: {S(die, "DieCode")} is a die for another part, not {S(jc, "PartCode")}.");
                        if (I(jc, "GradeNo") != 0 && I(die, "GradeNo") != 0 && I(die, "GradeNo") != I(jc, "GradeNo"))
                            return ConflictResult(
                                $"{label}: {S(die, "DieCode")} is for grade {S(die, "Grade")}, the job card is grade {S(jc, "Grade")}.");
                        // Die Type is a description only (SQL 77): a die of another type label is allowed.
                        // A die is worn only by forging, so it is recorded on the forging step alone.
                        if (forgeSlNo > 0 && e.StepSlNo != forgeSlNo)
                            return ConflictResult($"{label}: a die can be recorded only on the forging step (step {forgeSlNo}).");
                    }

                    if (e.EntryDate == null) return ConflictResult($"{label}: Operation Date is required.");
                    if (e.EntryDate.Value.Date > DateTime.Today) return ConflictResult($"{label}: Operation Date cannot be in the future.");
                    var a = MinutesOf(e.StartTime);
                    var b = MinutesOf(e.EndTime);
                    if (a < 0 || b < 0) return ConflictResult($"{label}: enter valid start and end times.");
                    // End earlier than Start = the run crossed midnight (night shift); only equal times are invalid.
                    if (b == a) return ConflictResult($"{label}: End Time cannot be the same as Start Time.");
                    if (e.SettingMin < 0 || e.IdleMin < 0) return ConflictResult($"{label}: setting and idle time cannot be negative.");
                    if (e.Qty <= 0) return ConflictResult($"{label}: Process Quantity must be greater than zero.");
                    if (stageQC) e.RejectedQty = 0;   // SQL 89: QA records rejects, not the operator
                    if (e.RejectedQty < 0 || e.RejectedQty > e.Qty)
                        return ConflictResult($"{label}: Rejected Qty must be between 0 and the Process Quantity ({Q(e.Qty)}).");

                    if (!held.Contains((e.StepSlNo, e.MachineNo, e.DieNo)))
                    {
                        var holder = await HolderOf(jc, opNo, e.MachineNo, e.DieNo, e.StepSlNo == forgeSlNo);
                        if (holder != null)
                        {
                            var line = e.StepSlNo == forgeSlNo
                                ? $"{opName}: the die is still with {S(holder, "JobCardNo")}"
                                : $"{opName} on {S(mc, "MachineCode")} is still running for {S(holder, "JobCardNo")}";
                            line += $" ({Q(D(holder, "ProcessedQty"))} of {Q(D(holder, "TargetQty"))} done).";
                            if (!busy.Contains(line)) busy.Add(line);
                        }
                    }

                    rows.Add(new
                    {
                        stepSlNo = e.StepSlNo,
                        operationNo = opNo,
                        machineNo = e.MachineNo,
                        dieNo = e.DieNo,
                        entryDate = e.EntryDate.Value.ToString("yyyy-MM-dd"),
                        startTime = e.StartTime!.Trim().PadLeft(5, '0'),
                        endTime = e.EndTime!.Trim().PadLeft(5, '0'),
                        settingMin = e.SettingMin,
                        idleMin = e.IdleMin,
                        qty = e.Qty,
                        remarks = string.IsNullOrWhiteSpace(e.Remarks) ? null : Trunc(e.Remarks, 250),
                        // SQL 58 — written by SP_JobCardEntryPlanFields from this same JSON.
                        @operator = Trunc(e.Operator, 50),
                        shift = Trunc(e.Shift, 50),
                        idleReason = Trunc(e.IdleReason, 100),
                        rejectedQty = e.RejectedQty,
                    });
                }

                // ── Partial flow: each step capped by the one before ──────
                // Stage-wise (SQL 89): after an operation with QA, only what QA
                // passed OK there moves on.
                var cum = entries.GroupBy(e => e.StepSlNo).ToDictionary(g => g.Key, g => g.Sum(e => e.Qty));
                var prev = jobQty;
                for (var k = 0; k < steps.Count; k++)
                {
                    var slNo = I(steps[k], "SlNo");
                    var done = cum.TryGetValue(slNo, out var q) ? q : 0m;
                    var prevIsQC = stageQC && k > 0 && I(steps[k - 1], "IsInspection") == 1;
                    if (done > prev)
                        return ConflictResult(
                            $"Step {slNo} – {S(steps[k], "OperationName")}: {Q(done)} processed, but only {Q(prev)} " +
                            (k == 0 ? "on the job card." :
                             prevIsQC ? $"passed QA at step {I(steps[k - 1], "SlNo")}. Get the rest inspected first." :
                             $"came out of step {I(steps[k - 1], "SlNo")}."));
                    var isQC = stageQC && I(steps[k], "IsInspection") == 1;
                    if (isQC && done < D(steps[k], "InspectedQty"))
                        return ConflictResult(
                            $"Step {slNo} – {S(steps[k], "OperationName")}: QA has already inspected {Q(D(steps[k], "InspectedQty"))} pieces, " +
                            $"so it cannot go below that. Correct the inspection first.");
                    prev = isQC ? D(steps[k], "OKQty") : done;
                }

                // ── Die capacity (lifetime, in pieces) ────────────────────
                foreach (var g in entries.Where(e => e.DieNo > 0).GroupBy(e => e.DieNo))
                {
                    var die = dies[g.Key];
                    var total = D(die, "OpeningQty") + D(die, "OtherUse") + g.Sum(e => e.Qty);
                    if (total > D(die, "MaxQty"))
                        return ConflictResult(
                            $"{S(die, "DieCode")} would reach {Q(total)} pieces, above its capacity of {Q(D(die, "MaxQty"))}.");
                }

                // ── Inspection already recorded stays covered (old job cards) ──
                var insp = stageQC ? null : steps.FirstOrDefault(s => I(s, "IsInspection") == 1);
                var eligible = insp != null && cum.TryGetValue(I(insp, "SlNo"), out var iq) ? iq : 0m;
                var inspected = stageQC ? 0m : D(await QueryOne(@"
                    SELECT ISNULL(SUM(InspectedQty), 0) AS Q FROM dbo.JobCardInspection
                     WHERE JobCardTransNo = @M AND DeleteStatus = 'N'", Int("@M", r.MTransNo)), "Q");
                if (inspected > eligible)
                    return ConflictResult(
                        $"{Q(inspected)} pieces are already inspected, but only {Q(eligible)} would have reached step " +
                        $"{(insp == null ? "" : I(insp, "SlNo").ToString())}. Correct the inspection first.");

                // ── Machine / die held by another job card ────────────────
                // Checked last, so an override is asked only for an otherwise valid save.
                if (busy.Count > 0)
                {
                    var message = string.Join(" ", busy);
                    var reason = (r.OverrideReason ?? "").Trim();
                    if (reason.Length < 5 || !await IsAdminOrManager(userNo))
                        // data = "BUSY" lets the page offer an Admin / Manager the override.
                        return Conflict(new
                        {
                            success = false,
                            message = message + " Finish it first, or use a free machine (at forging, a free die).",
                            data = "BUSY",
                            statusCode = 409,
                        });
                    await Audit(r.MTransNo, $"Override on {jobNo}: {reason} [{message}]", userNo, subscID);
                }

                var json = JsonSerializer.Serialize(rows);
                var result = await db.CallJobCardEntrySaveSP(r.MTransNo, false, json, null, userNo, subscID);
                if (result.ID == 0) return ConflictResult(result.Message);

                // Operator / shift / idle reason / rejected qty per entry (SQL 58).
                var plan = await db.CallJobCardEntryPlanFieldsSP(r.MTransNo, json, userNo, subscID);
                if (plan.ID == 0) return ConflictResult(plan.Message);

                await tx.CommitAsync();
                return OkResult($"OK^{r.MTransNo}", "Record Saved Successfully");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("RecDelete")]
        public async Task<IActionResult> RecDelete([FromQuery] int MTransNo, [FromQuery] int UserNo, [FromQuery] string? mReason)
        {
            if (MTransNo <= 0) return BadRequestResult("Invalid job card.");
            if (UserNo <= 0) return BadRequestResult("Invalid user.");
            if (string.IsNullOrWhiteSpace(mReason)) return BadRequestResult("Enter the reason for clearing the entries.");
            try
            {
                var jc = await QueryOne("SELECT SubscID, JobCardNo FROM dbo.JobCardMst WHERE MTransNo = @M AND DeleteStatus = 'N'",
                    Int("@M", MTransNo));
                if (jc == null) return NotFoundResult("Job card not found.");
                var lockErr = await CompletedLockError(MTransNo, S(jc, "JobCardNo"), UserNo, mReason, "Clear entries", I(jc, "SubscID"));
                if (lockErr != null) return ConflictResult(lockErr);

                var result = await db.CallJobCardEntrySaveSP(
                    MTransNo, true, "[]", Trunc(mReason, 250), UserNo, I(jc, "SubscID"));
                if (result.ID == 0) return ConflictResult(result.Message);
                return OkResult("OK", "Production entries cleared");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>
        /// The other job card of this product that started the operation on this
        /// machine (at the forging step: with this die, on any machine) and has
        /// not yet processed its full quantity; null when it is free.
        /// </summary>
        private Task<Dictionary<string, object?>?> HolderOf(
            Dictionary<string, object?> jc, int opNo, int machineNo, int entryDie, bool forging)
        {
            var cardDie = I(jc, "DieNo");
            // Forging holds the die; any other operation holds the machine, and
            // two job cards with different dies do not hold each other up.
            var sameResource = forging
                ? "AND (@D = 0 OR COALESCE(NULLIF(e.DieNo, 0), j.DieNo, 0) IN (0, @D))"
                : "AND e.MachineNo = @Mc AND (@D = 0 OR ISNULL(j.DieNo, 0) IN (0, @D))";
            return QueryOne($@"
                SELECT TOP (1) j.JobCardNo, v.ProcessedQty, v.TargetQty
                  FROM dbo.JobCardMst j
                  JOIN dbo.VW_JobCardStep v ON v.JobCardTransNo = j.MTransNo AND v.OperationNo = @Op
                   AND v.ProcessedQty > 0 AND v.ProcessedQty < v.TargetQty
                  JOIN dbo.JobCardEntry e ON e.MTransNo = j.MTransNo AND e.StepSlNo = v.SlNo AND e.DeleteStatus = 'N'
                 WHERE j.SubscID = @S AND j.PartNo = @P AND j.MTransNo <> @M AND j.DeleteStatus = 'N'
                   {sameResource}
                 ORDER BY j.MTransNo",
                Int("@S", I(jc, "SubscID")), Int("@P", I(jc, "PartNo")), Int("@M", I(jc, "MTransNo")),
                Int("@Op", opNo), Int("@Mc", machineNo),
                Int("@D", forging && entryDie > 0 ? entryDie : cardDie));
        }

        private async Task<bool> IsAdminOrManager(int userNo)
        {
            var type = ((await db.UserMaster.AsNoTracking().Where(u => u.MTransNo == userNo)
                .Select(u => u.UserType).FirstOrDefaultAsync()) ?? "").Trim().ToUpperInvariant();
            return type == "ADMIN" || type == "MANAGER";
        }

        private Task<int> Audit(int jobCard, string reason, int userNo, int subscID) =>
            db.Database.ExecuteSqlRawAsync(@"
                INSERT INTO dbo.AuditLog (TableName, ModuleName, RecordID, ActionType, ChangeCount, Reason, ChangedBy, ChangedOn, SubscID)
                VALUES ('JobCardEntry', 'Job Card Status', {0}, 'Update', 0, {1}, {2}, SYSDATETIME(), {3})",
                jobCard.ToString(CultureInfo.InvariantCulture), Trunc(reason, 250), userNo, subscID);

        /// <summary>
        /// A Completed job card (every piece through its last step — the
        /// VW_JobCardSummary rule) is locked: its output history feeds
        /// inspection, FG stock, die life and the plan. Only an ADMIN or a
        /// MANAGER may change it, and only with a reason, which is written to
        /// the AuditLog. Returns the refusal message, or null when allowed.
        /// </summary>
        private async Task<string?> CompletedLockError(int jobCard, string jobNo, int userNo, string? reason, string action, int subscID)
        {
            var st = await QueryOne("SELECT JobStatus FROM dbo.VW_JobCardSummary WHERE JobCardTransNo = @M", Int("@M", jobCard));
            if (st == null || S(st, "JobStatus") != "Completed") return null;
            if (!await IsAdminOrManager(userNo))
                return $"{jobNo} is Completed, so its production entries are locked. Only an Admin or a Manager can change them.";
            reason = (reason ?? "").Trim();
            if (reason.Length < 5)
                return $"{jobNo} is Completed. Give a reason (at least 5 letters) for changing its production entries.";
            await Audit(jobCard, $"Reopen - {action} on Completed {jobNo}: {reason}", userNo, subscID);
            return null;
        }

        /// <summary>"HH:MM" → minutes since midnight, or -1.</summary>
        private static int MinutesOf(string? hhmm)
        {
            var parts = (hhmm ?? "").Trim().Split(':');
            if (parts.Length != 2 || parts[1].Length != 2 ||
                !int.TryParse(parts[0], out var h) || !int.TryParse(parts[1], out var m) ||
                h < 0 || h > 23 || m < 0 || m > 59)
                return -1;
            return h * 60 + m;
        }

        private static string Trunc(string? s, int max)
        {
            s = (s ?? "").Trim();
            return s.Length > max ? s[..max] : s;
        }
    }
}
