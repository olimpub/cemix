# SQL Server Agent + SQL CLR Kiváltása Azure Functions Architektúrával

**Készült:** 2026-12-01  
**Fókusz:** Hogyan váltható ki a 24 lépéses `Middleware Core` SQL Agent Job és az `UNSAFE` SQL CLR réteg Azure Functions alapokon úgy, hogy olcsó **Azure SQL Database (PaaS)** használható legyen, a bonyolult T-SQL üzleti logika újraírása nélkül.

---

## 1. A legfontosabb architekturális felismerés

Miért nem fut ma a Cemix adatbázis egy olcsó (~20–30 € / hó) **Azure SQL Database (PaaS)** példányon?  
**Kizárólag KÉT technikai elem miatt:**
1. Az ütemezést az **SQL Server Agent** végzi (24 lépés percenként).
2. A kimenő HTTP hívásokat az **`UNSAFE` jogosultságú `WebRequestDllJson` SQL CLR** végzi (`spSendWebRequest`, `spSendWebBinaryRequest`).

**Minden más a rendszerben** (`spLoadSAPFilevS4` XML feldolgozás, az 1 600 soros `spLoadTransportToMWv234` raklap/tétel diffelés, `fnSAPSHPMNT06S4` SAP IDoc generálás, `spSyncStationPickingLocationsS4` stb.) **100% szabványos T-SQL (`OPENJSON`, `FOR JSON PATH`, `XML.nodes()`), ami 0 sor módosítással fut olcsó Azure SQL PaaS-on is!**

Tehát **NEM kell újraírni 15 000 sornyi T-SQL üzleti logikát C#-ban** ahhoz, hogy megszabadulj az SQL Agenttől és az SQL CLR-től: elég **csak az Ütemezést (Agent) és a HTTP Klienst (CLR)** kiemelni Azure Functions-be!

---

## 2. Miért veszélyes a *tisztán szinkron* `SAP -> Function -> GLABs` hívás — és mi rá a megoldás?

### A tisztán szinkron megközelítés 4 buktatója
Ha az SAP CPI beküldi az XML-t a felhős végpontra, és **ugyanabban a HTTP kapcsolatban** akarod megvárni a GLABs szinkront a `200 OK` válasz előtt:
1. **1 db SAP XML = 15–35 db egymás utáni GLABs HTTP hívás!**  
   A GLABs JSON:API-ban külön HTTP kérés a Partner, külön a Cargo, **tételenként külön `POST` minden egyes tétel (`cargoOperationItems`)**, külön a Delegálás és külön a Gyárközi párja. Egy több szállítóleveles fuvar szinkronizálása **10–30 másodperc**. Tömeges SAP mentésnél az SAP CPI HTTP hívása **timeoutolni fog**.
2. **GLABs „In Progress” zárolás (jelenlegi 8–9. lépés):**  
   Ha az SAP módosít egy fuvart (pl. sarzsot ír be), miközben a raktáros tableten épp nyitva tartja az állomást (`picking = inprogress` vagy `stage = loading`), a GLABs API **visszautasítja a tételmódosítást (`SourceInProgressFlg = 1`)**! Ilyenkor kötelező várni pár percet és újrapróbálni — szinkron módban az SAP hibát kapna.
3. **Párhuzamos SAP XML-ek (Race Condition -> Dupla állomás a GLABs-ban!):**  
   Az SAP gyakran 2 másodpercen belül 2 XML-t küld ugyanarra a fuvarszámra (pl. fuvar létrehozás + szállítólevél hozzárendelés). Ma az SQL Agent szigorúan sorosan dolgozik. Ha 2 párhuzamos HTTP Function egyszerre fut le ugyanarra a `TransportNo`-ra, **duplán hozza létre az állomást a GLABs-ban**!
4. **Átmeneti GLABs karbantartás / `502`:**  
   Ha a GLABs 15 másodpercre nem elérhető, szinkron módban az SAP-ban piros hibára fut az üzenet, és Roniéknak kézzel kell újraküldeniük.

### A profi megoldás: „Fast-Ack HTTP + Azonnali Queue Trigger” (~1–2 mp késleltetés, 0 timeout)

```mermaid
sequenceDiagram
    participant SAP as SAP CPI (saptoglabs)
    participant HTTP as Func 1: SapInboundHttp
    participant DB as Azure SQL (PaaS)
    participant Q as Azure Service Bus / Queue
    participant WORKER as Func 2: SapToGlabsWorker
    participant GLABS as GLABs API

    SAP->>HTTP: POST /api/sap/xml (XML)
    HTTP->>DB: Mentés tblTransferIn-be (~30ms)
    HTTP->>Q: Enqueue(TransportNo, TransferID)
    HTTP-->>SAP: 200 OK (~60ms alatt!)
    Note over Q,WORKER: SessionId = TransportNo (nincs párhuzamos ütközés!)
    Q->>WORKER: Azonnali trigger (~0.2 mp múlva!)
    WORKER->>DB: XML bontás + Diff (spLoadSAPFilevS4, spLoadTransportToMWv234)
    WORKER->>GLABS: Partner / Cargo / Item / PDF HTTP hívások (.NET HttpClient)
    WORKER->>DB: GLABs ID-k és státuszok visszaírása
```

* Az SAP **60 ezredmásodperc alatt megkapja a `200 OK`-t** (soha nincs CPI timeout, 0 elveszett XML).
* A feldolgozás **mégsem vár 1 percet** (mint a régi SQL Agent), hanem a Queue Trigger miatt **azonnal (~1–2 másodperc alatt)** felkerül a GLABs-ba!
* Ha a `Service Bus Queue`-n bekapcsolod a `SessionId = TransportNo` beállítást (vagy adatbázis-szintű `sp_getapplock`-ot használsz `TransportNo`-ra), két egymás utáni XML ugyanarra a fuvarra **garantáltan sorban, ütközés nélkül** fut le!

