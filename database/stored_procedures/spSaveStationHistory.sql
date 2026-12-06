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
CREATE PROCEDURE [dbo].[spSaveStationHistory](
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
