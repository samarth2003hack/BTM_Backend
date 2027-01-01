/* ---------------------------------------------------------------------------
   98_InvoiceOneNumber.sql
   Sales Invoice numbering: one running number per series and year for
   Domestic and Export invoices together. Before this, each type had its own
   sequence, so two tax invoices could carry the same number.
     1. Stops, listing the invoices, if a number is already used twice.
     2. SP_STxnMst: the next number no longer depends on the invoice type.
     3. UX_STxnMst_Number: the database refuses a repeated number.
   Numbers already issued do not change. SP_STxnMst is patched in place from
   its current definition, so whatever is live is kept. Run with sqlcmd -I
   (QUOTED_IDENTIFIER ON). Safe to run more than once.
   --------------------------------------------------------------------------- */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
SET NOCOUNT ON;

IF EXISTS (SELECT 1 FROM dbo.STxnMst WHERE DeleteStatus = 'N'
            GROUP BY SubscID, DocSeries, DocYear, DocNo, AmdNo HAVING COUNT(*) > 1)
BEGIN
    SELECT m.MTransNo, m.DocSeries, m.DocYear, m.DocNo, m.InvType, m.DocDate, m.VendorName, m.NetValue
      FROM dbo.STxnMst m
      JOIN (SELECT SubscID, DocSeries, DocYear, DocNo, AmdNo FROM dbo.STxnMst WHERE DeleteStatus = 'N'
             GROUP BY SubscID, DocSeries, DocYear, DocNo, AmdNo HAVING COUNT(*) > 1) x
        ON x.SubscID = m.SubscID AND x.DocSeries = m.DocSeries AND x.DocYear = m.DocYear
       AND x.DocNo = m.DocNo AND ISNULL(x.AmdNo, 0) = ISNULL(m.AmdNo, 0)
     WHERE m.DeleteStatus = 'N'
     ORDER BY m.DocSeries, m.DocYear, m.DocNo, m.MTransNo;
    RAISERROR('The invoices listed above share a number. Nothing was changed. Send the list to the developer.', 16, 1);
    RETURN;
END

DECLARE @d NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_STxnMst'));

IF @d IS NULL
BEGIN
    RAISERROR('SP_STxnMst not found. Nothing was changed.', 16, 1);
    RETURN;
END

IF CHARINDEX('SQL98', @d) > 0
    PRINT 'SP_STxnMst already uses one number sequence.';
ELSE
BEGIN
    DECLARE @cond NVARCHAR(40) = N'AND InvType   = @InvType';
    DECLARE @cr   INT = CHARINDEX('CREATE PROCEDURE', @d);
    DECLARE @sel  INT = CHARINDEX('SELECT @DocNo = ISNULL(MAX(DocNo), 0) + 1', @d);
    DECLARE @ins  INT = CASE WHEN @sel > 0 THEN CHARINDEX('INSERT INTO dbo.STxnMst', @d, @sel) ELSE 0 END;
    DECLARE @c    INT = CASE WHEN @sel > 0 THEN CHARINDEX(@cond, @d, @sel) ELSE 0 END;

    IF @cr = 0 OR @sel = 0 OR @ins = 0 OR @c = 0 OR @c > @ins
    BEGIN
        RAISERROR('SP_STxnMst has an unexpected shape. Nothing was changed. Send it to the developer.', 16, 1);
        RETURN;
    END

    SET @d = STUFF(@d, @c, LEN(@cond), N'/* SQL98: one sequence for Domestic and Export */');
    SET @d = STUFF(@d, @cr, LEN('CREATE PROCEDURE'), N'ALTER PROCEDURE');
    EXEC sys.sp_executesql @d;
    PRINT 'SP_STxnMst patched: Domestic and Export invoices share one number sequence.';
END

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('dbo.STxnMst') AND name = 'UX_STxnMst_Number')
BEGIN
    CREATE UNIQUE INDEX UX_STxnMst_Number
        ON dbo.STxnMst (SubscID, DocSeries, DocYear, DocNo, AmdNo)
        WHERE DeleteStatus = 'N';
    PRINT 'UX_STxnMst_Number created: a repeated invoice number is refused.';
END
ELSE
    PRINT 'UX_STxnMst_Number already exists.';
GO

PRINT '98_InvoiceOneNumber.sql done.';
GO
