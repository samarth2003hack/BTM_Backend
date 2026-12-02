using EMSAPI.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.SqlClient;
using Microsoft.EntityFrameworkCore;
using System.Data;
using System.Text.Json;

namespace EMSAPI.Controllers
{
    /// <summary>
    /// Route templates (SQL 86) — Masters/RoutingChart.html.
    /// A template is a route that belongs to no part: name, batch qty,
    /// post-forging days and its ordered steps. "Apply" turns it into an
    /// ordinary route for each grade of each chosen part, through the normal
    /// route procedures, so the Production Plan, Job Card and reports only ever
    /// see real routes. A created route is the part's own copy.
    ///
    ///     GET  List/{subscID}                 templates with step count and sequence
    ///     GET  Steps?templateNo=              the steps (same shape as RoutingChart/GetDetailsList)
    ///     POST Save    { mTransNo, templateName, batchQty, postForgeDays, remarks, steps[], userNo, subscID, status }
    ///     POST Delete/{id}?userNo&amp;subscID&amp;reason
    ///     POST Apply   { templateNo, partNos[], userNo, subscID }  → { created[], skipped[] }
    /// </summary>
    [Route("api/[controller]")]
    public class RouteTemplateController : EmsControllerBase
    {
        private readonly EMSContext db;
        public RouteTemplateController(EMSContext context) => db = context;

        /// <summary>Part types that are never forged, so never get a route.</summary>
        private static readonly string[] NotForged = { "DIE", "RAW MATERIAL", "CONSUMABLE" };

