/*====================================================================================================
  CEMIX S/4HANA SANDBOX ([Middleware_prod]) - INSERT 4 ORIGINAL HU <-> HR TEST XMLs INTO tblTransferIn
  Date:      2026-11-27
  Target DB: [Middleware_prod] (https://sandbox-cemix.glabs.me/)

  Test Files Included:
    1. 6100010161 : HU -> HR (H311 Veszprém -> WG112 Benkovac, Delivery 6080050072, Plate WRI885)
    2. 6100010162 : HU -> HR (H311 Veszprém -> WG112 Benkovac, Delivery 6080050073, No Plate)
    3. 6100010163 : HR -> HU (G112 Benkovac -> WH311 Veszprém, Delivery 7030050022, No Plate)
    4. 6100010164 : HR -> HU (G112 Benkovac -> WH311 Veszprém, Delivery 7030050023, Plate WRZ858)
====================================================================================================*/

USE [Middleware_prod];
GO

IF DB_NAME() <> N'Middleware_prod'
BEGIN
    RAISERROR('ABORT: Current database is NOT [Middleware_prod]! Do not insert test XMLs into live [Middleware_dev]!', 16, 1);
    RETURN;
END

SET NOCOUNT ON;

-- ============================================================================
-- TEST OPTIONS:
-- @UpdateDatesToToday = 1 : Replaces original 20260917 pickup/loading dates with TODAY so
--                           readyForLoading lands on today's calendar in GLABs (0 = keep 20260917).
-- ============================================================================
DECLARE @UpdateDatesToToday BIT     = 1,
        @TodayCompact       NVARCHAR(8) = FORMAT(GETDATE(), 'yyyyMMdd');

DECLARE @XmlPayloads TABLE (
    SeqNo       INT IDENTITY(1,1) PRIMARY KEY,
    Description NVARCHAR(200),
    XmlBody     NVARCHAR(MAX)
);

