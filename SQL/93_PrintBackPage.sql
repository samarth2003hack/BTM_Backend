/* ============================================================================
   93_PrintBackPage.sql  (idempotent - safe to run more than once)

   Print Back Page: a page of user-defined text (e.g. Terms and Conditions)
   printed after a document. One back page per module:

     PO        Purchase Order          (Purchase Order, PO Approval prints)
     QTN       Quotation               (Quotation, Quotation Approval prints)
     OA        Order Acceptance        (Order Acceptance, OA Approval prints)
     PROFORMA  Proforma Invoice
     INVOICE   Sales Invoice
     PACKSLIP  Packing Slip
     DC        Delivery Challan (Job Work)
     RGP       Returnable Gate Pass    (RGP, RGP Outward, RGP Approval prints)

   PrintBackPage     one row per module: the page heading (typed, e.g.
                     "TERMS AND CONDITIONS"), number the sections Y/N, print
                     size (FIT = shrink to one page / SMALL / NORMAL /
                     LARGE), show on print Y/N.
   PrintBackPageDtl  its sections in order: an optional heading (typed) and
                     the body (a small HTML subset: b, i, u, br, p, div, ul,
                     ol, li - the API strips everything else before saving).

   SP_PrintBackPage saves a module's whole back page at a time (Insert /
   Update replace the sections) or soft-deletes it (Delete).

   Seed: Purchase Order gets the 21 clauses its print carried until now,
   fitted to one page as before, so the PO print looks the same until
   someone edits them.

   Menu: Administration > Print Back Page, granted to every access template
   that has Branch Master, with the same rights.

   Run BEFORE the new API and pages are deployed.
   ============================================================================ */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------------------------------------------------------------------------
   1. Tables
   --------------------------------------------------------------------------- */
IF OBJECT_ID('dbo.PrintBackPage', 'U') IS NULL
CREATE TABLE dbo.PrintBackPage (
    MTransNo        INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_PrintBackPage PRIMARY KEY,
    ModuleCode      VARCHAR(20)     NOT NULL,
    PageTitle       NVARCHAR(150)   NULL,
    NumberSections  CHAR(1)         NOT NULL CONSTRAINT DF_PrintBackPage_Num DEFAULT ('Y'),
    PrintSize        VARCHAR(10)     NOT NULL CONSTRAINT DF_PrintBackPage_PrintSize DEFAULT ('NORMAL'),
    ShowOnPrint     CHAR(1)         NOT NULL CONSTRAINT DF_PrintBackPage_Show DEFAULT ('Y'),
    DeleteStatus    CHAR(1)         NOT NULL CONSTRAINT DF_PrintBackPage_Del DEFAULT ('N'),
    DeleteReason    NVARCHAR(250)   NULL,
    SystemIP        VARCHAR(50)     NULL,
    CreatedBy       INT             NULL,
    CreatedOn       DATETIME2       NULL,
    ModifiedBy      INT             NULL,
    ModifiedOn      DATETIME2       NULL,
    SubscID         INT             NOT NULL
);
GO
-- One live back page per module.
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_PrintBackPage_Module')
    CREATE UNIQUE INDEX UX_PrintBackPage_Module ON dbo.PrintBackPage (SubscID, ModuleCode) WHERE DeleteStatus = 'N';
