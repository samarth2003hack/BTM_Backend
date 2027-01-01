/* ---------------------------------------------------------------------------
   97_PlanAddOrders.sql
   Production Plan - add orders to an Approved / Released plan without
   reopening it, and three fixes around it.

   1. ProductionPlanJob: RunSeq (the running order on the hammer; NULL = JobSeq)
      + who added the job after approval, when and why. JobSeq stays the job's
      identity - job cards point at it - so an added job never renumbers others.
   2. SP_ProductionPlanAddJobs: appends jobs to an Approved / Released plan.
   3. SP_ProductionPlanMst: a Released plan can never go back to Draft
      (its job cards hang on its jobs).
   4. SP_ProductionPlanDays: job cards follow the plan's dates (Reschedule moved
      the plan but left the card on its old dates).
   5. SP_ProductionPlanRelease: a Released week accepts a late job card (a job
      added or moved into it).
   6. One-time: open job cards take the dates their plan holds now.

   Run BEFORE deploying the API:  sqlcmd -I -i 97_PlanAddOrders.sql
   Safe to run more than once. Existing procedures are patched in place.
   --------------------------------------------------------------------------- */
SET NOCOUNT ON;
GO

IF COL_LENGTH('dbo.ProductionPlanJob', 'RunSeq') IS NULL
    ALTER TABLE dbo.ProductionPlanJob ADD
        RunSeq      INT          NULL,
        AddPosition VARCHAR(10)  NULL,   -- Urgent | Normal (NULL = planned from the start)
        AddReason   VARCHAR(50)  NULL,
        AddedBy     INT          NULL,
        AddedOn     DATETIME2    NULL;
GO

