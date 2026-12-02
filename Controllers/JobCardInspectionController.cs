using EMSAPI.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.SqlClient;
using System.Data;

namespace EMSAPI.Controllers
{
    /// <summary>
    /// Job Card Inspection — EMSSoft/Modules/Production/JobCardInspection.html
    /// (and the same page under Modules/Quality).
    ///
    ///     GetList/{subscID}                          every live inspection
    ///     GetData/{id}/{subscID}                     one inspection
    ///     GetByJobCard?MTransNo                      a job card's inspection history
    ///     GetMaxNo?DocDate&amp;SubscID                   preview of the next INS-&lt;FY&gt;-&lt;no&gt;
    ///     SaveData                                   Status 'Insert' | 'Update'
    ///     DeleteData/{id}?userNo&amp;subscID&amp;reason      soft delete (HTTP DELETE)
    ///
    /// A job card is inspected at its route's last "Inspection" step (its last
    /// step when the route has none). The pieces inspected across all its
    /// inspections may never exceed what reached that step; each inspection
    /// splits into OK + Rework + Rejected = Inspected. SP_JobCardInspection
    /// re-checks the cap under a lock. SQL 79 — rework loop: an inspection of
    /// type 'Rework' re-inspects reworked pieces, capped by the rework still
    /// waiting (rework marked − already re-inspected); its OK goes to FG stock. Rejected pieces carry a reason from
    /// Other Master 'Rejection Reason' (SQL 58) — required whenever that list
    /// has rows for the subscription.
    ///
    /// SQL 89 — stage-wise job cards (QCMode 'S'): an inspection belongs to one
    /// QA operation of the route (StepSlNo: a ticked operation, or the last).
    /// The pieces inspected there never exceed what that operation processed;
    /// reworked pieces are re-inspected at the same operation; only the last
    /// operation's OK goes to FG stock; rejected pieces go to the scrap stock
    /// with their weight (ScrapKg, required when rejected > 0).
    ///     QCSteps/{subscID}?pendingOnly&amp;includeJobCard   QA operations with
    ///         their position (the inspection form and the QC Pending list);
    ///         an old job card shows as one row with stepSlNo 0.
    /// </summary>
    [Route("api/[controller]")]
    public class JobCardInspectionController : JobCardControllerBase
    {
        public JobCardInspectionController(EMSContext context) : base(context) { }

        private const string InspectionSelect = @"
            SELECT  x.MTransNo                          AS mTransNo,
                    x.InspectionNo                      AS inspectionNo,
                    CONVERT(char(10), x.InspDate, 23)   AS inspDate,
                    x.JobCardTransNo                    AS jobCardNo,
                    j.JobCardNo                         AS jobCardCode,
                    j.Qty                               AS jobQty,
                    j.PartNo                            AS partNo,
                    p.PartCode                          AS partCode,
                    p.PartName                          AS partName,
                    j.Grade                             AS grade,
                    x.InspectedBy                       AS inspectedBy,
                    x.InspectedQty                      AS inspectedQty,
                    x.OKQty                             AS okQty,
                    x.ReworkQty                         AS reworkQty,
                    x.RejectedQty                       AS rejectedQty,
                    ISNULL(x.RejectionReason, '')       AS rejectionReason,
                    ISNULL(x.InspType, 'Normal')        AS inspType,
                    x.Remarks                           AS remarks,
                    CONVERT(char(10), x.CreatedOn, 23)  AS createdOn,
                    -- SQL 89
                    CASE WHEN j.QCMode = 'S' THEN 'S' ELSE 'L' END AS qcMode,
                    ISNULL(x.StepSlNo, 0)               AS stepSlNo,
                    CASE WHEN x.StepSlNo IS NULL THEN ''
                         ELSE CONCAT(x.StepSlNo, ' - ', LTRIM(RTRIM(ISNULL(op.MasterName, '')))) END AS stepLabel,
                    CAST(CASE WHEN x.StepSlNo IS NOT NULL AND x.StepSlNo = lst.LastSlNo THEN 1 ELSE 0 END AS bit) AS isFinal,
                    ISNULL(x.ScrapKg, 0)                AS scrapKg,
                    ISNULL(p.PartWeight, 0)             AS partWeight
              FROM  dbo.JobCardInspection x
              JOIN  dbo.JobCardMst j ON j.MTransNo = x.JobCardTransNo
              LEFT JOIN dbo.PartMaster p ON p.MTransNo = j.PartNo
              LEFT JOIN dbo.RoutingChartDtl rd ON rd.MTransNo = j.RouteNo AND rd.SlNo = x.StepSlNo AND rd.DeleteStatus = 'N'
              LEFT JOIN dbo.OtherMaster op ON op.MTransNo = rd.Operation
              OUTER APPLY (SELECT MAX(d.SlNo) AS LastSlNo FROM dbo.RoutingChartDtl d
                            WHERE d.MTransNo = j.RouteNo AND d.DeleteStatus = 'N') lst
             WHERE  x.DeleteStatus = 'N'";

