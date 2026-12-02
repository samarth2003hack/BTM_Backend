/* ============================================================================
   88_SalesReturnDisposition.sql  (idempotent - safe to run more than once)

   What happens to the goods a customer sends back (Sales > Sales Returns).

   1. Each return line splits its Return Qty into three:
        Stock   good pieces - go back into finished-goods stock
        Rework  pieces to be reworked - held apart ("rework hold"), not stock, not scrap
        Scrap   pieces scrapped - with their weight in kg
      Stock + Rework + Scrap = Return Qty. Rework and Scrap need a reason.
      (SalesReturnDtl.StockQty / ReworkQty / ScrapQty / ScrapKg / ReworkReason /
       ScrapReason, saved by SP_SalesReturnDtlSplit right after SP_SalesReturnDtl.)

   2. Rework Done (Sales > Rework Done): what was done to a rework line -
      process, date, done by, remarks - with the OK and the failed quantity.
      OK pieces go into stock; failed pieces go to scrap with their kg.
      The OK + failed of all entries can never pass the line's Rework Qty.
      (dbo.SalesReturnRework, SP_SalesReturnRework.)

   3. Scrap stock in kg by part + grade: the scrap of returns plus failed
      rework, less what was disposed of (dbo.VW_ReturnScrapStock).

   4. Scrap Disposal (Store > Scrap Disposal): scrap sold in bulk - date,
      buyer, Tally reference and the kg of each part + grade. It cannot pass
      the scrap balance. Billing is done in Tally.
      (dbo.ScrapDisposalMst / ScrapDisposalDtl, SP_ScrapDisposal.)

   5. Order balance: a returned quantity reopens the order line, so the goods
      can be packed and invoiced again (SP_PackingSlipDtl and SP_STxnDtl now
      add the returned quantity back to the balance - dbo.VW_OAReturnedQty).

   6. Finished-goods stock (dbo.VW_StoreStock) gets two receipts:
        SRETURN  the Stock pieces of a return
        REWORK   the OK pieces of a rework entry

   Rules kept:
     * No GRN and no inspection step.
     * Credit notes stay in Tally: the return's values (rate, GST, totals,
       credit-note screens) are not touched.
     * Purchase / GRN behaviour is not touched.
     * A return line saved before this script has no split (all three 0): it
       moves no stock and reopens no order, exactly as before.

   SP_STxnDtl, SP_PackingSlipDtl and VW_StoreStock are patched in place: the
   script reads the text already on this database and adds only its own lines,
   so any local change in them is kept. A PRINT says WARNING if a patch could
   not find its place - send that output back.

   Also adds the four new pages to the menu, with full access ('A') on every
   access template that holds grants, like every new page.
   Run it BEFORE the new API is deployed.
   ============================================================================ */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------------------------------------------------------------------------
   1. The split on the return line
   --------------------------------------------------------------------------- */
IF COL_LENGTH('dbo.SalesReturnDtl', 'StockQty') IS NULL
    ALTER TABLE dbo.SalesReturnDtl ADD StockQty NUMERIC(14, 4) NULL;
IF COL_LENGTH('dbo.SalesReturnDtl', 'ReworkQty') IS NULL
    ALTER TABLE dbo.SalesReturnDtl ADD ReworkQty NUMERIC(14, 4) NULL;
IF COL_LENGTH('dbo.SalesReturnDtl', 'ScrapQty') IS NULL
    ALTER TABLE dbo.SalesReturnDtl ADD ScrapQty NUMERIC(14, 4) NULL;
IF COL_LENGTH('dbo.SalesReturnDtl', 'ScrapKg') IS NULL
    ALTER TABLE dbo.SalesReturnDtl ADD ScrapKg NUMERIC(14, 3) NULL;
IF COL_LENGTH('dbo.SalesReturnDtl', 'ReworkReason') IS NULL
    ALTER TABLE dbo.SalesReturnDtl ADD ReworkReason VARCHAR(250) NULL;
IF COL_LENGTH('dbo.SalesReturnDtl', 'ScrapReason') IS NULL
    ALTER TABLE dbo.SalesReturnDtl ADD ScrapReason VARCHAR(250) NULL;
GO

/* ---------------------------------------------------------------------------
   2. Rework Done entries
   --------------------------------------------------------------------------- */
