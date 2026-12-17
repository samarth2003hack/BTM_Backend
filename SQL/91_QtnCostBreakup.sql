/* ============================================================================
   91_QtnCostBreakup.sql  (idempotent - safe to run more than once)

   Optional cost break-up (Rs/Kg) on a quotation, as on the old Excel sheet.

   Per quotation (QtnCostMst, one row per QtnMst.MTransNo):
     CostBreakup  'Y' = this quotation carries a break-up (default 'N';
                  every existing quotation has no row, so it stays as it is)
     PrintCost    'Y' = print the break-up block and the line weights
     HeatTreatNote  the label of the heat-treatment head ("Normalizing Only")

   Per grade on the quotation (QtnCostGrade), everything typed in Rs/Kg:
     RM landed, cutting, forging, heat treatment, grinding / dress-up,
     shot blasting, coining, rejection allowance, OH & margin, scrap recovery.
   Only two figures are worked out (here, and in the page's QtnCost.calc):
       TotalCost = sum of the seven cost heads
       FinalCost = TotalCost + RejAmt + OHAmt - ScrapRecovery

   Per line (QtnCostLine, keyed by part + grade): Comp / Cut / Gross weight
   in kg, typed, for the print only. The line's rate is NOT worked out from
   the cost - QtnDtl.Rate stays the rate that is typed on the line.

   SP_QtnCost saves the whole break-up of one quotation at a time (the grade
   and line rows are replaced). The quotation page calls it after the header
   and lines are saved, with the header's MTransNo - an amendment is a new
   MTransNo, so it gets its own copy.

   No menu change. Run BEFORE the new API is deployed.
   ============================================================================ */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------------------------------------------------------------------------
   1. Tables
   --------------------------------------------------------------------------- */
