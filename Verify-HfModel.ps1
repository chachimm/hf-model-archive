#Requires -Version 5.1
<#
.SYNOPSIS
    Verify local Hugging Face files against the model API, then write DONE.txt.

.DESCRIPTION
    Compares each local file's size, byte for byte, with the size from the
    Hugging Face API (paths-info, with a tree listing as a fallback). If the
    API provides an LFS oid, that value is treated as a SHA-256 and checked
    with Get-FileHash. Non-LFS files are size-checked only, because the API
    oid for those is a Git blob hash, not SHA-256.

    DONE.txt is written only when every given file passes. A leftover DONE.txt
    is removed if verification fails.

    The script never logs in and never accepts gated-model terms.

.PARAMETER Repo
    Hugging Face repo id, such as unsloth/Qwen4-35B-A3B-GGUF.

.PARAMETER Files
    Repo-relative file paths to verify. Leaf names must match the local files
    unless -PreservePath is set.

.PARAMETER OutDir
    Directory that holds the downloaded files.

.PARAMETER Revision
    Git revision to compare against. Default: main.

.PARAMETER DoneFile
    Path written on success. Default: <OutDir>\DONE.txt.

.PARAMETER PreservePath
    Look for files under repo subfolders of OutDir, matching Download-HfModel.ps1.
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

    [string] $DoneFile,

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

