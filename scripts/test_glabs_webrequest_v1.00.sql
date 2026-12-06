/*====================================================================================================
  CEMIX / GLABS AD-HOC API REQUEST TESTER & JSON STRUCTURE INSPECTOR
  Version:   v1.00
  Date:      2026-11-18
  Target DB: [Middleware_dev] vagy [Middleware_prod]

  Mit csinál ez a csomag?
  1. Létrehozza a [dbo].[spTestWebRequest] segédeljárást, amellyel BÁRMILYEN GLABs végpont
     (vagy tetszőleges külső URL) közvetlenül meghívható SSMS-ből anélkül, hogy Postmanre,
     token-másolgatásra lenne szükség, és anélkül, hogy szemetelné a tblTransferOut táblát.
  2. A választ egyszerre adja vissza:
     - nyers szövegként (ResponseBody),
     - SSMS-ben egy kattintással, csonkítás nélkül megnyitható XML ablakban (ClickableFullResponseXml),
     - valamint automatikusan szétbontott $.data és $.included táblázatként (DataType, ID,
       AttributesJson, RelationshipsJson), így azonnal látszik a pickingLocations és
       pickingLocations.items pontos JSON sémája!
====================================================================================================*/

-- USE [Middleware_prod]; -- vagy [Middleware_dev]
-- GO

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

