/* ---------------------------------------------------------------------------
   96_HeatRefByUnit.sql
   Heat Number Entry - Ref No From / To follows the part's unit (new lines):
     - Nos (and Pcs / Piece): one reference number per piece,
       To = From + Qty - 1 (as before);
     - any other unit (Kg, MT, Mtr, Ltrs ...): one reference number per heat
       line, whatever the quantity - To = From.
   Both draw on the one running series (the screen continues from the last
   number used; the overlap check against other documents is unchanged).
   Only a NEW line (Status 'Insert') is adjusted; a saved line is re-saved with
   the range it already has, so existing entries keep their numbers.
   SP_HeatNoDtl is patched in place from its current definition (so whatever is
   live is kept), only if not patched already. Run with sqlcmd -I. Safe to run
   more than once.
   --------------------------------------------------------------------------- */
DECLARE @d NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_HeatNoDtl'));

IF @d IS NULL
    PRINT 'SP_HeatNoDtl not found - nothing patched.';
ELSE IF CHARINDEX('SQL96', @d) > 0
    PRINT 'SP_HeatNoDtl already follows the unit rule for Ref Nos.';
ELSE
BEGIN
    DECLARE @anchor NVARCHAR(100) = N'-- The same heat number cannot describe the same part twice.';
    DECLARE @a  INT = CHARINDEX(@anchor, @d);
    DECLARE @cr INT = CHARINDEX('CREATE PROCEDURE', @d);
    DECLARE @unitSel INT = CHARINDEX('@Unit     = LEFT(', @d);

    IF @a = 0 OR @cr = 0 OR @unitSel = 0 OR @unitSel > @a
        RAISERROR('SP_HeatNoDtl has an unexpected shape - not patched. Send it to the developer.', 16, 1);
    ELSE
    BEGIN
        DECLARE @block NVARCHAR(MAX) = N'/* SQL96: a NEW line''s Ref No block follows the part''s unit - one number per
           piece for Nos, one number per heat line for any other unit. */
        IF @Status = ''Insert'' AND ISNULL(@RefFrom, 0) > 0
            SET @RefTo = CASE
                WHEN UPPER(LTRIM(RTRIM(ISNULL(@Unit, '''')))) IN (''NOS'', ''NO'', ''PCS'', ''PC'', ''PIECE'', ''PIECES'')
                    THEN @RefFrom + CASE WHEN ROUND(@Qty, 0) < 1 THEN 1 ELSE CONVERT(INT, ROUND(@Qty, 0)) END - 1
                ELSE @RefFrom END;

        ';
        SET @d = STUFF(@d, @a, 0, @block);
        SET @d = STUFF(@d, @cr, LEN('CREATE PROCEDURE'), N'ALTER PROCEDURE');
        EXEC sys.sp_executesql @d;
        PRINT 'SP_HeatNoDtl patched: Ref No block follows the part''s unit.';
    END
END
GO

PRINT '96_HeatRefByUnit.sql done.';
GO
