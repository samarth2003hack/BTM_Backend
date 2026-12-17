using Microsoft.Data.SqlClient;
using System.Data;

namespace EMSAPI.Models
{
    /// <summary>
    /// Print Back Page (SQL/93_PrintBackPage.sql): a page of user-defined text
    /// (e.g. Terms and Conditions) printed after a module's documents.
    /// PrintBackPage / PrintBackPageDtl, saved whole by SP_PrintBackPage.
    /// Reads are inline SQL in the controller (PmQueryRowsAsync), so no DbSets
    /// are mapped here. Returns (ID, Message): ID 0 = refused.
    /// </summary>
    public partial class EMSContext
    {
        public Task<(int ID, string Message)> CallPrintBackPageSP(
            PrintBackPageSaveRequest dto, string status, string sectionsJson, string? deleteReason, string? systemIP) =>
            CallPlanFieldsSP("SP_PrintBackPage",
                PfInt("@MTransNo", dto.MTransNo),
                PfStr("@ModuleCode", dto.ModuleCode?.Trim().ToUpperInvariant(), 20),
                new SqlParameter("@PageTitle", SqlDbType.NVarChar, 150) { Value = (object?)dto.PageTitle?.Trim() ?? DBNull.Value },
                PfStr("@NumberSections", dto.NumberSections ? "Y" : "N", 1),
                PfStr("@PrintSize", dto.PrintSize?.Trim().ToUpperInvariant(), 10),
                PfStr("@ShowOnPrint", dto.ShowOnPrint ? "Y" : "N", 1),
                new SqlParameter("@SectionsJson", SqlDbType.NVarChar, -1) { Value = sectionsJson },
                PfStr("@Status", status, 10),
                new SqlParameter("@DeleteReason", SqlDbType.NVarChar, 250) { Value = (object?)deleteReason ?? DBNull.Value },
                PfStr("@SystemIP", systemIP, 50),
                PfInt("@UserNo", dto.UserNo),
                PfInt("@SubscID", dto.SubscID));
    }

    /// <summary>A module's whole back page (Masters › Print Back Page).</summary>
    public class PrintBackPageSaveRequest
    {
        public int MTransNo { get; set; }
        public string? ModuleCode { get; set; }
        public string? PageTitle { get; set; }
        public bool NumberSections { get; set; } = true;
        public string? PrintSize { get; set; } = "NORMAL";
        public bool ShowOnPrint { get; set; } = true;
        public List<PrintBackPageSection> Sections { get; set; } = new();
        /// <summary>"Insert" or "Update".</summary>
        public string? Status { get; set; }
        public int UserNo { get; set; }
        public int SubscID { get; set; }
    }

    /// <summary>One section: an optional heading and its text (a small HTML subset).</summary>
    public class PrintBackPageSection
    {
        public string? Heading { get; set; }
        public string? Body { get; set; }
    }
}
