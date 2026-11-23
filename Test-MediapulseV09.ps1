<#
.SYNOPSIS
    Verification runner for mediapluseV09.go with simultaneous TSV, HTML, and JSON export
.DESCRIPTION
    Compiles mediapluseV09.go into mediapluseV09.exe when missing or -Rebuild is specified,
    runs scans against target files/folders (including large NAS volumes), and exports
    3 formats simultaneously (unquoted UTF-8 BOM TSV, self-contained HTML, and UTF-8 JSON)
    aligned with MediaDashboard_v0.04beta.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string[]]$TargetPaths = @("."),

    [Parameter(Mandatory = $false)]
    [string]$GoSource = ".\mediapluseV09.go",

    [Parameter(Mandatory = $false)]
    [string]$ExePath = ".\mediapluseV09.exe",

    [Parameter(Mandatory = $false)]
    [string]$OutputTsv = ".\out\mediapluse_v09_dashboard.tsv",

    [Parameter(Mandatory = $false)]
    [switch]$Recurse,

    [Parameter(Mandatory = $false)]
    [switch]$Rebuild,

    [Parameter(Mandatory = $false)]
    [switch]$RawJson,

    [Parameter(Mandatory = $false)]
    [switch]$ShowTable
)

$ErrorActionPreference = "Stop"
$OutputEncoding = [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding

$mediaExts = @(".jpg", ".jpeg", ".png", ".mp4", ".mov", ".m4v", ".3gp", ".mkv", ".webm", ".pdf")

function Sanitize-TsvField {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return "" }
    $str = [string]$Value
    $str = $str -replace "[\r\n\t]+", " "
    return $str.Trim()
}