        [HttpGet("List/{subscID}")]
        public async Task<IActionResult> List(int subscID)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var rows = await db.PmQueryRowsAsync("""
                    SELECT t.MTransNo                          AS mTransNo,
                           t.MTransNo                          AS id,
                           t.TemplateName                      AS templateName,
                           t.BatchQty                          AS batchQty,
                           t.PostForgeDays                     AS postForgeDays,
                           ISNULL(t.Remarks, '')               AS remarks,
                           s.stepCount                         AS stepCount,
                           s.totalTimeMin                      AS totalTimeMin,
                           ISNULL(sq.sequence, '')             AS sequence,
                           ISNULL(fg.machineCode, '')          AS forgeMachine,
                           CONVERT(char(10), t.CreatedOn, 23)  AS createdOn
                      FROM dbo.RouteTemplateMst t
                      OUTER APPLY (SELECT COUNT(*) AS stepCount, ISNULL(SUM(d.TimeMin), 0) AS totalTimeMin
                                     FROM dbo.RouteTemplateDtl d WHERE d.MTransNo = t.MTransNo) s
                      OUTER APPLY (SELECT STRING_AGG(CONVERT(nvarchar(200), ISNULL(om.MasterName, '')), N' → ')
                                          WITHIN GROUP (ORDER BY d.SlNo) AS sequence
                                     FROM dbo.RouteTemplateDtl d
                                     LEFT JOIN dbo.OtherMaster om ON om.MTransNo = d.Operation
                                    WHERE d.MTransNo = t.MTransNo) sq
                      -- The forging step's machine (operation name contains "forg"), for the list.
                      OUTER APPLY (SELECT TOP (1) m.MachineCode AS machineCode
                                     FROM dbo.RouteTemplateDtl d
                                     JOIN dbo.OtherMaster om ON om.MTransNo = d.Operation
                                     LEFT JOIN dbo.MachineMst m ON m.MTransNo = d.MachineNo
                                    WHERE d.MTransNo = t.MTransNo AND om.MasterName LIKE '%forg%'
                                    ORDER BY d.SlNo) fg
                     WHERE t.SubscID = @S AND t.DeleteStatus = 'N'
                     ORDER BY t.TemplateName
                    """, new SqlParameter("@S", subscID));
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No templates yet.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpGet("Steps")]
        public async Task<IActionResult> Steps([FromQuery] int templateNo)
        {
            if (templateNo <= 0) return BadRequestResult("Invalid template.");
            try
            {
                var rows = await db.PmQueryRowsAsync("""
                    SELECT d.TransSlNo                    AS transSlNo,
                           d.SlNo                         AS slNo,
                           d.Operation                    AS operationNo,
                           ISNULL(om.MasterName, '')      AS operationName,
                           d.MachineNo                    AS machineNo,
                           ISNULL(m.MachineCode, '')      AS machineCode,
                           ISNULL(m.MachineName, '')      AS machineName,
                           d.TimeMin                      AS timeMin,
                           d.SetupMin                     AS setupMin,
                           ISNULL(d.QCRequired, 'N')      AS qcRequired
                      FROM dbo.RouteTemplateDtl d
                      JOIN dbo.RouteTemplateMst t ON t.MTransNo = d.MTransNo AND t.DeleteStatus = 'N'
                      LEFT JOIN dbo.OtherMaster om ON om.MTransNo = d.Operation
                      LEFT JOIN dbo.MachineMst  m  ON m.MTransNo  = d.MachineNo
                     WHERE d.MTransNo = @T
                     ORDER BY d.SlNo
                    """, new SqlParameter("@T", templateNo));
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No steps found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("Save")]
        public async Task<IActionResult> Save([FromBody] RouteTemplateSaveRequest r)
        {
            if (r == null) return BadRequestResult("Invalid request.");
            if (r.SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            if (r.UserNo <= 0) return BadRequestResult("Invalid User.");
            var status = string.Equals(r.Status, "Update", StringComparison.OrdinalIgnoreCase) ? "Update" : "Insert";
            if (status == "Update" && r.MTransNo <= 0) return BadRequestResult("Invalid template.");
            try
            {
                var steps = JsonSerializer.Serialize((r.Steps ?? new()).Select(s => new
                {
                    operationNo = s.OperationNo,
                    machineNo = s.MachineNo,
                    timeMin = s.TimeMin,
                    setupMin = s.SetupMin ?? 0m,
                }));
                var res = await CallTemplateSP(status == "Update" ? r.MTransNo : 0, r.TemplateName, r.BatchQty, r.PostForgeDays,
                    r.Remarks, steps, r.UserNo, r.SubscID, status, null);
                if (res.ID == 0) return ConflictResult(res.Message);
                // SQL 89: QA tick per step (the last always). The template is saved;
                // a failure here only leaves the ticks at their default.
                var qcJson = JsonSerializer.Serialize((r.Steps ?? new()).Select(s => new { qcRequired = s.QCRequired == "Y" ? "Y" : "N" }));
                var qc = await db.CallRouteQCFieldsSP('T', res.ID, qcJson, r.UserNo, r.SubscID);
                if (qc.ID == 0) return ConflictResult(qc.Message);
                return OkResult(new { ID = res.ID }, res.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("Delete/{id}")]
        public async Task<IActionResult> Delete(int id, [FromQuery] int userNo, [FromQuery] int subscID, [FromQuery] string? reason)
        {
            if (id <= 0 || userNo <= 0 || subscID <= 0) return BadRequestResult("Invalid input parameters.");
            try
            {
                var res = await CallTemplateSP(id, null, 0, 0, null, null, userNo, subscID, "Delete", reason);
                if (res.ID == 0) return ConflictResult(res.Message);
                return OkResult(new { ID = res.ID }, res.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>
        /// Creates a route from the template for every grade of every chosen
        /// part. A part + grade that already has a route is skipped (the
        /// planner opens that route to change it), and so is a part that is not
        /// forged (Part Type DIE / RAW MATERIAL / CONSUMABLE) or has no grade.
        /// Each route is saved in its own transaction through the normal route
        /// procedures; a refusal skips that route with the procedure's reason.
        /// Route name = the template name; for a part with several grades the
        /// grade is added ("Template - EN19"), because a route name is unique
        /// per part.
        /// </summary>
        [HttpPost("Apply")]
        public async Task<IActionResult> Apply([FromBody] RouteTemplateApplyRequest r)
        {
            if (r == null || r.TemplateNo <= 0) return BadRequestResult("Select a template.");
            if (r.SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            if (r.UserNo <= 0) return BadRequestResult("Invalid User.");
            var partNos = (r.PartNos ?? new()).Where(p => p > 0).Distinct().ToList();
            if (partNos.Count == 0) return BadRequestResult("Select at least one part.");

            try
            {
                var tpl = (await db.PmQueryRowsAsync(
                    "SELECT TemplateName, BatchQty, PostForgeDays FROM dbo.RouteTemplateMst WHERE MTransNo = @T AND SubscID = @S AND DeleteStatus = 'N'",
                    new SqlParameter("@T", r.TemplateNo), new SqlParameter("@S", r.SubscID))).FirstOrDefault();
                if (tpl == null) return NotFoundResult("Template not found.");
                var steps = await db.PmQueryRowsAsync(
                    "SELECT Operation, MachineNo, TimeMin, SetupMin, ISNULL(QCRequired, 'N') AS QCRequired FROM dbo.RouteTemplateDtl WHERE MTransNo = @T ORDER BY SlNo",
                    new SqlParameter("@T", r.TemplateNo));
                if (steps.Count == 0) return ConflictResult("The template has no steps.");

                var name = Convert.ToString(tpl["TemplateName"]) ?? "";
                var batch = Convert.ToInt32(tpl["BatchQty"]);
                var postForge = Convert.ToInt32(tpl["PostForgeDays"]);
                var stepsJson = JsonSerializer.Serialize(steps.Select(s => new
                {
                    operationNo = Convert.ToInt32(s["Operation"]),
                    machineNo = Convert.ToInt32(s["MachineNo"]),
                    timeMin = Convert.ToDecimal(s["TimeMin"]),
                }));
                var setupJson = JsonSerializer.Serialize(steps.Select(s => new { setupMin = Convert.ToDecimal(s["SetupMin"]) }));
                var qcJson = JsonSerializer.Serialize(steps.Select(s => new { qcRequired = Convert.ToString(s["QCRequired"]) }));   // SQL 89

                var created = new List<object>();
                var skipped = new List<object>();
                foreach (var partNo in partNos)
                {
                    var part = (await db.PmQueryRowsAsync(
                        "SELECT PartCode, UPPER(LTRIM(RTRIM(ISNULL(PartType, '')))) AS PartType FROM dbo.PartMaster WHERE MTransNo = @P AND SubscID = @S AND DeleteStatus = 'N'",
                        new SqlParameter("@P", partNo), new SqlParameter("@S", r.SubscID))).FirstOrDefault();
                    if (part == null) { skipped.Add(new { partNo, partCode = "", grade = "", reason = "Part not found." }); continue; }
                    var code = Convert.ToString(part["PartCode"]) ?? "";
                    var type = Convert.ToString(part["PartType"]) ?? "";
                    if (NotForged.Contains(type))
                    {
                        skipped.Add(new { partNo, partCode = code, grade = "", reason = $"Part Type {type} is not forged." });
                        continue;
                    }

                    var grades = await db.PmQueryRowsAsync(
                        "SELECT GradeNo, Grade FROM dbo.MaterialGrade WHERE PartNo = @P AND SubscID = @S AND DeleteStatus = 'N' AND GradeNo > 0 ORDER BY GradeNo",
                        new SqlParameter("@P", partNo), new SqlParameter("@S", r.SubscID));
                    if (grades.Count == 0)
                    {
                        skipped.Add(new { partNo, partCode = code, grade = "", reason = "The part has no grade in Part Master." });
                        continue;
                    }

                    foreach (var g in grades)
                    {
                        var gradeNo = Convert.ToInt32(g["GradeNo"]);
                        var grade = Convert.ToString(g["Grade"]) ?? "";
                        var existing = (await db.PmQueryRowsAsync(
                            "SELECT TOP (1) RouteName FROM dbo.RoutingChartMst WHERE PartNo = @P AND GradeNo = @G AND SubscID = @S AND DeleteStatus = 'N' ORDER BY MTransNo",
                            new SqlParameter("@P", partNo), new SqlParameter("@G", gradeNo), new SqlParameter("@S", r.SubscID))).FirstOrDefault();
                        if (existing != null)
                        {
                            skipped.Add(new { partNo, partCode = code, grade, reason = $"Already has the route \"{existing["RouteName"]}\"." });
                            continue;
                        }

                        var routeName = grades.Count > 1 ? $"{name} - {grade}" : name;
                        if (routeName.Length > 100) routeName = routeName[..100];

                        try
                        {
                        await using var tx = await db.Database.BeginTransactionAsync();
                        var now = DateTime.Now;
                        var mst = await db.CallRoutingChartMstSP(new SP_RoutingChartMst
                        {
                            MTransNo = 0, PartNo = partNo, GradeNo = gradeNo, RouteName = routeName, BatchQty = batch,
                            DieType = "", LockStatus = "Y", CreatedBy = r.UserNo, CreatedOn = now,
                            ModifiedBy = r.UserNo, ModifiedOn = now, SubscID = r.SubscID, Status = "Insert",
                        });
                        if (mst.ID == 0) { await tx.RollbackAsync(); skipped.Add(new { partNo, partCode = code, grade, reason = mst.Message }); continue; }

                        var pf = await db.CallRoutingChartPlanFieldsSP(mst.ID, postForge, null, r.UserNo, r.SubscID);
                        if (pf.ID == 0) { await tx.RollbackAsync(); skipped.Add(new { partNo, partCode = code, grade, reason = pf.Message }); continue; }

                        var st = await db.CallRoutingChartStepsSP(mst.ID, stepsJson, r.UserNo, r.SubscID);
                        if (st.ID == 0) { await tx.RollbackAsync(); skipped.Add(new { partNo, partCode = code, grade, reason = st.Message }); continue; }

                        var su = await db.CallRoutingChartPlanFieldsSP(mst.ID, null, setupJson, r.UserNo, r.SubscID);
                        if (su.ID == 0) { await tx.RollbackAsync(); skipped.Add(new { partNo, partCode = code, grade, reason = su.Message }); continue; }

                        var qc = await db.CallRouteQCFieldsSP('R', mst.ID, qcJson, r.UserNo, r.SubscID);
                        if (qc.ID == 0) { await tx.RollbackAsync(); skipped.Add(new { partNo, partCode = code, grade, reason = qc.Message }); continue; }

                        await tx.CommitAsync();
                        created.Add(new { partNo, partCode = code, grade, routeNo = mst.ID, routeName });
                        }
                        catch (Exception ex)
                        {
                            // One part's failure skips that route only (its transaction rolls back).
                            skipped.Add(new { partNo, partCode = code, grade, reason = ex.GetBaseException().Message });
                        }
                    }
                }

                return OkResult(new { created, skipped },
                    $"{created.Count} route(s) created" + (skipped.Count > 0 ? $", {skipped.Count} skipped." : "."));
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        private async Task<(int ID, string Message)> CallTemplateSP(int mTransNo, string? name, int batchQty, int postForgeDays,
            string? remarks, string? steps, int userNo, int subscID, string status, string? deleteReason)
        {
            var id = new SqlParameter("@ID", SqlDbType.Int) { Direction = ParameterDirection.Output };
            var msg = new SqlParameter("@Message", SqlDbType.NVarChar, 200) { Direction = ParameterDirection.Output };
            await db.Database.ExecuteSqlRawAsync("""
                EXEC dbo.SP_RouteTemplate @ID = @ID OUTPUT, @MTransNo = @MTransNo, @TemplateName = @TemplateName,
                     @BatchQty = @BatchQty, @PostForgeDays = @PostForgeDays, @Remarks = @Remarks, @Steps = @Steps,
                     @UserNo = @UserNo, @SubscID = @SubscID, @Status = @Status, @DeleteReason = @DeleteReason,
                     @Message = @Message OUTPUT
                """,
                id, msg,
                new SqlParameter("@MTransNo", SqlDbType.Int) { Value = mTransNo },
                new SqlParameter("@TemplateName", SqlDbType.VarChar, 100) { Value = (object?)name?.Trim() ?? DBNull.Value },
                new SqlParameter("@BatchQty", SqlDbType.Int) { Value = batchQty },
                new SqlParameter("@PostForgeDays", SqlDbType.Int) { Value = postForgeDays },
                new SqlParameter("@Remarks", SqlDbType.VarChar, 250) { Value = (object?)remarks?.Trim() ?? DBNull.Value },
                new SqlParameter("@Steps", SqlDbType.NVarChar, -1) { Value = (object?)steps ?? DBNull.Value },
                new SqlParameter("@UserNo", SqlDbType.Int) { Value = userNo },
                new SqlParameter("@SubscID", SqlDbType.Int) { Value = subscID },
                new SqlParameter("@Status", SqlDbType.VarChar, 10) { Value = status },
                new SqlParameter("@DeleteReason", SqlDbType.VarChar, 250) { Value = (object?)deleteReason?.Trim() ?? DBNull.Value });
            return (id.Value == DBNull.Value ? 0 : Convert.ToInt32(id.Value), msg.Value?.ToString() ?? "");
        }
    }
}
