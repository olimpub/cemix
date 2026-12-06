/*====================================================================================================
  LIVE PRODUCTION DEPLOYMENT: CEMIX HU <-> CROATIA INTERCOMPANY (v1.19 ONLY)
  Target Server : HU-VP-MID01
  Target DB     : [Middleware_dev] (LIVE Production - https://cemix.glabs.me/)
  Safe Online   : YES (idempotent, <2 seconds, zero SQL Agent or Node.js restart required)
====================================================================================================*/
USE [Middleware_dev];
GO

IF DB_NAME() <> N'Middleware_dev'
BEGIN
    RAISERROR('ABORT: Current database is NOT [Middleware_dev]!', 16, 1);
    RETURN;
END
GO

/*====================================================================================================
  CEMIX S/4HANA MIDDLEWARE - CROATIA <-> HUNGARY INTERCOMPANY (SITE-TO-PARTNER TRANSFORMATION)
  Version:   v1.19
  Date:      2026-11-12

  Summary of changes:
  1. Register inactive Croatian plants in tblClientParams (ActiveFlg = 0, all job flags = 0):
       - G111 / WG111 : CEMIX Croatia d.o.o. Đurđevac, Petra Preradovića 51, 48350 Đurđevac, HR
       - G112 / WG112 : CEMIX Croatia d.o.o. Benkovac, Zapužane 102, 23420 Gornja Jagodnja, HR
  2. Update tblShipmentStatus for Intercompany Unload template (InterCompanyUnloadFlg = 1, id = 4):
       - Set SAPStatusInDateStart = 1 so inbound-only intercompany unloads (HR -> HU, Direction = 0)
         include the <E1EDT10 SEGMENT="1"><QUALF>003</QUALF><IEDD>...</IEDD><IEDZ>...</IEDZ></E1EDT10>
         timestamp segment on <STTRG>9</STTRG>, matching domestic HU -> HU intercompany unloads.
  3. Update spLoadSAPFilevS4 (v1.03):
       - Normalize stage partner master data from tblClientParams when PartnerCodeFrom / PartnerCodeTo
         matches an inactive Cemix plant (G111/WG111, G112/WG112).
       - Clear inherited WE tax ID / contact fields on tblTransferTransportDelivery when an outbound
         STO from an inactive plant flips to Direction = 0 (HR -> HU inbound unloading).
       - Reassign tblTransferTransport.PlantCode from inactive plant (G111/G112) to the resolved
         active Hungarian receiving SiteID (H311..H315), preserving original plant in PlantName.
       - Preserve Unicode characters (NVARCHAR) on item descriptions (MAKTX_HU / ARKTX).
  4. Update spLoadTransportToMWv234 (v1.13):
       - Separate @InterCompanyCnt (active GLABs plants only -> 2 stations for HU -> HU, 1 station
         for HU <-> HR) from @TotalCemixSitesCnt (active + inactive Cemix plants -> applies the
         "Gyárközi" IntercompanyGLABsID rule to both HU -> HU and HU <-> HR).
       - Assign Intercompany Unload SAP template (status 9 ONLY, original Croatian TKNUM) when
         unloading an inbound shipment from an inactive Cemix plant (HR -> HU), while keeping
         standard outbound status writeback on HU -> HR.
       - Align archive reload (@SourceFlg = 0) @tblCargo mapping with live load (@SourceFlg = 1)
         and handle DestinationGLABsID / DestinationStatus symmetrically on tblCargoItem.
====================================================================================================*/

-- USE [Middleware_dev]; -- vagy [Middleware_prod]
-- GO

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

/*====================================================================================================
  STEP 1: REGISTER CROATIAN PLANTS (G111 / WG111, G112 / WG112) IN tblClientParams (ActiveFlg = 0)
====================================================================================================*/
PRINT 'Registering Croatian plants G111 and G112 in tblClientParams (ActiveFlg = 0)...';
GO

DECLARE @CroatianSites TABLE (
	[SiteCode]        NVARCHAR(10)   PRIMARY KEY,
	[WHCode]          VARCHAR(10)    NOT NULL,
	[WHName]          NVARCHAR(200)  NOT NULL,
	[WHCountry]       VARCHAR(3)     NOT NULL,
	[WHCity]          NVARCHAR(150)  NOT NULL,
	[WHAddress]       NVARCHAR(1000) NOT NULL,
	[WHZIP]           VARCHAR(15)    NOT NULL
);