GO
IF OBJECT_ID('dbo.PrintBackPageDtl', 'U') IS NULL
CREATE TABLE dbo.PrintBackPageDtl (
    TransSlNo       INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_PrintBackPageDtl PRIMARY KEY,
    MTransNo        INT             NOT NULL,
    SlNo            INT             NOT NULL,
    Heading         NVARCHAR(200)   NULL,
    Body            NVARCHAR(MAX)   NULL,
    SubscID         INT             NOT NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_PrintBackPageDtl_MTransNo')
    CREATE INDEX IX_PrintBackPageDtl_MTransNo ON dbo.PrintBackPageDtl (MTransNo);
GO

/* ---------------------------------------------------------------------------
   2. SP_PrintBackPage - save (Insert / Update) or soft-delete (Delete)
      @SectionsJson = [{"heading":"Payment","body":"Within <b>30 days</b>."}, ...]
      The API cleans the body HTML before it gets here.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.SP_PrintBackPage
    @ID             INT OUTPUT,
    @MTransNo       INT,
    @ModuleCode     VARCHAR(20),
    @PageTitle      NVARCHAR(150),
    @NumberSections CHAR(1),
    @PrintSize       VARCHAR(10),
    @ShowOnPrint    CHAR(1),
    @SectionsJson   NVARCHAR(MAX),
    @Status         VARCHAR(10),
    @DeleteReason   NVARCHAR(250),
    @SystemIP       VARCHAR(50),
    @UserNo         INT,
    @SubscID        INT,
    @Message        NVARCHAR(200) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @Status = LTRIM(RTRIM(ISNULL(@Status, '')));
    SET @ModuleCode = UPPER(LTRIM(RTRIM(ISNULL(@ModuleCode, ''))));
    SET @PageTitle = NULLIF(LTRIM(RTRIM(ISNULL(@PageTitle, N''))), N'');
    SET @NumberSections = CASE WHEN @NumberSections = 'N' THEN 'N' ELSE 'Y' END;
    SET @ShowOnPrint = CASE WHEN @ShowOnPrint = 'N' THEN 'N' ELSE 'Y' END;
    SET @PrintSize = UPPER(LTRIM(RTRIM(ISNULL(@PrintSize, 'NORMAL'))));
    IF @PrintSize NOT IN ('FIT', 'SMALL', 'NORMAL', 'LARGE') SET @PrintSize = 'NORMAL';

    IF @SubscID <= 0 OR @UserNo <= 0
    BEGIN SET @Message = 'Invalid input parameters.'; RETURN; END

    /* ---- Delete --------------------------------------------------------- */
    IF @Status = 'Delete'
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dbo.PrintBackPage
                        WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
        BEGIN SET @Message = 'Back page not found.'; RETURN; END
        UPDATE dbo.PrintBackPage
           SET DeleteStatus = 'Y', DeleteReason = NULLIF(LTRIM(RTRIM(ISNULL(@DeleteReason, N''))), N''),
               SystemIP = @SystemIP, ModifiedBy = @UserNo, ModifiedOn = GETDATE()
         WHERE MTransNo = @MTransNo AND SubscID = @SubscID;
        SET @ID = @MTransNo;
        SET @Message = 'Back page deleted.';
        RETURN;
    END

    IF @Status NOT IN ('Insert', 'Update')
    BEGIN SET @Message = 'Invalid status.'; RETURN; END
    IF @ModuleCode NOT IN ('PO', 'QTN', 'OA', 'PROFORMA', 'INVOICE', 'PACKSLIP', 'DC', 'RGP')
    BEGIN SET @Message = 'Select a valid module.'; RETURN; END
    IF ISJSON(ISNULL(@SectionsJson, N'[]')) = 0
    BEGIN SET @Message = 'Invalid sections.'; RETURN; END

    DECLARE @Sections TABLE (SlNo INT IDENTITY(1, 1), Heading NVARCHAR(200), Body NVARCHAR(MAX));
    INSERT INTO @Sections (Heading, Body)
    SELECT NULLIF(LTRIM(RTRIM(ISNULL(j.heading, N''))), N''), NULLIF(LTRIM(RTRIM(ISNULL(j.body, N''))), N'')
      FROM OPENJSON(ISNULL(@SectionsJson, N'[]')) WITH (
             heading NVARCHAR(200) '$.heading', body NVARCHAR(MAX) '$.body') j;
    -- A section with neither a heading nor text is simply left out.
    DELETE FROM @Sections WHERE Heading IS NULL AND Body IS NULL;

    IF @PageTitle IS NULL AND NOT EXISTS (SELECT 1 FROM @Sections)
    BEGIN SET @Message = 'Enter a page heading or at least one section.'; RETURN; END

    IF @Status = 'Insert'
    BEGIN
        IF EXISTS (SELECT 1 FROM dbo.PrintBackPage
                    WHERE SubscID = @SubscID AND ModuleCode = @ModuleCode AND DeleteStatus = 'N')
        BEGIN SET @Message = 'This module already has a back page - edit that one.'; RETURN; END
    END
    ELSE
    BEGIN
        DECLARE @OldModule VARCHAR(20);
        SELECT @OldModule = ModuleCode FROM dbo.PrintBackPage
         WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';
        IF @OldModule IS NULL
        BEGIN SET @Message = 'Back page not found.'; RETURN; END
        IF @OldModule <> @ModuleCode
        BEGIN SET @Message = 'The module of a back page cannot be changed.'; RETURN; END
    END

    BEGIN TRY
        -- Its own transaction, or a savepoint inside the caller's (never ends the caller's).
        DECLARE @tc INT = @@TRANCOUNT;
        IF @tc = 0 BEGIN TRANSACTION; ELSE SAVE TRANSACTION PB93;

        IF @Status = 'Insert'
        BEGIN
            INSERT INTO dbo.PrintBackPage
                (ModuleCode, PageTitle, NumberSections, PrintSize, ShowOnPrint, DeleteStatus,
                 SystemIP, CreatedBy, CreatedOn, SubscID)
            VALUES
                (@ModuleCode, @PageTitle, @NumberSections, @PrintSize, @ShowOnPrint, 'N',
                 @SystemIP, @UserNo, GETDATE(), @SubscID);
            SET @MTransNo = SCOPE_IDENTITY();
        END
        ELSE
            UPDATE dbo.PrintBackPage
               SET PageTitle = @PageTitle, NumberSections = @NumberSections, PrintSize = @PrintSize,
                   ShowOnPrint = @ShowOnPrint, SystemIP = @SystemIP, ModifiedBy = @UserNo, ModifiedOn = GETDATE()
             WHERE MTransNo = @MTransNo AND SubscID = @SubscID;

        DELETE FROM dbo.PrintBackPageDtl WHERE MTransNo = @MTransNo AND SubscID = @SubscID;
        INSERT INTO dbo.PrintBackPageDtl (MTransNo, SlNo, Heading, Body, SubscID)
        SELECT @MTransNo, SlNo, Heading, Body, @SubscID FROM @Sections;

        IF @tc = 0 COMMIT TRANSACTION;
        SET @ID = @MTransNo;
        SET @Message = 'Back page saved.';
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
        BEGIN
            IF @tc = 0 ROLLBACK TRANSACTION;
            ELSE IF XACT_STATE() = 1 ROLLBACK TRANSACTION PB93;
        END
        SET @ID = 0; SET @Message = ERROR_MESSAGE();
    END CATCH
