/* ============================================================================
   87_PMPeriodicSheet.sql  (idempotent)

   Half-yearly and yearly PM get their own sheet and page.

   Before: a machine's monthly PM Check Sheet held every point due that month -
   daily, weekly, monthly AND the half-yearly / yearly ones - in one document.

   Now PMSheetMst.SheetType splits them:
     'M'  PM Check Sheet (Maintenance > PM Check Sheet)            - Daily, Weekly, Monthly
     'P'  Half-Yearly / Yearly PM (Maintenance > Half-Yearly / Yearly PM)
          - the half-yearly and yearly points due that month, or overdue / never done.
   One sheet of each type per machine per month, each with its own number
   series (PM-2627-0001 / PMHY-2627-0001), approval and print. "Last done" and
   "next due" read the results of both, so nothing is missed or counted twice.

   Existing sheets become type 'M' and keep everything they hold (older ones
   may contain half-yearly / yearly results, which still count as last done).

   Also adds the page to the Maintenance menu with full access ('A') on every
   access template that holds grants, like every new page.
   ============================================================================ */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF COL_LENGTH('dbo.PMSheetMst', 'SheetType') IS NULL
    ALTER TABLE dbo.PMSheetMst ADD SheetType CHAR(1) NOT NULL
        CONSTRAINT DF_PMSheetMst_SheetType DEFAULT ('M') WITH VALUES;
GO
IF OBJECT_ID('dbo.CK_PMSheetMst_SheetType', 'C') IS NULL
    ALTER TABLE dbo.PMSheetMst ADD CONSTRAINT CK_PMSheetMst_SheetType CHECK (SheetType IN ('M', 'P'));
GO
IF EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_PMSheetMst_MachineMonth' AND object_id = OBJECT_ID('dbo.PMSheetMst'))
   AND NOT EXISTS (SELECT 1 FROM sys.index_columns ic JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                    JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
                   WHERE i.name = 'UX_PMSheetMst_MachineMonth' AND c.name = 'SheetType')
    DROP INDEX UX_PMSheetMst_MachineMonth ON dbo.PMSheetMst;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_PMSheetMst_MachineMonth' AND object_id = OBJECT_ID('dbo.PMSheetMst'))
    CREATE UNIQUE INDEX UX_PMSheetMst_MachineMonth ON dbo.PMSheetMst (SubscID, MachineNo, [Year], [Month], SheetType)
        WHERE DeleteStatus = 'N';
