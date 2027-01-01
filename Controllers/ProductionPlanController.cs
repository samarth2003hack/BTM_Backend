using EMSAPI.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using System.Globalization;
using System.Text.Json;
using static EMSAPI.Models.PlanScheduleEngine;

namespace EMSAPI.Controllers
{
    /// <summary>
    /// Production/ProductionPlan.html — the monthly production plan (SQL 59).
    ///
    ///   GET  GetList/{subscID}                          plan headers with hammer loads, weeks, job cards
    ///   GET  GetMasterData?MTransNo=&subscID=           one header (one-row list)
    ///   GET  GetDetailsList?MTransNo=&subscID=          one row per plan line, its job repeated
    ///   GET  GetMaxNo?PlanDate=&subscID=                next PP/yy-yy/nnnn (preview)
    ///   POST SaveMasterData                             header → "OK^id" | "duplicate fields"
    ///   POST SaveDtlData                                jobs + lines (Draft) → days worked out here
    ///   POST RecDelete?MTransNo=&UserNo=&subscID=&mReason=
    ///   POST Approve?MTransNo=&UserNo=&subscID=
    ///   POST FirmWeek?MTransNo=&WeekNo=&UserNo=&subscID=
    ///   POST ReleaseWeek?MTransNo=&WeekNo=&UserNo=&subscID=   makes the week's job cards
    ///   POST Reschedule                                 { mTransNo, jobSeq, fixedStart, daysRequired, reason, userNo }
    ///   POST AddOrders                                  new jobs on an approved / released plan (preview or save, SQL 97)
    ///   GET  GetPendingLines?PlanMonth=&ExcludePlan=&subscID=
    ///   GET  GetPlanningParts/{subscID}
    ///   GET  GetPlanningRoutes/{subscID}
    ///   GET  GetPlanPeriods/{subscID}
    /// The day split is always worked out on the server (PlanScheduleEngine, the
    /// same rules as the page) and stored in ProductionPlanDay.
    /// </summary>
    [Route("api/[controller]")]
    public class ProductionPlanController : PlanningControllerBase
    {
        public ProductionPlanController(EMSContext context) : base(context) { }

        // ============================================================
        // READ
        // ============================================================

