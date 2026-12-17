/* ============================================================================
   92_SalesFlowGuards.sql  (idempotent - safe to run more than once)

   Server-side rules for the Enquiry -> Quotation -> Order Acceptance chain.
   Each procedure gets one guard block in front of its Insert / Update / Delete
   branches (marker "SQL 92"), so a page or a direct API call cannot skip them.

   1. SP_OAMst
      * Deleting an amendment makes the revision before it current again
        (was: no revision stayed current, so the whole OA vanished from every
        list and picker). Only the current revision can be deleted.
      * A superseded revision cannot be edited; an approved OA cannot be
        edited (amend it instead) - the same rules SP_QtnMst already has.
      * A new OA (or an OA switched to another quotation) needs an APPROVED,
        CURRENT quotation that no other OA has been raised from.
   2. SP_QtnMst
      * A quotation an OA has been raised from cannot be amended any more -
        the order is changed by amending the OA.
   3. SP_EnqMst
      * An approved enquiry cannot be edited.
   4. One-time repair: any OA left with no current revision by an earlier
      amendment delete gets its latest live revision made current again.

   Approval itself stays on the approval pages / Approve button; the API
   refuses a save that tries to set the approved status (EMSAPI change).
   ========================================================================== */
SET NOCOUNT ON;
GO

/* ---------------------------------------------------------------------------
   1. SP_OAMst
   --------------------------------------------------------------------------- */
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_OAMst'));
DECLARE @anchor NVARCHAR(100) = N'IF (@Status = ''Insert'')';
IF @def IS NULL
    PRINT 'WARNING: dbo.SP_OAMst not found.';
ELSE IF CHARINDEX('SQL 92', @def) > 0
    PRINT 'SP_OAMst already has the SQL 92 change.';
ELSE IF (DATALENGTH(@def) - DATALENGTH(REPLACE(@def, @anchor, N''))) / DATALENGTH(@anchor) <> 1
    PRINT 'WARNING: SP_OAMst - the Insert branch was not found exactly once; not changed. Send this output back.';