GO
CREATE OR ALTER PROCEDURE dbo.SP_PMSheet
    @ID             INT             OUTPUT,
    @MTransNo       INT,
    @MachineNo      INT,
    @Year           INT,
    @Month          INT,
    @Remarks        VARCHAR(500),
    @PointsJson     NVARCHAR(MAX),
    @EntriesJson    NVARCHAR(MAX),
    @DaysJson       NVARCHAR(MAX),
    @RemarksJson    NVARCHAR(MAX),
    @SystemIP       VARCHAR(20),
    @UserNo         INT,
    @DeleteReason   VARCHAR(250),
    @SubscID        INT,
    @Status         VARCHAR(20),    -- 'Insert' | 'Update' | 'Delete'
    @Message        NVARCHAR(400)   OUTPUT,
    @SheetType      CHAR(1)         = 'M'   -- SQL 87: 'M' Daily/Weekly/Monthly sheet, 'P' Half-Yearly/Yearly sheet
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @ID = 0;
    SET @Message = N'';

    DECLARE @DeptSupBy INT;

    IF (@Status IN ('Update', 'Delete'))
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dbo.PMSheetMst
                        WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
        BEGIN SET @Message = N'Check sheet not found.'; RETURN; END

        SELECT @DeptSupBy = DeptSupBy FROM dbo.PMSheetMst WHERE MTransNo = @MTransNo;

        IF (@DeptSupBy IS NOT NULL)
        BEGIN
            SET @Message = CASE WHEN @Status = 'Delete'
                                THEN N'An approved check sheet cannot be deleted.'
                                ELSE N'This check sheet is approved and locked.' END;
            RETURN;
        END
    END

    IF (@Status = 'Delete')
    BEGIN
        BEGIN TRY
            BEGIN TRANSACTION;
            UPDATE dbo.PMSheetMst
               SET DeleteStatus = 'Y',
                   DeleteReason = ISNULL(NULLIF(LTRIM(RTRIM(@DeleteReason)), ''), 'No reason provided'),
                   SystemIP     = @SystemIP,
                   ModifiedBy   = @UserNo,
                   ModifiedOn   = SYSDATETIME()
             WHERE MTransNo = @MTransNo;

            UPDATE dbo.BreakdownMst SET PMSheetNo = NULL WHERE PMSheetNo = @MTransNo;
            COMMIT TRANSACTION;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            THROW;
        END CATCH

        SET @ID = @MTransNo;
        SET @Message = N'Check sheet deleted successfully.';
        RETURN;
    END

    IF (@Status NOT IN ('Insert', 'Update'))
    BEGIN SET @Message = N'Invalid status.'; RETURN; END

    DECLARE @ChecklistNo INT, @MachineCode VARCHAR(20);
    SET @SheetType = CASE WHEN @SheetType = 'P' THEN 'P' ELSE 'M' END;

    IF (@Status = 'Insert')
    BEGIN
        SELECT @MachineCode = MachineCode FROM dbo.MachineMst
         WHERE MTransNo = @MachineNo AND SubscID = @SubscID AND ISNULL(DeleteStatus, 'N') = 'N';
        IF (@MachineCode IS NULL)
        BEGIN SET @Message = N'Select a machine.'; RETURN; END
        IF (@Year IS NULL OR @Month NOT BETWEEN 1 AND 12)
        BEGIN SET @Message = N'Select the month.'; RETURN; END
        IF (DATEFROMPARTS(@Year, @Month, 1) > CAST(GETDATE() AS DATE))
        BEGIN SET @Message = N'A check sheet cannot be opened for a future month.'; RETURN; END

        -- One sheet of each type per machine + month (SQL 87).
        IF EXISTS (SELECT 1 FROM dbo.PMSheetMst
                    WHERE SubscID = @SubscID AND MachineNo = @MachineNo AND [Year] = @Year
                      AND [Month] = @Month AND DeleteStatus = 'N' AND ISNULL(SheetType, 'M') = @SheetType)
        BEGIN SET @Message = N'duplicate fields'; RETURN; END

        SELECT TOP (1) @ChecklistNo = c.MTransNo
          FROM dbo.PMChecklistMst c
          JOIN dbo.PMChecklistMachine cm ON cm.ChecklistNo = c.MTransNo
         WHERE c.SubscID = @SubscID AND c.DeleteStatus = 'N' AND c.LockStatus = 'Y'
           AND cm.MachineNo = @MachineNo
         ORDER BY c.MTransNo;
        IF (@ChecklistNo IS NULL)
        BEGIN SET @Message = N'No active PM checklist covers ' + CONVERT(NVARCHAR(20), @MachineCode) + N'.'; RETURN; END

        IF NOT EXISTS (SELECT 1 FROM OPENJSON(ISNULL(@PointsJson, N'[]')))
        BEGIN
            SET @Message = CASE WHEN @SheetType = 'P'
                                THEN N'No half-yearly or yearly check point is due for ' + CONVERT(NVARCHAR(20), @MachineCode) + N' this month.'
                                ELSE N'No check point of the checklist is due this month.' END;
            RETURN;
        END
    END

    BEGIN TRY
        BEGIN TRANSACTION;

        IF (@Status = 'Insert')
        BEGIN
            DECLARE @FY CHAR(4) = dbo.FN_FYCode(DATEFROMPARTS(@Year, @Month, 1));
            -- Own number series per type: PM-2627-0001 (monthly), PMHY-2627-0001 (half-yearly / yearly).
            DECLARE @Prefix VARCHAR(10) = CASE WHEN @SheetType = 'P' THEN 'PMHY-' ELSE 'PM-' END + @FY + '-';
            DECLARE @Next INT;
            SELECT @Next = ISNULL(MAX(TRY_CONVERT(INT, SUBSTRING(SheetNo, LEN(@Prefix) + 1, 10))), 0) + 1
              FROM dbo.PMSheetMst WITH (UPDLOCK, HOLDLOCK)
             WHERE SubscID = @SubscID AND SheetNo LIKE @Prefix + '%';

            INSERT INTO dbo.PMSheetMst
                (SheetNo, MachineNo, ChecklistNo, DocNo, RevNo, RevDate, [Year], [Month], Remarks,
                 SystemIP, CreatedBy, CreatedOn, DeleteStatus, LockStatus, LockCounter, SubscID, SheetType)
            SELECT @Prefix + RIGHT('0000' + CONVERT(VARCHAR(10), @Next), CASE WHEN @Next > 9999 THEN LEN(@Next) ELSE 4 END),
                   @MachineNo, c.MTransNo, c.DocNo, c.RevNo, c.RevDate, @Year, @Month,
                   NULLIF(LTRIM(RTRIM(@Remarks)), ''),
                   @SystemIP, @UserNo, SYSDATETIME(), 'N', 'N', 1, @SubscID, @SheetType
              FROM dbo.PMChecklistMst c
             WHERE c.MTransNo = @ChecklistNo;

            SET @MTransNo = CONVERT(INT, SCOPE_IDENTITY());

            INSERT INTO dbo.PMSheetPoint (MTransNo, PointNo, SlNo, [CheckPoint], Frequency, Category)
            SELECT @MTransNo, pointNo, slNo, [checkPoint], frequency, category
              FROM OPENJSON(@PointsJson)
              WITH (pointNo INT, slNo INT, [checkPoint] VARCHAR(200), frequency VARCHAR(20), category VARCHAR(20));
        END
        ELSE
        BEGIN
            UPDATE dbo.PMSheetMst
               SET Remarks     = NULLIF(LTRIM(RTRIM(@Remarks)), ''),
                   SystemIP    = @SystemIP,
                   ModifiedBy  = @UserNo,
                   ModifiedOn  = SYSDATETIME(),
                   LockCounter = ISNULL(LockCounter, 0) + 1
             WHERE MTransNo = @MTransNo;

            DELETE FROM dbo.PMSheetEntry WHERE MTransNo = @MTransNo;
            DELETE FROM dbo.PMSheetDay   WHERE MTransNo = @MTransNo;
        END

        INSERT INTO dbo.PMSheetEntry (MTransNo, PointNo, Slot, EntryStatus, DoneOn, DoneBy)
        SELECT @MTransNo, e.pointNo, e.slot, e.status, e.doneOn, NULLIF(e.doneBy, 0)
          FROM OPENJSON(ISNULL(@EntriesJson, N'[]'))
          WITH (pointNo INT, slot INT, status VARCHAR(3), doneOn DATE, doneBy INT) e
         WHERE EXISTS (SELECT 1 FROM dbo.PMSheetPoint p WHERE p.MTransNo = @MTransNo AND p.PointNo = e.pointNo);

        INSERT INTO dbo.PMSheetDay (MTransNo, DayNo, IsIdle, OperatorNo)
        SELECT @MTransNo, d.[day], ISNULL(d.idle, 0), NULLIF(d.operatorNo, 0)
          FROM OPENJSON(ISNULL(@DaysJson, N'[]'))
          WITH ([day] INT, idle BIT, operatorNo INT) d;

        UPDATE p
           SET Remarks = r.remarks
          FROM dbo.PMSheetPoint p
          LEFT JOIN OPENJSON(ISNULL(@RemarksJson, N'[]'))
               WITH (pointNo INT, remarks VARCHAR(1000)) r ON r.pointNo = p.PointNo
         WHERE p.MTransNo = @MTransNo;

        COMMIT TRANSACTION;

        SET @ID = @MTransNo;
        SET @Message = CASE WHEN @Status = 'Insert' THEN N'Check sheet saved successfully.'
                            ELSE N'Check sheet updated successfully.' END;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        SET @ID = 0; SET @Message = ERROR_MESSAGE(); THROW;
    END CATCH
