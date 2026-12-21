# 安裝完成後，以系統管理員身分執行：將兩個服務改用專屬的虛擬服務帳戶
#Requires -RunAsAdministrator

$GiteaRoot = 'D:\gitea'
$PgDataDir = 'D:\pgsqldb'
$PgSvc     = 'postgresql-x64-19'
$ErrorActionPreference = 'Stop'

function Invoke-Checked([scriptblock]$Cmd) {
    & $Cmd | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "指令失敗 ($LASTEXITCODE): $Cmd" }
}

# S-1-5-18 = SYSTEM，S-1-5-32-544 = Administrators
$admins = '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F'

Stop-Service gitea -ErrorAction SilentlyContinue
Stop-Service $PgSvc -Force

# PostgreSQL
Invoke-Checked { sc.exe config $PgSvc obj= "NT SERVICE\$PgSvc" }
Invoke-Checked { icacls $PgDataDir /inheritance:r /grant:r $admins "NT SERVICE\${PgSvc}:(OI)(CI)F" }
Invoke-Checked { icacls $PgDataDir /remove:g '*S-1-5-20' /T }
Invoke-Checked { icacls $PgDataDir /grant "NT SERVICE\${PgSvc}:(OI)(CI)F" }
Start-Service $PgSvc

# Gitea：程式目錄唯讀，只有資料相關目錄可寫入
Invoke-Checked { sc.exe config gitea obj= "NT SERVICE\gitea" }
Invoke-Checked { icacls $GiteaRoot /inheritance:r /grant:r $admins "NT SERVICE\gitea:(OI)(CI)RX" }
foreach ($dir in 'custom', 'data', 'repositories', 'log') {
    Invoke-Checked { icacls "$GiteaRoot\$dir" /grant "NT SERVICE\gitea:(OI)(CI)M" }
}
Start-Service gitea

Get-CimInstance Win32_Service -Filter "Name='gitea' OR Name='$PgSvc'" |
    Format-Table Name, StartName, State