CREATE OR ALTER PROCEDURE dbo.SP_ProductionPlanAddJobs
    @ID             INT             OUTPUT,
    @MTransNo       INT,
    @Jobs           NVARCHAR(MAX),          -- [{seq, partNo, dieNo, machineNo, daysRequired, fixedStart, lines:[...]}]
    @RunOrder       NVARCHAR(MAX),          -- [{seq, run}] for every job of the plan
    @Position       VARCHAR(10),
    @Reason         VARCHAR(50),
    @Remarks        VARCHAR(250),
    @UserNo         INT,
    @SubscID        INT,
    @Message        NVARCHAR(200)   OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @Message = N'';

    BEGIN TRY
        DECLARE @PlanNo VARCHAR(30), @PlanStatus VARCHAR(12);
        SELECT @PlanNo = PlanNo, @PlanStatus = PlanStatus FROM dbo.ProductionPlanMst
         WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';
        IF @PlanNo IS NULL BEGIN SET @Message = N'Production plan not found.'; RETURN; END;
        IF @PlanStatus NOT IN ('Approved', 'Released')
        BEGIN SET @Message = @PlanNo + N' is ' + @PlanStatus + N' - orders are added this way only to an approved or released plan.'; RETURN; END;
        IF ISNULL(@Position, '') NOT IN ('Urgent', 'Normal') BEGIN SET @Message = N'Select the position.'; RETURN; END;
        IF LTRIM(RTRIM(ISNULL(@Reason, ''))) = '' BEGIN SET @Message = N'Select the reason for adding.'; RETURN; END;
        IF ISJSON(ISNULL(@Jobs, N'')) = 0 OR ISJSON(ISNULL(@RunOrder, N'')) = 0 BEGIN SET @Message = N'Invalid job list.'; RETURN; END;

        DECLARE @J TABLE (JobSeq INT PRIMARY KEY, PartNo INT, DieNo INT, MachineNo INT, DaysRequired NUMERIC(9, 2),
                          FixedStart DATE, Lines NVARCHAR(MAX));
        INSERT INTO @J
        SELECT TRY_CONVERT(INT, JSON_VALUE(value, '$.seq')), TRY_CONVERT(INT, JSON_VALUE(value, '$.partNo')),
               NULLIF(TRY_CONVERT(INT, JSON_VALUE(value, '$.dieNo')), 0), NULLIF(TRY_CONVERT(INT, JSON_VALUE(value, '$.machineNo')), 0),
               ISNULL(TRY_CONVERT(NUMERIC(9, 2), JSON_VALUE(value, '$.daysRequired')), 0),
               TRY_CONVERT(DATE, NULLIF(JSON_VALUE(value, '$.fixedStart'), '')), JSON_QUERY(value, '$.lines')
          FROM OPENJSON(@Jobs);

        DECLARE @L TABLE (JobSeq INT, LineSlNo INT, OAYear INT, OANo INT, OAID INT, Grade VARCHAR(50),
                          PlanQty NUMERIC(14, 2), Rate NUMERIC(14, 2), RouteNo INT);
        INSERT INTO @L
        SELECT j.JobSeq, TRY_CONVERT(INT, JSON_VALUE(l.value, '$.slNo')), TRY_CONVERT(INT, JSON_VALUE(l.value, '$.oaYear')),
               TRY_CONVERT(INT, JSON_VALUE(l.value, '$.oaNo')), TRY_CONVERT(INT, JSON_VALUE(l.value, '$.oaId')),
               LEFT(LTRIM(RTRIM(ISNULL(JSON_VALUE(l.value, '$.grade'), ''))), 50),
               ISNULL(TRY_CONVERT(NUMERIC(14, 2), JSON_VALUE(l.value, '$.planQty')), 0),
               ISNULL(TRY_CONVERT(NUMERIC(14, 2), JSON_VALUE(l.value, '$.rate')), 0),
               NULLIF(TRY_CONVERT(INT, JSON_VALUE(l.value, '$.routeNo')), 0)
          FROM @J j CROSS APPLY OPENJSON(ISNULL(j.Lines, N'[]')) l;

        IF NOT EXISTS (SELECT 1 FROM @J) BEGIN SET @Message = N'Select at least one order.'; RETURN; END;
        IF EXISTS (SELECT 1 FROM @J WHERE ISNULL(PartNo, 0) <= 0 OR MachineNo IS NULL OR DieNo IS NULL OR DaysRequired <= 0)
        BEGIN SET @Message = N'Every added job needs its part, die, hammer and days.'; RETURN; END;
        IF EXISTS (SELECT 1 FROM @J j WHERE NOT EXISTS (SELECT 1 FROM @L l WHERE l.JobSeq = j.JobSeq))
        BEGIN SET @Message = N'Every job needs at least one line.'; RETURN; END;
        IF EXISTS (SELECT 1 FROM @L WHERE LineSlNo IS NULL OR PlanQty <= 0 OR Grade = '')
        BEGIN SET @Message = N'Every line needs its grade and a plan qty above zero.'; RETURN; END;
        IF EXISTS (SELECT 1 FROM @J j JOIN dbo.ProductionPlanJob p ON p.MTransNo = @MTransNo AND p.JobSeq = j.JobSeq AND p.DeleteStatus = 'N')
        BEGIN SET @Message = N'The plan changed while you were adding. Open it again.'; RETURN; END;

        DECLARE @BadOA VARCHAR(60);
        SELECT TOP (1) @BadOA = CONCAT(l.OAYear, '/', l.OANo, '/', l.OAID)
          FROM @L l JOIN @J j ON j.JobSeq = l.JobSeq
         WHERE NOT EXISTS (SELECT 1 FROM dbo.OAMst m
                             JOIN dbo.OADtl d ON d.MTransNo = m.MTransNo AND d.DeleteStatus = 'N'
                            WHERE m.SubscID = @SubscID AND m.DeleteStatus = 'N' AND m.DocAmdStatus = 'N'
                              AND m.DocYear = l.OAYear AND m.DocNo = l.OANo AND d.SlNo = l.OAID AND d.PartNo = j.PartNo);
        IF @BadOA IS NOT NULL
        BEGIN SET @Message = N'OA line ' + @BadOA + N' is not a live order line of its job''s part.'; RETURN; END;

        BEGIN TRANSACTION;
            INSERT INTO dbo.ProductionPlanJob
                   (MTransNo, JobSeq, PlanType, PartNo, DieNo, MachineNo, DaysRequired, FixedStart, Remarks,
                    CreatedBy, CreatedOn, SubscID, AddPosition, AddReason, AddedBy, AddedOn)
            SELECT @MTransNo, JobSeq, 'Main', PartNo, DieNo, MachineNo, DaysRequired, FixedStart,
                   NULLIF(LTRIM(RTRIM(@Remarks)), ''), @UserNo, SYSDATETIME(), @SubscID,
                   @Position, LTRIM(RTRIM(@Reason)), @UserNo, SYSDATETIME()
              FROM @J;

            INSERT INTO dbo.ProductionPlanLine
                   (MTransNo, JobSeq, LineSlNo, Source, OAYear, OANo, OAID, OALinkNo, Grade, PlanQty, Rate,
                    RouteNo, CreatedBy, CreatedOn, SubscID)
            SELECT @MTransNo, l.JobSeq, l.LineSlNo, 'OA', l.OAYear, l.OANo, l.OAID,
                   (SELECT TOP (1) d.TransSlNo FROM dbo.OAMst m
                      JOIN dbo.OADtl d ON d.MTransNo = m.MTransNo AND d.DeleteStatus = 'N'
                     WHERE m.SubscID = @SubscID AND m.DeleteStatus = 'N' AND m.DocAmdStatus = 'N'
                       AND m.DocYear = l.OAYear AND m.DocNo = l.OANo AND d.SlNo = l.OAID
                     ORDER BY m.MTransNo DESC),
                   l.Grade, l.PlanQty, l.Rate, l.RouteNo, @UserNo, SYSDATETIME(), @SubscID
              FROM @L l;

            UPDATE j SET RunSeq = r.run
              FROM dbo.ProductionPlanJob j
              JOIN (SELECT TRY_CONVERT(INT, JSON_VALUE(value, '$.seq')) AS seq,
                           TRY_CONVERT(INT, JSON_VALUE(value, '$.run')) AS run FROM OPENJSON(@RunOrder)) r ON r.seq = j.JobSeq
             WHERE j.MTransNo = @MTransNo AND j.DeleteStatus = 'N';

            INSERT INTO dbo.ProductionPlanReschedule (MTransNo, JobSeq, FromText, ToText, Reason, CreatedBy, CreatedOn, SubscID)
            SELECT @MTransNo, JobSeq, 'Added', @Position,
                   LEFT(LTRIM(RTRIM(@Reason)) + CASE WHEN LTRIM(RTRIM(ISNULL(@Remarks, ''))) = '' THEN '' ELSE ': ' + LTRIM(RTRIM(@Remarks)) END, 250),
                   @UserNo, SYSDATETIME(), @SubscID
              FROM @J;

            UPDATE dbo.ProductionPlanMst
               SET LockCounter = LockCounter + 1, ModifiedBy = @UserNo, ModifiedOn = SYSDATETIME()
             WHERE MTransNo = @MTransNo;
        COMMIT TRANSACTION;

        SET @ID = @MTransNo;
        SET @Message = N'Orders added to ' + @PlanNo + N'.';
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        SET @ID = 0;
        SET @Message = ERROR_MESSAGE();
        THROW;
    END CATCH
