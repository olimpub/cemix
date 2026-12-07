/*====================================================================================================
  2A - SANDBOX ([Middleware_prod]) PACKING LIST UPDATE & ACTIVATION
  Target Server : HU-VP-MID01
  Target DB     : [Middleware_prod] (https://sandbox-cemix.glabs.me/)
  Prerequisite  : 1_cemixware_pdf\install_service.bat has been executed on HU-VP-MID01
====================================================================================================*/
USE [Middleware_prod];
GO

/*====================================================================================================
  CEMIX S/4HANA MIDDLEWARE - PACKING LIST UPDATE (CONSIGNEE GROUPING + FULL PALLETS + HU/EN TEMPLATES)
  Date: 2026-11-29
  Objects updated:
    1. [dbo].[tblPdfApiParams].[TemplateID_EN] (VARCHAR(100) NULL)
       - Stores the English PDF Generator API Template ID for foreign consignees (PartnerCountry <> 'HU').
       - [TemplateID] stores the Hungarian Template ID (PartnerCountry = 'HU' or empty).
    2. [dbo].[spSyncStationPickingLocationsS4] (v1.03)
       - Consolidates Packing List triggers per Consignee (TransportID + SourceSiteCode + DestinationPartnerID).
       - Triggers for ALL palletized Consignee groups (mixed pallets OR >= 1 full pallet).
    3. [dbo].[spGeneratePackingListS4] (v1.02)
       - Merges sibling deliveries of the same Consignee into 1 unified PDF.
       - Automatically switches between HU ([TemplateID]) and EN ([TemplateID_EN]) based on PartnerCountry.

  Configuration snippet for the local CemixPdfService (http://127.0.0.1:3002/pdf/generate):
    UPDATE [dbo].[tblPdfApiParams]
    SET [ApiUrl]        = 'http://127.0.0.1:3002/pdf/generate',
        [ApiKey]        = N'LOCAL',
        [ApiSecret]     = N'LOCAL',
        [Workspace]     = N'CEMIX',
        [TemplateID]    = 'HU',
        [TemplateID_EN] = 'EN',
        [ActiveFlg]     = 1
    WHERE [id] = 1;
====================================================================================================*/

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
			@DestSiteCode       VARCHAR(15),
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
		@DestSiteCode      = LTRIM(RTRIM(ISNULL(tc.DestinationSiteCode, ''))),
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

	-- Resolve Consignee (Árufogadó - WE) & Country:
	-- 1) tblPartner (regular customers & external plants like WG112)
	-- 2) tblClientParams (interfactory Cemix plants like H311/H312/H314/H315 whose partner_id is in tblClientParams!)
	-- 3) tblTransferTransportDeliveryArchive (direct SAP XML WE partner fallback)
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
	WHERE tp.GLABsID = @DestPartnerID
	   OR tp.PartnerCode = @DestPartnerID;

	IF ISNULL(LTRIM(RTRIM(@ConsigneeName)), N'') = N''
	BEGIN
		SELECT TOP 1
			@ConsigneeName    = cp.WHName,
			@ConsigneeCountry = UPPER(LTRIM(RTRIM(ISNULL(cp.WHCountry, 'HU')))),
			@ConsigneeAddress = LTRIM(RTRIM(
				CASE
					WHEN UPPER(LTRIM(RTRIM(ISNULL(cp.WHCountry, 'HU')))) NOT IN ('', 'HU')
					THEN UPPER(LTRIM(RTRIM(cp.WHCountry))) + N'-'
					ELSE N''
				END +
				ISNULL(NULLIF(cp.WHZIP, '') + N' ', N'') +
				ISNULL(NULLIF(cp.WHCity, '') + N', ', N'') +
				ISNULL(cp.WHAddress, N'')
			))
		FROM [dbo].[tblClientParams] cp
		WHERE (@DestPartnerID <> '' AND cp.partner_id = @DestPartnerID)
		   OR (@DestSiteCode <> '' AND cp.SiteCode = @DestSiteCode);
	END

	IF ISNULL(LTRIM(RTRIM(@ConsigneeName)), N'') = N''
	BEGIN
		SELECT TOP 1
			@ConsigneeName    = da.PartnerName,
			@ConsigneeCountry = UPPER(LTRIM(RTRIM(ISNULL(da.PartnerCountry, 'HU')))),
			@ConsigneeAddress = LTRIM(RTRIM(
				CASE
					WHEN UPPER(LTRIM(RTRIM(ISNULL(da.PartnerCountry, 'HU')))) NOT IN ('', 'HU')
					THEN UPPER(LTRIM(RTRIM(da.PartnerCountry))) + N'-'
					ELSE N''
				END +
				ISNULL(NULLIF(da.PartnerZIP, '') + N' ', N'') +
				ISNULL(NULLIF(da.PartnerCity, '') + N', ', N'') +
				ISNULL(da.PartnerAddress, N'')
			))
		FROM [dbo].[tblTransferTransportDeliveryArchive] da
		INNER JOIN [dbo].[tblTransferTransportArchive] ta ON ta.TransferID = da.TransferID
		INNER JOIN @ConsigneeDeliveries cd ON cd.DeliveryNo = da.DeliveryNo
		WHERE ta.TransportNo = @TransportID
		  AND NULLIF(LTRIM(RTRIM(da.PartnerName)), N'') IS NOT NULL
		ORDER BY da.TransferID DESC;
	END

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

		SET @ConsigneeName    = ISNULL(NULLIF(LTRIM(RTRIM(@ConsigneeName)), N''), ISNULL(@BuyerName, N''));
		SET @ConsigneeAddress = ISNULL(NULLIF(LTRIM(RTRIM(@ConsigneeAddress)), N''), ISNULL(@BuyerAddress, N''));
		SET @BuyerName        = ISNULL(NULLIF(LTRIM(RTRIM(@BuyerName)), N''), @ConsigneeName);
		SET @BuyerAddress     = ISNULL(NULLIF(LTRIM(RTRIM(@BuyerAddress)), N''), CASE WHEN CHARINDEX(N' / ', @BuyerName) > 0 THEN N'' ELSE @ConsigneeAddress END);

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
		-- OPENJSON WITH NVARCHAR(MAX) required because JSON_VALUE() truncates/returns NULL above 4000 chars!
		SELECT @Base64Pdf = LTRIM(RTRIM(j.[response]))
		FROM OPENJSON(@ReturnMsg)
		WITH ([response] NVARCHAR(MAX) '$.response') j;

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

