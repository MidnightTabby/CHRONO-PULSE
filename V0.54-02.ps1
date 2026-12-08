[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$Path = ".",

    [Parameter(Mandatory = $false)]
    [string]$OutPath = ".",

    [Parameter(Mandatory = $false)]
    [ValidateSet("Sync", "Dashboard")]
    [string]$Mode = "Dashboard",

    [Parameter(Mandatory = $false)]
    [ValidateSet("Light", "Dark", "Auto")]
    [string]$Theme = "Light",

    [Parameter(Mandatory = $false)]
    [string]$HelperPath = "",

    [Parameter(Mandatory = $false)]
    [int]$BatchSize = 100,

    [Parameter(Mandatory = $false)]
    [int]$Workers = 8,

    [Parameter(Mandatory = $false)]
    [int]$Tolerance = 30,

    [Parameter(Mandatory = $false)]
    [switch]$Recursive,

    [Parameter(Mandatory = $false)]
    [switch]$Fast,

    [Parameter(Mandatory = $false)]
    [switch]$AudioCheck,

    [switch]$Sha256,

    [Parameter(Mandatory = $false)]
    [switch]$SelfContained,

    [Parameter(Mandatory = $false)]
    [switch]$Open,

    [Parameter(Mandatory = $false)]
    [switch]$ConsoleLog,

    [Parameter(Mandatory = $false)]
    [switch]$TraceLog,

    [Parameter(Mandatory = $false)]
    [string]$LogPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ScriptVersion = "0.54"
$ScriptRelease = "0.54-02"
$TargetMeasuredDb = -16.0
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

function Get-MpMaxSafeRows {
    $totalGb = 16.0
    $freeGb  = 8.0
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($cs.TotalPhysicalMemory) {
            $totalGb = [Math]::Round($cs.TotalPhysicalMemory / 1GB, 2)
        }
        if ($os.FreePhysicalMemory) {
            $freeGb = [Math]::Round(($os.FreePhysicalMemory * 1KB) / 1GB, 2)
        }
    } catch {
    }

    if ($totalGb -le 8.5 -or $freeGb -lt 2.5) {
        return [PSCustomObject]@{ MaxSafeRows = 1600; TotalRamGb = $totalGb; FreeRamGb = $freeGb }
    } elseif ($totalGb -ge 31.0) {
        return [PSCustomObject]@{ MaxSafeRows = 14600; TotalRamGb = $totalGb; FreeRamGb = $freeGb }
    } else {
        return [PSCustomObject]@{ MaxSafeRows = 4600; TotalRamGb = $totalGb; FreeRamGb = $freeGb }
    }
}

$script:MemProfile = Get-MpMaxSafeRows
$script:MaxSafeRows = [int]$script:MemProfile.MaxSafeRows

$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::InputEncoding  = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

if ($BatchSize -lt 1) { $BatchSize = 100 }
if ($Workers -lt 1)   { $Workers = 1 }

$script:LangDict = @{}
$script:SelectedLang = "en"
$script:LangSource = "built-in (English)"

$langCandidates = @(Get-ChildItem -LiteralPath $ScriptDir -Filter "*.lang.json" -File -ErrorAction SilentlyContinue | Sort-Object Name)
$jaCandidate = $langCandidates | Where-Object { $_.Name -ieq "ja.lang.json" -or $_.Name -ieq "out_ja.lang.json" } | Select-Object -First 1
if ($null -eq $jaCandidate -and $langCandidates.Count -gt 0) {
    $jaCandidate = $langCandidates[0]
}

if ($null -ne $jaCandidate) {
    try {
        $rawLang = Get-Content -LiteralPath $jaCandidate.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $rawLang) {
            foreach ($prop in $rawLang.PSObject.Properties) {
                $k = [string]$prop.Name
                $v = [string]$prop.Value
                if (-not [string]::IsNullOrWhiteSpace($k) -and -not [string]::IsNullOrWhiteSpace($v)) {
                    $script:LangDict[$k] = $v
                }
            }
            if ($script:LangDict.Count -gt 0) {
                if ($jaCandidate.Name -match "^(?i)(?:out_)?([a-zA-Z0-9_-]+)\.lang\.json$") {
                    $script:SelectedLang = $Matches[1].ToLowerInvariant()
                } else {
                    $script:SelectedLang = "custom"
                }
                $script:LangSource = $jaCandidate.Name
            }
        }
    } catch {
        $script:LangDict = @{}
        $script:SelectedLang = "en"
        $script:LangSource = "built-in (English; parse error: $($_.Exception.Message))"
    }
}

function T([Parameter(Mandatory = $true)][string]$EnglishText) {
    if ($script:LangDict.ContainsKey($EnglishText)) {
        return $script:LangDict[$EnglishText]
    }
    return $EnglishText
}

$globalSw = [System.Diagnostics.Stopwatch]::StartNew()
$lastStepMs = [double]0
$logBuffer = [System.Collections.Generic.List[string]]::new()

function Write-MpLog {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet("INFO", "DEBUG", "WARN", "ERROR")][string]$Level = "INFO"
    )
    if ($Level -eq "DEBUG" -and (-not $TraceLog.IsPresent) -and ($VerbosePreference -eq "SilentlyContinue")) {
        return
    }
    $now = Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"
    $elapsedMs = $globalSw.Elapsed.TotalMilliseconds
    $deltaMs = $elapsedMs - $script:lastStepMs
    $script:lastStepMs = $elapsedMs

    $line = "[{0}] [{1,-5}] [+{2,9:N1}ms | Δ{3,8:N1}ms] [{4}] {5}" -f $now, $Level, $elapsedMs, $deltaMs, $Stage, $Message
    [void]$script:logBuffer.Add($line)

    if ($ConsoleLog.IsPresent) {
        switch ($Level) {
            "WARN"  { Write-Warning $line }
            "ERROR" { Write-Error $line -ErrorAction Continue }
            default { Write-Host $line }
        }
    }
}

function Flush-MpLog {
    param([string]$OutFilePath)
    if ([string]::IsNullOrWhiteSpace($OutFilePath)) { return }
    try {
        $dir = Split-Path -Parent $OutFilePath
        if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not (Test-Path -LiteralPath $dir))) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        [System.IO.File]::WriteAllLines($OutFilePath, $script:logBuffer, $utf8NoBom)
    } catch {
        Write-Warning "Failed to write debug log to '$OutFilePath': $($_.Exception.Message)"
    }
}

function Resolve-TargetPathClean {
    param([Parameter(Mandatory = $true)][string]$RawPath)
    if (-not (Test-Path -LiteralPath $RawPath)) {
        throw "Path not found: $RawPath"
    }
    $resolved = (Resolve-Path -LiteralPath $RawPath).ProviderPath
    if ($resolved -like "Microsoft.PowerShell.Core\FileSystem::*") {
        $resolved = $resolved.Substring("Microsoft.PowerShell.Core\FileSystem::".Length)
    }
    return $resolved
}

function Resolve-HelperExe {
    param([string]$Explicit, [string]$Base)
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        if (Test-Path -LiteralPath $Explicit -PathType Leaf) {
            return (Resolve-Path -LiteralPath $Explicit).ProviderPath
        }
        throw "Specified HelperPath not found: $Explicit"
    }
    $names = @(
        "mediapulse-helper-v054-02.exe",
        "mediapulse-helper-v054-01.exe",
        "mediapulse-helper-v054.exe",
        "mediapulse-helper-v053-07.exe",
        "mediapulse-helper-v053-06.exe",
        "mediapulse-helper-v053-05.exe",
        "mediapulse-helper-v053-04.exe",
        "mediapulse-helper-v053-03.exe",
        "mediapulse-helper-v053-02.exe",
        "mediapulse-helper-v053-01.exe",
        "mediapulse-helper-v053.exe",
        "mediapulse-helper.exe"
    )
    foreach ($d in @($Base, (Get-Location).Path) | Select-Object -Unique) {
        foreach ($n in $names) {
            $p = Join-Path $d $n
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                return (Resolve-Path -LiteralPath $p).ProviderPath
            }
        }
    }
    return ""
}

function Resolve-HelperVersionText {
    param([string]$HelperExePath)
    if ([string]::IsNullOrWhiteSpace($HelperExePath) -or (-not (Test-Path -LiteralPath $HelperExePath -PathType Leaf))) {
        return "Ver.54.02"
    }
    try {
        $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($HelperExePath)
        $cand = ""
        if ($vi -and (-not [string]::IsNullOrWhiteSpace([string]$vi.ProductVersion))) {
            $cand = ([string]$vi.ProductVersion).Trim()
        } elseif ($vi -and (-not [string]::IsNullOrWhiteSpace([string]$vi.FileVersion))) {
            $cand = ([string]$vi.FileVersion).Trim()
        }
        if (-not [string]::IsNullOrWhiteSpace($cand)) {
            $cleanVer = ($cand -replace "^(?i)v(?:er\.?)?\s*", "") -replace "\+.*$", ""
            if ($cleanVer -match "^(\d+)\.(\d+)\.(\d+)\.(\d+)$") {
                $maj = [int]$Matches[1]
                $min = [int]$Matches[2]
                $bld = [int]$Matches[3]
                $rev = [int]$Matches[4]
                if ($bld -eq 0 -and $rev -eq 0) {
                    return ("Ver.{0}.{1:00}" -f $maj, $min)
                }
                return ("Ver.{0}.{1:00}.{2}" -f $maj, $min, $bld)
            }
            if ($cleanVer -match "^(\d+)\.(\d+)(?:\.(\d+))?$") {
                $maj = [int]$Matches[1]
                $min = [int]$Matches[2]
                if ($Matches[3]) {
                    return ("Ver.{0}.{1:00}.{2}" -f $maj, $min, [int]$Matches[3])
                }
                return ("Ver.{0}.{1:00}" -f $maj, $min)
            }
            return "Ver." + $cleanVer
        }
    } catch {}
    $leaf = [System.IO.Path]::GetFileNameWithoutExtension($HelperExePath)
    if ($leaf -match "(?i)v(\d+)\.(\d+)[-_](\d+)") {
        return ("Ver.{0}.{1:00}.{2}" -f [int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
    }
    if ($leaf -match "(?i)v0?(\d)(\d)[-_](\d+)") {
        return ("Ver.{0}.{1:00}.{2}" -f [int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
    }
    return "Ver.54.02"
}

function Get-ObjProp {
    param(
        [AllowNull()][object]$Obj,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()][object]$Default = $null
    )
    if ($null -eq $Obj) { return $Default }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $Default }
    return $prop.Value
}

function Get-GoogleSheetConfig {
    param([Parameter(Mandatory = $true)][string]$BaseDir)
    $defaultObj = [PSCustomObject]@{
        Found         = $false
        Enabled       = $false
        SpreadsheetId = "1u060uCfHUrXUemO6JN3kpUfYvMYdSo-tLtYcvj_EPAw"
        WebAppUrl     = ""
        Mode          = "new_sheet"
        ChunkSize     = 1000
        ConfigPath    = ""
    }
    $cfgPath = Join-Path $BaseDir "mediapulse_gsheet.json"
    if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) {
        return $defaultObj
    }
    try {
        $raw = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $raw) { return $defaultObj }
        $enVal = Get-ObjProp $raw "enabled" $true
        $enabled = if ($enVal -is [bool]) { $enVal } else { ([string]$enVal).Trim().ToLowerInvariant() -in @("true", "1", "yes") }
        $ssId = ([string](Get-ObjProp $raw "spreadsheetId" "1u060uCfHUrXUemO6JN3kpUfYvMYdSo-tLtYcvj_EPAw")).Trim()
        if ([string]::IsNullOrWhiteSpace($ssId)) {
            $ssId = "1u060uCfHUrXUemO6JN3kpUfYvMYdSo-tLtYcvj_EPAw"
        }
        $url = ([string](Get-ObjProp $raw "webAppUrl" "")).Trim()
        $mode = ([string](Get-ObjProp $raw "mode" "new_sheet")).Trim()
        $chunk = [int](Get-ObjProp $raw "chunkSize" 1000)
        if ($chunk -lt 1) { $chunk = 1000 }

        return [PSCustomObject]@{
            Found         = $true
            Enabled       = ($enabled -and (-not [string]::IsNullOrWhiteSpace($url)))
            SpreadsheetId = $ssId
            WebAppUrl     = $url
            Mode          = $mode
            ChunkSize     = $chunk
            ConfigPath    = $cfgPath
        }
    } catch {
        Write-MpLog -Stage "GSHEET_CFG" -Message "Failed to parse mediapulse_gsheet.json: $($_.Exception.Message)" -Level "WARN"
        return $defaultObj
    }
}

$script:HtmlEncCache = [System.Collections.Generic.Dictionary[string, string]]::new(4096, [System.StringComparer]::Ordinal)
function Html-Enc([AllowNull()][object]$v) {
    if ($null -eq $v) { return "" }
    $s = [string]$v
    if ($s.Length -eq 0) { return "" }
    $cached = ""
    if ($script:HtmlEncCache.TryGetValue($s, [ref]$cached)) {
        return $cached
    }
    $enc = [System.Net.WebUtility]::HtmlEncode($s)
    if ($script:HtmlEncCache.Count -lt 65536) {
        $script:HtmlEncCache[$s] = $enc
    }
    return $enc
}

function Tsv-Clean([AllowNull()][object]$v) {
    if ($null -eq $v) { return "" }
    return (([string]$v) -replace "[`r`n`t]+", " ").Trim()
}

function Test-IsNaOrUnknown([AllowNull()][string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return $false }
    $s = $raw.Trim()
    return ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase))
}

function ConvertTo-DbNumber([AllowNull()][string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $s = $raw.Trim()
    if (Test-IsNaOrUnknown $s -or $s -eq "-") { return $null }
    $numStr = ($s -replace "[^\d\.\-\+]", "")
    $val = 0.0
    if ([double]::TryParse($numStr, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$val)) {
        return $val
    }
    return $null
}

function Format-TargetGainDbText([AllowNull()][string]$measuredRaw, [double]$targetDb) {
    if ([string]::IsNullOrWhiteSpace($measuredRaw)) { return "n/a" }
    $s = $measuredRaw.Trim()
    if ($s -eq "-") { return "-" }
    if (Test-IsNaOrUnknown $s) { return "n/a" }
    $m = ConvertTo-DbNumber $s
    if ($null -eq $m) { return "n/a" }
    $diff = [Math]::Round($targetDb - $m, 1)
    if ($diff -eq 0.0) { $diff = 0.0 }
    $sign = if ($diff -gt 0) { "+" } else { "" }
    return ($sign + $diff.ToString("0.0", [System.Globalization.CultureInfo]::InvariantCulture) + " dB")
}

function Test-IsPortraitResolution([AllowNull()][string]$res) {
    if ([string]::IsNullOrWhiteSpace($res)) { return $false }
    if ($res.Trim() -match "^(\d+)\s*x\s*(\d+)$") {
        $w = [int]$Matches[1]
        $h = [int]$Matches[2]
        return ($w -gt 0 -and $h -gt 0 -and $h -gt $w)
    }
    return $false
}

$script:TextOrNaCache = [System.Collections.Generic.Dictionary[string, string]]::new(2048, [System.StringComparer]::Ordinal)
function Format-TextOrNaCell([AllowNull()][string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:TextOrNaCache.TryGetValue($s, [ref]$cached)) { return $cached }
    $res = if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } else {
        Html-Enc $s
    }
    if ($script:TextOrNaCache.Count -lt 32768) { $script:TextOrNaCache[$s] = $res }
    return $res
}

function Get-SyncMatchClass([string]$syncStatus, [string]$matchKind) {
    $kindKey = if ($matchKind -eq "modified") { "modified" } else { "created" }
    switch ($syncStatus.Trim().ToUpperInvariant()) {
        "LOCKED"  { return "dt-match-$kindKey-locked" }
        "PARTIAL" { return "dt-match-$kindKey-partial" }
        default   { return "dt-match-$kindKey-draft" }
    }
}

$script:ResolvedDateCache = [System.Collections.Generic.Dictionary[string, string]]::new(4096, [System.StringComparer]::Ordinal)
function Format-ResolvedDateCell(
    [AllowNull()][string]$raw,
    [string]$matchClass,
    [string]$syncStatus = "DRIFT",
    [string]$matchKind = "created"
) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $key = "$s|$matchClass|$syncStatus|$matchKind"
    $cached = ""
    if ($script:ResolvedDateCache.TryGetValue($key, [ref]$cached)) { return $cached }

    $res = if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } elseif ($s -eq "-") {
        "<span class='muted'>-</span>"
    } else {
        $syncMatchCls = Get-SyncMatchClass -syncStatus $syncStatus -matchKind $matchKind
        "<span class='$matchClass $syncMatchCls'>" + (Html-Enc $s) + "</span>"
    }
    if ($script:ResolvedDateCache.Count -lt 32768) { $script:ResolvedDateCache[$key] = $res }
    return $res
}

$script:DateCompareCache = [System.Collections.Generic.Dictionary[string, string]]::new(4096, [System.StringComparer]::Ordinal)
function Format-DateCompareCell(
    [AllowNull()][string]$raw,
    [AllowNull()][string]$primeRef,
    [string]$matchClass,
    [string]$syncStatus = "DRIFT",
    [string]$matchKind = "created"
) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $p = if ($null -eq $primeRef) { "" } else { $primeRef.Trim() }
    $key = "$s|$p|$matchClass|$syncStatus|$matchKind"
    $cached = ""
    if ($script:DateCompareCache.TryGetValue($key, [ref]$cached)) { return $cached }

    $res = ""
    if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        $res = "<span class='na-val dt-cand-italic'>" + (Html-Enc $s) + "</span>"
    } elseif ($s -eq "-") {
        $res = "<span class='muted dt-cand-italic'>-</span>"
    } elseif ($p.Length -gt 0 -and $p -ne "-" -and -not $p.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -and -not $p.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase) -and $s -eq $p) {
        $syncMatchCls = Get-SyncMatchClass -syncStatus $syncStatus -matchKind $matchKind
        $res = "<span class='$matchClass $syncMatchCls'>" + (Html-Enc $s) + "</span>"
    } else {
        $res = "<span class='dt-cand-italic'>" + (Html-Enc $s) + "</span>"
    }
    if ($script:DateCompareCache.Count -lt 32768) { $script:DateCompareCache[$key] = $res }
    return $res
}

function Format-NameParsedCell([AllowNull()][string]$raw, [AllowNull()][string]$primeRef, [string]$matchClass, [string]$syncStatus = "DRIFT", [string]$matchKind = "created") {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    if ($s -eq "-" -or $s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        return ""
    }
    return (Format-DateCompareCell $s $primeRef $matchClass $syncStatus $matchKind)
}

$script:ToolPatterns = @(
    @{ Pattern = "^(google/video|Google/Video|Google\s+Video)(.*)$"; Badge = "google/video" },
    @{ Pattern = "^(Linux|linux)(.*)$";                                Badge = "Linux"        },
    @{ Pattern = "^(R1AA|r1aa)(.*)$";                                  Badge = "R1AA"         },
    @{ Pattern = "^(ACDSee|acdsee)(.*)$";                              Badge = "ACDSee"       },
    @{ Pattern = "^(Adobe\s+Photoshop|Photoshop|PhotoShop)(.*)$";    Badge = "PhotoShop"    },
    @{ Pattern = "^(Lavf)(.*)$";                                       Badge = "Lavf"         },
    @{ Pattern = "^(LAME)(.*)$";                                       Badge = "LAME"         },
    @{ Pattern = "^(Fraunhofer|FhG)(.*)$";                              Badge = "Fraunhofer"   },
    @{ Pattern = "^(FFmpeg)(.*)$";                                     Badge = "FFmpeg"       },
    @{ Pattern = "^(HandBrake)(.*)$";                                  Badge = "HandBrake"    },
    @{ Pattern = "^(Adobe\s+Premiere)(.*)$";                            Badge = "Premiere"     },
    @{ Pattern = "^(DaVinci\s+Resolve)(.*)$";                           Badge = "Resolve"      },
    @{ Pattern = "^(Final\s+Cut\s+Pro)(.*)$";                           Badge = "FCP"          },
    @{ Pattern = "^(CapCut)(.*)$";                                     Badge = "CapCut"       },
    @{ Pattern = "^(iMovie)(.*)$";                                     Badge = "iMovie"       },
    @{ Pattern = "^(OBS\s+Studio)(.*)$";                                Badge = "OBS"          },
    @{ Pattern = "^(AVC\s+Coding)(.*)$";                                Badge = "AVC Coding"   },
    @{ Pattern = "^(H\.?264)(.*)$";                                     Badge = "H.264"        },
    @{ Pattern = "^(HEVC|H\.?265)(.*)$";                                Badge = "HEVC"         }
)

$script:EncoderToolCache = [System.Collections.Generic.Dictionary[string, string]]::new(1024, [System.StringComparer]::Ordinal)
function Format-EncoderToolCell([AllowNull()][string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:EncoderToolCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = ""
    if (Test-IsNaOrUnknown $s -or $s -eq "-") {
        $res = ""
    } elseif ($s -match "^(?:[\?]+)\s*(-V0 .*)$") {
        $fwSpace = [string][char]0x3000
        $encSetting = ([string]$Matches[1]).Trim()
        $fullLame = "LAME3.100${fwSpace}${encSetting}"
        $res = "<span class='badge badge-cam' title='" + (Html-Enc $fullLame) + "'>LAME</span>" + (Html-Enc ("3.100${fwSpace}${encSetting}"))
    } else {
        $matched = $false
        foreach ($tp in $script:ToolPatterns) {
            if ($s -match $tp.Pattern) {
                $suffix = [string]$Matches[2]
                $res = "<span class='badge badge-cam' title='" + (Html-Enc $s) + "'>" + (Html-Enc $tp.Badge) + "</span>" + (Html-Enc $suffix)
                $matched = $true
                break
            }
        }
        if (-not $matched) {
            $res = Html-Enc $s
        }
    }

    if ($script:EncoderToolCache.Count -lt 16384) { $script:EncoderToolCache[$s] = $res }
    return $res
}

function Get-KindBadgeClass([string]$kind) {
    if ([string]::IsNullOrWhiteSpace($kind)) { return "badge-kind-other" }
    switch ($kind.Trim().ToLowerInvariant()) {
        "video"    { return "badge-kind-video" }
        "image"    { return "badge-kind-image" }
        "audio"    { return "badge-kind-audio" }
        "document" { return "badge-kind-doc" }
        default    { return "badge-kind-other" }
    }
}

function Get-SyncBadgeClass([string]$status) {
    if ([string]::IsNullOrWhiteSpace($status)) { return "badge-sync-drift" }
    switch ($status.Trim().ToUpperInvariant()) {
        "LOCKED"  { return "badge-sync-locked" }
        "PARTIAL" { return "badge-sync-partial" }
        default   { return "badge-sync-drift" }
    }
}

$script:KindContainerCache = [System.Collections.Generic.Dictionary[string, string]]::new(256, [System.StringComparer]::Ordinal)
function Format-KindContainerCell([string]$kind, [string]$container) {
    $k = if ([string]::IsNullOrWhiteSpace($kind)) { "unknown" } else { $kind.Trim().ToLowerInvariant() }
    $cRaw = if ([string]::IsNullOrWhiteSpace($container)) { "" } else { $container.Trim().ToLowerInvariant() }
    $key = "$k|$cRaw"
    $cached = ""
    if ($script:KindContainerCache.TryGetValue($key, [ref]$cached)) { return $cached }

    $label = if (-not [string]::IsNullOrWhiteSpace($cRaw) -and $cRaw -notin @("n/a", "unknown", "-")) {
        "$k/$cRaw"
    } else {
        $k
    }
    $cls = Get-KindBadgeClass $k
    $res = "<span class='badge $cls'>" + (Html-Enc $label) + "</span>"
    $script:KindContainerCache[$key] = $res
    return $res
}

function Normalize-VCodecBadge([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw) -or $raw -in @("n/a", "unknown", "-")) {
        return ""
    }
    $low = $raw.Trim().ToLowerInvariant()
    switch -Regex ($low) {
        "^(h\.?264|avc[1-4]?|x264)$" { return "H.264" }
        "^(h\.?265|hevc|hev1|hvc1|x265)$" { return "H.265/HEVC" }
        "^av01$" { return "AV1" }
        "^vp0?9$" { return "VP9" }
        "^mpeg2video$" { return "MPEG-2" }
        default { return $raw.Trim() }
    }
}