END
GO

-- 3 / 4 / 5: patch the live procedures in place, each only once.
DECLARE @P TABLE (Name SYSNAME, OldText NVARCHAR(400), NewText NVARCHAR(MAX));
INSERT INTO @P VALUES
('SP_ProductionPlanMst',
 N'@CurStatus IN (''Released'', ''Closed'') AND ISNULL(@RevNo, 0) = @CurRev',
 N'@CurStatus IN (''Released'', ''Closed'') /* SQL97: never back to Draft */'),
('SP_ProductionPlanRelease',
 N'''Open'') <> ''Firm''',
 N'''Open'') NOT IN (''Firm'', ''Released'') /* SQL97: a released week takes late cards */'),
('SP_ProductionPlanDays',
 N'COMMIT TRANSACTION;',
 N'/* SQL97: open job cards follow the plan''s dates */
            UPDATE j SET PlannedStart = d.F, PlannedEnd = d.T
              FROM dbo.JobCardMst j
              JOIN (SELECT JobSeq, LineSlNo, MIN(PlanDate) AS F, MAX(PlanDate) AS T
                      FROM dbo.ProductionPlanDay WHERE MTransNo = @MTransNo GROUP BY JobSeq, LineSlNo) d
                ON d.JobSeq = j.PlanJobSeq AND d.LineSlNo = j.PlanLineSlNo
             WHERE j.PlanID = @MTransNo AND j.SubscID = @SubscID AND j.DeleteStatus = ''N''
               AND (ISNULL(j.PlannedStart, ''19000101'') <> d.F OR ISNULL(j.PlannedEnd, ''19000101'') <> d.T)
               AND NOT EXISTS (SELECT 1 FROM dbo.VW_JobCardSummary s
                                WHERE s.JobCardTransNo = j.MTransNo AND s.JobStatus = ''Completed'');
        COMMIT TRANSACTION;');

DECLARE @Name SYSNAME, @Old NVARCHAR(400), @New NVARCHAR(MAX), @d NVARCHAR(MAX), @cr INT, @hits INT;
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT Name, OldText, NewText FROM @P;
OPEN c;
FETCH NEXT FROM c INTO @Name, @Old, @New;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @d = OBJECT_DEFINITION(OBJECT_ID('dbo.' + @Name));
    SET @hits = (LEN(@d + N'|') - LEN(REPLACE(@d, @Old, N'') + N'|')) / LEN(@Old);
    SET @cr = PATINDEX('%CREATE%PROCEDURE%', @d);
    IF @d IS NULL
        RAISERROR('%s not found - run SQL 59 first.', 16, 1, @Name);
    ELSE IF CHARINDEX('SQL97', @d) > 0
        PRINT @Name + ' already patched.';
    ELSE IF @hits <> 1 OR @cr = 0
        RAISERROR('%s has an unexpected shape - not patched. Send it to the developer.', 16, 1, @Name);
    ELSE
    BEGIN
        SET @d = REPLACE(@d, @Old, @New);
        SET @d = STUFF(@d, @cr, LEN('CREATE'), N'ALTER');
        SET @d = REPLACE(@d, N'ALTER OR ALTER', N'ALTER');
        EXEC sys.sp_executesql @d;
        PRINT @Name + ' patched.';
    END;
    FETCH NEXT FROM c INTO @Name, @Old, @New;
END;
CLOSE c; DEALLOCATE c;
GO

-- 6: cards released before this fix take the dates their plan holds now.
UPDATE j SET PlannedStart = d.F, PlannedEnd = d.T
  FROM dbo.JobCardMst j
  JOIN (SELECT MTransNo, JobSeq, LineSlNo, MIN(PlanDate) AS F, MAX(PlanDate) AS T
          FROM dbo.ProductionPlanDay GROUP BY MTransNo, JobSeq, LineSlNo) d
    ON d.MTransNo = j.PlanID AND d.JobSeq = j.PlanJobSeq AND d.LineSlNo = j.PlanLineSlNo
 WHERE j.DeleteStatus = 'N'
   AND (ISNULL(j.PlannedStart, '19000101') <> d.F OR ISNULL(j.PlannedEnd, '19000101') <> d.T)
   AND NOT EXISTS (SELECT 1 FROM dbo.VW_JobCardSummary s WHERE s.JobCardTransNo = j.MTransNo AND s.JobStatus = 'Completed');
PRINT CONCAT('Job cards put on their plan''s dates: ', @@ROWCOUNT);
PRINT '97_PlanAddOrders.sql done.';
GO
