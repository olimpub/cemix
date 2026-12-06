$ErrorActionPreference = 'Stop'

$ServiceName = 'CemixPdfService'
$AppDir      = Split-Path -Parent $MyInvocation.MyCommand.Definition
$IndexJs     = Join-Path $AppDir 'index.js'
$LogsDir     = Join-Path $AppDir 'logs'

Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host " Cemix Packing List PDF Service Installer ($ServiceName)" -ForegroundColor Cyan
Write-Host "==================================================================" -ForegroundColor Cyan

# Check Administrator privileges
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "[ERROR] Please run install_service.bat as Administrator (Futtatas rendszergazdakent)!" -ForegroundColor Red
    exit 1
}

# 1. Discover node.exe (PATH -> standard folders -> existing NSSM services in Registry)
$NodeExe = $null
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if ($nodeCmd) { $NodeExe = $nodeCmd.Source }

if (-not $NodeExe) {
    foreach ($candidate in @(
        'C:\Program Files\nodejs\node.exe',
        'C:\Program Files (x86)\nodejs\node.exe'
    )) {
        if (Test-Path $candidate) { $NodeExe = $candidate; break }
    }
}

# 2. Discover nssm.exe (PATH -> common folders -> existing NSSM services in Registry)
$NssmExe = $null
$nssmCmd = Get-Command nssm -ErrorAction SilentlyContinue
if ($nssmCmd) { $NssmExe = $nssmCmd.Source }

$svcKeys = Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue
foreach ($svc in $svcKeys) {
    try {
        $img = (Get-ItemProperty -Path $svc.PSPath -Name ImagePath -ErrorAction SilentlyContinue).ImagePath
        if ($img -and $img -match '(?i)nssm\.exe') {
            $cleanImg = $img.Trim('"')
            if ($img -match '^"([^"]+nssm\.exe)"') { $cleanImg = $Matches[1] }
            elseif ($img -match '^([^\s]+nssm\.exe)') { $cleanImg = $Matches[1] }
            if ((-not $NssmExe) -and (Test-Path $cleanImg)) {
                $NssmExe = $cleanImg
            }
            $paramPath = Join-Path $svc.PSPath 'Parameters'
            if ((-not $NodeExe) -and (Test-Path $paramPath)) {
                $appVal = (Get-ItemProperty -Path $paramPath -Name Application -ErrorAction SilentlyContinue).Application
                if ($appVal -and $appVal -match '(?i)node\.exe' -and (Test-Path $appVal)) {
                    $NodeExe = $appVal
                }
            }
        }
    } catch {}
}

if (-not $NssmExe) {
    foreach ($candidate in @(
        'C:\nssm\nssm.exe',
        'C:\nssm\win64\nssm.exe',
        'C:\Tools\nssm.exe',
        'C:\Windows\System32\nssm.exe'
    )) {
        if (Test-Path $candidate) { $NssmExe = $candidate; break }
    }
}

if (-not $NodeExe -or -not (Test-Path $NodeExe)) {
    Write-Host "[ERROR] Could not locate node.exe automatically!" -ForegroundColor Red
    exit 1
}

if (-not $NssmExe -or -not (Test-Path $NssmExe)) {
    Write-Host "[ERROR] Could not locate nssm.exe automatically!" -ForegroundColor Red
    exit 1
}

Write-Host "  Node.exe : $NodeExe" -ForegroundColor Green
Write-Host "  NSSM.exe : $NssmExe" -ForegroundColor Green
Write-Host "  AppDir   : $AppDir" -ForegroundColor Green

if (-not (Test-Path $LogsDir)) {
    New-Item -ItemType Directory -Path $LogsDir | Out-Null
}

# Remove previous CemixPdfService registration if present (never touches existing SAP XML services)
$existingSvc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($existingSvc) {
    Write-Host "Stopping and updating existing $ServiceName..." -ForegroundColor Yellow
    & $NssmExe stop $ServiceName 2>$null | Out-Null
    Start-Sleep -Seconds 1
    & $NssmExe remove $ServiceName confirm 2>$null | Out-Null
    Start-Sleep -Seconds 1
}

Write-Host "Registering NSSM service $ServiceName on 127.0.0.1:3002..." -ForegroundColor Cyan
& $NssmExe install $ServiceName $NodeExe "`"$IndexJs`""
& $NssmExe set $ServiceName AppDirectory $AppDir
& $NssmExe set $ServiceName AppEnvironmentExtra "PORT=3002" "HOST=127.0.0.1"
& $NssmExe set $ServiceName DisplayName "Cemix Packing List PDF Generator (127.0.0.1:3002)"
& $NssmExe set $ServiceName Description "Local A4 Packing List PDF generator (HU/EN) for Cemix S/4HANA Middleware"
& $NssmExe set $ServiceName Start SERVICE_AUTO_START
& $NssmExe set $ServiceName AppStdout (Join-Path $LogsDir 'nssm_stdout.log')
& $NssmExe set $ServiceName AppStderr (Join-Path $LogsDir 'nssm_stderr.log')

Write-Host "Starting $ServiceName..." -ForegroundColor Cyan
& $NssmExe start $ServiceName
Start-Sleep -Seconds 2

# Verify /health and test real Base64 PDF generation
$health = Invoke-RestMethod -Uri 'http://127.0.0.1:3002/health' -Method Get -TimeoutSec 5
Write-Host "  Health check: status=$($health.status), port=$($health.port)" -ForegroundColor Green

$smokeBody = '{"template":{"id":"HU","data":{"title":"CSOMAGKISERO TESZT","deliveryNo":"TEST-001","transportNo":"TR-001","issueDate":"2026.11.29","buyerName":"Teszt Vevo","consigneeName":"Teszt Lerako","totalPalletDisplay":"1 db","fullPalletDisplay":"1 db","mixedPalletDisplay":"0 db","totalDeliveryWeightDisplay":"1200 KG","hasFullPallets":true,"hasMixedPallets":false,"fullPalletItems":[{"lineNo":1,"itemCode":"TEST01","itemName":"Teszt Termek","palletCountDisplay":"1 raklap","qtyDisplay":"48 db","weightDisplay":"1200 KG"}],"pallets":[]}}}'
$pdfResp = Invoke-RestMethod -Uri 'http://127.0.0.1:3002/pdf/generate' -Method Post -ContentType 'application/json; charset=utf-8' -Body $smokeBody -TimeoutSec 10
if ($pdfResp.response -and $pdfResp.response.Length -gt 500) {
    Write-Host "[SUCCESS] CemixPdfService is LIVE and verified! Generated test PDF ($($pdfResp.meta.bytes) bytes in $($pdfResp.meta.elapsedMs) ms)." -ForegroundColor Green
} else {
    Write-Host "[ERROR] Smoke test returned unexpected payload!" -ForegroundColor Red
    exit 1
}
