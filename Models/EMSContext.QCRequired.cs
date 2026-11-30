using Microsoft.Data.SqlClient;

namespace EMSAPI.Models
{
    /// <summary>
    /// SQL 85 — Quality Inspection Required on Part Master, and its effect on
    /// GRNs: a no-QC line is accepted when saved, and a confirmed GRN of no-QC
    /// parts only is marked inspected by itself.
    /// </summary>
    public partial class EMSContext
    {
        public Task<(int ID, string Message)> CallPartMasterQCSP(int mTransNo, string? qcRequired, int userNo, int subscID) =>
            CallPlanFieldsSP("SP_PartMasterQC",
                PfInt("@MTransNo", mTransNo),
                PfStr("@QCRequired", qcRequired, 1),
                PfInt("@UserNo", userNo),
                PfInt("@SubscID", subscID));

        /// <summary>Applies the part flags to a not-yet-inspected GRN; auto-passes a confirmed all-no-QC GRN.</summary>
        public Task<(int ID, string Message)> CallGRNNoQcApplySP(int mTransNo, int userNo, int subscID) =>
            CallPlanFieldsSP("SP_GRNNoQcApply",
                PfInt("@MTransNo", mTransNo),
                PfInt("@UserNo", userNo),
                PfInt("@SubscID", subscID));

        /// <summary>Takes an auto-passed ("QC not required") GRN back to not inspected.</summary>
        public Task<(int ID, string Message)> CallGRNNoQcRevertSP(int mTransNo, int userNo, int subscID) =>
            CallPlanFieldsSP("SP_GRNNoQcRevert",
                PfInt("@MTransNo", mTransNo),
                PfInt("@UserNo", userNo),
                PfInt("@SubscID", subscID));
    }
}
