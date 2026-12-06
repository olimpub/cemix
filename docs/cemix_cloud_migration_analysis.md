# Cemix S/4HANA Middleware — Felhőbe Költöztetési Elemzés és Architektúra Terv

**Készült:** 2026-12-01  
**Jelenlegi szerver:** `HU-VP-MID01` (Veszprém, On-Premise Windows Server)  
**Érintett telephelyek:** `H311` (Veszprém), `H312` (Bugyi), `H314` (Debrecen), `H315` (Balatonfűzfő) + Horvát IC (`G111` Đurđevac, `G112` Benkovac)

---

## 1. Vezetői összefoglaló és Verdikt

* **Felhő-érettségi szint:** **~75% (Közepes komplexitás — Hibrid modellel megvalósítható)**
* **Fő megállapítás:** A Cemix Middleware **felvihető felhőbe (`cargo.tips` alá)**, mivel az SAP S/4HANA integráció már a felhős **SAP BTP Integration Suite (CPI)** rétegen fut, és nincs közvetlen SQL Linked Server kapcsolat helyi mérlegrendszerrel. **Ugyanakkor egy „100% tiszta felhős PaaS” átállás elbukna** két fizikai veszprémi LAN-függőség (sorompóvezérlő relé + rendszámfelismerő kamerák SMB megosztása) és az SQL Serveren belüli `UNSAFE CLR` + `24 lépéses SQL Agent` architektúra miatt.
* **Javasolt célarchitektúra:** **Hibrid Cloud + Vékony Veszprémi Edge Agent**
  * A központi adatbázis, az SAP CPI integráció, a GLABs szinkron, a PDF generálás (`PDFsharp 6.2.4`) és a Metabase riporting felkerül a felhőbe.
  * Veszprémben kizárólag egy apró helyi kapu/kamera „Edge” szolgáltatás marad a `10.180.80.x` hálózaton.

---

## 2. Jelenlegi Rendszertérkép és Hálózati Kapcsolatok

```mermaid
flowchart LR
    subgraph Cloud["Publikus Felhő"]
        SAP_CPI["SAP BTP CPI (*.hana.ondemand.com)"]
        GLABS["GLABs Cloud (cemix.glabs.me)"]
    end

    subgraph Corp["Lasselsberger Hálózat (Veszprém LAN - HU-VP-MID01)"]
        SCC["SAP Cloud Connector (http://glabs:80)"]
        NGINX["Nginx :80 + Node.js (:3000 / :3001)"]
        PDF["CemixPdfService (127.0.0.1:3002)"]
        SQL["SQL Server (Middleware_dev + 24-step Agent + CLR)"]
        MB["Metabase BI (metabase.jar)"]
        ROBOT["saprobot (Python LPR Watcher)"]
        CAM["LPR Kamerák SMB (\\10.180.80.102\kamera)"]
        GATE["Sorompó Relé (http://10.180.80.104/api2.cgi)"]
    end

    SAP_CPI -->|"1. Bejövő XML (SCC belső alagút)"| SCC
    SCC --> NGINX
    NGINX -->|"TDS :1433 spLoadTransport"| SQL
    SQL -->|"2. Kimenő SHPMNT06 HTTPS POST"| SAP_CPI
    SQL <-->|"3. REST API HTTPS"| GLABS
    SQL <-->|"4. Lokális HTTP JSON/Base64"| PDF
    CAM -->|"5. Helyi SMB fájlmegosztás"| ROBOT
    ROBOT -->|"Helyi SQL olvasás/írás"| SQL
    SQL -->|"6. Privát LAN HTTP GET"| GATE
    MB -->|"Helyi JDBC"| SQL
```

### Összes külső/belső kapcsolat tételes jegyzéke

