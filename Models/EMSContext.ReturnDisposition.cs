using Microsoft.Data.SqlClient;
using System.Data;

namespace EMSAPI.Models
{
    /// <summary>
    /// Customer-returned goods (SQL/88_SalesReturnDisposition.sql): the split of a
    /// return line into Stock / Rework / Scrap, the Rework Done entries and the
    /// Scrap Disposal. Every wrapper returns (ID, Message): ID 0 = refused.
    /// </summary>
    public partial class EMSContext
    {
        // ── SP_SalesReturnDtlSplit — called right after SP_SalesReturnDtl ──
        public Task<(int ID, string Message)> CallSalesReturnDtlSplitSP(
            int transSlNo, decimal? stockQty, decimal? reworkQty, decimal? scrapQty, decimal? scrapKg,
            string? reworkReason, string? scrapReason, int userNo, int subscID) =>
            CallPlanFieldsSP("SP_SalesReturnDtlSplit",
                PfInt("@TransSlNo", transSlNo),
                PfDec("@StockQty", stockQty ?? 0, 14, 4),
                PfDec("@ReworkQty", reworkQty ?? 0, 14, 4),
                PfDec("@ScrapQty", scrapQty ?? 0, 14, 4),
                PfDec("@ScrapKg", scrapKg ?? 0, 14, 3),
                PfStr("@ReworkReason", reworkReason?.Trim(), 250),
                PfStr("@ScrapReason", scrapReason?.Trim(), 250),
                PfInt("@UserNo", userNo),
                PfInt("@SubscID", subscID));

        // ── SP_SalesReturnRework — Insert / Update / Delete ──
        public Task<(int ID, string Message)> CallSalesReturnReworkSP(SP_SalesReturnRework dto, string? systemIP) =>
            CallPlanFieldsSP("SP_SalesReturnRework",
                PfInt("@MTransNo", dto.MTransNo),
                PfInt("@ReturnDtlNo", dto.ReturnDtlNo),
                PfDate("@DoneDate", dto.DoneDate),
                PfStr("@Process", dto.Process?.Trim(), 100),
                PfStr("@DoneBy", dto.DoneBy?.Trim(), 100),
                PfDec("@OKQty", dto.OKQty ?? 0, 14, 4),
                PfDec("@FailedQty", dto.FailedQty ?? 0, 14, 4),
                PfDec("@FailedKg", dto.FailedKg ?? 0, 14, 3),
                PfStr("@Remarks", dto.Remarks?.Trim(), 250),
                PfStr("@DeleteReason", dto.DeleteReason?.Trim(), 250),
                PfStr("@SystemIP", systemIP, 50),
                PfInt("@UserNo", dto.UserNo),
                PfInt("@SubscID", dto.SubscID),
                PfStr("@Status", dto.Status, 20));

        // ── SP_ScrapDisposal — Insert / Update / Delete (lines as JSON) ──
        public Task<(int ID, string Message)> CallScrapDisposalSP(SP_ScrapDisposal dto, string linesJson, string? systemIP) =>
            CallPlanFieldsSP("SP_ScrapDisposal",
                PfInt("@MTransNo", dto.MTransNo),
                PfDate("@DocDate", dto.DocDate),
                PfStr("@BuyerName", dto.BuyerName?.Trim(), 150),
                PfStr("@TallyRef", dto.TallyRef?.Trim(), 50),
                PfStr("@Remarks", dto.Remarks?.Trim(), 250),
                new SqlParameter("@LinesJson", SqlDbType.NVarChar, -1) { Value = linesJson },
                PfStr("@DeleteReason", dto.DeleteReason?.Trim(), 250),
                PfStr("@SystemIP", systemIP, 50),
                PfInt("@UserNo", dto.UserNo),
                PfInt("@SubscID", dto.SubscID),
                PfStr("@Status", dto.Status, 20));
    }

    /// <summary>A Rework Done entry (Sales > Rework Done).</summary>
    public class SP_SalesReturnRework
    {
        public int MTransNo { get; set; }
        public int ReturnDtlNo { get; set; }
        public DateTime? DoneDate { get; set; }
        public string? Process { get; set; }
        public string? DoneBy { get; set; }
        public decimal? OKQty { get; set; }
        public decimal? FailedQty { get; set; }
        public decimal? FailedKg { get; set; }
        public string? Remarks { get; set; }
        public string? DeleteReason { get; set; }
        public int UserNo { get; set; }
        public int SubscID { get; set; }
        public string Status { get; set; } = "Insert";
    }

    /// <summary>A Scrap Disposal (Store > Scrap Disposal) with its part + grade lines.</summary>
    public class SP_ScrapDisposal
    {
        public int MTransNo { get; set; }
        public DateTime? DocDate { get; set; }
        public string? BuyerName { get; set; }
        public string? TallyRef { get; set; }
        public string? Remarks { get; set; }
        public List<ScrapDisposalLine> Lines { get; set; } = new();
        public string? DeleteReason { get; set; }
        public int UserNo { get; set; }
        public int SubscID { get; set; }
        public string Status { get; set; } = "Insert";
    }

    public class ScrapDisposalLine
    {
        public int PartNo { get; set; }
        public string? Grade { get; set; }
        public decimal Kg { get; set; }
    }
}
