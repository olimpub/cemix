# Cemix S/4HANA Middleware (`v1.20`) — Packing List (`CSOMAGKÍSÉRŐ / PACKING LIST`) PDF Generator API Specification

**Utolsó frissítés:** 2026-11-29  
**Érintett adatbázis objektumok:**
- `[dbo].[tblPdfApiParams]` (`[TemplateID]` = Magyar sablon, `[TemplateID_EN]` = Angol sablon)
- `[dbo].[spSyncStationPickingLocationsS4]` (`v1.03`)
- `[dbo].[spGeneratePackingListS4]` (`v1.02`)
- Gyors telepítő patch Sandboxhoz: `C:\Dev\SQL\Cemix\scripts\update_packing_list_full_pallets_20261129.sql`

---

## 1. Működési összefoglaló

1. **Árufogadónkénti összevonás (`TransportID + SourceSiteCode + DestinationPartnerID`):**
   - Ha egy fuvaron ugyanannak az árufogadónak (lerakónak) több szállítólevele is van (pl. `6040001062, 6040001063`), a rendszer **1 db összevont Csomagkísérő PDF-et** generál és tölt fel a GLABs-ba, így a kioszk lerakónként pontosan 1 példányt nyomtat.
   - A fejlécben az összes érintett szállítólevél felsorolásra kerül (`{deliveryNo}`), a bontatlan gyári egész raklapok cikkenként összeadódnak (`fullPalletItems`), a fizikai `#01`, `#02` vegyes raklapok pedig hiánytalanul, egyben jelennek meg (`pallets`).
2. **Minden raklapos szállítólevélhez készül kísérő:**
   - Generálódik, ha van **legalább 1 db bontatlan egész raklap VAGY legalább 1 db vegyes raklap**.
   - Csak a `0 raklapos` (ömlesztett / silós / kizárólag üres EUR csomagolóanyag, ahol `PalletQty = 0` és vegyes raklap sincs) tételeket hagyja ki (`PackingListStatus = 2`).
3. **Automatikus Magyar (`HU`) / Angol (`EN`) sablon- és nyelvváltás:**
   - Az árufogadó `tblPartner.PartnerCountry` mezője alapján:
     - **`PartnerCountry = 'HU'` (vagy üres):** a `[tblPdfApiParams].[TemplateID]` sablont hívja meg magyar formázással (`db`, `raklap`, `YYYY.MM.DD`).
     - **`PartnerCountry <> 'HU'` (pl. `HR`, `RO`, `SK`, `AT`, `CZ`, `DE` stb.):** a `[tblPdfApiParams].[TemplateID_EN]` sablont hívja meg angol formázással (`pcs`, `pallet` / `pallets`, `YYYY-MM-DD`, országkód-előtaggal a címben). *(Ha a `TemplateID_EN` üres, biztonsági fallbackként a `TemplateID`-t használja.)*
   - **Mindkét sablon pontosan ugyanazokat a JSON mezőneveket használja** — így az egyik sablon elkészítése után a PDF Generator API-ban akár `Duplicate` funkcióval is klónozható a másik nyelvre!

---

## 2. JSON Adatszótár (`template.data`)

