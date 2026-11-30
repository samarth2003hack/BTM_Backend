/* ============================================================================
   85_PartQCRequired.sql  (idempotent)

   Some parts need no quality inspection: they should be in stock as soon as
   the GRN is confirmed, without waiting for Inward Inspection (GRN QC).

   * PartMaster.QCRequired   'Y' (default - every existing part keeps its QC)
                             or 'N' (no inspection).
   * GRNDtl.QCRequired       copy of the part's flag taken when the GRN line is
                             saved, so changing Part Master later does not
                             rewrite received GRNs. NULL on older lines = 'Y'.
   * A 'N' line is accepted in full when saved: AccQty = RecQty, nothing
     rejected / rework / AOD (SP_GRNNoQcApply).
   * A confirmed GRN whose lines are ALL 'N' is marked inspected by itself
     (GRNType 'Q', QC date = GRN date, verified by "QC not required", no
     inspection number). SP_GRNNoQcRevert takes such a GRN back to 'N' when it
     is unlocked or edited.
   * A GRN with both kinds of lines still goes to Inward Inspection for its QC
     lines; its 'N' lines are already accepted and count in stock at once.
   * VW_StoreStock counts a GRN line when the GRN is inspected (Q / C) OR the
     line is 'N'.
   ============================================================================ */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF COL_LENGTH('dbo.PartMaster', 'QCRequired') IS NULL
    ALTER TABLE dbo.PartMaster ADD QCRequired CHAR(1) NOT NULL
        CONSTRAINT DF_PartMaster_QCRequired DEFAULT ('Y') WITH VALUES;
GO
IF OBJECT_ID('dbo.CK_PartMaster_QCRequired', 'C') IS NULL
    ALTER TABLE dbo.PartMaster ADD CONSTRAINT CK_PartMaster_QCRequired CHECK (QCRequired IN ('Y', 'N'));
GO
IF COL_LENGTH('dbo.GRNDtl', 'QCRequired') IS NULL
    ALTER TABLE dbo.GRNDtl ADD QCRequired CHAR(1) NULL;
GO

