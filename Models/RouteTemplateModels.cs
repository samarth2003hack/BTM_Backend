namespace EMSAPI.Models
{
    /// <summary>One step of a route template (SQL 86), in step order.</summary>
    public class RouteTemplateStep
    {
        public int OperationNo { get; set; }
        public int MachineNo { get; set; }
        public decimal TimeMin { get; set; }
        public decimal? SetupMin { get; set; }
        public string? QCRequired { get; set; }   // SQL 89
    }

    /// <summary>POST api/RouteTemplate/Save — Status 'Insert' | 'Update'.</summary>
    public class RouteTemplateSaveRequest
    {
        public int MTransNo { get; set; }
        public string? TemplateName { get; set; }
        public int BatchQty { get; set; }
        public int PostForgeDays { get; set; }
        public string? Remarks { get; set; }
        public List<RouteTemplateStep>? Steps { get; set; }
        public int UserNo { get; set; }
        public int SubscID { get; set; }
        public string Status { get; set; } = "Insert";
    }

    /// <summary>POST api/RouteTemplate/Apply — make routes from a template for these parts (every grade of each).</summary>
    public class RouteTemplateApplyRequest
    {
        public int TemplateNo { get; set; }
        public List<int>? PartNos { get; set; }
        public int UserNo { get; set; }
        public int SubscID { get; set; }
    }
}