### Felső szintű mezők
| Mezőnév | Típus | Példa (`HU`) | Példa (`EN`) | Leírás |
| :--- | :--- | :--- | :--- | :--- |
| `language` | string | `"HU"` | `"EN"` | Nyelvkód |
| `title` | string | `"CSOMAGKÍSÉRŐ DOKUMENTUM"` | `"PACKING LIST"` | Dokumentum címe |
| `deliveryNo` | string | `"6040001062, 6040001063"` | `"6080000611, 6080000612"` | Érintett szállítólevélszám(ok) |
| `primaryDeliveryNo` | string | `"6040001062"` | `"6080000611"` | Elsődleges szállítólevélszám |
| `deliveryCount` | number | `2` | `2` | Összevont szállítólevelek száma |
| `transportNo` | string | `"6100000544"` | `"6100010161"` | SAP fuvarszám |
| `issueDate` | string | `"2026.11.29"` | `"2026-11-29"` | Kiállítás dátuma |
| `buyerName` | string | `"Példa Építőanyag Kft."` | `"CEMIX Croatia d.o.o."` | Vevő (AG) neve |
| `buyerAddress` | string | `"1117 Budapest, Példa út 1."` | `"HR-48350 Đurđevac, ..."` | Vevő (AG) címe |
| `buyer` | string | `"Példa Építőanyag Kft. (...)"` | `"CEMIX Croatia d.o.o. (...)"` | Vevő név + cím egyben |
| `consigneeName` | string | `"Példa Telephely"` | `"CEMIX Croatia Plant Đurđevac"` | Árufogadó (WE) neve |
| `consigneeAddress` | string | `"8000 Székesfehérvár, Raktár u. 5."` | `"HR-48350 Đurđevac, ..."` | Árufogadó (WE) címe |
| `consignee` | string | `"Példa Telephely (...)"` | `"CEMIX Croatia Plant (...)"` | Árufogadó név + cím egyben |
| `consigneeCountry` | string | `"HU"` | `"HR"` | Árufogadó országkódja |
| `totalPalletCount` | number | `6` | `6` | Összes raklap darabszám |
| `fullPalletCount` | number | `4` | `4` | Bontatlan egész raklapok száma |
| `mixedPalletCount` | number | `2` | `2` | Vegyes raklapok száma |
| `totalPalletDisplay` | string | `"6 db"` | `"6 pcs"` | Összes raklap formázva |
| `fullPalletDisplay` | string | `"4 db"` | `"4 pcs"` | Egész raklapok formázva |
| `mixedPalletDisplay` | string | `"2 db"` | `"2 pcs"` | Vegyes raklapok formázva |
| `palletSummaryText` | string | `"Összesen 6 db raklap (...)"` | `"Total: 6 pallets (...)"` | Szöveges raklapösszesítő mondat |
| `fullPalletsTotalWeightDisplay` | string | `"4800 KG"` | `"4800 KG"` | Egész raklapok összsúlya |
| `mixedPalletsTotalWeightDisplay` | string | `"675 KG"` | `"675 KG"` | Vegyes raklapok összsúlya |
| `totalDeliveryWeightDisplay` | string | `"5475 KG"` | `"5475 KG"` | Teljes raklapos összsúly |
| `hasFullPallets` | boolean | `true` / `false` | `true` / `false` | Van-e bontatlan egész raklap (szekció láthatósághoz) |
| `hasMixedPallets` | boolean | `true` / `false` | `true` / `false` | Van-e vegyes raklap (szekció láthatósághoz) |
| `footerNote` | string | `"A csomagkísérő dokumentum..."` | `"This packing list assists..."` | Lábléc jogi nyilatkozat |

### `fullPalletItems[]` tömb elemei (Bontatlan gyári egész raklapok cikkenként)
| Mezőnév | Típus | Példa (`HU`) | Példa (`EN`) |
| :--- | :--- | :--- | :--- |
| `lineNo` | number | `1` | `1` |
| `itemCode` | string | `"B5212421005"` | `"B5212421005"` |
| `itemName` | string | `"Cemix 5212 ESTRICH ZE20 esztrich 40kg"` | `"Cemix 5212 ESTRICH ZE20 40kg"` |
| `ean` | string | `"5991121033464"` | `"5991121033464"` |
| `itemNameWithEan` | string | `"Cemix 5212...\nEAN: 5991121033464"` | `"Cemix 5212...\nEAN: 5991121033464"` |
| `deliveryNos` | string | `"6040001062, 6040001063"` | `"6080000611, 6080000612"` |
| `palletCount` | number | `3` | `3` |
| `palletCountDisplay` | string | `"3 raklap"` | `"3 pallets"` / `"1 pallet"` |
| `palletSizeDisplay` | string | `"30 db / raklap"` | `"30 pcs / pallet"` |
| `qty` | number | `90` | `90` |
| `qtyUnit` | string | `"db"` | `"pcs"` |
| `qtyDisplay` | string | `"90 db"` | `"90 pcs"` |
| `weightKg` | number | `3600` | `3600` |
| `weightDisplay` | string | `"3600 KG"` | `"3600 KG"` |

