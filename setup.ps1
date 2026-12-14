param(
    [switch]$Update,
    [switch]$Install,
    [switch]$Silent
)

# Treat Install and Update as the same internal "bootstrap" mode (download
# the latest repository files via GitHub Git Blobs API with gh-proxy.org
# fallback on rate-limit and .tar.gz + tar.exe as a last resort, apply over
# the project root, then run normal setup).
# The two flags only differ in the banner text shown to the user.
$bootstrapMode = $Update -or $Install

function Sync-RepositoryFromBlobs {
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$StagingDir,
        [string]$Repo = 'zpratikpathak/SilentSheet-Ultimatix',
        [string]$Branch = 'home',
        [string]$ApiBaseUrl = 'https://api.github.com',
        [string]$ProxyPrefix = 'https://gh-proxy.org/',
        [scriptblock]$HttpGetter = $null,
        [scriptblock]$TarballDownloader = $null
    )

    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $headers = @{
        'User-Agent' = 'SilentSheet-Updater'
        'Accept'     = 'application/vnd.github+json'
    }
    $state = @{ UseProxy = $false }

    function Get-GitBlobSha1 {
        param([byte[]]$Bytes)
        if ($null -eq $Bytes) { $Bytes = [byte[]]::new(0) }
        $header = [System.Text.Encoding]::ASCII.GetBytes("blob $($Bytes.Length)`0")
        $sha1 = [System.Security.Cryptography.SHA1]::Create()
        try {
            $null = $sha1.TransformBlock($header, 0, $header.Length, $null, 0)
            $null = $sha1.TransformFinalBlock($Bytes, 0, $Bytes.Length)
            return ([System.BitConverter]::ToString($sha1.Hash) -replace '-', '').ToLowerInvariant()
        } finally {
            $sha1.Dispose()
        }
    }

    function Test-RateLimitFailure {
        param($ErrorRecord)
        $statusCode = $null
        if ($null -ne $ErrorRecord.Exception -and $null -ne $ErrorRecord.Exception.Response) {
            try {
                $statusCode = [int]$ErrorRecord.Exception.Response.StatusCode
            } catch { }
        }
        if ($statusCode -in @(403, 429)) {
            return $true
        }
        $errMsg = "$($ErrorRecord.Exception.Message) $(if ($ErrorRecord.ErrorDetails) { $ErrorRecord.ErrorDetails.Message })"
        return ($errMsg -match 'rate limit|secondary rate limit|too many requests')
    }

    function Invoke-RawUrl {
        param([string]$Url)
        if ($null -ne $HttpGetter) {
            $mockResp = & $HttpGetter $Url $headers
            $remaining = $null
            if ($mockResp -is [hashtable] -and $mockResp.ContainsKey('Content')) {
                $remaining = $mockResp['Remaining']
                $content = $mockResp['Content']
            } else {
                $content = $mockResp
            }
            $parsed = if ($content -is [string]) { $content | ConvertFrom-Json } else { $content }
            return @{ Data = $parsed; Remaining = $remaining }
        }

        $resp = Invoke-WebRequest -Uri $Url -Headers $headers -UseBasicParsing -ErrorAction Stop
        $remaining = $null
        if ($resp.Headers) {
            $remaining = $resp.Headers['X-RateLimit-Remaining'] | Select-Object -First 1
        }
        $jsonText = if ($null -ne $resp.RawContentStream) {
            [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
        } else {
            [string]$resp.Content
        }
        return @{ Data = ($jsonText | ConvertFrom-Json); Remaining = $remaining }
    }

    function Invoke-GitHubGitApi {
        param([string]$Endpoint)

        $directUrl = "$($ApiBaseUrl.TrimEnd('/'))/repos/$Repo/git/$Endpoint"
        $proxyUrl  = "$ProxyPrefix$directUrl"

        if (-not $state.UseProxy) {
            for ($attempt = 1; $attempt -le 3; $attempt++) {
                try {
                    $result = Invoke-RawUrl -Url $directUrl
                    if ("$($result.Remaining)" -eq '0') {
                        $state.UseProxy = $true
                    }
                    return $result.Data
                } catch {
                    if (Test-RateLimitFailure -ErrorRecord $_) {
                        $state.UseProxy = $true
                        break
                    }
                    if ($attempt -ge 3) {
                        $state.UseProxy = $true
                        break
                    }
                    Start-Sleep -Seconds $attempt
                }
            }
        }

        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                $proxyResult = Invoke-RawUrl -Url $proxyUrl
                return $proxyResult.Data
            } catch {
                if ((Test-RateLimitFailure -ErrorRecord $_) -or $attempt -ge 3) {
                    throw
                }
                Start-Sleep -Seconds $attempt
            }
        }
    }

    function Sync-FromTarballLastResort {
        param([string]$BlobFailureMessage)

        $tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (-not (Test-Path -LiteralPath $tarExe -PathType Leaf)) {
            $tarCmd = Get-Command 'tar.exe' -ErrorAction SilentlyContinue
            if ($tarCmd) { $tarExe = $tarCmd.Source }
        }
        if (-not $tarExe -or -not (Test-Path -LiteralPath $tarExe -PathType Leaf)) {
            throw "Git Blobs API failed ($BlobFailureMessage) and built-in tar.exe was not found for .tar.gz fallback."
        }

        $tarUrls = @(
            "https://github.com/$Repo/archive/refs/heads/$Branch.tar.gz",
            "https://codeload.github.com/$Repo/tar.gz/refs/heads/$Branch",
            "$($ApiBaseUrl.TrimEnd('/'))/repos/$Repo/tarball/$Branch",
            "${ProxyPrefix}https://github.com/$Repo/archive/refs/heads/$Branch.tar.gz"
        )

        $tarErrors = [System.Collections.Generic.List[string]]::new()
        foreach ($tarUrl in $tarUrls) {
            $tmpTar = Join-Path ([System.IO.Path]::GetTempPath()) ("silentsheet_fallback_" + [guid]::NewGuid().ToString('N') + ".tar.gz")
            try {
                if ($null -ne $TarballDownloader) {
                    & $TarballDownloader $tarUrl $tmpTar $headers | Out-Null
                } else {
                    Invoke-WebRequest -Uri $tarUrl -Headers @{ 'User-Agent' = 'SilentSheet-Updater' } -OutFile $tmpTar -UseBasicParsing -ErrorAction Stop
                }

                if (-not (Test-Path -LiteralPath $tmpTar -PathType Leaf) -or (Get-Item -LiteralPath $tmpTar).Length -le 0) {
                    throw "Downloaded archive from '$tarUrl' was empty."
                }

                if (Test-Path -LiteralPath $StagingDir) {
                    Remove-Item -LiteralPath $StagingDir -Recurse -Force -ErrorAction Stop
                }
                New-Item -ItemType Directory -Path $StagingDir -Force | Out-Null

                $tarOutput = & $tarExe -xzf $tmpTar --strip-components=1 -C $StagingDir 2>&1 | Out-String
                if ($LASTEXITCODE -ne 0) {
                    throw "tar.exe exited with code ${LASTEXITCODE}: $($tarOutput.Trim())"
                }

                $extractedFiles = @(Get-ChildItem -LiteralPath $StagingDir -Recurse -File -Force)
                if ($extractedFiles.Count -eq 0) {
                    throw "Extracted .tar.gz archive from '$tarUrl' contained no files."
                }

                return @{
                    Success     = $true
                    TotalFiles  = $extractedFiles.Count
                    Downloaded  = $extractedFiles.Count
                    Reused      = 0
                    UsedProxy   = ($tarUrl.StartsWith($ProxyPrefix, [System.StringComparison]::OrdinalIgnoreCase))
                    UsedTarball = $true
                    BlobWarning = $BlobFailureMessage
                    Error       = $null
                }
            } catch {
                $tarErrors.Add("${tarUrl}: $($_.Exception.Message)")
            } finally {
                if (Test-Path -LiteralPath $tmpTar) {
                    Remove-Item -LiteralPath $tmpTar -Force -ErrorAction SilentlyContinue
                }
            }
        }

        throw "Git Blobs API failed ($BlobFailureMessage) and all .tar.gz fallback endpoints failed: $($tarErrors -join ' | ')"
    }

    try {
        $treeData = Invoke-GitHubGitApi -Endpoint "trees/${Branch}?recursive=1"
        if ($null -eq $treeData -or $null -eq $treeData.tree) {
            throw "GitHub Git Trees API returned an empty or invalid tree response."
        }
        if ($treeData.truncated -eq $true) {
            throw "GitHub Git Trees API returned a truncated tree response."
        }

        $blobEntries = @($treeData.tree | Where-Object { $_.type -eq 'blob' })
        if ($blobEntries.Count -eq 0) {
            throw "GitHub tree '$Branch' contained no files."
        }

        if (Test-Path -LiteralPath $StagingDir) {
            Remove-Item -LiteralPath $StagingDir -Recurse -Force -ErrorAction Stop
        }
        New-Item -ItemType Directory -Path $StagingDir -Force | Out-Null

        $stagingRootFull = [System.IO.Path]::GetFullPath($StagingDir).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
        $downloadedCount = 0
        $reusedCount     = 0

        foreach ($entry in $blobEntries) {
            $rawPath = [string]$entry.path
            if ([string]::IsNullOrWhiteSpace($rawPath) -or $rawPath.StartsWith('/') -or $rawPath.StartsWith('\') -or $rawPath.Contains(':')) {
                throw "Unsafe path '$rawPath' in remote tree."
            }
            $segments = $rawPath -split '[/\\]'
            if (($segments -contains '') -or ($segments -contains '.') -or ($segments -contains '..') -or ($segments[0] -eq '.git')) {
                throw "Unsafe path '$rawPath' in remote tree."
            }

            $relPath  = $segments -join [System.IO.Path]::DirectorySeparatorChar
            $destPath = [System.IO.Path]::GetFullPath((Join-Path $StagingDir $relPath))
            if (-not $destPath.StartsWith($stagingRootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Resolved staging path escaped staging root: '$rawPath'."
            }

            $destParent = Split-Path -Parent $destPath
            if (-not (Test-Path -LiteralPath $destParent)) {
                New-Item -ItemType Directory -Path $destParent -Force | Out-Null
            }

            $expectedSha = ([string]$entry.sha).ToLowerInvariant()
            if ($expectedSha -notmatch '^[0-9a-f]{40}$') {
                throw "Invalid blob SHA '$($entry.sha)' for '$rawPath'."
            }

            $localPath = Join-Path $ProjectRoot $relPath
            if (Test-Path -LiteralPath $localPath -PathType Leaf) {
                try {
                    $localBytes = [System.IO.File]::ReadAllBytes($localPath)
                    if ((Get-GitBlobSha1 -Bytes $localBytes) -eq $expectedSha) {
                        [System.IO.File]::WriteAllBytes($destPath, $localBytes)
                        $reusedCount++
                        continue
                    }
                } catch {
                    # Fall through to network download if local file couldn't be read.
                }
            }

            $blobData = Invoke-GitHubGitApi -Endpoint "blobs/$expectedSha"
            if ($null -eq $blobData -or $blobData.encoding -ne 'base64' -or $null -eq $blobData.content) {
                throw "Unexpected blob response for '$rawPath' (sha=$expectedSha)."
            }

            $bytes = [System.Convert]::FromBase64String(($blobData.content -replace '\s', ''))
            $actualSha = Get-GitBlobSha1 -Bytes $bytes
            if ($actualSha -ne $expectedSha) {
                throw "Blob SHA mismatch for '$rawPath': expected $expectedSha, got $actualSha."
            }

            [System.IO.File]::WriteAllBytes($destPath, $bytes)
            $downloadedCount++
        }

        return @{
            Success     = $true
            TotalFiles  = $blobEntries.Count
            Downloaded  = $downloadedCount
            Reused      = $reusedCount
            UsedProxy   = [bool]$state.UseProxy
            UsedTarball = $false
            BlobWarning = $null
            Error       = $null
        }
    } catch {
        return (Sync-FromTarballLastResort -BlobFailureMessage $_.Exception.Message)
    }
}

function Select-Option {
    param(
        [string]$Prompt,
        [string[]]$Options,
        [int]$Default = 0
    )
    
    [System.Console]::CursorVisible = $false
    
    Write-Host "`n $Prompt" -ForegroundColor Cyan
    Write-Host " (Use Up/Down arrows to move, Enter to select)`n" -ForegroundColor DarkGray
    
    $sel = $Default
    $esc = [char]27
    
    for ($i = 0; $i -lt $Options.Count; $i++) {
        if ($i -eq $sel) {
            Write-Host "  > $($Options[$i])" -ForegroundColor Cyan
        } else {
            Write-Host "    $($Options[$i])" -ForegroundColor DarkGray
        }
    }
    
    while ($true) {
        $key = [System.Console]::ReadKey($true)
        if ($key.Key -eq [System.ConsoleKey]::UpArrow) {
            if ($sel -gt 0) { $sel-- }
        } elseif ($key.Key -eq [System.ConsoleKey]::DownArrow) {
            if ($sel -lt ($Options.Count - 1)) { $sel++ }
        } elseif ($key.Key -eq [System.ConsoleKey]::Enter) {
            break
        } else { continue }
        
        Write-Host "$esc[$($Options.Count)A" -NoNewline
        for ($i = 0; $i -lt $Options.Count; $i++) {
            Write-Host "$esc[2K" -NoNewline
            if ($i -eq $sel) {
                Write-Host "  > $($Options[$i])" -ForegroundColor Cyan
            } else {
                Write-Host "    $($Options[$i])" -ForegroundColor DarkGray
            }
        }
    }
    
    [System.Console]::CursorVisible = $true
    return $sel
}

function Select-YesNo {
    param(
        [string]$Prompt,
        [int]$Default = 0
    )
    $idx = Select-Option -Prompt $Prompt -Options @("Yes", "No") -Default $Default
    return $idx -eq 0
}

# --- NEW BOLD HEADER SYSTEM ---
$global:stepCounter = 1

function Write-Header {
    param([string]$Title)
    
    # ADDED: 1.5 second pause before jumping to the next section
    Start-Sleep -Milliseconds 1500 
    
    Write-Host "`n"
    Write-Host "======================================================================" -ForegroundColor Blue
    Write-Host "  STEP $global:stepCounter | $($Title.ToUpper())" -ForegroundColor Cyan
    Write-Host "======================================================================" -ForegroundColor Blue
    Write-Host ""
    $global:stepCounter++
}
# ------------------------------

function Invoke-LoadingAnimation {
    param(
        [string]$Message,
        [int]$DurationSeconds = 2
    )
    [System.Console]::CursorVisible = $false
    $spinner = @('-', '\', '|', '/')
    $iterations = $DurationSeconds * 10
    
    for ($i = 0; $i -lt $iterations; $i++) {
        Write-Host "`r  [$($spinner[$i % 4])] $Message..." -NoNewline -ForegroundColor Cyan
        Start-Sleep -Milliseconds 100
    }
    
    Write-Host "`r                                                            `r" -NoNewline
    [System.Console]::CursorVisible = $true
}

function Write-ErrorReport {
    param(
        [string]$Context,
        [string]$Message,
        [string]$Details = ""
    )
    try {
        $logsDir = Join-Path $PWD.Path "logs"
        if (-not (Test-Path $logsDir)) {
            New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
        }
        $ts = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
        $md = Join-Path $logsDir "${ts}_error.md"

        $fence = [string]::new('`', 3)
        $when  = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $lines = @(
            "# SilentSheet error report",
            "",
            "**When:** $when",
            "**Where:** $Context (setup.ps1)",
            "",
            "## Error",
            "",
            $Message,
            ""
        )
        if ($Details) {
            $lines += @(
                "## Details",
                "",
                "${fence}text",
                $Details,
                $fence,
                ""
            )
        }
        Set-Content -Path $md -Value ($lines -join "`r`n") -Encoding UTF8
        Write-Host " [i] Diagnostic report saved to $md" -ForegroundColor DarkGray
    } catch {
        # Last-resort: never let logging itself crash the script.
    }
}

function Install-PythonDependencies {
    param([ValidateSet('uv', 'pip')][string]$Manager)

    if ($Manager -eq 'uv') {
        $command = 'uv'
        $onlineArgs = @('pip', 'install', '-r', 'requirements.txt')
    } else {
        $command = '.\.venv\Scripts\pip.exe'
        $onlineArgs = @('install', '-r', 'requirements.txt')
    }

    if (Test-Path 'packages') {
        Write-Host " Installing dependencies from local packages with $Manager..." -ForegroundColor Cyan
        if ($Manager -eq 'uv') {
            $offlineArgs = @('pip', 'install', '--no-index', '--find-links=packages', '-r', 'requirements.txt')
        } else {
            $offlineArgs = @('install', '--no-index', '--find-links=packages', '-r', 'requirements.txt')
        }
        & $command @offlineArgs
        $installExitCode = $LASTEXITCODE
        if ($installExitCode -eq 0) {
            return $true
        }
        Write-Host " [!] Offline installation failed. Falling back to online installation..." -ForegroundColor Yellow
    } else {
        Write-Host " Downloading dependencies from the internet with $Manager..." -ForegroundColor Cyan
    }

    & $command @onlineArgs
    $installExitCode = $LASTEXITCODE
    if ($installExitCode -eq 0) {
        return $true
    }

    Write-ErrorReport -Context "Installing Python dependencies ($Manager)" `
        -Message "$Manager failed to install dependencies from the internet." `
        -Details "$command $($onlineArgs -join ' ') exited with code $installExitCode"
    return $false
}

function Set-SetupBrowserPreference {
    param([Parameter(Mandatory = $true)][string]$ProjectRoot)

    $chromePaths = @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    )
    $edgePaths = @(
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:LOCALAPPDATA\Microsoft\Edge\Application\msedge.exe"
    )
    $chromeFound = @($chromePaths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }).Count -gt 0
    $edgeFound = @($edgePaths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }).Count -gt 0
    $preferencePath = Join-Path $ProjectRoot 'runtime\.prefer_edge'

    if ($edgeFound -and ((Test-Path -LiteralPath $preferencePath) -or -not $chromeFound)) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $preferencePath) -Force -ErrorAction Stop | Out-Null
        if (-not (Test-Path -LiteralPath $preferencePath)) {
            New-Item -ItemType File -Path $preferencePath -ErrorAction Stop | Out-Null
        }
        Write-Host " [+] Using Microsoft Edge. Preference saved for future runs." -ForegroundColor Green
        return 'Edge'
    }
    if (Test-Path -LiteralPath $preferencePath) {
        Remove-Item -LiteralPath $preferencePath -Force -ErrorAction Stop
        Write-Host " [!] Saved Edge preference cleared because Microsoft Edge is no longer installed." -ForegroundColor Yellow
    }
    if ($chromeFound) {
        Write-Host " [+] Google Chrome is installed." -ForegroundColor Green
        return 'Chrome'
    }
    Write-Host " [!] Neither Google Chrome nor Microsoft Edge is installed." -ForegroundColor Yellow
    return $null
}