| # | Kapcsolat / Komponens | Irány | Jelenlegi cím / Protokoll | Felhő-kompatibilis? | Megoldandó feladat felhősítésnél |
| :- | :--- | :--- | :--- | :--- | :--- |
| **1** | **GLABs REST API + Fájlfeltöltés** | Ki (`CLR`) | `https://cemix.glabs.me/api/...` (HTTPS) | **IGEN (100%)** | Nincs teendő, publikus HTTPS. |
| **2** | **Kimenő SAP S/4HANA (`spSAPUpdateS4`)** | Ki (`CLR`) | `https://sap-integration-suite-prod-lasselsberger...hana.ondemand.com/http/httpapi/glabstosap` | **IGEN (95%)** | Publikus HTTPS + Basic Auth (`sb-...`). Ellenőrizni kell Pavelékkel, nincs-e IP-szűrés a CPI-n. |
| **3** | **Csomagkísérő PDF (`spGeneratePackingListS4`)** | Belső | `http://127.0.0.1:3002/pdf/generate` | **IGEN (100%)** | Decemberben kiváltja a `cargo.tips` (`PDFsharp 6.2.4`) ugyanazzal a JSON szerződéssel. |
| **4** | **Bejövő SAP S/4HANA (`saptoglabs`)** | Be | `SAP CPI -> Cloud Connector -> http://glabs:80/test/xml` | **ÁT KELL KÖTNI** | Roniéknak / Pavelnek át kell állítaniuk a CPI Receiver adaptert `On-Premise (SCC)` módról `Internet (HTTPS + Auth)` módra a `cargo.tips` végpontra. |
| **5** | **Veszprémi sorompó relé (`spOpenGate`, `spCheckGate`)** | Ki (`CLR`) | `http://10.180.80.104/api2.cgi?...` (Privát LAN HTTP) | **NEM (Helyi LAN!)** | Felhőből a `10.180.80.104` nem érhető el! Helyi Edge ügynök (vagy Site-to-Site VPN) szükséges. |
| **6** | **Veszprémi LPR kamerák (`saprobot`)** | Be (SMB) | `\\10.180.80.102\kamera\10.180.80.13` és `.24` | **NEM (Helyi SMB!)** | A Python `saprobot` helyben kell maradjon Veszprémben: olvassa az SMB mappát, HTTPS API-n kérdez a felhőtől, és helyben nyitja a `10.180.80.104` kaput. |
| **7** | **SQL Agent (24 lépés + Stat job) + `UNSAFE` CLR** | Belső | MS SQL Server + `WebRequestDllJson.dll` + `sp_send_dbmail` | **CSAK VM / MI ALATT!** | Olcsó PaaS (Azure SQL DB) **nem támogatja** sem az `UNSAFE` CLR-t, sem a klasszikus SQL Agentet! |
| **8** | **Metabase BI riportok** | Belső | `metabase.jar` (`tblShipmentStat`, `tblTask*`) | **IGEN** | Felvihető ugyanarra a Cloud környezetre (vagy kiváltható a `cargo.tips` riportfelületével). |

---

## 3. A 4 kritikus csapda részletes elemzése

### 3.1. Az adatbázis-motor csapdája (PaaS vs. Cloud VM vs. Újraírás)
A jelenlegi Cemix Middleware **nem egy klasszikus háromrétegű webalkalmazás**, hanem egy **SQL-centrikus motor**:
* ~85 tárolt eljárás (köztük az ~1 600 soros `spLoadTransportToMWv234`),
* `dbo.JSONText` munkatáblás dinamikus JSON építés (`TransferID` szerint),
* `WebRequestDllJson` **`UNSAFE` SQL CLR szerelvény**, amely közvetlenül T-SQL-ből indít szinkron HTTP/HTTPS és multipart bináris PDF hívásokat (`spSendWebRequest`, `spSendWebBinaryRequest`),
* **24 lépéses SQL Server Agent Job**, amely percenként egymás után hajtja végre a teljes szinkronizációs láncot + külön `CollectStatJob` statisztikai job + `Database Mail` (`sp_send_dbmail`) riasztások.

> **Miért bukna el sima Azure SQL Database (PaaS) alatt?**  
> Az Azure SQL Database (Single Database / Elastic Pool) biztonsági okból **tiltja az `EXTERNAL_ACCESS` és `UNSAFE` SQL CLR szerelvényeket**, és nincs benne klasszikus `msdb` SQL Server Agent sem. Ha PaaS adatbázist választanál, **minden egyes tárolt eljárást szét kellene bontani**, ahol `EXEC spSendWebRequest` szerepel (~35 SP!), és újraírni C#-ban — ez többhetes fejlesztés és magas regressziós kockázat.

### 3.2. Veszprémi kapu (`10.180.80.104`) és rendszámfelismerő kamera (`10.180.80.102`)
* Jelenleg a `saprobot` (`C:\Dev\SQL\Cemix\saprobot\main.py`) figyeli a `\\10.180.80.102\kamera\` hálózati meghajtót, beírja az észlelt rendszámot az SQL-be, az `spOpenGate` pedig HTTP `GET`-tel meghúzza a `http://10.180.80.104/api2.cgi` fizikai relét (`Porta` = `sw=3`, `Teher` = `sw=1`).
* Mivel a kamion fizikailag ott áll a sorompó előtt, ennek **1–2 másodpercen belül** reagálnia kell.
* **Tiszta megoldás VPN építés nélkül:**
  * A `saprobot` Veszprémben marad (egy kis mini-PC-n vagy a meglévő szerveren),
  * Amikor rendszámot lát a `\\10.180.80.102\kamera\` mappában, meghív egy publikus HTTPS végpontot a `cargo.tips` felhőn (`POST https://api.cargo.tips/cemix/gate-check` rendszámmal + API kulccsal),
  * Ha a felhő válasza `{"allowOpen": true, "gateNo": 1}`, **maga a helyi `saprobot` hívja meg a `http://10.180.80.104/api2.cgi...` relét a helyi LAN-on!** Így **semmilyen bejövő tűzfalszabály vagy Site-to-Site VPN nem kell** a Cemix hálózatába!

