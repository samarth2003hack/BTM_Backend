using Microsoft.Data.SqlClient;
using System.Data;

namespace EMSAPI.Models
{
    /// <summary>
    /// Optional cost break-up of a quotation (SQL/91_QtnCostBreakup.sql):
    /// QtnCostMst / QtnCostGrade / QtnCostLine, saved whole by SP_QtnCost.
    /// Returns (ID, Message): ID 0 = refused.
    /// </summary>
    public partial class EMSContext
    {
        public Task<(int ID, string Message)> CallQtnCostSP(QtnCostSaveRequest dto, string gradesJson, string linesJson, string? systemIP) =>
            CallPlanFieldsSP("SP_QtnCost",
                PfInt("@MTransNo", dto.MTransNo),
                PfStr("@CostBreakup", dto.CostBreakup ? "Y" : "N", 1),
                PfStr("@PrintCost", dto.PrintCost ? "Y" : "N", 1),
                PfStr("@HeatTreatNote", dto.HeatTreatNote?.Trim(), 60),
                new SqlParameter("@GradesJson", SqlDbType.NVarChar, -1) { Value = gradesJson },
                new SqlParameter("@LinesJson", SqlDbType.NVarChar, -1) { Value = linesJson },
                PfStr("@SystemIP", systemIP, 50),
                PfInt("@UserNo", dto.UserNo),
                PfInt("@SubscID", dto.SubscID));
    }

    /// <summary>The whole cost break-up of one quotation (Quotation page, Cost Break-up tab).</summary>
    public class QtnCostSaveRequest
    {
        public int MTransNo { get; set; }
        public bool CostBreakup { get; set; }
        public bool PrintCost { get; set; } = true;
        public string? HeatTreatNote { get; set; }
        public List<QtnCostGradeInput> Grades { get; set; } = new();
        public List<QtnCostLineInput> Lines { get; set; } = new();
        public int UserNo { get; set; }
        public int SubscID { get; set; }
    }

    /// <summary>One grade column: every figure typed, in Rs/Kg.</summary>
    public class QtnCostGradeInput
    {
        public string? Grade { get; set; }
        public decimal RMCost { get; set; }
        public decimal CuttingCost { get; set; }
        public decimal ForgingCost { get; set; }
        public decimal HeatTreatCost { get; set; }
        public decimal GrindingCost { get; set; }
        public decimal ShotBlastCost { get; set; }
        public decimal CoiningCost { get; set; }
        public decimal RejAmt { get; set; }
        public decimal OHAmt { get; set; }
        public decimal ScrapRecovery { get; set; }
    }

    /// <summary>One quoted line's weights (kg), keyed by part + grade.</summary>
    public class QtnCostLineInput
    {
        public int PartNo { get; set; }
        public string? Grade { get; set; }
        public decimal CompWt { get; set; }
        public decimal CutWt { get; set; }
        public decimal GrossWt { get; set; }
    }
}