# --- Setup Start ---
Clear-Host

# Always run from the script's own directory so cwd-relative paths
# (.\.venv\Scripts\..., .\setup.ps1, .\config.toml, etc.) and the
# update-flow extraction target resolve to the install folder no
# matter how the script was launched.
if ($PSScriptRoot) { Set-Location -LiteralPath $PSScriptRoot }

$banner = @"
  ____  _ _            _   ____  _               _   
 / ___|(_) | ___ _ __ | |_/ ___|| |__   ___  ___| |_ 
 \___ \| | |/ _ \ '_ \| __\___ \| '_ \ / _ \/ _ \ __|
  ___) | | |  __/ | | | |_ ___) | | | |  __/  __/ |_ 
 |____/|_|_|\___|_| |_|\__|____/|_| |_|\___|\___|\__|
"@

Write-Host $banner -ForegroundColor Cyan
$bannerSubtitle = if ($Install) {
    "INSTALLING SILENTSHEET"
} elseif ($Update) {
    "UPDATING TO LATEST VERSION"
} else {
    "SETUP CONFIGURATION"
}
Write-Host "                                   $bannerSubtitle`n" -ForegroundColor DarkGray

# Simulate a brief loading sequence for premium feel
$initMessage = if ($Install) {
    "Preparing Installation Environment"
} elseif ($Update) {
    "Preparing Update Environment"
} else {
    "Initializing Setup Environment"
}
Invoke-LoadingAnimation -Message $initMessage -DurationSeconds 3
Write-Host " [+] Environment Initialized." -ForegroundColor Green