PRINT 'Packing List update (TemplateID_EN + spSyncStationPickingLocationsS4 v1.03 + spGeneratePackingListS4 v1.02) deployed successfully.';
GO


-- ====================================================================================================
-- Interfactory destinationStation cargoGrouping=true fix (spCreateCargoBodyv223)
-- ====================================================================================================
/****** Object:  StoredProcedure [dbo].[spCreateCargoBodyv223]    Script Date: 2026. 10. 13. 8:28:31 ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO


CREATE OR ALTER PROCEDURE [dbo].[spCreateCargoBodyv223](
	@TransferID INT,
	@CargoID INT,
	@Body NVARCHAR(MAX) OUT,
	@SuccessFlg BIT OUT
)
AS 
BEGIN

BEGIN TRY

DECLARE @TransportExists BIT, @TransportID VARCHAR(100), @DeliveryNo VARCHAR(100),@Colli SMALLINT, @Comment NVARCHAR(500),@Direction BIT,  @SourcePriority VARCHAR(50), @DestinationPriority VARCHAR(50),@DirectionText VARCHAR(10),
@SourcePickupDate DATETIME,@DestinationPickupDate DATETIME, @UnixSourcePickupDate INT,@UnixDestinationPickupDate INT,
@SourcePartnerID VARCHAR(50), @DestinationPartnerID VARCHAR(50), @NoOfItems SMALLINT, @ShipmentID VARCHAR(50), @SourceStationID VARCHAR(50), @DestinationStationID VARCHAR(50),@SourceSiteID VARCHAR(15), @DestinationSiteID VARCHAR(15),
@IncludedText VARCHAR(100),@SourceShipmentRule VARCHAR(50), @DestinationShipmentRule VARCHAR(50),@CarrierID VARCHAR(50),@SourceCargoOperationsID VARCHAR(50), @DestinationCargoOperationsID VARCHAR(50), @Cntr SMALLINT,@Weight NUMERIC(9,3), @CargoGLABsID VARCHAR(50),
@ReferenceNo VARCHAR(100), @ContactName NVARCHAR(200),@ContactPhone VARCHAR(50), @ContactPhoneCountry VARCHAR(3),
@ContactPhoneNumber VARCHAR(20), @LicensePlate1 VARCHAR(50), @LicensePlate2 VARCHAR(50), @TransportNo2 VARCHAR(100),@IncludedCtr SMALLINT, @SourceGroupingFlg BIT, @DestinationGroupingFlg BIT,
@DriverName NVARCHAR(200), @DriverPhone VARCHAR(100), @DriverPhone1 VARCHAR(3),@DriverPhone2 VARCHAR(30)


DECLARE @References TABLE(
	ReferenceNo VARCHAR(50)	
)



DECLARE @IncludedTbl TABLE(
	RowID INT IDENTITY(1,1),
	IncludedType VARCHAR(100)
)


SELECT @CargoGLABsID =  tc.GLABsID , @TransportID =tc.TransportID, @DeliveryNo=tc.DeliveryNo, @Colli = tc.Colli, @Comment=tc.Comment, @Direction=tc.Direction, @SourcePartnerID=tc.SourcePartnerID, @DestinationPartnerID= tc.DestinationPartnerID, 
@SourceSiteID=tc.SourceSiteCode, @DestinationSiteID=tc.DestinationSiteCode,@ContactName=ISNULL(tc.ContactInfo,''), @ContactPhone=[dbo].[FnRemoveNonNumCharacters](tc.ContactPhone), @Weight=(tc.Weight/1000),
@SourceCargoOperationsID = tc.SourceOperationsID, @DestinationCargoOperationsID =tc.DestinationOperationsID
FROM tblCargo tc WHERE id=@CargoID

SELECT @NoOfItems = COUNT(*) FROM tblCargoItem WHERE DeliveryNo=@DeliveryNo

SELECT @ShipmentID=tss.GLABsID,@CarrierID=tss.CarrierID , @LicensePlate1=tss.LicensePlate1, @LicensePlate2 = tss. LicensePlate2, @TransportNo2=tss.MergeTransportNo, @DriverName =  tss.DriverName, @DriverPhone = [dbo].[FnRemoveNonNumCharacters](tss.DriverPhone) FROM tblShipment ts
INNER JOIN tblTransport tss ON tss.TransportNo=ts.TransportID
WHERE tss.TransportNo=@TransportID

IF(ISNULL(@SourceSiteID,'')<>'')
BEGIN
	SELECT @SourceShipmentRule = ts.ShipmentRule, @SourcePriority = ts.Priority, @SourcePickupDate = ts.PickupDate, @SourceStationID= ts.StationID FROm tblShipment ts WHERE ts.TransportID=@TransportID AND ts.SiteCode=@SourceSiteID
END

IF(ISNULL(@DestinationSiteID,'')<>'')
BEGIN
	SELECT @DestinationShipmentRule = ts.ShipmentRule, @DestinationPriority = ts.Priority, @DestinationPickupDate =   ts.PickupDate, @DestinationStationID= ts.StationID FROm tblShipment ts WHERE ts.TransportID=@TransportID AND ts.SiteCode=@DestinationSiteID
END

--SELECT @SourceSiteID, @SourceStationID, @TransportID
--NEED TO MANAGE!!!!

IF(@TransportNo2 IS NOT NULL)
BEGIN
	SELECT @ShipmentID=tss.GLABsID,@CarrierID=tss.CarrierID , @LicensePlate1=tss.LicensePlate1, @LicensePlate2 = tss. LicensePlate2, @DriverName =  tss.DriverName, @DriverPhone = [dbo].[FnRemoveNonNumCharacters](tss.DriverPhone) FROM tblShipment ts
	INNER JOIN tblTransport tss ON tss.TransportNo=ts.TransportID
	WHERE tss.TransportNo=@TransportNo2

	IF EXISTS(SELECT * FROm tblShipment ts WHERE ts.SiteCode=@SourceSiteID AND ts.TransportID=@TransportNo2)
	BEGIN
		SELECT @SourceShipmentRule = ts.ShipmentRule, @SourcePriority = ts.Priority, @SourcePickupDate = ts.PickupDate, @SourceStationID= ts.StationID 
		FROm tblShipment ts WHERE ts.TransportID=@TransportNo2 AND ts.SiteCode=@SourceSiteID
	END

	IF EXISTS(SELECT * FROm tblShipment ts WHERE ts.SiteCode=@DestinationSiteID AND ts.TransportID=@TransportNo2)
	BEGIN
		SELECT @DestinationShipmentRule = ts.ShipmentRule, @DestinationPriority = ts.Priority, @DestinationPickupDate =   ts.PickupDate, @DestinationStationID= ts.StationID FROm tblShipment ts WHERE ts.TransportID=@TransportNo2 AND ts.SiteCode=@DestinationSiteID
	END	
END

IF(LEN(@DriverPhone)>=3)
BEGIN
	SELECT @DriverPhone1='+'+LEFT(@DriverPhone,2), @DriverPhone2=RIGHT(@DriverPhone,LEN(@DriverPhone)-2)
END

IF(ISNULL(@SourcePickupDate,'')<>'' )
BEGIN
	SELECT @UnixSourcePickupDate=[dbo].[spGetUnixTimestamp](@SourcePickupDate)
END
IF(ISNULL(@DestinationPickupDate,'')<>'' )
BEGIN
	SELECT @UnixDestinationPickupDate=[dbo].[spGetUnixTimestamp](@DestinationPickupDate)
END


INSERT INTO @References
SELECT DISTINCT ci.OrderNo FROM tblCargoItem ci WHERE ci.DeliveryNo=@DeliveryNo

IF((SELECT COUNT(*) FROM @References)=0)
BEGIN
	SELECT @ReferenceNo='-'
END
ELSE IF((SELECT COUNT(*) FROM @References)=1)
BEGIN
	SELECT @ReferenceNo = rf.ReferenceNo FROM @References rf
END
ELSE
BEGIN
	SELECT @ReferenceNo='MULTIPLE'
END

IF (LEN(@ContactPhone)<3)
BEGIN
	SET @ContactPhone=NULL
END
ELSE
BEGIN
	IF(LEFT(@ContactPhone,2)='06')
	BEGIN
		SET @ContactPhoneCountry='+36'
	END
	ELSE
	BEGIN
		SET @ContactPhoneCountry= '+'+LEFT(@ContactPhone,2)
	END

	SELECT @ContactPhoneNumber=RIGHT(@ContactPhone,(LEN(@ContactPhone)-2))

END
/*
IF(@Direction=1)
BEGIN
	SET @DirectionText='out'
END
ELSE
BEGIN
	SET @DirectionText='in'
END
*/
--SELECT @ShipmentID, @Direction,@NoOfItems,@DeliveryNo