---

## 3. A 24 SQL Agent Lépés Leképezése 4 Azure Functionre

A jelenlegi 24 lépés valójában mindössze **4 tiszta Azure Functionbe** (vagy ha a `cargo.tips` amúgy is 0–24-ben futó .NET 8 App Service / Container, akkor **4 `BackgroundService` / Controller modulba, külön Azure Function költség nélkül!**) sűríthető:

| Azure Function | Trigger típusa | Mit vált ki a jelenlegi 24 SQL Agent lépésből? | Megjegyzés |
| :--- | :--- | :--- | :--- |
| **`1. SapInboundFunction`** | `HttpTrigger` (`POST /api/sap/xml`) | Bejövő `cemixware` Node.js + Step 0 | Elmenti az XML-t `tblTransferIn`-be és beteszi a Queue-ba. |
| **`2. GlabsOutboundWorker`** | `ServiceBusTrigger` / `QueueTrigger` + `TimerTrigger` (`*/2 perc` a beragadt `inprogress` retry-okra) | **Step 1–10, Step 20, Step 21** (SAP XML -> Partner, Transport, Cargo, Item, Dokumentum PDF, Gyárközi szinkron -> GLABs) | Eseményvezérelten azonnal lefut új XML-nél; a 2 perces pót-timer csak a `SourceStatus = 2` (`inprogress`) tételeket próbálja újra. |
| **`3. GlabsPollingAndSapSync`** | `TimerTrigger` (`0 */1 * * * *` — `[Singleton]`!) | **Step 11–22** (`spListBookings`, `spListCargoS4` Status 2/3/4/5, vegyes raklap + Csomagkísérő PDF generálás, `spSAPUpdateS4` -> SAP CPI, Rámpahívások, Check-out feloldás) | A `[Singleton]` attribútum garantálja, hogy sose fusson két példány egymásra, ha egy kör 60 mp-nél tovább tart! |
| **`4. MaintenanceAndStats`** | `TimerTrigger` (`0 */15 * * * *` és napi éjféli) | **Step 23–24 + `CollectStatJob`** (Hiba email értesítés SendGrid/SMTP-n, `spGetStationHistory`, `spArchive`) | Teljesen leválasztva az éles percenkénti kritikus útvonalról. |

---

## 4. Hogyan váltod ki az `UNSAFE SQL CLR`-t minimális kódolással?

Ma minden kimenő hívás ugyanazt a mintát követi a tárolt eljárásokban:
1. A T-SQL eljárás összeállítja a kérést és beszúr egy sort a `dbo.tblTransferOut` táblába (`URL`, `Header`, `Body`, `MsgType`, `MsgMethod`, `Status = 0`).
2. Meghívja az `EXEC spSendWebRequest @TransferID`-t (ami ma a CLR DLL-t hívja).
3. Kiolvassa a `ReturnMsg` és `StatusCode` mezőt a `tblTransferOut`-ból, és feldolgozza `OPENJSON`-nal.

### A trükk, amivel nem kell újraírni az összes eljárást:
* Szétválasztod **Előkészítés (`Prepare`)** -> **C# `HttpClient` végrehajtás** -> **Feldolgozás (`Complete`)** lépésekre, **VAGY** C#-ban egy 80 soros `TransferOutExecutor` osztály végrehajtja a `tblTransferOut WHERE Status = 0` HTTP hívásokat natív .NET `IHttpClientFactory`-val!
* Ezzel az egyetlen változtatással:
  * **Teljesen eltűnik a `WebRequestDllJson.dll` CLR szerelvény**,
  * Nincs többé `TRUSTWORTHY ON` és `UNSAFE ASSEMBLY` követelmény,
  * Kapcsolat-újrahasznosítást (`HttpClient` connection pooling), modern TLS 1.3 támogatást és normális C# naplózást (`Application Insights`) kapsz,
  * És az egész adatbázis felrakható egy filléres **Azure SQL Database Standard (S1/S2)** PaaS szolgáltatásra!

---

## 5. Fontos Azure Functions Üzemeltetési Szabályok (amire figyelni kell!)

1. **Cold Start és Timeout elkerülése:**
   * Sima *Consumption Plan*-en a maximális futási idő 5–10 perc, és ha sok HTTP hívás gyűlik össze, belefuthatsz.
   * Ha a **`cargo.tips` már amúgy is fut egy állandó .NET 8 App Service / Container / VPS-en**, akkor külön Azure Function erőforrás helyett **sokkal jobb és olcsóbb közvetlenül a `cargo.tips` alkalmazáson belül `IHostedService` (`PeriodicTimer` + `System.Threading.Channels`) háttérfolyamatként** futtatni ugyanezt a 4 modult (0 Cold Start, 0 timeout korlát, 0 extra Azure számla!).
2. **`[Singleton]` zárolás kötelező a Timer-ekre:**
   * A GLABs lekérdező ciklus egyszerre mindig csak **1 példányban** futhat (különben kétszer küldené el ugyanazt az `SHPMNT06` IDoc-ot az SAP-nak, vagy kétszer generálná le a Csomagkísérő PDF-et).
3. **`dbo.JSONText` munkatábla konkurenciája:**
   * Jelenleg a JSON-építő eljárások egy közös `dbo.JSONText` táblába írnak `TransferID` kulccsal (`DELETE FROM JSONText WHERE TransferID = @TransferID`). Ez biztonságos párhuzamos szálak mellett is, mert minden hívás saját `SCOPE_IDENTITY()` `@TransferID`-t kap, de `TransportNo` szinten érdemes megtartani a soros feldolgozást (`SessionId = TransportNo` vagy `sp_getapplock`).
