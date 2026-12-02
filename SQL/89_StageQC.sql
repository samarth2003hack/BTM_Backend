/* ============================================================================
   89_StageQC.sql  (idempotent - safe to run more than once)

   Quality inspection after each operation (stage) of a job card.

   Before: one inspection per job card, at the route's Inspection step (or its
   last step); the operator typed rejects on Job Card Status; rejected pieces
   went to no stock.

   Now, for job cards created after this script (JobCardMst.QCMode = 'S'):
     1. Routing Chart: each operation has a QA tick (RoutingChartDtl.QCRequired).
        The last operation is always ticked. Route templates carry the tick too.
     2. Job Card Status: what an operation with QA passes on to the next one is
        what QA passed OK there - not what was processed. The operator no
        longer enters rejects.
     3. Job Card Inspection: QA records OK / Rework / Reject per operation
        (JobCardInspection.StepSlNo). Reworked pieces are inspected again at
        the same operation (InspType 'Rework').
     4. Only the last operation's OK goes to finished-goods stock
        (VW_StoreStock PRODUCTION). The job card is Completed when final OK +
        all rejects = job card qty.
     5. Rejected pieces go to the one scrap stock in kg (VW_ReturnScrapStock,
        TxnType REJECT) - the same stock as sales-return scrap (SQL 88), sold
        through the same Scrap Disposal page. JobCardInspection.ScrapKg holds
        the weight (the page defaults it from Part Master weight x rejected).

   Job cards that exist when this runs get QCMode 'L' and keep the old
   behaviour exactly (one inspection at the end, operator rejects, no scrap).

   Also adds the QC Pending page (Quality menu) with full access ('A') on every
   access template that holds grants.

   Needs SQL 88 (VW_ReturnScrapStock, FN_ReturnScrapShort). Run it BEFORE the
   new API is deployed.
   ============================================================================ */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF OBJECT_ID('dbo.VW_ReturnScrapStock', 'V') IS NULL
    RAISERROR('Run 88_SalesReturnDisposition.sql first.', 16, 1);
GO

/* ---------------------------------------------------------------------------
   1. Columns
   --------------------------------------------------------------------------- */
IF COL_LENGTH('dbo.RoutingChartDtl', 'QCRequired') IS NULL
    ALTER TABLE dbo.RoutingChartDtl ADD QCRequired CHAR(1) NULL;
IF COL_LENGTH('dbo.RouteTemplateDtl', 'QCRequired') IS NULL
    ALTER TABLE dbo.RouteTemplateDtl ADD QCRequired CHAR(1) NULL;
IF COL_LENGTH('dbo.JobCardInspection', 'StepSlNo') IS NULL
    ALTER TABLE dbo.JobCardInspection ADD StepSlNo INT NULL;          -- NULL = old (one-at-the-end) inspection
IF COL_LENGTH('dbo.JobCardInspection', 'ScrapKg') IS NULL
    ALTER TABLE dbo.JobCardInspection ADD ScrapKg NUMERIC(14, 3) NULL;
GO
-- QCMode: every job card that exists now keeps the old behaviour ('L');
-- every job card created from now on is stage-wise ('S', the default).
IF COL_LENGTH('dbo.JobCardMst', 'QCMode') IS NULL
BEGIN
    ALTER TABLE dbo.JobCardMst ADD QCMode CHAR(1) NULL;
    EXEC sys.sp_executesql N'UPDATE dbo.JobCardMst SET QCMode = ''L'';';
    EXEC sys.sp_executesql N'ALTER TABLE dbo.JobCardMst ADD CONSTRAINT DF_JobCardMst_QCMode DEFAULT (''S'') FOR QCMode;';
    PRINT 'JobCardMst.QCMode added: existing job cards = L (old behaviour), new ones = S (stage-wise).';
END
GO
-- The last operation of every route and template is always ticked.
UPDATE d SET QCRequired = CASE WHEN d.SlNo = x.LastSlNo THEN 'Y' ELSE ISNULL(d.QCRequired, 'N') END
  FROM dbo.RoutingChartDtl d
  JOIN (SELECT MTransNo, MAX(SlNo) AS LastSlNo FROM dbo.RoutingChartDtl WHERE DeleteStatus = 'N' GROUP BY MTransNo) x
    ON x.MTransNo = d.MTransNo
 WHERE d.DeleteStatus = 'N' AND (d.QCRequired IS NULL OR (d.SlNo = x.LastSlNo AND d.QCRequired <> 'Y'));
UPDATE d SET QCRequired = CASE WHEN d.SlNo = x.LastSlNo THEN 'Y' ELSE ISNULL(d.QCRequired, 'N') END
  FROM dbo.RouteTemplateDtl d
  JOIN (SELECT MTransNo, MAX(SlNo) AS LastSlNo FROM dbo.RouteTemplateDtl GROUP BY MTransNo) x ON x.MTransNo = d.MTransNo
 WHERE d.QCRequired IS NULL OR (d.SlNo = x.LastSlNo AND d.QCRequired <> 'Y');
GO

