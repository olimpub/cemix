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
