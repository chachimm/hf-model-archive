#Requires -Version 5.1
<#
.SYNOPSIS
    Download files from a Hugging Face model repo, with IPv4, resume, and retries.

.DESCRIPTION
    Uses curl.exe -4 -L -C - --retry 5. IPv4 avoids connection resets seen on IPv6.
    Partial files are resumed. The start and end of each file are written to a log.

    The script never logs in and never accepts gated-model terms. If Hugging Face
    returns 401 or 403, it stops and tells you to review the repo in a browser.

.PARAMETER Repo
    Hugging Face repo id, such as unsloth/Qwen4-35B-A3B-GGUF.

.PARAMETER Files
    Repo-relative file paths to download.

.PARAMETER OutDir
    Directory to write the files into. Created if it does not exist.

.PARAMETER Revision
    Git revision to download. Default: main.

.PARAMETER LogFile
    Log path. Default: <OutDir>\dl.log.

.PARAMETER Retries
    Extra attempts around curl for each file, after curl's own --retry. Default: 5.

.PARAMETER PreservePath
    Keep repo subfolders under OutDir. The default is to write each file as its
    leaf name in OutDir.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $Repo,

    [Parameter(Mandatory = $true)]
    [string[]] $Files,

    [Parameter(Mandatory = $true)]
    [string] $OutDir,

    [string] $Revision = 'main',

    [string] $LogFile,

    [int] $Retries = 5,

    [switch] $PreservePath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Test-RepoId([string] $id) {
    if ($id -notmatch '^[\w.-]+/[\w.-]+$') {
        throw "Repo must look like owner/name, got: $id"
    }
}

function Test-SafeRelPath([string] $rel) {
    if ([string]::IsNullOrWhiteSpace($rel)) { throw 'File path is empty.' }
    $norm = $rel -replace '\\', '/'
    if ($norm.StartsWith('/') -or $norm -match '^[A-Za-z]:') {
        throw "File path must be repo-relative: $rel"
    }
    foreach ($part in ($norm -split '/')) {
        if ($part -eq '' -or $part -eq '.' -or $part -eq '..') {
            throw "File path is not safe: $rel"
        }
    }
    return $norm
}

function ConvertTo-UrlPath([string] $rel) {
    $parts = $rel -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }
    return ($parts -join '/')
}

function Get-CurlPath {
    if ($env:SystemRoot) {
        $candidate = Join-Path $env:SystemRoot 'System32\curl.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'curl.exe was not found. Install curl or use a Windows version that includes it.'
}

function Write-Log([string] $message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $message
    Write-Host $line
    Add-Content -LiteralPath $script:LogFile -Value $line
}

function Get-DestPath([string] $rel) {
    if ($PreservePath) {
        $destDir = $OutDir
        $parent = Split-Path $rel -Parent
        if ($parent) {
            $destDir = Join-Path $OutDir ($parent -replace '/', '\')
        }
        if (-not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }
        return Join-Path $destDir (Split-Path $rel -Leaf)
    }
    return Join-Path $OutDir (Split-Path $rel -Leaf)
}

Test-RepoId $Repo
if ($Retries -lt 1) { throw 'Retries must be at least 1.' }

$safeFiles = @()
foreach ($item in $Files) { $safeFiles += (Test-SafeRelPath $item) }
if ($safeFiles.Count -eq 0) { throw 'No files were given.' }

if (-not $PreservePath) {
    $leaves = @{}
    foreach ($rel in $safeFiles) {
        $leaf = Split-Path $rel -Leaf
        if ($leaves.ContainsKey($leaf)) {
            throw "Two files share the name '$leaf'. Use -PreservePath to keep repo subfolders, or pass fewer files."
        }
        $leaves[$leaf] = $rel
    }
}

if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path

if ([string]::IsNullOrWhiteSpace($LogFile)) {
    $LogFile = Join-Path $OutDir 'dl.log'
}
$logParent = Split-Path $LogFile -Parent
if ($logParent -and -not (Test-Path -LiteralPath $logParent)) {
    New-Item -ItemType Directory -Path $logParent -Force | Out-Null
}

$curl = Get-CurlPath
$failed = $false

foreach ($rel in $safeFiles) {
    $dest = Get-DestPath $rel
    $url = 'https://huggingface.co/' + $Repo + '/resolve/' + (ConvertTo-UrlPath $Revision) + '/' + (ConvertTo-UrlPath $rel)
    Write-Log "start $rel"
    $exit = 1
    $http = 0
    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        $httpRaw = & $curl -4 -L -C - --retry 5 --retry-delay 2 -o $dest -w '%{http_code}' $url
        $exit = $LASTEXITCODE
        $http = 0
        if ($httpRaw -match '(\d{3})\s*$') { $http = [int]$Matches[1] }

        if ($http -eq 401 -or $http -eq 403) {
            Write-Log "end $rel exit $exit http $http"
            Write-Host "Hugging Face returned $http. This file may be in a gated repo. This script will not log in or accept terms for you. Open the repo in a browser, read the terms, and accept them yourself if you choose to."
            $failed = $true
            $exit = 22
            break
        }
        # 200/206 are complete or partial-content success. HTTP 416 or curl
        # exit 33 usually means the local file is already complete.
        if (($exit -eq 0 -and ($http -eq 200 -or $http -eq 206 -or $http -eq 416 -or $http -eq 0)) -or $exit -eq 33) {
            $exit = 0
            break
        }
        if ($exit -eq 0 -and $http -ge 400) {
            Write-Log "end $rel exit $exit http $http"
            $failed = $true
            $exit = 22
            break
        }
        Write-Log "retry $attempt/$Retries $rel exit $exit http $http"
    }
    Write-Log "end $rel exit $exit http $http"
    if ($exit -ne 0) { $failed = $true }
}

if ($failed) {
    Write-Log 'download failed'
    exit 1
}
Write-Log 'download ok'
exit 0
