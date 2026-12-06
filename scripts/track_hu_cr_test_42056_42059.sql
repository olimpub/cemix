/*====================================================================================================
  CEMIX SANDBOX ([Middleware_prod]) - LIVE TRACKER FOR HU <-> HR TEST TRANSFERS (42056..42059)
====================================================================================================*/
USE [Middleware_prod];
GO

SET NOCOUNT ON;

-- 1. SQL Agent Job állapota és legutóbbi futása
SELECT
    j.name AS JobName,
    j.enabled AS IsEnabled,
    CASE WHEN ja.start_execution_date IS NOT NULL AND ja.stop_execution_date IS NULL THEN 'RUNNING NOW' ELSE 'IDLE' END AS CurrentRunState,
    ja.start_execution_date AS LastStart,
    ja.stop_execution_date AS LastStop,
    ja.last_executed_step_id AS LastStepID
FROM msdb.dbo.sysjobs j
LEFT JOIN msdb.dbo.sysjobactivity ja
    ON ja.job_id = j.job_id
   AND ja.session_id = (SELECT TOP 1 session_id FROM msdb.dbo.syssessions ORDER BY agent_start_date DESC)
WHERE EXISTS (
    SELECT 1 FROM msdb.dbo.sysjobsteps js
    WHERE js.job_id = j.job_id AND js.database_name = N'Middleware_prod'
);

-- 2. Bejövő XML feldolgozási fázisok (tblTransferIn: 42056..42059)
SELECT
    ti.id AS TransferID,
    ti.TransportNo,
    ti.TransferDate,
    ti.FileType,
    ti.LoadFlg,       -- 1 = spLoadSAPFilevS4 kész
    ti.PartnerFlg,    -- 1 = spLoadPartnerS4 kész
    ti.TransformFlg   -- 1 = spLoadTransportToMWv234 kész
FROM dbo.tblTransferIn ti WITH (NOLOCK)
WHERE ti.id IN (42056, 42057, 42058, 42059)
ORDER BY ti.id;

-- 3. Érintett partnerek státusza (tblPartner: WG112, G112, 1000166, 1002599)
SELECT
    tp.id AS PartnerRowID,
    tp.SiteCode,
    tp.PartnerType,
    tp.PartnerCode,
    tp.PartnerName,
    tp.GLABsID,
    tp.Status AS PartnerSyncStatus -- 0=várakozik, 1=kész GLABs-ben, 2=hiba
FROM dbo.tblPartner tp WITH (NOLOCK)
WHERE tp.PartnerCode IN ('WG112', 'G112', '1000166', '1002599')
   OR tp.PartnerName LIKE N'%CEMIX Croatia%'
   OR tp.PartnerName LIKE N'%MURASPID%'
ORDER BY tp.id DESC;

-- 4. Fuvarok, GLABs Station-ök, Szállítólevelek és Tételek állapota
SELECT
    ts.TransportID,
    CASE tc.Direction WHEN 1 THEN 'OUT (HU -> HR)' WHEN 0 THEN 'IN (HR -> HU)' END AS FlowDir,
    ts.SiteCode,
    ts.StationID,              -- GLABs Station ID (pl. CE...)
    ts.ShipmentStatus,         -- 0=Tervezett, 1=Foglalt, 2=CheckIn, 3=Rakodás, 4=Rakodás kész, 5=Lezárt
    ts.SAPStatus,
    ts.SAPTemplateID,
    sst.TemplateName,
    tr.GLABsID AS ShipmentGLABsID,
    tr.LicensePlate1,
    tr.DelegateFlg,            -- 1 = Delegálva a fuvarozónak GLABs-ben
    tc.DeliveryNo,
    tc.GLABsID AS CargoGLABsID,
    tc.Status AS CargoSyncStatus,
    (SELECT COUNT(*) FROM dbo.tblCargoItem ci WITH (NOLOCK) WHERE ci.TransportID = tc.TransportID AND ci.DeliveryNo = tc.DeliveryNo) AS TotalItems,
    (SELECT COUNT(*) FROM dbo.tblCargoItem ci WITH (NOLOCK) WHERE ci.TransportID = tc.TransportID AND ci.DeliveryNo = tc.DeliveryNo AND (ci.SourceStatus = 1 OR ci.DestinationStatus = 1)) AS SyncedItems
FROM dbo.tblShipment ts WITH (NOLOCK)
INNER JOIN dbo.tblTransport tr WITH (NOLOCK) ON tr.TransportNo = ts.TransportID
LEFT JOIN dbo.tblShipmentStatusTemplate sst WITH (NOLOCK) ON sst.id = ts.SAPTemplateID
LEFT JOIN dbo.tblCargo tc WITH (NOLOCK) ON tc.TransportID = ts.TransportID
WHERE ts.TransportID IN ('6100010161', '6100010162', '6100010163', '6100010164')
ORDER BY ts.TransportID;

-- 5. Részletes futási logok és esetleges HTTP hibák (13:39:50 óta)
SELECT
    l.id AS LogID,
    l.LogDate,
    l.TransportNo,
    l.SPName,
    l.SuccessFlg,
    l.Msg,
    l.TransferIn,
    l.TransferOut,
    tou.StatusCode AS HttpStatus,
    LEFT(tou.ReturnMsg, 300) AS ApiResponsePreview
FROM dbo.tblLog l WITH (NOLOCK)
LEFT JOIN dbo.tblTransferOut tou WITH (NOLOCK) ON tou.id = l.TransferOut
WHERE l.TransferIn IN (42056, 42057, 42058, 42059)
   OR l.TransportNo IN ('6100010161', '6100010162', '6100010163', '6100010164')
   OR (l.LogDate >= '2026-11-27 13:39:50' AND l.SuccessFlg = 0)
ORDER BY l.id DESC;
GO
