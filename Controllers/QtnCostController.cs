using EMSAPI.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.SqlClient;
using System.Data;
using System.Text.Json;

namespace EMSAPI.Controllers
{
    /// <summary>
    /// Optional cost break-up (Rs/Kg) of a quotation (SQL/91_QtnCostBreakup.sql).
    ///   GetData       the break-up of one quotation (defaults when it has none)
    ///   SaveData      saves the whole break-up through SP_QtnCost
    ///   PartWeights   defaults for the weights: Part Master weight (comp wt)
    ///                 and the Conversion BOM bar weight per piece (cut wt)
    /// Everything on the break-up is typed; only the total and the final cost
    /// are worked out (in SP_QtnCost).
    /// Read by the Quotation page (Cost Break-up tab) and by both quotation
    /// prints (Quotation, Quotation Approval).
    /// </summary>
    [Route("api/Qtn/Cost")]
    public class QtnCostController : EmsControllerBase
    {
        private readonly EMSContext db;

        public QtnCostController(EMSContext context) => db = context;

        private static SqlParameter Int(string name, int value) =>
            new(name, SqlDbType.Int) { Value = value };

        private static decimal Dec(Dictionary<string, object?> r, string key) =>
            r.TryGetValue(key, out var v) && v != null ? Convert.ToDecimal(v) : 0m;

        private static string Str(Dictionary<string, object?> r, string key) =>
            r.TryGetValue(key, out var v) && v != null ? Convert.ToString(v)?.Trim() ?? "" : "";

        [HttpGet("GetData/{id}/{subscID}")]
        public async Task<IActionResult> GetData(int id, int subscID)
        {
            if (id <= 0) return BadRequestResult("Invalid MTransNo.");
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var head = (await db.PmQueryRowsAsync(@"
                    SELECT CostBreakup AS costBreakup, PrintCost AS printCost, HeatTreatNote AS heatTreatNote
                      FROM dbo.QtnCostMst WHERE MTransNo = @Id AND SubscID = @S",
                    Int("@Id", id), Int("@S", subscID))).FirstOrDefault();

                var grades = await db.PmQueryRowsAsync(@"
                    SELECT Grade AS grade, RMCost AS rmCost, CuttingCost AS cuttingCost, ForgingCost AS forgingCost,
                           HeatTreatCost AS heatTreatCost, GrindingCost AS grindingCost, ShotBlastCost AS shotBlastCost,
                           CoiningCost AS coiningCost, TotalCost AS totalCost,
                           RejAmt AS rejAmt, OHAmt AS ohAmt,
                           ScrapRecovery AS scrapRecovery, FinalCost AS finalCost
                      FROM dbo.QtnCostGrade WHERE MTransNo = @Id AND SubscID = @S ORDER BY SlNo",
                    Int("@Id", id), Int("@S", subscID));

                var lines = await db.PmQueryRowsAsync(@"
                    SELECT PartNo AS partNo, Grade AS grade, CompWt AS compWt, CutWt AS cutWt,
                           GrossWt AS grossWt
                      FROM dbo.QtnCostLine WHERE MTransNo = @Id AND SubscID = @S ORDER BY SlNo",
                    Int("@Id", id), Int("@S", subscID));

                return OkResult(new
                {
                    mTransNo = id,
                    costBreakup = head != null && Str(head, "costBreakup") == "Y",
                    printCost = head == null || Str(head, "printCost") != "N",
                    heatTreatNote = head != null ? Str(head, "heatTreatNote") : "",
                    grades,
                    lines,
                }, head != null ? "Data found." : "No cost break-up.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("SaveData")]
        public async Task<IActionResult> SaveData([FromBody] QtnCostSaveRequest dto)
        {
            if (dto == null) return BadRequestResult("Invalid request.");
            if (dto.MTransNo <= 0) return BadRequestResult("Save the quotation first.");
            if (dto.SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            if (dto.UserNo <= 0) return BadRequestResult("Invalid User.");
            try
            {
                var gradesJson = JsonSerializer.Serialize((dto.Grades ?? new()).Select(g => new
                {
                    grade = (g.Grade ?? "").Trim(), rmCost = g.RMCost, cuttingCost = g.CuttingCost,
                    forgingCost = g.ForgingCost, heatTreatCost = g.HeatTreatCost, grindingCost = g.GrindingCost,
                    shotBlastCost = g.ShotBlastCost, coiningCost = g.CoiningCost,
                    rejAmt = g.RejAmt, ohAmt = g.OHAmt, scrapRecovery = g.ScrapRecovery,
                }));
                var linesJson = JsonSerializer.Serialize((dto.Lines ?? new()).Select(l => new
                {
                    partNo = l.PartNo, grade = (l.Grade ?? "").Trim(), compWt = l.CompWt, cutWt = l.CutWt, grossWt = l.GrossWt,
                }));
                var result = await db.CallQtnCostSP(dto, gradesJson, linesJson, ClientIp);
                return result.ID > 0
                    ? OkResult(new { ID = result.ID }, result.Message)
                    : ConflictResult(string.IsNullOrWhiteSpace(result.Message) ? "The cost break-up could not be saved." : result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>
        /// Weight defaults for the given parts: Part Master weight (the component
        /// weight) and, per finished grade, the Conversion BOM bar quantity per
        /// piece when its unit is kg (the cut weight). Gross weight is typed. A BOM row with no grade
        /// applies to every grade of the part.
        /// </summary>
        [HttpGet("PartWeights/{subscID}")]
        public async Task<IActionResult> PartWeights(int subscID, [FromQuery] string? partNos = null)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            var ids = (partNos ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries)
                .Select(s => int.TryParse(s.Trim(), out var n) ? n : 0).Where(n => n > 0).Distinct().Take(200).ToList();
            if (ids.Count == 0) return OkResult(new { parts = Array.Empty<object>(), cutWeights = Array.Empty<object>() });
            try
            {
                var inList = string.Join(",", ids);   // integers only — parsed above
                var parts = await db.PmQueryRowsAsync($@"
                    SELECT MTransNo AS partNo, ISNULL(PartWeight, 0) AS partWeight
                      FROM dbo.PartMaster WHERE SubscID = @S AND MTransNo IN ({inList})",
                    Int("@S", subscID));
                var cuts = await db.PmQueryRowsAsync($@"
                    SELECT FPartNo AS partNo, LTRIM(RTRIM(ISNULL(FGrade, ''))) AS grade, MAX(Qty) AS cutWt
                      FROM dbo.ConvBOM
                     WHERE SubscID = @S AND DeleteStatus = 'N' AND FPartNo IN ({inList})
                       AND UPPER(LTRIM(RTRIM(ISNULL(Unit, '')))) IN ('KG', 'KGS', 'KG.')
                     GROUP BY FPartNo, LTRIM(RTRIM(ISNULL(FGrade, '')))",
                    Int("@S", subscID));
                return OkResult(new { parts, cutWeights = cuts });
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }
    }
}
