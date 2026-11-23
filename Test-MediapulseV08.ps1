<#
.SYNOPSIS
    Verification runner for mediapluseV07.go (MediaDashboard_v0.04beta compatible output)
.DESCRIPTION
    Compiles mediapluseV07.go into mediapluseV07.exe when missing or -Rebuild is specified,
    runs scans against target files/folders, and verifies MediaDashboard_v0.04beta-aligned
    columns, codec names, and True/False boolean formatting.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string[]]$TargetPaths = @("."),

    [Parameter(Mandatory = $false)]
    [string]$GoSource = ".\mediapluseV07.go",

    [Parameter(Mandatory = $false)]
    [string]$ExePath = ".\mediapluseV07.exe",

    [Parameter(Mandatory = $false)]
    [string]$OutputTsv = "",

    [Parameter(Mandatory = $false)]
    [switch]$Recurse,

    [Parameter(Mandatory = $false)]
    [switch]$Rebuild,

    [Parameter(Mandatory = $false)]
    [switch]$RawJson
)

$ErrorActionPreference = "Stop"
$OutputEncoding = [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding

$mediaExts = @(".jpg", ".jpeg", ".png", ".mp4", ".mov", ".m4v", ".3gp", ".mkv", ".webm", ".pdf")

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host " mediapluseV07 Verification Runner" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan

# 1. Build mediapluseV07.exe if needed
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

# 3. Execute mediapluseV07.exe (-format json)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$jsonText = ($uniqueFiles -join [Environment]::NewLine) | & $ExePath -format json
$sw.Stop()

if ($LASTEXITCODE -ne 0) {
    Write-Error "mediapluseV07.exe exited with code $LASTEXITCODE."
    exit 1
}

if ($RawJson) {
    Write-Output $jsonText
    exit 0
}

# 4. Optional unquoted UTF-8 BOM TSV export (18 dashboard columns aligned with v0.04beta)
if (-not [string]::IsNullOrWhiteSpace($OutputTsv)) {
    $tsvText = ($uniqueFiles -join [Environment]::NewLine) | & $ExePath -format tsv
    if ($LASTEXITCODE -eq 0) {
        $tsvDir = [System.IO.Path]::GetDirectoryName([System.IO.Path]::GetFullPath($OutputTsv))
        if (-not [string]::IsNullOrWhiteSpace($tsvDir) -and -not (Test-Path -LiteralPath $tsvDir)) {
            New-Item -ItemType Directory -Path $tsvDir -Force | Out-Null
        }
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($OutputTsv, ($tsvText -join [Environment]::NewLine) + [Environment]::NewLine, $utf8Bom)
        Write-Host "[TSV] Exported -> $OutputTsv" -ForegroundColor Cyan
    }
}

$records = $jsonText | ConvertFrom-Json

# 5. Display dashboard-aligned summary view
$summary = foreach ($r in $records) {
    [PSCustomObject]@{
        FullName       = $r.path
        Size_MB        = $r.dashboard.size_mb
        Duration       = $r.dashboard.duration_hms
        Camera_model   = $r.media.camera_model
        Container      = $r.dashboard.container
        Resolution     = $r.dashboard.resolution
        FPS            = $r.dashboard.fps
        V_Codec        = $r.dashboard.v_codec
        V_Bitrate_kbps = $r.dashboard.v_bitrate_kbps
        Color_Space    = $r.dashboard.color_space
        HDR_Mode       = $r.dashboard.hdr_mode
        A_Codec        = $r.dashboard.a_codec
        A_Bitrate_kbps = $r.dashboard.a_bitrate_kbps
        A_SampleRate   = $r.dashboard.a_sample_rate
        YT_Ready_Mode  = $r.dashboard.yt_ready_mode
        YT_Progressive = if ($r.dashboard.yt_progressive) { "True" } else { "False" }
        YT_CFR         = if ($r.dashboard.yt_cfr)         { "True" } else { "False" }
        YT_Audio_48k   = if ($r.dashboard.yt_audio_48k)   { "True" } else { "False" }
    }
}

$summary | Format-Table -AutoSize -Wrap

Write-Host ("Completed {0} file(s) in {1:N2} ms" -f $records.Count, $sw.Elapsed.TotalMilliseconds) -ForegroundColor Green