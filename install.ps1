<#
.SYNOPSIS
    SilentSheet one-line installer.

.DESCRIPTION
    Downloads the latest setup.ps1 from GitHub via the Git Blobs API (with
    gh-proxy.org fallback on rate-limit) into the CURRENT folder and runs it
    in -Install mode. setup.ps1 then downloads the rest of the project blobs,
    stages and applies them into the same folder, runs the full setup wizard,
    and opens the GitHub page when finished.

    Important: the install destination is whatever folder you are sitting
    in when you run this script. Always cd into an empty folder first.

.EXAMPLE
    # cd into an empty folder first, then paste:
    powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/zpratikpathak/SilentSheet-Ultimatix/home/install.ps1 | iex"

    # OR if raw.githubusercontent.com is blocked on your network:
    powershell -ExecutionPolicy Bypass -c "irm https://gh-proxy.org/https://raw.githubusercontent.com/zpratikpathak/SilentSheet-Ultimatix/home/install.ps1 | iex"
#>

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$gitApiBase  = 'https://api.github.com/repos/zpratikpathak/SilentSheet-Ultimatix/git'
$proxyPrefix = 'https://gh-proxy.org/'
$headers     = @{
    'User-Agent' = 'SilentSheet-Installer'
    'Accept'     = 'application/vnd.github+json'
}
$useProxy    = $false