if ($bootstrapMode) {
    # ==========================================
    $bootstrapHeader = if ($Install) { "Downloading SilentSheet" } else { "Downloading Update" }
    Write-Header $bootstrapHeader
    # ==========================================

    # Prefer $PSScriptRoot (always the folder containing this .ps1) so the
    # extraction can never accidentally land in the wrong directory if the
    # script is invoked from a different cwd. Falls back to $PWD only if
    # $PSScriptRoot isn't set (e.g. piped via stdin).
    $projectRoot = if ($PSScriptRoot) { $PSScriptRoot } else { $PWD.Path }
    $tmpDir  = Join-Path $env:TEMP "silentsheet_update"

    # Step 1: Stop any running SilentSheet processes so we can overwrite locked
    # files (.venv\Scripts\python*.exe, favicon.ico, etc.). Mirrors uninstall.ps1.
    Write-Host " Stopping running SilentSheet processes..." -ForegroundColor Cyan
    try {
        $running = Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            ($_.Name -match "^pythonw?\.exe$" -and $_.ExecutablePath -like "$projectRoot\*") -or
            ($_.Name -eq "wscript.exe" -and $_.CommandLine -like "*$projectRoot\*")
        }
        $stoppedCount = 0
        foreach ($p in $running) {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
            $stoppedCount++
        }
        if ($stoppedCount -gt 0) {
            Write-Host " [+] Stopped $stoppedCount background process(es)." -ForegroundColor Green
            # Give the OS a moment to release file handles
            Start-Sleep -Milliseconds 800
        } else {
            Write-Host " [+] No background processes were running." -ForegroundColor Green
        }
    } catch {
        Write-Host " [!] Could not enumerate processes: $_" -ForegroundColor Yellow
    }

    # Step 2: Fetch repository files via GitHub Git Blobs API (with gh-proxy.org fallback on rate-limit)
    Write-Host " Fetching latest files from GitHub via Git Blobs API..." -ForegroundColor Cyan
    if (Test-Path $tmpDir) { Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }

    $syncFnDef = ${function:Sync-RepositoryFromBlobs}.ToString()
    $downloadJob = Start-Job -ScriptBlock {
        param($fnDef, $projRoot, $stagingDir)
        try {
            ${function:Sync-RepositoryFromBlobs} = [ScriptBlock]::Create($fnDef)
            return (Sync-RepositoryFromBlobs -ProjectRoot $projRoot -StagingDir $stagingDir)
        } catch {
            return @{ Success = $false; Error = $_.Exception.Message }
        }
    } -ArgumentList $syncFnDef, $projectRoot, $tmpDir

    [System.Console]::CursorVisible = $false
    $spinner = @('-', '\', '|', '/')
    $spinIdx = 0
    while ($downloadJob.State -eq 'Running') {
        Write-Host "`r  [$($spinner[$spinIdx % 4])] Downloading repository blobs..." -NoNewline -ForegroundColor Cyan
        $spinIdx++
        Start-Sleep -Milliseconds 100
    }
    Write-Host "`r                                                            `r" -NoNewline
    [System.Console]::CursorVisible = $true

    $downloadResult = Receive-Job -Job $downloadJob |
        Where-Object { $_ -is [hashtable] -and $_.ContainsKey('Success') } |
        Select-Object -Last 1
    Remove-Job -Job $downloadJob

    if (-not $downloadResult -or -not $downloadResult.Success -or -not (Test-Path $tmpDir)) {
        $errDetail = if ($downloadResult -and $downloadResult.Error) { $downloadResult.Error } else { "Unknown blob download failure." }
        Write-ErrorReport -Context "Downloading repository files" `
            -Message "Failed to download repository files via Git Blobs API and .tar.gz fallback." `
            -Details $errDetail
        Write-Host " [X] Couldn't download the update. See logs folder for details." -ForegroundColor Red
        Write-Host "     Check your internet connection and try again." -ForegroundColor DarkGray
        Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        Read-Host "Press Enter to exit"
        exit 1
    }
    $proxyNote = if ($downloadResult.UsedProxy) { " (via gh-proxy.org fallback)" } else { "" }
    if ($downloadResult.UsedTarball) {
        Write-Host " [!] Git Blobs API unavailable ($($downloadResult.BlobWarning)). Recovered via .tar.gz fallback." -ForegroundColor Yellow
        Write-Host " [+] Extracted $($downloadResult.TotalFiles) file(s) from .tar.gz archive$proxyNote." -ForegroundColor Green
    } else {
        Write-Host " [+] Verified $($downloadResult.TotalFiles) file(s): $($downloadResult.Downloaded) blob(s) downloaded, $($downloadResult.Reused) unchanged$proxyNote." -ForegroundColor Green
    }

    # Step 3: Backup current project before modifying anything.
    $backupDir = Join-Path $projectRoot "backup"
    $backupZip = Join-Path $backupDir "silentsheet_backup.zip"
    $preserveNames = @('config.toml', 'runtime', 'logs', '.venv', 'backup', '.vscode', '.idea', '.git', '_silentsheet_installer.ps1')
    try {
        if (-not (Test-Path $backupDir)) {
            New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        }
        if (Test-Path $backupZip) {
            Remove-Item $backupZip -Force -ErrorAction Stop
        }
        Write-Host " Creating backup of current version..." -ForegroundColor Cyan
        $itemsToBackup = Get-ChildItem -Path $projectRoot -Force | Where-Object {
            $preserveNames -notcontains $_.Name
        }
        if ($itemsToBackup.Count -gt 0) {
            $backupStaging = Join-Path $env:TEMP "silentsheet_backup_staging"
            if (Test-Path $backupStaging) { Remove-Item $backupStaging -Recurse -Force }
            New-Item -ItemType Directory -Path $backupStaging -Force | Out-Null
            foreach ($item in $itemsToBackup) {
                Copy-Item -LiteralPath $item.FullName -Destination $backupStaging -Recurse -Force -ErrorAction SilentlyContinue
            }
            Compress-Archive -Path (Join-Path $backupStaging "*") -DestinationPath $backupZip -Force -ErrorAction Stop
            Remove-Item $backupStaging -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host " [+] Backup saved to backup\silentsheet_backup.zip" -ForegroundColor Green
        } else {
            Write-Host " [i] Nothing to back up (fresh install)." -ForegroundColor DarkGray
        }
    } catch {
        Write-Host " [!] Backup failed: $_. Continuing anyway." -ForegroundColor Yellow
    }

    # Step 4: Clean-delete old project files (preserve user-state), then move new files in.
    Write-Host " Applying update files..." -ForegroundColor Cyan
    try {
        $itemsToDelete = Get-ChildItem -Path $projectRoot -Force | Where-Object {
            $preserveNames -notcontains $_.Name
        }
        foreach ($item in $itemsToDelete) {
            Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
        }
        foreach ($stagedItem in (Get-ChildItem -LiteralPath $tmpDir -Force)) {
            Copy-Item -LiteralPath $stagedItem.FullName -Destination $projectRoot -Recurse -Force -ErrorAction Stop
        }
    } catch {
        Write-ErrorReport -Context "Applying update files" `
            -Message "Failed to apply the update to the project root." `
            -Details "$_"
        Write-Host " [X] Update failed. Attempting to restore from backup..." -ForegroundColor Red
        if (Test-Path $backupZip) {
            try {
                Expand-Archive -Path $backupZip -DestinationPath $projectRoot -Force -ErrorAction Stop
                Write-Host " [+] Restored from backup successfully." -ForegroundColor Green
            } catch {
                Write-Host " [X] Restore also failed: $_" -ForegroundColor Red
                Write-Host "     Your backup is at: $backupZip" -ForegroundColor DarkGray
            }
        } else {
            Write-Host " [!] No backup zip found to restore from." -ForegroundColor Yellow
        }
        Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        Read-Host "Press Enter to exit"
        exit 1
    }
    Write-Host " [+] Files updated successfully." -ForegroundColor Green

    # Step 5: Cleanup
    Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue

    # Step 7: One-shot migration from the pre-tidy layout (everything at root).
    # If the user is upgrading from a version that kept generated state files
    # at the project root, move them into runtime/ so the new code finds them.
    $legacyRuntimeFiles = @(
        '.silentsheet_state.json',
        'silentsheet_launcher.vbs',
        'silentsheet_markdone.vbs',
        'silentsheet_retry.vbs'
    )
    $migrated = 0
    $runtimeDir = Join-Path $projectRoot 'runtime'
    foreach ($name in $legacyRuntimeFiles) {
        $oldPath = Join-Path $projectRoot $name
        if (Test-Path $oldPath -PathType Leaf) {
            if (-not (Test-Path $runtimeDir)) {
                New-Item -ItemType Directory -Path $runtimeDir -Force | Out-Null
            }
            Move-Item -LiteralPath $oldPath -Destination (Join-Path $runtimeDir $name) -Force -ErrorAction SilentlyContinue
            $migrated++
        }
    }
    if ($migrated -gt 0) {
        Write-Host " [+] Migrated $migrated runtime file(s) into runtime\." -ForegroundColor Green
    }
}


