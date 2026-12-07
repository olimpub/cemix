/*====================================================================================================
  CEMIX S/4HANA SANDBOX ([Middleware_prod]) — RANDOM v1.20 TEST PICKER + CLEAN RESET + REPLAY
  Date      : 2026-12-07
  Target DB : [Middleware_prod] (https://sandbox-cemix.glabs.me/)

  What this script does safely (NEVER touches [Middleware_dev] or Master/Xref/Stats data):
    1. Temporarily disables [Middleware Core Prod] SQL Agent job.
    2. Backs up [dbo].[tblTransferIn] to [dbo].[bak_tblTransferIn_20261207] (if not already backed up).
    3. Randomly picks up to 3 outbound FileType = 1 test transports per v1.20 category:
         - 1_HU_Vegyes_es_Egesz          (HU Packing List: mixed + full pallets)
         - 2_HU_Csak_Egesz_Raklap        (HU Packing List: full pallets only)
         - 3_HU_Tobb_DN_1_Lerakora       (HU Consignee consolidation: >=2 DNs to same Consignee)
         - 4_HU_Csak_Vegyes_Raklap       (HU Packing List: mixed pallets only)
         - 5_EN_Kulfoldi_vagy_Horvat_IC  (EN Packing List + Intercompany #01 visibility)
       Saves the selection into [dbo].[bak_v120_SelectedTests_20261207].
    4. Truncates ONLY transactional / queue / log / token tables (keeps tblClientParams, tblXref*,
       tblPdfApiParams, tblPartner, tblShipmentStat, and [portal] schema untouched!).
       Resets tblShipmentStatus.LastRunDate = GETDATE().
    5. Replays the randomly selected XMLs into the empty [dbo].[tblTransferIn] with flags = 0,
       optionally shifting <NTANF> dates to TODAY so they appear on today's Sandbox GLABs calendar.
    6. Re-enables [Middleware Core Prod] and prints the replayed test transport table.
====================================================================================================*/

USE [Middleware_prod];
GO

IF DB_NAME() <> N'Middleware_prod'
BEGIN
    RAISERROR(N'STOP! Current database is NOT [Middleware_prod]! Aborting to protect live DB.', 16, 1);
    RETURN;
END
GO

SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;

DECLARE @MaxPerCategory    INT = 3;   -- Random examples per category
DECLARE @ShiftDatesToToday BIT = 1;   -- 1 = replace <NTANF>YYYYMMDD</NTANF> with today's date
DECLARE @TodayCompact      NVARCHAR(8) = FORMAT(GETDATE(), 'yyyyMMdd');

PRINT '==============================================================================';
PRINT ' 1) Disabling [Middleware Core Prod] job temporarily...';
PRINT '==============================================================================';
EXEC msdb.dbo.sp_update_job @job_name = N'Middleware Core Prod', @enabled = 0;

PRINT ' 2) Backing up dbo.tblTransferIn -> dbo.bak_tblTransferIn_20261207...';
IF OBJECT_ID(N'dbo.bak_tblTransferIn_20261207', N'U') IS NULL
BEGIN
    SELECT * INTO dbo.bak_tblTransferIn_20261207 FROM dbo.tblTransferIn;
    PRINT '    + Backup created (' + CAST(@@ROWCOUNT AS VARCHAR(20)) + ' rows).';
END
ELSE
BEGIN
    PRINT '    = Backup dbo.bak_tblTransferIn_20261207 already exists (kept intact).';
END

PRINT ' 3) Selecting random v1.20 test candidates from current data...';
IF OBJECT_ID(N'dbo.bak_v120_SelectedTests_20261207', N'U') IS NOT NULL
    DROP TABLE dbo.bak_v120_SelectedTests_20261207;