/* ---------------------------------------------------------------------------
   2. QA ticks of a route ('R') or route template ('T')
      @Steps = JSON [{ "qcRequired": "Y" | "N" }] in step order. The last step
      is always 'Y'. Called right after the steps are saved.
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.SP_RouteQCFields
    @ID        INT OUTPUT,
    @Kind      CHAR(1),
    @MTransNo  INT,
    @Steps     NVARCHAR(MAX),
    @UserNo    INT,
    @SubscID   INT,
    @Message   NVARCHAR(200) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @Message = N'';
    DECLARE @S TABLE (Pos INT PRIMARY KEY, QC CHAR(1));
    IF ISJSON(ISNULL(@Steps, '')) = 1
        INSERT INTO @S (Pos, QC)
        SELECT CONVERT(INT, [key]) + 1,
               CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(JSON_VALUE(value, '$.qcRequired'), 'N')))) IN ('Y', 'TRUE', '1') THEN 'Y' ELSE 'N' END
          FROM OPENJSON(@Steps);

    IF @Kind = 'R'
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dbo.RoutingChartMst WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
        BEGIN SET @Message = N'Route not found.'; RETURN; END
        UPDATE d
           SET QCRequired = CASE WHEN c.rn = c.cnt THEN 'Y' ELSE ISNULL(s.QC, 'N') END
          FROM (SELECT TransSlNo, ROW_NUMBER() OVER (ORDER BY SlNo, TransSlNo) AS rn, COUNT(*) OVER () AS cnt
                  FROM dbo.RoutingChartDtl WHERE MTransNo = @MTransNo AND DeleteStatus = 'N') c
          JOIN dbo.RoutingChartDtl d ON d.TransSlNo = c.TransSlNo
          LEFT JOIN @S s ON s.Pos = c.rn;
    END
    ELSE IF @Kind = 'T'
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dbo.RouteTemplateMst WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
        BEGIN SET @Message = N'Template not found.'; RETURN; END
        UPDATE d
           SET QCRequired = CASE WHEN c.rn = c.cnt THEN 'Y' ELSE ISNULL(s.QC, 'N') END
          FROM (SELECT TransSlNo, ROW_NUMBER() OVER (ORDER BY SlNo, TransSlNo) AS rn, COUNT(*) OVER () AS cnt
                  FROM dbo.RouteTemplateDtl WHERE MTransNo = @MTransNo) c
          JOIN dbo.RouteTemplateDtl d ON d.TransSlNo = c.TransSlNo
          LEFT JOIN @S s ON s.Pos = c.rn;
    END
    ELSE
    BEGIN SET @Message = N'Unknown kind.'; RETURN; END

    SET @ID = @MTransNo;
    SET @Message = N'QA operations saved.';
END
GO

/* ---------------------------------------------------------------------------
   3. VW_JobCardStep - one row per live job card x route step, with progress.
      Old columns keep their meaning for QCMode 'L' job cards. For 'S':
        IsInspection   the step has QA (ticked, or the last step)
        PassedQty      what the step hands on: QA OK on a QA step, else processed
        PrevQty        what reached the step = the previous step's PassedQty
        TargetQty      job qty less the pieces rejected at earlier steps
        AwaitingQCQty  processed at a QA step, not yet inspected (first pass)
        ReworkPendingQty  marked Rework at the step, not yet re-inspected
        StepState      Completed / Awaiting QC / In Progress / Ready / Pending
   --------------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.VW_JobCardStep
AS
WITH s AS (
    SELECT  j.MTransNo                          AS JobCardTransNo,
            j.SubscID,
            j.Qty                               AS JobQty,
            CASE WHEN j.QCMode = 'S' THEN 'S' ELSE 'L' END AS QCMode,
            d.SlNo,
            d.Operation                         AS OperationNo,
            LTRIM(RTRIM(ISNULL(op.MasterName, ''))) AS OperationName,
            d.MachineNo,
            ISNULL(m.MachineCode, '')           AS MachineCode,
            ISNULL(m.MachineName, '')           AS MachineName,
            ISNULL(d.TimeMin, 0)                AS TimeMin,
            ISNULL(e.ProcessedQty, 0)           AS ProcessedQty,
            ISNULL(e.EntryCount, 0)             AS EntryCount,
            CASE WHEN LTRIM(RTRIM(ISNULL(op.MasterName, ''))) = 'Inspection' THEN 1 ELSE 0 END AS IsInspOp,
            CASE WHEN d.QCRequired = 'Y' THEN 1 ELSE 0 END AS QCTick
      FROM  dbo.JobCardMst j
      JOIN  dbo.RoutingChartDtl d ON d.MTransNo = j.RouteNo AND d.DeleteStatus = 'N'
      LEFT JOIN dbo.OtherMaster op ON op.MTransNo = d.Operation
      LEFT JOIN dbo.MachineMst  m  ON m.MTransNo  = d.MachineNo
     OUTER APPLY (
            SELECT SUM(x.Qty) AS ProcessedQty, COUNT(*) AS EntryCount
              FROM dbo.JobCardEntry x
             WHERE x.MTransNo = j.MTransNo AND x.StepSlNo = d.SlNo AND x.DeleteStatus = 'N'
          ) e
     WHERE  j.DeleteStatus = 'N'
),
r AS (
    SELECT  s.*,
            MAX(s.SlNo) OVER (PARTITION BY s.JobCardTransNo)                                       AS LastSlNo,
            MAX(CASE WHEN s.IsInspOp = 1 THEN s.SlNo END) OVER (PARTITION BY s.JobCardTransNo)    AS InspOpSlNo
      FROM  s
),
f AS (
    SELECT  r.*,
            CASE WHEN r.QCMode = 'S' THEN CASE WHEN r.QCTick = 1 OR r.SlNo = r.LastSlNo THEN 1 ELSE 0 END
                 ELSE CASE WHEN r.SlNo = ISNULL(r.InspOpSlNo, r.LastSlNo) THEN 1 ELSE 0 END END AS IsInsp
      FROM  r
),
q AS (
    SELECT  f.*,
            ISNULL(x.InspectedQty, 0)        AS StepInspectedQty,
            ISNULL(x.OKQty, 0)               AS StepOKQty,
            ISNULL(x.ReworkQty, 0)           AS StepReworkQty,
            ISNULL(x.ReworkAllQty, 0) - ISNULL(x.ReworkInspectedQty, 0) AS StepReworkWaiting,
            ISNULL(x.ReworkInspectedQty, 0)  AS StepReworkInspectedQty,
            ISNULL(x.RejectedQty, 0)         AS StepRejectedQty,
            ISNULL(x.ScrapKg, 0)             AS StepScrapKg,
            ISNULL(x.InspectionCount, 0)     AS StepInspectionCount
      FROM  f
     OUTER APPLY (
            SELECT SUM(CASE WHEN i.InspType = 'Rework' THEN 0 ELSE i.InspectedQty END) AS InspectedQty,
                   SUM(i.OKQty) AS OKQty,
                   SUM(CASE WHEN i.InspType = 'Rework' THEN 0 ELSE i.ReworkQty END) AS ReworkQty,
                   SUM(i.ReworkQty) AS ReworkAllQty,
                   SUM(CASE WHEN i.InspType = 'Rework' THEN i.InspectedQty ELSE 0 END) AS ReworkInspectedQty,
                   SUM(i.RejectedQty) AS RejectedQty,
                   SUM(ISNULL(i.ScrapKg, 0)) AS ScrapKg,
                   COUNT(*) AS InspectionCount
              FROM dbo.JobCardInspection i
             WHERE f.IsInsp = 1 AND i.JobCardTransNo = f.JobCardTransNo AND i.DeleteStatus = 'N'
               AND ((f.QCMode = 'S' AND i.StepSlNo = f.SlNo) OR (f.QCMode = 'L' AND i.StepSlNo IS NULL))
          ) x
),
g AS (
    SELECT  q.*,
            CASE WHEN q.QCMode = 'S' AND q.IsInsp = 1 THEN q.StepOKQty ELSE q.ProcessedQty END AS PassedQty,
            ISNULL(SUM(CASE WHEN q.QCMode = 'S' THEN q.StepRejectedQty ELSE 0 END)
                   OVER (PARTITION BY q.JobCardTransNo ORDER BY q.SlNo ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS RejectedBefore
      FROM  q
),
h AS (
    SELECT  g.*,
            LAG(g.PassedQty, 1, g.JobQty) OVER (PARTITION BY g.JobCardTransNo ORDER BY g.SlNo) AS PrevQty,
            g.JobQty - g.RejectedBefore AS TargetQty,
            CASE WHEN g.QCMode = 'S' AND g.IsInsp = 1 AND g.ProcessedQty - g.StepInspectedQty > 0
                 THEN g.ProcessedQty - g.StepInspectedQty ELSE 0 END AS AwaitingQCQty,
            CASE WHEN g.StepReworkWaiting > 0 THEN g.StepReworkWaiting ELSE 0 END AS ReworkPendingQty
      FROM  g
)
SELECT  h.JobCardTransNo, h.SubscID, h.SlNo, h.OperationNo, h.OperationName,
        h.MachineNo, h.MachineCode, h.MachineName, h.TimeMin,
        h.ProcessedQty, h.EntryCount, h.PrevQty,
        CASE WHEN h.PrevQty - h.ProcessedQty > 0 THEN h.PrevQty - h.ProcessedQty ELSE 0 END     AS AvailableQty,
        CASE WHEN h.TargetQty - h.ProcessedQty > 0 THEN h.TargetQty - h.ProcessedQty ELSE 0 END AS BalanceQty,
        CASE WHEN h.QCMode = 'L' THEN
                  CASE WHEN h.ProcessedQty >= h.JobQty THEN 'Completed'
                       WHEN h.ProcessedQty > 0         THEN 'In Progress'
                       WHEN h.PrevQty > 0              THEN 'Ready'
                       ELSE 'Pending' END
             WHEN h.ProcessedQty >= h.TargetQty AND h.AwaitingQCQty = 0 AND h.ReworkPendingQty = 0 THEN 'Completed'
             WHEN h.ProcessedQty >= h.TargetQty THEN 'Awaiting QC'
             WHEN h.ProcessedQty > 0            THEN 'In Progress'
             WHEN h.PrevQty > 0                 THEN 'Ready'
             ELSE 'Pending' END                                                                  AS StepState,
        CASE WHEN h.SlNo = h.LastSlNo THEN 1 ELSE 0 END                                          AS IsLast,
        h.IsInsp                                                                                 AS IsInspection,
        -- SQL 89
        h.QCMode,
        h.QCTick                    AS QCRequired,
        h.TargetQty,
        h.PassedQty,
        h.StepInspectedQty          AS InspectedQty,
        h.StepOKQty                 AS OKQty,
        h.StepReworkQty             AS ReworkQty,
        h.StepReworkInspectedQty    AS ReworkInspectedQty,
        h.ReworkPendingQty,
        h.StepRejectedQty           AS RejectedQty,
        h.StepScrapKg               AS ScrapKg,
        h.AwaitingQCQty,
        h.StepInspectionCount       AS InspectionCount
  FROM  h;
GO

/* ---------------------------------------------------------------------------
   4. VW_JobCardSummary - one row per live job card.
      'L' job cards: exactly as before (SQL 79).
      'S' job cards:
        JobStatus     Completed when final OK + all rejects >= job qty
        BalanceQty    job qty - final OK - all rejects
        OKQty         final OK (last operation) - what went to FG stock
        InspectedQty / ReworkQty / RejectedQty / AwaitingInspectionQty /
        ReworkPendingQty   summed over every QA operation
        Inspection*   the last operation (the final inspection)
   --------------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.VW_JobCardSummary
AS
SELECT  j.MTransNo                                      AS JobCardTransNo,
        j.SubscID,
        ISNULL(st.StepCount, 0)                         AS StepCount,
        ISNULL(st.TotalTimeMin, 0)                      AS TotalTimeMin,
        ISNULL(ec.EntryCount, 0)                        AS EntryCount,
        ec.LastEntryDate,
        ISNULL(lst.ProcessedQty, 0)                     AS CompletedQty,
        CASE WHEN md.QCMode = 'S'
             THEN CASE WHEN j.Qty - ISNULL(sq.FinalOKQty, 0) - ISNULL(sq.RejectedQty, 0) > 0
                       THEN j.Qty - ISNULL(sq.FinalOKQty, 0) - ISNULL(sq.RejectedQty, 0) ELSE 0 END
             ELSE CASE WHEN j.Qty - ISNULL(lst.ProcessedQty, 0) > 0
                       THEN j.Qty - ISNULL(lst.ProcessedQty, 0) ELSE 0 END END AS BalanceQty,
        CASE WHEN ISNULL(ec.EntryCount, 0) = 0 THEN 'Open'
             WHEN md.QCMode = 'S' AND ISNULL(sq.FinalOKQty, 0) + ISNULL(sq.RejectedQty, 0) >= j.Qty THEN 'Completed'
             WHEN md.QCMode = 'L' AND ISNULL(lst.ProcessedQty, 0) >= j.Qty THEN 'Completed'
             ELSE 'In Progress' END                     AS JobStatus,
        cur.SlNo                                        AS CurrentSlNo,
        CASE WHEN cur.SlNo IS NOT NULL THEN CONCAT(cur.SlNo, N' - ', cur.OperationName)
             WHEN ISNULL(st.StepCount, 0) > 0 THEN N'All operations done'
             ELSE N'' END                               AS CurrentStep,
        CASE WHEN md.QCMode = 'S' THEN lst.SlNo ELSE ins.SlNo END AS InspectionSlNo,
        CASE WHEN md.QCMode = 'S'
             THEN CASE WHEN lst.SlNo IS NOT NULL THEN CONCAT(lst.SlNo, N' - ', lst.OperationName) ELSE N'' END
             ELSE CASE WHEN ins.SlNo IS NOT NULL THEN CONCAT(ins.SlNo, N' - ', ins.OperationName) ELSE N'' END END
                                                        AS InspectionStep,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(lst.ProcessedQty, 0) ELSE ISNULL(ins.ProcessedQty, 0) END
                                                        AS InspectionEligibleQty,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.InspectedQty, 0) ELSE ISNULL(iq.InspectedQty, 0) END AS InspectedQty,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.FinalOKQty, 0)   ELSE ISNULL(iq.OKQty, 0) END        AS OKQty,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.ReworkQty, 0)    ELSE ISNULL(iq.ReworkQty, 0) END    AS ReworkQty,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.RejectedQty, 0)  ELSE ISNULL(iq.RejectedQty, 0) END  AS RejectedQty,
        ISNULL(iq.InspectionCount, 0)                   AS InspectionCount,
        iq.LastInspDate,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.AwaitingQCQty, 0)
             ELSE CASE WHEN ISNULL(ins.ProcessedQty, 0) - ISNULL(iq.InspectedQty, 0) > 0
                       THEN ISNULL(ins.ProcessedQty, 0) - ISNULL(iq.InspectedQty, 0) ELSE 0 END END
                                                        AS AwaitingInspectionQty,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.ReworkInspectedQty, 0) ELSE ISNULL(iq.ReworkInspectedQty, 0) END
                                                        AS ReworkInspectedQty,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.ReworkPendingQty, 0)
             ELSE CASE WHEN ISNULL(iq.ReworkAllQty, 0) - ISNULL(iq.ReworkInspectedQty, 0) > 0
                       THEN ISNULL(iq.ReworkAllQty, 0) - ISNULL(iq.ReworkInspectedQty, 0) ELSE 0 END END
                                                        AS ReworkPendingQty,
        ISNULL(iss.IssuedQty, 0)                        AS RMIssuedQty,
        CASE WHEN j.RMQty - ISNULL(iss.IssuedQty, 0) > 0
             THEN j.RMQty - ISNULL(iss.IssuedQty, 0) ELSE 0 END AS RMBalanceQty,
        -- SQL 89
        md.QCMode,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.FinalOKQty, 0) ELSE ISNULL(iq.OKQty, 0) END AS FinalOKQty,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.AwaitingQCQty, 0) + ISNULL(sq.ReworkPendingQty, 0) ELSE 0 END AS QCPendingQty,
        CASE WHEN md.QCMode = 'S' THEN ISNULL(sq.ScrapKg, 0) ELSE 0 END AS ScrapKg
  FROM  dbo.JobCardMst j
 CROSS APPLY (SELECT CASE WHEN j.QCMode = 'S' THEN 'S' ELSE 'L' END AS QCMode) md
 OUTER APPLY (SELECT COUNT(*) AS StepCount, SUM(v.TimeMin) AS TotalTimeMin
                FROM dbo.VW_JobCardStep v WHERE v.JobCardTransNo = j.MTransNo) st
 OUTER APPLY (SELECT COUNT(*) AS EntryCount, MAX(e.EntryDate) AS LastEntryDate
                FROM dbo.JobCardEntry e WHERE e.MTransNo = j.MTransNo AND e.DeleteStatus = 'N') ec
 OUTER APPLY (SELECT TOP (1) v.SlNo, v.OperationName, v.ProcessedQty
                FROM dbo.VW_JobCardStep v WHERE v.JobCardTransNo = j.MTransNo AND v.IsLast = 1) lst
 OUTER APPLY (SELECT TOP (1) v.SlNo, v.OperationName
                FROM dbo.VW_JobCardStep v
               WHERE v.JobCardTransNo = j.MTransNo AND v.StepState <> 'Completed'
               ORDER BY v.SlNo) cur
 OUTER APPLY (SELECT TOP (1) v.SlNo, v.OperationName, v.ProcessedQty
                FROM dbo.VW_JobCardStep v WHERE v.JobCardTransNo = j.MTransNo AND v.IsInspection = 1) ins
 -- 'L': first-pass (Normal) inspections only for Inspected / Rework; OK and
 -- Rejected count every inspection (SQL 79).
 OUTER APPLY (SELECT SUM(CASE WHEN x.InspType = 'Rework' THEN 0 ELSE x.InspectedQty END) AS InspectedQty,
                     SUM(x.OKQty) AS OKQty,
                     SUM(CASE WHEN x.InspType = 'Rework' THEN 0 ELSE x.ReworkQty END) AS ReworkQty,
                     SUM(x.ReworkQty) AS ReworkAllQty,
                     SUM(CASE WHEN x.InspType = 'Rework' THEN x.InspectedQty ELSE 0 END) AS ReworkInspectedQty,
                     SUM(x.RejectedQty) AS RejectedQty,
                     COUNT(*) AS InspectionCount, MAX(x.InspDate) AS LastInspDate
                FROM dbo.JobCardInspection x
               WHERE x.JobCardTransNo = j.MTransNo AND x.DeleteStatus = 'N') iq
 -- 'S': summed over the QA operations of the route.
 OUTER APPLY (SELECT SUM(v.InspectedQty) AS InspectedQty,
                     SUM(CASE WHEN v.IsLast = 1 THEN v.OKQty ELSE 0 END) AS FinalOKQty,
                     SUM(v.ReworkQty) AS ReworkQty,
                     SUM(v.ReworkInspectedQty) AS ReworkInspectedQty,
                     SUM(v.ReworkPendingQty) AS ReworkPendingQty,
                     SUM(v.RejectedQty) AS RejectedQty,
                     SUM(v.AwaitingQCQty) AS AwaitingQCQty,
                     SUM(v.ScrapKg) AS ScrapKg
                FROM dbo.VW_JobCardStep v
               WHERE md.QCMode = 'S' AND v.JobCardTransNo = j.MTransNo AND v.IsInspection = 1) sq
 OUTER APPLY (SELECT SUM(d.Qty) AS IssuedQty
                FROM dbo.StoreIssueMst m
                JOIN dbo.StoreIssueDtl d ON d.MTransNo = m.MTransNo AND d.DeleteStatus = 'N'
               WHERE m.TargetType = 'Job Card' AND m.TargetTransNo = j.MTransNo
                 AND m.DeleteStatus = 'N') iss
 WHERE  j.DeleteStatus = 'N';
GO

/* ---------------------------------------------------------------------------
   5. SP_JobCardInspection - stage-aware (the 'L' rules are unchanged).
      @StepSlNo  the QA operation inspected ('S' job cards only; NULL for 'L')
      @ScrapKg   weight of the rejected pieces ('S' only; required when rejected)
   --------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.SP_JobCardInspection
    @ID             INT            OUTPUT,
    @Message        VARCHAR(250)   OUTPUT,
    @Status         VARCHAR(10),
    @MTransNo       INT,
    @InspDate       DATE,
    @JobCardTransNo INT,
    @InspectedBy    VARCHAR(100),
    @InspectedQty   NUMERIC(18, 3),
    @OKQty          NUMERIC(18, 3),
    @ReworkQty      NUMERIC(18, 3),
    @RejectedQty    NUMERIC(18, 3),
    @Remarks        VARCHAR(250),
    @SystemIP       VARCHAR(20),
    @UserNo         INT,
    @DeleteReason   VARCHAR(250),
    @SubscID        INT,
    @InspType       VARCHAR(10)    = 'Normal',   -- 'Normal' | 'Rework' (re-inspection of reworked pieces)
    @StepSlNo       INT            = NULL,       -- SQL 89
    @ScrapKg        NUMERIC(14, 3) = NULL        -- SQL 89
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @ID = 0;
    SET @Message = '';

    IF @Status IN ('Update', 'Delete') AND NOT EXISTS (
           SELECT 1 FROM dbo.JobCardInspection
            WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N')
    BEGIN
        SET @Message = 'Inspection not found.';
        RETURN;
    END;

    IF @Status NOT IN ('Insert', 'Update', 'Delete')
    BEGIN
        SET @Message = 'Unknown status.';
        RETURN;
    END;

    -- An inspection keeps its job card, operation and type once saved.
    IF @Status IN ('Update', 'Delete')
        SELECT @JobCardTransNo = JobCardTransNo, @StepSlNo = StepSlNo, @InspType = ISNULL(InspType, 'Normal')
          FROM dbo.JobCardInspection WHERE MTransNo = @MTransNo;
    SET @InspType = CASE WHEN @InspType = 'Rework' THEN 'Rework' ELSE 'Normal' END;

    IF @Status <> 'Delete' AND @OKQty + @ReworkQty + @RejectedQty <> @InspectedQty
    BEGIN
        SET @Message = 'OK + Rework + Rejected must equal the Inspected Quantity.';
        RETURN;
    END;

    DECLARE @No VARCHAR(30), @Mode CHAR(1), @Txt VARCHAR(250);
    -- Its own transaction, or a savepoint inside the caller's (a refusal never ends the caller's).
    DECLARE @tc INT = @@TRANCOUNT;

    IF @tc = 0 BEGIN TRAN; ELSE SAVE TRANSACTION JCI89;
        SELECT @No = j.JobCardNo, @Mode = CASE WHEN j.QCMode = 'S' THEN 'S' ELSE 'L' END
          FROM dbo.JobCardMst j WITH (UPDLOCK, HOLDLOCK)
         WHERE j.MTransNo = @JobCardTransNo AND j.SubscID = @SubscID AND j.DeleteStatus = 'N';

        IF @No IS NULL
        BEGIN
            IF @tc = 0 ROLLBACK; ELSE ROLLBACK TRANSACTION JCI89;
            SET @Message = 'Select a job card.';
            RETURN;
        END;

        IF @Status = 'Delete'
        BEGIN
            UPDATE dbo.JobCardInspection
               SET DeleteStatus = 'Y', DeleteReason = @DeleteReason, SystemIP = @SystemIP,
                   ModifiedBy = @UserNo, ModifiedOn = SYSDATETIME()
             WHERE MTransNo = @MTransNo AND SubscID = @SubscID;
            SET @ID = @MTransNo;
        END
        ELSE
        BEGIN
            IF @Mode = 'S'
            BEGIN
                -- The operation inspected must be a QA operation of the job card's route.
                IF NOT EXISTS (SELECT 1 FROM dbo.VW_JobCardStep v
                                WHERE v.JobCardTransNo = @JobCardTransNo AND v.SlNo = @StepSlNo AND v.IsInspection = 1)
                BEGIN
                    IF @tc = 0 ROLLBACK; ELSE ROLLBACK TRANSACTION JCI89;
                    SET @Message = 'Select the operation to inspect (an operation with QA on the route of ' + @No + ').';
                    RETURN;
                END;
                SET @ScrapKg = CASE WHEN @RejectedQty > 0 THEN ISNULL(@ScrapKg, 0) ELSE 0 END;
                IF @RejectedQty > 0 AND @ScrapKg <= 0
                BEGIN
                    IF @tc = 0 ROLLBACK; ELSE ROLLBACK TRANSACTION JCI89;
                    SET @Message = 'Enter the scrap weight (kg) of the rejected pieces.';
                    RETURN;
                END;
            END
            ELSE
            BEGIN
                -- Old job cards: one inspection at the end, no stage, no scrap.
                SET @StepSlNo = NULL;
                SET @ScrapKg = NULL;
            END;

            DECLARE @Self INT = CASE WHEN @Status = 'Update' THEN @MTransNo ELSE 0 END;
            DECLARE @Processed NUMERIC(18, 3), @StepLabel VARCHAR(120);
            IF @Mode = 'S'
                SELECT @Processed = v.ProcessedQty, @StepLabel = CONCAT(v.SlNo, ' - ', v.OperationName)
                  FROM dbo.VW_JobCardStep v WHERE v.JobCardTransNo = @JobCardTransNo AND v.SlNo = @StepSlNo;
            ELSE
                SELECT @Processed = s.InspectionEligibleQty, @StepLabel = s.InspectionStep
                  FROM dbo.VW_JobCardSummary s WHERE s.JobCardTransNo = @JobCardTransNo;

            IF @InspType = 'Rework'
            BEGIN
                -- Re-inspection: capped by the reworked pieces still waiting at the operation.
                DECLARE @ReworkWaiting NUMERIC(18, 3) =
                    ISNULL((SELECT SUM(ReworkQty) - SUM(CASE WHEN ISNULL(InspType, 'Normal') = 'Rework' THEN InspectedQty ELSE 0 END)
                              FROM dbo.JobCardInspection
                             WHERE JobCardTransNo = @JobCardTransNo AND DeleteStatus = 'N' AND MTransNo <> @Self
                               AND ISNULL(StepSlNo, 0) = ISNULL(@StepSlNo, 0)), 0);
                IF @InspectedQty > @ReworkWaiting
                BEGIN
                    IF @tc = 0 ROLLBACK; ELSE ROLLBACK TRANSACTION JCI89;
                    SET @Message = CONCAT('Only ', FORMAT(CASE WHEN @ReworkWaiting > 0 THEN @ReworkWaiting ELSE 0 END, '0.###'),
                                          ' reworked pieces of ', @No,
                                          CASE WHEN @Mode = 'S' THEN ' at operation ' + @StepLabel ELSE '' END,
                                          ' are waiting for re-inspection.');
                    RETURN;
                END;
            END
            ELSE
            BEGIN
                DECLARE @Already NUMERIC(18, 3) =
                    ISNULL((SELECT SUM(InspectedQty) FROM dbo.JobCardInspection
                             WHERE JobCardTransNo = @JobCardTransNo AND DeleteStatus = 'N' AND ISNULL(InspType, 'Normal') = 'Normal'
                               AND MTransNo <> @Self AND ISNULL(StepSlNo, 0) = ISNULL(@StepSlNo, 0)), 0);
                IF @Already + @InspectedQty > ISNULL(@Processed, 0)
                BEGIN
                    IF @tc = 0 ROLLBACK; ELSE ROLLBACK TRANSACTION JCI89;
                    SET @Message = CONCAT('Only ', FORMAT(CASE WHEN ISNULL(@Processed, 0) - @Already > 0 THEN ISNULL(@Processed, 0) - @Already ELSE 0 END, '0.###'),
                                          ' pieces of ', @No,
                                          CASE WHEN @Mode = 'S' THEN ' at operation ' + @StepLabel ELSE '' END,
                                          ' are awaiting inspection.');
                    RETURN;
                END;
            END;

            IF @Status = 'Insert'
            BEGIN
                DECLARE @Year INT = dbo.FN_FYCode(@InspDate);
                DECLARE @DocNo INT =
                    ISNULL((SELECT MAX(DocNo) FROM dbo.JobCardInspection WITH (UPDLOCK, HOLDLOCK)
                             WHERE SubscID = @SubscID AND DocYear = @Year), 0) + 1;

                INSERT INTO dbo.JobCardInspection
                       (DocYear, DocNo, InspectionNo, InspDate, JobCardTransNo, InspectedBy,
                        InspectedQty, OKQty, ReworkQty, RejectedQty, Remarks, SystemIP, CreatedBy, CreatedOn, SubscID, InspType,
                        StepSlNo, ScrapKg)
                VALUES (@Year, @DocNo, CONCAT('INS-', @Year, '-', RIGHT('0000' + CAST(@DocNo AS VARCHAR(10)), 4)),
                        @InspDate, @JobCardTransNo, @InspectedBy,
                        @InspectedQty, @OKQty, @ReworkQty, @RejectedQty, @Remarks, @SystemIP, @UserNo, SYSDATETIME(), @SubscID, @InspType,
                        @StepSlNo, @ScrapKg);
                SET @ID = SCOPE_IDENTITY();
            END
            ELSE
            BEGIN
                UPDATE dbo.JobCardInspection
                   SET InspDate = @InspDate, InspectedBy = @InspectedBy,
                       InspectedQty = @InspectedQty, OKQty = @OKQty, ReworkQty = @ReworkQty,
                       RejectedQty = @RejectedQty, Remarks = @Remarks, SystemIP = @SystemIP,
                       ScrapKg = @ScrapKg,
                       ModifiedBy = @UserNo, ModifiedOn = SYSDATETIME()
                 WHERE MTransNo = @MTransNo AND SubscID = @SubscID;
                SET @ID = @MTransNo;
            END;
        END;

        -- ── After the change: nothing already built on it may be undercut ──
        -- (a) Rework already re-inspected stays covered by rework marked, per operation.
        IF EXISTS (SELECT 1 FROM dbo.JobCardInspection
                    WHERE JobCardTransNo = @JobCardTransNo AND DeleteStatus = 'N'
                    GROUP BY ISNULL(StepSlNo, 0)
                   HAVING SUM(ReworkQty) - SUM(CASE WHEN ISNULL(InspType, 'Normal') = 'Rework' THEN InspectedQty ELSE 0 END) < 0)
        BEGIN
            IF @tc = 0 ROLLBACK; ELSE ROLLBACK TRANSACTION JCI89;
            SET @ID = 0;
            SET @Message = CONCAT('Reworked pieces of ', @No, ' have already been re-inspected. Delete or correct that Rework re-inspection first.');
            RETURN;
        END;

        -- (b) Stage-wise: what QA passed at an operation must still cover what the
        --     next operation has processed.
        IF @Mode = 'S'
        BEGIN
            SET @Txt = NULL;
            SELECT TOP (1) @Txt = CONCAT(FORMAT(x.NextProcessed, '0.###'), ' pieces of ', @No, ' have already been processed at operation ',
                                         x.NextSlNo, ', but only ', FORMAT(x.OKQty, '0.###'), ' would be passed by QA at operation ',
                                         x.SlNo, '. Correct the production entries of operation ', x.NextSlNo, ' first.')
              FROM (SELECT v.SlNo, v.OKQty, v.IsInspection,
                           LEAD(v.ProcessedQty) OVER (ORDER BY v.SlNo) AS NextProcessed,
                           LEAD(v.SlNo) OVER (ORDER BY v.SlNo) AS NextSlNo
                      FROM dbo.VW_JobCardStep v WHERE v.JobCardTransNo = @JobCardTransNo) x
             WHERE x.IsInspection = 1 AND x.NextSlNo IS NOT NULL AND x.NextProcessed > x.OKQty
             ORDER BY x.SlNo;
            IF @Txt IS NOT NULL
            BEGIN
                IF @tc = 0 ROLLBACK; ELSE ROLLBACK TRANSACTION JCI89;
                SET @ID = 0;
                SET @Message = @Txt;
                RETURN;
            END;
        END;

        -- (c) Scrap kg already sold on a Scrap Disposal stays covered.
        IF EXISTS (SELECT 1 FROM dbo.FN_ReturnScrapShort(@SubscID))
        BEGIN
            IF @tc = 0 ROLLBACK; ELSE ROLLBACK TRANSACTION JCI89;
            SET @ID = 0;
            SET @Message = 'The scrap kg of these rejected pieces is already sold on a Scrap Disposal. Change that Scrap Disposal first.';
            RETURN;
        END;
    IF @tc = 0 COMMIT;
END;
GO

/* ---------------------------------------------------------------------------
   6. Scrap stock: rejected pieces of stage-wise job cards (TxnType REJECT).
      Same ledger as SQL 88 (sales-return scrap, failed rework, disposals).
   --------------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.VW_ReturnScrapStock
AS
SELECT  CAST('RETURN' AS VARCHAR(10)) AS TxnType,
        l.MTransNo AS RefTransNo, l.TransSlNo AS RefTransSlNo,
        CAST(l.DocYear AS VARCHAR(10)) AS DocYear, l.DocNo, CAST(l.DocDate AS DATE) AS DocDate,
        l.PartNo, l.Grade,
        l.ScrapQty AS Qty,
        CAST(l.ScrapKg AS NUMERIC(14, 3)) AS InKg, CAST(0 AS NUMERIC(14, 3)) AS OutKg,
        CAST(l.VendorName AS VARCHAR(250)) AS Party,
        CAST(l.ScrapReason AS VARCHAR(250)) AS Reason,
        l.SubscID
  FROM  dbo.VW_SalesReturnLine l
 WHERE  l.ScrapQty > 0
UNION ALL
SELECT  'REWORK', w.MTransNo, w.ReturnDtlNo,
        CAST(w.DocYear AS VARCHAR(10)), w.DocNo, w.DoneDate,
        l.PartNo, l.Grade,
        w.FailedQty,
        w.FailedKg, CAST(0 AS NUMERIC(14, 3)),
        CAST(l.VendorName AS VARCHAR(250)),
        CAST(CONCAT('Rework failed - ', w.Process) AS VARCHAR(250)),
        w.SubscID
  FROM  dbo.SalesReturnRework w
  JOIN  dbo.VW_SalesReturnLine l ON l.TransSlNo = w.ReturnDtlNo
 WHERE  w.DeleteStatus = 'N' AND w.FailedQty > 0
UNION ALL
-- SQL 89: pieces rejected by QA at an operation of a stage-wise job card.
SELECT  'REJECT', i.MTransNo, i.JobCardTransNo,
        CAST(i.DocYear AS VARCHAR(10)), i.DocNo, i.InspDate,
        j.PartNo, LTRIM(RTRIM(ISNULL(j.Grade, ''))),
        i.RejectedQty,
        CAST(ISNULL(i.ScrapKg, 0) AS NUMERIC(14, 3)), CAST(0 AS NUMERIC(14, 3)),
        CAST(j.JobCardNo AS VARCHAR(250)),
        CAST(CONCAT('Rejected at ', i.StepSlNo, ' - ', LTRIM(RTRIM(ISNULL(op.MasterName, ''))),
                    ISNULL(' (' + NULLIF(LTRIM(RTRIM(i.RejectionReason)), '') + ')', '')) AS VARCHAR(250)),
        i.SubscID
  FROM  dbo.JobCardInspection i
  JOIN  dbo.JobCardMst j ON j.MTransNo = i.JobCardTransNo AND j.DeleteStatus = 'N'
  LEFT  JOIN dbo.RoutingChartDtl rd ON rd.MTransNo = j.RouteNo AND rd.SlNo = i.StepSlNo AND rd.DeleteStatus = 'N'
  LEFT  JOIN dbo.OtherMaster op ON op.MTransNo = rd.Operation
 WHERE  i.DeleteStatus = 'N' AND i.StepSlNo IS NOT NULL AND i.RejectedQty > 0
UNION ALL
SELECT  'DISPOSAL', m.MTransNo, d.TransSlNo,
        CAST(m.DocYear AS VARCHAR(10)), m.DocNo, m.DocDate,
        d.PartNo, LTRIM(RTRIM(d.Grade)),
        CAST(0 AS NUMERIC(14, 4)),
        CAST(0 AS NUMERIC(14, 3)), d.Kg,
        CAST(m.BuyerName AS VARCHAR(250)),
        CAST(CONCAT('Sold', ISNULL(' - Tally ' + NULLIF(LTRIM(RTRIM(m.TallyRef)), ''), '')) AS VARCHAR(250)),
        m.SubscID
  FROM  dbo.ScrapDisposalMst m
  JOIN  dbo.ScrapDisposalDtl d ON d.MTransNo = m.MTransNo AND d.DeleteStatus = 'N'
 WHERE  m.DeleteStatus = 'N';
GO

/* ---------------------------------------------------------------------------
   7. Finished-goods stock: only the last operation's OK of a stage-wise job
      card (an old job card's inspections, StepSlNo NULL, count as before).
   --------------------------------------------------------------------------- */
