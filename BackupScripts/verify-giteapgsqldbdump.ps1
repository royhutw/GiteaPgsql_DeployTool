$LatestBackup = Get-ChildItem 'D:\GiteaBackup' -Directory |
    Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}$' } |
    Sort-Object Name -Descending |
    Select-Object -First 1

$DumpFile   = Get-ChildItem (Join-Path $LatestBackup.FullName 'gitea_db_*.dump') | Select-Object -First 1 -ExpandProperty FullName
$FilesDir   = Join-Path $LatestBackup.FullName 'gitea_files'
$PgBin      = Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin' | Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
$PgPassFile = 'D:\BackupScripts\pgpass.conf'

Write-Host "使用備份目錄: $($LatestBackup.FullName)"
Write-Host "Dump 檔案: $DumpFile"

# 列出 TOC 驗證 dump 結構是否可讀（不實際寫入）
& "$PgBin\pg_restore.exe" -l $DumpFile | Select-Object -First 20