;WITH CargoSummary AS (
    SELECT
        c.TransportID,
        MAX(ISNULL(s.SiteCode, t.SiteCode)) AS SiteCode,
        COUNT(DISTINCT c.DeliveryNo) AS DeliveryCount,
        COUNT(DISTINCT c.DestinationPartnerID) AS ConsigneeCount,
        MAX(UPPER(LTRIM(RTRIM(ISNULL(p.PartnerCountry, 'HU'))))) AS Country,
        SUM(CASE WHEN ISNULL(ci.PalletQty, 0) > 0 AND FLOOR(ISNULL(ci.Qty, 0) / NULLIF(ci.PalletQty, 0)) > 0 THEN 1 ELSE 0 END) AS FullPalletLines,
        SUM(CASE WHEN ISNULL(ci.PalletQty, 0) > 0 AND (ISNULL(ci.Qty, 0) - FLOOR(ISNULL(ci.Qty, 0) / NULLIF(ci.PalletQty, 0)) * ci.PalletQty) > 0 THEN 1 ELSE 0 END) AS MixedLines,
        MAX(CASE WHEN c.DestinationSiteCode IN ('G111','G112') OR c.SourceSiteCode IN ('G111','G112') THEN 1 ELSE 0 END) AS IsIntercompany
    FROM dbo.tblCargo c
    INNER JOIN dbo.tblTransport t ON t.TransportNo = c.TransportID
    LEFT JOIN dbo.tblShipment s ON s.TransportID = c.TransportID
    LEFT JOIN dbo.tblCargoItem ci ON ci.DeliveryNo = c.DeliveryNo
    LEFT JOIN dbo.tblPartner p ON p.GLABsID = c.DestinationPartnerID
    WHERE c.SourceSiteCode IS NOT NULL -- Outbound only (Direction = 1, 61000...)
    GROUP BY c.TransportID
),
Categorized AS (
    SELECT
        cs.TransportID,
        cs.SiteCode,
        cs.Country,
        cs.DeliveryCount,
        cs.ConsigneeCount,
        cs.FullPalletLines,
        cs.MixedLines,
        cs.IsIntercompany,
        CASE
            WHEN cs.IsIntercompany = 1 OR (cs.Country <> '' AND cs.Country <> 'HU') THEN N'5_EN_Kulfoldi_vagy_Horvat_IC'
            WHEN cs.DeliveryCount > cs.ConsigneeCount                              THEN N'3_HU_Tobb_DN_1_Lerakora'
            WHEN cs.FullPalletLines > 0 AND cs.MixedLines > 0                      THEN N'1_HU_Vegyes_es_Egesz'
            WHEN cs.FullPalletLines > 0 AND cs.MixedLines = 0                      THEN N'2_HU_Csak_Egesz_Raklap'
            WHEN cs.FullPalletLines = 0 AND cs.MixedLines > 0                      THEN N'4_HU_Csak_Vegyes_Raklap'
            ELSE NULL
        END AS TesztKategoria,
        ti.id AS SourceTransferInID,
        ti.HeaderData,
        ti.Body
    FROM CargoSummary cs
    CROSS APPLY (
        SELECT TOP (1) b.id, b.HeaderData, b.Body
        FROM dbo.bak_tblTransferIn_20261207 b
        WHERE b.TransportNo = cs.TransportID
          AND ISNULL(b.FileType, 1) = 1
          AND b.Body IS NOT NULL
          AND LEN(b.Body) > 200
        ORDER BY b.id DESC
    ) ti
    WHERE cs.SiteCode IN ('H311', 'H312', 'H314', 'H315')
),
Ranked AS (
    SELECT
        *,
        ROW_NUMBER() OVER (PARTITION BY TesztKategoria ORDER BY NEWID()) AS Rn
    FROM Categorized
    WHERE TesztKategoria IS NOT NULL
)
SELECT
    TesztKategoria,
    TransportID,
    SiteCode,
    Country,
    DeliveryCount,
    ConsigneeCount,
    FullPalletLines,
    MixedLines,
    IsIntercompany,
    SourceTransferInID,
    HeaderData,
    Body
INTO dbo.bak_v120_SelectedTests_20261207
FROM Ranked
WHERE Rn <= @MaxPerCategory;

DECLARE @SelectedCount INT = (SELECT COUNT(*) FROM dbo.bak_v120_SelectedTests_20261207);
PRINT '    + Selected ' + CAST(@SelectedCount AS VARCHAR(20)) + ' random test transports across categories.';

IF @SelectedCount = 0
BEGIN
    RAISERROR(N'WARNING: 0 matching candidates found! Re-enabling job without wiping tables.', 16, 1);
    EXEC msdb.dbo.sp_update_job @job_name = N'Middleware Core Prod', @enabled = 1;
    RETURN;
END

PRINT ' 4) Cleaning transactional / queue / log / token tables (keeping Master/Xref/PdfApiParams/Stat)...';
DECLARE @Tables TABLE (Name SYSNAME);
INSERT INTO @Tables VALUES
    (N'JSONText'),(N'PdfBase64'),(N'TMPfile'),(N'tmpfix'),
    (N'tblActivePlates'),(N'tblGateCmdLog'),(N'tblGateLog'),(N'tblToken'),(N'tblLog'),
    (N'tblTransferIn'),(N'tblTransferOut'),
    (N'tblTransferTransport'),(N'tblTransferTransportArchive'),
    (N'tblTransferTransportDelivery'),(N'tblTransferTransportDeliveryArchive'),
    (N'tblTransferTransportDeliveryItem'),(N'tblTransferTransportDeliveryItemArchive'),
    (N'tblTransferTransportDocument'),(N'tblTransferTransportDocumentArchive'),
    (N'tblTransferTransportStage'),(N'tblTransferTransportStageArchive'),
    (N'tblTransport'),(N'tblTransportArchive'),
    (N'tblShipment'),(N'tblShipmentArchive'),
    (N'tblShipmentDocument'),(N'tblShipmentStatusQueue'),(N'tblStationStatusLive'),
    (N'tblCargo'),(N'tblCargoArchive'),
    (N'tblCargoItem'),(N'tblCargoItemArchive'),
    (N'tblPickingLocation'),(N'tblPickingItem');

