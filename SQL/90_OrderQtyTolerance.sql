/* ============================================================================
   90_OrderQtyTolerance.sql  (idempotent - safe to run more than once)

   Order quantity tolerance: a customer order may be supplied a little above
   or below its quantity, and the invoice follows the quantity supplied.

   The allowance is the existing Part Master field PartMaster.ExcessPct
   (SQL 70), now labelled "Extra / Short Allowed (%)":
     * on a RAW MATERIAL part it is still the GRN allowance over the PO qty;
     * on a COMPONENT part it is the order allowance, both ways:
           Max = OA qty x (1 + % / 100)    - packing / proforma / invoice stop here
           Min = OA qty x (1 - % / 100)    - the line counts as complete here
       rounded to 3 decimals, the same formula the job card cap already uses.
   0 % (the default) = exactly the order quantity, as before.

   Changes:
     1. dbo.FN_QtyAllowMax / dbo.FN_QtyAllowMin  - the two limits for a qty + %.
     2. dbo.FN_OALineMaxQty(OADtl.TransSlNo)     - Max of one OA line.
     3. SP_PackingSlipDtl, SP_ProformaDtl, SP_STxnDtl block a line that would
        take the OA line past Max (was: past the OA qty). The message now
        says what was ordered, what is allowed and what is already done.
   Extra pieces are billed at the OA line rate (nothing to change: the rate
   comes from the OA line). The OA document itself is not changed.
   ========================================================================== */
SET NOCOUNT ON;
GO

/* ---------------------------------------------------------------------------
   1. The two limits
   --------------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dbo.FN_QtyAllowMax (@Qty NUMERIC(18, 4), @Pct NUMERIC(9, 4))
RETURNS NUMERIC(18, 4)
AS
BEGIN
    -- SQL 90: highest quantity an order line may be supplied / billed.
    RETURN CASE WHEN ISNULL(@Pct, 0) <= 0 THEN ISNULL(@Qty, 0)
                ELSE ROUND(ISNULL(@Qty, 0) * (1 + @Pct / 100), 3) END;
END
GO

CREATE OR ALTER FUNCTION dbo.FN_QtyAllowMin (@Qty NUMERIC(18, 4), @Pct NUMERIC(9, 4))
RETURNS NUMERIC(18, 4)
AS
BEGIN
    -- SQL 90: quantity at which an order line counts as complete.
    RETURN CASE WHEN ISNULL(@Pct, 0) <= 0 THEN ISNULL(@Qty, 0)
                WHEN @Pct >= 100 THEN 0
                ELSE ROUND(ISNULL(@Qty, 0) * (1 - @Pct / 100), 3) END;
END
GO

/* ---------------------------------------------------------------------------
   2. Max of one OA line (its part's Extra / Short Allowed %)
   --------------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dbo.FN_OALineMaxQty (@OATransSlNo INT)
RETURNS NUMERIC(18, 4)
AS
BEGIN
    DECLARE @Qty NUMERIC(18, 4), @Pct NUMERIC(9, 4);
    SELECT @Qty = d.Qty, @Pct = ISNULL(p.ExcessPct, 0)
      FROM dbo.OADtl d
      LEFT JOIN dbo.PartMaster p ON p.MTransNo = d.PartNo
     WHERE d.TransSlNo = @OATransSlNo;
    RETURN dbo.FN_QtyAllowMax(@Qty, @Pct);
END
GO

/* ---------------------------------------------------------------------------
   3. The three save procedures cap at Max
   --------------------------------------------------------------------------- */

-- SP_PackingSlipDtl
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_PackingSlipDtl'));
DECLARE @f1 NVARCHAR(200) = N'ELSE IF (@Packed + @Qty > @OAQty)';
DECLARE @f2 NVARCHAR(200) = N''' exceeds the balance (''';
DECLARE @f3 NVARCHAR(200) = N'CONVERT(NUMERIC(14, 2), @OAQty - @Packed)) + '').''';
IF @def IS NULL
    PRINT 'WARNING: dbo.SP_PackingSlipDtl not found.';
ELSE IF CHARINDEX('SQL 90', @def) > 0
    PRINT 'SP_PackingSlipDtl already has the SQL 90 change.';
ELSE IF CHARINDEX(@f1, @def) = 0 OR CHARINDEX(@f2, @def) = 0 OR CHARINDEX(@f3, @def) = 0
    PRINT 'WARNING: SP_PackingSlipDtl - the balance check was not found; the order allowance is not applied to packing. Send this output back.';