function ConvertTo-HtmlSafe {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return "" }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Export-MediapulseReports {
    param(
        [Parameter(Mandatory = $true)]
        [array]$Rows,
        [Parameter(Mandatory = $true)]
        [string]$BaseOutputPath,
        [Parameter(Mandatory = $true)]
        [string]$ScannedTarget,
        [Parameter(Mandatory = $true)]
        [double]$ElapsedSeconds,
        [Parameter(Mandatory = $true)]
        [string[]]$DefaultHeaders
    )

    $fullPath = [System.IO.Path]::GetFullPath($BaseOutputPath)
    $outDir   = [System.IO.Path]::GetDirectoryName($fullPath)
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($fullPath)

    if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir)) {
        New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    }

    $tsvPath  = Join-Path $outDir "$baseName.tsv"
    $htmlPath = Join-Path $outDir "$baseName.html"
    $jsonPath = Join-Path $outDir "$baseName.json"

    $headers = if ($Rows.Count -gt 0) { @($Rows[0].PSObject.Properties.Name) } else { $DefaultHeaders }

    # 1. Export unquoted TSV with UTF-8 BOM
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(($headers -join "`t"))
    foreach ($r in $Rows) {
        $vals = foreach ($hName in $headers) {
            Sanitize-TsvField -Value $r.$hName
        }
        $lines.Add(($vals -join "`t"))
    }
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllLines($tsvPath, $lines, $utf8Bom)

    # 2. Export JSON with UTF-8 (no BOM)
    $hdrCount = ($Rows | Where-Object { $_.HDR_Mode -and $_.HDR_Mode -ne "SDR" }).Count
    $vfrCount = ($Rows | Where-Object { $_.YT_CFR -eq "False" }).Count

    $jsonPayload = [PSCustomObject]@{
        tool            = "mediapluse"
        version         = "V09"
        generated_at    = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        target_path     = $ScannedTarget
        elapsed_seconds = $ElapsedSeconds
        summary         = [PSCustomObject]@{
            total_files     = $Rows.Count
            hdr_or_wide_hdr = $hdrCount
            vfr_or_non_cfr  = $vfrCount
        }
        items           = $Rows
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($jsonPath, ($jsonPayload | ConvertTo-Json -Depth 6), $utf8NoBom)

    # 3. Export self-contained HTML with inline CSS3 and UTF-8 (no BOM)
    $thBuilder = New-Object System.Text.StringBuilder
    foreach ($hName in $headers) {
        [void]$thBuilder.Append("<th>$(ConvertTo-HtmlSafe $hName)</th>")
    }

    $tbodyBuilder = New-Object System.Text.StringBuilder
    foreach ($r in $Rows) {
        [void]$tbodyBuilder.AppendLine("        <tr>")
        foreach ($hName in $headers) {
            $cellVal = $r.$hName
            $cellStr = if ($null -eq $cellVal) { "" } else { [string]$cellVal }
            $safeStr = ConvertTo-HtmlSafe $cellStr

            if ($hName -eq "HDR_Mode" -and $cellStr -ne "" -and $cellStr -ne "SDR") {
                [void]$tbodyBuilder.Append("<td><span class='badge badge-hdr'>$safeStr</span></td>")
            } elseif ($hName -eq "YT_Ready_Mode" -and ($cellStr -eq "4K" -or $cellStr -eq "8K" -or $cellStr -eq "1080p")) {
                [void]$tbodyBuilder.Append("<td><span class='badge badge-ok'>$safeStr</span></td>")
            } else {
                [void]$tbodyBuilder.Append("<td>$safeStr</td>")
            }
        }
        [void]$tbodyBuilder.AppendLine("        </tr>")
    }

    $htmlContent = @"
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>mediapluseV09 Dashboard Report</title>
  <style>
    :root {
      --bg: #f4f6f9;
      --surface: #ffffff;
      --surface-alt: #eef2f6;
      --text: #18202c;
      --muted: #5c6878;
      --border: #d5dde7;
      --accent: #0f62fe;
      --ok-bg: #defbe6;
      --ok-fg: #0e6027;
      --hdr-bg: #e8daff;
      --hdr-fg: #491d8b;
      --shadow: 0 6px 20px rgba(24, 32, 44, 0.06);
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #0b0f17;
        --surface: #131a26;
        --surface-alt: #1a2434;
        --text: #e6edf7;
        --muted: #8b9bb4;
        --border: #263347;
        --accent: #58a6ff;
        --ok-bg: rgba(46, 160, 67, 0.22);
        --ok-fg: #56d364;
        --hdr-bg: rgba(163, 113, 247, 0.22);
        --hdr-fg: #d2a8ff;
        --shadow: 0 10px 28px rgba(0, 0, 0, 0.4);
      }
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 24px;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Noto Sans JP", sans-serif;
      background: linear-gradient(160deg, var(--bg) 0%, var(--surface-alt) 100%);
      color: var(--text);
      line-height: 1.45;
    }
    .container { max-width: 1520px; margin: 0 auto; }
    .header {
      display: flex;
      flex-wrap: wrap;
      justify-content: space-between;
      align-items: flex-end;
      gap: 12px;
      padding: 18px 22px;
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 12px;
      box-shadow: var(--shadow);
      margin-bottom: 16px;
    }
    .header h1 { margin: 0 0 4px 0; font-size: 1.3rem; color: var(--accent); }
    .meta { font-size: 0.85rem; color: var(--muted); word-break: break-all; }
    .cards {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(170px, 1fr));
      gap: 12px;
      margin-bottom: 16px;
    }
    .card {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 14px 16px;
      box-shadow: var(--shadow);
    }
    .card .label { font-size: 0.76rem; text-transform: uppercase; letter-spacing: 0.05em; color: var(--muted); }
    .card .value { font-size: 1.55rem; font-weight: 700; margin-top: 4px; }
    .controls { margin-bottom: 14px; }
    .search {
      width: 100%;
      max-width: 460px;
      padding: 10px 14px;
      font-size: 0.9rem;
      color: var(--text);
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 8px;
      outline: none;
    }
    .search:focus { border-color: var(--accent); box-shadow: 0 0 0 3px rgba(88, 166, 255, 0.2); }
    .table-wrap {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 12px;
      box-shadow: var(--shadow);
      overflow: auto;
      max-height: 72vh;
    }
    table { width: 100%; border-collapse: collapse; font-size: 0.84rem; }
    th, td { padding: 8px 12px; border-bottom: 1px solid var(--border); text-align: left; white-space: nowrap; }
    th { position: sticky; top: 0; z-index: 1; background: var(--surface-alt); font-weight: 600; }
    tbody tr:nth-child(even) { background: rgba(127, 127, 127, 0.03); }
    tbody tr:hover { background: rgba(88, 166, 255, 0.1); }
    .badge { display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 0.75rem; font-weight: 600; }
    .badge-ok  { background: var(--ok-bg);  color: var(--ok-fg); }
    .badge-hdr { background: var(--hdr-bg); color: var(--hdr-fg); }
  </style>
