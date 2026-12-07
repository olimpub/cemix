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
