<#
.SYNOPSIS
    自動備份 Gitea (D:\gitea) 與 PostgreSQL (pg_dump via PGPASSFILE)，並保留指定天數（預設 14 天）
#>

#Requires -RunAsAdministrator

# ==================== 可自訂參數區 ====================
$GiteaRoot      = 'D:\gitea'
$BackupRoot     = 'D:\GiteaBackup'
$RetentionDays  = 14

$PgHost         = '127.0.0.1'
$PgPort         = 5432
$PgDbName       = 'gitea'
$PgUser         = 'gitea'
$PgPassFile     = 'D:\BackupScripts\pgpass.conf'
# ========================================================

$ErrorActionPreference = 'Stop'

$timestamp      = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
$runDir         = Join-Path $BackupRoot $timestamp
$logPath        = Join-Path $BackupRoot 'backup.log'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $line | Tee-Object -FilePath $logPath -Append
}

New-Item -ItemType Directory -Force -Path $runDir, $BackupRoot | Out-Null
Write-Log "=== 開始備份 Gitea & PostgreSQL -> $runDir ==="

try {
    # 1. 檢查 PGPASSFILE 與定位 pg_dump.exe
    if (-not (Test-Path -LiteralPath $PgPassFile)) {
        throw "找不到 PGPASSFILE: $PgPassFile"
    }

    $pgDump = Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin\pg_dump.exe' -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending |
        Select-Object -First 1 -ExpandProperty FullName

    if (-not $pgDump) {
        throw '找不到 pg_dump.exe，請確認 PostgreSQL 安裝路徑。'
    }

    # 2. 匯出 PostgreSQL 資料庫（透過 PGPASSFILE 驗證，自訂壓縮格式 -Fc）
    $dumpFile = Join-Path $runDir "gitea_db_$timestamp.dump"
    $dumpLog  = Join-Path $runDir "pg_dump_$timestamp.log"
    Write-Log "執行 pg_dump（使用 PGPASSFILE=$PgPassFile）-> $dumpFile"

    $env:PGPASSFILE = $PgPassFile
    $pgArgs = @(
        '-h', $PgHost,
        '-p', $PgPort,
        '-U', $PgUser,
        '-Fc', '-b',
        '-f', $dumpFile,
        $PgDbName
    )

    $proc = Start-Process -FilePath $pgDump `
        -ArgumentList $pgArgs `
        -NoNewWindow -Wait -PassThru `
        -RedirectStandardError $dumpLog

    if ($proc.ExitCode -ne 0 -or -not (Test-Path $dumpFile) -or (Get-Item $dumpFile).Length -eq 0) {
        $tail = if (Test-Path $dumpLog) { (Get-Content $dumpLog -Tail 5) -join ' | ' } else { '無 log' }
        throw "pg_dump 失敗（exit code: $($proc.ExitCode)）。最後輸出: $tail"
    }

    Write-Log "PostgreSQL 備份完成，大小: $([math]::Round((Get-Item $dumpFile).Length / 1MB, 2)) MB"

    # 3. 備份 Gitea 檔案層（repositories、data、custom\conf）
    $giteaTarget = Join-Path $runDir 'gitea_files'
    New-Item -ItemType Directory -Force -Path $giteaTarget | Out-Null

    $foldersToCopy = @(
        @{ Src = Join-Path $GiteaRoot 'repositories'; Dst = Join-Path $giteaTarget 'repositories' },
        @{ Src = Join-Path $GiteaRoot 'data';         Dst = Join-Path $giteaTarget 'data' },
        @{ Src = Join-Path $GiteaRoot 'custom';       Dst = Join-Path $giteaTarget 'custom' }
    )

    foreach ($item in $foldersToCopy) {
        if (Test-Path $item.Src) {
            Write-Log "鏡像複製 $($item.Src) -> $($item.Dst)"
            $roboArgs = @(
                $item.Src, $item.Dst,
                '/MIR', '/R:2', '/W:5',
                '/NFL', '/NDL', '/NP',
                "/LOG+:$logPath"
            )

            # 針對 data 目錄排除易被鎖定或可重建的快取/暫存資料夾
            if ($item.Src -eq (Join-Path $GiteaRoot 'data')) {
                $roboArgs += @('/XD', 'sessions', 'cache', 'tmp', 'queues', 'indexers')
            }

            robocopy @roboArgs | Out-Null
            $rc = $LASTEXITCODE

            if ($rc -ge 16) {
                throw "robocopy 嚴重失敗（來源: $($item.Src)，exit code: $rc）。"
            }
            elseif (($rc -band 8) -ne 0) {
                Write-Log "robocopy 部分檔案因鎖定或權限略過（來源: $($item.Src)，exit code: $rc），請檢查 backup.log" 'WARN'
            }
            else {
                Write-Log "robocopy 完成（來源: $($item.Src)，exit code: $rc）"
            }
        }
        else {
            Write-Log "略過不存在的目錄: $($item.Src)" 'WARN'
        }
    }

    # 4. 清理超過保留天數的備份資料夾（只刪符合 yyyy-MM-dd_HH-mm-ss 格式的目錄）
    $cutoff = (Get-Date).AddDays(-$RetentionDays)
    $oldDirs = Get-ChildItem -Path $BackupRoot -Directory | Where-Object {
        $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}$' -and $_.CreationTime -lt $cutoff
    }

    foreach ($old in $oldDirs) {
        Write-Log "刪除逾期備份: $($old.FullName)"
        Remove-Item -Path $old.FullName -Recurse -Force
    }

    Write-Log "=== 備份成功完成（保留 $RetentionDays 天） ==="
}
catch {
    Write-Log "備份發生錯誤: $($_.Exception.Message)" 'ERROR'
    exit 1
}
finally {
    Remove-Item Env:PGPASSFILE -ErrorAction SilentlyContinue
    Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
}