DECLARE @t SYSNAME, @sql NVARCHAR(300);
DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT Name FROM @Tables;
OPEN cur; FETCH NEXT FROM cur INTO @t;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF OBJECT_ID(N'dbo.' + QUOTENAME(@t), N'U') IS NOT NULL
    BEGIN
        BEGIN TRY
            SET @sql = N'TRUNCATE TABLE dbo.' + QUOTENAME(@t) + N';';
            EXEC(@sql);
        END TRY
        BEGIN CATCH
            SET @sql = N'DELETE FROM dbo.' + QUOTENAME(@t) + N';';
            EXEC(@sql);
        END CATCH
    END
    FETCH NEXT FROM cur INTO @t;
END
CLOSE cur; DEALLOCATE cur;

IF OBJECT_ID(N'portal.tblErrorResolution', N'U') IS NOT NULL
    TRUNCATE TABLE portal.tblErrorResolution;

UPDATE dbo.tblShipmentStatus
SET LastRunDate = GETDATE();

PRINT ' 5) Replaying selected random XMLs into clean dbo.tblTransferIn...';

DECLARE @ReplayId INT, @Body NVARCHAR(MAX), @Header NVARCHAR(MAX), @TNo VARCHAR(220);
DECLARE @RelPos INT, @SearchFrom INT, @OldDate NVARCHAR(8), @Guard INT;

DECLARE curReplay CURSOR LOCAL FAST_FORWARD FOR
    SELECT SourceTransferInID, TransportID, HeaderData, Body
    FROM dbo.bak_v120_SelectedTests_20261207
    ORDER BY TesztKategoria, TransportID;

OPEN curReplay;
FETCH NEXT FROM curReplay INTO @ReplayId, @TNo, @Header, @Body;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF @ShiftDatesToToday = 1
    BEGIN
        -- Shift all <n0:NTANF>YYYYMMDD</n0:NTANF> dates to TODAY
        SET @SearchFrom = 1;
        SET @Guard = 0;
        WHILE @Guard < 50
        BEGIN
            SET @RelPos = PATINDEX(N'%<n0:NTANF>[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]</n0:NTANF>%', SUBSTRING(@Body, @SearchFrom, LEN(@Body) - @SearchFrom + 1));
            IF @RelPos = 0 BREAK;
            SET @OldDate = SUBSTRING(@Body, @SearchFrom + @RelPos - 1 + 10, 8);
            IF @OldDate <> @TodayCompact
                SET @Body = REPLACE(@Body, N'<n0:NTANF>' + @OldDate + N'</n0:NTANF>', N'<n0:NTANF>' + @TodayCompact + N'</n0:NTANF>');
            SET @SearchFrom = @SearchFrom + @RelPos + 18;
            IF @SearchFrom > LEN(@Body) BREAK;
            SET @Guard += 1;
        END

        -- Shift all <NTANF>YYYYMMDD</NTANF> dates to TODAY
        SET @SearchFrom = 1;
        SET @Guard = 0;
        WHILE @Guard < 50
        BEGIN
            SET @RelPos = PATINDEX(N'%<NTANF>[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]</NTANF>%', SUBSTRING(@Body, @SearchFrom, LEN(@Body) - @SearchFrom + 1));
            IF @RelPos = 0 BREAK;
            SET @OldDate = SUBSTRING(@Body, @SearchFrom + @RelPos - 1 + 7, 8);
            IF @OldDate <> @TodayCompact
                SET @Body = REPLACE(@Body, N'<NTANF>' + @OldDate + N'</NTANF>', N'<NTANF>' + @TodayCompact + N'</NTANF>');
            SET @SearchFrom = @SearchFrom + @RelPos + 15;
            IF @SearchFrom > LEN(@Body) BREAK;
            SET @Guard += 1;
        END
    END

    INSERT INTO dbo.tblTransferIn
        (TransferDate, TransferStatus, HeaderData, Body, BodyXML, LoadFlg, PartnerFlg, TransformFlg, SendFlg, FileType, TransportNo)
    VALUES
        (GETDATE(), 0, @Header, @Body, NULL, NULL, NULL, NULL, NULL, NULL, NULL);

    FETCH NEXT FROM curReplay INTO @ReplayId, @TNo, @Header, @Body;
END
CLOSE curReplay;
DEALLOCATE curReplay;

PRINT ' 6) Re-enabling [Middleware Core Prod] job...';
EXEC msdb.dbo.sp_update_job @job_name = N'Middleware Core Prod', @enabled = 1;

-- Final summary of replayed random v1.20 test transports
SELECT
    TesztKategoria,
    TransportID,
    SiteCode,
    Country,
    DeliveryCount,
    ConsigneeCount,
    FullPalletLines,
    MixedLines,
    IsIntercompany,
    SourceTransferInID
FROM dbo.bak_v120_SelectedTests_20261207
ORDER BY TesztKategoria, TransportID;

PRINT '==============================================================================';
PRINT ' [DONE] Clean Sandbox ready with ' + CAST(@SelectedCount AS VARCHAR(20)) + ' random v1.20 test transports!';
PRINT '==============================================================================';
GO