END
GO

/* ---------------------------------------------------------------------------
   3. Seed: the Purchase Order terms the PO print has carried until now.
      Only for a subscription that has never had a PO back page (a deleted
      one counts - it is not brought back).
   --------------------------------------------------------------------------- */
DECLARE @PoTerms NVARCHAR(MAX) = N'[{"heading": "", "body": "These Standard Terms &amp; Conditions govern all Purchase Orders placed by <b>BTM Forgings Private Limited</b> (BTM) with suppliers of goods and/or services."}, {"heading": "", "body": "Goods shall not be supplied or services performed without an official written Purchase Order from BTM. BTM shall not be liable for any unauthorised supply and may return/reject the same at the Supplier’s cost."}, {"heading": "", "body": "The Supplier shall carefully review the Purchase Order and communicate any errors, omissions or objections within <b>7 days</b> of issue. Acceptance thereafter shall be deemed unconditional."}, {"heading": "", "body": "Unless otherwise specified, prices shall be <b>firm and fixed</b> and shall include packing, loading, transportation, unloading and all other applicable costs up to the specified delivery location."}, {"heading": "", "body": "The Supplier shall strictly adhere to the agreed delivery schedule. In case of delay, BTM reserves the right to cancel the order and/or recover <b>1% of the value of delayed material per week or part thereof, subject to a maximum of 10%</b>."}, {"heading": "", "body": "All goods shall be suitably packed, protected against damage/rust/moisture and clearly marked with the <b>PO Number, Item Number, Material Grade, Size, Heat/Lot Number, Quantity and Job/Part Number</b>, wherever applicable."}, {"heading": "", "body": "All materials supplied shall strictly conform to the grade, specification, dimensions, applicable standards and quality requirements specified in the Purchase Order."}, {"heading": "", "body": "<b>Material Test Certificate (MTC)/Quality Certificate is mandatory</b> wherever applicable. If not supplied along with the material/service, BTM may get the material tested through a suitable/local/NABL-accredited laboratory and <b>all testing and related costs shall be recovered from the Supplier through a debit note</b>."}, {"heading": "", "body": "All raw materials shall be free from <b>cracks, seams, laps, laminations, excessive pitting, deep scratches, unacceptable surface defects, rust damage and other defects</b> affecting processing or product quality. BTM reserves the right to reject such material."}, {"heading": "", "body": "All materials are subject to inspection/testing by BTM. Acceptance at receipt shall not relieve the Supplier of responsibility for <b>hidden, latent or subsequently identified defects</b>."}, {"heading": "", "body": "If any material defect is identified after <b>cutting, forging, machining, heat treatment or production</b>, BTM may reject/return the material and recover the material value plus <b>cutting, production/forging, machining, testing, handling, transportation and other associated costs</b> through debit note."}, {"heading": "", "body": "Rejected material shall be replaced if required by the Supplier <b>free of cost</b> within the period specified by BTM, or its full value shall be credited/refunded along with applicable recoverable costs."}, {"heading": "", "body": "The Supplier shall maintain complete <b>material traceability</b>. Heat/Lot/Batch numbers on the physical material shall correspond with the MTC and documents supplied. Any mismatch may result in rejection."}, {"heading": "", "body": "No change in <b>material grade, quantity, source/manufacturer, process or heat treatment</b> shall be made without prior written approval from BTM. Unauthorised changes may result in rejection at the Supplier’s cost."}, {"heading": "", "body": "Quantity shall be supplied strictly as mentioned in the Purchase Order, only 5% plus or minus will be accepted and any excess quantity received will be returned at supplier’s cost."}, {"heading": "", "body": "Unless otherwise specified, all goods/services shall be warranted against defects in <b>material and workmanship for 12 months</b> from the date of supply. Defective goods shall be replaced/rectified at the Supplier’s cost."}, {"heading": "", "body": "All drawings, designs, dies, tools, patterns, samples, materials and technical information supplied by BTM or made at BTM’s expense shall remain BTM’s property, be kept confidential and be used only for execution of the Purchase Order by BTM."}, {"heading": "", "body": "BTM reserves the right to withhold payment against <b>rejected, disputed, non-conforming or incomplete supplies</b>, including supplies without required quality documents."}, {"heading": "", "body": "BTM reserves the right to recover from the Supplier all additional costs/losses arising from <b>defective material, rejection, testing, rework, production loss, emergency procurement, additional transportation or other Supplier-related non-conformance</b>, by debit note or adjustment against payments."}, {"heading": "", "body": "The Supplier shall comply with all applicable <b>laws, statutory requirements and BTM safety/security requirements</b>. Subcontracting of the Purchase Order without prior written approval from BTM shall not be permitted."}, {"heading": "", "body": "The Purchase Order and these Terms shall be governed by the <b>Laws of India</b>. Any dispute shall be subject to the jurisdiction of the <b>competent Courts at Hubballi (Hubli), Karnataka</b>."}]';
DECLARE @S INT, @NewId INT;
DECLARE subs CURSOR LOCAL FAST_FORWARD FOR
    SELECT DISTINCT SubscID FROM dbo.UserMaster WHERE SubscID > 0;
