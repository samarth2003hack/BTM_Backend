using EMSAPI.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.SqlClient;
using System.Data;
using System.Globalization;
using System.Text.Json;

namespace EMSAPI.Controllers
{
    /// <summary>
    /// Customer-returned goods after the Sales Return (SQL/88_SalesReturnDisposition.sql):
    ///   Rework/*      Sales > Rework Done — what was done to the rework pieces of a
    ///                 return line: OK pieces go to stock, failed pieces to scrap (kg).
    ///   ReworkLines   the rework hold (also the Rework Pending Report).
    ///   Disposal/*    Store > Scrap Disposal — scrap sold in bulk (billed in Tally).
    ///   ScrapStock    the scrap kg by part + grade (Scrap Stock Report): sales-return
    ///                 scrap, failed rework and (SQL 89) pieces QA rejected on
    ///                 stage-wise job cards, less Scrap Disposal.
    /// Reads are inline SQL over the SQL 88 views; writes go through
    /// SP_SalesReturnRework / SP_ScrapDisposal.
    /// </summary>
    [Route("api/[controller]")]
    public class ReturnDispositionController : EmsControllerBase
    {
        private readonly EMSContext db;

        public ReturnDispositionController(EMSContext context) => db = context;

        private static readonly CultureInfo Inv = CultureInfo.InvariantCulture;

        private static SqlParameter Int(string name, int value) =>
            new(name, SqlDbType.Int) { Value = value };

        private static SqlParameter Str(string name, string? value, int size) =>
            new(name, SqlDbType.VarChar, size) { Value = (object?)value ?? DBNull.Value };

        /// <summary>yyyy-MM-dd of a query date, or null.</summary>
        private static string? Day(string? value)
        {
            if (string.IsNullOrWhiteSpace(value)) return null;
            var d = value.Split('T')[0].Trim();
            return DateTime.TryParseExact(d, "yyyy-MM-dd", Inv, DateTimeStyles.None, out _) ? d : null;
        }