        [HttpGet("GetList/{subscID}")]
        public async Task<IActionResult> GetList(int subscID)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var data = await LoadPlanningData(subscID);
                var plans = await LoadPlans(subscID);
                var rows = new List<object>();
                foreach (var p in plans) rows.Add(await Header(p, data));
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No records found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpGet("GetMasterData")]
        public async Task<IActionResult> GetMasterData([FromQuery] int MTransNo, [FromQuery] int subscID)
        {
            if (MTransNo <= 0) return BadRequestResult("Invalid plan.");
            try
            {
                subscID = subscID > 0 ? subscID : await PlanSubscID(MTransNo);
                var plan = (await LoadPlans(subscID, MTransNo)).FirstOrDefault();
                if (plan == null) return NotFoundResult("Production plan not found.");
                var data = await LoadPlanningData(subscID);
                return OkResult(new List<object> { await Header(plan, data) });
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpGet("GetDetailsList")]
        public async Task<IActionResult> GetDetailsList([FromQuery] int MTransNo, [FromQuery] int subscID)
        {
            if (MTransNo <= 0) return BadRequestResult("Invalid plan.");
            try
            {
                subscID = subscID > 0 ? subscID : await PlanSubscID(MTransNo);
                var plan = (await LoadPlans(subscID, MTransNo)).FirstOrDefault();
                if (plan == null) return OkResult(new List<object>(), "No records found.");
                var data = await LoadPlanningData(subscID);
                var rows = new List<object>();
                foreach (var j in plan.Jobs)
                    foreach (var l in j.Lines)
                    {
                        var o = l.Source == "OA" ? data.OALine(l.OAYear, l.OANo, l.OAID) : null;
                        var jc = data.JobCardOf(plan.MTransNo, j.Seq, l.SlNo);
                        rows.Add(new
                        {
                            jobSeq = j.Seq, planType = j.PlanType, partNo = j.PartNo, dieNo = j.DieNo, machineNo = j.MachineNo,
                            daysRequired = j.DaysRequired, fixedStart = j.FixedStart, jobRemarks = j.Remarks, lineSlNo = l.SlNo,
                            source = l.Source, oaYear = l.OAYear, oaNo = l.OANo, oaId = l.OAID, grade = l.Grade,
                            planQty = l.PlanQty, rate = o?.Rate ?? l.Rate, reason = l.Reason, routeNo = l.RouteNo,
                            jobCardNo = jc?.No ?? "", forgedQty = jc?.Forged ?? 0,
                            // SQL 97: rows come in running order; an added job says so.
                            runSeq = plan.Jobs.IndexOf(j) + 1, addPosition = j.AddPosition, addReason = j.AddReason,
                            addedOn = j.AddedOn, addedBy = j.AddedBy,
                        });
                    }
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No records found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>Preview only — the save allocates the number under a lock.</summary>
        [HttpGet("GetMaxNo")]
        public async Task<IActionResult> GetMaxNo([FromQuery] DateTime? PlanDate, [FromQuery] int subscID)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var row = await QueryOne(@"
                    DECLARE @Year INT = dbo.FN_FYCode(@Date);
                    SELECT CONCAT('PP/', LEFT(CAST(@Year AS VARCHAR(4)), 2), '-', RIGHT(CAST(@Year AS VARCHAR(4)), 2), '/',
                                  RIGHT('0000' + CAST(ISNULL(MAX(DocNo), 0) + 1 AS VARCHAR(10)), 4)) AS No
                      FROM dbo.ProductionPlanMst WHERE SubscID = @SubscID AND DocYear = @Year",
                    new Microsoft.Data.SqlClient.SqlParameter("@Date", System.Data.SqlDbType.Date) { Value = (PlanDate ?? DateTime.Today).Date },
                    Int("@SubscID", subscID));
                return OkResult(S(row, "No"));
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        // ============================================================
        // SAVE
        // ============================================================

        [HttpPost("SaveMasterData")]
        public async Task<IActionResult> SaveMasterData([FromBody] ProductionPlanSaveRequest dto)
        {
            if (dto == null) return BadRequestResult("Invalid request.");
            if (dto.SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            var userNo = dto.CreatedBy > 0 ? dto.CreatedBy : dto.ModifiedBy > 0 ? dto.ModifiedBy : dto.UserNo;
            if (userNo <= 0) return BadRequestResult("Invalid User.");
            var isUpdate = string.Equals(dto.Status, "Update", StringComparison.OrdinalIgnoreCase);
            if (isUpdate && dto.MTransNo <= 0) return BadRequestResult("Invalid MTransNo.");
            if (!DateTime.TryParse(dto.PlanDate, CultureInfo.InvariantCulture, DateTimeStyles.None, out var planDate))
                return BadRequestResult("Enter the plan date.");
            try
            {
                var result = await db.CallProductionPlanMstSP(isUpdate ? dto.MTransNo : 0, planDate.Date, (dto.PlanMonth ?? "").Trim(),
                    dto.RevNo, dto.PlanStatus, dto.Remarks, userNo, ClientIp, null, dto.SubscID, isUpdate ? "Update" : "Insert");
                if (result.ID == 0 && result.Message == "duplicate fields") return OkResult("duplicate fields", "This month already has a production plan.");
                if (result.ID == 0) return ConflictResult(result.Message);
                return OkResult($"OK^{result.ID}", result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("SaveDtlData")]
        public async Task<IActionResult> SaveDtlData([FromBody] ProductionPlanDtlSaveRequest req)
        {
            if (req == null || req.MTransNo <= 0) return BadRequestResult("Invalid plan.");
            if (req.UserNo <= 0) return BadRequestResult("Invalid User.");
            try
            {
                var subscID = req.SubscID > 0 ? req.SubscID : await PlanSubscID(req.MTransNo);
                var jobs = JsonSerializer.Serialize((req.Jobs ?? new()).Select(j => new
                {
                    seq = j.Seq, planType = j.PlanType == "Alternate" ? "Alternate" : "Main", partNo = j.PartNo, dieNo = j.DieNo,
                    machineNo = j.MachineNo, daysRequired = j.DaysRequired, fixedStart = (j.FixedStart ?? "").Split('T')[0],
                    remarks = j.Remarks ?? "",
                    lines = (j.Lines ?? new()).Select(l => new
                    {
                        slNo = l.SlNo, source = l.Source == "STOCK" ? "STOCK" : "OA", oaYear = l.OAYear, oaNo = l.OANo, oaId = l.OAId,
                        grade = (l.Grade ?? "").Trim(), planQty = l.PlanQty, rate = l.Rate, routeNo = l.RouteNo, reason = l.Reason ?? "",
                    }),
                }));

                await using var tx = await db.Database.BeginTransactionAsync();
                var result = await db.CallProductionPlanDtlSP(req.MTransNo, jobs, req.UserNo, subscID);
                if (result.ID == 0) { await tx.RollbackAsync(); return ConflictResult(result.Message); }
                var days = await StoreDays(req.MTransNo, subscID);
                if (days.ID == 0) { await tx.RollbackAsync(); return ConflictResult(days.Message); }
                await tx.CommitAsync();
                return OkResult("OK", result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("RecDelete")]
        [HttpDelete("RecDelete")]
        public async Task<IActionResult> RecDelete([FromQuery] int MTransNo, [FromQuery] int UserNo, [FromQuery] int subscID = 0,
            [FromQuery] string mReason = "")
        {
            if (MTransNo <= 0) return BadRequestResult("Invalid plan.");
            try
            {
                subscID = subscID > 0 ? subscID : await PlanSubscID(MTransNo);
                var reason = string.IsNullOrWhiteSpace(mReason) ? "No reason provided" : mReason.Trim();
                var result = await db.CallProductionPlanMstSP(MTransNo, null, null, 0, null, null, UserNo, ClientIp,
                    reason.Length > 250 ? reason[..250] : reason, subscID, "Delete");
                if (result.ID == 0) return ConflictResult(result.Message);
                return OkResult("OK", result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        // ============================================================
        // WORKFLOW
        // ============================================================

        [HttpPost("Approve")]
        public async Task<IActionResult> Approve([FromQuery] int MTransNo, [FromQuery] int UserNo, [FromQuery] int subscID = 0)
        {
            if (MTransNo <= 0) return BadRequestResult("Invalid plan.");
            try
            {
                subscID = subscID > 0 ? subscID : await PlanSubscID(MTransNo);
                var result = await db.CallProductionPlanActionSP(MTransNo, "Approve", 0, UserNo, subscID);
                if (result.ID == 0) return ConflictResult(result.Message);
                return OkResult($"OK^{result.ID}", result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("FirmWeek")]
        public async Task<IActionResult> FirmWeek([FromQuery] int MTransNo, [FromQuery] int WeekNo, [FromQuery] int UserNo,
            [FromQuery] int subscID = 0)
        {
            if (MTransNo <= 0 || WeekNo <= 0) return BadRequestResult("Invalid plan or week.");
            try
            {
                subscID = subscID > 0 ? subscID : await PlanSubscID(MTransNo);
                var result = await db.CallProductionPlanActionSP(MTransNo, "FirmWeek", WeekNo, UserNo, subscID);
                if (result.ID == 0) return ConflictResult(result.Message);
                return OkResult($"OK^{result.ID}", result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>
        /// Firm → Released. One job card per MAIN line of every job whose first
        /// planned day falls in the week (a line already released is skipped):
        /// route, raw material (ConvBOM: qty × cut weight), die, hammer and the
        /// line's planned days. Operator and shift stay blank until production
        /// starts. A STOCK line's job card carries OA No 0.
        /// </summary>
        [HttpPost("ReleaseWeek")]
        public async Task<IActionResult> ReleaseWeek([FromQuery] int MTransNo, [FromQuery] int WeekNo, [FromQuery] int UserNo,
            [FromQuery] int subscID = 0)
        {
            if (MTransNo <= 0 || WeekNo <= 0) return BadRequestResult("Invalid plan or week.");
            try
            {
                subscID = subscID > 0 ? subscID : await PlanSubscID(MTransNo);
                var plan = (await LoadPlans(subscID, MTransNo)).FirstOrDefault();
                if (plan == null) return NotFoundResult("Production plan not found.");
                var data = await LoadPlanningData(subscID);
                var info = await CalendarOf(plan.PlanMonth, data);
                var week = info?.Weeks.FirstOrDefault(w => w.WeekNo == WeekNo);
                if (week == null) return ConflictResult("Week " + WeekNo + " is not in the plan month's work calendar.");
                var cards = CardsOf(plan, data, await StoredDays(MTransNo), week);
                var result = await db.CallProductionPlanReleaseSP(MTransNo, WeekNo, JsonSerializer.Serialize(cards), UserNo, ClientIp, subscID);
                if (result.ID == 0 && !result.Message.Contains("released")) return ConflictResult(result.Message);
                return OkResult($"OK^{result.ID}", result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>The one change an approved or released plan takes: a job's fixed start and days. Logged; days re-worked.</summary>
        [HttpPost("Reschedule")]
        public async Task<IActionResult> Reschedule([FromBody] ProductionPlanRescheduleRequest req)
        {
            if (req == null || req.MTransNo <= 0 || req.JobSeq <= 0) return BadRequestResult("Invalid request.");
            try
            {
                var subscID = req.SubscID > 0 ? req.SubscID : await PlanSubscID(req.MTransNo);
                var plan = (await LoadPlans(subscID, req.MTransNo)).FirstOrDefault();
                if (plan == null) return NotFoundResult("Production plan not found.");
                var job = plan.Jobs.FirstOrDefault(j => j.Seq == req.JobSeq);
                if (job == null) return NotFoundResult("Job not found.");
                var data = await LoadPlanningData(subscID);
                var info = await CalendarOf(plan.PlanMonth, data);
                var before = BuildPlan(plan, info).Jobs[plan.Jobs.IndexOf(job)];
                var oldStarts = JobSpans(plan, await StoredDays(req.MTransNo));
                var fixedStart = (req.FixedStart ?? "").Split('T')[0];
                DateTime? fixedDate = DateTime.TryParseExact(fixedStart, "yyyy-MM-dd", Inv, DateTimeStyles.None, out var fd) ? fd : null;
                var fromText = (string.IsNullOrEmpty(before.StartDate) ? "—" : before.StartDate) + " · " + job.DaysRequired.ToString("0.##", Inv) + " d";
                var toText = (fixedDate == null ? "in sequence" : fixedStart) + " · " +
                             (req.DaysRequired > 0 ? req.DaysRequired : (decimal)job.DaysRequired).ToString("0.##", Inv) + " d";

                await using var tx = await db.Database.BeginTransactionAsync();
                var result = await db.CallProductionPlanRescheduleSP(req.MTransNo, req.JobSeq, fixedDate, req.DaysRequired,
                    (req.Reason ?? "").Trim(), fromText, toText, req.UserNo, subscID);
                if (result.ID == 0) { await tx.RollbackAsync(); return ConflictResult(result.Message); }
                var days = await StoreDays(req.MTransNo, subscID);
                if (days.ID == 0) { await tx.RollbackAsync(); return ConflictResult(days.Message); }
                var late = await LateCards(req.MTransNo, subscID, oldStarts, new HashSet<int> { req.JobSeq }, req.UserNo);
                if (late.Error != "") { await tx.RollbackAsync(); return ConflictResult(late.Error); }
                await tx.CommitAsync();
                return OkResult($"OK^{result.ID}", result.Message + (late.Made > 0 ? $" {late.Made} job card(s) made - the job now starts in a released week." : ""));
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        // ============================================================
        // ADD ORDERS TO A RUNNING PLAN (SQL 97)
        // ============================================================

        /// <summary>
        /// Puts new jobs on an Approved / Released plan without reopening it.
        /// Existing jobs keep their number, setup and - once they have a job
        /// card - their place. Urgent goes behind the last job with a job card
        /// (or added urgent) on its hammer, Normal at the end; never before
        /// today. A job starting in a released week gets its job card at once.
        /// Preview returns the same answer and saves nothing.
        /// </summary>
        [HttpPost("AddOrders")]
        public async Task<IActionResult> AddOrders([FromBody] ProductionPlanAddOrdersRequest req)
        {
            if (req == null || req.MTransNo <= 0) return BadRequestResult("Invalid plan.");
            if (req.UserNo <= 0) return BadRequestResult("Invalid User.");
            var urgent = req.Position == "Urgent";
            if (!urgent && req.Position != "Normal") return BadRequestResult("Select the position.");
            var adds = (req.Jobs ?? new()).Where(j => (j.Lines ?? new()).Count > 0).ToList();
            if (adds.Count == 0) return BadRequestResult("Select at least one order.");
            var reason = (req.Reason ?? "").Trim();
            if (!req.Preview && reason == "") return BadRequestResult("Select the reason for adding.");
            try
            {
                var subscID = req.SubscID > 0 ? req.SubscID : await PlanSubscID(req.MTransNo);
                await using var tx = await db.Database.BeginTransactionAsync();
                // One planner at a time: the free qty is checked and taken under this lock.
                await Query("SELECT MTransNo FROM dbo.ProductionPlanMst WITH (UPDLOCK, HOLDLOCK) WHERE SubscID = @S", Int("@S", subscID));

                var plans = await LoadPlans(subscID);
                var plan = plans.FirstOrDefault(p => p.MTransNo == req.MTransNo);
                if (plan == null) return NotFoundResult("Production plan not found.");
                if (plan.PlanStatus != "Approved" && plan.PlanStatus != "Released")
                    return ConflictResult(plan.PlanNo + " is " + plan.PlanStatus + " - orders are added this way only to an approved or released plan.");
                var data = await LoadPlanningData(subscID);
                var info = await CalendarOf(plan.PlanMonth, data);
                if (info == null) return ConflictResult("The plan month has no Work Calendar.");

                // First day an added job may run: today, or the day asked for.
                var asked = (req.StartFrom ?? "").Split('T')[0];
                var floor = string.CompareOrdinal(asked, Today) > 0 ? asked : Today;

                var held = PlannedByOa(plans, data, 0);
                var material = await MaterialStatusMap(data, plans);
                var dies = await Query("SELECT MTransNo AS dieNo, PartNo AS partNo FROM dbo.DieMst WHERE SubscID = @S AND ISNULL(DeleteStatus, 'N') = 'N'", Int("@S", subscID));
                var oldDays = JobSpans(plan, await StoredDays(plan.MTransNo));
                var oldLate = plan.Jobs.Where(j => oldDays.TryGetValue(j.Seq, out var s) && IsLate(j, s.To, data)).Select(j => j.Seq).ToHashSet();
                var next = I(await QueryOne("SELECT ISNULL(MAX(JobSeq), 0) AS n FROM dbo.ProductionPlanJob WHERE MTransNo = @P", Int("@P", plan.MTransNo)), "n");
                next = Math.Max(next, data.JobCards.Where(c => c.PlanId == plan.MTransNo).Select(c => c.Seq).DefaultIfEmpty(0).Max());

                var hadCard = (await Query("SELECT DISTINCT ISNULL(PlanJobSeq, 0) AS s FROM dbo.JobCardMst WHERE PlanID = @P AND SubscID = @S",
                    Int("@P", plan.MTransNo), Int("@S", subscID))).Select(r => I(r, "s")).ToHashSet();

                var added = new List<PlanJob>();
                var taken = new Dictionary<string, double>();
                foreach (var a in adds)
                {
                    var name = data.PartCode(a.PartNo) + " " + data.PartName(a.PartNo);
                    var job = new PlanJob
                    {
                        Seq = ++next, PartNo = a.PartNo, DieNo = a.DieNo, MachineNo = a.MachineNo, DaysRequired = (double)a.DaysRequired,
                        FixedStart = "", AddPosition = urgent ? "Urgent" : "Normal", AddReason = reason,
                    };
                    if (!data.Hammers.Any(h => h.MachineNo == a.MachineNo)) return ConflictResult(name + ": select the hammer.");
                    if (!(info.RateOf(a.MachineNo) > 0)) return ConflictResult(name + ": " + data.HammerName(a.MachineNo) + " is not running this month.");
                    if (!dies.Any(d => I(d, "dieNo") == a.DieNo && I(d, "partNo") == a.PartNo)) return ConflictResult(name + ": select a die of this part (Die Allocation).");
                    if (a.DaysRequired <= 0) return ConflictResult(name + ": enter the days required.");
                    foreach (var l in a.Lines!)
                    {
                        var o = data.OALine(l.OAYear, l.OANo, l.OAId);
                        if (o == null || o.PartNo != a.PartNo) return ConflictResult($"OA {l.OAYear}/{l.OANo} line {l.OAId} is not a live order line of {name}.");
                        var qty = (double)l.PlanQty;
                        var text = $"OA {o.Label} line {o.OAID}";
                        if (qty <= 0 || qty != Math.Floor(qty)) return ConflictResult(text + ": enter a whole plan qty above zero.");
                        var pending = PendingOf(data, o);
                        var used = (held.TryGetValue(o.Key, out var h) ? h.Qty : 0) + OnHandCards(data, o) + (taken.TryGetValue(o.Key, out var t) ? t : 0);
                        var free = pending <= 0 ? 0 : Math.Max(0, pending + o.ExtraQty - used);
                        if (qty > free + 0.0001)
                            return ConflictResult($"{text}: only {free.ToString("0.##", Inv)} may be added ({pending.ToString("0.##", Inv)} pending, {used.ToString("0.##", Inv)} already on plans or job cards).");
                        taken[o.Key] = (taken.TryGetValue(o.Key, out var t2) ? t2 : 0) + qty;
                        // Its job card needs both, so ask now rather than at the release.
                        var route = data.RouteFor(a.PartNo, o.Grade, a.MachineNo);
                        if (route == null || route.HammerNo != a.MachineNo)
                            return ConflictResult($"{name} {o.Grade} has no route on {data.HammerName(a.MachineNo)} - add it in Routing Chart, or pick another hammer.");
                        var bar = data.BarOf(a.PartNo, o.Grade);
                        if (bar.RMPartNo <= 0 || bar.RMGrade == "" || bar.CutWt <= 0)
                            return ConflictResult($"{name} {o.Grade} has no raw material - add it in the Conversion BOM first.");
                        job.Lines.Add(new PlanLine { SlNo = job.Lines.Count + 1, OAYear = o.OAYear, OANo = o.OANo, OAID = o.OAID, Grade = o.Grade,
                            PlanQty = qty, Rate = o.Rate, RouteNo = route.RouteNo });
                    }

                    // Its place in the running order.
                    var at = plan.Jobs.Count;
                    if (urgent)
                    {
                        bool Mine(PlanJob j) => j.PlanType == "Main" && j.MachineNo == job.MachineNo;
                        var behind = plan.Jobs.FindLastIndex(j => Mine(j) && (j.AddPosition == "Urgent" || HasCard(data, plan, j)));
                        var ahead = plan.Jobs.FindIndex(behind + 1, j => Mine(j));
                        if (ahead >= 0) at = ahead;
                    }
                    plan.Jobs.Insert(at, job);

                    // Not before the floor day: hold it there when its turn comes earlier.
                    var turn = BuildPlan(plan, info).Jobs[at];
                    if (asked != "" || (turn.StartDate != "" && string.CompareOrdinal(turn.StartDate, floor) < 0))
                    {
                        var open = info.DatesOf(job.MachineNo).FirstOrDefault(d => string.CompareOrdinal(d, floor) >= 0);
                        if (open == null) return ConflictResult($"{data.HammerName(job.MachineNo)} has no working day left in {plan.PlanMonth} - plan it in the next month.");
                        job.FixedStart = open;
                    }
                    var done = BuildPlan(plan, info).Jobs[at];
                    if (done.Overflow || done.StartDate == "")
                        return ConflictResult($"{name} does not fit before the end of {plan.PlanMonth} on {data.HammerName(job.MachineNo)} - reduce the qty, pick another hammer, or plan it in the next month.");
                    added.Add(job);
                }
                // A later insert can push an earlier one: check them all again.
                var built = BuildPlan(plan, info);
                foreach (var j in added)
                    if (built.Jobs[plan.Jobs.IndexOf(j)].Overflow)
                        return ConflictResult($"{data.PartCode(j.PartNo)} does not fit before the end of {plan.PlanMonth} on {data.HammerName(j.MachineNo)}.");

                // What the planner is told.
                string WeekOf(string d) { var w = info.WeekOfDate(d); return w <= 0 ? "" : "W" + w + " · " + (plan.Weeks.TryGetValue(w, out var st) ? st : "Open"); }
                var addedRows = added.Select(j =>
                {
                    var b = built.Jobs[plan.Jobs.IndexOf(j)];
                    var warn = new List<string>();
                    if (IsLate(j, b.EndDate, data)) warn.Add("Ends after its forge-by date");
                    if (data.Dies.TryGetValue(j.DieNo, out var die))
                    {
                        if (die.Status != "Ready") warn.Add("Die " + die.Status.ToLowerInvariant());
                        if (die.Remaining > 0 && j.Lines.Sum(l => l.PlanQty) > die.Remaining) warn.Add("Die life left " + die.Remaining.ToString("0", Inv));
                    }
                    if (j.Lines.Any(l => material.TryGetValue(l.OAYear + "/" + l.OANo + "/" + l.OAID, out var ms) && (ms == "Not Available" || ms == "Partial")))
                        warn.Add("Raw material short");
                    if (plan.Jobs.Any(x => x != j && x.PlanType == "Main" && x.DieNo == j.DieNo && x.MachineNo != j.MachineNo && Overlap(built.Jobs[plan.Jobs.IndexOf(x)], b)))
                        warn.Add("Die is on another hammer in these days");
                    var week = info.WeekOfDate(b.StartDate);
                    return new
                    {
                        jobSeq = j.Seq, partName = (data.PartCode(j.PartNo) + " – " + data.PartName(j.PartNo)), hammer = data.HammerName(j.MachineNo),
                        startDate = b.StartDate, endDate = b.EndDate, week = WeekOf(b.StartDate),
                        jobCardNow = plan.Weeks.TryGetValue(week, out var ws) && ws == "Released", warnings = warn,
                    };
                }).ToList();
                var movedRows = plan.Jobs.Where(j => !added.Contains(j) && j.PlanType == "Main").Select(j =>
                {
                    var b = built.Jobs[plan.Jobs.IndexOf(j)];
                    oldDays.TryGetValue(j.Seq, out var was);
                    return new { j, b, from = was.From ?? "", to = was.To ?? "" };
                }).Where(x => x.from != x.b.StartDate || x.to != x.b.EndDate).Select(x => new
                {
                    jobSeq = x.j.Seq, partName = data.PartCode(x.j.PartNo) + " – " + data.PartName(x.j.PartNo), hammer = data.HammerName(x.j.MachineNo),
                    fromStart = x.from, fromEnd = x.to, toStart = x.b.StartDate, toEnd = x.b.EndDate,
                    becomesLate = !oldLate.Contains(x.j.Seq) && (x.b.Overflow || IsLate(x.j, x.b.EndDate, data)), pastMonthEnd = x.b.Overflow,
                    hasJobCard = HasCard(data, plan, x.j),
                    // Same rule as LateCards: moved into a released week, and never had a job card.
                    jobCardNow = x.from != "" && x.from != x.b.StartDate && !hadCard.Contains(x.j.Seq)
                                 && plan.Weeks.TryGetValue(info.WeekOfDate(x.b.StartDate), out var mw) && mw == "Released",
                }).ToList();
                if (req.Preview) return OkResult(new { added = addedRows, moved = movedRows }, "Nothing saved yet.");

                var jobsJson = JsonSerializer.Serialize(added.Select(j => new
                {
                    seq = j.Seq, partNo = j.PartNo, dieNo = j.DieNo, machineNo = j.MachineNo, daysRequired = j.DaysRequired, fixedStart = j.FixedStart,
                    lines = j.Lines.Select(l => new { slNo = l.SlNo, oaYear = l.OAYear, oaNo = l.OANo, oaId = l.OAID, grade = l.Grade,
                        planQty = l.PlanQty, rate = l.Rate, routeNo = l.RouteNo }),
                }));
                var orderJson = JsonSerializer.Serialize(plan.Jobs.Select((j, i) => new { seq = j.Seq, run = i + 1 }));
                var remarks = (req.Remarks ?? "").Trim();
                var result = await db.CallProductionPlanAddJobsSP(plan.MTransNo, jobsJson, orderJson, urgent ? "Urgent" : "Normal",
                    reason.Length > 50 ? reason[..50] : reason, remarks.Length > 200 ? remarks[..200] : remarks, req.UserNo, subscID);
                if (result.ID == 0) { await tx.RollbackAsync(); return ConflictResult(result.Message); }
                var stored = await StoreDays(plan.MTransNo, subscID);
                if (stored.ID == 0) { await tx.RollbackAsync(); return ConflictResult(stored.Message); }
                var late = await LateCards(plan.MTransNo, subscID, oldDays, added.Select(j => j.Seq).ToHashSet(), req.UserNo);
                if (late.Error != "") { await tx.RollbackAsync(); return ConflictResult(late.Error); }
                await tx.CommitAsync();
                return OkResult(new { added = addedRows, moved = movedRows, jobCardsMade = late.Made },
                    result.Message + (late.Made > 0 ? $" {late.Made} job card(s) made." : ""));
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        // ============================================================
        // PLANNING LOOKUPS
        // ============================================================

        /// <summary>Every OA line still to forge, less what OTHER live plans hold of it.</summary>
        [HttpGet("GetPendingLines")]
        public async Task<IActionResult> GetPendingLines([FromQuery] string PlanMonth, [FromQuery] int ExcludePlan, [FromQuery] int subscID)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var data = await LoadPlanningData(subscID);
                var plans = await LoadPlans(subscID);
                var held = PlannedByOa(plans, data, ExcludePlan);
                var mat = await MaterialStatusMap(data, plans);
                var rows = new List<object>();
                foreach (var o in data.OALines.Values.OrderBy(x => x.PlanDate, StringComparer.Ordinal).ThenBy(x => x.OANo).ThenBy(x => x.OAID))
                {
                    var pending = PendingOf(data, o);
                    if (pending <= 0) continue;
                    var route = data.RouteFor(o.PartNo, o.Grade);
                    rows.Add(new
                    {
                        oaYear = o.OAYear, oaNo = o.OANo, oaId = o.OAID, oaLabel = o.Label, oaDate = o.OADate, customer = o.Customer,
                        poNo = o.PoNo, poDate = o.PoDate, deliveryDate = o.PlanDate, customerDeliveryDate = o.DeliveryDate,
                        partNo = o.PartNo, grade = o.Grade, pendingQty = pending,
                        // SQL 90: the plan may carry this much above the order qty (part's Extra / Short Allowed %).
                        extraQty = o.ExtraQty,
                        plannedElsewhere = held.TryGetValue(o.Key, out var h) ? h.Qty : 0, rate = o.Rate,
                        // Already on the floor on open hand-made job cards: not free to plan.
                        onJobCards = OnHandCards(data, o),
                        materialStatus = mat.TryGetValue(o.Key, out var ms) ? ms : "",
                        orderType = o.CustomerMaterial ? "Job Work" : "Regular", priority = o.Priority,
                        forgeBy = ForgeBy(o.PlanDate, route?.PostForgeDays ?? 0),
                    });
                }
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No records found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>
        /// One row per part that is ordered, routed or planned: code, name, cut
        /// weight, die, default hammer, forging rate and setup — and per grade
        /// what it is cut from (ConvBOM) and its die (DieMst, one per part + grade).
        /// </summary>
        /// <summary>
        /// Rule 14 — the days each hammer is down for a breakdown in a plan
        /// month, for the page's plan engine (PlanSchedule.calendarInfo
        /// downDays). Same rule as the server engine (HammerDownDays).
        ///   GET GetHammerDownDays?Month=yyyy-MM&SubscID=
        ///   → [{ machineNo, date, breakdownNo }]
        /// </summary>
        [HttpGet("GetHammerDownDays")]
        public async Task<IActionResult> GetHammerDownDays([FromQuery] string? Month, [FromQuery] int SubscID)
        {
            if (SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            if (string.IsNullOrWhiteSpace(Month) || Month.Trim().Length < 7) return BadRequestResult("Invalid month.");
            try
            {
                var data = await LoadPlanningData(SubscID);
                var info = await CalendarOf(Month.Trim()[..7], data);
                if (info == null) return OkResult(new List<object>(), "No Work Calendar for the month.");
                var rows = await HammerDownDays(SubscID, info.Dates,
                    S(await QueryOne(@"SELECT TOP (1) ShiftStart AS s FROM dbo.WorkCalendarMst
                                        WHERE SubscID = @S AND DeleteStatus = 'N' AND CalMonth = @M
                                        ORDER BY CASE WHEN LockStatus = 'Y' THEN 0 ELSE 1 END, MTransNo",
                        Int("@S", SubscID), Str("@M", Month.Trim()[..7], 7)), "s"),
                    S(await QueryOne(@"SELECT TOP (1) ShiftEnd AS s FROM dbo.WorkCalendarMst
                                        WHERE SubscID = @S AND DeleteStatus = 'N' AND CalMonth = @M
                                        ORDER BY CASE WHEN LockStatus = 'Y' THEN 0 ELSE 1 END, MTransNo",
                        Int("@S", SubscID), Str("@M", Month.Trim()[..7], 7)), "s"));
                var list = rows.Select(d => new { machineNo = d.MachineNo, date = d.Date, breakdownNo = d.BreakdownNo }).ToList();
                return OkResult(list, list.Count > 0 ? "Data found." : "No hammer is down this month.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpGet("GetPlanningParts/{subscID}")]
        public async Task<IActionResult> GetPlanningParts(int subscID)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var data = await LoadPlanningData(subscID);
                var plans = await LoadPlans(subscID);
                var grades = new Dictionary<int, SortedSet<string>>();
                void Add(int partNo, string grade)
                {
                    if (partNo <= 0) return;
                    if (!grades.TryGetValue(partNo, out var set)) grades[partNo] = set = new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
                    if (!string.IsNullOrWhiteSpace(grade)) set.Add(grade.Trim());
                }
                foreach (var o in data.OALines.Values) Add(o.PartNo, o.Grade);
                foreach (var r in data.Routes.Values) Add(r.PartNo, r.Grade);
                foreach (var p in plans) foreach (var j in p.Jobs) foreach (var l in j.Lines) Add(j.PartNo, l.Grade);

                var dies = await Query(@"
                    SELECT dm.MTransNo AS dieNo, dm.PartNo AS partNo, LTRIM(RTRIM(ISNULL(mg.Grade, ''))) AS grade
                      FROM dbo.DieMst dm
                      OUTER APPLY (SELECT TOP (1) g.Grade FROM dbo.MaterialGrade g
                                    WHERE g.PartNo = dm.PartNo AND g.GradeNo = dm.GradeNo AND g.SubscID = dm.SubscID AND g.DeleteStatus = 'N') mg
                     WHERE dm.SubscID = @SubscID AND ISNULL(dm.DeleteStatus, 'N') = 'N' AND ISNULL(dm.LockStatus, 'Y') = 'Y'
                     ORDER BY dm.MTransNo", Int("@SubscID", subscID));

                var rows = new List<object>();
                foreach (var kv in grades.OrderBy(k => data.PartCode(k.Key), StringComparer.OrdinalIgnoreCase))
                {
                    var partNo = kv.Key;
                    var gradeRows = kv.Value.Select(g =>
                    {
                        var bar = data.BarOf(partNo, g);
                        // Every die of this part + grade (SQL 77: several dies, each with its own code).
                        // The first Ready die with life left is the default for a new job.
                        var gradeDies = dies.Where(x => I(x, "partNo") == partNo && string.Equals(S(x, "grade"), g, StringComparison.OrdinalIgnoreCase))
                            .Select(x => I(x, "dieNo"))
                            .Select(no => (no, info: data.Dies.TryGetValue(no, out var di) ? di : ("", "Ready", 0d)))
                            .Select(t => new { dieNo = t.no, dieName = t.info.Item1, dieStatus = t.info.Item2, dieRemaining = t.info.Item3 })
                            .OrderBy(t => t.dieStatus == "Ready" && t.dieRemaining > 0 ? 0 : 1).ThenBy(t => t.dieNo)
                            .ToList();
                        var first = gradeDies.FirstOrDefault();
                        return new
                        {
                            grade = g, cutWt = bar.CutWt, rmGrade = bar.RMGrade, barDia = bar.Dia, rmText = bar.Text,
                            rmPartNo = bar.RMPartNo, dieNo = first?.dieNo ?? 0, dieName = first?.dieName ?? "",
                            dieStatus = first?.dieStatus ?? "Ready", dieRemaining = first?.dieRemaining ?? 0d,
                            dies = gradeDies,
                        };
                    }).ToList();
                    var firstWithBar = gradeRows.FirstOrDefault(g => g.cutWt > 0) ?? gradeRows.FirstOrDefault();
                    var firstDie = gradeRows.FirstOrDefault(g => g.dieNo > 0);
                    var route = data.Routes.Values.Where(r => r.PartNo == partNo).OrderBy(r => r.RouteNo).FirstOrDefault();
                    var pcsPerHr = route != null && route.ForgeTimeMin > 0 && route.BatchQty > 0
                        ? Math.Round(route.BatchQty * 60.0 / route.ForgeTimeMin, 2) : 0;
                    rows.Add(new
                    {
                        partNo, partCode = data.PartCode(partNo), partName = data.PartName(partNo),
                        cutWt = firstWithBar?.cutWt ?? 0, barDia = firstWithBar?.barDia ?? 0,
                        dieNo = firstDie?.dieNo ?? 0, dieName = firstDie?.dieName ?? "", dieRemaining = firstDie?.dieRemaining ?? 0,
                        dieStatus = firstDie?.dieStatus ?? "Ready",
                        machineNo = route?.HammerNo ?? 0, pcsPerHr, setupHrs = Math.Round((route?.SetupMin ?? 0) / 60.0, 2),
                        grades = gradeRows,
                    });
                }
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No records found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>The Routing Chart: every route with its steps; hammerNo = the machine of its Forging step.</summary>
        [HttpGet("GetPlanningRoutes/{subscID}")]
        public async Task<IActionResult> GetPlanningRoutes(int subscID)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var data = await LoadPlanningData(subscID);
                var steps = await Query(@"
                    SELECT rd.MTransNo AS routeNo, rd.SlNo AS slNo, rd.Operation AS operationNo, ISNULL(o.MasterName, '') AS operationName,
                           rd.MachineNo AS machineNo, ISNULL(m.MachineName, '') AS machineName, ISNULL(rd.TimeMin, 0) AS timeMin,
                           ISNULL(rd.SetupMin, 0) AS setupMin
                      FROM dbo.RoutingChartDtl rd
                      JOIN dbo.RoutingChartMst h ON h.MTransNo = rd.MTransNo
                      LEFT JOIN dbo.OtherMaster o ON o.MTransNo = rd.Operation
                      LEFT JOIN dbo.MachineMst m ON m.MTransNo = rd.MachineNo
                     WHERE h.SubscID = @SubscID AND ISNULL(rd.DeleteStatus, 'N') = 'N'
                     ORDER BY rd.MTransNo, rd.SlNo", Int("@SubscID", subscID));
                var rows = data.Routes.Values.OrderBy(r => r.RouteNo).Select(r => new
                {
                    routeNo = r.RouteNo, partNo = r.PartNo, grade = r.Grade, routeName = r.Name, batchQty = r.BatchQty,
                    hammerNo = r.HammerNo, setupMin = r.SetupMin, postForgeDays = r.PostForgeDays,
                    steps = steps.Where(s => I(s, "routeNo") == r.RouteNo).Select(s => new
                    {
                        slNo = I(s, "slNo"), operationNo = I(s, "operationNo"), operationName = S(s, "operationName"),
                        machineNo = I(s, "machineNo"), machineName = S(s, "machineName"), timeMin = D(s, "timeMin"), setupMin = D(s, "setupMin"),
                    }).ToList(),
                }).ToList();
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No records found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>Every plan with its working dates and weeks — the period pickers of the reports.</summary>
        [HttpGet("GetPlanPeriods/{subscID}")]
        public async Task<IActionResult> GetPlanPeriods(int subscID)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var data = await LoadPlanningData(subscID);
                var rows = new List<object>();
                foreach (var p in await LoadPlans(subscID)) rows.Add(PeriodsOf(p, await CalendarOf(p.PlanMonth, data)));
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No records found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        // ============================================================
        // HELPERS
        // ============================================================

        private async Task<int> PlanSubscID(int planId) =>
            I(await QueryOne("SELECT SubscID FROM dbo.ProductionPlanMst WHERE MTransNo = @Id", Int("@Id", planId)), "SubscID");

        /// <summary>First and last stored day of every job.</summary>
        private static Dictionary<int, (string From, string To)> JobSpans(PlanHead plan, Dictionary<(int Seq, int Line), Dictionary<string, double>> days) =>
            plan.Jobs.Select(j => (j.Seq, Dates: j.Lines.SelectMany(l => days.TryGetValue((j.Seq, l.SlNo), out var m) ? m.Keys : Enumerable.Empty<string>())
                                                        .OrderBy(x => x, StringComparer.Ordinal).ToList()))
                .Where(x => x.Dates.Count > 0).ToDictionary(x => x.Seq, x => (x.Dates[0], x.Dates[^1]));

        private static bool HasCard(PlanningData data, PlanHead plan, PlanJob j) => data.JobCards.Any(c => c.PlanId == plan.MTransNo && c.Seq == j.Seq);

        private static bool Overlap(BuiltJob a, BuiltJob b) => a.StartDate != "" && b.StartDate != "" &&
            string.CompareOrdinal(a.StartDate, b.EndDate) <= 0 && string.CompareOrdinal(b.StartDate, a.EndDate) <= 0;

        /// <summary>The job ends after the forge-by date of one of its order lines.</summary>
        private static bool IsLate(PlanJob j, string end, PlanningData data) => end != "" && j.Lines.Any(l =>
        {
            var o = l.Source == "OA" ? data.OALine(l.OAYear, l.OANo, l.OAID) : null;
            var by = o == null ? "" : ForgeBy(o.PlanDate, data.PostForgeDaysOf(j.PartNo, l.Grade, j.MachineNo));
            return by != "" && string.CompareOrdinal(end, by) > 0;
        });

        /// <summary>The job cards of the MAIN jobs whose first planned day falls in a week (all such jobs, or only `only`).</summary>
        private static List<object> CardsOf(PlanHead plan, PlanningData data, Dictionary<(int Seq, int Line), Dictionary<string, double>> days,
            Week week, HashSet<int>? only = null)
        {
            var cards = new List<object>();
            var spans = JobSpans(plan, days);
            foreach (var j in plan.Jobs.Where(j => j.PlanType == "Main" && (only == null || only.Contains(j.Seq))))
            {
                if (!spans.TryGetValue(j.Seq, out var span) || string.CompareOrdinal(span.From, week.From) < 0 || string.CompareOrdinal(span.From, week.To) > 0) continue;
                foreach (var l in j.Lines)
                {
                    var lineDates = days.TryGetValue((j.Seq, l.SlNo), out var lm)
                        ? lm.Keys.OrderBy(x => x, StringComparer.Ordinal).ToList() : new List<string>();
                    var o = l.Source == "OA" ? data.OALine(l.OAYear, l.OANo, l.OAID) : null;
                    var bar = data.BarOf(j.PartNo, l.Grade);
                    var route = l.RouteNo > 0 && data.Routes.ContainsKey(l.RouteNo) ? data.Routes[l.RouteNo] : data.RouteFor(j.PartNo, l.Grade, j.MachineNo);
                    data.GradeNos.TryGetValue((j.PartNo, l.Grade.ToUpperInvariant()), out var gradeNo);
                    cards.Add(new
                    {
                        jobSeq = j.Seq, lineSlNo = l.SlNo, jobDate = Today,
                        oaYear = l.Source == "OA" ? l.OAYear : 0, oaNo = l.Source == "OA" ? l.OANo : 0,
                        oaId = l.Source == "OA" ? l.OAID : 0, oaLinkNo = o?.TransSlNo ?? 0,
                        partNo = j.PartNo, gradeNo, grade = l.Grade, routeNo = route?.RouteNo ?? 0, qty = l.PlanQty,
                        rmPartNo = bar.RMPartNo, rmGradeNo = bar.RMGradeNo, rmGrade = bar.RMGrade,
                        rmQty = Math.Round(l.PlanQty * bar.CutWt, 3, MidpointRounding.AwayFromZero), rmUnit = bar.Unit,
                        plannedStart = lineDates.FirstOrDefault() ?? span.From, plannedEnd = lineDates.LastOrDefault() ?? span.To,
                        machineNo = j.MachineNo, dieNo = j.DieNo,
                    });
                }
            }
            return cards;
        }

        /// <summary>
        /// A week is released once, so a job added or moved into a released week
        /// would never get its job card: make it now. Only jobs that are new or
        /// whose start changed, and never one whose job card was deleted by hand.
        /// `touched` = the jobs being added or moved; another job that had no
        /// stored day is left alone, so its faults cannot block this one.
        /// Runs inside the caller's transaction, after StoreDays.
        /// </summary>
        private async Task<(int Made, string Error)> LateCards(int planId, int subscID, Dictionary<int, (string From, string To)> before,
            HashSet<int> touched, int userNo)
        {
            var plan = (await LoadPlans(subscID, planId)).First();
            var released = plan.Weeks.Where(w => w.Value == "Released").Select(w => w.Key).ToHashSet();
            if (released.Count == 0) return (0, "");
            var data = await LoadPlanningData(subscID);
            var info = await CalendarOf(plan.PlanMonth, data);
            var days = await StoredDays(planId);
            var had = (await Query("SELECT DISTINCT ISNULL(PlanJobSeq, 0) AS s FROM dbo.JobCardMst WHERE PlanID = @P AND SubscID = @S",
                Int("@P", planId), Int("@S", subscID))).Select(r => I(r, "s")).ToHashSet();
            var moved = JobSpans(plan, days).Where(x => !had.Contains(x.Key) && (before.TryGetValue(x.Key, out var b) ? b.From != x.Value.From : touched.Contains(x.Key)))
                .Select(x => x.Key).ToHashSet();
            var made = 0;
            foreach (var week in (info?.Weeks ?? new List<Week>()).Where(w => released.Contains(w.WeekNo)))
            {
                var cards = CardsOf(plan, data, days, week, moved);
                if (cards.Count == 0) continue;
                var r = await db.CallProductionPlanReleaseSP(planId, week.WeekNo, JsonSerializer.Serialize(cards), userNo, ClientIp, subscID);
                if (r.ID == 0) return (0, r.Message);
                made += r.ID;
            }
            return (made, "");
        }

        /// <summary>Works the plan's days out again and stores them (inside the caller's transaction).</summary>
        private async Task<(int ID, string Message)> StoreDays(int planId, int subscID)
        {
            var plan = (await LoadPlans(subscID, planId)).FirstOrDefault();
            if (plan == null) return (0, "Production plan not found.");
            var data = await LoadPlanningData(subscID);
            var info = await CalendarOf(plan.PlanMonth, data);
            var built = BuildPlan(plan, info);
            return await db.CallProductionPlanDaysSP(planId, JsonSerializer.Serialize(DaysOf(plan, built)), subscID);
        }

        /// <summary>A plan header as GetList returns it (main-job totals, hammer loads, weeks, job cards).</summary>
        private async Task<object> Header(PlanHead p, PlanningData data)
        {
            var info = await CalendarOf(p.PlanMonth, data);
            var built = BuildPlan(p, info);
            double qty = 0, wt = 0, value = 0, days = 0;
            int main = 0, alt = 0;
            foreach (var j in p.Jobs)
            {
                if (j.PlanType != "Main") { alt++; continue; }
                main++;
                days += j.DaysRequired;
                foreach (var l in j.Lines)
                {
                    var o = l.Source == "OA" ? data.OALine(l.OAYear, l.OANo, l.OAID) : null;
                    qty += l.PlanQty;
                    wt += l.PlanQty * data.BarOf(j.PartNo, l.Grade).CutWt;
                    value += l.PlanQty * (o?.Rate ?? l.Rate);
                }
            }
            var hammerLoads = built.Lanes.Select(kv => new
            {
                machineNo = kv.Key, hammer = data.HammerName(kv.Key), usedDays = kv.Value.UsedDays, workDays = kv.Value.WorkDays,
                idleDays = kv.Value.IdleDays, capacityDays = kv.Value.CapacityDays, loadPct = kv.Value.LoadPct,
            }).OrderByDescending(x => x.loadPct).ToList();
            var periods = PeriodsOf(p, info);
            return new
            {
                mTransNo = p.MTransNo, planNo = p.PlanNo, planDate = p.PlanDate, planMonth = p.PlanMonth, revNo = p.RevNo,
                planStatus = p.PlanStatus, remarks = p.Remarks, mainJobs = main, altJobs = alt, totalQty = qty,
                totalWt = R2(wt), totalValue = R2(value), daysRequired = days, idleDays = built.IdleDays,
                workingDays = info?.WorkingDays ?? 0, createdOn = p.CreatedOn,
                hammerLoads, loadPct = info == null ? 0 : built.PeakLoadPct,
                weeks = (info?.Weeks ?? new List<Week>()).Select(w => new
                {
                    weekNo = w.WeekNo, label = w.Label, from = w.From, to = w.To,
                    status = p.Weeks.TryGetValue(w.WeekNo, out var st) ? st : "Open",
                }).ToList(),
                jobCards = data.JobCards.Count(j => j.PlanId == p.MTransNo),
                reschedules = p.Reschedules,
            };
        }
    }
}