        [HttpGet("GetList/{subscID}")]
        public Task<IActionResult> GetList(int subscID)
        {
            if (subscID <= 0) return Task.FromResult(BadRequestResult("Invalid Subscription."));
            return RunQuery(InspectionSelect + " AND x.SubscID = @S ORDER BY x.MTransNo DESC", Int("@S", subscID));
        }

        [HttpGet("GetData/{id}/{subscID}")]
        public async Task<IActionResult> GetData(int id, int subscID)
        {
            try
            {
                var row = await QueryOne(InspectionSelect + " AND x.MTransNo = @M AND x.SubscID = @S",
                    Int("@M", id), Int("@S", subscID));
                return row == null ? NotFoundResult("Inspection not found.") : OkResult(row);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpGet("GetByJobCard")]
        public Task<IActionResult> GetByJobCard([FromQuery] int MTransNo) =>
            RunQuery(InspectionSelect + " AND x.JobCardTransNo = @M ORDER BY x.InspDate, x.MTransNo",
                Int("@M", MTransNo));

        /// <summary>
        /// SQL 89 — the QA operations of every live job card with their position:
        /// processed there, inspected (first pass), awaiting inspection, rework
        /// waiting for re-inspection, OK and rejected. A stage-wise job card has one
        /// row per QA operation; an old job card one row (stepSlNo 0) for its single
        /// inspection at the end. pendingOnly = only rows with something to inspect
        /// (plus includeJobCard, the job card of the inspection being edited).
        /// </summary>
        [HttpGet("QCSteps/{subscID}")]
        public Task<IActionResult> QCSteps(int subscID, [FromQuery] bool pendingOnly = false, [FromQuery] int includeJobCard = 0)
        {
            if (subscID <= 0) return Task.FromResult(BadRequestResult("Invalid Subscription."));
            return RunQuery(@"
                SELECT q.* FROM (
                    SELECT j.MTransNo AS jobCardTransNo, j.JobCardNo AS jobCardNo, ISNULL(p.PartCode, '') AS partCode,
                           ISNULL(p.PartName, '') AS partName, ISNULL(j.Grade, '') AS grade, j.Qty AS jobQty, 'S' AS qcMode,
                           v.SlNo AS stepSlNo, CONCAT(v.SlNo, ' - ', v.OperationName) AS stepLabel,
                           CAST(v.IsLast AS bit) AS isFinal,
                           v.ProcessedQty AS processedQty, v.InspectedQty AS inspectedQty, v.AwaitingQCQty AS awaitingQty,
                           v.ReworkPendingQty AS reworkPendingQty, v.ReworkInspectedQty AS reworkInspectedQty,
                           v.OKQty AS okQty, v.RejectedQty AS rejectedQty, v.ScrapKg AS scrapKg,
                           ISNULL(p.PartWeight, 0) AS partWeight,
                           CONVERT(char(10), le.LastDate, 23) AS lastProcessedDate,
                           DATEDIFF(day, le.LastDate, CAST(GETDATE() AS date)) AS daysWaiting
                      FROM dbo.JobCardMst j
                      JOIN dbo.VW_JobCardStep v ON v.JobCardTransNo = j.MTransNo AND v.IsInspection = 1
                      LEFT JOIN dbo.PartMaster p ON p.MTransNo = j.PartNo
                      OUTER APPLY (SELECT MAX(e.EntryDate) AS LastDate FROM dbo.JobCardEntry e
                                    WHERE e.MTransNo = j.MTransNo AND e.StepSlNo = v.SlNo AND e.DeleteStatus = 'N') le
                     WHERE j.SubscID = @S AND j.DeleteStatus = 'N' AND j.QCMode = 'S'
                    UNION ALL
                    SELECT j.MTransNo, j.JobCardNo, ISNULL(p.PartCode, ''), ISNULL(p.PartName, ''), ISNULL(j.Grade, ''), j.Qty, 'L',
                           0, s.InspectionStep, CAST(1 AS bit),
                           s.InspectionEligibleQty, s.InspectedQty, s.AwaitingInspectionQty,
                           s.ReworkPendingQty, s.ReworkInspectedQty, s.OKQty, s.RejectedQty, CAST(0 AS NUMERIC(14, 3)),
                           ISNULL(p.PartWeight, 0),
                           CONVERT(char(10), s.LastEntryDate, 23), DATEDIFF(day, s.LastEntryDate, CAST(GETDATE() AS date))
                      FROM dbo.JobCardMst j
                      JOIN dbo.VW_JobCardSummary s ON s.JobCardTransNo = j.MTransNo
                      LEFT JOIN dbo.PartMaster p ON p.MTransNo = j.PartNo
                     WHERE j.SubscID = @S AND j.DeleteStatus = 'N' AND ISNULL(j.QCMode, 'L') <> 'S'
                ) q
                 WHERE @Pending = 0 OR q.awaitingQty > 0 OR q.reworkPendingQty > 0 OR q.jobCardTransNo = @Include
                 ORDER BY q.jobCardNo, q.stepSlNo",
                Int("@S", subscID), Int("@Pending", pendingOnly ? 1 : 0), Int("@Include", includeJobCard));
        }

        /// <summary>Preview only — the save allocates the number under a lock.</summary>
        [HttpGet("GetMaxNo")]
        public async Task<IActionResult> GetMaxNo([FromQuery] DateTime? DocDate, [FromQuery] int SubscID)
        {
            if (SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var row = await QueryOne(@"
                    DECLARE @Year INT = dbo.FN_FYCode(@Date);
                    SELECT CONCAT('INS-', @Year, '-', RIGHT('0000' + CAST(ISNULL(MAX(DocNo), 0) + 1 AS VARCHAR(10)), 4)) AS No
                      FROM dbo.JobCardInspection WHERE SubscID = @SubscID AND DocYear = @Year",
                    new SqlParameter("@Date", SqlDbType.Date) { Value = (DocDate ?? DateTime.Today).Date },
                    Int("@SubscID", SubscID));
                return OkResult(S(row, "No"));
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("SaveData")]
        public async Task<IActionResult> SaveData([FromBody] JobCardInspectionSaveRequest r)
        {
            if (r == null) return BadRequestResult("Invalid data.");
            if (r.SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            if (r.CreatedBy <= 0) return BadRequestResult("Invalid user.");
            var isUpdate = string.Equals(r.Status, "Update", StringComparison.OrdinalIgnoreCase);
            if (!isUpdate && !string.Equals(r.Status, "Insert", StringComparison.OrdinalIgnoreCase))
                return BadRequestResult("Status must be Insert or Update.");
            if (isUpdate && r.MTransNo <= 0) return BadRequestResult("Invalid inspection.");

            if (r.JobCardNo <= 0) return ConflictResult("Select a job card.");
            if (r.InspDate == null) return ConflictResult("Inspected Date is required.");
            if (r.InspDate.Value.Date > DateTime.Today) return ConflictResult("Inspected Date cannot be in the future.");
            if (string.IsNullOrWhiteSpace(r.InspectedBy)) return ConflictResult("Select who inspected.");
            if (r.InspectedQty <= 0) return ConflictResult("Inspected Quantity must be greater than zero.");
            if (r.OKQty < 0 || r.ReworkQty < 0 || r.RejectedQty < 0) return ConflictResult("Quantities cannot be negative.");
            if (r.OKQty + r.ReworkQty + r.RejectedQty != r.InspectedQty)
                return ConflictResult(
                    $"OK + Rework + Rejected ({Q(r.OKQty + r.ReworkQty + r.RejectedQty)}) must equal the Inspected Quantity ({Q(r.InspectedQty)}).");

            var reason = r.RejectedQty > 0 ? (r.RejectionReason ?? "").Trim() : "";
            if (reason.Length > 100) reason = reason[..100];

            try
            {
                if (r.RejectedQty > 0 && reason == "")
                {
                    var reasons = await QueryOne(@"
                        SELECT COUNT(*) AS N FROM dbo.OtherMaster
                         WHERE MasterType = 'Rejection Reason' AND SubscID = @S
                           AND DeleteStatus = 'N' AND LockStatus = 'Y'", Int("@S", r.SubscID));
                    if (I(reasons, "N") > 0) return ConflictResult("Select the Rejection Reason for the rejected pieces.");
                }

                // A friendlier refusal than the SP's when the cap is exceeded.
                var jc = await JobCardRow(r.JobCardNo);
                if (jc == null || I(jc, "mTransNo") == 0) return ConflictResult("Select a job card.");
                var stageQC = S(jc, "qcMode") == "S";   // SQL 89
                // SQL 79: an inspection keeps its type; a new one is Normal unless asked for Rework.
                // SQL 89: it also keeps its operation.
                var saved = isUpdate
                    ? await QueryOne("SELECT ISNULL(InspType, 'Normal') AS T, ISNULL(StepSlNo, 0) AS St FROM dbo.JobCardInspection WHERE MTransNo = @M",
                        Int("@M", r.MTransNo))
                    : null;
                var inspType = saved != null ? S(saved, "T")
                    : (string.Equals(r.InspType, "Rework", StringComparison.OrdinalIgnoreCase) ? "Rework" : "Normal");
                var step = stageQC ? (saved != null ? I(saved, "St") : r.StepSlNo) : 0;

                string stepLabel;
                decimal processed;
                if (stageQC)
                {
                    var st = await QueryOne(@"
                        SELECT CONCAT(v.SlNo, ' - ', v.OperationName) AS L, v.ProcessedQty AS P, v.IsInspection AS Q
                          FROM dbo.VW_JobCardStep v WHERE v.JobCardTransNo = @J AND v.SlNo = @St",
                        Int("@J", r.JobCardNo), Int("@St", step));
                    if (st == null || I(st, "Q") != 1)
                        return ConflictResult("Select the operation to inspect (an operation with QA on the job card's route).");
                    stepLabel = S(st, "L");
                    processed = D(st, "P");
                    if (r.RejectedQty > 0 && (r.ScrapKg ?? 0) <= 0)
                        return ConflictResult("Enter the scrap weight (kg) of the rejected pieces.");
                }
                else
                {
                    stepLabel = S(jc, "inspectionStepLabel");
                    processed = D(jc, "inspectionEligibleQty");
                }

                var mine = await QueryOne(@"
                    SELECT ISNULL(SUM(CASE WHEN InspType = 'Normal' THEN InspectedQty ELSE 0 END), 0) AS Already,
                           ISNULL(SUM(ReworkQty), 0) AS ReworkMarked,
                           ISNULL(SUM(CASE WHEN InspType = 'Rework' THEN InspectedQty ELSE 0 END), 0) AS ReworkDone
                      FROM dbo.JobCardInspection
                     WHERE JobCardTransNo = @J AND DeleteStatus = 'N' AND MTransNo <> @M AND ISNULL(StepSlNo, 0) = @St",
                    Int("@J", r.JobCardNo), Int("@M", isUpdate ? r.MTransNo : 0), Int("@St", step));
                var at = stageQC ? $" at operation {stepLabel}" : "";
                if (inspType == "Rework")
                {
                    var waiting = D(mine, "ReworkMarked") - D(mine, "ReworkDone");
                    if (r.InspectedQty > waiting)
                        return ConflictResult(
                            $"Only {Q(Math.Max(0, waiting))} reworked pieces of {S(jc, "jobCardNo")}{at} are waiting for re-inspection " +
                            $"({Q(D(mine, "ReworkMarked"))} marked Rework, {Q(D(mine, "ReworkDone"))} already re-inspected).");
                }
                else
                {
                    var already = D(mine, "Already");
                    if (already + r.InspectedQty > processed)
                        return ConflictResult(
                            $"Only {Q(Math.Max(0, processed - already))} pieces of {S(jc, "jobCardNo")}{at} are awaiting inspection " +
                            $"({Q(processed)} processed at step {stepLabel}, {Q(already)} already inspected).");
                }

                var result = await db.CallJobCardInspectionSP(new SP_JobCardInspection
                {
                    Status = isUpdate ? "Update" : "Insert",
                    MTransNo = isUpdate ? r.MTransNo : 0,
                    InspDate = r.InspDate.Value.Date,
                    JobCardTransNo = r.JobCardNo,
                    InspectedBy = r.InspectedBy!.Trim(),
                    InspectedQty = r.InspectedQty,
                    OKQty = r.OKQty,
                    ReworkQty = r.ReworkQty,
                    RejectedQty = r.RejectedQty,
                    Remarks = string.IsNullOrWhiteSpace(r.Remarks) ? null : r.Remarks.Trim(),
                    SystemIP = ClientIp,
                    UserNo = r.CreatedBy,
                    SubscID = r.SubscID,
                    InspType = inspType,
                    StepSlNo = stageQC ? step : null,
                    ScrapKg = stageQC && r.RejectedQty > 0 ? r.ScrapKg : null,
                });
                if (result.ID == 0) return ConflictResult(result.Message);

                // Rejection reason (SQL 58). Not wrapped in one transaction with the
                // save: SP_JobCardInspection rolls back its own transaction when it
                // refuses, which would abort an outer one. This is a one-row update
                // of the row just written.
                var plan = await db.CallJobCardInspectionPlanFieldsSP(result.ID, reason, r.CreatedBy, r.SubscID);
                if (plan.ID == 0) return ConflictResult(plan.Message);

                return OkResult($"OK^{result.ID}", isUpdate ? "Record Edited Successfully" : "Record Saved Successfully");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpDelete("DeleteData/{id}")]
        public async Task<IActionResult> DeleteData(int id, [FromQuery] int userNo, [FromQuery] int subscID, [FromQuery] string? reason)
        {
            if (id <= 0) return BadRequestResult("Invalid inspection.");
            if (userNo <= 0 || subscID <= 0) return BadRequestResult("Invalid user.");
            if (string.IsNullOrWhiteSpace(reason)) return BadRequestResult("Enter the reason for deleting.");
            try
            {
                var result = await db.CallJobCardInspectionSP(new SP_JobCardInspection
                {
                    Status = "Delete",
                    MTransNo = id,
                    InspDate = DateTime.Today,
                    UserNo = userNo,
                    SubscID = subscID,
                    SystemIP = ClientIp,
                    DeleteReason = reason.Trim().Length > 250 ? reason.Trim()[..250] : reason.Trim(),
                });
                if (result.ID == 0) return ConflictResult(result.Message);
                return OkResult("OK", "Record Deleted Successfully");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }
    }
}