$script:VCodecCellCache = [System.Collections.Generic.Dictionary[string, string]]::new(256, [System.StringComparer]::Ordinal)
function Format-VideoCodecCell([AllowNull()][string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "<span class='muted'>-</span>" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:VCodecCellCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } else {
        $vcNorm = Normalize-VCodecBadge $s
        if ($vcNorm) { "<span class='badge badge-codec'>" + (Html-Enc $vcNorm) + "</span>" } else { "<span class='muted'>-</span>" }
    }
    $script:VCodecCellCache[$s] = $res
    return $res
}

$script:VBitrateCache = [System.Collections.Generic.Dictionary[string, string]]::new(2048, [System.StringComparer]::Ordinal)
function Format-VideoBitrateCell([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:VBitrateCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = ""
    if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        $res = "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } elseif ($s -eq "-") {
        $res = "<span class='muted'>-</span>"
    } else {
        $num = 0.0
        $clean = ($s -replace "[^\d\.\-]", "")
        if ([double]::TryParse($clean, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$num)) {
            $mbps = $num / 1000.0
            $formatted = $mbps.ToString("0.00", [System.Globalization.CultureInfo]::InvariantCulture) + " Mbps"
            $res = Html-Enc $formatted
        } else {
            $res = Html-Enc $s
        }
    }
    if ($script:VBitrateCache.Count -lt 32768) { $script:VBitrateCache[$s] = $res }
    return $res
}

$script:ACodecCache = [System.Collections.Generic.Dictionary[string, string]]::new(256, [System.StringComparer]::Ordinal)
function Format-AudioCodecBadge([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:ACodecCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } elseif ($s -eq "-") {
        "<span class='muted'>-</span>"
    } else {
        "<span class='badge badge-violet'>" + (Html-Enc $s) + "</span>"
    }
    $script:ACodecCache[$s] = $res
    return $res
}

$script:ABitrateCache = [System.Collections.Generic.Dictionary[string, string]]::new(1024, [System.StringComparer]::Ordinal)
function Format-AudioBitrateCell([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:ABitrateCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = ""
    if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        $res = "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } elseif ($s -eq "-") {
        $res = "<span class='muted'>-</span>"
    } else {
        $num = 0.0
        $clean = ($s -replace "[^\d\.\-]", "")
        if ([double]::TryParse($clean, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$num)) {
            $rounded = [Math]::Round($num)
            $formatted = $rounded.ToString("#,0", [System.Globalization.CultureInfo]::InvariantCulture) + " kbps"
            $res = Html-Enc $formatted
        } else {
            $res = Html-Enc $s
        }
    }
    if ($script:ABitrateCache.Count -lt 16384) { $script:ABitrateCache[$s] = $res }
    return $res
}

$script:ASampleRateCache = [System.Collections.Generic.Dictionary[string, string]]::new(256, [System.StringComparer]::Ordinal)
function Format-AudioSampleRateBadge([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:ASampleRateCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = ""
    if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        $res = "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } elseif ($s -eq "-") {
        $res = "<span class='muted'>-</span>"
    } else {
        $num = 0.0
        $clean = ($s -replace "[^\d\.\-]", "")
        if ([double]::TryParse($clean, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$num)) {
            $khz = if ($num -ge 1000.0) { $num / 1000.0 } else { $num }
            $khzStr = if ([Math]::Abs($khz - [Math]::Round($khz)) -lt 0.001) {
                ([int][Math]::Round($khz)).ToString([System.Globalization.CultureInfo]::InvariantCulture) + "K"
            } else {
                $khz.ToString("0.###", [System.Globalization.CultureInfo]::InvariantCulture) + "K"
            }
            $res = "<span class='badge badge-violet'>" + (Html-Enc $khzStr) + "</span>"
        } else {
            $res = "<span class='badge badge-violet'>" + (Html-Enc $s) + "</span>"
        }
    }
    $script:ASampleRateCache[$s] = $res
    return $res
}

function Format-ReplayGainBadge([string]$raw, [string]$trackRg, [string]$albumRg) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        return "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    }
    if ($s -eq "-") {
        return "<span class='muted'>-</span>"
    }
    $tip = "Track: $trackRg | Album: $albumRg"
    return "<span class='badge badge-violet' title='" + (Html-Enc $tip) + "'>" + (Html-Enc $s) + "</span>"
}

function Format-AudioDbCell([string]$raw, [string]$audioFlag) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        return "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    }
    if ($s -eq "-") {
        return "<span class='muted'>-</span>"
    }
    $flagUp = if ([string]::IsNullOrWhiteSpace($audioFlag)) { "" } else { $audioFlag.Trim().ToUpperInvariant() }
    if ($flagUp -eq "MUTE-VOL") {
        return "<span class='badge badge-warn'>" + (Html-Enc $s) + "</span>"
    }
    if ($flagUp -eq "LOW-VOL") {
        return "<span class='badge badge-cam'>" + (Html-Enc $s) + "</span>"
    }
    return (Html-Enc $s)
}

