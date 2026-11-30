/* ============================================================================
   84_DieFromPartMaster.sql  (idempotent)

   The die is now picked from Part Master instead of a typed Die Code.

   Part Master already holds the dies as items of Part Type DIE (the shop's die
   numbers - C1, P1, V79 ... - named after the component they forge). Die
   Master now links two things:
     * Die         - DieMst.DieItemNo -> the Part Master DIE item; its Part Code
                     is the die code (DieMst.DieCode keeps a copy for older
                     reports).
     * Forged Part - DieMst.PartNo + GradeNo -> the component the die forges and
                     its grade, as before (Production Plan and Job Card Status
                     match dies on these).
   Rules (SP_DieMst):
     * the die item must be Part Type DIE and is registered once in Die Master;
     * the forged part may not be a DIE item;
     * several dies of one forged part + grade are allowed when each is its own
       die item.

   Existing rows:
     * a die whose "forged part" is really a DIE item (the old single dropdown
       held any Part Master part) gets that item as its Die. Its forged part
       is left as it was and Die Master shows "Forged part not set" until
       someone picks the component on the next edit;
     * a die with a typed Die Code that matches a DIE item's Part Code is
       linked to that item.
   The rows needing attention are listed at the end of this script.
   ============================================================================ */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF COL_LENGTH('dbo.DieMst', 'DieItemNo') IS NULL
    ALTER TABLE dbo.DieMst ADD DieItemNo INT NULL;
GO
IF OBJECT_ID('dbo.FK_DieMst_DieItem', 'F') IS NULL
    ALTER TABLE dbo.DieMst ADD CONSTRAINT FK_DieMst_DieItem FOREIGN KEY (DieItemNo) REFERENCES dbo.PartMaster (MTransNo);
GO
-- 1. A die whose part is a DIE item: that item is the die.
;WITH c AS (
    SELECT d.MTransNo, d.PartNo, p.PartCode,
           ROW_NUMBER() OVER (PARTITION BY d.SubscID, d.PartNo ORDER BY d.MTransNo) AS rn
      FROM dbo.DieMst d
      JOIN dbo.PartMaster p ON p.MTransNo = d.PartNo AND UPPER(LTRIM(RTRIM(ISNULL(p.PartType, '')))) = 'DIE'
     WHERE d.DeleteStatus = 'N' AND d.DieItemNo IS NULL
       AND NOT EXISTS (SELECT 1 FROM dbo.DieMst o WHERE o.SubscID = d.SubscID AND o.DeleteStatus = 'N' AND o.DieItemNo = d.PartNo))
UPDATE d SET d.DieItemNo = c.PartNo, d.DieCode = UPPER(LTRIM(RTRIM(c.PartCode)))
  FROM dbo.DieMst d JOIN c ON c.MTransNo = d.MTransNo
 WHERE c.rn = 1
   AND NOT EXISTS (SELECT 1 FROM dbo.DieMst x WHERE x.SubscID = d.SubscID AND x.DeleteStatus = 'N'
                    AND x.MTransNo <> d.MTransNo AND x.DieCode = UPPER(LTRIM(RTRIM(c.PartCode))));
PRINT CONVERT(VARCHAR(10), @@ROWCOUNT) + ' die(s) linked to the DIE item they pointed at.';
GO
-- 2. A typed Die Code that is a DIE item's Part Code.
;WITH c AS (
    SELECT d.MTransNo, p.MTransNo AS ItemNo,
           ROW_NUMBER() OVER (PARTITION BY d.SubscID, p.MTransNo ORDER BY d.MTransNo) AS rn
      FROM dbo.DieMst d
      JOIN dbo.PartMaster p ON p.SubscID = d.SubscID AND p.DeleteStatus = 'N'
                           AND UPPER(LTRIM(RTRIM(ISNULL(p.PartType, '')))) = 'DIE'
                           AND UPPER(LTRIM(RTRIM(p.PartCode))) = UPPER(LTRIM(RTRIM(d.DieCode)))
     WHERE d.DeleteStatus = 'N' AND d.DieItemNo IS NULL AND NULLIF(LTRIM(RTRIM(d.DieCode)), '') IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM dbo.DieMst o WHERE o.SubscID = d.SubscID AND o.DeleteStatus = 'N' AND o.DieItemNo = p.MTransNo))
UPDATE d SET d.DieItemNo = c.ItemNo
  FROM dbo.DieMst d JOIN c ON c.MTransNo = d.MTransNo
 WHERE c.rn = 1;