DELETE FROM JSONText WHERE TransferID=@TransferID

INSERT INTO JSONText
SELECT @TransferID,'data.type','''shipmentCargos''',''

IF(@CargoGLABsID IS NOT NULL)
BEGIN
	INSERT INTO JSONText
	SELECT @TransferID,'data.id',''''+@CargoGLABsID+'''','' 
END

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.number',''''+@DeliveryNo+'''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.colli',''''+CAST(@Colli AS varchar(10))+'''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.comment',''''+@Comment+'''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.ekaerCode','''''','' 

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.totalWeight',CAST(@Weight AS varchar(20)),'' 

INSERT INTO JSONText
SELECT @TransferID,'data.attributes.referenceNumber',''''+@ReferenceNo+'''','' 

IF(ISNULL(@ContactName,'')<>'')
BEGIN
	INSERT INTO JSONText
	SELECT @TransferID,'data.attributes.contactName',''''+@ContactName+'''',''
END

IF(ISNULL(@ContactPhone,'')<>'')
BEGIN
	INSERT INTO JSONText
	SELECT @TransferID,'data.attributes.contactPhone.countryCode',''''+@ContactPhoneCountry+'''',''

	INSERT INTO JSONText
	SELECT @TransferID,'data.attributes.contactPhone.number',''''+@ContactPhoneNumber+'''',''
END


--Partners
IF(@ShipmentID IS NULL)
BEGIN

	INSERT INTO JSONText
	SELECT @TransferID,'data.relationships.sourcePartnerOrigin.data.type','''partners''','' 

	INSERT INTO JSONText
	SELECT @TransferID,'data.relationships.sourcePartnerOrigin.data.id',''''+@SourcePartnerID+'''','' 

	INSERT INTO JSONText
	SELECT @TransferID,'data.relationships.destinationPartnerOrigin.data.type','''partners''','' 

	INSERT INTO JSONText
	SELECT @TransferID,'data.relationships.destinationPartnerOrigin.data.id',''''+@DestinationPartnerID+'''','' 

END
ELSE
BEGIN
	IF(ISNULL(@SourceSiteID,'')<>'' AND ISNULL(@DestinationSiteID,'')='')
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationPartnerOrigin.data.type','''partners''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationPartnerOrigin.data.id',''''+@DestinationPartnerID+'''','' 
	END
	
	IF(ISNULL(@SourceSiteID,'')='' AND ISNULL(@DestinationSiteID,'')<>'')
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourcePartnerOrigin.data.type','''partners''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourcePartnerOrigin.data.id',''''+@SourcePartnerID+'''','' 
	END

	IF(ISNULL(@DestinationSiteID,'')<>'' AND ISNULL(@SourceSiteID,'')<>'')
	BEGIN
		IF(ISNULL(@SourceStationID,'')='')
		BEGIN
			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.sourcePartnerOrigin.data.type','''partners''','' 

			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.sourcePartnerOrigin.data.id',''''+@SourcePartnerID+'''','' 
		END

		IF(ISNULL(@DestinationStationID,'')='')
		BEGIN
			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.destinationPartnerOrigin.data.type','''partners''','' 

			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.destinationPartnerOrigin.data.id',''''+@DestinationPartnerID+'''','' 
		END
	END

END

--Station
IF(ISNULL(@SourceSiteID,'')<>'')
BEGIN
	IF(@SourceStationID IS NULL)
	BEGIN
		INSERT INTO @IncludedTbl(IncludedType)
		SELECT 'sourceStation'

		SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='sourceStation'



		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceStation.data.pointer','''/included/'+CAST(@IncludedCtr AS VARCHAR(2))+'''','' 
	END
	ELSE
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceStation.data.type','''shipmentStations''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceStation.data.id',''''+@SourceStationID+'''','' 
	END