ELSE
BEGIN
    SET @def = REPLACE(@def, @f1,
        N'ELSE IF (@Packed + @Qty > dbo.FN_OALineMaxQty(@OAID))  -- SQL 90: OA qty + Extra / Short Allowed %');
    SET @def = REPLACE(@def, @f2, N''' exceeds the allowed balance (''');
    SET @def = REPLACE(@def, @f3,
        N'CONVERT(NUMERIC(14, 2), dbo.FN_OALineMaxQty(@OAID) - @Packed)) + ''). Ordered '' + FORMAT(@OAQty, ''0.###'')'
      + N' + '', allowed up to '' + FORMAT(dbo.FN_OALineMaxQty(@OAID), ''0.###'') + '', already packed '' + FORMAT(@Packed, ''0.###'') + ''.''');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%PROC%', @def);
    SET @def = STUFF(@def, @at, 6, 'ALTER');
    EXEC sys.sp_executesql @def;
    PRINT 'SP_PackingSlipDtl: packing capped at the OA qty + Extra / Short Allowed %.';
END
GO

-- SP_ProformaDtl
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_ProformaDtl'));
DECLARE @f1 NVARCHAR(200) = N'IF (@Qty > @OAQty - @Billed)';
DECLARE @f2 NVARCHAR(200) = N'CONVERT(NUMERIC(18, 2), @OAQty - @Billed)) + ''.''';
IF @def IS NULL
    PRINT 'WARNING: dbo.SP_ProformaDtl not found.';
ELSE IF CHARINDEX('SQL 90', @def) > 0
    PRINT 'SP_ProformaDtl already has the SQL 90 change.';
ELSE IF CHARINDEX(@f1, @def) = 0 OR CHARINDEX(@f2, @def) = 0
    PRINT 'WARNING: SP_ProformaDtl - the balance check was not found; the order allowance is not applied to proformas. Send this output back.';
ELSE
BEGIN
    SET @def = REPLACE(@def, @f1,
        N'IF (@Qty > dbo.FN_OALineMaxQty(@LinkNo) - @Billed)  -- SQL 90: OA qty + Extra / Short Allowed %');
    SET @def = REPLACE(@def, @f2,
        N'CONVERT(NUMERIC(18, 2), dbo.FN_OALineMaxQty(@LinkNo) - @Billed)) + ''. Ordered '' + FORMAT(@OAQty, ''0.###'')'
      + N' + '', allowed up to '' + FORMAT(dbo.FN_OALineMaxQty(@LinkNo), ''0.###'') + '', already billed '' + FORMAT(@Billed, ''0.###'') + ''.''');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%PROC%', @def);
    SET @def = STUFF(@def, @at, 6, 'ALTER');
    EXEC sys.sp_executesql @def;
    PRINT 'SP_ProformaDtl: proforma capped at the OA qty + Extra / Short Allowed %.';
END
GO

-- SP_STxnDtl (Sales Invoice)
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_STxnDtl'));
DECLARE @f1 NVARCHAR(200) = N'IF (@Qty > @OAQty - @Billed)';
DECLARE @f2 NVARCHAR(200) = N'CONVERT(NUMERIC(14, 2), @OAQty - @Billed)) + '').''';
IF @def IS NULL
    PRINT 'WARNING: dbo.SP_STxnDtl not found.';
ELSE IF CHARINDEX('SQL 90', @def) > 0
    PRINT 'SP_STxnDtl already has the SQL 90 change.';
ELSE IF CHARINDEX(@f1, @def) = 0 OR CHARINDEX(@f2, @def) = 0
    PRINT 'WARNING: SP_STxnDtl - the balance check was not found; the order allowance is not applied to invoices. Send this output back.';
ELSE
BEGIN
    SET @def = REPLACE(@def, @f1,
        N'IF (@Qty > dbo.FN_OALineMaxQty(@LinkNo) - @Billed)  -- SQL 90: OA qty + Extra / Short Allowed %');
    SET @def = REPLACE(@def, @f2,
        N'CONVERT(NUMERIC(14, 2), dbo.FN_OALineMaxQty(@LinkNo) - @Billed)) + ''). Ordered '' + FORMAT(@OAQty, ''0.###'')'
      + N' + '', allowed up to '' + FORMAT(dbo.FN_OALineMaxQty(@LinkNo), ''0.###'') + '', already billed '' + FORMAT(@Billed, ''0.###'') + ''.''');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%PROC%', @def);
    SET @def = STUFF(@def, @at, 6, 'ALTER');
    EXEC sys.sp_executesql @def;
    PRINT 'SP_STxnDtl: invoice capped at the OA qty + Extra / Short Allowed %.';
END
GO

PRINT '90_OrderQtyTolerance.sql done.';
GO