ELSE
BEGIN
    SET @def = REPLACE(@def, @anchor, N'-- SQL 92: guards for edit / delete / source quotation, run before every branch.
        DECLARE @Blk92 NVARCHAR(250) = NULL, @Amd92 CHAR(1), @Lock92 CHAR(1), @Tgt92 INT,
                @Ser92 CHAR(10), @Yr92 INT, @No92 INT;
        IF (@Status IN (''Update'', ''Delete''))
            SELECT @Amd92 = ISNULL(DocAmdStatus, ''N''), @Lock92 = ISNULL(LockStatus, ''N''),
                   @Tgt92 = TargetTransNo, @Ser92 = DocSeries, @Yr92 = DocYear, @No92 = DocNo
              FROM dbo.OAMst
             WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = ''N'';

        IF (@Status IN (''Update'', ''Delete'') AND @Amd92 IS NULL)
            SET @Blk92 = N''Record not found.'';
        ELSE IF (@Status IN (''Update'', ''Delete'') AND @Amd92 = ''Y'')
            SET @Blk92 = N''This revision has been superseded by an amendment, so it cannot be ''
                       + CASE WHEN @Status = ''Delete'' THEN N''deleted.'' ELSE N''edited.'' END;
        ELSE IF (@Status = ''Update'' AND @Lock92 = ''Y'')
            SET @Blk92 = N''This Order Acceptance is approved and cannot be edited. Amend it to raise a revision.'';
        ELSE IF (@Status IN (''Insert'', ''Update'') AND ISNULL(@TargetTransNo, 0) > 0
                 AND ((@Status = ''Insert'' AND ISNULL(@DocAmdNo, 0) = 0)
                      OR (@Status = ''Update'' AND ISNULL(@Tgt92, 0) <> @TargetTransNo)))
        BEGIN
            IF NOT EXISTS (SELECT 1 FROM dbo.QtnMst
                            WHERE MTransNo = @TargetTransNo AND SubscID = @SubscID
                              AND DeleteStatus = ''N'' AND DocAmdStatus = ''N'' AND LockStatus = ''Y'')
                SET @Blk92 = N''Only an approved quotation (its current revision) can be turned into an Order Acceptance.'';
            ELSE
                SELECT TOP 1 @Blk92 = N''OA '' + CONVERT(NVARCHAR(10), o.DocYear) + N''/'' + CONVERT(NVARCHAR(10), o.DocNo)
                                    + N'' has already been raised from this quotation.''
                  FROM dbo.OAMst o
                  JOIN dbo.QtnMst q  ON q.MTransNo = o.TargetTransNo AND q.SubscID = o.SubscID
                  JOIN dbo.QtnMst qt ON qt.MTransNo = @TargetTransNo AND qt.SubscID = @SubscID
                 WHERE o.SubscID = @SubscID AND o.DeleteStatus = ''N''
                   AND q.DocSeries = qt.DocSeries AND q.DocYear = qt.DocYear AND q.DocNo = qt.DocNo
                   AND NOT (o.DocSeries = @DocSeries AND o.DocYear = @DocYear AND o.DocNo = @DocNo)
                 ORDER BY o.MTransNo;
        END

        IF (@Blk92 IS NOT NULL)
        BEGIN
            SET @ID = 0; SET @Message = @Blk92;
        END
        ELSE IF (@Status = ''Delete'')
        BEGIN
            UPDATE dbo.OAMst
               SET DeleteStatus = ''Y'',
                   DeleteReason = @DeleteReason,
                   ModifiedBy   = @ModifiedBy,
                   ModifiedOn   = @ModifiedOn
             WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus <> ''Y'';

            IF @@ROWCOUNT > 0
            BEGIN
                -- The revision before it becomes current again.
                UPDATE dbo.OAMst
                   SET DocAmdStatus = ''N''
                 WHERE MTransNo = (SELECT TOP 1 MTransNo FROM dbo.OAMst
                                    WHERE DocSeries = @Ser92 AND DocYear = @Yr92 AND DocNo = @No92
                                      AND SubscID = @SubscID AND DeleteStatus = ''N''
                                    ORDER BY DocAmdNo DESC);
                SET @ID = @MTransNo; SET @Message = ''Order Acceptance deleted successfully.'';
            END
            ELSE
            BEGIN SET @ID = 0; SET @Message = ''Record not found.''; END
        END
        ELSE IF (@Status = ''Insert'')');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%PROC%', @def);
    SET @def = STUFF(@def, @at, 6, 'ALTER');
    EXEC sys.sp_executesql @def;
    PRINT 'SP_OAMst: amendment delete restores the previous revision; approved / superseded OA locked; OA only from an approved, unused quotation.';
END
GO

/* ---------------------------------------------------------------------------
   2. SP_QtnMst - no amendment once an OA has been raised from the quotation
   --------------------------------------------------------------------------- */
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_QtnMst'));
DECLARE @anchor NVARCHAR(100) = N'IF (@Status = ''Insert'')';
IF @def IS NULL
    PRINT 'WARNING: dbo.SP_QtnMst not found.';
ELSE IF CHARINDEX('SQL 92', @def) > 0
    PRINT 'SP_QtnMst already has the SQL 92 change.';
ELSE IF (DATALENGTH(@def) - DATALENGTH(REPLACE(@def, @anchor, N''))) / DATALENGTH(@anchor) <> 1
    PRINT 'WARNING: SP_QtnMst - the Insert branch was not found exactly once; not changed. Send this output back.';
