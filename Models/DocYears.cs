namespace EMSAPI.Models
{
    /// <summary>
    /// The year a document is numbered under: the financial year (1 April -
    /// 31 March) from January 2027 on. Documents up to December 2026 were
    /// numbered by calendar year and keep it. The pages apply the same rule.
    /// </summary>
    public static class DocYears
    {
        public static int Of(DateTime date) =>
            date.Month < 4 && date.Year > 2026 ? date.Year - 1 : date.Year;
    }
}