END

IF(ISNULL(@DestinationSiteID,'')<>'')
BEGIN
	IF(@DestinationStationID IS NULL)
	BEGIN
		INSERT INTO @IncludedTbl(IncludedType)
		SELECT 'destinationStation'

		SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='destinationStation'


		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationStation.data.pointer','''/included/'+CAST(@IncludedCtr AS VARCHAR(2))+'''','' 
	END
	ELSE
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationStation.data.type','''shipmentStations''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationStation.data.id',''''+@DestinationStationID+'''','' 
	END
END



/*
IF(@StationID IS NULL)
BEGIN
	IF(@Direction=1)
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceStation.data.pointer','''/included/0''','' 
	END
	ELSE
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationStation.data.pointer','''/included/0''','' 
	END
END
ELSE
BEGIN
	IF(@Direction=1)
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceStation.data.type','''shipmentStations''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceStation.data.id',''''+@StationID+'''','' 
	END
	ELSE
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationStation.data.type','''shipmentStations''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationStation.data.id',''''+@StationID+'''','' 
	END
END

*/

--Shipment
IF(@ShipmentID IS NULL)
BEGIN
		INSERT INTO @IncludedTbl(IncludedType)
		SELECT 'shipment'

		SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='shipment'

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.shipment.data.pointer','''/included/'+CAST(@IncludedCtr AS VARCHAR(2))+'''','' 
END
ELSE
BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.shipment.data.type','''shipments''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.shipment.data.id',''''+@ShipmentID+'''','' 
END


