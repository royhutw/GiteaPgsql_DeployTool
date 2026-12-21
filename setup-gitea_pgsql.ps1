<#
.SYNOPSIS
    Windows Server 2022 快速部署 Gitea + PostgreSQL（安裝後搬移資料目錄版）
.DESCRIPTION
    PostgreSQL 先以預設路徑安裝，再停止服務、複製資料、修改服務指向 $PgDataDir，
    驗證成功後將舊目錄改名保留。
#>

#Requires -RunAsAdministrator

# ==================== 可自訂參數區 ====================
$GiteaRoot   = 'D:\gitea'
$PgDataDir   = 'D:\pgsqldb'
$PgVersion   = '18'                         # 固定主版號，避免日後跳版
$PgAdminPass = 'P@ssw0rd'                   # 正式環境請務必更換
$GiteaDbPass = 'P@ssw0rd'                   # 正式環境請務必更換
$GiteaPort   = 3000
$StartAfterInit = $false
# ========================================================

$ErrorActionPreference = 'Stop'

function Refresh-EnvPath {
    $env:Path = [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                [System.Environment]::GetEnvironmentVariable('Path', 'User')
}

function Assert-ExitCode([string]$What, [int[]]$Ok = @(0)) {
    if ($Ok -notcontains $LASTEXITCODE) { throw "$What 失敗，ExitCode = $LASTEXITCODE" }
}

# 1. Chocolatey
Write-Host '[1/6] 安裝 Chocolatey...' -ForegroundColor Cyan
Set-ExecutionPolicy Bypass -Scope Process -Force
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072

if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
    iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
    Refresh-EnvPath
}

# 2. Git 與 PostgreSQL（預設路徑安裝）
Write-Host '[2/6] 安裝 Git 與 PostgreSQL...' -ForegroundColor Cyan
choco install git -y
Assert-ExitCode '安裝 Git' @(0, 3010)

choco install "postgresql$PgVersion" -y --params "/Password:$PgAdminPass"
Assert-ExitCode '安裝 PostgreSQL' @(0, 3010)
Refresh-EnvPath

$pgBin = "C:\Program Files\PostgreSQL\$PgVersion\bin"
if (-not (Test-Path "$pgBin\psql.exe")) { throw "找不到 $pgBin" }

# 3. 搬移資料目錄
Write-Host '[3/6] 搬移 PostgreSQL 資料目錄...' -ForegroundColor Cyan
$svcName = "postgresql-x64-$PgVersion"
$svcKey  = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName"
$oldImagePath = (Get-ItemProperty $svcKey).ImagePath

