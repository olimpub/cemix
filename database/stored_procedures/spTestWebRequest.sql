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
