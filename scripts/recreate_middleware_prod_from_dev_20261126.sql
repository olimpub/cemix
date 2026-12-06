/*====================================================================================================
  CEMIX S/4HANA MIDDLEWARE - RECREATE [Middleware_prod] FROM [Middleware_dev] (SANDBOX CLONE + v1.20)
  Date:        2026-11-26
  Source DB:   [Middleware_dev]   (untouched, COPY_ONLY backup)
  Target DB:   [Middleware_prod]  (dropped & recreated from [Middleware_dev])

  What this script does end-to-end:
    1. Finds all SQL Agent jobs targeting [Middleware_prod], captures the existing core job name,
       disables them, and stops any currently running execution safely (never touches [Middleware_dev] jobs).
    2. Takes a temporary COPY_ONLY backup of [Middleware_dev], drops the old [Middleware_prod],
       restores it as [Middleware_prod] onto separate physical files (Middleware_prod_s4.mdf/.ldf),
       deletes the temporary .bak file, and sets TRUSTWORTHY ON + matching DB owner + user logins.
    3. Truncates ONLY operational / transactional / queue / log / token tables while KEEPING:
         - Master & Xref tables (tblClientParams, tblPartner*, tblProfile*, tblUsers, tblXref*, etc.)
         - Statistical & History tables (tblShipmentStat, tblShipmentHistory, tblShipmentLog, tblTask*)
       Resets LastRunDate = GETDATE() and shrinks [Middleware_prod] so truncated logs free disk space.
    4. Updates [Middleware_prod].[dbo].[tblClientParams]:
         - GLABs URL     -> https://sandbox-cemix.glabs.me/  (credentials & profile/partner UUIDs kept)
         - SAP CPI URL   -> https://sap-integration-suite-test-lasselsberger.it-cpi033-rt.cfapps.eu10-005.hana.ondemand.com/http/httpapi/glabstosap
         - Gate barrier  -> Disabled (AutoEntryFlg = 0, AutoExitFlg = 0, tblGate.GateAddress cleared)
    5. Deploys the full Cemix v1.20 enhancement package + spTestWebRequest diagnostic procedure.
    6. Recreates & enables the 1-minute SQL Agent job for [Middleware_prod] with all 24 S/4 steps
       (with Step 0 Middleware_test XML copy disabled so live SAP shipments are never pulled).
    7. Prints final verification tables.
====================================================================================================*/

USE [master];
GO

SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/*====================================================================================================
  PHASE 1: VERIFY SOURCE DB & STOP/DISABLE EXISTING SQL AGENT JOBS TARGETING [Middleware_prod]
====================================================================================================*/
PRINT '================================================================================';
PRINT 'PHASE 1: Stopping and disabling SQL Agent jobs targeting [Middleware_prod]...';
PRINT '================================================================================';

IF DB_ID(N'Middleware_dev') IS NULL
BEGIN
    RAISERROR('ABORT: Source database [Middleware_dev] does not exist on this server!', 16, 1);
    RETURN;
END

IF OBJECT_ID('tempdb..##MiddlewareProdCloneState') IS NOT NULL
    DROP TABLE ##MiddlewareProdCloneState;

CREATE TABLE ##MiddlewareProdCloneState (
    ProdJobName    SYSNAME NOT NULL,
    OwnerLoginName SYSNAME NOT NULL
);

DECLARE @DetectedProdJobName SYSNAME = NULL,
        @DetectedOwnerLogin  SYSNAME = NULL;

-- Prefer existing core 1-minute job name targeting Middleware_prod (excluding any job that touches Middleware_dev)
SELECT TOP 1
    @DetectedProdJobName = j.name
FROM msdb.dbo.sysjobs j
WHERE EXISTS (
    SELECT 1 FROM msdb.dbo.sysjobsteps js
    WHERE js.job_id = j.job_id AND js.database_name = N'Middleware_prod'
)
AND NOT EXISTS (
    SELECT 1 FROM msdb.dbo.sysjobsteps js2
    WHERE js2.job_id = j.job_id AND js2.database_name = N'Middleware_dev'
)
ORDER BY
    CASE WHEN j.name LIKE N'%Core%' OR j.name LIKE N'%Middleware%' THEN 0 ELSE 1 END,
    (SELECT COUNT(*) FROM msdb.dbo.sysjobsteps js3 WHERE js3.job_id = j.job_id) DESC,
    j.enabled DESC;

IF @DetectedProdJobName IS NULL
    SET @DetectedProdJobName = N'Middleware Core Prod';

-- Match job owner to Middleware Core Dev if present, otherwise current sysadmin login
SELECT TOP 1 @DetectedOwnerLogin = SUSER_SNAME(j.owner_sid)
FROM msdb.dbo.sysjobs j
WHERE j.name = N'Middleware Core Dev';

IF @DetectedOwnerLogin IS NULL OR NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = @DetectedOwnerLogin)
    SET @DetectedOwnerLogin = SUSER_SNAME();

INSERT INTO ##MiddlewareProdCloneState (ProdJobName, OwnerLoginName)
VALUES (@DetectedProdJobName, @DetectedOwnerLogin);

PRINT '  Target SQL Agent Job name : ' + @DetectedProdJobName;
PRINT '  Target SQL Agent Job owner: ' + @DetectedOwnerLogin;

-- Disable and stop all jobs whose steps target Middleware_prod (and never touch Middleware_dev)
DECLARE @JobsToStop TABLE (
    RowID   INT IDENTITY(1,1) PRIMARY KEY,
    JobID   UNIQUEIDENTIFIER,
    JobName SYSNAME
);

INSERT INTO @JobsToStop (JobID, JobName)
SELECT j.job_id, j.name
FROM msdb.dbo.sysjobs j
WHERE EXISTS (
    SELECT 1 FROM msdb.dbo.sysjobsteps js
    WHERE js.job_id = j.job_id AND js.database_name = N'Middleware_prod'
)
AND NOT EXISTS (
    SELECT 1 FROM msdb.dbo.sysjobsteps js2
    WHERE js2.job_id = j.job_id AND js2.database_name = N'Middleware_dev'
);

DECLARE @CurRow INT = 1,
        @MaxRow INT = (SELECT COUNT(*) FROM @JobsToStop),
        @CurJobID UNIQUEIDENTIFIER,
        @CurJobName SYSNAME,
        @WaitAttempt INT,
        @LatestSessionID INT;

SELECT TOP 1 @LatestSessionID = session_id
FROM msdb.dbo.syssessions
ORDER BY agent_start_date DESC;

WHILE @CurRow <= @MaxRow
BEGIN
    SELECT @CurJobID = JobID, @CurJobName = JobName
    FROM @JobsToStop
    WHERE RowID = @CurRow;

    PRINT '  Disabling job: [' + @CurJobName + ']';
    EXEC msdb.dbo.sp_update_job @job_id = @CurJobID, @enabled = 0;

    IF EXISTS (
        SELECT 1
        FROM msdb.dbo.sysjobactivity ja
        WHERE ja.job_id = @CurJobID
          AND ja.session_id = @LatestSessionID
          AND ja.start_execution_date IS NOT NULL
          AND ja.stop_execution_date IS NULL
    )
    BEGIN
        PRINT '  Stopping active execution of job: [' + @CurJobName + ']...';
        BEGIN TRY
            EXEC msdb.dbo.sp_stop_job @job_id = @CurJobID;
        END TRY
        BEGIN CATCH
            PRINT '  Note while stopping job: ' + ERROR_MESSAGE();
        END CATCH

        SET @WaitAttempt = 0;
        WHILE @WaitAttempt < 15
          AND EXISTS (
              SELECT 1
              FROM msdb.dbo.sysjobactivity ja
              WHERE ja.job_id = @CurJobID
                AND ja.session_id = @LatestSessionID
                AND ja.start_execution_date IS NOT NULL
                AND ja.stop_execution_date IS NULL
          )
        BEGIN
            WAITFOR DELAY '00:00:02';
            SET @WaitAttempt = @WaitAttempt + 1;
        END
    END

    SET @CurRow = @CurRow + 1;
END
GO

/*====================================================================================================
  PHASE 2: CLONE [Middleware_dev] -> [Middleware_prod] VIA COPY_ONLY BACKUP & RESTORE
====================================================================================================*/
PRINT '================================================================================';
PRINT 'PHASE 2: Cloning [Middleware_dev] -> [Middleware_prod]...';
PRINT '================================================================================';

DECLARE @BackupDir    NVARCHAR(400) = CAST(SERVERPROPERTY('InstanceDefaultBackupPath') AS NVARCHAR(400)),
        @DataDir      NVARCHAR(400) = CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS NVARCHAR(400)),
        @LogDir       NVARCHAR(400) = CAST(SERVERPROPERTY('InstanceDefaultLogPath') AS NVARCHAR(400)),
        @BackupFile   NVARCHAR(500),
        @BackupCmd    NVARCHAR(MAX),
        @RestoreCmd   NVARCHAR(MAX),
        @MoveClauses  NVARCHAR(MAX) = N'',
        @SupportsComp BIT = CASE WHEN CAST(SERVERPROPERTY('Edition') AS NVARCHAR(128)) LIKE N'%Express%' THEN 0 ELSE 1 END,
        @DevOwner     SYSNAME,
        @AuthCmd      NVARCHAR(500),
        @DeleteCutoff DATETIME;

IF RIGHT(@BackupDir, 1) NOT IN (N'\', N'/') SET @BackupDir = @BackupDir + N'\';
IF RIGHT(@DataDir, 1)   NOT IN (N'\', N'/') SET @DataDir   = @DataDir   + N'\';
IF RIGHT(@LogDir, 1)    NOT IN (N'\', N'/') SET @LogDir    = @LogDir    + N'\';

SET @BackupFile = @BackupDir + N'Middleware_dev_to_prod_tmp_' + FORMAT(GETDATE(), 'yyyyMMdd_HHmmss') + N'.bak';

-- Build dynamic MOVE clauses from [Middleware_dev] logical files so physical names never collide
SELECT @MoveClauses = @MoveClauses
    + CASE WHEN LEN(@MoveClauses) > 0 THEN N', ' ELSE N'' END
    + N'MOVE N''' + REPLACE(mf.name, N'''', N'''''') + N''' TO N'''
    + CASE
        WHEN mf.type = 1 THEN @LogDir + CASE WHEN mf.file_id = 2 THEN N'Middleware_prod_s4_log.ldf' ELSE N'Middleware_prod_s4_log_' + CAST(mf.file_id AS NVARCHAR(10)) + N'.ldf' END
        WHEN mf.file_id = 1 THEN @DataDir + N'Middleware_prod_s4.mdf'
        ELSE @DataDir + N'Middleware_prod_s4_' + CAST(mf.file_id AS NVARCHAR(10)) + N'.ndf'
      END + N''''
FROM sys.master_files mf
WHERE mf.database_id = DB_ID(N'Middleware_dev')
ORDER BY mf.file_id;

PRINT '  1) Creating temporary COPY_ONLY backup: ' + @BackupFile;
SET @BackupCmd = N'BACKUP DATABASE [Middleware_dev] TO DISK = N''' + REPLACE(@BackupFile, N'''', N'''''')
    + N''' WITH COPY_ONLY, INIT, STATS = 10'
    + CASE WHEN @SupportsComp = 1 THEN N', COMPRESSION;' ELSE N';' END;
EXEC (@BackupCmd);

IF DB_ID(N'Middleware_prod') IS NOT NULL
BEGIN
    PRINT '  2) Dropping old [Middleware_prod] database...';
    ALTER DATABASE [Middleware_prod] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [Middleware_prod];
END
ELSE
BEGIN
    PRINT '  2) [Middleware_prod] did not exist yet; proceeding directly to restore...';
END

PRINT '  3) Restoring [Middleware_prod] from temporary backup...';
SET @RestoreCmd = N'RESTORE DATABASE [Middleware_prod] FROM DISK = N''' + REPLACE(@BackupFile, N'''', N'''''')
    + N''' WITH ' + @MoveClauses + N', RECOVERY, REPLACE, STATS = 10;';
EXEC (@RestoreCmd);

PRINT '  4) Deleting temporary backup file...';
BEGIN TRY
    SET @DeleteCutoff = DATEADD(DAY, 1, GETDATE());
    EXEC master.dbo.xp_delete_file 0, @BackupFile, N'bak', @DeleteCutoff, 0;
END TRY
BEGIN CATCH
    PRINT '  Note: Could not auto-delete temp backup (' + @BackupFile + '): ' + ERROR_MESSAGE();
END CATCH

PRINT '  5) Setting TRUSTWORTHY ON, RECOVERY SIMPLE, and matching DB owner...';
ALTER DATABASE [Middleware_prod] SET TRUSTWORTHY ON;
ALTER DATABASE [Middleware_prod] SET RECOVERY SIMPLE;
ALTER DATABASE [Middleware_prod] SET MULTI_USER;

SELECT @DevOwner = SUSER_SNAME(d.owner_sid)
FROM sys.databases d
WHERE d.name = N'Middleware_dev';

IF @DevOwner IS NULL OR NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = @DevOwner)
    SET @DevOwner = N'sa';

SET @AuthCmd = N'ALTER AUTHORIZATION ON DATABASE::[Middleware_prod] TO ' + QUOTENAME(@DevOwner) + N';';
EXEC (@AuthCmd);
GO

/*====================================================================================================
  PHASE 3: RE-LINK USERS & TRUNCATE OPERATIONAL TABLES (KEEPING MASTER DATA & STATISTICS)
====================================================================================================*/
USE [Middleware_prod];
GO

IF DB_NAME() <> N'Middleware_prod'
BEGIN
    RAISERROR('ABORT: Current database is NOT [Middleware_prod]!', 16, 1);
    RETURN;
END

PRINT '================================================================================';
PRINT 'PHASE 3: Re-linking users & clearing operational/transactional data...';
PRINT '================================================================================';

-- Re-link database users to matching server logins (e.g. api, metabase)
DECLARE @UserName SYSNAME,
        @RelinkSql NVARCHAR(500);

DECLARE curUsers CURSOR LOCAL FAST_FORWARD FOR
SELECT dp.name
FROM sys.database_principals dp
INNER JOIN sys.server_principals sp ON sp.name = dp.name
WHERE dp.type IN ('S', 'U')
  AND dp.principal_id > 4
  AND dp.authentication_type <> 0;

OPEN curUsers;
FETCH NEXT FROM curUsers INTO @UserName;
WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        SET @RelinkSql = N'ALTER USER ' + QUOTENAME(@UserName) + N' WITH LOGIN = ' + QUOTENAME(@UserName) + N';';
        EXEC (@RelinkSql);
        PRINT '  Re-linked database user: ' + @UserName;
    END TRY
    BEGIN CATCH
        PRINT '  Skipped user re-link for ' + @UserName + ': ' + ERROR_MESSAGE();
    END CATCH
    FETCH NEXT FROM curUsers INTO @UserName;
END
CLOSE curUsers;
DEALLOCATE curUsers;

-- Truncate ONLY operational/transactional/queue/log/token tables
-- (Master/Xref/Partner/Profile/Users AND Statistical/History tables remain untouched!)
DECLARE @TransactionalTables TABLE (
    RowID     INT IDENTITY(1,1) PRIMARY KEY,
    TableName SYSNAME NOT NULL
);

INSERT INTO @TransactionalTables (TableName)
VALUES
    (N'JSONText'),
    (N'PdfBase64'),
    (N'TMPfile'),
    (N'tmpfix'),
    (N'tblActivePlates'),
    (N'tblGateCmdLog'),
    (N'tblGateLog'),
    (N'tblToken'),
    (N'tblLog'),
    (N'tblTransferIn'),
    (N'tblTransferOut'),
    (N'tblTransferTransport'),
    (N'tblTransferTransportArchive'),
    (N'tblTransferTransportDelivery'),
    (N'tblTransferTransportDeliveryArchive'),
    (N'tblTransferTransportDeliveryItem'),
    (N'tblTransferTransportDeliveryItemArchive'),
    (N'tblTransferTransportDocument'),
    (N'tblTransferTransportDocumentArchive'),
    (N'tblTransferTransportStage'),
    (N'tblTransferTransportStageArchive'),
    (N'tblTransport'),
    (N'tblTransportArchive'),
    (N'tblShipment'),
    (N'tblShipmentArchive'),
    (N'tblShipmentDocument'),
    (N'tblShipmentStatusQueue'),
    (N'tblStationStatusLive'),
    (N'tblCargo'),
    (N'tblCargoArchive'),
    (N'tblCargoItem'),
    (N'tblCargoItemArchive'),
    (N'tblPickingLocation'),
    (N'tblPickingItem');

DECLARE @TblIdx INT = 1,
        @TblMax INT = (SELECT COUNT(*) FROM @TransactionalTables),
        @TblName SYSNAME,
        @TruncSql NVARCHAR(500);

WHILE @TblIdx <= @TblMax
BEGIN
    SELECT @TblName = TableName FROM @TransactionalTables WHERE RowID = @TblIdx;

    IF OBJECT_ID(N'[dbo].' + QUOTENAME(@TblName), N'U') IS NOT NULL
    BEGIN
        BEGIN TRY
            SET @TruncSql = N'TRUNCATE TABLE [dbo].' + QUOTENAME(@TblName) + N';';
            EXEC (@TruncSql);
            PRINT '  Truncated [dbo].[' + @TblName + ']';
        END TRY
        BEGIN CATCH
            SET @TruncSql = N'DELETE FROM [dbo].' + QUOTENAME(@TblName) + N';';
            EXEC (@TruncSql);
            PRINT '  Deleted all rows from [dbo].[' + @TblName + ']';
        END CATCH
    END

    SET @TblIdx = @TblIdx + 1;
END

IF OBJECT_ID(N'[dbo].[tblCurrentTestID]', N'U') IS NOT NULL
    UPDATE [dbo].[tblCurrentTestID] SET [CurrentID] = 0;

IF OBJECT_ID(N'[dbo].[tblRamp]', N'U') IS NOT NULL
    UPDATE [dbo].[tblRamp] SET [CallID] = NULL, [DeleteStatus] = NULL;

IF OBJECT_ID(N'[dbo].[tblShipmentStatusExecution]', N'U') IS NOT NULL
    UPDATE [dbo].[tblShipmentStatusExecution] SET [LastRunDate] = GETDATE();

PRINT '  Shrinking [Middleware_prod] files to reclaim freed transactional space...';
DBCC SHRINKDATABASE (N'Middleware_prod', 10) WITH NO_INFOMSGS;
GO

/*====================================================================================================
  PHASE 4: CONFIGURE SANDBOX GLABS URL, SAP TEST CPI URL & DISABLE PHYSICAL GATE BARRIER
====================================================================================================*/
USE [Middleware_prod];
GO

IF DB_NAME() <> N'Middleware_prod'
BEGIN
    RAISERROR('ABORT: Current database is NOT [Middleware_prod]!', 16, 1);
    RETURN;
END

PRINT '================================================================================';
PRINT 'PHASE 4: Configuring Sandbox GLABs URL, SAP QAS/Test CPI URL & disabling Gate...';
PRINT '================================================================================';

-- ============================================================================
-- ENVIRONMENT PARAMETERS (Adjust @SAPTestUserName / @SAPTestPassword if SAP Test CPI uses a separate key)
-- ============================================================================
DECLARE @SandboxGlabsUrl VARCHAR(200)  = 'https://sandbox-cemix.glabs.me/',
        @SAPTestUrl      VARCHAR(500)  = 'https://sap-integration-suite-test-lasselsberger.it-cpi033-rt.cfapps.eu10-005.hana.ondemand.com/http/httpapi/glabstosap',
        @SAPTestUserName NVARCHAR(200) = N'sb-eed16457-617a-4305-912f-3bb028466644!b568395|it-rt-sap-integration-suite-test-lasselsberger!b543091',
        @SAPTestPassword NVARCHAR(200) = N'5b450136-1c28-446a-a54d-a27e614d59dc$nqoRwomDilqnKJbQHeLQISdZvOiLKzcQwtFM7GPe3Qs=';

UPDATE cp
SET cp.[url]          = @SandboxGlabsUrl,
    cp.[SAPUrl]       = @SAPTestUrl,
    cp.[SAPUserName]  = ISNULL(@SAPTestUserName, cp.[SAPUserName]),
    cp.[SAPPassword]  = ISNULL(@SAPTestPassword, cp.[SAPPassword]),
    cp.[AutoEntryFlg] = 0,
    cp.[AutoExitFlg]  = 0
FROM [dbo].[tblClientParams] cp
WHERE cp.[ActiveFlg] = 1;

PRINT '  Updated active rows in [dbo].[tblClientParams]: ' + CAST(@@ROWCOUNT AS VARCHAR(10));

-- Clear physical Veszprém gate controller IP/password so Sandbox can never open the live barrier
IF OBJECT_ID(N'[dbo].[tblGate]', N'U') IS NOT NULL
BEGIN
    UPDATE [dbo].[tblGate]
    SET [GateAddress] = '',
        [Password]    = '';
    PRINT '  Cleared physical GateAddress in [dbo].[tblGate]: ' + CAST(@@ROWCOUNT AS VARCHAR(10));
END

-- Disable email notifications in tblLogProcess so Sandbox never spams emails
IF OBJECT_ID(N'[dbo].[tblLogProcess]', N'U') IS NOT NULL
BEGIN
    UPDATE [dbo].[tblLogProcess]
    SET [NotifyFailFlg]    = 0,
        [NotifySuccessFlg] = 0;
    PRINT '  Disabled email notification flags in [dbo].[tblLogProcess]: ' + CAST(@@ROWCOUNT AS VARCHAR(10));
END
GO

/*====================================================================================================
  PHASE 5: DEPLOY CEMIX v1.20 PACKAGE + spTestWebRequest INTO [Middleware_prod]
====================================================================================================*/
USE [Middleware_prod];
GO

PRINT '================================================================================';
PRINT 'PHASE 5: Deploying Cemix v1.20 enhancements into [Middleware_prod]...';
PRINT '================================================================================';
GO

/*====================================================================================================
  STEP 0: ENSURE v1.19 PREREQUISITE REFERENCE DATA (CROATIAN PLANTS & INTERCOMPANY UNLOAD STATUS)
====================================================================================================*/
PRINT 'Step 0: Verifying v1.19 prerequisite reference data...';
GO

IF OBJECT_ID('[dbo].[tblClientParams]', 'U') IS NOT NULL
BEGIN
    DECLARE @CroatianSites TABLE (
        [SiteCode]  NVARCHAR(10)   PRIMARY KEY,
        [WHCode]    VARCHAR(10)    NOT NULL,
        [WHName]    NVARCHAR(200)  NOT NULL,
        [WHCountry] VARCHAR(3)     NOT NULL,
        [WHCity]    NVARCHAR(150)  NOT NULL,
        [WHAddress] NVARCHAR(1000) NOT NULL,
        [WHZIP]     VARCHAR(15)    NOT NULL
    );

    INSERT INTO @CroatianSites ([SiteCode], [WHCode], [WHName], [WHCountry], [WHCity], [WHAddress], [WHZIP])
    VALUES
        (N'G111', 'WG111', N'CEMIX Croatia d.o.o. Đurđevac', 'HR', N'Đurđevac',        N'Petra Preradovića 51', '48350'),
        (N'G112', 'WG112', N'CEMIX Croatia d.o.o. Benkovac', 'HR', N'Gornja Jagodnja', N'Zapužane 102',         '23420');

    INSERT INTO [dbo].[tblClientParams] (
        [SiteCode], [client_id], [client_secret], [profile id], [partner_id], [url],
        [SAPUrl], [SAPUserName], [SAPPassword],
        [WHCode], [WHName], [WHCountry], [WHCity], [WHAddress], [WHPhone], [WHMail], [WHZIP],
        [ActiveFlg], [AutoEntryFlg], [AutoExitFlg], [PreCallFlg], [AutoCheckOutFlg], [ItemsFlg], [QueryFlg]
    )
    SELECT
        cs.[SiteCode], N'', N'', N'', N'', '',
        NULL, NULL, NULL,
        cs.[WHCode], cs.[WHName], cs.[WHCountry], cs.[WHCity], cs.[WHAddress], NULL, NULL, cs.[WHZIP],
        0, 0, 0, 0, 0, 0, 0
    FROM @CroatianSites cs
    WHERE NOT EXISTS (
        SELECT 1 FROM [dbo].[tblClientParams] cp WHERE cp.[SiteCode] = cs.[SiteCode]
    );
END
GO

IF OBJECT_ID('[dbo].[tblShipmentStatus]', 'U') IS NOT NULL
   AND OBJECT_ID('[dbo].[tblShipmentStatusTemplate]', 'U') IS NOT NULL
BEGIN
    UPDATE ss
    SET ss.[SAPStatusInDateStart] = 1
    FROM [dbo].[tblShipmentStatus] ss
    INNER JOIN [dbo].[tblShipmentStatusTemplate] sst ON sst.[id] = ss.[TemplateID]
    WHERE sst.[InterCompanyUnloadFlg] = 1
      AND ss.[id] = 4
      AND ISNULL(ss.[SAPStatusInDateStart], 0) <> 1;
END
GO

/*====================================================================================================
  STEP 1: SCHEMA MIGRATIONS (NEW TABLES, INDEXES, COLUMNS & SAFE BACKFILLS)
====================================================================================================*/
PRINT 'Step 1: Applying schema migrations...';
GO

-- 1.1 tblPdfApiParams (Feature 1 configuration)
IF OBJECT_ID('[dbo].[tblPdfApiParams]', 'U') IS NULL
BEGIN
    PRINT '  Creating table [dbo].[tblPdfApiParams]...';
    CREATE TABLE [dbo].[tblPdfApiParams](
        [id] [int] IDENTITY(1,1) NOT NULL,
        [ApiUrl] [varchar](500) NOT NULL CONSTRAINT [DF_tblPdfApiParams_ApiUrl] DEFAULT ('https://us1.pdfgeneratorapi.com/api/v4/documents/generate'),
        [ApiKey] [nvarchar](200) NOT NULL,
        [ApiSecret] [nvarchar](200) NOT NULL,
        [Workspace] [nvarchar](200) NOT NULL,
        [TemplateID] [varchar](100) NOT NULL,
        [TemplateID_EN] [varchar](100) NULL,
        [ActiveFlg] [bit] NOT NULL CONSTRAINT [DF_tblPdfApiParams_ActiveFlg] DEFAULT ((0)),
        PRIMARY KEY CLUSTERED ([id] ASC)
    ) ON [PRIMARY];
END
GO

IF NOT EXISTS (SELECT 1 FROM [dbo].[tblPdfApiParams])
BEGIN
    PRINT '  Seeding placeholder configuration row in [dbo].[tblPdfApiParams] (ActiveFlg = 0)...';
    INSERT INTO [dbo].[tblPdfApiParams] ([ApiUrl], [ApiKey], [ApiSecret], [Workspace], [TemplateID], [ActiveFlg])
    VALUES ('https://us1.pdfgeneratorapi.com/api/v4/documents/generate', N'', N'', N'', '', 0);
END
GO

-- 1.2 tblPickingLocation (Features 1 & 2)
IF OBJECT_ID('[dbo].[tblPickingLocation]', 'U') IS NULL
BEGIN
    PRINT '  Creating table [dbo].[tblPickingLocation]...';
    CREATE TABLE [dbo].[tblPickingLocation](
        [id] [int] IDENTITY(1,1) NOT NULL,
        [SiteCode] [varchar](10) NOT NULL,
        [StationID] [varchar](50) NOT NULL,
        [LocationGLABsID] [varchar](50) NOT NULL,
        [LocationType] [varchar](50) NULL,
        [LocationName] [nvarchar](200) NOT NULL,
        [LocationSeq] [int] NOT NULL,
        [PackingType] [varchar](50) NULL,
        [CargoOperationGLABsID] [varchar](50) NULL,
        [PartnerGLABsID] [varchar](50) NULL,
        [CreateDate] [datetime] NOT NULL CONSTRAINT [DF_tblPickingLocation_CreateDate] DEFAULT (GETDATE()),
        PRIMARY KEY CLUSTERED ([id] ASC)
    ) ON [PRIMARY];
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID('[dbo].[tblPickingLocation]')
      AND name = 'IX_tblPickingLocation_StationID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_tblPickingLocation_StationID]
    ON [dbo].[tblPickingLocation] ([StationID] ASC, [LocationGLABsID] ASC)
    INCLUDE ([LocationName], [LocationSeq]);
END
GO

-- 1.3 tblPickingItem (Features 1 & 2)
IF OBJECT_ID('[dbo].[tblPickingItem]', 'U') IS NULL
BEGIN
    PRINT '  Creating table [dbo].[tblPickingItem]...';
    CREATE TABLE [dbo].[tblPickingItem](
        [id] [int] IDENTITY(1,1) NOT NULL,
        [StationID] [varchar](50) NOT NULL,
        [LocationGLABsID] [varchar](50) NOT NULL,
        [PickingItemGLABsID] [varchar](50) NOT NULL,
        [CargoOperationItemGLABsID] [varchar](50) NULL,
        [CargoItemID] [int] NULL,
        [TransportID] [varchar](100) NULL,
        [DeliveryNo] [varchar](100) NULL,
        [Qty] [numeric](12, 3) NOT NULL,
        PRIMARY KEY CLUSTERED ([id] ASC)
    ) ON [PRIMARY];
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID('[dbo].[tblPickingItem]')
      AND name = 'IX_tblPickingItem_StationID'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_tblPickingItem_StationID]
    ON [dbo].[tblPickingItem] ([StationID] ASC, [LocationGLABsID] ASC)
    INCLUDE ([CargoItemID], [TransportID], [DeliveryNo], [Qty]);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID('[dbo].[tblPickingItem]')
      AND name = 'IX_tblPickingItem_Delivery'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_tblPickingItem_Delivery]
    ON [dbo].[tblPickingItem] ([TransportID] ASC, [DeliveryNo] ASC)
    INCLUDE ([StationID], [LocationGLABsID], [CargoItemID], [Qty]);
END
GO

-- 1.4 Delivery Item staging & archive EAN columns (Feature 1)
IF COL_LENGTH('[dbo].[tblTransferTransportDeliveryItem]', 'EAN') IS NULL
    ALTER TABLE [dbo].[tblTransferTransportDeliveryItem] ADD [EAN] VARCHAR(50) NULL;

IF OBJECT_ID('[dbo].[tblTransferTransportDeliveryItemArchive]', 'U') IS NOT NULL
   AND COL_LENGTH('[dbo].[tblTransferTransportDeliveryItemArchive]', 'EAN') IS NULL
    ALTER TABLE [dbo].[tblTransferTransportDeliveryItemArchive] ADD [EAN] VARCHAR(50) NULL;
GO

-- 1.5 tblCargo columns (Feature 1)
IF COL_LENGTH('[dbo].[tblCargo]', 'BuyerName') IS NULL
    ALTER TABLE [dbo].[tblCargo] ADD [BuyerName] NVARCHAR(300) NULL;

IF COL_LENGTH('[dbo].[tblCargo]', 'BuyerAddress') IS NULL
    ALTER TABLE [dbo].[tblCargo] ADD [BuyerAddress] NVARCHAR(500) NULL;

IF COL_LENGTH('[dbo].[tblCargo]', 'PackingListStatus') IS NULL
    ALTER TABLE [dbo].[tblCargo] ADD [PackingListStatus] SMALLINT NULL;

IF COL_LENGTH('[dbo].[tblCargo]', 'PackingListTry') IS NULL
    ALTER TABLE [dbo].[tblCargo] ADD [PackingListTry] SMALLINT NULL;
GO

-- 1.6 tblCargoItem columns (Features 1 & 2)
IF COL_LENGTH('[dbo].[tblCargoItem]', 'EAN') IS NULL
    ALTER TABLE [dbo].[tblCargoItem] ADD [EAN] VARCHAR(50) NULL;

IF COL_LENGTH('[dbo].[tblCargoItem]', 'DestCodeOverride') IS NULL
    ALTER TABLE [dbo].[tblCargoItem] ADD [DestCodeOverride] NVARCHAR(100) NULL;

IF COL_LENGTH('[dbo].[tblCargoItem]', 'DestPalletComment') IS NULL
    ALTER TABLE [dbo].[tblCargoItem] ADD [DestPalletComment] NVARCHAR(500) NULL;
GO

-- 1.7 tblShipmentDocument column (Feature 1)
IF COL_LENGTH('[dbo].[tblShipmentDocument]', 'DocCode') IS NULL
    ALTER TABLE [dbo].[tblShipmentDocument] ADD [DocCode] VARCHAR(50) NULL;
GO

-- 1.8 tblUsers, tblShipment & tblShipmentStat columns (Feature 3)
IF OBJECT_ID('[dbo].[tblUsers]', 'U') IS NOT NULL
BEGIN
    IF COL_LENGTH('[dbo].[tblUsers]', 'UserType') IS NULL
        ALTER TABLE [dbo].[tblUsers] ADD [UserType] VARCHAR(50) NULL;

    IF COL_LENGTH('[dbo].[tblUsers]', 'InternalFlg') IS NULL
        ALTER TABLE [dbo].[tblUsers] ADD [InternalFlg] BIT NULL;
END
GO

IF OBJECT_ID('[dbo].[tblUsers]', 'U') IS NOT NULL
BEGIN
    -- Backfill InternalFlg for existing users where NULL (1 for @cemix.* / @lasselsberger.*, else 0)
    UPDATE [dbo].[tblUsers]
    SET [InternalFlg] = CASE
                            WHEN [Email] LIKE '%@cemix.%' OR [Email] LIKE '%@lasselsberger.%' THEN 1
                            ELSE 0
                        END
    WHERE [InternalFlg] IS NULL;
END
GO

IF COL_LENGTH('[dbo].[tblShipment]', 'BookingUserID') IS NULL
    ALTER TABLE [dbo].[tblShipment] ADD [BookingUserID] VARCHAR(50) NULL;

IF COL_LENGTH('[dbo].[tblShipment]', 'BookingCreatedAt') IS NULL
    ALTER TABLE [dbo].[tblShipment] ADD [BookingCreatedAt] DATETIME NULL;

IF COL_LENGTH('[dbo].[tblShipment]', 'BookingMethod') IS NULL
    ALTER TABLE [dbo].[tblShipment] ADD [BookingMethod] VARCHAR(50) NULL;

IF COL_LENGTH('[dbo].[tblShipment]', 'MeasuredNetWeight') IS NULL
    ALTER TABLE [dbo].[tblShipment] ADD [MeasuredNetWeight] NUMERIC(18, 3) NULL;
GO

IF OBJECT_ID('[dbo].[tblShipmentStat]', 'U') IS NOT NULL
BEGIN
    IF COL_LENGTH('[dbo].[tblShipmentStat]', 'BookingUserID') IS NULL
        ALTER TABLE [dbo].[tblShipmentStat] ADD [BookingUserID] VARCHAR(50) NULL;

    IF COL_LENGTH('[dbo].[tblShipmentStat]', 'InternalBookingFlg') IS NULL
        ALTER TABLE [dbo].[tblShipmentStat] ADD [InternalBookingFlg] BIT NULL;

    IF COL_LENGTH('[dbo].[tblShipmentStat]', 'BookingCreatedAt') IS NULL
        ALTER TABLE [dbo].[tblShipmentStat] ADD [BookingCreatedAt] DATETIME NULL;

    IF COL_LENGTH('[dbo].[tblShipmentStat]', 'BookingMethod') IS NULL
        ALTER TABLE [dbo].[tblShipmentStat] ADD [BookingMethod] VARCHAR(50) NULL;

    IF COL_LENGTH('[dbo].[tblShipmentStat]', 'WeightPrepared') IS NULL
        ALTER TABLE [dbo].[tblShipmentStat] ADD [WeightPrepared] NUMERIC(18, 3) NULL;

    IF COL_LENGTH('[dbo].[tblShipmentStat]', 'MeasuredNetWeight') IS NULL
        ALTER TABLE [dbo].[tblShipmentStat] ADD [MeasuredNetWeight] NUMERIC(18, 3) NULL;
END
GO

IF OBJECT_ID('[dbo].[tblShipmentStat]', 'U') IS NOT NULL
BEGIN
    -- Remove historical duplicate StationID rows caused by merged transports
    ;WITH DupStats AS (
        SELECT
            id,
            ROW_NUMBER() OVER (PARTITION BY StationID ORDER BY id DESC) AS rn
        FROM [dbo].[tblShipmentStat]
        WHERE StationID IS NOT NULL
    )
    DELETE FROM DupStats WHERE rn > 1;
END
GO

/*====================================================================================================
  STEP 2: UPDATE SQL CLR ASSEMBLY [WebRequestDllJson] & CREATE [dbo].[fnGeneratePdfApiJwt]
====================================================================================================*/
PRINT 'Step 2: Deploying CLR assembly [WebRequestDllJson] and [dbo].[fnGeneratePdfApiJwt]...';
GO

-- ============================================================================
-- SQL CLR Deployment Script: WebRequestJson / WebRequestDllJson
-- Includes: WebReqMsg, BinaryWebReqMsg, GeneratePdfApiJwt (HS256 JWT for PDF Generator API)
-- Runtime: .NET Framework 4.7.2 / 4.8
-- ============================================================================

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

DECLARE @AsmBytes VARBINARY(MAX) = 0x4D5A90000300000004000000FFFF0000B800000000000000400000000000000000000000000000000000000000000000000000000000000000000000800000000E1FBA0E00B409CD21B8014CCD21546869732070726F6772616D2063616E6E6F742062652072756E20696E20444F53206D6F64652E0D0D0A2400000000000000504500004C01030009ECA8970000000000000000E00022200B013000001C00000006000000000000863A0000002000000040000000000010002000000002000004000000000000000600000000000000008000000002000000000000030060850000100000100000000010000010000000000000100000000000000000000000313A00004F00000000400000AC03000000000000000000000000000000000000006000000C00000058390000540000000000000000000000000000000000000000000000000000000000000000000000000000000000000000200000080000000000000000000000082000004800000000000000000000002E746578740000008C1A000000200000001C000000020000000000000000000000000000200000602E72737263000000AC0300000040000000040000001E0000000000000000000000000000400000402E72656C6F6300000C0000000060000000020000002200000000000000000000000000004000004200000000000000000000000000000000653A0000000000004800000002000500F02700006811000001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001E02280F00000A2A3A02280F00000A02037D010000042A001B3004003A020000010000110E0872010000705102281000000A74130000010A060E056F1100000A06056F1200000A060E046F1300000A0620307500006F1400000A0672030000706F1500000A067E1600000A6F1700000A20000C0000281800000A160B72010000700D161304720100007013052B7A0307176F1900000A0C087265000070281A00000A2C03171304087269000070281A00000A2C1E066F1B00000A0911056F1C00000A16130472010000700D7201000070130511042D17087269000070281D00000A2C210908281E00000A0D2B17087265000070281D00000A2C0A110508281E00000A13050717580B07036F1F00000A3F7AFFFFFF0E05726D000070281D00000A2C3E0E057275000070281D00000A2C30282000000A0F02282100000A6F2200000A13080611088E696A6F2300000A066F2400000A11081611088E696F2500000A00066F2600000A7414000001130611066F2700000A2611066F2800000A282000000A732900000A130911096F2A00000A130A11066F2B00000A130B0E06110B540E0711066F2C00000A510E08110A51DE0C11092C0711096F2D00000ADCDD9B000000130C110C6F2E00000A2C5A110C6F2E00000A6F2800000A732F00000A130D110D6F2A00000A130E110C6F2E00000A741400000113070E08110E5111076F2B00000A130F0E06110F540E0711076F2C00000A6F3000000A51DE24110D2C07110D6F2D00000ADC0E0616540E07110C6F3100000A510E08110C6F3200000A51DE1C13100E0616540E0711106F3100000A510E0811106F3200000A51DE002A00000134000002006501288D010C000000000200BC013BF7010C0000000000003D01619E017F1600000100003D01611D021C180000011B300500F2020000020000110E0872010000705102281000000A74130000010A060E056F1100000A06056F1200000A060E046F1300000A0620307500006F1400000A0672030000706F1500000A067E1600000A6F1700000A20000C0000281800000A160B72010000700D161304720100007013052B7A0307176F1900000A0C087265000070281A00000A2C03171304087269000070281A00000A2C1E066F1B00000A0911056F1C00000A16130472010000700D7201000070130511042D17087269000070281D00000A2C210908281E00000A0D2B17087265000070281D00000A2C0A110508281E00000A13050717580B07036F1F00000A3F7AFFFFFF0E05726D000070281D00000A39F30000000E057275000070281D00000A39E200000004178D2A00000125161F3B9D6F3300000A25169A1308179A13091B8D2200000125167283000070A225171108A225187289000070A225191108A2251A72FB000070A2283400000A130A1109283500000A130B282000000A110A6F2200000A130C282000000A72470100701108281E00000A6F2200000A130D110C8E69110B8E6958110D8E69588D2C000001130E110C16110E16110C8E69283600000A110B16110E110C8E69110B8E69283600000A110D16110E110C8E69110B8E6958110D8E69283600000A06110E8E696A6F2300000A066F2400000A110E16110E8E696F2500000A00066F2600000A7414000001130611066F2700000A2611066F2800000A282000000A732900000A130F110F6F2A00000A131011066F2B00000A13110E061111540E0711066F2C00000A510E08111051DE0C110F2C07110F6F2D00000ADCDD9B000000131211126F2E00000A2C5A11126F2E00000A6F2800000A732F00000A131311136F2A00000A131411126F2E00000A741400000113070E0811145111076F2B00000A13150E061115540E0711076F2C00000A6F3000000A51DE2411132C0711136F2D00000ADC0E0616540E0711126F3100000A510E0811126F3200000A51DE1C13160E0616540E0711166F3100000A510E0811166F3200000A51DE002A00000134000002001D022845020C00000000020074023BAF020C000000000000F5016156027F160000010000F50161D5021C180000011B30040057010000030000110F00283700000A2D2E0F01283700000A2D250F02283700000A2D1C0F00282100000A283800000A2D0E0F01282100000A283800000A2C067E3900000A2A0F03283A00000A2D130F03283B00000A1631090F03283B00000A2B05202C0100000A283C00000A13071207283D00000A066A580B724F0100700C1D8D2200000125167287010070A225170F00282100000A2807000006A225187299010070A225190F02282100000A2807000006A2251A72AD010070A2251B1201283E00000AA2251C72BF010070A2283400000A0D282000000A086F2200000A2806000006282000000A096F2200000A2806000006130472C30100701104283F00000A1305282000000A0F01282100000A6F2200000A282000000A11056F2200000A1306734000000A1308110811066F4100000A28060000061309110572C30100701109283F00000A734200000A130ADE0C11082C0711086F2D00000ADC110A2A0001100000020021012748010C00000000A602284300000A178D2A00000125161F3D9D6F4400000A1F2B1F2D6F4500000A1F2F1F5F6F4500000A2ABA02284600000A2C0672010000702A0272C701007072CB0100706F4700000A72D101007072D50100706F4700000A2A1E02284800000A2A00000042534A4201000100000000000C00000076342E302E33303331390000000005006C00000024050000237E0000900500002807000023537472696E677300000000B80C0000DC01000023555300940E0000100000002347554944000000A40E0000C402000023426C6F620000000000000002000001571502000900000000FA013300160000010000002F00000004000000010000000800000018000000480000001300000003000000010000000300000000000A040100000000000600C2028D05060014038D050600D9015A050F00AD05000006001A0250030600FB0295040600760295040600330295040600500295040600E20295040600ED0195040600A6018D0506002803600406000E0660040600C10160040600260660040A00040239050A008A03BC050E0087062D060E0063012D0606000D053B000E00CF042D060E00F2002D060600D20460040A00950239050A000B00BC0506004206600406001A00DE060E008B062D060E0089042D0606008D0460040E0025052D060E0031012D060600A70360040E00BB042D060E00A704690006004703BA06060059043B000E0067012D0606001A053B0006001D01600406000105600406007F0660040600320360040600D106600406001400600406006704DE06000000002E000000000001000100000110009401EB0535000100010000011000AA028D0535000100020001001000D105000041000200030026008D045301502000000000861854050600010058200000000086185405010001006820000000009600BE0356010100E422000000009600B80367010A001826000000009600A806770113008C27000000009100010132011700B627000000009100940384011800E52700000000861854050600190000000100370000000200060500000300CB0300000400700600000500290100000600A50002000700F600020008005A0002000900C80300000100370000000200060500000300CB0300000400700600000500290100000600A50002000700F600020008005A0002000900C80300000100D70600000200380600000300CA00000004007F0500000100A206000001004103090054050100110054050600190054050A00290054051000310054051000390054051000410054051000490054051000510054051000590054051000610054050600790054051500890054050600C90054050600690054050600E90087013800E9009A001000990065061000E90046011000E90096060100990057061000F10001003E009900750442000101280448001101AE034F00110100075500E90002065B0021016500610011010C07550011011F0667001101DB036D002901250071009100370377002901E2057B00E900F8038100E9004F04860031018E018C00E900730194003901E6039A0039013D048600A90054059E00410190007700A100E300A800A100DC04770049017F010600B10056019400A9005405AD008100A5037700C10011017700C100D400770011015106DA0011011F06E10059016A03E7006901FB06ED0091001D040C011101B7001001910023041501D1001D040C01D10037036D00D900C6061901D9006D059A007101A503770011011F061E01E100540525017901CF032B0191005405100059017B0332011101880038011101AF003E0111011A0710011101AF00440181005405060027001200BB022E000B0089012E00130092012E001B00B1012E002300BA012E002B0008022E0033001C022E003B0029022E00430036022E004B0008022E005300080243005B006A0243000A006A0260006B006A0263005B006A0263000A006A0263006300940280006B006A02A00073006F021B00B400FA00048000000100000000000000000000000000F20400000400000000000000000000004A015100000000000400000000000000000000004A014500000000000400000000000000000000004A01600400000000000000000056657273696F6E31310053716C496E74333200496E74363400484D4143534841323536006765745F55544638003C4D6F64756C653E0055524C0053797374656D2E494F0053797374656D2E44617461006D73636F726C69620053746174757344657363004164640053797374656D2E436F6C6C656374696F6E732E5370656369616C697A6564005472696D456E640052656164546F456E64007365745F4D6574686F64004D73674D6574686F64005265706C6163650049734E756C6C4F725768697465537061636500776F726B7370616365006765745F537461636B5472616365006765745F537461747573436F64650048747470537461747573436F64650042617365363455726C456E636F6465006765745F4D6573736167650049446973706F7361626C65004D73675479706500536563757269747950726F746F636F6C54797065007365745F436F6E74656E7454797065006765745F526573706F6E73650048747470576562526573706F6E736500476574526573706F6E736500446973706F73650043726561746500577269746500456D62656464656441747472696275746500436F6D70696C657247656E6572617465644174747269627574650041747472696275746555736167654174747269627574650044656275676761626C6541747472696275746500417373656D626C795469746C654174747269627574650053716C50726F636564757265417474726962757465005461726765744672616D65776F726B41747472696275746500417373656D626C7946696C6556657273696F6E41747472696275746500417373656D626C79496E666F726D6174696F6E616C56657273696F6E41747472696275746500417373656D626C79436F6E66696775726174696F6E4174747269627574650053716C46756E6374696F6E4174747269627574650052656653616665747952756C657341747472696275746500436F6D70696C6174696F6E52656C61786174696F6E7341747472696275746500417373656D626C7950726F6475637441747472696275746500417373656D626C79436F6D70616E794174747269627574650052756E74696D65436F6D7061746962696C6974794174747269627574650042797465006765745F56616C75650076616C756500456E636F64696E670053797374656D2E52756E74696D652E56657273696F6E696E670046726F6D426173653634537472696E6700546F426173653634537472696E670053716C537472696E67004573636170654A736F6E537472696E6700546F537472696E6700537562737472696E670042696E6172795765625265714D7367005265744D736700436F6D7075746548617368006765745F4C656E677468006765745F436F6E74656E744C656E677468007365745F436F6E74656E744C656E67746800576562526571756573744A736F6E2E646C6C006765745F49734E756C6C007365745F536563757269747950726F746F636F6C00476574526573706F6E736553747265616D004765745265717565737453747265616D0053797374656D0048617368416C676F726974686D007365745F50726F746F636F6C56657273696F6E004874747056657273696F6E0053797374656D2E5265666C656374696F6E004E616D6556616C7565436F6C6C656374696F6E00576562486561646572436F6C6C656374696F6E00576562457863657074696F6E006765745F5374617475734465736372697074696F6E00576562526571756573744A736F6E0043686172004865616465720053747265616D52656164657200546578745265616465720053657276696365506F696E744D616E61676572004D6963726F736F66742E53716C5365727665722E536572766572002E63746F720053797374656D2E446961676E6F737469637300546F556E697854696D655365636F6E6473006578706972655365636F6E64730053797374656D2E52756E74696D652E436F6D70696C6572536572766963657300446562756767696E674D6F6465730053797374656D2E446174612E53716C54797065730053746F72656450726F63656475726573004765744279746573004D6963726F736F66742E436F6465416E616C79736973006765745F48656164657273004174747269627574655461726765747300436F6E636174004F626A6563740053797374656D2E4E657400617069536563726574004461746554696D654F66667365740053706C6974007365745F557365724167656E74007365745F41636365707400526573706F6E736541636365707400436F6E76657274004874747057656252657175657374007365745F54696D656F757400696E7075740047656E65726174655064664170694A77740053797374656D2E54657874006765745F5574634E6F77004172726179006170694B65790053797374656D2E53656375726974792E43727970746F67726170687900436F7079006F705F457175616C697479006F705F496E657175616C6974790049734E756C6C4F72456D7074790000010061330050003200760065006700500071003500470059005300460070004E004B0044007A005500360051004E0057005200450079004E004500480039003600580074005100610037004D0065004A0058006B00770077007500360064006500580000033A00000326000007470045005400000D440045004C0045005400450000052D002D0001710A0043006F006E00740065006E0074002D0044006900730070006F0073006900740069006F006E003A00200066006F0072006D002D0064006100740061003B0020006E0061006D0065003D002200660069006C00650022003B002000660069006C0065006E0061006D0065003D002200014B2E0070006400660022000A0043006F006E00740065006E0074002D0054007900700065003A0020006100700070006C00690063006100740069006F006E002F007000640066000A000A0001070A002D002D0001377B00220061006C00670022003A0022004800530032003500360022002C00220074007900700022003A0022004A005700540022007D0000117B00220069007300730022003A002200001322002C00220073007500620022003A002200001122002C00220065007800700022003A0000037D0000032E0000035C0000055C005C000003220000055C0022000000DABA8BA069198B4CA8CEBC0BE8D1339600042001010803200001052001011111042001010E0520010111391C0711124D080E0E020E125112511D0512550E08125912550E115D126105000112750E0306127D05200101127D060001011180850520020E0808050002020E0E05200012808D052002010E0E0500020E0E0E032000080500001280950320000E0520011D050E042001010A052000128099072003011D05080805200012809D0320000A09200201128099128095042000115D06200101128099250717124D080E0E020E125112510E0E0E1D051D051D051D0512550E08125912550E115D12610620011D0E1D030500010E1D0E0500011D050E0C0005011280B5081280B5080811070B080A0E0E0E0E1D05116D12710E114903200002040001020E03061149040000116D0600030E0E0E0E052001011D050620011D051D050500010E1D050520010E1D030520020E03030520020E0E0E08B77A5C561934E089020608100009010E0E11490E0E0E1008100E100E0F0009010E0E0E0E0E0E1008100E100E0C0004114911491149114911690400010E0E0801000800000000001E01000100540216577261704E6F6E457863657074696F6E5468726F7773010801000200000000004D01001C2E4E45544672616D65776F726B2C56657273696F6E3D76342E372E320100540E144672616D65776F726B446973706C61794E616D65142E4E4554204672616D65776F726B20342E372E321301000E576562526571756573744A736F6E00000C01000752656C6561736500000C010007312E302E302E3000003301002E312E302E302B6637613330343737613639666435356466383539373436313332393063616564353934393066623200000401000000240100020054020F497344657465726D696E6973746963005402094973507265636973650126010002000000020054020D416C6C6F774D756C7469706C6500540209496E68657269746564000801000B000000000000000000ABE3D8E000014D50020000005E000000AC390000AC1B000000000000000000000100000013000000270000000A3A00000A1C000000000000000000000000000010000000000000000000000000000000525344536C1395A449432C4F8713E3614106DB9501000000433A5C4465765C53514C5C43656D69785C636C725C576562526571756573745C6F626A5C52656C656173655C6E65743437325C576562526571756573744A736F6E2E70646200534841323536006C1395A449432CFF8713E3614106DB95ABE3D8E0068381BE02A43BED6980DE2E593A00000000000000000000733A0000002000000000000000000000000000000000000000000000653A0000000000000000000000005F436F72446C6C4D61696E006D73636F7265652E646C6C0000000000000000FF250020001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100100000001800008000000000000000000000000000000100010000003000008000000000000000000000000000000100000000004800000058400000500300000000000000000000500334000000560053005F00560045005200530049004F004E005F0049004E0046004F0000000000BD04EFFE00000100000001000000000000000100000000003F000000000000000400000002000000000000000000000000000000440000000100560061007200460069006C00650049006E0066006F00000000002400040000005400720061006E0073006C006100740069006F006E00000000000000B004B0020000010053007400720069006E006700460069006C00650049006E0066006F0000008C02000001003000300030003000300034006200300000003E000F00010043006F006D00700061006E0079004E0061006D0065000000000057006500620052006500710075006500730074004A0073006F006E000000000046000F000100460069006C0065004400650073006300720069007000740069006F006E000000000057006500620052006500710075006500730074004A0073006F006E0000000000300008000100460069006C006500560065007200730069006F006E000000000031002E0030002E0030002E003000000046001300010049006E007400650072006E0061006C004E0061006D006500000057006500620052006500710075006500730074004A0073006F006E002E0064006C006C00000000002800020001004C006500670061006C0043006F0070007900720069006700680074000000200000004E00130001004F0072006900670069006E0061006C00460069006C0065006E0061006D006500000057006500620052006500710075006500730074004A0073006F006E002E0064006C006C00000000003E000F000100500072006F0064007500630074004E0061006D0065000000000057006500620052006500710075006500730074004A0073006F006E000000000082002F000100500072006F006400750063007400560065007200730069006F006E00000031002E0030002E0030002B0066003700610033003000340037003700610036003900660064003500350064006600380035003900370034003600310033003200390030006300610065006400350039003400390030006600620032000000000038000800010041007300730065006D0062006C0079002000560065007200730069006F006E00000031002E0030002E0030002E003000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003000000C000000883A00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000;

IF EXISTS (SELECT 1 FROM sys.configurations WHERE name = 'clr strict security' AND value_in_use = 1)
BEGIN
    DECLARE @AsmHash VARBINARY(64) = HASHBYTES('SHA2_512', @AsmBytes);
    IF NOT EXISTS (SELECT 1 FROM sys.trusted_assemblies WHERE hash = @AsmHash)
    BEGIN
        PRINT 'Registering SHA-512 hash in sys.trusted_assemblies...';
        EXEC sys.sp_add_trusted_assembly
            @hash = @AsmHash,
            @description = N'WebRequestDllJson v1.20 (WebReqMsg, BinaryWebReqMsg, GeneratePdfApiJwt)';
    END
END

IF EXISTS (SELECT 1 FROM sys.assemblies WHERE name = 'WebRequestDllJson')
BEGIN
    IF EXISTS (
        SELECT 1
        FROM sys.assembly_files af
        INNER JOIN sys.assemblies a ON a.assembly_id = af.assembly_id
        WHERE a.name = 'WebRequestDllJson'
          AND af.file_id = 1
          AND af.content = @AsmBytes
    )
    BEGIN
        PRINT 'CLR assembly [WebRequestDllJson] binary is already up to date.';
    END
    ELSE
    BEGIN
        PRINT 'Updating existing CLR assembly [WebRequestDllJson] in-place...';
        ALTER ASSEMBLY [WebRequestDllJson]
        FROM @AsmBytes
        WITH PERMISSION_SET = UNSAFE;
    END
END
ELSE
BEGIN
    PRINT 'Creating CLR assembly [WebRequestDllJson]...';
    CREATE ASSEMBLY [WebRequestDllJson]
    AUTHORIZATION [dbo]
    FROM @AsmBytes
    WITH PERMISSION_SET = UNSAFE;
END
GO

IF OBJECT_ID(N'[dbo].[BinaryWebReqMsg]', N'PC') IS NULL
BEGIN
    EXEC(N'CREATE PROCEDURE [dbo].[BinaryWebReqMsg]
        @URL [nvarchar](MAX),
        @Header [nvarchar](MAX),
        @Msg [nvarchar](MAX),
        @ResponseAccept [nvarchar](MAX),
        @MsgType [nvarchar](MAX),
        @MsgMethod [nvarchar](MAX),
        @StatusCode [int] OUTPUT,
        @StatusDesc [nvarchar](MAX) OUTPUT,
        @RetMsg [nvarchar](MAX) OUTPUT
    AS EXTERNAL NAME [WebRequestDllJson].[StoredProcedures].[BinaryWebReqMsg];');
END
GO

IF OBJECT_ID(N'[dbo].[WebReqMsg]', N'PC') IS NULL
BEGIN
    EXEC(N'CREATE PROCEDURE [dbo].[WebReqMsg]
        @URL [nvarchar](MAX),
        @Header [nvarchar](MAX),
        @Msg [nvarchar](MAX),
        @ResponseAccept [nvarchar](MAX),
        @MsgType [nvarchar](MAX),
        @MsgMethod [nvarchar](MAX),
        @StatusCode [int] OUTPUT,
        @StatusDesc [nvarchar](MAX) OUTPUT,
        @RetMsg [nvarchar](MAX) OUTPUT
    AS EXTERNAL NAME [WebRequestDllJson].[StoredProcedures].[WebReqMsg];');
END
GO

IF OBJECT_ID(N'[dbo].[spSendWebBinaryRequestCLR]', N'PC') IS NULL
BEGIN
    EXEC(N'CREATE PROCEDURE [dbo].[spSendWebBinaryRequestCLR]
        @URL [nvarchar](max),
        @Header [nvarchar](max),
        @Msg [nvarchar](max),
        @ResponseAccept [nvarchar](max),
        @MsgType [nvarchar](max),
        @MsgMethod [nvarchar](20),
        @StatusCode [int] OUTPUT,
        @StatusDesc [nvarchar](max) OUTPUT,
        @RetMsg [nvarchar](max) OUTPUT
    WITH EXECUTE AS CALLER
    AS EXTERNAL NAME [WebRequestDllJson].[StoredProcedures].[BinaryWebReqMsg];');
END
GO

IF OBJECT_ID(N'[dbo].[spSendWebRequestCLR]', N'PC') IS NULL
BEGIN
    EXEC(N'CREATE PROCEDURE [dbo].[spSendWebRequestCLR]
        @URL [nvarchar](max),
        @Header [nvarchar](max),
        @Msg [nvarchar](max),
        @ResponseAccept [nvarchar](max),
        @MsgType [nvarchar](max),
        @MsgMethod [nvarchar](20),
        @StatusCode [int] OUTPUT,
        @StatusDesc [nvarchar](max) OUTPUT,
        @RetMsg [nvarchar](max) OUTPUT
    WITH EXECUTE AS CALLER
    AS EXTERNAL NAME [WebRequestDllJson].[StoredProcedures].[WebReqMsg];');
END
GO

CREATE OR ALTER FUNCTION [dbo].[fnGeneratePdfApiJwt](
    @ApiKey [nvarchar](200),
    @ApiSecret [nvarchar](200),
    @Workspace [nvarchar](200),
    @ExpireSeconds [int]
)
RETURNS [nvarchar](1000)
WITH EXECUTE AS CALLER
AS EXTERNAL NAME [WebRequestDllJson].[StoredProcedures].[GeneratePdfApiJwt];
GO

-- Quick smoke-test of CLR JWT generator
DECLARE @SmokeJwt NVARCHAR(1000) = [dbo].[fnGeneratePdfApiJwt](N'smoke_key', N'smoke_secret', N'smoke_ws', 60);
IF ISNULL(@SmokeJwt, N'') NOT LIKE N'%.%.%'
    THROW 51099, 'CLR smoke-test failed: fnGeneratePdfApiJwt did not return a valid 3-part JWT.', 1;
PRINT '  CLR JWT smoke-test passed.';
GO

/*====================================================================================================
  STEP 3: DEPLOY STORED PROCEDURES (IN DEPENDENCY ORDER)
====================================================================================================*/
PRINT 'Step 3.1: Deploying spLoadSAPFilevS4 (v1.04)...';
GO

/****** Object:  StoredProcedure [dbo].[spLoadSAPFilevS4]    Script Date: 2026. 11. 12. ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE OR ALTER PROCEDURE [dbo].[spLoadSAPFilevS4](
	@TransferID INT,
	@SuccessFlg BIT OUT
)
/*
Version 1.04

1.01 : S/4HANA IDoc & Document loader baseline
1.02 : Propagate BatchFlg = 'X' before deleting Qty = 0 header items and allow all 10 S/4 pallet item codes on TAX filter (2026/11/04)
1.03 : HU <-> HR Site-to-Partner Transformation for inactive tblClientParams plants (G111/WG111, G112/WG112) (2026/11/12)
1.04 : Extract EAN11 from E1EDL24 into tblTransferTransportDeliveryItem.EAN and propagate from Qty = 0 header items before deletion (2026/11/17)
*/
AS
BEGIN

BEGIN TRY

DECLARE @XML XML, @Direction VARCHAR(100),@AddressCode VARCHAR(10),@InOut SMALLINT,@ID INT,@Msg VARCHAR(MAX),@DocType VARCHAR(10),@OrganizerAddressCode VARCHAR(10), @TransportNo VARCHAR(20), @SAPAddressQualifier VARCHAR(10), @Action VARCHAR(10), @PickupQualifier VARCHAR(10), @DeliveryNo VARCHAR(100)


UPDATE tblTransferIn
SET BodyXML=[dbo].[fnClearSAPXML](Body)
WHERE id=@TransferID 

SELECT @XML=BodyXML FROM tblTransferIn WHERE id=@TransferID

SELECT @XML

SELECT @DocType=
    @xml.value('(/GLABS_DOCUMENT/doctype)[1]', 'VARCHAR(100)')

--LOAD DOCUMENT
IF(@DocType IS NOT NULL)
BEGIN
--Delete First
	DELETE FROM [dbo].[tblTransferTransportDocument] WHERE TransferID=@TransferID

	INSERT INTO [dbo].[tblTransferTransportDocument]
			   ([TransferID]
			   ,[TransportNo]
			   ,[DeliveryNo]
			   ,[DocType]
			   ,[PDFData]
			   ,[CreateDate])
	SELECT 	
		@TransferID,
		s.n.value('(freight_order)[1]' ,'VARCHAR(100)'),
		s.n.value('(delivery)[1]' ,'VARCHAR(100)'),
		s.n.value('(doctype)[1]' ,'VARCHAR(50)'),
		s.n.value('(pdf_url)[1]' ,'NVARCHAR(MAX)'),
		GETDATE()
	from @XML.nodes('GLABS_DOCUMENT') as s(n)

	SELECT @DeliveryNo=
		s.n.value('(delivery)[1]' ,'VARCHAR(100)'),
		@TransportNo=
		s.n.value('(freight_order)[1]' ,'VARCHAR(100)')
	from @XML.nodes('GLABS_DOCUMENT') as s(n)

	SELECT @TransportNo=RIGHT(@TransportNo, LEN(@TransportNo) - PATINDEX('%[^0]%', @TransportNo) + 1)

	UPDATE ttd
	SET TransportNo=@TransportNo
	FROM [dbo].[tblTransferTransportDocument] ttd WHERE ttd.TransferID=@TransferID

	UPDATE tblTransferIn
	SET FileType=2, TransportNo=@TransportNo,LoadFlg=1
	WHERE id=@TransferID

	SET @Msg='Success'
	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg,TransportNo,ProcessID,TransferIn)
	SELECT 'spLoadSAPFilev223','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,1,@TransportNo,1,@TransferID
	
	SET @SuccessFlg=1
END
ELSE --Transport data
BEGIN
	--Delete first
	DELETE FROM [dbo].[tblTransferTransport] WHERE TransferID=@TransferID
	DELETE FROM [dbo].[tblTransferTransportDelivery] WHERE TransferID=@TransferID
	DELETE FROM [dbo].[tblTransferTransportDeliveryItem] WHERE TransferID=@TransferID
	DELETE FROM [dbo].[tblTransferTransportStage] WHERE TransferID=@TransferID


	DECLARE @Stages TABLE(
	StageNo VARCHAR(20),
	DeliveryNo VARCHAR(50)
	)

	DECLARE @Comments TABLE(
		DeliveryNo VARCHAR(30),
		TDID VARCHAR(10),
		Comment NVARCHAR(500)
	)
	
	DECLARE @Comments2 TABLE(
		DeliveryNo VARCHAR(30),
		Comment NVARCHAR(1000)
	)

	SELECT @Direction = f.m.value('(ABFER)[1]' ,'VARCHAR(5)'),--Direction
		@Action=f.m.value('(E1EDT18/QUALF)[1]' ,'VARCHAR(10)'), --Action
	@TransportNo = f.m.value('(TKNUM)[1]' ,'VARCHAR(100)')
	FROM @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20') as f(m)

	SELECT @Direction, @Action, @TransportNo

	UPDATE tblTransferIn
	SET TransportNo=@TransportNo
	WHERE id=@TransferID
	
	IF(@Action='DEL')
	BEGIN
		UPDATE tblTransferIn
		SET FileType=3, TransportNo=@TransportNo,LoadFlg=1
		WHERE id=@TransferID

		UPDATE tblTransport
		SET Status=-1
		WHERE TransportNo=@TransportNo
	END
	ELSE --Normal Transport(FileType=1)
	BEGIN
		SELECT @AddressCode = CASE WHEN @Direction IN('1','3') THEN 'WE' ELSE 'LF' END
		SELECT @OrganizerAddressCode = CASE WHEN @Direction IN('1','3') THEN 'AG' ELSE 'LF' END
		SELECT @InOut = CASE WHEN @Direction IN('1','3') THEN 1 ELSE 0 END

		SELECT @AddressCode, @OrganizerAddressCode, @InOut

		
		INSERT INTO [dbo].[tblTransferTransport]
					(
					[TransferID]
					,[TransportNo]
					,[Priority]
					,[CarrierCode]
					,[CarrierName]
					,[CountryCode]
					,[CarrierCity]
					,[CarrierAddress]
					,[CarrierPhone]
					,[CarrierMail]
					,[CarrierZIP]
					,[CarrierTaxID]
					,[TruckType]
					,[PlantCode]
					,[PlantName]
					,[TransportDate]
					,[PrintCMR]
					,[ShipmentType]
					,[LicensePlate1]
					,[LicensePlate2]
					,[TransportNo2]
					,[DriverName]
					,[DriverPhone]
					) 
		SELECT 
				@TransferID, --TransferID
				s.n.value('(TKNUM)[1]' ,'VARCHAR(100)'),  --TransportNo
				s.n.value('(BFART)[1]' ,'VARCHAR(50)'), --Service Level
				c.m.value('(PARTNER_ID)[1]' ,'VARCHAR(50)'),--TaxID/CarrierID
				c.m.value('(NAME1)[1]' ,'NVARCHAR(300)'), --CarrierName
				c.m.value('(COUNTRY1)[1]' ,'NVARCHAR(3)'), --CountryCode
				c.m.value('(CITY1)[1]' ,'NVARCHAR(150)'), --CarrierCity
				RTRIM(c.m.value('(STREET1)[1]' ,'NVARCHAR(1000)')+ ' '+ ISNULL(c.m.value('(HOUSE_SUPL)[1]' ,'NVARCHAR(1000)'),'')), --CountryAddress,
				c.m.value('(TELEPHONE1)[1]' ,'VARCHAR(100)'), --CarrierPhone
				c.m.value('(E_MAIL)[1]' ,'VARCHAR(500)'), --CarrierMail
				c.m.value('(POSTL_COD1)[1]' ,'VARCHAR(500)'), --CarrierZIP
				c.m.value('(YE1ADRM4_GLABS/STCD1)[1]' ,'VARCHAR(50)'), --CarrierTaxID
				s.n.value('(E1EDT47/E1EDT56/ADD01_BEZEI)[1]' ,'VARCHAR(500)'), --TruckType
				d.m.value('(TPLST)[1]' ,'VARCHAR(50)'), --PlantCode
				'',--d.m.value('(NAME1)[1]' ,'NVARCHAR(300)'), --PlantName,
				dt.m.value('(NTANF)[1]' ,'NVARCHAR(100)')+dt.m.value('(NTANZ)[1]' ,'VARCHAR(100)'), --TransportDate
				s.n.value('(YE1EDT20_GLABS/PRINTCMR)[1]' ,'VARCHAR(2)'), --Print CMR
				s.n.value('(SHTYP)[1]' ,'VARCHAR(10)'), --ShipmentType
				s.n.value('(EXTI1)[1]' ,'VARCHAR(10)') ,--LicensePlate1
				s.n.value('(EXTI2)[1]' ,'VARCHAR(10)'), --LicensePlate2
				s.n.value('(E1EDT57/TNDR_TRKID)[1]' ,'VARCHAR(10)'), --TransportNo2
				s.n.value('(TPBEZ)[1]' ,'NVARCHAR(200)'),  --DriverName
				s.n.value('(SIGNI)[1]' ,'VARCHAR(100)')  --DriverPhone
		from @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20') as s(n)
		CROSS APPLY @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1ADRM4') as c(m)
		CROSS APPLY @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/YE1EDT20_GLABS') as d(m)
		CROSS APPLY @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDT10') as dt(m)
		WHERE c.m.value('(PARTNER_Q)[1]' ,'VARCHAR(50)')='SP'

		SELECT @ID=SCOPE_IDENTITY()
		 
		 IF EXISTS(SELECT b.n.value('(NTANF)[1]' ,'VARCHAR(100)') FROM  @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as s(n)
				CROSS APPLY s.n.nodes('E1EDT13') AS b(n)
				WHERE b.n.value('(QUALF)[1]' ,'VARCHAR(50)')='006')
		 BEGIN
			SET @SAPAddressQualifier='006'
		 END
     	 ELSE IF EXISTS(SELECT b.n.value('(NTANF)[1]' ,'VARCHAR(100)') FROM  @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as s(n)
		CROSS APPLY s.n.nodes('E1EDT13') AS b(n)
		WHERE b.n.value('(QUALF)[1]' ,'VARCHAR(50)')='003')
		 BEGIN
			SET @SAPAddressQualifier='003'
		 END
		 ELSE IF EXISTS(SELECT b.n.value('(NTANF)[1]' ,'VARCHAR(100)') FROM  @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as s(n)
		CROSS APPLY s.n.nodes('E1EDT13') AS b(n)
		WHERE b.n.value('(QUALF)[1]' ,'VARCHAR(50)')='007')
		 BEGIN
			SET @SAPAddressQualifier='007'
		 END

 		 IF EXISTS(SELECT b.n.value('(NTANF)[1]' ,'VARCHAR(100)') FROM  @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as s(n)
		CROSS APPLY s.n.nodes('E1EDT13') AS b(n)
		WHERE b.n.value('(QUALF)[1]' ,'VARCHAR(50)')='003')
		 BEGIN
			SET @PickupQualifier='003'
		 END
		 ELSE IF EXISTS(SELECT b.n.value('(NTANF)[1]' ,'VARCHAR(100)') FROM  @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as s(n)
		CROSS APPLY s.n.nodes('E1EDT13') AS b(n)
		WHERE b.n.value('(QUALF)[1]' ,'VARCHAR(50)')='006')
		 BEGIN
			SET @PickupQualifier='006'
		 END
		 ELSE IF EXISTS(SELECT b.n.value('(NTANF)[1]' ,'VARCHAR(100)') FROM  @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as s(n)
		CROSS APPLY s.n.nodes('E1EDT13') AS b(n)
		WHERE b.n.value('(QUALF)[1]' ,'VARCHAR(50)')='007')
		 BEGIN
			SET @PickupQualifier='007'
		 END

		--Add Delivery Notes
		INSERT INTO [dbo].[tblTransferTransportDelivery]
				   (
				   [TransferID]
				   ,[TransportID]
				   ,[DeliveryNo]
				   ,[Direction]
				   ,[IncoTerms]
				   ,[Weight]
				   ,[Comment]
				   ,[DeliveryDate]
				   ,[PickupDate]
				   ,[PartnerCode]
				   ,[PartnerName]
				   ,[PartnerCountry]
				   ,[PartnerCity]
				   ,[PartnerAddress]
				   ,[PartnerPhone]
				   ,[PartnerMail]
				   ,[PartnerZIP]
				   ,[PartnerTaxID]
				   ,[ContactInfo]
				   ,[OrganizerCode]
				   ,[OrganizerName]
				   ,[OrganizerCountryCode]
				   ,[OrganizerCity]
				   ,[OrganizerAddress]
				   ,[OrganizerPhone]
				   ,[OrganizerMail]
				   ,[OrganizerZIP]
				   ,[OrganizerTaxID]
		)
		SELECT 
			@TransferID, @ID,
			s.n.value('(VBELN)[1]' ,'VARCHAR(100)'),
			@InOut,
			ISNULL(s.n.value('(INCO1)[1]' ,'VARCHAR(100)') +' ' +s.n.value('(INCO2)[1]' ,'VARCHAR(100)'),''),
			CAST(
				TRY_CAST(REPLACE(LTRIM(RTRIM(s.n.value('(BTGEW)[1]' ,'VARCHAR(50)'))), ',', '.') AS NUMERIC(18,3))
				* CASE UPPER(ISNULL(NULLIF(LTRIM(RTRIM(s.n.value('(GEWEI)[1]' ,'VARCHAR(10)'))), ''), 'KG'))
					WHEN 'TO' THEN 1000.0 WHEN 'T' THEN 1000.0 WHEN 'G' THEN 0.001 WHEN 'GRM' THEN 0.001 ELSE 1.0
				  END
			AS NUMERIC(12,2)),
			'',
			z.n.value('(NTANF)[1]' ,'VARCHAR(100)'),
			b.n.value('(NTANF)[1]' ,'VARCHAR(100)')+b.n.value('(NTANZ)[1]' ,'VARCHAR(100)'),
			xa.PARTNER_ID, xa.NAME1, xa.COUNTRY1, xa.CITY1,
			RTRIM(xa.STREET1 + ' ' + ISNULL(xa.HOUSE_SUPL,'')),
			ISNULL(xa.TELEPHONE2, xa.TELEPHONE1),
			xa.E_MAIL, xa.POSTL_COD1, xa.STCD1, xa.NAME2,
			ya.PARTNER_ID, ya.NAME1, ya.COUNTRY1, ya.CITY1,
			RTRIM(ya.STREET1 + ' ' + ISNULL(ya.HOUSE_SUPL,'')),
			ya.TELEPHONE1, ya.E_MAIL, ya.POSTL_COD1, ya.STCD1
		FROM @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') AS s(n)
		OUTER APPLY s.n.nodes('E1EDT13') AS z(n)
		OUTER APPLY s.n.nodes('E1EDT13') AS b(n)
		OUTER APPLY (
			SELECT 
				t.n.value('(PARTNER_ID)[1]','varchar(50)') AS PARTNER_ID,
				t.n.value('(NAME1)[1]','nvarchar(300)') AS NAME1,
				t.n.value('(COUNTRY1)[1]','nvarchar(3)') AS COUNTRY1,
				t.n.value('(CITY1)[1]','nvarchar(150)') AS CITY1,
				t.n.value('(STREET1)[1]','nvarchar(1000)') AS STREET1,
				t.n.value('(HOUSE_SUPL)[1]','nvarchar(1000)') AS HOUSE_SUPL,
				t.n.value('(TELEPHONE2)[1]','varchar(100)') AS TELEPHONE2,
				t.n.value('(TELEPHONE1)[1]','varchar(100)') AS TELEPHONE1,
				t.n.value('(E_MAIL)[1]','varchar(500)') AS E_MAIL,
				t.n.value('(POSTL_COD1)[1]','varchar(500)') AS POSTL_COD1,
				t.n.value('(YE1ADRM1_GLABS/STCD1)[1]','varchar(50)') AS STCD1,
				t.n.value('(NAME2)[1]','nvarchar(300)') AS NAME2
			FROM s.n.nodes('E1ADRM1') AS t(n)
			WHERE LTRIM(RTRIM(t.n.value('(PARTNER_Q)[1]','varchar(50)'))) = LTRIM(RTRIM(@AddressCode))
		) AS xa
		OUTER APPLY (
			SELECT 
				u.n.value('(PARTNER_ID)[1]','varchar(50)') AS PARTNER_ID,
				u.n.value('(NAME1)[1]','nvarchar(300)') AS NAME1,
				u.n.value('(COUNTRY1)[1]','nvarchar(3)') AS COUNTRY1,
				u.n.value('(CITY1)[1]','nvarchar(150)') AS CITY1,
				u.n.value('(STREET1)[1]','nvarchar(1000)') AS STREET1,
				u.n.value('(HOUSE_SUPL)[1]','nvarchar(1000)') AS HOUSE_SUPL,
				u.n.value('(TELEPHONE1)[1]','varchar(100)') AS TELEPHONE1,
				u.n.value('(E_MAIL)[1]','varchar(500)') AS E_MAIL,
				u.n.value('(POSTL_COD1)[1]','varchar(500)') AS POSTL_COD1,
				u.n.value('(YE1ADRM1_GLABS/STCD1)[1]','varchar(50)') AS STCD1
			FROM s.n.nodes('E1ADRM1') AS u(n)
			WHERE LTRIM(RTRIM(u.n.value('(PARTNER_Q)[1]','varchar(50)'))) = LTRIM(RTRIM(@OrganizerAddressCode))
		) AS ya
		WHERE z.n.value('(QUALF)[1]' ,'VARCHAR(50)') = @SAPAddressQualifier
		  AND b.n.value('(QUALF)[1]' ,'VARCHAR(50)') = @PickupQualifier

		DECLARE @QS TABLE(
			DeliveryNo VARCHAR(50),
			Pos VARCHAR(10),
			QC VARCHAR(50)
		)

		INSERT INTO @QS(DeliveryNo,Pos,QC)
		SELECT
		b.n.value('(VBELN)[1]' ,'VARCHAR(100)'),
		s.n.value('(POSNR)[1]' ,'VARCHAR(100)'),
		z.n.value('(QUALI)[1]' ,'VARCHAR(50)')
		FROM @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as b(n)
		CROSS APPLY b.n.nodes('E1EDL24') AS s(n)
		CROSS APPLY s.n.nodes('E1EDL41') AS z(n)
		WHERE z.n.value('(QUALI)[1]' ,'VARCHAR(100)')='002'

		INSERT INTO [dbo].[tblTransferTransportDeliveryItem]
				   (
				   [TransferID]
				   ,[TransportID]
				   ,[DeliveryNo]
				   ,[ItemNo]
				   ,[ItemCode]
				   ,[ItemName]
				   ,[OrderNo]
				   ,[Qty]
				   ,[QtyUnit]
				   ,[PalletQty]
				   ,[TaxCode]
				   ,[Comment]
				   ,[StockQty]
				   ,[NetWeight]
				   ,[GrossWeight]
				   ,[WeightUnit]
				   ,[BatchFlg]
				   ,[EAN])
		SELECT
			@TransferID, --TransferID
			@ID, --TransportNo
			b.n.value('(VBELN)[1]' ,'VARCHAR(100)'), --DeliveryNo
			s.n.value('(POSNR)[1]' ,'VARCHAR(100)'),  --ItemNo
			s.n.value('(MATNR)[1]' ,'VARCHAR(100)'),  --ItemCode
			ISNULL(s.n.value('(YE1EDL24_GLABS/MAKTX_HU)[1]' ,'NVARCHAR(300)'),s.n.value('(ARKTX)[1]' ,'NVARCHAR(300)')),  --ItemName MAKTX_HU
			CASE WHEN ISNULL(z.n.value('(BSTNR)[1]' ,'VARCHAR(100)'),'') LIKE 'ECO%' THEN ISNULL(s.n.value('(VGBEL)[1]' ,'VARCHAR(100)'),'')
			ELSE ISNULL(z.n.value('(BSTNR)[1]' ,'VARCHAR(100)'),ISNULL(s.n.value('(VGBEL)[1]' ,'VARCHAR(100)'),'')) END,  --OrderNo
			s.n.value('(LFIMG)[1]' ,'VARCHAR(100)'),  --Qty
			s.n.value('(VRKME)[1]' ,'VARCHAR(100)'),  --QtyUnit
			s.n.value('(YE1EDL24_GLABS/LFIMG_PAL)[1]' ,'VARCHAR(100)'),  --PalletQty
			s.n.value('(E1EDL26/PSTYV)[1]' ,'VARCHAR(100)'),  --TaxCode
			ISNULL(NULLIF(LTRIM(RTRIM(s.n.value('(LICHN)[1]' ,'NVARCHAR(500)'))),''),LTRIM(RTRIM(s.n.value('(CHARG)[1]' ,'NVARCHAR(500)')))), --Comment AS Batch Number
			s.n.value('(YE1EDL24_GLABS/LABST_VRKME)[1]' ,'VARCHAR(100)'),  --StockQty
			TRY_CAST(REPLACE(LTRIM(RTRIM(s.n.value('(NTGEW)[1]' ,'VARCHAR(100)'))),',','.') AS NUMERIC(18,3))
				* CASE UPPER(ISNULL(COALESCE(NULLIF(LTRIM(RTRIM(s.n.value('(GEWEI)[1]','VARCHAR(10)'))),''), NULLIF(LTRIM(RTRIM(b.n.value('(GEWEI)[1]','VARCHAR(10)'))),'')), 'KG'))
					WHEN 'TO' THEN 1000.0 WHEN 'T' THEN 1000.0 WHEN 'G' THEN 0.001 WHEN 'GRM' THEN 0.001 ELSE 1.0
				  END,  --Net Weight (normalized to KG)
			TRY_CAST(REPLACE(LTRIM(RTRIM(s.n.value('(BRGEW)[1]' ,'VARCHAR(100)'))),',','.') AS NUMERIC(18,3))
				* CASE UPPER(ISNULL(COALESCE(NULLIF(LTRIM(RTRIM(s.n.value('(GEWEI)[1]','VARCHAR(10)'))),''), NULLIF(LTRIM(RTRIM(b.n.value('(GEWEI)[1]','VARCHAR(10)'))),'')), 'KG'))
					WHEN 'TO' THEN 1000.0 WHEN 'T' THEN 1000.0 WHEN 'G' THEN 0.001 WHEN 'GRM' THEN 0.001 ELSE 1.0
				  END,  --Gross Weight (normalized to KG)
			s.n.value('(GEWEI)[1]' ,'VARCHAR(100)'),  --WeightUnit
			s.n.value('(HIEVW)[1]' ,'VARCHAR(10)'), --BatchFlg
			COALESCE(
				NULLIF(LTRIM(RTRIM(s.n.value('(EAN11)[1]' ,'VARCHAR(50)'))),''),
				NULLIF(LTRIM(RTRIM(s.n.value('(YE1EDL24_GLABS/EAN11)[1]' ,'VARCHAR(50)'))),'')
			) --EAN
		FROM @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as b(n)
		CROSS APPLY b.n.nodes('E1EDL24') AS s(n)
		CROSS APPLY s.n.nodes('E1EDL41') AS z(n)
		WHERE z.n.value('(QUALI)[1]' ,'VARCHAR(100)')='002'

		INSERT INTO [dbo].[tblTransferTransportDeliveryItem]
				   (
				   [TransferID]
				   ,[TransportID]
				   ,[DeliveryNo]
				   ,[ItemNo]
				   ,[ItemCode]
				   ,[ItemName]
				   ,[OrderNo]
				   ,[Qty]
				   ,[QtyUnit]
				   ,[PalletQty]
				   ,[TaxCode]
				   ,[Comment]
				   ,[StockQty]
				   ,[NetWeight]
				   ,[GrossWeight]
				   ,[WeightUnit]
				   ,[BatchFlg]
				   ,[EAN])
		SELECT
			@TransferID, --TransferID
			@ID, --TransportNo
			b.n.value('(VBELN)[1]' ,'VARCHAR(100)'), --DeliveryNo
			s.n.value('(POSNR)[1]' ,'VARCHAR(100)'),  --ItemNo
			s.n.value('(MATNR)[1]' ,'VARCHAR(100)'),  --ItemCode
			ISNULL(s.n.value('(YE1EDL24_GLABS/MAKTX_HU)[1]' ,'NVARCHAR(300)'),s.n.value('(ARKTX)[1]' ,'NVARCHAR(300)')),  --ItemName
			ISNULL(s.n.value('(VGBEL)[1]' ,'VARCHAR(100)'),''),  --OrderNo
			s.n.value('(LFIMG)[1]' ,'VARCHAR(100)'),  --Qty
			ISNULL(s.n.value('(VRKME)[1]' ,'VARCHAR(100)'),'PCS'),  --QtyUnit
			s.n.value('(YE1EDL24_GLABS/LFIMG_PAL)[1]' ,'VARCHAR(100)'),  --PalletQty
			s.n.value('(E1EDL26/PSTYV)[1]' ,'VARCHAR(100)'),  --TaxCode
			ISNULL(NULLIF(LTRIM(RTRIM(s.n.value('(LICHN)[1]' ,'NVARCHAR(500)'))),''),LTRIM(RTRIM(s.n.value('(CHARG)[1]' ,'NVARCHAR(500)')))), --Comment AS Batch Number
			s.n.value('(YE1EDL24_GLABS/LABST_VRKME)[1]' ,'VARCHAR(100)'),  --StockQty
			TRY_CAST(REPLACE(LTRIM(RTRIM(s.n.value('(NTGEW)[1]' ,'VARCHAR(100)'))),',','.') AS NUMERIC(18,3))
				* CASE UPPER(ISNULL(COALESCE(NULLIF(LTRIM(RTRIM(s.n.value('(GEWEI)[1]','VARCHAR(10)'))),''), NULLIF(LTRIM(RTRIM(b.n.value('(GEWEI)[1]','VARCHAR(10)'))),'')), 'KG'))
					WHEN 'TO' THEN 1000.0 WHEN 'T' THEN 1000.0 WHEN 'G' THEN 0.001 WHEN 'GRM' THEN 0.001 ELSE 1.0
				  END,  --Net Weight (normalized to KG)
			TRY_CAST(REPLACE(LTRIM(RTRIM(s.n.value('(BRGEW)[1]' ,'VARCHAR(100)'))),',','.') AS NUMERIC(18,3))
				* CASE UPPER(ISNULL(COALESCE(NULLIF(LTRIM(RTRIM(s.n.value('(GEWEI)[1]','VARCHAR(10)'))),''), NULLIF(LTRIM(RTRIM(b.n.value('(GEWEI)[1]','VARCHAR(10)'))),'')), 'KG'))
					WHEN 'TO' THEN 1000.0 WHEN 'T' THEN 1000.0 WHEN 'G' THEN 0.001 WHEN 'GRM' THEN 0.001 ELSE 1.0
				  END,  --Gross Weight (normalized to KG)
			s.n.value('(GEWEI)[1]' ,'VARCHAR(100)'),  --WeightUnit
			s.n.value('(HIEVW)[1]' ,'VARCHAR(10)'), --BatchFlg
			COALESCE(
				NULLIF(LTRIM(RTRIM(s.n.value('(EAN11)[1]' ,'VARCHAR(50)'))),''),
				NULLIF(LTRIM(RTRIM(s.n.value('(YE1EDL24_GLABS/EAN11)[1]' ,'VARCHAR(50)'))),'')
			) --EAN
		from @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as b(n)
		CROSS APPLY b.n.nodes('E1EDL24') AS s(n)
		WHERE NOT EXISTS(SELECT * FROM @QS qs WHERE qs.DeliveryNo=b.n.value('(VBELN)[1]' ,'VARCHAR(100)') AND qs.Pos=s.n.value('(POSNR)[1]' ,'VARCHAR(100)'))
	
		-- Propagate EAN from header item (Qty = 0) or sibling sub-items before deleting Qty = 0 rows
		UPDATE it
		SET it.EAN = (
			SELECT TOP 1 it0.EAN
			FROM [dbo].[tblTransferTransportDeliveryItem] it0
			WHERE it0.TransferID = @TransferID
			  AND it0.DeliveryNo = it.DeliveryNo
			  AND it0.ItemCode = it.ItemCode
			  AND ISNULL(it0.EAN, '') <> ''
		)
		FROM [dbo].[tblTransferTransportDeliveryItem] it
		WHERE it.TransferID = @TransferID
		  AND ISNULL(it.EAN, '') = ''
		  AND EXISTS (
			SELECT 1
			FROM [dbo].[tblTransferTransportDeliveryItem] it0
			WHERE it0.TransferID = @TransferID
			  AND it0.DeliveryNo = it.DeliveryNo
			  AND it0.ItemCode = it.ItemCode
			  AND ISNULL(it0.EAN, '') <> ''
		  )

		-- Propagate BatchFlg = 'X' from header item (Qty = 0) or sibling sub-items before deleting Qty = 0 rows
		UPDATE it
		SET it.BatchFlg = 'X'
		FROM [dbo].[tblTransferTransportDeliveryItem] it
		WHERE it.TransferID = @TransferID
		  AND ISNULL(it.BatchFlg, '') <> 'X'
		  AND EXISTS (
			SELECT 1
			FROM [dbo].[tblTransferTransportDeliveryItem] it0
			WHERE it0.TransferID = @TransferID
			  AND it0.DeliveryNo = it.DeliveryNo
			  AND it0.ItemCode = it.ItemCode
			  AND (it0.BatchFlg = 'X' OR LTRIM(RTRIM(ISNULL(it0.Comment, ''))) <> '')
		  )

		--Delete where Qty = 0
		DELETE it
		FROM [dbo].[tblTransferTransportDeliveryItem] it
		WHERE it.TransferID=@TransferID AND it.Qty=0

		--DELETE Tax items, only Pal exchange / pallet items allowed (scoped to @TransferID)
		DELETE it
		FROM [dbo].[tblTransferTransportDeliveryItem] it
		WHERE it.TransferID = @TransferID
		  AND it.TaxCode = 'TAX'
		  AND it.ItemCode NOT IN (
			  '40000277', '40000278', '40000279', '40000280', '40000281',
			  '70000003', '70000004', '70000005', '70000006', '80000036', 'K00890000'
		  )
		  AND NOT EXISTS (
			  SELECT 1
			  FROM [dbo].[tblXrefExceptions] xe
			  WHERE xe.ExType IN ('PalletItemCode', 'TaxCode')
			    AND xe.ExValue = it.ItemCode
		  )

		--New TransportStage Logic
		DECLARE @Stage TABLE(
			[Direction] [bit] NULL,
			[StageNo] [varchar](10) NULL,
			[DeliveryNo] [varchar](100) NOT NULL,
			[AddressNo] [varchar](50) NOT NULL,
			[PartnerCode] [varchar](50) NOT NULL,
			[PartnerName] [nvarchar](300) NOT NULL,
			[PartnerCountry] [varchar](3) NULL,
			[PartnerCity] [nvarchar](150) NOT NULL,
			[PartnerAddress] [nvarchar](1000) NULL,
			[PartnerPhone] [varchar](100) NULL,
			[PartnerMail] [varchar](500) NULL,
			[PartnerZIP] [varchar](15) NULL)
		

		SELECT 'Stages comes'
		DECLARE @SiteCode VARCHAR(10)
		SELECT TOP 1 @SiteCode=tt.PlantCode FROM [dbo].[tblTransferTransport]  tt WHERE tt.TransferID=@TransferID

		SELECT @SiteCode AS SiteCode

		INSERT INTO @Stage
		SELECT 
				@InOut, --Direction
				s.n.value('(TSNUM)[1]' ,'VARCHAR(100)'),	--StageNo
				x.n.value('(VBELN)[1]' ,'VARCHAR(100)'),	--DeliveryNo
				ISNULL(z.n.value('(ADRNR)[1]' ,'VARCHAR(100)'),''), --AddressNo
				ISNULL(ISNULL(z.n.value('(KUNNR)[1]' ,'VARCHAR(100)'),z.n.value('(VSTEL)[1]' ,'VARCHAR(100)')),s.n.value('(E1EDT44/LIFNR)[1]' ,'VARCHAR(100)')), --PartnerCode
				z.n.value('(E1ADRM6/NAME1)[1]' ,'NVARCHAR(300)'), --PartnerName
				z.n.value('(E1ADRM6/COUNTRY1)[1]' ,'NVARCHAR(3)'), --PartnerCountry
				z.n.value('(E1ADRM6/CITY1)[1]' ,'NVARCHAR(150)'), --PartnerCity
				z.n.value('(E1ADRM6/STREET1)[1]' ,'NVARCHAR(150)'), --PartnerAddress
				z.n.value('(E1ADRM6/TELEPHONE1)[1]' ,'VARCHAR(100)'), --PartnerPhone
				z.n.value('(E1ADRM6/E_MAIL)[1]' ,'VARCHAR(500)'), --PartnerMail
				z.n.value('(E1ADRM6/POSTL_COD1)[1]' ,'VARCHAR(500)') --PartnerZIP
			from @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDK33') as s(n)
			CROSS APPLY s.n.nodes('E1EDT01') as x(n)
			CROSS APPLY s.n.nodes('E1EDT44') as z(n)
			
			SELECT * FROM @Stage
			
			INSERT INTO [dbo].[tblTransferTransportStage]
					   ([TransferID]
					   ,[StageNo]
					   ,[DeliveryNo]
					   ,[AddressNo]
					   ,[PartnerCodeFrom]
					   ,[PartnerNameFrom]
					   ,[PartnerCountryFrom]
					   ,[PartnerCityFrom]
					   ,[PartnerAddressFrom]
					   ,[PartnerPhoneFrom]
					   ,[PartnerMailFrom]
					   ,[PartnerZIPFrom]
					   ,[PartnerCodeTo]
					   ,[PartnerNameTo]
					   ,[PartnerCountryTo]
					   ,[PartnerCityTo]
					   ,[PartnerAddressTo]
					   ,[PartnerPhoneTo]
					   ,[PartnerMailTo]
					   ,[PartnerZIPTo])
				SELECT 
						@TransferID,
						st.StageNo,
						st.DeliveryNo,
						ISNULL((SELECT TOP 1 st2.AddressNo FROM @Stage st2 WHERE st2.StageNo=st.StageNo AND st2.DeliveryNo=st.DeliveryNo AND st2.AddressNo<>'' ORDER BY st2.Direction DESC),''),
						CASE @InOut WHEN 1 
						THEN (SELECT TOP 1 cp.WHCode FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerCode END,
						CASE @InOut WHEN 1 
						THEN (SELECT TOP 1 cp.WHName FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerName END,
						CASE @InOut WHEN 1 
						THEN (SELECT TOP 1 cp.WHCountry FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerCountry END,
						CASE @InOut WHEN 1 
						THEN (SELECT TOP 1 cp.WHCity FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerCity END,
						CASE @InOut WHEN 1 
						THEN (SELECT TOP 1 cp.WHAddress FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerAddress END,
						CASE @InOut WHEN 1 
						THEN (SELECT TOP 1 cp.WHPhone FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerPhone END,
						CASE @InOut WHEN 1 
						THEN (SELECT TOP 1 cp.WHMail FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerMail END,
						CASE @InOut WHEN 1 
						THEN (SELECT TOP 1 cp.WHZIP FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerZIP END,
						CASE @InOut WHEN 0 
						THEN (SELECT TOP 1 cp.WHCode FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerCode END,
						CASE @InOut WHEN 0 
						THEN (SELECT TOP 1 cp.WHName FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerName END,
						CASE @InOut WHEN 0 
						THEN (SELECT TOP 1 cp.WHCountry FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerCountry END,
						CASE @InOut WHEN 0 
						THEN (SELECT TOP 1 cp.WHCity FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerCity END,
						CASE @InOut WHEN 0 
						THEN (SELECT TOP 1 cp.WHAddress FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerAddress END,
						CASE @InOut WHEN 0 
						THEN (SELECT TOP 1 cp.WHPhone FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerPhone END,
						CASE @InOut WHEN 0 
						THEN (SELECT TOP 1 cp.WHMail FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerMail END,
						CASE @InOut WHEN 0 
						THEN (SELECT TOP 1 cp.WHZIP FROM tblClientParams cp WHERE SiteCode=@SiteCode) 
						ELSE PartnerZIP END
					FROM @Stage st

			-- Normalize inactive Cemix plant master data (e.g. G111/WG111, G112/WG112) on stage endpoints
			UPDATE ts
			SET ts.PartnerCodeFrom    = ISNULL(cp.WHCode, ts.PartnerCodeFrom),
				ts.PartnerNameFrom    = ISNULL(cp.WHName, ts.PartnerNameFrom),
				ts.PartnerCountryFrom = ISNULL(cp.WHCountry, ts.PartnerCountryFrom),
				ts.PartnerCityFrom    = ISNULL(cp.WHCity, ts.PartnerCityFrom),
				ts.PartnerAddressFrom = ISNULL(cp.WHAddress, ts.PartnerAddressFrom),
				ts.PartnerPhoneFrom   = ISNULL(cp.WHPhone, ts.PartnerPhoneFrom),
				ts.PartnerMailFrom    = ISNULL(cp.WHMail, ts.PartnerMailFrom),
				ts.PartnerZIPFrom     = ISNULL(cp.WHZIP, ts.PartnerZIPFrom)
			FROM [dbo].[tblTransferTransportStage] ts
			INNER JOIN [dbo].[tblClientParams] cp
				ON (cp.SiteCode = ts.PartnerCodeFrom OR cp.WHCode = ts.PartnerCodeFrom)
			   AND ISNULL(cp.ActiveFlg, 0) = 0
			WHERE ts.TransferID = @TransferID;

			UPDATE ts
			SET ts.PartnerCodeTo    = ISNULL(cp.WHCode, ts.PartnerCodeTo),
				ts.PartnerNameTo    = ISNULL(cp.WHName, ts.PartnerNameTo),
				ts.PartnerCountryTo = ISNULL(cp.WHCountry, ts.PartnerCountryTo),
				ts.PartnerCityTo    = ISNULL(cp.WHCity, ts.PartnerCityTo),
				ts.PartnerAddressTo = ISNULL(cp.WHAddress, ts.PartnerAddressTo),
				ts.PartnerPhoneTo   = ISNULL(cp.WHPhone, ts.PartnerPhoneTo),
				ts.PartnerMailTo    = ISNULL(cp.WHMail, ts.PartnerMailTo),
				ts.PartnerZIPTo     = ISNULL(cp.WHZIP, ts.PartnerZIPTo)
			FROM [dbo].[tblTransferTransportStage] ts
			INNER JOIN [dbo].[tblClientParams] cp
				ON (cp.SiteCode = ts.PartnerCodeTo OR cp.WHCode = ts.PartnerCodeTo)
			   AND ISNULL(cp.ActiveFlg, 0) = 0
			WHERE ts.TransferID = @TransferID;

			--Delivery Comment logic outbound logic
			INSERT INTO @Comments(DeliveryNo,TDID,Comment)
			SELECT 
				s.n.value('(VBELN)[1]', 'VARCHAR(100)') AS DeliveryNo,
				z.n.value('(TDID)[1]', 'VARCHAR(100)')  AS TDID,
				LTRIM(RTRIM(z.n.query('
					for $line in E1TXTP8/TDLINE/text()
					return concat($line, " ")
				').value('.', 'VARCHAR(MAX)'))) AS Comment
			FROM @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') AS s(n)
			CROSS APPLY s.n.nodes('E1TXTH8') AS z(n);

			--Update comment from multiple rows
			UPDATE ttd
			SET ttd.Comment=cc.Comment
			FROM tblTransferTransportDelivery ttd INNER JOIN @Comments cc ON cc.DeliveryNo=ttd.DeliveryNo AND ttd.TransferID=@TransferID

			UPDATE ts
			SET ts.SiteIDFrom=ISNULL(tc.SiteCode,tc2.SiteCode)
			FROm tblTransferTransportStage ts
			LEFT OUTER JOIN tblClientParams tc ON tc.SiteCode=ts.PartnerCodeFrom AND tc.ActiveFlg=1
			LEFT OUTER JOIN tblClientParams tc2 ON tc2.WHCode=ts.PartnerCodeFrom AND tc2.ActiveFlg=1
			WHERE ts.TransferID=@TransferID

			UPDATE ts
			SET ts.SiteIDTo=ISNULL(tc.SiteCode,tc2.SiteCode)
			FROm tblTransferTransportStage ts
			LEFT OUTER JOIN tblClientParams tc ON tc.SiteCode=ts.PartnerCodeTo AND tc.ActiveFlg=1
			LEFT OUTER JOIN tblClientParams tc2 ON tc2.WHCode=ts.PartnerCodeTo AND tc2.ActiveFlg=1
			WHERE ts.TransferID=@TransferID

			UPDATE tdd
			SET tdd.StageNo=st.StageNo, 
			tdd.SiteID=CASE WHEN  st.SiteIDFrom IS NOT NULL THEN st.SiteIDFrom WHEN   st.SiteIDFrom IS NULL THEN st.SiteIDTo END,
			tdd.Direction=CASE WHEN  st.SiteIDFrom IS NOT NULL THEN 1 WHEN  st.SiteIDFrom IS NULL THEN 0 END
			FROM [dbo].[tblTransferTransportDelivery] tdd 
			INNER JOIN [dbo].[tblTransferTransportStage] st ON st.DeliveryNo=tdd.DeliveryNo AND st.TransferID=tdd.TransferID
			WHERE tdd.TransferID=@TransferID 

			UPDATE tdd
			SET tdd.PartnerCode=st.PartnerCodeFrom, tdd.PartnerName=st.PartnerNameFrom, tdd.PartnerCountry=st.PartnerCountryFrom,
			tdd.PartnerCity=st.PartnerCityFrom, tdd.PartnerAddress=st.PartnerAddressFrom,tdd.PartnerZIP=st.PartnerZIPFrom,
			tdd.PartnerPhone=CASE WHEN @InOut=1 THEN st.PartnerPhoneFrom ELSE tdd.PartnerPhone END,
			tdd.PartnerMail=CASE WHEN @InOut=1 THEN st.PartnerMailFrom ELSE tdd.PartnerMail END,
			tdd.PartnerTaxID=CASE WHEN @InOut=1 THEN NULL ELSE tdd.PartnerTaxID END,
			tdd.ContactInfo=CASE WHEN @InOut=1 THEN NULL ELSE tdd.ContactInfo END
			FROM [dbo].[tblTransferTransportDelivery] tdd 
			INNER JOIN [dbo].[tblTransferTransportStage] st ON st.DeliveryNo=tdd.DeliveryNo AND st.TransferID=tdd.TransferID
			WHERE tdd.TransferID=@TransferID AND tdd.Direction=0

			UPDATE tdd
			SET tdd.PartnerCode=st.PartnerCodeTo, tdd.PartnerName=st.PartnerNameTo, tdd.PartnerCountry=st.PartnerCountryTo,
			tdd.PartnerCity=st.PartnerCityTo, tdd.PartnerAddress=st.PartnerAddressTo,tdd.PartnerZIP=st.PartnerZIPTo
			FROM [dbo].[tblTransferTransportDelivery] tdd 
			INNER JOIN [dbo].[tblTransferTransportStage] st ON st.DeliveryNo=tdd.DeliveryNo AND st.TransferID=tdd.TransferID
			WHERE tdd.TransferID=@TransferID AND tdd.Direction=1

			-- Site-to-Partner Transformation: if shipping PlantCode is an inactive Cemix site (e.g. G111/G112)
			-- and deliveries target an active GLABs site (e.g. H311..H315), reassign PlantCode to the active site
			IF EXISTS (
				SELECT 1
				FROM [dbo].[tblClientParams] cp
				WHERE cp.SiteCode = @SiteCode
				  AND ISNULL(cp.ActiveFlg, 0) = 0
			)
			BEGIN
				DECLARE @TargetActiveSite VARCHAR(10);
				SELECT TOP 1 @TargetActiveSite = tdd.SiteID
				FROM [dbo].[tblTransferTransportDelivery] tdd
				WHERE tdd.TransferID = @TransferID
				  AND tdd.SiteID IS NOT NULL
				ORDER BY tdd.id ASC;

				IF @TargetActiveSite IS NOT NULL
				BEGIN
					UPDATE tt
					SET tt.PlantName = CASE WHEN ISNULL(tt.PlantName, '') = '' THEN tt.PlantCode ELSE tt.PlantName END,
						tt.PlantCode = @TargetActiveSite
					FROM [dbo].[tblTransferTransport] tt
					WHERE tt.TransferID = @TransferID;

					SET @SiteCode = @TargetActiveSite;
				END
			END

			--Define Organizer
			DECLARE @SelfOrganized BIT

			SELECT @SelfOrganized=	[dbo].[fnGetShipmentOrganizer](ttt.ShipmentType) FROM tblTransferTransport ttt WHERE TransferID=@TransferID

			IF(@SelfOrganized=0)
			BEGIN
				UPDATE tt
				SET OrganizerCode=ISNULL(ttd.OrganizerCode,tt.CarrierCode), tt.OrganizerAddress=ISNULL(ttd.OrganizerAddress,tt.CarrierAddress), tt.OrganizerCity=ISNULL(ttd.OrganizerCity, tt.CarrierCity),tt.OrganizerCountryCode=ISNULL(ttd.OrganizerCountryCode,tt.CountryCode),
				tt.OrganizerMail=ISNULL(ttd.OrganizerMail,tt.CarrierMail),	tt.OrganizerName=ISNULL(ttd.OrganizerName,tt.CarrierName), tt.OrganizerPhone=ISNULL(ttd.OrganizerPhone,tt.CarrierPhone), tt.OrganizerZIP=ISNULL(ttd.OrganizerZIP,tt.CarrierZIP),tt.OrganizerTaxID=ISNULL(ttd.OrganizerTaxID,tt.CarrierTaxID)
				FROM [dbo].[tblTransferTransport] tt
				INNER JOIN [dbo].[tblTransferTransportDelivery] ttd ON ttd.TransportID=tt.id
				WHERE ttd.id=(SELECT MIN(ttd2.id) FROM [dbo].[tblTransferTransportDelivery] ttd2 WHERE ttd2.TransferID=@TransferID)
				AND tt.TransferID=@TransferID
			END
		
		--TURN ON 'LHU01' AND 'LRO01' FOR S4 START
		UPDATE tdd
		SET tdd.StageNo=st.StageNo, tdd.PartnerCode=CASE WHEN tdd.PartnerCode IN('CLHU01','CLRO01') THEN st.AddressNo ELSE tdd.PartnerCode END
		FROM [dbo].[tblTransferTransportDelivery] tdd 
		INNER JOIN [dbo].[tblTransferTransportStage] st ON st.DeliveryNo=tdd.DeliveryNo AND st.TransferID=tdd.TransferID
		WHERE tdd.TransferID=@TransferID
		--TURN ON 'LHU01' AND 'LRO01' FOR S4 END

		UPDATE tblTransferIn
		SET FileType=1, LoadFlg=1
		WHERE id=@TransferID
	END

	SET @Msg='Success'
	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg,TransportNo,ProcessID,TransferIn)
	SELECT 'spLoadSAPFilevS4','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,1,@TransportNo,1,@TransferID
	
	SET @SuccessFlg=1
END
END TRY
BEGIN CATCH
	UPDATE tblTransferIn
	SET LoadFlg=0
	WHERE id=@TransferID

	SELECT ERROR_NUMBER() AS ErrorNumber,
    ERROR_SEVERITY() AS ErrorSeverity,
    ERROR_STATE() AS ErrorState,
    ERROR_PROCEDURE() AS ErrorProcedure,
    ERROR_LINE() AS ErrorLine,
    ERROR_MESSAGE() AS ErrorMessage;
	SELECT @Msg=ERROR_MESSAGE()
	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg,TransportNo,ProcessID,TransferIn)
	SELECT 'spLoadSAPFilevS4','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,@TransportNo,1,@TransferID

	SET @SuccessFlg=0
END CATCH
END
GO

PRINT 'Step 3.2: Deploying spLoadTransportToMWv234 (v1.14)...';
GO

/****** Object:  StoredProcedure [dbo].[spLoadTransportToMWv234]    Script Date: 2026. 11. 12. ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE OR ALTER PROCEDURE [dbo].[spLoadTransportToMWv234](
	@TransferID INT,
	@SuccessFlg BIT OUT
)
/*
Version 1.14

1.01	:		Changed by Daniel Bakos, add SAPTemplateID to tblShipment on 2023/02/19
1.02	:		Changed by Daniel Bakos, add PalletGrouping logic on 2023/12/12
1.03	:		Changed by Daniel Bakos, to fix PalletGrouping logic not use TOP 1 on 2024/02/23
1.04	:		Changed by Daniel Bakos, fix merge transport addition, if transport is not loaded tt GLABs yet on 2025/02/09
1.05	:		Changed by Daniel Bakos, same itemno but different item code fix yet on 2025/03/25
1.06	:		Changed by Daniel Bakos, new version of pallet grouping logic 2025/05/16
1.07	:		Changed by Daniel Bakos, intercompany unload sap write back logic implementation 2026/01/14
1.08	:		Changed by Daniel Bakos, add BatchNo 2026/04/28
1.09	:		Changed by Daniel Bakos, change intercompany shipment rule logic on 2026/05/05
1.10	:		Changed by Antigravity AI, aggregate items by DeliveryNo and ItemCode, reuse existing ItemNo on update or generate synthetic stepped ItemNo for new items, update pallet code to 80000036 on 2026/10/15
1.11	:		Changed by Antigravity AI, support all 10 S/4HANA pallet item codes in @PalletLogic and properly sum pallet quantities/weights per ItemCode across return delivery notes on 2026/11/02
1.12	:		Changed by Antigravity AI, always sync tblCargo.StageNo when SAP renumbers route stages on modified IDOCs and use ISNULL-safe comparisons in tblCargo update on 2026/11/04
1.13	:		Changed by Antigravity AI, HU <-> HR cross-border intercompany Site-to-Partner Transformation (single Hungarian GLABs station with "Gyárközi" rule, Status 9 only SAP writeback on HR -> HU) on 2026/11/12
1.14	:		Changed by Antigravity AI, persist EAN on tblCargoItem and BuyerName / BuyerAddress (AG Sold-To) on tblCargo for Packing List PDF generation on 2026/11/17
*/
AS
BEGIN

DECLARE @Msg NVARCHAR(MAX), @SourceFlg BIT, @TransportNo VARCHAR(30), @InterCompanyCnt INT, @TotalCemixSitesCnt INT
SET @SourceFlg=NULL

IF EXISTS(SELECT * FROM [dbo].[tblTransferTransport] ttd 
	WHERE ttd.TransferID=@TransferID)
BEGIN
	SET @SourceFlg=1
END
ELSE
BEGIN 
	IF EXISTS(SELECT * FROM [dbo].[tblTransferTransportArchive] ttd 
	WHERE ttd.TransferID=@TransferID)
	BEGIN
		SET @SourceFlg=0
	END
END

IF(@SourceFlg IS NULL)
BEGIN
	SET @SuccessFlg=0
	RETURN;
END

BEGIN TRY
 --Define Intercompany logic
DECLARE @Intercompany TABLE(
	PartnerCode VARCHAR(50),
	SiteCode VARCHAR(10),
	ActiveFlg BIT
)
IF(@SourceFlg=1)
BEGIN
	INSERT INTO @Intercompany(PartnerCode)
	SELECT ts.PartnerCodeFrom FROM tblTransferTransportStage ts
	WHERE ts.TransferID=@TransferID
	UNION
	SELECT ts.PartnerCodeTo FROM tblTransferTransportStage ts
	WHERE ts.TransferID=@TransferID
END
ELSE
BEGIN
	INSERT INTO @Intercompany(PartnerCode)
	SELECT ts.PartnerCodeFrom FROM tblTransferTransportStageArchive ts
	WHERE ts.TransferID=@TransferID
	UNION
	SELECT ts.PartnerCodeTo FROM tblTransferTransportStageArchive ts
	WHERE ts.TransferID=@TransferID
END


UPDATE s
SET s.SiteCode=cp.SiteCode,
	s.ActiveFlg=ISNULL(cp.ActiveFlg, 0)
FROM @Intercompany s INNER JOIN tblClientParams cp
ON s.PartnerCode=cp.SiteCode

UPDATE s
SET s.SiteCode=cp.SiteCode,
	s.ActiveFlg=ISNULL(cp.ActiveFlg, 0)
FROM @Intercompany s INNER JOIN tblClientParams cp
ON s.PartnerCode=cp.WHCode
WHERE s.SiteCode IS NULL

-- @InterCompanyCnt = active GLABs sites (2 for HU->HU, 1 for HU<->HR)
-- @TotalCemixSitesCnt = all Cemix plants incl. inactive CRO sites (2 for HU->HU and HU<->HR, 1 otherwise)
SELECT 
	@InterCompanyCnt = COUNT(DISTINCT CASE WHEN ActiveFlg = 1 THEN SiteCode END),
	@TotalCemixSitesCnt = COUNT(DISTINCT SiteCode)
FROM @Intercompany

DECLARE @tblTransport TABLE(
	[TransportNo] [varchar](100) NOT NULL,
	[GLABsID] [varchar](50) NULL,
	[CarrierID] [varchar](50) NULL,
	[SelfOrganized] [bit] NULL,
	[SiteCode] [varchar](10) NULL,
	[LicensePlate1] [varchar](20) NULL,
	[LicensePlate2] [varchar](20) NULL,
	[DelegateFlg] [bit] NULL,
	[DriverName] [nvarchar](200) NULL,
	[DriverPhone] [varchar](60) NULL,
	[OrganizerID] [varchar](50) NULL,
	[MergeTransportNo] [varchar](100) NULL

)
	IF(@SourceFlg=1)
	BEGIN
		INSERT INTO @tblTransport(
				[TransportNo],
				[CarrierID], 
				[SelfOrganized],
				[SiteCode],
				[LicensePlate1],
				[LicensePlate2],
				[DelegateFlg],
				[DriverName],
				[DriverPhone],
				[OrganizerID],
				[MergeTransportNo]
		)
		SELECT 
				ttd.TransportNo, --TransportNo
				[dbo].[fnGetCarrierCode](ttd.CarrierCode,ttd.PlantCode), --CarrierID
				[dbo].[fnGetShipmentOrganizer](ttd.ShipmentType),  --SelfOrganized
				ttd.PlantCode, --SiteCode
				[dbo].[fnCleanLicensePlate](ttd.LicensePlate1),
				[dbo].[fnCleanLicensePlate](ttd.LicensePlate2),
				NULL, --DelegateFlg
				ttd.DriverName, --DriverName
				ttd.DriverPhone, --DriverPhone
				[dbo].[fnGetCarrierCode](ttd.OrganizerCode,ttd.PlantCode), --OrganizerID
				ttd.TransportNo2 --MergeTransportNo
		FROM [dbo].[tblTransferTransport] ttd 
		WHERE ttd.TransferID=@TransferID
	END
	ELSE
	BEGIN
			INSERT INTO @tblTransport(
			[TransportNo],
			[CarrierID], 
			[SelfOrganized],
			[SiteCode],
			[LicensePlate1],
			[LicensePlate2],
			[DelegateFlg],
			[DriverPhone],
			[OrganizerID],
			[MergeTransportNo]
			)
			SELECT 
				ttd.TransportNo, --TransportNo
				[dbo].[fnGetCarrierCode](ttd.CarrierCode,ttd.PlantCode), --CarrierID
				[dbo].[fnGetShipmentOrganizer](ttd.ShipmentType),  --SelfOrganized
				ttd.PlantCode, --SiteCode
				[dbo].[fnCleanLicensePlate](ttd.LicensePlate1),
				[dbo].[fnCleanLicensePlate](ttd.LicensePlate2),
				NULL, --DelegateFlg
				NULL, --DriverPhone
				[dbo].[fnGetCarrierCode](ttd.OrganizerCode,ttd.PlantCode), --OrganizerID
				ttd.TransportNo2 --MergeTransportNo
			FROM [dbo].[tblTransferTransportArchive] ttd 
			WHERE ttd.TransferID=@TransferID
	END
	--Load to table variable
	DECLARE @tblShipment TABLE(
	[TransportID] [varchar](100) NOT NULL,
	[Priority] [varchar](50) NULL,
	[ShipmentRule] [varchar] (50) NULL,  --Needs for included
	[PickupDate] [varchar] (20) NULL,
	[SiteCode] [varchar] (10) NULL,
	[SAPTemplateID] [int] NULL
	) 

	DECLARE @Sites TABLE(
		SiteCode VARCHAR(10) 
	)
	IF(@SourceFlg=1)
	BEGIN
		INSERT INTO @Sites
		SELECT 
			DISTINCT ttd.SiteID	
		FROM [dbo].[tblTransferTransportDelivery] ttd 
			WHERE ttd.TransferID=@TransferID
		UNION
		SELECT 
			ISNULL(tc.SiteCode,tc2.SiteCode)
		FROm [dbo].[tblTransferTransportDelivery] ttd 
		LEFT OUTER JOIN tblClientParams tc ON tc.SiteCode=ttd.PartnerCode AND tc.ActiveFlg=1
		LEFT OUTER JOIN tblClientParams tc2 ON tc2.WHCode=ttd.PartnerCode AND  tc2.ActiveFlg=1
			WHERE ttd.TransferID=@TransferID

		INSERT INTO @tblShipment(
			TransportID,
			Priority,
			ShipmentRule,
			PickupDate,
			SiteCode,
			SAPTemplateID
		)
		SELECT 
			ttt.TransportNo,
			[dbo].[fnGetServiceLevel](ttt.[Priority],ss.SiteCode),
			CASE WHEN @TotalCemixSitesCnt>1 THEN [dbo].[fnGetIntercompanyShipmentRule](ttt.ShipmentType,ss.SiteCode) ELSE [dbo].[fnGetShipmentRule](ttt.ShipmentType,ss.SiteCode) END,
			ISNULL([dbo].[fnGetLatestPickupDate](@TransferID,ss.SiteCode), CASE WHEN ttt.PlantCode = ss.SiteCode THEN [dbo].[fnConvertToDatetime](ttt.TransportDate) END),
			ss.SiteCode,
			CASE WHEN @InterCompanyCnt>1 AND ttt.[PlantCode]= ss.SiteCode THEN [dbo].[fnGetSAPTemplateID](ttt.ShipmentType,ss.SiteCode)
				 WHEN @InterCompanyCnt>1 AND ttt.[PlantCode]<> ss.SiteCode THEN (SELECT sst.id FROM [dbo].[tblShipmentStatusTemplate] sst WHERE sst.InterCompanyUnloadFlg=1)
				 WHEN EXISTS (
					SELECT 1
					FROM [dbo].[tblTransferTransportStage] stg
					INNER JOIN [dbo].[tblClientParams] cp_in
						ON (cp_in.SiteCode = stg.PartnerCodeFrom OR cp_in.WHCode = stg.PartnerCodeFrom)
					   AND ISNULL(cp_in.ActiveFlg, 0) = 0
					WHERE stg.TransferID = @TransferID
					  AND stg.SiteIDTo = ss.SiteCode
				 ) THEN (SELECT sst.id FROM [dbo].[tblShipmentStatusTemplate] sst WHERE sst.InterCompanyUnloadFlg=1)
				 ELSE [dbo].[fnGetSAPTemplateID](ttt.ShipmentType,ss.SiteCode)
				 END
		FROM tblTransferTransport ttt 
		CROSS APPLY @Sites ss
		WHERE ttt.TransferID=@TransferID AND ss.SiteCode IS NOT NULL
	END
	ELSE
	BEGIN
		INSERT INTO @Sites
		SELECT 
			DISTINCT ttd.SiteID	
		FROM [dbo].[tblTransferTransportDeliveryArchive] ttd 
			WHERE ttd.TransferID=@TransferID
		UNION
		SELECT 
			ISNULL(tc.SiteCode,tc2.SiteCode)
		FROm [dbo].[tblTransferTransportDeliveryArchive] ttd 
		LEFT OUTER JOIN tblClientParams tc ON tc.SiteCode=ttd.PartnerCode AND tc.ActiveFlg=1
		LEFT OUTER JOIN tblClientParams tc2 ON tc2.WHCode=ttd.PartnerCode AND  tc2.ActiveFlg=1
			WHERE ttd.TransferID=@TransferID

		INSERT INTO @tblShipment(
			TransportID,
			Priority,
			ShipmentRule,
			PickupDate,
			SiteCode,
			SAPTemplateID
		)		
		SELECT 
			ttt.TransportNo,
			[dbo].[fnGetServiceLevel](ttt.[Priority],ss.SiteCode),
			CASE WHEN @TotalCemixSitesCnt>1 THEN [dbo].[fnGetIntercompanyShipmentRule](ttt.ShipmentType,ss.SiteCode) ELSE [dbo].[fnGetShipmentRule](ttt.ShipmentType,ss.SiteCode) END,
			ISNULL([dbo].[fnGetLatestPickupDate](@TransferID,ss.SiteCode), CASE WHEN ttt.PlantCode = ss.SiteCode THEN [dbo].[fnConvertToDatetime](ttt.TransportDate) END),
			ss.SiteCode,
			CASE WHEN @InterCompanyCnt>1 AND ttt.[PlantCode]= ss.SiteCode THEN [dbo].[fnGetSAPTemplateID](ttt.ShipmentType,ss.SiteCode)
				 WHEN @InterCompanyCnt>1 AND ttt.[PlantCode]<> ss.SiteCode THEN (SELECT sst.id FROM [dbo].[tblShipmentStatusTemplate] sst WHERE sst.InterCompanyUnloadFlg=1)
				 WHEN EXISTS (
					SELECT 1
					FROM [dbo].[tblTransferTransportStageArchive] stg
					INNER JOIN [dbo].[tblClientParams] cp_in
						ON (cp_in.SiteCode = stg.PartnerCodeFrom OR cp_in.WHCode = stg.PartnerCodeFrom)
					   AND ISNULL(cp_in.ActiveFlg, 0) = 0
					WHERE stg.TransferID = @TransferID
					  AND stg.SiteIDTo = ss.SiteCode
				 ) THEN (SELECT sst.id FROM [dbo].[tblShipmentStatusTemplate] sst WHERE sst.InterCompanyUnloadFlg=1)
				 ELSE [dbo].[fnGetSAPTemplateID](ttt.ShipmentType,ss.SiteCode)
				 END
		FROM tblTransferTransportArchive ttt 
		CROSS APPLY @Sites ss
		WHERE ttt.TransferID=@TransferID AND ss.SiteCode IS NOT NULL
	END

	DECLARE @tblCargo TABLE(
		[DeliveryNo] [varchar](100) NOT NULL,
		[Weight] [numeric](12,2) NOT NULL,
		[Colli] [smallint] NOT NULL,
		[Comment] [nvarchar](500) NULL,
		[DeliveryDate] [varchar](20),
		[PickupDate] [varchar](20),
		[SourceSideCode] [varchar](15),
		[SourcePartnerID] [varchar](50),
		[DestinationSideCode] [varchar](15),
		[DestinationPartnerID] [varchar](50),
		[ContactInfo] [nvarchar](300) NULL,
		[ContactPhone] [varchar](500) NULL,
		[Direction] [bit] NULL,
		[StageNo] [nvarchar](300) NULL,
		[BuyerName] [nvarchar](300) NULL,
		[BuyerAddress] [nvarchar](500) NULL
	)

	IF(@SourceFlg=1)
	BEGIN
		INSERT INTO @tblCargo(
			[DeliveryNo],
			[Weight],
			[Colli],
			[Comment],
			[DeliveryDate],
			[PickupDate],
			[SourceSideCode],
			[SourcePartnerID],
			[DestinationSideCode],
			[DestinationPartnerID],
			[ContactInfo],
			[ContactPhone],
			[Direction],
			[StageNo],
			[BuyerName],
			[BuyerAddress]
		)
		SELECT
			ttd.DeliveryNo,
			ttd.Weight,
			0, --Calculate later on
			ttd.Comment,
			[dbo].[fnConvertToDate](ttd.DeliveryDate),
			[dbo].[fnConvertToDatetime](ttd.PickupDate),
			CASE ttd.Direction WHEN 1 THEN ttd.SiteID ELSE [dbo].[fnGetSiteCode](ttd.PartnerCode) END,
			CASE ttd.Direction WHEN 1 THEN ISNULL([dbo].[fnGetSiteID](ttd.SiteID), [dbo].[fnGetSiteID](tt.PlantCode)) ELSE [dbo].[fnGetPartnerCode](ttd.PartnerCode,ttd.SiteID) END,
			CASE ttd.Direction WHEN 0 THEN ttd.SiteID ELSE [dbo].[fnGetSiteCode](ttd.PartnerCode) END,
			CASE ttd.Direction WHEN 0 THEN ISNULL([dbo].[fnGetSiteID](ttd.SiteID), [dbo].[fnGetSiteID](tt.PlantCode)) ELSE [dbo].[fnGetPartnerCode](ttd.PartnerCode,ttd.SiteID) END,
			ttd.ContactInfo,
			ttd.PartnerPhone,
			ttd.Direction,
			ttd.StageNo,
			ISNULL(NULLIF(LTRIM(RTRIM(ttd.OrganizerName)),''), ttd.PartnerName),
			LEFT(LTRIM(RTRIM(
				CASE WHEN NULLIF(LTRIM(RTRIM(ttd.OrganizerName)),'') IS NOT NULL
					 THEN ISNULL(ttd.OrganizerZIP + ' ', '') + ISNULL(ttd.OrganizerCity + ', ', '') + ISNULL(ttd.OrganizerAddress, '')
					 ELSE ISNULL(ttd.PartnerZIP + ' ', '') + ISNULL(ttd.PartnerCity + ', ', '') + ISNULL(ttd.PartnerAddress, '')
				END
			)), 500)
		FROM tblTransferTransportDelivery ttd 
		INNER JOIN tblTransferTransport tt ON tt.TransferID=ttd.TransferID
		WHERE ttd.TransferID=@TransferID
	END
	ELSE 
	BEGIN
		INSERT INTO @tblCargo(
			[DeliveryNo],
			[Weight],
			[Colli],
			[Comment],
			[DeliveryDate],
			[PickupDate],
			[SourceSideCode],
			[SourcePartnerID],
			[DestinationSideCode],
			[DestinationPartnerID],
			[ContactInfo],
			[ContactPhone],
			[Direction],
			[StageNo],
			[BuyerName],
			[BuyerAddress]
		)
		SELECT
			ttd.DeliveryNo,
			ttd.Weight,
			0, --Calculate later on
			ttd.Comment,
			[dbo].[fnConvertToDate](ttd.DeliveryDate),
			[dbo].[fnConvertToDatetime](ttd.PickupDate),
			CASE ttd.Direction WHEN 1 THEN ttd.SiteID ELSE [dbo].[fnGetSiteCode](ttd.PartnerCode) END,
			CASE ttd.Direction WHEN 1 THEN ISNULL([dbo].[fnGetSiteID](ttd.SiteID), [dbo].[fnGetSiteID](tt.PlantCode)) ELSE [dbo].[fnGetPartnerCode](ttd.PartnerCode,ttd.SiteID) END,
			CASE ttd.Direction WHEN 0 THEN ttd.SiteID ELSE [dbo].[fnGetSiteCode](ttd.PartnerCode) END,
			CASE ttd.Direction WHEN 0 THEN ISNULL([dbo].[fnGetSiteID](ttd.SiteID), [dbo].[fnGetSiteID](tt.PlantCode)) ELSE [dbo].[fnGetPartnerCode](ttd.PartnerCode,ttd.SiteID) END,
			ttd.ContactInfo,
			ttd.PartnerPhone,
			ttd.Direction,
			ttd.StageNo,
			ISNULL(NULLIF(LTRIM(RTRIM(ttd.OrganizerName)),''), ttd.PartnerName),
			LEFT(LTRIM(RTRIM(
				CASE WHEN NULLIF(LTRIM(RTRIM(ttd.OrganizerName)),'') IS NOT NULL
					 THEN ISNULL(ttd.OrganizerZIP + ' ', '') + ISNULL(ttd.OrganizerCity + ', ', '') + ISNULL(ttd.OrganizerAddress, '')
					 ELSE ISNULL(ttd.PartnerZIP + ' ', '') + ISNULL(ttd.PartnerCity + ', ', '') + ISNULL(ttd.PartnerAddress, '')
				END
			)), 500)
		FROM tblTransferTransportDeliveryArchive ttd 
		INNER JOIN tblTransferTransportArchive tt ON tt.TransferID=ttd.TransferID
		WHERE ttd.TransferID=@TransferID
	END

	--Just because of Pallet logic
	UPDATE @tblCargo
	SET DestinationSideCode=CASE Direction WHEN 0 THEN DestinationSideCode ELSE NULL END,
	SourceSideCode=CASE Direction WHEN 1 THEN SourceSideCode ELSE NULL END
	WHERE SourceSideCode=DestinationSideCode


	DECLARE @TransportID VARCHAR(50)
	SELECT TOP 1 @TransportID = TransportNo FROM @tblTransport

	-- Deduplicate existing tblCargoItem records if any duplicates exist for this transport
	;WITH Dups AS (
		SELECT 
			id, DeliveryNo, ItemCode, ItemNo, SourceGLABsID, SourceStatus, DestinationGLABsID, DestinationStatus,
			ROW_NUMBER() OVER(
				PARTITION BY DeliveryNo, ItemCode 
				ORDER BY 
					CASE WHEN SourceGLABsID IS NOT NULL OR DestinationGLABsID IS NOT NULL THEN 0 ELSE 1 END,
					CASE WHEN ISNULL(SourceStatus, 0) NOT IN (-1, 3) AND ISNULL(DestinationStatus, 0) NOT IN (-1, 3) THEN 0 ELSE 1 END,
					id ASC
			) AS rn
		FROM tblCargoItem
		WHERE TransportID = @TransportID
	)
	DELETE FROM tblCargoItem
	WHERE id IN (
		SELECT id FROM Dups WHERE rn > 1 AND SourceGLABsID IS NULL AND DestinationGLABsID IS NULL
	);

	;WITH Dups AS (
		SELECT 
			id, DeliveryNo, ItemCode, ItemNo, SourceGLABsID, SourceStatus, DestinationGLABsID, DestinationStatus,
			ROW_NUMBER() OVER(
				PARTITION BY DeliveryNo, ItemCode 
				ORDER BY 
					CASE WHEN SourceGLABsID IS NOT NULL OR DestinationGLABsID IS NOT NULL THEN 0 ELSE 1 END,
					CASE WHEN ISNULL(SourceStatus, 0) NOT IN (-1, 3) AND ISNULL(DestinationStatus, 0) NOT IN (-1, 3) THEN 0 ELSE 1 END,
					id ASC
			) AS rn
		FROM tblCargoItem
		WHERE TransportID = @TransportID
	)
	UPDATE tci
	SET tci.SourceStatus = -1, tci.DestinationStatus = -1
	FROM tblCargoItem tci
	INNER JOIN Dups d ON d.id = tci.id
	WHERE d.rn > 1
	  AND (tci.SourceGLABsID IS NOT NULL OR tci.DestinationGLABsID IS NOT NULL)
	  AND ISNULL(tci.SourceStatus, 0) NOT IN (-1, 3)
	  AND ISNULL(tci.DestinationStatus, 0) NOT IN (-1, 3);

	DECLARE @tblCargoItem TABLE(
		[DeliveryNo] [varchar](100) NOT NULL,
		[ItemNo] [varchar](10) NOT NULL,
		[ItemCode] [nvarchar](50) NOT NULL,
		[ItemName] [nvarchar](300) NOT NULL,
		[OrderNo] [varchar](100) NOT NULL,
		[Qty] [numeric](9,3) NOT NULL,
		[QtyUnit] [varchar](10) NOT NULL,
		[QtyUnitID] [varchar](50) NOT NULL,
		[PalletQty] [numeric](9,3) NULL,
		[PickingFlg] [bit] NULL,
		[Comment] [nvarchar](500)  NULL,
		[StockQty] [numeric](9,3) NULL,
		[NetWeight] [numeric](12,3) NULL,
		[GrossWeight] [numeric](12,3) NULL,
		[CopyFlg] [bit] NULL,
		[BatchFlg] [bit] NULL,
		[EAN] [varchar](50) NULL
	)

	DECLARE @tblCargoItemCopy TABLE(
		[DeliveryNo] [varchar](100) NOT NULL,
		[OldDeliveryNo] [varchar](100) NOT NULL,
		[ItemNo] [varchar](10) NOT NULL,
		[ItemCode] [nvarchar](50) NOT NULL,
		[ItemName] [nvarchar](300) NOT NULL,
		[OrderNo] [varchar](100) NOT NULL,
		[Qty] [numeric](9,3) NOT NULL,
		[QtyUnit] [varchar](10) NOT NULL,
		[QtyUnitID] [varchar](50) NOT NULL,
		[PalletQty] [numeric](9,3) NULL,
		[PickingFlg] [bit] NULL,
		[Comment] [nvarchar](500)  NULL,
		[StockQty] [numeric](9,3) NULL,
		[NetWeight] [numeric](12,3) NULL,
		[GrossWeight] [numeric](12,3) NULL,
		[CopyFlg] [bit] NULL,
		[BatchFlg] [bit] NULL,
		[EAN] [varchar](50) NULL
	)

	DECLARE @AggregatedDeliveryItems TABLE (
		[DeliveryNo] [varchar](100) NOT NULL,
		[ItemCode] [nvarchar](50) NOT NULL,
		[ItemName] [nvarchar](300) NOT NULL,
		[OrderNo] [varchar](100) NOT NULL,
		[Qty] [numeric](9,3) NOT NULL,
		[QtyUnit] [varchar](10) NOT NULL,
		[PalletQty] [numeric](9,3) NULL,
		[StockQty] [numeric](9,3) NULL,
		[NetWeight] [numeric](12,3) NULL,
		[GrossWeight] [numeric](12,3) NULL,
		[BatchFlg] [bit] NULL,
		[Comment] [nvarchar](500) NULL,
		[MinItemNo] [varchar](10) NULL,
		[EAN] [varchar](50) NULL
	)

	IF(@SourceFlg=1)
	BEGIN
		INSERT INTO @AggregatedDeliveryItems (
			DeliveryNo, ItemCode, ItemName, OrderNo, Qty, QtyUnit,
			PalletQty, StockQty, NetWeight, GrossWeight, BatchFlg, Comment, MinItemNo, EAN
		)
		SELECT 
			tdi.DeliveryNo,
			tdi.ItemCode,
			MAX(tdi.ItemName),
			MIN(tdi.OrderNo),
			SUM(tdi.Qty),
			MAX(tdi.QtyUnit),
			MAX(ISNULL(tdi.PalletQty, tdi.Qty)),
			MAX(ISNULL(tdi.StockQty, 0)),
			SUM(ISNULL(tdi.NetWeight, 0)),
			SUM(ISNULL(tdi.GrossWeight, 0)),
			MAX(CASE WHEN tdi.BatchFlg = 'X' OR LTRIM(RTRIM(ISNULL(tdi.Comment, ''))) <> '' THEN 1 ELSE 0 END),
			CASE 
				WHEN MAX(CASE WHEN tdi.BatchFlg = 'X' OR LTRIM(RTRIM(ISNULL(tdi.Comment, ''))) <> '' THEN 1 ELSE 0 END) = 1 THEN
					ISNULL(
						STUFF((
							SELECT ', ' + b.BatchName + '(' + FORMAT(b.BatchQty, '0.###') + ')'
							FROM (
								SELECT 
									CASE 
										WHEN LTRIM(RTRIM(ISNULL(c.Comment, ''))) = '' THEN 'No Batch'
										ELSE LTRIM(RTRIM(c.Comment))
									END AS BatchName,
									SUM(c.Qty) AS BatchQty,
									CASE WHEN LTRIM(RTRIM(ISNULL(c.Comment, ''))) = '' THEN 1 ELSE 0 END AS IsNoBatch,
									MIN(c.ItemNo) AS MinSubItemNo
								FROM tblTransferTransportDeliveryItem c
								WHERE c.TransferID = @TransferID 
								  AND c.DeliveryNo = tdi.DeliveryNo 
								  AND c.ItemCode = tdi.ItemCode 
								  AND c.Qty > 0
								GROUP BY 
									CASE 
										WHEN LTRIM(RTRIM(ISNULL(c.Comment, ''))) = '' THEN 'No Batch'
										ELSE LTRIM(RTRIM(c.Comment))
									END,
									CASE WHEN LTRIM(RTRIM(ISNULL(c.Comment, ''))) = '' THEN 1 ELSE 0 END
							) b
							ORDER BY b.IsNoBatch ASC, b.MinSubItemNo ASC
							FOR XML PATH(''), TYPE
						).value('.', 'NVARCHAR(MAX)'), 1, 2, ''),
						''
					)
				ELSE ''
			END,
			MIN(tdi.ItemNo),
			MAX(NULLIF(LTRIM(RTRIM(tdi.EAN)), ''))
		FROM tblTransferTransportDeliveryItem tdi
		WHERE tdi.TransferID = @TransferID
		  AND tdi.Qty > 0
		GROUP BY tdi.DeliveryNo, tdi.ItemCode
	END
	ELSE
	BEGIN
		INSERT INTO @AggregatedDeliveryItems (
			DeliveryNo, ItemCode, ItemName, OrderNo, Qty, QtyUnit,
			PalletQty, StockQty, NetWeight, GrossWeight, BatchFlg, Comment, MinItemNo, EAN
		)
		SELECT 
			tdi.DeliveryNo,
			tdi.ItemCode,
			MAX(tdi.ItemName),
			MIN(tdi.OrderNo),
			SUM(tdi.Qty),
			MAX(tdi.QtyUnit),
			MAX(ISNULL(tdi.PalletQty, tdi.Qty)),
			MAX(ISNULL(tdi.StockQty, 0)),
			SUM(ISNULL(tdi.NetWeight, 0)),
			SUM(ISNULL(tdi.GrossWeight, 0)),
			MAX(CASE WHEN tdi.BatchFlg = 'X' OR LTRIM(RTRIM(ISNULL(tdi.Comment, ''))) <> '' THEN 1 ELSE 0 END),
			CASE 
				WHEN MAX(CASE WHEN tdi.BatchFlg = 'X' OR LTRIM(RTRIM(ISNULL(tdi.Comment, ''))) <> '' THEN 1 ELSE 0 END) = 1 THEN
					ISNULL(
						STUFF((
							SELECT ', ' + b.BatchName + '(' + FORMAT(b.BatchQty, '0.###') + ')'
							FROM (
								SELECT 
									CASE 
										WHEN LTRIM(RTRIM(ISNULL(c.Comment, ''))) = '' THEN 'No Batch'
										ELSE LTRIM(RTRIM(c.Comment))
									END AS BatchName,
									SUM(c.Qty) AS BatchQty,
									CASE WHEN LTRIM(RTRIM(ISNULL(c.Comment, ''))) = '' THEN 1 ELSE 0 END AS IsNoBatch,
									MIN(c.ItemNo) AS MinSubItemNo
								FROM tblTransferTransportDeliveryItemArchive c
								WHERE c.TransferID = @TransferID 
								  AND c.DeliveryNo = tdi.DeliveryNo 
								  AND c.ItemCode = tdi.ItemCode 
								  AND c.Qty > 0
								GROUP BY 
									CASE 
										WHEN LTRIM(RTRIM(ISNULL(c.Comment, ''))) = '' THEN 'No Batch'
										ELSE LTRIM(RTRIM(c.Comment))
									END,
									CASE WHEN LTRIM(RTRIM(ISNULL(c.Comment, ''))) = '' THEN 1 ELSE 0 END
							) b
							ORDER BY b.IsNoBatch ASC, b.MinSubItemNo ASC
							FOR XML PATH(''), TYPE
						).value('.', 'NVARCHAR(MAX)'), 1, 2, ''),
						''
					)
				ELSE ''
			END,
			MIN(tdi.ItemNo),
			MAX(NULLIF(LTRIM(RTRIM(tdi.EAN)), ''))
		FROM tblTransferTransportDeliveryItemArchive tdi
		WHERE tdi.TransferID = @TransferID
		  AND tdi.Qty > 0
		GROUP BY tdi.DeliveryNo, tdi.ItemCode
	END

	;WITH ItemMapping AS (
		SELECT 
			adi.DeliveryNo,
			adi.ItemCode,
			adi.ItemName,
			adi.OrderNo,
			adi.Qty,
			adi.QtyUnit,
			adi.PalletQty,
			adi.StockQty,
			adi.NetWeight,
			adi.GrossWeight,
			adi.BatchFlg,
			adi.Comment,
			adi.MinItemNo,
			adi.EAN,
			ExistingItemNo = (
				SELECT TOP 1 tci.ItemNo 
				FROM tblCargoItem tci 
				WHERE tci.DeliveryNo = adi.DeliveryNo 
				  AND tci.ItemCode = adi.ItemCode 
				  AND tci.TransportID = @TransportID
				ORDER BY 
					CASE WHEN tci.SourceGLABsID IS NOT NULL OR tci.DestinationGLABsID IS NOT NULL THEN 0 ELSE 1 END,
					CASE WHEN ISNULL(tci.SourceStatus, 0) NOT IN (-1, 3) AND ISNULL(tci.DestinationStatus, 0) NOT IN (-1, 3) THEN 0 ELSE 1 END,
					tci.id ASC
			),
			BaseNo = ISNULL((
				SELECT MAX(TRY_CAST(tci.ItemNo AS INT))
				FROM tblCargoItem tci
				WHERE tci.DeliveryNo = adi.DeliveryNo 
				  AND tci.TransportID = @TransportID
			), 0),
			NewSeq = ROW_NUMBER() OVER(
				PARTITION BY adi.DeliveryNo, 
					CASE WHEN EXISTS (
						SELECT 1 FROM tblCargoItem tci 
						WHERE tci.DeliveryNo = adi.DeliveryNo 
						  AND tci.ItemCode = adi.ItemCode 
						  AND tci.TransportID = @TransportID
					) THEN 0 ELSE 1 END
				ORDER BY adi.MinItemNo
			)
		FROM @AggregatedDeliveryItems adi
	)
	INSERT INTO @tblCargoItem (
		[DeliveryNo], [ItemNo], [ItemCode], [ItemName], [OrderNo],
		[Qty], [QtyUnit], [QtyUnitID], [PalletQty], [PickingFlg],
		[Comment], [StockQty], [NetWeight], [GrossWeight], [CopyFlg], [BatchFlg], [EAN]
	)
	SELECT 
		m.DeliveryNo,
		CASE 
			WHEN m.ExistingItemNo IS NOT NULL THEN m.ExistingItemNo
			ELSE RIGHT('000000' + CAST(m.BaseNo + (m.NewSeq * 10) AS VARCHAR(10)), 6)
		END AS ItemNo,
		m.ItemCode,
		m.ItemName,
		m.OrderNo,
		m.Qty,
		m.QtyUnit,
		[dbo].[fnGetQtyUnit](m.QtyUnit),
		m.PalletQty,
		CASE 
			WHEN ISNULL(m.PalletQty, 0) = 0 OR CAST(m.Qty AS INT) % CAST(m.PalletQty AS INT) = 0 THEN 0 
			ELSE 1 
		END AS PickingFlg,
		m.Comment,
		m.StockQty,
		m.NetWeight,
		m.GrossWeight,
		0 AS CopyFlg,
		m.BatchFlg,
		m.EAN
	FROM ItemMapping m;

	--Update Collidata
	UPDATE t
	SET t.Colli=ISNULL((SELECT SUM(CEILING(it.Qty/it.PalletQty)) FROM @tblCargoItem it WHERE it.DeliveryNo=t.DeliveryNo AND ISNULL(it.PalletQty,0)>0),0)
	FROM @tblCargo t

	UPDATE t
	SET t.Colli=1
	FROM @tblCargo t
	WHERE t.Colli=0

	SELECT * FROM @tblCargo

	-- =========================================================================
	-- Raklap-visszaszállítások összegzése (@PalletLogic)
	-- =========================================================================
	DECLARE @PalletLogic TABLE(
		PartnerID VARCHAR(100),
		DeliveryCnt SMALLINT,
		DeliveryNo VARCHAR(50),
		PalletNo INT,
		SrcDeliveryNo VARCHAR(50)
	)

	DECLARE @tmpTransportNo VARCHAR(50)
	SELECT TOP 1 @tmpTransportNo = TransportNo FROM @tblTransport

	INSERT INTO @PalletLogic(PartnerID, DeliveryCnt, DeliveryNo, PalletNo, SrcDeliveryNo)
	SELECT 
		tc.SourcePartnerID,
		COUNT(DISTINCT tci.DeliveryNo),
		@tmpTransportNo + LEFT(tc.SourcePartnerID, 2) + RIGHT(tc.SourcePartnerID, 2),
		SUM(tci.Qty),
		MIN(tc.DeliveryNo) 
	FROM @tblCargo tc 
	INNER JOIN @tblCargoItem tci ON tci.DeliveryNo = tc.DeliveryNo
	WHERE (
		tci.ItemCode IN (
			'40000277', '40000278', '40000279', '40000280', '40000281',
			'70000003', '70000004', '70000005', '70000006', '80000036', 'K00890000'
		)
		OR EXISTS (
			SELECT 1 FROM tblXrefExceptions xe 
			WHERE xe.ExType = 'PalletItemCode' AND xe.ExValue = tci.ItemCode
		)
	) 
	  AND tc.Direction = 0
	GROUP BY tc.SourcePartnerID

	DELETE FROM @PalletLogic WHERE DeliveryCnt <= 1

	-- Aggregate pallet items per (Merged DeliveryNo, ItemCode) with distinct ItemNo
	;WITH PalletAgg AS (
		SELECT 
			pl.DeliveryNo,
			tci.ItemCode,
			MAX(tci.ItemName) AS ItemName,
			SUM(tci.Qty) AS SumQty,
			MAX(tci.QtyUnit) AS QtyUnit,
			MAX(tci.QtyUnitID) AS QtyUnitID,
			SUM(tci.Qty) AS SumPalletQty,
			MAX(CAST(tci.PickingFlg AS INT)) AS MaxPickingFlg,
			MAX(tci.Comment) AS MaxComment,
			MAX(tci.StockQty) AS MaxStockQty,
			SUM(ISNULL(tci.NetWeight, 0)) AS SumNetWeight,
			SUM(ISNULL(tci.GrossWeight, 0)) AS SumGrossWeight,
			MAX(CAST(tci.BatchFlg AS INT)) AS MaxBatchFlg,
			ExistingItemNo = (
				SELECT TOP 1 existing.ItemNo
				FROM tblCargoItem existing
				WHERE existing.DeliveryNo = pl.DeliveryNo
				  AND existing.ItemCode = tci.ItemCode
				  AND existing.TransportID = @TransportID
				ORDER BY 
					CASE WHEN existing.SourceGLABsID IS NOT NULL OR existing.DestinationGLABsID IS NOT NULL THEN 0 ELSE 1 END,
					CASE WHEN ISNULL(existing.SourceStatus, 0) NOT IN (-1, 3) AND ISNULL(existing.DestinationStatus, 0) NOT IN (-1, 3) THEN 0 ELSE 1 END,
					existing.id ASC
			),
			SeqNo = ROW_NUMBER() OVER (
				PARTITION BY pl.DeliveryNo
				ORDER BY tci.ItemCode ASC
			)
		FROM @tblCargo tc 
		INNER JOIN @tblCargoItem tci ON tci.DeliveryNo = tc.DeliveryNo
		INNER JOIN @PalletLogic pl ON pl.PartnerID = tc.SourcePartnerID
		WHERE tc.Direction = 0
		  AND (
			  tci.ItemCode IN (
				  '40000277', '40000278', '40000279', '40000280', '40000281',
				  '70000003', '70000004', '70000005', '70000006', '80000036', 'K00890000'
			  )
			  OR EXISTS (
				  SELECT 1 FROM tblXrefExceptions xe 
				  WHERE xe.ExType = 'PalletItemCode' AND xe.ExValue = tci.ItemCode
			  )
		  )
		GROUP BY pl.DeliveryNo, tci.ItemCode
	)
	INSERT INTO @tblCargoItemCopy
		(
			[DeliveryNo],
			[OldDeliveryNo],
			[ItemNo],
			[ItemCode],
			[ItemName],
			[OrderNo],
			[Qty],
			[QtyUnit],
			[QtyUnitID],
			[PalletQty],
			[PickingFlg],
			[Comment],
			[StockQty],
			[NetWeight],
			[GrossWeight],
			[CopyFlg],
			[BatchFlg]
		)
	SELECT 
		pa.DeliveryNo,
		'',
		ISNULL(pa.ExistingItemNo, RIGHT('000000' + CAST(pa.SeqNo AS VARCHAR(10)), 6)),
		pa.ItemCode,
		pa.ItemName,
		'',
		pa.SumQty,
		pa.QtyUnit,
		pa.QtyUnitID,
		pa.SumPalletQty,
		pa.MaxPickingFlg,
		pa.MaxComment,
		pa.MaxStockQty,
		pa.SumNetWeight,
		pa.SumGrossWeight,
		1,
		pa.MaxBatchFlg
	FROM PalletAgg pa;

	-- Delete individual pallet items from original delivery notes
	DELETE tci 
	FROM @tblCargoItem tci 
	INNER JOIN @tblCargo tc ON tc.DeliveryNo = tci.DeliveryNo 
	INNER JOIN @PalletLogic pl ON pl.PartnerID = tc.SourcePartnerID
	WHERE tc.Direction = 0
	  AND (
		  tci.ItemCode IN (
			  '40000277', '40000278', '40000279', '40000280', '40000281',
			  '70000003', '70000004', '70000005', '70000006', '80000036', 'K00890000'
		  )
		  OR EXISTS (
			  SELECT 1 FROM tblXrefExceptions xe 
			  WHERE xe.ExType = 'PalletItemCode' AND xe.ExValue = tci.ItemCode
		  )
	  )

	-- Insert aggregated pallet items under the merged DeliveryNo
	INSERT INTO @tblCargoItem
		(
			[DeliveryNo],
			[ItemNo],
			[ItemCode],
			[ItemName],
			[OrderNo],
			[Qty],
			[QtyUnit],
			[QtyUnitID],
			[PalletQty],
			[PickingFlg],
			[Comment],
			[StockQty],
			[NetWeight],
			[GrossWeight],
			[CopyFlg],
			[BatchFlg]
		)
	SELECT 
		[DeliveryNo],
		[ItemNo],
		[ItemCode],
		[ItemName],
		[OrderNo],
		[Qty],
		[QtyUnit],
		[QtyUnitID],
		[PalletQty],
		[PickingFlg],
		[Comment],
		[StockQty],
		[NetWeight],
		[GrossWeight],
		[CopyFlg],
		[BatchFlg]
	FROM @tblCargoItemCopy
	WHERE CopyFlg = 1
	
	-- Insert 1 merged @tblCargo header per @PalletLogic partner (summing NetWeight and Qty across all pallet types)
	INSERT INTO @tblCargo(
			[DeliveryNo],
			[Weight],
			[Colli],
			[Comment],
			[DeliveryDate],
			[PickupDate],
			[SourceSideCode],
			[SourcePartnerID],
			[DestinationSideCode],
			[DestinationPartnerID],
			[ContactInfo],
			[ContactPhone],
			[Direction],
			[StageNo]
		)
	SELECT 
		pl.DeliveryNo,
		ISNULL(agg.TotalWeight, 0),
		ISNULL(agg.TotalColli, 1),
		'',
		tcc.DeliveryDate,
		tcc.PickupDate,
		tcc.SourceSideCode, 
		tcc.SourcePartnerID,
		tcc.DestinationSideCode,
		tcc.DestinationPartnerID,
		tcc.ContactInfo,
		tcc.ContactPhone,
		tcc.Direction,
		tcc.StageNo
	FROM @PalletLogic pl
	INNER JOIN @tblCargo tcc ON tcc.DeliveryNo = pl.SrcDeliveryNo
	CROSS APPLY (
		SELECT 
			SUM(ISNULL(tci.NetWeight, 0)) AS TotalWeight,
			SUM(ISNULL(tci.Qty, 0)) AS TotalColli
		FROM @tblCargoItem tci
		WHERE tci.DeliveryNo = pl.DeliveryNo
	) agg
	WHERE NOT EXISTS (
		SELECT 1 FROM @tblCargo tc WHERE tc.DeliveryNo = pl.DeliveryNo
	);

	-- Remove original pallet delivery notes that now have no remaining items after pallet aggregation
	DELETE tc
	FROM @tblCargo tc
	INNER JOIN @PalletLogic pl ON pl.PartnerID = tc.SourcePartnerID
	WHERE tc.Direction = 0
	  AND tc.DeliveryNo <> pl.DeliveryNo
	  AND NOT EXISTS (
		  SELECT 1 FROM @tblCargoItem tci WHERE tci.DeliveryNo = tc.DeliveryNo
	  );


	--Define Exit points
	SELECT @TransportNo=TransportNo FROm @tblTransport

	--No stage No
	IF EXISTS(SELECT * FROm @tblCargo WHERE StageNo IS NULL)
	BEGIN
		SELECT TOP 1 @Msg='Missing Stage Data ('+DeliveryNo+')' FROm @tblCargo WHERE StageNo IS NULL
		INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
		SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
		SET @SuccessFlg=0
		UPDATE tblTransferIn
		SET TransformFlg=0
		WHERE id=@TransferID		
		
		RETURN
	END

	--No Carrier Data
	IF EXISTS(SELECT * FROm @tblTransport WHERE ISNULL(CarrierID,'')='')
	BEGIN
		SET @Msg='Missing Carrier Data'
		INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
		SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
		SET @SuccessFlg=0
		UPDATE tblTransferIn
		SET TransformFlg=0
		WHERE id=@TransferID

		RETURN
	END

	--No Organizer id SelfOrganized=0
	IF EXISTS(SELECT * FROm @tblTransport WHERE ISNULL(OrganizerID,'')='' AND SelfOrganized=0)
	BEGIN
		SET @Msg='Missing Organizer Data'
		INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
		SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
		SET @SuccessFlg=0
		UPDATE tblTransferIn
		SET TransformFlg=0
		WHERE id=@TransferID

		RETURN
	END

	DECLARE @MergeTransportNo VARCHAR(30)
	SELECT @MergeTransportNo=ISNULL(MergeTransportNo,'') FROM @tblTransport
	IF(@MergeTransportNo<>'')
	BEGIN
		--Merge Transport No not exists in GLABs
		IF NOT EXISTS(SELECT * FROM tblTransport tt2 WHERE tt2.TransportNo=@MergeTransportNo AND tt2.GLABsID IS NOT NULL)
		BEGIN
			SELECT @Msg='No Active Transport to Merge:'+@MergeTransportNo
			INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
			SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
			SET @SuccessFlg=0
			UPDATE tblTransferIn
			SET TransformFlg=0
			WHERE id=@TransferID

			RETURN
		END

		--Check if merge is possible
		IF EXISTS(SELECT * FROm @tblTransport tt WHERE ISNULL(MergeTransportNo,'')<>'' AND EXISTS(SELECT * FROM tblTransport tt2 WHERE tt2.TransportNo=ISNULL(MergeTransportNo,'') AND tt2.GLABsID IS NOT NULL))
		BEGIN
			DECLARE @SiteCodesFrom TABLE(
				SiteCode VARCHAR(15)
			)

			DECLARE @SiteCodesTo TABLE(
				SiteCode VARCHAR(15)
			)

			INSERT INTO @SiteCodesFrom
			SELECT ts.SiteCode FROM @tblShipment ts

			INSERT INTO @SiteCodesTo
			SELECT ts.SiteCode FROM tblShipment ts WHERE ts.TransportID=@MergeTransportNo

			IF EXISTS(SELECT * FROM @SiteCodesFrom sf LEFT OUTER JOIN @SiteCodesTo st ON st.SiteCode=sf.SiteCode WHERE st.SiteCode IS NULL)
			BEGIN
				SELECT TOP 1 @Msg='No Site Code found in Merged transport:'+ sf.SiteCode FROM @SiteCodesFrom sf LEFT OUTER JOIN @SiteCodesTo st ON st.SiteCode=sf.SiteCode WHERE st.SiteCode IS NULL
				INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
				SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
				SET @SuccessFlg=0
				UPDATE tblTransferIn
				SET TransformFlg=0
				WHERE id=@TransferID				
				
				RETURN
			END
		END
	END
	
	--No shipment Rule found
	IF EXISTS(SELECT * FROm @tblShipment WHERE ISNULL(ShipmentRule,'')='')
	BEGIN
		SELECT TOP 1 @Msg='Missing Shipment Rule('+SiteCode+')' FROM @tblShipment WHERE ISNULL(ShipmentRule,'')=''
		INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
		SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
		SET @SuccessFlg=0
		RETURN
	END
	
	--Missing partner id
	IF EXISTS(SELECT * FROm @tblCargo WHERE ISNULL(SourcePartnerID,'')='')
	BEGIN
		SELECT TOP 1 @Msg='Missing Source PartnerID('+DeliveryNo+')' FROm @tblCargo  WHERE ISNULL(SourcePartnerID,'')=''
		INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
		SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
		SET @SuccessFlg=0
		UPDATE tblTransferIn
		SET TransformFlg=0
		WHERE id=@TransferID		
		
		RETURN
	END
	
	IF EXISTS(SELECT * FROm @tblCargo WHERE ISNULL(DestinationPartnerID,'')='')
	BEGIN
		SELECT TOP 1 @Msg='Missing Destination PartnerID('+DeliveryNo+')' FROm @tblCargo  WHERE ISNULL(DestinationPartnerID,'')=''
		INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
		SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
		UPDATE tblTransferIn
		SET TransformFlg=0
		WHERE id=@TransferID		
		
		SET @SuccessFlg=0
		RETURN
	END
	
	--No Qty Unit ID
	IF EXISTS(SELECT * FROm @tblCargoItem WHERE ISNULL(QtyUnitID,'')='')
	BEGIN
		SELECT TOP 1 @Msg='Missing Qty Unit Reference('+QtyUnit+')' FROm @tblCargoItem WHERE ISNULL(QtyUnitID,'')=''
		INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
		SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo
		SET @SuccessFlg=0
		UPDATE tblTransferIn
		SET TransformFlg=0
		WHERE id=@TransferID
		
		RETURN
	END
	
	----LOAD TO DB
	IF EXISTS(SELECT * FROM tblTransport tr INNER JOIN @tblTransport trr ON trr.TransportNo=tr.TransportNo)
	BEGIN
		UPDATE tr
		SET tr.CarrierID=trr.CarrierID, tr.OrganizerID=trr.OrganizerID, tr.DelegateFlg=0
		FROM tblTransport tr INNER JOIN @tblTransport trr ON trr.TransportNo=tr.TransportNo
		AND (tr.OrganizerID<>trr.OrganizerID OR tr.CarrierID<>trr.CarrierID)

		UPDATE tr
		SET tr.Status=CASE WHEN tr.Status=0 THEN 0 ELSE -1 END, tr.MergeTransportNo=trr.MergeTransportNo
		FROM tblTransport tr INNER JOIN @tblTransport trr ON trr.TransportNo=tr.TransportNo
		AND (ISNULL(tr.MergeTransportNo,'')<>ISNULL(trr.MergeTransportNo,''))
	END
	ELSE
	BEGIN
		INSERT INTO [dbo].[tblTransport]
				   ([TransportNo]
				   ,[GLABsID]
				   ,[CarrierID]
				   ,[SelfOrganized]
				   ,[SiteCode]
				   ,[LicensePlate1]
				   ,[LicensePlate2]
				   ,[DelegateFlg]
				   ,[DriverName]
				   ,[DriverPhone]
				   ,[OrganizerID]
				   ,[MergeTransportNo]
				   ,[Status])
		SELECT 
			tr.TransportNo,
			NULL,
			tr.CarrierID,
			tr.SelfOrganized,
			tr.SiteCode,
			tr.LicensePlate1,
			tr.LicensePlate2,
			tr.DelegateFlg,
			tr.DriverName,
			tr.DriverPhone,
			tr.OrganizerID,
			tr.MergeTransportNo,
			CASE WHEN tr.MergeTransportNo IS NULL THEN 0 ELSE NULL END
		FROM @tblTransport tr
	END

	--Compare Stations!!!!
	IF EXISTS(SELECT ts.TransportID FROm tblShipment ts INNER JOIN @tblShipment tts ON tts.TransportID=ts.TransportID)
	BEGIN
		UPDATE ts
		SET ts.Priority=ISNULL(tts.Priority,''), ts.Status=0
		FROM tblShipment ts INNER JOIN @tblShipment tts ON tts.TransportID=ts.TransportID AND tts.SiteCode=ts.SiteCode
		AND (ISNULL(tts.Priority,'')<>ts.Priority)

		UPDATE ts
		SET ts.PickupDate=tts.PickupDate, ts.Status=0
		FROM tblShipment ts INNER JOIN @tblShipment tts ON tts.TransportID=ts.TransportID AND tts.SiteCode=ts.SiteCode
		AND ( ISNULL(tts.PickupDate,GETDATE())<>ISNULL(ts.PickupDate,GETDATE()))
	END
	
	IF EXISTS(SELECT * FROm @tblShipment ts WHERE NOT EXISTS(SELECT * FROm tblShipment tss WHERE tss.TransportID=ts.TransportID AND tss.SiteCode=ts.SiteCode))
	BEGIN
		INSERT INTO [dbo].[tblShipment]
           ([TransportID]
           ,[Priority]
           ,[ShipmentRule]
           ,[PickupDate]
           ,[Status]
           ,[SiteCode]
           ,[DelegateFlg]
		   ,[CheckOutBlock]
		   ,[SAPTemplateID]
		   )
		  SELECT 
			ts.TransportID,
			ISNULL(ts.Priority,''),
			ts.ShipmentRule,
			ts.PickupDate,
			0,
			ts.SiteCode,
			0,
			CASE WHEN ISNULL((SELECT TOP 1 txs.AutoBlockFlg FROM tblXrefShipmentRule txs WHERE txs.GLABsID=ts.ShipmentRule),(SELECT TOP 1 txs.AutoBlockFlg FROM tblXrefShipmentRule txs WHERE txs.IntercompanyGLABsID=ts.ShipmentRule))=1 THEN 1 ELSE NULL END,
			ISNULL(ts.SAPTemplateID,(SELECT tst.id FROm tblShipmentStatusTemplate tst WHERE tst.DefaultFlg=1))
		  FROm @tblShipment ts 
		  WHERE NOT EXISTS(SELECT * FROm tblShipment tss WHERE tss.TransportID=ts.TransportID AND tss.SiteCode=ts.SiteCode)
	END

	IF (@TransportID IS NULL)
	BEGIN
		SELECT @TransportID=ts.TransportID FROM @tblShipment ts
	END

	-- Always keep StageNo and Buyer metadata in sync with the latest SAP IDOC (without resetting GLABs Status if only StageNo/Buyer changed)
	UPDATE tc
	SET tc.StageNo      = tcc.StageNo,
	    tc.BuyerName    = ISNULL(tcc.BuyerName, tc.BuyerName),
	    tc.BuyerAddress = ISNULL(tcc.BuyerAddress, tc.BuyerAddress)
	FROM tblCargo tc
	INNER JOIN @tblCargo tcc ON tcc.DeliveryNo = tc.DeliveryNo AND tc.TransportID = @TransportID
	WHERE ISNULL(tc.StageNo, '') <> ISNULL(tcc.StageNo, '')
	   OR ISNULL(tc.BuyerName, '') <> ISNULL(tcc.BuyerName, '')
	   OR ISNULL(tc.BuyerAddress, '') <> ISNULL(tcc.BuyerAddress, '');

	--Update Cargos
	UPDATE tc
	SET tc.Comment=tcc.Comment, tc.ContactInfo=tcc.ContactInfo,tc.DeliveryDate=tcc.DeliveryDate,tc.Status=0,tc.Colli=tcc.Colli, tc.StageNo=tcc.StageNo, tc.Weight=tcc.Weight, tc.ContactPhone=tcc.ContactPhone, tc.SourcePartnerID=tcc.SourcePartnerID, tc.DestinationPartnerID=tcc.DestinationPartnerID, tc.BuyerName=tcc.BuyerName, tc.BuyerAddress=tcc.BuyerAddress
	FROM tblCargo tc INNER JOIN @tblCargo tcc ON tcc.DeliveryNo=tc.DeliveryNo AND tc.TransportID=@TransportID
	AND ((ISNULL(tc.Comment,'')<>ISNULL(tcc.Comment,'') OR ISNULL(tc.ContactInfo,'')<>ISNULL(tcc.ContactInfo,'') OR ISNULL(tc.Colli,0)<>ISNULL(tcc.Colli,0) OR ISNULL(tc.Weight,0)<>ISNULL(tcc.Weight,0) OR ISNULL(tc.ContactPhone,'')<>ISNULL(tcc.ContactPhone,'') OR ISNULL(tc.SourcePartnerID,'')<>ISNULL(tcc.SourcePartnerID,'') OR ISNULL(tc.DestinationPartnerID,'')<>ISNULL(tcc.DestinationPartnerID,'')) 
	OR (tc.Status=2)
	)
	   
	--Insert Cargo
	 INSERT INTO [dbo].[tblCargo]
			   ([TransportID]
			   ,[DeliveryNo]
			   ,[Weight]
			   ,[Colli]
			   ,[Comment]
			   ,[DeliveryDate]
			   ,[PickupDate]
			   ,[SourceSiteCode]
			   ,[SourcePartnerID]
			   ,[DestinationSiteCode]
			   ,[DestinationPartnerID]
			   ,[ContactInfo]
			   ,[GLABsID]
			   ,[Status]
			   ,[Direction]
			   ,[StageNo]
			   ,[ContactPhone]
			   ,[BuyerName]
			   ,[BuyerAddress])
	SELECT	
		@TransportID,
		tcc.DeliveryNo,
		tcc.Weight,
		tcc.Colli,
		tcc.Comment,
		tcc.DeliveryDate,
		tcc.PickupDate,
		tcc.SourceSideCode,
		tcc.SourcePartnerID,
		tcc.DestinationSideCode,
		tcc.DestinationPartnerID,
		tcc.ContactInfo,
		NULL,
		0,
		tcc.Direction,
		tcc.StageNo,
		tcc.ContactPhone,
		tcc.BuyerName,
		tcc.BuyerAddress
	FROM @tblCargo tcc 
	WHERE NOT EXISTS(SELECT * FROM tblCargo tc WHERE tc.DeliveryNo=tcc.DeliveryNo AND tc.TransportID=@TransportID)

	--Delete Cargo
	UPDATE tc
	SET tc.Status=-1
	FROM tblCargo tc 
	WHERE tc.TransportID=@TransportID
	AND NOT EXISTS(SELECT * FROM @tblCargo tcc WHERE tcc.DeliveryNo=tc.DeliveryNo)
	
	-- Sync EAN without resetting GLABs status when only EAN is populated
	UPDATE tci
	SET tci.EAN = ISNULL(tcci.EAN, tci.EAN)
	FROM tblCargoItem tci
	INNER JOIN @tblCargoItem tcci
	    ON tcci.DeliveryNo = tci.DeliveryNo
	   AND tcci.ItemCode = tci.ItemCode
	   AND tcci.ItemNo = tci.ItemNo
	   AND tci.TransportID = @TransportID
	WHERE ISNULL(tci.EAN, '') <> ISNULL(tcci.EAN, '')
	  AND ISNULL(tcci.EAN, '') <> '';

	--Items: Match on DeliveryNo and ItemCode to prevent duplicate rows and picking lock delete failures
	UPDATE tci
	SET tci.Qty=tcci.Qty, 
	    tci.PalletQty=tcci.PalletQty, 
	    tci.QtyUnitID=tcci.QtyUnitID,
	    tci.SourceStatus=0,
	    tci.DestinationStatus=0, 
	    tci.PickingFlg=tcci.PickingFlg, 
	    tci.StockQty=tcci.StockQty, 
	    tci.OrderNo=tcci.OrderNo, 
	    tci.NetWeight=tcci.NetWeight, 
	    tci.GrossWeight=tcci.GrossWeight, 
	    tci.BatchFlg=tcci.BatchFlg, 
	    tci.Comment=tcci.Comment,
	    tci.ItemName=tcci.ItemName,
	    tci.EAN=ISNULL(tcci.EAN, tci.EAN)
	FROM tblCargoItem tci 
	INNER JOIN @tblCargoItem tcci 
	    ON tcci.DeliveryNo=tci.DeliveryNo 
	   AND tcci.ItemCode=tci.ItemCode 
	   AND tcci.ItemNo=tci.ItemNo 
	   AND tci.TransportID=@TransportID 
	WHERE ISNULL(tci.SourceStatus, 0) NOT IN (-1, 3)
	  AND ISNULL(tci.DestinationStatus, 0) NOT IN (-1, 3)
	  AND ((ISNULL(tci.Qty,0)<>ISNULL(tcci.Qty,0) OR ISNULL(tci.PalletQty,0)<>ISNULL(tcci.PalletQty,0) OR ISNULL(tci.QtyUnitID,'')<>ISNULL(tcci.QtyUnitID,'') OR ISNULL(tci.PickingFlg,0)<>ISNULL(tcci.PickingFlg,0) OR ISNULL(tci.StockQty,0)<>ISNULL(tcci.StockQty,0) OR ISNULL(tci.BatchFlg,0)<>ISNULL(tcci.BatchFlg,0) OR ISNULL(tci.Comment,'')<>ISNULL(tcci.Comment,'') OR ISNULL(tci.NetWeight,0)<>ISNULL(tcci.NetWeight,0) OR ISNULL(tci.GrossWeight,0)<>ISNULL(tcci.GrossWeight,0)) 
	   OR (tci.DestinationStatus=2 OR tci.SourceStatus=2))

	INSERT INTO [dbo].[tblCargoItem]
			   ([DeliveryNo]
			   ,[ItemNo]
			   ,[ItemCode]
			   ,[ItemName]
			   ,[OrderNo]
			   ,[Qty]
			   ,[QtyUnit]
			   ,[QtyUnitID]
			   ,[PalletQty]
			   ,[PickingFlg]
			   ,[Comment]
			   ,[SourceGLABsID]
			   ,[SourceStatus]
			   ,[DestinationGLABsID]
			   ,[DestinationStatus]
			   ,[StockQty]
			   ,TransportID
			   ,NetWeight
			   ,GrossWeight
			   ,BatchFlg
			   ,EAN)
	SELECT 
		tci.DeliveryNo,
		tci.ItemNo,
		tci.ItemCode,
		tci.ItemName,
		tci.OrderNo,
		tci.Qty,
		tci.QtyUnit,
		tci.QtyUnitID,
		tci.PalletQty,
		tci.PickingFlg,
		tci.Comment,
		NULL,
		0,
		NULL,
		0,
		tci.StockQty,
		@TransportID,
		tci.NetWeight,
		tci.GrossWeight,
		tci.BatchFlg,
		tci.EAN
	FROM @tblCargoItem tci 
	WHERE NOT EXISTS(
		SELECT * FROM tblCargoItem tcci 
		WHERE tcci.DeliveryNo=tci.DeliveryNo 
		  AND tcci.ItemCode=tci.ItemCode 
		  AND tcci.TransportID=@TransportID
		  AND ISNULL(tcci.SourceStatus, 0) NOT IN (-1, 3)
		  AND ISNULL(tcci.DestinationStatus, 0) NOT IN (-1, 3)
	)

	UPDATE tci
	SET tci.SourceStatus=-1, tci.DestinationStatus=-1
	FROM tblCargoItem tci 
	WHERE tci.DeliveryNo IN(SELECT tca.DeliveryNo FROM @tblCargo tca)
	  AND tci.TransportID=@TransportID
	  AND NOT EXISTS(
		SELECT * FROM @tblCargoItem tcci 
		WHERE tcci.DeliveryNo=tci.DeliveryNo 
		  AND tcci.ItemCode=tci.ItemCode
	  )

	--Archive
	INSERT INTO [dbo].[tblTransferTransportArchive]
			   (
			   [id]
			   ,[TransferID]
			   ,[TransportNo]
			   ,[Priority]
			   ,[CarrierCode]
			   ,[CarrierName]
			   ,[CountryCode]
			   ,[CarrierCity]
			   ,[CarrierAddress]
			   ,[CarrierPhone]
			   ,[CarrierMail]
			   ,[CarrierZIP]
			   ,[CarrierTaxID]
			   ,[TruckType]
			   ,[PlantCode]
			   ,[PlantName]
			   ,[TransportDate]
			   ,[PrintCMR]
			   ,[ShipmentType]
			   ,[OrganizerCode]
			   ,[OrganizerName]
			   ,[OrganizerCountryCode]
			   ,[OrganizerCity]
			   ,[OrganizerAddress]
			   ,[OrganizerPhone]
			   ,[OrganizerMail]
			   ,[OrganizerZIP]
			   ,[OrganizerTaxID]
			   ,[LicensePlate1]
			   ,[LicensePlate2]
			   ,[TransportNo2]
			   ,[DriverName]
			   ,[DriverPhone]
			   )
	SELECT
			[id]
			,[TransferID]
			,[TransportNo]
			,[Priority]
			,[CarrierCode]
			,[CarrierName]
			,[CountryCode]
			,[CarrierCity]
			,[CarrierAddress]
			,[CarrierPhone]
			,[CarrierMail]
			,[CarrierZIP]
			,[CarrierTaxID]
			,[TruckType]
			,[PlantCode]
			,[PlantName]
			,[TransportDate]
			,[PrintCMR]
			,[ShipmentType]
			,[OrganizerCode]
			,[OrganizerName]
			,[OrganizerCountryCode]
			,[OrganizerCity]
			,[OrganizerAddress]
			,[OrganizerPhone]
			,[OrganizerMail]
			,[OrganizerZIP]
			,[OrganizerTaxID]
			,[LicensePlate1]
			,[LicensePlate2]
			,[TransportNo2]
			,[DriverName]
			,[DriverPhone]
	FROM [dbo].[tblTransferTransport]
	WHERE TransferID=@TransferID

	INSERT INTO [dbo].[tblTransferTransportDeliveryArchive]
			   ([id]
			   ,[TransferID]
			   ,[TransportID]
			   ,[DeliveryNo]
			   ,[Direction]
			   ,[IncoTerms]
			   ,[Weight]
			   ,[Comment]
			   ,[DeliveryDate]
			   ,[PickupDate]
			   ,[PartnerCode]
			   ,[PartnerName]
			   ,[PartnerCountry]
			   ,[PartnerCity]
			   ,[PartnerAddress]
			   ,[PartnerPhone]
			   ,[PartnerMail]
			   ,[PartnerZIP]
			   ,[PartnerTaxID]
			   ,[ContactInfo]
				,[StageNo]
				,[OrganizerCode]
				,[OrganizerName]
				,[OrganizerCountryCode]
				,[OrganizerCity]
				,[OrganizerAddress]
				,[OrganizerPhone]
				,[OrganizerMail]
				,[OrganizerZIP]
				,[OrganizerTaxID]
				,[SiteID]
				)
	SELECT 
			[id]
			,[TransferID]
			,[TransportID]
			,[DeliveryNo]
			,[Direction]
			,[IncoTerms]
			,[Weight]
			,[Comment]
			,[DeliveryDate]
			,[PickupDate]
			,[PartnerCode]
			,[PartnerName]
			,[PartnerCountry]
			,[PartnerCity]
			,[PartnerAddress]
			,[PartnerPhone]
			,[PartnerMail]
			,[PartnerZIP]
			,[PartnerTaxID]
			,[ContactInfo]
			,[StageNo]
			,[OrganizerCode]
			,[OrganizerName]
			,[OrganizerCountryCode]
			,[OrganizerCity]
			,[OrganizerAddress]
			,[OrganizerPhone]
			,[OrganizerMail]
			,[OrganizerZIP]
			,[OrganizerTaxID]
			,[SiteID]
	FROM [dbo].[tblTransferTransportDelivery]
	WHERE TransferID=@TransferID

	INSERT INTO [dbo].[tblTransferTransportDeliveryItemArchive]
			   ([id]
			   ,[TransferID]
			   ,[TransportID]
			   ,[DeliveryNo]
			   ,[ItemNo]
			   ,[ItemCode]
			   ,[ItemName]
			   ,[OrderNo]
			   ,[Qty]
			   ,[QtyUnit]
			   ,[PalletQty]
			   ,[TaxCode]
			   ,[Comment]
			   ,[StockQty]
			   ,[NetWeight]
			   ,[GrossWeight]
			   ,[BatchFlg]
			   ,[EAN]
			   )
	SELECT 
			[id]
			,[TransferID]
			,[TransportID]
			,[DeliveryNo]
			,[ItemNo]
			,[ItemCode]
			,[ItemName]
			,[OrderNo]
			,[Qty]
			,[QtyUnit]
			,[PalletQty]
			,[TaxCode]
			,[Comment]
			,[StockQty]
			,[NetWeight]
			,[GrossWeight]
			,[BatchFlg]
			,[EAN]
	FROM [dbo].[tblTransferTransportDeliveryItem]
	WHERE TransferID=@TransferID

	INSERT INTO [dbo].[tblTransferTransportStageArchive]
           ([id]
		   ,[TransferID]
           ,[StageNo]
           ,[DeliveryNo]
           ,[AddressNo]
           ,[PartnerCodeFrom]
           ,[PartnerNameFrom]
           ,[PartnerCountryFrom]
           ,[PartnerCityFrom]
           ,[PartnerAddressFrom]
           ,[PartnerPhoneFrom]
           ,[PartnerMailFrom]
           ,[PartnerZIPFrom]
           ,[PartnerCodeTo]
           ,[PartnerNameTo]
           ,[PartnerCountryTo]
           ,[PartnerCityTo]
           ,[PartnerAddressTo]
           ,[PartnerPhoneTo]
           ,[PartnerMailTo]
           ,[PartnerZIPTo]
           ,[SiteIDFrom]
           ,[SiteIDTo])
	SELECT 
			[id]
		   ,[TransferID]
           ,[StageNo]
           ,[DeliveryNo]
           ,[AddressNo]
           ,[PartnerCodeFrom]
           ,[PartnerNameFrom]
           ,[PartnerCountryFrom]
           ,[PartnerCityFrom]
           ,[PartnerAddressFrom]
           ,[PartnerPhoneFrom]
           ,[PartnerMailFrom]
           ,[PartnerZIPFrom]
           ,[PartnerCodeTo]
           ,[PartnerNameTo]
           ,[PartnerCountryTo]
           ,[PartnerCityTo]
           ,[PartnerAddressTo]
           ,[PartnerPhoneTo]
           ,[PartnerMailTo]
           ,[PartnerZIPTo]
           ,[SiteIDFrom]
           ,[SiteIDTo]
	FROM [dbo].[tblTransferTransportStage]
	WHERE TransferID=@TransferID


	--Delete
	DELETE FROM tblTransferTransport WHERE TransferID=@TransferID
	DELETE FROM tblTransferTransportDelivery WHERE TransferID=@TransferID
	DELETE FROM tblTransferTransportDeliveryItem WHERE TransferID=@TransferID
	DELETE FROM tblTransferTransportStage WHERE TransferID=@TransferID

	--LOG
	UPDATE tblTransferIn
	SET TransformFlg=1
	WHERE id=@TransferID

	SET @Msg='SAP Load success'
	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
	SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,1,5,@TransferID,@TransportNo
	
	SET @SuccessFlg=1

END TRY
BEGIN CATCH
	SELECT  
    ERROR_NUMBER() AS ErrorNumber  
    ,ERROR_SEVERITY() AS ErrorSeverity  
    ,ERROR_STATE() AS ErrorState  
    ,ERROR_PROCEDURE() AS ErrorProcedure  
    ,ERROR_LINE() AS ErrorLine  
    ,ERROR_MESSAGE() AS ErrorMessage;  

	UPDATE tblTransferIn
	SET TransformFlg=0
	WHERE id=@TransferID

	SELECT @Msg=ERROR_MESSAGE() 
	
	SET @TransportNo=ISNULL((SELECT tt.TransportNo FROm tblTransferTransport tt WHERE tt.TransferID=@TransferID),(SELECT tt.TransportNo FROm tblTransferTransportArchive tt WHERE tt.TransferID=@TransferID))
	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg, ProcessID, TransferIn,TransportNo)
	SELECT 'spLoadTransportToMW','@TransferID='+CAST(@TransferID AS VARCHAR(20)),'',@Msg,0,5,@TransferID,@TransportNo

	SET @SuccessFlg=0
END CATCH

END
GO

PRINT 'Step 3.3: Deploying spCreateCargoItemBodyv223 (v1.02)...';
GO

/****** Object:  StoredProcedure [dbo].[spCreateCargoItemBodyv223]    Script Date: 2026. 10. 13. 8:28:31 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[spCreateCargoItemBodyv223](
	@TransferID INT,
	@SiteCode VARCHAR(15),
	@CargoItemID INT,
	@Body NVARCHAR(MAX) OUT,
	@SuccessFlg BIT OUT
)
/*
Version 1.02
1.02 : Apply DestCodeOverride ('01 - <ItemCode>' / '01,02 - <ItemCode>') and DestPalletComment ('#1: 20 db, #2: 30 db')
       when building JSON for the receiving intercompany station (@SiteCode = tc.DestinationSiteCode) (2026/11/17)
*/
AS 
BEGIN

BEGIN TRY

	DECLARE @RowID INT,
			@ItemNo VARCHAR(10),
			@ItemCode NVARCHAR(100),
			@ItemName NVARCHAR(300),
			@Qty NUMERIC(9,3),
			@RowComment NVARCHAR(1500),
			@Picking VARCHAR(10),
			@QtyUnit VARCHAR(50),
			@ItemSegment VARCHAR(20),
			@GLABsID VARCHAR(50),
			@CargoID VARCHAR(50),
			@PickingQty NUMERIC(9,3),
			@StockQty NUMERIC(9,3),
			@BatchFlg BIT,
			@LockedFlg BIT,
			@GrossWeight INT,
			@OriginalBatchNo NVARCHAR(500),
			@NetWeight INT,
			@IsDestSite BIT,
			@DestPalletComment NVARCHAR(500)

	SELECT
		@IsDestSite = CASE WHEN tc.DestinationSiteCode = @SiteCode AND ISNULL(tc.SourceSiteCode, '') <> @SiteCode THEN 1 ELSE 0 END,
		@ItemCode = CASE
			WHEN tc.DestinationSiteCode = @SiteCode AND ISNULL(tc.SourceSiteCode, '') <> @SiteCode AND ISNULL(ci.DestCodeOverride, '') <> ''
			THEN ci.DestCodeOverride
			ELSE ci.ItemCode
		END,
		@ItemNo = ci.ItemNo,
		@ItemName = ci.ItemName,
		@Qty = ci.Qty,
		@RowComment = ISNULL(ci.Comment, ''),
		@Picking = 1 /*ci.PickingFlg*/,
		@QtyUnit = ci.QtyUnitID,
		@GLABsID = CASE WHEN tc.SourceSiteCode = @SiteCode THEN ci.SourceGLABsID ELSE ci.DestinationGLABsID END,
		@CargoID = CASE WHEN tc.SourceSiteCode = @SiteCode THEN tc.SourceOperationsID ELSE tc.DestinationOperationsID END,
		@PickingQty = ci.Qty % CASE WHEN ISNULL(ci.PalletQty, 0) = 0 THEN ci.Qty ELSE ci.PalletQty END,
		@StockQty = ISNULL(ci.StockQty, 0),
		@BatchFlg = ISNULL(ci.BatchFlg, 0),
		@GrossWeight = CEILING(ISNULL(ci.GrossWeight, 0)),
		@NetWeight = CEILING(ISNULL(ci.NetWeight, 0)),
		@OriginalBatchNo = ISNULL(ci.Comment, ''),
		@DestPalletComment = CASE
			WHEN tc.DestinationSiteCode = @SiteCode AND ISNULL(tc.SourceSiteCode, '') <> @SiteCode
			THEN ISNULL(ci.DestPalletComment, '')
			ELSE ''
		END
	FROM tblCargoItem ci
	INNER JOIN tblCargo tc ON tc.DeliveryNo = ci.DeliveryNo AND tc.TransportID = ci.TransportID
	WHERE ci.id = @CargoItemID

	SELECT @ItemCode, @ItemName, @Qty

	DELETE FROM JSONText WHERE TransferID=@TransferID

	INSERT INTO JSONText
		SELECT @TransferID,'data.type','''cargoOperationItems''','' 
    IF(@GLABsID IS NOT NULL)
	BEGIN

		INSERT INTO JSONText
		SELECT @TransferID,'data.id',''''+@GLABsID+'''','' 
	 
	END
	
	INSERT INTO JSONText
		SELECT @TransferID,'data.attributes.code','N'''+REPLACE(@ItemCode,'''','''''')+'''',''
	
	INSERT INTO JSONText
		SELECT @TransferID,'data.attributes.name','N'''+REPLACE(@ItemName,'''','''''')+'''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'data.attributes.remoteId',''''+@ItemNo+'''',''

	INSERT INTO JSONText
		SELECT @TransferID,'data.attributes.quantity',CAST(@Qty AS varchar(10)),'' 



	INSERT INTO JSONText
		SELECT @TransferID,'data.attributes.quantityForPickingLocation',CAST(@PickingQty AS varchar(10)),'' 

	INSERT INTO JSONText
		SELECT @TransferID,'data.attributes.stockInfo',CAST(@StockQty AS varchar(10)),'' 

	--SELECT @BatchFlg, @RowComment

	IF(@BatchFlg=1)
	BEGIN
		IF(@RowComment='')
		BEGIN
			SET @RowComment='Batch:No Batch(' + FORMAT(@Qty, '0.###') + ')'
		END
		ELSE
		BEGIN
			SET @RowComment='Batch:'+@RowComment
		END

		IF(@NetWeight>0)
		BEGIN
			SET @RowComment=@RowComment+N' | Súly:' + CAST(@NetWeight AS VARCHAR(10)) +' kg' 
		END
	END
	ELSE
	BEGIN
		IF(@NetWeight>0)
		BEGIN
			SET @RowComment=N'Súly:' + CAST(@NetWeight AS VARCHAR(10)) +' kg' 
		END
	END

	IF(@IsDestSite=1 AND @DestPalletComment<>'')
	BEGIN
		IF(@RowComment='')
			SET @RowComment=@DestPalletComment
		ELSE
			SET @RowComment=@RowComment + N' | ' + @DestPalletComment
	END

	IF(@BatchFlg=1 AND (@OriginalBatchNo='' OR @OriginalBatchNo='-' OR @OriginalBatchNo LIKE '%No Batch%'))
	BEGIN
			INSERT INTO JSONText
			SELECT @TransferID,'data.attributes.pickingLocked','CAST(1 AS BIT)','' 

			INSERT INTO JSONText
			SELECT @TransferID,'data.attributes.loadingLocked','CAST(1 AS BIT)','' 

			INSERT INTO JSONText
			SELECT @TransferID,'data.attributes.comment','N'''+REPLACE(@RowComment,'''','''''')+'''','' 
	END
	ELSE
	BEGIN
			INSERT INTO JSONText
			SELECT @TransferID,'data.attributes.pickingLocked','CAST(0 AS BIT)','' 

			INSERT INTO JSONText
			SELECT @TransferID,'data.attributes.loadingLocked','CAST(0 AS BIT)','' 

			INSERT INTO JSONText
			SELECT @TransferID,'data.attributes.comment','N'''+REPLACE(@RowComment,'''','''''')+'''','' 
	END

	
	IF(@GLABsID IS NULL)
	BEGIN
		INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.cargoOperation.data.type','''cargoOperations''','' 

		INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.cargoOperation.data.id',''''+@CargoID+'''','' 


		INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.quantityUnit.data.type','''quantityUnits''','' 

		INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.quantityUnit.data.id',''''+@QtyUnit+'''','' 
	END

	SELECT * FROM JSONText WHERE TransferID=@TransferID

DECLARE @SQL NVARCHAR(MAX)
SELECT @SQL=COALESCE(@SQL, '','') +js.JsonText +' AS "' +js.JsonField +'",' FROM JSONText js
WHERE js.TransferID=@TransferID
ORDER BY js.RowID

--PRINT @SQL
SELECT @SQL=N'SELECT @JSON=(SELECT '+LEFT(@SQL,LEN(@SQL)-1)+' FOR JSON PATH)'

DECLARE @params NVARCHAR(250)
SET @Params='@JSON NVARCHAR(MAX) OUTPUT'

--PRINT @SQL

EXEC sp_executesql @SQL,@Params, @JSON=@Body OUTPUT

SELECT @Body=LEFT(@Body,LEN(@Body)-1)
SELECT @Body=RIGHT(@Body,LEN(@Body)-1)

SET @SuccessFlg=1
END TRY
BEGIN CATCH 
	SET @SuccessFlg=0
END CATCH
END
GO

PRINT 'Step 3.4: Deploying spCreateFileBodyS4 (v1.02)...';
GO

/****** Object:  StoredProcedure [dbo].[spCreateFileBodyS4]    Script Date: 2026. 10. 13. 8:28:31 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[spCreateFileBodyS4](
	@TransferID INT,
	@DocumentID INT,
	@Body NVARCHAR(MAX) OUT,
	@SuccessFlg BIT OUT
)
/*
Version 1.02
1.02 : Support DocCode = 'PACKING_LIST' ('PL_' + DeliveryNo + '_' + DocumentID) and direct tblCargo lookup (2026/11/17)
*/
AS 
BEGIN

BEGIN TRY

--SELECT * FROM tblShipmentDocument 
--SELECT * FROm tblXrefDocumentType

DECLARE @TransportExists BIT, @TransportID VARCHAR(100), @DeliveryNo VARCHAR(100), @Content NVARCHAR(MAX), @CargoID VARCHAR(50), @DocumentType VARCHAR(50), @ExportType VARCHAR(20), @DocumentName VARCHAR(100), @DocCode VARCHAR(50)
SELECT @TransportID = sd.TransportID, @DeliveryNo = sd.DeliveryNo, @Content = sd.PDFData, @DocumentType = sd.GLABsID, @DocCode = sd.DocCode
FROM tblShipmentDocument sd
WHERE sd.id = @DocumentID

IF @DocCode = 'PACKING_LIST'
   OR EXISTS(SELECT * FROM tblXrefDocumentType xd WHERE xd.GLABsID = @DocumentType AND xd.SAPID IN ('PL', 'PLS4', 'PACKING_LIST'))
BEGIN
	SET @DocumentName = 'PL_' + @DeliveryNo + '_' + CAST(@DocumentID AS varchar(10))
END
ELSE IF EXISTS(SELECT * FROM tblXrefDocumentType xd WHERE xd.GLABsID = @DocumentType AND ((xd.SAPID = 'DN') OR (xd.SAPID = 'DELIVERY_NOTE')))
BEGIN
	SET @DocumentName = 'DN_' + @DeliveryNo + '_' + CAST(@DocumentID AS varchar(10))
END
ELSE
BEGIN
	SET @DocumentName = 'CMR_' + @TransportID + '_' + CAST(@DocumentID AS varchar(10))
END

SELECT @CargoID = MAX(tc.GLABsID)
FROM tblCargo tc
WHERE tc.TransportID = @TransportID
  AND tc.DeliveryNo = @DeliveryNo
  AND tc.GLABsID IS NOT NULL

IF ISNULL(@CargoID, '') = '' OR ISNULL(@DocumentType, '') = ''
BEGIN
	SET @SuccessFlg = 0
	RETURN
END

--SELECT @ShipmentID, @Direction,@NoOfItems,@DeliveryNo

DELETE FROM JSONText WHERE TransferID=@TransferID

INSERT INTO JSONText
SELECT @TransferID,'data.type','''cargoDocuments''',''

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.name',''''+@DocumentName+'''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.targets','''organizer''','' 
/*
INSERT INTO JSONText
SELECT @TransferID,'data.attributes.targets','''carrier''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.targets','''partner''','' 
*/
INSERT INTO JSONText
SELECT @TransferID,'data.attributes.comment','''''','' 


INSERT INTO JSONText
SELECT @TransferID,'data.relationships.cargo.data.type','''shipmentCargos''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.relationships.cargo.data.id',''''+@CargoID+'''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.relationships.types.data.type','''documentTypes''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.relationships.types.data.id',''''+@DocumentType+'@rep''','' 

--ADD
SELECT * FROM JSONText WHERE TransferID=@TransferID

DECLARE @SQL NVARCHAR(MAX)
SELECT @SQL=COALESCE(@SQL, '','') +js.JsonText +' AS "' +js.JsonField +'",' FROM JSONText js
WHERE js.TransferID=@TransferID
ORDER BY js.RowID


SELECT @SQL=N'SELECT @JSON=(SELECT '+LEFT(@SQL,LEN(@SQL)-1)+' FOR JSON PATH)'
PRINT @SQL
DECLARE @params NVARCHAR(250)
SET @Params='@JSON NVARCHAR(MAX) OUTPUT'

EXEC sp_executesql @SQL,@Params, @JSON=@Body OUTPUT

SELECT @Body=LEFT(@Body,LEN(@Body)-1)
SELECT @Body=RIGHT(@Body,LEN(@Body)-1)
SELECT @Body=REPLACE(@Body,'\/','/')

SELECT @Body=REPLACE(@Body,'"targets":"organizer"','"targets":["organizer", "carrier", "partner"]')
SELECT @Body=REPLACE(@Body,'"types":{"data":{','"types":{"data":[{')
SELECT @Body=REPLACE(@Body,'@rep"}','"}]')

-----
PRINT @Body

SET @SuccessFlg=1
END TRY
BEGIN CATCH
	SET @SuccessFlg=0
END CATCH
END
GO

IF OBJECT_ID('[dbo].[tblPdfApiParams]', 'U') IS NOT NULL
   AND COL_LENGTH('[dbo].[tblPdfApiParams]', 'TemplateID_EN') IS NULL
BEGIN
    PRINT '  Adding column [TemplateID_EN] to [dbo].[tblPdfApiParams]...';
    ALTER TABLE [dbo].[tblPdfApiParams] ADD [TemplateID_EN] VARCHAR(100) NULL;
END
GO

PRINT 'Step 3.5: Deploying spSyncStationPickingLocationsS4 (v1.03)...';
GO

/****** Object:  StoredProcedure [dbo].[spSyncStationPickingLocationsS4]    Script Date: 2026. 11. 17. ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE OR ALTER PROCEDURE [dbo].[spSyncStationPickingLocationsS4](
	@SiteCode VARCHAR(10),
	@Msg NVARCHAR(MAX)
)
/*
Version 1.03
1.03 : Consolidate outbound Packing List generation per Consignee (TransportID + SourceSiteCode + DestinationPartnerID):
       flags 1 primary tblCargo row (PackingListStatus = 0) per Consignee group and marks sibling deliveries
       of the same Consignee as PackingListStatus = 2 so kiosk prints 1 unified Packing List per Consignee (2026/11/29).
1.02 : Flag outbound deliveries for Packing List PDF generation whenever the delivery has mixed pallets
       OR at least 1 full pallet (skipping only bulk / non-palletized deliveries with 0 pallets) (2026/11/29).
1.01 : Format Intercompany DestCodeOverride as '#01 - <ItemCode>' / '#01,#02 - <ItemCode>'
       and DestPalletComment as '#01: 20 db, #02: 30 db' for consistent ASCII top-sorting & GLABs matching.
1.00 : Parses pickingLocations and pickingItems from Status = 4 GLABs station JSON
       (&include=cargoOperations,shipment,pickingLocations,pickingLocations.items).
*/
AS
BEGIN
	SET NOCOUNT ON;

	IF ISNULL(@Msg, '') = '' OR ISJSON(@Msg) = 0
		RETURN;

	-- Support both collection response ($.data = [...]) and single-station response ($.data = {...})
	DECLARE @DataArrayJson NVARCHAR(MAX) = JSON_QUERY(@Msg, '$.data');
	IF ISNULL(@DataArrayJson, N'') = N''
		RETURN;

	IF LEFT(LTRIM(@DataArrayJson), 1) <> N'['
		SET @DataArrayJson = N'[' + @DataArrayJson + N']';

	DECLARE @ValidStations TABLE (
		StationID VARCHAR(50) PRIMARY KEY,
		TransportID VARCHAR(100)
	);

	INSERT INTO @ValidStations (StationID, TransportID)
	SELECT DISTINCT
		d.StationID,
		ts.TransportID
	FROM OPENJSON(@DataArrayJson)
	WITH (
		StationID VARCHAR(50) '$.id'
	) d
	INNER JOIN [dbo].[tblShipment] ts
		ON ts.StationID = d.StationID
	   AND ts.SiteCode = @SiteCode
	WHERE NOT EXISTS (
		SELECT 1
		FROM [dbo].[tblCargo] tc
		WHERE tc.TransportID = ts.TransportID
		  AND (tc.SourceSiteCode = ts.SiteCode OR tc.DestinationSiteCode = ts.SiteCode)
		  AND tc.QtyMismatchFlg = 1
	);

	IF NOT EXISTS (SELECT 1 FROM @ValidStations)
		RETURN;

	-- 0. Map Station -> pickingLocations directly from $.data[*].relationships.pickingLocations.data
	--    (GLABs JSON:API often omits reverse relationships.station inside $.included)
	DECLARE @StationLocationRefs TABLE (
		StationID VARCHAR(50),
		LocationType VARCHAR(50),
		LocationGLABsID VARCHAR(50),
		PRIMARY KEY (StationID, LocationGLABsID)
	);

	INSERT INTO @StationLocationRefs (StationID, LocationType, LocationGLABsID)
	SELECT DISTINCT
		d.StationID,
		lr.LocationType,
		lr.LocationGLABsID
	FROM OPENJSON(@DataArrayJson)
	WITH (
		StationID            VARCHAR(50)   '$.id',
		PickingLocationsJson NVARCHAR(MAX) '$.relationships.pickingLocations.data' AS JSON
	) d
	INNER JOIN @ValidStations vs
		ON vs.StationID = d.StationID
	CROSS APPLY OPENJSON(d.PickingLocationsJson)
	WITH (
		LocationType    VARCHAR(50) '$.type',
		LocationGLABsID VARCHAR(50) '$.id'
	) lr
	WHERE lr.LocationGLABsID IS NOT NULL;

	-- 1. Parse pickingLocations from $.included
	DECLARE @RawLocations TABLE (
		RowOrd INT IDENTITY(1,1) PRIMARY KEY,
		LocationGLABsID VARCHAR(50),
		LocationType VARCHAR(50),
		LocationName NVARCHAR(200),
		PackingType VARCHAR(50),
		StationID VARCHAR(50),
		CargoOperationGLABsID VARCHAR(50),
		PartnerGLABsID VARCHAR(50),
		ItemsJson NVARCHAR(MAX),
		ParsedNum INT,
		LocationSeq INT
	);

	INSERT INTO @RawLocations (
		LocationGLABsID, LocationType, LocationName, PackingType,
		StationID, CargoOperationGLABsID, PartnerGLABsID, ItemsJson
	)
	SELECT
		j.LocationGLABsID,
		j.LocationType,
		ISNULL(NULLIF(LTRIM(RTRIM(COALESCE(j.LocationName, j.LocationLabel, j.LocationTitle))), ''), N'RAKLAP'),
		j.PackingType,
		ISNULL(slr.StationID, j.StationID),
		j.CargoOperationGLABsID,
		j.PartnerGLABsID,
		COALESCE(j.ItemsJson, j.PickingItemsJson, j.LocationItemsJson)
	FROM OPENJSON(@Msg, '$.included')
	WITH (
		LocationType          VARCHAR(50)   '$.type',
		LocationGLABsID       VARCHAR(50)   '$.id',
		LocationName          NVARCHAR(200) '$.attributes.name',
		LocationLabel         NVARCHAR(200) '$.attributes.label',
		LocationTitle         NVARCHAR(200) '$.attributes.title',
		PackingType           VARCHAR(50)   '$.attributes.packingType',
		StationID             VARCHAR(50)   '$.relationships.station.data.id',
		CargoOperationGLABsID VARCHAR(50)   '$.relationships.cargoOperation.data.id',
		PartnerGLABsID        VARCHAR(50)   '$.relationships.partner.data.id',
		ItemsJson             NVARCHAR(MAX) '$.relationships.items.data' AS JSON,
		PickingItemsJson      NVARCHAR(MAX) '$.relationships.pickingItems.data' AS JSON,
		LocationItemsJson     NVARCHAR(MAX) '$.relationships.pickingLocationItems.data' AS JSON
	) j
	LEFT JOIN @StationLocationRefs slr
		ON slr.LocationGLABsID = j.LocationGLABsID
	WHERE slr.LocationGLABsID IS NOT NULL
	   OR j.LocationType IN ('partnerPickingLocations', 'cargoPickingLocations', 'pickingLocations', 'stationPickingLocations');

	-- Fallback StationID lookup via cargoOperation if station relationship was omitted
	UPDATE rl
	SET rl.StationID = ts.StationID
	FROM @RawLocations rl
	INNER JOIN [dbo].[tblCargo] tc
		ON tc.SourceOperationsID = rl.CargoOperationGLABsID
	INNER JOIN [dbo].[tblShipment] ts
		ON ts.TransportID = tc.TransportID
	   AND ts.SiteCode = tc.SourceSiteCode
	WHERE rl.StationID IS NULL
	  AND rl.CargoOperationGLABsID IS NOT NULL;

	DELETE rl
	FROM @RawLocations rl
	WHERE NOT EXISTS (SELECT 1 FROM @ValidStations vs WHERE vs.StationID = rl.StationID);

	-- Extract trailing number from LocationName (e.g. 'Picking location #1' -> 1, 'RAKLAP_12' -> 12)
	;WITH ExtractedNums AS (
		SELECT
			rl.RowOrd,
			rl.StationID,
			rl.LocationName,
			rl.LocationGLABsID,
			TRY_CAST(
				CASE
					WHEN PATINDEX('%[0-9]%', rl.LocationName) > 0 THEN
						REVERSE(
							LEFT(
								STUFF(REVERSE(rl.LocationName), 1, PATINDEX('%[0-9]%', REVERSE(rl.LocationName)) - 1, ''),
								PATINDEX('%[^0-9]%', STUFF(REVERSE(rl.LocationName), 1, PATINDEX('%[0-9]%', REVERSE(rl.LocationName)) - 1, '') + 'X') - 1
							)
						)
					ELSE NULL
				END
			AS INT) AS ExtractedInt
		FROM @RawLocations rl
	),
	Numbered AS (
		SELECT
			en.RowOrd,
			ISNULL(
				NULLIF(en.ExtractedInt, 0),
				ROW_NUMBER() OVER (PARTITION BY en.StationID ORDER BY en.LocationName ASC, en.LocationGLABsID ASC)
			) AS FinalSeq
		FROM ExtractedNums en
	)
	UPDATE rl
	SET rl.LocationSeq = n.FinalSeq
	FROM @RawLocations rl
	INNER JOIN Numbered n ON n.RowOrd = rl.RowOrd;

	-- 2. Parse pickingItems from $.included (schema-resilient across item type & relationship key names)
	DECLARE @ReferencedItemIDs TABLE (
		ItemType VARCHAR(50),
		ItemGLABsID VARCHAR(50) PRIMARY KEY
	);

	INSERT INTO @ReferencedItemIDs (ItemType, ItemGLABsID)
	SELECT DISTINCT
		li.RefType,
		li.RefID
	FROM @RawLocations rl
	CROSS APPLY OPENJSON(rl.ItemsJson)
	WITH (
		RefType VARCHAR(50) '$.type',
		RefID   VARCHAR(50) '$.id'
	) li
	WHERE li.RefID IS NOT NULL;

	DECLARE @RawPickingItems TABLE (
		PickingItemGLABsID VARCHAR(50) PRIMARY KEY,
		CargoOperationItemGLABsID VARCHAR(50),
		ItemCodeAttr NVARCHAR(100),
		RemoteIdAttr VARCHAR(50),
		Qty NUMERIC(12,3)
	);

	INSERT INTO @RawPickingItems (
		PickingItemGLABsID, CargoOperationItemGLABsID, ItemCodeAttr, RemoteIdAttr, Qty
	)
	SELECT
		JSON_VALUE(inc.[value], '$.id') AS PickingItemGLABsID,
		COALESCE(
			JSON_VALUE(inc.[value], '$.relationships.cargoItem.data.id'),
			relMatch.RefItemGLABsID
		) AS CargoOperationItemGLABsID,
		COALESCE(
			JSON_VALUE(inc.[value], '$.attributes.code'),
			JSON_VALUE(inc.[value], '$.attributes.itemCode')
		) AS ItemCodeAttr,
		JSON_VALUE(inc.[value], '$.attributes.remoteId') AS RemoteIdAttr,
		ISNULL(
			COALESCE(
				TRY_CAST(JSON_VALUE(inc.[value], '$.attributes.quantity') AS NUMERIC(12,3)),
				TRY_CAST(JSON_VALUE(inc.[value], '$.attributes.amount') AS NUMERIC(12,3)),
				TRY_CAST(JSON_VALUE(inc.[value], '$.attributes.count') AS NUMERIC(12,3)),
				TRY_CAST(JSON_VALUE(inc.[value], '$.attributes.pickedQuantity') AS NUMERIC(12,3))
			),
			0
		) AS Qty
	FROM OPENJSON(@Msg, '$.included') inc
	OUTER APPLY (
		SELECT TOP 1 JSON_VALUE(rel.[value], '$.data.id') AS RefItemGLABsID
		FROM OPENJSON(inc.[value], '$.relationships') rel
		WHERE JSON_VALUE(rel.[value], '$.data.type') IN ('cargoOperationItems', 'cargoItems')
		   OR EXISTS (
			   SELECT 1
			   FROM [dbo].[tblCargoItem] ci
			   WHERE ci.SourceGLABsID = JSON_VALUE(rel.[value], '$.data.id')
		   )
	) relMatch
	WHERE JSON_VALUE(inc.[value], '$.id') IS NOT NULL
	  AND (
		  EXISTS (SELECT 1 FROM @ReferencedItemIDs rii WHERE rii.ItemGLABsID = JSON_VALUE(inc.[value], '$.id'))
		  OR JSON_VALUE(inc.[value], '$.type') IN ('pickingItems', 'pickingLocationItems', 'stationPickingLocationItems')
	  );

	-- 3. Link locations -> pickingItems -> tblCargoItem
	DECLARE @ResolvedItems TABLE (
		StationID VARCHAR(50),
		LocationGLABsID VARCHAR(50),
		PickingItemGLABsID VARCHAR(50),
		CargoOperationItemGLABsID VARCHAR(50),
		CargoItemID INT,
		TransportID VARCHAR(100),
		DeliveryNo VARCHAR(100),
		Qty NUMERIC(12,3)
	);

	INSERT INTO @ResolvedItems (
		StationID, LocationGLABsID, PickingItemGLABsID, CargoOperationItemGLABsID,
		CargoItemID, TransportID, DeliveryNo, Qty
	)
	SELECT
		rl.StationID,
		rl.LocationGLABsID,
		rpi.PickingItemGLABsID,
		ISNULL(rpi.CargoOperationItemGLABsID, ciMatch.SourceGLABsID),
		ciMatch.id,
		ciMatch.TransportID,
		ciMatch.DeliveryNo,
		rpi.Qty
	FROM @RawLocations rl
	CROSS APPLY OPENJSON(rl.ItemsJson)
	WITH (
		RefType VARCHAR(50) '$.type',
		RefID   VARCHAR(50) '$.id'
	) li
	INNER JOIN @RawPickingItems rpi
		ON rpi.PickingItemGLABsID = li.RefID
	INNER JOIN @ValidStations vs
		ON vs.StationID = rl.StationID
	OUTER APPLY (
		SELECT TOP 1
			ci.id,
			ci.TransportID,
			ci.DeliveryNo,
			ci.SourceGLABsID
		FROM [dbo].[tblCargoItem] ci
		INNER JOIN [dbo].[tblCargo] tc
			ON tc.TransportID = ci.TransportID
		   AND tc.DeliveryNo = ci.DeliveryNo
		WHERE tc.TransportID = vs.TransportID
		  AND tc.SourceSiteCode = @SiteCode
		  AND ISNULL(ci.SourceStatus, 0) NOT IN (-1, 3)
		  AND (
			  (rpi.CargoOperationItemGLABsID IS NOT NULL AND ci.SourceGLABsID = rpi.CargoOperationItemGLABsID)
			  OR (rpi.CargoOperationItemGLABsID IS NULL AND rpi.RemoteIdAttr IS NOT NULL AND ci.ItemNo = rpi.RemoteIdAttr
				  AND (rl.CargoOperationGLABsID IS NULL OR tc.SourceOperationsID = rl.CargoOperationGLABsID)
				  AND (rl.PartnerGLABsID IS NULL OR tc.DestinationPartnerID = rl.PartnerGLABsID))
			  OR (rpi.CargoOperationItemGLABsID IS NULL AND rpi.ItemCodeAttr IS NOT NULL AND ci.ItemCode = rpi.ItemCodeAttr
				  AND (rl.CargoOperationGLABsID IS NULL OR tc.SourceOperationsID = rl.CargoOperationGLABsID)
				  AND (rl.PartnerGLABsID IS NULL OR tc.DestinationPartnerID = rl.PartnerGLABsID))
		  )
		ORDER BY CASE WHEN ci.SourceGLABsID = rpi.CargoOperationItemGLABsID THEN 0 ELSE 1 END, ci.id ASC
	) ciMatch
	WHERE rpi.Qty > 0;

	-- 4. Persist into tblPickingLocation & tblPickingItem for stations not yet finalized on Packing List
	DECLARE @StationsToRefresh TABLE (StationID VARCHAR(50) PRIMARY KEY);

	INSERT INTO @StationsToRefresh (StationID)
	SELECT vs.StationID
	FROM @ValidStations vs
	WHERE NOT EXISTS (
		SELECT 1
		FROM [dbo].[tblCargo] tc
		WHERE tc.TransportID = vs.TransportID
		  AND tc.SourceSiteCode = @SiteCode
		  AND tc.PackingListStatus = 1
	);

	DELETE pi
	FROM [dbo].[tblPickingItem] pi
	INNER JOIN @StationsToRefresh sr ON sr.StationID = pi.StationID;

	DELETE pl
	FROM [dbo].[tblPickingLocation] pl
	INNER JOIN @StationsToRefresh sr ON sr.StationID = pl.StationID;

	INSERT INTO [dbo].[tblPickingLocation] (
		SiteCode, StationID, LocationGLABsID, LocationType,
		LocationName, LocationSeq, PackingType, CargoOperationGLABsID, PartnerGLABsID, CreateDate
	)
	SELECT
		@SiteCode, rl.StationID, rl.LocationGLABsID, rl.LocationType,
		rl.LocationName, rl.LocationSeq, rl.PackingType, rl.CargoOperationGLABsID, rl.PartnerGLABsID, GETDATE()
	FROM @RawLocations rl
	INNER JOIN @StationsToRefresh sr ON sr.StationID = rl.StationID;

	INSERT INTO [dbo].[tblPickingItem] (
		StationID, LocationGLABsID, PickingItemGLABsID, CargoOperationItemGLABsID,
		CargoItemID, TransportID, DeliveryNo, Qty
	)
	SELECT
		ri.StationID, ri.LocationGLABsID, ri.PickingItemGLABsID, ri.CargoOperationItemGLABsID,
		ri.CargoItemID, ri.TransportID, ri.DeliveryNo, ri.Qty
	FROM @ResolvedItems ri
	INNER JOIN @StationsToRefresh sr ON sr.StationID = ri.StationID;

	-- 5. Feature #2: Intercompany Destination Pallet Assignment Visibility
	--    Format: code -> '#01 - <ItemCode>' or '#01,#02 - <ItemCode>'
	--            comment suffix -> '#01: 20 db, #02: 30 db'
	;WITH ItemPallets AS (
		SELECT
			pi.CargoItemID,
			pl.LocationSeq,
			SUM(pi.Qty) AS PalletItemQty
		FROM [dbo].[tblPickingItem] pi
		INNER JOIN [dbo].[tblPickingLocation] pl
			ON pl.StationID = pi.StationID
		   AND pl.LocationGLABsID = pi.LocationGLABsID
		INNER JOIN @ValidStations vs
			ON vs.StationID = pi.StationID
		WHERE pi.CargoItemID IS NOT NULL
		  AND pi.Qty > 0
		GROUP BY pi.CargoItemID, pl.LocationSeq
	),
	FormattedOverrides AS (
		SELECT
			ci.id AS CargoItemID,
			LEFT(
				STUFF((
					SELECT ',#' + CASE
						WHEN ip.LocationSeq < 100 THEN RIGHT('00' + CAST(ip.LocationSeq AS VARCHAR(10)), 2)
						ELSE CAST(ip.LocationSeq AS VARCHAR(10))
					END
					FROM ItemPallets ip
					WHERE ip.CargoItemID = ci.id
					ORDER BY ip.LocationSeq ASC
					FOR XML PATH('')
				), 1, 1, '') + N' - ' + ci.ItemCode,
				100
			) AS NewDestCode,
			LEFT(
				STUFF((
					SELECT N', #' + CASE
							WHEN ip.LocationSeq < 100 THEN RIGHT('00' + CAST(ip.LocationSeq AS VARCHAR(10)), 2)
							ELSE CAST(ip.LocationSeq AS VARCHAR(10))
						END + N': ' + FORMAT(ip.PalletItemQty, '0.###') + N' ' +
						CASE
							WHEN UPPER(ISNULL(ci.QtyUnit, '')) IN ('ST', 'PCE', 'PCS', 'DB', 'EA') THEN N'db'
							ELSE LOWER(ISNULL(ci.QtyUnit, N'db'))
						END
					FROM ItemPallets ip
					WHERE ip.CargoItemID = ci.id
					ORDER BY ip.LocationSeq ASC
					FOR XML PATH(''), TYPE
				).value('.', 'NVARCHAR(MAX)'), 1, 2, ''),
				500
			) AS NewDestComment
		FROM [dbo].[tblCargoItem] ci
		INNER JOIN [dbo].[tblCargo] tc
			ON tc.TransportID = ci.TransportID
		   AND tc.DeliveryNo = ci.DeliveryNo
		INNER JOIN @ValidStations vs
			ON vs.TransportID = tc.TransportID
		INNER JOIN [dbo].[tblClientParams] cpDest
			ON cpDest.SiteCode = tc.DestinationSiteCode
		   AND cpDest.ActiveFlg = 1
		   AND cpDest.ItemsFlg = 1
		WHERE tc.SourceSiteCode = @SiteCode
		  AND tc.DestinationSiteCode IS NOT NULL
		  AND tc.DestinationSiteCode <> @SiteCode
		  AND EXISTS (SELECT 1 FROM ItemPallets ip0 WHERE ip0.CargoItemID = ci.id)
	)
	UPDATE ci
	SET
		ci.DestCodeOverride  = fo.NewDestCode,
		ci.DestPalletComment = fo.NewDestComment,
		ci.DestinationStatus = CASE
			WHEN ISNULL(ci.DestinationStatus, 0) NOT IN (-1, 3) THEN 0
			ELSE ci.DestinationStatus
		END
	FROM [dbo].[tblCargoItem] ci
	INNER JOIN FormattedOverrides fo ON fo.CargoItemID = ci.id
	WHERE ISNULL(ci.DestCodeOverride, '')  <> ISNULL(fo.NewDestCode, '')
	   OR ISNULL(ci.DestPalletComment, '') <> ISNULL(fo.NewDestComment, '');

	-- 6. Feature #1: Flag outbound deliveries for Packing List PDF generation
	--    Grouped per Consignee (TransportID + SourceSiteCode + DestinationPartnerID):
	--    Primary cargo row (CargoRank = 1) gets PackingListStatus = 0; sibling deliveries get PackingListStatus = 2.
	DECLARE @PdfApiActive BIT = 0;

	IF EXISTS (
		SELECT 1
		FROM [dbo].[tblPdfApiParams]
		WHERE ActiveFlg = 1
		  AND ISNULL(LTRIM(RTRIM(ApiUrl)), '') <> ''
		  AND (
			  ApiUrl LIKE 'http://127.0.0.1%'
			  OR ApiUrl LIKE 'http://localhost%'
			  OR (
				  ISNULL(LTRIM(RTRIM(ApiKey)), '') <> ''
				  AND ISNULL(LTRIM(RTRIM(ApiSecret)), '') <> ''
				  AND ISNULL(LTRIM(RTRIM(TemplateID)), '') <> ''
			  )
		  )
	)
	BEGIN
		SET @PdfApiActive = 1;
	END

	;WITH ConsigneeCargos AS (
		SELECT
			tc.id AS CargoRowID,
			tc.TransportID,
			tc.SourceSiteCode,
			tc.DeliveryNo,
			tc.PackingListStatus,
			tc.PackingListTry,
			ConsigneeGroupKey = ISNULL(NULLIF(LTRIM(RTRIM(tc.DestinationPartnerID)), ''), 'DELIVERY:' + tc.DeliveryNo),
			CargoRank = ROW_NUMBER() OVER (
				PARTITION BY
					tc.TransportID,
					tc.SourceSiteCode,
					ISNULL(NULLIF(LTRIM(RTRIM(tc.DestinationPartnerID)), ''), 'DELIVERY:' + tc.DeliveryNo)
				ORDER BY
					CASE WHEN tc.GLABsID IS NOT NULL THEN 0 ELSE 1 END,
					TRY_CAST(tc.DeliveryNo AS BIGINT) ASC,
					tc.DeliveryNo ASC,
					tc.id ASC
			)
		FROM [dbo].[tblCargo] tc
		INNER JOIN @ValidStations vs
			ON vs.TransportID = tc.TransportID
		WHERE tc.SourceSiteCode = @SiteCode
	),
	GroupState AS (
		SELECT
			cc.TransportID,
			cc.SourceSiteCode,
			cc.ConsigneeGroupKey,
			AlreadyHandled = MAX(CASE WHEN ISNULL(cc.PackingListStatus, -99) IN (0, 1, -1) THEN 1 ELSE 0 END),
			GroupHasPallets = CASE
				WHEN EXISTS (
					SELECT 1
					FROM ConsigneeCargos cc2
					INNER JOIN [dbo].[tblPickingItem] pi
						ON pi.TransportID = cc2.TransportID
					   AND pi.DeliveryNo = cc2.DeliveryNo
					WHERE cc2.TransportID = cc.TransportID
					  AND cc2.SourceSiteCode = cc.SourceSiteCode
					  AND cc2.ConsigneeGroupKey = cc.ConsigneeGroupKey
					  AND pi.Qty > 0
				)
				OR EXISTS (
					SELECT 1
					FROM ConsigneeCargos cc3
					INNER JOIN [dbo].[tblCargoItem] ci
						ON ci.TransportID = cc3.TransportID
					   AND ci.DeliveryNo = cc3.DeliveryNo
					OUTER APPLY (
						SELECT ISNULL(SUM(pi2.Qty), 0) AS PickedQty
						FROM [dbo].[tblPickingItem] pi2
						WHERE pi2.CargoItemID = ci.id
						  AND pi2.TransportID = cc3.TransportID
						  AND pi2.DeliveryNo = cc3.DeliveryNo
						  AND pi2.Qty > 0
					) pk
					WHERE cc3.TransportID = cc.TransportID
					  AND cc3.SourceSiteCode = cc.SourceSiteCode
					  AND cc3.ConsigneeGroupKey = cc.ConsigneeGroupKey
					  AND ISNULL(ci.SourceStatus, 0) <> -1
					  AND ISNULL(ci.PalletQty, 0) > 0
					  AND (ci.Qty - pk.PickedQty) >= ci.PalletQty
				)
				THEN 1
				ELSE 0
			END
		FROM ConsigneeCargos cc
		GROUP BY cc.TransportID, cc.SourceSiteCode, cc.ConsigneeGroupKey
	)
	UPDATE tc
	SET
		tc.PackingListStatus = CASE
			WHEN gs.AlreadyHandled = 1 THEN 2
			WHEN @PdfApiActive = 1 AND gs.GroupHasPallets = 1 AND cc.CargoRank = 1 THEN 0
			ELSE 2
		END,
		tc.PackingListTry = CASE
			WHEN gs.AlreadyHandled = 0 AND @PdfApiActive = 1 AND gs.GroupHasPallets = 1 AND cc.CargoRank = 1 THEN 0
			ELSE tc.PackingListTry
		END
	FROM [dbo].[tblCargo] tc
	INNER JOIN ConsigneeCargos cc
		ON cc.CargoRowID = tc.id
	INNER JOIN GroupState gs
		ON gs.TransportID = cc.TransportID
	   AND gs.SourceSiteCode = cc.SourceSiteCode
	   AND gs.ConsigneeGroupKey = cc.ConsigneeGroupKey
	WHERE ISNULL(tc.PackingListStatus, -99) NOT IN (0, 1, -1);
END
GO

PRINT 'Step 3.6: Deploying spGeneratePackingListS4 (v1.02)...';
GO

/****** Object:  StoredProcedure [dbo].[spGeneratePackingListS4]    Script Date: 2026. 11. 29. ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE OR ALTER PROCEDURE [dbo].[spGeneratePackingListS4](
	@CargoRowID INT,
	@SuccessFlg BIT OUT
)
/*
Version 1.02
1.02 : 1) Consolidate Packing List per Consignee (TransportID + SourceSiteCode + DestinationPartnerID):
          merges all sibling delivery notes of the same Consignee into 1 unified PDF (deliveryNo = 'D1, D2'),
          aggregates full pallets & physical #01/#02 mixed pallets across the Consignee's deliveries,
          and attaches 1 PDF to the primary cargo so the kiosk prints 1 Packing List per Consignee.
       2) Automatic HU / EN template & language switching based on tblPartner.PartnerCountry:
          uses tblPdfApiParams.TemplateID (HU) when PartnerCountry is 'HU' (or empty),
          and tblPdfApiParams.TemplateID_EN (EN, with fallback to TemplateID) when PartnerCountry <> 'HU' (2026/11/29).
1.01 : Generate Packing List PDF for ALL palletized outbound deliveries (full pallets only, mixed pallets only,
       or combined full + mixed pallets) with per-item fullPalletItems breakdown (2026/11/29).
1.00 : Generates the CSOMAGKISERO DOKUMENTUM (Packing List) PDF via PDF Generator API v4
       for an outbound delivery note containing mixed pallets (tblPickingLocation / tblPickingItem).
*/
AS
BEGIN
	SET NOCOUNT ON;

	DECLARE @ApiUrl             VARCHAR(500),
			@ApiKey             NVARCHAR(200),
			@ApiSecret          NVARCHAR(200),
			@Workspace          NVARCHAR(200),
			@TemplateID_HU      VARCHAR(100),
			@TemplateID_EN      VARCHAR(100),
			@SelectedTemplateID VARCHAR(100),
			@JwtToken           NVARCHAR(1000),
			@Header             NVARCHAR(MAX),
			@RequestBody        NVARCHAR(MAX),
			@ReturnMsg          NVARCHAR(MAX),
			@Base64Pdf          NVARCHAR(MAX),
			@Msg                NVARCHAR(MAX),
			@TransferID         INT,
			@TransferType       SMALLINT = 40;

	DECLARE @TransportID        VARCHAR(100),
			@TransportRowID     INT,
			@PrimaryDeliveryNo  VARCHAR(100),
			@DeliveryNosDisplay NVARCHAR(1000),
			@DeliveryCount      INT = 1,
			@SiteCode           VARCHAR(15),
			@SelfOrganized      BIT,
			@PickupDateRaw      VARCHAR(20),
			@IssueDate          VARCHAR(20),
			@DestPartnerID      VARCHAR(50),
			@ConsigneeGroupKey  VARCHAR(150),
			@BuyerName          NVARCHAR(500),
			@BuyerAddress       NVARCHAR(500),
			@BuyerDisplay       NVARCHAR(1000),
			@ConsigneeName      NVARCHAR(300),
			@ConsigneeAddress   NVARCHAR(500),
			@ConsigneeCountry   VARCHAR(10),
			@ConsigneeDisplay   NVARCHAR(800),
			@IsEnglish          BIT = 0,
			@LangCode           VARCHAR(5) = 'HU',
			@DocTypeGLABsID     VARCHAR(100),
			@CurrentTry         SMALLINT;

	SELECT TOP 1
		@ApiUrl        = LTRIM(RTRIM(ApiUrl)),
		@ApiKey        = LTRIM(RTRIM(ApiKey)),
		@ApiSecret     = LTRIM(RTRIM(ApiSecret)),
		@Workspace     = LTRIM(RTRIM(Workspace)),
		@TemplateID_HU = LTRIM(RTRIM(TemplateID)),
		@TemplateID_EN = LTRIM(RTRIM(ISNULL(TemplateID_EN, '')))
	FROM [dbo].[tblPdfApiParams]
	WHERE ActiveFlg = 1
	ORDER BY id ASC;

	DECLARE @IsLocalService BIT = CASE
		WHEN @ApiUrl LIKE 'http://127.0.0.1%' OR @ApiUrl LIKE 'http://localhost%' THEN 1
		ELSE 0
	END;

	IF ISNULL(@ApiUrl, '') = ''
	   OR (@IsLocalService = 0 AND (ISNULL(@ApiKey, '') = '' OR ISNULL(@ApiSecret, '') = '' OR ISNULL(@TemplateID_HU, '') = ''))
	BEGIN
		UPDATE [dbo].[tblCargo]
		SET PackingListStatus = 2
		WHERE id = @CargoRowID;

		SET @SuccessFlg = 1;
		RETURN;
	END

	IF @IsLocalService = 1
	BEGIN
		IF ISNULL(@TemplateID_HU, '') = '' SET @TemplateID_HU = 'HU';
		IF ISNULL(@TemplateID_EN, '') = '' SET @TemplateID_EN = 'EN';
	END

	SELECT
		@TransportID       = tc.TransportID,
		@PrimaryDeliveryNo = tc.DeliveryNo,
		@SiteCode          = tc.SourceSiteCode,
		@PickupDateRaw     = tc.PickupDate,
		@DestPartnerID     = LTRIM(RTRIM(ISNULL(tc.DestinationPartnerID, ''))),
		@ConsigneeGroupKey = ISNULL(NULLIF(LTRIM(RTRIM(tc.DestinationPartnerID)), ''), 'DELIVERY:' + tc.DeliveryNo),
		@BuyerName         = tc.BuyerName,
		@BuyerAddress      = tc.BuyerAddress,
		@CurrentTry        = ISNULL(tc.PackingListTry, 0),
		@TransportRowID    = tt.id,
		@SelfOrganized     = tt.SelfOrganized
	FROM [dbo].[tblCargo] tc
	INNER JOIN [dbo].[tblTransport] tt ON tt.TransportNo = tc.TransportID
	WHERE tc.id = @CargoRowID;

	IF ISNULL(@TransportID, '') = '' OR ISNULL(@PrimaryDeliveryNo, '') = ''
	BEGIN
		UPDATE [dbo].[tblCargo]
		SET PackingListStatus = 2
		WHERE id = @CargoRowID;

		SET @SuccessFlg = 0;
		RETURN;
	END

	-- Collect all outbound deliveries on this transport belonging to the same Consignee
	DECLARE @ConsigneeDeliveries TABLE (
		OrdSeq       INT IDENTITY(1,1) PRIMARY KEY,
		CargoID      INT,
		DeliveryNo   VARCHAR(100),
		BuyerName    NVARCHAR(300),
		BuyerAddress NVARCHAR(500),
		PickupDate   VARCHAR(20)
	);

	INSERT INTO @ConsigneeDeliveries (CargoID, DeliveryNo, BuyerName, BuyerAddress, PickupDate)
	SELECT
		tc2.id,
		tc2.DeliveryNo,
		tc2.BuyerName,
		tc2.BuyerAddress,
		tc2.PickupDate
	FROM [dbo].[tblCargo] tc2
	WHERE tc2.TransportID = @TransportID
	  AND tc2.SourceSiteCode = @SiteCode
	  AND ISNULL(NULLIF(LTRIM(RTRIM(tc2.DestinationPartnerID)), ''), 'DELIVERY:' + tc2.DeliveryNo) = @ConsigneeGroupKey
	ORDER BY TRY_CAST(tc2.DeliveryNo AS BIGINT) ASC, tc2.DeliveryNo ASC, tc2.id ASC;

	-- Ensure sibling cargos of this same Consignee are marked covered (PackingListStatus = 2)
	UPDATE tc_sib
	SET tc_sib.PackingListStatus = 2
	FROM [dbo].[tblCargo] tc_sib
	INNER JOIN @ConsigneeDeliveries cd ON cd.CargoID = tc_sib.id
	WHERE tc_sib.id <> @CargoRowID
	  AND ISNULL(tc_sib.PackingListStatus, -99) NOT IN (1, 2);

	-- Idempotency check: if an active Packing List document already exists for any delivery in this Consignee group, mark complete
	IF EXISTS (
		SELECT 1
		FROM [dbo].[tblShipmentDocument] sd
		INNER JOIN @ConsigneeDeliveries cd ON cd.DeliveryNo = sd.DeliveryNo
		WHERE sd.TransportID = @TransportID
		  AND sd.DocCode = 'PACKING_LIST'
		  AND ISNULL(sd.Status, 0) <> -1
		  AND ISNULL(sd.DocumentStatus, 0) <> -1
	)
	BEGIN
		UPDATE [dbo].[tblCargo]
		SET PackingListStatus = 1
		WHERE id = @CargoRowID;

		SET @SuccessFlg = 1;
		RETURN;
	END

	-- Resolve Consignee (Árufogadó - WE) & Country from tblPartner FIRST so language/units are set
	SELECT TOP 1
		@ConsigneeName    = tp.PartnerName,
		@ConsigneeCountry = UPPER(LTRIM(RTRIM(ISNULL(tp.PartnerCountry, '')))),
		@ConsigneeAddress = LTRIM(RTRIM(
			CASE
				WHEN UPPER(LTRIM(RTRIM(ISNULL(tp.PartnerCountry, '')))) NOT IN ('', 'HU')
				THEN UPPER(LTRIM(RTRIM(tp.PartnerCountry))) + N'-'
				ELSE N''
			END +
			ISNULL(NULLIF(tp.PartnerZIP, '') + N' ', N'') +
			ISNULL(NULLIF(tp.PartnerCity, '') + N', ', N'') +
			ISNULL(tp.PartnerAddress, N'')
		))
	FROM [dbo].[tblPartner] tp
	WHERE tp.GLABsID = @DestPartnerID;

	SET @ConsigneeCountry = ISNULL(@ConsigneeCountry, '');
	SET @IsEnglish        = CASE WHEN @ConsigneeCountry <> '' AND @ConsigneeCountry <> 'HU' THEN 1 ELSE 0 END;
	SET @LangCode         = CASE WHEN @IsEnglish = 1 THEN 'EN' ELSE 'HU' END;
	SET @SelectedTemplateID = CASE
		WHEN @IsEnglish = 1 AND ISNULL(@TemplateID_EN, '') <> '' THEN @TemplateID_EN
		ELSE @TemplateID_HU
	END;

	-- Compute full pallets per item across all deliveries of this Consignee
	DECLARE @FullPalletItems TABLE (
		RowSeq        INT IDENTITY(1,1) PRIMARY KEY,
		ItemCode      NVARCHAR(100),
		ItemName      NVARCHAR(300),
		EAN           NVARCHAR(100),
		DeliveryNos   NVARCHAR(500),
		PalletCount   INT,
		PalletQty     NUMERIC(18,3),
		FullQty       NUMERIC(18,3),
		FriendlyUnit  NVARCHAR(20),
		WeightKg      NUMERIC(18,2)
	);

	;WITH RawFullItems AS (
		SELECT
			ci.id AS CargoItemID,
			ci.DeliveryNo,
			TRY_CAST(ci.ItemNo AS INT) AS ItemNoNum,
			ci.ItemCode,
			ci.ItemName,
			ISNULL(ci.EAN, N'') AS EAN,
			fp.FullPallets,
			ci.PalletQty,
			CAST(fp.FullPallets AS NUMERIC(18,3)) * ci.PalletQty AS FullQty,
			u.FriendlyUnit,
			ROUND(
				CASE
					WHEN ISNULL(ci.Qty, 0) > 0
					THEN ((CAST(fp.FullPallets AS NUMERIC(18,3)) * ci.PalletQty) / NULLIF(ci.Qty, 0))
					     * ISNULL(NULLIF(ci.GrossWeight, 0), ISNULL(ci.NetWeight, 0))
					ELSE 0
				END, 2
			) AS WeightKg
		FROM @ConsigneeDeliveries cd
		INNER JOIN [dbo].[tblCargoItem] ci
			ON ci.TransportID = @TransportID
		   AND ci.DeliveryNo = cd.DeliveryNo
		OUTER APPLY (
			SELECT ISNULL(SUM(pi2.Qty), 0) AS PickedQty
			FROM [dbo].[tblPickingItem] pi2
			WHERE pi2.CargoItemID = ci.id
			  AND pi2.TransportID = @TransportID
			  AND pi2.DeliveryNo = ci.DeliveryNo
			  AND pi2.Qty > 0
		) pk
		CROSS APPLY (
			SELECT CASE
				WHEN ISNULL(ci.PalletQty, 0) > 0 AND (ci.Qty - pk.PickedQty) >= ci.PalletQty
				THEN CAST(FLOOR(ROUND((ci.Qty - pk.PickedQty) / NULLIF(ci.PalletQty, 0), 4)) AS INT)
				ELSE 0
			END AS FullPallets
		) fp
		CROSS APPLY (
			SELECT CASE
				WHEN UPPER(ISNULL(ci.QtyUnit, '')) IN ('ST', 'PCE', 'PCS', 'DB', 'EA')
					THEN CASE WHEN @IsEnglish = 1 THEN N'pcs' ELSE N'db' END
				ELSE LOWER(ISNULL(ci.QtyUnit, CASE WHEN @IsEnglish = 1 THEN N'pcs' ELSE N'db' END))
			END AS FriendlyUnit
		) u
		WHERE ISNULL(ci.SourceStatus, 0) <> -1
		  AND ci.Qty > 0
		  AND fp.FullPallets > 0
	)
	INSERT INTO @FullPalletItems (
		ItemCode, ItemName, EAN, DeliveryNos,
		PalletCount, PalletQty, FullQty, FriendlyUnit, WeightKg
	)
	SELECT
		r.ItemCode,
		MAX(r.ItemName) AS ItemName,
		MAX(r.EAN) AS EAN,
		STUFF((
			SELECT DISTINCT N', ' + r2.DeliveryNo
			FROM RawFullItems r2
			WHERE r2.ItemCode = r.ItemCode
			  AND r2.PalletQty = r.PalletQty
			  AND r2.FriendlyUnit = r.FriendlyUnit
			FOR XML PATH(''), TYPE
		).value('.', 'NVARCHAR(MAX)'), 1, 2, N'') AS DeliveryNos,
		SUM(r.FullPallets) AS PalletCount,
		r.PalletQty,
		SUM(r.FullQty) AS FullQty,
		r.FriendlyUnit,
		ROUND(SUM(r.WeightKg), 2) AS WeightKg
	FROM RawFullItems r
	GROUP BY r.ItemCode, r.PalletQty, r.FriendlyUnit
	ORDER BY MIN(ISNULL(r.ItemNoNum, 999999)) ASC, r.ItemCode ASC;

	DECLARE @FullPalletCount       INT = 0,
			@MixedPalletCount      INT = 0,
			@TotalPalletCount      INT = 0,
			@FullPalletsWeightKg   NUMERIC(18,2) = 0,
			@MixedPalletsWeightKg  NUMERIC(18,2) = 0,
			@TotalDeliveryWeightKg NUMERIC(18,2) = 0,
			@HasFullPallets        BIT = 0,
			@HasMixedPallets       BIT = 0,
			@PalletSummaryText     NVARCHAR(500);

	SELECT
		@FullPalletCount     = ISNULL(SUM(PalletCount), 0),
		@FullPalletsWeightKg = ISNULL(SUM(WeightKg), 0)
	FROM @FullPalletItems;

	SELECT
		@MixedPalletCount = COUNT(DISTINCT pl.StationID + '|' + pl.LocationGLABsID)
	FROM [dbo].[tblPickingLocation] pl
	INNER JOIN [dbo].[tblPickingItem] pi
		ON pi.StationID = pl.StationID
	   AND pi.LocationGLABsID = pl.LocationGLABsID
	INNER JOIN @ConsigneeDeliveries cd
		ON cd.DeliveryNo = pi.DeliveryNo
	WHERE pi.TransportID = @TransportID
	  AND pi.Qty > 0;

	SELECT
		@MixedPalletsWeightKg = ROUND(ISNULL(SUM(
			CASE
				WHEN ISNULL(ciw.Qty, 0) > 0
				THEN (piw.Qty / NULLIF(ciw.Qty, 0)) * ISNULL(NULLIF(ciw.GrossWeight, 0), ISNULL(ciw.NetWeight, 0))
				ELSE 0
			END
		), 0), 2)
	FROM [dbo].[tblPickingItem] piw
	INNER JOIN @ConsigneeDeliveries cd ON cd.DeliveryNo = piw.DeliveryNo
	INNER JOIN [dbo].[tblCargoItem] ciw ON ciw.id = piw.CargoItemID
	WHERE piw.TransportID = @TransportID
	  AND piw.Qty > 0;

	SET @TotalPalletCount      = @FullPalletCount + @MixedPalletCount;
	SET @TotalDeliveryWeightKg = @FullPalletsWeightKg + @MixedPalletsWeightKg;
	SET @HasFullPallets        = CASE WHEN @FullPalletCount > 0 THEN 1 ELSE 0 END;
	SET @HasMixedPallets       = CASE WHEN @MixedPalletCount > 0 THEN 1 ELSE 0 END;

	-- Skip only non-palletized / bulk Consignee groups (0 full pallets AND 0 mixed pallets)
	IF @TotalPalletCount <= 0
	BEGIN
		UPDATE [dbo].[tblCargo]
		SET PackingListStatus = 2
		WHERE id = @CargoRowID;

		SET @SuccessFlg = 1;
		RETURN;
	END

	IF @IsEnglish = 1
	BEGIN
		SET @PalletSummaryText = CASE
			WHEN @FullPalletCount > 0 AND @MixedPalletCount > 0
				THEN N'Total: ' + CAST(@TotalPalletCount AS NVARCHAR(20))
				     + CASE WHEN @TotalPalletCount = 1 THEN N' pallet (' ELSE N' pallets (' END
				     + CAST(@FullPalletCount AS NVARCHAR(20))
				     + CASE WHEN @FullPalletCount = 1 THEN N' full factory pallet + ' ELSE N' full factory pallets + ' END
				     + CAST(@MixedPalletCount AS NVARCHAR(20))
				     + CASE WHEN @MixedPalletCount = 1 THEN N' mixed pallet)' ELSE N' mixed pallets)' END
			WHEN @FullPalletCount > 0 AND @MixedPalletCount = 0
				THEN N'Total: ' + CAST(@FullPalletCount AS NVARCHAR(20))
				     + CASE WHEN @FullPalletCount = 1 THEN N' full factory pallet (no mixed pallets)' ELSE N' full factory pallets (no mixed pallets)' END
			ELSE N'Total: ' + CAST(@MixedPalletCount AS NVARCHAR(20))
			     + CASE WHEN @MixedPalletCount = 1 THEN N' mixed pallet (no full factory pallets)' ELSE N' mixed pallets (no full factory pallets)' END
		END;
	END
	ELSE
	BEGIN
		SET @PalletSummaryText = CASE
			WHEN @FullPalletCount > 0 AND @MixedPalletCount > 0
				THEN N'Összesen ' + CAST(@TotalPalletCount AS NVARCHAR(20)) + N' db raklap ('
				     + CAST(@FullPalletCount AS NVARCHAR(20)) + N' db bontatlan egész raklap + '
				     + CAST(@MixedPalletCount AS NVARCHAR(20)) + N' db vegyes raklap)'
			WHEN @FullPalletCount > 0 AND @MixedPalletCount = 0
				THEN N'Összesen ' + CAST(@FullPalletCount AS NVARCHAR(20)) + N' db bontatlan gyári egész raklap (vegyes raklap nem keletkezett)'
			ELSE N'Összesen ' + CAST(@MixedPalletCount AS NVARCHAR(20)) + N' db vegyes raklap (bontatlan egész raklap nincs)'
		END;
	END

	BEGIN TRY
		-- Build comma-separated Delivery Numbers string for the Consignee group
		SELECT
			@DeliveryCount = COUNT(*),
			@DeliveryNosDisplay = STUFF((
				SELECT N', ' + cd2.DeliveryNo
				FROM @ConsigneeDeliveries cd2
				ORDER BY cd2.OrdSeq ASC
				FOR XML PATH(''), TYPE
			).value('.', 'NVARCHAR(MAX)'), 1, 2, N'')
		FROM @ConsigneeDeliveries;

		SET @DeliveryNosDisplay = ISNULL(NULLIF(@DeliveryNosDisplay, N''), @PrimaryDeliveryNo);

		-- Resolve Buyer (Vevő - AG): prefer populated BuyerName across Consignee deliveries, fallback to archive, then Consignee
		IF ISNULL(@BuyerName, N'') = N''
		BEGIN
			SELECT TOP 1
				@BuyerName    = cd.BuyerName,
				@BuyerAddress = cd.BuyerAddress
			FROM @ConsigneeDeliveries cd
			WHERE ISNULL(LTRIM(RTRIM(cd.BuyerName)), N'') <> N''
			ORDER BY cd.OrdSeq ASC;
		END

		IF ISNULL(@BuyerName, N'') = N''
		BEGIN
			SELECT TOP 1
				@BuyerName = ISNULL(NULLIF(LTRIM(RTRIM(da.OrganizerName)), ''), da.PartnerName),
				@BuyerAddress = LTRIM(RTRIM(
					CASE WHEN NULLIF(LTRIM(RTRIM(da.OrganizerName)), '') IS NOT NULL
						 THEN ISNULL(da.OrganizerZIP + N' ', N'') + ISNULL(da.OrganizerCity + N', ', N'') + ISNULL(da.OrganizerAddress, N'')
						 ELSE ISNULL(da.PartnerZIP + N' ', N'') + ISNULL(da.PartnerCity + N', ', N'') + ISNULL(da.PartnerAddress, N'')
					END
				))
			FROM [dbo].[tblTransferTransportDeliveryArchive] da
			INNER JOIN [dbo].[tblTransferTransportArchive] ta ON ta.TransferID = da.TransferID
			INNER JOIN @ConsigneeDeliveries cd ON cd.DeliveryNo = da.DeliveryNo
			WHERE ta.TransportNo = @TransportID
			ORDER BY da.TransferID DESC;
		END

		-- If multiple distinct Buyers exist across deliveries to the same Consignee, list distinct buyer names
		DECLARE @DistinctBuyerNames NVARCHAR(500);
		SELECT @DistinctBuyerNames = STUFF((
			SELECT DISTINCT N' / ' + LTRIM(RTRIM(cd.BuyerName))
			FROM @ConsigneeDeliveries cd
			WHERE ISNULL(LTRIM(RTRIM(cd.BuyerName)), N'') <> N''
			FOR XML PATH(''), TYPE
		).value('.', 'NVARCHAR(MAX)'), 1, 3, N'');

		IF ISNULL(@DistinctBuyerNames, N'') <> N'' AND CHARINDEX(N' / ', @DistinctBuyerNames) > 0
		BEGIN
			SET @BuyerName    = @DistinctBuyerNames;
			SET @BuyerAddress = N'';
		END

		SET @ConsigneeName    = ISNULL(@ConsigneeName, N'');
		SET @ConsigneeAddress = ISNULL(@ConsigneeAddress, N'');
		SET @BuyerName        = ISNULL(NULLIF(@BuyerName, N''), @ConsigneeName);
		SET @BuyerAddress     = ISNULL(NULLIF(@BuyerAddress, N''), CASE WHEN CHARINDEX(N' / ', @BuyerName) > 0 THEN N'' ELSE @ConsigneeAddress END);

		SET @BuyerDisplay = CASE
			WHEN @BuyerAddress <> N'' THEN @BuyerName + N' (' + @BuyerAddress + N')'
			ELSE @BuyerName
		END;

		SET @ConsigneeDisplay = CASE
			WHEN @ConsigneeAddress <> N'' THEN @ConsigneeName + N' (' + @ConsigneeAddress + N')'
			ELSE @ConsigneeName
		END;

		SET @IssueDate = CASE
			WHEN @IsEnglish = 1 THEN CONVERT(VARCHAR(10), ISNULL(TRY_CAST(@PickupDateRaw AS DATE), CAST(GETDATE() AS DATE)), 23)  -- YYYY-MM-DD
			ELSE CONVERT(VARCHAR(10), ISNULL(TRY_CAST(@PickupDateRaw AS DATE), CAST(GETDATE() AS DATE)), 102)                     -- YYYY.MM.DD
		END;

		-- Resolve GLABs documentType UUID (prefer dedicated PACKING_LIST if mapped, else fallback to DELIVERY_NOTE so kiosk prints it)
		SET @DocTypeGLABsID = COALESCE(
			NULLIF([dbo].[fnGetDocumentTypev225]('PACKING_LIST', @SiteCode, @SelfOrganized), ''),
			NULLIF([dbo].[fnGetDocumentTypev225]('PLS4', @SiteCode, @SelfOrganized), ''),
			NULLIF([dbo].[fnGetDocumentTypev225]('DELIVERY_NOTE', @SiteCode, @SelfOrganized), '')
		);

		IF ISNULL(@DocTypeGLABsID, '') = ''
		BEGIN
			THROW 51001, 'Cannot resolve GLABs documentType UUID for PACKING_LIST / DELIVERY_NOTE.', 1;
		END

		-- Build PDF Generator API v4 JSON request body:
		-- 1) template.data.fullPalletItems (per-item full pallets breakdown across Consignee deliveries)
		-- 2) template.data.pallets (all mixed pallets #01/#02 for this Consignee stacked sequentially)
		DECLARE @FullPalletItemsJson NVARCHAR(MAX),
				@PalletsJson         NVARCHAR(MAX),
				@DeliveriesArrayJson NVARCHAR(MAX);

		SELECT @DeliveriesArrayJson = (
			SELECT cd.DeliveryNo AS [deliveryNo]
			FROM @ConsigneeDeliveries cd
			ORDER BY cd.OrdSeq ASC
			FOR JSON PATH
		);

		SELECT @FullPalletItemsJson = (
			SELECT
				fpi.RowSeq AS [lineNo],
				fpi.ItemCode AS [itemCode],
				fpi.ItemName AS [itemName],
				fpi.EAN AS [ean],
				fpi.DeliveryNos AS [deliveryNos],
				CASE
					WHEN fpi.EAN <> N'' THEN fpi.ItemName + CHAR(10) + N'EAN: ' + fpi.EAN
					ELSE fpi.ItemName
				END AS [itemNameWithEan],
				fpi.PalletCount AS [palletCount],
				CASE
					WHEN @IsEnglish = 1 THEN CAST(fpi.PalletCount AS NVARCHAR(20)) + CASE WHEN fpi.PalletCount = 1 THEN N' pallet' ELSE N' pallets' END
					ELSE CAST(fpi.PalletCount AS NVARCHAR(20)) + N' raklap'
				END AS [palletCountDisplay],
				FORMAT(fpi.PalletQty, '0.###') + N' ' + fpi.FriendlyUnit + CASE WHEN @IsEnglish = 1 THEN N' / pallet' ELSE N' / raklap' END AS [palletSizeDisplay],
				fpi.FullQty AS [qty],
				fpi.FriendlyUnit AS [qtyUnit],
				FORMAT(fpi.FullQty, '0.###') + N' ' + fpi.FriendlyUnit AS [qtyDisplay],
				fpi.WeightKg AS [weightKg],
				CASE
					WHEN fpi.WeightKg >= 1 OR fpi.WeightKg = 0 THEN FORMAT(ROUND(fpi.WeightKg, 0), '0') + N' KG'
					ELSE FORMAT(ROUND(fpi.WeightKg, 2), '0.##') + N' KG'
				END AS [weightDisplay]
			FROM @FullPalletItems fpi
			ORDER BY fpi.RowSeq ASC
			FOR JSON PATH
		);

		SELECT @PalletsJson = (
			SELECT
				N'#' + CASE
					WHEN p.LocationSeq < 100 THEN RIGHT('00' + CAST(p.LocationSeq AS VARCHAR(10)), 2)
					ELSE CAST(p.LocationSeq AS VARCHAR(10))
				END AS [palletCode],
				p.LocationName AS [palletName],
				CASE
					WHEN p.LocationName LIKE N'#[0-9]%' AND TRY_CAST(SUBSTRING(p.LocationName, 2, 50) AS INT) IS NOT NULL
						THEN N'#' + CASE
							WHEN p.LocationSeq < 100 THEN RIGHT('00' + CAST(p.LocationSeq AS VARCHAR(10)), 2)
							ELSE CAST(p.LocationSeq AS VARCHAR(10))
						END
					WHEN p.LocationName = N'RAKLAP'
						THEN N'#' + CASE
							WHEN p.LocationSeq < 100 THEN RIGHT('00' + CAST(p.LocationSeq AS VARCHAR(10)), 2)
							ELSE CAST(p.LocationSeq AS VARCHAR(10))
						END
					ELSE N'#' + CASE
							WHEN p.LocationSeq < 100 THEN RIGHT('00' + CAST(p.LocationSeq AS VARCHAR(10)), 2)
							ELSE CAST(p.LocationSeq AS VARCHAR(10))
						END + N' - ' + p.LocationName
				END AS [palletDisplayName],
				p.LocationSeq AS [palletSeq],
				@DeliveryNosDisplay AS [deliveryNo],
				@TransportID AS [transportNo],
				@IssueDate AS [issueDate],
				@BuyerDisplay AS [buyer],
				@BuyerName AS [buyerName],
				@BuyerAddress AS [buyerAddress],
				@ConsigneeDisplay AS [consignee],
				@ConsigneeName AS [consigneeName],
				@ConsigneeAddress AS [consigneeAddress],
				FORMAT(ROUND(ISNULL(pTotals.TotalPalletWeight, 0), 0), '0') + N' KG' AS [totalWeightDisplay],
				(
					SELECT
						ROW_NUMBER() OVER (ORDER BY agg.MinItemNo ASC, agg.ItemCode ASC) AS [lineNo],
						agg.ItemCode AS [itemCode],
						agg.ItemName AS [itemName],
						agg.EAN AS [ean],
						CASE
							WHEN agg.EAN <> N'' THEN agg.ItemName + CHAR(10) + CHAR(10) + N'EAN: ' + agg.EAN
							ELSE agg.ItemName
						END AS [itemNameWithEan],
						agg.PackedQty AS [qty],
						agg.FriendlyUnit AS [qtyUnit],
						FORMAT(agg.PackedQty, '0.###') + N' ' + agg.FriendlyUnit AS [qtyDisplay],
						ROUND(agg.ItemWeightKg, 2) AS [weightKg],
						CASE
							WHEN agg.ItemWeightKg >= 1 OR agg.ItemWeightKg = 0 THEN FORMAT(ROUND(agg.ItemWeightKg, 0), '0') + N' KG'
							ELSE FORMAT(ROUND(agg.ItemWeightKg, 2), '0.##') + N' KG'
						END AS [weightDisplay]
					FROM (
						SELECT
							ci.ItemCode,
							MAX(ci.ItemName) AS ItemName,
							MAX(ISNULL(ci.EAN, N'')) AS EAN,
							MIN(ISNULL(TRY_CAST(ci.ItemNo AS INT), 999999)) AS MinItemNo,
							u.FriendlyUnit,
							SUM(pi2.Qty) AS PackedQty,
							SUM(
								CASE
									WHEN ISNULL(ci.Qty, 0) > 0
									THEN (pi2.Qty / NULLIF(ci.Qty, 0)) * ISNULL(NULLIF(ci.GrossWeight, 0), ISNULL(ci.NetWeight, 0))
									ELSE 0
								END
							) AS ItemWeightKg
						FROM [dbo].[tblPickingItem] pi2
						INNER JOIN @ConsigneeDeliveries cd2 ON cd2.DeliveryNo = pi2.DeliveryNo
						INNER JOIN [dbo].[tblCargoItem] ci ON ci.id = pi2.CargoItemID
						CROSS APPLY (
							SELECT CASE
								WHEN UPPER(ISNULL(ci.QtyUnit, '')) IN ('ST', 'PCE', 'PCS', 'DB', 'EA')
									THEN CASE WHEN @IsEnglish = 1 THEN N'pcs' ELSE N'db' END
								ELSE LOWER(ISNULL(ci.QtyUnit, CASE WHEN @IsEnglish = 1 THEN N'pcs' ELSE N'db' END))
							END AS FriendlyUnit
						) u
						WHERE pi2.StationID = p.StationID
						  AND pi2.LocationGLABsID = p.LocationGLABsID
						  AND pi2.TransportID = @TransportID
						  AND pi2.Qty > 0
						GROUP BY ci.ItemCode, u.FriendlyUnit
					) agg
					ORDER BY agg.MinItemNo ASC, agg.ItemCode ASC
					FOR JSON PATH
				) AS [items]
			FROM (
				SELECT DISTINCT
					pl.id,
					pl.StationID,
					pl.LocationGLABsID,
					pl.LocationName,
					pl.LocationSeq
				FROM [dbo].[tblPickingLocation] pl
				INNER JOIN [dbo].[tblPickingItem] pi
					ON pi.StationID = pl.StationID
				   AND pi.LocationGLABsID = pl.LocationGLABsID
				INNER JOIN @ConsigneeDeliveries cd
					ON cd.DeliveryNo = pi.DeliveryNo
				WHERE pi.TransportID = @TransportID
				  AND pi.Qty > 0
			) p
			OUTER APPLY (
				SELECT SUM(
					CASE
						WHEN ISNULL(ciw.Qty, 0) > 0
						THEN (piw.Qty / NULLIF(ciw.Qty, 0)) * ISNULL(NULLIF(ciw.GrossWeight, 0), ISNULL(ciw.NetWeight, 0))
						ELSE 0
					END
				) AS TotalPalletWeight
				FROM [dbo].[tblPickingItem] piw
				INNER JOIN @ConsigneeDeliveries cdw ON cdw.DeliveryNo = piw.DeliveryNo
				INNER JOIN [dbo].[tblCargoItem] ciw ON ciw.id = piw.CargoItemID
				WHERE piw.StationID = p.StationID
				  AND piw.LocationGLABsID = p.LocationGLABsID
				  AND piw.TransportID = @TransportID
				  AND piw.Qty > 0
			) pTotals
			ORDER BY p.LocationSeq ASC, p.id ASC
			FOR JSON PATH
		);

		DECLARE @UnitWord NVARCHAR(10) = CASE WHEN @IsEnglish = 1 THEN N' pcs' ELSE N' db' END;

		SET @RequestBody = (
			SELECT
				@SelectedTemplateID AS [template.id],
				@LangCode AS [template.data.language],
				CASE WHEN @IsEnglish = 1 THEN N'PACKING LIST' ELSE N'CSOMAGKÍSÉRŐ DOKUMENTUM' END AS [template.data.title],
				CASE
					WHEN @IsEnglish = 1 THEN N'This packing list assists in identifying palletized goods and does not serve as a formal proof of delivery.'
					ELSE N'A csomagkísérő dokumentum a raklapokra csomagolt áruk beazonosítását segíti, nem áruátvételi dokumentum.'
				END AS [template.data.footerNote],
				@DeliveryNosDisplay AS [template.data.deliveryNo],
				@PrimaryDeliveryNo AS [template.data.primaryDeliveryNo],
				@DeliveryCount AS [template.data.deliveryCount],
				JSON_QUERY(ISNULL(@DeliveriesArrayJson, N'[]')) AS [template.data.deliveries],
				@TransportID AS [template.data.transportNo],
				@IssueDate AS [template.data.issueDate],
				@BuyerDisplay AS [template.data.buyer],
				@BuyerName AS [template.data.buyerName],
				@BuyerAddress AS [template.data.buyerAddress],
				@ConsigneeDisplay AS [template.data.consignee],
				@ConsigneeName AS [template.data.consigneeName],
				@ConsigneeAddress AS [template.data.consigneeAddress],
				CASE WHEN @ConsigneeCountry = '' THEN 'HU' ELSE @ConsigneeCountry END AS [template.data.consigneeCountry],
				@TotalPalletCount AS [template.data.totalPalletCount],
				@FullPalletCount AS [template.data.fullPalletCount],
				@MixedPalletCount AS [template.data.mixedPalletCount],
				CAST(@TotalPalletCount AS NVARCHAR(20)) + @UnitWord AS [template.data.totalPalletDisplay],
				CAST(@FullPalletCount AS NVARCHAR(20)) + @UnitWord AS [template.data.fullPalletDisplay],
				CAST(@MixedPalletCount AS NVARCHAR(20)) + @UnitWord AS [template.data.mixedPalletDisplay],
				@PalletSummaryText AS [template.data.palletSummaryText],
				FORMAT(ROUND(@FullPalletsWeightKg, 0), '0') + N' KG' AS [template.data.fullPalletsTotalWeightDisplay],
				FORMAT(ROUND(@MixedPalletsWeightKg, 0), '0') + N' KG' AS [template.data.mixedPalletsTotalWeightDisplay],
				FORMAT(ROUND(@TotalDeliveryWeightKg, 0), '0') + N' KG' AS [template.data.totalDeliveryWeightDisplay],
				CAST(@HasFullPallets AS BIT) AS [template.data.hasFullPallets],
				CAST(@HasMixedPallets AS BIT) AS [template.data.hasMixedPallets],
				JSON_QUERY(ISNULL(@FullPalletItemsJson, N'[]')) AS [template.data.fullPalletItems],
				JSON_QUERY(ISNULL(@PalletsJson, N'[]')) AS [template.data.pallets],
				'pdf' AS [format],
				'base64' AS [output],
				'PL_' + @PrimaryDeliveryNo AS [name]
			FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
		);

		-- Build Authorization header (skip JWT signing when calling local 127.0.0.1 / localhost PDF service)
		IF @IsLocalService = 1
		BEGIN
			SET @Header = '';
		END
		ELSE
		BEGIN
			SET @JwtToken = [dbo].[fnGeneratePdfApiJwt](@ApiKey, @ApiSecret, @Workspace, 300);

			IF ISNULL(@JwtToken, '') = ''
			BEGIN
				THROW 51002, 'fnGeneratePdfApiJwt returned NULL or empty token.', 1;
			END

			SET @Header = 'Authorization: Bearer ' + @JwtToken + '&';
		END

		INSERT INTO [dbo].[tblTransferOut] (
			TransferType, URL, Header, Body, MsgType, MsgMethod, ResponseAccept, Status, TransportID
		)
		VALUES (
			@TransferType, @ApiUrl, @Header, @RequestBody, 'application/json', 'POST', 'application/json', 0, @TransportRowID
		);

		SET @TransferID = SCOPE_IDENTITY();

		EXECUTE [dbo].[spSendWebRequest]
			@TransferID = @TransferID,
			@SuccessFlg = @SuccessFlg OUT;

		IF @SuccessFlg = 0
		BEGIN
			SELECT @ReturnMsg = ReturnMsg FROM [dbo].[tblTransferOut] WHERE id = @TransferID;
			SET @Msg = 'PDF Generator API HTTP request failed: ' + LEFT(ISNULL(@ReturnMsg, 'No response'), 500);
			THROW 51003, @Msg, 1;
		END

		SELECT @ReturnMsg = ReturnMsg FROM [dbo].[tblTransferOut] WHERE id = @TransferID;
		SET @Base64Pdf = LTRIM(RTRIM(JSON_VALUE(@ReturnMsg, '$.response')));

		IF ISNULL(@Base64Pdf, '') = '' OR LEN(@Base64Pdf) < 100
		BEGIN
			SET @Msg = 'PDF Generator API returned empty or invalid Base64 $.response.';
			THROW 51004, @Msg, 1;
		END

		INSERT INTO [dbo].[tblShipmentDocument] (
			TransportID, DeliveryNo, GLABsID, PDFData, CreateDate, Status, DocumentID, DocumentStatus, DocCode
		)
		VALUES (
			@TransportID, @PrimaryDeliveryNo, @DocTypeGLABsID, @Base64Pdf, GETDATE(), 0, NULL, NULL, 'PACKING_LIST'
		);

		UPDATE [dbo].[tblCargo]
		SET PackingListStatus = 1,
		    PackingListTry = @CurrentTry + 1
		WHERE id = @CargoRowID;

		INSERT INTO [dbo].[tblLog] (SPName, Inparams, Outparams, Msg, SuccessFlg, TransportNo, DeliveryNo, TransferOut, ProcessID)
		VALUES ('spGeneratePackingListS4', '@CargoRowID=' + CAST(@CargoRowID AS VARCHAR(20)) + ',@Lang=' + @LangCode, '', 'Packing List PDF generated successfully (' + @DeliveryNosDisplay + ')', 1, @TransportID, @PrimaryDeliveryNo, @TransferID, 21);

		SET @SuccessFlg = 1;
	END TRY
	BEGIN CATCH
		SET @Msg = ERROR_MESSAGE();
		SET @CurrentTry = @CurrentTry + 1;

		UPDATE [dbo].[tblCargo]
		SET PackingListTry = @CurrentTry,
		    PackingListStatus = CASE WHEN @CurrentTry >= 5 THEN -1 ELSE 0 END
		WHERE id = @CargoRowID;

		INSERT INTO [dbo].[tblLog] (SPName, Inparams, Outparams, Msg, SuccessFlg, TransportNo, DeliveryNo, TransferOut, ProcessID)
		VALUES ('spGeneratePackingListS4', '@CargoRowID=' + CAST(@CargoRowID AS VARCHAR(20)), '', @Msg, 0, @TransportID, @PrimaryDeliveryNo, ISNULL(@TransferID, 0), 21);

		SET @SuccessFlg = 0;
	END CATCH
END
GO

PRINT 'Step 3.7: Deploying spListCargoS4 (v1.02)...';
GO

/****** Object:  StoredProcedure [dbo].[spListCargoS4]    Script Date: 2026. 10. 13. 8:28:31 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[spListCargoS4](
	@SiteCode VARCHAR(10),
	@Status SMALLINT,
	@Page SMALLINT,
	@SuccessFlg BIT OUT
)
/*
Version 1.02
1.02 : Include pickingLocations and pickingLocations.items on Status = 4, invoke spSyncStationPickingLocationsS4
       for Packing List generation & Intercompany pallet visibility, widen @Filter to NVARCHAR(500),
       and fix LastRunDate pagination overwrite on Page > 1 (2026/11/17)
*/
AS 
BEGIN
DECLARE @TransferType SMALLINT,
		@URL NVARCHAR(1000),
		@Header NVARCHAR(MAX),
		@Body NVARCHAR(MAX),
		@MsgType VARCHAR(100),
		@MsgMethod VARCHAR(100),
		@ResponseAccept VARCHAR(100),
		@Msg NVARCHAR(MAX),
		@Token VARCHAR(100),
		@TransferID INT,
		@ShipmentID VARCHAR(50),
		@CargoID VARCHAR(50),
		@RowID VARCHAR(50),
		@Filter NVARCHAR(500),
		@LastRunDate VARCHAR(30),
		@StatusName VARCHAR(30),
		@LastRunDateInDateFormat DATETIME

SELECT @LastRunDate =[dbo].[spGetUnixTimestamp](DATEADD(mi,-5,st.LastRunDate)), @LastRunDateInDateFormat = st.LastRunDate  FROM tblShipmentStatusExecution st WHERE st.id=@Status AND SiteCode=@SiteCode 
SELECT TOP 1 @StatusName= st.StatusName FROM tblShipmentStatus st WHERE st.id=@Status 
IF(@LastRunDateInDateFormat IS NULL)
BEGIN
	SET @LastRunDateInDateFormat=GETDATE()-1
	IF NOT EXISTS(SELECT * FROM tblShipmentStatusExecution st WHERE st.id=@Status AND SiteCode=@SiteCode )
	BEGIN
		INSERT INTO tblShipmentStatusExecution
		SELECT @Status, @SiteCode, @LastRunDateInDateFormat
	END
	ELSE
	BEGIN 
		UPDATE st
		SET st.LastRunDate=@LastRunDateInDateFormat
		FROM tblShipmentStatusExecution st WHERE st.id=@Status AND SiteCode=@SiteCode
	END

	-- First run: recompute the unix timestamp from the just persisted value.
	-- Without this @LastRunDate stays NULL and the filter/URL becomes NULL.
	SELECT @LastRunDate = [dbo].[spGetUnixTimestamp](DATEADD(mi,-5,st.LastRunDate))
	FROM tblShipmentStatusExecution st WHERE st.id=@Status AND SiteCode=@SiteCode
END

--SELECT @Status AS StatusRequest, @StatusName AS StatusName, @LastRunDateInDateFormat AS StatusDate

IF(@Status=0)
BEGIN
	SET @Filter=N''
END
ELSE
BEGIN
	IF(@Status=1)
	BEGIN
		SELECT @Filter='?filter[booking][createdAtMin]='+@LastRunDate
	END
	

	IF(@Status IN (2,3))
	BEGIN
		SELECT @Filter='?include=cargoOperations,shipment&filter[stage][current]='+@StatusName+'&filter[stage][createdAtMin]='+@LastRunDate 
	END
	IF(@Status=4)
	BEGIN
		SELECT @Filter='?include=cargoOperations,shipment,pickingLocations,pickingLocations.items&filter[documentation_status][current]='+@StatusName+'&filter[stage][current]=closed'--+'&filter[stage][createdAtMin]='+@LastRunDate 
	END
	IF(@Status=5)
	BEGIN
		SELECT @Filter='?include=cargoOperations,statonStages&filter[closed][closed]=1&filter[core][notAppeared]=0&filter[closed][createdAtMin]='+@LastRunDate
	END
END

IF(@Page<>1)
BEGIN
	IF(@Status=0)
	BEGIN
		SET @Filter='?page%5Bnumber%5D='+CAST(@Page AS varchar(3))
	END 
	ELSE
	BEGIN
		SET @Filter=@Filter+'&page%5Bnumber%5D='+CAST(@Page AS varchar(3))
		--'%26page%5Bnumber%5D='+CAST(@Page AS varchar(3))
	END
END

SELECT @URL=tcpr.[url]+'api/'+tcpr.[profile id]+'/stations'+@Filter FROM [dbo].[tblClientParams] tcpr WHERE tcpr.SiteCode=@SiteCode

--TOKEN
EXECUTE spGetToken
	@SiteCode=@SiteCode,
	@Token=@Token OUT,
	@SuccessFlg=@SuccessFlg OUT

IF(@SuccessFlg=0) -- No Token
BEGIN
	SET @Msg='Token Request Failed'
	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg,ProcessID,TransferOut)
	SELECT 'spListCargo','@SiteCode='+@SiteCode+',@Status='+CAST(@Status AS varchar(10))+',@Page='+CAST(@Page AS varchar(10)),'',@Msg,0,13,@TransferID
	RETURN
END

--Create Header
SET @Header='Authorization: Bearer '+@Token+'&'
--Other data
SET @ResponseAccept='application/json'
SET @MsgType=''
SET @MsgMethod='GET'

SET @TransferType=9

BEGIN TRY
--Insert Transfer
INSERT INTO tblTransferOut(TransferType,URL,Header,Body,MsgType,MsgMethod,ResponseAccept,Status)
SELECT @TransferType,@URL,@Header,''/*@Body*/,@MsgType,@MsgMethod,@ResponseAccept,0

SELECT @TransferID=SCOPE_IDENTITY()

--Execute Webrequest
EXECUTE spSendWebRequest @TransferID=@TransferID, @SuccessFlg=@SuccessFlg OUT

IF(@SuccessFlg=0)
BEGIN
	SET @Msg='WebRequest Failed'
	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg,ProcessID,TransferOut)
	SELECT 'spListCargo','@SiteCode='+@SiteCode+',@Status='+CAST(@Status AS varchar(10))+',@Page='+CAST(@Page AS varchar(10)),'',@Msg,0,13,@TransferID

	RETURN
END
ELSE
BEGIN
		DECLARE @MaxPage SMALLINT
		SELECT @Msg=tou.ReturnMsg FROM tblTransferOut tou WHERE id=@TransferID

		--Collect Stations
		DECLARE @Stations TABLE(
			StationID VARCHAR(50),
			ShipmentStatus SMALLINT
		)

		DECLARE @Stations2 TABLE(
			StationID VARCHAR(50),
			ShipmentStatus SMALLINT
		)

		DECLARE @Stations3 TABLE(
			StationID VARCHAR(50),
			ShipmentStatus SMALLINT
		)
	
		INSERT INTO @Stations(StationID,ShipmentStatus)
		SELECT StationID,@Status 
		FROM OPENJSON(@Msg,'$.data')
		WITH (
			StationID NVARCHAR(100) '$.id'
		);

		
		
		INSERT INTO @Stations2
		SELECT st.StationID,ISNULL(MAX(sq.CurrentStatus),0) FROM tblShipmentStatusQueue sq 
		LEFT OUTER JOIN @Stations st ON st.StationID=sq.StationID
		WHERE st.StationID IS NOT NULL
		GROUP BY st.StationID

		INSERT INTO @Stations3(StationID,ShipmentStatus)
		SELECT st.StationID,MIN(st.ShipmentStatus) FROM @Stations st GROUP BY st.StationID

		WHILE EXISTS(SELECT * FROM @Stations3 s3 INNER JOIN @Stations2 s2 ON s3.StationID=s2.StationID AND s3.ShipmentStatus<>s2.ShipmentStatus+1 AND s3.ShipmentStatus>s2.ShipmentStatus  )
		BEGIN

			INSERT INTO @Stations
			SELECT s3.StationID,s3.ShipmentStatus-1 FROM @Stations3 s3 INNER JOIN @Stations2 s2 ON s3.StationID=s2.StationID AND s3.ShipmentStatus<>s2.ShipmentStatus+1 AND s3.ShipmentStatus>s2.ShipmentStatus 

			UPDATE s3
			SET s3.ShipmentStatus=(SELECT MIN(s1.ShipmentStatus) FROM @Stations s1 WHERE s1.StationID=s3.StationID)
			FROM @Stations3 s3
		END

		SELECT * FROM @Stations
		--RETURN


		IF EXISTS(SELECT * FROM @Stations WHERE ShipmentStatus=1)
		BEGIN
		
		DECLARE @Bookings TABLE(
			StationID VARCHAR(50),
			BookingDate BIGINT,
			BookingDateTime DATETIME
		)
		INSERT INTO @Bookings(StationID,BookingDate)
		SELECT StationID,BookingDate
		FROM OPENJSON(@Msg,'$.data')
		WITH (
			StationID NVARCHAR(100) '$.id',
			BookingDate BIGINT '$.attributes.booking.start'
		);

		UPDATE @Bookings
		SET BookingDateTime= dateadd(S, BookingDate, '1970-01-01') AT TIME ZONE 'Central European Standard Time'

		UPDATE @Bookings 
		SET BookingDateTime=DATEADD(hour,DATEDIFF(hour,GETUTCDATE(), GETDATE()),  BookingDateTime);

		--Delete where not relevant
		DELETE bk FROM @Bookings bk WHERE StationID NOT IN(SELECT StationID FROM @Stations WHERE ShipmentStatus=1)

		--SELECT * FROM @Bookings
			INSERT INTO [dbo].[tblShipmentStatusQueue]
					   ([StationID]
					   ,[ActionDate]
					   ,[CurrentStatus]
					   ,[SaveDate]
					   ,[ProcessStatus])
			SELECT 
				bs.StationID,
				bs.BookingDateTime,
				1,
				GETDATE(),
				0
			FROM @Bookings bs
			WHERE NOT EXISTS(SELECT * FROM [dbo].[tblShipmentStatusQueue] qs WHERE qs.StationID=bs.StationID AND qs.CurrentStatus=1)

			UPDATE ts
			SET ts.BookingDate=bs.BookingDateTime
			FROm tblShipment ts INNER JOIN @Bookings bs ON bs.StationID=ts.StationID
		END

		IF EXISTS(SELECT * FROM @Stations WHERE ShipmentStatus=2)
		BEGIN
			DECLARE @CheckIn TABLE(
				StationID VARCHAR(50),
				CheckInDate BIGINT,
				CheckInDateTime DATETIME
			)

			DECLARE @BorderCrossing TABLE(
					CargoID NVARCHAR(50),
					BorderID NVARCHAR(100)
				)

			INSERT INTO @CheckIn(StationID,CheckInDate)
			SELECT StationID,CheckinDate
			FROM OPENJSON(@Msg,'$.data')
			WITH (
				StationID NVARCHAR(100) '$.id',
				CheckinDate BIGINT '$.attributes.checkin.time'
			);

			UPDATE @CheckIn
			SET CheckInDateTime= dateadd(S, CheckInDate, '1970-01-01') AT TIME ZONE 'Central European Standard Time'

			UPDATE @CheckIn 
			SET CheckInDateTime =DATEADD(hour,DATEDIFF(hour,GETUTCDATE(), GETDATE()),  CheckInDateTime );


			INSERT INTO @BorderCrossing(CargoID,BorderID)
			SELECT CargoID,BorderCrossingPoint
			FROM OPENJSON(@Msg,'$.included')
			WITH (
				CargoID NVARCHAR(50) '$.relationships.cargo.data.id',
				BorderCrossingPoint NVARCHAR(100) '$.relationships.borderCrossingPoint.data.id'
			)
			WHERE BorderCrossingPoint IS NOT NULL

			UPDATE tc
			SET tc.BorderCrossingID=bb.BorderID
			FROM [dbo].[tblCargo] tc INNER JOIN @BorderCrossing bb ON bb.CargoID=tc.GLABsID

			--SELECT * FROm @CheckIn
			--Delete where not relevant
			DELETE ck FROM @CheckIn ck WHERE ck.StationID NOT IN(SELECT StationID FROM @Stations s WHERE ShipmentStatus=2)

			INSERT INTO [dbo].[tblShipmentStatusQueue]
						   ([StationID]
						   ,[ActionDate]
						   ,[CurrentStatus]
						   ,[SaveDate]
						   ,[ProcessStatus])
				SELECT 
					cs.StationID,
					cs.CheckInDateTime,
					2,
					GETDATE(),
					0
				FROM @CheckIn cs
				WHERE NOT EXISTS(SELECT * FROM [dbo].[tblShipmentStatusQueue] qs WHERE qs.StationID=cs.StationID AND qs.CurrentStatus=2)
		END

		IF EXISTS(SELECT * FROM @Stations WHERE ShipmentStatus=3)
		BEGIN
			DECLARE @Loading TABLE(
				StationID VARCHAR(50),
				LoadingDate BIGINT,
				LoadingDateTime DATETIME
			)
			INSERT INTO @Loading(StationID,LoadingDate)
			SELECT StationID,LoadingDate
			FROM OPENJSON(@Msg,'$.data')
			WITH (
				StationID NVARCHAR(100) '$.id',
				LoadingDate BIGINT '$.attributes.stage.current.time'
			);

			UPDATE @Loading
			SET LoadingDateTime= dateadd(S, LoadingDate, '1970-01-01') AT TIME ZONE 'Central European Standard Time'

			UPDATE @Loading 
			SET LoadingDateTime =DATEADD(hour,DATEDIFF(hour,GETUTCDATE(), GETDATE()),  LoadingDateTime );

			--Delete where not relevant
			DELETE ld FROM  @Loading ld WHERE ld.StationID NOT IN(SELECT StationID FROM @Stations WHERE ShipmentStatus=3)

			INSERT INTO [dbo].[tblShipmentStatusQueue]
						   ([StationID]
						   ,[ActionDate]
						   ,[CurrentStatus]
						   ,[SaveDate]
						   ,[ProcessStatus])
				SELECT 
					cs.StationID,
					cs.LoadingDateTime,
					3,
					GETDATE(),
					0
				FROM @Loading cs
				WHERE NOT EXISTS(SELECT * FROM [dbo].[tblShipmentStatusQueue] qs WHERE qs.StationID=cs.StationID AND qs.CurrentStatus=3)

		END
		IF EXISTS(SELECT * FROM @Stations WHERE ShipmentStatus=4)
			BEGIN
				DECLARE @Admin TABLE(
					StationID VARCHAR(50),
					AdminDate BIGINT,
					AdminDateTime DATETIME,
					PhoneNumber VARCHAR(50),
					PhoneCountry VARCHAR(10),
					LicensePlateNo1 NVARCHAR(50),
					LicensePlateNo2 NVARCHAR(50)

				)

			DECLARE @Border TABLE(
					CargoID NVARCHAR(50),
					BorderID NVARCHAR(100)
				)

			INSERT INTO @Admin(StationID,AdminDate,PhoneNumber,PhoneCountry,LicensePlateNo1,LicensePlateNo2)
			SELECT StationID,AdminDate,PhoneNumber,PhoneCountry,LicensePlateNo1,LicensePlateNo2
			FROM OPENJSON(@Msg,'$.data')
			WITH (
				StationID NVARCHAR(100) '$.id',
				AdminDate BIGINT '$.attributes.stage.current.time',
				PhoneNumber VARCHAR(50) '$.attributes.driver.phoneNumber',
				PhoneCountry VARCHAR(10) '$.attributes.driver.phoneCountryCode',
				LicensePlateNo1 NVARCHAR(50) '$.attributes.plateNumbers[0]',
				LicensePlateNo2 NVARCHAR(50) '$.attributes.plateNumbers[1]'
			);

			INSERT INTO @Border(CargoID,BorderID)
			SELECT CargoID,BorderCrossingPoint
			FROM OPENJSON(@Msg,'$.included')
			WITH (
				CargoID NVARCHAR(50) '$.relationships.cargo.data.id',
				BorderCrossingPoint NVARCHAR(100) '$.relationships.borderCrossingPoint.data.id'
			)
			WHERE BorderCrossingPoint IS NOT NULL

			UPDATE @Admin
			SET AdminDateTime= dateadd(S, AdminDate, '1970-01-01') AT TIME ZONE 'Central European Standard Time'

			UPDATE @Admin 
			SET AdminDateTime =DATEADD(hour,DATEDIFF(hour,GETUTCDATE(), GETDATE()),  AdminDateTime );

			--Delete where not relevant
			DELETE ad FROM  @Admin ad WHERE ad.StationID NOT IN(SELECT StationID FROM @Stations WHERE ShipmentStatus=4)

	

			DECLARE @Included TABLE(
				DataType VARCHAR(50),
				ID VARCHAR(50),
				loadingQuantityMismatch VARCHAR(10)

			)

			INSERT INTO @Included(DataType,ID,loadingQuantityMismatch)
			SELECT DataType, ID, loadingQuantityMismatch 
			FROM OPENJSON(@Msg,'$.included')
			WITH (
				DataType VARCHAR(50) '$.type',
				ID VARCHAR(50) '$.id',
				loadingQuantityMismatch VARCHAR(10) '$.attributes.loadingQuantityMismatch'
			);


			--UPADTE with values
			/*UPDATE ts
			SET ts.LicensePlate1=id.LicensePlateNo1, ts.LicensePlate2=id.LicensePlateNo2
			FROM tblTransport ts INNER JOIN @Included id ON id.ID=ts.GLABsID
			WHERE id.DataType='shipments'
			*/
			UPDATE tc
			SET tc.QtyMismatchFlg=CASE id.loadingQuantityMismatch WHEN NULL THEN 1 WHEN 'null' THEN 1 WHEN 'true' THEN 1 WHEN 'false' THEN 0 END
			FROM tblCargo tc INNER JOIN @Included id ON id.ID=tc.SourceOperationsID
			WHERE id.DataType='cargoOperations'

			UPDATE tc
			SET tc.QtyMismatchFlg=CASE id.loadingQuantityMismatch WHEN NULL THEN 1 WHEN 'null' THEN 1 WHEN 'true' THEN 1 WHEN 'false' THEN 0 END
			FROM tblCargo tc INNER JOIN @Included id ON id.ID=tc.DestinationOperationsID
			WHERE id.DataType='cargoOperations'

			UPDATE tss
			SET tss.DriverPhone=(adm.PhoneCountry+adm.PhoneNumber),tss.LicensePlate1=adm.LicensePlateNo1, tss.LicensePlate2=adm.LicensePlateNo2
			FROM tblTransport tss INNER JOIN tblShipment ts ON ts.TransportID=tss.TransportNo
			INNER JOIN 	@Admin adm ON adm.StationID=ts.StationID 

			-- Sync mixed pallet assignments (Intercompany destination overrides + Packing List trigger)
			EXECUTE [dbo].[spSyncStationPickingLocationsS4]
				@SiteCode = @SiteCode,
				@Msg      = @Msg;

			INSERT INTO [dbo].[tblShipmentStatusQueue]
						   ([StationID]
						   ,[ActionDate]
						   ,[CurrentStatus]
						   ,[SaveDate]
						   ,[ProcessStatus])
				SELECT 
					cs.StationID,
					cs.AdminDateTime,
					4,
					GETDATE(),
					0
				FROM @Admin cs
				WHERE NOT EXISTS(SELECT * FROM [dbo].[tblShipmentStatusQueue] qs WHERE qs.StationID=cs.StationID AND qs.CurrentStatus=@Status)
				AND NOT EXISTS(SELECT ts.StationID FROm tblShipment ts INNER JOIN tblCargo tc ON tc.TransportID=ts.TransportID AND tc.SourceSiteCode=ts.SiteCode AND tc.QtyMismatchFlg=1 AND ts.StationID=cs.StationID
				UNION
				SELECT ts.StationID FROm tblShipment ts INNER JOIN tblCargo tc ON tc.TransportID=ts.TransportID AND tc.DestinationSiteCode=ts.SiteCode AND tc.QtyMismatchFlg=1 AND ts.StationID=cs.StationID)

				UPDATE tc
				SET tc.BorderCrossingID=bb.BorderID
				FROM [dbo].[tblCargo] tc INNER JOIN @Border bb ON bb.CargoID=tc.GLABsID
		END

		IF EXISTS(SELECT * FROM @Stations WHERE ShipmentStatus=5)
		BEGIN
		
		DECLARE @Arrivals TABLE(
			OperationID VARCHAR(50),
			ArrivalDate BIGINT,
			ArrivalDateTime DATETIME)

        DECLARE @Borders TABLE(
					CargoID NVARCHAR(50),
					BorderID NVARCHAR(100)
				)

		INSERT INTO @Arrivals(OperationID,ArrivalDate)
		SELECT operationid,estimatedArrival
		FROM OPENJSON(@Msg,'$.included')
		WITH (
			operationid VARCHAR(50) '$.id',
			estimatedArrival BIGINT '$.attributes.estimatedArrival'
		);

		INSERT INTO @Borders(CargoID,BorderID)
		SELECT CargoID,BorderCrossingPoint
		FROM OPENJSON(@Msg,'$.included')
		WITH (
			CargoID NVARCHAR(50) '$.relationships.cargo.data.id',
			BorderCrossingPoint NVARCHAR(100) '$.relationships.borderCrossingPoint.data.id'
		)
		WHERE BorderCrossingPoint IS NOT NULL


		UPDATE @Arrivals
		SET ArrivalDateTime= dateadd(S, ArrivalDate, '1970-01-01') AT TIME ZONE 'Central European Standard Time'

		UPDATE @Arrivals 
		SET ArrivalDateTime =DATEADD(hour,DATEDIFF(hour,GETUTCDATE(), GETDATE()),  ArrivalDateTime );

		UPDATE tc
		SET tc.ArrivalDate=ad.ArrivalDateTime
		FROM tblCargo tc INNER JOIN @Arrivals ad ON ad.OperationID= tc.SourceOperationsID

		UPDATE tc
		SET tc.ArrivalDate=ad.ArrivalDateTime
		FROM tblCargo tc INNER JOIN @Arrivals ad ON ad.OperationID= tc.DestinationOperationsID

		--Update Border data
		UPDATE tc
		SET tc.BorderCrossingID=bb.BorderID
		FROM [dbo].[tblCargo] tc INNER JOIN @Borders bb ON bb.CargoID=tc.GLABsID

		--SELECT * FROM @Arrivals


		DECLARE @CheckOut TABLE(
				StationID VARCHAR(50),
				CheckOutDate BIGINT,
				CheckOutDateTime DATETIME
			)
			INSERT INTO @CheckOut(StationID,CheckOutDate)
			SELECT StationID,CheckOutDate
			FROM OPENJSON(@Msg,'$.data')
			WITH (
				StationID NVARCHAR(100) '$.id',
				CheckOutDate BIGINT '$.attributes.stage.current.time'
			);

			UPDATE @CheckOut
			SET CheckOutDateTime= dateadd(S, CheckOutDate, '1970-01-01') AT TIME ZONE 'Central European Standard Time'

			UPDATE @CheckOut 
			SET CheckOutDateTime =DATEADD(hour,DATEDIFF(hour,GETUTCDATE(), GETDATE()),  CheckOutDateTime );

			--Delete where not relevant
			DELETE ck FROM  @CheckOut ck WHERE ck.StationID NOT IN(SELECT StationID FROM @Stations WHERE ShipmentStatus=5)

			INSERT INTO [dbo].[tblShipmentStatusQueue]
						   ([StationID]
						   ,[ActionDate]
						   ,[CurrentStatus]
						   ,[SaveDate]
						   ,[ProcessStatus])
			SELECT 
				cs.StationID,
				cs.CheckOutDateTime,
				5,
				GETDATE(),
				0
			FROM @CheckOut cs
			WHERE NOT EXISTS(SELECT * FROM [dbo].[tblShipmentStatusQueue] qs WHERE qs.StationID=cs.StationID AND qs.CurrentStatus=5)	

		END

		/*
		DECLARE @Stages TABLE(
			StationID VARCHAR(50),
			Stage VARCHAR(20),
			StatusID SMALLINT,
			PhoneNumber VARCHAR(50),
			PhoneCountry VARCHAR(10)
		)
		INSERT INTO @Stages(StationID,Stage,PhoneNumber,PhoneCountry)
		SELECT StationID,ISNULL(Stage,'otw'),PhoneNumber,PhoneCountry
		FROM OPENJSON(@Msg,'$.data')
		WITH (
			StationID NVARCHAR(100) '$.id',
			Stage NVARCHAR(100) '$.attributes.stage.current.name',
			PhoneNumber VARCHAR(50) '$.attributes.driver.phoneNumber',
			PhoneCountry VARCHAR(10) '$.attributes.driver.phoneCountryCode'

		);


		UPDATE st
		SET st.StatusID=tss.id
		FROM @Stages st INNER JOIN tblShipmentStatus tss ON tss.StatusName=st.Stage

		DECLARE @QtyMismatch TABLE(
			DataType VARCHAR(50),
			ID VARCHAR(50),
			loadingQuantityMismatch VARCHAR(10)
		)
		INSERT INTO @QtyMismatch(DataType,ID,loadingQuantityMismatch)
		SELECT DataType, ID, loadingQuantityMismatch
		FROM OPENJSON(@Msg,'$.included')
		WITH (
			DataType VARCHAR(50) '$.type',
			ID VARCHAR(50) '$.id',
			loadingQuantityMismatch VARCHAR(10) '$.attributes.loadingQuantityMismatch'
		);

		UPDATE tc
		SET tc.QtyMismatchFlg=CASE qm.loadingQuantityMismatch WHEN NULL THEN NULL WHEN 'true' THEN 1 WHEN 'false' THEN 0 END
		FROM tblCargo tc INNER JOIN @QtyMismatch qm ON qm.ID=tc.CargoOperationsID

		UPDATE tss
		SET tss.ShipmentStatus=sta.StatusID,tss.SAPStatus=
		CASE WHEN EXISTS(SELECT tc.id FROM tblCargo tc WHERE tc.TransportID=tss.TransportID AND (QtyMismatchFlg<>0)) THEN NULL ELSE 0 END,
		tss.DriverPhone=(sta.PhoneCountry+sta.PhoneNumber)
		FROM tblShipment tss INNER JOIN @Stages sta ON
		sta.StationID=tss.StationID --AND sta.StatusID<>tss.ShipmentStatus 
		*/
		IF(@Page=1)
		BEGIN
			SELECT @MaxPage=PageNo
			FROM OPENJSON(@Msg)
			WITH (
				PageNo SMALLINT '$.meta.pagination.pageTotal'
			);
					   
			IF(@MaxPage>1)
			BEGIN
				DECLARE @NextPage SMALLINT = 2
				--Loop for further pages without mutating @Page so LastRunDate updates only after all pages finish
				WHILE(@NextPage<=@MaxPage)
				BEGIN
					EXECUTE [dbo].[spListCargoS4]
						@SiteCode=@SiteCode,
						@Status=@Status,
						@Page=@NextPage,
						@SuccessFlg=@SuccessFlg
					SET @NextPage=@NextPage+1
				END
			END

		END
END
	SET @Msg='Success'
	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg,ProcessID,TransferOut)
	SELECT 'spListCargo','@SiteCode='+@SiteCode+',@Status='+CAST(@Status AS varchar(10))+',@Page='+CAST(@Page AS varchar(10)),'',@Msg,1,13,@TransferID
	
	IF(@Page=1)
	BEGIN
		IF EXISTS(SELECT * FROM tblShipmentStatusExecution sse WHERE sse.id=@Status AND sse.SiteCode=@SiteCode)
		BEGIN
			UPDATE sse
			SET sse.LastRunDate=GETDATE()
			FROM tblShipmentStatusExecution sse WHERE sse.id=@Status AND sse.SiteCode=@SiteCode
		END
		ELSE
		BEGIN
			INSERT INTO tblShipmentStatusExecution
			SELECT @Status,@SiteCode,GETDATE()
		END
	END
	SET @SuccessFlg=1
END TRY
BEGIN CATCH
	SELECT @Msg=ERROR_MESSAGE()
	SELECT @TransferID=IDENT_CURRENT('tblTransferOut')

	INSERT INTO tblLog(SPName,Inparams,Outparams,Msg,SuccessFlg,ProcessID,TransferOut)
	SELECT 'spListCargo','@SiteCode='+@SiteCode+',@Status='+CAST(@Status AS varchar(10))+',@Page='+CAST(@Page AS varchar(10)),'',@Msg,0,13,@TransferID
	SET @SuccessFlg=0
END CATCH
END
GO

PRINT 'Step 3.8: Deploying spGetStationHistory (v1.02)...';
GO

/****** Object:  StoredProcedure [dbo].[spGetStationHistory] ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
-- =============================================
-- Description: Fetch station stage/picking history, profileUsers, and booking creator metadata from GLABs
-- Version History:
-- v1.00 - Initial version
-- v1.02 - 2026-11-17 - Feature 3: Include stationBookings & stationBookings.creator;
--                      Restrict tblShipmentHistory to stationStages/pickingWorks only;
--                      Populate tblUsers (UserType, InternalFlg preserving manual overrides)
--                      and tblShipment (BookingUserID, BookingCreatedAt, BookingMethod).
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[spGetStationHistory](
	@SiteCode VARCHAR(10),
	@StationID VARCHAR(50),
	@Page SMALLINT,
	@SuccessFlg BIT OUT
)
AS 
BEGIN
	SET NOCOUNT ON;

	DECLARE @TransferType SMALLINT = 23,
			@URL NVARCHAR(1000),
			@Header NVARCHAR(MAX),
			@MsgType VARCHAR(100) = '',
			@MsgMethod VARCHAR(100) = 'GET',
			@ResponseAccept VARCHAR(100) = 'application/json',
			@Msg NVARCHAR(MAX),
			@Token VARCHAR(100),
			@TransferID INT,
			@CurrentBookingID VARCHAR(50),
			@BookingMethod VARCHAR(50),
			@BookingUserID VARCHAR(50),
			@BookingCreatedAt DATETIME,
			@MeasuredNetWeight NUMERIC(18,3);

	SELECT @URL = tcpr.[url] + 'api/' + tcpr.[profile id] + '/stations/' + @StationID + '?include=stages,pickingWorks,stages.creator,pickingWorks.creator,stationBookings,stationBookings.creator,currentBooking,currentBooking.creator'
	FROM [dbo].[tblClientParams] tcpr
	WHERE tcpr.SiteCode = @SiteCode;

	-- TOKEN
	EXECUTE spGetToken
		@SiteCode = @SiteCode,
		@Token = @Token OUT,
		@SuccessFlg = @SuccessFlg OUT;

	IF (@SuccessFlg = 0)
	BEGIN
		SET @Msg = 'Token Request Failed';
		INSERT INTO tblLog (SPName, Inparams, Outparams, Msg, SuccessFlg, ProcessID)
		SELECT 'spGetStationHistory', '@SiteCode=' + ISNULL(@SiteCode, '') + ',@StationID=' + ISNULL(@StationID, '') + ',@Page=' + CAST(@Page AS VARCHAR(10)), '', @Msg, 0, 28;
		RETURN;
	END

	SET @Header = 'Authorization: Bearer ' + @Token + '&';

	BEGIN TRY
		-- Insert Transfer
		INSERT INTO tblTransferOut (TransferType, URL, Header, Body, MsgType, MsgMethod, ResponseAccept, Status)
		SELECT @TransferType, @URL, @Header, '', @MsgType, @MsgMethod, @ResponseAccept, 0;

		SELECT @TransferID = SCOPE_IDENTITY();

		-- Execute Webrequest
		EXECUTE spSendWebRequest @TransferID = @TransferID, @SuccessFlg = @SuccessFlg OUT;

		IF (@SuccessFlg = 0)
		BEGIN
			SET @Msg = 'WebRequest Failed';
			INSERT INTO tblLog (SPName, Inparams, Outparams, Msg, SuccessFlg, ProcessID)
			SELECT 'spGetStationHistory', '@SiteCode=' + ISNULL(@SiteCode, '') + ',@StationID=' + ISNULL(@StationID, '') + ',@Page=' + CAST(@Page AS VARCHAR(10)), '', @Msg, 0, 28;
			RETURN;
		END

		SELECT @Msg = tou.ReturnMsg FROM tblTransferOut tou WHERE id = @TransferID;

		-- Update History
		DELETE FROM tblShipmentHistory WHERE StationID = @StationID;

		INSERT INTO tblShipmentHistory (SiteCode, StationID, ChangeID, StageFlg, ChangeDate, UserID, Status)
		SELECT
			@SiteCode,
			@StationID,
			j.ID,
			CASE j.DataType WHEN 'stationStages' THEN 1 ELSE 0 END,
			CAST(DATEADD(SECOND, j.CreatedAt, '1970-01-01') AT TIME ZONE 'UTC' AT TIME ZONE 'Central European Standard Time' AS DATETIME),
			j.UserID,
			j.AttributeName
		FROM OPENJSON(@Msg, '$.included')
		WITH (
			DataType      VARCHAR(50)  '$.type',
			ID            VARCHAR(50)  '$.id',
			AttributeName VARCHAR(30)  '$.attributes.name',
			CreatedAt     BIGINT       '$.attributes.createdAt',
			Revoked       NVARCHAR(50) '$.attributes.revoked',
			UserID        VARCHAR(50)  '$.relationships.creator.data.id'
		) j
		WHERE j.DataType IN ('stationStages', 'pickingWorks')
		  AND ISNULL(j.Revoked, '') <> 'true'
		ORDER BY j.CreatedAt;

		-- Parse & Update Users
		DECLARE @User TABLE (
			ID        VARCHAR(50),
			UserType  VARCHAR(50),
			FirstName NVARCHAR(200),
			LastName  NVARCHAR(200),
			Email     NVARCHAR(200),
			Position  NVARCHAR(200)
		);

		INSERT INTO @User (ID, UserType, FirstName, LastName, Email, Position)
		SELECT DISTINCT ID, UserType, FirstName, LastName, Email, Position
		FROM OPENJSON(@Msg, '$.included')
		WITH (
			DataType  VARCHAR(50)   '$.type',
			ID        VARCHAR(50)   '$.id',
			UserType  VARCHAR(50)   '$.attributes.type',
			FirstName NVARCHAR(200) '$.attributes.firstName',
			LastName  NVARCHAR(200) '$.attributes.lastName',
			Email     NVARCHAR(200) '$.attributes.email',
			Position  NVARCHAR(200) '$.attributes.position'
		)
		WHERE DataType = 'profileUsers'
		  AND ID IS NOT NULL;

		INSERT INTO tblUsers (SiteCode, ProfileUserID, FirstName, LastName, Position, Email, UserType, InternalFlg)
		SELECT
			@SiteCode,
			u.ID,
			u.FirstName,
			u.LastName,
			u.Position,
			u.Email,
			u.UserType,
			CASE
				WHEN u.Email LIKE '%@cemix.%' OR u.Email LIKE '%@lasselsberger.%' THEN 1
				ELSE 0
			END
		FROM @User u
		WHERE NOT EXISTS (SELECT 1 FROM tblUsers tu WHERE tu.ProfileUserID = u.ID);

		UPDATE tu
		SET
			tu.FirstName   = us.FirstName,
			tu.LastName    = us.LastName,
			tu.Position    = us.Position,
			tu.Email       = us.Email,
			tu.UserType    = us.UserType,
			tu.InternalFlg = ISNULL(
								tu.InternalFlg,
								CASE
									WHEN us.Email LIKE '%@cemix.%' OR us.Email LIKE '%@lasselsberger.%' THEN 1
									ELSE 0
								END
							 )
		FROM tblUsers tu
		INNER JOIN @User us ON us.ID = tu.ProfileUserID
		WHERE ISNULL(tu.FirstName, '') <> ISNULL(us.FirstName, '')
		   OR ISNULL(tu.LastName, '')  <> ISNULL(us.LastName, '')
		   OR ISNULL(tu.Position, '')  <> ISNULL(us.Position, '')
		   OR ISNULL(tu.Email, '')     <> ISNULL(us.Email, '')
		   OR ISNULL(tu.UserType, '')  <> ISNULL(us.UserType, '')
		   OR tu.InternalFlg IS NULL;

		-- Extract Booking Metadata (currentBooking / stationBookings) & Weighbridge Net Weight
		SET @CurrentBookingID  = JSON_VALUE(@Msg, '$.data.relationships.currentBooking.data.id');
		SET @BookingMethod     = JSON_VALUE(@Msg, '$.data.attributes.booking.method');
		SET @MeasuredNetWeight = ABS(TRY_CAST(JSON_VALUE(@Msg, '$.data.attributes.weights.net') AS NUMERIC(18,3)));

		SELECT TOP 1
			@BookingUserID    = sb.CreatorID,
			@BookingCreatedAt = CASE
									WHEN sb.CreatedAt IS NOT NULL
									THEN CAST(DATEADD(SECOND, sb.CreatedAt, '1970-01-01') AT TIME ZONE 'UTC' AT TIME ZONE 'Central European Standard Time' AS DATETIME)
									ELSE NULL
								END
		FROM OPENJSON(@Msg, '$.included')
		WITH (
			DataType  VARCHAR(50) '$.type',
			ID        VARCHAR(50) '$.id',
			CreatedAt BIGINT      '$.attributes.createdAt',
			CreatorID VARCHAR(50) '$.relationships.creator.data.id'
		) sb
		WHERE sb.DataType = 'stationBookings'
		ORDER BY
			CASE WHEN sb.ID = @CurrentBookingID THEN 0 ELSE 1 END,
			sb.CreatedAt DESC;

		IF @BookingUserID IS NULL
		BEGIN
			SELECT TOP 1
				@BookingUserID = sb.CreatorID
			FROM OPENJSON(@Msg, '$.included')
			WITH (
				DataType  VARCHAR(50) '$.type',
				CreatedAt BIGINT      '$.attributes.createdAt',
				CreatorID VARCHAR(50) '$.relationships.creator.data.id'
			) sb
			WHERE sb.DataType = 'stationBookings'
			  AND sb.CreatorID IS NOT NULL
			ORDER BY sb.CreatedAt DESC;
		END

		UPDATE dbo.tblShipment
		SET
			BookingUserID     = @BookingUserID,
			BookingCreatedAt  = @BookingCreatedAt,
			BookingMethod     = @BookingMethod,
			MeasuredNetWeight = @MeasuredNetWeight
		WHERE StationID = @StationID;

		INSERT INTO tblLog (SPName, Inparams, Outparams, Msg, SuccessFlg, ProcessID)
		SELECT 'spGetStationHistory', '@SiteCode=' + ISNULL(@SiteCode, '') + ',@StationID=' + ISNULL(@StationID, '') + ',@Page=' + CAST(@Page AS VARCHAR(10)), '', @Msg, 1, 28;

		SET @SuccessFlg = 1;
	END TRY
	BEGIN CATCH
		SELECT @Msg = ERROR_MESSAGE();
		INSERT INTO tblLog (SPName, Inparams, Outparams, Msg, SuccessFlg, ProcessID)
		SELECT 'spGetStationHistory', '@SiteCode=' + ISNULL(@SiteCode, '') + ',@StationID=' + ISNULL(@StationID, '') + ',@Page=' + CAST(@Page AS VARCHAR(10)), '', @Msg, 0, 28;
		SET @SuccessFlg = 0;
	END CATCH
END
GO

PRINT 'Step 3.9: Deploying spSaveStationHistory (v1.02)...';
GO

/****** Object:  StoredProcedure [dbo].[spSaveStationHistory] ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
-- =============================================
-- Description: Compute station statistics from tblShipmentHistory and save to tblShipmentStat
-- Version History:
-- v1.00 - Initial version
-- v1.03 - 2026-11-18 - Feature 3 & Accurate Weight Statistics:
--                      1) Persist BookingUserID, InternalBookingFlg, BookingCreatedAt, BookingMethod.
--                      2) Prevent duplicate tblShipmentStat rows on merged transports (SELECT TOP 1 + DISTINCT TransportID).
--                      3) Exclude cancelled/deleted cargos & items (Status NOT IN (-1, 3)) from weight & colli sums.
--                      4) Compute exact proportional WeightPrepared (KG) from tblPickingItem (with remainder fallback).
--                      5) Persist GLABs weighbridge MeasuredNetWeight and apply fallback when SAP cargo is absent or >60t blanket PO.
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[spSaveStationHistory](
	@StationID VARCHAR(50)
)
AS 
BEGIN
	SET NOCOUNT ON;

	BEGIN TRY	
		DELETE FROM tblShipmentStat WHERE StationID = @StationID;
		DELETE FROM tblShipmentLog WHERE StationID = @StationID;

		-- Insert Picking (StageFlg=0, Status='inprogress') and Loading (StageFlg=1, Status='loading') start events in one pass
		INSERT INTO tblShipmentLog (SiteCode, StationID, PickingFlg, LoadingFlg, StartID, StartDate, UserID, ExcludeFlg)
		SELECT
			tbh.SiteCode,
			tbh.StationID,
			CASE WHEN tbh.StageFlg = 0 THEN 1 ELSE 0 END AS PickingFlg,
			CASE WHEN tbh.StageFlg = 1 THEN 1 ELSE 0 END AS LoadingFlg,
			tbh.id,
			tbh.ChangeDate,
			tbh.UserID,
			0
		FROM tblShipmentHistory tbh
		WHERE tbh.StationID = @StationID
		  AND (
			  (tbh.StageFlg = 0 AND tbh.Status = 'inprogress')
			  OR (tbh.StageFlg = 1 AND tbh.Status = 'loading')
		  );

		-- Match each start event with the next chronological event of the same StageFlg
		UPDATE tsl
		SET
			tsl.EndID      = CASE
								 WHEN tsl.PickingFlg = 1 AND nextEvt.Status = 'closed' THEN nextEvt.id
								 WHEN tsl.LoadingFlg = 1 AND nextEvt.Status IN ('administration', 'closed') THEN nextEvt.id
								 ELSE NULL
							 END,
			tsl.EndDate    = CASE
								 WHEN tsl.PickingFlg = 1 AND nextEvt.Status = 'closed' THEN nextEvt.ChangeDate
								 WHEN tsl.LoadingFlg = 1 AND nextEvt.Status IN ('administration', 'closed') THEN nextEvt.ChangeDate
								 ELSE NULL
							 END,
			tsl.LogTime    = CASE
								 WHEN (tsl.PickingFlg = 1 AND nextEvt.Status = 'closed')
								   OR (tsl.LoadingFlg = 1 AND nextEvt.Status IN ('administration', 'closed'))
								 THEN DATEDIFF(MINUTE, tsl.StartDate, nextEvt.ChangeDate)
								 ELSE NULL
							 END,
			tsl.ExcludeFlg = CASE
								 WHEN (tsl.PickingFlg = 1 AND nextEvt.Status = 'closed')
								   OR (tsl.LoadingFlg = 1 AND nextEvt.Status IN ('administration', 'closed'))
								 THEN 0
								 ELSE 1
							 END
		FROM tblShipmentLog tsl
		OUTER APPLY (
			SELECT TOP 1 tbh.id, tbh.ChangeDate, tbh.Status
			FROM tblShipmentHistory tbh
			WHERE tbh.StationID = tsl.StationID
			  AND tbh.id > tsl.StartID
			  AND (
				  (tsl.PickingFlg = 1 AND tbh.StageFlg = 0)
				  OR (tsl.LoadingFlg = 1 AND tbh.StageFlg = 1)
			  )
			ORDER BY tbh.id ASC
		) nextEvt
		WHERE tsl.StationID = @StationID;

		-- Aggregate Stage timestamps in a single scan of tblShipmentHistory
		DECLARE @MinWaitingDate DATETIME,
				@MinLoadingDate DATETIME,
				@MaxAdminDate   DATETIME,
				@MaxClosedDate  DATETIME,
				@PickingTime    SMALLINT,
				@LoadingTime    SMALLINT;

		SELECT
			@MinWaitingDate = MIN(CASE WHEN tbh.Status = 'waiting'        THEN tbh.ChangeDate END),
			@MinLoadingDate = MIN(CASE WHEN tbh.Status = 'loading'        THEN tbh.ChangeDate END),
			@MaxAdminDate   = MAX(CASE WHEN tbh.Status = 'administration' THEN tbh.ChangeDate END),
			@MaxClosedDate  = MAX(CASE WHEN tbh.Status = 'closed'         THEN tbh.ChangeDate END)
		FROM tblShipmentHistory tbh
		WHERE tbh.StationID = @StationID
		  AND tbh.StageFlg = 1;

		-- Aggregate PickingTime & LoadingTime in a single scan of tblShipmentLog
		SELECT
			@PickingTime = SUM(CASE WHEN tsl.PickingFlg = 1 THEN tsl.LogTime END),
			@LoadingTime = SUM(CASE WHEN tsl.LoadingFlg = 1 THEN tsl.LogTime END)
		FROM tblShipmentLog tsl
		WHERE tsl.StationID = @StationID
		  AND ISNULL(tsl.ExcludeFlg, 0) = 0;

		-- Aggregate Outbound and Inbound Cargo metrics (deduplicated across merged transports & excluding deleted cargos)
		DECLARE @ColliIn           INT           = 0,
				@WeightIn          NUMERIC(18,3) = 0,
				@ColliOut          INT           = 0,
				@WeightOut         NUMERIC(18,3) = 0,
				@PackageOut        SMALLINT      = 0,
				@WeightPrepared    NUMERIC(18,3) = 0,
				@MeasuredNetWeight NUMERIC(18,3) = NULL,
				@PrimaryTemplateID INT           = NULL;

		DECLARE @StationTransports TABLE (
			TransportID VARCHAR(100),
			SiteCode    VARCHAR(10),
			PRIMARY KEY (TransportID, SiteCode)
		);

		INSERT INTO @StationTransports (TransportID, SiteCode)
		SELECT DISTINCT ts.TransportID, ts.SiteCode
		FROM dbo.tblShipment ts
		WHERE ts.StationID = @StationID
		  AND ts.TransportID IS NOT NULL
		  AND ts.SiteCode IS NOT NULL;

		SELECT TOP 1
			@MeasuredNetWeight = MAX(ts.MeasuredNetWeight) OVER (),
			@PrimaryTemplateID = ts.SAPTemplateID
		FROM dbo.tblShipment ts
		WHERE ts.StationID = @StationID
		ORDER BY ts.id ASC;

		SELECT
			@ColliOut   = ISNULL(SUM(tc.Colli), 0),
			@WeightOut  = ISNULL(SUM(tc.Weight), 0),
			@PackageOut = ISNULL(SUM(ci.PickedCount), 0)
		FROM @StationTransports st
		INNER JOIN dbo.tblCargo tc
			ON tc.TransportID = st.TransportID
		   AND tc.SourceSiteCode = st.SiteCode
		OUTER APPLY (
			SELECT COUNT(*) AS PickedCount
			FROM dbo.tblCargoItem ci
			WHERE ci.DeliveryNo = tc.DeliveryNo
			  AND ci.TransportID = st.TransportID
			  AND ci.PickingFlg = 1
			  AND ISNULL(ci.SourceStatus, 0) NOT IN (-1, 3)
		) ci
		WHERE ISNULL(tc.Status, 0) NOT IN (-1, 3);

		SELECT
			@ColliIn  = ISNULL(SUM(tc.Colli), 0),
			@WeightIn = ISNULL(SUM(tc.Weight), 0)
		FROM @StationTransports st
		INNER JOIN dbo.tblCargo tc
			ON tc.TransportID = st.TransportID
		   AND tc.DestinationSiteCode = st.SiteCode
		WHERE ISNULL(tc.Status, 0) NOT IN (-1, 3);

		-- Weighbridge fallback for blanket PO inbound weights (>60,000 kg) or manual GLABs shipments without tblCargo
		IF @WeightIn > 60000 AND ISNULL(@MeasuredNetWeight, 0) > 0
		BEGIN
			SET @WeightIn = @MeasuredNetWeight;
		END
		ELSE IF @WeightIn = 0 AND @WeightOut = 0 AND ISNULL(@MeasuredNetWeight, 0) > 0
		BEGIN
			IF ISNULL(@PrimaryTemplateID, 1) = 2
				SET @WeightIn = @MeasuredNetWeight;
			ELSE
				SET @WeightOut = @MeasuredNetWeight;
		END

		-- Exact picked weight (WeightPrepared, in KG): prefer tablet tblPickingItem breakdown, else proportional remainder
		IF OBJECT_ID('[dbo].[tblPickingItem]', 'U') IS NOT NULL
		   AND EXISTS (SELECT 1 FROM dbo.tblPickingItem pi WHERE pi.StationID = @StationID AND pi.Qty > 0)
		BEGIN
			SELECT
				@WeightPrepared = ISNULL(SUM(
					CASE
						WHEN ISNULL(ci.Qty, 0) > 0
						THEN (pi.Qty / ci.Qty) * ISNULL(NULLIF(ci.GrossWeight, 0), ISNULL(ci.NetWeight, 0))
						ELSE 0
					END
				), 0)
			FROM dbo.tblPickingItem pi
			INNER JOIN dbo.tblCargoItem ci ON ci.id = pi.CargoItemID
			WHERE pi.StationID = @StationID
			  AND pi.Qty > 0;
		END
		ELSE
		BEGIN
			SELECT
				@WeightPrepared = ISNULL(SUM(
					CASE
						WHEN ISNULL(ci.Qty, 0) > 0 THEN
							(
								CASE
									WHEN ISNULL(ci.PalletQty, 0) > 0 AND ci.Qty > ci.PalletQty AND (ci.Qty % ci.PalletQty) > 0
									THEN (ci.Qty % ci.PalletQty)
									ELSE ci.Qty
								END / ci.Qty
							) * ISNULL(NULLIF(ci.GrossWeight, 0), ISNULL(ci.NetWeight, 0))
						ELSE 0
					END
				), 0)
			FROM @StationTransports st
			INNER JOIN dbo.tblCargo tc
				ON tc.TransportID = st.TransportID
			   AND tc.SourceSiteCode = st.SiteCode
			INNER JOIN dbo.tblCargoItem ci
				ON ci.TransportID = tc.TransportID
			   AND ci.DeliveryNo = tc.DeliveryNo
			WHERE ISNULL(tc.Status, 0) NOT IN (-1, 3)
			  AND ISNULL(ci.SourceStatus, 0) NOT IN (-1, 3)
			  AND ci.PickingFlg = 1;
		END

		-- Insert strictly 1 row per StationID (prevents double-counting when multiple transports are merged)
		INSERT INTO tblShipmentStat (
			SiteCode, StationID, ShipmentDate, Latency,
			PickingTime, WaitingTime, LoadingTime, CheckOutTime,
			ColliIn, WeightIn, ColliOut, WeightOut, PackagePrepared,
			BookingUserID, InternalBookingFlg, BookingCreatedAt, BookingMethod,
			WeightPrepared, MeasuredNetWeight
		)
		SELECT TOP 1
			ts.SiteCode,
			ts.StationID,
			@MinLoadingDate,
			DATEDIFF(MINUTE, ts.BookingDate, @MinWaitingDate),
			@PickingTime,
			DATEDIFF(MINUTE, @MinWaitingDate, @MinLoadingDate),
			@LoadingTime,
			DATEDIFF(MINUTE, ISNULL(@MaxAdminDate, @MinLoadingDate), @MaxClosedDate),
			@ColliIn,
			@WeightIn,
			@ColliOut,
			@WeightOut,
			@PackageOut,
			ts.BookingUserID,
			bu.InternalFlg,
			ts.BookingCreatedAt,
			ts.BookingMethod,
			@WeightPrepared,
			@MeasuredNetWeight
		FROM tblShipment ts
		OUTER APPLY (
			SELECT TOP 1 tu.InternalFlg
			FROM dbo.tblUsers tu
			WHERE tu.ProfileUserID = ts.BookingUserID
			ORDER BY tu.id DESC
		) bu
		WHERE ts.StationID = @StationID
		ORDER BY
			CASE WHEN ts.BookingUserID IS NOT NULL THEN 0 ELSE 1 END,
			CASE WHEN ts.BookingDate IS NOT NULL THEN 0 ELSE 1 END,
			ts.id ASC;

		UPDATE tblShipment
		SET HistoryFlg = 1
		WHERE StationID = @StationID;
	END TRY
	BEGIN CATCH
		UPDATE tblShipment
		SET HistoryFlg = 0
		WHERE StationID = @StationID;
	END CATCH
END
GO


/*====================================================================================================
  PHASE 5B: DEPLOY DIAGNOSTIC HELPER [dbo].[spTestWebRequest]
====================================================================================================*/
USE [Middleware_prod];
GO

/****** Object:  StoredProcedure [dbo].[spTestWebRequest]    Script Date: 2026. 11. 18. ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
-- ============================================================================
-- Author:      Middleware Diagnostic Tool
-- Create date: 2026-11-18
-- Version:     v1.00
-- Description: Executes any ad-hoc HTTP/GLABs API request via spSendWebRequestCLR
--              without touching operational Middleware queues/tables, and returns:
--                1) HTTP status, resolved URL, raw ResponseBody, and a clickable
--                   untruncated XML wrapper for SSMS Grid View.
--                2) Optional breakdown of $.data[].relationships and $.included[]
--                   (type, id, attributes, relationships) when @InspectJsonFlg = 1.
-- ============================================================================
CREATE OR ALTER PROCEDURE [dbo].[spTestWebRequest](
	@SiteCode       VARCHAR(15)   = NULL,               -- e.g. 'H311', 'H312', 'H314', 'H315' (auto-fetches GLABs URL & Bearer token)
	@EndpointOrUrl  NVARCHAR(1000),                     -- Relative GLABs path (e.g. 'stations/ST123?include=...') OR full 'https://...' URL
	@Method         NVARCHAR(20)  = N'GET',             -- 'GET', 'POST', 'PATCH', 'PUT', 'DELETE'
	@Body           NVARCHAR(MAX) = N'',                -- Optional JSON/XML request body
	@ContentType    NVARCHAR(100) = N'',                -- e.g. 'application/vnd.api+json' or 'application/json'
	@Accept         NVARCHAR(100) = N'application/json',
	@CustomHeader   NVARCHAR(MAX) = NULL,               -- Optional override header (format: 'Key: Value&Key2: Value2&')
	@InspectJsonFlg BIT           = 1,                  -- 1 = Also output parsed $.data relationships & $.included[] rows if JSON
	@ResponseOut    NVARCHAR(MAX) = NULL OUTPUT,        -- Optional OUTPUT parameter for programmatic scripting
	@StatusCodeOut  INT           = NULL OUTPUT
)
AS
BEGIN
	SET NOCOUNT ON;

	DECLARE @ResolvedURL NVARCHAR(1000),
			@Header      NVARCHAR(MAX),
			@Token       VARCHAR(200),
			@TokenOk     BIT = 1,
			@StatusCode  INT,
			@StatusDesc  NVARCHAR(MAX),
			@RetMsg      NVARCHAR(MAX),
			@TrimPath    NVARCHAR(1000) = LTRIM(RTRIM(ISNULL(@EndpointOrUrl, N'')));

	IF @TrimPath = N''
	BEGIN
		RAISERROR('Parameter @EndpointOrUrl cannot be empty.', 16, 1);
		RETURN;
	END

	-- 1. Resolve URL (full https:// URL vs relative GLABs endpoint using tblClientParams)
	IF @TrimPath LIKE N'http://%' OR @TrimPath LIKE N'https://%'
	BEGIN
		SET @ResolvedURL = @TrimPath;
	END
	ELSE
	BEGIN
		IF ISNULL(LTRIM(RTRIM(@SiteCode)), '') = ''
		BEGIN
			RAISERROR('When @EndpointOrUrl is a relative path, @SiteCode (e.g. ''H311'') is required.', 16, 1);
			RETURN;
		END

		IF LEFT(@TrimPath, 1) = N'/'
			SET @TrimPath = SUBSTRING(@TrimPath, 2, LEN(@TrimPath));

		SELECT
			@ResolvedURL = tcpr.[url]
				+ CASE WHEN RIGHT(tcpr.[url], 1) = '/' THEN '' ELSE '/' END
				+ CASE
					WHEN @TrimPath LIKE N'api/%' THEN @TrimPath
					ELSE 'api/' + tcpr.[profile id] + '/' + @TrimPath
				  END
		FROM [dbo].[tblClientParams] tcpr
		WHERE tcpr.SiteCode = @SiteCode;

		IF ISNULL(@ResolvedURL, N'') = N''
		BEGIN
			RAISERROR('SiteCode [%s] not found or has empty URL in tblClientParams.', 16, 1, @SiteCode);
			RETURN;
		END
	END

	-- 2. Resolve Authorization / Custom Header
	IF @CustomHeader IS NOT NULL
	BEGIN
		SET @Header = @CustomHeader;
	END
	ELSE IF ISNULL(LTRIM(RTRIM(@SiteCode)), '') <> ''
	BEGIN
		EXECUTE [dbo].[spGetToken]
			@SiteCode   = @SiteCode,
			@Token      = @Token OUT,
			@SuccessFlg = @TokenOk OUT;

		IF @TokenOk = 0 OR ISNULL(@Token, '') = ''
		BEGIN
			SELECT
				-1 AS StatusCode,
				N'spGetToken failed for SiteCode=' + ISNULL(@SiteCode, '') AS StatusDesc,
				@ResolvedURL AS ResolvedURL,
				0 AS ResponseLength,
				NULL AS ResponseBody,
				NULL AS ClickableFullResponseXml;
			RETURN;
		END

		SET @Header = N'Authorization: Bearer ' + @Token + N'&';
	END
	ELSE
	BEGIN
		SET @Header = N'';
	END

	IF ISNULL(@ContentType, N'') = N'' AND @Method IN (N'POST', N'PATCH', N'PUT') AND ISNULL(@Body, N'') <> N''
	BEGIN
		SET @ContentType = N'application/json';
	END

	-- 3. Execute HTTP Request directly via CLR (no tblTransferOut pollution)
	BEGIN TRY
		EXECUTE [dbo].[spSendWebRequestCLR]
			@URL            = @ResolvedURL,
			@Header         = @Header,
			@Msg            = @Body,
			@ResponseAccept = @Accept,
			@MsgType        = @ContentType,
			@MsgMethod      = @Method,
			@StatusCode     = @StatusCode OUT,
			@StatusDesc     = @StatusDesc OUT,
			@RetMsg         = @RetMsg OUT;
	END TRY
	BEGIN CATCH
		SET @StatusCode = -999;
		SET @StatusDesc = ERROR_MESSAGE();
		SET @RetMsg     = ERROR_MESSAGE();
	END CATCH

	SET @ResponseOut   = @RetMsg;
	SET @StatusCodeOut = @StatusCode;

	-- 4. Result Set 1: Summary + Raw Response + Untruncated Clickable XML cell for SSMS
	SELECT
		@StatusCode AS StatusCode,
		@StatusDesc AS StatusDesc,
		@Method AS HttpMethod,
		@SiteCode AS SiteCode,
		@ResolvedURL AS ResolvedURL,
		LEN(@RetMsg) AS ResponseLength,
		@RetMsg AS ResponseBody,
		(
			SELECT REPLACE(ISNULL(@RetMsg, N''), N'?>', N'? >') AS [processing-instruction(response)]
			FOR XML PATH(''), TYPE
		) AS ClickableFullResponseXml;

	-- 5. Result Set 2 & 3: JSON:API Structure Inspector (when @InspectJsonFlg = 1 and valid JSON)
	IF @InspectJsonFlg = 1 AND ISJSON(@RetMsg) = 1
	BEGIN
		-- 5a. Inspect $.data (supports both single resource object and array of resources)
		IF JSON_QUERY(@RetMsg, '$.data') IS NOT NULL
		BEGIN
			IF LEFT(LTRIM(JSON_QUERY(@RetMsg, '$.data')), 1) = N'['
			BEGIN
				SELECT
					N'$.data[' + CAST(d.[key] AS NVARCHAR(10)) + N']' AS JsonPath,
					JSON_VALUE(d.[value], '$.type') AS DataType,
					JSON_VALUE(d.[value], '$.id') AS ID,
					JSON_QUERY(d.[value], '$.attributes') AS AttributesJson,
					JSON_QUERY(d.[value], '$.relationships') AS RelationshipsJson
				FROM OPENJSON(@RetMsg, '$.data') d;
			END
			ELSE
			BEGIN
				SELECT
					N'$.data' AS JsonPath,
					JSON_VALUE(@RetMsg, '$.data.type') AS DataType,
					JSON_VALUE(@RetMsg, '$.data.id') AS ID,
					JSON_QUERY(@RetMsg, '$.data.attributes') AS AttributesJson,
					JSON_QUERY(@RetMsg, '$.data.relationships') AS RelationshipsJson;
			END
		END

		-- 5b. Inspect $.included[] (lists every included entity type, id, attributes, relationships)
		IF JSON_QUERY(@RetMsg, '$.included') IS NOT NULL
		BEGIN
			SELECT
				CAST(inc.[key] AS INT) AS IncludedIdx,
				JSON_VALUE(inc.[value], '$.type') AS DataType,
				JSON_VALUE(inc.[value], '$.id') AS ID,
				JSON_QUERY(inc.[value], '$.attributes') AS AttributesJson,
				JSON_QUERY(inc.[value], '$.relationships') AS RelationshipsJson,
				inc.[value] AS RawIncludedJson
			FROM OPENJSON(@RetMsg, '$.included') inc
			ORDER BY
				CASE
					WHEN JSON_VALUE(inc.[value], '$.type') LIKE '%picking%'
					  OR JSON_VALUE(inc.[value], '$.type') LIKE '%Location%' THEN 0
					ELSE 1
				END,
				JSON_VALUE(inc.[value], '$.type'),
				CAST(inc.[key] AS INT);
		END
	END
END
GO


/*====================================================================================================
  PHASE 6: RECREATE & ENABLE 1-MINUTE SQL AGENT JOB FOR [Middleware_prod] (WITHOUT STEP 0 TEST COPY)
====================================================================================================*/
USE [msdb];
GO

PRINT '================================================================================';
PRINT 'PHASE 6: Recreating and enabling 1-minute SQL Agent job for [Middleware_prod]...';
PRINT '================================================================================';

DECLARE @ProdJobName    SYSNAME = N'Middleware Core Prod',
        @OwnerLoginName SYSNAME = SUSER_SNAME();

IF OBJECT_ID('tempdb..##MiddlewareProdCloneState') IS NOT NULL
BEGIN
    SELECT TOP 1
        @ProdJobName    = ProdJobName,
        @OwnerLoginName = OwnerLoginName
    FROM ##MiddlewareProdCloneState;
END

IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @ProdJobName)
BEGIN
    PRINT '  Deleting old job definition: [' + @ProdJobName + ']...';
    EXEC msdb.dbo.sp_delete_job @job_name = @ProdJobName, @delete_unused_schedule = 1;
END

BEGIN TRANSACTION;
DECLARE @ReturnCode INT = 0;

IF NOT EXISTS (SELECT name FROM msdb.dbo.syscategories WHERE name = N'[Uncategorized (Local)]' AND category_class = 1)
BEGIN
    EXEC @ReturnCode = msdb.dbo.sp_add_category @class = N'JOB', @type = N'LOCAL', @name = N'[Uncategorized (Local)]';
    IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback;
END

DECLARE @jobId BINARY(16);
EXEC @ReturnCode = msdb.dbo.sp_add_job
    @job_name = @ProdJobName,
    @enabled = 1,
    @notify_level_eventlog = 0,
    @notify_level_email = 0,
    @notify_level_netsend = 0,
    @notify_level_page = 0,
    @delete_level = 0,
    @description = N'Cemix S/4HANA Middleware Sandbox/Prod Job (https://sandbox-cemix.glabs.me/, Step 0 disabled).',
    @category_name = N'[Uncategorized (Local)]',
    @owner_login_name = @OwnerLoginName,
    @job_id = @jobId OUTPUT;
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback;

/****** Object:  Step [Step 0: Copy files from Test]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Step 0: Copy files from Test', 
		@step_id=1, 
		@cmdexec_success_code=0, 
		@on_success_action=4, 
		@on_success_step_id=2, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'-- Disabled in Sandbox Middleware_prod so live XMLs from [Middleware_test] are NOT copied
SELECT 1 AS Step0_Disabled_In_Middleware_Prod;', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Process SAP files]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Process SAP files', 
		@step_id=2, 
		@cmdexec_success_code=0, 
		@on_success_action=4, 
		@on_success_step_id=3, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE @TransferID INT, @SuccessFlg BIT, @Body NVARCHAR(MAX)


WHILE EXISTS(SELECT * FROM tblTransferIn WHERE LoadFlg IS NULL)
BEGIN
	SELECT @TransferID = MIN(id) FROM tblTransferIn WHERE LoadFlg IS NULL
	SELECT @Body=Body  FROM tblTransferIn WHERE id=@TransferID

	EXECUTE spLoadSAPFilevS4
		@TransferID=@TransferID,
		@SuccessFlg=@SuccessFlg OUT


	SELECT @SuccessFlg
END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Load partner data to MW]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Load partner data to MW', 
		@step_id=3, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'--Step 2: Load Transport partners
DECLARE @TransferID INT, @SuccessFlg BIT
WHILE EXISTS(SELECT * FROM tblTransferIn WHERE PartnerFlg IS NULL AND LoadFlg=1 AND FileType=1)
BEGIN
	SELECT @TransferID = MIN(id) FROM tblTransferIn WHERE PartnerFlg IS NULL AND LoadFlg=1 AND FileType=1

	EXECUTE spLoadPartnerS4
		@TransferID=@TransferID,
		@SuccessFlg=@SuccessFlg OUT

	SELECT @TransferID,@SuccessFlg	

END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Create partners in GLABs]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Create partners in GLABs', 
		@step_id=4, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE 	
	@SiteCode VARCHAR(15),
	@PartnerID INT,
	@GLABsID VARCHAR(50),
	@SuccessFlg BIT

DECLARE @ProcessTable TABLE(
	SiteCode VARCHAR(15),
	PartnerID INT
)

INSERT INTO @ProcessTable
SELECT TOP 100 tp.SiteCode,id FROM tblPartner tp INNER JOIN tblClientParams cp ON cp.SiteCode=tp.SiteCode 
WHERE tp.Status=0 AND cp.ActiveFlg=1

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @PartnerID=PartnerID FROM @ProcessTable ORDER BY PartnerID

	EXECUTE spCreatePartner
	@SiteCode=@SiteCode,
	@PartnerID=@PartnerID,
	@GLABsID=@GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT @SiteCode,@PartnerID,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE PartnerID=@PartnerID AND SiteCode=@SiteCode

END', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Load transports to MW]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Load transports to MW', 
		@step_id=5, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE 	
	@TransferID INT,
	@SuccessFlg BIT

DECLARE @ProcessTable TABLE(
	TransferID INT
)

INSERT INTO @ProcessTable
SELECT id FROM tblTransferIn WHERE TransformFlg IS NULL AND LoadFlg=1 AND PartnerFlg=1 AND FileType=1


WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @TransferID=TransferID FROM @ProcessTable ORDER BY TransferID

	EXECUTE spLoadTransportToMWv234
	@TransferID=@TransferID,
	@SuccessFlg=@SuccessFlg OUT

	SELECT @TransferID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE TransferID=@TransferID

END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Load documents to MW]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Load documents to MW', 
		@step_id=6, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'
DECLARE @TransferID INT,
		@SuccessFlg BIT,
		@DocumentType VARCHAR(50)

DECLARE @Process TABLE(
	TransferID INT,
	DocumentType VARCHAR(50)
)

INSERT INTO @Process(TransferID,DocumentType)
SELECT TransferID,DocType FROM tblTransferTransportDocument WHERE LoadFlg IS NULL

SELECT * FROm @Process

WHILE EXISTS(SELECT * FROM @Process)
BEGIN
	SELECT TOP 1 @TransferID = p.TransferID, @DocumentType=p.DocumentType FROM @Process p ORDER BY p.TransferID

		EXECUTE [dbo].[spLoadDocumentS4] 
		   @TransferID=@TransferID
		  ,@SuccessFlg=@SuccessFlg OUTPUT

	  SELECT @TransferID,@SuccessFlg

	DELETE p FROM @Process p WHERE p.TransferID=@TransferID
END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Manage delete shipments]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Manage delete shipments', 
		@step_id=7, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'--Delete Shipments
DECLARE @GLABSID VARCHAR(20), @MergeTransportID VARCHAR(20), @MergedGLABsID VARCHAR(20), @ID INT, @Mode SMALLINT, @SuccessFlg BIT,@SiteCode VARCHAR(15),@DeliveryID INT

DECLARE @Table TABLE(
	ID INT,
	TransportNo VARCHAR(20),
	SiteCode VARCHAR(10),
	GLABSID VARCHAR(20),
	MergeTransportNo VARCHAR(20),
	MergeGLABSID VARCHAR(20),
	Mode SMALLINT
)

DECLARE @DN TABLE(
	TransportID INT,
	DelveryID INT,
	SiteCode VARCHAR(10)
)


INSERT INTO @Table(ID,TransportNo,SiteCode,GLABSID,MergeTransportNo)
SELECT ts.id, ts.TransportNo, ts.SiteCode, ts.GLABsID, ts.MergeTransportNo FROM tblTransport ts
INNER JOIN tblShipment tss ON tss.TransportID=ts.TransportNo
WHERE ts.Status=-1
AND ISNULL(tss.PickupDate,GETDATE()-15)>GETDATE()-14

--Update Mode
/*
0=Just set status 3 as not exists in GLABs
1=Just delete from GLABs and set status to 3(not merged)
2=Delete and set status to merge(0)--- Currently not merged, but need to be added
3=Delete Cargos(currently merged) --so just cargos delete and set  to everything
*/

UPDATE t
SET t.MergeGLABsID=(SELECT ts.GLABsID FROm tblTransport ts WHERE ts.TransportNo=t.MergeTransportNo)
FROM @Table t
WHERE t.MergeTransportNo IS NOT NULL

--UPDATE Modes
UPDATE t
SET t.Mode=0
FROM @Table t
WHERE t.GLABSID IS NULL

UPDATE t
SET t.Mode=1
FROM @Table t
WHERE t.GLABSID IS NOT NULL AND t.MergeTransportNo IS NULL

UPDATE t
SET t.Mode=2
FROM @Table t
WHERE t.GLABSID IS NOT NULL AND t.MergeTransportNo IS NOT NULL AND t.MergeGLABSID<>t.GLABSID

UPDATE t
SET t.Mode=3
FROM @Table t
WHERE t.GLABSID IS NOT NULL AND t.MergeTransportNo IS NOT NULL AND t.MergeGLABSID=t.GLABSID

INSERT INTO @DN(TransportID,DelveryID,SiteCode)
SELECT t.ID, tc.id, t.SiteCode FROM @Table t
INNER JOIN tblCargo tc ON tc.TransportID=t.TransportNo

SELECT * FROM @Table

WHILE EXISTS(SELECT * FROM @Table)
BEGIN
	SELECT TOP 1 @ID=t.ID,@Mode=t.Mode,@SiteCode=t.SiteCode FROM @Table t

	IF(@Mode=0)
	BEGIN
		UPDATE ts
		SET ts.Status=3
		FROM tblTransport ts
		WHERE ts.id=@ID
		
		UPDATE tc
		SET tc.Status=3,tc.GLABsID=NULL
		FROM tblCargo tc INNER JOIN  tblTransport  ts
		ON ts.TransportNo=tc.TransportID
		WHERE ts.id=@ID

		UPDATE tci
		SET tci.SourceStatus=3, tci.DestinationStatus=3, tci.SourceGLABsID=NULL,tci.DestinationGLABsID=NULL
		FROM tblCargoItem tci 
		INNER JOIN tblCargo tc ON tc.DeliveryNo=tci.DeliveryNo
		INNER JOIN tblTransport ts
		ON ts.TransportNo=tc.TransportID
		WHERE ts.id=@ID
	END

	IF(@Mode IN(1,2))
	BEGIN
		-- TODO: Set parameter values here.
		EXECUTE [dbo].[spDeleteTransportv223] 
		   @SiteCode=@SiteCode
		  ,@TransportID=@ID
		  ,@GLABsID=@GLABSID OUTPUT
		  ,@SuccessFlg=@SuccessFlg OUTPUT

		IF(@Mode=2 AND @SuccessFlg=1)
		BEGIN
			UPDATE ts
			SET ts.Status=0, GLABsID=NULL
			FROM tblTransport ts
			WHERE ts.id=@ID
		
			UPDATE ts
			SET ts.StationID=NULL, ts.Status=0
			FROM tblShipment ts INNER JOIN tblTransport tt ON tt.TransportNo=ts.TransportID
			WHERE tt.id=@ID

			UPDATE tc
			SET tc.Status=0,tc.GLABsID=NULL
			FROM tblCargo tc INNER JOIN  tblTransport  ts
			ON ts.TransportNo=tc.TransportID
			WHERE ts.id=@ID

			UPDATE tci
			SET tci.SourceStatus=0, tci.DestinationStatus=0, tci.SourceGLABsID=NULL,tci.DestinationGLABsID=NULL
			FROM tblCargoItem tci 
			INNER JOIN tblCargo tc ON tc.DeliveryNo=tci.DeliveryNo
			INNER JOIN tblTransport ts
			ON ts.TransportNo=tc.TransportID
			WHERE ts.id=@ID
		END
	END

	IF(@Mode=3)
	BEGIN
		WHILE EXISTS(SELECT * FROm @DN dn WHERE dn.TransportID=@ID)
		BEGIN
			SELECT TOP 1 @SiteCode= dn.SiteCode, @DeliveryID = dn.DelveryID FROM @DN dn WHERE dn.TransportID=@ID

			EXECUTE [dbo].[spDeleteCargov223] 
				@SiteCode=@SiteCode
				,@CargoID=@DeliveryID
				,@GLABsID=@GLABSID OUTPUT
				,@SuccessFlg=@SuccessFlg OUTPUT

			DELETE dn FROM @DN dn WHERE dn.DelveryID=@DeliveryID
		END
	END

	DELETE t FROM @Table t WHERE t.ID=@ID 
END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Manage deliveries in GLABs]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Manage deliveries in GLABs', 
		@step_id=8, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'--Step 6: Create Cargos in GLABs
--Modified by DB on 2022.09.07. to add new site logic
DECLARE 	
	@SiteCode VARCHAR(15),
	@CargoID INT,
	@GLABsID VARCHAR(50),
	@SuccessFlg BIT

DECLARE @ProcessTable TABLE(
	SiteCode VARCHAR(15),
	CargoID INT
)


INSERT INTO @ProcessTable
SELECT [dbo].[fnGetCargoSite](tc.id),tc.id FROM tblCargo tc
INNER JOIN tblClientParams cp ON cp.SiteCode=[dbo].[fnGetCargoSite](tc.id)
WHERE tc.GLABsID IS NULL AND tc.Status=0 AND cp.ActiveFlg=1
ORDER BY tc.id

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @CargoID=CargoID FROM @ProcessTable ORDER BY CargoID

	--If requires to update partner
	--EXECUTE [dbo].[spChangePartner]
	--	@CargoID=@CargoID 

	--Create Cargo
	EXECUTE spCreateCargov223
	@SiteCode=@SiteCode,
	@CargoID=@CargoID ,
	@GLABsID=@GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT @SiteCode,@CargoID,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE CargoID=@CargoID

END


INSERT INTO @ProcessTable
SELECT [dbo].[fnGetCargoSite](tc.id),tc.id FROM tblCargo tc
INNER JOIN tblClientParams cp ON cp.SiteCode=[dbo].[fnGetCargoSite](tc.id)
WHERE tc.GLABsID IS NOT NULL AND tc.Status=0 AND cp.ActiveFlg=1
ORDER BY tc.id

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @CargoID=CargoID FROM @ProcessTable ORDER BY CargoID

	--Create Cargo
	EXECUTE spUpdateCargov223
	@SiteCode=@SiteCode,
	@CargoID=@CargoID ,
	@GLABsID=@GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT @SiteCode,@CargoID,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE CargoID=@CargoID

END


--Delete Cargo
INSERT INTO @ProcessTable
SELECT [dbo].[fnGetCargoSite](tc.id),tc.id FROM tblCargo tc
INNER JOIN tblClientParams cp ON cp.SiteCode=[dbo].[fnGetCargoSite](tc.id)
WHERE tc.GLABsID IS NOT NULL AND tc.Status=-1 AND cp.ActiveFlg=1
ORDER BY tc.id

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @CargoID=CargoID FROM @ProcessTable ORDER BY CargoID

	--Create Cargo
	EXECUTE spDeleteCargov223
	@SiteCode=@SiteCode,
	@CargoID=@CargoID ,
	@GLABsID=@GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT @SiteCode,@CargoID,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE CargoID=@CargoID

END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Check Status of inProgress items]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Check Status of inProgress items', 
		@step_id=9, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE 
	@SiteCode VARCHAR(15),
	@StationID VARCHAR(30),
	@SuccessFlg BIT,
	@InProgressFlg BIT


DECLARE @ProcessTable TABLE(
	SiteCode VARCHAR(15),
	StationID VARCHAR(30)
)

INSERT INTO @ProcessTable
SELECT DISTINCT ts.SiteCode, ts.StationID FROM tblCargoItem cti INNER JOIN tblCargo tc
ON tc.DeliveryNo=cti.DeliveryNo AND tc.TransportID=cti.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.SourceSiteCode
INNER JOIN tblShipment ts ON ts.SiteCode=tc.SourceSiteCode AND ts.TransportID=tc.TransportID
WHERE tc.GLABsID IS NOT NULL AND cti.SourceGLABsID IS NOT NULL AND cti.SourceStatus=2 AND  cp.ItemsFlg=1 AND cti.SourceInProgressFlg=1
UNION
SELECT  DISTINCT ts.SiteCode, ts.StationID FROM tblCargoItem cti INNER JOIN tblCargo tc
ON tc.DeliveryNo=cti.DeliveryNo AND tc.TransportID=cti.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.DestinationSiteCode
INNER JOIN tblShipment ts ON ts.SiteCode=tc.DestinationSiteCode AND ts.TransportID=tc.TransportID
WHERE tc.GLABsID IS NOT NULL AND cti.DestinationGLABsID IS NOT NULL AND cti.DestinationStatus=2 AND cp.ItemsFlg=1 AND cti.DestinationInProgressFlg=1
UNION
SELECT  DISTINCT ts.SiteCode, ts.StationID FROM tblCargoItem tci 
INNER JOIN tblCargo tc ON tc.DeliveryNo=tci.DeliveryNo AND tc.TransportID=tci.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.SourceSiteCode
INNER JOIN tblShipment ts ON ts.SiteCode=tc.SourceSiteCode AND ts.TransportID=tc.TransportID
WHERE tc.GLABsID IS NOT NULL AND tci.SourceGLABsID IS NULL AND tci.SourceStatus=2 AND  cp.ItemsFlg=1 AND tci.SourceInProgressFlg=1
UNION
SELECT DISTINCT ts.SiteCode, ts.StationID FROM tblCargoItem tci 
INNER JOIN tblCargo tc ON tc.DeliveryNo=tci.DeliveryNo AND tc.TransportID=tci.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.DestinationSiteCode
INNER JOIN tblShipment ts ON ts.SiteCode=tc.DestinationSiteCode AND ts.TransportID=tc.TransportID
WHERE tc.GLABsID IS NOT NULL AND tci.DestinationGLABsID IS NULL AND tci.DestinationStatus=2 AND cp.ItemsFlg=1 AND tci.DestinationInProgressFlg=1



WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @StationID=StationID FROM @ProcessTable ORDER BY StationID

	EXECUTE [dbo].[spGetStationInProgress] 
	   @SiteCode
	  ,@StationID
	  ,@SuccessFlg=@SuccessFlg OUTPUT
	  ,@InProgressFlg=@InProgressFlg OUTPUT

	SELECT ''StationData'',@SiteCode,@StationID, @SuccessFlg, @InProgressFlg

	IF(@InProgressFlg=0)
	BEGIN
		UPDATE cti
		SET cti.SourceStatus=0, cti.SourceInProgressFlg=0
		FROM tblCargoItem cti INNER JOIN tblCargo tc
		ON tc.DeliveryNo=cti.DeliveryNo AND tc.TransportID=cti.TransportID
		INNER JOIN tblClientParams cp ON cp.SiteCode=tc.SourceSiteCode
		INNER JOIN tblShipment ts ON ts.SiteCode=tc.SourceSiteCode AND ts.TransportID=tc.TransportID
		WHERE cti.SourceStatus=2 AND  cp.ItemsFlg=1 AND cti.SourceInProgressFlg=1 AND ts.StationID=@StationID

		UPDATE cti
		SET cti.DestinationStatus=0, cti.DestinationInProgressFlg=0
		FROM tblCargoItem cti INNER JOIN tblCargo tc
		ON tc.DeliveryNo=cti.DeliveryNo AND tc.TransportID=cti.TransportID
		INNER JOIN tblClientParams cp ON cp.SiteCode=tc.DestinationSiteCode
		INNER JOIN tblShipment ts ON ts.SiteCode=tc.DestinationSiteCode AND ts.TransportID=tc.TransportID
		WHERE cti.DestinationStatus=2 AND cp.ItemsFlg=1 AND cti.DestinationInProgressFlg=1 AND ts.StationID=@StationID
	END

	DELETE FROM @ProcessTable WHERE StationID=@StationID AND SiteCode=@SiteCode

END', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Manage delivery items in GLABs]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Manage delivery items in GLABs', 
		@step_id=10, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'--Step 7:Manage Items in GLABs 

DECLARE 	
	@SiteCode VARCHAR(15),
	@CargoItemID INT,
	@GLABsID VARCHAR(50),
	@SuccessFlg BIT

DECLARE @ProcessTable TABLE(
	SiteCode VARCHAR(15),
	CargoItemID INT
)

--Add new items
INSERT INTO @ProcessTable
SELECT  tc.SourceSiteCode, tci.id FROM tblCargoItem tci 
INNER JOIN tblCargo tc ON tc.DeliveryNo=tci.DeliveryNo AND tc.TransportID=tci.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.SourceSiteCode
WHERE tc.GLABsID IS NOT NULL AND tci.SourceGLABsID IS NULL AND tci.SourceStatus=0 AND cp.ItemsFlg=1
UNION
SELECT tc.DestinationSiteCode, tci.id FROM tblCargoItem tci 
INNER JOIN tblCargo tc ON tc.DeliveryNo=tci.DeliveryNo AND tc.TransportID=tci.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.DestinationSiteCode
WHERE tc.GLABsID IS NOT NULL AND tci.DestinationGLABsID IS NULL AND tci.DestinationStatus=0 AND cp.ItemsFlg=1

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @CargoItemID=CargoItemID FROM @ProcessTable ORDER BY CargoItemID

	EXECUTE [dbo].[spAddCargoItemv223]
	@SiteCode=@SiteCode,
	@CargoItemID=@CargoItemID ,
	@GLABsID=@GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT ''CargoItemAdd'',@SiteCode,@CargoItemID,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE CargoItemID=@CargoItemID AND SiteCode=@SiteCode

END

--Modify items
INSERT INTO @ProcessTable
SELEct tc.SourceSiteCode, cti.id FROM tblCargoItem cti INNER JOIN tblCargo tc
ON tc.DeliveryNo=cti.DeliveryNo AND tc.TransportID=cti.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.SourceSiteCode
WHERE tc.GLABsID IS NOT NULL AND cti.SourceGLABsID IS NOT NULL AND cti.SourceStatus=0 AND  cp.ItemsFlg=1
UNION
SELEct tc.DestinationSiteCode, cti.id FROM tblCargoItem cti INNER JOIN tblCargo tc
ON tc.DeliveryNo=cti.DeliveryNo AND tc.TransportID=cti.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.DestinationSiteCode
WHERE tc.GLABsID IS NOT NULL AND cti.DestinationGLABsID IS NOT NULL AND cti.DestinationStatus=0 AND cp.ItemsFlg=1

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @CargoItemID=CargoItemID FROM @ProcessTable ORDER BY CargoItemID

	EXECUTE [dbo].[spUpdateCargoItemv223]
	@SiteCode=@SiteCode,
	@CargoItemID=@CargoItemID ,
	@GLABsID=@GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT ''CargoItemModify'',@SiteCode,@CargoItemID,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE CargoItemID=@CargoItemID AND SiteCode=@SiteCode

END


--Delete items
INSERT INTO @ProcessTable
SELEct tc.SourceSiteCode, tci.id FROM tblCargoItem tci INNER JOIN tblCargo tc
ON tc.DeliveryNo=tci.DeliveryNo AND tc.TransportID=tci.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.SourceSiteCode
WHERE tc.GLABsID IS NOT NULL AND tci.SourceGLABsID IS NOT NULL AND tci.SourceStatus=-1 AND cp.ItemsFlg=1
UNION
SELEct tc.DestinationSiteCode, tci.id FROM tblCargoItem tci INNER JOIN tblCargo tc
ON tc.DeliveryNo=tci.DeliveryNo AND tc.TransportID=tci.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=tc.DestinationSiteCode
WHERE tc.GLABsID IS NOT NULL AND tci.DestinationGLABsID IS NOT NULL AND tci.DestinationStatus=-1 AND cp.ItemsFlg=1


WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @CargoItemID=CargoItemID FROM @ProcessTable ORDER BY CargoItemID

	EXECUTE [dbo].[spDeleteCargoItemv223]
	@SiteCode=@SiteCode,
	@CargoItemID=@CargoItemID ,
	@GLABsID=@GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT ''CargoItemDelete'',@SiteCode,@CargoItemID,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE CargoItemID=@CargoItemID AND SiteCode=@SiteCode

END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Delegate shipment in GLABs]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Delegate shipment in GLABs', 
		@step_id=11, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE 	
	@SiteCode VARCHAR(15),
	@TransportID INT,
	@GLABsID VARCHAR(50),
	@SuccessFlg BIT

DECLARE @ProcessTable TABLE(
	SiteCode VARCHAR(15),
	TransportID INT
)

INSERT INTO @ProcessTable
SELEct  ts.SiteCode, ts.id FROM tblTransport ts
INNER JOIN tblClientParams cp ON cp.SiteCode=ts.SiteCode
WHERE ts.DelegateFlg IS NULL  AND ts.Status=1 AND cp.ActiveFlg=1

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @TransportID=TransportID FROM @ProcessTable ORDER BY TransportID

	EXECUTE [dbo].[spCreateDelegation]
	@SiteCode=@SiteCode,
	@TransportID=@TransportID,
	@GLABsID = @GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT @SiteCode,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE TransportID=@TransportID

END', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Request status from GLABs]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Request status from GLABs', 
		@step_id=12, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE 	
	@SiteCode VARCHAR(15),
	@Status SMALLINT,
	@Page SMALLINT,
	@SuccessFlg BIT

DECLARE @ProcessTable TABLE(
	StatusID SMALLINT,
	SiteCode VARCHAR(10)
)

INSERT INTO @ProcessTable
SELEct DISTINCT tss.id,tpc.SiteCode FROM [dbo].[tblShipmentStatus] tss CROSS JOIN tblClientParams tpc
WHERE tpc.QueryFlg=1 AND tss.QueryFlg=1
ORDER BY tss.id

SET @Page=1

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @Status=StatusID, @SiteCode=SiteCode FROM @ProcessTable ORDER BY StatusID

	EXECUTE [dbo].[spListCargoS4]
		@SiteCode = @SiteCode,
		@Status = @Status,
		@Page = @Page,
		@SuccessFlg = @SuccessFlg OUT
	
	SELECT ''ListCargo'',@SiteCode,@Status,@Page,@SuccessFlg 

	DELETE FROM @ProcessTable WHERE StatusID=@Status AND SiteCode=@SiteCode
END', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Set update queue in MW]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Set update queue in MW', 
		@step_id=13, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE @StatusUpdate TABLE(
	StationID VARCHAR(50),
	CurrentStatusID SMALLINT
)

INSERT INTO @StatusUpdate(StationID,CurrentStatusID)
SELECT StationID, MIN(tss.CurrentStatus)
FROM tblShipmentStatusQueue tss 
WHERE tss.ProcessStatus=0
GROUP BY StationID

DELETE su FROM @StatusUpdate su INNER JOIN tblShipment ts ON ts.StationID=su.StationID
WHERE SAPStatus<>1 AND  ts.ShipmentStatus<>su.CurrentStatusID

UPDATE ts
SET ts.ShipmentStatus=su.CurrentStatusID, ts.SAPStatus=CASE tss.AutoSAPCompleteFlg WHEN 0 THEN 0 ELSE 1 END
FROM tblShipment ts
INNER JOIN @StatusUpdate su ON su.StationID=ts.StationID
INNER JOIN tblShipmentStatus tss ON tss.id=su.CurrentStatusID AND tss.TemplateID= ISNULL(ts.SAPTemplateID,1)
--INNER JOIN tblTransport tr ON tr.TransportNo=ts.TransportID AND tr.SiteCode=ts.SiteCode
WHERE ts.ShipmentStatus<>su.CurrentStatusID

/*
UPDATE ts
SET ts.ShipmentStatus=su.CurrentStatusID, ts.SAPStatus=1 --Fixed Done, if it is not the organizer sitecode
FROM tblShipment ts
INNER JOIN @StatusUpdate su ON su.StationID=ts.StationID
INNER JOIN tblShipmentStatus tss ON tss.id=su.CurrentStatusID AND tss.TemplateID= ISNULL(ts.SAPTemplateID,1)
INNER JOIN tblTransport tr ON tr.TransportNo=ts.TransportID AND tr.SiteCode<>ts.SiteCode
WHERE ts.ShipmentStatus<>su.CurrentStatusID
*/
UPDATE tss
SET tss.ProcessStatus=1
FROM tblShipmentStatusQueue tss 
INNER JOIN @StatusUpdate su ON su.StationID=tss.StationID AND su.CurrentStatusID=tss.CurrentStatus', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Update SAP from MW]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Update SAP from MW', 
		@step_id=14, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'--Step 12: Set Status in SAP


UPDATE ts
SET SAPStatus=NULL
FROM tblShipment ts WHERE ts.ShipmentStatus=5 AND SAPStatus=0 AND ts.SAPTemplateID=1
AND NOT EXISTS(SELECT * FROM tblCargo tc WHERE tc.TransportID=ts.TransportID AND tc.Direction=1)

--Fix if autocomplete is not working
UPDATE ts
SET ts.SAPStatus=1
FROM tblShipment ts 
INNER JOIN tblShipmentStatus tss ON tss.id=ts.ShipmentStatus AND tss.TemplateID=ts.SAPTemplateID
WHERE tss.AutoSAPCompleteFlg=1 AND ts.SAPStatus=0


DECLARE @Shipments TABLE(
	ShipmentID INT
)

INSERT INTO @Shipments
SELECT  ts.id FROM tblShipment ts 
INNER JOIN tblShipmentStatus tss ON tss.id=ts.ShipmentStatus AND tss.TemplateID=ts.SAPTemplateID
WHERE tss.AutoSAPCompleteFlg=0 AND ts.SAPStatus=0


DECLARE  @SuccessFlg BIT, @ShipmentID INT

WHILE EXISTS(SELECT * FROM @Shipments)
BEGIN
	SELECT TOP 1 @ShipmentID =s.ShipmentID FROM @Shipments s ORDER BY s.ShipmentID

	EXECUTE [dbo].[spSAPUpdateS4]
		@ShipmentID=@ShipmentID,
		@SuccessFlg=@SuccessFlg OUT

	SELECT ''SAPUpdate'', @ShipmentID AS ShipmentID,@SuccessFlg AS SuccessFlg

	DELETE  FROM @Shipments WHERE ShipmentID=@ShipmentID
END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [AutoEntry trucks]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'AutoEntry trucks', 
		@step_id=15, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE 	
	@SiteCode VARCHAR(15),
	@TransportID INT,
	@GLABsID VARCHAR(50),
	@SuccessFlg BIT

DECLARE @ProcessTable TABLE(
	SiteCode VARCHAR(15),
	TransportID INT
)

INSERT INTO @ProcessTable
SELEct ts.SiteCode, ts.id FROM tblShipment ts
INNER JOIN tblClientParams cp ON cp.SiteCode=ts.SiteCode
WHERE ts.AutoEntryFlg IS NULL AND ts.ShipmentStatus IN (3,4) AND cp.AutoEntryFlg=1
UNION
SELEct ts.SiteCode, ts.id FROM tblShipment ts
INNER JOIN tblClientParams cp ON cp.SiteCode=ts.SiteCode
WHERE ts.AutoExitFlg IS NULL AND ts.ShipmentStatus=5 AND cp.AutoExitFlg=1

WHILE EXISTS(SELECT * FROM @ProcessTable)
BEGIN
	SELECT TOP 1 @SiteCode=SiteCode, @TransportID=TransportID FROM @ProcessTable ORDER BY TransportID

	EXECUTE [dbo].[spCreateEntry]
	@SiteCode=@SiteCode,
	@TransportID=@TransportID,
	@GLABsID = @GLABsID OUT,
	@SuccessFlg=@SuccessFlg OUT

	SELECT @SiteCode,@GLABsID,@SuccessFlg

	DELETE FROM @ProcessTable WHERE TransportID=@TransportID

END', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Request ramp calls]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Request ramp calls', 
		@step_id=16, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'--Step 14: Request ramp calls

DECLARE @Sites TABLE(
	SiteCode VARCHAR(10)
	)

DECLARE @SiteCode varchar(10)
DECLARE @Page smallint
DECLARE @SuccessFlg bit

INSERT INTO @Sites
SELECT DISTINCT tr.SiteCode FROM tblRamp tr INNER JOIN tblClientParams tc ON tc.SiteCode=tr.SiteCode 
WHERE tc.ActiveFlg=1 AND tc.PreCallFlg=1

SET @Page=1

WHILE EXISTS(SELECT * FROM @Sites) 
BEGIN
	SELECT TOP 1 @SiteCode = s.SiteCode FROM @Sites s

	EXECUTE  [dbo].[spListRamps] 
	   @SiteCode
	  ,@Page
	  ,@SuccessFlg=@SuccessFlg OUTPUT

	SELECT @SiteCode,@SuccessFlg

	DELETE s FROM @Sites s WHERE s.SiteCode=@SiteCode 
END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Delete Calls]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Delete Calls', 
		@step_id=17, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'
--Step 15: Delete Calls
DECLARE @Calls TABLE(
	SiteCode VARCHAR(10),
	StationID VARCHAR(50)
)

INSERT INTO @Calls(SiteCode,StationID)
SELECT ts.SiteCode, ts.StationID FROM tblShipment ts INNER JOIN tblRamp tr ON tr.CallID=ts.CallID
INNER JOIN tblClientParams cp ON cp.SiteCode=ts.SiteCode
WHERE ts.ShipmentStatus<>2 AND cp.PreCallFlg=1 AND ts.CallStatus<>2

DECLARE @SiteCode VARCHAR(10),@StationID VARCHAR(50), @SuccessFlg BIT

WHILE EXISTS(SELECT * FROM @Calls)
BEGIN
	SELECT @SiteCode = cl.SiteCode,@StationID = cl.StationID FROM @Calls cl

	-- TODO: Set parameter values here.

	EXECUTE [dbo].[spDeleteCall] 
	   @SiteCode
	  ,@StationID
	  ,@SuccessFlg=@SuccessFlg OUT

	  SELECT @StationID, @SuccessFlg

	DELETE cl FROM @Calls cl WHERE StationID=@StationID 
END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Request Calling sequence from GLABs]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Request Calling sequence from GLABs', 
		@step_id=18, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'
DECLARE @Ramps TABLE(
	SiteCode VARCHAR(10),
	Cntr SMALLINT
)

INSERT INTO @Ramps(SiteCode,Cntr)
SELECT tr.SiteCode,COUNT(*) FROM tblRamp tr
INNER JOIN tblClientParams cp ON cp.SiteCode=tr.SiteCode
WHERE CallID IS NULL  AND cp.PreCallFlg=1
GROUP BY tr.SiteCode



DECLARE @SiteCode VARCHAR(10), @Cntr SMALLINT, @SuccessFlg BIT

IF EXISTS(SELECT * FROM tblRamp tr WHERE CallID IS NULL)
BEGIN
	SELECT TOP 1 @SiteCode = r.SiteCode, @Cntr = r.Cntr FROM @Ramps r 

	EXECUTE [dbo].[spListLoadingOrder] 
		   @SiteCode=@SiteCode
		  ,@Page=1
		  ,@OrderNo=@Cntr
		  ,@SuccessFlg=@SuccessFlg OUTPUT

		SELECT @SuccessFlg
	
	DELETE FROM @Ramps WHERE SiteCode=@SiteCode
END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Manage pre-calls from GLABs]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Manage pre-calls from GLABs', 
		@step_id=19, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'
--Step 17: Manage pre-calls in GLABs

DECLARE @Calls TABLE(
	SiteCode VARCHAR(10),
	StationID VARCHAR(50)
)

INSERT INTO @Calls(SiteCode,StationID)
SELECT DISTINCT ts.SiteCode, ts.StationID FROM tblShipment ts
INNER JOIN tblClientParams cp ON cp.SiteCode=ts.SiteCode
WHERE ts.CallStatus=0 AND RampID IS NULL AND cp.PreCallFlg=1

DECLARE @ShipmentID INT, @SiteCode VARCHAR(10), @StationID VARCHAR(50), @CallID VARCHAR(50), @SuccessFlg BIT

WHILE EXISTS(SELECT * FROM @Calls)
BEGIN
	SELECT TOP 1 @SiteCode = ca.SiteCode, @StationID = ca.StationID FROM @Calls ca 
	
	UPDATE ts
	SET ts.RampID=(SELECT TOP 1 tr.id FROM tblRamp tr WHERE tr.SiteCode=@SiteCode AND tr.CallID IS NULL)
	FROM tblShipment ts
	WHERE ts.StationID=@StationID


	--Manage Call
	EXECUTE [dbo].[spCreateCall] 
	   @SiteCode=@SiteCode
	  ,@StationID=@StationID
	  ,@GLABsID=@CallID OUTPUT
	  ,@SuccessFlg=@SuccessFlg OUTPUT

	SELECT @StationID, @CallID, @SuccessFlg
	
	DELETE ca FROM @Calls ca WHERE ca.StationID=@StationID

END', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Load documents to GLABs]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Load documents to GLABs', 
		@step_id=20, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'
DECLARE @CargoRowID INT,
		@DocumentID INT,
		@GLABsID varchar(50),
		@SuccessFlg bit

-- Generate pending Packing Lists (Feature 1)
DECLARE @PendingPL TABLE(
	CargoRowID INT
)

INSERT INTO @PendingPL (CargoRowID)
SELECT tc.id
FROM dbo.tblCargo tc
WHERE tc.PackingListStatus=0 AND tc.GLABsID IS NOT NULL

WHILE EXISTS(SELECT 1 FROM @PendingPL)
BEGIN
	SELECT @CargoRowID = MIN(CargoRowID) FROM @PendingPL

	EXECUTE [dbo].[spGeneratePackingListS4]
		@CargoRowID=@CargoRowID,
		@SuccessFlg=@SuccessFlg OUTPUT

	SELECT ''Generate PL'' AS Act, @CargoRowID AS CargoRowID, @SuccessFlg AS SuccessFlg

	DELETE FROM @PendingPL WHERE CargoRowID=@CargoRowID
END

DECLARE @Documents TABLE(
	DocumentID INT
)

INSERT INTO @Documents
SELECT DISTINCT tsd.id
FROM tblShipmentDocument tsd
INNER JOIN tblCargo tc ON tc.DeliveryNo=tsd.DeliveryNo AND tc.TransportID=tsd.TransportID
WHERE tsd.[Status]=0 AND ISNULL(tsd.DocumentStatus,0)<>-1 AND tc.GLABsID IS NOT NULL

WHILE EXISTS(SELECT * FROM @Documents)
BEGIN
	SELECT @DocumentID = MIN(DocumentID) FROM @Documents

	--Create document
	EXECUTE [dbo].[spCreateFileS4] 
	   @DocumentID
	  ,@GLABsID=@GLABsID OUTPUT
	  ,@SuccessFlg=@SuccessFlg OUTPUT
	
	SELECT ''Create file'' AS Act, @GLABsID, @SuccessFlg

	IF(@SuccessFlg=1)
	BEGIN
		--Upload File

		EXECUTE [dbo].[spUploadFileS4] 
			@DocumentID
			,@GLABsID=@GLABsID OUTPUT
			,@SuccessFlg=@SuccessFlg OUTPUT

	SELECT ''Upload file'' AS Act, @GLABsID, @SuccessFlg
	END


	DELETE FROM @Documents WHERE DocumentID=@DocumentID
END', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Update Intercompany stations]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Update Intercompany stations', 
		@step_id=21, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE @Stations TABLE(
	TransportNo VARCHAR(50),
	BookingDate DATETIME,
	StationID VARCHAR(50),
	SiteCodeFrom VARCHAR(10),
	SiteCodeTo VARCHAR(10),
	NewBookingDate DATETIME,
	Cntr SMALLINT,
	SlotFlg BIT,
	NewBookingSuccess BIT,
	NewBookingSlot DATETIME
)

DECLARE @BookingMap TABLE(
	RowID INT IDENTITY(1,1),
	SiteCode VARCHAR(10),
	StationID VARCHAR(50),
	BookingDate DATETIME,
	SuccessFlg BIT
)


INSERT INTO @Stations(TransportNo,BookingDate)
SELECT TransportID, MAX(BookingDate) FROM tblShipment ts
WHERE EXISTS(
SELECT * FROM tblShipment ts2 WHERE ts2.TransportID=ts.TransportID AND ts2.StationID IS NOT NULL AND ts2.BookingDate IS NULL
) AND EXISTS(
SELECT * FROM tblShipment ts2 WHERE ts2.TransportID=ts.TransportID AND ts2.StationID IS NOT NULL AND ts2.BookingDate IS NOT NULL
)
GROUP BY TransportID
HAVING COUNT(*)>1


UPDATE s
SET s.SiteCodeFrom=(SELECT TOP 1 ts.SiteCode FROM tblShipment ts WHERE ts.TransportID=s.TransportNo AND ts.BookingDate=s.BookingDate )
FROM @Stations s

UPDATE s
SET s.SiteCodeTo=(SELECT TOP 1 ts.SiteCode FROM tblShipment ts WHERE ts.TransportID=s.TransportNo AND ts.BookingDate IS NULL )
FROM @Stations s

UPDATE s
SET s.StationID=(SELECT TOP 1 ts.StationID FROM tblShipment ts WHERE ts.TransportID=s.TransportNo AND ts.SiteCode=s.SiteCodeTo )
FROM @Stations s

UPDATE s
SET s.Cntr=10
FROM @Stations s

DELETE FROM @Stations WHERE BookingDate<GETDATE()-1

SELECT * FROm @Stations

--FirstLoop: generate Transfer times
DECLARE 
		@StationID VARCHAR(50),
		@CurrentBookingDate DATETIME,
		@BookingDate DATETIME,
		@FromSiteCode VARCHAR(10),
		@ToSiteCode VARCHAR(10)

WHILE EXISTS(SELECT * FROM @Stations s WHERE s.NewBookingDate IS NULL)
BEGIN
	SELECT TOP 1 @FromSiteCode = s.SiteCodeFrom, @ToSiteCode = s.SiteCodeTo, @CurrentBookingDate = s.BookingDate, @StationID= s.StationID   FROM  @Stations s WHERE s.NewBookingDate IS NULL

	IF(@FromSiteCode=''H6K1'')  --6:00-15:45
	BEGIN
		IF(@ToSiteCode=''H6K2'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,120,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H6K4'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,240,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H6K5'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,60,@CurrentBookingDate)
		END
	END
	IF(@FromSiteCode=''H6K2'') --6:00-17:45
	BEGIN
		IF(@ToSiteCode=''H6K1'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,120,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H6K4'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,360,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H6K5'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,120,@CurrentBookingDate)
		END
	END
	IF(@FromSiteCode=''H6K4'')--8:00-16:00
	BEGIN
		IF(@ToSiteCode=''H6K1'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,360,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H6K2'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,240,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H6K5'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,360,@CurrentBookingDate)
		END
	END
	IF(@FromSiteCode=''H6K5'') --8:00-16:00
	BEGIN
		IF(@ToSiteCode=''H6K1'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,60,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H6K2'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,120,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H6K4'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,360,@CurrentBookingDate)
		END
	END

	IF(@FromSiteCode=''H311'')  --6:00-15:45
	BEGIN
		IF(@ToSiteCode=''H312'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,120,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H315'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,240,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H314'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,60,@CurrentBookingDate)
		END
	END
	IF(@FromSiteCode=''H312'') --6:00-17:45
	BEGIN
		IF(@ToSiteCode=''H311'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,120,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H315'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,360,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H314'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,120,@CurrentBookingDate)
		END
	END
	IF(@FromSiteCode=''H315'')--8:00-16:00
	BEGIN
		IF(@ToSiteCode=''H311'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,360,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H312'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,240,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H314'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,360,@CurrentBookingDate)
		END
	END
	IF(@FromSiteCode=''H314'') --8:00-16:00
	BEGIN
		IF(@ToSiteCode=''H311'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,60,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H312'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,120,@CurrentBookingDate)
		END
		ELSE IF(@ToSiteCode=''H315'')
		BEGIN
			SET @BookingDate=DATEADD(MINUTE,360,@CurrentBookingDate)
		END
	END

	IF(@BookingDate<GETDATE())
	BEGIN
		SET @BookingDate=DATEADD(MINUTE,60,GETDATE())
		--SET @BookingDate=GETDATE()+2.05
	END 

	SET @BookingDate=DATEADD(MINUTE,(DATEDIFF(MINUTE, 0, @BookingDate) + 7) / 15 * 15, 0)

	UPDATE @Stations
	SET NewBookingDate=@BookingDate
	WHERE StationID=@StationID

END

---------------------------------------------
--Now
DECLARE @Cntr SMALLINT, @StartTime TIME, @EndTime TIME, @DayNum SMALLINT, @SlotDate DATETIME, @SiteCode VARCHAR(10), @CurrentDate DATE, @CurrentTime TIME
SET DATEFIRST 1;
WHILE EXISTS(SELECT * FROm @Stations WHERE SlotFlg IS NULL)
BEGIN
	SELECT TOP 1 @SiteCode= s.SiteCodeTo, @Cntr = s.Cntr, @SlotDate = s.NewBookingDate, @StationID =s.StationID FROM @Stations s WHERE s.SlotFlg IS NULL
	IF(@SiteCode IN (''H6K1'',''H311''))
	BEGIN
		SET @StartTime = ''06:00:00'';
		SET @EndTime = ''15:30:00'';
	END
	ELSE IF(@SiteCode IN (''H6K2'',''H312''))
	BEGIN
		SET @StartTime = ''06:00:00'';
		SET @EndTime = ''17:30:00'';
	END
	ELSE 
	BEGIN
		SET @StartTime = ''08:00:00'';
		SET @EndTime = ''15:45:00'';
	END

	WHILE(@Cntr>0)
	BEGIN 
		--SELECT @StationID, @SlotDate, @Cntr
		--First select correct day
		SELECT @DayNum = DATEPART(WEEKDAY, @SlotDate) 
		IF(@DayNum=6)
		BEGIN
			SELECT @CurrentDate = CONVERT(DATE, @SlotDate)
			SET @CurrentDate=DATEADD(DAY,2, @CurrentDate)
			SET @CurrentTime=@StartTime
		END
		ELSE IF(@DayNum=7)
		BEGIN
			SELECT @CurrentDate = CONVERT(DATE, @SlotDate)
			SET @CurrentDate=DATEADD(DAY,1, @CurrentDate)
			SET @CurrentTime=@StartTime
		END
		ELSE
		BEGIN
		--Check if with loading time
			IF(CONVERT(TIME, @SlotDate) <@StartTime)
			BEGIN
				SELECT @CurrentDate = CONVERT(DATE, @SlotDate)
				SET @CurrentTime=@StartTime
			END
			ELSE IF(CONVERT(TIME, @SlotDate)>= @EndTime)
			BEGIN
				IF(@DayNum<5)
				BEGIN
					SELECT @CurrentDate = CONVERT(DATE, @SlotDate)
					SET @CurrentDate=DATEADD(DAY,1, @CurrentDate)
					SET @CurrentTime=@StartTime
				END
				ELSE IF(@DayNum=5)
				BEGIN
					SELECT @CurrentDate = CONVERT(DATE, @SlotDate)
					SET @CurrentDate=DATEADD(DAY,3, @CurrentDate)
					SET @CurrentTime=@StartTime
				END
			END
			ELSE
			BEGIN
				SELECT @CurrentDate = CONVERT(DATE, @SlotDate)
				SET @CurrentTime=CONVERT(TIME,@SlotDate)
			END
		END
			
		SET @SlotDate=CAST(CONVERT(VARCHAR(10), @CurrentDate, 120) + '' '' + CONVERT(VARCHAR(8), @CurrentTime, 108) AS DATETIME);

		INSERT INTO @BookingMap(SiteCode,StationID, BookingDate)
		SELECT @SiteCode,@StationID,@SlotDate
		
		--Decrease counter
		SET @Cntr=@Cntr-1

		--Add 15 mins to slot
		SET @SlotDate=DATEADD(MINUTE,15,@SlotDate)
	END
	
	UPDATE @Stations
	SET SlotFlg=1
	WHERE StationID=@StationID
END



DECLARE 
	 @UpdSiteCode varchar(15)
	,@UpdStationID varchar(50)
	,@UpdBookingDate datetime
	,@UpdRowID INT
	,@SuccessFlg bit

---Try to Update make booking then
WHILE EXISTS(SELECT * FROM  @BookingMap WHERE SuccessFlg IS NULL)
BEGIN
	SELECT TOP 1 @UpdSiteCode = SiteCode, @UpdStationID = StationID, @UpdBookingDate = BookingDate,@UpdRowID=RowID FROM  @BookingMap WHERE SuccessFlg IS NULL ORDER BY RowID

	EXECUTE [dbo].[spUpdateStationBookingv236] 
	   @SiteCode=@UpdSiteCode
	  ,@StationID=@UpdStationID
	  ,@BookingDate=@UpdBookingDate
	  ,@SuccessFlg=@SuccessFlg OUTPUT

	  IF(@SuccessFlg=0)
	  BEGIN
		UPDATE @BookingMap
		SET SuccessFlg=0
		WHERE RowID=@UpdRowID
	  END
	  ELSE IF(@SuccessFlg=1)
	  BEGIN
		UPDATE @BookingMap
		SET SuccessFlg=1
		WHERE RowID=@UpdRowID

		SELECT @UpdStationID
		SELECT * FROm @BookingMap

		DELETE FROM @BookingMap WHERE StationID=@UpdStationID AND SuccessFlg IS NULL

		UPDATE @Stations
		SET NewBookingSuccess=1, NewBookingSlot=@UpdBookingDate
		WHERE StationID=@UpdStationID
	  END

END

--UPDATE Stations where only Failed
UPDATE @Stations
SET NewBookingSuccess=0
WHERE NewBookingSuccess IS NULL

--Update tblShipment
UPDATE ts
SET ts.BookingDate=s.NewBookingSlot, ts.ShipmentStatus=1,ts.SAPStatus=0
FROM tblShipment ts
INNER JOIN @Stations s ON s.StationID=ts.StationID
WHERE s.NewBookingSuccess=1

UPDATE ts
SET  ts.ShipmentStatus=-1
FROM tblShipment ts
INNER JOIN @Stations s ON s.StationID=ts.StationID
WHERE s.NewBookingSuccess=0


--SELECT * FROm @Stations
--SELECT * FROM @BookingMap

', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Manage unblock and auto check-out]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Manage unblock and auto check-out', 
		@step_id=22, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=24, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'
--Step 18: Auto check-out for inbound shipments
DECLARE 	
	@SiteCode VARCHAR(15),
	@StationID VARCHAR(50),
	@CheckOutFlg BIT,
	@GLABsID VARCHAR(50),
	@SuccessFlg BIT

DECLARE @ProcessTable TABLE(
	SiteCode VARCHAR(15),
	ID INT,
	StationID VARCHAR(50),
	DeliveryNo VARCHAR(50),
	TransportNo VARCHAR(50),
	DirectionFlg BIT,
	CheckOutBlock BIT,
	CheckOutAllow BIT,
	DocumentStatus SMALLINT
)

DECLARE @Process TABLE(
	SiteCode VARCHAR(15),
	StationID VARCHAR(50),
	CheckOutFlg BIT
)


INSERT INTO @ProcessTable
SELEct ts.SiteCode, ts.id, ts.StationID, tc.DeliveryNo, ts.TransportID,1, ts.CheckOutBlock, ts.CheckOutAllow, tsd.DocumentStatus FROM tblShipment ts
INNER JOIN tblTransport tts ON tts.TransportNo=ts.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=ts.SiteCode
INNER JOIN tblCargo tc ON tc.TransportID=tts.TransportNo AND tc.SourceSiteCode=ts.SiteCode 
LEFT OUTER JOIN tblShipmentDocument tsd ON tsd.TransportID=tc.TransportID AND tsd.DeliveryNo=tc.DeliveryNo AND tc.Status=1 
WHERE ts.ShipmentStatus=4 --AND ts.id=1111

INSERT INTO @ProcessTable
SELEct ts.SiteCode, ts.id,ts.StationID, tc.DeliveryNo, ts.TransportID,0, ts.CheckOutBlock, ts.CheckOutAllow, tsd.DocumentStatus FROM tblShipment ts
INNER JOIN tblTransport tts ON tts.TransportNo=ts.TransportID
INNER JOIN tblClientParams cp ON cp.SiteCode=ts.SiteCode
INNER JOIN tblCargo tc ON tc.TransportID=tts.TransportNo AND tc.DestinationSiteCode=ts.SiteCode 
LEFT OUTER JOIN tblShipmentDocument tsd ON tsd.TransportID=tc.TransportID AND tsd.DeliveryNo=tc.DeliveryNo AND tc.Status=1 
WHERE ts.ShipmentStatus=4 AND ISNULL(ts.AutoCheckOutFlg,0)<>1 
----------------------------------------------

SELECT * FROm @ProcessTable

--Collect Unblock where only incoming(this should be unblocked and check-out)
INSERT INTO @Process
SELECT pt.SiteCode, pt.StationID,ISNULL(cp.AutoCheckOutFlg,0) FROM @ProcessTable pt
INNER JOIN tblClientParams cp ON cp.SiteCode=pt.SiteCode
WHERE NOT EXISTS(SELECT * FROM @ProcessTable pt2 WHERE pt2.StationID=pt.StationID AND DirectionFlg=1)
AND pt.CheckOutBlock=1 AND pt.CheckOutAllow IS NULL
GROUP BY pt.SiteCode,StationID,ISNULL(cp.AutoCheckOutFlg,0)


--Collect unblock for outgoing(this should checkout only)
INSERT INTO @Process
SELECT p.SiteCode, p.StationID,0 FROM @ProcessTable p 
INNER JOIN tblClientParams cp ON cp.SiteCode=p.SiteCode
WHERE DocumentStatus=1 AND CheckOutAllow IS NULL AND p.CheckOutBlock=1 
AND NOT EXISTS(
SELECT * FROM @ProcessTable p2 WHERE p2.StationID=p.StationID AND ISNULL(p2.DocumentStatus,0)<>1 AND p2.DirectionFlg=1)
AND NOT EXISTS(
SELECT 1 FROM tblShipment ts_pl
INNER JOIN tblCargo tc_pl ON tc_pl.TransportID=ts_pl.TransportID AND tc_pl.SourceSiteCode=ts_pl.SiteCode
WHERE ts_pl.StationID=p.StationID
  AND (
      ISNULL(tc_pl.PackingListStatus,2)=0
      OR EXISTS(
          SELECT 1 FROM tblShipmentDocument sd_pl
          WHERE sd_pl.TransportID=tc_pl.TransportID
            AND sd_pl.DeliveryNo=tc_pl.DeliveryNo
            AND sd_pl.DocCode=''PACKING_LIST''
            AND ISNULL(sd_pl.Status,0)=0
            AND ISNULL(sd_pl.DocumentStatus,0)<>-1
      )
  )
)
AND EXISTS(SELECT * FROM @ProcessTable pt2 WHERE pt2.StationID=p.StationID AND DirectionFlg=1)
GROUP BY p.SiteCode,p.StationID


SELECT * FROm @Process


WHILE EXISTS(SELECT * FROM @Process)
BEGIN
	SELECT TOP 1 @SiteCode = p.SiteCode, @StationID = p.StationID, @CheckOutFlg=p.CheckOutFlg FROM @Process p

	EXECUTE [dbo].[spUpdateStationv232] 
	   @SiteCode
	  ,@StationID
	  ,@BlockFlg=0
	  ,@SuccessFlg=@SuccessFlg OUTPUT

	SELECT ''Unblock'',@SiteCode,@StationID, @SuccessFlg
	IF(@SuccessFlg=1 AND @CheckOutFlg=1)
	BEGIN
			EXECUTE [dbo].[spCreateCheckOutv223]
				@SiteCode=@SiteCode,
				@StationID=@StationID,
				@GLABsID = @GLABsID OUT,
				@SuccessFlg=@SuccessFlg OUT

		SELECT ''CheckOut'',@SiteCode,@StationID, @SuccessFlg
	END

	DELETE p FROM @Process p WHERE p.StationID=@StationID
END
', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Send out error notificartions]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Send out error notificartions', 
		@step_id=23, 
		@cmdexec_success_code=0, 
		@on_success_action=3, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'-- Disabled in Sandbox Middleware_prod so test/sandbox errors do not spam email notifications
SELECT 1 AS Step23_Notifications_Disabled_In_Sandbox;', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback
/****** Object:  Step [Archive Process]    Script Date: 2026. 10. 13. 8:29:19 ******/
EXEC @ReturnCode = msdb.dbo.sp_add_jobstep @job_id=@jobId, @step_name=N'Archive Process', 
		@step_id=24, 
		@cmdexec_success_code=0, 
		@on_success_action=1, 
		@on_success_step_id=0, 
		@on_fail_action=2, 
		@on_fail_step_id=0, 
		@retry_attempts=0, 
		@retry_interval=0, 
		@os_run_priority=0, @subsystem=N'TSQL', 
		@command=N'DECLARE @SuccessFlg BIT

EXECUTE  [dbo].[spArchive] @SuccessFlg=@SuccessFlg OUT

SELECT @SuccessFlg', 
		@database_name=N'Middleware_prod', 
		@flags=0
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback

EXEC @ReturnCode = msdb.dbo.sp_update_job @job_id = @jobId, @start_step_id = 1;
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback;

EXEC @ReturnCode = msdb.dbo.sp_add_jobschedule
    @job_id = @jobId,
    @name = N'Middleware_prod 1 minute schedule',
    @enabled = 1,
    @freq_type = 4,
    @freq_interval = 1,
    @freq_subday_type = 4,
    @freq_subday_interval = 1,
    @freq_relative_interval = 0,
    @freq_recurrence_factor = 0,
    @active_start_date = 20260101,
    @active_end_date = 99991231,
    @active_start_time = 0,
    @active_end_time = 235959;
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback;

EXEC @ReturnCode = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N'(local)';
IF (@@ERROR <> 0 OR @ReturnCode <> 0) GOTO QuitWithRollback;

COMMIT TRANSACTION;
PRINT '  Created and enabled SQL Agent job: [' + @ProdJobName + ']';
GOTO EndSave;

QuitWithRollback:
    IF (@@TRANCOUNT > 0) ROLLBACK TRANSACTION;
    RAISERROR('Failed to create SQL Agent job for [Middleware_prod]!', 16, 1);
EndSave:
GO

IF OBJECT_ID('tempdb..##MiddlewareProdCloneState') IS NOT NULL
    DROP TABLE ##MiddlewareProdCloneState;
GO

/*====================================================================================================
  PHASE 7: FINAL VERIFICATION SUMMARY
====================================================================================================*/
USE [Middleware_prod];
GO

PRINT '================================================================================';
PRINT 'PHASE 7: Verification results for [Middleware_prod]';
PRINT '================================================================================';

-- 1. Client Parameters (Verify Sandbox GLABs URL, SAP Test CPI URL & Gate flags)
SELECT
    SiteCode,
    [url] AS GLABsUrl,
    [profile id] AS ProfileID,
    SAPUrl,
    ActiveFlg,
    QueryFlg,
    AutoEntryFlg,
    AutoExitFlg,
    AutoCheckOutFlg
FROM [dbo].[tblClientParams]
ORDER BY ActiveFlg DESC, SiteCode;

-- 2. Physical Gate Table (Verify GateAddress is cleared)
SELECT id, GateName, GateAddress, SiteCode, GateNo
FROM [dbo].[tblGate];

-- 3. Key Row Counts (Verify transactional = 0, Master & Statistical preserved)
SELECT
    (SELECT COUNT(*) FROM [dbo].[tblTransferIn])       AS TransferIn_ShouldBe0,
    (SELECT COUNT(*) FROM [dbo].[tblTransferOut])      AS TransferOut_ShouldBe0,
    (SELECT COUNT(*) FROM [dbo].[tblShipment])         AS Shipment_ShouldBe0,
    (SELECT COUNT(*) FROM [dbo].[tblCargo])            AS Cargo_ShouldBe0,
    (SELECT COUNT(*) FROM [dbo].[tblLog])              AS Log_ShouldBe0,
    (SELECT COUNT(*) FROM [dbo].[tblToken])            AS Token_ShouldBe0,
    (SELECT COUNT(*) FROM [dbo].[tblPartner])          AS Partner_Preserved,
    (SELECT COUNT(*) FROM [dbo].[tblProfile])          AS Profile_Preserved,
    (SELECT COUNT(*) FROM [dbo].[tblUsers])            AS Users_Preserved,
    (SELECT COUNT(*) FROM [dbo].[tblShipmentStat])     AS ShipmentStat_Preserved,
    (SELECT COUNT(*) FROM [dbo].[tblShipmentHistory])  AS ShipmentHistory_Preserved;

-- 4. SQL Agent Job Status for [Middleware_prod]
SELECT
    j.name AS JobName,
    j.enabled AS IsEnabled,
    SUSER_SNAME(j.owner_sid) AS OwnerLogin,
    COUNT(js.step_id) AS TotalSteps,
    SUM(CASE WHEN js.database_name = N'Middleware_prod' THEN 1 ELSE 0 END) AS ProdDbSteps
FROM msdb.dbo.sysjobs j
INNER JOIN msdb.dbo.sysjobsteps js ON js.job_id = j.job_id
WHERE EXISTS (
    SELECT 1 FROM msdb.dbo.sysjobsteps s2
    WHERE s2.job_id = j.job_id AND s2.database_name = N'Middleware_prod'
)
GROUP BY j.name, j.enabled, j.owner_sid;

PRINT '================================================================================';
PRINT '[Middleware_prod] clone + cleanup + sandbox config + v1.20 completed successfully!';
PRINT '================================================================================';
GO