        private async Task<IActionResult> Rows(string sql, params SqlParameter[] args)
        {
            try
            {
                var rows = await db.PmQueryRowsAsync(sql, args);
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No records found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        private IActionResult SaveReply((int ID, string Message) result) =>
            result.ID > 0
                ? OkResult(new { ID = result.ID }, result.Message)
                : ConflictResult(string.IsNullOrWhiteSpace(result.Message) ? "The record could not be saved." : result.Message);

        // ============================================================
        // REWORK HOLD
        // ============================================================

        /// <summary>
        /// Return lines with Rework. pendingOnly = only those with a balance still
        /// held (plus includeLine, the line of the entry being edited).
        /// </summary>
        [HttpGet("ReworkLines/{subscID}")]
        public Task<IActionResult> ReworkLines(int subscID, [FromQuery] bool pendingOnly = true, [FromQuery] int includeLine = 0)
        {
            if (subscID <= 0) return Task.FromResult(BadRequestResult("Invalid Subscription."));
            return Rows(@"
                SELECT h.TransSlNo AS transSlNo, h.MTransNo AS returnTransNo,
                       CONCAT(RTRIM(ISNULL(h.DocSeries, '')), '/', h.DocNo) AS returnNo,
                       CONVERT(char(10), h.DocDate, 23) AS returnDate,
                       ISNULL(h.VendorName, '') AS customer,
                       CONCAT(h.InvDocYear, '/', h.InvDocNo) AS invoiceNo,
                       h.PartNo AS partNo, ISNULL(p.PartCode, h.PartCode) AS partCode,
                       ISNULL(p.PartName, h.Description) AS partName, h.Grade AS grade,
                       h.ReturnQty AS returnQty, h.ReworkQty AS reworkQty, h.ReworkReason AS reworkReason,
                       h.OKQty AS okQty, h.FailedQty AS failedQty, h.FailedKg AS failedKg,
                       h.BalanceQty AS balanceQty, h.Entries AS entries,
                       CONVERT(char(10), h.LastDoneDate, 23) AS lastDoneDate,
                       DATEDIFF(day, h.DocDate, CAST(GETDATE() AS date)) AS daysHeld
                  FROM dbo.VW_ReturnReworkHold h
                  LEFT JOIN dbo.PartMaster p ON p.MTransNo = h.PartNo
                 WHERE h.SubscID = @SubscID
                   AND (@Pending = 0 OR h.BalanceQty > 0.00005 OR h.TransSlNo = @Include)
                 ORDER BY h.DocDate, h.MTransNo, h.TransSlNo",
                Int("@SubscID", subscID), Int("@Pending", pendingOnly ? 1 : 0), Int("@Include", includeLine));
        }

        // ============================================================
        // REWORK DONE ENTRIES
        // ============================================================

        private const string ReworkSelect = @"
                SELECT w.MTransNo AS mTransNo, w.DocYear AS docYear, w.DocNo AS docNo,
                       CONCAT('RWK-', w.DocYear, '-', RIGHT('0000' + CONVERT(varchar(10), w.DocNo), 4)) AS entryNo,
                       w.ReturnDtlNo AS returnDtlNo, w.ReturnMstNo AS returnTransNo,
                       CONVERT(char(10), w.DoneDate, 23) AS doneDate,
                       w.Process AS process, w.DoneBy AS doneBy,
                       w.OKQty AS okQty, w.FailedQty AS failedQty, w.FailedKg AS failedKg,
                       ISNULL(w.Remarks, '') AS remarks,
                       CONCAT(RTRIM(ISNULL(m.DocSeries, '')), '/', m.DocNo) AS returnNo,
                       CONVERT(char(10), m.DocDate, 23) AS returnDate,
                       ISNULL(m.VendorName, '') AS customer,
                       r.PartNo AS partNo, ISNULL(p.PartCode, r.PartCode) AS partCode,
                       ISNULL(p.PartName, r.Description) AS partName,
                       LTRIM(RTRIM(ISNULL(od.MocCode, ''))) AS grade,
                       ISNULL(r.ReworkQty, 0) AS reworkQty, ISNULL(r.ReworkReason, '') AS reworkReason,
                       w.CreatedBy AS createdBy, w.CreatedOn AS createdOn, w.ModifiedBy AS modifiedBy, w.ModifiedOn AS modifiedOn
                  FROM dbo.SalesReturnRework w
                  JOIN dbo.SalesReturnDtl r ON r.TransSlNo = w.ReturnDtlNo
                  JOIN dbo.SalesReturnMst m ON m.MTransNo = r.MTransNo
                  LEFT JOIN dbo.STxnDtl s  ON s.TransSlNo = r.LinkNo
                  LEFT JOIN dbo.OADtl od   ON od.TransSlNo = s.LinkNo
                  LEFT JOIN dbo.PartMaster p ON p.MTransNo = r.PartNo";

        [HttpGet("Rework/GetList/{subscID}")]
        public Task<IActionResult> ReworkList(int subscID, [FromQuery] string? fromDate = null, [FromQuery] string? toDate = null)
        {
            if (subscID <= 0) return Task.FromResult(BadRequestResult("Invalid Subscription."));
            return Rows(ReworkSelect + @"
                 WHERE w.SubscID = @SubscID AND w.DeleteStatus = 'N'
                   AND (@From IS NULL OR w.DoneDate >= @From) AND (@To IS NULL OR w.DoneDate <= @To)
                 ORDER BY w.DoneDate DESC, w.MTransNo DESC",
                Int("@SubscID", subscID), Str("@From", Day(fromDate), 10), Str("@To", Day(toDate), 10));
        }

        [HttpGet("Rework/GetData/{id}/{subscID}")]
        public async Task<IActionResult> ReworkData(int id, int subscID)
        {
            if (id <= 0 || subscID <= 0) return BadRequestResult("Invalid input parameters.");
            try
            {
                var rows = await db.PmQueryRowsAsync(ReworkSelect + @"
                     WHERE w.MTransNo = @Id AND w.SubscID = @SubscID AND w.DeleteStatus = 'N'",
                    Int("@Id", id), Int("@SubscID", subscID));
                if (rows.Count == 0) return NotFoundResult();
                return OkResult(rows[0]);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("Rework/SaveData")]
        public async Task<IActionResult> ReworkSave([FromBody] SP_SalesReturnRework dto)
        {
            if (dto == null) return BadRequestResult("Invalid request.");
            if (dto.Status != "Insert" && dto.Status != "Update") return BadRequestResult("Status must be 'Insert' or 'Update'.");
            if (dto.Status == "Update" && dto.MTransNo <= 0) return BadRequestResult("Invalid entry.");
            if (dto.Status == "Insert" && dto.ReturnDtlNo <= 0) return BadRequestResult("Select the return line.");
            if (dto.SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            if (dto.UserNo <= 0) return BadRequestResult("Invalid User.");
            try { return SaveReply(await db.CallSalesReturnReworkSP(dto, ClientIp)); }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("Rework/DeleteData/{id}")]
        public async Task<IActionResult> ReworkDelete(int id, [FromQuery] int userNo, [FromQuery] int subscID, [FromQuery] string reason = "")
        {
            if (id <= 0 || userNo <= 0 || subscID <= 0) return BadRequestResult("Invalid input parameters.");
            try
            {
                return SaveReply(await db.CallSalesReturnReworkSP(new SP_SalesReturnRework
                {
                    MTransNo = id, UserNo = userNo, SubscID = subscID,
                    DeleteReason = string.IsNullOrWhiteSpace(reason) ? "No reason provided" : reason,
                    Status = "Delete"
                }, ClientIp));
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        // ============================================================
        // SCRAP STOCK (kg)
        // ============================================================

        /// <summary>Scrap kg by part + grade as on a date (default today).</summary>
        [HttpGet("ScrapStock/{subscID}")]
        public Task<IActionResult> ScrapStock(int subscID, [FromQuery] string? asOn = null, [FromQuery] bool withZero = false)
        {
            if (subscID <= 0) return Task.FromResult(BadRequestResult("Invalid Subscription."));
            return Rows(@"
                SELECT s.PartNo AS partNo, ISNULL(p.PartCode, '') AS partCode, ISNULL(p.PartName, '') AS partName,
                       s.Grade AS grade,
                       SUM(CASE WHEN s.TxnType = 'RETURN' THEN s.Qty   ELSE 0 END) AS returnScrapQty,
                       SUM(CASE WHEN s.TxnType = 'RETURN' THEN s.InKg  ELSE 0 END) AS returnScrapKg,
                       SUM(CASE WHEN s.TxnType = 'REWORK' THEN s.Qty   ELSE 0 END) AS reworkFailedQty,
                       SUM(CASE WHEN s.TxnType = 'REWORK' THEN s.InKg  ELSE 0 END) AS reworkFailedKg,
                       SUM(CASE WHEN s.TxnType = 'REJECT' THEN s.Qty   ELSE 0 END) AS productionRejectQty,
                       SUM(CASE WHEN s.TxnType = 'REJECT' THEN s.InKg  ELSE 0 END) AS productionRejectKg,
                       SUM(s.InKg)  AS collectedKg,
                       SUM(s.OutKg) AS disposedKg,
                       SUM(s.InKg - s.OutKg) AS balanceKg,
                       CONVERT(char(10), MAX(CASE WHEN s.InKg  > 0 THEN s.DocDate END), 23) AS lastCollected,
                       CONVERT(char(10), MAX(CASE WHEN s.OutKg > 0 THEN s.DocDate END), 23) AS lastDisposed
                  FROM dbo.VW_ReturnScrapStock s
                  LEFT JOIN dbo.PartMaster p ON p.MTransNo = s.PartNo
                 WHERE s.SubscID = @SubscID AND s.DocDate <= ISNULL(@AsOn, CAST(GETDATE() AS date))
                 GROUP BY s.PartNo, p.PartCode, p.PartName, s.Grade
                HAVING @WithZero = 1 OR ABS(SUM(s.InKg - s.OutKg)) > 0.0005
                 ORDER BY p.PartCode, s.Grade",
                Int("@SubscID", subscID), Str("@AsOn", Day(asOn), 10), Int("@WithZero", withZero ? 1 : 0));
        }

        /// <summary>Every scrap movement (returns, failed rework, disposals) in a date range.</summary>
        [HttpGet("ScrapLedger/{subscID}")]
        public Task<IActionResult> ScrapLedger(int subscID, [FromQuery] string? fromDate = null, [FromQuery] string? toDate = null,
            [FromQuery] int partNo = 0)
        {
            if (subscID <= 0) return Task.FromResult(BadRequestResult("Invalid Subscription."));
            return Rows(@"
                SELECT CONVERT(char(10), s.DocDate, 23) AS date,
                       CASE s.TxnType WHEN 'RETURN' THEN 'Sales Return scrap' WHEN 'REWORK' THEN 'Rework failed'
                                      WHEN 'REJECT' THEN 'Production reject' ELSE 'Scrap Disposal' END AS txnType,
                       CASE s.TxnType WHEN 'DISPOSAL' THEN CONCAT('SD-', s.DocYear, '-', RIGHT('0000' + CONVERT(varchar(10), s.DocNo), 4))
                                      WHEN 'REWORK'   THEN CONCAT('RWK-', s.DocYear, '-', RIGHT('0000' + CONVERT(varchar(10), s.DocNo), 4))
                                      WHEN 'REJECT'   THEN CONCAT('INS-', s.DocYear, '-', RIGHT('0000' + CONVERT(varchar(10), s.DocNo), 4))
                                      ELSE CONCAT('SR ', s.DocYear, '/', s.DocNo) END AS docNo,
                       s.PartNo AS partNo, ISNULL(p.PartCode, '') AS partCode, s.Grade AS grade,
                       s.Qty AS qty, s.InKg AS inKg, s.OutKg AS outKg, s.Party AS party, s.Reason AS reason
                  FROM dbo.VW_ReturnScrapStock s
                  LEFT JOIN dbo.PartMaster p ON p.MTransNo = s.PartNo
                 WHERE s.SubscID = @SubscID AND (@PartNo = 0 OR s.PartNo = @PartNo)
                   AND (@From IS NULL OR s.DocDate >= @From) AND (@To IS NULL OR s.DocDate <= @To)
                 ORDER BY s.DocDate, s.TxnType, s.RefTransNo",
                Int("@SubscID", subscID), Int("@PartNo", partNo), Str("@From", Day(fromDate), 10), Str("@To", Day(toDate), 10));
        }

        // ============================================================
        // SCRAP DISPOSAL
        // ============================================================

        /// <summary>
        /// Part + grade scrap balances a disposal can take from. With mTransNo
        /// (editing), that disposal's own kg is added back.
        /// </summary>
        [HttpGet("Disposal/Balances/{subscID}")]
        public Task<IActionResult> DisposalBalances(int subscID, [FromQuery] int mTransNo = 0)
        {
            if (subscID <= 0) return Task.FromResult(BadRequestResult("Invalid Subscription."));
            return Rows(@"
                SELECT s.PartNo AS partNo, ISNULL(p.PartCode, '') AS partCode, ISNULL(p.PartName, '') AS partName,
                       s.Grade AS grade,
                       SUM(s.InKg - s.OutKg) + SUM(CASE WHEN s.TxnType = 'DISPOSAL' AND s.RefTransNo = @Own THEN s.OutKg ELSE 0 END) AS balanceKg
                  FROM dbo.VW_ReturnScrapStock s
                  LEFT JOIN dbo.PartMaster p ON p.MTransNo = s.PartNo
                 WHERE s.SubscID = @SubscID
                 GROUP BY s.PartNo, p.PartCode, p.PartName, s.Grade
                HAVING SUM(s.InKg - s.OutKg) + SUM(CASE WHEN s.TxnType = 'DISPOSAL' AND s.RefTransNo = @Own THEN s.OutKg ELSE 0 END) > 0.0005
                 ORDER BY p.PartCode, s.Grade",
                Int("@SubscID", subscID), Int("@Own", mTransNo));
        }

        [HttpGet("Disposal/GetList/{subscID}")]
        public Task<IActionResult> DisposalList(int subscID, [FromQuery] string? fromDate = null, [FromQuery] string? toDate = null)
        {
            if (subscID <= 0) return Task.FromResult(BadRequestResult("Invalid Subscription."));
            return Rows(@"
                SELECT m.MTransNo AS mTransNo, m.DocYear AS docYear, m.DocNo AS docNo,
                       CONCAT('SD-', m.DocYear, '-', RIGHT('0000' + CONVERT(varchar(10), m.DocNo), 4)) AS disposalNo,
                       CONVERT(char(10), m.DocDate, 23) AS docDate, m.BuyerName AS buyerName,
                       ISNULL(m.TallyRef, '') AS tallyRef, m.TotalKg AS totalKg, ISNULL(m.Remarks, '') AS remarks,
                       (SELECT COUNT(*) FROM dbo.ScrapDisposalDtl d WHERE d.MTransNo = m.MTransNo AND d.DeleteStatus = 'N') AS lineCount,
                       m.CreatedBy AS createdBy, m.CreatedOn AS createdOn, m.ModifiedBy AS modifiedBy, m.ModifiedOn AS modifiedOn
                  FROM dbo.ScrapDisposalMst m
                 WHERE m.SubscID = @SubscID AND m.DeleteStatus = 'N'
                   AND (@From IS NULL OR m.DocDate >= @From) AND (@To IS NULL OR m.DocDate <= @To)
                 ORDER BY m.DocDate DESC, m.MTransNo DESC",
                Int("@SubscID", subscID), Str("@From", Day(fromDate), 10), Str("@To", Day(toDate), 10));
        }

        [HttpGet("Disposal/GetData/{id}/{subscID}")]
        public async Task<IActionResult> DisposalData(int id, int subscID)
        {
            if (id <= 0 || subscID <= 0) return BadRequestResult("Invalid input parameters.");
            try
            {
                var head = await db.PmQueryRowsAsync(@"
                    SELECT m.MTransNo AS mTransNo, m.DocYear AS docYear, m.DocNo AS docNo,
                           CONCAT('SD-', m.DocYear, '-', RIGHT('0000' + CONVERT(varchar(10), m.DocNo), 4)) AS disposalNo,
                           CONVERT(char(10), m.DocDate, 23) AS docDate, m.BuyerName AS buyerName,
                           ISNULL(m.TallyRef, '') AS tallyRef, m.TotalKg AS totalKg, ISNULL(m.Remarks, '') AS remarks
                      FROM dbo.ScrapDisposalMst m
                     WHERE m.MTransNo = @Id AND m.SubscID = @SubscID AND m.DeleteStatus = 'N'",
                    Int("@Id", id), Int("@SubscID", subscID));
                if (head.Count == 0) return NotFoundResult();

                var lines = await db.PmQueryRowsAsync(@"
                    SELECT d.SlNo AS slNo, d.PartNo AS partNo, ISNULL(p.PartCode, '') AS partCode,
                           ISNULL(p.PartName, '') AS partName, d.Grade AS grade, d.Kg AS kg
                      FROM dbo.ScrapDisposalDtl d
                      LEFT JOIN dbo.PartMaster p ON p.MTransNo = d.PartNo
                     WHERE d.MTransNo = @Id AND d.DeleteStatus = 'N'
                     ORDER BY d.SlNo",
                    Int("@Id", id));
                var record = head[0];
                record["lines"] = lines;
                return OkResult(record);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("Disposal/SaveData")]
        public async Task<IActionResult> DisposalSave([FromBody] SP_ScrapDisposal dto)
        {
            if (dto == null) return BadRequestResult("Invalid request.");
            if (dto.Status != "Insert" && dto.Status != "Update") return BadRequestResult("Status must be 'Insert' or 'Update'.");
            if (dto.Status == "Update" && dto.MTransNo <= 0) return BadRequestResult("Invalid Scrap Disposal.");
            if (dto.SubscID <= 0) return BadRequestResult("Invalid Subscription.");
            if (dto.UserNo <= 0) return BadRequestResult("Invalid User.");
            try
            {
                var json = JsonSerializer.Serialize((dto.Lines ?? new()).Select(l => new
                {
                    partNo = l.PartNo, grade = (l.Grade ?? "").Trim(), kg = l.Kg
                }));
                return SaveReply(await db.CallScrapDisposalSP(dto, json, ClientIp));
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpPost("Disposal/DeleteData/{id}")]
        public async Task<IActionResult> DisposalDelete(int id, [FromQuery] int userNo, [FromQuery] int subscID, [FromQuery] string reason = "")
        {
            if (id <= 0 || userNo <= 0 || subscID <= 0) return BadRequestResult("Invalid input parameters.");
            try
            {
                return SaveReply(await db.CallScrapDisposalSP(new SP_ScrapDisposal
                {
                    MTransNo = id, UserNo = userNo, SubscID = subscID,
                    DeleteReason = string.IsNullOrWhiteSpace(reason) ? "No reason provided" : reason,
                    Status = "Delete"
                }, "[]", ClientIp));
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }
    }
}