### `pallets[]` tömb elemei (Vegyes raklapok `#01`, `#02`, ... és belső `items[]` tömbjük)
- Raklap szint: `palletCode` (`"#01"`), `palletDisplayName` (`"#01"`), `palletSeq` (`1`), `totalWeightDisplay` (`"425 KG"`), `items[]`
- `items[]` tétel szint: `lineNo`, `itemCode`, `itemName`, `ean`, `itemNameWithEan`, `qty`, `qtyUnit`, `qtyDisplay`, `weightKg`, `weightDisplay`

---

## 3. SPECIFIKÁCIÓ #1 — MAGYAR SABLON (`TemplateID` / `HU`)

### 3.1. AI Prompt (Magyar sablonhoz)
```text
Create a clean, industrial A4 portrait Hungarian Packing List ("CSOMAGKÍSÉRŐ DOKUMENTUM") template for warehouse and truck kiosk printing (high contrast, black/dark-grey borders, crisp sans-serif typography, printer-friendly white background with light grey header bands).

1. DOCUMENT HEADER:
- Large bold title "{title}" on the top left.
- Key metadata box on the top right (allow wrapping if multiple delivery numbers are comma-separated):
  - Szállítólevél száma(i): {deliveryNo}
  - Fuvar száma: {transportNo}
  - Kiállítás dátuma: {issueDate}
- Two-column partner box below the title:
  - Left column ("Vevő"): bold {buyerName}, underneath {buyerAddress}
  - Right column ("Árufogadó / Lerakóhely"): bold {consigneeName}, underneath {consigneeAddress}

2. PALLET & WEIGHT SUMMARY BANNER:
- Prominent bordered summary bar across the full width showing four metrics:
  - Összes raklap: {totalPalletDisplay}
  - Bontatlan egész raklap: {fullPalletDisplay}
  - Vegyes raklap: {mixedPalletDisplay}
  - Összsúly: {totalDeliveryWeightDisplay}
- Directly underneath inside the banner, display {palletSummaryText} in bold.

3. SECTION A — FULL FACTORY PALLETS PER ITEM (visible when hasFullPallets is true, repeating over `fullPalletItems`):
- Section header bar: left side bold "BONTATLAN GYÁRI EGÉSZ RAKLAPOK", right side bold "Egész raklapok súlya: {fullPalletsTotalWeightDisplay}".
- Table repeating over `fullPalletItems` with columns:
  1. "#" ({lineNo}, narrow)
  2. "Cikkszám" ({itemCode}, bold)
  3. "Megnevezés / EAN" ({itemNameWithEan}, wide, preserve line breaks)
  4. "Egész raklap" ({palletCountDisplay} bold, with {palletSizeDisplay} below in smaller text)
  5. "Mennyiség" ({qtyDisplay}, right-aligned, bold)
  6. "Súly" ({weightDisplay}, right-aligned)

4. SECTION B — MIXED PALLETS (visible when hasMixedPallets is true, repeating container over `pallets`):
- For each pallet in `pallets`, render a bordered container block:
  - Dark grey header bar: left side large bold "VEGYES RAKLAP: {palletDisplayName}", right side bold "Raklap súlya: {totalWeightDisplay}".
  - Inner table repeating over `items` with columns:
    1. "#" ({lineNo}, narrow)
    2. "Cikkszám" ({itemCode}, bold)
    3. "Megnevezés / EAN" ({itemNameWithEan}, wide, preserve line breaks)
    4. "Mennyiség" ({qtyDisplay}, right-aligned, bold)
    5. "Súly" ({weightDisplay}, right-aligned)

5. PAGE FOOTER:
- Repeat at the bottom of every page: italic disclaimer "{footerNote}" on the left, page number on the right.
```