--CargoOperations
IF(ISNULL(@SourceSiteID,'')<>'')
BEGIN
	IF(ISNULL(@SourceCargoOperationsID,'') ='')-- AND ISNULL(@UnixSourcePickupDate,0)<>0)
	BEGIN
			IF(ISNULL(@UnixSourcePickupDate,0)<>0)
			BEGIN
			INSERT INTO @IncludedTbl(IncludedType)
			SELECT 'sourceOperation'

			SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='sourceOperation'

			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.sourceOperation.data.pointer','''/included/'+CAST(@IncludedCtr AS VARCHAR(2))+'''','' 
		END
	END
	ELSE
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceOperation.data.type','''cargoOperations''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceOperation.data.id',''''+@SourceCargoOperationsID+'''','' 
	END
END

IF(ISNULL(@DestinationSiteID,'')<>'')
BEGIN
	IF(ISNULL(@DestinationCargoOperationsID,'') ='' )
	BEGIN
		IF(ISNULL(@UnixDestinationPickupDate,0)<>0)
		BEGIN
			INSERT INTO @IncludedTbl(IncludedType)
			SELECT 'destinationOperation'

			SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='destinationOperation'

			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.destinationOperation.data.pointer','''/included/'+CAST(@IncludedCtr AS VARCHAR(2))+'''',''
		END
	END
	ELSE
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationOperation.data.type','''cargoOperations''',''  

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationOperation.data.id',''''+@DestinationCargoOperationsID+'''','' 
	END
END

/*
IF(@CargoOperationsID IS NULL)
BEGIN
	IF(@Direction=1)
	BEGIN
		IF(@ShipmentID IS NULL)
		BEGIN
			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.sourceOperation.data.pointer','''/included/2''','' 
		END
		ELSE
		BEGIN
			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.sourceOperation.data.pointer','''/included/0''','' 
		END
	END
	ELSE
	BEGIN
		IF(@ShipmentID IS NULL)
		BEGIN
			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.destinationOperation.data.pointer','''/included/2''',''
		END
		ELSE
		BEGIN
			INSERT INTO JSONText
			SELECT @TransferID,'data.relationships.destinationOperation.data.pointer','''/included/0''',''
		END
	END
END
ELSE
BEGIN
	IF(@Direction=1)
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceOperation.data.type','''cargoOperations''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.sourceOperation.data.id',''''+@CargoOperationsID+'''','' 
	END
	ELSE
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationOperation.data.type','''cargoOperations''',''  

		INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.destinationOperation.data.id',''''+@CargoOperationsID+'''','' 
	END
END
*/
--Items
/*
DECLARE @Pos SMALLINT
IF(@ShipmentID IS NULL)
BEGIN
	SET @Pos=2
END
ELSE
BEGIN
	SET @Pos=0
END 

UPDATE ci
SET ci.IncludedText=(SELECT '/included/'+CAST(COUNT(*)+@Pos AS varchar(5)) FROM [dbo].[tblCargoItem] cii WHERE cii.ItemNo<ci.ItemNo AND cii.DeliveryNo=ci.DeliveryNo)
FROM  [dbo].[tblCargoItem] ci
WHERE ci.DeliveryNo=@DeliveryNo

DECLARE @IncludedTextTable TABLE(
	IncludedText VARCHAR(100)
)

INSERT INTO @IncludedTextTable
SELECT ci.IncludedText
FROM  [dbo].[tblCargoItem] ci
WHERE ci.DeliveryNo=@DeliveryNo



WHILE EXISTS(SELECT * FROM @IncludedTextTable)
BEGIN
	SELECT TOP 1 @IncludedText =  it.IncludedText FROM @IncludedTextTable it

	INSERT INTO JSONText
		SELECT @TransferID,'data.relationships.items.data.s@.r@',''''+@IncludedText+'''','pointer' 

	DELETE FROM @IncludedTextTable WHERE IncludedText=@IncludedText 
END
*/
DECLARE @MaxID INT
SELECT @MaxID=MAX(RowID)+1 FROM JSONText js
WHERE js.TransferID=@TransferID

DECLARE @RemoveSegmentList TABLE(
	RemoveSegment VARCHAR(500)
)



--INCLUDED PART
IF EXISTS(SELECT * FROM @IncludedTbl WHERE IncludedType='sourceStation')
BEGIN
	SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='sourceStation'

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.type','''shipmentStations''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.specials.cargoGrouping','CAST(1 AS BIT)','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.relationships.shipmentRuleOrigin.data.type','''shipmentRules''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.relationships.shipmentRuleOrigin.data.id',''''+@SourceShipmentRule+'''','' 

	IF(ISNULL(@SourcePriority,'')<>'')
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.relationships.priority.data.type','''priorities''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.relationships.priority.data.id',''''+@SourcePriority+'''','' 
	END	
	INSERT INTO @RemoveSegmentList
	SELECT 'included'+CAST(@IncludedCtr AS VARCHAR(2))