ELSE
BEGIN
    SET @def = REPLACE(@def, @anchor, N'-- SQL 92: a quotation that has an Order Acceptance is not amended.
        DECLARE @Blk92 NVARCHAR(250) = NULL;
        IF (@Status = ''Insert'' AND ISNULL(@DocAmdNo, 0) > 0)
            SELECT TOP 1 @Blk92 = N''OA '' + CONVERT(NVARCHAR(10), o.DocYear) + N''/'' + CONVERT(NVARCHAR(10), o.DocNo)
                                + N'' has been raised from this quotation, so it cannot be amended. Amend the Order Acceptance instead.''
              FROM dbo.OAMst o
              JOIN dbo.QtnMst q ON q.MTransNo = o.TargetTransNo AND q.SubscID = o.SubscID
             WHERE o.SubscID = @SubscID AND o.DeleteStatus = ''N''
               AND q.DocSeries = @DocSeries AND q.DocYear = @DocYear AND q.DocNo = @DocNo
             ORDER BY o.MTransNo;

        IF (@Blk92 IS NOT NULL)
        BEGIN
            SET @ID = 0; SET @Message = @Blk92;
        END
        ELSE IF (@Status = ''Insert'')');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%PROC%', @def);
    SET @def = STUFF(@def, @at, 6, 'ALTER');
    EXEC sys.sp_executesql @def;
    PRINT 'SP_QtnMst: a quotation with an Order Acceptance can no longer be amended.';
END
GO

/* ---------------------------------------------------------------------------
   3. SP_EnqMst - an approved enquiry cannot be edited
   --------------------------------------------------------------------------- */
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.SP_EnqMst'));
DECLARE @anchor NVARCHAR(100) = N'IF (@Status = ''Insert'')';
IF @def IS NULL
    PRINT 'WARNING: dbo.SP_EnqMst not found.';
ELSE IF CHARINDEX('SQL 92', @def) > 0
    PRINT 'SP_EnqMst already has the SQL 92 change.';
ELSE IF (DATALENGTH(@def) - DATALENGTH(REPLACE(@def, @anchor, N''))) / DATALENGTH(@anchor) <> 1
    PRINT 'WARNING: SP_EnqMst - the Insert branch was not found exactly once; not changed. Send this output back.';
ELSE
BEGIN
    SET @def = REPLACE(@def, @anchor, N'-- SQL 92: an approved enquiry is read-only.
        IF (@Status = ''Update''
            AND EXISTS (SELECT 1 FROM dbo.EnqMst
                         WHERE MTransNo = @MTransNo AND SubscID = @SubscID
                           AND DeleteStatus = ''N'' AND LockStatus = ''Y''))
        BEGIN
            SET @ID = 0; SET @Message = N''This enquiry is approved and cannot be edited.'';
        END
        ELSE IF (@Status = ''Insert'')');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%PROC%', @def);
    SET @def = STUFF(@def, @at, 6, 'ALTER');
    EXEC sys.sp_executesql @def;
    PRINT 'SP_EnqMst: an approved enquiry can no longer be edited.';
END
GO

/* ---------------------------------------------------------------------------
   4. Repair: OAs left with no current revision by an earlier amendment delete
   --------------------------------------------------------------------------- */
;WITH lost AS (
    SELECT o.SubscID, o.DocSeries, o.DocYear, o.DocNo
      FROM dbo.OAMst o
     WHERE o.DeleteStatus = 'N'
     GROUP BY o.SubscID, o.DocSeries, o.DocYear, o.DocNo
    HAVING SUM(CASE WHEN ISNULL(o.DocAmdStatus, 'N') = 'N' THEN 1 ELSE 0 END) = 0
), latest AS (
    SELECT o.MTransNo,
           ROW_NUMBER() OVER (PARTITION BY o.SubscID, o.DocSeries, o.DocYear, o.DocNo
                              ORDER BY o.DocAmdNo DESC) AS rn
      FROM dbo.OAMst o
      JOIN lost l ON l.SubscID = o.SubscID AND l.DocSeries = o.DocSeries
                 AND l.DocYear = o.DocYear AND l.DocNo = o.DocNo
     WHERE o.DeleteStatus = 'N'
)
UPDATE o SET DocAmdStatus = 'N'
  FROM dbo.OAMst o JOIN latest x ON x.MTransNo = o.MTransNo AND x.rn = 1;
PRINT 'OA revisions made current again: ' + CONVERT(VARCHAR(10), @@ROWCOUNT);
GO