IF OBJECT_ID('dbo.SalesReturnRework', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.SalesReturnRework
    (
        MTransNo      INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_SalesReturnRework PRIMARY KEY,
        DocYear       CHAR(4)        NOT NULL,             -- FN_FYCode of DoneDate, e.g. 2627
        DocNo         INT            NOT NULL,
        ReturnDtlNo   INT            NOT NULL,             -- SalesReturnDtl.TransSlNo
        ReturnMstNo   INT            NOT NULL,             -- SalesReturnMst.MTransNo
        DoneDate      DATE           NOT NULL,
        Process       VARCHAR(100)   NOT NULL,
        DoneBy        VARCHAR(100)   NOT NULL,
        OKQty         NUMERIC(14, 4) NOT NULL CONSTRAINT DF_SalesReturnRework_OKQty DEFAULT (0),
        FailedQty     NUMERIC(14, 4) NOT NULL CONSTRAINT DF_SalesReturnRework_FailedQty DEFAULT (0),
        FailedKg      NUMERIC(14, 3) NOT NULL CONSTRAINT DF_SalesReturnRework_FailedKg DEFAULT (0),
        Remarks       VARCHAR(250)   NULL,
        SystemIP      VARCHAR(50)    NULL,
        CreatedBy     INT            NULL,
        CreatedOn     DATETIME2      NULL,
        ModifiedBy    INT            NULL,
        ModifiedOn    DATETIME2      NULL,
        DeleteStatus  CHAR(1)        NOT NULL CONSTRAINT DF_SalesReturnRework_DeleteStatus DEFAULT ('N'),
        DeleteReason  VARCHAR(250)   NULL,
        SubscID       INT            NOT NULL
    );
    CREATE INDEX IX_SalesReturnRework_Line ON dbo.SalesReturnRework (ReturnDtlNo) INCLUDE (OKQty, FailedQty, FailedKg, DeleteStatus);
END
GO

/* ---------------------------------------------------------------------------
   3. Scrap Disposal
   --------------------------------------------------------------------------- */
IF OBJECT_ID('dbo.ScrapDisposalMst', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.ScrapDisposalMst
    (
        MTransNo      INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_ScrapDisposalMst PRIMARY KEY,
        DocYear       CHAR(4)        NOT NULL,
        DocNo         INT            NOT NULL,
        DocDate       DATE           NOT NULL,
        BuyerName     VARCHAR(150)   NOT NULL,
        TallyRef      VARCHAR(50)    NULL,
        TotalKg       NUMERIC(14, 3) NOT NULL CONSTRAINT DF_ScrapDisposalMst_TotalKg DEFAULT (0),
        Remarks       VARCHAR(250)   NULL,
        SystemIP      VARCHAR(50)    NULL,
        CreatedBy     INT            NULL,
        CreatedOn     DATETIME2      NULL,
        ModifiedBy    INT            NULL,
        ModifiedOn    DATETIME2      NULL,
        DeleteStatus  CHAR(1)        NOT NULL CONSTRAINT DF_ScrapDisposalMst_DeleteStatus DEFAULT ('N'),
        DeleteReason  VARCHAR(250)   NULL,
        SubscID       INT            NOT NULL
    );
END
GO
IF OBJECT_ID('dbo.ScrapDisposalDtl', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.ScrapDisposalDtl
    (
        TransSlNo     INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_ScrapDisposalDtl PRIMARY KEY,
        MTransNo      INT            NOT NULL,
        SlNo          INT            NOT NULL,
        PartNo        INT            NOT NULL,
        Grade         VARCHAR(100)   NOT NULL CONSTRAINT DF_ScrapDisposalDtl_Grade DEFAULT (''),
        Kg            NUMERIC(14, 3) NOT NULL,
        DeleteStatus  CHAR(1)        NOT NULL CONSTRAINT DF_ScrapDisposalDtl_DeleteStatus DEFAULT ('N'),
        DeleteReason  VARCHAR(250)   NULL,
        SubscID       INT            NOT NULL
    );
    CREATE INDEX IX_ScrapDisposalDtl_Mst ON dbo.ScrapDisposalDtl (MTransNo);
END
GO

/* ---------------------------------------------------------------------------
   4. Views
   --------------------------------------------------------------------------- */
-- Every live return line that has a split (the only lines that move anything),
-- with its note, invoice, order line and grade (the OA line's MOC, as the
-- SALES rows of VW_StoreStock spell it).
CREATE OR ALTER VIEW dbo.VW_SalesReturnLine
AS
SELECT  r.TransSlNo, r.MTransNo,
        m.DocSeries, m.DocYear, m.DocNo, m.DocDate,
        m.VendorNo, m.VendorName,
        m.TargetTransNo AS InvTransNo, m.TargetDocYear AS InvDocYear, m.TargetDocNo AS InvDocNo,
        r.LinkNo        AS InvDtlNo,
        s.LinkNo        AS OATransSlNo,
        r.PartNo, r.PartCode, r.Description,
        LTRIM(RTRIM(ISNULL(od.MocCode, ''))) AS Grade,
        ISNULL(r.ReturnQty, 0)  AS ReturnQty,
        ISNULL(r.StockQty, 0)   AS StockQty,
        ISNULL(r.ReworkQty, 0)  AS ReworkQty,
        ISNULL(r.ScrapQty, 0)   AS ScrapQty,
        ISNULL(r.ScrapKg, 0)    AS ScrapKg,
        ISNULL(r.ReworkReason, '') AS ReworkReason,
        ISNULL(r.ScrapReason, '')  AS ScrapReason,
        m.SubscID
  FROM  dbo.SalesReturnDtl r
  JOIN  dbo.SalesReturnMst m ON m.MTransNo = r.MTransNo AND ISNULL(m.DeleteStatus, 'N') = 'N'
  LEFT  JOIN dbo.STxnDtl s   ON s.TransSlNo = r.LinkNo
  LEFT  JOIN dbo.OADtl od    ON od.TransSlNo = s.LinkNo
 WHERE  ISNULL(r.DeleteStatus, 'N') = 'N'
   AND  ISNULL(r.StockQty, 0) + ISNULL(r.ReworkQty, 0) + ISNULL(r.ScrapQty, 0) > 0;
GO

-- Rework hold: each rework line, what is done on it and what is still held.
CREATE OR ALTER VIEW dbo.VW_ReturnReworkHold
AS
SELECT  l.TransSlNo, l.MTransNo, l.DocSeries, l.DocYear, l.DocNo, l.DocDate,
        l.VendorNo, l.VendorName, l.InvTransNo, l.InvDocYear, l.InvDocNo, l.OATransSlNo,
        l.PartNo, l.PartCode, l.Description, l.Grade,
        l.ReturnQty, l.ReworkQty, l.ReworkReason,
        ISNULL(w.OKQty, 0)     AS OKQty,
        ISNULL(w.FailedQty, 0) AS FailedQty,
        ISNULL(w.FailedKg, 0)  AS FailedKg,
        ISNULL(w.Entries, 0)   AS Entries,
        w.LastDoneDate,
        l.ReworkQty - ISNULL(w.OKQty, 0) - ISNULL(w.FailedQty, 0) AS BalanceQty,
        l.SubscID
  FROM  dbo.VW_SalesReturnLine l
  OUTER APPLY (SELECT SUM(x.OKQty) AS OKQty, SUM(x.FailedQty) AS FailedQty, SUM(x.FailedKg) AS FailedKg,
                      COUNT(*) AS Entries, MAX(x.DoneDate) AS LastDoneDate
                 FROM dbo.SalesReturnRework x
                WHERE x.ReturnDtlNo = l.TransSlNo AND x.DeleteStatus = 'N') w
 WHERE  l.ReworkQty > 0;
GO

-- Scrap kg ledger by part + grade: in = scrap of returns and failed rework,
-- out = disposals. Balance = SUM(InKg - OutKg).
CREATE OR ALTER VIEW dbo.VW_ReturnScrapStock
AS
SELECT  CAST('RETURN' AS VARCHAR(10)) AS TxnType,
        l.MTransNo AS RefTransNo, l.TransSlNo AS RefTransSlNo,
        CAST(l.DocYear AS VARCHAR(10)) AS DocYear, l.DocNo, CAST(l.DocDate AS DATE) AS DocDate,
        l.PartNo, l.Grade,
        l.ScrapQty AS Qty,
        CAST(l.ScrapKg AS NUMERIC(14, 3)) AS InKg, CAST(0 AS NUMERIC(14, 3)) AS OutKg,
        CAST(l.VendorName AS VARCHAR(250)) AS Party,
        CAST(l.ScrapReason AS VARCHAR(250)) AS Reason,
        l.SubscID
  FROM  dbo.VW_SalesReturnLine l
 WHERE  l.ScrapQty > 0
UNION ALL
SELECT  'REWORK', w.MTransNo, w.ReturnDtlNo,
        CAST(w.DocYear AS VARCHAR(10)), w.DocNo, w.DoneDate,
        l.PartNo, l.Grade,
        w.FailedQty,
        w.FailedKg, CAST(0 AS NUMERIC(14, 3)),
        CAST(l.VendorName AS VARCHAR(250)),
        CAST(CONCAT('Rework failed - ', w.Process) AS VARCHAR(250)),
        w.SubscID
  FROM  dbo.SalesReturnRework w
  JOIN  dbo.VW_SalesReturnLine l ON l.TransSlNo = w.ReturnDtlNo
 WHERE  w.DeleteStatus = 'N' AND w.FailedQty > 0
UNION ALL
SELECT  'DISPOSAL', m.MTransNo, d.TransSlNo,
        CAST(m.DocYear AS VARCHAR(10)), m.DocNo, m.DocDate,
        d.PartNo, LTRIM(RTRIM(d.Grade)),
        CAST(0 AS NUMERIC(14, 4)),
        CAST(0 AS NUMERIC(14, 3)), d.Kg,
        CAST(m.BuyerName AS VARCHAR(250)),
        CAST(CONCAT('Sold', ISNULL(' - Tally ' + NULLIF(LTRIM(RTRIM(m.TallyRef)), ''), '')) AS VARCHAR(250)),
        m.SubscID
  FROM  dbo.ScrapDisposalMst m
  JOIN  dbo.ScrapDisposalDtl d ON d.MTransNo = m.MTransNo AND d.DeleteStatus = 'N'
 WHERE  m.DeleteStatus = 'N';
GO

-- What came back against each order line (OADtl.TransSlNo the invoice line
-- billed): ReturnQty reopens the order; LostQty (scrap + failed rework) is
-- what has to be forged again.
CREATE OR ALTER VIEW dbo.VW_OAReturnedQty
AS
SELECT  l.OATransSlNo,
        om.DocSeries AS OADocSeries, om.DocYear AS OADocYear, om.DocNo AS OADocNo, od.SlNo AS OASlNo,
        SUM(l.ReturnQty) AS ReturnQty,
        SUM(l.ScrapQty + ISNULL(w.FailedQty, 0)) AS LostQty,
        l.SubscID
  FROM  dbo.VW_SalesReturnLine l
  JOIN  dbo.OADtl od ON od.TransSlNo = l.OATransSlNo
  JOIN  dbo.OAMst om ON om.MTransNo = od.MTransNo
  OUTER APPLY (SELECT SUM(x.FailedQty) AS FailedQty FROM dbo.SalesReturnRework x
                WHERE x.ReturnDtlNo = l.TransSlNo AND x.DeleteStatus = 'N') w
 GROUP  BY l.OATransSlNo, om.DocSeries, om.DocYear, om.DocNo, od.SlNo, l.SubscID;
GO

-- Returned qty of one order line, matched the way SP_STxnDtl matches what was
-- billed (series / year / number / Sl No, so every OA revision counts).
CREATE OR ALTER FUNCTION dbo.FN_OAReturnedQty
    (@SubscID INT, @Series VARCHAR(20), @Year INT, @No INT, @SlNo NUMERIC(12, 2))
RETURNS NUMERIC(14, 4)
AS
BEGIN
    RETURN ISNULL((SELECT SUM(v.ReturnQty) FROM dbo.VW_OAReturnedQty v
                    WHERE v.SubscID = @SubscID AND v.OADocSeries = @Series AND v.OADocYear = @Year
                      AND v.OADocNo = @No AND v.OASlNo = @SlNo), 0);
END
GO

-- The first part + grade whose scrap balance is below zero (none = all good).
CREATE OR ALTER FUNCTION dbo.FN_ReturnScrapShort (@SubscID INT)
RETURNS TABLE
AS
RETURN
    SELECT TOP (1) s.PartNo, s.Grade, SUM(s.InKg - s.OutKg) AS BalanceKg
      FROM dbo.VW_ReturnScrapStock s
     WHERE s.SubscID = @SubscID
     GROUP BY s.PartNo, s.Grade
    HAVING SUM(s.InKg - s.OutKg) < -0.0005;
GO

/* ---------------------------------------------------------------------------
   5. Procedures
   --------------------------------------------------------------------------- */
-- The split of one return line. Called right after SP_SalesReturnDtl, in the
-- same transaction. ID 0 = refused, Message says why.
CREATE OR ALTER PROCEDURE dbo.SP_SalesReturnDtlSplit
    @ID           INT OUTPUT,
    @TransSlNo    INT,
    @StockQty     NUMERIC(14, 4),
    @ReworkQty    NUMERIC(14, 4),
    @ScrapQty     NUMERIC(14, 4),
    @ScrapKg      NUMERIC(14, 3),
    @ReworkReason VARCHAR(250),
    @ScrapReason  VARCHAR(250),
    @UserNo       INT,
    @SubscID      INT,
    @Message      NVARCHAR(200) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @StockQty  = ISNULL(@StockQty, 0);
    SET @ReworkQty = ISNULL(@ReworkQty, 0);
    SET @ScrapQty  = ISNULL(@ScrapQty, 0);
    SET @ScrapKg   = ISNULL(@ScrapKg, 0);
    SET @ReworkReason = NULLIF(LTRIM(RTRIM(ISNULL(@ReworkReason, ''))), '');
    SET @ScrapReason  = NULLIF(LTRIM(RTRIM(ISNULL(@ScrapReason, ''))), '');

    DECLARE @ReturnQty NUMERIC(14, 4), @Part VARCHAR(60), @Done NUMERIC(14, 4);
    SELECT @ReturnQty = ISNULL(r.ReturnQty, 0), @Part = ISNULL(NULLIF(LTRIM(RTRIM(r.PartCode)), ''), 'line ' + CONVERT(VARCHAR(12), r.TransSlNo))
      FROM dbo.SalesReturnDtl r
      JOIN dbo.SalesReturnMst m ON m.MTransNo = r.MTransNo AND ISNULL(m.DeleteStatus, 'N') = 'N'
     WHERE r.TransSlNo = @TransSlNo AND ISNULL(r.DeleteStatus, 'N') = 'N' AND m.SubscID = @SubscID;

    IF @ReturnQty IS NULL
    BEGIN SET @Message = 'Return line not found.'; RETURN; END
    IF @StockQty < 0 OR @ReworkQty < 0 OR @ScrapQty < 0 OR @ScrapKg < 0
    BEGIN SET @Message = @Part + ': Stock, Rework, Scrap and Scrap Kg cannot be negative.'; RETURN; END
    IF ABS(@StockQty + @ReworkQty + @ScrapQty - @ReturnQty) > 0.0001
    BEGIN
        SET @Message = @Part + ': Stock + Rework + Scrap ('
                     + CONVERT(VARCHAR(30), CONVERT(NUMERIC(14, 2), @StockQty + @ReworkQty + @ScrapQty))
                     + ') must equal the Return Qty (' + CONVERT(VARCHAR(30), CONVERT(NUMERIC(14, 2), @ReturnQty)) + ').';
        RETURN;
    END
    IF @ReworkQty > 0 AND @ReworkReason IS NULL
    BEGIN SET @Message = @Part + ': enter the reason for Rework.'; RETURN; END
    IF @ScrapQty > 0 AND @ScrapReason IS NULL
    BEGIN SET @Message = @Part + ': enter the reason for Scrap.'; RETURN; END
    IF @ScrapQty > 0 AND @ScrapKg <= 0
    BEGIN SET @Message = @Part + ': enter the Scrap weight in kg.'; RETURN; END
    IF @ScrapQty = 0 AND @ScrapKg > 0
    BEGIN SET @Message = @Part + ': Scrap Kg needs a Scrap Qty.'; RETURN; END

    SELECT @Done = ISNULL(SUM(OKQty + FailedQty), 0)
      FROM dbo.SalesReturnRework WHERE ReturnDtlNo = @TransSlNo AND DeleteStatus = 'N';
    IF @ReworkQty < @Done
    BEGIN
        SET @Message = @Part + ': Rework Qty cannot be less than the '
                     + CONVERT(VARCHAR(30), CONVERT(NUMERIC(14, 2), @Done)) + ' already reworked.';
        RETURN;
    END

    -- Less scrap kg than before must not leave less than what was already sold.
    -- (Checked before the write: this runs inside the caller's transaction and
    -- never rolls it back itself.)
    DECLARE @OldKg NUMERIC(14, 3), @PartNo INT, @Grade VARCHAR(100), @Bal NUMERIC(14, 3);
    SELECT @OldKg = CASE WHEN ISNULL(r.StockQty, 0) + ISNULL(r.ReworkQty, 0) + ISNULL(r.ScrapQty, 0) > 0
                         THEN ISNULL(r.ScrapKg, 0) ELSE 0 END,
           @PartNo = r.PartNo, @Grade = LTRIM(RTRIM(ISNULL(od.MocCode, '')))
      FROM dbo.SalesReturnDtl r
      LEFT JOIN dbo.STxnDtl s ON s.TransSlNo = r.LinkNo
      LEFT JOIN dbo.OADtl od  ON od.TransSlNo = s.LinkNo
     WHERE r.TransSlNo = @TransSlNo;
    IF @ScrapKg < @OldKg
    BEGIN
        SELECT @Bal = ISNULL(SUM(InKg - OutKg), 0) FROM dbo.VW_ReturnScrapStock
         WHERE SubscID = @SubscID AND PartNo = @PartNo AND Grade = @Grade;
        IF @Bal - @OldKg + @ScrapKg < -0.0005
        BEGIN
            SET @Message = @Part + ': ' + CONVERT(VARCHAR(30), @OldKg - @Bal)
                         + ' kg of this scrap is already sold on a Scrap Disposal; Scrap Kg cannot go below that.';
            RETURN;
        END
    END

    UPDATE dbo.SalesReturnDtl
       SET StockQty = @StockQty, ReworkQty = @ReworkQty, ScrapQty = @ScrapQty, ScrapKg = @ScrapKg,
           ReworkReason = CASE WHEN @ReworkQty > 0 THEN @ReworkReason END,
           ScrapReason  = CASE WHEN @ScrapQty  > 0 THEN @ScrapReason  END,
           ModifiedBy = ISNULL(@UserNo, ModifiedBy), ModifiedOn = GETDATE()
     WHERE TransSlNo = @TransSlNo;

    SET @ID = @TransSlNo;
    SET @Message = 'Split saved.';
END
GO

-- Rework Done entry: Insert / Update / Delete.
CREATE OR ALTER PROCEDURE dbo.SP_SalesReturnRework
    @ID           INT OUTPUT,
    @MTransNo     INT,
    @ReturnDtlNo  INT,
    @DoneDate     DATE,
    @Process      VARCHAR(100),
    @DoneBy       VARCHAR(100),
    @OKQty        NUMERIC(14, 4),
    @FailedQty    NUMERIC(14, 4),
    @FailedKg     NUMERIC(14, 3),
    @Remarks      VARCHAR(250),
    @DeleteReason VARCHAR(250),
    @SystemIP     VARCHAR(50),
    @UserNo       INT,
    @SubscID      INT,
    @Status       VARCHAR(20),
    @Message      NVARCHAR(200) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @OKQty     = ISNULL(@OKQty, 0);
    SET @FailedQty = ISNULL(@FailedQty, 0);
    SET @FailedKg  = ISNULL(@FailedKg, 0);
    SET @Process   = LTRIM(RTRIM(ISNULL(@Process, '')));
    SET @DoneBy    = LTRIM(RTRIM(ISNULL(@DoneBy, '')));

    IF @Status IN ('Update', 'Delete')
       AND NOT EXISTS (SELECT 1 FROM dbo.SalesReturnRework
                        WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
    BEGIN SET @Message = 'Rework entry not found.'; RETURN; END

    IF @Status = 'Update'   -- the line of an entry never changes
        SELECT @ReturnDtlNo = ReturnDtlNo FROM dbo.SalesReturnRework WHERE MTransNo = @MTransNo;

    IF @Status IN ('Insert', 'Update')
    BEGIN
        DECLARE @ReworkQty NUMERIC(14, 4), @ReturnDate DATE, @Done NUMERIC(14, 4);
        SELECT @ReworkQty = l.ReworkQty, @ReturnDate = CAST(l.DocDate AS DATE)
          FROM dbo.VW_SalesReturnLine l
         WHERE l.TransSlNo = @ReturnDtlNo AND l.SubscID = @SubscID;

        IF @ReworkQty IS NULL OR @ReworkQty <= 0
        BEGIN SET @Message = 'This return line has no Rework quantity.'; RETURN; END
        IF @DoneDate IS NULL
        BEGIN SET @Message = 'Done Date is required.'; RETURN; END
        IF @DoneDate < @ReturnDate
        BEGIN SET @Message = 'Done Date cannot be before the return date (' + CONVERT(CHAR(10), @ReturnDate, 105) + ').'; RETURN; END
        IF @DoneDate > CAST(GETDATE() AS DATE)
        BEGIN SET @Message = 'Done Date cannot be in the future.'; RETURN; END
        IF @Process = ''
        BEGIN SET @Message = 'Process is required.'; RETURN; END
        IF @DoneBy = ''
        BEGIN SET @Message = 'Done By is required.'; RETURN; END
        IF @OKQty < 0 OR @FailedQty < 0 OR @FailedKg < 0
        BEGIN SET @Message = 'Quantities cannot be negative.'; RETURN; END
        IF @OKQty + @FailedQty <= 0
        BEGIN SET @Message = 'Enter the OK or the Failed quantity.'; RETURN; END
        IF @FailedQty > 0 AND @FailedKg <= 0
        BEGIN SET @Message = 'Enter the weight (kg) of the failed pieces.'; RETURN; END
        IF @FailedQty = 0 AND @FailedKg > 0
        BEGIN SET @Message = 'Failed Kg needs a Failed quantity.'; RETURN; END

        SELECT @Done = ISNULL(SUM(OKQty + FailedQty), 0)
          FROM dbo.SalesReturnRework
         WHERE ReturnDtlNo = @ReturnDtlNo AND DeleteStatus = 'N' AND MTransNo <> ISNULL(@MTransNo, 0);
        IF @OKQty + @FailedQty > @ReworkQty - @Done + 0.0001
        BEGIN
            SET @Message = 'OK + Failed cannot exceed the rework balance ('
                         + CONVERT(VARCHAR(30), CONVERT(NUMERIC(14, 2), @ReworkQty - @Done)) + ').';
            RETURN;
        END
    END
    ELSE IF @Status = 'Delete'
    BEGIN
        IF NULLIF(LTRIM(RTRIM(ISNULL(@DeleteReason, ''))), '') IS NULL
        BEGIN SET @Message = 'A reason is required to delete.'; RETURN; END
    END
    ELSE
    BEGIN SET @Message = 'Unknown status.'; RETURN; END

    -- Less failed kg than before must not leave less scrap than was already sold.
    IF @Status IN ('Update', 'Delete')
    BEGIN
        DECLARE @OldKg NUMERIC(14, 3), @NewKg NUMERIC(14, 3), @PartNo INT, @Grade VARCHAR(100), @Bal NUMERIC(14, 3);
        SELECT @OldKg = w.FailedKg, @PartNo = l.PartNo, @Grade = l.Grade
          FROM dbo.SalesReturnRework w
          JOIN dbo.VW_SalesReturnLine l ON l.TransSlNo = w.ReturnDtlNo
         WHERE w.MTransNo = @MTransNo;
        SET @NewKg = CASE WHEN @Status = 'Delete' THEN 0 ELSE @FailedKg END;
        IF @NewKg < ISNULL(@OldKg, 0)
        BEGIN
            SELECT @Bal = ISNULL(SUM(InKg - OutKg), 0) FROM dbo.VW_ReturnScrapStock
             WHERE SubscID = @SubscID AND PartNo = @PartNo AND Grade = @Grade;
            IF @Bal - @OldKg + @NewKg < -0.0005
            BEGIN
                SET @Message = CASE WHEN @Status = 'Delete'
                                    THEN 'The failed kg of this entry is already sold on a Scrap Disposal. Change that Scrap Disposal first.'
                                    ELSE CONVERT(VARCHAR(30), @OldKg - @Bal)
                                         + ' kg of the failed pieces is already sold on a Scrap Disposal; Failed Kg cannot go below that.' END;
                RETURN;
            END
        END
    END

    BEGIN TRY
        IF @Status = 'Insert'
        BEGIN
            DECLARE @Year CHAR(4) = dbo.FN_FYCode(@DoneDate);
            -- One statement: the next number is read and used under the same lock.
            INSERT INTO dbo.SalesReturnRework
                (DocYear, DocNo, ReturnDtlNo, ReturnMstNo, DoneDate, Process, DoneBy, OKQty, FailedQty, FailedKg,
                 Remarks, SystemIP, CreatedBy, CreatedOn, DeleteStatus, SubscID)
            SELECT @Year,
                   (SELECT ISNULL(MAX(x.DocNo), 0) + 1 FROM dbo.SalesReturnRework x WITH (UPDLOCK, HOLDLOCK)
                     WHERE x.SubscID = @SubscID AND x.DocYear = @Year),
                   @ReturnDtlNo, r.MTransNo, @DoneDate, @Process, @DoneBy, @OKQty, @FailedQty, @FailedKg,
                   NULLIF(LTRIM(RTRIM(ISNULL(@Remarks, ''))), ''), @SystemIP, @UserNo, GETDATE(), 'N', @SubscID
              FROM dbo.SalesReturnDtl r WHERE r.TransSlNo = @ReturnDtlNo;
            SET @ID = CONVERT(INT, SCOPE_IDENTITY());
            SET @Message = 'Record inserted successfully.';
        END
        ELSE IF @Status = 'Update'
        BEGIN
            UPDATE dbo.SalesReturnRework
               SET DoneDate = @DoneDate, Process = @Process, DoneBy = @DoneBy,
                   OKQty = @OKQty, FailedQty = @FailedQty, FailedKg = @FailedKg,
                   Remarks = NULLIF(LTRIM(RTRIM(ISNULL(@Remarks, ''))), ''),
                   SystemIP = @SystemIP, ModifiedBy = @UserNo, ModifiedOn = GETDATE()
             WHERE MTransNo = @MTransNo;
            SET @ID = @MTransNo;
            SET @Message = 'Record updated successfully.';
        END
        ELSE
        BEGIN
            UPDATE dbo.SalesReturnRework
               SET DeleteStatus = 'Y', DeleteReason = @DeleteReason, SystemIP = @SystemIP,
                   ModifiedBy = @UserNo, ModifiedOn = GETDATE()
             WHERE MTransNo = @MTransNo;
            SET @ID = @MTransNo;
            SET @Message = 'Record deleted successfully.';
        END
    END TRY
    BEGIN CATCH
        SET @ID = 0; SET @Message = ERROR_MESSAGE();
    END CATCH
END
GO

-- Scrap Disposal: Insert / Update / Delete. @LinesJson = [{"partNo":1,"grade":"EN8","kg":12.5}, ...]
-- Update replaces the lines. No line may take more than the part + grade's balance.
CREATE OR ALTER PROCEDURE dbo.SP_ScrapDisposal
    @ID           INT OUTPUT,
    @MTransNo     INT,
    @DocDate      DATE,
    @BuyerName    VARCHAR(150),
    @TallyRef     VARCHAR(50),
    @Remarks      VARCHAR(250),
    @LinesJson    NVARCHAR(MAX),
    @DeleteReason VARCHAR(250),
    @SystemIP     VARCHAR(50),
    @UserNo       INT,
    @SubscID      INT,
    @Status       VARCHAR(20),
    @Message      NVARCHAR(200) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @BuyerName = LTRIM(RTRIM(ISNULL(@BuyerName, '')));

    IF @Status IN ('Update', 'Delete')
       AND NOT EXISTS (SELECT 1 FROM dbo.ScrapDisposalMst
                        WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
    BEGIN SET @Message = 'Scrap disposal not found.'; RETURN; END

    DECLARE @Lines TABLE (SlNo INT IDENTITY(1, 1), PartNo INT, Grade VARCHAR(100), Kg NUMERIC(14, 3));

    IF @Status IN ('Insert', 'Update')
    BEGIN
        IF @DocDate IS NULL
        BEGIN SET @Message = 'Date is required.'; RETURN; END
        IF @DocDate > CAST(GETDATE() AS DATE)
        BEGIN SET @Message = 'Date cannot be in the future.'; RETURN; END
        IF @BuyerName = ''
        BEGIN SET @Message = 'Buyer is required.'; RETURN; END
        IF ISJSON(ISNULL(@LinesJson, '')) = 0
        BEGIN SET @Message = 'Invalid lines.'; RETURN; END

        INSERT INTO @Lines (PartNo, Grade, Kg)
        SELECT j.partNo, LTRIM(RTRIM(ISNULL(j.grade, ''))), ISNULL(j.kg, 0)
          FROM OPENJSON(@LinesJson) WITH (partNo INT '$.partNo', grade VARCHAR(100) '$.grade', kg NUMERIC(14, 3) '$.kg') j
         WHERE ISNULL(j.kg, 0) <> 0;

        IF NOT EXISTS (SELECT 1 FROM @Lines)
        BEGIN SET @Message = 'Enter the kg of at least one part.'; RETURN; END
        IF EXISTS (SELECT 1 FROM @Lines WHERE Kg < 0 OR ISNULL(PartNo, 0) <= 0)
        BEGIN SET @Message = 'Every line needs a part and a kg above zero.'; RETURN; END
        IF EXISTS (SELECT 1 FROM @Lines GROUP BY PartNo, Grade HAVING COUNT(*) > 1)
        BEGIN SET @Message = 'The same part and grade is entered twice.'; RETURN; END
    END
    ELSE IF @Status = 'Delete'
    BEGIN
        IF NULLIF(LTRIM(RTRIM(ISNULL(@DeleteReason, ''))), '') IS NULL
        BEGIN SET @Message = 'A reason is required to delete.'; RETURN; END
    END
    ELSE
    BEGIN SET @Message = 'Unknown status.'; RETURN; END

    BEGIN TRY
        -- Its own transaction, or a savepoint inside the caller's (never ends the caller's).
        DECLARE @tc INT = @@TRANCOUNT;
        IF @tc = 0 BEGIN TRANSACTION; ELSE SAVE TRANSACTION SD88;

        IF @Status = 'Insert'
        BEGIN
            DECLARE @Year CHAR(4) = dbo.FN_FYCode(@DocDate), @No INT;
            SELECT @No = ISNULL(MAX(DocNo), 0) + 1
              FROM dbo.ScrapDisposalMst WITH (UPDLOCK, HOLDLOCK)
             WHERE SubscID = @SubscID AND DocYear = @Year;

            INSERT INTO dbo.ScrapDisposalMst
                (DocYear, DocNo, DocDate, BuyerName, TallyRef, TotalKg, Remarks, SystemIP, CreatedBy, CreatedOn, DeleteStatus, SubscID)
            VALUES
                (@Year, @No, @DocDate, @BuyerName, NULLIF(LTRIM(RTRIM(ISNULL(@TallyRef, ''))), ''),
                 (SELECT SUM(Kg) FROM @Lines), NULLIF(LTRIM(RTRIM(ISNULL(@Remarks, ''))), ''),
                 @SystemIP, @UserNo, GETDATE(), 'N', @SubscID);
            SET @MTransNo = CONVERT(INT, SCOPE_IDENTITY());
            SET @Message = 'Record inserted successfully.';
        END
        ELSE IF @Status = 'Update'
        BEGIN
            UPDATE dbo.ScrapDisposalMst
               SET DocDate = @DocDate, BuyerName = @BuyerName,
                   TallyRef = NULLIF(LTRIM(RTRIM(ISNULL(@TallyRef, ''))), ''),
                   TotalKg = (SELECT SUM(Kg) FROM @Lines),
                   Remarks = NULLIF(LTRIM(RTRIM(ISNULL(@Remarks, ''))), ''),
                   SystemIP = @SystemIP, ModifiedBy = @UserNo, ModifiedOn = GETDATE()
             WHERE MTransNo = @MTransNo;
            UPDATE dbo.ScrapDisposalDtl
               SET DeleteStatus = 'Y', DeleteReason = 'Replaced on edit'
             WHERE MTransNo = @MTransNo AND DeleteStatus = 'N';
            SET @Message = 'Record updated successfully.';
        END
        ELSE
        BEGIN
            UPDATE dbo.ScrapDisposalMst
               SET DeleteStatus = 'Y', DeleteReason = @DeleteReason, SystemIP = @SystemIP,
                   ModifiedBy = @UserNo, ModifiedOn = GETDATE()
             WHERE MTransNo = @MTransNo;
            UPDATE dbo.ScrapDisposalDtl
               SET DeleteStatus = 'Y', DeleteReason = @DeleteReason
             WHERE MTransNo = @MTransNo AND DeleteStatus = 'N';
            SET @Message = 'Record deleted successfully.';
        END

        IF @Status IN ('Insert', 'Update')
        BEGIN
            INSERT INTO dbo.ScrapDisposalDtl (MTransNo, SlNo, PartNo, Grade, Kg, DeleteStatus, SubscID)
            SELECT @MTransNo, SlNo, PartNo, Grade, Kg, 'N', @SubscID FROM @Lines;

            -- Each line within its part + grade's balance.
            DECLARE @Part VARCHAR(60), @Grade VARCHAR(100), @Kg NUMERIC(14, 3), @Bal NUMERIC(14, 3);
            SELECT TOP (1) @Part = ISNULL(p.PartCode, CONVERT(VARCHAR(12), l.PartNo)), @Grade = l.Grade, @Kg = l.Kg,
                   @Bal = b.BalanceKg + l.Kg
              FROM @Lines l
              LEFT JOIN dbo.PartMaster p ON p.MTransNo = l.PartNo
             CROSS APPLY (SELECT ISNULL(SUM(s.InKg - s.OutKg), 0) AS BalanceKg FROM dbo.VW_ReturnScrapStock s
                           WHERE s.SubscID = @SubscID AND s.PartNo = l.PartNo AND s.Grade = l.Grade) b
             WHERE b.BalanceKg < -0.0005
             ORDER BY l.SlNo;
            IF @Part IS NOT NULL
            BEGIN
                IF @tc = 0 ROLLBACK TRANSACTION; ELSE ROLLBACK TRANSACTION SD88;
                SET @ID = 0;
                SET @Message = @Part + CASE WHEN @Grade <> '' THEN ' / ' + @Grade ELSE '' END
                             + ': ' + CONVERT(VARCHAR(30), @Kg) + ' kg exceeds the scrap balance ('
                             + CONVERT(VARCHAR(30), CASE WHEN @Bal < 0 THEN 0 ELSE @Bal END) + ' kg).';
                RETURN;
            END
        END

        IF @tc = 0 COMMIT TRANSACTION;
        SET @ID = @MTransNo;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() = -1 OR (XACT_STATE() = 1 AND @tc = 0) ROLLBACK TRANSACTION;
        ELSE IF XACT_STATE() = 1 ROLLBACK TRANSACTION SD88;
        SET @ID = 0; SET @Message = ERROR_MESSAGE();
    END CATCH
END
GO

/* ---------------------------------------------------------------------------
   6. Patches in place: stock view and the two order-balance checks
   --------------------------------------------------------------------------- */
-- VW_StoreStock: the Stock pieces of a return (SRETURN) and the OK pieces of
-- rework (REWORK) are finished-goods receipts.
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.VW_StoreStock'));
IF @def IS NULL
    PRINT 'WARNING: dbo.VW_StoreStock not found - stock is not patched.';
ELSE IF CHARINDEX('SQL 88', @def) > 0
    PRINT 'VW_StoreStock already has the SQL 88 rows.';
ELSE
BEGIN
    SET @def = RTRIM(REPLACE(REPLACE(REPLACE(@def, CHAR(9), ' '), CHAR(13) + CHAR(10), CHAR(10)), CHAR(10), CHAR(13) + CHAR(10)));
    WHILE RIGHT(@def, 1) IN (';', ' ', CHAR(13), CHAR(10)) SET @def = LEFT(@def, LEN(@def + 'x') - 2);
    DECLARE @at INT = PATINDEX('%CREATE%VIEW%', @def);
    SET @def = STUFF(@def, @at, CHARINDEX('VIEW', @def, @at) + 4 - @at, 'ALTER VIEW')
        + N'
UNION ALL
-- SQL 88: the Stock pieces of a sales return - back into finished goods
SELECT  ''SRETURN'', l.MTransNo, l.TransSlNo,
        l.DocSeries, l.DocYear, l.DocNo, l.DocDate,
        l.PartNo, NULL, l.Grade,
        NULL, NULL,
        CAST(l.StockQty AS NUMERIC(14,4)), CAST(0 AS NUMERIC(14,4)),
        l.SubscID
  FROM  dbo.VW_SalesReturnLine l
 WHERE  l.StockQty > 0
UNION ALL
-- SQL 88: the OK pieces of a Rework Done entry
SELECT  ''REWORK'', w.MTransNo, w.ReturnDtlNo,
        NULL, CONVERT(INT, w.DocYear), w.DocNo, CAST(w.DoneDate AS DATETIME),
        l.PartNo, NULL, l.Grade,
        NULL, NULL,
        CAST(w.OKQty AS NUMERIC(14,4)), CAST(0 AS NUMERIC(14,4)),
        w.SubscID
  FROM  dbo.SalesReturnRework w
  JOIN  dbo.VW_SalesReturnLine l ON l.TransSlNo = w.ReturnDtlNo
 WHERE  w.DeleteStatus = ''N'' AND w.OKQty > 0;';
    EXEC sys.sp_executesql @def;
    PRINT 'VW_StoreStock: SRETURN and REWORK rows added.';
END
GO

-- SP_STxnDtl: the invoice balance of an order line adds back what was returned.
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_STxnDtl'));
DECLARE @find NVARCHAR(200) = N'AND s.TransSlNo <> ISNULL(@TransSlNo, 0);';
IF @def IS NULL
    PRINT 'WARNING: dbo.SP_STxnDtl not found.';
ELSE IF CHARINDEX('SQL 88', @def) > 0
    PRINT 'SP_STxnDtl already has the SQL 88 change.';
ELSE IF CHARINDEX(@find, @def) = 0
    PRINT 'WARNING: SP_STxnDtl - the billed-quantity query was not found; returns will not reopen the invoice balance. Send this output back.';
ELSE
BEGIN
    SET @def = STUFF(@def, CHARINDEX(@find, @def), LEN(@find), @find + N'

                -- SQL 88: what the customer sent back is open to invoice again.
                SET @Billed = @Billed - dbo.FN_OAReturnedQty(@SubscID, @OASeries, @OAYear, @OANo, @OASlNo);');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%PROC%', @def);
    SET @def = STUFF(@def, @at, 6, 'ALTER');
    EXEC sys.sp_executesql @def;
    PRINT 'SP_STxnDtl: returned quantity added back to the OA balance.';
END
GO

-- SP_PackingSlipDtl: the packing balance of an order line adds back what was returned.
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_PackingSlipDtl'));
DECLARE @find NVARCHAR(200) = N'AND d.TransSlNo <> @Self;';
IF @def IS NULL
    PRINT 'WARNING: dbo.SP_PackingSlipDtl not found.';
ELSE IF CHARINDEX('SQL 88', @def) > 0
    PRINT 'SP_PackingSlipDtl already has the SQL 88 change.';
ELSE IF CHARINDEX(@find, @def) = 0
    PRINT 'WARNING: SP_PackingSlipDtl - the packed-quantity query was not found; returns will not reopen the packing balance. Send this output back.';
ELSE
BEGIN
    SET @def = STUFF(@def, CHARINDEX(@find, @def), LEN(@find), @find + N'

            -- SQL 88: what the customer sent back can be packed again.
            SET @Packed = @Packed - ISNULL((SELECT SUM(v.ReturnQty) FROM dbo.VW_OAReturnedQty v
                                             WHERE v.OATransSlNo = @OAID AND v.SubscID = @SubscID), 0);');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%PROC%', @def);
    SET @def = STUFF(@def, @at, 6, 'ALTER');
    EXEC sys.sp_executesql @def;
    PRINT 'SP_PackingSlipDtl: returned quantity added back to the packing balance.';
END
GO

/* ---------------------------------------------------------------------------
   7. Menu rows and access grants
   --------------------------------------------------------------------------- */
DECLARE @Pages TABLE (Page VARCHAR(150), Section VARCHAR(50), Name VARCHAR(100), MSLNo INT, Icon VARCHAR(50));
INSERT INTO @Pages VALUES
    ('Modules/Sales/ReturnRework.html',                  'Sales',    'Rework Done',           125, 'bi-tools'),
    ('Modules/SalesReports/ReworkPendingReport.html',    'Sales',    'Rework Pending Report', 325, 'bi-hourglass-split'),
    ('Modules/Store/ScrapDisposal.html',                 'Store',    'Scrap Disposal',        100, 'bi-recycle'),
    ('Modules/PurchaseReports/ScrapStockReport.html',    'Purchase', 'Scrap Stock Report',    340, 'bi-trash3');

DECLARE @Page VARCHAR(150), @Section VARCHAR(50), @Name VARCHAR(100), @MSLNo INT, @Icon VARCHAR(50);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT Page, Section, Name, MSLNo, Icon FROM @Pages;
OPEN c;
FETCH NEXT FROM c INTO @Page, @Section, @Name, @MSLNo, @Icon;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF NOT EXISTS (SELECT 1 FROM dbo.Menulist WHERE ModulePage = @Page)
    BEGIN
        INSERT INTO dbo.Menulist (MTransNo, Category, CSLNo, Section, SSLNo, ModuleName, MSLNo, ModuleIcon, ModulePage)
        SELECT ISNULL(MAX(m.MTransNo), 0) + 1, 'EMS', 1, @Section,
               ISNULL((SELECT TOP (1) SSLNo FROM dbo.Menulist WHERE Section = @Section), 99),
               @Name, @MSLNo, @Icon, @Page
          FROM dbo.Menulist m;
        PRINT 'Menu row added: ' + @Section + ' > ' + @Name;
    END

    INSERT INTO dbo.AccessTemplate (TemplateName, Department, ModuleNo, AuthType, MyFavorite, SubscID)
    SELECT T.TemplateName, T.Department, M.MTransNo, 'A', 'N', T.SubscID
      FROM (SELECT TemplateName, SubscID, MAX(Department) AS Department
              FROM dbo.AccessTemplate WHERE TemplateName IS NOT NULL
             GROUP BY TemplateName, SubscID) T
     CROSS JOIN (SELECT MTransNo FROM dbo.Menulist WHERE ModulePage = @Page) M
     WHERE NOT EXISTS (SELECT 1 FROM dbo.AccessTemplate A
                        WHERE A.TemplateName = T.TemplateName AND A.SubscID = T.SubscID AND A.ModuleNo = M.MTransNo);
    PRINT CONVERT(VARCHAR(10), @@ROWCOUNT) + ' access grant(s) added for ' + @Name + '.';

    FETCH NEXT FROM c INTO @Page, @Section, @Name, @MSLNo, @Icon;
END
CLOSE c; DEALLOCATE c;
GO

PRINT '88_SalesReturnDisposition.sql done.';
GO
