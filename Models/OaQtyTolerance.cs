using Microsoft.EntityFrameworkCore;

namespace EMSAPI.Models
{
    /// <summary>
    /// SQL 90 — order quantity tolerance. A customer order line may be supplied
    /// above or below its quantity by the part's Part Master "Extra / Short
    /// Allowed (%)" (PartMaster.ExcessPct):
    ///   Max = qty × (1 + % / 100)   packing / proforma / invoice stop here
    ///   Min = qty × (1 − % / 100)   planning, the OA Status Report and the sales
    ///                               dashboard count the line as complete here
    /// rounded to 3 decimals — the same rule as dbo.FN_QtyAllowMax / Min and
    /// the job card cap. 0 % = exactly the order quantity.
    /// Packing / proforma / invoice keep offering a line until its full order
    /// qty is done (Pending) — the % only raises their upper limit.
    /// </summary>
    public static class OaQtyTolerance
    {
        public static decimal Max(decimal qty, decimal pct) =>
            pct <= 0 ? qty : Math.Round(qty * (1 + pct / 100m), 3, MidpointRounding.AwayFromZero);

        public static decimal Min(decimal qty, decimal pct) =>
            pct <= 0 ? qty : pct >= 100 ? 0m : Math.Round(qty * (1 - pct / 100m), 3, MidpointRounding.AwayFromZero);

        /// <summary>What a line may still take: Max − done, never negative.</summary>
        public static decimal Cap(decimal qty, decimal pct, decimal done) =>
            Math.Max(0m, Max(qty, pct) - done);

        /// <summary>
        /// Order qty still pending: qty − done, never negative. Lines with a
        /// pending qty are the ones offered for a new packing slip / proforma /
        /// invoice, so a short-supplied line stays open until its full qty.
        /// </summary>
        public static decimal Pending(decimal qty, decimal done) =>
            Math.Max(0m, qty - done);

        public static double Min(double qty, double pct) => (double)Min((decimal)qty, (decimal)pct);

        /// <summary>Extra / Short Allowed % of each part (missing part = 0).</summary>
        public static async Task<Dictionary<int, decimal>> PctByPartAsync(EMSContext db, IEnumerable<int> partNos)
        {
            var ids = partNos.Distinct().ToList();
            if (ids.Count == 0) return new();
            return await db.PartMaster
                .AsNoTracking()
                .Where(p => ids.Contains(p.MTransNo))
                .Select(p => new { p.MTransNo, Pct = p.ExcessPct ?? 0m })
                .ToDictionaryAsync(p => p.MTransNo, p => p.Pct);
        }
    }
}