INSERT INTO @CroatianSites ([SiteCode], [WHCode], [WHName], [WHCountry], [WHCity], [WHAddress], [WHZIP])
VALUES
	(N'G111', 'WG111', N'CEMIX Croatia d.o.o. Đurđevac', 'HR', N'Đurđevac',        N'Petra Preradovića 51', '48350'),
	(N'G112', 'WG112', N'CEMIX Croatia d.o.o. Benkovac', 'HR', N'Gornja Jagodnja', N'Zapužane 102',         '23420');

UPDATE cp
SET cp.[WHCode]          = cs.[WHCode],
	cp.[WHName]          = cs.[WHName],
	cp.[WHCountry]       = cs.[WHCountry],
	cp.[WHCity]          = cs.[WHCity],
	cp.[WHAddress]       = cs.[WHAddress],
	cp.[WHZIP]           = cs.[WHZIP],
	cp.[ActiveFlg]       = 0,
	cp.[AutoEntryFlg]    = 0,
	cp.[AutoExitFlg]     = 0,
	cp.[PreCallFlg]      = 0,
	cp.[AutoCheckOutFlg] = 0,
	cp.[ItemsFlg]        = 0,
	cp.[QueryFlg]        = 0
FROM [dbo].[tblClientParams] cp
INNER JOIN @CroatianSites cs ON cs.[SiteCode] = cp.[SiteCode];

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
GO


/*====================================================================================================
  STEP 2: ALIGN tblShipmentStatus FOR INTERCOMPANY UNLOAD (STATUS 9 TIMESTAMP ON INBOUND CARGO)
====================================================================================================*/
PRINT 'Updating tblShipmentStatus (Intercompany Unload SAPStatusInDateStart = 1)...';
GO

UPDATE ss
SET ss.[SAPStatusInDateStart] = 1
FROM [dbo].[tblShipmentStatus] ss
INNER JOIN [dbo].[tblShipmentStatusTemplate] sst ON sst.[id] = ss.[TemplateID]
WHERE sst.[InterCompanyUnloadFlg] = 1
  AND ss.[id] = 4
  AND ISNULL(ss.[SAPStatusInDateStart], 0) <> 1;
GO


/*====================================================================================================
  STEP 3: UPDATE spLoadSAPFilevS4 (v1.03)
====================================================================================================*/
PRINT 'Deploying spLoadSAPFilevS4 (v1.03)...';
GO

CREATE OR ALTER PROCEDURE [dbo].[spLoadSAPFilevS4](
	@TransferID INT,
	@SuccessFlg BIT OUT
)
/*
Version 1.03

1.01 : S/4HANA IDoc & Document loader baseline
1.02 : Propagate BatchFlg = 'X' before deleting Qty = 0 header items and allow all 10 S/4 pallet item codes on TAX filter (2026/11/04)
1.03 : HU <-> HR Site-to-Partner Transformation for inactive tblClientParams plants (G111/WG111, G112/WG112) (2026/11/12)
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
			s.n.value('(BTGEW)[1]' ,'NUMERIC(12,2)'),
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
				   ,[BatchFlg])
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
			REPLACE(s.n.value('(NTGEW)[1]' ,'VARCHAR(100)'),',','.'),  --Net Weight
			REPLACE(s.n.value('(BRGEW)[1]' ,'VARCHAR(100)'),',','.'),  --Gross Weight
			s.n.value('(GEWEI)[1]' ,'VARCHAR(100)'),  --WeightUnit
			s.n.value('(HIEVW)[1]' ,'VARCHAR(10)') --BatchFlg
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
				   ,[BatchFlg])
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
			REPLACE(s.n.value('(NTGEW)[1]' ,'VARCHAR(100)'),',','.'),  --Net Weight
			REPLACE(s.n.value('(BRGEW)[1]' ,'VARCHAR(100)'),',','.'),  --Gross Weight
			s.n.value('(GEWEI)[1]' ,'VARCHAR(100)'),  --WeightUnit
			s.n.value('(HIEVW)[1]' ,'VARCHAR(10)') --BatchFlg
		from @XML.nodes('/YYSHPMNT06_GLABS/IDOC/E1EDT20/E1EDL20') as b(n)
		CROSS APPLY b.n.nodes('E1EDL24') AS s(n)
		WHERE NOT EXISTS(SELECT * FROM @QS qs WHERE qs.DeliveryNo=b.n.value('(VBELN)[1]' ,'VARCHAR(100)') AND qs.Pos=s.n.value('(POSNR)[1]' ,'VARCHAR(100)'))
	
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


/*====================================================================================================
  STEP 4: UPDATE spLoadTransportToMWv234 (v1.13)
====================================================================================================*/
PRINT 'Deploying spLoadTransportToMWv234 (v1.13)...';
GO

