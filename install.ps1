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
            $statusCode = $null
            if ($null -ne $_.Exception -and $null -ne $_.Exception.Response) {
                try { $statusCode = [int]$_.Exception.Response.StatusCode } catch { }
            }
            $errText = "$($_.Exception.Message) $(if ($_.ErrorDetails) { $_.ErrorDetails.Message })"
            if ($statusCode -notin @(403, 429) -and $errText -notmatch 'rate limit|secondary rate limit|too many requests') {
                throw
            }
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

# Save the bootstrap setup.ps1 to the USER'S current directory (not %TEMP%)
# so that $PSScriptRoot inside setup.ps1 resolves to the intended install
# folder. Use a unique filename so it doesn't collide with the real
# setup.ps1 that gets written from the repository blobs a moment later.
$installDir = $PWD.Path
$tmpSetup   = Join-Path $installDir '_silentsheet_installer.ps1'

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
    Write-Host " [X] Couldn't download the SilentSheet installer." -ForegroundColor Red
    Write-Host "     $($_.Exception.Message)" -ForegroundColor DarkGray
    exit 1
}

try {
    & $tmpSetup -Install
} finally {
    Remove-Item $tmpSetup -Force -ErrorAction SilentlyContinue
}