OPEN subs;
FETCH NEXT FROM subs INTO @S;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF NOT EXISTS (SELECT 1 FROM dbo.PrintBackPage WHERE SubscID = @S AND ModuleCode = 'PO')
    BEGIN
        INSERT INTO dbo.PrintBackPage (ModuleCode, PageTitle, NumberSections, PrintSize, ShowOnPrint, DeleteStatus, CreatedOn, SubscID)
        VALUES ('PO', N'TERMS AND CONDITIONS', 'Y', 'FIT', 'Y', 'N', GETDATE(), @S);
        SET @NewId = SCOPE_IDENTITY();
        INSERT INTO dbo.PrintBackPageDtl (MTransNo, SlNo, Heading, Body, SubscID)
        SELECT @NewId, CONVERT(INT, j.[key]) + 1, NULL, JSON_VALUE(j.value, '$.body'), @S
          FROM OPENJSON(@PoTerms) j;
        PRINT 'Purchase Order back page seeded for subscription ' + CONVERT(VARCHAR(10), @S) + '.';
    END
    FETCH NEXT FROM subs INTO @S;
END
CLOSE subs;
DEALLOCATE subs;
GO

/* ---------------------------------------------------------------------------
   4. Menu: Administration > Print Back Page (after Branch Master), with the
      same rights as Branch Master in every access template that has it.
   --------------------------------------------------------------------------- */
DECLARE @Page VARCHAR(150) = 'Modules/Administration/PrintBackPage.html';
IF NOT EXISTS (SELECT 1 FROM dbo.Menulist WHERE ModulePage = @Page)
BEGIN
    INSERT INTO dbo.Menulist (MTransNo, Category, CSLNo, Section, SSLNo, ModuleName, MSLNo, ModuleIcon, ModulePage)
    SELECT ISNULL(MAX(m.MTransNo), 0) + 1, 'EMS', 1, 'Administration',
           ISNULL((SELECT TOP (1) SSLNo FROM dbo.Menulist WHERE Section = 'Administration'), 11),
           'Print Back Page', 70, 'bi-file-earmark-richtext', @Page
      FROM dbo.Menulist m;
    PRINT 'Menu row added: Administration > Print Back Page';
END
INSERT INTO dbo.AccessTemplate (TemplateName, Department, ModuleNo, AuthType, MyFavorite, SubscID)
SELECT A.TemplateName, A.Department, M.MTransNo, A.AuthType, 'N', A.SubscID
  FROM dbo.AccessTemplate A
  JOIN dbo.Menulist S ON S.MTransNo = A.ModuleNo AND S.ModulePage = 'Modules/Administration/BranchMaster.html'
 CROSS JOIN (SELECT MTransNo FROM dbo.Menulist WHERE ModulePage = @Page) M
 WHERE A.TemplateName IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM dbo.AccessTemplate X
                    WHERE X.TemplateName = A.TemplateName AND X.SubscID = A.SubscID AND X.ModuleNo = M.MTransNo);
PRINT CONVERT(VARCHAR(10), @@ROWCOUNT) + ' access grant(s) added for Print Back Page.';
GO

PRINT '93_PrintBackPage.sql done.';
GO