DECLARE @def NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID('dbo.VW_StoreStock'));
DECLARE @find NVARCHAR(200) = N'ISNULL(I.OKQty, 0) > 0';
IF @def IS NULL
    PRINT 'WARNING: dbo.VW_StoreStock not found.';
ELSE IF CHARINDEX('SQL 89', @def) > 0
    PRINT 'VW_StoreStock already has the SQL 89 change.';
ELSE IF CHARINDEX(@find, @def) = 0
    PRINT 'WARNING: VW_StoreStock - the PRODUCTION rows were not found; stage OK would count as stock. Send this output back.';
ELSE
BEGIN
    SET @def = STUFF(@def, CHARINDEX(@find, @def), LEN(@find), @find + N'
   -- SQL 89: a stage-wise job card adds to stock only the OK of its last operation.
   AND  (I.StepSlNo IS NULL
         OR I.StepSlNo = (SELECT MAX(rd.SlNo) FROM dbo.RoutingChartDtl rd
                           WHERE rd.MTransNo = J.RouteNo AND rd.DeleteStatus = ''N''))');
    DECLARE @at INT = PATINDEX(N'%CREATE[ ' + NCHAR(9) + NCHAR(13) + NCHAR(10) + N']%VIEW%', @def);
    SET @def = STUFF(@def, @at, CHARINDEX('VIEW', @def, @at) + 4 - @at, 'ALTER VIEW');
    EXEC sys.sp_executesql @def;
    PRINT 'VW_StoreStock: only the last operation''s OK of a stage-wise job card goes to stock.';
END
GO

/* ---------------------------------------------------------------------------
   8. Menu row and access grants: QC Pending (Quality)
   --------------------------------------------------------------------------- */
DECLARE @Page VARCHAR(150) = 'Modules/Quality/QCPending.html';
IF NOT EXISTS (SELECT 1 FROM dbo.Menulist WHERE ModulePage = @Page)
BEGIN
    INSERT INTO dbo.Menulist (MTransNo, Category, CSLNo, Section, SSLNo, ModuleName, MSLNo, ModuleIcon, ModulePage)
    SELECT ISNULL(MAX(m.MTransNo), 0) + 1, 'EMS', 1, 'Quality',
           ISNULL((SELECT TOP (1) SSLNo FROM dbo.Menulist WHERE Section = 'Quality'), 7),
           'QC Pending', 25, 'bi-hourglass-split', @Page
      FROM dbo.Menulist m;
    PRINT 'Menu row added: Quality > QC Pending';
END
INSERT INTO dbo.AccessTemplate (TemplateName, Department, ModuleNo, AuthType, MyFavorite, SubscID)
SELECT T.TemplateName, T.Department, M.MTransNo, 'A', 'N', T.SubscID
  FROM (SELECT TemplateName, SubscID, MAX(Department) AS Department
          FROM dbo.AccessTemplate WHERE TemplateName IS NOT NULL
         GROUP BY TemplateName, SubscID) T
 CROSS JOIN (SELECT MTransNo FROM dbo.Menulist WHERE ModulePage = @Page) M
 WHERE NOT EXISTS (SELECT 1 FROM dbo.AccessTemplate A
                    WHERE A.TemplateName = T.TemplateName AND A.SubscID = T.SubscID AND A.ModuleNo = M.MTransNo);
PRINT CONVERT(VARCHAR(10), @@ROWCOUNT) + ' access grant(s) added for QC Pending.';
GO

PRINT '89_StageQC.sql done.';
GO