END


IF EXISTS(SELECT * FROM @IncludedTbl WHERE IncludedType='destinationStation')
BEGIN
	SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='destinationStation'

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.type','''shipmentStations''','' 
	-- Interfactory (source & destination plants both present): enable cargoGrouping on destinationStation too
	IF(ISNULL(@SourceSiteID,'')<>'' AND ISNULL(@DestinationSiteID,'')<>'')
	BEGIN
		INSERT INTO JSONText
			SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.specials.cargoGrouping','CAST(1 AS BIT)','' 
	END
	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.relationships.shipmentRuleOrigin.data.type','''shipmentRules''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.relationships.shipmentRuleOrigin.data.id',''''+@DestinationShipmentRule+'''','' 

	IF(ISNULL(@DestinationPriority,'')<>'' AND (ISNULL(@SourceSiteID,'')=''))
	BEGIN
		INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.relationships.priority.data.type','''priorities''','' 

		INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.relationships.priority.data.id',''''+@DestinationPriority+'''','' 
	END	
	INSERT INTO @RemoveSegmentList
	SELECT 'included'+CAST(@IncludedCtr AS VARCHAR(2))
END


IF EXISTS(SELECT * FROM @IncludedTbl WHERE IncludedType='shipment')
BEGIN
	SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='shipment'

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.type','''shipments''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.transportId',''''+[dbo].[fnCutLeadZeros](@TransportID)+'''','' 

	IF(@LicensePlate1 IS NOT NULL)
	BEGIN
		INSERT INTO JSONText
			SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.vehicleIds.plate1',''''+@LicensePlate1+'@pl1'+'''','' 
	END

	IF(@LicensePlate2 IS NOT NULL)
	BEGIN
		INSERT INTO JSONText
			SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.vehicleIds.plate2',''''+@LicensePlate2+'@pl2'+'''','' 
	END

	IF(@DriverName IS NOT NULL)
	BEGIN
		INSERT INTO JSONText
			SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.driver.name',''''+@DriverName+'''','' 
	END
	
	IF(@DriverPhone1 IS NOT NULL)
	BEGIN
		INSERT INTO JSONText
			SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.driver.phoneCountryCode',''''+@DriverPhone1+'''','' 
	END

	IF(@DriverPhone2 IS NOT NULL)
	BEGIN
		INSERT INTO JSONText
			SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.driver.phoneNumber',''''+@DriverPhone2+'''','' 
	END

	INSERT INTO @RemoveSegmentList
	SELECT 'included'+CAST(@IncludedCtr AS VARCHAR(2))
