using System.Globalization;

namespace EMSAPI.Models
{
    /// <summary>
    /// The records behind one dashboard figure, as the shared drill-down popup
    /// draws them (EMSSoft UI_Components/widgets/drill-down.js).
    ///
    /// Each dashboard's GetDrill endpoint builds one of these from the same
    /// rules as the figure's own query, so the list adds up to the number the
    /// user clicked. The popup knows nothing about any module: the columns say
    /// what each field is and how to show it.
    ///
    /// Column types: text, date (YYYY-MM-DD, shown DD-MM-YYYY), int, qty,
    /// money (INR), num (a plain amount, e.g. in the document's currency),
    /// status (shown as a coloured pill). Sum = the column gets a total row.
    /// </summary>
    public sealed class DrillList
    {
        /// <summary>Rows sent at most; the popup says when a list is cut.</summary>
        public const int MaxRows = 5000;

        public string Title { get; set; } = "";
        public string Subtitle { get; set; } = "";
        public List<DrillColumn> Columns { get; set; } = new();
        public List<object> Rows { get; set; } = new();
        public int TotalRows { get; set; }
        public bool Truncated { get; set; }

        /// <summary>Headline figures above the table, e.g. "GRNs 12", "GRN value ₹4.2 L".</summary>
        public List<DrillSummary> Summary { get; set; } = new();

        /// <summary>One line under the table explaining a rule or a difference.</summary>
        public string Note { get; set; } = "";

        /// <summary>The screen or report holding the full detail (relative to the dashboard page).</summary>
        public string LinkHref { get; set; } = "";
        public string LinkLabel { get; set; } = "";

        /// <summary>Builds the list, keeping at most <see cref="MaxRows"/> rows.</summary>
        public static DrillList Of(string title, string subtitle, IEnumerable<DrillColumn> columns, IEnumerable<object> rows)
        {
            var all = rows.ToList();
            return new DrillList
            {
                Title = title,
                Subtitle = subtitle,
                Columns = columns.ToList(),
                Rows = all.Take(MaxRows).ToList(),
                TotalRows = all.Count,
                Truncated = all.Count > MaxRows
            };
        }

        public DrillList With(string label, object? value, string type = "int")
        {
            Summary.Add(new DrillSummary(label, value, type));
            return this;
        }

        public DrillList Link(string href, string label)
        {
            LinkHref = href;
            LinkLabel = label;
            return this;
        }

        public DrillList Because(string note)
        {
            Note = note;
            return this;
        }

        /// <summary>"01-12-2026" — dates in titles read the way the app shows them.</summary>
        public static string Dmy(DateTime d) => d.ToString("dd-MM-yyyy", CultureInfo.InvariantCulture);

        /// <summary>"01-12-2026 to 14-12-2026", or the one date when both are the same day.</summary>
        public static string Period(DateTime from, DateTime to) =>
            from.Date == to.Date ? Dmy(from) : Dmy(from) + " to " + Dmy(to);
    }

    public sealed record DrillColumn(string Field, string Header, string Type = "text", bool Sum = false);

    public sealed record DrillSummary(string Label, object? Value, string Type);
}