-- 6100010161 (HU -> HR: H311 Veszprém -> WG112 Benkovac, Plate WRI885)
INSERT INTO @XmlPayloads (Description, XmlBody)
VALUES (N'6100010161 (HU -> HR: H311 Veszprém -> WG112 Benkovac, Plate WRI885)', N'<n0:YYSHPMNT06_GLABS xmlns:n0="http://www.lasselsberger.com/YYSHPMNT06_GLABS/" xmlns:prx="urn:sap.com:proxy:DS4:/1SAI/TAS13E43C478AD2BC75F7B5:758">
 <n0:IDOC BEGIN="1 ">
  <n0:EDI_DC40 SEGMENT="1 ">
   <n0:TABNAM>EDI_DC40</n0:TABNAM>
   <n0:MANDT>100</n0:MANDT>
   <n0:DOCNUM>6100010161</n0:DOCNUM>
   <n0:DOCREL>750</n0:DOCREL>
   <n0:STATUS>30</n0:STATUS>
   <n0:DIRECT>1 </n0:DIRECT>
   <n0:OUTMOD>2</n0:OUTMOD>
   <n0:IDOCTYP>SHPMNT06</n0:IDOCTYP>
   <n0:CIMTYP>YYSHPMNT06_GLABS</n0:CIMTYP>
   <n0:MESTYP>SHPMNT</n0:MESTYP>
   <n0:SNDPOR>SAPDS4</n0:SNDPOR>
   <n0:SNDPRT>LS</n0:SNDPRT>
   <n0:SNDPRN>DS4100</n0:SNDPRN>
   <n0:RCVPOR>AEX_IDOC</n0:RCVPOR>
   <n0:RCVPRT>LS</n0:RCVPRT>
   <n0:RCVPRN>GLABS</n0:RCVPRN>
   <n0:CREDAT>20261111</n0:CREDAT>
   <n0:CRETIM>092403</n0:CRETIM>
  </n0:EDI_DC40>
  <n0:E1EDT20 SEGMENT="1">
   <n0:TKNUM>6100010161</n0:TKNUM>
   <n0:SHTYP>BO10</n0:SHTYP>
   <n0:ABFER>1</n0:ABFER>
   <n0:BFART>1</n0:BFART>
   <n0:EXTI1>WRI885</n0:EXTI1>
   <n0:YE1EDT20_GLABS SEGMENT="1">
    <n0:SHTYP>BO10</n0:SHTYP>
    <n0:TPLST>H311</n0:TPLST>
    <n0:ERDAT>20260917</n0:ERDAT>
   </n0:YE1EDT20_GLABS>
   <n0:E1ADRM4 SEGMENT="1">
    <n0:PARTNER_Q>SP</n0:PARTNER_Q>
    <n0:PARTNER_ID>1000166</n0:PARTNER_ID>
    <n0:NAME1>PETRÁNYI JÓZSEF KFT. /2371 SÁRI (DABAS)</n0:NAME1>
    <n0:STREET1>Alsó-Besnyő major9.</n0:STREET1>
    <n0:POSTL_COD1>2371</n0:POSTL_COD1>
    <n0:CITY1>SÁRI (DABAS)</n0:CITY1>
    <n0:TELEPHONE1>36309556399</n0:TELEPHONE1>
    <n0:E_MAIL>spedicio@petranyijozsef.hu</n0:E_MAIL>
    <n0:COUNTRY1>HU</n0:COUNTRY1>
    <n0:YE1ADRM4_GLABS SEGMENT="1">
     <n0:ADRNR>0000001207</n0:ADRNR>
     <n0:STCD1>HU22753029</n0:STCD1>
     <n0:STREET>Alsó-Besnyő major</n0:STREET>
     <n0:HOUSE_NUM1>9.</n0:HOUSE_NUM1>
    </n0:YE1ADRM4_GLABS>
   </n0:E1ADRM4>
   <n0:E1EDT10 SEGMENT="1">
    <n0:NTANF>20260917</n0:NTANF>
    <n0:NTANZ>000000</n0:NTANZ>
   </n0:E1EDT10>
   <n0:E1EDK33 SEGMENT="1">
    <n0:TSNUM>1</n0:TSNUM>
    <n0:E1EDT44 SEGMENT="">
     <n0:ADRNR>517</n0:ADRNR>
     <n0:VSTEL>H311</n0:VSTEL>
     <n0:KUNNR>WG112</n0:KUNNR>
     <n0:E1ADRM6 SEGMENT="1">
      <n0:NAME1>CEMIX Croatia d.o.o. /23420 Gornja Jagod</n0:NAME1>
      <n0:STREET1>Zapužane102</n0:STREET1>
      <n0:POSTL_COD1>23420</n0:POSTL_COD1>
      <n0:CITY1>Gornja Jagodnja</n0:CITY1>
      <n0:COUNTRY1>HR</n0:COUNTRY1>
     </n0:E1ADRM6>
    </n0:E1EDT44>
    <n0:E1EDT01 SEGMENT="1">
     <n0:VBELN>6080050072</n0:VBELN>
    </n0:E1EDT01>
   </n0:E1EDK33>
   <n0:E1EDL20 SEGMENT="1">
    <n0:VBELN>6080050072</n0:VBELN>
    <n0:INCO1>DAP</n0:INCO1>
    <n0:BTGEW>125</n0:BTGEW>
    <n0:GEWEI>KG</n0:GEWEI>
    <n0:E1ADRM1 SEGMENT="1">
     <n0:PARTNER_Q>WE</n0:PARTNER_Q>
     <n0:PARTNER_ID>WG112</n0:PARTNER_ID>
     <n0:NAME1>CEMIX Croatia d.o.o. /23420 Gornja Jagod</n0:NAME1>
     <n0:STREET1>Zapužane102</n0:STREET1>
     <n0:POSTL_COD1>23420</n0:POSTL_COD1>
     <n0:CITY1>Gornja Jagodnja</n0:CITY1>
     <n0:COUNTRY1>HR</n0:COUNTRY1>
     <n0:YE1ADRM1_GLABS SEGMENT="1">
      <n0:ADRNR>0000000517</n0:ADRNR>
      <n0:STCD1>HR09876543211</n0:STCD1>
      <n0:STREET>Zapužane</n0:STREET>
      <n0:HOUSE_NUM1>102</n0:HOUSE_NUM1>
     </n0:YE1ADRM1_GLABS>
    </n0:E1ADRM1>
    <n0:E1EDT13 SEGMENT="1">
     <n0:QUALF>003</n0:QUALF>
     <n0:NTANF>20260917</n0:NTANF>
     <n0:NTANZ>000000</n0:NTANZ>
    </n0:E1EDT13>
    <n0:E1EDL24 SEGMENT="1">
     <n0:POSNR>10</n0:POSNR>
     <n0:MATNR>B5570001026</n0:MATNR>
     <n0:LFIMG>0</n0:LFIMG>
     <n0:VRKME>ST</n0:VRKME>
     <n0:NTGEW>             0</n0:NTGEW>
     <n0:BRGEW>             0</n0:BRGEW>
     <n0:HIEVW>X</n0:HIEVW>
     <n0:VGBEL>4500000608</n0:VGBEL>
     <n0:YE1EDL24_GLABS SEGMENT="1">
      <n0:LFIMG_PAL>00048</n0:LFIMG_PAL>
      <n0:LABST_VRKME>           112</n0:LABST_VRKME>
      <n0:ARKTX>5570 NIVO SP 0-20 25kg</n0:ARKTX>
      <n0:MAKTX_HU>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:MAKTX_HU>
     </n0:YE1EDL24_GLABS>
     <n0:E1EDL26 SEGMENT="">
      <n0:PSTYV>NCC3</n0:PSTYV>
     </n0:E1EDL26>
    </n0:E1EDL24>
    <n0:E1EDL24 SEGMENT="1">
     <n0:POSNR>900001</n0:POSNR>
     <n0:MATNR>B5570001026</n0:MATNR>
     <n0:CHARG>9900001132</n0:CHARG>
     <n0:LFIMG>5</n0:LFIMG>
     <n0:VRKME>ST</n0:VRKME>
     <n0:NTGEW>           125</n0:NTGEW>
     <n0:BRGEW>           125</n0:BRGEW>
     <n0:HIEVW>X</n0:HIEVW>
     <n0:VGBEL>4500000608</n0:VGBEL>
     <n0:YE1EDL24_GLABS SEGMENT="1">
      <n0:LFIMG_PAL>00048</n0:LFIMG_PAL>
      <n0:LABST_VRKME>           112</n0:LABST_VRKME>
      <n0:ARKTX>5570 NIVO SP 0-20 25kg</n0:ARKTX>
      <n0:MAKTX_HU>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:MAKTX_HU>
     </n0:YE1EDL24_GLABS>
     <n0:E1EDL26 SEGMENT="">
      <n0:PSTYV>ZNCS</n0:PSTYV>
     </n0:E1EDL26>
    </n0:E1EDL24>
   </n0:E1EDL20>
  </n0:E1EDT20>
 </n0:IDOC>
</n0:YYSHPMNT06_GLABS>');

-- 6100010162 (HU -> HR: H311 Veszprém -> WG112 Benkovac, No Plate)
INSERT INTO @XmlPayloads (Description, XmlBody)
VALUES (N'6100010162 (HU -> HR: H311 Veszprém -> WG112 Benkovac, No Plate)', N'<n0:YYSHPMNT06_GLABS xmlns:n0="http://www.lasselsberger.com/YYSHPMNT06_GLABS/" xmlns:prx="urn:sap.com:proxy:DS4:/1SAI/TAS13E43C478AD2BC75F7B5:758">
 <n0:IDOC BEGIN="1 ">
  <n0:EDI_DC40 SEGMENT="1 ">
   <n0:TABNAM>EDI_DC40</n0:TABNAM>
   <n0:MANDT>100</n0:MANDT>
   <n0:DOCNUM>6100010162</n0:DOCNUM>
   <n0:DOCREL>750</n0:DOCREL>
   <n0:STATUS>30</n0:STATUS>
   <n0:DIRECT>1 </n0:DIRECT>
   <n0:OUTMOD>2</n0:OUTMOD>
   <n0:IDOCTYP>SHPMNT06</n0:IDOCTYP>
   <n0:CIMTYP>YYSHPMNT06_GLABS</n0:CIMTYP>
   <n0:MESTYP>SHPMNT</n0:MESTYP>
   <n0:SNDPOR>SAPDS4</n0:SNDPOR>
   <n0:SNDPRT>LS</n0:SNDPRT>
   <n0:SNDPRN>DS4100</n0:SNDPRN>
   <n0:RCVPOR>AEX_IDOC</n0:RCVPOR>
   <n0:RCVPRT>LS</n0:RCVPRT>
   <n0:RCVPRN>GLABS</n0:RCVPRN>
   <n0:CREDAT>20261111</n0:CREDAT>
   <n0:CRETIM>092437</n0:CRETIM>
  </n0:EDI_DC40>
  <n0:E1EDT20 SEGMENT="1">
   <n0:TKNUM>6100010162</n0:TKNUM>
   <n0:SHTYP>BO10</n0:SHTYP>
   <n0:ABFER>1</n0:ABFER>
   <n0:BFART>1</n0:BFART>
   <n0:YE1EDT20_GLABS SEGMENT="1">
    <n0:SHTYP>BO10</n0:SHTYP>
    <n0:TPLST>H311</n0:TPLST>
    <n0:ERDAT>20260917</n0:ERDAT>
   </n0:YE1EDT20_GLABS>
   <n0:E1ADRM4 SEGMENT="1">
    <n0:PARTNER_Q>SP</n0:PARTNER_Q>
    <n0:PARTNER_ID>1000166</n0:PARTNER_ID>
    <n0:NAME1>PETRÁNYI JÓZSEF KFT. /2371 SÁRI (DABAS)</n0:NAME1>
    <n0:STREET1>Alsó-Besnyő major9.</n0:STREET1>
    <n0:POSTL_COD1>2371</n0:POSTL_COD1>
    <n0:CITY1>SÁRI (DABAS)</n0:CITY1>
    <n0:TELEPHONE1>36309556399</n0:TELEPHONE1>
    <n0:E_MAIL>spedicio@petranyijozsef.hu</n0:E_MAIL>
    <n0:COUNTRY1>HU</n0:COUNTRY1>
    <n0:YE1ADRM4_GLABS SEGMENT="1">
     <n0:ADRNR>0000001207</n0:ADRNR>
     <n0:STCD1>HU22753029</n0:STCD1>
     <n0:STREET>Alsó-Besnyő major</n0:STREET>
     <n0:HOUSE_NUM1>9.</n0:HOUSE_NUM1>
    </n0:YE1ADRM4_GLABS>
   </n0:E1ADRM4>
   <n0:E1EDT10 SEGMENT="1">
    <n0:NTANF>20260917</n0:NTANF>
    <n0:NTANZ>000000</n0:NTANZ>
   </n0:E1EDT10>
   <n0:E1EDK33 SEGMENT="1">
    <n0:TSNUM>1</n0:TSNUM>
    <n0:E1EDT44 SEGMENT="">
     <n0:ADRNR>517</n0:ADRNR>
     <n0:VSTEL>H311</n0:VSTEL>
     <n0:KUNNR>WG112</n0:KUNNR>
     <n0:E1ADRM6 SEGMENT="1">
      <n0:NAME1>CEMIX Croatia d.o.o. /23420 Gornja Jagod</n0:NAME1>
      <n0:STREET1>Zapužane102</n0:STREET1>
      <n0:POSTL_COD1>23420</n0:POSTL_COD1>
      <n0:CITY1>Gornja Jagodnja</n0:CITY1>
      <n0:COUNTRY1>HR</n0:COUNTRY1>
     </n0:E1ADRM6>
    </n0:E1EDT44>
    <n0:E1EDT01 SEGMENT="1">
     <n0:VBELN>6080050073</n0:VBELN>
    </n0:E1EDT01>
   </n0:E1EDK33>
   <n0:E1EDL20 SEGMENT="1">
    <n0:VBELN>6080050073</n0:VBELN>
    <n0:INCO1>DAP</n0:INCO1>
    <n0:BTGEW>125</n0:BTGEW>
    <n0:GEWEI>KG</n0:GEWEI>
    <n0:E1ADRM1 SEGMENT="1">
     <n0:PARTNER_Q>WE</n0:PARTNER_Q>
     <n0:PARTNER_ID>WG112</n0:PARTNER_ID>
     <n0:NAME1>CEMIX Croatia d.o.o. /23420 Gornja Jagod</n0:NAME1>
     <n0:STREET1>Zapužane102</n0:STREET1>
     <n0:POSTL_COD1>23420</n0:POSTL_COD1>
     <n0:CITY1>Gornja Jagodnja</n0:CITY1>
     <n0:COUNTRY1>HR</n0:COUNTRY1>
     <n0:YE1ADRM1_GLABS SEGMENT="1">
      <n0:ADRNR>0000000517</n0:ADRNR>
      <n0:STCD1>HR09876543211</n0:STCD1>
      <n0:STREET>Zapužane</n0:STREET>
      <n0:HOUSE_NUM1>102</n0:HOUSE_NUM1>
     </n0:YE1ADRM1_GLABS>
    </n0:E1ADRM1>
    <n0:E1EDT13 SEGMENT="1">
     <n0:QUALF>003</n0:QUALF>
     <n0:NTANF>20260917</n0:NTANF>
     <n0:NTANZ>000000</n0:NTANZ>
    </n0:E1EDT13>
    <n0:E1EDL24 SEGMENT="1">
     <n0:POSNR>10</n0:POSNR>
     <n0:MATNR>B5570001026</n0:MATNR>
     <n0:LFIMG>0</n0:LFIMG>
     <n0:VRKME>ST</n0:VRKME>
     <n0:NTGEW>             0</n0:NTGEW>
     <n0:BRGEW>             0</n0:BRGEW>
     <n0:HIEVW>X</n0:HIEVW>
     <n0:VGBEL>4500000607</n0:VGBEL>
     <n0:YE1EDL24_GLABS SEGMENT="1">
      <n0:LFIMG_PAL>00048</n0:LFIMG_PAL>
      <n0:LABST_VRKME>           112</n0:LABST_VRKME>
      <n0:ARKTX>5570 NIVO SP 0-20 25kg</n0:ARKTX>
      <n0:MAKTX_HU>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:MAKTX_HU>
     </n0:YE1EDL24_GLABS>
     <n0:E1EDL26 SEGMENT="">
      <n0:PSTYV>NCC3</n0:PSTYV>
     </n0:E1EDL26>
    </n0:E1EDL24>
    <n0:E1EDL24 SEGMENT="1">
     <n0:POSNR>900001</n0:POSNR>
     <n0:MATNR>B5570001026</n0:MATNR>
     <n0:CHARG>9900001132</n0:CHARG>
     <n0:LFIMG>5</n0:LFIMG>
     <n0:VRKME>ST</n0:VRKME>
     <n0:NTGEW>           125</n0:NTGEW>
     <n0:BRGEW>           125</n0:BRGEW>
     <n0:HIEVW>X</n0:HIEVW>
     <n0:VGBEL>4500000607</n0:VGBEL>
     <n0:YE1EDL24_GLABS SEGMENT="1">
      <n0:LFIMG_PAL>00048</n0:LFIMG_PAL>
      <n0:LABST_VRKME>           112</n0:LABST_VRKME>
      <n0:ARKTX>5570 NIVO SP 0-20 25kg</n0:ARKTX>
      <n0:MAKTX_HU>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:MAKTX_HU>
     </n0:YE1EDL24_GLABS>
     <n0:E1EDL26 SEGMENT="">
      <n0:PSTYV>ZNCS</n0:PSTYV>
     </n0:E1EDL26>
    </n0:E1EDL24>
   </n0:E1EDL20>
  </n0:E1EDT20>
 </n0:IDOC>
</n0:YYSHPMNT06_GLABS>');

-- 6100010163 (HR -> HU: G112 Benkovac -> WH311 Veszprém, No Plate)
INSERT INTO @XmlPayloads (Description, XmlBody)
VALUES (N'6100010163 (HR -> HU: G112 Benkovac -> WH311 Veszprém, No Plate)', N'<n0:YYSHPMNT06_GLABS xmlns:n0="http://www.lasselsberger.com/YYSHPMNT06_GLABS/" xmlns:prx="urn:sap.com:proxy:DS4:/1SAI/TAS13E43C478AD2BC75F7B5:758">
 <n0:IDOC BEGIN="1 ">
  <n0:EDI_DC40 SEGMENT="1 ">
   <n0:TABNAM>EDI_DC40</n0:TABNAM>
   <n0:MANDT>100</n0:MANDT>
   <n0:DOCNUM>6100010163</n0:DOCNUM>
   <n0:DOCREL>750</n0:DOCREL>
   <n0:STATUS>30</n0:STATUS>
   <n0:DIRECT>1 </n0:DIRECT>
   <n0:OUTMOD>2</n0:OUTMOD>
   <n0:IDOCTYP>SHPMNT06</n0:IDOCTYP>
   <n0:CIMTYP>YYSHPMNT06_GLABS</n0:CIMTYP>
   <n0:MESTYP>SHPMNT</n0:MESTYP>
   <n0:SNDPOR>SAPDS4</n0:SNDPOR>
   <n0:SNDPRT>LS</n0:SNDPRT>
   <n0:SNDPRN>DS4100</n0:SNDPRN>
   <n0:RCVPOR>AEX_IDOC</n0:RCVPOR>
   <n0:RCVPRT>LS</n0:RCVPRT>
   <n0:RCVPRN>GLABS</n0:RCVPRN>
   <n0:CREDAT>20261111</n0:CREDAT>
   <n0:CRETIM>092110</n0:CRETIM>
  </n0:EDI_DC40>
  <n0:E1EDT20 SEGMENT="1">
   <n0:TKNUM>6100010163</n0:TKNUM>
   <n0:SHTYP>BO10</n0:SHTYP>
   <n0:ABFER>1</n0:ABFER>
   <n0:BFART>1</n0:BFART>
   <n0:YE1EDT20_GLABS SEGMENT="1">
    <n0:SHTYP>BO10</n0:SHTYP>
    <n0:TPLST>G112</n0:TPLST>
    <n0:ERDAT>20260917</n0:ERDAT>
   </n0:YE1EDT20_GLABS>
   <n0:E1ADRM4 SEGMENT="1">
    <n0:PARTNER_Q>SP</n0:PARTNER_Q>
    <n0:PARTNER_ID>1002599</n0:PARTNER_ID>
    <n0:NAME1>MURASPID D.O.O. /40320 D.Kraljevec</n0:NAME1>
    <n0:STREET1>Vinogradska14</n0:STREET1>
    <n0:POSTL_COD1>40320</n0:POSTL_COD1>
    <n0:CITY1>D.Kraljevec</n0:CITY1>
    <n0:TELEPHONE1>385040396646</n0:TELEPHONE1>
    <n0:E_MAIL>muraspid2@muraspid.hr</n0:E_MAIL>
    <n0:COUNTRY1>HR</n0:COUNTRY1>
    <n0:YE1ADRM4_GLABS SEGMENT="1">
     <n0:ADRNR>0000008571</n0:ADRNR>
     <n0:STCD1>HR98034707107</n0:STCD1>
     <n0:STREET>Vinogradska</n0:STREET>
     <n0:HOUSE_NUM1>14</n0:HOUSE_NUM1>
    </n0:YE1ADRM4_GLABS>
   </n0:E1ADRM4>
   <n0:E1EDT10 SEGMENT="1">
    <n0:NTANF>20260917</n0:NTANF>
    <n0:NTANZ>000000</n0:NTANZ>
   </n0:E1EDT10>
   <n0:E1EDK33 SEGMENT="1">
    <n0:TSNUM>1</n0:TSNUM>
    <n0:E1EDT44 SEGMENT="">
     <n0:ADRNR>520</n0:ADRNR>
     <n0:VSTEL>G112</n0:VSTEL>
     <n0:KUNNR>WH311</n0:KUNNR>
     <n0:E1ADRM6 SEGMENT="1">
      <n0:NAME1>Cemix Hungary Kft. /8200 Veszprem</n0:NAME1>
      <n0:STREET1>Hazgyari ut9</n0:STREET1>
      <n0:POSTL_COD1>8200</n0:POSTL_COD1>
      <n0:CITY1>Veszprem</n0:CITY1>
      <n0:COUNTRY1>HU</n0:COUNTRY1>
     </n0:E1ADRM6>
    </n0:E1EDT44>
    <n0:E1EDT01 SEGMENT="1">
     <n0:VBELN>7030050022</n0:VBELN>
    </n0:E1EDT01>
   </n0:E1EDK33>
   <n0:E1EDL20 SEGMENT="1">
    <n0:VBELN>7030050022</n0:VBELN>
    <n0:INCO1>DDP</n0:INCO1>
    <n0:BTGEW>125</n0:BTGEW>
    <n0:GEWEI>KG</n0:GEWEI>
    <n0:E1ADRM1 SEGMENT="1">
     <n0:PARTNER_Q>WE</n0:PARTNER_Q>
     <n0:PARTNER_ID>WH311</n0:PARTNER_ID>
     <n0:NAME1>Cemix Hungary Kft. /8200 Veszprem</n0:NAME1>
     <n0:STREET1>Hazgyari ut9</n0:STREET1>
     <n0:POSTL_COD1>8200</n0:POSTL_COD1>
     <n0:CITY1>Veszprem</n0:CITY1>
     <n0:COUNTRY1>HU</n0:COUNTRY1>
     <n0:YE1ADRM1_GLABS SEGMENT="1">
      <n0:ADRNR>0000000520</n0:ADRNR>
      <n0:STCD1>HU10330834</n0:STCD1>
      <n0:STREET>Hazgyari ut</n0:STREET>
      <n0:HOUSE_NUM1>9</n0:HOUSE_NUM1>
     </n0:YE1ADRM1_GLABS>
    </n0:E1ADRM1>
    <n0:E1EDT13 SEGMENT="1">
     <n0:QUALF>003</n0:QUALF>
     <n0:NTANF>20260917</n0:NTANF>
     <n0:NTANZ>000000</n0:NTANZ>
    </n0:E1EDT13>
    <n0:E1EDL24 SEGMENT="1">
     <n0:POSNR>10</n0:POSNR>
     <n0:MATNR>B5570001026</n0:MATNR>
     <n0:LFIMG>0</n0:LFIMG>
     <n0:VRKME>ST</n0:VRKME>
     <n0:NTGEW>             0</n0:NTGEW>
     <n0:BRGEW>             0</n0:BRGEW>
     <n0:HIEVW>X</n0:HIEVW>
     <n0:VGBEL>4500000609</n0:VGBEL>
     <n0:YE1EDL24_GLABS SEGMENT="1">
      <n0:LFIMG_PAL>00048</n0:LFIMG_PAL>
      <n0:LABST_VRKME>            33</n0:LABST_VRKME>
      <n0:ARKTX>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:ARKTX>
      <n0:MAKTX_HU>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:MAKTX_HU>
     </n0:YE1EDL24_GLABS>
     <n0:E1EDL26 SEGMENT="">
      <n0:PSTYV>NCC3</n0:PSTYV>
     </n0:E1EDL26>
    </n0:E1EDL24>
    <n0:E1EDL24 SEGMENT="1">
     <n0:POSNR>900001</n0:POSNR>
     <n0:MATNR>B5570001026</n0:MATNR>
     <n0:CHARG>9900001132</n0:CHARG>
     <n0:LFIMG>5</n0:LFIMG>
     <n0:VRKME>ST</n0:VRKME>
     <n0:NTGEW>           125</n0:NTGEW>
     <n0:BRGEW>           125</n0:BRGEW>
     <n0:HIEVW>X</n0:HIEVW>
     <n0:VGBEL>4500000609</n0:VGBEL>
     <n0:YE1EDL24_GLABS SEGMENT="1">
      <n0:LFIMG_PAL>00048</n0:LFIMG_PAL>
      <n0:LABST_VRKME>            33</n0:LABST_VRKME>
      <n0:ARKTX>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:ARKTX>
      <n0:MAKTX_HU>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:MAKTX_HU>
     </n0:YE1EDL24_GLABS>
     <n0:E1EDL26 SEGMENT="">
      <n0:PSTYV>ZNCS</n0:PSTYV>
     </n0:E1EDL26>
    </n0:E1EDL24>
   </n0:E1EDL20>
  </n0:E1EDT20>
 </n0:IDOC>
</n0:YYSHPMNT06_GLABS>');

-- 6100010164 (HR -> HU: G112 Benkovac -> WH311 Veszprém, Plate WRZ858)
INSERT INTO @XmlPayloads (Description, XmlBody)
VALUES (N'6100010164 (HR -> HU: G112 Benkovac -> WH311 Veszprém, Plate WRZ858)', N'<n0:YYSHPMNT06_GLABS xmlns:n0="http://www.lasselsberger.com/YYSHPMNT06_GLABS/" xmlns:prx="urn:sap.com:proxy:DS4:/1SAI/TAS13E43C478AD2BC75F7B5:758">
 <n0:IDOC BEGIN="1 ">
  <n0:EDI_DC40 SEGMENT="1 ">
   <n0:TABNAM>EDI_DC40</n0:TABNAM>
   <n0:MANDT>100</n0:MANDT>
   <n0:DOCNUM>6100010164</n0:DOCNUM>
   <n0:DOCREL>750</n0:DOCREL>
   <n0:STATUS>30</n0:STATUS>
   <n0:DIRECT>1 </n0:DIRECT>
   <n0:OUTMOD>2</n0:OUTMOD>
   <n0:IDOCTYP>SHPMNT06</n0:IDOCTYP>
   <n0:CIMTYP>YYSHPMNT06_GLABS</n0:CIMTYP>
   <n0:MESTYP>SHPMNT</n0:MESTYP>
   <n0:SNDPOR>SAPDS4</n0:SNDPOR>
   <n0:SNDPRT>LS</n0:SNDPRT>
   <n0:SNDPRN>DS4100</n0:SNDPRN>
   <n0:RCVPOR>AEX_IDOC</n0:RCVPOR>
   <n0:RCVPRT>LS</n0:RCVPRT>
   <n0:RCVPRN>GLABS</n0:RCVPRN>
   <n0:CREDAT>20261111</n0:CREDAT>
   <n0:CRETIM>092327</n0:CRETIM>
  </n0:EDI_DC40>
  <n0:E1EDT20 SEGMENT="1">
   <n0:TKNUM>6100010164</n0:TKNUM>
   <n0:SHTYP>BO10</n0:SHTYP>
   <n0:ABFER>1</n0:ABFER>
   <n0:BFART>1</n0:BFART>
   <n0:EXTI1>WRZ858</n0:EXTI1>
   <n0:YE1EDT20_GLABS SEGMENT="1">
    <n0:SHTYP>BO10</n0:SHTYP>
    <n0:TPLST>G112</n0:TPLST>
    <n0:ERDAT>20260917</n0:ERDAT>
   </n0:YE1EDT20_GLABS>
   <n0:E1ADRM4 SEGMENT="1">
    <n0:PARTNER_Q>SP</n0:PARTNER_Q>
    <n0:PARTNER_ID>1002599</n0:PARTNER_ID>
    <n0:NAME1>MURASPID D.O.O. /40320 D.Kraljevec</n0:NAME1>
    <n0:STREET1>Vinogradska14</n0:STREET1>
    <n0:POSTL_COD1>40320</n0:POSTL_COD1>
    <n0:CITY1>D.Kraljevec</n0:CITY1>
    <n0:TELEPHONE1>385040396646</n0:TELEPHONE1>
    <n0:E_MAIL>muraspid2@muraspid.hr</n0:E_MAIL>
    <n0:COUNTRY1>HR</n0:COUNTRY1>
    <n0:YE1ADRM4_GLABS SEGMENT="1">
     <n0:ADRNR>0000008571</n0:ADRNR>
     <n0:STCD1>HR98034707107</n0:STCD1>
     <n0:STREET>Vinogradska</n0:STREET>
     <n0:HOUSE_NUM1>14</n0:HOUSE_NUM1>
    </n0:YE1ADRM4_GLABS>
   </n0:E1ADRM4>
   <n0:E1EDT10 SEGMENT="1">
    <n0:NTANF>20260917</n0:NTANF>
    <n0:NTANZ>000000</n0:NTANZ>
   </n0:E1EDT10>
   <n0:E1EDK33 SEGMENT="1">
    <n0:TSNUM>1</n0:TSNUM>
    <n0:E1EDT44 SEGMENT="">
     <n0:ADRNR>520</n0:ADRNR>
     <n0:VSTEL>G112</n0:VSTEL>
     <n0:KUNNR>WH311</n0:KUNNR>
     <n0:E1ADRM6 SEGMENT="1">
      <n0:NAME1>Cemix Hungary Kft. /8200 Veszprem</n0:NAME1>
      <n0:STREET1>Hazgyari ut9</n0:STREET1>
      <n0:POSTL_COD1>8200</n0:POSTL_COD1>
      <n0:CITY1>Veszprem</n0:CITY1>
      <n0:COUNTRY1>HU</n0:COUNTRY1>
     </n0:E1ADRM6>
    </n0:E1EDT44>
    <n0:E1EDT01 SEGMENT="1">
     <n0:VBELN>7030050023</n0:VBELN>
    </n0:E1EDT01>
   </n0:E1EDK33>
   <n0:E1EDL20 SEGMENT="1">
    <n0:VBELN>7030050023</n0:VBELN>
    <n0:INCO1>DDP</n0:INCO1>
    <n0:BTGEW>125</n0:BTGEW>
    <n0:GEWEI>KG</n0:GEWEI>
    <n0:E1ADRM1 SEGMENT="1">
     <n0:PARTNER_Q>WE</n0:PARTNER_Q>
     <n0:PARTNER_ID>WH311</n0:PARTNER_ID>
     <n0:NAME1>Cemix Hungary Kft. /8200 Veszprem</n0:NAME1>
     <n0:STREET1>Hazgyari ut9</n0:STREET1>
     <n0:POSTL_COD1>8200</n0:POSTL_COD1>
     <n0:CITY1>Veszprem</n0:CITY1>
     <n0:COUNTRY1>HU</n0:COUNTRY1>
     <n0:YE1ADRM1_GLABS SEGMENT="1">
      <n0:ADRNR>0000000520</n0:ADRNR>
      <n0:STCD1>HU10330834</n0:STCD1>
      <n0:STREET>Hazgyari ut</n0:STREET>
      <n0:HOUSE_NUM1>9</n0:HOUSE_NUM1>
     </n0:YE1ADRM1_GLABS>
    </n0:E1ADRM1>
    <n0:E1EDT13 SEGMENT="1">
     <n0:QUALF>003</n0:QUALF>
     <n0:NTANF>20260917</n0:NTANF>
     <n0:NTANZ>000000</n0:NTANZ>
    </n0:E1EDT13>
    <n0:E1EDL24 SEGMENT="1">
     <n0:POSNR>10</n0:POSNR>
     <n0:MATNR>B5570001026</n0:MATNR>
     <n0:LFIMG>0</n0:LFIMG>
     <n0:VRKME>ST</n0:VRKME>
     <n0:NTGEW>             0</n0:NTGEW>
     <n0:BRGEW>             0</n0:BRGEW>
     <n0:HIEVW>X</n0:HIEVW>
     <n0:VGBEL>4500000610</n0:VGBEL>
     <n0:YE1EDL24_GLABS SEGMENT="1">
      <n0:LFIMG_PAL>00048</n0:LFIMG_PAL>
      <n0:LABST_VRKME>            33</n0:LABST_VRKME>
      <n0:ARKTX>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:ARKTX>
      <n0:MAKTX_HU>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:MAKTX_HU>
     </n0:YE1EDL24_GLABS>
     <n0:E1EDL26 SEGMENT="">
      <n0:PSTYV>NCC3</n0:PSTYV>
     </n0:E1EDL26>
    </n0:E1EDL24>
    <n0:E1EDL24 SEGMENT="1">
     <n0:POSNR>900001</n0:POSNR>
     <n0:MATNR>B5570001026</n0:MATNR>
     <n0:CHARG>9900001132</n0:CHARG>
     <n0:LFIMG>5</n0:LFIMG>
     <n0:VRKME>ST</n0:VRKME>
     <n0:NTGEW>           125</n0:NTGEW>
     <n0:BRGEW>           125</n0:BRGEW>
     <n0:HIEVW>X</n0:HIEVW>
     <n0:VGBEL>4500000610</n0:VGBEL>
     <n0:LICHN>28.2026</n0:LICHN>
     <n0:YE1EDL24_GLABS SEGMENT="1">
      <n0:LFIMG_PAL>00048</n0:LFIMG_PAL>
      <n0:LABST_VRKME>            33</n0:LABST_VRKME>
      <n0:ARKTX>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:ARKTX>
      <n0:MAKTX_HU>Cemix 5570 NIVO SP 0-20 a.ki. zsák 25kg</n0:MAKTX_HU>
     </n0:YE1EDL24_GLABS>
     <n0:E1EDL26 SEGMENT="">
      <n0:PSTYV>ZNCS</n0:PSTYV>
     </n0:E1EDL26>
    </n0:E1EDL24>
   </n0:E1EDL20>
  </n0:E1EDT20>
 </n0:IDOC>
</n0:YYSHPMNT06_GLABS>');

IF @UpdateDatesToToday = 1
BEGIN
    UPDATE @XmlPayloads
    SET XmlBody = REPLACE(XmlBody, N'<n0:NTANF>20260917</n0:NTANF>', N'<n0:NTANF>' + @TodayCompact + N'</n0:NTANF>');
END

DECLARE @InsertedIds TABLE (
    TransferID INT
);

INSERT INTO [dbo].[tblTransferIn] ([TransferDate], [TransferStatus], [Body])
OUTPUT INSERTED.id INTO @InsertedIds (TransferID)
SELECT
    GETDATE(),
    0,
    XmlBody
FROM @XmlPayloads
ORDER BY SeqNo;

PRINT 'Inserted 4 HU <-> HR test XMLs into [Middleware_prod].[dbo].[tblTransferIn].';

SELECT
    ti.id AS TransferID,
    ti.TransferDate,
    ti.LoadFlg,
    ti.PartnerFlg,
    ti.TransformFlg
FROM [dbo].[tblTransferIn] ti
INNER JOIN @InsertedIds ins ON ins.TransferID = ti.id
ORDER BY ti.id;
GO

/*====================================================================================================
  VERIFICATION QUERY (Run ~1-2 minutes later after the 1-minute SQL Agent job processes them):
====================================================================================================
USE [Middleware_prod];

-- 1. Inbound XML processing flags
SELECT id, TransportNo, TransferDate, FileType, LoadFlg, PartnerFlg, TransformFlg
FROM dbo.tblTransferIn
WHERE TransportNo IN ('6100010161', '6100010162', '6100010163', '6100010164')
ORDER BY id DESC;

-- 2. Created Shipments & Stations in Middleware / GLABs
SELECT
    ts.id,
    ts.TransportID,
    ts.SiteCode,
    ts.StationID,
    ts.ShipmentStatus,
    ts.SAPTemplateID,
    ts.PickupDate,
    tp.GLABsID AS ShipmentGLABsID,
    tp.LicensePlate1,
    tp.DelegateFlg
FROM dbo.tblShipment ts
INNER JOIN dbo.tblTransport tp ON tp.TransportNo = ts.TransportID
WHERE ts.TransportID IN ('6100010161', '6100010162', '6100010163', '6100010164')
ORDER BY ts.TransportID;

-- 3. Created Cargos & Direction / Partner mapping
SELECT
    tc.TransportID,
    tc.DeliveryNo,
    tc.Direction,
    tc.SourceSiteCode,
    tc.SourcePartnerID,
    tc.DestinationSiteCode,
    tc.DestinationPartnerID,
    tc.GLABsID AS CargoGLABsID,
    tc.Status AS CargoSyncStatus
FROM dbo.tblCargo tc
WHERE tc.TransportID IN ('6100010161', '6100010162', '6100010163', '6100010164')
ORDER BY tc.TransportID;

-- 4. Any error logs if something failed
SELECT id, LogDate, TransportNo, SPName, SuccessFlg, Msg, TransferIn, TransferOut
FROM dbo.tblLog
WHERE TransportNo IN ('6100010161', '6100010162', '6100010163', '6100010164')
ORDER BY id;
====================================================================================================*/