END



IF EXISTS(SELECT * FROM @IncludedTbl WHERE IncludedType='sourceOperation')
BEGIN
	SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='sourceOperation'

	INSERT INTO JSONText
	SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.type','''cargoOperations''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.readyForLoading',+CAST(@UnixSourcePickupDate AS VARCHAR(20)),'' 


	INSERT INTO @RemoveSegmentList
	SELECT 'included'+CAST(@IncludedCtr AS VARCHAR(2))
END

IF EXISTS(SELECT * FROM @IncludedTbl WHERE IncludedType='destinationOperation')
BEGIN
	SELECT @IncludedCtr=(RowID-1) FROM @IncludedTbl WHERE IncludedType='destinationOperation'

	INSERT INTO JSONText
	SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.type','''cargoOperations''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.included'+CAST(@IncludedCtr AS VARCHAR(2))+'.attributes.readyForLoading',+CAST(@UnixDestinationPickupDate AS VARCHAR(20)),'' 


	INSERT INTO @RemoveSegmentList
	SELECT 'included'+CAST(@IncludedCtr AS VARCHAR(2))
END
/*
IF(@CargoOperationsID IS NULL)
BEGIN
	INSERT INTO JSONText
		SELECT @TransferID,'included.included2.type','''cargoOperations''','' 
	/*
	INSERT INTO JSONText
		SELECT @TransferID,'included.included2.attributes.direction',''''+@DirectionText+'''','' 
	*/
	INSERT INTO JSONText
		SELECT @TransferID,'included.included2.attributes.readyForLoading',+CAST(@UnixPickupDate AS VARCHAR(20)),'' 


	INSERT INTO @RemoveSegmentList
	SELECT 'included2'
END
  */