# ==========================================
Write-Header "Checking System Prerequisites"
# ==========================================

$missing = @()

# Check for Python
# Note: Get-Command alone is not reliable on Windows because the Microsoft
# Store "App Execution Alias" stubs resolve as valid commands even when
# Python is not actually installed.  We therefore verify with --version.
Invoke-LoadingAnimation -Message "Locating Python" -DurationSeconds 2
$pythonOk = $false
$global:pythonCmd = "python"
if (Get-Command "python" -ErrorAction SilentlyContinue) {
    try {
        $null = python --version 2>&1
        if ($LASTEXITCODE -eq 0) { $pythonOk = $true; $global:pythonCmd = "python" }
    } catch { }
}
if (-not $pythonOk -and (Get-Command "py" -ErrorAction SilentlyContinue)) {
    try {
        $null = py --version 2>&1
        if ($LASTEXITCODE -eq 0) { $pythonOk = $true; $global:pythonCmd = "py" }
    } catch { }
}
if ($pythonOk) {
    Write-Host " [+] Python is installed." -ForegroundColor Green
} else {
    Write-Host " [X] Python is NOT installed." -ForegroundColor Red
    $missing += @{ Name = "Python"; WingetId = "Python.Python.3.13" }
}

# Check for PowerShell (Windows PowerShell) in PATH
$psDir = "C:\Windows\System32\WindowsPowerShell\v1.0"
Invoke-LoadingAnimation -Message "Checking System PATH" -DurationSeconds 2
if ($env:PATH -notlike "*$psDir*") {
    Write-Host " [!] PowerShell directory ($psDir) is not in your System PATH." -ForegroundColor Yellow
    Write-Host "     This is required for toast notifications." -ForegroundColor DarkGray
    if ($Silent -or (Select-YesNo "Add it to your User PATH?")) {
        $userPath = [Environment]::GetEnvironmentVariable("PATH", "User")
        if ($userPath -notlike "*$psDir*") {
            [Environment]::SetEnvironmentVariable("PATH", "$userPath;$psDir", "User")
            $env:PATH = "$env:PATH;$psDir"
            Write-Host " [+] Added PowerShell to User PATH." -ForegroundColor Green
        }
    } else {
        Write-Host " [!] Skipping. Toast notifications may not work." -ForegroundColor Yellow
    }
} else {
    Write-Host " [+] PowerShell is in PATH." -ForegroundColor Green
}

