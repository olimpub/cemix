/*====================================================================================================
  HOTFIX: spLoadDocumentS4 (v1.02) - Prevent silent archiving on failed/empty PDF download
  Date:   2026-11-11
====================================================================================================*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE OR ALTER PROCEDURE [dbo].[spLoadDocumentS4](
	@TransferID INT,
	@SuccessFlg BIT OUT
)
/*
Version 1.02

1.02	:		Fixed silent archive bug when PDF download fails or returns empty content:
				- Expanded @PdfUrl / @DecodedUrl to NVARCHAR(MAX) and @TransportNo / @DeliveryNo to VARCHAR(100)
				- Added pre-checks for missing document row, unresolved @GLABsID, and empty decoded URL
				- Added curl --fail, --create-dirs, timeouts, retries, and exit code validation
				- Enforced PowerShell $ErrorActionPreference = 'Stop' and non-empty PDF validation (prevents 3-byte BOM-only .txt file)
				- Loaded Base64 into local @Base64Data via sp_executesql OUTPUT instead of shared dbo.PdfBase64 table
				- Added explicit non-empty @Base64Data and @@ROWCOUNT > 0 guards before archiving
				- Fixed LoadFlg=1 update filter (WHERE TransferID=@TransferID instead of WHERE id=@TransferID)
*/
AS
BEGIN
	SET NOCOUNT ON;

	DECLARE @Msg NVARCHAR(MAX),
			@TransportNo VARCHAR(100),
			@DeliveryNo VARCHAR(100),
			@FileID INT,
			@PdfUrl NVARCHAR(MAX),
			@GLABsID VARCHAR(100);

	SELECT
		@FileID = td.id,
		@TransportNo = td.TransportNo,
		@DeliveryNo = td.DeliveryNo,
		@PdfUrl = td.PDFData
	FROM [dbo].[tblTransferTransportDocument] td
	WHERE td.TransferID = @TransferID;

	SELECT
		@GLABsID = [dbo].[fnGetDocumentTypev225](td.DocType, ts.SiteCode, ts.SelfOrganized)
	FROM [dbo].[tblTransferTransportDocument] td
	INNER JOIN [dbo].[tblTransport] ts ON ts.TransportNo = td.TransportNo
	WHERE td.TransferID = @TransferID;

	BEGIN TRY
		IF @FileID IS NULL
		BEGIN
			THROW 50001, 'Document record not found in tblTransferTransportDocument for the given TransferID.', 1;
		END

		IF @GLABsID IS NULL
		BEGIN
			THROW 50002, 'Cannot resolve GLABs document type ID (transport not yet in tblTransport or unmapped DocType).', 1;
		END

		-- Step 1: Download file
		DECLARE @DecodedUrl NVARCHAR(MAX);
		DECLARE @DecodedBinary VARBINARY(MAX);
		DECLARE @OutputPath VARCHAR(255);
		DECLARE @TempTxtFile NVARCHAR(255);
		DECLARE @CleanupCmd VARCHAR(1000);
		DECLARE @CurlCommand VARCHAR(8000);
		DECLARE @CmdShell VARCHAR(2000);
		DECLARE @CmdExitCode INT;
		DECLARE @CmdErr NVARCHAR(1000);
		DECLARE @SQL NVARCHAR(MAX);
		DECLARE @Base64Data NVARCHAR(MAX);
		DECLARE @InsertedDocID INT;
		DECLARE @InsertedRows INT;

		DECLARE @CmdOutput TABLE(
			ID INT IDENTITY(1,1) PRIMARY KEY,
			Output NVARCHAR(MAX)
		);

		-- Set the local output path where you want to save the PDF
		SELECT @OutputPath = 'C:\SAPFiles\' + CAST(@FileID AS VARCHAR(20)) + '.pdf';
		SELECT @TempTxtFile = 'C:\SAPFiles\' + CAST(@FileID AS VARCHAR(20)) + '.txt';
		SET @DecodedBinary = dbo.fnBase64DecodeXML(@PdfUrl);

		-- Convert VARBINARY to NVARCHAR
		SELECT @DecodedUrl = LTRIM(RTRIM(CAST(CAST(@DecodedBinary AS VARCHAR(MAX)) AS NVARCHAR(MAX))));

		IF ISNULL(@DecodedUrl, '') = ''
		BEGIN
			THROW 50003, 'Decoded PDF URL is empty or invalid Base64.', 1;
		END

		-- Clean up any stale files from previous attempts
		SET @CleanupCmd = 'DEL /F /Q "' + @OutputPath + '" "' + @TempTxtFile + '" 2>NUL';
		EXEC xp_cmdshell @CleanupCmd, NO_OUTPUT;

		-- Download PDF (--fail rejects HTTP 4xx/5xx error pages; --create-dirs ensures C:\SAPFiles exists; retry transient network hiccups)
		SET @CurlCommand = 'curl -s -S -f --create-dirs --connect-timeout 15 --max-time 60 --retry 2 --retry-delay 2 -o "' + @OutputPath + '" "' + @DecodedUrl + '" 2>&1';

		DELETE FROM @CmdOutput;
		INSERT INTO @CmdOutput (Output)
		EXEC @CmdExitCode = xp_cmdshell @CurlCommand;

		IF ISNULL(@CmdExitCode, -1) <> 0
		BEGIN
			SELECT TOP 1 @CmdErr = Output FROM @CmdOutput WHERE ISNULL(LTRIM(RTRIM(Output)), '') <> '' ORDER BY ID DESC;
			SET @Msg = 'PDF download failed via curl (exit code ' + CAST(ISNULL(@CmdExitCode, -1) AS VARCHAR(10)) + '): ' + ISNULL(@CmdErr, 'No output');
			THROW 50004, @Msg, 1;
		END

		-----------------------------------
		-- Step 2: Load data from file and convert to Base64
		SET @CmdShell = 'powershell -NoProfile -Command "$ErrorActionPreference = ''Stop''; ' +
						'$path = ''' + @OutputPath + '''; ' +
						'if (-not (Test-Path -LiteralPath $path)) { throw ''Downloaded PDF file does not exist.'' }; ' +
						'$bytes = [System.IO.File]::ReadAllBytes($path); ' +
						'if ($null -eq $bytes -or $bytes.Length -eq 0) { throw ''Downloaded PDF file is empty (0 bytes).'' }; ' +
						'$base64 = [Convert]::ToBase64String($bytes); ' +
						'if ([string]::IsNullOrWhiteSpace($base64)) { throw ''Converted Base64 string is empty.'' }; ' +
						'$base64 | Out-File -FilePath ''' + @TempTxtFile + ''' -Encoding UTF8;" 2>&1';

		DELETE FROM @CmdOutput;
		INSERT INTO @CmdOutput (Output)
		EXEC @CmdExitCode = xp_cmdshell @CmdShell;

		IF ISNULL(@CmdExitCode, -1) <> 0
		BEGIN
			SELECT TOP 1 @CmdErr = Output FROM @CmdOutput WHERE ISNULL(LTRIM(RTRIM(Output)), '') <> '' ORDER BY ID;
			SET @Msg = 'PowerShell Base64 conversion failed (exit code ' + CAST(ISNULL(@CmdExitCode, -1) AS VARCHAR(10)) + '): ' + ISNULL(@CmdErr, 'No output');
			THROW 50005, @Msg, 1;
		END

		-- Read Base64 content into local variable (avoids shared dbo.PdfBase64 race conditions and empty-table silent 0-row inserts)
		SET @SQL = N'SELECT @Base64Out = BulkColumn FROM OPENROWSET(BULK N''' + REPLACE(@TempTxtFile, '''', '''''') + N''', SINGLE_CLOB) AS Source;';
		EXEC sp_executesql @SQL, N'@Base64Out NVARCHAR(MAX) OUTPUT', @Base64Out = @Base64Data OUTPUT;

		IF @Base64Data IS NULL OR LEN(LTRIM(RTRIM(REPLACE(REPLACE(@Base64Data, CHAR(13), ''), CHAR(10), '')))) = 0
		BEGIN
			THROW 50006, 'Base64 PDF content is empty after reading temp file; aborting before archive.', 1;
		END

		-----------------------------------
		-- Step 3: Insert data to Shipment document
		INSERT INTO [dbo].[tblShipmentDocument]
			   ([TransportID]
			   ,[DeliveryNo]
			   ,[GLABsID]
			   ,[PDFData]
			   ,[CreateDate]
			   ,[Status]
			   ,[DocumentID]
			   ,[DocumentStatus])
		VALUES (
			   @TransportNo,
			   ISNULL(@DeliveryNo, ''),
			   @GLABsID,
			   @Base64Data,
			   GETDATE(),
			   0,
			   NULL,
			   NULL
		);

		SELECT @InsertedRows = @@ROWCOUNT, @InsertedDocID = SCOPE_IDENTITY();

		IF ISNULL(@InsertedRows, 0) = 0 OR @InsertedDocID IS NULL
		BEGIN
			THROW 50007, 'Insert into tblShipmentDocument affected 0 rows; aborting archive.', 1;
		END

		UPDATE ts
		SET ts.DeliveryNo = ISNULL((SELECT MIN(tc.DeliveryNo) FROM tblCargo tc WHERE tc.TransportID = ts.TransportID), '')
		FROM tblShipmentDocument ts
		WHERE ts.id = @InsertedDocID
		  AND ts.DeliveryNo = '';

		UPDATE tblTransferTransportDocument
		SET LoadFlg = 1
		WHERE TransferID = @TransferID;

		DELETE a
		FROM [dbo].[tblTransferTransportDocumentArchive] a
		INNER JOIN [dbo].[tblTransferTransportDocument] td ON td.id = a.id
		WHERE td.TransferID = @TransferID;

		INSERT INTO [dbo].[tblTransferTransportDocumentArchive]
				   ([id]
				   ,[TransferID]
				   ,[TransportNo]
				   ,[DeliveryNo]
				   ,[DocType]
				   ,[PDFData]
				   ,[CreateDate]
				   ,[LoadFlg])
		SELECT
					[id]
				   ,[TransferID]
				   ,[TransportNo]
				   ,[DeliveryNo]
				   ,[DocType]
				   ,[PDFData]
				   ,[CreateDate]
				   ,[LoadFlg]
		FROM [dbo].[tblTransferTransportDocument]
		WHERE TransferID = @TransferID;

		-- Delete from staging only after verified insert + archive
		DELETE FROM tblTransferTransportDocument WHERE TransferID = @TransferID;

		SET @Msg = 'SAP document load success';
		INSERT INTO tblLog(SPName, Inparams, Outparams, Msg, SuccessFlg, TransferIn, TransportNo, DeliveryNo, ProcessID)
		SELECT 'spLoadDocumentS4', '@TransferID=' + CAST(@TransferID AS VARCHAR(20)), '', @Msg, 1, @TransferID, @TransportNo, @DeliveryNo, 21;

		SET @SuccessFlg = 1;
	END TRY
	BEGIN CATCH
		UPDATE tblTransferTransportDocument
		SET LoadFlg = 0
		WHERE TransferID = @TransferID;

		SELECT @Msg = ERROR_MESSAGE();
		INSERT INTO tblLog(SPName, Inparams, Outparams, Msg, SuccessFlg, TransferIn, TransportNo, DeliveryNo, ProcessID)
		SELECT 'spLoadDocumentS4', '@TransferID=' + CAST(@TransferID AS VARCHAR(20)), '', @Msg, 0, @TransferID, @TransportNo, @DeliveryNo, 21;

		SET @SuccessFlg = 0;
	END CATCH
END
GO