### 3.2. Sample Data JSON — Magyar (Kombinált: egész + vegyes raklapok)
Másold be a `Data` -> `Sample Data` mezőbe:
```json
{
  "language": "HU",
  "title": "CSOMAGKÍSÉRŐ DOKUMENTUM",
  "footerNote": "A csomagkísérő dokumentum a raklapokra csomagolt áruk beazonosítását segíti, nem áruátvételi dokumentum.",
  "deliveryNo": "6040001062, 6040001063",
  "primaryDeliveryNo": "6040001062",
  "deliveryCount": 2,
  "deliveries": [
    { "deliveryNo": "6040001062" },
    { "deliveryNo": "6040001063" }
  ],
  "transportNo": "6100000544",
  "issueDate": "2026.11.29",
  "buyer": "Példa Építőanyag Kft. (1117 Budapest, Példa út 1.)",
  "buyerName": "Példa Építőanyag Kft.",
  "buyerAddress": "1117 Budapest, Példa út 1.",
  "consignee": "Példa Telephely (8000 Székesfehérvár, Raktár u. 5.)",
  "consigneeName": "Példa Telephely",
  "consigneeAddress": "8000 Székesfehérvár, Raktár u. 5.",
  "consigneeCountry": "HU",
  "totalPalletCount": 6,
  "fullPalletCount": 4,
  "mixedPalletCount": 2,
  "totalPalletDisplay": "6 db",
  "fullPalletDisplay": "4 db",
  "mixedPalletDisplay": "2 db",
  "palletSummaryText": "Összesen 6 db raklap (4 db bontatlan egész raklap + 2 db vegyes raklap)",
  "fullPalletsTotalWeightDisplay": "4800 KG",
  "mixedPalletsTotalWeightDisplay": "675 KG",
  "totalDeliveryWeightDisplay": "5475 KG",
  "hasFullPallets": true,
  "hasMixedPallets": true,
  "fullPalletItems": [
    {
      "lineNo": 1,
      "itemCode": "B5212421005",
      "itemName": "Cemix 5212 ESTRICH ZE20 esztrich 40kg",
      "ean": "5991121033464",
      "deliveryNos": "6040001062, 6040001063",
      "itemNameWithEan": "Cemix 5212 ESTRICH ZE20 esztrich 40kg\nEAN: 5991121033464",
      "palletCount": 3,
      "palletCountDisplay": "3 raklap",
      "palletSizeDisplay": "30 db / raklap",
      "qty": 90,
      "qtyUnit": "db",
      "qtyDisplay": "90 db",
      "weightKg": 3600,
      "weightDisplay": "3600 KG"
    },
    {
      "lineNo": 2,
      "itemCode": "B2202021026",
      "itemName": "Cemix 2202 STYROKLEBER hőszig. rag. 25kg",
      "ean": "5991121011226",
      "deliveryNos": "6040001062",
      "itemNameWithEan": "Cemix 2202 STYROKLEBER hőszig. rag. 25kg\nEAN: 5991121011226",
      "palletCount": 1,
      "palletCountDisplay": "1 raklap",
      "palletSizeDisplay": "48 db / raklap",
      "qty": 48,
      "qtyUnit": "db",
      "qtyDisplay": "48 db",
      "weightKg": 1200,
      "weightDisplay": "1200 KG"
    }
  ],
  "pallets": [
    {
      "palletCode": "#01",
      "palletName": "#1",
      "palletDisplayName": "#01",
      "palletSeq": 1,
      "deliveryNo": "6040001062, 6040001063",
      "transportNo": "6100000544",
      "issueDate": "2026.11.29",
      "buyer": "Példa Építőanyag Kft. (1117 Budapest, Példa út 1.)",
      "buyerName": "Példa Építőanyag Kft.",
      "buyerAddress": "1117 Budapest, Példa út 1.",
      "consignee": "Példa Telephely (8000 Székesfehérvár, Raktár u. 5.)",
      "consigneeName": "Példa Telephely",
      "consigneeAddress": "8000 Székesfehérvár, Raktár u. 5.",
      "totalWeightDisplay": "425 KG",
      "items": [
        {
          "lineNo": 1,
          "itemCode": "B5212421005",
          "itemName": "Cemix 5212 ESTRICH ZE20 esztrich 40kg",
          "ean": "5991121033464",
          "itemNameWithEan": "Cemix 5212 ESTRICH ZE20 esztrich 40kg\n\nEAN: 5991121033464",
          "qty": 5,
          "qtyUnit": "db",
          "qtyDisplay": "5 db",
          "weightKg": 200,
          "weightDisplay": "200 KG"
        },
        {
          "lineNo": 2,
          "itemCode": "B2110451026",
          "itemName": "Cemix 2110 RENTI javítóvakolat zsák 25kg",
          "ean": "5991121044880",
          "itemNameWithEan": "Cemix 2110 RENTI javítóvakolat zsák 25kg\n\nEAN: 5991121044880",
          "qty": 9,
          "qtyUnit": "db",
          "qtyDisplay": "9 db",
          "weightKg": 225,
          "weightDisplay": "225 KG"
        }
      ]
    },
    {
      "palletCode": "#02",
      "palletName": "#2",
      "palletDisplayName": "#02",
      "palletSeq": 2,
      "deliveryNo": "6040001062, 6040001063",
      "transportNo": "6100000544",
      "issueDate": "2026.11.29",
      "buyer": "Példa Építőanyag Kft. (1117 Budapest, Példa út 1.)",
      "buyerName": "Példa Építőanyag Kft.",
      "buyerAddress": "1117 Budapest, Példa út 1.",
      "consignee": "Példa Telephely (8000 Székesfehérvár, Raktár u. 5.)",
      "consigneeName": "Példa Telephely",
      "consigneeAddress": "8000 Székesfehérvár, Raktár u. 5.",
      "totalWeightDisplay": "250 KG",
      "items": [
        {
          "lineNo": 1,
          "itemCode": "B2202021026",
          "itemName": "Cemix 2202 STYROKLEBER hőszig. rag. 25kg",
          "ean": "5991121011226",
          "itemNameWithEan": "Cemix 2202 STYROKLEBER hőszig. rag. 25kg\n\nEAN: 5991121011226",
          "qty": 10,
          "qtyUnit": "db",
          "qtyDisplay": "10 db",
          "weightKg": 250,
          "weightDisplay": "250 KG"
        }
      ]
    }
  ]
}
```