# Check Chrome first, falling back to Edge and saving the runtime preference.
Invoke-LoadingAnimation -Message "Locating Google Chrome or Microsoft Edge" -DurationSeconds 2
try {
    $browser = Set-SetupBrowserPreference -ProjectRoot $PWD.Path
} catch {
    Write-ErrorReport -Context "Selecting browser" -Message "Could not configure the browser preference." -Details "$_"
    Write-Host " [X] Could not configure the browser preference: $_" -ForegroundColor Red
    exit 1
}
if (-not $browser) {
    $missing += @{ Name = "Google Chrome"; WingetId = "Google.Chrome" }
}

# Check for uv
Invoke-LoadingAnimation -Message "Checking Package Managers" -DurationSeconds 2
$UseUv = $false
if (Get-Command "uv" -ErrorAction SilentlyContinue) {
    Write-Host " [+] uv is installed. Will use uv for package management." -ForegroundColor Green
    $UseUv = $true
} else {
    Write-Host " [!] uv is not installed. Falling back to standard pip." -ForegroundColor Yellow
}

# Offer to install missing software via winget
if ($missing.Count -gt 0) {
    Write-Host "`n The following software is missing:" -ForegroundColor Yellow
    foreach ($m in $missing) {
        Write-Host "  - $($m.Name)" -ForegroundColor Yellow
    }

    if (!(Get-Command "winget" -ErrorAction SilentlyContinue)) {
        Write-ErrorReport -Context "Checking prerequisites" `
            -Message "winget is not available on this system, so SilentSheet cannot auto-install missing software." `
            -Details ("Missing: " + (($missing | ForEach-Object { $_.Name }) -join ', '))
        Write-Host "`n [X] winget is not available on this system. Please install the missing software manually and re-run this script." -ForegroundColor Red
        exit 1
    }

    if ($Silent -or (Select-YesNo "Would you like to install them using winget?")) {
        foreach ($m in $missing) {
            Write-Host "`n Installing $($m.Name) (winget install $($m.WingetId))...." -ForegroundColor Cyan
            winget install --id $m.WingetId --accept-source-agreements --accept-package-agreements
            if ($LASTEXITCODE -ne 0) {
                Write-Host " [!] Failed to install $($m.Name). You may need to install it manually." -ForegroundColor Red
            } else {
                Write-Host " [+] $($m.Name) installed successfully." -ForegroundColor Green
            }
        }

        # Refresh PATH so newly installed tools are available in this session
        $machinePath = [Environment]::GetEnvironmentVariable("PATH", "Machine")
        $userPath = [Environment]::GetEnvironmentVariable("PATH", "User")
        $env:PATH = "$machinePath;$userPath"

        # Re-check critical prerequisites after installation
        $pythonOk = $false
        if (Get-Command "python" -ErrorAction SilentlyContinue) {
            try {
                $null = python --version 2>&1
                if ($LASTEXITCODE -eq 0) { $pythonOk = $true; $global:pythonCmd = "python" }
            } catch { }
        }
        if (-not $pythonOk -and (Get-Command "py" -ErrorAction SilentlyContinue)) {
            try {
                $null = py --version 2>&1
                if ($LASTEXITCODE -eq 0) { $pythonOk = $true; $global:pythonCmd = "py" }
            } catch { }
        }
        try {
            $browser = Set-SetupBrowserPreference -ProjectRoot $PWD.Path
        } catch {
            Write-ErrorReport -Context "Selecting browser" -Message "Could not configure the browser preference." -Details "$_"
            Write-Host " [X] Could not configure the browser preference: $_" -ForegroundColor Red
            exit 1
        }
        if (-not $browser) {
            Write-ErrorReport -Context "Checking prerequisites" -Message "No supported browser was found after installation."
            Write-Host " [X] Google Chrome installation did not make a browser available. Install Chrome or Edge manually and re-run setup." -ForegroundColor Red
            exit 1
        }

        # Restart logic if Python still isn't visible
        if (-not $pythonOk) {
            Write-Host "`n [!] Environment variables need to be refreshed for the new software." -ForegroundColor Yellow
            Write-Host "     Restarting the installer in a new terminal window..." -ForegroundColor Cyan
            
            # Start a new PowerShell session running the permanent setup.ps1
            $resumeArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $PWD.Path 'setup.ps1')`""
            if ($Install) { $resumeArgs += " -Install" }
            if ($Update)  { $resumeArgs += " -Update" }
            if ($Silent)  { $resumeArgs += " -Silent" }
            
            Start-Process powershell -ArgumentList $resumeArgs
            
            # Exit this current execution gracefully so the wrapper cleans up
            exit 0
        }

        Write-Host "`n [+] All prerequisites are now installed." -ForegroundColor Green
    } else {
        $missingNames = ($missing | ForEach-Object { $_.Name }) -join ', '
        Write-ErrorReport -Context "Checking prerequisites" `
            -Message "User declined to install missing prerequisites." `
            -Details "Missing: $missingNames"
        Write-Host "`n [X] Cannot continue without: $missingNames. Exiting." -ForegroundColor Red
        exit 1
    }
}


