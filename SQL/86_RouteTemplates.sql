/* ============================================================================
   86_RouteTemplates.sql  (idempotent)

   Route templates for the Routing Chart. Most parts follow the same route
   (Cutting -> Heating -> Forging -> Trimming -> Shot Blasting -> Inspection),
   so a route can be kept once as a TEMPLATE and turned into a part's route in
   one step.

   * RouteTemplateMst / RouteTemplateDtl hold the template: name, batch qty,
     post-forging days, and the ordered steps (operation, machine, time per
     batch, set-up minutes). A template belongs to no part.
   * Templates live in their own tables on purpose: the Production Plan, Job
     Card, the die-type lookup and every route report read RoutingChartMst, so
     none of them ever sees a template.
   * "Apply to parts" (api/RouteTemplate/Apply) creates an ordinary route for
     each grade of each chosen part through the normal route procedures
     (SP_RoutingChartMst / SP_RoutingChartSteps / SP_RoutingChartPlanFields),
     so every route rule still applies. Each created route is the part's own
     copy: changing it later changes only that part; changing the template
     changes no existing route.

   SP_RouteTemplate checks a template like a route: name unique, batch qty
   above zero, at least one step, every step a valid operation on a machine
   mapped to it, with time above zero.
   ============================================================================ */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF OBJECT_ID('dbo.RouteTemplateMst', 'U') IS NULL