### 3.3. Teszt JSON — Magyar (Csak egész raklapok, `hasMixedPallets: false`)
Ezzel ellenőrizheted az előnézetben, hogyan néz ki a dokumentum, ha nincs komissiózás:
```json
{
  "language": "HU",
  "title": "CSOMAGKÍSÉRŐ DOKUMENTUM",
  "footerNote": "A csomagkísérő dokumentum a raklapokra csomagolt áruk beazonosítását segíti, nem áruátvételi dokumentum.",
  "deliveryNo": "6040001099",
  "primaryDeliveryNo": "6040001099",
  "deliveryCount": 1,
  "deliveries": [
    { "deliveryNo": "6040001099" }
  ],
  "transportNo": "6100000550",
  "issueDate": "2026.11.29",
  "buyer": "Példa Építőanyag Kft. (1117 Budapest, Példa út 1.)",
  "buyerName": "Példa Építőanyag Kft.",
  "buyerAddress": "1117 Budapest, Példa út 1.",
  "consignee": "Példa Telephely (8000 Székesfehérvár, Raktár u. 5.)",
  "consigneeName": "Példa Telephely",
  "consigneeAddress": "8000 Székesfehérvár, Raktár u. 5.",
  "consigneeCountry": "HU",
  "totalPalletCount": 4,
  "fullPalletCount": 4,
  "mixedPalletCount": 0,
  "totalPalletDisplay": "4 db",
  "fullPalletDisplay": "4 db",
  "mixedPalletDisplay": "0 db",
  "palletSummaryText": "Összesen 4 db bontatlan gyári egész raklap (vegyes raklap nem keletkezett)",
  "fullPalletsTotalWeightDisplay": "4800 KG",
  "mixedPalletsTotalWeightDisplay": "0 KG",
  "totalDeliveryWeightDisplay": "4800 KG",
  "hasFullPallets": true,
  "hasMixedPallets": false,
  "fullPalletItems": [
    {
      "lineNo": 1,
      "itemCode": "B5212421005",
      "itemName": "Cemix 5212 ESTRICH ZE20 esztrich 40kg",
      "ean": "5991121033464",
      "deliveryNos": "6040001099",
      "itemNameWithEan": "Cemix 5212 ESTRICH ZE20 esztrich 40kg\nEAN: 5991121033464",
      "palletCount": 3,
      "palletCountDisplay": "3 raklap",
      "palletSizeDisplay": "30 db / raklap",
      "qty": 90,
      "qtyUnit": "db",
      "qtyDisplay": "90 db",
      "weightKg": 3600,
      "weightDisplay": "3600 KG"
    },
    {
      "lineNo": 2,
      "itemCode": "B2202021026",
      "itemName": "Cemix 2202 STYROKLEBER hőszig. rag. 25kg",
      "ean": "5991121011226",
      "deliveryNos": "6040001099",
      "itemNameWithEan": "Cemix 2202 STYROKLEBER hőszig. rag. 25kg\nEAN: 5991121011226",
      "palletCount": 1,
      "palletCountDisplay": "1 raklap",
      "palletSizeDisplay": "48 db / raklap",
      "qty": 48,
      "qtyUnit": "db",
      "qtyDisplay": "48 db",
      "weightKg": 1200,
      "weightDisplay": "1200 KG"
    }
  ],
  "pallets": []
}
```