# ==========================================
Write-Header "Environment & Dependencies"
# ==========================================

if ($Silent -and (Test-Path ".venv")) {
    Write-Host " Removing old .venv for clean update..." -ForegroundColor Cyan

    $venvRemoved = $false
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            Remove-Item -Path ".venv" -Recurse -Force -ErrorAction Stop
            $venvRemoved = $true
            break
        } catch {
            # Files may be locked by VS Code or other editors. Rename the
            # folder out of the way first (works even with open handles on
            # most Windows file-systems), then delete the renamed copy.
            $tmpName = ".venv_old_$([System.IO.Path]::GetRandomFileName())"
            try {
                Rename-Item -Path ".venv" -NewName $tmpName -Force -ErrorAction Stop
                Remove-Item -Path $tmpName -Recurse -Force -ErrorAction SilentlyContinue
                $venvRemoved = $true
                break
            } catch {
                if ($attempt -lt 5) {
                    Write-Host " [!] .venv is locked (attempt $attempt/5). Retrying in 3s..." -ForegroundColor Yellow
                    Start-Sleep -Seconds 3
                }
            }
        }
    }

    if (-not $venvRemoved -and (Test-Path ".venv")) {
        Write-Host " [!] Could not fully remove .venv (files may be locked by another program)." -ForegroundColor Yellow
        Write-Host "     Close any editors/terminals that have this folder open, then try again." -ForegroundColor DarkGray
        Read-Host "Press Enter to exit"
        exit 1
    }
    Write-Host " [+] Old .venv removed." -ForegroundColor Green
}