CREATE OR ALTER PROCEDURE [dbo].[spTestWebRequest](
	@SiteCode       VARCHAR(15)   = NULL,               -- pl. 'H311', 'H312', 'H314', 'H315' (automatikus GLABs URL + Bearer token)
	@EndpointOrUrl  NVARCHAR(1000),                     -- Relatív GLABs útvonal (pl. 'stations/ST123?include=...') VAGY teljes 'https://...' URL
	@Method         NVARCHAR(20)  = N'GET',             -- 'GET', 'POST', 'PATCH', 'PUT', 'DELETE'
	@Body           NVARCHAR(MAX) = N'',                -- Opcionális request body
	@ContentType    NVARCHAR(100) = N'',                -- pl. 'application/vnd.api+json' vagy 'application/json'
	@Accept         NVARCHAR(100) = N'application/json',
	@CustomHeader   NVARCHAR(MAX) = NULL,               -- Opcionális egyedi header ('Key: Value&Key2: Value2&')
	@InspectJsonFlg BIT           = 1,                  -- 1 = külön táblában kilistázza a $.data és $.included elemeket
	@ResponseOut    NVARCHAR(MAX) = NULL OUTPUT,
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

	-- 1. URL feloldása (teljes https:// URL vagy relatív GLABs végpont a tblClientParams alapján)
	IF @TrimPath LIKE N'http://%' OR @TrimPath LIKE N'https://%'
	BEGIN
		SET @ResolvedURL = @TrimPath;
	END
	ELSE
	BEGIN
		IF ISNULL(LTRIM(RTRIM(@SiteCode)), '') = ''
		BEGIN
			RAISERROR('Relatív végpont esetén a @SiteCode megadása kötelező (pl. ''H311'').', 16, 1);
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
			RAISERROR('A megadott @SiteCode [%s] nem található a tblClientParams táblában.', 16, 1, @SiteCode);
			RETURN;
		END
	END

	-- 2. Token / Header összeállítása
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
				N'spGetToken sikertelen: SiteCode=' + ISNULL(@SiteCode, '') AS StatusDesc,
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

	-- 3. HTTP hívás közvetlenül CLR-en keresztül (nem ír a tblTransferOut táblába)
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

	-- 4. Result Set 1: Összefoglaló + nyers JSON + SSMS-ben kattintható teljes válasz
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

	-- 5. Result Set 2 & 3: JSON:API struktúra-bontó ($.data és $.included táblázatos nézetben)
	IF @InspectJsonFlg = 1 AND ISJSON(@RetMsg) = 1
	BEGIN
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
  HASZNÁLATI PÉLDÁK (Kijelölve rögtön futtathatóak!)
====================================================================================================*/

/*
-- ---------------------------------------------------------------------------------------------------
-- 1. PÉLDA: Legutóbbi olyan lezárt Cemix stationök megkeresése, ahol valóban volt tabletes komissiózás
--           (tblShipmentLog.PickingFlg = 1 vagy tblCargoItem.PickingFlg = 1), és az első lekérdezése
--           pickingLocations + pickingLocations.items include-dal!
-- ---------------------------------------------------------------------------------------------------
DECLARE @TestSiteCode  VARCHAR(15),
        @TestStationID VARCHAR(50),
        @Endpoint      NVARCHAR(1000);

-- Keresünk pár friss jelöltet (ezt a listát ki is írjuk):
SELECT TOP 10
    ts.id AS ShipmentRowID,
    ts.SiteCode,
    ts.StationID,
    ts.TransportID,
    ts.ShipmentStatus,
    ts.PickupDate
FROM dbo.tblShipment ts
INNER JOIN dbo.tblClientParams cp ON cp.SiteCode = ts.SiteCode AND cp.ActiveFlg = 1
WHERE ts.StationID IS NOT NULL
  AND ts.ShipmentStatus IN (4, 5)
  AND (
      EXISTS (
          SELECT 1
          FROM dbo.tblShipmentLog sl
          WHERE sl.StationID = ts.StationID
            AND sl.PickingFlg = 1
      )
      OR EXISTS (
          SELECT 1
          FROM dbo.tblCargo tc
          INNER JOIN dbo.tblCargoItem ci
              ON ci.TransportID = tc.TransportID
             AND ci.DeliveryNo = tc.DeliveryNo
          WHERE tc.TransportID = ts.TransportID
            AND tc.SourceSiteCode = ts.SiteCode
            AND ci.PickingFlg = 1
      )
  )
ORDER BY ts.id DESC;

-- Automatikusan kiválasztjuk a legfrissebbet (vagy írd át kézzel konkrét StationID-ra!):
SELECT TOP 1
    @TestSiteCode  = ts.SiteCode,
    @TestStationID = ts.StationID
FROM dbo.tblShipment ts
INNER JOIN dbo.tblClientParams cp ON cp.SiteCode = ts.SiteCode AND cp.ActiveFlg = 1
WHERE ts.StationID IS NOT NULL
  AND ts.ShipmentStatus IN (4, 5)
  AND EXISTS (
      SELECT 1
      FROM dbo.tblShipmentLog sl
      WHERE sl.StationID = ts.StationID
        AND sl.PickingFlg = 1
  )
ORDER BY ts.id DESC;

IF @TestStationID IS NOT NULL
BEGIN
    SET @Endpoint = N'stations/' + @TestStationID + N'?include=cargoOperations,shipment,pickingLocations,pickingLocations.items';
    EXEC dbo.spTestWebRequest
        @SiteCode      = @TestSiteCode,
        @EndpointOrUrl = @Endpoint;
END

-- ---------------------------------------------------------------------------------------------------
-- 2. PÉLDA: Konkrét StationID lekérdezése kézzel (pickingLocations + pickingLocations.items):
-- ---------------------------------------------------------------------------------------------------
EXEC dbo.spTestWebRequest
    @SiteCode      = 'H311',
    @EndpointOrUrl = 'stations/IDE_IRD_A_STATION_ID_T?include=cargoOperations,shipment,pickingLocations,pickingLocations.items';

-- ---------------------------------------------------------------------------------------------------
-- 3. PÉLDA: 3. fejlesztési elem (stationBookings + stationBookings.creator) ellenőrzése:
-- ---------------------------------------------------------------------------------------------------
EXEC dbo.spTestWebRequest
    @SiteCode      = 'H311',
    @EndpointOrUrl = 'stations/IDE_IRD_A_STATION_ID_T?include=stages,pickingWorks,stages.creator,pickingWorks.creator,stationBookings,stationBookings.creator,currentBooking,currentBooking.creator';

-- ---------------------------------------------------------------------------------------------------
-- 4. PÉLDA: Tetszőleges teljes URL (pl. stage.glabs.me saját Bearer tokennel vagy SiteCode tokennel):
-- ---------------------------------------------------------------------------------------------------
EXEC dbo.spTestWebRequest
    @EndpointOrUrl = 'https://stage.glabs.me/api/05d12589-00e0-11ec-a496-005056ad4fc8/stations?include=pickingLocations,pickingLocations.items&page[size]=5',
    @CustomHeader  = 'Authorization: Bearer IDE_A_STAGE_TOKEN&';
*/