function ConvertTo-PathsJson([string[]] $paths) {
    $escaped = foreach ($p in $paths) {
        '"' + ($p.Replace('\', '\\').Replace('"', '\"')) + '"'
    }
    return '{"paths":[' + ($escaped -join ',') + ']}'
}

function Get-LocalPath([string] $rel) {
    if ($PreservePath) {
        return Join-Path $OutDir ($rel -replace '/', '\')
    }
    return Join-Path $OutDir (Split-Path $rel -Leaf)
}

function Get-PropertyValue($obj, [string] $name) {
    if ($null -eq $obj) { return $null }
    $prop = $obj.PSObject.Properties[$name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-LfsSha256($entry) {
    $lfs = Get-PropertyValue $entry 'lfs'
    $oidRaw = Get-PropertyValue $lfs 'oid'
    if ($null -eq $oidRaw) { return $null }
    $oid = [string] $oidRaw
    if ($oid.StartsWith('sha256:')) { $oid = $oid.Substring(7) }
    if ($oid -notmatch '^[0-9a-fA-F]{64}$') { return $null }
    return $oid.ToLowerInvariant()
}

function Invoke-HfJson([string] $url, [string] $bodyJson) {
    $curl = Get-CurlPath
    $outFile = Join-Path $env:TEMP ('hf-api-' + [guid]::NewGuid().ToString() + '.json')
    try {
        $argList = @('-4', '-sS', '-L', '--retry', '5', '--retry-delay', '2', '-o', $outFile, '-w', '%{http_code}')
        if ($bodyJson) {
            $bodyFile = Join-Path $env:TEMP ('hf-body-' + [guid]::NewGuid().ToString() + '.json')
            Set-Content -LiteralPath $bodyFile -Value $bodyJson -Encoding ASCII
            $argList = $argList + @('-H', 'Content-Type: application/json', '--data-binary', '@' + $bodyFile, $url)
            try {
                $httpRaw = & $curl @argList
            } finally {
                Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
            }
        } else {
            $httpRaw = & $curl @argList $url
        }
        $exit = $LASTEXITCODE
        $http = 0
        if ($httpRaw -match '(\d{3})\s*$') { $http = [int]$Matches[1] }
        $raw = ''
        if (Test-Path -LiteralPath $outFile) {
            $raw = Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue
        }
        if ($http -eq 401 -or $http -eq 403) {
            throw "Hugging Face returned $http for $url. This repo may be gated. This script will not log in or accept terms for you."
        }
        if ($exit -ne 0 -or $http -lt 200 -or $http -ge 300) {
            throw "Hugging Face API request failed (exit $exit, http $http) for $url"
        }
        if ([string]::IsNullOrWhiteSpace($raw)) { throw "Hugging Face API returned an empty body for $url" }
        return ($raw | ConvertFrom-Json)
    } finally {
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }
}

function Get-FileEntries([string[]] $paths) {
    $map = @{}
    $apiBase = 'https://huggingface.co/api/models/' + $Repo
    $usedTree = $false
    try {
        $infoUrl = $apiBase + '/paths-info/' + (ConvertTo-UrlPath $Revision)
        $info = Invoke-HfJson $infoUrl (ConvertTo-PathsJson $paths)
        foreach ($entry in @($info)) {
            if ($entry -and $entry.path) { $map[[string]$entry.path] = $entry }
        }
    } catch {
        Write-Host "paths-info failed, trying tree listing: $($_.Exception.Message)"
        $usedTree = $true
    }

    $missing = @($paths | Where-Object { -not $map.ContainsKey($_) })
    if ($missing.Count -gt 0 -or $usedTree) {
        $treeUrl = $apiBase + '/tree/' + (ConvertTo-UrlPath $Revision) + '?recursive=1'
        $tree = Invoke-HfJson $treeUrl $null
        foreach ($entry in @($tree)) {
            if ($entry -and $entry.path) { $map[[string]$entry.path] = $entry }
        }
    }
    return $map
}

Test-RepoId $Repo
if (-not (Test-Path -LiteralPath $OutDir)) { throw "OutDir does not exist: $OutDir" }
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
if ([string]::IsNullOrWhiteSpace($DoneFile)) { $DoneFile = Join-Path $OutDir 'DONE.txt' }

$safeFiles = @()
foreach ($item in $Files) { $safeFiles += (Test-SafeRelPath $item) }
if ($safeFiles.Count -eq 0) { throw 'No files were given.' }

$map = Get-FileEntries $safeFiles
$failed = $false
$lines = @()
$lines += ('verified {0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date))
$lines += "repo: $Repo"
$lines += "revision: $Revision"

foreach ($rel in $safeFiles) {
    $local = Get-LocalPath $rel
    if (-not (Test-Path -LiteralPath $local)) {
        Write-Host "MISSING  $rel"
        $failed = $true
        continue
    }
    $localSize = [int64] (Get-Item -LiteralPath $local).Length
    if (-not $map.ContainsKey($rel)) {
        Write-Host "NO API ENTRY  $rel  local=$localSize"
        $failed = $true
        continue
    }
    $entry = $map[$rel]
    $remoteSize = [int64] (Get-PropertyValue $entry 'size')
    $lfsSize = Get-PropertyValue (Get-PropertyValue $entry 'lfs') 'size'
    if ($null -ne $lfsSize) { $remoteSize = [int64] $lfsSize }
    $sizeOk = ($localSize -eq $remoteSize)
    $sha = Get-LfsSha256 $entry
    $hashOk = $true
    $hashText = 'sha256=skipped (not an LFS file)'
    if ($sha) {
        Write-Host "hashing $rel ($localSize bytes)..."
        $localSha = (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLowerInvariant()
        $hashOk = ($localSha -eq $sha)
        if ($hashOk) { $hashText = "sha256=$localSha" }
        else { $hashText = "sha256 mismatch local=$localSha remote=$sha" }
    }
    if ($sizeOk -and $hashOk) {
        Write-Host "OK  $rel  $localSize  $hashText"
        $lines += "OK  $rel  $localSize  $hashText"
    } else {
        Write-Host "FAIL  $rel  local=$localSize remote=$remoteSize  $hashText"
        $failed = $true
    }
}

if ($failed) {
    if (Test-Path -LiteralPath $DoneFile) { Remove-Item -LiteralPath $DoneFile -Force }
    Write-Host 'verify failed'
    exit 1
}

$lines += 'all files matched'
Set-Content -LiteralPath $DoneFile -Value $lines
Write-Host "verify ok, wrote $DoneFile"
exit 0