CREATE TABLE dbo.RouteTemplateMst
(
    MTransNo       INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_RouteTemplateMst PRIMARY KEY,
    TemplateName   VARCHAR(100)  NOT NULL,
    BatchQty       INT           NOT NULL,
    PostForgeDays  INT           NOT NULL CONSTRAINT DF_RouteTemplateMst_PostForge DEFAULT (0),
    Remarks        VARCHAR(250)  NULL,
    CreatedBy      INT           NULL,
    CreatedOn      DATETIME2     NULL,
    ModifiedBy     INT           NULL,
    ModifiedOn     DATETIME2     NULL,
    DeleteStatus   CHAR(1)       NOT NULL CONSTRAINT DF_RouteTemplateMst_Del DEFAULT ('N'),
    DeleteReason   VARCHAR(250)  NULL,
    SubscID        INT           NOT NULL
);
GO
IF OBJECT_ID('dbo.RouteTemplateDtl', 'U') IS NULL
CREATE TABLE dbo.RouteTemplateDtl
(
    TransSlNo  INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_RouteTemplateDtl PRIMARY KEY,
    MTransNo   INT           NOT NULL CONSTRAINT FK_RouteTemplateDtl_Mst REFERENCES dbo.RouteTemplateMst (MTransNo),
    SlNo       INT           NOT NULL,
    Operation  INT           NOT NULL,
    MachineNo  INT           NOT NULL,
    TimeMin    NUMERIC(8, 2) NOT NULL,
    SetupMin   NUMERIC(9, 2) NOT NULL CONSTRAINT DF_RouteTemplateDtl_Setup DEFAULT (0),
    SubscID    INT           NOT NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_RouteTemplateMst_Name' AND object_id = OBJECT_ID('dbo.RouteTemplateMst'))
    CREATE UNIQUE INDEX UX_RouteTemplateMst_Name ON dbo.RouteTemplateMst (SubscID, TemplateName) WHERE DeleteStatus = 'N';
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_RouteTemplateDtl_Mst' AND object_id = OBJECT_ID('dbo.RouteTemplateDtl'))
    CREATE INDEX IX_RouteTemplateDtl_Mst ON dbo.RouteTemplateDtl (MTransNo, SlNo);
GO

/* Insert / Update (header + the whole step list) / Delete a template.
   @Steps = JSON [{ operationNo, machineNo, timeMin, setupMin }] in step order. */
CREATE OR ALTER PROCEDURE dbo.SP_RouteTemplate
    @ID             INT            OUTPUT,
    @MTransNo       INT,
    @TemplateName   VARCHAR(100),
    @BatchQty       INT,
    @PostForgeDays  INT,
    @Remarks        VARCHAR(250),
    @Steps          NVARCHAR(MAX),
    @UserNo         INT,
    @SubscID        INT,
    @Status         VARCHAR(10),
    @DeleteReason   VARCHAR(250),
    @Message        NVARCHAR(200)  OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @ID = 0;
    SET @Message = N'';
    SET @TemplateName = LTRIM(RTRIM(ISNULL(@TemplateName, '')));

    DECLARE @S TABLE (Pos INT PRIMARY KEY, OperationNo INT, MachineNo INT, TimeMin NUMERIC(8, 2), SetupMin NUMERIC(9, 2));
    DECLARE @Txt NVARCHAR(200);

    IF @Status IN ('Update', 'Delete') AND NOT EXISTS (
           SELECT 1 FROM dbo.RouteTemplateMst WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
    BEGIN SET @Message = N'Template not found.'; RETURN; END

    IF @Status = 'Delete'
    BEGIN
        UPDATE dbo.RouteTemplateMst
           SET DeleteStatus = 'Y', DeleteReason = ISNULL(NULLIF(@DeleteReason, ''), 'Deleted'),
               ModifiedBy = @UserNo, ModifiedOn = SYSDATETIME()
         WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';
        SET @ID = @MTransNo; SET @Message = N'Template deleted.';
        RETURN;
    END

    IF @Status NOT IN ('Insert', 'Update')
    BEGIN SET @Message = N'Unknown status.'; RETURN; END

    IF @TemplateName = ''
    BEGIN SET @Message = N'Template Name is required.'; RETURN; END
    IF ISNULL(@BatchQty, 0) <= 0
    BEGIN SET @Message = N'Batch Quantity must be greater than zero.'; RETURN; END
    IF ISNULL(@PostForgeDays, 0) < 0
    BEGIN SET @Message = N'Post-Forging Days cannot be negative.'; RETURN; END
    IF EXISTS (SELECT 1 FROM dbo.RouteTemplateMst
                WHERE SubscID = @SubscID AND DeleteStatus = 'N' AND TemplateName = @TemplateName
                  AND MTransNo <> CASE WHEN @Status = 'Update' THEN @MTransNo ELSE 0 END)
    BEGIN SET @Message = N'A template named "' + @TemplateName + N'" already exists.'; RETURN; END

    IF ISJSON(@Steps) = 1
        INSERT INTO @S (Pos, OperationNo, MachineNo, TimeMin, SetupMin)
        SELECT CONVERT(INT, [key]) + 1,
               TRY_CONVERT(INT,          JSON_VALUE(value, '$.operationNo')),
               TRY_CONVERT(INT,          JSON_VALUE(value, '$.machineNo')),
               TRY_CONVERT(NUMERIC(8,2), JSON_VALUE(value, '$.timeMin')),
               ISNULL(TRY_CONVERT(NUMERIC(9,2), JSON_VALUE(value, '$.setupMin')), 0)
          FROM OPENJSON(@Steps);

    IF NOT EXISTS (SELECT 1 FROM @S)
    BEGIN SET @Message = N'Add at least one operation to the template.'; RETURN; END

    -- Same step rule as SP_RoutingChartSteps.
    SELECT TOP (1) @Txt =
           N'Step ' + CONVERT(NVARCHAR(12), s.Pos) +
           CASE WHEN om.MTransNo IS NULL THEN N': select a valid operation.'
                WHEN m.MTransNo IS NULL
                  OR NOT EXISTS (SELECT 1 FROM STRING_SPLIT(ISNULL(m.Operation, ''), ',') x
                                  WHERE TRY_CONVERT(INT, LTRIM(RTRIM(x.value))) = s.OperationNo)
                     THEN N': the machine is not mapped to ' + om.MasterName + N'.'
                WHEN ISNULL(s.SetupMin, 0) < 0 THEN N': set-up time cannot be negative.'
                ELSE N': time must be greater than zero.'
           END
      FROM @S s
      LEFT JOIN dbo.OtherMaster om ON om.MTransNo = s.OperationNo AND om.MasterType = 'Operation'
                                  AND om.SubscID = @SubscID AND om.DeleteStatus = 'N'
      LEFT JOIN dbo.MachineMst  m  ON m.MTransNo = s.MachineNo AND m.SubscID = @SubscID AND m.DeleteStatus = 'N'
     WHERE om.MTransNo IS NULL
        OR m.MTransNo IS NULL
        OR NOT EXISTS (SELECT 1 FROM STRING_SPLIT(ISNULL(m.Operation, ''), ',') x
                        WHERE TRY_CONVERT(INT, LTRIM(RTRIM(x.value))) = s.OperationNo)
        OR ISNULL(s.TimeMin, 0) <= 0
        OR ISNULL(s.SetupMin, 0) < 0
     ORDER BY s.Pos;
    IF @Txt IS NOT NULL
    BEGIN SET @Message = @Txt; RETURN; END

    BEGIN TRAN;
        IF @Status = 'Insert'
        BEGIN
            INSERT INTO dbo.RouteTemplateMst (TemplateName, BatchQty, PostForgeDays, Remarks, CreatedBy, CreatedOn, DeleteStatus, SubscID)
            VALUES (@TemplateName, @BatchQty, ISNULL(@PostForgeDays, 0), NULLIF(LTRIM(RTRIM(@Remarks)), ''), @UserNo, SYSDATETIME(), 'N', @SubscID);
            SET @ID = CONVERT(INT, SCOPE_IDENTITY());
        END
        ELSE
        BEGIN
            UPDATE dbo.RouteTemplateMst
               SET TemplateName = @TemplateName, BatchQty = @BatchQty, PostForgeDays = ISNULL(@PostForgeDays, 0),
                   Remarks = NULLIF(LTRIM(RTRIM(@Remarks)), ''), ModifiedBy = @UserNo, ModifiedOn = SYSDATETIME()
             WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';
            DELETE FROM dbo.RouteTemplateDtl WHERE MTransNo = @MTransNo;
            SET @ID = @MTransNo;
        END

        INSERT INTO dbo.RouteTemplateDtl (MTransNo, SlNo, Operation, MachineNo, TimeMin, SetupMin, SubscID)
        SELECT @ID, s.Pos, s.OperationNo, s.MachineNo, s.TimeMin, ISNULL(s.SetupMin, 0), @SubscID
          FROM @S s ORDER BY s.Pos;
    COMMIT;

    SET @Message = CASE WHEN @Status = 'Insert' THEN N'Template saved.' ELSE N'Template updated.' END;
END;
GO