---

## 4. SPECIFIKÁCIÓ #2 — ANGOL SABLON (`TemplateID_EN` / `EN`)

### 4.1. AI Prompt (Angol sablonhoz)
```text
Create a clean, industrial A4 portrait English Packing List ("PACKING LIST") template for international warehouse and truck kiosk printing (high contrast, black/dark-grey borders, crisp sans-serif typography, printer-friendly white background with light grey header bands).

1. DOCUMENT HEADER:
- Large bold title "{title}" on the top left.
- Key metadata box on the top right (allow wrapping if multiple delivery numbers are comma-separated):
  - Delivery Note No.: {deliveryNo}
  - Shipment / Transport No.: {transportNo}
  - Issue Date: {issueDate}
- Two-column partner box below the title:
  - Left column ("Sold-to Party / Buyer"): bold {buyerName}, underneath {buyerAddress}
  - Right column ("Consignee / Delivery Address"): bold {consigneeName}, underneath {consigneeAddress}

2. PALLET & WEIGHT SUMMARY BANNER:
- Prominent bordered summary bar across the full width showing four metrics:
  - Total Pallets: {totalPalletDisplay}
  - Full Factory Pallets: {fullPalletDisplay}
  - Mixed Pallets: {mixedPalletDisplay}
  - Total Gross Weight: {totalDeliveryWeightDisplay}
- Directly underneath inside the banner, display {palletSummaryText} in bold.

3. SECTION A — FULL FACTORY PALLETS PER ITEM (visible when hasFullPallets is true, repeating over `fullPalletItems`):
- Section header bar: left side bold "FULL FACTORY PALLETS", right side bold "Full Pallets Weight: {fullPalletsTotalWeightDisplay}".
- Table repeating over `fullPalletItems` with columns:
  1. "#" ({lineNo}, narrow)
  2. "Item Code" ({itemCode}, bold)
  3. "Description / EAN" ({itemNameWithEan}, wide, preserve line breaks)
  4. "Full Pallets" ({palletCountDisplay} bold, with {palletSizeDisplay} below in smaller text)
  5. "Quantity" ({qtyDisplay}, right-aligned, bold)
  6. "Weight" ({weightDisplay}, right-aligned)

4. SECTION B — MIXED PALLETS (visible when hasMixedPallets is true, repeating container over `pallets`):
- For each pallet in `pallets`, render a bordered container block:
  - Dark grey header bar: left side large bold "MIXED PALLET: {palletDisplayName}", right side bold "Pallet Weight: {totalWeightDisplay}".
  - Inner table repeating over `items` with columns:
    1. "#" ({lineNo}, narrow)
    2. "Item Code" ({itemCode}, bold)
    3. "Description / EAN" ({itemNameWithEan}, wide, preserve line breaks)
    4. "Quantity" ({qtyDisplay}, right-aligned, bold)
    5. "Weight" ({weightDisplay}, right-aligned)

5. PAGE FOOTER:
- Repeat at the bottom of every page: italic disclaimer "{footerNote}" on the left, page number on the right.
```

