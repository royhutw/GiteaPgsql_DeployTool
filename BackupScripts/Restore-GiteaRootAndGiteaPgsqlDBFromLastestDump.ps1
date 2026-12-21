$LatestBackup = Get-ChildItem 'D:\GiteaBackup' -Directory |
    Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}$' } |
    Sort-Object Name -Descending |
    Select-Object -First 1

$DumpFile   = Get-ChildItem (Join-Path $LatestBackup.FullName 'gitea_db_*.dump') | Select-Object -First 1 -ExpandProperty FullName
$FilesDir   = Join-Path $LatestBackup.FullName 'gitea_files'
$PgBin      = Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin' | Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
$PgPassFile = 'D:\BackupScripts\pgpass.conf'

Stop-Service -Name 'gitea' -ErrorAction SilentlyContinue

$env:PGPASSFILE = $PgPassFile

# 方式 A：原地覆蓋還原（保留既有 gitea 資料庫與連線設定）
& "$PgBin\pg_restore.exe" -h 127.0.0.1 -p 5432 -U gitea -d gitea `
    --clean --if-exists --no-owner --no-privileges -v $DumpFile

# 方式 B：完全重建資料庫（若方式 A 因殘留物件或 Schema 衝突失敗再改用此段）
# $env:PGPASSWORD = '<你的 postgres 密碼>'
# & "$PgBin\dropdb.exe" -h 127.0.0.1 -p 5432 -U postgres --if-exists gitea
# & "$PgBin\createdb.exe" -h 127.0.0.1 -p 5432 -U postgres -O gitea -E UTF8 --locale=C --template=template0 gitea
# Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
# & "$PgBin\pg_restore.exe" -h 127.0.0.1 -p 5432 -U gitea -d gitea --no-owner --no-privileges -v $DumpFile

$GiteaRoot = 'D:\gitea'

foreach ($name in @('repositories', 'data', 'custom')) {
    $src = Join-Path $FilesDir $name
    $dst = Join-Path $GiteaRoot $name
    if (Test-Path $src) {
        robocopy $src $dst /MIR /R:2 /W:5 /NFL /NDL /NP
        if ($LASTEXITCODE -ge 8) {
            throw "還原 $name 失敗（robocopy exit code: $LASTEXITCODE）"
        }
    }
}
Start-Service -Name 'postgresql-x64-19' -ErrorAction SilentlyContinue
Start-Service -Name 'gitea'

Get-Service 'postgresql-x64-19', 'gitea' | Select-Object Name, Status

# 確認資料庫仍在 D:\pgsqldb 且資料表完整
$env:PGPASSFILE = $PgPassFile
& "$PgBin\psql.exe" -h 127.0.0.1 -p 5432 -U gitea -d gitea -c "SELECT count(*) AS repo_count FROM repository;"
Remove-Item Env:PGPASSFILE -ErrorAction SilentlyContinue