/*
DECLARE @Items TABLE(
	RowID INT
)
INSERT INTO @Items
SELECT id FROM tblCargoItem WHERE DeliveryNo=@DeliveryNo
DECLARE @RowID INT, @ItemCode VARCHAR(20),@ItemName NVARCHAR(300),@Qty NUMERIC(9,2),@RowComment NVARCHAR(1000),@Picking VARCHAR(10),@QtyUnit VARCHAR(50), @ItemSegment VARCHAR(20)
WHILE EXISTS(SELECT * FROM @Items)
BEGIN
	SELECT TOP 1  @RowID = RowID FROM @Items ORDER BY RowID

	SELECT  @ItemCode=ci.ItemCode,@ItemName = ci.ItemName, @Qty = ci.Qty, @RowComment =  ci.Comment, @Picking = ci.PickingFlg /*CASE ci.PickingFlg WHEN 1 THEN 'true' ELSE 'false' END*/,@QtyUnit = ci.QtyUnitID, @ItemSegment = REPLACE(ci.IncludedText,'/','') FROM tblCargoItem ci WHERE ci.id=@RowID

	INSERT INTO JSONText
		SELECT @TransferID,'included.'+@ItemSegment+'.type','''cargoItems''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.'+@ItemSegment+'.attributes.code',''''+@ItemCode+'''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.'+@ItemSegment+'.attributes.name',''''+@ItemName+'''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.'+@ItemSegment+'.attributes.quantity',CAST(@Qty AS varchar(10)),'' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.'+@ItemSegment+'.attributes.comment',''''+@RowComment+'''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.'+@ItemSegment+'.attributes.picking.required','CAST('+CAST(@Picking AS varchar(10))+'AS BIT)','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.'+@ItemSegment+'.relationships.quantityUnit.data.type','''quantityUnits''','' 

	INSERT INTO JSONText
		SELECT @TransferID,'included.'+@ItemSegment+'.relationships.quantityUnit.data.id',''''+@QtyUnit+'''','' 

	INSERT INTO @RemoveSegmentList
	SELECT @ItemSegment

	DELETE FROM @Items WHERE RowID=@RowID
END
*/


UPDATE js
SET js.JsonField=REPLACE(JsonField,'@',CAST(js.RowID AS varchar(10)))
FROM JSONText js
WHERE js.TransferID=@TransferID
--ADD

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

DECLARE @Replace TABLE(
	RowID VARCHAR(10),
	ReplaceText VARCHAR(100)
)

INSERT INTO @Replace
SELECT CAST(js.RowID AS varchar(9)),js.JsonSQL FROM JSONText js
WHERE js.TransferID=@TransferID
AND JsonSQL<>''


DECLARE @From VARCHAR(10),@To VARCHAR(100)

INSERT INTO @Replace
SELECT '',RemoveSegment FROM @RemoveSegmentList

SELECT @Cntr= COUNT(*) FROM @Replace

WHILE EXISTS(SELECT * FROM @Replace)
BEGIN
	SELECT TOP 1 @From=ReplaceText FROM @Replace
	SELECT @Body=REPLACE(@Body,('"'+@From+'":'),'')
	DELETE @Replace WHERE ReplaceText=@From
END

--Fix Plate
SELECT @Body=REPLACE(@Body,'"plate1":','')
SELECT @Body=REPLACE(@Body,'"plate2":','')
SELECT @Body=REPLACE(@Body,'@pl1",','",')
SELECT @Body=REPLACE(@Body,'@pl1"}','"]')
SELECT @Body=REPLACE(@Body,'@pl2",','",')
SELECT @Body=REPLACE(@Body,'@pl2"}','"]')
SELECT @Body=REPLACE(@Body,'"vehicleIds":{','"vehicleIds":[')
--Fix Array
SELECT @Body=REPLACE(@Body,'"included":{','"included":[')
IF(@Cntr>0)
BEGIN
	SELECT @Body=LEFT(@Body,(LEN(@Body)-2))+']}'
END
PRINT 'Final'
PRINT '----------------------'
PRINT @Body
/*



SELECT @Body=REPLACE(@Body,'"items":{"data":{','"items":{"data":[')
DECLARE @MaxIncluded VARCHAR(2000),@MaxRep VARCHAR(2000)
SELECT @MaxIncluded=REPLACE(js.JsonText,'''','"')
FROM JSONText js
WHERE js.TransferID=@TransferID AND js.JsonSQL='pointer'
AND js.RowID=(SELECT MAX(jss.RowID) FROM JSONText jss WHERE jss.TransferID=@TransferID AND jss.JsonSQL='pointer')
SELECT @MaxRep=@MaxIncluded+'}}'

SELECT  @MaxRep
SELECT @MaxIncluded

SELECT @Body=REPLACE(@Body,@MaxRep,@MaxIncluded+'}]')

*/


-----


SET @SuccessFlg=1
END TRY
BEGIN CATCH
	SET @SuccessFlg=0
END CATCH
END
GO
PRINT 'spCreateCargoBodyv223 updated (interfactory destinationStation cargoGrouping=true).';
GO

PRINT 'Activating local CemixPdfService (http://127.0.0.1:3002/pdf/generate) in [Middleware_prod].[dbo].[tblPdfApiParams]...';
IF NOT EXISTS (SELECT 1 FROM [dbo].[tblPdfApiParams])
BEGIN
    INSERT INTO [dbo].[tblPdfApiParams] ([ApiUrl], [ApiKey], [ApiSecret], [Workspace], [TemplateID], [TemplateID_EN], [ActiveFlg])
    VALUES ('http://127.0.0.1:3002/pdf/generate', N'LOCAL', N'LOCAL', N'CEMIX', 'HU', 'EN', 1);
END
ELSE
BEGIN
    UPDATE [dbo].[tblPdfApiParams]
    SET [ApiUrl]        = 'http://127.0.0.1:3002/pdf/generate',
        [ApiKey]        = N'LOCAL',
        [ApiSecret]     = N'LOCAL',
        [Workspace]     = N'CEMIX',
        [TemplateID]    = 'HU',
        [TemplateID_EN] = 'EN',
        [ActiveFlg]     = 1
    WHERE [id] = (SELECT MIN([id]) FROM [dbo].[tblPdfApiParams]);
END
GO

SELECT * FROM [dbo].[tblPdfApiParams];
PRINT '[DONE] Sandbox [Middleware_prod] Packing List v1.20 is ACTIVE!';
GO
