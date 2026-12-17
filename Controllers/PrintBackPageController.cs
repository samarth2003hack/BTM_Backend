using EMSAPI.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.SqlClient;
using System.Data;
using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace EMSAPI.Controllers
{
    /// <summary>
    /// Print Back Page (SQL/93_PrintBackPage.sql): one page of user-defined
    /// text per module (e.g. Terms and Conditions), printed after that
    /// module's documents.
    ///   GetList      every back page of the subscription (Masters page grid)
    ///   GetData      one back page with its sections (Masters page modal)
    ///   GetForPrint  the back page a print adds — nothing when the module has
    ///                none or its Show on Print is No
    ///   SaveData     saves a module's whole back page (SP_PrintBackPage)
    ///   DeleteData   soft-deletes it
    /// A section's body is a small HTML subset (b, i, u, br, p, div, ul, ol,
    /// li). Everything else — tags, attributes, scripts — is stripped here
    /// before it is saved, and the print pages rebuild it node by node too.
    /// </summary>
    [Route("api/[controller]")]
    public class PrintBackPageController : EmsControllerBase
    {
        private readonly EMSContext db;

        public PrintBackPageController(EMSContext context) => db = context;

        /// <summary>The modules a back page can be set up for (code → name).</summary>
        public static readonly IReadOnlyDictionary<string, string> Modules = new Dictionary<string, string>
        {
            ["PO"] = "Purchase Order",
            ["QTN"] = "Quotation",
            ["OA"] = "Order Acceptance",
            ["PROFORMA"] = "Proforma Invoice",
            ["INVOICE"] = "Sales Invoice",
            ["PACKSLIP"] = "Packing Slip",
            ["DC"] = "Delivery Challan (Job Work)",
            ["RGP"] = "Returnable Gate Pass",
        };

        private const int MaxSections = 200;
        private const int MaxBodyLength = 20000;

        private static SqlParameter Int(string name, int value) =>
            new(name, SqlDbType.Int) { Value = value };

        private static SqlParameter Str(string name, string value, int size) =>
            new(name, SqlDbType.VarChar, size) { Value = value };

        private static string Text(Dictionary<string, object?> r, string key) =>
            r.TryGetValue(key, out var v) && v != null ? Convert.ToString(v)?.Trim() ?? "" : "";

        // ── Body cleaning ───────────────────────────────────────────────
        private static readonly HashSet<string> AllowedTags = new(StringComparer.OrdinalIgnoreCase)
            { "b", "strong", "i", "em", "u", "br", "p", "div", "ul", "ol", "li" };

        private static readonly Regex Comments = new(@"<!--.*?-->", RegexOptions.Singleline | RegexOptions.Compiled);
        private static readonly Regex DropWhole = new(
            @"<\s*(script|style|iframe|object|embed|template|svg|math|head|title|xml)\b.*?<\s*/\s*\1\s*>",
            RegexOptions.Singleline | RegexOptions.IgnoreCase | RegexOptions.Compiled);
        private static readonly Regex AnyTag = new(@"<(/?)([a-zA-Z][a-zA-Z0-9:-]*)\b[^<>]*>",
            RegexOptions.Singleline | RegexOptions.Compiled);
        private static readonly Regex StrayLt = new(@"<(?!/?(?:b|i|u|br|p|div|ul|ol|li)>)",
            RegexOptions.Compiled);
        private static readonly Regex Tags = new(@"<[^>]*>", RegexOptions.Compiled);

        /// <summary>
        /// Keeps only the allowed tags, without any attribute (strong → b,
        /// em → i), and drops scripts, styles and comments whole. A body with
        /// no text left is returned empty.
        /// </summary>
        internal static string CleanBody(string? html)
        {
            if (string.IsNullOrWhiteSpace(html)) return "";
            var s = Comments.Replace(html, "");
            s = DropWhole.Replace(s, "");
            s = AnyTag.Replace(s, m =>
            {
                var tag = m.Groups[2].Value.ToLowerInvariant();
                if (!AllowedTags.Contains(tag)) return "";
                if (tag == "strong") tag = "b";
                if (tag == "em") tag = "i";
                if (tag == "br") return "<br>";
                return "<" + m.Groups[1].Value + tag + ">";
            });
            // Any '<' that is not one of the tags kept above is text.
            s = StrayLt.Replace(s, "&lt;").Trim();
            var text = WebUtility.HtmlDecode(Tags.Replace(s, "")).Replace(' ', ' ').Trim();
            return text.Length == 0 ? "" : s;
        }

        private static string CleanText(string? value, int max)
        {
            var s = (value ?? "").Replace("\r", " ").Replace("\n", " ").Trim();
            return s.Length > max ? s[..max] : s;
        }

        // ── READ ────────────────────────────────────────────────────────

        [HttpGet("GetList/{subscID}")]
        public async Task<IActionResult> GetList(int subscID)
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var rows = await db.PmQueryRowsAsync(@"
                    SELECT h.MTransNo AS mTransNo, h.ModuleCode AS moduleCode, h.PageTitle AS pageTitle,
                           h.NumberSections AS numberSections, h.PrintSize AS printSize, h.ShowOnPrint AS showOnPrint,
                           (SELECT COUNT(*) FROM dbo.PrintBackPageDtl d WHERE d.MTransNo = h.MTransNo) AS sectionCount,
                           ISNULL(h.ModifiedOn, h.CreatedOn) AS lastChanged
                      FROM dbo.PrintBackPage h
                     WHERE h.SubscID = @S AND h.DeleteStatus = 'N'
                     ORDER BY h.ModuleCode",
                    Int("@S", subscID));
                foreach (var r in rows)
                    r["moduleName"] = Modules.TryGetValue(Text(r, "moduleCode"), out var n) ? n : Text(r, "moduleCode");
                return OkResult(rows, rows.Count > 0 ? "Data found." : "No records found.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpGet("GetData/{id}/{subscID}")]
        public async Task<IActionResult> GetData(int id, int subscID)
        {
            if (id <= 0) return BadRequestResult("Invalid MTransNo.");
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            try
            {
                var page = await LoadPage("h.MTransNo = @Id", Int("@Id", id), subscID);
                return page == null ? NotFoundResult("Back page not found.") : OkResult(page);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        /// <summary>
        /// The back page a print of <paramref name="module"/> adds. Empty
        /// (data null) when the module has none or it is not to be printed —
        /// the print then goes out exactly as before.
        /// </summary>
        [HttpGet("GetForPrint/{subscID}")]
        public async Task<IActionResult> GetForPrint(int subscID, [FromQuery] string module = "")
        {
            if (subscID <= 0) return BadRequestResult("Invalid Subscription.");
            var code = (module ?? "").Trim().ToUpperInvariant();
            if (!Modules.ContainsKey(code)) return BadRequestResult("Unknown module.");
            try
            {
                var page = await LoadPage("h.ModuleCode = @M AND h.ShowOnPrint = 'Y'", Str("@M", code, 20), subscID);
                return OkResult(page, page != null ? "Data found." : "No back page.");
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        private async Task<object?> LoadPage(string where, SqlParameter key, int subscID)
        {
            var head = (await db.PmQueryRowsAsync($@"
                SELECT TOP (1) h.MTransNo AS mTransNo, h.ModuleCode AS moduleCode, h.PageTitle AS pageTitle,
                       h.NumberSections AS numberSections, h.PrintSize AS printSize, h.ShowOnPrint AS showOnPrint
                  FROM dbo.PrintBackPage h
                 WHERE h.SubscID = @S AND h.DeleteStatus = 'N' AND {where}",
                Int("@S", subscID), key)).FirstOrDefault();
            if (head == null) return null;

            var id = Convert.ToInt32(head["mTransNo"]);
            var sections = await db.PmQueryRowsAsync(@"
                SELECT SlNo AS slNo, ISNULL(Heading, N'') AS heading, ISNULL(Body, N'') AS body
                  FROM dbo.PrintBackPageDtl WHERE MTransNo = @Id AND SubscID = @S ORDER BY SlNo",
                Int("@Id", id), Int("@S", subscID));

            var code = Text(head, "moduleCode");
            return new
            {
                mTransNo = id,
                moduleCode = code,
                moduleName = Modules.TryGetValue(code, out var n) ? n : code,
                pageTitle = Text(head, "pageTitle"),
                numberSections = Text(head, "numberSections") != "N",
                printSize = string.IsNullOrEmpty(Text(head, "printSize")) ? "NORMAL" : Text(head, "printSize"),
                showOnPrint = Text(head, "showOnPrint") != "N",
                sections,
            };
        }

        // ── WRITE ───────────────────────────────────────────────────────

        [HttpPost("SaveData")]
        public async Task<IActionResult> SaveData([FromBody] PrintBackPageSaveRequest dto)
        {
            if (dto == null) return BadRequestResult("Invalid request.");
            if (dto.SubscID <= 0 || dto.UserNo <= 0) return BadRequestResult("Invalid input parameters.");
            var status = (dto.Status ?? "").Trim();
            if (status != "Insert" && status != "Update") return BadRequestResult("Invalid status.");
            if (status == "Update" && dto.MTransNo <= 0) return BadRequestResult("Invalid MTransNo.");
            var code = (dto.ModuleCode ?? "").Trim().ToUpperInvariant();
            if (!Modules.ContainsKey(code)) return BadRequestResult("Select a valid module.");
            var sections = dto.Sections ?? new();
            if (sections.Count > MaxSections) return BadRequestResult($"A back page can have at most {MaxSections} sections.");

            var cleaned = new List<object>();
            foreach (var s in sections)
            {
                var body = CleanBody(s?.Body);
                if (body.Length > MaxBodyLength)
                    return BadRequestResult("One section's text is too long — split it into more sections.");
                var heading = CleanText(s?.Heading, 200);
                if (heading.Length == 0 && body.Length == 0) continue;
                cleaned.Add(new { heading, body });
            }
            dto.ModuleCode = code;
            dto.PageTitle = CleanText(dto.PageTitle, 150);
            if (dto.PageTitle.Length == 0 && cleaned.Count == 0)
                return BadRequestResult("Enter a page heading or at least one section.");

            try
            {
                var result = await db.CallPrintBackPageSP(dto, status, JsonSerializer.Serialize(cleaned), null, ClientIp);
                return result.ID > 0
                    ? OkResult(new { ID = result.ID }, result.Message)
                    : ConflictResult(string.IsNullOrWhiteSpace(result.Message) ? "The back page could not be saved." : result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }

        [HttpDelete("DeleteData/{id}")]
        public async Task<IActionResult> DeleteData(
            int id,
            [FromQuery] int userNo,
            [FromQuery] int subscID,
            [FromQuery] string reason = "")
        {
            if (id <= 0 || userNo <= 0 || subscID <= 0)
                return BadRequestResult("Invalid input parameters.");
            try
            {
                var dto = new PrintBackPageSaveRequest { MTransNo = id, UserNo = userNo, SubscID = subscID };
                var result = await db.CallPrintBackPageSP(dto, "Delete", "[]",
                    string.IsNullOrWhiteSpace(reason) ? "No reason provided" : CleanText(reason, 250), ClientIp);
                return result.ID > 0
                    ? OkResult(new { ID = result.ID }, result.Message)
                    : ConflictResult(result.Message);
            }
            catch (Exception ex) { return ErrorResult(ex); }
        }
    }
}