END
GO

/* Menu: Maintenance > Half-Yearly / Yearly PM, right after PM Check Sheet. */
SET NOCOUNT ON;
IF NOT EXISTS (SELECT 1 FROM dbo.Menulist WHERE ModulePage = 'Modules/Maintenance/PMPeriodicSheet.html')
BEGIN
    INSERT INTO dbo.Menulist (MTransNo, Category, CSLNo, Section, SSLNo, ModuleName, MSLNo, ModuleIcon, ModulePage)
    SELECT ISNULL(MAX(m.MTransNo), 0) + 1, 'EMS', 1, 'Maintenance',
           ISNULL((SELECT TOP (1) SSLNo FROM dbo.Menulist WHERE Section = 'Maintenance'), 8),
           'Half-Yearly / Yearly PM', 15, 'bi-calendar2-check', 'Modules/Maintenance/PMPeriodicSheet.html'
      FROM dbo.Menulist m;
    PRINT 'Menu row added: Maintenance > Half-Yearly / Yearly PM.';
END
INSERT INTO dbo.AccessTemplate (TemplateName, Department, ModuleNo, AuthType, MyFavorite, SubscID)
SELECT T.TemplateName, T.Department, M.MTransNo, 'A', 'N', T.SubscID
  FROM (SELECT TemplateName, SubscID, MAX(Department) AS Department
          FROM dbo.AccessTemplate WHERE TemplateName IS NOT NULL
         GROUP BY TemplateName, SubscID) T
 CROSS JOIN (SELECT MTransNo FROM dbo.Menulist WHERE ModulePage = 'Modules/Maintenance/PMPeriodicSheet.html') M
 WHERE NOT EXISTS (SELECT 1 FROM dbo.AccessTemplate A
                    WHERE A.TemplateName = T.TemplateName AND A.SubscID = T.SubscID AND A.ModuleNo = M.MTransNo);
PRINT CONVERT(VARCHAR(10), @@ROWCOUNT) + ' access grant(s) added.';
GO