function Invoke-GitHubGitApi {
    param([Parameter(Mandatory = $true)][string]$Endpoint)

    $directUrl = "$gitApiBase/$Endpoint"
    $proxyUrl  = "$proxyPrefix$directUrl"

    if (-not $script:useProxy) {
        try {
            $resp = Invoke-WebRequest -Uri $directUrl -Headers $headers -UseBasicParsing -ErrorAction Stop
            if ($resp.Headers -and ($resp.Headers['X-RateLimit-Remaining'] | Select-Object -First 1) -eq '0') {
                $script:useProxy = $true
            }
            $text = if ($null -ne $resp.RawContentStream) {
                [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
            } else {
                [string]$resp.Content
            }
            return ($text | ConvertFrom-Json)
        } catch {
            $script:useProxy = $true
        }
    }

    $proxyResp = Invoke-WebRequest -Uri $proxyUrl -Headers $headers -UseBasicParsing -ErrorAction Stop
    $proxyText = if ($null -ne $proxyResp.RawContentStream) {
        [System.Text.Encoding]::UTF8.GetString($proxyResp.RawContentStream.ToArray())
    } else {
        [string]$proxyResp.Content
    }
    return ($proxyText | ConvertFrom-Json)
}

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

function Install-FromTarballLastResort {
    param([Parameter(Mandatory = $true)][string]$DestinationDir)

    $tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $tarExe -PathType Leaf)) {
        $tarCmd = Get-Command 'tar.exe' -ErrorAction SilentlyContinue
        if ($tarCmd) { $tarExe = $tarCmd.Source }
    }
    if (-not $tarExe -or -not (Test-Path -LiteralPath $tarExe -PathType Leaf)) {
        throw "Built-in tar.exe was not found on this system."
    }

    $tarUrls = @(
        'https://github.com/zpratikpathak/SilentSheet-Ultimatix/archive/refs/heads/home.tar.gz',
        'https://codeload.github.com/zpratikpathak/SilentSheet-Ultimatix/tar.gz/refs/heads/home',
        'https://api.github.com/repos/zpratikpathak/SilentSheet-Ultimatix/tarball/home',
        'https://gh-proxy.org/https://github.com/zpratikpathak/SilentSheet-Ultimatix/archive/refs/heads/home.tar.gz'
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($tarUrl in $tarUrls) {
        $tmpTar     = Join-Path ([System.IO.Path]::GetTempPath()) ("silentsheet_install_" + [guid]::NewGuid().ToString('N') + ".tar.gz")
        $tmpExtract = Join-Path ([System.IO.Path]::GetTempPath()) ("silentsheet_extract_" + [guid]::NewGuid().ToString('N'))
        try {
            Invoke-WebRequest -Uri $tarUrl -Headers @{ 'User-Agent' = 'SilentSheet-Installer' } -OutFile $tmpTar -UseBasicParsing -ErrorAction Stop
            if (-not (Test-Path -LiteralPath $tmpTar -PathType Leaf) -or (Get-Item -LiteralPath $tmpTar).Length -le 0) {
                throw "Downloaded archive was empty."
            }

            New-Item -ItemType Directory -Path $tmpExtract -Force | Out-Null
            $tarOut = & $tarExe -xzf $tmpTar --strip-components=1 -C $tmpExtract 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                throw "tar.exe exited with code ${LASTEXITCODE}: $($tarOut.Trim())"
            }

            if (-not (Test-Path -LiteralPath (Join-Path $tmpExtract 'setup.ps1') -PathType Leaf)) {
                throw "Extracted archive did not contain setup.ps1."
            }

            foreach ($item in (Get-ChildItem -LiteralPath $tmpExtract -Force)) {
                Copy-Item -LiteralPath $item.FullName -Destination $DestinationDir -Recurse -Force -ErrorAction Stop
            }
            return
        } catch {
            $errors.Add("${tarUrl}: $($_.Exception.Message)")
        } finally {
            if (Test-Path -LiteralPath $tmpTar) { Remove-Item -LiteralPath $tmpTar -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $tmpExtract) { Remove-Item -LiteralPath $tmpExtract -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    throw "All .tar.gz fallback URLs failed: $($errors -join ' | ')"
}

# Save the bootstrap setup.ps1 to the USER'S current directory (not %TEMP%)
# so that $PSScriptRoot inside setup.ps1 resolves to the intended install
# folder. Use a unique filename so it doesn't collide with the real
# setup.ps1 that gets written from the repository blobs a moment later.
$installDir  = $PWD.Path
$tmpSetup    = Join-Path $installDir '_silentsheet_installer.ps1'
$usedTarball = $false

Write-Host ""
Write-Host " Installing SilentSheet into: $installDir" -ForegroundColor Cyan
Write-Host ""

try {
    $tree = Invoke-GitHubGitApi -Endpoint 'trees/home'
    $setupEntry = $tree.tree | Where-Object { $_.type -eq 'blob' -and $_.path -eq 'setup.ps1' } | Select-Object -First 1
    if (-not $setupEntry -or -not $setupEntry.sha) {
        throw "Could not find setup.ps1 in the remote GitHub tree."
    }
    $blob = Invoke-GitHubGitApi -Endpoint "blobs/$($setupEntry.sha)"
    if ($blob.encoding -ne 'base64' -or $null -eq $blob.content) {
        throw "Unexpected encoding '$($blob.encoding)' for setup.ps1 blob."
    }
    $setupBytes = [System.Convert]::FromBase64String(($blob.content -replace '\s', ''))
    $actualSha = Get-GitBlobSha1 -Bytes $setupBytes
    if ($actualSha -ne $setupEntry.sha.ToLowerInvariant()) {
        throw "Integrity check failed for setup.ps1 (expected $($setupEntry.sha), got $actualSha)."
    }
    [System.IO.File]::WriteAllBytes($tmpSetup, $setupBytes)
} catch {
    Write-Host " [!] Git Blobs API unavailable ($($_.Exception.Message)). Falling back to .tar.gz archive..." -ForegroundColor Yellow
    try {
        Install-FromTarballLastResort -DestinationDir $installDir
        $usedTarball = $true
        Write-Host " [+] Extracted SilentSheet via .tar.gz fallback." -ForegroundColor Green
    } catch {
        Write-Host " [X] Couldn't download the SilentSheet installer." -ForegroundColor Red
        Write-Host "     $($_.Exception.Message)" -ForegroundColor DarkGray
        exit 1
    }
}

if ($usedTarball) {
    & (Join-Path $installDir 'setup.ps1')
    Write-Host " Opening GitHub repository in your browser..." -ForegroundColor Cyan
    Start-Process "https://github.com/zpratikpathak/SilentSheet-Ultimatix"
} else {
    try {
        & $tmpSetup -Install
    } finally {
        Remove-Item $tmpSetup -Force -ErrorAction SilentlyContinue
    }
}
