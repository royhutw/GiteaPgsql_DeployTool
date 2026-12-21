<#
.SYNOPSIS
    Windows Server 2022 快速部署 Gitea + PostgreSQL（整合腳本）
.DESCRIPTION
    1. 設定 ExecutionPolicy 並安裝 Chocolatey（若尚未安裝）
    2. 安裝 Git for Windows 與 PostgreSQL（資料目錄指定至 $PgDataDir）
    3. 建立 Gitea 資料庫與帳號
    4. 下載 Gitea Windows 二進位檔、設定資料與設定檔至 $GiteaRoot，並註冊 Windows 服務
#>

#Requires -RunAsAdministrator

# ==================== 可自訂參數區 ====================
$GiteaRoot   = 'D:\gitea'                   # Gitea 執行檔、設定與資料根目錄
$PgDataDir   = 'D:\pgsqldb'                 # PostgreSQL 資料庫檔案目錄
$PgAdminPass = 'P@ssw0rd'                   # PostgreSQL postgres 超級管理員密碼
$GiteaDbPass = 'P@ssw0rd'                   # Gitea 資料庫帳號密碼
$GiteaPort   = 3000                         # Gitea HTTP 監聽埠
$StartAfterInit = $false                    # $true: 跳過手動初始化直接註冊並啟動服務；$false: 先前景初始化再註冊服務
# ========================================================

$ErrorActionPreference = 'Stop'

function Refresh-EnvPath {
    $env:Path = [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                [System.Environment]::GetEnvironmentVariable('Path', 'User')
}

# 1. ExecutionPolicy & Chocolatey 安裝
Write-Host '[1/6] 設定 ExecutionPolicy 與安裝 Chocolatey...' -ForegroundColor Cyan
Set-ExecutionPolicy Bypass -Scope Process -Force
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072

if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
    iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
    Refresh-EnvPath
}

# 2. 安裝 Git for Windows 與 PostgreSQL（嘗試指定 datadir）
Write-Host '[2/6] 安裝 Git for Windows 與 PostgreSQL...' -ForegroundColor Cyan
choco install git -y

New-Item -ItemType Directory -Force -Path $PgDataDir | Out-Null

choco install postgresql -y `
    --params "/Password:$PgAdminPass" `
    --params-global `
    --install-arguments "--datadir `"$PgDataDir`""

Refresh-EnvPath
$pgBin = Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin' -ErrorAction SilentlyContinue |
    Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName

if (-not $pgBin) {
    throw '找不到 PostgreSQL bin 目錄，請確認安裝是否成功。'
}
if ($env:Path -notlike "*$pgBin*") {
    $env:Path += ";$pgBin"
}

# 3. 若 Chocolatey 未套用自訂 $PgDataDir，改用 initdb 初始化並重導服務
Write-Host '[3/6] 確認 PostgreSQL 資料目錄...' -ForegroundColor Cyan
if (-not (Test-Path (Join-Path $PgDataDir 'PG_VERSION'))) {
    $pgSvc = Get-Service -Name 'postgresql*' | Select-Object -First 1
    if ($pgSvc -and $pgSvc.Status -eq 'Running') {
        Stop-Service -Name $pgSvc.Name -Force
    }

    # 賦予常見服務帳號目錄權限（若你的服務跑特定帳號，請一併加入）
    icacls $PgDataDir /grant 'NT AUTHORITY\Network Service:(OI)(CI)F' /T | Out-Null
    icacls $PgDataDir /grant 'Users:(OI)(CI)R' /T | Out-Null

    $passFile = Join-Path $env:TEMP 'pg_pw.txt'
    $PgAdminPass | Out-File -FilePath $passFile -Encoding ascii -NoNewline
    try {
        & "$pgBin\initdb.exe" -D $PgDataDir -U postgres --encoding=UTF8 --locale=C --auth=scram-sha-256 --pwfile=$passFile
    }
    finally {
        Remove-Item $passFile -Force -ErrorAction SilentlyContinue
    }

    if ($pgSvc) {
        $binPath = "`"$pgBin\pg_ctl.exe`" runservice -N `"$($pgSvc.Name)`" -D `"$PgDataDir`" -w"
        sc.exe config $pgSvc.Name binPath= $binPath | Out-Null
        Start-Service -Name $pgSvc.Name
    }
}

# 等待 PostgreSQL 準備就緒
for ($i = 0; $i -lt 30; $i++) {
    & "$pgBin\pg_isready.exe" -h 127.0.0.1 -p 5432 | Out-Null
    if ($LASTEXITCODE -eq 0) { break }
    Start-Sleep -Seconds 1
}