IF OBJECT_ID('dbo.QtnCostMst', 'U') IS NULL
CREATE TABLE dbo.QtnCostMst (
    MTransNo        INT             NOT NULL CONSTRAINT PK_QtnCostMst PRIMARY KEY,   -- QtnMst.MTransNo
    CostBreakup     CHAR(1)         NOT NULL CONSTRAINT DF_QtnCostMst_On DEFAULT ('N'),
    PrintCost       CHAR(1)         NOT NULL CONSTRAINT DF_QtnCostMst_Print DEFAULT ('Y'),
    HeatTreatNote   VARCHAR(60)     NULL,
    SystemIP        VARCHAR(50)     NULL,
    CreatedBy       INT             NULL,
    CreatedOn       DATETIME2       NULL,
    ModifiedBy      INT             NULL,
    ModifiedOn      DATETIME2       NULL,
    SubscID         INT             NOT NULL
);
GO
IF OBJECT_ID('dbo.QtnCostGrade', 'U') IS NULL
CREATE TABLE dbo.QtnCostGrade (
    TransSlNo       INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_QtnCostGrade PRIMARY KEY,
    MTransNo        INT             NOT NULL,
    SlNo            INT             NOT NULL,
    Grade           VARCHAR(100)    NOT NULL,
    RMCost          NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_RM DEFAULT (0),
    CuttingCost     NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_Cut DEFAULT (0),
    ForgingCost     NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_Forg DEFAULT (0),
    HeatTreatCost   NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_HT DEFAULT (0),
    GrindingCost    NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_Grd DEFAULT (0),
    ShotBlastCost   NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_SB DEFAULT (0),
    CoiningCost     NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_Coin DEFAULT (0),
    TotalCost       NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_Tot DEFAULT (0),
    RejAmt          NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_Rej DEFAULT (0),
    OHAmt           NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_OH DEFAULT (0),
    ScrapRecovery   NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_Scr DEFAULT (0),
    FinalCost       NUMERIC(12, 2)  NOT NULL CONSTRAINT DF_QtnCostGrade_Fin DEFAULT (0),
    SubscID         INT             NOT NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_QtnCostGrade_MTransNo')
    CREATE INDEX IX_QtnCostGrade_MTransNo ON dbo.QtnCostGrade (MTransNo);
GO
IF OBJECT_ID('dbo.QtnCostLine', 'U') IS NULL
CREATE TABLE dbo.QtnCostLine (
    TransSlNo       INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_QtnCostLine PRIMARY KEY,
    MTransNo        INT             NOT NULL,
    SlNo            INT             NOT NULL,
    PartNo          INT             NOT NULL,
    Grade           VARCHAR(100)    NOT NULL,
    CompWt          NUMERIC(12, 3)  NOT NULL CONSTRAINT DF_QtnCostLine_Comp DEFAULT (0),
    CutWt           NUMERIC(12, 3)  NOT NULL CONSTRAINT DF_QtnCostLine_Cut DEFAULT (0),
    GrossWt         NUMERIC(12, 3)  NOT NULL CONSTRAINT DF_QtnCostLine_Gross DEFAULT (0),
    SubscID         INT             NOT NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_QtnCostLine_MTransNo')
    CREATE INDEX IX_QtnCostLine_MTransNo ON dbo.QtnCostLine (MTransNo);
GO

/* ---------------------------------------------------------------------------
   2. SP_QtnCost - save the whole break-up of one quotation
      @GradesJson = [{"grade":"EN9","rmCost":90,"cuttingCost":2,"forgingCost":26,
                      "heatTreatCost":0,"grindingCost":2,"shotBlastCost":2,
                      "coiningCost":0,"rejAmt":1.22,"ohAmt":18.48,
                      "scrapRecovery":2.4}, ...]
      @LinesJson  = [{"partNo":12,"grade":"EN9","compWt":0.13,"cutWt":0.16,
                      "grossWt":0.169}, ...]
      The total and the final cost are worked out here, so what is stored
      always follows the formula.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.SP_QtnCost
    @ID             INT OUTPUT,
    @MTransNo       INT,
    @CostBreakup    CHAR(1),
    @PrintCost      CHAR(1),
    @HeatTreatNote  VARCHAR(60),
    @GradesJson     NVARCHAR(MAX),
    @LinesJson      NVARCHAR(MAX),
    @SystemIP       VARCHAR(50),
    @UserNo         INT,
    @SubscID        INT,
    @Message        NVARCHAR(200) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @CostBreakup = CASE WHEN @CostBreakup = 'Y' THEN 'Y' ELSE 'N' END;
    SET @PrintCost = CASE WHEN @PrintCost = 'N' THEN 'N' ELSE 'Y' END;

    DECLARE @Lock CHAR(1), @AmdStatus CHAR(1);
    SELECT @Lock = ISNULL(LockStatus, 'N'), @AmdStatus = ISNULL(DocAmdStatus, 'N') FROM dbo.QtnMst
     WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';
    IF @@ROWCOUNT = 0
    BEGIN SET @Message = 'Quotation not found.'; RETURN; END
    IF @AmdStatus = 'Y'
    BEGIN SET @Message = 'This revision has been superseded by an amendment, so its cost break-up cannot change.'; RETURN; END
    IF @Lock = 'Y'
    BEGIN SET @Message = 'This quotation is approved - amend it to change the cost break-up.'; RETURN; END
    -- The page writes the break-up while the quotation is still a draft and
    -- submits it last, so a submitted one is never changed under review.
    IF @Lock = 'S'
    BEGIN SET @Message = 'This quotation is submitted for approval - its cost break-up cannot change now.'; RETURN; END
    IF ISJSON(ISNULL(@GradesJson, '[]')) = 0 OR ISJSON(ISNULL(@LinesJson, '[]')) = 0
    BEGIN SET @Message = 'Invalid cost break-up.'; RETURN; END

    DECLARE @Grades TABLE (
        SlNo INT IDENTITY(1, 1), Grade VARCHAR(100),
        RMCost NUMERIC(12, 2), CuttingCost NUMERIC(12, 2), ForgingCost NUMERIC(12, 2),
        HeatTreatCost NUMERIC(12, 2), GrindingCost NUMERIC(12, 2), ShotBlastCost NUMERIC(12, 2),
        CoiningCost NUMERIC(12, 2), RejAmt NUMERIC(12, 2), OHAmt NUMERIC(12, 2), ScrapRecovery NUMERIC(12, 2),
        TotalCost NUMERIC(12, 2) NULL, FinalCost NUMERIC(12, 2) NULL);
    DECLARE @Lines TABLE (
        SlNo INT IDENTITY(1, 1), PartNo INT, Grade VARCHAR(100),
        CompWt NUMERIC(12, 3), CutWt NUMERIC(12, 3), GrossWt NUMERIC(12, 3));

    INSERT INTO @Grades (Grade, RMCost, CuttingCost, ForgingCost, HeatTreatCost, GrindingCost, ShotBlastCost,
                         CoiningCost, RejAmt, OHAmt, ScrapRecovery)
    SELECT LTRIM(RTRIM(ISNULL(j.grade, ''))), ISNULL(j.rmCost, 0), ISNULL(j.cuttingCost, 0), ISNULL(j.forgingCost, 0),
           ISNULL(j.heatTreatCost, 0), ISNULL(j.grindingCost, 0), ISNULL(j.shotBlastCost, 0),
           ISNULL(j.coiningCost, 0), ISNULL(j.rejAmt, 0), ISNULL(j.ohAmt, 0), ISNULL(j.scrapRecovery, 0)
      FROM OPENJSON(ISNULL(@GradesJson, '[]')) WITH (
             grade VARCHAR(100) '$.grade', rmCost NUMERIC(12, 2) '$.rmCost', cuttingCost NUMERIC(12, 2) '$.cuttingCost',
             forgingCost NUMERIC(12, 2) '$.forgingCost', heatTreatCost NUMERIC(12, 2) '$.heatTreatCost',
             grindingCost NUMERIC(12, 2) '$.grindingCost', shotBlastCost NUMERIC(12, 2) '$.shotBlastCost',
             coiningCost NUMERIC(12, 2) '$.coiningCost', rejAmt NUMERIC(12, 2) '$.rejAmt',
             ohAmt NUMERIC(12, 2) '$.ohAmt', scrapRecovery NUMERIC(12, 2) '$.scrapRecovery') j;

    INSERT INTO @Lines (PartNo, Grade, CompWt, CutWt, GrossWt)
    SELECT ISNULL(j.partNo, 0), LTRIM(RTRIM(ISNULL(j.grade, ''))), ISNULL(j.compWt, 0), ISNULL(j.cutWt, 0), ISNULL(j.grossWt, 0)
      FROM OPENJSON(ISNULL(@LinesJson, '[]')) WITH (
             partNo INT '$.partNo', grade VARCHAR(100) '$.grade', compWt NUMERIC(12, 3) '$.compWt',
             cutWt NUMERIC(12, 3) '$.cutWt', grossWt NUMERIC(12, 3) '$.grossWt') j;

    IF EXISTS (SELECT 1 FROM @Grades WHERE Grade = '')
    BEGIN SET @Message = 'Every cost column needs a grade.'; RETURN; END
    IF EXISTS (SELECT 1 FROM @Grades GROUP BY Grade HAVING COUNT(*) > 1)
    BEGIN SET @Message = 'The same grade has two cost columns.'; RETURN; END
    IF EXISTS (SELECT 1 FROM @Grades
                WHERE RMCost < 0 OR CuttingCost < 0 OR ForgingCost < 0 OR HeatTreatCost < 0 OR GrindingCost < 0
                   OR ShotBlastCost < 0 OR CoiningCost < 0 OR RejAmt < 0 OR OHAmt < 0 OR ScrapRecovery < 0)
    BEGIN SET @Message = 'Cost figures cannot be negative.'; RETURN; END
    IF EXISTS (SELECT 1 FROM @Lines WHERE PartNo <= 0 OR Grade = '')
    BEGIN SET @Message = 'Every weight row needs a part and a grade.'; RETURN; END
    IF EXISTS (SELECT 1 FROM @Lines GROUP BY PartNo, Grade HAVING COUNT(*) > 1)
    BEGIN SET @Message = 'The same part and grade has two weight rows.'; RETURN; END
    IF EXISTS (SELECT 1 FROM @Lines WHERE CompWt < 0 OR CutWt < 0 OR GrossWt < 0)
    BEGIN SET @Message = 'Weights cannot be negative.'; RETURN; END

    -- The two worked figures (same as the page's QtnCost.calc).
    UPDATE @Grades SET TotalCost = RMCost + CuttingCost + ForgingCost + HeatTreatCost + GrindingCost
                                 + ShotBlastCost + CoiningCost;
    UPDATE @Grades SET FinalCost = TotalCost + RejAmt + OHAmt - ScrapRecovery;
    -- Only a break-up in use has to add up; one switched off is kept as typed.
    IF @CostBreakup = 'Y' AND EXISTS (SELECT 1 FROM @Grades WHERE FinalCost < 0)
    BEGIN SET @Message = 'Scrap recovery cannot be more than the cost it is taken from.'; RETURN; END

    BEGIN TRY
        -- Its own transaction, or a savepoint inside the caller's (never ends the caller's).
        DECLARE @tc INT = @@TRANCOUNT;
        IF @tc = 0 BEGIN TRANSACTION; ELSE SAVE TRANSACTION QC91;

        IF EXISTS (SELECT 1 FROM dbo.QtnCostMst WHERE MTransNo = @MTransNo)
            UPDATE dbo.QtnCostMst
               SET CostBreakup = @CostBreakup, PrintCost = @PrintCost,
                   HeatTreatNote = NULLIF(LTRIM(RTRIM(ISNULL(@HeatTreatNote, ''))), ''),
                   SystemIP = @SystemIP, ModifiedBy = @UserNo, ModifiedOn = GETDATE()
             WHERE MTransNo = @MTransNo;
        ELSE
            INSERT INTO dbo.QtnCostMst
                (MTransNo, CostBreakup, PrintCost, HeatTreatNote, SystemIP, CreatedBy, CreatedOn, SubscID)
            VALUES
                (@MTransNo, @CostBreakup, @PrintCost,
                 NULLIF(LTRIM(RTRIM(ISNULL(@HeatTreatNote, ''))), ''),
                 @SystemIP, @UserNo, GETDATE(), @SubscID);

        DELETE FROM dbo.QtnCostGrade WHERE MTransNo = @MTransNo;
        DELETE FROM dbo.QtnCostLine WHERE MTransNo = @MTransNo;

        INSERT INTO dbo.QtnCostGrade
            (MTransNo, SlNo, Grade, RMCost, CuttingCost, ForgingCost, HeatTreatCost, GrindingCost, ShotBlastCost,
             CoiningCost, TotalCost, RejAmt, OHAmt, ScrapRecovery, FinalCost, SubscID)
        SELECT @MTransNo, SlNo, Grade, RMCost, CuttingCost, ForgingCost, HeatTreatCost, GrindingCost, ShotBlastCost,
               CoiningCost, TotalCost, RejAmt, OHAmt, ScrapRecovery, FinalCost, @SubscID
          FROM @Grades;

        INSERT INTO dbo.QtnCostLine (MTransNo, SlNo, PartNo, Grade, CompWt, CutWt, GrossWt, SubscID)
        SELECT @MTransNo, SlNo, PartNo, Grade, CompWt, CutWt, GrossWt, @SubscID FROM @Lines;

        IF @tc = 0 COMMIT TRANSACTION;
        SET @ID = @MTransNo;
        SET @Message = 'Cost break-up saved.';
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
        BEGIN
            IF @tc = 0 ROLLBACK TRANSACTION;
            ELSE IF XACT_STATE() = 1 ROLLBACK TRANSACTION QC91;
        END
        SET @ID = 0; SET @Message = ERROR_MESSAGE();
    END CATCH
END
GO

PRINT '91_QtnCostBreakup.sql done.';
GO