if ($UseUv) {
    Write-Host " Creating virtual environment with uv..." -ForegroundColor Cyan
    uv venv --clear | Out-Null
    $dependenciesInstalled = Install-PythonDependencies -Manager 'uv'
} else {
    Write-Host " Creating virtual environment with $global:pythonCmd -m venv..." -ForegroundColor Cyan
    & $global:pythonCmd -m venv .venv
    $dependenciesInstalled = Install-PythonDependencies -Manager 'pip'
}
if (-not $dependenciesInstalled) {
    Write-Host " [X] Couldn't install Python dependencies. See logs folder for details." -ForegroundColor Red
    exit 1
}
Write-Host " [+] Dependencies configured successfully." -ForegroundColor Green
. (Join-Path $PWD.Path 'src\task_workflow.ps1')

# Register AppUserModelId early so toast notifications display "SilentSheet"
# during the task-scrape step below (and all subsequent runs).
try {
    $aumidPath = "HKCU:\Software\Classes\AppUserModelId\SilentSheet"
    if (-not (Test-Path $aumidPath)) {
        New-Item -Path $aumidPath -Force -ErrorAction Stop | Out-Null
    }
    $iconPath = "$PWD\favicon.ico"
    Set-ItemProperty -Path $aumidPath -Name "DisplayName" -Value "SilentSheet" -ErrorAction Stop
    Set-ItemProperty -Path $aumidPath -Name "IconUri" -Value $iconPath -ErrorAction Stop

    $cachePath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings\SilentSheet"
    if (Test-Path $cachePath) {
        Remove-Item $cachePath -Recurse -Force -ErrorAction Stop | Out-Null
    }
} catch {
    # Silently ignore
}


# ==========================================
Write-Header "Timesheet Configuration"
# ==========================================

if ($Silent) {
    Write-Host "     Keeping existing config.toml (silent update)." -ForegroundColor DarkGray
    $skipConfig = $true
} elseif (Test-Path "config.toml") {
    Write-Host " [i] Existing config.toml found." -ForegroundColor Cyan
    if (-not (Select-YesNo "Overwrite existing configuration?" -Default 1)) {
        Write-Host "     Keeping existing config.toml." -ForegroundColor DarkGray
        $skipConfig = $true
    } else {
        $skipConfig = $false
    }
} else {
    $skipConfig = $false
}

