[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$InstallPath = "C:\gitea-runner",

    [Parameter(Mandatory = $true)]
    [string]$DownloadUrl = "https://dl.gitea.com/gitea-runner/6.2.1/gitea-runner-6.2.1-windows-amd64.exe",

    [string]$Sha256 = "2a733d13c892166fc1e339d6f23ef68ba09bc47dddc65795d53e1ff96ffba15e",

    [ValidateSet("LocalSystem", "User")]
    [string]$ServiceIdentity = "LocalSystem",

    [string]$ServiceUser = "", # 若ServiceIdentity = "User"則需提供，例如 ".\runner" 或 "RUNNER"

    [Parameter(Mandatory = $true)]
    [string]$GiteaUrl = "http://gitea",

    [int]$GiteaPort = 3000, # 0 表示使用 GiteaUrl 自帶的 port 或預設 80/443

    [Parameter(Mandatory = $true)]
    [string]$RunnerName = "runner01",

    [Parameter(Mandatory = $true)]
    [string]$RunnerLabels = "windows,self-hosted,dotnet-sdk,vb6",

    [Parameter(Mandatory = $true)]
    [string]$RunnerToken, # 從 Gitea 取得的 Runner 註冊 Token

    [string]$CacheDir = "C:\gitea-runner-cache\actcache",
    [string]$WorkdirParent = "C:\gitea-runner-cache\work",

    [string]$ServiceName = "gitea-runner",
    [switch]$ForceRegister,
    [switch]$SkipDownload
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# 1. 組合 Gitea Instance URL
$baseUrl = $GiteaUrl.TrimEnd("/")
if ($GiteaPort -gt 0 -and ($baseUrl -notmatch ":\d+$")) {
    $instanceUrl = "${baseUrl}:${GiteaPort}"
} else {
    $instanceUrl = $baseUrl
}

# 2. 建立必要目錄
$exePath = Join-Path $InstallPath "gitea-runner.exe"
$configPath = Join-Path $InstallPath "config.yaml"
$runnerFile = Join-Path $InstallPath ".runner"

@($InstallPath, $CacheDir, $WorkdirParent) | ForEach-Object {
    New-Item -ItemType Directory -Path $_ -Force | Out-Null
}

# 3. 下載與校驗
if (-not $SkipDownload) {
    $tmpExe = Join-Path $env:TEMP "gitea-runner.download.exe"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $DownloadUrl -OutFile $tmpExe -UseBasicParsing
    if ($Sha256) {
        $actualHash = (Get-FileHash -Path $tmpExe -Algorithm SHA256).Hash
        if ($actualHash -ne $Sha256.ToUpperInvariant()) {
            throw "SHA256 校驗失敗：預期 $Sha256，實際 $actualHash"
        }
    }
    Move-Item -Path $tmpExe -Destination $exePath -Force
}

# 4. 產生 config.yaml（若不存在）並更新 cache.dir / host.workdir_parent
if (-not (Test-Path $configPath)) {
    & $exePath config generate | Out-File -FilePath $configPath -Encoding utf8
}
Copy-Item $configPath "$configPath.bak.$(Get-Date -Format 'yyyyMMddHHmmss')" -Force

$cacheYaml = ($CacheDir -replace "\\", "/")
$workYaml  = ($WorkdirParent -replace "\\", "/")
$content   = Get-Content -Path $configPath -Raw

if ($content -match "(?m)^cache:\s*$") {
    $content = [regex]::Replace($content, "(?ms)(^cache:\s*\r?\n)(.*?)(\r?\n\S|\z)", {
        param($m)
        $body = $m.Groups[2].Value
        if ($body -match "(?m)^\s*dir:") {
            $body = [regex]::Replace($body, "(?m)^(\s*dir:\s*).*$", "`$1`"$cacheYaml`"")
        } else {
            $body = "  dir: `"$cacheYaml`"`r`n" + $body
        }
        $m.Groups[1].Value + $body + $m.Groups[3].Value
    }, 1)
} else {
    $content += "`r`ncache:`r`n  enabled: true`r`n  dir: `"$cacheYaml`"`r`n"
}

if ($content -match "(?m)^host:\s*$") {
    $content = [regex]::Replace($content, "(?ms)(^host:\s*\r?\n)(.*?)(\r?\n\S|\z)", {
        param($m)
        $body = $m.Groups[2].Value
        if ($body -match "(?m)^\s*workdir_parent:") {
            $body = [regex]::Replace($body, "(?m)^(\s*workdir_parent:\s*).*$", "`$1`"$workYaml`"")
        } else {
            $body = "  workdir_parent: `"$workYaml`"`r`n" + $body
        }
        $m.Groups[1].Value + $body + $m.Groups[3].Value
    }, 1)
} else {
    $content += "`r`nhost:`r`n  workdir_parent: `"$workYaml`"`r`n"
}
Set-Content -Path $configPath -Value $content -Encoding utf8

# 5. 處理服務身分與 ACL
$credential = $null
if ($ServiceIdentity -eq "User") {
    if ([string]::IsNullOrWhiteSpace($ServiceUser)) {
        throw "ServiceIdentity 為 User 時，必須提供 -ServiceUser（請先於本機建立帳號與密碼，並確認具 SeServiceLogonRight）。"
    }
    Write-Warning "請確認本機帳號 '$ServiceUser' 已建立、密碼未過期，且具備「以服務方式登入」權限。"
    $credential = Get-Credential -UserName $ServiceUser -Message "請輸入 $ServiceUser 的密碼"

    $acctForAcl = if ($ServiceUser -match "^[.\\]\\(.+)$") { $Matches[1] } else { $ServiceUser }
    @($InstallPath, $CacheDir, $WorkdirParent) | ForEach-Object {
        & icacls $_ /grant "${acctForAcl}:(OI)(CI)M" /T | Out-Null
    }
}

# 6. 註冊 Runner（避免重複覆蓋）
if (-not (Test-Path $runnerFile) -or $ForceRegister) {
    Push-Location $InstallPath
    try {
        & $exePath register --no-interactive `
            --instance $instanceUrl `
            --token $RunnerToken `
            --name $RunnerName `
            --labels $RunnerLabels
    } finally {
        Pop-Location
    }
}

# 7. 建立/更新 Windows 服務（透過 cmd.exe 避開 sc.exe 引號陷阱）
$existing = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($existing) {
    if ($existing.Status -ne "Stopped") { Stop-Service -Name $ServiceName -Force }
    & cmd.exe /c "sc.exe delete `"$ServiceName`"" | Out-Null
    Start-Sleep -Seconds 2
}

$binPathArg = '\"' + $exePath + '\" daemon --config \"' + $configPath + '\"'
$createCmd = "sc.exe create `"$ServiceName`" binPath= `"$binPathArg`" start= auto"
& cmd.exe /c $createCmd | Out-Null

if ($ServiceIdentity -eq "User") {
    $plainPass = $credential.GetNetworkCredential().Password
    $userName  = $credential.UserName
    & cmd.exe /c "sc.exe config `"$ServiceName`" obj= `"$userName`" password= `"$plainPass`"" | Out-Null
    $plainPass = $null
}

# 崩潰自動重啟
& cmd.exe /c "sc.exe failure `"$ServiceName`" reset= 86400 actions= restart/5000/restart/15000/restart/60000" | Out-Null
Start-Service -Name $ServiceName