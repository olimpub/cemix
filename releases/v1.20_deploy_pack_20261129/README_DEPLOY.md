# Cemix S/4HANA Middleware `v1.20` — Telepítési Csomag (`HU-VP-MID01`)

Ez a csomag mindent tartalmaz (előtelepített `node_modules`-szal együtt, internetkapcsolat és Docker nélkül), ami a jelenlegi `HU-VP-MID01` szerverre szükséges.

## A csomag tartalma
1. `1_cemixware_pdf\` — Lokális Csomagkísérő PDF generátor szolgáltatás (`127.0.0.1:3002`, NSSM Windows Service).
2. `2A_SANDBOX_Middleware_prod_update_and_activate.sql` — Sandbox (`[Middleware_prod]`) frissítő + PDF aktiváló SQL script.
3. `2B_LIVE_Middleware_dev_deploy_v1.20_full.sql` — Éles (`[Middleware_dev]`) teljes `v1.20` telepítő + PDF aktiváló SQL script.

---

## LÉPÉS 1 — PDF szolgáltatás felmásolása és elindítása (1x kell a szerveren!)

> **Fontos:** Ez a lépés **NEM nyúl hozzá** és **NEM indítja újra** a meglévő éles SAP XML szolgáltatásokat (`:3000` / `:3001`) és az Nginx-et (`:80`) sem! Egy teljesen különálló `CemixPdfService` szolgáltatást hoz létre a `127.0.0.1:3002` porton, ami egyszerre szolgálja ki a Sandboxot és az Élest is.

1. Másold fel az `1_cemixware_pdf` mappa tartalmát a `HU-VP-MID01` szerverre a meglévő `cemixware\application\` alá, pl.:
   `C:\cemixware\application\pdf\` *(vagy ahová a `cemixware` ki van téve a szerveren)*.
2. Kattints jobb gombbal az `install_service.bat` fájlra -> **Futtatás rendszergazdaként (`Run as administrator`)**.
   - A script automatikusan megkeresi a szerveren lévő `node.exe`-t és `nssm.exe`-t,
   - Beregisztrálja és elindítja a `CemixPdfService` Windows szolgáltatást (`SERVICE_AUTO_START`),
   - Lefuttat egy élő teszt PDF generálást, és kiírja zölddel: `[SUCCESS] CemixPdfService is LIVE and verified!`.

---

## LÉPÉS 2A — Sandbox (`[Middleware_prod]`) frissítése és tesztelése

1. Nyisd meg SSMS-ben a `HU-VP-MID01` szerveren a `2A_SANDBOX_Middleware_prod_update_and_activate.sql` fájlt.
2. Nyomj **Execute (`F5`)** gombot.
   - Ez frissíti a Sandboxon az `spSyncStationPickingLocationsS4` (`v1.03`) és `spGeneratePackingListS4` (`v1.02`) eljárásokat, hozzáadja a `TemplateID_EN` mezőt, és bekapcsolja a `tblPdfApiParams`-ban a `http://127.0.0.1:3002/pdf/generate` végpontot (`ActiveFlg = 1`).
3. **Tesztelés Sandboxban (`https://sandbox-cemix.glabs.me/`):**
   - Amikor Roni átállítja a DS4 (Test SAP) végpontot `http://glabs:80/api/xml`-re és küld teszt kimenő fuvart (vagy megraksz egy kimenő állomást `Status = 4`-re a Sandbox GLABs-ban), a `Middleware Core Prod` job 20-as lépése automatikusan legenerálja és feltölti a `PL_<DeliveryNo>` PDF-et a GLABs-ba (`HU` vagy külföldi partnernél `EN` nyelven)!

---

## LÉPÉS 2B — Éles (`[Middleware_dev]`) `v1.20` telepítése (sikeres Sandbox teszt után)

1. Készíts egy biztonsági mentést (Backup) a `[Middleware_dev]` adatbázisról.
2. Nyisd meg SSMS-ben a `2B_LIVE_Middleware_dev_deploy_v1.20_full.sql` fájlt, és futtasd le (**Execute / `F5`**).
   - Felrakja mind a 3 `v1.20` fejlesztést (Csomagkísérő PDF generálás, Gyárközi lerakó `#01 - <Cikkszám>` raklap-láthatóság, Belső/Külső időpontfoglalási statisztika + súlyjavítások), frissíti a `Middleware Core Dev` SQL Agent job lépéseit, és aktiválja a lokális PDF szolgáltatást (`ActiveFlg = 1`).
