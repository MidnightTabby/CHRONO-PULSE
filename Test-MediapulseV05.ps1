<#
.SYNOPSIS
    仪式 / Verification runner for mediapluse_v05.go (mediapluse.exe)
.DESCRIPTION
    Builds mediapluse.exe from mediapluse_v05.go if missing (or when -Rebuild is passed),
    runs it against target files or folders, and displays a concise summary table
    of extracted metadata (CapturedAt, DurationSec, CameraModel, CommentPreview).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string[]]$TargetPaths = @("."),

    [Parameter(Mandatory = $false)]
    [string]$GoSource = ".\mediapluse_v05.go",

    [Parameter(Mandatory = $false)]
    [string]$ExePath = ".\mediapluse.exe",

    [Parameter(Mandatory = $false)]
    [switch]$Recurse,

    [Parameter(Mandatory = $false)]
    [switch]$Rebuild,

    [Parameter(Mandatory = $false)]
    [switch]$RawJson
)

$ErrorActionPreference = "Stop"
$OutputEncoding = [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding

$mediaExts = @(".jpg", ".jpeg", ".png", ".mp4", ".mov", ".mkv", ".webm", ".m4v", ".3gp", ".pdf")

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host " mediapluse_v05 Verification Runner" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan

# 1. Build mediapluse.exe if needed
if ($Rebuild -or (-not (Test-Path -LiteralPath $ExePath))) {
    if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
        Write-Error "Go toolchain ('go') not found in PATH, and '$ExePath' does not exist."
        exit 1
    }
    if (-not (Test-Path -LiteralPath $GoSource)) {
        Write-Error "Go source '$GoSource' not found."
        exit 1
    }
    Write-Host "[Build] Compiling $GoSource -> $ExePath ..." -ForegroundColor Yellow
    & go build -o $ExePath $GoSource
    if ($LASTEXITCODE -ne 0) {
        Write-Error "go build failed with exit code $LASTEXITCODE."
        exit 1
    }
    Write-Host "[Build] OK" -ForegroundColor Green
}

# 2. Collect target files
$fileList = New-Object System.Collections.Generic.List[string]
foreach ($p in $TargetPaths) {
    if (-not (Test-Path -LiteralPath $p)) {
        Write-Warning "Path not found (skipped): $p"
        continue
    }
    $item = Get-Item -LiteralPath $p -Force
    if ($item.PSIsContainer) {
        $gciParams = @{
            Path        = $item.FullName
            File        = $true
            ErrorAction = "SilentlyContinue"
        }
        if ($Recurse) { $gciParams["Recurse"] = $true }
        Get-ChildItem @gciParams |
            Where-Object { $mediaExts -contains $_.Extension.ToLower() } |
            ForEach-Object { [void]$fileList.Add($_.FullName) }
    } else {
        [void]$fileList.Add($item.FullName)
    }
}

$uniqueFiles = @($fileList | Select-Object -Unique)
if ($uniqueFiles.Count -eq 0) {
    Write-Warning "No target files found to inspect."
    exit 0
}

Write-Host "[Scan] Target files: $($uniqueFiles.Count)" -ForegroundColor Cyan

# 3. Run mediapluse.exe via stdin and measure elapsed time
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$jsonText = ($uniqueFiles -join [Environment]::NewLine) | & $ExePath -format json
$sw.Stop()

if ($LASTEXITCODE -ne 0) {
    Write-Error "mediapluse.exe exited with code $LASTEXITCODE."
    exit 1
}

if ($RawJson) {
    Write-Output $jsonText
    exit 0
}

$records = $jsonText | ConvertFrom-Json

# 4. Format summary view
$summary = foreach ($r in $records) {
    [PSCustomObject]@{
        Status         = $r.status
        FileName       = $r.file_name
        Kind           = $r.sniff.kind
        Subtype        = $r.sniff.subtype
        CapturedAt     = $r.media.captured_at
        DurationSec    = $r.media.duration_sec
        CameraModel    = $r.media.camera_model
        CommentPreview = $r.media.comment_preview
        FileDateMatch  = $r.filename_match.matched
        Error          = $r.error
    }
}

$summary | Format-Table -AutoSize -Wrap

Write-Host ("Completed {0} file(s) in {1:N2} ms" -f $records.Count, $sw.Elapsed.TotalMilliseconds) -ForegroundColor Green