PRINT CONVERT(VARCHAR(10), @@ROWCOUNT) + ' die(s) linked by their Die Code.';
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_DieMst_DieItem' AND object_id = OBJECT_ID('dbo.DieMst'))
    CREATE UNIQUE INDEX UX_DieMst_DieItem ON dbo.DieMst (SubscID, DieItemNo) WHERE DieItemNo IS NOT NULL AND DeleteStatus = 'N';
GO
/*----------------------------------------------------------------------------
  SP_DieMst (from SQL 77, with the die item)
----------------------------------------------------------------------------*/
CREATE OR ALTER PROCEDURE dbo.SP_DieMst
    @ID            INT            OUTPUT,
    @MTransNo      INT,
    @MCount        INT,
    @PartNo        INT,
    @GradeNo       INT,
    @DieType       VARCHAR(50),
    @MaxQty        NUMERIC(12, 2),
    @OpeningQty    NUMERIC(12, 2),
    @Remarks       VARCHAR(200),
    @LockStatus    CHAR(1),
    @CreatedBy     INT,
    @CreatedOn     DATETIME2,
    @ModifiedBy    INT,
    @ModifiedOn    DATETIME2,
    @DeleteReason  VARCHAR(250),
    @SubscID       INT,
    @Status        VARCHAR(20),
    @Message       NVARCHAR(200)  OUTPUT,
    @DieCode       VARCHAR(30)    = NULL,     -- SQL 77; used only when no die item is given
    @DieItemNo     INT            = NULL      -- SQL 84: the Part Master item (type DIE) that IS the die;
                                              -- NULL on Update = keep the stored one