### 3.3. Bejövő SAP CPI (`saptoglabs`) átkötése Pavelékkel / Roniékkal
* Jelenleg az SAP S/4HANA a `https://sap-integration-suite-prod-lasselsberger.../cxf/soapapi/saptoglabs` iFlow-nak küldi a fuvart, ami a Lasselsberger **SAP Cloud Connectorán** keresztül tolja le belső HTTP-n a `http://glabs:80/test/xml` címre.
* Felhősítéskor Pavelnek (`pavel.kusa@rako.cz`) a CPI-ban lévő Receiver HTTP adaptert át kell állítania:
  * `Proxy Type`: `On-Premise` helyett **`Internet`**
  * `Address`: `https://<cargo-tips-domain>/api/cemix/sap/xml` (TLS 1.2/1.3 + Basic Auth vagy API Key fejléccel).
* Ez CPI oldalon mindössze **5 perces konfiguráció** Pavelnek (és előbb DS4 + Test CPI-n kockázatmentesen letesztelhető!).

---

## 4. Három felhősítési opció összehasonlítása

| Szempont | **Opció A (AJÁNLOTT): Cloud VM SQL + `cargo.tips` API + Helyi Kapu Edge** | **Opció B: Azure SQL Managed Instance + `cargo.tips`** | **Opció C: Teljes újraírás C# / PaaS DB alá (CLR és Agent elhagyása)** |
| :--- | :--- | :--- | :--- |
| **Adatbázis réteg** | Windows/Linux Cloud VM saját SQL Serverrel (`Express` ha <10 GB, vagy `Web`/`Standard`) | Azure SQL Managed Instance (támogat CLR-t, de kimenő HTTP ott is korlátozott VNet szabályokkal) | Olcsó PaaS SQL / PostgreSQL, minden üzleti logika újraírva C#-ban |
| **Tárolt eljárások (`v1.20`) átírása** | **0% átírás** — 1:1-ben fut az összes SP, CLR és a 24 lépéses Agent Job! | Közepes módosítás | **~70–80% teljes újraírás** (~15 000+ sor T-SQL portolása C#-ba) |
| **PDF generálás** | `cargo.tips` (`PDFsharp 6.2.4`) — csak a `tblPdfApiParams.ApiUrl` változik | `cargo.tips` (`PDFsharp 6.2.4`) | `cargo.tips` (`PDFsharp 6.2.4`) |
| **Kockázat (Go-Live)** | **Alacsony** | Közepes | **Nagyon magas** (minden SAP/GLABs edge case újratesztelendő) |
| **Becsült door-to-door munka** | **~3–5 nap** (+ Roni/Pavel CPI átkötés) | ~1–2 hét | **~4–6 hét** |
| **Havi infra költség** | Kedvező (~40–120 € / hó VM mérettől függően) | Nagyon drága (~650–800 € / hó induló ár!) | Kedvező (~30–60 € / hó), de magas fejlesztési idő |

---

## 5. Javasolt Lépésről-Lépésre Megvalósítási Ütemterv (Cemix)

1. **1. Fázis (Előkészítés a `cargo.tips` felhőben):**
   * Cloud VM (SQL Server + `TRUSTWORTHY ON` + CLR engedélyezve) felépítése a `cargo.tips` mögött, csak belső hálózatról elérhető `1433`-as porttal.
   * `cargo.tips` oldalon két végpont publikálása HTTPS + Basic Auth védelemmel:
     1. `POST /api/cemix/sap/xml` (és `/sandbox/cemix/sap/xml`) -> meghívja az `spLoadTransport` eljárást (kiváltja a régi `cemixware` Node.js + Nginx réteget).
     2. `POST /api/cemix/pdf/generate` -> `PDFsharp / MigraDoc 6.2.4` Csomagkísérő generátor (kiváltja a `127.0.0.1:3002` Node PDF réteget).
2. **2. Fázis (Sandbox átkötés és tesztelés DS4-gyel):**
   * A `[Middleware_prod]` Sandbox adatbázis átmásolása a felhős SQL-re.
   * Pavellel a **TEST CPI** `saptoglabs` Receiver átkötése az új publikus `https://.../sandbox/cemix/sap/xml` végpontra.
   * End-to-end teszt (bejövő DS4 fuvar -> Sandbox GLABs foglalás -> kimenő Test CPI `SHPMNT06` -> Csomagkísérő PDF).
3. **3. Fázis (Veszprémi `saprobot` Edge módosítás):**
   * A veszprémi `saprobot` kiegészítése úgy, hogy helyi SQL helyett HTTPS API-n kérdezze le a kapunyitási jogosultságot a felhőtől, és helyben nyissa a `10.180.80.104` relét.
4. **4. Fázis (Éles esti átállás — ~30 perc leállással):**
   * `Middleware Core Dev` job leállítása `HU-VP-MID01`-en, friss `.bak` mentés feltöltése és visszaállítása a felhős SQL-re, Pavel átkapcsolja a **PROD CPI** `saptoglabs` végpontot az új HTTPS URL-re, felhős SQL Agent Job elindítása.