</head>
<body>
  <div class="container">
    <div class="header">
      <div>
        <h1>mediapluseV09 Dashboard Report</h1>
        <div class="meta">Target: $(ConvertTo-HtmlSafe $ScannedTarget)</div>
      </div>
      <div class="meta">Elapsed: ${ElapsedSeconds}s | Generated: $((Get-Date).ToString("yyyy-MM-dd HH:mm:ss"))</div>
    </div>

    <div class="cards">
      <div class="card"><div class="label">Total Files</div><div class="value">$($Rows.Count)</div></div>
      <div class="card"><div class="label">HDR / Wide</div><div class="value">$hdrCount</div></div>
      <div class="card"><div class="label">Non-CFR / VFR</div><div class="value">$vfrCount</div></div>
    </div>

    <div class="controls">
      <input id="filterInput" class="search" type="search" placeholder="Filter by filename, camera, codec, or HDR..." oninput="filterDashboard()" />
    </div>

    <div class="table-wrap">
      <table id="dashboardTable">
        <thead>
          <tr>$($thBuilder.ToString())</tr>
        </thead>
        <tbody>
$($tbodyBuilder.ToString())
        </tbody>
      </table>
    </div>
  </div>

  <script>
    function filterDashboard() {
      const q = document.getElementById('filterInput').value.trim().toLowerCase();
      const rows = document.querySelectorAll('#dashboardTable tbody tr');
      rows.forEach(tr => {
        if (!q) { tr.style.display = ''; return; }
        tr.style.display = tr.textContent.toLowerCase().includes(q) ? '' : 'none';
      });
    }
  </script>
</body>
</html>
"@
    [System.IO.File]::WriteAllText($htmlPath, $htmlContent, $utf8NoBom)

    return [PSCustomObject]@{
        TsvPath  = $tsvPath
        HtmlPath = $htmlPath
        JsonPath = $jsonPath
    }
}

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host " mediapluseV09 / Test-MediapulseV09 Runner" -ForegroundColor Cyan
Write-Host "==================================================" -ForegroundColor Cyan

# 1. Build mediapluseV09.exe if needed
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

$totalStopwatch = [System.Diagnostics.Stopwatch]::StartNew()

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

# 3. Execute mediapluseV09.exe (-format json)
$scanStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$jsonText = ($uniqueFiles -join [Environment]::NewLine) | & $ExePath -format json
$scanStopwatch.Stop()

if ($LASTEXITCODE -ne 0) {
    Write-Error "mediapluseV09.exe exited with code $LASTEXITCODE."
    exit 1
}

if ($RawJson) {
    Write-Output $jsonText
    exit 0
}

$records = @($jsonText | ConvertFrom-Json)

# 4. Build dashboard-aligned rows
$rows = foreach ($r in $records) {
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

$totalStopwatch.Stop()
$elapsedSec = [Math]::Round($totalStopwatch.Elapsed.TotalSeconds, 2)
$engineSec  = [Math]::Round($scanStopwatch.Elapsed.TotalSeconds, 2)

# 5. Export TSV, HTML, and JSON simultaneously
if (-not [string]::IsNullOrWhiteSpace($OutputTsv)) {
    $defaultHeaders = @(
        "FullName","Size_MB","Duration","Camera_model","Container",
        "Resolution","FPS","V_Codec","V_Bitrate_kbps","Color_Space","HDR_Mode",
        "A_Codec","A_Bitrate_kbps","A_SampleRate",
        "YT_Ready_Mode","YT_Progressive","YT_CFR","YT_Audio_48k"
    )
    $exported = Export-MediapulseReports `
        -Rows @($rows) `
        -BaseOutputPath $OutputTsv `
        -ScannedTarget ($TargetPaths -join ", ") `
        -ElapsedSeconds $elapsedSec `
        -DefaultHeaders $defaultHeaders

    Write-Host "  TSV  : $($exported.TsvPath)"  -ForegroundColor Cyan
    Write-Host "  HTML : $($exported.HtmlPath)" -ForegroundColor Cyan
    Write-Host "  JSON : $($exported.JsonPath)" -ForegroundColor Cyan
}

# 6. Display table for small runs or when -ShowTable is explicitly passed
if ($ShowTable -or $rows.Count -le 50) {
    $rows | Format-Table -AutoSize -Wrap
}

Write-Host ("Completed: {0} files scanned in {1}s (Go engine: {2}s)" -f $rows.Count, $elapsedSec, $engineSec) -ForegroundColor Green