# 4. 建立 Gitea 專用角色與資料庫
Write-Host '[4/6] 建立 Gitea 資料庫與角色...' -ForegroundColor Cyan
$env:PGPASSWORD = $PgAdminPass
$createSql = @"
DO `$`$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'gitea') THEN
        CREATE ROLE gitea WITH LOGIN PASSWORD '$GiteaDbPass';
    END IF;
END
`$ `$;
SELECT 'CREATE DATABASE gitea OWNER gitea ENCODING ''UTF8'' LC_COLLATE ''C'' LC_CTYPE ''C'' TEMPLATE template0'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'gitea')\gexec
"@
# 改用較相容的單純 SQL 敘述避免巢狀引號問題
$createSql = @"
CREATE ROLE gitea WITH LOGIN PASSWORD '$GiteaDbPass';
CREATE DATABASE gitea OWNER gitea ENCODING 'UTF8' LC_COLLATE 'C' LC_CTYPE 'C' TEMPLATE template0;
"@
$createSql | & "$pgBin\psql.exe" -h 127.0.0.1 -U postgres -d postgres

# 5. 建立 Gitea 目錄、下載執行檔與寫入初始 app.ini
Write-Host '[5/6] 部署 Gitea 至 ' $GiteaRoot '...' -ForegroundColor Cyan
$giteaExe  = Join-Path $GiteaRoot 'gitea.exe'
$confDir   = Join-Path $GiteaRoot 'custom\conf'
$iniPath   = Join-Path $confDir 'app.ini'
$repoDir   = (Join-Path $GiteaRoot 'repositories') -replace '\\', '/'
$dataDir   = (Join-Path $GiteaRoot 'data') -replace '\\', '/'
$logDir    = (Join-Path $GiteaRoot 'log') -replace '\\', '/'

New-Item -ItemType Directory -Force -Path $confDir, (Join-Path $GiteaRoot 'data'), (Join-Path $GiteaRoot 'repositories'), (Join-Path $GiteaRoot 'log') | Out-Null

$rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/go-gitea/gitea/releases/latest'
$asset = $rel.assets | Where-Object { $_.name -match '^gitea-.*-windows-amd64\.exe$' } | Select-Object -First 1
if (-not $asset) {
    throw '無法從 GitHub Releases 取得 Gitea Windows 執行檔。'
}
Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $giteaExe

if (-not (Test-Path $iniPath)) {
    $iniTemplate = @"
APP_NAME = Gitea: Git with a cup of tea
RUN_MODE = prod
WORK_PATH = $($GiteaRoot -replace '\\', '/')

[server]
APP_DATA_PATH = $dataDir
HTTP_PORT = $GiteaPort

[database]
DB_TYPE = postgres
HOST = 127.0.0.1:5432
NAME = gitea
USER = gitea
PASSWD = $GiteaDbPass
SSL_MODE = disable

[repository]
ROOT = $repoDir

[picture]
AVATAR_UPLOAD_PATH = $dataDir/avatars
REPOSITORY_AVATAR_UPLOAD_PATH = $dataDir/repo-avatars

[attachment]
PATH = $dataDir/attachments

[lfs]
PATH = $dataDir/lfs

[log]
MODE = file
LEVEL = info
ROOT_PATH = $logDir
"@
    $iniTemplate | Out-File -FilePath $iniPath -Encoding utf8
}

# 設定系統環境變數（新開工作階段生效）
setx /M GITEA_WORK_DIR $GiteaRoot | Out-Null
setx /M GITEA_CUSTOM (Join-Path $GiteaRoot 'custom') | Out-Null

# 開啟防火牆埠
$ruleName = "Gitea Web ($GiteaPort)"
if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort $GiteaPort -Action Allow | Out-Null
}

# 6. 註冊 Windows 服務
Write-Host '[6/6] 註冊 Gitea Windows 服務...' -ForegroundColor Cyan
$existingSvc = Get-Service -Name 'gitea' -ErrorAction SilentlyContinue
if ($existingSvc) {
    if ($existingSvc.Status -eq 'Running') { Stop-Service -Name 'gitea' -Force }
    sc.exe delete gitea | Out-Null
    Start-Sleep -Seconds 2
}

$binPath = "`"$giteaExe`" web --config `"$iniPath`""
sc.exe create gitea start= auto binPath= $binPath | Out-Null

if ($StartAfterInit) {
    Start-Service -Name 'gitea'
    sc.exe query gitea
} else {
    Write-Host "安裝完成。請先執行以下指令完成首次初始化（或於瀏覽器開啟 http://<伺服器IP>:$GiteaPort），完成後再 sc.exe start gitea：" -ForegroundColor Yellow
    Write-Host "& `"$giteaExe`" web --config `"$iniPath`"" -ForegroundColor White
}