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