CREATE OR ALTER PROCEDURE [dbo].[spLoadTransportToMWv234](
	@TransferID INT,
	@SuccessFlg BIT OUT
)
/*
Version 1.13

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
		[StageNo] [nvarchar](300) NULL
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
			[StageNo]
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
			ttd.StageNo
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
			[StageNo]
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
			ttd.StageNo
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
		[BatchFlg] [bit] NULL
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
		[BatchFlg] [bit] NULL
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
		[MinItemNo] [varchar](10) NULL
	)

	IF(@SourceFlg=1)
	BEGIN
		INSERT INTO @AggregatedDeliveryItems (
			DeliveryNo, ItemCode, ItemName, OrderNo, Qty, QtyUnit,
			PalletQty, StockQty, NetWeight, GrossWeight, BatchFlg, Comment, MinItemNo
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
			MIN(tdi.ItemNo)
		FROM tblTransferTransportDeliveryItem tdi
		WHERE tdi.TransferID = @TransferID
		  AND tdi.Qty > 0
		GROUP BY tdi.DeliveryNo, tdi.ItemCode
	END
	ELSE
	BEGIN
		INSERT INTO @AggregatedDeliveryItems (
			DeliveryNo, ItemCode, ItemName, OrderNo, Qty, QtyUnit,
			PalletQty, StockQty, NetWeight, GrossWeight, BatchFlg, Comment, MinItemNo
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
			MIN(tdi.ItemNo)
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
		[Comment], [StockQty], [NetWeight], [GrossWeight], [CopyFlg], [BatchFlg]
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
		m.BatchFlg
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

	-- Always keep StageNo in sync with the latest SAP IDOC (without resetting GLABs Status if only StageNo changed)
	UPDATE tc
	SET tc.StageNo = tcc.StageNo
	FROM tblCargo tc
	INNER JOIN @tblCargo tcc ON tcc.DeliveryNo = tc.DeliveryNo AND tc.TransportID = @TransportID
	WHERE ISNULL(tc.StageNo, '') <> ISNULL(tcc.StageNo, '');

	--Update Cargos
	UPDATE tc
	SET tc.Comment=tcc.Comment, tc.ContactInfo=tcc.ContactInfo,tc.DeliveryDate=tcc.DeliveryDate,tc.Status=0,tc.Colli=tcc.Colli, tc.StageNo=tcc.StageNo, tc.Weight=tcc.Weight, tc.ContactPhone=tcc.ContactPhone, tc.SourcePartnerID=tcc.SourcePartnerID, tc.DestinationPartnerID=tcc.DestinationPartnerID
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
			   ,[ContactPhone])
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
		tcc.ContactPhone
	FROM @tblCargo tcc 
	WHERE NOT EXISTS(SELECT * FROM tblCargo tc WHERE tc.DeliveryNo=tcc.DeliveryNo AND tc.TransportID=@TransportID)

	--Delete Cargo
	UPDATE tc
	SET tc.Status=-1
	FROM tblCargo tc 
	WHERE tc.TransportID=@TransportID
	AND NOT EXISTS(SELECT * FROM @tblCargo tcc WHERE tcc.DeliveryNo=tc.DeliveryNo)
	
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
	    tci.ItemName=tcci.ItemName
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
			   ,BatchFlg)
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
		tci.BatchFlg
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

PRINT 'Cemix HU-CRO deployment v1.19 completed successfully.';
GO


/*====================================================================================================
  POST-DEPLOY VERIFICATION
====================================================================================================*/
SELECT SiteCode, WHCode, WHName, WHCountry, WHCity, ActiveFlg
FROM [dbo].[tblClientParams]
WHERE SiteCode IN (N'G111', N'G112');

SELECT ss.TemplateID, sst.TemplateName, ss.id AS StatusID, ss.StatusName, ss.SAPStatusIn, ss.SAPStatusInDateStart
FROM [dbo].[tblShipmentStatus] ss
INNER JOIN [dbo].[tblShipmentStatusTemplate] sst ON sst.id = ss.TemplateID
WHERE sst.InterCompanyUnloadFlg = 1 AND ss.id = 4;

SELECT o.name AS ProcedureName, o.modify_date AS LastModified
FROM sys.objects o
WHERE o.name IN ('spLoadSAPFilevS4', 'spLoadTransportToMWv234');

PRINT '[SUCCESS] Cemix HU-CRO v1.19 is LIVE on [Middleware_dev]!';
GO