### 4.2. Sample Data JSON — Angol (Kombinált: egész + vegyes raklapok)
Másold be az angol sablon `Data` -> `Sample Data` mezőjébe:
```json
{
  "language": "EN",
  "title": "PACKING LIST",
  "footerNote": "This packing list assists in identifying palletized goods and does not serve as a formal proof of delivery.",
  "deliveryNo": "6080000611, 6080000612",
  "primaryDeliveryNo": "6080000611",
  "deliveryCount": 2,
  "deliveries": [
    { "deliveryNo": "6080000611" },
    { "deliveryNo": "6080000612" }
  ],
  "transportNo": "6100010161",
  "issueDate": "2026-11-29",
  "buyer": "CEMIX Croatia d.o.o. (HR-48350 Đurđevac, Ul. grada Vukovara 72)",
  "buyerName": "CEMIX Croatia d.o.o.",
  "buyerAddress": "HR-48350 Đurđevac, Ul. grada Vukovara 72",
  "consignee": "CEMIX Croatia Plant Đurđevac (HR-48350 Đurđevac, Ul. grada Vukovara 72)",
  "consigneeName": "CEMIX Croatia Plant Đurđevac",
  "consigneeAddress": "HR-48350 Đurđevac, Ul. grada Vukovara 72",
  "consigneeCountry": "HR",
  "totalPalletCount": 6,
  "fullPalletCount": 4,
  "mixedPalletCount": 2,
  "totalPalletDisplay": "6 pcs",
  "fullPalletDisplay": "4 pcs",
  "mixedPalletDisplay": "2 pcs",
  "palletSummaryText": "Total: 6 pallets (4 full factory pallets + 2 mixed pallets)",
  "fullPalletsTotalWeightDisplay": "4800 KG",
  "mixedPalletsTotalWeightDisplay": "675 KG",
  "totalDeliveryWeightDisplay": "5475 KG",
  "hasFullPallets": true,
  "hasMixedPallets": true,
  "fullPalletItems": [
    {
      "lineNo": 1,
      "itemCode": "B5212421005",
      "itemName": "Cemix 5212 ESTRICH ZE20 40kg",
      "ean": "5991121033464",
      "deliveryNos": "6080000611, 6080000612",
      "itemNameWithEan": "Cemix 5212 ESTRICH ZE20 40kg\nEAN: 5991121033464",
      "palletCount": 3,
      "palletCountDisplay": "3 pallets",
      "palletSizeDisplay": "30 pcs / pallet",
      "qty": 90,
      "qtyUnit": "pcs",
      "qtyDisplay": "90 pcs",
      "weightKg": 3600,
      "weightDisplay": "3600 KG"
    },
    {
      "lineNo": 2,
      "itemCode": "B2202021026",
      "itemName": "Cemix 2202 STYROKLEBER 25kg",
      "ean": "5991121011226",
      "deliveryNos": "6080000611",
      "itemNameWithEan": "Cemix 2202 STYROKLEBER 25kg\nEAN: 5991121011226",
      "palletCount": 1,
      "palletCountDisplay": "1 pallet",
      "palletSizeDisplay": "48 pcs / pallet",
      "qty": 48,
      "qtyUnit": "pcs",
      "qtyDisplay": "48 pcs",
      "weightKg": 1200,
      "weightDisplay": "1200 KG"
    }
  ],
  "pallets": [
    {
      "palletCode": "#01",
      "palletName": "#1",
      "palletDisplayName": "#01",
      "palletSeq": 1,
      "deliveryNo": "6080000611, 6080000612",
      "transportNo": "6100010161",
      "issueDate": "2026-11-29",
      "buyer": "CEMIX Croatia d.o.o. (HR-48350 Đurđevac, Ul. grada Vukovara 72)",
      "buyerName": "CEMIX Croatia d.o.o.",
      "buyerAddress": "HR-48350 Đurđevac, Ul. grada Vukovara 72",
      "consignee": "CEMIX Croatia Plant Đurđevac (HR-48350 Đurđevac, Ul. grada Vukovara 72)",
      "consigneeName": "CEMIX Croatia Plant Đurđevac",
      "consigneeAddress": "HR-48350 Đurđevac, Ul. grada Vukovara 72",
      "totalWeightDisplay": "425 KG",
      "items": [
        {
          "lineNo": 1,
          "itemCode": "B5212421005",
          "itemName": "Cemix 5212 ESTRICH ZE20 40kg",
          "ean": "5991121033464",
          "itemNameWithEan": "Cemix 5212 ESTRICH ZE20 40kg\n\nEAN: 5991121033464",
          "qty": 5,
          "qtyUnit": "pcs",
          "qtyDisplay": "5 pcs",
          "weightKg": 200,
          "weightDisplay": "200 KG"
        },
        {
          "lineNo": 2,
          "itemCode": "B2110451026",
          "itemName": "Cemix 2110 RENTI 25kg",
          "ean": "5991121044880",
          "itemNameWithEan": "Cemix 2110 RENTI 25kg\n\nEAN: 5991121044880",
          "qty": 9,
          "qtyUnit": "pcs",
          "qtyDisplay": "9 pcs",
          "weightKg": 225,
          "weightDisplay": "225 KG"
        }
      ]
    },
    {
      "palletCode": "#02",
      "palletName": "#2",
      "palletDisplayName": "#02",
      "palletSeq": 2,
      "deliveryNo": "6080000611, 6080000612",
      "transportNo": "6100010161",
      "issueDate": "2026-11-29",
      "buyer": "CEMIX Croatia d.o.o. (HR-48350 Đurđevac, Ul. grada Vukovara 72)",
      "buyerName": "CEMIX Croatia d.o.o.",
      "buyerAddress": "HR-48350 Đurđevac, Ul. grada Vukovara 72",
      "consignee": "CEMIX Croatia Plant Đurđevac (HR-48350 Đurđevac, Ul. grada Vukovara 72)",
      "consigneeName": "CEMIX Croatia Plant Đurđevac",
      "consigneeAddress": "HR-48350 Đurđevac, Ul. grada Vukovara 72",
      "totalWeightDisplay": "250 KG",
      "items": [
        {
          "lineNo": 1,
          "itemCode": "B2202021026",
          "itemName": "Cemix 2202 STYROKLEBER 25kg",
          "ean": "5991121011226",
          "itemNameWithEan": "Cemix 2202 STYROKLEBER 25kg\n\nEAN: 5991121011226",
          "qty": 10,
          "qtyUnit": "pcs",
          "qtyDisplay": "10 pcs",
          "weightKg": 250,
          "weightDisplay": "250 KG"
        }
      ]
    }
  ]
}
```

---

## 5. SQL Aktiválás (Sandbox `[Middleware_prod]` és később Éles `[Middleware_dev]`)

Miután lefuttattad az `update_packing_list_full_pallets_20261129.sql` (vagy a teljes `deploy_cemix_3features_v1.20_20261117.sql`) scriptet, az alábbi paranccsal tudod bekötni a két sablont:

```sql
UPDATE [dbo].[tblPdfApiParams]
SET [ApiUrl]        = 'https://us1.pdfgeneratorapi.com/api/v4/documents/generate', -- vagy eu1.pdfgeneratorapi.com
    [ApiKey]        = N'<YOUR_API_KEY>',
    [ApiSecret]     = N'<YOUR_API_SECRET>',
    [Workspace]     = N'<YOUR_WORKSPACE_EMAIL_OR_IDENTIFIER>',
    [TemplateID]    = '<YOUR_HU_TEMPLATE_ID>',
    [TemplateID_EN] = '<YOUR_EN_TEMPLATE_ID>',
    [ActiveFlg]     = 1
WHERE [id] = 1;
```
