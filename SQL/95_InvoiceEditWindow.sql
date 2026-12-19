/* ---------------------------------------------------------------------------
   95_InvoiceEditWindow.sql
   Sales Invoice edit rule:
     - a new invoice stays editable for 24 hours after it was created;
     - after that it is locked (LockStatus 'Y') and only an Admin can unlock
       it, with a reason (api/SalesInvoice/Mst/LockUnlock, written to
       AuditLog);
     - saving an unlocked invoice locks it again.
   Delete is unchanged: a locked invoice cannot be deleted.
   SP_STxnMst is patched in place from its current definition (so whatever is
   live is kept), and only if it has not been patched already. Run with
   sqlcmd -I (QUOTED_IDENTIFIER ON). Safe to run more than once.
   --------------------------------------------------------------------------- */
DECLARE @d NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_STxnMst'));

IF @d IS NULL
    PRINT 'SP_STxnMst not found - nothing patched.';
ELSE IF CHARINDEX('SQL95', @d) > 0
    PRINT 'SP_STxnMst already carries the 24-hour edit window.';
ELSE
BEGIN
    DECLARE @upd  INT = CHARINDEX('ELSE IF (@Status = ''Update'')', @d);
    DECLARE @del  INT = CHARINDEX('ELSE IF (@Status = ''Delete'')', @d);
    DECLARE @cond NVARCHAR(100) = N'AND DeleteStatus = ''N'' AND LockStatus = ''Y'')';
    DECLARE @c    INT = CASE WHEN @upd > 0 THEN CHARINDEX(@cond, @d, @upd) ELSE 0 END;
    DECLARE @mod  NVARCHAR(60) = N'ISNULL(@ModifiedOn, GETDATE()),';
    DECLARE @m    INT = CASE WHEN @upd > 0 THEN CHARINDEX(@mod, @d, @upd) ELSE 0 END;
    DECLARE @cr   INT = CHARINDEX('CREATE PROCEDURE', @d);

    IF @upd = 0 OR @del = 0 OR @c = 0 OR @c > @del OR @m = 0 OR @m > @del OR @cr = 0
        RAISERROR('SP_STxnMst has an unexpected shape - not patched. Send it to the developer.', 16, 1);
    ELSE
    BEGIN
        -- Save the later splice first so the earlier position stays valid.
        SET @d = STUFF(@d, @m + LEN(@mod), 0, N' LockStatus = ''Y'', /* SQL95: a saved invoice is locked again */');
        SET @d = STUFF(@d, @c, LEN(@cond),
            N'AND DeleteStatus = ''N'' AND LockStatus = ''Y'' AND ISNULL(CreatedOn, ''19000101'') < DATEADD(HOUR, -24, GETDATE())) /* SQL95: editable for 24 hours after creation */');
        SET @d = REPLACE(@d, N'This invoice is locked and cannot be edited.',
            N'This invoice is locked: it can be edited only for 24 hours after it is created. Ask an Admin to unlock it.');
        SET @d = STUFF(@d, @cr, LEN('CREATE PROCEDURE'), N'ALTER PROCEDURE');
        EXEC sys.sp_executesql @d;
        PRINT 'SP_STxnMst patched: invoices are editable for 24 hours after creation.';
    END
END
GO

PRINT '95_InvoiceEditWindow.sql done.';
GO