if (-not $skipConfig) {
    Write-Host "`n [i] First-time setup can take a few minutes." -ForegroundColor Yellow
    do {
        Write-Host "`n Employee ID / Username: " -NoNewline -ForegroundColor White
        $employeeId = (Read-Host).Trim()
        if ([string]::IsNullOrWhiteSpace($employeeId)) {
            Write-Host " [!] Employee ID cannot be empty. Please try again." -ForegroundColor Yellow
        }
    } while ([string]::IsNullOrWhiteSpace($employeeId))

    $taskName = "Development"
    $chargeType = "Billable"
    $scrapeSuccess = $false

    # Check internet connectivity before attempting to scrape
    $internetAvailable = $false
    try {
        $null = Test-Connection -ComputerName "www.google.com" -Count 1 -Quiet -ErrorAction Stop
        $internetAvailable = $true
    } catch {
        $internetAvailable = $false
    }
    if (-not $internetAvailable) {
        # Fallback: try a direct TCP connection to port 443
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $tcp.Connect("www.google.com", 443)
            $tcp.Close()
            $internetAvailable = $true
        } catch {
            $internetAvailable = $false
        }
    }

    if ($internetAvailable) {
        Write-Host ""
        Write-Host " [i] Detecting available tasks from the timesheet..." -ForegroundColor Cyan
        Write-Host "     Approve the EasyAuth request on your Authenticator app when prompted." -ForegroundColor DarkGray
        Write-Host ""
        try {
            $pythonExe = Join-Path $PWD.Path '.venv\Scripts\python.exe'
            $tasks = @(Invoke-TimesheetTaskScrape -PythonExe $pythonExe -ProjectRoot $PWD.Path -EmployeeId $employeeId)
            $tasks = @($tasks | ForEach-Object { $_ })
            if ($tasks.Count -gt 0) {
                $scrapeSuccess = $true
                $selectedTask = Select-TimesheetTask -Tasks $tasks
                $taskName = $selectedTask.task_name
                $chargeType = $selectedTask.charge_type
                Write-Host ""
                Write-Host " [+] Selected: $taskName [$chargeType]" -ForegroundColor Green
            } else {
                Write-Host " [!] No tasks found on the timesheet. Falling back to manual input." -ForegroundColor Yellow
            }
        } catch {
            Write-Host " [!] Could not retrieve tasks. Falling back to manual input." -ForegroundColor Yellow
        }
    } else {
        Write-Host ""
        Write-Host " [!] No internet connection detected. Skipping task detection." -ForegroundColor Yellow
    }

    if (-not $scrapeSuccess) {
        Write-Host " Task Name [Default: Development]: " -NoNewline -ForegroundColor White
        $manualTaskName = Read-Host
        if (-not [string]::IsNullOrWhiteSpace($manualTaskName)) { $taskName = $manualTaskName }

        $chargeOptions = @("Billable", "Non Billable")
        $selectedIndex = Select-Option -Prompt "Select Charge Type" -Options $chargeOptions
        $chargeType = $chargeOptions[$selectedIndex]
    }
    
    Invoke-LoadingAnimation -Message "Writing Configuration Files" -DurationSeconds 2
    Set-SilentSheetConfig `
        -PythonExe (Join-Path $PWD.Path '.venv\Scripts\python.exe') `
        -ProjectRoot $PWD.Path `
        -EmployeeId $employeeId `
        -TaskName $taskName `
        -ChargeType $chargeType
    Write-Host " [+] config.toml generated." -ForegroundColor Green
}


# ==========================================
Write-Header "Automation & Auto-Run Settings"
# ==========================================

# $autoRunLabel = "Disabled"
$autoRunLabel = "Windows Login"

if ($Silent) {
    $startupVbs = Join-Path ([Environment]::GetFolderPath("Startup")) "launch_silentsheet.vbs"
    $hasStartup = Test-Path $startupVbs
    $hasLogon = $false
    try {
        schtasks /query /tn "SilentSheet" 2>$null | Out-Null
        $hasLogon = ($LASTEXITCODE -eq 0)
    } catch { }

    if ($hasLogon) {
        $autoRunChoice = 0
        Write-Host " [i] Detected existing auto-run: Windows Login" -ForegroundColor Cyan
    } elseif ($hasStartup) {
        $autoRunChoice = 1
        Write-Host " [i] Detected existing auto-run: Windows Startup" -ForegroundColor Cyan
    } else {
        $autoRunChoice = 0
        Write-Host " [i] No existing auto-run detected." -ForegroundColor Cyan
    }
} else {
    $autoRunOptions = @(
        "Windows Login   (Recommended if you close lid / sleep)", 
        "Windows Startup (Recommended if you shut down daily)"
        # "Disable auto-run"
    )
    $autoRunChoice = Select-Option -Prompt "How should SilentSheet automatically start?" -Options $autoRunOptions
}

function Invoke-SetupStartup {
    param([string]$Action)
    if ($UseUv) {
        uv run --no-sync python src\setup_startup.py $Action | Out-Null
    } else {
        .\.venv\Scripts\python.exe src\setup_startup.py $Action | Out-Null
    }
}

Invoke-LoadingAnimation -Message "Applying System Settings" -DurationSeconds 2

switch ($autoRunChoice) {
    0 {
        Write-Host " Configuring Windows Login..." -ForegroundColor Cyan
        Invoke-SetupStartup "install-logon"
        Invoke-SetupStartup "uninstall-startup"
        Write-Host " [+] SilentSheet will now automatically fill your timesheet in the background." -ForegroundColor Green
        $autoRunLabel = "Windows Login"
    }
    1 {
        Write-Host " Configuring Windows Startup..." -ForegroundColor Cyan
        Invoke-SetupStartup "install-startup"
        Invoke-SetupStartup "uninstall-logon"
        Write-Host " [+] SilentSheet will now automatically fill your timesheet in the background." -ForegroundColor Green
        $autoRunLabel = "Windows Startup"
    }
    <#  2 {
        Write-Host " Removing auto-run configurations..." -ForegroundColor Cyan
        Invoke-SetupStartup "uninstall-all"
        $autoRunLabel = "Disabled"
    } #>
}

if ($Silent -or (Select-YesNo "Launch SilentSheet now in the background?")) {
    Invoke-LoadingAnimation -Message "Starting Background Process" -DurationSeconds 2
    if ($UseUv) {
        Start-Process -FilePath "uv" -ArgumentList "run", "--no-sync", "pythonw", "fill_timesheet.py" -WindowStyle Hidden
    } else {
        Start-Process -FilePath ".\.venv\Scripts\pythonw.exe" -ArgumentList "fill_timesheet.py" -WindowStyle Hidden
    }
    Write-Host " [+] SilentSheet is running! You will be notified when it requires input or finishes." -ForegroundColor Green
}


# ==========================================
Write-Header "Setup Complete"
# ==========================================

# Read back the config for the summary
if (Test-Path "config.toml") {
    $configSummary = & '.\.venv\Scripts\python.exe' 'src\config_manager.py' --config 'config.toml' read | ConvertFrom-Json
    $sumId = $configSummary.employee_id
    $sumTask = $configSummary.task_name
    $sumCharge = $configSummary.charge_type
}

Write-Host "  FINAL SYSTEM CONFIGURATION:" -ForegroundColor White
Write-Host " -----------------------------------" -ForegroundColor DarkGray
Write-Host "  Employee ID   : " -NoNewline; Write-Host $sumId -ForegroundColor Cyan
Write-Host "  Task Name     : " -NoNewline; Write-Host $sumTask -ForegroundColor Cyan
Write-Host "  Charge Type   : " -NoNewline; Write-Host $sumCharge -ForegroundColor Cyan
Write-Host "  Pkg Manager   : " -NoNewline; Write-Host $(if ($UseUv) { 'uv' } else { 'pip' }) -ForegroundColor Cyan
Write-Host "  Auto-Run      : " -NoNewline; Write-Host $autoRunLabel -ForegroundColor Cyan
Write-Host " -----------------------------------" -ForegroundColor DarkGray
Write-Host "`n [+] You are all set to go!" -ForegroundColor Green
Write-Host ""

if ($bootstrapMode) {
    Write-Host " Opening GitHub repository in your browser..." -ForegroundColor Cyan
    Start-Process "https://github.com/zpratikpathak/SilentSheet-Ultimatix"
    Write-Host ""
}

Read-Host "Press Enter to exit"