AS
BEGIN
    SET NOCOUNT ON;
    SET @ID = 0;
    SET @Message = N'';

    DECLARE @Code VARCHAR(50), @CurCode VARCHAR(50), @Grade VARCHAR(50),
            @CurPart INT, @CurGrade INT, @CurDieCode VARCHAR(30), @CurItem INT, @Entries INT = 0,
            @ItemNo INT = NULLIF(@DieItemNo, 0), @ItemType VARCHAR(30), @PartType VARCHAR(30),
            @Used NUMERIC(12,2) = 0,
            @Max  NUMERIC(12,2) = ISNULL(@MaxQty, 0),
            @Open NUMERIC(12,2) = ISNULL(@OpeningQty, 0),
            @NewCode VARCHAR(30) = NULLIF(UPPER(LTRIM(RTRIM(ISNULL(@DieCode, '')))), '');

    BEGIN TRY
        -- Current row + its live production (needed by Update and Delete).
        IF @Status IN ('Update', 'Delete')
        BEGIN
            SELECT @CurPart = d.PartNo, @CurGrade = d.GradeNo, @CurDieCode = d.DieCode, @CurItem = d.DieItemNo,
                   @CurCode = COALESCE(NULLIF(di.PartCode, ''), NULLIF(d.DieCode, ''), p.PartCode, 'This die')
              FROM dbo.DieMst d
              LEFT JOIN dbo.PartMaster p  ON p.MTransNo  = d.PartNo
              LEFT JOIN dbo.PartMaster di ON di.MTransNo = d.DieItemNo
             WHERE d.MTransNo = @MTransNo AND d.SubscID = @SubscID AND d.DeleteStatus = 'N';
            IF @CurPart IS NULL
            BEGIN SET @Message = N'Die not found.'; RETURN; END

            -- Die life counts forging-step entries only.
            SELECT @Entries = COUNT(*), @Used = ISNULL(SUM(e.Qty), 0)
              FROM dbo.JobCardEntry e
             WHERE e.DieNo = @MTransNo AND e.DeleteStatus = 'N'
               AND e.StepSlNo = dbo.FN_JobCardForgeStep(e.MTransNo);
        END

        -- On Update a missing die item / code keeps the stored one.
        IF @Status = 'Update' AND @ItemNo IS NULL SET @ItemNo = @CurItem;
        IF @Status = 'Update' AND @DieCode IS NULL SET @NewCode = @CurDieCode;

        IF @Status IN ('Insert', 'Update')
        BEGIN
            SELECT @Code = PartCode, @PartType = UPPER(LTRIM(RTRIM(ISNULL(PartType, '')))) FROM dbo.PartMaster
             WHERE MTransNo = @PartNo AND SubscID = @SubscID AND DeleteStatus = 'N';
            IF @Code IS NULL
            BEGIN SET @Message = N'Select the forged part from the Part Master list.'; RETURN; END

            -- SQL 84: the forged part is the component the die makes, never a die item.
            IF @PartType = 'DIE'
            BEGIN SET @Message = N'Forged Part: pick the component this die forges. ' + @Code + N' is a die item (Part Type DIE).'; RETURN; END

            -- SQL 84: the die itself is a Part Master item of type DIE; its code is the die code.
            IF @ItemNo IS NOT NULL
            BEGIN
                SET @NewCode = NULL;
                SELECT @NewCode = UPPER(LTRIM(RTRIM(PartCode))), @ItemType = UPPER(LTRIM(RTRIM(ISNULL(PartType, ''))))
                  FROM dbo.PartMaster
                 WHERE MTransNo = @ItemNo AND SubscID = @SubscID AND DeleteStatus = 'N';
                IF @NewCode IS NULL
                BEGIN SET @Message = N'Select the die from the Part Master list.'; RETURN; END
                IF @ItemType <> 'DIE'
                BEGIN SET @Message = N'Die: ' + @NewCode + N' is not a die item. Set its Part Type to DIE in Part Master.'; RETURN; END
                IF EXISTS (SELECT 1 FROM dbo.DieMst
                            WHERE SubscID = @SubscID AND DeleteStatus = 'N' AND DieItemNo = @ItemNo
                              AND MTransNo <> CASE WHEN @Status = 'Update' THEN @MTransNo ELSE 0 END)
                BEGIN SET @Message = N'Die ' + @NewCode + N' is already registered in Die Master.'; RETURN; END
            END

            IF ISNULL(@GradeNo, 0) <= 0
            BEGIN SET @Message = N'Grade is required.'; RETURN; END

            SELECT @Grade = Grade FROM dbo.MaterialGrade
             WHERE PartNo = @PartNo AND GradeNo = @GradeNo AND SubscID = @SubscID AND DeleteStatus = 'N';
            IF @Grade IS NULL
            BEGIN SET @Message = N'The selected grade is not a grade of ' + @Code + N'.'; RETURN; END

            IF LTRIM(RTRIM(ISNULL(@DieType, ''))) = ''
            BEGIN SET @Message = N'Die Type is required.'; RETURN; END

            IF @Max < 0 OR @Open < 0
            BEGIN SET @Message = N'Quantities cannot be negative.'; RETURN; END

            -- A die code belongs to one die.
            IF @NewCode IS NOT NULL AND EXISTS (
                   SELECT 1 FROM dbo.DieMst
                    WHERE SubscID = @SubscID AND DeleteStatus = 'N' AND DieCode = @NewCode
                      AND MTransNo <> CASE WHEN @Status = 'Update' THEN @MTransNo ELSE 0 END)
            BEGIN SET @Message = N'Die Code ' + @NewCode + N' is already used by another die.'; RETURN; END

            -- Several dies per part + grade are allowed when each is its own
            -- Part Master die item (or, for older rows, has its own code).
            IF EXISTS (SELECT 1 FROM dbo.DieMst
                        WHERE PartNo = @PartNo AND GradeNo = @GradeNo AND SubscID = @SubscID AND DeleteStatus = 'N'
                          AND MTransNo <> CASE WHEN @Status = 'Update' THEN @MTransNo ELSE 0 END
                          AND (@NewCode IS NULL OR (DieItemNo IS NULL AND NULLIF(DieCode, '') IS NULL)))
            BEGIN
                SET @Message = N'A die for ' + @Code + N' in grade ' + @Grade + N' already exists. '
                             + N'To add another die for it, pick each die from Part Master (Part Type DIE).';
                RETURN;
            END

            IF @Status = 'Insert' SET @Used = 0;

            -- A die with production recorded keeps its part and grade.
            IF @Status = 'Update' AND @Entries > 0 AND @CurPart <> @PartNo
            BEGIN SET @Message = @CurCode + N' has production recorded against it, so its forged part cannot be changed.'; RETURN; END
            IF @Status = 'Update' AND @Entries > 0 AND @CurGrade <> @GradeNo
            BEGIN SET @Message = @CurCode + N' has production recorded against it, so its grade cannot be changed.'; RETURN; END

            IF @Open + @Used > @Max
            BEGIN
                SET @Message = N'Processed quantity (' + FORMAT(@Open + @Used, '0.##') + N' = opening '
                             + FORMAT(@Open, '0.##') + N' + production ' + FORMAT(@Used, '0.##')
                             + N') cannot exceed the Maximum Process Qty (' + FORMAT(@Max, '0.##') + N').';
                RETURN;
            END
        END
        ELSE IF @Status = 'Delete' AND @Entries > 0
        BEGIN
            SET @Message = @CurCode + N' has production recorded against it. Mark it Inactive instead.';
            RETURN;
        END

        BEGIN TRANSACTION;

        IF @Status = 'Insert'
        BEGIN
            INSERT INTO dbo.DieMst
                (PartNo, GradeNo, DieType, MaxQty, OpeningQty, UsedQty, ProcessQty, RemainingQty,
                 Remarks, LockStatus, LockCounter, CreatedBy, CreatedOn, DeleteStatus, DeleteReason, SubscID, DieCode, DieItemNo)
            VALUES
                (@PartNo, @GradeNo, LTRIM(RTRIM(@DieType)), @Max, @Open, 0, @Open,
                 CASE WHEN @Max - @Open > 0 THEN @Max - @Open ELSE 0 END,
                 LTRIM(RTRIM(@Remarks)), ISNULL(NULLIF(@LockStatus, ''), 'Y'), 1,
                 @CreatedBy, ISNULL(@CreatedOn, GETDATE()), 'N', NULL, @SubscID, @NewCode, @ItemNo);

            SET @ID = CONVERT(INT, SCOPE_IDENTITY());
            SET @Message = N'Die saved successfully.';
        END
        ELSE IF @Status = 'Update'
        BEGIN
            UPDATE dbo.DieMst
               SET PartNo       = @PartNo,
                   GradeNo      = @GradeNo,
                   DieCode      = @NewCode,
                   DieItemNo    = @ItemNo,
                   DieType      = LTRIM(RTRIM(@DieType)),
                   MaxQty       = @Max,
                   OpeningQty   = @Open,
                   UsedQty      = @Used,
                   ProcessQty   = @Open + @Used,
                   RemainingQty = CASE WHEN @Max - (@Open + @Used) > 0 THEN @Max - (@Open + @Used) ELSE 0 END,
                   Remarks      = LTRIM(RTRIM(@Remarks)),
                   LockStatus   = ISNULL(NULLIF(@LockStatus, ''), LockStatus),
                   LockCounter  = ISNULL(LockCounter, 0) + 1,
                   ModifiedBy   = @ModifiedBy,
                   ModifiedOn   = ISNULL(@ModifiedOn, GETDATE())
             WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';

            SET @ID = @MTransNo;
            SET @Message = N'Die updated successfully.';
        END
        ELSE IF @Status = 'Delete'
        BEGIN
            UPDATE dbo.DieMst
               SET DeleteStatus = 'Y', DeleteReason = @DeleteReason,
                   ModifiedBy = @ModifiedBy, ModifiedOn = ISNULL(@ModifiedOn, GETDATE())
             WHERE MTransNo = @MTransNo AND SubscID = @SubscID AND DeleteStatus = 'N';

            SET @ID = @MTransNo;
            SET @Message = N'Die deleted successfully.';
        END
        ELSE
            SET @Message = N'Unknown status.';

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        SET @ID = 0; SET @Message = ERROR_MESSAGE(); THROW;
    END CATCH
END;
GO

/* Dies to look at in Die Master. */
SELECT d.MTransNo AS DieNo,
       ISNULL(di.PartCode, '(no die item)') AS Die,
       p.PartCode AS [Forged part now],
       CASE WHEN UPPER(LTRIM(RTRIM(ISNULL(p.PartType, '')))) = 'DIE' THEN 'Pick the forged part (component)' ELSE '' END AS [Forged part],
       CASE WHEN d.DieItemNo IS NULL THEN 'Pick the die (Part Master, Part Type DIE)' ELSE '' END AS [Die item]
  FROM dbo.DieMst d
  LEFT JOIN dbo.PartMaster p  ON p.MTransNo  = d.PartNo
  LEFT JOIN dbo.PartMaster di ON di.MTransNo = d.DieItemNo
 WHERE d.DeleteStatus = 'N'
   AND (d.DieItemNo IS NULL OR UPPER(LTRIM(RTRIM(ISNULL(p.PartType, '')))) = 'DIE')
 ORDER BY d.MTransNo;