if ($oldImagePath -notmatch '-D\s+"([^"]+)"') { throw "無法從服務設定解析資料目錄: $oldImagePath" }
$oldDataDir = $Matches[1].Replace('/', '\').TrimEnd('\')
$newDataDir = $PgDataDir.TrimEnd('\')

if ($oldDataDir -ine $newDataDir) {
    if ((Test-Path $newDataDir) -and (Get-ChildItem $newDataDir -Force | Select-Object -First 1)) {
        throw "$newDataDir 不是空目錄，為避免覆蓋資料已中止。"
    }

    Stop-Service -Name $svcName -Force
    (Get-Service $svcName).WaitForStatus('Stopped', '00:01:00')

    robocopy $oldDataDir $newDataDir /E /COPY:DAT /DCOPY:DAT /R:2 /W:2 /NFL /NDL /NP
    if ($LASTEXITCODE -ge 8) { throw "robocopy 失敗，ExitCode = $LASTEXITCODE" }

    # 僅允許 SYSTEM、Administrators、Network Service 存取（使用 SID，不受系統語系影響）
    icacls $newDataDir /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-20:(OI)(CI)F' | Out-Null
    Assert-ExitCode '設定目錄權限'

    $newImagePath = $oldImagePath -replace '-D\s+"[^"]+"', "-D `"$newDataDir`""
    Set-ItemProperty $svcKey -Name ImagePath -Value $newImagePath

    try {
        Start-Service -Name $svcName
    }
    catch {
        Set-ItemProperty $svcKey -Name ImagePath -Value $oldImagePath
        Start-Service -Name $svcName
        throw "以新目錄啟動失敗，已還原為 $oldDataDir 。原因: $_"
    }

    # 同步 EDB 安裝程式的登錄資訊（供日後升級或解除安裝使用）
    foreach ($key in "HKLM:\SOFTWARE\PostgreSQL\Installations\$svcName",
                     "HKLM:\SOFTWARE\PostgreSQL\Services\$svcName") {
        if (Test-Path $key) { Set-ItemProperty $key -Name 'Data Directory' -Value $newDataDir }
    }
}

# 等待就緒並驗證實際資料目錄
for ($i = 0; $i -lt 30; $i++) {
    & "$pgBin\pg_isready.exe" -h 127.0.0.1 -p 5432 | Out-Null
    if ($LASTEXITCODE -eq 0) { break }
    Start-Sleep -Seconds 1
}
Assert-ExitCode 'PostgreSQL 啟動'

$env:PGPASSWORD = $PgAdminPass
$psql = "$pgBin\psql.exe"
$psqlArgs = '-h', '127.0.0.1', '-U', 'postgres', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1'

$actual = & $psql @psqlArgs -tAc 'SHOW data_directory'
Assert-ExitCode '查詢資料目錄'
if ($actual.Replace('/', '\').TrimEnd('\') -ine $newDataDir) { throw "資料目錄仍為 $actual" }
Write-Host "資料目錄確認: $actual" -ForegroundColor Green

# 驗證通過後，舊目錄改名保留（確認穩定後可手動刪除）
if (($oldDataDir -ine $newDataDir) -and (Test-Path $oldDataDir)) {
    Rename-Item $oldDataDir ((Split-Path $oldDataDir -Leaf) + '.old-' + (Get-Date -Format 'yyyyMMddHHmmss'))
}

# 4. 建立 Gitea 角色與資料庫（可重複執行）
Write-Host '[4/6] 建立 Gitea 資料庫與角色...' -ForegroundColor Cyan
if (-not (& $psql @psqlArgs -tAc "SELECT 1 FROM pg_roles WHERE rolname='gitea'")) {
    "CREATE ROLE gitea WITH LOGIN PASSWORD '$GiteaDbPass';" | & $psql @psqlArgs
    Assert-ExitCode '建立角色'
}
if (-not (& $psql @psqlArgs -tAc "SELECT 1 FROM pg_database WHERE datname='gitea'")) {
    "CREATE DATABASE gitea OWNER gitea ENCODING 'UTF8' LC_COLLATE 'C' LC_CTYPE 'C' TEMPLATE template0;" | & $psql @psqlArgs
    Assert-ExitCode '建立資料庫'
}
Remove-Item Env:PGPASSWORD

# 5. 部署 Gitea
Write-Host "[5/6] 部署 Gitea 至 $GiteaRoot ..." -ForegroundColor Cyan
$giteaExe = Join-Path $GiteaRoot 'gitea.exe'
$confDir  = Join-Path $GiteaRoot 'custom\conf'
$iniPath  = Join-Path $confDir 'app.ini'
$rootFwd  = $GiteaRoot -replace '\\', '/'

New-Item -ItemType Directory -Force -Path $confDir, "$GiteaRoot\data", "$GiteaRoot\repositories", "$GiteaRoot\log" | Out-Null

# 重跑時需先停止服務，否則 gitea.exe 被鎖定無法覆蓋
$existingSvc = Get-Service -Name 'gitea' -ErrorAction SilentlyContinue
if ($existingSvc -and $existingSvc.Status -ne 'Stopped') { Stop-Service -Name 'gitea' -Force }

$rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/go-gitea/gitea/releases/latest'
$asset = $rel.assets | Where-Object { $_.name -match '^gitea-[\d\.]+-windows-4\.0-amd64\.exe$' } | Select-Object -First 1
if (-not $asset) { throw '無法從 GitHub Releases 取得 Gitea Windows 執行檔。' }
$ProgressPreference = 'SilentlyContinue'    # 大幅加快 PowerShell 5.1 下載速度
Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $giteaExe -UseBasicParsing

if (-not (Test-Path $iniPath)) {
    @"
APP_NAME = Gitea: Git with a cup of tea
RUN_MODE = prod
WORK_PATH = $rootFwd

[server]
APP_DATA_PATH = $rootFwd/data
HTTP_PORT = $GiteaPort

[database]
DB_TYPE = postgres
HOST = 127.0.0.1:5432
NAME = gitea
USER = gitea
PASSWD = $GiteaDbPass
SSL_MODE = disable

[repository]
ROOT = $rootFwd/repositories

[picture]
AVATAR_UPLOAD_PATH = $rootFwd/data/avatars
REPOSITORY_AVATAR_UPLOAD_PATH = $rootFwd/data/repo-avatars

[attachment]
PATH = $rootFwd/data/attachments

[lfs]
PATH = $rootFwd/data/lfs

[log]
MODE = file
LEVEL = info
ROOT_PATH = $rootFwd/log
"@ | Out-File -FilePath $iniPath -Encoding utf8
}

setx /M GITEA_WORK_DIR $GiteaRoot | Out-Null
setx /M GITEA_CUSTOM (Join-Path $GiteaRoot 'custom') | Out-Null

$ruleName = "Gitea Web ($GiteaPort)"
if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort $GiteaPort -Action Allow | Out-Null
}

# 6. 註冊服務
Write-Host '[6/6] 註冊 Gitea Windows 服務...' -ForegroundColor Cyan
if ($existingSvc) {
    sc.exe delete gitea | Out-Null
    Start-Sleep -Seconds 2
}
New-Service -Name 'gitea' -StartupType Automatic -DependsOn $svcName `
    -BinaryPathName "`"$giteaExe`" web --config `"$iniPath`"" | Out-Null

if ($StartAfterInit) {
    Start-Service -Name 'gitea'
    sc.exe query gitea
} else {
    Write-Host "安裝完成。請執行下列指令，再開啟 http://<伺服器IP>:$GiteaPort 完成初始化；之後按 Ctrl+C 並執行 sc.exe start gitea" -ForegroundColor Yellow
    Write-Host "& `"$giteaExe`" web --config `"$iniPath`"" -ForegroundColor White
}