/* Part Master companion save (same pattern as SP_PartMasterExcess). */
CREATE OR ALTER PROCEDURE dbo.SP_PartMasterQC
    @ID          INT             OUTPUT,
    @MTransNo    INT,
    @QCRequired  CHAR(1),
    @UserNo      INT,
    @SubscID     INT,
    @Message     NVARCHAR(200)   OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @Message = N'';

    IF NOT EXISTS (SELECT 1 FROM dbo.PartMaster
                    WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
    BEGIN SET @Message = N'Part not found.'; RETURN; END

    IF @QCRequired IS NOT NULL AND @QCRequired NOT IN ('Y', 'N')
    BEGIN SET @Message = N'Quality Inspection Required must be Yes or No.'; RETURN; END

    UPDATE dbo.PartMaster
       SET QCRequired = ISNULL(@QCRequired, QCRequired)
     WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';

    SET @ID = @MTransNo;
    SET @Message = N'Quality inspection setting saved.';
END;
GO

/* Applies the part flags to a GRN that is not inspected yet, and marks a
   confirmed GRN of no-QC parts only as inspected. */
CREATE OR ALTER PROCEDURE dbo.SP_GRNNoQcApply
    @ID          INT             OUTPUT,
    @MTransNo    INT,
    @UserNo      INT,
    @SubscID     INT,
    @Message     NVARCHAR(200)   OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @Message = N'';

    DECLARE @GRNType CHAR(1), @Lock CHAR(1), @DocDate DATE;
    SELECT @GRNType = ISNULL(GRNType, 'N'), @Lock = ISNULL(LockStatus, 'N'), @DocDate = CONVERT(DATE, DocDate)
      FROM dbo.GRNMst WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';
    IF @GRNType IS NULL
    BEGIN SET @Message = N'GRN not found.'; RETURN; END

    -- An inspected GRN keeps what the inspection decided.
    IF @GRNType <> 'N'
    BEGIN SET @ID = @MTransNo; SET @Message = N'GRN already inspected.'; RETURN; END

    UPDATE d
       SET d.QCRequired  = ISNULL(p.QCRequired, 'Y'),
           d.AccQty      = CASE WHEN ISNULL(p.QCRequired, 'Y') = 'N' THEN ISNULL(d.RecQty, 0)
                                WHEN d.QCRequired = 'N' THEN 0          -- part now needs QC again
                                ELSE d.AccQty END,
           d.RejQty      = CASE WHEN ISNULL(p.QCRequired, 'Y') = 'N' THEN 0 ELSE d.RejQty END,
           d.RewQty      = CASE WHEN ISNULL(p.QCRequired, 'Y') = 'N' THEN 0 ELSE d.RewQty END,
           d.AODQty      = CASE WHEN ISNULL(p.QCRequired, 'Y') = 'N' THEN 0 ELSE d.AODQty END,
           d.InspRemarks = CASE WHEN ISNULL(p.QCRequired, 'Y') = 'N' THEN 'No quality inspection needed (Part Master)'
                                WHEN d.QCRequired = 'N' THEN NULL
                                ELSE d.InspRemarks END
      FROM dbo.GRNDtl d
      LEFT JOIN dbo.PartMaster p ON p.MTransNo = d.PartNo
     WHERE d.MTransNo = @MTransNo AND d.SubscID = @SubscID AND d.DeleteStatus = 'N';

    -- Every line needs no QC and the GRN is confirmed: it is inspected by itself.
    IF @Lock = 'Y'
       AND EXISTS (SELECT 1 FROM dbo.GRNDtl WHERE MTransNo = @MTransNo AND DeleteStatus = 'N')
       AND NOT EXISTS (SELECT 1 FROM dbo.GRNDtl WHERE MTransNo = @MTransNo AND DeleteStatus = 'N'
                          AND ISNULL(QCRequired, 'Y') <> 'N')
    BEGIN
        UPDATE dbo.GRNMst
           SET GRNType = 'Q', QCDate = @DocDate, QCverifyBy = 'QC not required',
               ModifiedBy = @UserNo, ModifiedOn = SYSDATETIME()
         WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';
        SET @Message = N'No part on this GRN needs quality inspection - it is accepted into stock.';
    END
    ELSE
        SET @Message = N'Quality inspection flags applied.';

    SET @ID = @MTransNo;
END;
GO

/* Takes a GRN that was passed without inspection back to 'not inspected', so
   it can be unlocked or edited. A really inspected GRN is left alone. */
CREATE OR ALTER PROCEDURE dbo.SP_GRNNoQcRevert
    @ID          INT             OUTPUT,
    @MTransNo    INT,
    @UserNo      INT,
    @SubscID     INT,
    @Message     NVARCHAR(200)   OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.GRNMst
       SET GRNType = 'N', QCDate = NULL, QCverifyBy = NULL,
           ModifiedBy = @UserNo, ModifiedOn = SYSDATETIME()
     WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N'
       AND GRNType = 'Q' AND QCverifyBy = 'QC not required' AND NULLIF(LTRIM(RTRIM(ISNULL(InspNo, ''))), '') IS NULL;
    DECLARE @n INT = @@ROWCOUNT;
    SET @ID = @MTransNo;
    SET @Message = CASE WHEN @n > 0 THEN N'GRN taken back from "QC not required".' ELSE N'Nothing to revert.' END;
END;
GO

CREATE OR ALTER VIEW dbo.VW_StoreStock
AS
SELECT  CAST('GRN' AS VARCHAR(10))                 AS TxnType,
        M.MTransNo                                 AS RefTransNo,
        D.TransSlNo                                AS RefTransSlNo,
        M.DocSeries, M.DocYear, M.DocNo, M.DocDate,
        D.PartNo,
        D.GradeNo,
        ISNULL(LTRIM(RTRIM(D.Grade)), '')          AS Grade,
        D.Store, D.Location,
        CAST(ISNULL(D.AccQty, 0) + ISNULL(D.AODQty, 0) AS NUMERIC(14,4)) AS InQty,
        CAST(0 AS NUMERIC(14,4))                   AS OutQty,
        M.SubscID
  FROM  dbo.GRNMst M
  JOIN  dbo.GRNDtl D ON D.MTransNo = M.MTransNo
 WHERE  M.DeleteStatus = 'N' AND D.DeleteStatus = 'N'
   AND  M.LockStatus = 'Y'
   -- SQL 85: a line of a part that needs no quality inspection is accepted when
   -- the GRN is confirmed; other lines wait for the inspection (Q / C).
   AND  (M.GRNType IN ('Q', 'C') OR D.QCRequired = 'N')
UNION ALL
-- SQL 72: approved opening stock (own) - the balance at the start of its As On date
SELECT  'OPENING', M.MTransNo, D.TransSlNo,
        M.DocSeries, M.DocYear, M.DocNo, CAST(M.AsOnDate AS DATETIME),
        D.PartNo, D.GradeNo, ISNULL(LTRIM(RTRIM(D.Grade)), ''),
        D.Store, D.Location,
        CAST(D.Qty AS NUMERIC(14,4)), CAST(0 AS NUMERIC(14,4)),
        M.SubscID
  FROM  dbo.OpeningStockMst M
  JOIN  dbo.OpeningStockDtl D ON D.MTransNo = M.MTransNo
 WHERE  M.DeleteStatus = 'N' AND D.DeleteStatus = 'N'
   AND  M.LockStatus = 'Y' AND M.StockType = 'OWN'
UNION ALL
SELECT  'RETURN', M.MTransNo, D.TransSlNo,
        M.DocSeries, M.DocYear, M.DocNo, M.DocDate,
        D.PartNo, D.GradeNo, ISNULL(LTRIM(RTRIM(D.Grade)), ''),
        D.Store, D.Location,                       -- SQL 80: the bin it was put back in
        CAST(D.RTNQty AS NUMERIC(14,4)), CAST(0 AS NUMERIC(14,4)),
        M.SubscID
  FROM  dbo.StoreReturnsMst M
  JOIN  dbo.StoreReturnsDtl D ON D.MTransNo = M.MTransNo
 WHERE  M.DeleteStatus = 'N' AND D.DeleteStatus = 'N'
   -- SQL 78: only Unused bar goes back to bar stock. End Piece and Scrap
   -- are kept apart (dbo.VW_OffcutStock) and never count as bar.
   AND  ISNULL(NULLIF(LTRIM(RTRIM(D.ReturnType)), ''), 'Unused') = 'Unused'
   -- customer bar coming back from the shop goes to the customer, not to us
   AND  NOT EXISTS (SELECT 1 FROM dbo.StoreIssueDtl si
                     WHERE si.TransSlNo = D.LinkNo AND si.MaterialSource = 'C')
UNION ALL
SELECT  'ISSUE', M.MTransNo, D.TransSlNo,
        M.DocSeries, M.DocYear, M.DocNo, M.DocDate,
        D.PartNo, D.GradeNo, ISNULL(LTRIM(RTRIM(D.Grade)), ''),
        D.Store, D.Location,                       -- SQL 80: the bin it was taken from
        CAST(0 AS NUMERIC(14,4)), CAST(D.Qty AS NUMERIC(14,4)),
        M.SubscID
  FROM  dbo.StoreIssueMst M
  JOIN  dbo.StoreIssueDtl D ON D.MTransNo = M.MTransNo
 WHERE  M.DeleteStatus = 'N' AND D.DeleteStatus = 'N'
   AND  D.MaterialSource <> 'C'                 -- customer bar is not our stock
UNION ALL
SELECT  'SALES', M.MTransNo, D.TransSlNo,
        M.DocSeries, M.DocYear, M.DocNo, M.DocDate,
        D.PartNo, NULL,
        -- SQL 73: the grade of the OA line the invoice line bills, spelt as the
        -- OA (and so the GRN) holds it
        ISNULL(LTRIM(RTRIM(OD.MocCode)), ''),
        NULL, NULL,
        CAST(0 AS NUMERIC(14,4)), CAST(ISNULL(D.Qty, 0) AS NUMERIC(14,4)),
        M.SubscID
  FROM  dbo.STxnMst M
  JOIN  dbo.STxnDtl D ON D.MTransNo = M.MTransNo
  LEFT  JOIN dbo.OADtl OD ON OD.TransSlNo = D.LinkNo
 WHERE  M.DeleteStatus = 'N' AND D.DeleteStatus = 'N'
UNION ALL
-- SQL 73: forgings into stock - the OK qty of each job card inspection
SELECT  'PRODUCTION', I.MTransNo, I.MTransNo,
        CAST(NULL AS CHAR(10)), I.DocYear, I.DocNo, CAST(I.InspDate AS DATETIME),
        J.PartNo, J.GradeNo, ISNULL(LTRIM(RTRIM(J.Grade)), ''),
        NULL, NULL,
        CAST(ISNULL(I.OKQty, 0) AS NUMERIC(14,4)), CAST(0 AS NUMERIC(14,4)),
        I.SubscID
  FROM  dbo.JobCardInspection I
  JOIN  dbo.JobCardMst J ON J.MTransNo = I.JobCardTransNo AND J.DeleteStatus = 'N'
 WHERE  I.DeleteStatus = 'N' AND ISNULL(I.OKQty, 0) > 0;
GO