function Format-GainAdjustCell([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        return "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    }
    if ($s -eq "-") {
        return "<span class='muted'>-</span>"
    }
    return (Html-Enc $s)
}

$script:ColorSpaceCache = [System.Collections.Generic.Dictionary[string, string]]::new(256, [System.StringComparer]::Ordinal)
function Format-ColorSpaceBadge([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:ColorSpaceCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } elseif ($s -eq "-") {
        "<span class='muted'>-</span>"
    } else {
        "<span class='badge badge-codec'>" + (Html-Enc $s) + "</span>"
    }
    $script:ColorSpaceCache[$s] = $res
    return $res
}

$script:HdrModeCache = [System.Collections.Generic.Dictionary[string, string]]::new(128, [System.StringComparer]::Ordinal)
function Format-HdrModeBadge([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:HdrModeCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = ""
    if ($s.Equals("n/a", [System.StringComparison]::OrdinalIgnoreCase) -or $s.Equals("unknown", [System.StringComparison]::OrdinalIgnoreCase)) {
        $res = "<span class='na-val'>" + (Html-Enc $s) + "</span>"
    } elseif ($s -eq "-") {
        $res = "<span class='muted'>-</span>"
    } else {
        $low = $s.ToLowerInvariant()
        if ($low -in @("sdr", "none", "false", "off")) {
            $res = "<span class='badge badge-kind'>" + (Html-Enc $s) + "</span>"
        } else {
            $res = "<span class='badge badge-hdr'>" + (Html-Enc $s) + "</span>"
        }
    }
    $script:HdrModeCache[$s] = $res
    return $res
}

function Normalize-YtTierBadgeLabel([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $low = $s.ToLowerInvariant()

    if ($low -match "4320p|8k")  { return "4320p (8K)" }
    if ($low -match "2160p|4k")  { return "2160p (4K)" }
    if ($low -match "1440p|2k")  { return "1440p (2K)" }
    if ($low -match "1080p")     { return "1080p" }
    if ($low -match "720p")      { return "720p" }
    if ($low -match "480p")      { return "480p" }
    if ($low -match "360p")      { return "360p" }
    if ($low -match "240p")      { return "240p" }
    if ($low -match "144p")      { return "144p" }

    return ""
}

$script:YtModeCache = [System.Collections.Generic.Dictionary[string, string]]::new(256, [System.StringComparer]::Ordinal)
function Format-YtReadyModeBadge(
    [string]$raw,
    [string]$codecTier = "",
    [string]$vProfile = "",
    [string]$vLevel = "",
    [string]$vCodec = ""
) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    if (Test-IsNaOrUnknown $s -or $s -eq "-") { return "" }

    $low = $s.ToLowerInvariant()
    if ($low -match "^not\s*ready$" -or $low -match "not|false|unready|fail|no") {
        return ""
    }

    $badgeLabel = Normalize-YtTierBadgeLabel $s
    if ([string]::IsNullOrWhiteSpace($badgeLabel)) { return "" }

    $key = "$badgeLabel|$codecTier|$vProfile|$vLevel|$vCodec"
    $cached = ""
    if ($script:YtModeCache.TryGetValue($key, [ref]$cached)) { return $cached }

    $tipParts = [System.Collections.Generic.List[string]]::new()
    [void]$tipParts.Add("YouTube Tier: $badgeLabel")
    if (-not [string]::IsNullOrWhiteSpace($vCodec) -and -not (Test-IsNaOrUnknown $vCodec) -and $vCodec.Trim() -ne "-") {
        [void]$tipParts.Add("Codec: $($vCodec.Trim())")
    }
    if (-not [string]::IsNullOrWhiteSpace($vProfile) -and -not (Test-IsNaOrUnknown $vProfile) -and $vProfile.Trim() -ne "-") {
        [void]$tipParts.Add("Profile: $($vProfile.Trim())")
    }
    if (-not [string]::IsNullOrWhiteSpace($codecTier) -and -not (Test-IsNaOrUnknown $codecTier) -and $codecTier.Trim() -ne "-") {
        [void]$tipParts.Add("Tier: $($codecTier.Trim())")
    }
    if (-not [string]::IsNullOrWhiteSpace($vLevel) -and -not (Test-IsNaOrUnknown $vLevel) -and $vLevel.Trim() -ne "-") {
        [void]$tipParts.Add("Level: $($vLevel.Trim())")
    }
    $tipText = ($tipParts -join "`n")

    $res = "<span class='badge badge-ready' title='" + (Html-Enc $tipText) + "'>" + (Html-Enc $badgeLabel) + "</span>"
    if ($script:YtModeCache.Count -lt 16384) { $script:YtModeCache[$key] = $res }
    return $res
}

$script:YtBoolCache = [System.Collections.Generic.Dictionary[string, string]]::new(64, [System.StringComparer]::Ordinal)
function Format-YtBoolCell([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    if (Test-IsNaOrUnknown $s -or $s -eq "-") { return "" }
    $cached = ""
    if ($script:YtBoolCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $res = ""
    switch ($s.ToLowerInvariant()) {
        "true"  { $res = "<span class='badge badge-ready'>Ready</span>" }
        "false" { $res = "" }
        default { $res = "" }
    }
    if ($script:YtBoolCache.Count -lt 4096) { $script:YtBoolCache[$s] = $res }
    return $res
}

$script:CameraCache = [System.Collections.Generic.Dictionary[string, string]]::new(512, [System.StringComparer]::Ordinal)
function Format-CameraCell([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
    $s = $raw.Trim()
    $cached = ""
    if ($script:CameraCache.TryGetValue($s, [ref]$cached)) { return $cached }

    $low = $s.ToLowerInvariant()
    $res = ""
    if ($low -in @("n/a", "unknown", "n/s", "none", "-")) {
        $res = ""
    } else {
        $tokens = ($s -split "\s+") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        $dedup = [System.Collections.Generic.List[string]]::new()
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($tk in $tokens) {
            if ($seen.Add($tk)) { [void]$dedup.Add($tk) }
        }

        $baseTokens = [System.Collections.Generic.List[string]]::new()
        $detailTokens = [System.Collections.Generic.List[string]]::new()

        if ($dedup.Count -ge 2 -and $dedup[0] -match "^(Apple|Google|Sony|Canon|Nikon|Fujifilm|Panasonic|OM|Olympus|Ricoh|Leica|GoPro|DJI|Samsung|Xiaomi|ASUS|Sharp|Xperia)$") {
            [void]$baseTokens.Add($dedup[0])
            [void]$baseTokens.Add($dedup[1])
            for ($i = 2; $i -lt $dedup.Count; $i++) {
                [void]$detailTokens.Add($dedup[$i])
            }
        } else {
            [void]$baseTokens.Add($dedup[0])
            for ($i = 1; $i -lt $dedup.Count; $i++) {
                [void]$detailTokens.Add($dedup[$i])
            }
        }

        $compact = ($baseTokens -join "")
        $detail  = ($detailTokens -join " ")
        $title   = Html-Enc $s

        if ([string]::IsNullOrWhiteSpace($detail)) {
            $res = "<span class='badge badge-cam' title='$title'>" + (Html-Enc $compact) + "</span>"
        } else {
            $res = "<span class='badge badge-cam' title='$title'>" + (Html-Enc $compact) + "</span> <span class='cam-detail' title='$title'>" + (Html-Enc $detail) + "</span>"
        }
    }

    if ($script:CameraCache.Count -lt 16384) { $script:CameraCache[$s] = $res }
    return $res
}

$script:BadgeHtmlCache = [System.Collections.Generic.Dictionary[string, string]]::new(1024, [System.StringComparer]::Ordinal)
function Format-BadgesCellHtml([AllowNull()][object[]]$badges) {
    if ($null -eq $badges -or $badges.Count -eq 0) {
        return "<span class='muted'>-</span>"
    }
    $parts = [System.Collections.Generic.List[string]]::new($badges.Count)
    foreach ($b in $badges) {
        if ($null -eq $b) { continue }
        $rawCode = [string]$b.Code
        if ([string]::IsNullOrWhiteSpace($rawCode)) { continue }
        $rawTip = if ([string]::IsNullOrWhiteSpace([string]$b.Tooltip)) { $rawCode } else { [string]$b.Tooltip }

        $bKey = "$rawCode|$rawTip"
        $bSpan = ""
        if (-not $script:BadgeHtmlCache.TryGetValue($bKey, [ref]$bSpan)) {
            $bCodeUpper = $rawCode.ToUpperInvariant()
            $bLabel = switch ($bCodeUpper) {
                "EXIFTOOL"   { "EX" }
                "FFPROBE"    { "FP" }
                "FFMPEG"     { "FM" }
                "ITEXTSHARP" { "IT" }
                default      { $rawCode }
            }
            $bCls = if ($bCodeUpper -in @("MP", "MEDIAPULSE", "M-PLUSE")) {
                "badge badge-red"
            } elseif ($bCodeUpper -eq "EXIFTOOL") {
                "badge badge-orange"
            } elseif ($bCodeUpper -eq "FFPROBE") {
                "badge badge-yellow"
            } elseif ($bCodeUpper -eq "FFMPEG") {
                "badge badge-green"
            } elseif ($bCodeUpper -eq "ITEXTSHARP") {
                "badge badge-blue"
            } elseif ($bCodeUpper -eq "AUDIO") {
                "badge badge-green"
            } elseif ($bCodeUpper -eq "SHA256") {
                "badge badge-violet"
            } elseif ($bCodeUpper -eq "GPS") {
                "badge badge-gps"
            } elseif ($bCodeUpper -eq "MISSMATCH") {
                "badge badge-mismatch"
            } elseif ($bCodeUpper -eq "REPLAYGAIN") {
                "badge badge-violet"
            } elseif ($bCodeUpper -eq "LOW-VOL") {
                "badge badge-cam"
            } elseif ($bCodeUpper -eq "MUTE-VOL") {
                "badge badge-warn"
            } elseif ($bCodeUpper -eq "PORTRAIT") {
                "badge badge-indigo"
            } elseif ($bCodeUpper -eq "ATMOS") {
                "badge badge-atmos"
            } elseif ($bCodeUpper -eq "DOLBY 5.1" -or $bCodeUpper -eq "DOLBY5.1") {
                "badge badge-dolby51"
            } else {
                "badge"
            }
            $bSpan = "<span class='$bCls' title='" + (Html-Enc $rawTip) + "'>" + (Html-Enc $bLabel) + "</span>"
            if ($script:BadgeHtmlCache.Count -lt 16384) {
                $script:BadgeHtmlCache[$bKey] = $bSpan
            }
        }
        [void]$parts.Add($bSpan)
    }
    if ($parts.Count -eq 0) {
        return "<span class='muted'>-</span>"
    }
    return ($parts -join " ")
}

function Convert-RawStructBatch {
    param([object[]]$BatchRecords)

    $out = [System.Collections.Generic.List[object]]::new($BatchRecords.Count)
    foreach ($r in $BatchRecords) {
        if ($null -eq $r) { continue }

        $au  = Get-ObjProp $r "audit"
        $fe  = Get-ObjProp $r "fs_eval"
        $db  = Get-ObjProp $r "dashboard"
        $md  = Get-ObjProp $r "media"
        $at  = Get-ObjProp $r "audio_tags"
        $tag = Get-ObjProp $r "tag"
        $ext = Get-ObjProp $r "external"
        $fs  = Get-ObjProp $r "fs"
        $em  = Get-ObjProp $r "ext_mismatch"

        $emStatus = [string](Get-ObjProp $em "status" "")
        $emFormat = [string](Get-ObjProp $em "format" "")

        $rFileName  = [string](Get-ObjProp $r "file_name" "")
        $rFullName  = [string](Get-ObjProp $r "full_name" "")
        $rPath      = [string](Get-ObjProp $r "path" "")
        $dbFullName = [string](Get-ObjProp $db "full_name" "")

        $fileName = if (-not [string]::IsNullOrWhiteSpace($rFileName)) {
            $rFileName
        } elseif (-not [string]::IsNullOrWhiteSpace($dbFullName)) {
            [System.IO.Path]::GetFileName($dbFullName)
        } elseif (-not [string]::IsNullOrWhiteSpace($rPath)) {
            [System.IO.Path]::GetFileName($rPath)
        } else {
            ""
        }

        $fullName = if (-not [string]::IsNullOrWhiteSpace($rFullName)) {
            $rFullName
        } elseif (-not [string]::IsNullOrWhiteSpace($rPath)) {
            $rPath
        } elseif (-not [string]::IsNullOrWhiteSpace($dbFullName)) {
            $dbFullName
        } else {
            $fileName
        }

        $kind      = [string](Get-ObjProp $md "kind" "file")
        $subtype   = [string](Get-ObjProp $md "subtype" "unknown")
        $container = [string](Get-ObjProp $db "container" $subtype.ToUpperInvariant())

        $sizeMbRaw = [string](Get-ObjProp $db "size_mb" "0.00")
        $sizeLabel = if ($sizeMbRaw -match "MB$") { $sizeMbRaw } else { "$sizeMbRaw MB" }

        $tagShootObj  = Get-ObjProp $tag "shooting_dt"
        $tagCreateObj = Get-ObjProp $tag "create_dt"
        $extCreateObj = Get-ObjProp $ext "create_dt"
        $extModObj    = Get-ObjProp $ext "modified_dt"
        $fsCreateObj  = Get-ObjProp $fs "create_dt"
        $fsModObj     = Get-ObjProp $fs "modified_dt"

        $tShoot  = [string](Get-ObjProp $tagShootObj  "text" "n/a")
        $tCreate = [string](Get-ObjProp $tagCreateObj "text" "n/a")
        $eCreate = [string](Get-ObjProp $extCreateObj "text" "n/a")
        $eMod    = [string](Get-ObjProp $extModObj    "text" "n/a")
        $fCreate = [string](Get-ObjProp $fsCreateObj  "text" "n/a")
        $fMod    = [string](Get-ObjProp $fsModObj     "text" "n/a")

        $pCreate = [string](Get-ObjProp $fe "prime_candidate_create_dt" "n/a")
        $pMod    = [string](Get-ObjProp $fe "prime_candidate_modified_dt" "n/a")

        $auSync = [string](Get-ObjProp $au "sync_status" "")
        $feSync = [string](Get-ObjProp $fe "sync_state" "")
        $syncStatus = if (-not [string]::IsNullOrWhiteSpace($auSync)) {
            $auSync.ToUpperInvariant()
        } elseif (-not [string]::IsNullOrWhiteSpace($feSync)) {
            $feSync.ToUpperInvariant()
        } else {
            "DRIFT"
        }

        $res        = [string](Get-ObjProp $db "resolution"        (Get-ObjProp $md "resolution" "n/a"))
        $dur        = [string](Get-ObjProp $db "duration"          (Get-ObjProp $md "duration"   "n/a"))
        $fps        = [string](Get-ObjProp $db "fps"               "n/a")
        $vCodecRaw  = [string](Get-ObjProp $db "v_codec"           (Get-ObjProp $md "codec"      "n/a"))
        $vProfile   = [string](Get-ObjProp $db "v_profile"         (Get-ObjProp $md "profile"    ""))
        $codecTier  = [string](Get-ObjProp $db "codec_tier"        (Get-ObjProp $md "codec_tier" ""))
        $vLevel     = [string](Get-ObjProp $db "v_level"           (Get-ObjProp $md "level"      ""))
        $vBr        = [string](Get-ObjProp $db "v_bitrate_kbps"    "n/a")
        $cSpace     = [string](Get-ObjProp $db "color_space"       "n/a")
        $hdr        = [string](Get-ObjProp $db "hdr_mode"          "n/a")
        $aCodec     = [string](Get-ObjProp $db "a_codec"           "n/a")
        $aBr        = [string](Get-ObjProp $db "a_bitrate_kbps"    "n/a")
        $aSr        = [string](Get-ObjProp $db "a_sample_rate"     "n/a")
        $hasRg      = [string](Get-ObjProp $db "has_replay_gain"   "No")
        $rgTrack    = [string](Get-ObjProp $db "replay_gain_track" "n/a")
        $rgAlbum    = [string](Get-ObjProp $db "replay_gain_album" "n/a")
        $measuredDb = [string](Get-ObjProp $db "measured_db"       "n/a")
        $peakDb     = [string](Get-ObjProp $db "peak_db"           "n/a")
        $gainDb     = Format-TargetGainDbText $measuredDb $TargetMeasuredDb
        $audioFlag  = [string](Get-ObjProp $db "audio_flag"        "n/a")
        $ytMode     = [string](Get-ObjProp $db "yt_ready_mode"     "")
        $ytProg     = [string](Get-ObjProp $db "yt_progressive"    "")
        $ytCfr      = [string](Get-ObjProp $db "yt_cfr"            "")
        $yt48k      = [string](Get-ObjProp $db "yt_audio_48k"      "")
        $camRaw     = [string](Get-ObjProp $db "camera_model"      (Get-ObjProp $tag "writing_hardware" ""))
        $swRaw      = [string](Get-ObjProp $db "editing_software"  (Get-ObjProp $tag "editing_software" ""))

        $rgDisplay = if (-not [string]::IsNullOrWhiteSpace($rgTrack) -and -not (Test-IsNaOrUnknown $rgTrack) -and $rgTrack.Trim() -ne "-") {
            $rgTrack.Trim()
        } elseif (-not [string]::IsNullOrWhiteSpace($rgAlbum) -and -not (Test-IsNaOrUnknown $rgAlbum) -and $rgAlbum.Trim() -ne "-") {
            $rgAlbum.Trim()
        } else {
            "n/a"
        }

        $hasGps = [bool](Get-ObjProp $r "has_gps" (Get-ObjProp $md "has_gps" (Get-ObjProp $db "has_gps" $false)))

        $badgeList = [System.Collections.Generic.List[object]]::new()
        $seenBadge = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        $rawBadges = @()
        $atBadges = Get-ObjProp $at "badges"
        $rBadges  = Get-ObjProp $r "feature_badges"
        if ($null -ne $atBadges) { $rawBadges += @($atBadges) }
        if ($null -ne $rBadges)  { $rawBadges += @($rBadges) }

        foreach ($b in $rawBadges) {
            if ($null -eq $b) { continue }
            $code = ([string](Get-ObjProp $b "code" "")).Trim()
            $tip  = [string](Get-ObjProp $b "tooltip" $code)
            if (-not [string]::IsNullOrWhiteSpace($code) -and $seenBadge.Add($code.ToUpperInvariant())) {
                [void]$badgeList.Add([PSCustomObject]@{ Code = $code; Tooltip = $tip })
            }
        }
        if (Test-IsPortraitResolution $res) {
            if ($seenBadge.Add("PORTRAIT")) {
                [void]$badgeList.Add([PSCustomObject]@{ Code = "Portrait"; Tooltip = "Portrait orientation ($res)" })
            }
        }
        if ($hasRg -ieq "Yes" -and $seenBadge.Add("REPLAYGAIN")) {
            [void]$badgeList.Add([PSCustomObject]@{ Code = "ReplayGain"; Tooltip = "ReplayGain metadata present (Track: $rgTrack, Album: $rgAlbum)" })
        }
        if (-not [string]::IsNullOrWhiteSpace($emStatus) -and $seenBadge.Add("MISSMATCH")) {
            $mmTip = if ($emStatus -eq "UNKNOWN_SIGNATURE") {
                "Format Unknown"
            } elseif (-not [string]::IsNullOrWhiteSpace($emFormat)) {
                $emFormat
            } else {
                $emStatus
            }
            [void]$badgeList.Add([PSCustomObject]@{ Code = "Missmatch"; Tooltip = $mmTip })
        }
        if ($hasGps -and $seenBadge.Add("GPS")) {
            [void]$badgeList.Add([PSCustomObject]@{ Code = "GPS"; Tooltip = "GPS metadata present" })
        }
        if ($kind -eq "audio" -and -not [string]::IsNullOrWhiteSpace($res) -and $res -notin @("n/a", "unknown", "-")) {
            if ($seenBadge.Add("ALBUMART")) {
                [void]$badgeList.Add([PSCustomObject]@{ Code = "albumArt"; Tooltip = "Audio with embedded artwork/resolution ($res)" })
            }
        }
        $sha256Val = [string](Get-ObjProp $r "sha256" "")
        if ($AudioCheck.IsPresent -and -not [string]::IsNullOrWhiteSpace($gainDb) -and $gainDb -notin @("n/a", "-")) {
            if ($seenBadge.Add("AUDIO")) {
                [void]$badgeList.Add([PSCustomObject]@{ Code = "AUDIO"; Tooltip = "Gain: $gainDb" })
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($sha256Val) -and $seenBadge.Add("SHA256")) {
            [void]$badgeList.Add([PSCustomObject]@{ Code = "SHA256"; Tooltip = $sha256Val })
        }

        $mismatchBadgeObj = @($badgeList) | Where-Object { ([string]$_.Code).ToUpperInvariant() -eq "MISSMATCH" } | Select-Object -First 1
        $extMismatchTsv = if ($null -ne $mismatchBadgeObj) { [string]$mismatchBadgeObj.Tooltip } else { "" }

        [void]$out.Add([PSCustomObject]@{
            file_name                = $fileName
            sha256                   = $sha256Val
            full_name                = $fullName
            has_gps                  = $hasGps
            ext_mismatch_tsv         = $extMismatchTsv
            kind                     = $kind
            subtype                  = $subtype
            container                = $container
            size_label               = $sizeLabel
            sync_status              = $syncStatus
            prime_candidate_created  = $pCreate
            prime_candidate_modified = $pMod
            tag_shooting_dt          = $tShoot
            tag_create_dt            = $tCreate
            ext_create_dt            = $eCreate
            ext_modify_dt            = $eMod
            fs_created_dt            = $fCreate
            fs_modified_dt           = $fMod
            badges                   = $badgeList.ToArray()
            duration                 = $dur
            resolution               = $res
            fps                      = $fps
            v_codec                  = $vCodecRaw
            v_profile                = $vProfile
            codec_tier               = $codecTier
            v_level                  = $vLevel
            v_bitrate_kbps           = $vBr
            color_space              = $cSpace
            hdr_mode                 = $hdr
            a_codec                  = $aCodec
            a_bitrate_kbps           = $aBr
            a_sample_rate            = $aSr
            has_replay_gain          = $hasRg
            replay_gain_track        = $rgTrack
            replay_gain_album        = $rgAlbum
            replay_gain_display      = $rgDisplay
            measured_db              = $measuredDb
            peak_db                  = $peakDb
            gain_db                  = $gainDb
            audio_flag               = $audioFlag
            yt_ready_mode            = $ytMode
            yt_progressive           = $ytProg
            yt_cfr                   = $ytCfr
            yt_audio_48k             = $yt48k
            camera_model             = $camRaw
            edit_software            = $swRaw
        })
    }
    return ,$out.ToArray()
}

$resolvedLogPath = ""
try {
    Write-MpLog -Stage "INIT" -Message "Starting mediapulse v$ScriptVersion ($ScriptRelease, Mode=$Mode, Theme=$Theme, Lang=$script:SelectedLang [$script:LangSource], BatchSize=$BatchSize, Workers=$Workers, Recursive=$($Recursive.IsPresent), Fast=$($Fast.IsPresent), AudioCheck=$($AudioCheck.IsPresent), SelfContained=$($SelfContained.IsPresent))"

    $resolvedTarget = Resolve-TargetPathClean -RawPath $Path
    Write-MpLog -Stage "PATH" -Message "Resolved Path: '$resolvedTarget'"

    $helperExe = Resolve-HelperExe -Explicit $HelperPath -Base $ScriptDir
    if ([string]::IsNullOrWhiteSpace($helperExe)) {
        throw "Go helper executable not found. Build V0.54-02.go (or V0.54-01.go) first."
    }
    $helperVerText = Resolve-HelperVersionText -HelperExePath $helperExe
    Write-MpLog -Stage "HELPER" -Message "Using helper executable: '$helperExe' ($helperVerText)"

    $goArgs = @(
        "--recursive=$($Recursive.IsPresent.ToString().ToLowerInvariant())",
        "--tolerance", $Tolerance.ToString(),
        "--workers", $Workers.ToString()
    )
    if ($Fast.IsPresent) {
        $goArgs += "--fast"
    }
    if ($AudioCheck.IsPresent) {
        $goArgs += "--audio-check"
    }
    if ($Sha256.IsPresent) {
        $goArgs += "--sha256"
    }
    if ($SelfContained.IsPresent) {
        $goArgs += "--self-contained"
    }
    $goArgs += $resolvedTarget
    Write-MpLog -Stage "HELPER_EXEC" -Message "Invoking helper with args: $($goArgs -join ' ')"

    $helperSw = [System.Diagnostics.Stopwatch]::StartNew()
    $rawJsonLines = & $helperExe @goArgs
    $goExit = $LASTEXITCODE
    $helperSw.Stop()

    if ($goExit -ne 0) {
        throw "Helper exited with code $goExit"
    }
    $lineCount = if ($null -eq $rawJsonLines) { 0 } else { @($rawJsonLines).Count }
    Write-MpLog -Stage "HELPER_DONE" -Message "Helper finished in $([Math]::Round($helperSw.Elapsed.TotalMilliseconds, 1)) ms ($([Math]::Round($helperSw.Elapsed.TotalSeconds, 3)) s), output lines=$lineCount"

    $parseSw = [System.Diagnostics.Stopwatch]::StartNew()
    $joined = if ($null -eq $rawJsonLines) { "" } else { ($rawJsonLines -join "`n").Trim() }
    $rawChars = $joined.Length
    $rawRecords = @()
    if (-not [string]::IsNullOrWhiteSpace($joined)) {
        $parsed = $joined | ConvertFrom-Json
        $rawRecords = @($parsed)
    }
    $parseSw.Stop()
    Write-MpLog -Stage "JSON_PARSE" -Message "Parsed $rawChars chars into $($rawRecords.Count) raw records in $([Math]::Round($parseSw.Elapsed.TotalMilliseconds, 1)) ms"

    $convSw = [System.Diagnostics.Stopwatch]::StartNew()
    $normalized = [System.Collections.Generic.List[object]]::new($rawRecords.Count)
    $batchIndex = 0
    $totalBatches = if ($rawRecords.Count -gt 0) { [int][Math]::Ceiling($rawRecords.Count / [double]$BatchSize) } else { 0 }
    $batchProgressInterval = [Math]::Max(1, [int][Math]::Ceiling($totalBatches / 4.0))
    for ($offset = 0; $offset -lt $rawRecords.Count; $offset += $BatchSize) {
        $batchIndex++
        $end = [Math]::Min($offset + $BatchSize - 1, $rawRecords.Count - 1)
        $bSw = [System.Diagnostics.Stopwatch]::StartNew()
        $chunk = $rawRecords[$offset..$end]
        $converted = Convert-RawStructBatch -BatchRecords $chunk
        foreach ($c in $converted) {
            [void]$normalized.Add($c)
        }
        $bSw.Stop()
        $pct = [int][Math]::Min(100, [Math]::Round((($end + 1) / [Math]::Max(1, $rawRecords.Count)) * 100))
        Write-Progress -Activity "MEDIA-PULSE $helperVerText (Batch=$BatchSize)" -Status "$($end + 1) / $($rawRecords.Count)" -PercentComplete $pct
        Write-MpLog -Stage "BATCH_CONV" -Message "Batch #$batchIndex [$offset..$end] ($($chunk.Count) items) converted in $([Math]::Round($bSw.Elapsed.TotalMilliseconds, 1)) ms" -Level "DEBUG"
        if ($totalBatches -ge 10 -and ($batchIndex % $batchProgressInterval -eq 0) -and $batchIndex -lt $totalBatches) {
            Write-MpLog -Stage "BATCH_PROGRESS" -Message "Converted $batchIndex / $totalBatches batches ($($end + 1) / $($rawRecords.Count) items, elapsed: $([Math]::Round($convSw.Elapsed.TotalSeconds, 2)) s)"
        }
    }
    Write-Progress -Activity "MEDIA-PULSE $helperVerText" -Completed
    $convSw.Stop()

    $items = $normalized.ToArray()
    $total = $items.Count
    Write-MpLog -Stage "BATCH_DONE" -Message "Converted all $total items across $batchIndex batch(es) in $([Math]::Round($convSw.Elapsed.TotalMilliseconds, 1)) ms ($([Math]::Round($convSw.Elapsed.TotalSeconds, 3)) s)"

    $aggSw = [System.Diagnostics.Stopwatch]::StartNew()
    $locked = 0
    $partial = 0
    $drift = 0
    $badgeItems = 0
    $gpsItems = 0
    $mismatchItems = 0
    $audioItems = 0
    $sha256Items = 0
    $mpBadgeCount = 0
    $etBadgeCount = 0
    $fpBadgeCount = 0
    $fmBadgeCount = 0
    $itBadgeCount = 0
    foreach ($it in $items) {
        switch ($it.sync_status) {
            "LOCKED"  { $locked++ }
            "PARTIAL" { $partial++ }
            default   { $drift++ }
        }
        if ($it.has_gps) { $gpsItems++ }
        $hasMm = $false
        foreach ($b in @($it.badges)) {
            if ($null -eq $b) { continue }
            $bUp = ([string]$b.Code).ToUpperInvariant()
            if ($bUp -eq "MISSMATCH") { $hasMm = $true }
            if ($bUp -eq "MP" -or $bUp -eq "MEDIAPULSE") { $mpBadgeCount++ }
            if ($bUp -eq "EXIFTOOL") { $etBadgeCount++ }
            if ($bUp -eq "FFPROBE") { $fpBadgeCount++ }
            if ($bUp -eq "FFMPEG") { $fmBadgeCount++ }
            if ($bUp -eq "ITEXTSHARP") { $itBadgeCount++ }
            if ($bUp -eq "AUDIO") { $audioItems++ }
            if ($bUp -eq "SHA256") { $sha256Items++ }
        }
        if ($hasMm) { $mismatchItems++ }
        if (@($it.badges).Count -gt 0) { $badgeItems++ }
    }
    $aggSw.Stop()
    Write-MpLog -Stage "SUMMARY" -Message "Total=$total, LOCKED=$locked, PARTIAL=$partial, DRIFT=$drift, MISMATCH=$mismatchItems, GPS=$gpsItems, Badges=$badgeItems, ffprobe=$fpBadgeCount, ffmpeg=$fmBadgeCount (agg: $([Math]::Round($aggSw.Elapsed.TotalMilliseconds, 1)) ms)"

    if (-not (Test-Path -LiteralPath $OutPath)) {
        New-Item -ItemType Directory -Path $OutPath -Force | Out-Null
    }
    $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $prefix = "m-pulse_${stamp}"
    $modeUpper = $Mode.ToUpperInvariant()
    $jsonPath = Join-Path $OutPath "${prefix}_FULL.json"
    $tsvPath  = Join-Path $OutPath "${prefix}_FULL.tsv"
    $htmlPath = Join-Path $OutPath "${prefix}_${modeUpper}.html"
    $resolvedLogPath = if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        $LogPath
    } else {
        Join-Path $OutPath "${prefix}_debug.log"
    }
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)

    $jsonSw = [System.Diagnostics.Stopwatch]::StartNew()
    $rawHelperJsonContent = if ([string]::IsNullOrWhiteSpace($joined)) { "[]" } else { $joined }
    [System.IO.File]::WriteAllText($jsonPath, $rawHelperJsonContent, $utf8NoBom)
    $jsonSw.Stop()
    Write-MpLog -Stage "WRITE_JSON" -Message "Wrote raw helper JSON '$jsonPath' in $([Math]::Round($jsonSw.Elapsed.TotalMilliseconds, 1)) ms"

    $isDash = ($Mode -eq "Dashboard")
    $showAudioCheckCols = ($isDash -and $AudioCheck.IsPresent)

    $grpResolvedDate = T "RESOLVED DATE"
    $grpEmbeddedTag  = T "EMBEDDED TAG"
    $grpNameParsed   = T "NAME PARSED"
    $grpFileSystem   = T "FILE SYSTEM"
    $grpGeneral      = T "GENERAL"
    $grpVideo        = T "VIDEO"
    $grpAudio        = T "AUDIO"
    $grpStreamCompat = T "STREAMING / COMPATIBILITY"
    $grpSourceTool   = T "SOURCE / TOOLING"

    $colFileName    = T "File Name"
    $colSyncStatus  = T "Sync Status"
    $colCreated     = T "Created"
    $colModified    = T "Modified"
    $colCaptured    = T "Captured"
    $colBadges      = T "Badges"
    $colTypeFormat  = T "Type / Format"
    $colFileSize    = T "File Size"
    $colDuration    = T "Duration"
    $colResolution  = T "Resolution"
    $colFps         = T "FPS"
    $colCodec       = T "Codec"
    $colBitrate     = T "Bitrate"
    $colColorSpace  = T "Color Space"
    $colHdr         = T "HDR"
    $colSampleRate  = T "Sample Rate"
    $colReplayGain  = T "Replay Gain"
    $colMeasuredDb  = T "Measured"
    $colPeakDb      = T "Peak"
    $colGainAdjust  = T "Gain"
    $colProfileTier = T "Profile / Tier"
    $colProgressive = T "Progressive"
    $colCfr         = T "CFR"
    $colAudio48k    = T "48kHz Audio"
    $colDeviceCam   = T "Device / Camera"
    $colEncoderTool = T "Encoder / Tool"

    # Build 2-tier table headers (shared by HTML table, full TSV export, and GoogleSheet export)
    $topGroupRow = [System.Collections.Generic.List[string]]::new()
    $subColRow   = [System.Collections.Generic.List[string]]::new()

    [void]$topGroupRow.Add((Tsv-Clean $resolvedTarget))
    [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colFileName))
    [void]$subColRow.Add((Tsv-Clean $colSyncStatus))

    [void]$topGroupRow.Add((Tsv-Clean $grpResolvedDate))
    [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colCreated))
    [void]$subColRow.Add((Tsv-Clean $colModified))

    [void]$topGroupRow.Add((Tsv-Clean $grpEmbeddedTag))
    [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colCaptured))
    [void]$subColRow.Add((Tsv-Clean $colCreated))

    [void]$topGroupRow.Add((Tsv-Clean $grpNameParsed))
    [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colCreated))
    [void]$subColRow.Add((Tsv-Clean $colModified))

    [void]$topGroupRow.Add((Tsv-Clean $grpFileSystem))
    [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colCreated))
    [void]$subColRow.Add((Tsv-Clean $colModified))

    if ($isDash) {
        [void]$topGroupRow.Add((Tsv-Clean $grpGeneral))
        [void]$topGroupRow.Add("")
        [void]$topGroupRow.Add("")
        [void]$topGroupRow.Add("")
        [void]$subColRow.Add((Tsv-Clean $colTypeFormat))
        [void]$subColRow.Add((Tsv-Clean $colBadges))
        [void]$subColRow.Add((Tsv-Clean $colFileSize))
        [void]$subColRow.Add((Tsv-Clean $colDuration))

        [void]$topGroupRow.Add((Tsv-Clean $grpVideo))
        for ($i = 0; $i -lt 5; $i++) { [void]$topGroupRow.Add("") }
        [void]$subColRow.Add((Tsv-Clean $colResolution))
        [void]$subColRow.Add((Tsv-Clean $colFps))
        [void]$subColRow.Add((Tsv-Clean $colCodec))
        [void]$subColRow.Add((Tsv-Clean $colBitrate))
        [void]$subColRow.Add((Tsv-Clean $colColorSpace))
        [void]$subColRow.Add((Tsv-Clean $colHdr))

        [void]$topGroupRow.Add((Tsv-Clean $grpAudio))
        $audioExtraSpans = if ($showAudioCheckCols) { 6 } else { 2 }
        for ($i = 0; $i -lt $audioExtraSpans; $i++) { [void]$topGroupRow.Add("") }
        [void]$subColRow.Add((Tsv-Clean $colCodec))
        [void]$subColRow.Add((Tsv-Clean $colBitrate))
        [void]$subColRow.Add((Tsv-Clean $colSampleRate))
        if ($showAudioCheckCols) {
            [void]$subColRow.Add((Tsv-Clean $colReplayGain))
            [void]$subColRow.Add((Tsv-Clean $colMeasuredDb))
            [void]$subColRow.Add((Tsv-Clean $colPeakDb))
            [void]$subColRow.Add((Tsv-Clean $colGainAdjust))
        }

        [void]$topGroupRow.Add((Tsv-Clean $grpStreamCompat))
        [void]$topGroupRow.Add("")
        [void]$topGroupRow.Add("")
        [void]$topGroupRow.Add("")
        [void]$subColRow.Add((Tsv-Clean $colProfileTier))
        [void]$subColRow.Add((Tsv-Clean $colProgressive))
        [void]$subColRow.Add((Tsv-Clean $colCfr))
        [void]$subColRow.Add((Tsv-Clean $colAudio48k))

        [void]$topGroupRow.Add((Tsv-Clean $grpSourceTool))
        [void]$topGroupRow.Add("")
        [void]$subColRow.Add((Tsv-Clean $colDeviceCam))
        [void]$subColRow.Add((Tsv-Clean $colEncoderTool))
    }

    $tsvSw = [System.Diagnostics.Stopwatch]::StartNew()
    $tsvOut = [System.Collections.Generic.List[string]]::new($total + 2)
    [void]$tsvOut.Add(($topGroupRow.ToArray() -join "`t"))
    [void]$tsvOut.Add(($subColRow.ToArray() -join "`t"))

    foreach ($it in $items) {
        $kindLower = if ([string]::IsNullOrWhiteSpace($it.kind)) { "file" } else { $it.kind.Trim().ToLowerInvariant() }
        $isNonMediaBlank = ($kindLower -eq "image" -or $kindLower -eq "document" -or $kindLower -eq "file")
        $isAudioOnlyRes  = ($kindLower -eq "audio")
        $canShowDuration = ($kindLower -eq "video" -or $kindLower -eq "audio")

        $rowVals = [System.Collections.Generic.List[string]]::new()
        [void]$rowVals.Add((Tsv-Clean $it.file_name))
        [void]$rowVals.Add((Tsv-Clean $it.sync_status))
        [void]$rowVals.Add((Tsv-Clean $it.prime_candidate_created))
        [void]$rowVals.Add((Tsv-Clean $it.prime_candidate_modified))
        [void]$rowVals.Add((Tsv-Clean $it.tag_shooting_dt))
        [void]$rowVals.Add((Tsv-Clean $it.tag_create_dt))
        [void]$rowVals.Add((Tsv-Clean $it.ext_create_dt))
        [void]$rowVals.Add((Tsv-Clean $it.ext_modify_dt))
        [void]$rowVals.Add((Tsv-Clean $it.fs_created_dt))
        [void]$rowVals.Add((Tsv-Clean $it.fs_modified_dt))

        if ($isDash) {
            $k = if ([string]::IsNullOrWhiteSpace($it.kind)) { "unknown" } else { $it.kind.Trim().ToLowerInvariant() }
            $cRaw = if ([string]::IsNullOrWhiteSpace($it.container)) { "" } else { $it.container.Trim().ToLowerInvariant() }
            $typeFmtTxt = if (-not [string]::IsNullOrWhiteSpace($cRaw) -and $cRaw -notin @("n/a", "unknown", "-")) { "$k/$cRaw" } else { $k }

            $bParts = [System.Collections.Generic.List[string]]::new()
            foreach ($b in @($it.badges)) {
                if ($null -eq $b) { continue }
                $bCode = ([string]$b.Code).Trim()
                $bTip  = ([string]$b.Tooltip).Trim()
                if ($bCode.ToUpperInvariant() -eq "SHA256") {
                    $hashVal = if (-not [string]::IsNullOrWhiteSpace($it.sha256)) { ([string]$it.sha256).Trim() } else { $bTip }
                    if (-not [string]::IsNullOrWhiteSpace($hashVal)) { $bParts.Add("SHA256($hashVal)") } else { $bParts.Add($bCode) }
                } elseif (-not [string]::IsNullOrWhiteSpace($bTip) -and $bTip -ine $bCode) {
                    $bParts.Add("$bCode ($bTip)")
                } else {
                    $bParts.Add($bCode)
                }
            }
            $bTxt = ($bParts -join ", ")
            $durTxt = if (-not $canShowDuration) { "" } else { $it.duration }

            [void]$rowVals.Add((Tsv-Clean $typeFmtTxt))
            [void]$rowVals.Add((Tsv-Clean $bTxt))
            [void]$rowVals.Add((Tsv-Clean $it.size_label))
            [void]$rowVals.Add((Tsv-Clean $durTxt))

            if ($isNonMediaBlank) {
                for ($i = 0; $i -lt 6; $i++) { [void]$rowVals.Add("") }
                $aCols = if ($showAudioCheckCols) { 7 } else { 3 }
                for ($i = 0; $i -lt $aCols; $i++) { [void]$rowVals.Add("") }
                for ($i = 0; $i -lt 4; $i++) { [void]$rowVals.Add("") }
            } elseif ($isAudioOnlyRes) {
                [void]$rowVals.Add((Tsv-Clean $it.resolution))
                for ($i = 0; $i -lt 5; $i++) { [void]$rowVals.Add("") }
                [void]$rowVals.Add((Tsv-Clean $it.a_codec))
                [void]$rowVals.Add((Tsv-Clean $it.a_bitrate_kbps))
                [void]$rowVals.Add((Tsv-Clean $it.a_sample_rate))
                if ($showAudioCheckCols) {
                    [void]$rowVals.Add((Tsv-Clean $it.replay_gain_display))
                    [void]$rowVals.Add((Tsv-Clean $it.measured_db))
                    [void]$rowVals.Add((Tsv-Clean $it.peak_db))
                    [void]$rowVals.Add((Tsv-Clean $it.gain_db))
                }
                [void]$rowVals.Add((Tsv-Clean $it.yt_ready_mode))
                [void]$rowVals.Add((Tsv-Clean $it.yt_progressive))
                [void]$rowVals.Add((Tsv-Clean $it.yt_cfr))
                [void]$rowVals.Add((Tsv-Clean $it.yt_audio_48k))
            } else {
                [void]$rowVals.Add((Tsv-Clean $it.resolution))
                [void]$rowVals.Add((Tsv-Clean $it.fps))
                [void]$rowVals.Add((Tsv-Clean $it.v_codec))
                [void]$rowVals.Add((Tsv-Clean $it.v_bitrate_kbps))
                [void]$rowVals.Add((Tsv-Clean $it.color_space))
                [void]$rowVals.Add((Tsv-Clean $it.hdr_mode))
                [void]$rowVals.Add((Tsv-Clean $it.a_codec))
                [void]$rowVals.Add((Tsv-Clean $it.a_bitrate_kbps))
                [void]$rowVals.Add((Tsv-Clean $it.a_sample_rate))
                if ($showAudioCheckCols) {
                    [void]$rowVals.Add((Tsv-Clean $it.replay_gain_display))
                    [void]$rowVals.Add((Tsv-Clean $it.measured_db))
                    [void]$rowVals.Add((Tsv-Clean $it.peak_db))
                    [void]$rowVals.Add((Tsv-Clean $it.gain_db))
                }
                [void]$rowVals.Add((Tsv-Clean $it.yt_ready_mode))
                [void]$rowVals.Add((Tsv-Clean $it.yt_progressive))
                [void]$rowVals.Add((Tsv-Clean $it.yt_cfr))
                [void]$rowVals.Add((Tsv-Clean $it.yt_audio_48k))
            }
            [void]$rowVals.Add((Tsv-Clean $it.camera_model))
            [void]$rowVals.Add((Tsv-Clean $it.edit_software))
        }

        [void]$tsvOut.Add(($rowVals.ToArray() -join "`t"))
    }
    $fullTsvContent = ($tsvOut.ToArray() -join "`r`n")
    [System.IO.File]::WriteAllText($tsvPath, $fullTsvContent, $utf8NoBom)
    $tsvSw.Stop()
    Write-MpLog -Stage "WRITE_TSV" -Message "Wrote 2-tier header TSV '$tsvPath' ($total rows) in $([Math]::Round($tsvSw.Elapsed.TotalMilliseconds, 1)) ms"

    $gsheetCfg = Get-GoogleSheetConfig -BaseDir $ScriptDir

    Write-MpLog -Stage "HTML_PREP" -Message "Preparing HTML metadata, badges, and Base64 payloads ($total rows, Mode=$Mode)"
    $htmlSw = [System.Diagnostics.Stopwatch]::StartNew()
    $elapsedSecDisplay = [Math]::Round($globalSw.Elapsed.TotalSeconds, 2)
    $perFileSec = if ($total -gt 0) { $globalSw.Elapsed.TotalSeconds / [double]$total } else { 0.0 }
    $perFileSecDisplay = $perFileSec.ToString("0.000", [System.Globalization.CultureInfo]::InvariantCulture)
    $initDisp = [Math]::Min(100, $total)
    $initDispFormatted = $initDisp.ToString("#,0", [System.Globalization.CultureInfo]::InvariantCulture)
    $totalFormatted = $total.ToString("#,0", [System.Globalization.CultureInfo]::InvariantCulture)

    function Find-ExternalToolPath([string[]]$CandidateNames, [string]$PreferredPath = "") {
        if (-not [string]::IsNullOrWhiteSpace($PreferredPath) -and (Test-Path -LiteralPath $PreferredPath -PathType Leaf)) {
            try { return (Resolve-Path -LiteralPath $PreferredPath).ProviderPath } catch { return $PreferredPath }
        }
        $searchDirs = @($ScriptDir, (Get-Location).Path)
        if (-not [string]::IsNullOrWhiteSpace($env:PATH)) {
            $searchDirs += ($env:PATH -split [System.IO.Path]::PathSeparator)
        }
        foreach ($d in ($searchDirs | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)) {
            foreach ($n in $CandidateNames) {
                try {
                    $p = Join-Path $d $n
                    if (Test-Path -LiteralPath $p -PathType Leaf) {
                        return (Resolve-Path -LiteralPath $p).ProviderPath
                    }
                } catch {}
            }
        }
        return ""
    }

    function Build-ToolBadgeInfo {
        param(
            [string]$BaseTip,
            [string[]]$CandidateNames,
            [string]$PreferredPath = "",
            [bool]$IsDashboard = $false,
            [string]$MissingUrlText = "",
            [bool]$AlwaysLitOnHelper = $false,
            [string]$ActiveHelperPath = "",
            [bool]$AllowClick = $true
        )
        $foundPath = Find-ExternalToolPath -CandidateNames $CandidateNames -PreferredPath $PreferredPath
        $detected = (-not [string]::IsNullOrWhiteSpace($foundPath))
        $tip = $BaseTip

        if ($detected) {
            $tip = $tip + "`nPath: " + $foundPath
        } elseif (-not [string]::IsNullOrWhiteSpace($MissingUrlText)) {
            $tip = $tip + "`n" + $MissingUrlText
        }

        $isLit = if ($AlwaysLitOnHelper) {
            (-not [string]::IsNullOrWhiteSpace($ActiveHelperPath)) -or $detected
        } elseif ($IsDashboard) {
            $detected
        } else {
            $false
        }

        return [PSCustomObject]@{
            Tooltip    = $tip
            Lit        = $isLit
            Detected   = $detected
            Path       = $foundPath
            AllowClick = $AllowClick
        }
    }

    $mpInfo = Build-ToolBadgeInfo `
        -BaseTip "Self-contained Go/PS engine" `
        -CandidateNames @("mediapulse.exe", "mediapulse-helper-v054-02.exe", "mediapulse-helper-v054-01.exe", "mediapulse-helper-v054.exe", "mediapulse-helper-v053-07.exe", "mediapulse-helper-v053-06.exe", "mediapulse-helper-v053-05.exe", "mediapulse-helper-v053-01.exe", "mediapulse-helper-v053.exe") `
        -PreferredPath $helperExe `
        -IsDashboard $isDash `
        -AlwaysLitOnHelper $true `
        -ActiveHelperPath $helperExe `
        -AllowClick $true

    $etInfo = Build-ToolBadgeInfo `
        -BaseTip "Disabled: Self-contained mode" `
        -CandidateNames @("exiftool.exe", "exiftool") `
        -IsDashboard $isDash `
        -MissingUrlText "https://exiftool.org/" `
        -AllowClick $isDash

    $fpBaseTip = if ($AudioCheck.IsPresent) { "ReplayGain fallback when native tags unavailable" } else { "Disabled: Self-contained mode" }
    $fpInfo = Build-ToolBadgeInfo `
        -BaseTip $fpBaseTip `
        -CandidateNames @("ffprobe.exe", "ffprobe") `
        -IsDashboard $isDash `
        -MissingUrlText ("https://www.gyan.dev/ffmpeg/builds/#release-builds`nhttps://github.com/FFmpeg-Builds/FFmpeg-Builds/releases") `
        -AllowClick $isDash

    $fmBaseTip = if ($AudioCheck.IsPresent) { "Enabled (--audio-check): volumedetect level measurement" } else { "Disabled: Self-contained mode" }
    $fmInfo = Build-ToolBadgeInfo `
        -BaseTip $fmBaseTip `
        -CandidateNames @("ffmpeg.exe", "ffmpeg") `
        -IsDashboard $isDash `
        -MissingUrlText ("https://www.gyan.dev/ffmpeg/builds/#release-builds`nhttps://github.com/FFmpeg-Builds/FFmpeg-Builds/releases") `
        -AllowClick $isDash

    $itInfo = Build-ToolBadgeInfo `
        -BaseTip "Disabled: Self-contained mode" `
        -CandidateNames @("iTextSharp.dll", "itextsharp.dll") `
        -IsDashboard $isDash `
        -MissingUrlText "https://www.nuget.org/packages/iTextSharp" `
        -AllowClick $isDash

    $fpCount = $fpBadgeCount
    $fmCount = $fmBadgeCount

    $recLitClass    = if ($Recursive.IsPresent)  { " is-lit" } else { " is-unlit" }
    $fastLitClass   = if ($Fast.IsPresent)       { " is-lit" } else { " is-unlit" }
    $audioLitClass  = if ($AudioCheck.IsPresent) { " is-lit" } else { " is-unlit" }
    $sha256LitClass = if ($Sha256.IsPresent)     { " is-lit" } else { " is-unlit" }

    $mpVerShort = if ($helperVerText -match "^(?i)ver\.?\s*(.+)$") { "MP " + $Matches[1].Trim() } else { "MP 54.02" }

    $selfContainedBadgeHtml = if ($SelfContained.IsPresent) {
        "<span class='meta-badge meta-badge-selfcontained is-lit' title='Self-contained helper flag (-self-contained)'>-self-contained</span>"
    } else {
        ""
    }

    function New-StatusHelperPill([string]$Label, [string]$BadgeClass, [int]$Count, [object]$ToolInfo) {
        $detectedPath = if ($null -ne $ToolInfo) { [string]$ToolInfo.Path } else { "" }
        $isDetected = (-not [string]::IsNullOrWhiteSpace($detectedPath)) -or ($Count -gt 0)
        $stateCls = if ($isDetected) { " is-lit lit" } else { " is-unlit" }
        $tip = if (-not [string]::IsNullOrWhiteSpace($detectedPath)) {
            "$Label`nPath: $detectedPath"
        } elseif ($null -ne $ToolInfo -and (-not [string]::IsNullOrWhiteSpace([string]$ToolInfo.Tooltip))) {
            [string]$ToolInfo.Tooltip
        } else {
            $Label
        }
        $countHtml = if ($Count -gt 0) { "<span class='meta-badge-val'>$Count</span>" } else { "" }
        return "<span class='meta-pair' title='$(Html-Enc $tip)'><span class='meta-badge $BadgeClass$stateCls'>$(Html-Enc $Label)</span>$countHtml</span>"
    }

    $mpTotalCount = $total
    $mpStatusPill = New-StatusHelperPill "media-pulse" "meta-badge-mp"        $mpTotalCount $mpInfo
    $fpStatusPill = New-StatusHelperPill "ffProbe"     "meta-badge-recursive" $fpCount      $fpInfo
    $fmStatusPill = New-StatusHelperPill "ffmpeg"      "meta-badge-fast"      $fmCount      $fmInfo
    $etStatusPill = New-StatusHelperPill "exiftool"    "meta-badge-audio"     $etBadgeCount $etInfo
    $itStatusPill = New-StatusHelperPill "itextsharp"  "meta-badge-batch"     $itBadgeCount $itInfo

    $metaRow3Html = "<div class='meta-row3'>" +
        "<span class='meta-mp-group' title='MEDIA-PULSE HELPER'><span class='meta-badge meta-badge-mp is-lit'>$(Html-Enc $mpVerShort)</span></span>" +
        $selfContainedBadgeHtml +
        "<span class='meta-badge meta-badge-recursive$recLitClass'>recursive</span>" +
        "<span class='meta-badge meta-badge-fast$fastLitClass'>fast</span>" +
        "<span class='meta-badge meta-badge-audio$audioLitClass'>audio</span>" +
        "<span class='meta-badge meta-badge-sha256$sha256LitClass'>sha256</span>" +
        "<span class='meta-pair'><span class='meta-badge meta-badge-batch is-lit'>batch</span><span class='meta-badge-val'>$BatchSize</span></span>" +
        "<span class='meta-pair'><span class='meta-badge meta-badge-tolerance is-lit'>tolerance</span><span class='meta-badge-val'>$Tolerance</span></span>" +
        "<span class='meta-pair'><span class='meta-badge meta-badge-workers is-lit'>workers</span><span class='meta-badge-val'>$Workers</span></span>" +
        "</div>" +
        "<div class='meta-row4'>" +
        $mpStatusPill +
        $fpStatusPill +
        $fmStatusPill +
        $etStatusPill +
        $itStatusPill +
        "</div>"

    $lockedZeroCls   = if ($locked -le 0) { " zero-disabled" } else { "" }
    $partialZeroCls  = if ($partial -le 0) { " zero-disabled" } else { "" }
    $driftZeroCls    = if ($drift -le 0) { " zero-disabled" } else { "" }
    $mismatchZeroCls = if ($mismatchItems -le 0) { " zero-disabled" } else { "" }
    $gpsZeroCls      = if ($gpsItems -le 0) { " zero-disabled" } else { "" }
    $audioZeroCls    = if ($audioItems -le 0) { " zero-disabled" } else { "" }

    $lblLight        = T "Light"
    $lblDark         = T "Dark"
    $lblAuto         = T "Auto"
    $lblShown        = T "SHOWN"
    $lblLoadMore     = T "+500"
    $lblAllLoadedTag = T "ALL"
    $lblLimitTag     = T "LIMIT"
    $lblTotal        = T "TOTAL"
    $lblLocked       = T "LOCKED"
    $lblPartial      = T "PARTIAL"
    $lblDrift        = T "DRIFT"
    $lblMismatchCard = T "MISMATCH"
    $lblClearFilter  = T "Show all (Clear)"
    $lblMaxFetch     = T "MAX ROWS"
    $lblLimitBoxMsg  = T "Preview limit reached ({LIMIT} rows max for this PC's memory environment). Showing up to {LIMIT} of {TOTAL} items to keep your browser responsive. To inspect or query the complete dataset, please download the TSV or JSON (full) files above."
    $lblItems        = T "Items"
    $lblElapsed      = T "Elapsed"
    $lblFilterActive = T "Filter active"
    $lblActiveFilter = T "Active filter"
    $lblAllLoaded    = T "All rows loaded"
    $lblShowing      = T "Showing"
    $lblOf           = T "of"
    $lblAnyBadge     = T "any badge"
    $lblMemWarn      = T "MemWarn"

    $maxSafeRowsFormatted = $script:MaxSafeRows.ToString("N0")

    $jsI18nMap = @{
        "SHOWN"            = $lblShown
        "+500"             = $lblLoadMore
        "ALL"              = $lblAllLoadedTag
        "LIMIT"            = $lblLimitTag
        "TOTAL"            = $lblTotal
        "Show all (Clear)" = $lblClearFilter
        "Active filter"    = $lblActiveFilter
        "All rows loaded"  = $lblAllLoaded
        "Showing"          = $lblShowing
        "of"               = $lblOf
        "any badge"        = $lblAnyBadge
        "Items"            = $lblItems
        "MAX ROWS"         = $lblMaxFetch
        "LIMIT_BOX_MSG"    = $lblLimitBoxMsg
    } | ConvertTo-Json -Compress

    $jsPrefixLiteral = $prefix | ConvertTo-Json -Compress
    $jsModeUpperLiteral = $modeUpper | ConvertTo-Json -Compress
    $jsRawHelperJsonB64 = [Convert]::ToBase64String($utf8NoBom.GetBytes($rawHelperJsonContent))
    $jsFullTsvB64       = [Convert]::ToBase64String($utf8NoBom.GetBytes($fullTsvContent))

    $sb = [System.Text.StringBuilder]::new([Math]::Max(65536, $total * 2350))
    [void]$sb.AppendLine(@"
<!DOCTYPE html>
<html lang="ja" data-theme-pref="$(Html-Enc $Theme)">
<head>
<meta charset="UTF-8">
<title>M-PULSE_$(Html-Enc $Mode.ToUpperInvariant())_$(Get-Date -Format "yyyy-MM-dd_HHmmss")_Ver$(Html-Enc $ScriptVersion).html</title>
<style>
  :root {
    --bg:#f4f6f9; --card:#ffffff; --text:#18202c; --muted:#64748b; --border:#cbd5e1;
    --fix-th:#c7d2fe; --fix-th-text:#1e1b4b;
    --fix-td-odd:#e0e7ff; --fix-td-even:#d4defc;
    --hover:#dbeafe;
    --c-red:#b91c1c; --c-orange:#c2410c; --c-yellow:#a16207; --c-green:#15803d;
    --c-blue:#1d4ed8; --c-indigo:#4338ca; --c-violet:#6d28d9;

    --td-red-odd:#fef2f2;    --td-red-even:#fee2e2;
    --td-orange-odd:#fff7ed; --td-orange-even:#ffedd5;
    --td-yellow-odd:#fefce8; --td-yellow-even:#fef9c3;
    --td-green-odd:#f0fdf4;  --td-green-even:#dcfce7;
    --td-blue-odd:#eff6ff;   --td-blue-even:#dbeafe;
    --td-indigo-odd:#eef2ff; --td-indigo-even:#e0e7ff;
    --td-violet-odd:#f5f3ff; --td-violet-even:#ede9fe;

    --sync-locked-bg:rgba(29,78,216,.16);
    --sync-partial-bg:rgba(21,128,61,.16);
    --sync-draft-bg:rgba(185,28,28,.16);

    --match-created-locked-bg:rgba(29,78,216,.08);
    --match-created-partial-bg:rgba(21,128,61,.08);
    --match-created-draft-bg:rgba(185,28,28,.08);

    --match-modified-locked-bg:var(--sync-locked-bg);
    --match-modified-partial-bg:var(--sync-partial-bg);
    --match-modified-draft-bg:var(--sync-draft-bg);
  }
  [data-theme="dark"] {
    --bg:#0f172a; --card:#1e293b; --text:#f1f5f9; --muted:#94a3b8; --border:#334155;
    --fix-th:#262b54; --fix-th-text:#e0e7ff;
    --fix-td-odd:#222647; --fix-td-even:#1b1f3b;
    --hover:#334155;

    --td-red-odd:#2d1a1e;    --td-red-even:#251519;
    --td-orange-odd:#2d1f18; --td-orange-even:#241913;
    --td-yellow-odd:#2b2517; --td-yellow-even:#221d12;
    --td-green-odd:#172921;  --td-green-even:#12211a;
    --td-blue-odd:#182438;   --td-blue-even:#131d2e;
    --td-indigo-odd:#1d2038; --td-indigo-even:#171a2e;
    --td-violet-odd:#241c38; --td-violet-even:#1d162e;

    --sync-locked-bg:rgba(96,165,250,.22);
    --sync-partial-bg:rgba(74,222,128,.22);
    --sync-draft-bg:rgba(248,113,113,.22);

    --match-created-locked-bg:rgba(96,165,250,.11);
    --match-created-partial-bg:rgba(74,222,128,.11);
    --match-created-draft-bg:rgba(248,113,113,.11);

    --match-modified-locked-bg:var(--sync-locked-bg);
    --match-modified-partial-bg:var(--sync-partial-bg);
    --match-modified-draft-bg:var(--sync-draft-bg);
  }
  body { margin:14px; font-family:Segoe UI,Meiryo,sans-serif; font-size:12px; background:var(--bg); color:var(--text); }
  .top { display:flex; flex-wrap:wrap; justify-content:space-between; gap:10px; align-items:center; margin-bottom:10px; }
  .title-row { display:flex; align-items:center; flex-wrap:wrap; margin:0 0 3px 0; }
  .title-row h2 { margin:0; }
  .brand-title {
      display:inline-block;
      background:#ffff00;
      color:#ff0000;
      font-family:"Cascadia Code","Cascade Code",Consolas,"courier new",monospace;
      font-weight:200;
      padding:2px 8px;
      border-radius:4px;
      line-height:1.25;
    }
  .selected-badge-slot { margin-left:14px; display:inline-flex; align-items:center; gap:6px; }
  .export-links { margin-left:10px; font-size:12px; font-weight:400; color:var(--text); display:inline-flex; align-items:center; gap:4px; }
  .export-link { color:var(--c-blue); text-decoration:underline; cursor:pointer; background:none; border:none; padding:0; font-family:inherit; font-size:12px; font-weight:400; line-height:inherit; }
  [data-theme="dark"] .export-link { color:#93c5fd; }
  .export-link:hover { opacity:0.8; }
  .script-badge-slot { margin-left:14px; display:inline-flex; align-items:center; }
  .script-badge { display:inline-block; padding:2px 9px; border-radius:999px; font-size:10px; font-weight:700; border:1px solid var(--c-indigo); background:var(--c-indigo); color:#fff; cursor:pointer; user-select:none; transition:opacity .15s, transform .1s; }
  .script-badge:hover:not(.disabled) { transform:translateY(-1px); box-shadow:0 2px 5px rgba(0,0,0,.15); }
  .script-badge.disabled { opacity:0.35; cursor:not-allowed; pointer-events:none; background:var(--muted); border-color:var(--border); color:#fff; }

  .theme-btns button { padding:4px 9px; border-radius:6px; border:1px solid var(--border); background:var(--card); color:var(--text); cursor:pointer; }
  .theme-btns button.active { background:var(--c-indigo); color:#fff; border-color:var(--c-indigo); }

  .cards { display:flex; flex-wrap:wrap; gap:10px; align-items:stretch; margin-bottom:10px; }
  .summary-group {
    position:relative;
    display:flex;
    flex-wrap:wrap;
    gap:8px;
    padding:12px 10px 8px 10px;
    border:1px solid var(--border);
    border-radius:10px;
    background:rgba(148,163,184,.06);
  }
  [data-theme="dark"] .summary-group {
    background:rgba(15,23,42,.38);
  }
  .summary-group-label {
    position:absolute;
    top:-8px;
    left:10px;
    padding:0 6px;
    font-size:9px;
    font-weight:700;
    letter-spacing:0.06em;
    text-transform:uppercase;
    color:var(--muted);
    background:var(--bg);
    border-radius:4px;
    line-height:1.4;
    user-select:none;
  }
  .card { min-width:110px; background:var(--card); border:1px solid var(--border); border-radius:8px; padding:7px 9px; transition:box-shadow .15s, border-color .15s; }
  .card .k { font-size:11px; color:var(--muted); display:flex; align-items:center; justify-content:space-between; gap:4px; }
  .card .v { font-size:16px; font-weight:700; margin-top:3px; }
  .card.is-filtered { border-color:var(--c-indigo); box-shadow:0 0 0 2px rgba(67,56,202,.28); }
  [data-theme="dark"] .card.is-filtered { border-color:#818cf8; box-shadow:0 0 0 2px rgba(129,140,248,.32); }

  .filter-badge { cursor:pointer; user-select:none; transition:transform .1s, box-shadow .15s, opacity .15s; }
  .filter-badge:hover { transform:translateY(-1px); box-shadow:0 2px 5px rgba(0,0,0,.15); }
  .filter-badge.active { outline:2px solid var(--text); outline-offset:1px; }
  .filter-badge.zero-disabled,
  .locked-badge.zero-disabled {
    opacity:0.35 !important;
    cursor:not-allowed !important;
    pointer-events:none !important;
    transform:none !important;
    box-shadow:none !important;
  }

  .card.shown-gauge-card {
    --fill-pct: 0%;
    --gauge-color: rgba(29, 78, 216, 0.16);
    position: relative;
    overflow: hidden;
    min-width: 132px;
    background: linear-gradient(to right, var(--gauge-color) var(--fill-pct), var(--card) var(--fill-pct));
    cursor: pointer;
    user-select: none;
    transition: transform .1s, box-shadow .15s, border-color .15s;
  }
  [data-theme="dark"] .card.shown-gauge-card {
    --gauge-color: rgba(96, 165, 250, 0.24);
  }
  .card.shown-gauge-card.is-complete {
    --gauge-color: rgba(21, 128, 61, 0.16);
    border-color: rgba(21, 128, 61, 0.45);
  }
  [data-theme="dark"] .card.shown-gauge-card.is-complete {
    --gauge-color: rgba(74, 222, 128, 0.22);
    border-color: rgba(74, 222, 128, 0.45);
  }
  .card.shown-gauge-card.is-limit-reached {
    --gauge-color: rgba(194, 65, 12, 0.22);
    border-color: var(--c-orange);
    cursor: not-allowed;
  }
  [data-theme="dark"] .card.shown-gauge-card.is-limit-reached {
    --gauge-color: rgba(251, 146, 60, 0.26);
    border-color: #fb923c;
  }
  .card.shown-gauge-card:hover:not(.is-limit-reached) {
    transform: translateY(-1px);
    box-shadow: 0 2px 6px rgba(0,0,0,.15);
    border-color: var(--c-indigo);
  }
  [data-theme="dark"] .card.shown-gauge-card:hover:not(.is-limit-reached) {
    border-color: #818cf8;
  }
  .card.shown-gauge-card:active:not(.is-limit-reached) {
    transform: translateY(0);
  }
  .card.shown-gauge-card .k,
  .card.shown-gauge-card .v,
  .card.shown-gauge-card .max-fetch-hint {
    position: relative;
    z-index: 1;
  }
  .shown-action-pill {
    display: inline-block;
    padding: 1px 6px;
    border-radius: 999px;
    font-size: 9.5px;
    font-weight: 700;
    background: var(--c-indigo);
    color: #fff;
    border: 1px solid transparent;
    line-height: 1.35;
  }
  [data-theme="dark"] .shown-action-pill {
    background: #6366f1;
  }
  .card.shown-gauge-card.is-complete .shown-action-pill {
    background: var(--c-green);
  }
  .card.shown-gauge-card.is-limit-reached .shown-action-pill {
    background: var(--c-orange);
  }
  .max-fetch-hint {
    font-size: 10px;
    font-weight: 600;
    color: var(--muted);
    margin-top: 3px;
    letter-spacing: 0.03em;
    font-family: "Cascadia Code", Consolas, monospace;
  }
  .card.shown-gauge-card.is-limit-reached .max-fetch-hint {
    color: var(--c-orange);
    font-weight: 700;
  }
  [data-theme="dark"] .card.shown-gauge-card.is-limit-reached .max-fetch-hint {
    color: #fdba74;
  }
  .limit-msg-box {
    display: none;
    align-items: center;
    gap: 12px;
    min-height: 54px;
    margin-bottom: 10px;
    padding: 10px 14px;
    border-radius: 8px;
    border: 1.5px solid var(--c-orange);
    border-left: 6px solid var(--c-orange);
    background: var(--td-orange-odd);
    color: var(--text);
    font-size: 12px;
    line-height: 1.5;
    box-sizing: border-box;
  }
  .limit-msg-box.show {
    display: flex;
  }
  .limit-msg-icon {
    font-size: 18px;
    font-weight: 700;
    color: var(--c-orange);
    flex-shrink: 0;
  }
  .limit-msg-body {
    flex: 1 1 auto;
  }
  html[data-html-export="1"] .limit-msg-box,
  html[data-html-export="1"] .status-msg-box {
    display: none !important;
  }

  .status-msg-box {
    display: none;
    align-items: center;
    gap: 10px;
    margin-bottom: 8px;
    padding: 8px 14px;
    border-radius: 8px;
    border: 1.5px solid var(--c-blue);
    border-left: 6px solid var(--c-blue);
    background: var(--td-blue-odd);
    color: var(--text);
    font-size: 12px;
    font-weight: 600;
  }
  .status-msg-box.show { display: flex; }
  .status-msg-box.is-success {
    border-color: var(--c-green);
    border-left-color: var(--c-green);
    background: var(--td-green-odd);
  }
  .status-msg-box.is-error {
    border-color: var(--c-red);
    border-left-color: var(--c-red);
    background: var(--td-red-odd);
  }
  .status-spinner {
    width: 14px;
    height: 14px;
    border: 2.5px solid rgba(29,78,216,.25);
    border-top-color: var(--c-blue);
    border-radius: 50%;
    animation: mpSpin 0.8s linear infinite;
    flex-shrink: 0;
  }
  .status-msg-box.is-success .status-spinner,
  .status-msg-box.is-error .status-spinner {
    display: none;
  }
  @keyframes mpSpin {
    to { transform: rotate(360deg); }
  }

  .locked-badge { cursor:default; user-select:none; pointer-events:none; }

  .tool-badge { display:inline-block; padding:2px 8px; border-radius:999px; font-size:10px; font-weight:700; color:#fff; opacity:0.35; border:1px solid var(--border); }
  .tool-badge.lit { opacity:1; color:#fff; box-shadow:0 0 0 1px rgba(255,255,255,.18); }
  .tool-badge.mp { background:var(--c-red); border-color:var(--c-red); }
  .tool-badge.et { background:var(--c-orange); border-color:var(--c-orange); }
  .tool-badge.fp { background:var(--c-yellow); border-color:var(--c-yellow); }
  .tool-badge.fm { background:var(--c-green); border-color:var(--c-green); }
  .tool-badge.it { background:var(--c-blue); border-color:var(--c-blue); }

  .badge-indigo { background:rgba(67,56,202,.16); color:var(--c-indigo); border-color:rgba(67,56,202,.32); }
  [data-theme="dark"] .badge-indigo { background:rgba(129,140,248,.22); color:#c7d2fe; border-color:rgba(129,140,248,.38); }

  .badge-mismatch { background:rgba(109,40,217,.18); color:var(--c-violet); border-color:rgba(109,40,217,.36); }
  [data-theme="dark"] .badge-mismatch { background:rgba(167,139,250,.24); color:#ddd6fe; border-color:rgba(167,139,250,.40); }

  .filter-bar { display:none; align-items:center; gap:8px; margin-bottom:8px; padding:6px 10px; border-radius:6px; background:var(--card); border:1px solid var(--border); font-size:11px; }
  .filter-bar.show { display:flex; }
  .meta-stack { display:flex; flex-direction:column; gap:3px; color:var(--muted); font-size:12px; font-weight:500; }
  .meta-row1, .meta-row2 { display:flex; flex-wrap:wrap; align-items:center; gap:4px; }
  .meta-row3 { display:flex; flex-wrap:wrap; align-items:center; gap:6px; margin-top:1px; }
  .meta-stack .target-inline { color:var(--text); font-size:1.35em; font-style:italic; font-weight:700; }
  .meta-mp-group { display:inline-flex; align-items:center; gap:4px; }
  .meta-pair { display:inline-flex; align-items:center; gap:3px; }
  .meta-badge { display:inline-block; padding:1px 7px; border-radius:999px; font-size:10px; font-weight:700; color:#fff; border:1px solid transparent; line-height:1.35; }
  .meta-badge.is-unlit { opacity:0.32; }
  .meta-badge.is-lit, .meta-badge.lit { opacity:1; }
  .meta-badge-mp { background:var(--c-red); border-color:var(--c-red); }
  .meta-badge-selfcontained { background:#0f172a; border-color:#475569; color:#f8fafc; font-family:"Cascadia Code",Consolas,monospace; }
  [data-theme="dark"] .meta-badge-selfcontained { background:#334155; border-color:#64748b; color:#f8fafc; }
  .meta-badge-recursive { background:var(--c-orange); border-color:var(--c-orange); }
  .meta-badge-fast { background:var(--c-yellow); border-color:var(--c-yellow); }
  .meta-badge-audio { background:var(--c-green); border-color:var(--c-green); }
  .meta-row4 { display:flex; flex-wrap:wrap; align-items:center; gap:8px; margin-top:2px; }
  .meta-badge-sha256 { background:var(--c-violet); border-color:var(--c-violet); }
  .meta-badge-batch { background:var(--c-indigo); border-color:var(--c-indigo); }
  .meta-badge-tolerance { background:var(--c-violet); border-color:var(--c-violet); }
  .meta-badge-workers { background:var(--c-indigo); border-color:var(--c-indigo); }
  .meta-badge-val { font-weight:700; color:var(--text); font-size:11px; }
  .filter-bar button.clear-badge-btn { padding:2px 8px; border-radius:4px; font-size:10px; font-weight:700; cursor:pointer; background:rgba(67,56,202,.16); color:var(--c-indigo); border:1px solid rgba(67,56,202,.32); }
  [data-theme="dark"] .filter-bar button.clear-badge-btn { background:rgba(129,140,248,.22); color:#c7d2fe; border-color:rgba(129,140,248,.38); }
  .filter-bar button.clear-badge-btn:hover { opacity:0.88; }

  html[data-html-export="1"] .cards,
  html[data-html-export="1"] .export-links,
  html[data-html-export="1"] .script-badge-slot,
  html[data-html-export="1"] .filter-bar,
  html[data-html-export="1"] .filter-bar.show,
  html[data-html-export="1"] .meta-stats-tail,
  html[data-html-export="1"] .meta-row3,
  html[data-html-export="1"] .meta-row4 { display:none !important; }

  .table-toolbar { display:flex; justify-content:flex-end; align-items:center; gap:6px; margin-bottom:5px; font-size:11px; color:var(--muted); user-select:none; }
  .row-limit-btn { padding:2px 8px; border-radius:5px; border:1px solid var(--border); background:var(--card); color:var(--text); font-weight:700; font-size:11px; cursor:pointer; transition:background .12s, color .12s, border-color .12s; }
  .row-limit-btn:hover { background:var(--hover); }
  .row-limit-btn.active { background:var(--c-indigo); color:#fff; border-color:var(--c-indigo); }
  .wrap { overflow-x:auto; overflow-y:auto; max-height:calc(15 * 27px + 54px); border:1px solid var(--border); border-radius:8px; background:var(--card); }
  table { border-collapse:separate; border-spacing:0; width:max-content; min-width:100%; }
  th, td { padding:5px 8px; height:27px; box-sizing:border-box; border-right:1px solid var(--border); border-bottom:1px solid var(--border); white-space:nowrap; }
  thead th { position:sticky; z-index:2; color:#fff; font-weight:600; text-align:left; transition:opacity .15s; }
  thead tr.hdr-top th { top:0; z-index:3; opacity:0.92; }
  thead tr.hdr-sub th { top:27px; z-index:2; opacity:0.78; }
  th.sticky-col { position:sticky; z-index:4; background:var(--fix-th); color:var(--fix-th-text); text-align:left; font-weight:600; font-style:normal; }
  thead tr.hdr-top th.sticky-col { z-index:5; opacity:0.97; }
  thead tr.hdr-sub th.sticky-col { z-index:4; opacity:0.93; }

  th.sticky-col.path-sec-hdr,
  th.sticky-col.path-sec-sub.c-fn,
  th.sticky-col.path-sec-sub.c-st {
    font-family:inherit;
    font-size:inherit;
    font-style:normal;
    font-weight:700;
    background:var(--fix-th);
    color:var(--fix-th-text);
  }

  td.sticky-col { position:sticky; z-index:1; }
  tbody tr:nth-child(odd) td.sticky-col  { background:var(--fix-td-odd); }
  tbody tr:nth-child(even) td.sticky-col { background:var(--fix-td-even); }

  th.bg-red    { background:var(--c-red); }
  th.bg-orange { background:var(--c-orange); }
  th.bg-yellow { background:var(--c-yellow); }
  th.bg-green  { background:var(--c-green); }
  th.bg-blue   { background:var(--c-blue); }
  th.bg-indigo { background:var(--c-indigo); }
  th.bg-violet { background:var(--c-violet); }

  tbody tr:nth-child(odd) td.bg-red    { background:var(--td-red-odd); }
  tbody tr:nth-child(even) td.bg-red   { background:var(--td-red-even); }
  tbody tr:nth-child(odd) td.bg-orange { background:var(--td-orange-odd); }
  tbody tr:nth-child(even) td.bg-orange{ background:var(--td-orange-even); }
  tbody tr:nth-child(odd) td.bg-yellow { background:var(--td-yellow-odd); }
  tbody tr:nth-child(even) td.bg-yellow{ background:var(--td-yellow-even); }
  tbody tr:nth-child(odd) td.bg-green  { background:var(--td-green-odd); }
  tbody tr:nth-child(even) td.bg-green { background:var(--td-green-even); }
  tbody tr:nth-child(odd) td.bg-blue   { background:var(--td-blue-odd); }
  tbody tr:nth-child(even) td.bg-blue  { background:var(--td-blue-even); }
  tbody tr:nth-child(odd) td.bg-indigo { background:var(--td-indigo-odd); }
  tbody tr:nth-child(even) td.bg-indigo{ background:var(--td-indigo-even); }
  tbody tr:nth-child(odd) td.bg-violet { background:var(--td-violet-odd); }
  tbody tr:nth-child(even) td.bg-violet{ background:var(--td-violet-even); }

  tbody tr:hover td,
  tbody tr:hover td.sticky-col { background:var(--hover) !important; }

  th.c-fn, td.c-fn { width:44ch; min-width:44ch; max-width:44ch; overflow:hidden; text-overflow:ellipsis; }
  th.c-st, td.c-st { border-right:2px solid var(--border); }

  .na-val { color:var(--muted); font-style:normal; }
  .dt-cand-italic { font-style:italic; }
  .dt-match-created { font-style:normal; font-weight:700; text-decoration:none; padding:1px 4px; border-radius:3px; }
  .dt-match-modified { font-style:normal; font-weight:700; text-decoration:none; padding:1px 4px; border-radius:3px; }

  .dt-match-created-locked { color:var(--c-blue); background-color:var(--match-created-locked-bg); }
  .dt-match-created-partial { color:var(--c-green); background-color:var(--match-created-partial-bg); }
  .dt-match-created-draft { color:var(--c-red); background-color:var(--match-created-draft-bg); }

  .dt-match-modified-locked { color:var(--c-blue); background-color:var(--match-modified-locked-bg); }
  .dt-match-modified-partial { color:var(--c-green); background-color:var(--match-modified-partial-bg); }
  .dt-match-modified-draft { color:var(--c-red); background-color:var(--match-modified-draft-bg); }

  [data-theme="dark"] .dt-match-created-locked,
  [data-theme="dark"] .dt-match-modified-locked { color:#93c5fd; }
  [data-theme="dark"] .dt-match-created-partial,
  [data-theme="dark"] .dt-match-modified-partial { color:#86efac; }
  [data-theme="dark"] .dt-match-created-draft,
  [data-theme="dark"] .dt-match-modified-draft { color:#fca5a5; }

  .badge { display:inline-block; padding:1px 6px; border-radius:4px; font-size:10px; font-weight:700; background:rgba(29,78,216,.15); color:var(--c-blue); border:1px solid rgba(29,78,216,.28); margin-right:3px; }
  [data-theme="dark"] .badge { background:rgba(96,165,250,.20); color:#93c5fd; border-color:rgba(96,165,250,.35); }
  .badge-mp { background:var(--c-red); color:#fff; border-color:var(--c-red); font-weight:700; }
  [data-theme="dark"] .badge-mp { background:var(--c-red); color:#fff; border-color:var(--c-red); font-weight:700; }
  .badge.badge-red    { background:rgba(185,28,28,.16); color:var(--c-red); border-color:rgba(185,28,28,.34); }
  .badge.badge-orange { background:rgba(194,65,12,.16); color:var(--c-orange); border-color:rgba(194,65,12,.34); }
  .badge.badge-yellow { background:rgba(161,98,7,.16); color:var(--c-yellow); border-color:rgba(161,98,7,.34); }
  .badge.badge-green  { background:rgba(21,128,61,.16); color:var(--c-green); border-color:rgba(21,128,61,.34); }
  .badge.badge-blue   { background:rgba(29,78,216,.16); color:var(--c-blue); border-color:rgba(29,78,216,.34); }
  .badge.badge-indigo { background:rgba(67,56,202,.16); color:var(--c-indigo); border-color:rgba(67,56,202,.34); }
  .badge.badge-violet { background:rgba(109,40,217,.16); color:var(--c-violet); border-color:rgba(109,40,217,.34); }
  [data-theme="dark"] .badge.badge-red    { background:rgba(248,113,113,.22); color:#fca5a5; border-color:rgba(248,113,113,.38); }
  [data-theme="dark"] .badge.badge-orange { background:rgba(251,146,60,.22); color:#fdba74; border-color:rgba(251,146,60,.38); }
  [data-theme="dark"] .badge.badge-yellow { background:rgba(250,204,21,.22); color:#fde047; border-color:rgba(250,204,21,.38); }
  [data-theme="dark"] .badge.badge-green  { background:rgba(74,222,128,.22); color:#86efac; border-color:rgba(74,222,128,.38); }
  [data-theme="dark"] .badge.badge-blue   { background:rgba(96,165,250,.22); color:#93c5fd; border-color:rgba(96,165,250,.38); }
  [data-theme="dark"] .badge.badge-indigo { background:rgba(129,140,248,.22); color:#c7d2fe; border-color:rgba(129,140,248,.38); }
  [data-theme="dark"] .badge.badge-violet { background:rgba(167,139,250,.22); color:#ddd6fe; border-color:rgba(167,139,250,.38); }
  .badge-gps { background:rgba(21,128,61,.16); color:var(--c-green); border-color:rgba(21,128,61,.34); }
  [data-theme="dark"] .badge-gps { background:rgba(74,222,128,.22); color:#86efac; border-color:rgba(74,222,128,.38); }

  .badge-kind { background:rgba(51,65,85,.14); color:var(--text); border-color:rgba(100,116,139,.35); }
  [data-theme="dark"] .badge-kind { background:rgba(148,163,184,.18); color:#e2e8f0; border-color:rgba(148,163,184,.35); }

  .badge-kind-video { background:rgba(67,56,202,.16); color:var(--c-indigo); border-color:rgba(67,56,202,.32); }
  [data-theme="dark"] .badge-kind-video { background:rgba(129,140,248,.22); color:#c7d2fe; border-color:rgba(129,140,248,.38); }

  .badge-kind-image { background:rgba(29,78,216,.16); color:var(--c-blue); border-color:rgba(29,78,216,.32); }
  [data-theme="dark"] .badge-kind-image { background:rgba(96,165,250,.22); color:#93c5fd; border-color:rgba(96,165,250,.38); }

  .badge-kind-audio { background:rgba(21,128,61,.16); color:var(--c-green); border-color:rgba(21,128,61,.32); }
  [data-theme="dark"] .badge-kind-audio { background:rgba(74,222,128,.22); color:#86efac; border-color:rgba(74,222,128,.38); }

  .badge-kind-doc { background:rgba(194,65,12,.16); color:var(--c-orange); border-color:rgba(194,65,12,.32); }
  [data-theme="dark"] .badge-kind-doc { background:rgba(251,146,60,.22); color:#fdba74; border-color:rgba(251,146,60,.38); }

  .badge-kind-other { background:rgba(161,98,7,.16); color:var(--c-yellow); border-color:rgba(161,98,7,.32); }
  [data-theme="dark"] .badge-kind-other { background:rgba(250,204,21,.22); color:#fde047; border-color:rgba(250,204,21,.38); }

  .badge-sync-locked { background:var(--sync-locked-bg); color:var(--c-blue); border-color:rgba(29,78,216,.32); }
  [data-theme="dark"] .badge-sync-locked { color:#93c5fd; border-color:rgba(96,165,250,.38); }

  .badge-sync-partial { background:var(--sync-partial-bg); color:var(--c-green); border-color:rgba(21,128,61,.32); }
  [data-theme="dark"] .badge-sync-partial { color:#86efac; border-color:rgba(74,222,128,.38); }

  .badge-sync-drift { background:var(--sync-draft-bg); color:var(--c-red); border-color:rgba(185,28,28,.32); }
  [data-theme="dark"] .badge-sync-drift { color:#fca5a5; border-color:rgba(248,113,113,.38); }

  .badge-ready { background:rgba(185,28,28,.16); color:var(--c-red); border-color:rgba(185,28,28,.32); }
  [data-theme="dark"] .badge-ready { background:rgba(248,113,113,.22); color:#fca5a5; border-color:rgba(248,113,113,.38); }

  .badge-codec { background:rgba(67,56,202,.15); color:var(--c-indigo); border-color:rgba(67,56,202,.30); }
  [data-theme="dark"] .badge-codec { background:rgba(129,140,248,.22); color:#c7d2fe; border-color:rgba(129,140,248,.35); }

  .badge-hdr { background:rgba(109,40,217,.16); color:var(--c-violet); border-color:rgba(109,40,217,.32); }
  [data-theme="dark"] .badge-hdr { background:rgba(167,139,250,.22); color:#ddd6fe; border-color:rgba(167,139,250,.38); }

  .badge-violet { background:rgba(109,40,217,.16); color:var(--c-violet); border-color:rgba(109,40,217,.32); }
  [data-theme="dark"] .badge-violet { background:rgba(167,139,250,.22); color:#ddd6fe; border-color:rgba(167,139,250,.38); }

  .badge-ok { background:rgba(21,128,61,.16); color:var(--c-green); border-color:rgba(21,128,61,.32); }
  [data-theme="dark"] .badge-ok { background:rgba(74,222,128,.20); color:#86efac; border-color:rgba(74,222,128,.35); }

  .badge-warn { background:rgba(185,28,28,.16); color:var(--c-red); border-color:rgba(185,28,28,.32); }
  [data-theme="dark"] .badge-warn { background:rgba(248,113,113,.20); color:#fca5a5; border-color:rgba(248,113,113,.35); }

  .badge-cam { background:rgba(194,65,12,.15); color:var(--c-orange); border-color:rgba(194,65,12,.30); }
  [data-theme="dark"] .badge-cam { background:rgba(251,146,60,.20); color:#fdba74; border-color:rgba(251,146,60,.35); }
  .badge-atmos { background:rgba(109,40,217,.18); color:var(--c-violet); border-color:rgba(109,40,217,.38); }
  [data-theme="dark"] .badge-atmos { background:rgba(167,139,250,.24); color:#ddd6fe; border-color:rgba(167,139,250,.42); }
  .badge-dolby51 { background:rgba(29,78,216,.18); color:var(--c-blue); border-color:rgba(29,78,216,.38); }
  [data-theme="dark"] .badge-dolby51 { background:rgba(96,165,250,.24); color:#93c5fd; border-color:rgba(96,165,250,.42); }

  .top-left { flex:1 1 auto; min-width:240px; }
  .top-center { flex:1 1 auto; display:flex; justify-content:center; align-items:center; }
  .mem-warn {
    display:none;
    padding:6px 14px;
    border-radius:6px;
    background:#b91c1c;
    color:#fef08a;
    font-weight:700;
    font-size:12px;
    border:2px solid #facc15;
    box-shadow:0 2px 8px rgba(0,0,0,.25);
  }
  .mem-warn.show { display:inline-block; }
  .cam-detail { font-size:11px; color:var(--muted); margin-left:2px; }
  .muted { color:var(--muted); }
</style>
</head>
<body>
<div class="top">
  <div class="top-left">
    <div class="title-row">
      <h2><span class="brand-title">M-PULSE /$(Html-Enc $Mode.ToLowerInvariant())</span></h2>
      <span class="selected-badge-slot" id="selectedBadgeSlot">
        <span class="badge locked-badge" id="exportedSelectedBadge" style="display:none;"></span>
      </span>
      <span class="export-links">
        <button type="button" class="export-link" id="dlHtmlBtn" title="Download filtered/visible HTML snapshot">html</button>|<button type="button" class="export-link" id="dlTsvBtn" title="Download FULL 2-tier header TSV (all rows)">tsv</button>|<button type="button" class="export-link" id="dlJsonBtn" title="Download FULL raw Go helper JSON (all rows)">json(full)</button>|<button type="button" class="export-link" id="dlGsheetBtn" title="Send all rows matching current filter to Google Sheet">GoogleSheet</button>
      </span>
      <span class="script-badge-slot">
        <span class="script-badge disabled" id="scriptBadgeBtn" title="Download COMMIT, ROLLBACK scripts and README guide (enabled when PARTIAL or DRIFT is selected with >= 1 matching row)">Script</span>

        <label id="instructionToggleWrap" style="display:inline-flex;align-items:center;gap:5px;margin-left:8px;cursor:pointer;user-select:none;font-size:12px;">
          <input type="checkbox" id="includeInstructionChk" checked>
          <span>instruction</span>
        </label>

        </span>
    </div>
    <div class="meta-stack" id="metaLine">
      <div class="meta-row1"></div>
      <div class="meta-row2">$(Html-Enc $lblItems): <span id="metaItemsCount">$totalFormatted</span><span class="meta-stats-tail"> | $(Html-Enc $lblElapsed): ${elapsedSecDisplay}s, ${perFileSecDisplay}s/file</span></div>
      $metaRow3Html
    </div>
  </div>
  <div class="top-center">
    <div class="mem-warn" id="memWarnBanner" role="alert">$(Html-Enc $lblMemWarn)</div>
  </div>
  <div style="display:flex;gap:10px;align-items:center;flex-wrap:wrap;">
    <div class="theme-btns" id="themeBtns">
      <button type="button" data-t="Light">$(Html-Enc $lblLight)</button>
      <button type="button" data-t="Dark">$(Html-Enc $lblDark)</button>
      <button type="button" data-t="Auto">$(Html-Enc $lblAuto)</button>
    </div>
  </div>
</div>

<div class="cards" id="summaryCards">
  <div class="summary-group" data-group="total">
    <span class="summary-group-label">TOTAL</span>
    <div class="card shown-gauge-card" id="card-SHOWN" role="button" tabindex="0" title="Click to load 500 more rows (initial: 100)">
      <div class="k"><span>$(Html-Enc $lblShown)</span><span class="shown-action-pill" id="shownActionPill">$(Html-Enc $lblLoadMore)</span></div>
      <div class="v" id="shownCountVal">$initDispFormatted / $totalFormatted</div>
      <div class="max-fetch-hint">$(Html-Enc $lblMaxFetch): $maxSafeRowsFormatted</div>
    </div>
    <div class="card" id="card-TOTAL">
      <div class="k"><span class="badge locked-badge">$(Html-Enc $lblTotal)</span></div>
      <div class="v" id="totalCountVal">$totalFormatted</div>
    </div>
  </div>
  <div class="summary-group" data-group="sync">
    <span class="summary-group-label">SYNC</span>
    <div class="card" id="card-LOCKED"><div class="k"><span class="badge badge-sync-locked filter-badge$lockedZeroCls" data-filter-sync="LOCKED" data-badge-label="LOCKED" data-badge-class="badge badge-sync-locked" data-count="$locked" title="Click to filter/toggle LOCKED rows">$(Html-Enc $lblLocked)</span></div><div class="v">$locked</div></div>
    <div class="card" id="card-PARTIAL"><div class="k"><span class="badge badge-sync-partial filter-badge$partialZeroCls" data-filter-sync="PARTIAL" data-badge-label="PARTIAL" data-badge-class="badge badge-sync-partial" data-count="$partial" title="Click to filter/toggle PARTIAL rows">$(Html-Enc $lblPartial)</span></div><div class="v">$partial</div></div>
    <div class="card" id="card-DRIFT"><div class="k"><span class="badge badge-sync-drift filter-badge$driftZeroCls" data-filter-sync="DRIFT" data-badge-label="DRIFT" data-badge-class="badge badge-sync-drift" data-count="$drift" title="Click to filter/toggle DRIFT rows">$(Html-Enc $lblDrift)</span></div><div class="v">$drift</div></div>
  </div>
  <div class="summary-group" data-group="flags">
    <span class="summary-group-label">FLAGS</span>
    <div class="card" id="card-BADGE-mismatch"><div class="k"><span class="badge badge-mismatch filter-badge$mismatchZeroCls" data-filter-badge="missmatch" data-badge-label="MISMATCH" data-badge-class="badge badge-mismatch" data-count="$mismatchItems" title="Click to filter/toggle rows with Missmatch badge">$(Html-Enc $lblMismatchCard)</span></div><div class="v">$mismatchItems</div></div>
    <div class="card" id="card-BADGE-gps"><div class="k"><span class="badge badge-gps filter-badge$gpsZeroCls" data-filter-badge="gps" data-badge-label="GPS" data-badge-class="badge badge-gps" data-count="$gpsItems" title="Click to filter/toggle rows with GPS badge">GPS</span></div><div class="v">$gpsItems</div></div>
    <div class="card" id="card-BADGE-audio"><div class="k"><span class="badge badge-green filter-badge$audioZeroCls" data-filter-badge="audio" data-badge-label="AUDIO" data-badge-class="badge badge-green" data-count="$audioItems" title="Click to filter/toggle rows with AUDIO badge">AUDIO</span></div><div class="v">$audioItems</div></div>
  </div>
</div>

<div class="limit-msg-box" id="limitMsgBox" role="alert">
  <div class="limit-msg-icon">&#9888;</div>
  <div class="limit-msg-body" id="limitMsgText"></div>
</div>

<div class="status-msg-box" id="statusMsgBox" role="status" aria-live="polite">
  <span class="status-spinner" id="statusSpinner"></span>
  <span id="statusMsgText"></span>
</div>

<div class="filter-bar" id="filterBar">
  <span id="filterStatusText">$(Html-Enc $lblFilterActive)</span>
  <button type="button" class="badge badge-ready clear-badge-btn" id="clearFilterBtn">$(Html-Enc $lblClearFilter)</button>
</div>

<div class="table-toolbar" id="rowLimitBar"><span>Rows:</span><button type="button" class="row-limit-btn active" data-row-limit="15">15</button><button type="button" class="row-limit-btn" data-row-limit="50">50</button><button type="button" class="row-limit-btn" data-row-limit="100">100</button></div>
<div class="wrap" id="tblWrap">
<table id="mpTbl">
  <thead>
    <tr class="hdr-top">
      <th class="sticky-col c-fn path-sec-hdr" colspan="2" title="$(Html-Enc $resolvedTarget)">$(Html-Enc $resolvedTarget)</th>
      <th class="bg-red" id="scroll-resolved-date" colspan="2">$(Html-Enc $grpResolvedDate)</th>
      <th class="bg-orange" colspan="2">$(Html-Enc $grpEmbeddedTag)</th>
      <th class="bg-yellow" colspan="2">$(Html-Enc $grpNameParsed)</th>
      <th class="bg-green" id="scroll-filesystem" colspan="2">$(Html-Enc $grpFileSystem)</th>
"@)

    if ($isDash) {
        $audioColSpan = if ($showAudioCheckCols) { 7 } else { 3 }
        [void]$sb.AppendLine(@"
      <th class="bg-blue" id="scroll-general" colspan="4">$(Html-Enc $grpGeneral)</th>
      <th class="bg-indigo" colspan="6">$(Html-Enc $grpVideo)</th>
      <th class="bg-violet" colspan="$audioColSpan">$(Html-Enc $grpAudio)</th>
      <th class="bg-red" colspan="4">$(Html-Enc $grpStreamCompat)</th>
      <th class="bg-orange" colspan="2">$(Html-Enc $grpSourceTool)</th>
"@)
    }

    [void]$sb.AppendLine(@"
    </tr>
    <tr class="hdr-sub">
      <th class="sticky-col c-fn path-sec-sub">$(Html-Enc $colFileName)</th>
      <th class="sticky-col c-st path-sec-sub">$(Html-Enc $colSyncStatus)</th>
      <th class="bg-red">$(Html-Enc $colCreated)</th>
      <th class="bg-red">$(Html-Enc $colModified)</th>
      <th class="bg-orange">$(Html-Enc $colCaptured)</th>
      <th class="bg-orange">$(Html-Enc $colCreated)</th>
      <th class="bg-yellow">$(Html-Enc $colCreated)</th>
      <th class="bg-yellow">$(Html-Enc $colModified)</th>
      <th class="bg-green">$(Html-Enc $colCreated)</th>
      <th class="bg-green">$(Html-Enc $colModified)</th>
"@)

    if ($isDash) {
        [void]$sb.AppendLine(@"
      <th class="bg-blue">$(Html-Enc $colTypeFormat)</th>
      <th class="bg-blue">$(Html-Enc $colBadges)</th>
      <th class="bg-blue">$(Html-Enc $colFileSize)</th>
      <th class="bg-blue">$(Html-Enc $colDuration)</th>
      <th class="bg-indigo">$(Html-Enc $colResolution)</th>
      <th class="bg-indigo">$(Html-Enc $colFps)</th>
      <th class="bg-indigo">$(Html-Enc $colCodec)</th>
      <th class="bg-indigo">$(Html-Enc $colBitrate)</th>
      <th class="bg-indigo">$(Html-Enc $colColorSpace)</th>
      <th class="bg-indigo">$(Html-Enc $colHdr)</th>
      <th class="bg-violet">$(Html-Enc $colCodec)</th>
      <th class="bg-violet">$(Html-Enc $colBitrate)</th>
      <th class="bg-violet">$(Html-Enc $colSampleRate)</th>
"@)
        if ($showAudioCheckCols) {
            [void]$sb.AppendLine(@"
      <th class="bg-violet">$(Html-Enc $colReplayGain)</th>
      <th class="bg-violet">$(Html-Enc $colMeasuredDb)</th>
      <th class="bg-violet">$(Html-Enc $colPeakDb)</th>
      <th class="bg-violet">$(Html-Enc $colGainAdjust)</th>
"@)
        }
        [void]$sb.AppendLine(@"
      <th class="bg-red">$(Html-Enc $colProfileTier)</th>
      <th class="bg-red">$(Html-Enc $colProgressive)</th>
      <th class="bg-red">$(Html-Enc $colCfr)</th>
      <th class="bg-red">$(Html-Enc $colAudio48k)</th>
      <th class="bg-orange">$(Html-Enc $colDeviceCam)</th>
      <th class="bg-orange">$(Html-Enc $colEncoderTool)</th>
"@)
    }

    [void]$sb.AppendLine("    </tr></thead><tbody>")

    $htmlRenderSw = [System.Diagnostics.Stopwatch]::StartNew()
    $htmlRowIndex = 0
    $htmlRowInterval = [Math]::Max(1, [int][Math]::Ceiling($total / 4.0))

    $syncBadgeCache = @{
        "LOCKED"  = "<span class='badge badge-sync-locked'>LOCKED</span>"
        "PARTIAL" = "<span class='badge badge-sync-partial'>PARTIAL</span>"
        "DRIFT"   = "<span class='badge badge-sync-drift'>DRIFT</span>"
    }

    foreach ($it in $items) {
        $htmlRowIndex++
        $kindLower = if ([string]::IsNullOrWhiteSpace($it.kind)) { "file" } else { $it.kind.Trim().ToLowerInvariant() }
        $isNonMediaBlank = ($kindLower -eq "image" -or $kindLower -eq "document" -or $kindLower -eq "file")
        $isAudioOnlyRes  = ($kindLower -eq "audio")
        $canShowDuration = ($kindLower -eq "video" -or $kindLower -eq "audio")

        $syncUp = $it.sync_status.ToUpperInvariant()
        $syncBadge = if ($syncBadgeCache.ContainsKey($syncUp)) {
            $syncBadgeCache[$syncUp]
        } else {
            $syncCls = Get-SyncBadgeClass $syncUp
            "<span class='badge $syncCls'>" + (Html-Enc $syncUp) + "</span>"
        }

        $pCreateHtml = Format-ResolvedDateCell $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $pModHtml    = Format-ResolvedDateCell $it.prime_candidate_modified "dt-match-modified" $syncUp "modified"

        $tShootHtml  = Format-DateCompareCell $it.tag_shooting_dt $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $tCreateHtml = Format-DateCompareCell $it.tag_create_dt   $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $eCreateHtml = Format-NameParsedCell  $it.ext_create_dt   $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $fCreateHtml = Format-DateCompareCell $it.fs_created_dt   $it.prime_candidate_created  "dt-match-created"  $syncUp "created"

        $eModHtml    = Format-NameParsedCell  $it.ext_modify_dt   $it.prime_candidate_modified "dt-match-modified" $syncUp "modified"
        $fModHtml    = Format-DateCompareCell $it.fs_modified_dt  $it.prime_candidate_modified "dt-match-modified" $syncUp "modified"

        $badgesArr = $it.badges
        $dataBadges = ""
        if ($null -ne $badgesArr -and $badgesArr.Count -gt 0) {
            $codeList = [System.Collections.Generic.List[string]]::new($badgesArr.Count)
            foreach ($b in $badgesArr) {
                if ($null -ne $b -and -not [string]::IsNullOrWhiteSpace([string]$b.Code)) {
                    [void]$codeList.Add(([string]$b.Code).ToLowerInvariant())
                }
            }
            $dataBadges = $codeList -join ","
        }

        $dur = $it.duration

        $fnEnc   = Html-Enc $it.file_name
        $fullEnc = Html-Enc $it.full_name

        [void]$sb.Append("<tr data-sync='").Append($syncUp).Append("' data-kind='").Append($kindLower).Append("' data-badges='").Append((Html-Enc $dataBadges)).AppendLine("'>")
        [void]$sb.Append("<td class='sticky-col c-fn' title='").Append($fullEnc).Append("'>").Append($fnEnc).AppendLine("</td>")
        [void]$sb.Append("<td class='sticky-col c-st'>").Append($syncBadge).AppendLine("</td>")
        [void]$sb.Append("<td class='bg-red'>").Append($pCreateHtml).AppendLine("</td>")
        [void]$sb.Append("<td class='bg-red'>").Append($pModHtml).AppendLine("</td>")
        [void]$sb.Append("<td class='bg-orange'>").Append($tShootHtml).AppendLine("</td>")
        [void]$sb.Append("<td class='bg-orange'>").Append($tCreateHtml).AppendLine("</td>")
        [void]$sb.Append("<td class='bg-yellow'>").Append($eCreateHtml).AppendLine("</td>")
        [void]$sb.Append("<td class='bg-yellow'>").Append($eModHtml).AppendLine("</td>")
        [void]$sb.Append("<td class='bg-green'>").Append($fCreateHtml).AppendLine("</td>")
        [void]$sb.Append("<td class='bg-green'>").Append($fModHtml).AppendLine("</td>")

        $durCellHtml = if (-not $canShowDuration) {
            ""
        } elseif ([string]::IsNullOrWhiteSpace($dur) -or (Test-IsNaOrUnknown $dur) -or $dur.Trim() -eq "-") {
            "<span class='na-val'>n/a</span>"
        } else {
            Html-Enc $dur.Trim()
        }

        if ($isDash) {
            $kcHtml   = Format-KindContainerCell $it.kind $it.container
            $bHtml    = Format-BadgesCellHtml $badgesArr
            $sizeHtml = Format-TextOrNaCell $it.size_label
            $durHtml  = $durCellHtml

            [void]$sb.Append("<td class='bg-blue'>").Append($kcHtml).AppendLine("</td>")
            [void]$sb.Append("<td class='bg-blue'>").Append($bHtml).AppendLine("</td>")
            [void]$sb.Append("<td class='bg-blue'>").Append($sizeHtml).AppendLine("</td>")
            [void]$sb.Append("<td class='bg-blue'>").Append($durHtml).AppendLine("</td>")

            if ($isNonMediaBlank) {
                [void]$sb.AppendLine("<td class='bg-indigo'></td><td class='bg-indigo'></td><td class='bg-indigo'></td><td class='bg-indigo'></td><td class='bg-indigo'></td><td class='bg-indigo'></td>")
                if ($showAudioCheckCols) {
                    [void]$sb.AppendLine("<td class='bg-violet'></td><td class='bg-violet'></td><td class='bg-violet'></td><td class='bg-violet'></td><td class='bg-violet'></td><td class='bg-violet'></td><td class='bg-violet'></td>")
                } else {
                    [void]$sb.AppendLine("<td class='bg-violet'></td><td class='bg-violet'></td><td class='bg-violet'></td>")
                }
                [void]$sb.AppendLine("<td class='bg-red'></td><td class='bg-red'></td><td class='bg-red'></td><td class='bg-red'></td>")
            } elseif ($isAudioOnlyRes) {
                $resHtml    = Format-TextOrNaCell $it.resolution
                $aCodecHtml = Format-AudioCodecBadge $it.a_codec
                $aBrHtml    = Format-AudioBitrateCell $it.a_bitrate_kbps
                $aSrHtml    = Format-AudioSampleRateBadge $it.a_sample_rate
                $ytModeHtml = Format-YtReadyModeBadge $it.yt_ready_mode $it.codec_tier $it.v_profile $it.v_level $it.v_codec
                $ytProgHtml = Format-YtBoolCell $it.yt_progressive
                $cfrHtml    = Format-YtBoolCell $it.yt_cfr
                $yt48kHtml  = Format-YtBoolCell $it.yt_audio_48k

                [void]$sb.Append("<td class='bg-indigo'>").Append($resHtml).AppendLine("</td><td class='bg-indigo'></td><td class='bg-indigo'></td><td class='bg-indigo'></td><td class='bg-indigo'></td><td class='bg-indigo'></td>")
                [void]$sb.Append("<td class='bg-violet'>").Append($aCodecHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-violet'>").Append($aBrHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-violet'>").Append($aSrHtml).AppendLine("</td>")
                if ($showAudioCheckCols) {
                    $rgHtml  = Format-ReplayGainBadge $it.replay_gain_display $it.replay_gain_track $it.replay_gain_album
                    $mDbHtml = Format-AudioDbCell $it.measured_db $it.audio_flag
                    $pDbHtml = Format-AudioDbCell $it.peak_db $it.audio_flag
                    $gDbHtml = Format-GainAdjustCell $it.gain_db
                    [void]$sb.Append("<td class='bg-violet'>").Append($rgHtml).AppendLine("</td>")
                    [void]$sb.Append("<td class='bg-violet'>").Append($mDbHtml).AppendLine("</td>")
                    [void]$sb.Append("<td class='bg-violet'>").Append($pDbHtml).AppendLine("</td>")
                    [void]$sb.Append("<td class='bg-violet'>").Append($gDbHtml).AppendLine("</td>")
                }
                [void]$sb.Append("<td class='bg-red'>").Append($ytModeHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-red'>").Append($ytProgHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-red'>").Append($cfrHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-red'>").Append($yt48kHtml).AppendLine("</td>")
            } else {
                $resHtml    = Format-TextOrNaCell $it.resolution
                $fpsHtml    = Format-TextOrNaCell $it.fps
                $vcHtml     = Format-VideoCodecCell $it.v_codec
                $vBrHtml    = Format-VideoBitrateCell $it.v_bitrate_kbps
                $cSpaceHtml = Format-ColorSpaceBadge $it.color_space
                $hdrHtml    = Format-HdrModeBadge $it.hdr_mode
                $aCodecHtml = Format-AudioCodecBadge $it.a_codec
                $aBrHtml    = Format-AudioBitrateCell $it.a_bitrate_kbps
                $aSrHtml    = Format-AudioSampleRateBadge $it.a_sample_rate
                $ytModeHtml = Format-YtReadyModeBadge $it.yt_ready_mode $it.codec_tier $it.v_profile $it.v_level $it.v_codec
                $ytProgHtml = Format-YtBoolCell $it.yt_progressive
                $cfrHtml    = Format-YtBoolCell $it.yt_cfr
                $yt48kHtml  = Format-YtBoolCell $it.yt_audio_48k

                [void]$sb.Append("<td class='bg-indigo'>").Append($resHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-indigo'>").Append($fpsHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-indigo'>").Append($vcHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-indigo'>").Append($vBrHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-indigo'>").Append($cSpaceHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-indigo'>").Append($hdrHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-violet'>").Append($aCodecHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-violet'>").Append($aBrHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-violet'>").Append($aSrHtml).AppendLine("</td>")
                if ($showAudioCheckCols) {
                    $rgHtml  = Format-ReplayGainBadge $it.replay_gain_display $it.replay_gain_track $it.replay_gain_album
                    $mDbHtml = Format-AudioDbCell $it.measured_db $it.audio_flag
                    $pDbHtml = Format-AudioDbCell $it.peak_db $it.audio_flag
                    $gDbHtml = Format-GainAdjustCell $it.gain_db
                    [void]$sb.Append("<td class='bg-violet'>").Append($rgHtml).AppendLine("</td>")
                    [void]$sb.Append("<td class='bg-violet'>").Append($mDbHtml).AppendLine("</td>")
                    [void]$sb.Append("<td class='bg-violet'>").Append($pDbHtml).AppendLine("</td>")
                    [void]$sb.Append("<td class='bg-violet'>").Append($gDbHtml).AppendLine("</td>")
                }
                [void]$sb.Append("<td class='bg-red'>").Append($ytModeHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-red'>").Append($ytProgHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-red'>").Append($cfrHtml).AppendLine("</td>")
                [void]$sb.Append("<td class='bg-red'>").Append($yt48kHtml).AppendLine("</td>")
            }

            $camHtml = Format-CameraCell $it.camera_model
            $swHtml  = Format-EncoderToolCell $it.edit_software
            [void]$sb.Append("<td class='bg-orange'>").Append($camHtml).AppendLine("</td>")
            [void]$sb.Append("<td class='bg-orange'>").Append($swHtml).AppendLine("</td>")
        }
        [void]$sb.AppendLine("</tr>")

        if ($total -ge 1000 -and ($htmlRowIndex % $htmlRowInterval -eq 0) -and $htmlRowIndex -lt $total) {
            Write-MpLog -Stage "HTML_ROWS" -Message "Rendered $htmlRowIndex / $total table rows (elapsed: $([Math]::Round($htmlRenderSw.Elapsed.TotalSeconds, 2)) s)"
        }
    }
    $htmlRenderSw.Stop()
    Write-MpLog -Stage "HTML_BUILD" -Message "Built HTML DOM string ($total rows, length=$($sb.Length) chars) in $([Math]::Round($htmlRenderSw.Elapsed.TotalMilliseconds, 1)) ms ($([Math]::Round($htmlRenderSw.Elapsed.TotalSeconds, 3)) s)"

    [void]$sb.AppendLine(@"
</tbody></table></div>
<script>
(function(){
  const i18nMap = $jsI18nMap;
  const FILE_PREFIX = $jsPrefixLiteral;
  const MODE_UPPER = $jsModeUpperLiteral;
  const RAW_HELPER_JSON_B64 = "$jsRawHelperJsonB64";
  const FULL_TSV_B64 = "$jsFullTsvB64";
  const GSHEET_CFG = {
    spreadsheetId: $(($gsheetCfg.SpreadsheetId | ConvertTo-Json -Compress)),
    webAppUrl: $(($gsheetCfg.WebAppUrl | ConvertTo-Json -Compress)),
    chunkSize: $([int]$gsheetCfg.ChunkSize),
    hasConfigFile: $(if ($gsheetCfg.Found) { "true" } else { "false" })
  };

  function tr(s){ return (i18nMap && Object.prototype.hasOwnProperty.call(i18nMap, s)) ? i18nMap[s] : s; }

  function setStatusMessage(msg, state){
    const box = document.getElementById('statusMsgBox');
    const txt = document.getElementById('statusMsgText');
    if (!box || !txt) return;
    if (!msg) {
      box.classList.remove('show', 'is-success', 'is-error');
      txt.textContent = '';
      return;
    }
    box.classList.remove('is-success', 'is-error');
    if (state === 'success') box.classList.add('is-success');
    else if (state === 'error') box.classList.add('is-error');
    txt.textContent = msg;
    box.classList.add('show');
  }

  const key = 'mp_theme_v054_001';
  const initThemePref = (document.documentElement.getAttribute('data-theme-pref') || 'Light').trim() || 'Light';
  const pref = (initThemePref === 'Dark' || initThemePref === 'Auto' || initThemePref === 'Light') ? initThemePref : 'Light';
  function setTheme(p){
    localStorage.setItem(key, p);
    let eff = p;
    if (p === 'Auto') eff = (window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches) ? 'Dark' : 'Light';
    document.documentElement.setAttribute('data-theme', eff.toLowerCase());
    document.querySelectorAll('#themeBtns button').forEach(b => b.classList.toggle('active', b.dataset.t === p));
  }
  document.querySelectorAll('#themeBtns button').forEach(b => b.addEventListener('click', () => setTheme(b.dataset.t)));
  setTheme(pref);

  let visibleTableRowLimit = 15;

  function layoutSticky(){
    const topHdr = document.querySelector('#mpTbl thead tr.hdr-top');
    const subHdr = document.querySelector('#mpTbl thead tr.hdr-sub');
    const firstBodyRow = document.querySelector('#mpTbl tbody tr');
    const hTop = topHdr ? Math.round(topHdr.getBoundingClientRect().height) : 27;
    const hSub = subHdr ? Math.round(subHdr.getBoundingClientRect().height) : 27;
    const hRow = (firstBodyRow && firstBodyRow.getBoundingClientRect().height > 0) ? Math.round(firstBodyRow.getBoundingClientRect().height) : 27;
    document.querySelectorAll('#mpTbl thead tr.hdr-sub th').forEach(el => el.style.top = hTop + 'px');
    const wrap = document.getElementById('tblWrap');
    if (wrap) {
      const dispLimit = Math.max(1, visibleTableRowLimit || 15);
      const totalRowsH = hTop + hSub + (hRow * dispLimit) + 2;
      const availH = Math.max(hTop + hSub + hRow * 3, window.innerHeight - 24);
      wrap.style.maxHeight = Math.min(totalRowsH, availH) + 'px';
    }
    const c1 = document.querySelector('#mpTbl thead tr.hdr-sub th.c-fn') || document.querySelector('#mpTbl thead th.c-fn');
    const c2 = document.querySelector('#mpTbl thead tr.hdr-sub th.c-st') || document.querySelector('#mpTbl thead th.c-st');
    const w1 = c1 ? c1.getBoundingClientRect().width : 0;
    document.querySelectorAll('#mpTbl .c-fn').forEach(el => el.style.left = '0px');
    document.querySelectorAll('#mpTbl .c-st').forEach(el => el.style.left = w1 + 'px');
    return w1 + (c2 ? c2.getBoundingClientRect().width : 0);
  }

  document.querySelectorAll('#rowLimitBar .row-limit-btn[data-row-limit]').forEach(btn => {
    btn.addEventListener('click', () => {
      const n = parseInt(btn.getAttribute('data-row-limit') || '15', 10);
      if (!Number.isNaN(n) && n > 0) {
        visibleTableRowLimit = n;
        document.querySelectorAll('#rowLimitBar .row-limit-btn[data-row-limit]').forEach(b => {
          b.classList.toggle('active', b === btn);
        });
        layoutSticky();
      }
    });
  });

  function scrollInitialSectionIntoView(){
    const wrap = document.getElementById('tblWrap');
    if (!wrap) return;
    const stickyW = layoutSticky();
    if (MODE_UPPER === 'SYNC') {
      wrap.scrollLeft = 0;
      return;
    }
    if (MODE_UPPER === 'DASHBOARD') {
      const genHdr = document.getElementById('scroll-general');
      if (!genHdr) return;
      const wrapRect = wrap.getBoundingClientRect();
      const genRect = genHdr.getBoundingClientRect();
      const targetLeft = Math.max(0, wrap.scrollLeft + (genRect.left - wrapRect.left) - stickyW);
      wrap.scrollLeft = targetLeft;
    }
  }

  function getExportedBadgeFromCurrentLocation(){
    try {
      const pathname = decodeURIComponent(window.location.pathname || '');
      const base = pathname.split('/').pop() || '';
      const m = base.match(/^m-pulse_\d+_\d+_(?:DASHBOARD|SYNC)_(.+)\.html$/i);
      if (m && m[1]) {
        const tok = m[1].trim();
        if (tok && tok.toLowerCase() !== 'mediapulse' && tok.toLowerCase() !== 'mediapluse') {
          return tok;
        }
      }
    } catch (_) {}
    return '';
  }

  const INITIAL_LIMIT = 100;
  const STEP_SIZE = 500;
  const MAX_SAFE_ROWS = $($script:MaxSafeRows);
  let renderedLimit = INITIAL_LIMIT;
  let memExceeded = false;
  let showAllRows = false;
  let allRowsLoadedState = false;

  let activeSyncFilter = null;
  let activeKindFilter = null;
  let activeBadgeQuery = null;
  let lastMatchedRowCount = 0;
  let selectedBadgeLabel = 'mediapulse';
  let selectedBadgeClass = 'tool-badge mp lit locked-badge';

  function checkBrowserMemoryPressure(){
    if (renderedLimit >= MAX_SAFE_ROWS) {
      return true;
    }
    try {
      if (performance && performance.memory && performance.memory.jsHeapSizeLimit) {
        const ratio = performance.memory.usedJSHeapSize / performance.memory.jsHeapSizeLimit;
        if (ratio >= 0.80) return true;
      }
    } catch (_) {}
    return false;
  }

  function updateMemoryWarningUI(totalRowsCount){
    const boxEl = document.getElementById('limitMsgBox');
    const textEl = document.getElementById('limitMsgText');
    const shownCardEl = document.getElementById('card-SHOWN');
    const warnEl = document.getElementById('memWarnBanner');

    if (warnEl) {
      warnEl.classList.toggle('show', memExceeded);
    }

    if (boxEl && textEl) {
      if (memExceeded) {
        const tpl = tr('LIMIT_BOX_MSG');
        const msg = tpl
          .replace(/\{LIMIT\}/g, MAX_SAFE_ROWS.toLocaleString())
          .replace(/\{TOTAL\}/g, (totalRowsCount || 0).toLocaleString());
        textEl.textContent = msg;
        boxEl.classList.add('show');
      } else {
        boxEl.classList.remove('show');
      }
    }

    if (shownCardEl) {
      shownCardEl.classList.toggle('is-limit-reached', memExceeded);
      if (memExceeded) {
        shownCardEl.setAttribute('aria-disabled', 'true');
      } else {
        shownCardEl.removeAttribute('aria-disabled');
      }
    }
  }

  function getCurrentSelectedBadgeName(){
    const expEl = document.getElementById('exportedSelectedBadge');
    const expText = (expEl && expEl.style.display !== 'none') ? (expEl.textContent || '').trim() : '';
    const raw = expText || (selectedBadgeLabel || '').trim() || 'mediapulse';
    if (raw.toLowerCase() === 'mediapulse') {
      return 'mediapulse';
    }
    return raw;
  }

  // Returns ALL rows matching the active query/filter regardless of DOM display pagination limit
  function getAllQueryMatchedRows(){
    const exportedBadge = getExportedBadgeFromCurrentLocation();
    const rows = Array.from(document.querySelectorAll('#mpTbl tbody tr'));
    if (exportedBadge) {
      return rows.filter(tr => rowMatchesSelectedBadgeWhere(tr));
    }
    return rows.filter(tr => {
      const rowSync = (tr.getAttribute('data-sync') || '').toUpperCase();
      const rowKind = (tr.getAttribute('data-kind') || '').toLowerCase();
      const rowBadges = tr.getAttribute('data-badges') || '';
      const matchSync = !activeSyncFilter || rowSync === activeSyncFilter;
      const matchKind = !activeKindFilter || rowKind === activeKindFilter;
      const matchBadge = matchesBadgeColumn(rowBadges, activeBadgeQuery);
      return matchSync && matchKind && matchBadge;
    });
  }

  // Returns ONLY rows currently rendered/visible in the DOM (used for lightweight HTML snapshot export)
  function getDisplayedRows(){
    return Array.from(document.querySelectorAll('#mpTbl tbody tr')).filter(tr => tr.style.display !== 'none');
  }

  function applyExportedHtmlViewIfApplicable(){
    const exportedBadge = getExportedBadgeFromCurrentLocation();
    if (!exportedBadge) {
      document.documentElement.removeAttribute('data-html-export');
      const expEl = document.getElementById('exportedSelectedBadge');
      if (expEl) {
        expEl.style.display = 'none';
        expEl.textContent = '';
      }
      return;
    }

    document.documentElement.setAttribute('data-html-export', '1');
    const expEl = document.getElementById('exportedSelectedBadge');
    if (expEl) {
      const up = exportedBadge.toUpperCase();
      let cls = 'badge locked-badge';
      if (up === 'LOCKED') cls = 'badge badge-sync-locked locked-badge';
      else if (up === 'PARTIAL') cls = 'badge badge-sync-partial locked-badge';
      else if (up === 'DRIFT') cls = 'badge badge-sync-drift locked-badge';
      else if (up === 'GPS') cls = 'badge badge-gps locked-badge';
      else if (up === 'MISMATCH' || up === 'MISSMATCH') cls = 'badge badge-mismatch locked-badge';
      else if (up === 'BADGES') cls = 'badge badge-indigo locked-badge';
      expEl.textContent = exportedBadge;
      expEl.className = cls;
      expEl.style.display = 'inline-block';
    }

    const rows = Array.from(document.querySelectorAll('#mpTbl tbody tr'));
    let shown = 0;
    rows.forEach(tr => {
      if (rowMatchesSelectedBadgeWhere(tr)) {
        tr.style.display = '';
        shown++;
      } else {
        tr.style.display = 'none';
      }
    });
    const shownValEl = document.getElementById('shownCountVal');
    if (shownValEl) {
      shownValEl.textContent = shown.toLocaleString() + ' / ' + shown.toLocaleString();
    }
    const totalValEl = document.getElementById('totalCountVal');
    if (totalValEl) {
      totalValEl.textContent = shown.toLocaleString();
    }
  }

  function updateSelectedAndScriptBadges(){
    if ((selectedBadgeLabel || '').trim().toLowerCase() === 'mediapulse') {
      selectedBadgeLabel = 'mediapulse';
    }
    const scriptBtn = document.getElementById('scriptBadgeBtn');
    if (scriptBtn) {
      const upperSel = getCurrentSelectedBadgeName().toUpperCase();
      const targetCount = getAllQueryMatchedRows().length;
      const canScript = ((upperSel === 'PARTIAL' || upperSel === 'DRIFT') && targetCount > 0);
      scriptBtn.classList.toggle('disabled', !canScript);
      scriptBtn.setAttribute('aria-disabled', canScript ? 'false' : 'true');
    }
    applyExportedHtmlViewIfApplicable();
  }

  function matchesBadgeColumn(rowBadgesStr, queryVal) {
    if (!queryVal) return true;
    const tokens = (rowBadgesStr || '')
      .split(',')
      .map(s => s.trim().toLowerCase())
      .filter(Boolean);
    if (queryVal === '__ANY__') {
      return tokens.length > 0;
    }
    const q = queryVal.trim().toLowerCase();
    if (q === 'mediapulse') {
      return tokens.some(tok => tok === 'mp' || tok === 'mediapulse');
    }
    return tokens.some(tok => tok === q || tok.includes(q));
  }

  function rowMatchesSelectedBadgeWhere(trEl) {
    const sel = getCurrentSelectedBadgeName().trim();
    const selLower = sel.toLowerCase();
    const selUpper = sel.toUpperCase();
    if (selLower === 'mediapulse') {
      return true;
    }
    if (selUpper === 'LOCKED' || selUpper === 'PARTIAL' || selUpper === 'DRIFT') {
      const rowSync = (trEl.getAttribute('data-sync') || '').toUpperCase();
      return rowSync === selUpper;
    }
    const rowBadges = trEl.getAttribute('data-badges') || '';
    if (selLower === 'badges') {
      return matchesBadgeColumn(rowBadges, '__ANY__');
    }
    if (selLower === 'mismatch') {
      return matchesBadgeColumn(rowBadges, 'missmatch');
    }
    return matchesBadgeColumn(rowBadges, selLower);
  }

  function applyQueryFilter(){
    const rows = Array.from(document.querySelectorAll('#mpTbl tbody tr'));
    const totalRows = rows.length;
    let matchedCount = 0;
    let displayedCount = 0;

    rows.forEach(tr => {
      const rowSync = (tr.getAttribute('data-sync') || '').toUpperCase();
      const rowKind = (tr.getAttribute('data-kind') || '').toLowerCase();
      const rowBadges = tr.getAttribute('data-badges') || '';
      const matchSync = !activeSyncFilter || rowSync === activeSyncFilter;
      const matchKind = !activeKindFilter || rowKind === activeKindFilter;
      const matchBadge = matchesBadgeColumn(rowBadges, activeBadgeQuery);
      if (matchSync && matchKind && matchBadge) {
        matchedCount++;
        if (showAllRows || displayedCount < renderedLimit) {
          tr.style.display = '';
          displayedCount++;
        } else {
          tr.style.display = 'none';
        }
      } else {
        tr.style.display = 'none';
      }
    });

    lastMatchedRowCount = matchedCount;

    const hasFilter = Boolean(activeSyncFilter || activeKindFilter || activeBadgeQuery);
    const denom = hasFilter ? matchedCount : totalRows;
    const allLoaded = (denom === 0 || displayedCount >= denom);
    allRowsLoadedState = allLoaded;

    const pct = denom > 0 ? Math.min(100, Math.max(0, (displayedCount / denom) * 100)) : 100;
    const isLimitBlocked = (!allLoaded && memExceeded);

    const shownCardEl = document.getElementById('card-SHOWN');
    const shownPillEl = document.getElementById('shownActionPill');
    if (shownCardEl) {
      shownCardEl.style.setProperty('--fill-pct', pct.toFixed(1) + '%');
      shownCardEl.classList.toggle('is-complete', allLoaded);
      shownCardEl.classList.toggle('is-limit-reached', isLimitBlocked);
      if (isLimitBlocked) {
        shownCardEl.title = 'Preview limit reached (' + MAX_SAFE_ROWS.toLocaleString() + ' rows max)';
      } else if (allLoaded) {
        shownCardEl.title = hasFilter ? 'Click to clear active filter' : 'All rows loaded';
      } else {
        const nextAdd = Math.min(STEP_SIZE, Math.max(0, Math.min(denom, MAX_SAFE_ROWS) - displayedCount));
        shownCardEl.title = 'Click to load +' + nextAdd.toLocaleString() + ' rows';
      }
    }
    if (shownPillEl) {
      if (allLoaded) {
        shownPillEl.textContent = tr('ALL');
      } else if (isLimitBlocked) {
        shownPillEl.textContent = tr('LIMIT');
      } else {
        const nextAdd = Math.min(STEP_SIZE, Math.max(0, Math.min(denom, MAX_SAFE_ROWS) - displayedCount));
        shownPillEl.textContent = '+' + nextAdd.toLocaleString();
      }
    }
    updateMemoryWarningUI(totalRows);

    const shownValEl = document.getElementById('shownCountVal');
    if (shownValEl) {
      shownValEl.textContent = displayedCount.toLocaleString() + ' / ' + denom.toLocaleString();
    }
    const totalValEl = document.getElementById('totalCountVal');
    if (totalValEl) {
      totalValEl.textContent = totalRows.toLocaleString();
    }

    document.querySelectorAll('.filter-badge[data-filter-sync]').forEach(el => {
      const val = el.getAttribute('data-filter-sync');
      const isAct = (activeSyncFilter === val);
      el.classList.toggle('active', isAct);
      const card = el.closest('.card');
      if (card) card.classList.toggle('is-filtered', isAct);
    });

    document.querySelectorAll('.filter-badge[data-filter-badge]').forEach(el => {
      const val = el.getAttribute('data-filter-badge');
      const isAct = (activeBadgeQuery === val);
      el.classList.toggle('active', isAct);
      const card = el.closest('.card');
      if (card) card.classList.toggle('is-filtered', isAct);
    });

    const filterBarEl = document.getElementById('filterBar');
    const filterStatusEl = document.getElementById('filterStatusText');
    if (filterBarEl) {
      filterBarEl.classList.toggle('show', hasFilter);
      if (hasFilter && filterStatusEl) {
        const parts = [];
        if (activeSyncFilter) parts.push('Sync: ' + activeSyncFilter);
        if (activeKindFilter) parts.push('Kind: ' + activeKindFilter);
        if (activeBadgeQuery) parts.push('Badge: ' + (activeBadgeQuery === '__ANY__' ? tr('any badge') : activeBadgeQuery));
        filterStatusEl.textContent = tr('Active filter') + ': ' + parts.join(' / ') + ' (' + tr('Showing') + ' ' + displayedCount.toLocaleString() + ' ' + tr('of') + ' ' + matchedCount.toLocaleString() + ')';
      }
    }

    updateSelectedAndScriptBadges();
    layoutSticky();
  }

  function clearAllFilters(){
    activeSyncFilter = null;
    activeKindFilter = null;
    activeBadgeQuery = null;
    selectedBadgeLabel = 'mediapulse';
    selectedBadgeClass = 'tool-badge mp lit locked-badge';
    applyQueryFilter();
  }

  document.querySelectorAll('.filter-badge[data-filter-sync]').forEach(el => {
    el.addEventListener('click', () => {
      if (el.classList.contains('zero-disabled')) return;
      const val = el.getAttribute('data-filter-sync');
      if (activeSyncFilter === val) {
        activeSyncFilter = null;
        selectedBadgeLabel = 'mediapulse';
        selectedBadgeClass = 'tool-badge mp lit locked-badge';
      } else {
        activeSyncFilter = val;
        selectedBadgeLabel = el.getAttribute('data-badge-label') || val;
        selectedBadgeClass = el.getAttribute('data-badge-class') || 'badge';
      }
      applyQueryFilter();
    });
  });

  document.querySelectorAll('.filter-badge[data-filter-badge]').forEach(el => {
    el.addEventListener('click', () => {
      if (el.classList.contains('zero-disabled')) return;
      const val = el.getAttribute('data-filter-badge');
      if (activeBadgeQuery === val) {
        activeBadgeQuery = null;
        selectedBadgeLabel = 'mediapulse';
        selectedBadgeClass = 'tool-badge mp lit locked-badge';
      } else {
        activeBadgeQuery = val;
        selectedBadgeLabel = el.getAttribute('data-badge-label') || val;
        selectedBadgeClass = el.getAttribute('data-badge-class') || 'badge';
      }
      applyQueryFilter();
    });
  });

  const clearBtn = document.getElementById('clearFilterBtn');
  if (clearBtn) clearBtn.addEventListener('click', clearAllFilters);

  const shownCardBtn = document.getElementById('card-SHOWN');
  if (shownCardBtn) {
    const handleShownCardActivate = () => {
      if (allRowsLoadedState) {
        clearAllFilters();
        return;
      }
      if (memExceeded || checkBrowserMemoryPressure()) {
        memExceeded = true;
        applyQueryFilter();
        return;
      }
      renderedLimit = Math.min(MAX_SAFE_ROWS, renderedLimit + STEP_SIZE);
      if (checkBrowserMemoryPressure()) {
        memExceeded = true;
      }
      applyQueryFilter();
    };
    shownCardBtn.addEventListener('click', handleShownCardActivate);
    shownCardBtn.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' || e.key === ' ') {
        e.preventDefault();
        handleShownCardActivate();
      }
    });
  }

  function triggerDownload(filename, mimeType, contentOrBytes){
    const blob = (contentOrBytes instanceof Uint8Array)
      ? new Blob([contentOrBytes], { type: mimeType })
      : new Blob([contentOrBytes], { type: mimeType });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = filename;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1500);
  }

  function decodeBase64ToBytes(b64){
    const bin = atob(b64);
    const len = bin.length;
    const arr = new Uint8Array(len);
    for (let i = 0; i < len; i++) arr[i] = bin.charCodeAt(i);
    return arr;
  }

  // 1. json(full): raw Go helper JSON (all records, unfiltered)
  const dlJsonBtn = document.getElementById('dlJsonBtn');
  if (dlJsonBtn) {
    dlJsonBtn.addEventListener('click', () => {
      setStatusMessage('In progress: preparing FULL raw helper JSON...', 'info');
      setTimeout(() => {
        try {
          triggerDownload(FILE_PREFIX + '_FULL.json', 'application/json;charset=utf-8', decodeBase64ToBytes(RAW_HELPER_JSON_B64));
          setStatusMessage('Completed: ' + FILE_PREFIX + '_FULL.json downloaded.', 'success');
        } catch (e) {
          setStatusMessage('Failed to export JSON: ' + (e && e.message ? e.message : String(e)), 'error');
        }
      }, 20);
    });
  }

  // 2. tsv: 2-tier header + all rows (unfiltered, directly from FULL_TSV_B64)
  const dlTsvBtn = document.getElementById('dlTsvBtn');
  if (dlTsvBtn) {
    dlTsvBtn.addEventListener('click', () => {
      setStatusMessage('In progress: preparing FULL 2-tier header TSV...', 'info');
      setTimeout(() => {
        try {
          triggerDownload(FILE_PREFIX + '_' + MODE_UPPER + '_FULL.tsv', 'text/tab-separated-values;charset=utf-8', decodeBase64ToBytes(FULL_TSV_B64));
          setStatusMessage('Completed: ' + FILE_PREFIX + '_' + MODE_UPPER + '_FULL.tsv downloaded.', 'success');
        } catch (e) {
          setStatusMessage('Failed to export TSV: ' + (e && e.message ? e.message : String(e)), 'error');
        }
      }, 20);
    });
  }

  // 3. html: lightweight snapshot of currently displayed/filtered rows
  const dlHtmlBtn = document.getElementById('dlHtmlBtn');
  if (dlHtmlBtn) {
    dlHtmlBtn.addEventListener('click', () => {
      setStatusMessage('In progress: generating filtered HTML snapshot...', 'info');
      setTimeout(() => {
        try {
          const selName = getCurrentSelectedBadgeName();
          const selTag = selName.replace(/[^A-Za-z0-9._-]/g, '_');
          const docClone = document.documentElement.cloneNode(true);
          docClone.setAttribute('data-html-export', '1');

          const liveRows = Array.from(document.querySelectorAll('#mpTbl tbody tr'));
          const visibleIndices = new Set();
          liveRows.forEach((tr, idx) => {
            if (tr.style.display !== 'none') {
              visibleIndices.add(idx);
            }
          });

          const cloneRows = Array.from(docClone.querySelectorAll('#mpTbl tbody tr'));
          cloneRows.forEach((ctr, idx) => {
            if (!visibleIndices.has(idx)) {
              ctr.remove();
            } else {
              ctr.style.display = '';
            }
          });

          const cntText = visibleIndices.size.toLocaleString() + ' / ' + visibleIndices.size.toLocaleString();
          const cloneShownVal = docClone.querySelector('#shownCountVal');
          if (cloneShownVal) cloneShownVal.textContent = cntText;
          const cloneTotalVal = docClone.querySelector('#totalCountVal');
          if (cloneTotalVal) cloneTotalVal.textContent = visibleIndices.size.toLocaleString();
          const cloneMetaCnt = docClone.querySelector('#metaItemsCount');
          if (cloneMetaCnt) cloneMetaCnt.textContent = visibleIndices.size.toLocaleString();

          const htmlOut = '<!DOCTYPE html>\n' + docClone.outerHTML;
          const outName = FILE_PREFIX + '_' + MODE_UPPER + '_' + selTag + '.html';
          triggerDownload(outName, 'text/html;charset=utf-8', htmlOut);
          setStatusMessage('Completed: ' + outName + ' (' + visibleIndices.size.toLocaleString() + ' rows) downloaded.', 'success');
        } catch (e) {
          setStatusMessage('Failed to export HTML: ' + (e && e.message ? e.message : String(e)), 'error');
        }
      }, 20);
    });
  }

  function extractRowCellsForGoogleSheet(trEl) {
    return Array.from(trEl.querySelectorAll('th,td')).map(cell => {
      if (cell.classList && cell.classList.contains('c-fn')) {
        const titleFull = cell.getAttribute('title');
        if (titleFull && titleFull.trim()) {
          return titleFull.replace(/[\r\n\t]+/g, ' ').trim();
        }
      }
      return (cell.textContent || '').replace(/[\r\n\t]+/g, ' ').trim();
    });
  }

  // 4. GoogleSheet: sends ALL rows matching the active query/filter (even if not expanded in DOM preview)
  const dlGsheetBtn = document.getElementById('dlGsheetBtn');
  if (dlGsheetBtn) {
    dlGsheetBtn.addEventListener('click', async () => {
      const url = (GSHEET_CFG && GSHEET_CFG.webAppUrl) ? String(GSHEET_CFG.webAppUrl).trim() : '';
      const spreadsheetId = (GSHEET_CFG && GSHEET_CFG.spreadsheetId) ? String(GSHEET_CFG.spreadsheetId).trim() : '1u060uCfHUrXUemO6JN3kpUfYvMYdSo-tLtYcvj_EPAw';
      if (!url) {
        setStatusMessage('Error: webAppUrl is not configured in mediapulse_gsheet.json.', 'error');
        return;
      }

      const targetRows = getAllQueryMatchedRows();
      if (!targetRows || targetRows.length === 0) {
        setStatusMessage('Warning: No matching rows to send to Google Sheet.', 'error');
        return;
      }

      const subHeaders = Array.from(document.querySelectorAll('#mpTbl thead tr.hdr-sub th')).map(th =>
        (th.textContent || '').replace(/[\r\n\t]+/g, ' ').trim()
      );
      const chunkSize = Math.max(1, parseInt((GSHEET_CFG && GSHEET_CFG.chunkSize) || 1000, 10) || 1000);
      const nowStamp = new Date().toISOString().replace(/[-:TZ.]/g, '').slice(0, 17);
      const selTag = getCurrentSelectedBadgeName().replace(/[^A-Za-z0-9._-]/g, '_') || 'SELECTED';
      const sheetKey = FILE_PREFIX + '_' + MODE_UPPER + '_' + selTag + '_' + nowStamp;

      const origText = dlGsheetBtn.textContent;
      dlGsheetBtn.textContent = 'GoogleSheet(In progress...)';
      dlGsheetBtn.style.pointerEvents = 'none';
      setStatusMessage('In progress: preparing ' + targetRows.length.toLocaleString() + ' filtered rows for GoogleSheet...', 'info');

      await new Promise(r => setTimeout(r, 20));

      try {
        const rowMatrix = targetRows.map(tr => extractRowCellsForGoogleSheet(tr));
        const totalChunks = Math.max(1, Math.ceil(rowMatrix.length / chunkSize));
        let finalSheetName = '';
        let chunkIdx = 0;

        for (let offset = 0; offset < rowMatrix.length; offset += chunkSize) {
          setStatusMessage(
            'In progress: sending to GoogleSheet (chunk ' + (chunkIdx + 1) + ' / ' + totalChunks + ', ' +
            Math.min(offset + chunkSize, rowMatrix.length).toLocaleString() + ' / ' + rowMatrix.length.toLocaleString() + ' rows)...',
            'info'
          );
          const slice = rowMatrix.slice(offset, offset + chunkSize);
          const payload = {
            spreadsheetId: spreadsheetId,
            prefix: FILE_PREFIX,
            mode: MODE_UPPER,
            selectedBadge: getCurrentSelectedBadgeName(),
            sheetKey: sheetKey,
            chunkIndex: chunkIdx,
            headers: subHeaders,
            rows: slice
          };

          const res = await fetch(url, {
            method: 'POST',
            headers: {
              'Content-Type': 'text/plain;charset=utf-8'
            },
            body: JSON.stringify(payload)
          });

          if (!res.ok) {
            const errTxt = await res.text().catch(() => '');
            throw new Error('HTTP ' + res.status + ' ' + res.statusText + (errTxt ? ': ' + errTxt.slice(0, 200) : ''));
          }

          const rawTxt = await res.text();
          let parsed = null;
          try {
            parsed = rawTxt ? JSON.parse(rawTxt) : null;
          } catch (_) {
            throw new Error('Unexpected non-JSON response from WebApp: ' + rawTxt.slice(0, 200));
          }
          if (!parsed || parsed.ok === false) {
            throw new Error((parsed && parsed.error) ? String(parsed.error) : 'Google Sheet export returned ok=false');
          }
          if (parsed.sheetName) {
            finalSheetName = String(parsed.sheetName);
          }
          chunkIdx++;
        }
        setStatusMessage(
          'Completed: ' + rowMatrix.length.toLocaleString() + ' rows exported to GoogleSheet' +
          (finalSheetName ? ' (sheet: ' + finalSheetName + ')' : '') + '.',
          'success'
        );
      } catch (err) {
        setStatusMessage('GoogleSheet export failed: ' + (err && err.message ? err.message : String(err)), 'error');
      } finally {
        dlGsheetBtn.textContent = origText;
        dlGsheetBtn.style.pointerEvents = '';
      }
    });
  }

  function psSingleQuote(str) {
    const normalized = String(str ?? "")
      .replace(/[\u2018\u2019\u201A\u201B\uFF07]/g, "'")
      .replace(/[\u201C\u201D\u201E\u201F\uFF02]/g, '"');
    return "'" + normalized.replace(/'/g, "''") + "'";
  }

  function buildHeaderIndexMap() {
    const map = {};
    const subThs = Array.from(document.querySelectorAll("#mpTbl thead tr.hdr-sub th"));
    subThs.forEach((th, idx) => {
      const key = (th.textContent || "").trim().toLowerCase();
      if (key && !(key in map)) {
        map[key] = idx;
      }
    });
    return map;
  }

  function getCellByHeader(cells, headerMap, names, fallbackIdx) {
    for (const n of names) {
      const k = String(n || "").trim().toLowerCase();
      if (k && Object.prototype.hasOwnProperty.call(headerMap, k)) {
        const idx = headerMap[k];
        if (idx >= 0 && idx < cells.length) {
          return (cells[idx] || "").trim();
        }
      }
    }
    if (typeof fallbackIdx === "number" && fallbackIdx >= 0 && fallbackIdx < cells.length) {
      return (cells[fallbackIdx] || "").trim();
    }
    return "";
  }

  function buildFsDateScript(kind, modeUpper, rows) {
    const isCommit = (kind === "COMMIT");
    const headerMap = buildHeaderIndexMap();
    const nowIso = new Date().toISOString();
    const lines = [];

    lines.push("#Requires -Version 5.1");
    lines.push("# MediaPulse FileSystem Date " + (isCommit ? "COMMIT" : "ROLLBACK") + " Script (" + modeUpper + ")");
    lines.push("# Generated : " + nowIso);
    lines.push("# Prefix    : " + FILE_PREFIX);
    lines.push("# TargetCnt : " + rows.length);
    lines.push("# Usage     : Prompts 'Do you want to commit/rollback this script? (Y/N)' interactively. Pass -Force to skip prompt.");
    lines.push("");
    lines.push("[CmdletBinding()]");
    lines.push("param(");
    lines.push("  [switch]`$Force");
    lines.push(")");
    lines.push("");
    lines.push("Set-StrictMode -Version Latest");
    lines.push("`$ErrorActionPreference = 'Stop'");
    lines.push("");
    lines.push("function ConvertTo-MpDateTime([string]`$Raw) {");
    lines.push("  if ([string]::IsNullOrWhiteSpace(`$Raw)) { return `$null }");
    lines.push("  `$s = `$Raw.Trim()");
    lines.push("  if (`$s -in @('-', 'n/a', 'N/A', 'unknown', 'UNKNOWN')) { return `$null }");
    lines.push("  if (`$s -match '^(\\d{4}-\\d{2}-\\d{2})\\s+(\\d{2}:\\d{2}(?::\\d{2}(?:\\.\\d+)?)?)$') {");
    lines.push("    `$s = `$Matches[1] + 'T' + `$Matches[2]");
    lines.push("  }");
    lines.push("  `$dt = [datetime]::MinValue");
    lines.push("  if ([datetime]::TryParse(`$s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]`$dt)) {");
    lines.push("    return `$dt");
    lines.push("  }");
    lines.push("  if ([datetime]::TryParse(`$s, [System.Globalization.CultureInfo]::CurrentCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]`$dt)) {");
    lines.push("    return `$dt");
    lines.push("  }");
    lines.push("  return `$null");
    lines.push("}");
    lines.push("");
    lines.push("`$script:Targets = @(");

    rows.forEach((tr, idx) => {
      const cells = Array.from(tr.querySelectorAll("th,td")).map(c => (c.textContent || "").trim());
      const fnCell = tr.querySelector("td.c-fn");
      const fullName = fnCell ? (fnCell.getAttribute("title") || fnCell.textContent || "").trim() : "";
      const fileName = fnCell ? (fnCell.textContent || "").trim() : "";

      const syncStatus    = getCellByHeader(cells, headerMap, ["sync status"], 1) || modeUpper;
      const primeCreated  = getCellByHeader(cells, headerMap, ["primecandidate:created", "created"], 2);
      const primeModified = getCellByHeader(cells, headerMap, ["primecandidate:modified", "modified"], 3);
      const fsCreated     = getCellByHeader(cells, headerMap, ["filesystem:created"], 8);
      const fsModified    = getCellByHeader(cells, headerMap, ["filesystem:modified"], 9);

      const targetCreated  = isCommit ? primeCreated  : fsCreated;
      const targetModified = isCommit ? primeModified : fsModified;

      lines.push("  [PSCustomObject]@{");
      lines.push("    Index          = " + (idx + 1));
      lines.push("    SyncStatus     = " + psSingleQuote(syncStatus));
      lines.push("    FileName       = " + psSingleQuote(fileName));
      lines.push("    FullName       = " + psSingleQuote(fullName));
      lines.push("    PrimeCreated   = " + psSingleQuote(primeCreated));
      lines.push("    PrimeModified  = " + psSingleQuote(primeModified));
      lines.push("    FsCreatedOrig  = " + psSingleQuote(fsCreated));
      lines.push("    FsModifiedOrig = " + psSingleQuote(fsModified));
      lines.push("    TargetCreated  = " + psSingleQuote(targetCreated));
      lines.push("    TargetModified = " + psSingleQuote(targetModified));
      lines.push("  }" + (idx < rows.length - 1 ? "," : ""));
    });

    lines.push(")");
    lines.push("");
    lines.push("Write-Host ('=== MediaPulse FileSystem Date " + (isCommit ? "COMMIT" : "ROLLBACK") + " (" + modeUpper + ") ===')");
    lines.push("Write-Host ('Target items : ' + `$script:Targets.Count)");
    lines.push("foreach (`$preview in `$script:Targets) {");
    lines.push("  `$dtC = ConvertTo-MpDateTime `$preview.TargetCreated");
    lines.push("  `$dtM = ConvertTo-MpDateTime `$preview.TargetModified");
    lines.push("  `$cStr = if (`$null -ne `$dtC) { `$dtC.ToString('yyyy-MM-dd HH:mm:ss') } else { '(keep)' }");
    lines.push("  `$mStr = if (`$null -ne `$dtM) { `$dtM.ToString('yyyy-MM-dd HH:mm:ss') } else { '(keep)' }");
    lines.push("  Write-Host ('  [' + `$preview.Index + '] ' + `$preview.FullName + ' -> CreateDt=' + `$cStr + ', ModifiedDt=' + `$mStr)");
    lines.push("}");
    lines.push("");
    lines.push("if (-not `$Force) {");
    lines.push("  `$ans = Read-Host 'Do you want to " + (isCommit ? "commit" : "rollback") + " this script? (Y/N)'");
    lines.push("  if (`$ans -notin @('Y', 'y', 'YES', 'yes')) {");
    lines.push("    Write-Host 'Aborted by user. No files were modified.'");
    lines.push("    exit 0");
    lines.push("  }");
    lines.push("}");
    lines.push("");
    lines.push("`$updatedCount = 0");
    lines.push("`$skippedCount = 0");
    lines.push("");
    lines.push("foreach (`$item in `$script:Targets) {");
    lines.push("  if ([string]::IsNullOrWhiteSpace(`$item.FullName) -or (-not (Test-Path -LiteralPath `$item.FullName))) {");
    lines.push("    Write-Warning ('[SKIP:NOT_FOUND] ' + `$item.FullName)");
    lines.push("    `$skippedCount++");
    lines.push("    continue");
    lines.push("  }");
    lines.push("");
    lines.push("  `$dtCreate = ConvertTo-MpDateTime `$item.TargetCreated");
    lines.push("  `$dtModify = ConvertTo-MpDateTime `$item.TargetModified");
    lines.push("  if (`$null -eq `$dtCreate -and `$null -eq `$dtModify) {");
    lines.push("    Write-Warning ('[SKIP:NO_VALID_DATE] ' + `$item.FullName + ' (Create=' + `$item.TargetCreated + ', Modify=' + `$item.TargetModified + ')')");
    lines.push("    `$skippedCount++");
    lines.push("    continue");
    lines.push("  }");
    lines.push("");
    lines.push("  `$cStr = if (`$null -ne `$dtCreate) { `$dtCreate.ToString('yyyy-MM-dd HH:mm:ss') } else { '(keep)' }");
    lines.push("  `$mStr = if (`$null -ne `$dtModify) { `$dtModify.ToString('yyyy-MM-dd HH:mm:ss') } else { '(keep)' }");
    lines.push("  `$fi = Get-Item -LiteralPath `$item.FullName");
    lines.push("  if (`$null -ne `$dtCreate) { `$fi.CreationTime = `$dtCreate }");
    lines.push("  if (`$null -ne `$dtModify) { `$fi.LastWriteTime = `$dtModify }");
    lines.push("  Write-Host ('[" + (isCommit ? "COMMITTED" : "ROLLED_BACK") + "] ' + `$item.FullName + ' | CreateDt=' + `$cStr + ' | ModifiedDt=' + `$mStr)");
    lines.push("  `$updatedCount++");
    lines.push("}");
    lines.push("");
    lines.push("Write-Host ('Done. Updated=' + `$updatedCount + ', Skipped=' + `$skippedCount)");

    return lines.join("\r\n");
  }

  function buildFsDateGuideMarkdown(kind, modeUpper, rows, baseName) {
    const isCommit = (kind === "COMMIT");
    const actionWord = isCommit ? "COMMIT" : "ROLLBACK";
    const commitFile = baseName + "_COMMIT.ps1";
    const rollbackFile = baseName + "_ROLLBACK.ps1";
    const thisGuideFile = baseName + "_README.md";

    return [
      "### Running the generated `.ps1` script on Windows",
      "",
      "Heads up: these scripts change **file dates** (Created / Modified timestamps) on your computer, not the stuff inside your files.",
      "",
      "- **What you just downloaded:**",
      "  - `" + commitFile + "` — applies the new dates",
      "  - `" + rollbackFile + "` — puts the original dates back if you change your mind",
      "  - `" + thisGuideFile + "` — this quick guide",
      "- **Files matched:** " + rows.length.toLocaleString() + " (`" + modeUpper + "`)",
      "",
      "#### Step 1: Unblock the `.ps1` file first",
      "Windows puts a safety lock on `.ps1` scripts downloaded from a browser, so PowerShell may block them at first.",
      "",
      "1. Right-click `" + commitFile + "` (or `" + rollbackFile + "`) in File Explorer and pick **Properties**.",
      "2. Look near the bottom of the **General** tab for **Security**.",
      "3. Check **Unblock**, then click **Apply** (or **OK**). *Don't skip clicking Apply/OK!*",
      "",
      "#### Step 2: Run it and double-check the list",
      "1. Open PowerShell in that folder.",
      "2. Run the script:",
      "   ```powershell",
      "   .\\" + commitFile,
      "   ```",
      "3. It will print the list of files and dates first, then ask:",
      "   `Do you want to commit this script? (Y/N)`",
      "4. Read the list to make sure it looks right, then type `Y` and press **Enter**.",
      "",
      "*(Terminal shortcut)* If you'd rather unblock from PowerShell instead of clicking around in Properties:",
      "```powershell",
      "Unblock-File -Path \".\\" + commitFile + "\"",
      ".\\" + commitFile,
      "```",
      "",
      "> **Good to know:** If something looks off after running commit, run `.\\" + rollbackFile + "` to undo the date changes."
    ].join("\r\n");
  }

  const scriptBtn = document.getElementById('scriptBadgeBtn');
  const instructionChk = document.getElementById('includeInstructionChk');

  if (scriptBtn) {
    scriptBtn.addEventListener('click', () => {
      if (scriptBtn.classList.contains('disabled')) return;
      const upperSel = getCurrentSelectedBadgeName().toUpperCase();
      if (upperSel !== 'PARTIAL' && upperSel !== 'DRIFT') return;
      const matchedRows = getAllQueryMatchedRows();
      if (!matchedRows || matchedRows.length === 0) return;

      const includeInstruction = instructionChk ? instructionChk.checked : true;
      const safeBadgeTag = upperSel.replace(/[^A-Za-z0-9._-]/g, '_');
      const baseName = FILE_PREFIX + '_' + MODE_UPPER + '_' + safeBadgeTag;

      setStatusMessage(
        'In progress: generating COMMIT, ROLLBACK' + (includeInstruction ? ' & guide' : '') + ' (' + matchedRows.length.toLocaleString() + ' rows)...',
        'info'
      );

      const commitPs = buildFsDateScript('COMMIT', upperSel, matchedRows);
      const rollbackPs = buildFsDateScript('ROLLBACK', upperSel, matchedRows);

      triggerDownload(baseName + '_COMMIT.ps1', 'text/plain;charset=utf-8', '\uFEFF' + commitPs);
      setTimeout(() => {
        triggerDownload(baseName + '_ROLLBACK.ps1', 'text/plain;charset=utf-8', '\uFEFF' + rollbackPs);
        if (!includeInstruction) {
          setStatusMessage('Completed: ' + baseName + '_COMMIT.ps1 & _ROLLBACK.ps1 downloaded.', 'success');
        }
      }, 250);

      if (includeInstruction) {
        const guideMd = buildFsDateGuideMarkdown(upperSel, upperSel, matchedRows, baseName);
        setTimeout(() => {
          triggerDownload(baseName + '_README.md', 'text/markdown;charset=utf-8', '\uFEFF' + guideMd);
          setStatusMessage('Completed: ' + baseName + '_COMMIT.ps1, _ROLLBACK.ps1 & _README.md downloaded.', 'success');
        }, 500);
      }
    });
  }

  applyQueryFilter();
  window.addEventListener('load', scrollInitialSectionIntoView);
  setTimeout(scrollInitialSectionIntoView, 0);
  window.addEventListener('resize', layoutSticky);
})();
</script>
</body>
</html>
"@)

    $htmlContent = $sb.ToString()
    $htmlFlushSw = [System.Diagnostics.Stopwatch]::StartNew()
    [System.IO.File]::WriteAllText($htmlPath, $htmlContent, $utf8NoBom)
    $htmlFlushSw.Stop()
    $htmlSw.Stop()
    Write-MpLog -Stage "WRITE_HTML" -Message "Wrote '$htmlPath' in $([Math]::Round($htmlSw.Elapsed.TotalMilliseconds, 1)) ms (flush: $([Math]::Round($htmlFlushSw.Elapsed.TotalMilliseconds, 1)) ms)"

    Write-MpLog -Stage "DONE" -Message "All outputs generated successfully in $([Math]::Round($globalSw.Elapsed.TotalSeconds, 3)) s"
    Flush-MpLog -OutFilePath $resolvedLogPath

    if ($Open.IsPresent -and (Test-Path -LiteralPath $htmlPath -PathType Leaf)) {
        Write-MpLog -Stage "OPEN_HTML" -Message "Opening '$htmlPath' in default viewer"
        Start-Process -FilePath $htmlPath | Out-Null
    }
} catch {
    Write-MpLog -Stage "ERROR" -Message $_.Exception.Message -Level "ERROR"
    if ($resolvedLogPath) {
        Flush-MpLog -OutFilePath $resolvedLogPath
    }
    throw
}
