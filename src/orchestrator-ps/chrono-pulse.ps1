#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Path = ".",
    [string]$OutPath = ".",
    [ValidateSet("Sync", "Dashboard", "sync", "dashboard")]
    [string]$Mode = "Dashboard",
    [ValidateSet("Light", "Dark", "Auto")]
    [string]$Theme = "Auto",
    [int]$BatchSize = 250,
    [int64]$Tolerance = 30,
    [int]$Workers = 8,
    [int]$HoverDelayMs = 15000,
    [string]$HelperPath = "",
    [string]$LogPath = "",
    [string]$CssPath = "",
    [string]$UserConfigPath = "",
    [switch]$Recursive,
    [switch]$AudioCheck,
    [switch]$Sha256,
    [switch]$SelfContained,
    [switch]$Open,
    [switch]$NoPreview,
    [switch]$TraceLog,
    [switch]$ConsoleLog,
    [switch]$MusicBrainz,
    [int]$ZipDelaySec = 15
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ScriptVersion = "1.04.02.0"
$ScriptRelease = "1.04.02.0"

function Get-MajorVersionNumber {
    param([string]$VersionText)
    if ([string]::IsNullOrWhiteSpace($VersionText)) {
        return $null
    }
    if ($VersionText -match '(?i)(?:^|[^a-z0-9])(?:version|ver\.?)?\s*v?(\d+)\.\d+(?:\.\d+|-?\d+)*') {
        return [int]$Matches[1]
    }
    return $null
}

function Test-HelperPs1MajorMismatch {
    param(
        [string]$ScriptVer,
        [string]$HelperExePath,
        [string]$HelperVerLabel,
        [string]$HelperRawOutput = ""
    )

    $ps1Major = Get-MajorVersionNumber -VersionText $ScriptVer
    if ($null -eq $ps1Major) {
        return $false
    }

    $helperMajor = Get-MajorVersionNumber -VersionText $HelperRawOutput

    if ($null -eq $helperMajor) {
        $helperMajor = Get-MajorVersionNumber -VersionText $HelperVerLabel
    }

    if ($null -eq $helperMajor -and -not [string]::IsNullOrWhiteSpace($HelperExePath)) {
        try {
            $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($HelperExePath)
            $helperMajor = Get-MajorVersionNumber -VersionText $vi.ProductVersion
        } catch {}
    }

    if ($null -eq $helperMajor -and -not [string]::IsNullOrWhiteSpace($HelperExePath)) {
        $fileNameOnly = [System.IO.Path]::GetFileName($HelperExePath)
        $helperMajor = Get-MajorVersionNumber -VersionText $fileNameOnly
    }

    if ($null -eq $helperMajor) {
        return $false
    }

    return ($ps1Major -ne $helperMajor)
}

function Get-MpMaxSafeRows {
    $totalGb = 16.0
    $freeGb  = 8.0
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($null -ne $cs -and $null -ne $cs.TotalPhysicalMemory -and [double]$cs.TotalPhysicalMemory -gt 0) {
            $totalGb = [double]$cs.TotalPhysicalMemory / 1GB
        }
        if ($null -ne $os -and $null -ne $os.FreePhysicalMemory -and [double]$os.FreePhysicalMemory -ge 0) {
            $freeGb = ([double]$os.FreePhysicalMemory * 1KB) / 1GB
        }
    } catch {
        $totalGb = 16.0
        $freeGb  = 8.0
    }

    if ($totalGb -le 8.5 -or $freeGb -lt 2.5) {
        return 1600
    }
    if ($totalGb -ge 31.0) {
        return 14600
    }
    return 4600
}

$script:MaxSafeRows = Get-MpMaxSafeRows
$globalSw = [System.Diagnostics.Stopwatch]::StartNew()
$script:LastLogMs = [double]0.0

$ScriptDir = if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    $PSScriptRoot
} else {
    (Get-Location).Path
}

$script:LangDict = @{}
$script:LangRegexMap = @{}
$script:ActiveLangCode = "en"
$script:LoadedLangFile = "built-in-en"

$script:LangPriority35 = @(
    "en", "zh_cn", "zh_tw", "hi", "es",
    "fr", "ar", "bn", "pt", "id",
    "ur", "ru", "de", "ja", "pcm",
    "mr", "vi", "te", "sw", "tr",
    "pnb", "tl", "ta", "yue", "fa",
    "ko", "am", "th", "jv", "it",
    "gu", "kn", "yo", "pl", "ml"
)

function Initialize-MpLanguage {
    param(
        [string[]]$SearchDirs
    )

    $script:LangDict = @{}
    $script:LangRegexMap = @{}
    $script:ActiveLangCode = "en"
    $script:LoadedLangFile = "built-in-en"

    $currentDir = (Get-Location).Path
    if (-not (Test-Path -LiteralPath $currentDir -PathType Container)) { return }

    $langFiles = Get-ChildItem -LiteralPath $currentDir -Filter "*.lang.json" -File -ErrorAction SilentlyContinue |
        Sort-Object -Property Name

    foreach ($file in @($langFiles)) {
        try {
            $raw = [System.IO.File]::ReadAllText($file.FullName, [System.Text.UTF8Encoding]::new($false))
            $obj = $raw | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $obj) { continue }

            $dict = @{}
            $regexMap = @{}
            foreach ($prop in $obj.PSObject.Properties) {
                if ([string]::IsNullOrWhiteSpace($prop.Name) -or $null -eq $prop.Value) { continue }

                if ($prop.Name -eq "LIFE_STAGE_SEARCH_REGEX" -and ($prop.Value -is [System.Management.Automation.PSCustomObject])) {
                    foreach ($rProp in $prop.Value.PSObject.Properties) {
                        if (-not [string]::IsNullOrWhiteSpace($rProp.Name) -and -not [string]::IsNullOrWhiteSpace([string]$rProp.Value)) {
                            $regexMap[$rProp.Name.ToLowerInvariant()] = [string]$rProp.Value
                        }
                    }
                } elseif (((-not ($prop.Value -is [System.Management.Automation.PSCustomObject])) -and (-not ($prop.Value -is [System.Collections.IEnumerable]))) -or ($prop.Value -is [string])) {
                    $dict[$prop.Name] = [string]$prop.Value
                }
            }
            if ($dict.Count -gt 0) {
                $script:LangDict = $dict
                $script:LangRegexMap = $regexMap
                $baseName = [System.IO.Path]::GetFileNameWithoutExtension([System.IO.Path]::GetFileNameWithoutExtension($file.Name))
                if ($baseName -match '^(?:out_)?([a-zA-Z]{2,3}(?:[-_][a-zA-Z0-9]+)?)$') {
                    $script:ActiveLangCode = $Matches[1].ToLowerInvariant()
                }
                $script:LoadedLangFile = (Resolve-Path -LiteralPath $file.FullName).ProviderPath
                return
            }
        } catch {
        }
    }
}

function T([string]$Key) {
    if ([string]::IsNullOrEmpty($Key)) { return "" }
    if ($null -ne $script:LangDict -and $script:LangDict.ContainsKey($Key)) {
        $val = [string]$script:LangDict[$Key]
        if (-not [string]::IsNullOrEmpty($val)) {
            return $val
        }
    }
    return $Key
}

Initialize-MpLanguage -SearchDirs @((Get-Location).Path)

function Get-UserBirthYearConfig {
    param(
        [string]$ExplicitUserConfigPath,
        [string[]]$SearchDirs
    )

    $candidates = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($ExplicitUserConfigPath)) {
        [void]$candidates.Add($ExplicitUserConfigPath)
    }
    foreach ($d in @($SearchDirs)) {
        if (-not [string]::IsNullOrWhiteSpace($d)) {
            [void]$candidates.Add((Join-Path $d "user.json"))
        }
    }

    foreach ($cand in ($candidates | Select-Object -Unique)) {
        try {
            if (-not (Test-Path -LiteralPath $cand -PathType Leaf)) { continue }
            $raw = [System.IO.File]::ReadAllText($cand, [System.Text.UTF8Encoding]::new($false))
            $obj = $raw | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $obj) { continue }

            $rawYear = $null
            if ($obj.PSObject.Properties["birth_year"] -and $null -ne $obj.birth_year) {
                $rawYear = $obj.birth_year
            } elseif ($obj.PSObject.Properties["birthYear"] -and $null -ne $obj.birthYear) {
                $rawYear = $obj.birthYear
            } elseif ($obj.PSObject.Properties["profile"] -and $null -ne $obj.profile) {
                if ($obj.profile.PSObject.Properties["birth_year"] -and $null -ne $obj.profile.birth_year) {
                    $rawYear = $obj.profile.birth_year
                } elseif ($obj.profile.PSObject.Properties["birthYear"] -and $null -ne $obj.profile.birthYear) {
                    $rawYear = $obj.profile.birthYear
                }
            }

            if ($null -ne $rawYear -and ([string]$rawYear).Trim() -match '^(19\d\d|20\d\d)$') {
                $yrInt = [int]$Matches[1]
                if ($yrInt -ge 1900 -and $yrInt -le 2100) {
                    $resolvedPath = (Resolve-Path -LiteralPath $cand).ProviderPath
                    return [PSCustomObject]@{
                        HasBirthYear = $true
                        BirthYear    = $yrInt
                        SourcePath   = $resolvedPath
                    }
                }
            }
        } catch {}
    }

    return [PSCustomObject]@{
        HasBirthYear = $false
        BirthYear    = 0
        SourcePath   = ""
    }
}

$script:UserCfg = Get-UserBirthYearConfig -ExplicitUserConfigPath $UserConfigPath -SearchDirs @($ScriptDir, (Get-Location).Path, $OutPath)
$script:LogBuffer = [System.Collections.Generic.List[string]]::new()

function Write-MpLog {
    param(
        [string]$Stage,
        [string]$Message,
        [string]$Level = "INFO"
    )
    $levelUp = if ([string]::IsNullOrWhiteSpace($Level)) { "INFO" } else { $Level.Trim().ToUpperInvariant() }
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"
    $elapsedMs = [double]$globalSw.Elapsed.TotalMilliseconds
    $deltaMs = $elapsedMs - [double]$script:LastLogMs
    $script:LastLogMs = $elapsedMs

    $line = "[{0}] [{1,-5}] [+{2,9:N1}ms | Δ{3,8:N1}ms] [{4}] {5}" -f $ts, $levelUp, $elapsedMs, $deltaMs, $Stage, $Message
    [void]$script:LogBuffer.Add($line)

    if ($ConsoleLog.IsPresent -or ($TraceLog.IsPresent -and $levelUp -eq "DEBUG")) {
        $esc = [char]27
        $reset = "$esc[0m"
        $colorCode = switch ($levelUp) {
            "ERROR" { "$esc[91m" } # 明るい赤
            "WARN"  { "$esc[93m" } # 明るい黄
            "DEBUG" { "$esc[96m" } # 明るいシアン
            default { "$esc[92m" } # INFO: 明るい緑
        }
        Write-Host ($colorCode + $line + $reset)
    }
}

function Flush-MpLog {
    param([string]$OutFilePath)
    if ([string]::IsNullOrWhiteSpace($OutFilePath)) { return }
    try {
        $dir = Split-Path -Path $OutFilePath -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not (Test-Path -LiteralPath $dir))) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        [System.IO.File]::WriteAllLines($OutFilePath, $script:LogBuffer.ToArray(), [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Html-Enc([string]$Val) {
    if ($null -eq $Val) { return "" }
    return [System.Net.WebUtility]::HtmlEncode($Val)
}

function Tsv-Clean([string]$Val) {
    if ($null -eq $Val) { return "" }
    return ($Val -replace "[\r\n\t]+", " ").Trim()
}

function Test-IsNaOrUnknown([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val)) { return $true }
    return ($Val.Trim() -match "^(?i)(n/a|na|none|null|unknown|und|-)$")
}

function Get-NestedStr([object]$Obj, [string[]]$PathKeys) {
    if ($null -eq $Obj -or $null -eq $PathKeys -or $PathKeys.Count -eq 0) { return "" }
    $cur = $Obj
    foreach ($k in $PathKeys) {
        if ($null -eq $cur) { return "" }
        if ($cur -is [System.Collections.IDictionary]) {
            if (-not $cur.Contains($k)) { return "" }
            $cur = $cur[$k]
        } elseif ($cur.PSObject -and $cur.PSObject.Properties[$k]) {
            $cur = $cur.PSObject.Properties[$k].Value
        } else {
            return ""
        }
    }
    if ($null -eq $cur) { return "" }
    return [string]$cur
}

$ExpectedSchemaVersion = 1

function Test-HelperSchemaVersion {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Items,
        [int]$ExpectedVersion = $ExpectedSchemaVersion,
        [string]$HelperVerLabel = ""
    )

    if (-not $Items -or $Items.Count -eq 0) {
        return
    }

    $first = $Items[0]
    if ($null -eq $first -or $null -eq $first.audit) {
        return
    }

    $actualProp = $first.audit.PSObject.Properties["schema_version"]
    if ($null -eq $actualProp -or $null -eq $actualProp.Value) {
        if (Get-Command -Name "Write-MpLog" -ErrorAction SilentlyContinue) {
            Write-MpLog -Stage "SCHEMA" -Level "WARN" -Message "Helper JSON missing audit.schema_version (expected=$ExpectedVersion, helper='$HelperVerLabel')."
        }
        return
    }

    $actualVersion = [int]$actualProp.Value
    if ($actualVersion -lt $ExpectedVersion) {
        if (Get-Command -Name "Write-MpLog" -ErrorAction SilentlyContinue) {
            Write-MpLog -Stage "SCHEMA" -Level "WARN" -Message "Helper schema_version is older than expected: actual=$actualVersion, expected=$ExpectedVersion, helper='$HelperVerLabel'. Consider rebuilding helper."
        }
    } elseif ($actualVersion -gt $ExpectedVersion) {
        if (Get-Command -Name "Write-MpLog" -ErrorAction SilentlyContinue) {
            Write-MpLog -Stage "SCHEMA" -Level "WARN" -Message "Helper schema_version is newer than expected: actual=$actualVersion, expected=$ExpectedVersion, helper='$HelperVerLabel'. Unknown fields may exist."
        }
    }
}

function Build-HelperArguments {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TargetPath,
        [int]$ToleranceSec = 30,
        [int]$Workers = 4,
        [switch]$Recursive,
        [switch]$AudioCheck,
        [switch]$Sha256,
        [switch]$MusicBrainz,
        [switch]$SelfContained
    )

    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add("--tolerance")
    $argsList.Add([string]([Math]::Max(0, $ToleranceSec)))

    $argsList.Add("--workers")
    $argsList.Add([string]([Math]::Max(1, $Workers)))

    if ($Recursive.IsPresent) {
        $argsList.Add("--recursive")
    }
    if ($AudioCheck.IsPresent) {
        $argsList.Add("--audio-check")
    }
    if ($Sha256.IsPresent) {
        $argsList.Add("--sha256")
    }
    if ($SelfContained.IsPresent) {
        $argsList.Add("--self-contained")
    }
    if ($MusicBrainz.IsPresent) {
        $argsList.Add("--musicbrainz")
    }
    $argsList.Add($TargetPath)
    return $argsList.ToArray()
}

function Assert-PreviewAllowed {
    param(
        [switch]$previewEnabled
    )

    return [bool]$previewEnabled
}

function Format-EstRemainText {
    param(
        [Parameter(Mandatory = $true)]
        [System.Diagnostics.Stopwatch]$Stopwatch,
        [Parameter(Mandatory = $true)]
        [int64]$Done,
        [Parameter(Mandatory = $true)]
        [int64]$Total
    )
    if ($Done -le 0 -or $Total -le 0 -or $Done -ge $Total) {
        return "est. remain 00:00"
    }
    $elapsedSec = $Stopwatch.Elapsed.TotalSeconds
    if ($elapsedSec -le 0.05) {
        return "est. remain --:--"
    }
    $rate = $Done / $elapsedSec
    if ($rate -le 0) {
        return "est. remain --:--"
    }
    $remainSec = [int][Math]::Ceiling(($Total - $Done) / $rate)
    if ($remainSec -lt 0) { $remainSec = 0 }
    $ts = [TimeSpan]::FromSeconds($remainSec)
    $totalMin = [int][Math]::Floor($ts.TotalMinutes)
    return ("est. remain {0:00}:{1:00}" -f $totalMin, $ts.Seconds)
}

function Invoke-HelperWithProgress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ExePath,
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,
        [string]$ActivityLabel = "CHRONO-PULSE Scanning"
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $ExePath
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)

    $escapedArgs = @(
        $Arguments | ForEach-Object {
            $a = [string]$_
            if ($a -match '[\s"]') {
                '"' + ($a -replace '(\\*)"', '$1$1\"' -replace '(\\*)$', '$1$1') + '"'
            } elseif ($a.Length -eq 0) {
                '""'
            } else {
                $a
            }
        }
    )
    $psi.Arguments = $escapedArgs -join ' '

    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi



    $stderrLines = [System.Collections.Generic.List[string]]::new()
    $stdoutTask = $null
    $progressSw = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()

        while (-not $proc.StandardError.EndOfStream) {
            $errLine = $proc.StandardError.ReadLine()
            if ($null -eq $errLine) { continue }
            if ($errLine -match '^PROGRESS\s+(\d+)/(\d+)\s*$') {
                $doneCnt = [int64]$Matches[1]
                $totCnt  = [int64]$Matches[2]
                $pct = if ($totCnt -gt 0) {
                    [int][Math]::Min(100, [Math]::Max(0, [Math]::Round(($doneCnt / [double]$totCnt) * 100)))
                } else {
                    100
                }
                $estTxt = Format-EstRemainText -Stopwatch $progressSw -Done $doneCnt -Total $totCnt
                Write-Progress -Activity $ActivityLabel -Status "$pct% ($doneCnt/$totCnt) | $estTxt" -PercentComplete $pct
            } else {
                [void]$stderrLines.Add($errLine)
            }
        }

        $proc.WaitForExit()
        $stdoutText = if ($null -ne $stdoutTask) { $stdoutTask.GetAwaiter().GetResult() } else { "" }
        $exitCode = $proc.ExitCode

        Write-Progress -Activity $ActivityLabel -Completed

        foreach ($sLine in $stderrLines) {
            if (-not [string]::IsNullOrWhiteSpace($sLine)) {
                Write-MpLog -Stage "HELPER_STDERR" -Message $sLine -Level "WARN"
            }
        }

        return [PSCustomObject]@{
            ExitCode   = $exitCode
            StdoutText = $stdoutText
            StderrList = $stderrLines.ToArray()
        }
    } finally {
        try { Write-Progress -Activity $ActivityLabel -Completed } catch {}
        if ($null -ne $proc) {
            try { $proc.Dispose() } catch {}
        }
    }
}

function Resolve-HelperExecutable {
    param(
        [string]$BaseDir
    )

    $candidates = @(
        "chrono-pulse-helper.exe"
    )

    $searchDirs = @()
    if (-not [string]::IsNullOrWhiteSpace($BaseDir)) {
        $searchDirs += $BaseDir
    }
    if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot) -and ($searchDirs -notcontains $PSScriptRoot)) {
        $searchDirs += $PSScriptRoot
    }
    $pwdPath = (Get-Location).Path
    if (-not [string]::IsNullOrWhiteSpace($pwdPath) -and ($searchDirs -notcontains $pwdPath)) {
        $searchDirs += $pwdPath
    }

    foreach ($dir in $searchDirs) {
        foreach ($name in $candidates) {
            $full = Join-Path -Path $dir -ChildPath $name
            if (Test-Path -LiteralPath $full -PathType Leaf) {
                return (Resolve-Path -LiteralPath $full).Path
            }
        }
    }

    foreach ($name in $candidates) {
        $cmd = Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
            return $cmd.Source
        }
    }

    return $null
}

function Get-HelperCliVersionText {
    param([string]$HelperExePath)
    if ([string]::IsNullOrWhiteSpace($HelperExePath)) {
        return [PSCustomObject]@{ Raw = ""; Label = "" }
    }
    try {
        $verOut = & $HelperExePath -version 2>$null
        if ($LASTEXITCODE -eq 0 -and $null -ne $verOut) {
            $raw = (@($verOut) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -First 1)
            $raw = ([string]$raw).Trim()
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                if ($raw -match '(?i)\bversion\s+v?(\d+\.\d+(?:\.\d+)?(?:\.\d+)?)\s*(\([^)]+\))?') {
                    $verNum = $Matches[1]
                    $verMeta = if ($Matches[2]) { " " + $Matches[2].Trim() } else { "" }
                    return [PSCustomObject]@{
                        Raw   = $raw
                        Label = "ver. $verNum$verMeta"
                    }
                }
                return [PSCustomObject]@{ Raw = $raw; Label = $raw }
            }
        }
    } catch {}
    return [PSCustomObject]@{ Raw = ""; Label = "" }
}

function Resolve-HelperVersionText([string]$HelperExePath) {
    if ([string]::IsNullOrWhiteSpace($HelperExePath)) { return "ver. $ScriptVersion" }
    try {
        $verInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($HelperExePath)
        if (-not [string]::IsNullOrWhiteSpace($verInfo.ProductVersion)) {
            return "ver. " + $verInfo.ProductVersion.Trim()
        }
    } catch {}
    if ([System.IO.Path]::GetFileName($HelperExePath) -match "(?i)v?(\d+\.\d+(?:-\d+)?)") {
        return "ver. " + $Matches[1]
    }
    return "ver. $ScriptVersion"
}

function Resolve-ExternalCssText {
    param(
        [string]$ExplicitCssPath,
        [string]$BaseDir,
        [string]$TargetOutDir
    )
    $candidates = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($ExplicitCssPath)) {
        [void]$candidates.Add($ExplicitCssPath)
    }
    foreach ($dir in @($BaseDir, $TargetOutDir, (Get-Location).Path)) {
        if (-not [string]::IsNullOrWhiteSpace($dir)) {
            [void]$candidates.Add((Join-Path $dir "chrono-pulse.css"))
        }
    }
    foreach ($cand in ($candidates | Select-Object -Unique)) {
        try {
            if (Test-Path -LiteralPath $cand -PathType Leaf) {
                $resolved = (Resolve-Path -LiteralPath $cand).ProviderPath
                Write-MpLog -Stage "CSS_LOAD" -Message "Loaded external CSS from '$resolved'" -Level "DEBUG"
                return [System.IO.File]::ReadAllText($resolved, [System.Text.UTF8Encoding]::new($false))
            }
        } catch {}
    }
    throw "External stylesheet 'chrono-pulse.css' not found. Place chrono-pulse.css next to the script or pass -CssPath."
}

function Resolve-HtmlTemplateText {
    param(
        [string]$BaseDir,
        [string]$TargetOutDir
    )
    $candidates = [System.Collections.Generic.List[string]]::new()
    foreach ($dir in @($BaseDir, $TargetOutDir, (Get-Location).Path)) {
        if (-not [string]::IsNullOrWhiteSpace($dir)) {
            [void]$candidates.Add((Join-Path $dir "chrono-pulse.template.html"))
        }
    }
    foreach ($cand in ($candidates | Select-Object -Unique)) {
        try {
            if (Test-Path -LiteralPath $cand -PathType Leaf) {
                $resolved = (Resolve-Path -LiteralPath $cand).ProviderPath
                Write-MpLog -Stage "TMPL_LOAD" -Message "Loaded HTML template from '$resolved'" -Level "DEBUG"
                return [System.IO.File]::ReadAllText($resolved, [System.Text.UTF8Encoding]::new($false))
            }
        } catch {}
    }
    throw "HTML template 'chrono-pulse.template.html' not found. Place it next to the script."
}

function Get-SyncBadgeClass([string]$SyncUp) {
    switch ($SyncUp) {
        "LOCKED"  { return "badge-sync-locked" }
        "PARTIAL" { return "badge-sync-partial" }
        default   { return "badge-sync-drift" }
    }
}

function Get-MatchRoleInfo([string]$ClsPrefix, [string]$DefaultRole = "created") {
    $p = if ($null -ne $ClsPrefix) { $ClsPrefix.Trim().ToLowerInvariant() } else { "" }
    $isMod = ($p -match '(?:^|[-_])mod(?:ified)?$') -or ($p -in @("dt-name-mod", "dt-fs-mod", "dt-tag-mod"))
    if (-not $isMod -and ($p -match '(?:^|[-_])(?:creat|shoot|rel|capt)')) {
        $isMod = $false
    } elseif (-not $isMod -and $DefaultRole -eq "modified") {
        $isMod = $true
    }
    if ($isMod) {
        return @{ Role = "modified"; BaseCls = "dt-match-modified" }
    }
    return @{ Role = "created"; BaseCls = "dt-match-created" }
}

function Get-SyncLowerSuffix([string]$SyncUp) {
    switch ($SyncUp.Trim().ToUpperInvariant()) {
        "LOCKED"  { return "locked" }
        "PARTIAL" { return "partial" }
        default   { return "drift" }
    }
}

function Format-ResolvedDateCell([string]$DtStr, [string]$ClsPrefix, [string]$SyncUp, [string]$Kind, [string]$Role = "created") {
    if ([string]::IsNullOrWhiteSpace($DtStr) -or (Test-IsNaOrUnknown $DtStr)) {
        return "<span class='na-val'>n/a</span>"
    }
    $roleInfo  = Get-MatchRoleInfo -ClsPrefix $ClsPrefix -DefaultRole $Role
    $syncLower = Get-SyncLowerSuffix $SyncUp
    $roleCls   = $roleInfo.BaseCls
    $syncCls   = "$roleCls-$syncLower"
    return "<span class='$roleCls $syncCls'>$(Html-Enc $DtStr.Trim())</span>"
}

function Format-DateCompareCell([string]$DtStr, [string]$RefDtStr, [string]$ClsPrefix, [string]$SyncUp, [string]$Kind, [string]$Role = "created") {
    if ([string]::IsNullOrWhiteSpace($DtStr) -or (Test-IsNaOrUnknown $DtStr)) {
        return "<span class='na-val'>n/a</span>"
    }
    $clean = $DtStr.Trim()
    if (-not [string]::IsNullOrWhiteSpace($RefDtStr) -and $clean -eq $RefDtStr.Trim()) {
        $roleInfo  = Get-MatchRoleInfo -ClsPrefix $ClsPrefix -DefaultRole $Role
        $syncLower = Get-SyncLowerSuffix $SyncUp
        $roleCls   = $roleInfo.BaseCls
        $syncCls   = "$roleCls-$syncLower"
        return "<span class='$roleCls $syncCls'>$(Html-Enc $clean)</span>"
    }
    return "<span class='dt-cand-italic'>$(Html-Enc $clean)</span>"
}

function Format-NameParsedCell([string]$DtStr, [string]$RefDtStr, [string]$ClsPrefix, [string]$SyncUp, [string]$Kind, [string]$Role = "created") {
    return Format-DateCompareCell $DtStr $RefDtStr $ClsPrefix $SyncUp $Kind $Role
}

function Format-TextOrNaCell([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val) -or $Val.Trim() -eq "-") {
        return "<span class='na-val'>n/a</span>"
    }
    return Html-Enc $Val.Trim()
}

function Format-AudioTagCell([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val) -or $Val.Trim() -eq "-") {
        return ""
    }
    return Html-Enc $Val.Trim()
}

function Format-KindContainerCell([string]$Kind, [string]$Container) {
    $k = if ([string]::IsNullOrWhiteSpace($Kind)) { "file" } else { $Kind.Trim().ToLowerInvariant() }
    $kCls = switch ($k) {
        "video"    { "badge-kind-video" }
        "image"    { "badge-kind-image" }
        "audio"    { "badge-kind-audio" }
        "document" { "badge-kind-doc" }
        default    { "badge-kind-other" }
    }
    $c = if (-not [string]::IsNullOrWhiteSpace($Container) -and (-not (Test-IsNaOrUnknown $Container))) { " / " + $Container.Trim().ToLowerInvariant() } else { "" }
    return "<span class='badge badge-kind $kCls'>$(Html-Enc ($k + $c))</span>"
}

function Format-BadgesCellHtml([object[]]$Badges, [int]$DupCount = 0) {
    $sbB = [System.Text.StringBuilder]::new()
    $hiddenBadgeCodes = @("CP", "CHRONO-PULSE", "C-PULSE")
    $toolAliasMap = @{
        "EXIFTOOL"   = "ET"
        "FFPROBE"    = "FP"
        "FFMPEG"     = "FM"
        "ITEXTSHARP" = "TS"
    }

    if ($null -ne $Badges -and $Badges.Count -gt 0) {
        foreach ($b in $Badges) {
            if ($null -eq $b) { continue }
            $code = [string]$b.Code
            if ([string]::IsNullOrWhiteSpace($code)) { continue }
            $up = $code.Trim().ToUpperInvariant()
            if ($hiddenBadgeCodes -contains $up) { continue }

            $tip = [string]$b.Tooltip
            $displayCode = $code
            $extraCls = ""

            if ($toolAliasMap.ContainsKey($up)) {
                $displayCode = $toolAliasMap[$up]
                $extraCls = " badge-tool-orange"
                if ([string]::IsNullOrWhiteSpace($tip)) { $tip = $code }
            } elseif ($up -eq "MISSMATCH" -or $up -eq "MISMATCH") {
                $extraCls = " badge-mismatch"
            } elseif ($up -eq "GPS") {
                $extraCls = " badge-gps"
            }

            [void]$sbB.Append("<span class='badge$extraCls' data-raw-code='$(Html-Enc $code)' title='$(Html-Enc $tip)'>$(Html-Enc $displayCode)</span>")
        }
    }

    if ($DupCount -ge 2) {
        $dupTip = "Duplicate content hash (total $DupCount files)"
        [void]$sbB.Append("<span class='dup-inline'><span class='badge badge-dup' title='$(Html-Enc $dupTip)'>dup</span><span class='dup-x'>x$DupCount</span></span>")
    }

    return $sbB.ToString()
}

function Format-VideoCodecCell([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }
    return "<span class='badge badge-codec'>$(Html-Enc $Val.Trim())</span>"
}

function Format-VideoBitrateCell([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }
    return Html-Enc ($Val.Trim() + " kbps")
}

function Format-ColorSpaceBadge([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }
    return "<span class='badge'>$(Html-Enc $Val.Trim())</span>"
}

function Format-HdrModeBadge([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }
    return "<span class='badge badge-hdr'>$(Html-Enc $Val.Trim())</span>"
}

function Format-AudioCodecBadge([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }
    return "<span class='badge badge-codec'>$(Html-Enc $Val.Trim())</span>"
}

function Format-AudioBitrateCell([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }
    return Html-Enc ($Val.Trim() + " kbps")
}

function Format-AudioSampleRateBadge([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }
    return "<span class='badge'>$(Html-Enc ($Val.Trim()))</span>"
}

function Format-ReplayGainBadge([string]$Disp, [string]$Trk, [string]$Alb) {
    $txt = if (-not [string]::IsNullOrWhiteSpace($Disp)) { $Disp.Trim() } elseif (-not [string]::IsNullOrWhiteSpace($Trk) -and (-not (Test-IsNaOrUnknown $Trk))) { $Trk.Trim() } else { "" }
    if ([string]::IsNullOrWhiteSpace($txt) -or (Test-IsNaOrUnknown $txt)) { return "<span class='na-val'>n/a</span>" }
    return "<span class='badge' title='Track: $Trk / Album: $Alb'>$(Html-Enc $txt)</span>"
}

function Format-AudioDbCell([string]$DbVal, [string]$Flag) {
    if ([string]::IsNullOrWhiteSpace($DbVal) -or (Test-IsNaOrUnknown $DbVal)) { return "<span class='na-val'>n/a</span>" }
    $cls = if ($Flag -eq "MUTE-VOL" -or $Flag -eq "LOW-VOL") { "badge badge-warn" } else { "badge badge-ok" }
    return "<span class='$cls'>$(Html-Enc $DbVal.Trim())</span>"
}

function Format-GainAdjustCell([string]$GainVal) {
    if ([string]::IsNullOrWhiteSpace($GainVal) -or (Test-IsNaOrUnknown $GainVal)) { return "<span class='na-val'>n/a</span>" }
    return Html-Enc $GainVal.Trim()
}

function Format-YtReadyModeBadge([string]$Mode, [string]$Tier, [string]$Prof, [string]$Lvl, [string]$Codec, [string]$Kind = "", [string]$VideoCodec = "") {
    $kindNorm = if ($null -ne $Kind) { $Kind.Trim().ToLowerInvariant() } else { "" }
    $vCodecNorm = if ($null -ne $VideoCodec) { $VideoCodec.Trim().ToLowerInvariant() } else { "" }
    $isCoverArtAudio = ($kindNorm -eq "audio") -and ($vCodecNorm -in @("mjpeg", "png", "gif", "bmp", "webp", "jpeg", "jpg"))

    $profForBadge = if ($isCoverArtAudio) { "" } else { $Prof }

    $cleanParts = @(
        @($Mode, $Tier, $profForBadge, $Lvl) |
            ForEach-Object { if ($null -ne $_) { ([string]$_).Trim() } else { "" } } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and (-not (Test-IsNaOrUnknown $_)) }
    )

    if ($cleanParts.Count -eq 0) {
        return "<span class='na-val'>n/a</span>"
    }

    return "<span class='badge badge-ready'>$(Html-Enc ($cleanParts -join ' · '))</span>"
}

function Format-YtBoolCell([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val)) { return "<span class='na-val'>n/a</span>" }
    if ($Val.Trim().ToLowerInvariant() -eq "true") {
        return "<span class='badge badge-ok'>YES</span>"
    }
    return "<span class='na-val'>no</span>"
}

function Format-CameraCell([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }
    return "<span class='badge badge-cam'>$(Html-Enc $Val.Trim())</span>"
}

function Get-EffectiveRecordHash([object]$Record) {
    if ($null -eq $Record) { return "" }
    $h = ""
    if ($Record.PSObject.Properties["sha256"] -and $null -ne $Record.sha256) {
        $h = ([string]$Record.sha256).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($h) -and $Record.PSObject.Properties["xxhash"] -and $null -ne $Record.xxhash) {
        $h = ([string]$Record.xxhash).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($h)) {
        $h = Get-NestedStr $Record @("hybrid_hash", "sha256")
    }
    if ([string]::IsNullOrWhiteSpace($h)) {
        $h = Get-NestedStr $Record @("hybrid_hash", "xxhash")
    }
    if ($null -eq $h) { return "" }
    return $h.Trim().ToLowerInvariant()
}


function Apply-DuplicateCounts {
    param([object[]]$Items)
    if ($null -eq $Items -or $Items.Count -eq 0) { return }

    $counts = @{}
    foreach ($it in $Items) {
        if ($null -eq $it) { continue }
        $h = ([string]$it.sha256).Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($h) -or (Test-IsNaOrUnknown $h)) { continue }
        if ($counts.ContainsKey($h)) {
            $counts[$h] = [int]$counts[$h] + 1
        } else {
            $counts[$h] = 1
        }
    }

    foreach ($it in $Items) {
        if ($null -eq $it) { continue }
        $h = ([string]$it.sha256).Trim().ToLowerInvariant()
        $c = if (-not [string]::IsNullOrWhiteSpace($h) -and $counts.ContainsKey($h)) { [int]$counts[$h] } else { 1 }
        $it | Add-Member -NotePropertyName "dup_count" -NotePropertyValue $c -Force
    }
}

function Format-EncoderToolCell([string]$Val) {
    if ([string]::IsNullOrWhiteSpace($Val) -or (Test-IsNaOrUnknown $Val)) { return "<span class='na-val'>n/a</span>" }

    $raw = $Val.Trim()
    $knownBrands = @(
        "Adobe Fireworks",
        "Adobe ImageReady",
        "Adobe Photoshop",
        "Google",
        "Lavf",
        "Microsoft Office",
        "Microsoft Windows Photo Gallery",
        "Microsoft Windows Photo Viewer",
        "OPTPiX webDesigner",
        "Windows Photo Editor",
        "Adobe Illustrator",
        "Adobe Lightroom",
        "Adobe Premiere",
        "Adobe After Effects",
        "Adobe Media Encoder",
        "Adobe Acrobat",
        "Adobe InDesign",
        "Microsoft Paint",
        "Microsoft Word",
        "Microsoft Excel",
        "Microsoft PowerPoint",
        "Apple Photos",
        "Apple QuickTime",
        "Apple iTunes",
        "Affinity Photo",
        "Affinity Designer",
        "GIMP",
        "Paint.NET",
        "Krita",
        "Inkscape",
        "CorelDRAW",
        "DaVinci Resolve",
        "CapCut",
        "VN Video Editor",
        "Shotcut",
        "Kdenlive",
        "Avidemux",
        "HandBrake",
        "OBS Studio",
        "XMedia Recode",
        "Shutter Encoder",
        "Audacity",
        "foobar2000",
        "MusicBee",
        "MP3tag",
        "LAME",
        "Lavc",
        "FFmpeg",
        "x264",
        "x265",
        "Canon",
        "Nikon",
        "Sony",
        "Fujifilm",
        "Panasonic",
        "Olympus",
        "OM System",
        "GoPro",
        "DJI"
    )

    $matchedLabel = ""
    foreach ($brand in $knownBrands) {
        $pattern = '(?i)(?:^|[^a-z0-9])' + [regex]::Escape($brand) + '(?:$|[^a-z0-9])'
        if ($raw -match $pattern) {
            $matchedLabel = $brand
            break
        }
    }

    if ([string]::IsNullOrWhiteSpace($matchedLabel)) {
        $cleaned = $raw -replace '\s*\([^)]*\)\s*', ' '
        $cleaned = $cleaned -replace '(?i)\b(?:v|ver\.?|version)?\s*\d+(?:\.\d+)+[a-z0-9._-]*\b', ' '
        $cleaned = $cleaned -replace '(?i)(?:^|\s)-[a-z0-9_-]+(?:\s+[^\s-]+)?', ' '
        $cleaned = ($cleaned -replace '\s+', ' ').Trim(' ', '/', '-', ';', ',')
        $matchedLabel = if ([string]::IsNullOrWhiteSpace($cleaned)) { $raw } else { $cleaned }
    }

    return "<span class='badge badge-cam' title='$(Html-Enc $raw)'>$(Html-Enc $matchedLabel)</span>"
}

function Convert-DateToSortTicks([string]$DtStr) {
    if ([string]::IsNullOrWhiteSpace($DtStr) -or (Test-IsNaOrUnknown $DtStr)) {
        return [long]::MinValue
    }
    $norm = $DtStr.Trim() -replace '^(\d{4}):(\d{2}):(\d{2})', '$1-$2-$3'
    $dto = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($norm, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$dto)) {
        return $dto.UtcTicks
    }
    return [long]::MinValue
}

function Convert-TrackToSortNumber([string]$TrackStr) {
    if ([string]::IsNullOrWhiteSpace($TrackStr) -or (Test-IsNaOrUnknown $TrackStr)) {
        return [int]::MaxValue
    }
    if ($TrackStr.Trim() -match '^(\d+)') {
        return [int]$Matches[1]
    }
    return [int]::MaxValue
}

function Convert-SizeLabelToSortBytes([string]$SizeLabel) {
    if ([string]::IsNullOrWhiteSpace($SizeLabel) -or (Test-IsNaOrUnknown $SizeLabel)) {
        return [double]-1.0
    }
    $s = $SizeLabel.Trim()
    if ($s -match '^([0-9]+(?:\.[0-9]+)?)\s*(KB|MB|GB|TB|B)$') {
        $num = [double]$Matches[1]
        switch ($Matches[2].ToUpperInvariant()) {
            "TB" { return $num * 1TB }
            "GB" { return $num * 1GB }
            "MB" { return $num * 1MB }
            "KB" { return $num * 1KB }
            default { return $num }
        }
    }
    return [double]-1.0
}

function Sort-ChronoPulseItems {
    param([object[]]$Items)
    if ($null -eq $Items -or $Items.Count -le 1) { return @($Items) }

    $sorted = @($Items | Sort-Object -Property @(
        @{ Expression = { if (Test-IsNaOrUnknown $_.audio_artist) { "`u{FFFF}" } else { ([string]$_.audio_artist).Trim().ToLowerInvariant() } }; Ascending = $true },
        @{ Expression = { if (Test-IsNaOrUnknown $_.audio_album)  { "`u{FFFF}" } else { ([string]$_.audio_album).Trim().ToLowerInvariant() } }; Ascending = $true },
        @{ Expression = { Convert-TrackToSortNumber $_.audio_tracknumber }; Ascending = $true },
        @{ Expression = { Convert-DateToSortTicks $_.prime_candidate_created }; Descending = $true },
        @{ Expression = { Convert-DateToSortTicks $_.prime_candidate_modified }; Descending = $true },
        @{ Expression = { ([string]$_.file_name).Trim().ToLowerInvariant() }; Ascending = $true },
        @{ Expression = { Convert-SizeLabelToSortBytes $_.size_label }; Descending = $true }
    ))
    return $sorted
}

function Convert-RawStructBatch {
    param([object[]]$BatchRecords)
    $list = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $BatchRecords) { return $list.ToArray() }

    foreach ($r in $BatchRecords) {
        if ($null -eq $r) { continue }
        $scanSeq = if ($r.PSObject.Properties["scan_seq"] -and $null -ne $r.scan_seq) { [int]$r.scan_seq } else { 0 }
        $fn = [string]$r.file_name
        $full = if (-not [string]::IsNullOrWhiteSpace([string]$r.full_name)) { [string]$r.full_name } elseif (-not [string]::IsNullOrWhiteSpace([string]$r.path)) { [string]$r.path } else { $fn }
        $sha = Get-EffectiveRecordHash $r

        $syncSt = Get-NestedStr $r @("sync_status")
        if ([string]::IsNullOrWhiteSpace($syncSt)) { $syncSt = Get-NestedStr $r @("audit", "sync_status") }
        if ([string]::IsNullOrWhiteSpace($syncSt)) { $syncSt = Get-NestedStr $r @("fs_eval", "sync_state") }
        if ([string]::IsNullOrWhiteSpace($syncSt)) { $syncSt = "DRIFT" }

        $pCreate = Get-NestedStr $r @("prime_candidate_created")
        if ([string]::IsNullOrWhiteSpace($pCreate)) { $pCreate = Get-NestedStr $r @("fs_eval", "prime_candidate_create_dt") }

        $pMod = Get-NestedStr $r @("prime_candidate_modified")
        if ([string]::IsNullOrWhiteSpace($pMod)) { $pMod = Get-NestedStr $r @("fs_eval", "prime_candidate_modified_dt") }

        $mbFirstRel = Get-NestedStr $r @("musicbrainz", "first_release_date")

        $tShoot = Get-NestedStr $r @("tag", "shooting_dt", "text")
        if ([string]::IsNullOrWhiteSpace($tShoot)) { $tShoot = Get-NestedStr $r @("tag", "shooting_dt") }
        if ([string]::IsNullOrWhiteSpace($tShoot)) { $tShoot = Get-NestedStr $r @("tag_shooting_dt") }

        $tCreate = Get-NestedStr $r @("tag", "create_dt", "text")
        if ([string]::IsNullOrWhiteSpace($tCreate)) { $tCreate = Get-NestedStr $r @("tag", "create_dt") }
        if ([string]::IsNullOrWhiteSpace($tCreate)) { $tCreate = Get-NestedStr $r @("tag_create_dt") }

        $eCreate = Get-NestedStr $r @("external", "create_dt", "text")
        if ([string]::IsNullOrWhiteSpace($eCreate)) { $eCreate = Get-NestedStr $r @("external", "create_dt") }
        if ([string]::IsNullOrWhiteSpace($eCreate)) { $eCreate = Get-NestedStr $r @("ext_create_dt") }

        $eMod = Get-NestedStr $r @("external", "modified_dt", "text")
        if ([string]::IsNullOrWhiteSpace($eMod)) { $eMod = Get-NestedStr $r @("external", "modified_dt") }
        if ([string]::IsNullOrWhiteSpace($eMod)) { $eMod = Get-NestedStr $r @("ext_modify_dt") }

        $fsC = Get-NestedStr $r @("fs", "create_dt", "text")
        if ([string]::IsNullOrWhiteSpace($fsC)) { $fsC = Get-NestedStr $r @("fs", "create_dt") }
        if ([string]::IsNullOrWhiteSpace($fsC)) { $fsC = Get-NestedStr $r @("fs_created_dt") }

        $fsM = Get-NestedStr $r @("fs", "modified_dt", "text")
        if ([string]::IsNullOrWhiteSpace($fsM)) { $fsM = Get-NestedStr $r @("fs", "modified_dt") }
        if ([string]::IsNullOrWhiteSpace($fsM)) { $fsM = Get-NestedStr $r @("fs_modified_dt") }

        $dash = if ($r.PSObject.Properties["dashboard"] -and $null -ne $r.dashboard) { $r.dashboard } else { $null }
        $med  = if ($r.PSObject.Properties["media"] -and $null -ne $r.media) { $r.media } else { $null }

        function Get-OptProp {
            param([object]$Obj, [string]$PropName)
            if ($null -ne $Obj -and $Obj.PSObject.Properties[$PropName] -and $null -ne $Obj.$PropName) {
                return [string]$Obj.$PropName
            }
            return ""
        }

        $kind        = if ($med -and -not [string]::IsNullOrWhiteSpace((Get-OptProp $med "kind"))) { Get-OptProp $med "kind" } else { "file" }
        $container   = if ($dash -and -not [string]::IsNullOrWhiteSpace((Get-OptProp $dash "container"))) { Get-OptProp $dash "container" } else { Get-OptProp $med "subtype" }
        $sizeLabel   = if ($dash -and $dash.PSObject.Properties["size_mb"] -and $null -ne $dash.size_mb) {
            $mb = [double]$dash.size_mb
            if ($mb -lt 0.01 -and $mb -gt 0) { "$([Math]::Round($mb * 1024, 1)) KB" } else { "$($mb.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)) MB" }
        } else { "" }

        $duration    = if ($dash -and -not [string]::IsNullOrWhiteSpace((Get-OptProp $dash "duration"))) { Get-OptProp $dash "duration" } elseif ($med -and -not [string]::IsNullOrWhiteSpace((Get-OptProp $med "duration"))) { Get-OptProp $med "duration" } else { "n/a" }
        $resolution  = if ($dash -and -not [string]::IsNullOrWhiteSpace((Get-OptProp $dash "resolution"))) { Get-OptProp $dash "resolution" } else { Get-OptProp $med "resolution" }
        $fps         = Get-OptProp $dash "fps"
        $vCodec      = if ($dash -and -not [string]::IsNullOrWhiteSpace((Get-OptProp $dash "v_codec"))) { Get-OptProp $dash "v_codec" } else { Get-OptProp $med "codec" }
        $vBitrate    = Get-OptProp $dash "v_bitrate_kbps"
        $colorSpace  = Get-OptProp $dash "color_space"
        $hdrMode     = Get-OptProp $dash "hdr_mode"
        $aCodec      = Get-OptProp $dash "a_codec"
        $aBitrate    = Get-OptProp $dash "a_bitrate_kbps"
        $aSampleRate = Get-OptProp $dash "a_sample_rate"

        $audioArtist = Get-OptProp $dash "audio_artist"
        if ([string]::IsNullOrWhiteSpace($audioArtist) -and $r.PSObject.Properties["audio_tags"]) { $audioArtist = Get-OptProp $r.audio_tags "artist" }

        $audioAlbum  = Get-OptProp $dash "audio_album"
        if ([string]::IsNullOrWhiteSpace($audioAlbum) -and $r.PSObject.Properties["audio_tags"]) { $audioAlbum = Get-OptProp $r.audio_tags "album" }

        $audioTrackNo = Get-OptProp $dash "audio_tracknumber"
        if ([string]::IsNullOrWhiteSpace($audioTrackNo) -and $r.PSObject.Properties["audio_tags"]) { $audioTrackNo = Get-OptProp $r.audio_tags "tracknumber" }

        $audioTitle  = Get-OptProp $dash "audio_title"
        if ([string]::IsNullOrWhiteSpace($audioTitle) -and $r.PSObject.Properties["audio_tags"]) { $audioTitle = Get-OptProp $r.audio_tags "title" }

        $audioComposer = Get-OptProp $dash "audio_composer"
        if ([string]::IsNullOrWhiteSpace($audioComposer) -and $r.PSObject.Properties["audio_tags"]) { $audioComposer = Get-OptProp $r.audio_tags "composer" }

        $audioLyricist = Get-OptProp $dash "audio_lyricist"
        if ([string]::IsNullOrWhiteSpace($audioLyricist) -and $r.PSObject.Properties["audio_tags"]) { $audioLyricist = Get-OptProp $r.audio_tags "lyricist" }

        $rgDisp      = Get-OptProp $dash "replay_gain_display"
        $rgTrack     = Get-OptProp $dash "replay_gain_track"
        $rgAlbum     = Get-OptProp $dash "replay_gain_album"
        $measDb      = Get-OptProp $dash "measured_db"
        $peakDb      = Get-OptProp $dash "peak_db"
        $gainDb      = Get-OptProp $dash "gain_db"
        $audioFlag   = Get-OptProp $dash "audio_flag"
        $codecTier   = Get-OptProp $dash "codec_tier"
        $vProfile    = Get-OptProp $dash "v_profile"
        $vLevel      = Get-OptProp $dash "v_level"
        $ytReadyMode = Get-OptProp $dash "yt_ready_mode"
        $ytProg      = Get-OptProp $dash "yt_progressive"
        $ytCfr       = Get-OptProp $dash "yt_cfr"
        $yt48k       = Get-OptProp $dash "yt_audio_48k"
        $camModel    = Get-OptProp $dash "camera_model"
        $editSw      = Get-OptProp $dash "editing_software"
        if ([string]::IsNullOrWhiteSpace($editSw)) { $editSw = Get-OptProp $dash "edit_software" }

        $hasGps = $false
        if ($r.PSObject.Properties["has_gps"] -and $null -ne $r.has_gps) {
            $hasGps = [bool]$r.has_gps
        } elseif ($null -ne $med -and $med.PSObject.Properties["has_gps"] -and $null -ne $med.has_gps) {
            $hasGps = [bool]$med.has_gps
        } elseif ($null -ne $dash -and $dash.PSObject.Properties["has_gps"] -and $null -ne $dash.has_gps) {
            $hasGps = [bool]$dash.has_gps
        }

        $bList = [System.Collections.Generic.List[object]]::new()
        $rawBadges = @()
        if ($r.PSObject.Properties["feature_badges"] -and $null -ne $r.feature_badges) {
            $rawBadges = @($r.feature_badges)
        } elseif ($null -ne $med -and $med.PSObject.Properties["feature_badges"] -and $null -ne $med.feature_badges) {
            $rawBadges = @($med.feature_badges)
        } elseif ($null -ne $dash -and $dash.PSObject.Properties["feature_badges"] -and $null -ne $dash.feature_badges) {
            $rawBadges = @($dash.feature_badges)
        }

        foreach ($fb in $rawBadges) {
            if ($null -eq $fb) { continue }
            [void]$bList.Add([PSCustomObject]@{
                Code    = [string]$fb.code
                Tooltip = [string]$fb.tooltip
            })
        }
        if ($hasGps) {
            $alreadyGps = $false
            foreach ($eb in $bList) {
                if (([string]$eb.Code).ToUpperInvariant() -eq "GPS") { $alreadyGps = $true; break }
            }
            if (-not $alreadyGps) {
                [void]$bList.Add([PSCustomObject]@{ Code = "GPS"; Tooltip = "GPS location tag present" })
            }
        }
        [void]$list.Add([PSCustomObject]@{
            scan_seq                 = $scanSeq
            file_name                = $fn
            full_name                = $full
            sha256                   = $sha
            sync_status              = $syncSt
            prime_candidate_created  = $pCreate
            prime_candidate_modified = $pMod
            mb_first_release_date    = $mbFirstRel
            tag_shooting_dt          = $tShoot
            tag_create_dt            = $tCreate
            ext_create_dt            = $eCreate
            ext_modify_dt            = $eMod
            fs_created_dt            = $fsC
            fs_modified_dt           = $fsM
            kind                     = $kind
            container                = $container
            size_label               = $sizeLabel
            duration                 = $duration
            resolution               = $resolution
            fps                      = $fps
            v_codec                  = $vCodec
            v_bitrate_kbps           = $vBitrate
            color_space              = $colorSpace
            hdr_mode                 = $hdrMode
            a_codec                  = $aCodec
            a_bitrate_kbps           = $aBitrate
            a_sample_rate            = $aSampleRate
            audio_title              = $audioTitle
            audio_artist             = $audioArtist
            audio_album              = $audioAlbum
            audio_tracknumber        = $audioTrackNo
            audio_composer           = $audioComposer
            audio_lyricist           = $audioLyricist
            replay_gain_display      = $rgDisp
            replay_gain_track        = $rgTrack
            replay_gain_album        = $rgAlbum
            measured_db              = $measDb
            peak_db                  = $peakDb
            gain_db                  = $gainDb
            audio_flag               = $audioFlag
            codec_tier               = $codecTier
            v_profile                = $vProfile
            v_level                  = $vLevel
            yt_ready_mode            = $ytReadyMode
            yt_progressive           = $ytProg
            yt_cfr                   = $ytCfr
            yt_audio_48k             = $yt48k
            camera_model             = $camModel
            edit_software            = $editSw
            has_gps                  = $hasGps
            badges                   = $bList.ToArray()
            dup_count                = 1
        })
    }

    return $list.ToArray()
}

# --- 変更後 ---
function Get-GoogleSheetConfig {
    param([string]$BaseDir)
    $cfgPath = Join-Path $BaseDir "cpulse-gsheet.json"
    $defaultCfg = [PSCustomObject]@{
        Enabled       = $false
        WebAppUrl     = ""
        SpreadsheetId = ""
        ChunkSize     = 1000
        FormatMode    = "compact"
        StripHtml     = $true
        MaxCellChars  = 45000
    }
    if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) {
        return $defaultCfg
    }
    try {
        $raw = [System.IO.File]::ReadAllText($cfgPath, [System.Text.UTF8Encoding]::new($false))
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj) { return $defaultCfg }
        $url = [string]$obj.webAppUrl
        $enabled = if ($obj.PSObject.Properties["enabled"]) { [bool]$obj.enabled } else { (-not [string]::IsNullOrWhiteSpace($url)) }
        $chunk = if ($obj.PSObject.Properties["chunkSize"] -and [int]$obj.chunkSize -gt 0) { [int]$obj.chunkSize } else { 1000 }
        $fmtMode = if ($obj.PSObject.Properties["formatMode"] -and -not [string]::IsNullOrWhiteSpace([string]$obj.formatMode)) {
            ([string]$obj.formatMode).Trim().ToLowerInvariant()
        } else {
            "compact"
        }
        $stripHtml = if ($obj.PSObject.Properties["stripHtml"]) { [bool]$obj.stripHtml } else { $true }
        $maxChars = if ($obj.PSObject.Properties["maxCellChars"] -and [int]$obj.maxCellChars -gt 0) { [int]$obj.maxCellChars } else { 45000 }
        return [PSCustomObject]@{
            Enabled       = ($enabled -and (-not [string]::IsNullOrWhiteSpace($url)))
            WebAppUrl     = $url.Trim()
            SpreadsheetId = [string]$obj.spreadsheetId
            ChunkSize     = $chunk
            FormatMode    = $fmtMode
            StripHtml     = $stripHtml
            MaxCellChars  = $maxChars
        }
    } catch {
        return $defaultCfg
    }
}

# --- 変更後（新規追加） ---
function ConvertTo-GoogleSheetRows {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Items,
        [string]$FormatMode = "compact",
        [bool]$StripHtml = $true,
        [int]$MaxCellChars = 45000
    )

    function Normalize-SheetCell([object]$Val) {
        if ($null -eq $Val) { return "" }
        $s = [string]$Val
        if ($StripHtml) {
            $s = [System.Net.WebUtility]::HtmlDecode(($s -replace '<[^>]+>', ' '))
        }
        $s = ($s -replace '[\r\n\t]+', ' ').Trim()
        if ($MaxCellChars -gt 0 -and $s.Length -gt $MaxCellChars) {
            $s = $s.Substring(0, $MaxCellChars - 1) + "…"
        }
        return $s
    }

    $headers = if ($FormatMode -eq "audit") {
        @(
            "sync_status", "file_name", "kind", "container",
            "prime_created", "prime_modified", "tag_shooting", "fs_modified",
            "sha256_short", "dup_count", "full_path"
        )
    } else {
        @(
            "sync_status", "file_name", "kind", "container", "size_label", "duration",
            "prime_created", "prime_modified", "mb_release", "tag_shooting", "fs_modified",
            "resolution", "v_codec", "a_codec", "camera_model", "edit_software",
            "dup_count", "sha256_short", "full_path"
        )
    }

    $rows = [System.Collections.Generic.List[object[]]]::new()
    foreach ($it in @($Items)) {
        if ($null -eq $it) { continue }
        $sha = if ($it.PSObject.Properties["sha256"]) { [string]$it.sha256 } else { "" }
        $shaShort = if ($sha.Length -ge 12) { $sha.Substring(0, 12) } else { $sha }
        $dupCnt = if ($it.PSObject.Properties["dup_count"]) { [int]$it.dup_count } else { 1 }

        if ($FormatMode -eq "audit") {
            $rows.Add(@(
                (Normalize-SheetCell $it.sync_status),
                (Normalize-SheetCell $it.file_name),
                (Normalize-SheetCell $it.kind),
                (Normalize-SheetCell $it.container),
                (Normalize-SheetCell $it.prime_candidate_created),
                (Normalize-SheetCell $it.prime_candidate_modified),
                (Normalize-SheetCell $it.tag_shooting_dt),
                (Normalize-SheetCell $it.fs_modified_dt),
                (Normalize-SheetCell $shaShort),
                $dupCnt,
                (Normalize-SheetCell $it.full_name)
            ))
        } else {
            $rows.Add(@(
                (Normalize-SheetCell $it.sync_status),
                (Normalize-SheetCell $it.file_name),
                (Normalize-SheetCell $it.kind),
                (Normalize-SheetCell $it.container),
                (Normalize-SheetCell $it.size_label),
                (Normalize-SheetCell $it.duration),
                (Normalize-SheetCell $it.prime_candidate_created),
                (Normalize-SheetCell $it.prime_candidate_modified),
                (Normalize-SheetCell $it.mb_first_release_date),
                (Normalize-SheetCell $it.tag_shooting_dt),
                (Normalize-SheetCell $it.fs_modified_dt),
                (Normalize-SheetCell $it.resolution),
                (Normalize-SheetCell $it.v_codec),
                (Normalize-SheetCell $it.a_codec),
                (Normalize-SheetCell $it.camera_model),
                (Normalize-SheetCell $it.edit_software),
                $dupCnt,
                (Normalize-SheetCell $shaShort),
                (Normalize-SheetCell $it.full_name)
            ))
        }
    }

    return [PSCustomObject]@{
        Headers = $headers
        Rows    = $rows.ToArray()
    }
}

# --- 変更後（新規追加） ---
function New-GoogleSheetChunkPayloads {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SpreadsheetId,
        [Parameter(Mandatory = $true)]
        [string]$RunId,
        [Parameter(Mandatory = $true)]
        [string[]]$Headers,
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Rows,
        [int]$ChunkSize = 1000
    )

    $safeChunk = [Math]::Max(1, $ChunkSize)
    $rowList = @($Rows)
    $totalRows = $rowList.Count
    $totalChunks = [Math]::Max(1, [int][Math]::Ceiling($totalRows / [double]$safeChunk))
    $payloads = [System.Collections.Generic.List[object]]::new($totalChunks)

    for ($idx = 0; $idx -lt $totalChunks; $idx++) {
        $start = $idx * $safeChunk
        $end = [Math]::Min($start + $safeChunk - 1, $totalRows - 1)
        $slice = if ($totalRows -gt 0) { @($rowList[$start..$end]) } else { @() }

        $payloads.Add([PSCustomObject]@{
            spreadsheetId = $SpreadsheetId
            runId         = $RunId
            chunkIndex    = $idx
            totalChunks   = $totalChunks
            includeHeader = ($idx -eq 0)
            headers       = $Headers
            rows          = $slice
        })
    }

    return $payloads.ToArray()
}

function Start-LocalBridgeJob {
    param(
        [string]$AllowedRoot,
        [int]$Port,
        [string]$Token,
        [bool]$EnablePreview,
        [int]$HeartbeatTimeoutSec = 25
    )
    return Start-Job -ArgumentList $AllowedRoot, $Port, $Token, $EnablePreview, $HeartbeatTimeoutSec -ScriptBlock {
        param($RootDir, $ListenPort, $AuthToken, $AllowPreview, $TimeoutSec)
        Add-Type -AssemblyName System.Net.HttpListener -ErrorAction SilentlyContinue
        $listener = [System.Net.HttpListener]::new()
        $prefix = "http://127.0.0.1:" + $ListenPort + "/"
        $listener.Prefixes.Add($prefix)

        function Get-MimeTypeLocal([string]$FilePath) {
            switch ([System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()) {
                ".jpg"  { return "image/jpeg" }
                ".jpeg" { return "image/jpeg" }
                ".png"  { return "image/png" }
                ".gif"  { return "image/gif" }
                ".webp" { return "image/webp" }
                ".bmp"  { return "image/bmp" }
                ".heic" { return "image/heic" }
                ".mp3"  { return "audio/mpeg" }
                ".m4a"  { return "audio/mp4" }
                ".aac"  { return "audio/aac" }
                ".wav"  { return "audio/wav" }
                ".ogg"  { return "audio/ogg" }
                ".flac" { return "audio/flac" }
                ".mp4"  { return "video/mp4" }
                ".m4v"  { return "video/mp4" }
                ".mov"  { return "video/quicktime" }
                ".webm" { return "video/webm" }
                ".pdf"  { return "application/pdf" }
                default { return "application/octet-stream" }
            }
        }

        function Resolve-SafeTargetPath([string]$RawPath, [string]$BaseRoot) {
            if ([string]::IsNullOrWhiteSpace($RawPath)) { return "" }
            try {
                $fullTarget = [System.IO.Path]::GetFullPath($RawPath)
                $fullRoot   = [System.IO.Path]::GetFullPath($BaseRoot).TrimEnd('\', '/')
                if (-not (Test-Path -LiteralPath $fullTarget -PathType Leaf)) { return "" }
                $cmpTarget = $fullTarget.ToLowerInvariant()
                $cmpRoot   = $fullRoot.ToLowerInvariant()
                if ($cmpTarget -eq $cmpRoot -or $cmpTarget.StartsWith($cmpRoot + "\") -or $cmpTarget.StartsWith($cmpRoot + "/")) {
                    return $fullTarget
                }
                return ""
            } catch {
                return ""
            }
        }

        $lastHeartbeat = [DateTime]::UtcNow
        $heartbeatSeen = $false

        try {
            $listener.Start()
            while ($listener.IsListening) {
                $asyncResult = $listener.BeginGetContext($null, $null)
                while (-not $asyncResult.AsyncWaitHandle.WaitOne(500)) {
                    if ($heartbeatSeen -and $TimeoutSec -gt 0) {
                        $elapsed = ([DateTime]::UtcNow - $lastHeartbeat).TotalSeconds
                        if ($elapsed -ge $TimeoutSec) {
                            Write-Output "BRIDGE_STOP_REASON: HEARTBEAT_TIMEOUT"
                            $listener.Stop()
                            break
                        }
                    }
                }
                if (-not $listener.IsListening) { break }

                try {
                    $ctx = $listener.EndGetContext($asyncResult)
                } catch {
                    break
                }

                $req = $ctx.Request
                $res = $ctx.Response
                $res.Headers.Add("Access-Control-Allow-Origin", "*")
                $res.Headers.Add("Cache-Control", "no-store, no-cache, must-revalidate")

                if ($req.HttpMethod -eq "OPTIONS") {
                    $res.StatusCode = 204
                    $res.Headers.Add("Access-Control-Allow-Methods", "GET, HEAD, POST, OPTIONS")
                    $res.Headers.Add("Access-Control-Allow-Headers", "Range, Content-Type")
                    $res.Close()
                    continue
                }

                $tok = [string]$req.QueryString["token"]
                if ($tok -ne $AuthToken) {
                    $res.StatusCode = 403
                    $buf = [System.Text.Encoding]::UTF8.GetBytes("Forbidden")
                    $res.OutputStream.Write($buf, 0, $buf.Length)
                    $res.Close()
                    continue
                }

                $localPath = $req.Url.AbsolutePath.ToLowerInvariant()

                if ($localPath -eq "/ping") {
                    $lastHeartbeat = [DateTime]::UtcNow
                    $heartbeatSeen = $true
                    $res.StatusCode = 200
                    $res.ContentType = "application/json; charset=utf-8"
                    $buf = [System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')
                    $res.OutputStream.Write($buf, 0, $buf.Length)
                    $res.Close()
                    continue
                }

                if ($localPath -eq "/stop") {
                    Write-Output "BRIDGE_STOP_REASON: EXPLICIT_STOP"
                    $res.StatusCode = 200
                    $res.ContentType = "application/json; charset=utf-8"
                    $buf = [System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')
                    $res.OutputStream.Write($buf, 0, $buf.Length)
                    $res.Close()
                    break
                }

                $pathParam = [string]$req.QueryString["path"]
                $safeFile = Resolve-SafeTargetPath -RawPath $pathParam -BaseRoot $RootDir

                if ($localPath -eq "/select") {
                    if ([string]::IsNullOrWhiteSpace($safeFile)) {
                        $res.StatusCode = 400
                        $buf = [System.Text.Encoding]::UTF8.GetBytes("Invalid file path")
                        $res.OutputStream.Write($buf, 0, $buf.Length)
                    } else {
                        Start-Process -FilePath "explorer.exe" -ArgumentList ("/select,`"" + $safeFile + "`"") | Out-Null
                        $res.StatusCode = 200
                        $res.ContentType = "application/json; charset=utf-8"
                        $buf = [System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')
                        $res.OutputStream.Write($buf, 0, $buf.Length)
                    }
                    $res.Close()
                    continue
                }

                if ($localPath -eq "/preview") {
                    if (-not $AllowPreview) {
                        $res.StatusCode = 403
                        $buf = [System.Text.Encoding]::UTF8.GetBytes("Preview disabled")
                        $res.OutputStream.Write($buf, 0, $buf.Length)
                        $res.Close()
                        continue
                    }
                    if ([string]::IsNullOrWhiteSpace($safeFile)) {
                        $res.StatusCode = 404
                        $buf = [System.Text.Encoding]::UTF8.GetBytes("File not found")
                        $res.OutputStream.Write($buf, 0, $buf.Length)
                        $res.Close()
                        continue
                    }

                    $fi = [System.IO.FileInfo]::new($safeFile)
                    $maxBytes = 350MB
                    if ($fi.Length -gt $maxBytes) {
                        $res.StatusCode = 413
                        $buf = [System.Text.Encoding]::UTF8.GetBytes("File too large for live preview")
                        $res.OutputStream.Write($buf, 0, $buf.Length)
                        $res.Close()
                        continue
                    }

                    $totalLen = $fi.Length
                    $start = 0L
                    $end = $totalLen - 1L
                    $isRange = $false

                    $rangeHdr = [string]$req.Headers["Range"]
                    if ($rangeHdr -match '^bytes=(\d*)-(\d*)$') {
                        $isRange = $true
                        if (-not [string]::IsNullOrEmpty($Matches[1])) { $start = [int64]$Matches[1] }
                        if (-not [string]::IsNullOrEmpty($Matches[2])) { $end = [int64]$Matches[2] }
                        if ($start -gt $end -or $start -ge $totalLen) {
                            $res.StatusCode = 416
                            $res.Headers.Add("Content-Range", "bytes */$totalLen")
                            $res.Close()
                            continue
                        }
                    }

                    $length = $end - $start + 1L
                    $res.StatusCode = if ($isRange) { 206 } else { 200 }
                    $res.ContentType = Get-MimeTypeLocal -FilePath $safeFile
                    $res.Headers.Add("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS")
                    $res.Headers.Add("Access-Control-Allow-Headers", "Range, Content-Type")
                    $res.Headers.Add("Accept-Ranges", "bytes")
                    if ($isRange) {
                        $res.Headers.Add("Content-Range", "bytes $start-$end/$totalLen")
                    }
                    $res.ContentLength64 = $length

                    if ($req.HttpMethod -ne "HEAD") {
                        $fs = [System.IO.FileStream]::new($safeFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                        try {
                            [void]$fs.Seek($start, [System.IO.SeekOrigin]::Begin)
                            $buffer = New-Object byte[] 65536
                            $remaining = $length
                            while ($remaining -gt 0) {
                                $toRead = [int][Math]::Min([int64]$buffer.Length, $remaining)
                                $read = $fs.Read($buffer, 0, $toRead)
                                if ($read -le 0) { break }
                                try {
                                    $res.OutputStream.Write($buffer, 0, $read)
                                } catch {
                                    break
                                }
                                $remaining -= $read
                            }
                        } finally {
                            $fs.Dispose()
                        }
                    }
                    try { $res.Close() } catch {}
                    continue
                }

                $res.StatusCode = 404
                $buf = [System.Text.Encoding]::UTF8.GetBytes("Not found")
                $res.OutputStream.Write($buf, 0, $buf.Length)
                $res.Close()
            }
        } catch {
            Write-Output ("BRIDGE_ERR: " + $_.Exception.ToString())
        } finally {
            try { $listener.Stop(); $listener.Close() } catch {}
        }
    }
}

function Wait-ForBridgeStopEnter {
    param([System.Management.Automation.Job]$Job)
    if ($null -eq $Job) { return }

    while ($Job.State -in @("Running", "NotStarted")) {
        Start-Sleep -Milliseconds 500
    }

    $jobOut = ($Job | Receive-Job -Keep 2>&1 | Out-String).Trim()
    if (-not [string]::IsNullOrWhiteSpace($jobOut)) {
        $lvl = if ($Job.State -eq "Failed") { "WARN" } else { "INFO" }
        Write-MpLog -Stage "BRIDGE" -Message $jobOut -Level $lvl
    }
}

$prevConsoleOutEnc = $null
$resolvedLogPath = ""
$zipJob = $null
$bridgeJob = $null

try {
    $resolvedLogPath = if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        $LogPath
    } else {
        Join-Path $OutPath ("c-pulse_" + (Get-Date -Format "yyyyMMdd_HHmmss") + "_debug.log")
    }

    Write-MpLog -Stage "START" -Message "Starting CHRONO-PULSE v$ScriptVersion ($ScriptRelease) | Path='$Path' | OutPath='$OutPath' | Mode='$Mode' | Theme='$Theme' | HoverDelayMs=$HoverDelayMs | LangFile='$($script:LoadedLangFile)'"
    Write-MpLog -Stage "DEBUG_INIT" -Message "ScriptDir='$ScriptDir', MaxSafeRows=$($script:MaxSafeRows), TraceLog=$($TraceLog.IsPresent), ConsoleLog=$($ConsoleLog.IsPresent)" -Level "DEBUG"

    $resolvedTarget = if (Test-Path -LiteralPath $Path) {
        (Resolve-Path -LiteralPath $Path).ProviderPath
    } else {
        throw "Target path not found: '$Path'"
    }

    $externalCssText = Resolve-ExternalCssText -ExplicitCssPath $CssPath -BaseDir $ScriptDir -TargetOutDir $OutPath

    $helperExe = ""
    if (-not [string]::IsNullOrWhiteSpace($HelperPath)) {
        if (Test-Path -LiteralPath $HelperPath -PathType Leaf) {
            $helperExe = (Resolve-Path -LiteralPath $HelperPath).ProviderPath
        } else {
            throw "Specified HelperPath not found: '$HelperPath'"
        }
    } else {
        $helperExe = Resolve-HelperExecutable -BaseDir $ScriptDir
    }

    if ([string]::IsNullOrWhiteSpace($helperExe)) {
        throw "No CHRONO-PULSE helper executable found. Build Go helper first."
    }
    $helperVerText = Resolve-HelperVersionText -HelperExePath $helperExe
    Write-MpLog -Stage "HELPER" -Message "Using helper executable: '$helperExe' ($helperVerText)"

    $tolInt = [int][Math]::Min([Math]::Max(0, $Tolerance), [int]::MaxValue)
    $goArgs = Build-HelperArguments `
        -TargetPath $resolvedTarget `
        -ToleranceSec $tolInt `
        -Workers $Workers `
        -Recursive:$Recursive `
        -AudioCheck:$AudioCheck `
        -Sha256:$Sha256 `
        -SelfContained:$SelfContained `
        -MusicBrainz:$MusicBrainz

    Write-MpLog -Stage "HELPER_EXEC" -Message "Invoking helper: '$helperExe' $($goArgs -join ' ')" -Level "DEBUG"

    $prevConsoleOutEnc = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $helperSw = [System.Diagnostics.Stopwatch]::StartNew()

    $execRes = Invoke-HelperWithProgress -ExePath $helperExe -Arguments $goArgs -ActivityLabel "CHRONO-PULSE $helperVerText"
    $goExit = [int]$execRes.ExitCode
    $rawJsonLines = if ([string]::IsNullOrEmpty($execRes.StdoutText)) { @() } else { ($execRes.StdoutText -split "`r?`n") }
    $helperSw.Stop()

    Write-MpLog -Stage "HELPER_DONE" -Message "Helper finished in $($helperSw.Elapsed.TotalMilliseconds.ToString('0.0')) ms (exit=$goExit)" -Level "DEBUG"

    if ($goExit -ne 0) {
        throw "Helper exited with code $goExit"
    }

    $helperVersionHeader = ""
    try {
        $verOut = & $helperExe -version 2>$null
        if ($LASTEXITCODE -eq 0 -and $null -ne $verOut) {
            $helperVersionHeader = (@($verOut) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -First 1)
            $helperVersionHeader = ([string]$helperVersionHeader).Trim()
        }
    } catch {}

    if (-not [string]::IsNullOrWhiteSpace($helperVersionHeader)) {
        if ($helperVersionHeader -match '(?i)\bversion\s+v?(\d+\.\d+(?:\.\d+)?)\s*(\([^)]+\))?') {
            $verNum = $Matches[1]
            $verMeta = if ($Matches[2]) { " " + $Matches[2].Trim() } else { "" }
            $helperVerText = "ver. $verNum$verMeta"
        }
        Write-MpLog -Stage "HELPER_VER" -Message "Detected helper -version output: '$helperVersionHeader' -> '$helperVerText'" -Level "DEBUG"
    }

    $majorMismatch = $false
    if (Get-Command -Name "Test-HelperPs1MajorMismatch" -ErrorAction SilentlyContinue) {
        $majorMismatch = Test-HelperPs1MajorMismatch `
            -ScriptVer "$ScriptVersion ($ScriptRelease)" `
            -HelperExePath $helperExe `
            -HelperVerLabel $helperVerText `
            -HelperRawOutput ([string]$helperVersionHeader)
    }

    $mismatchMsg = ""
    if ($majorMismatch) {
        $mismatchMsg = T "Another version of the helper was detected; some data may be dropped."
        Write-MpLog -Stage "VERSION" -Level "WARN" -Message "$mismatchMsg (ps1='$ScriptVersion ($ScriptRelease)', helper='$helperVerText', raw='$([string]$helperVersionHeader)')"
    }

    $jsonOnlyLines = @($rawJsonLines | Where-Object { $_ -notmatch '(?i)^\s*(?:chrono[_-]pulse-helper\s+)?version\s+v?\d+\.\d+' })
    $joined = if ($null -eq $jsonOnlyLines) { "" } else { ($jsonOnlyLines -join "`n").Trim() }

    $rawRecords = @()
    if (-not [string]::IsNullOrWhiteSpace($joined)) {
        $parsed = $joined | ConvertFrom-Json
        $rawRecords = @($parsed)
    }

    Write-MpLog -Stage "JSON_PARSE" -Message "Parsed $($joined.Length) chars into $($rawRecords.Count) raw records" -Level "DEBUG"
    Test-HelperSchemaVersion -Items $rawRecords -ExpectedVersion $ExpectedSchemaVersion -HelperVerLabel $helperVerText

    $normalized = [System.Collections.Generic.List[object]]::new($rawRecords.Count)
    $normSw = [System.Diagnostics.Stopwatch]::StartNew()
    for ($offset = 0; $offset -lt $rawRecords.Count; $offset += $BatchSize) {
        $end = [Math]::Min($offset + $BatchSize - 1, $rawRecords.Count - 1)
        $chunk = $rawRecords[$offset..$end]
        $converted = Convert-RawStructBatch -BatchRecords $chunk
        foreach ($c in @($converted)) { [void]$normalized.Add($c) }
        $doneNorm = [int64]($end + 1)
        $totNorm  = [int64][Math]::Max(1, $rawRecords.Count)
        $pct = [int][Math]::Min(100, [Math]::Round(($doneNorm / [double]$totNorm) * 100))
        $estTxt = Format-EstRemainText -Stopwatch $normSw -Done $doneNorm -Total $totNorm
        Write-Progress -Activity "CHRONO-PULSE $helperVerText (Batch=$BatchSize)" -Status "$pct% ($doneNorm/$($rawRecords.Count)) | $estTxt" -PercentComplete $pct
    }

    Write-Progress -Activity "CHRONO-PULSE $helperVerText (Batch=$BatchSize)" -Completed

    $items = $normalized.ToArray()
    Apply-DuplicateCounts -Items $items
    $items = Sort-ChronoPulseItems -Items $items
    $total = $items.Count

    foreach ($dbgIt in $items) {
        Write-MpLog -Stage "ROW_MAP" -Message "File=$($dbgIt.file_name) | Sync=$($dbgIt.sync_status) | CandC=$($dbgIt.prime_candidate_created) | MbRel=$($dbgIt.mb_first_release_date) | TagS=$($dbgIt.tag_shooting_dt) | TagC=$($dbgIt.tag_create_dt) | ExtC=$($dbgIt.ext_create_dt) | ExtM=$($dbgIt.ext_modify_dt) | FsC=$($dbgIt.fs_created_dt) | FsM=$($dbgIt.fs_modified_dt)" -Level "DEBUG"
    }
    $locked = 0; $partial = 0; $drift = 0
    $badgeItems = 0; $gpsItems = 0; $mismatchItems = 0; $audioItems = 0; $sha256Items = 0
    $mpBadgeCount = 0; $etBadgeCount = 0; $fpBadgeCount = 0; $fmBadgeCount = 0; $itBadgeCount = 0; $mbBadgeCount = 0
    $typeFmtCounts = @{}
    $kindCounts = @{}
    $yearCounts = @{}

    foreach ($it in $items) {
        $tfKind = if ([string]::IsNullOrWhiteSpace($it.kind)) { "file" } else { $it.kind.Trim().ToLowerInvariant() }
        $tfCont = if ([string]::IsNullOrWhiteSpace($it.container)) { "" } else { $it.container.Trim().ToLowerInvariant() }
        $tfLabel = if (-not [string]::IsNullOrWhiteSpace($tfCont) -and (-not (Test-IsNaOrUnknown $tfCont)) -and $tfCont -ne "-") {
            "$tfKind/$tfCont"
        } else {
            $tfKind
        }
        if ($typeFmtCounts.ContainsKey($tfLabel)) {
            $typeFmtCounts[$tfLabel] = [int]$typeFmtCounts[$tfLabel] + 1
        } else {
            $typeFmtCounts[$tfLabel] = 1
        }

        if ($kindCounts.ContainsKey($tfKind))    { $kindCounts[$tfKind]    = [int]$kindCounts[$tfKind]    + 1 } else { $kindCounts[$tfKind]    = 1 }

        $dtRef = if (-not [string]::IsNullOrWhiteSpace($it.prime_candidate_created) -and (-not (Test-IsNaOrUnknown $it.prime_candidate_created))) {
            $it.prime_candidate_created.Trim()
        } elseif (-not [string]::IsNullOrWhiteSpace($it.fs_modified_dt) -and (-not (Test-IsNaOrUnknown $it.fs_modified_dt))) {
            $it.fs_modified_dt.Trim()
        } else { "" }
        $yrKey = if ($dtRef -match "^(\d{4})") { $Matches[1] } else { "n/a" }
        if ($yearCounts.ContainsKey($yrKey)) {
            $yearCounts[$yrKey] = [int]$yearCounts[$yrKey] + 1
        } else {
            $yearCounts[$yrKey] = 1
        }

        switch ($it.sync_status) {
            "LOCKED"  { $locked++ }
            "PARTIAL" { $partial++ }
            default   { $drift++ }
        }
        $hasMm = $false
        $hasAudioB = $false
        $hasMb = (-not [string]::IsNullOrWhiteSpace($it.mb_first_release_date)) -and (-not (Test-IsNaOrUnknown $it.mb_first_release_date))
        foreach ($b in @($it.badges)) {
            if ($null -eq $b) { continue }
            $bUp = ([string]$b.Code).ToUpperInvariant()
            if ($bUp -eq "MISSMATCH" -or $bUp -eq "MISMATCH") { $hasMm = $true }
            if ($bUp -eq "MP" -or $bUp -eq "MEDIAPULSE") { $mpBadgeCount++ }
            if ($bUp -eq "EXIFTOOL") { $etBadgeCount++ }
            if ($bUp -eq "FFPROBE") { $fpBadgeCount++ }
            if ($bUp -eq "FFMPEG") { $fmBadgeCount++ }
            if ($bUp -eq "ITEXTSHARP") { $itBadgeCount++ }
            if ($bUp -eq "MUSICBRAINZ" -or $bUp -eq "MB") { $hasMb = $true }
            if ($bUp -eq "AUDIO") { $hasAudioB = $true }
            if ($bUp -eq "SHA256") { $sha256Items++ }
        }
        if ($hasMb) { $mbBadgeCount++ }
        if ($it.has_gps) { $gpsItems++ }
        if ($hasMm) { $mismatchItems++ }
        if ($hasAudioB -or $tfKind -eq "audio") { $audioItems++ }
        if (@($it.badges).Count -gt 0) { $badgeItems++ }
    }

    if (-not (Test-Path -LiteralPath $OutPath)) {
        New-Item -ItemType Directory -Path $OutPath -Force | Out-Null
    }
    $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $prefix = "c-pulse_${stamp}"
    $modeUpper = $Mode.ToUpperInvariant()
    $jsonPath = Join-Path $OutPath "${prefix}_FULL.json"
    $tsvPath  = Join-Path $OutPath "${prefix}_FULL.tsv"
    $htmlPath = Join-Path $OutPath "${prefix}_${modeUpper}.html"
    if ([string]::IsNullOrWhiteSpace($LogPath)) {
        $resolvedLogPath = Join-Path $OutPath "${prefix}_debug.log"
    }
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)

    $rawHelperJsonContent = if ([string]::IsNullOrWhiteSpace($joined)) { "[]" } else { $joined }
    [System.IO.File]::WriteAllText($jsonPath, $rawHelperJsonContent, $utf8NoBom)

    $showAudioCheckCols = $AudioCheck.IsPresent

    $grpResolvedDate = T "RESOLVED DATE"
    $grpMusicBrainz  = T "MUSICBRAINZ"
    $colReleased     = T "RELEASED"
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
    $colMbRelease   = T "MB Release"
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
    $colAudioArtist   = T "Artist"
    $colAudioAlbum    = T "Album"
    $colAudioTrackNo  = T "Track #"
    $colAudioTitle    = T "Title"
    $colAudioComposer = T "Composer"
    $colAudioLyricist = T "Lyricist"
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

    $audioAddedCols    = 6
    $audioExtraSpans   = $(if ($showAudioCheckCols) { 6 } else { 2 }) + $audioAddedCols
    $audioGroupColspan = $(if ($showAudioCheckCols) { 7 } else { 3 }) + $audioAddedCols

    $topGroupRow = [System.Collections.Generic.List[string]]::new()
    $subColRow   = [System.Collections.Generic.List[string]]::new()

    [void]$topGroupRow.Add((Tsv-Clean $resolvedTarget)); [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colFileName));     [void]$subColRow.Add((Tsv-Clean $colSyncStatus))

    [void]$topGroupRow.Add((Tsv-Clean $grpResolvedDate)); [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colCreated));        [void]$subColRow.Add((Tsv-Clean $colModified))

    [void]$topGroupRow.Add((Tsv-Clean $grpMusicBrainz))
    [void]$subColRow.Add((Tsv-Clean $colReleased))

    [void]$topGroupRow.Add((Tsv-Clean $grpEmbeddedTag)); [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colCaptured));      [void]$subColRow.Add((Tsv-Clean $colCreated))

    [void]$topGroupRow.Add((Tsv-Clean $grpNameParsed)); [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colCreated));      [void]$subColRow.Add((Tsv-Clean $colModified))

    [void]$topGroupRow.Add((Tsv-Clean $grpFileSystem)); [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colCreated));      [void]$subColRow.Add((Tsv-Clean $colModified))

    [void]$topGroupRow.Add((Tsv-Clean $grpGeneral)); for ($i = 0; $i -lt 3; $i++) { [void]$topGroupRow.Add("") }
    [void]$subColRow.Add((Tsv-Clean $colTypeFormat)); [void]$subColRow.Add((Tsv-Clean $colBadges)); [void]$subColRow.Add((Tsv-Clean $colFileSize)); [void]$subColRow.Add((Tsv-Clean $colDuration))

    [void]$topGroupRow.Add((Tsv-Clean $grpVideo)); for ($i = 0; $i -lt 5; $i++) { [void]$topGroupRow.Add("") }
    [void]$subColRow.Add((Tsv-Clean $colResolution)); [void]$subColRow.Add((Tsv-Clean $colFps)); [void]$subColRow.Add((Tsv-Clean $colCodec)); [void]$subColRow.Add((Tsv-Clean $colBitrate)); [void]$subColRow.Add((Tsv-Clean $colColorSpace)); [void]$subColRow.Add((Tsv-Clean $colHdr))

    [void]$topGroupRow.Add((Tsv-Clean $grpAudio))
    for ($i = 0; $i -lt $audioExtraSpans; $i++) { [void]$topGroupRow.Add("") }
    [void]$subColRow.Add((Tsv-Clean $colCodec)); [void]$subColRow.Add((Tsv-Clean $colBitrate)); [void]$subColRow.Add((Tsv-Clean $colSampleRate))
    if ($showAudioCheckCols) {
        [void]$subColRow.Add((Tsv-Clean $colReplayGain)); [void]$subColRow.Add((Tsv-Clean $colMeasuredDb)); [void]$subColRow.Add((Tsv-Clean $colPeakDb)); [void]$subColRow.Add((Tsv-Clean $colGainAdjust))
    }
    [void]$subColRow.Add((Tsv-Clean $colAudioArtist)); [void]$subColRow.Add((Tsv-Clean $colAudioAlbum)); [void]$subColRow.Add((Tsv-Clean $colAudioTrackNo)); [void]$subColRow.Add((Tsv-Clean $colAudioTitle)); [void]$subColRow.Add((Tsv-Clean $colAudioComposer)); [void]$subColRow.Add((Tsv-Clean $colAudioLyricist))

    [void]$topGroupRow.Add((Tsv-Clean $grpStreamCompat)); for ($i = 0; $i -lt 3; $i++) { [void]$topGroupRow.Add("") }
    [void]$subColRow.Add((Tsv-Clean $colProfileTier)); [void]$subColRow.Add((Tsv-Clean $colProgressive)); [void]$subColRow.Add((Tsv-Clean $colCfr)); [void]$subColRow.Add((Tsv-Clean $colAudio48k))

    [void]$topGroupRow.Add((Tsv-Clean $grpSourceTool)); [void]$topGroupRow.Add("")
    [void]$subColRow.Add((Tsv-Clean $colDeviceCam)); [void]$subColRow.Add((Tsv-Clean $colEncoderTool))

    $tsvOut = [System.Collections.Generic.List[string]]::new($total + 2)
    [void]$tsvOut.Add(($topGroupRow.ToArray() -join "`t"))
    [void]$tsvOut.Add(($subColRow.ToArray() -join "`t"))

    foreach ($it in $items) {
        $kindLower       = if ([string]::IsNullOrWhiteSpace($it.kind)) { "file" } else { $it.kind.Trim().ToLowerInvariant() }
        $isImageResOnly  = ($kindLower -eq "image")
        $isNonMediaBlank = ($kindLower -eq "document" -or $kindLower -eq "file")
        $isAudioOnlyRes  = ($kindLower -eq "audio")
        $canShowDuration = ($kindLower -eq "video" -or $kindLower -eq "audio")

        $rowVals = [System.Collections.Generic.List[string]]::new()
        [void]$rowVals.Add((Tsv-Clean $it.file_name))
        [void]$rowVals.Add((Tsv-Clean $it.sync_status))
        [void]$rowVals.Add((Tsv-Clean $it.prime_candidate_created))
        [void]$rowVals.Add((Tsv-Clean $it.prime_candidate_modified))
        [void]$rowVals.Add((Tsv-Clean $it.mb_first_release_date))
        [void]$rowVals.Add((Tsv-Clean $it.tag_shooting_dt))
        [void]$rowVals.Add((Tsv-Clean $it.tag_create_dt))
        [void]$rowVals.Add((Tsv-Clean $it.ext_create_dt))
        [void]$rowVals.Add((Tsv-Clean $it.ext_modify_dt))
        [void]$rowVals.Add((Tsv-Clean $it.fs_created_dt))
        [void]$rowVals.Add((Tsv-Clean $it.fs_modified_dt))

        $k = if ([string]::IsNullOrWhiteSpace($it.kind)) { "unknown" } else { $it.kind.Trim().ToLowerInvariant() }
        $cRaw = if ([string]::IsNullOrWhiteSpace($it.container)) { "" } else { $it.container.Trim().ToLowerInvariant() }
        $typeFmtTxt = if (-not [string]::IsNullOrWhiteSpace($cRaw) -and $cRaw -notin @("n/a", "unknown", "-")) { "$k/$cRaw" } else { $k }

        $bParts = [System.Collections.Generic.List[string]]::new()
        $hiddenBadgeCodesTsv = @("CP", "CHRONO-PULSE", "C-PULSE")
        foreach ($b in @($it.badges)) {
            if ($null -eq $b) { continue }
            $bCode = ([string]$b.Code).Trim()
            if ([string]::IsNullOrWhiteSpace($bCode)) { continue }
            $bUp = $bCode.ToUpperInvariant()
            if ($hiddenBadgeCodesTsv -contains $bUp) { continue }
            $bTip  = ([string]$b.Tooltip).Trim()
            if ($bUp -eq "SHA256") {
                $hashVal = if (-not [string]::IsNullOrWhiteSpace($it.sha256)) { ([string]$it.sha256).Trim() } else { $bTip }
                if (-not [string]::IsNullOrWhiteSpace($hashVal)) { $bParts.Add("SHA256($hashVal)") } else { $bParts.Add($bCode) }
            } elseif (-not [string]::IsNullOrWhiteSpace($bTip) -and $bTip -ine $bCode) {
                $bParts.Add("$bCode ($bTip)")
            } else {
                $bParts.Add($bCode)
            }
        }
        $dupCntTsv = if ($it.PSObject.Properties["dup_count"]) { [int]$it.dup_count } else { 1 }
        if ($dupCntTsv -ge 2) {
            $bParts.Add("dup (x$dupCntTsv)")
        }
        $durTxt = if (-not $canShowDuration) { "" } else { $it.duration }

        [void]$rowVals.Add((Tsv-Clean $typeFmtTxt))
        [void]$rowVals.Add((Tsv-Clean ($bParts -join ", ")))
        [void]$rowVals.Add((Tsv-Clean $it.size_label))
        [void]$rowVals.Add((Tsv-Clean $durTxt))

        if ($isNonMediaBlank) {
            for ($i = 0; $i -lt 6; $i++) { [void]$rowVals.Add("") }
            $aBlankCols = $(if ($showAudioCheckCols) { 7 } else { 3 }) + $audioAddedCols
            for ($i = 0; $i -lt $aBlankCols; $i++) { [void]$rowVals.Add("") }
            for ($i = 0; $i -lt 4; $i++) { [void]$rowVals.Add("") }
        } elseif ($isImageResOnly) {
            [void]$rowVals.Add((Tsv-Clean $it.resolution))
            for ($i = 0; $i -lt 5; $i++) { [void]$rowVals.Add("") }
            $aBlankCols = $(if ($showAudioCheckCols) { 7 } else { 3 }) + $audioAddedCols
            for ($i = 0; $i -lt $aBlankCols; $i++) { [void]$rowVals.Add("") }
            for ($i = 0; $i -lt 4; $i++) { [void]$rowVals.Add("") }



        } elseif ($isAudioOnlyRes) {
            [void]$rowVals.Add((Tsv-Clean $it.resolution))
            for ($i = 0; $i -lt 5; $i++) { [void]$rowVals.Add("") }
            [void]$rowVals.Add((Tsv-Clean $it.a_codec)); [void]$rowVals.Add((Tsv-Clean $it.a_bitrate_kbps)); [void]$rowVals.Add((Tsv-Clean $it.a_sample_rate))
            if ($showAudioCheckCols) {
                [void]$rowVals.Add((Tsv-Clean $it.replay_gain_display)); [void]$rowVals.Add((Tsv-Clean $it.measured_db)); [void]$rowVals.Add((Tsv-Clean $it.peak_db)); [void]$rowVals.Add((Tsv-Clean $it.gain_db))
            }
            [void]$rowVals.Add((Tsv-Clean $it.audio_artist)); [void]$rowVals.Add((Tsv-Clean $it.audio_album)); [void]$rowVals.Add((Tsv-Clean $it.audio_tracknumber)); [void]$rowVals.Add((Tsv-Clean $it.audio_title)); [void]$rowVals.Add((Tsv-Clean $it.audio_composer)); [void]$rowVals.Add((Tsv-Clean $it.audio_lyricist))
            [void]$rowVals.Add((Tsv-Clean $it.yt_ready_mode)); [void]$rowVals.Add((Tsv-Clean $it.yt_progressive)); [void]$rowVals.Add((Tsv-Clean $it.yt_cfr)); [void]$rowVals.Add((Tsv-Clean $it.yt_audio_48k))
        } else {
            [void]$rowVals.Add((Tsv-Clean $it.resolution)); [void]$rowVals.Add((Tsv-Clean $it.fps)); [void]$rowVals.Add((Tsv-Clean $it.v_codec)); [void]$rowVals.Add((Tsv-Clean $it.v_bitrate_kbps)); [void]$rowVals.Add((Tsv-Clean $it.color_space)); [void]$rowVals.Add((Tsv-Clean $it.hdr_mode))
            [void]$rowVals.Add((Tsv-Clean $it.a_codec)); [void]$rowVals.Add((Tsv-Clean $it.a_bitrate_kbps)); [void]$rowVals.Add((Tsv-Clean $it.a_sample_rate))
            if ($showAudioCheckCols) {
                [void]$rowVals.Add((Tsv-Clean $it.replay_gain_display)); [void]$rowVals.Add((Tsv-Clean $it.measured_db)); [void]$rowVals.Add((Tsv-Clean $it.peak_db)); [void]$rowVals.Add((Tsv-Clean $it.gain_db))
            }
            [void]$rowVals.Add((Tsv-Clean $it.audio_artist)); [void]$rowVals.Add((Tsv-Clean $it.audio_album)); [void]$rowVals.Add((Tsv-Clean $it.audio_tracknumber)); [void]$rowVals.Add((Tsv-Clean $it.audio_title)); [void]$rowVals.Add((Tsv-Clean $it.audio_composer)); [void]$rowVals.Add((Tsv-Clean $it.audio_lyricist))
            [void]$rowVals.Add((Tsv-Clean $it.yt_ready_mode)); [void]$rowVals.Add((Tsv-Clean $it.yt_progressive)); [void]$rowVals.Add((Tsv-Clean $it.yt_cfr)); [void]$rowVals.Add((Tsv-Clean $it.yt_audio_48k))
        }
        [void]$rowVals.Add((Tsv-Clean $it.camera_model)); [void]$rowVals.Add((Tsv-Clean $it.edit_software))
        [void]$tsvOut.Add(($rowVals.ToArray() -join "`t"))
    }
    $fullTsvContent = ($tsvOut.ToArray() -join "`r`n")
    [System.IO.File]::WriteAllText($tsvPath, $fullTsvContent, $utf8NoBom)

    if ($ZipDelaySec -gt 0) {
        $zipPath = Join-Path $OutPath "${prefix}_BUNDLE.zip"
        $zipTargets = @($jsonPath, $tsvPath)
        $delaySecSafe = [Math]::Max(0, $ZipDelaySec)

        $zipJob = Start-Job -ArgumentList $zipPath, $zipTargets, $delaySecSafe -ScriptBlock {
            param($TargetZip, $FilesToPack, $DelaySeconds)
            if ($DelaySeconds -gt 0) {
                Start-Sleep -Seconds $DelaySeconds
            }

            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem

            $validFiles = @(
                $FilesToPack | Where-Object {
                    -not [string]::IsNullOrWhiteSpace($_) -and (Test-Path -LiteralPath $_ -PathType Leaf)
                }
            )
            if ($validFiles.Count -eq 0) { return }

            $tmpZip = "$TargetZip.tmp.$([guid]::NewGuid().ToString('N'))"
            try {
                $fs = [System.IO.FileStream]::new($tmpZip, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                try {
                    $zip = [System.IO.Compression.ZipArchive]::new($fs, [System.IO.Compression.ZipArchiveMode]::Create, $false)
                    try {
                        foreach ($f in $validFiles) {
                            $name = [System.IO.Path]::GetFileName($f)
                            $ent = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
                            $srcFs = [System.IO.FileStream]::new($f, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                            try {
                                $dstStream = $ent.Open()
                                try {
                                    $srcFs.CopyTo($dstStream)
                                } finally {
                                    $dstStream.Dispose()
                                }
                            } finally {
                                $srcFs.Dispose()
                            }
                        }
                    } finally {
                        $zip.Dispose()
                    }
                } finally {
                    $fs.Dispose()
                }
                Move-Item -LiteralPath $tmpZip -Destination $TargetZip -Force
            } finally {
                if (Test-Path -LiteralPath $tmpZip) {
                    Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    Write-MpLog -Stage "WRITE_TSV" -Message "Wrote TSV '$tsvPath' ($total rows)" -Level "DEBUG"
    $gsheetCfg = Get-GoogleSheetConfig -BaseDir $ScriptDir
    $gsheetNotConfiguredMsg = T "Please configure cpulse-gsheet.json with a valid webAppUrl to enable GoogleSheet export."
    $gsheetBtnCls = if ($gsheetCfg.Enabled) { "export-link" } else { "export-link is-disabled" }
    $gsheetBtnTip = if ($gsheetCfg.Enabled) { T "Send filtered rows to Google Sheet" } else { $gsheetNotConfiguredMsg }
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
            [string]$MissingUrlText = "",
            [bool]$AlwaysLitOnHelper = $false,
            [string]$ActiveHelperPath = ""
        )
        $foundPath = Find-ExternalToolPath -CandidateNames $CandidateNames -PreferredPath $PreferredPath
        $detected = (-not [string]::IsNullOrWhiteSpace($foundPath))
        $tip = $BaseTip
        if ($detected) {
            $tip = $tip + "`nPath: " + $foundPath
        } elseif (-not [string]::IsNullOrWhiteSpace($MissingUrlText)) {
            $tip = $tip + "`n" + $MissingUrlText
        }
        $isLit = if ($AlwaysLitOnHelper) { (-not [string]::IsNullOrWhiteSpace($ActiveHelperPath)) -or $detected } else { $detected }
        return [PSCustomObject]@{ Tooltip = $tip; Lit = $isLit; Detected = $detected; Path = $foundPath }
    }

    $mpInfo = Build-ToolBadgeInfo -BaseTip "CHRONO-PULSE Go/PS engine" -CandidateNames @("chrono-pulse-helper.exe", "c-pulse-helper.exe", "cpulse-helper.exe") -PreferredPath $helperExe -AlwaysLitOnHelper $true -ActiveHelperPath $helperExe
    $etInfo = Build-ToolBadgeInfo -BaseTip "External tag helper" -CandidateNames @("exiftool.exe", "exiftool") -MissingUrlText "https://exiftool.org/"
    $fpInfo = Build-ToolBadgeInfo -BaseTip "Stream & container probe" -CandidateNames @("ffprobe.exe", "ffprobe") -MissingUrlText "https://www.gyan.dev/ffmpeg/builds/#release-builds"
    $fmInfo = Build-ToolBadgeInfo -BaseTip "Loudness & audio analyzer" -CandidateNames @("ffmpeg.exe", "ffmpeg") -MissingUrlText "https://www.gyan.dev/ffmpeg/builds/#release-builds"
    $itInfo = Build-ToolBadgeInfo -BaseTip "Document inspection library" -CandidateNames @("iTextSharp.dll", "itextsharp.dll") -MissingUrlText "https://www.nuget.org/packages/iTextSharp"

    function New-StatusHelperPill([string]$Label, [string]$BadgeClass, [int]$Count, [object]$ToolInfo) {
        $detectedPath = if ($null -ne $ToolInfo) { [string]$ToolInfo.Path } else { "" }
        $isDetected = (-not [string]::IsNullOrWhiteSpace($detectedPath)) -or ($Count -gt 0)
        $stateCls = if ($isDetected) { " is-lit lit" } else { " zero-disabled is-unlit" }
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

    $recLitClass    = if ($Recursive.IsPresent)  { " is-lit" } else { " is-unlit" }
    $audioLitClass  = if ($AudioCheck.IsPresent) { " is-lit" } else { " is-unlit" }
    $sha256LitClass = if ($Sha256.IsPresent)     { " is-lit" } else { " is-unlit" }
    $mpVerShort = if ($helperVerText -match "(?i)(\d+\.\d+(?:\.\d+)?)\s*\(([^)]+)\)") {
        "CP $($Matches[1]) ($($Matches[2]))"
    } elseif ($helperVerText -match "(?i)ver\.?\s*(.+)$") {
        "CP $($Matches[1].Trim()) ($ScriptRelease)"
    } else {
        "CP $ScriptVersion ($ScriptRelease)"
    }

    $mpStatusPill = New-StatusHelperPill "chrono-pulse" "meta-badge-mp"        $total        $mpInfo
    $fpStatusPill = New-StatusHelperPill "ffProbe"      "meta-badge-recursive" $fpBadgeCount $fpInfo
    $fmStatusPill = New-StatusHelperPill "ffmpeg"       "meta-badge-tolerance" $fmBadgeCount $fmInfo
    $etStatusPill = New-StatusHelperPill "exiftool"     "meta-badge-audio"     $etBadgeCount $etInfo
    $itStatusPill = New-StatusHelperPill "itextsharp"   "meta-badge-batch"     $itBadgeCount $itInfo

    $mbLit = $MusicBrainz.IsPresent -or ($mbBadgeCount -gt 0)
    $mbInfo = [PSCustomObject]@{
        Tooltip  = if ($MusicBrainz.IsPresent) {
            "MusicBrainz release lookup (enabled)`nMatched items: $mbBadgeCount"
        } else {
            "MusicBrainz release lookup (disabled; pass -MusicBrainz)"
        }
        Lit      = $mbLit
        Detected = $mbLit
        Path     = if ($mbLit) { "MusicBrainz API" } else { "" }
    }
    $mbStatusPill = New-StatusHelperPill "musicbrainz" "meta-badge-violet" $mbBadgeCount $mbInfo

    $drawerBodyHtml = "<div class='drawer-meta-line'>Target: <span class='target-inline' title='$(Html-Enc $resolvedTarget)'>$(Html-Enc $resolvedTarget)</span> | $(Html-Enc (T 'Items')): <span id='metaItemsCount'>$totalFormatted</span> | $(Html-Enc (T 'Elapsed')): ${elapsedSecDisplay}s (${perFileSecDisplay}s/file)</div>" +
        "<div class='meta-row3'>" +
        "<span class='meta-mp-group' title='CHRONO-PULSE HELPER'><span class='meta-badge meta-badge-mp is-lit'>$(Html-Enc $mpVerShort)</span></span>" +
        "<span class='meta-badge meta-badge-recursive$recLitClass'>recursive</span>" +
        "<span class='meta-badge meta-badge-audio$audioLitClass'>audio</span>" +
        "<span class='meta-badge meta-badge-sha256$sha256LitClass'>sha256</span>" +
        "<span class='meta-pair'><span class='meta-badge meta-badge-batch is-lit'>batch</span><span class='meta-badge-val'>$BatchSize</span></span>" +
        "<span class='meta-pair'><span class='meta-badge meta-badge-tolerance is-lit'>tolerance</span><span class='meta-badge-val'>$Tolerance</span></span>" +
        "<span class='meta-pair'><span class='meta-badge meta-badge-workers is-lit'>workers</span><span class='meta-badge-val'>$Workers</span></span>" +
        "</div>" +
        "<div class='meta-row4'>" +
            $mpStatusPill + $fpStatusPill + $fmStatusPill + $etStatusPill + $itStatusPill + $mbStatusPill +
        "</div>"

    $kindOptionsSb = [System.Text.StringBuilder]::new()
    [void]$kindOptionsSb.AppendLine("<option value=''>$(Html-Enc (T 'ALL KIND')) ($total)</option>")
    foreach ($kEntry in ($kindCounts.GetEnumerator() | Sort-Object -Property @{ Expression = { [int]$_.Value }; Descending = $true }, @{ Expression = { [string]$_.Key }; Descending = $false })) {
        $kKey = [string]$kEntry.Key
        $kVal = [int]$kEntry.Value
        [void]$kindOptionsSb.AppendLine("<option value='$(Html-Enc $kKey)'>$(Html-Enc $kKey) ($kVal)</option>")
    }
    $kindOptionsHtml = $kindOptionsSb.ToString()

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
    $lblClearFilter  = T "Show all (Clear)"
    $lblMaxFetch     = T "MAX ROWS"
    $lblLimitBoxMsg  = T "Preview limit reached ({LIMIT} rows max for this PC's memory environment). Showing up to {LIMIT} of {TOTAL} items to keep your browser responsive. To inspect or query the complete dataset, please download the TSV or JSON (full) files above."
    $lblActiveFilter = T "Active filter"
    $lblMemWarn      = T "MemWarn"
    $lblStatusBtn    = T "STATUS"
    $lblChartSwBtn   = "CHART-SW"
    $lblTop5Title    = T "TOP 5 RELICS"
    $lblChartTitle   = T "TIMELINE / YEAR CHART"
    $lblSyncMode     = T "Sync"
    $lblDashMode     = T "Dashboard"
    $lblTabTimeline  = T "Time Order"
    $lblTabSummary   = T "Details Summary"
    $lblLaneCand     = T "Candidate"
    $lblLaneTag      = T "Tag"
    $lblLaneName     = T "Filename"
    $lblLaneFs       = T "File System"
    $lblTimeOrderHdr = T "TIME ORDER CONCEPT (NOT TO SCALE)"
    $lblTimeOrderSub = T "SYNC OVERVIEW"
    $lblTrustPrefix  = T "shooting confidence"
    $lblSyncLocked   = T "SYNC LOCKED · Candidate, Tag, Filename & FS aligned"
    $lblSyncPartial  = T "SYNC PARTIAL · Partial difference across sources"
    $lblSyncDrift    = T "SYNC DRIFT · Date mismatch across sources"

    $maxSafeRowsFormatted = $script:MaxSafeRows.ToString("N0")
    $initModeLower = $Mode.ToLowerInvariant()

    $jsI18nMap = @{
        "SHOWN"                 = $lblShown
        "+500"                  = $lblLoadMore
        "ALL"                   = $lblAllLoadedTag
        "LIMIT"                 = $lblLimitTag
        "TOTAL"                 = $lblTotal
        "Show all (Clear)"      = $lblClearFilter
        "Active filter"         = $lblActiveFilter
        "MAX ROWS"              = $lblMaxFetch
        "LIMIT_BOX_MSG"         = $lblLimitBoxMsg
        "LANE_CAND"             = $lblLaneCand
        "LANE_TAG"              = $lblLaneTag
        "LANE_NAME"             = $lblLaneName
        "LANE_FS"               = $lblLaneFs
        "TRUST_PREFIX"          = $lblTrustPrefix
        "SYNC_LOCKED_MSG"       = $lblSyncLocked
        "SYNC_PARTIAL_MSG"      = $lblSyncPartial
        "SYNC_DRIFT_MSG"        = $lblSyncDrift
        "LIMIT_REACHED_TOOLTIP" = (T "LIMIT_REACHED_TOOLTIP")
        "ALL_LOADED_TOOLTIP"    = (T "ALL_LOADED_TOOLTIP")
        "LOAD_MORE_TOOLTIP"     = (T "LOAD_MORE_TOOLTIP")
        "NO_ITEMS"              = (T "No items")
        "NO_FILE_SELECTED"      = (T "No file selected yet.")
        "NO_FILE_PATH"          = (T "No file path available.")
        "SOURCE_PREFIX"         = (T "Source")
        "PREVIEW_UNAVAILABLE"   = (T "Inline preview not available for")
        "SELECT_ROW_FIRST"      = (T "Select a row first.")
        "BRIDGE_DISABLED"       = (T "Local bridge is disabled (run with -Preview).")
        "SELECTED_IN_EXPLORER"  = (T "Selected in Explorer")
        "EXPLORER_SELECT_FAIL"  = (T "Explorer select failed")
        "PREVIEW_CLEARED"       = (T "Preview cleared.")
        "GSHEET_SENDING"        = (T "Sending {COUNT} rows to Google Sheet...")
        "GSHEET_SENT"           = (T "Google Sheet export request sent ({COUNT} rows).")
        "GSHEET_FAILED"         = (T "Google Sheet export failed")
        "APPLY_GENERATED"       = (T "Generated APPLY script ({COUNT} rows).")
        "KIND_PREFIX"           = (T "Kind")
        "FORMAT_PREFIX"         = (T "Format")
        "SIZE_PREFIX"           = (T "Size")
        "DURATION_PREFIX"       = (T "Duration")
        "KV_FILE_NAME"          = $colFileName
        "KV_FULL_PATH"          = (T "Full Path")
        "KV_SYNC_STATUS"        = $colSyncStatus
        "KV_CAND_PAIR"          = (T "Candidate Created / Modified")
        "KV_MB_RELEASE"         = $colMbRelease
        "KV_TAG_SHOOT"          = (T "Tag Shooting")
        "KV_TAG_PAIR"           = (T "Tag Created / Modified")
        "KV_NAME_PAIR"          = (T "File Name Created / Modified")
        "KV_FS_PAIR"            = (T "FS Created / Modified")
        "KV_DEV_TOOL_PAIR"      = (T "Camera Device / Encoder Tool")
        "KV_HASH_PAIR"          = (T "SHA256 / xxHASH")
    } | ConvertTo-Json -Compress

    $jsPrefixLiteral = $prefix | ConvertTo-Json -Compress
    $jsInitModeLiteral = $initModeLower | ConvertTo-Json -Compress
    $jsGsNotCfgMsgLiteral = $gsheetNotConfiguredMsg | ConvertTo-Json -Compress
    $jsRawHelperJsonB64 = [Convert]::ToBase64String($utf8NoBom.GetBytes($rawHelperJsonContent))
    $jsFullTsvB64       = [Convert]::ToBase64String($utf8NoBom.GetBytes($fullTsvContent))
    $docTitleStamp      = Get-Date -Format "yyyy-MM-dd_HHmmss"

    $bridgePort = 0
    $bridgeToken = ""
    $previewEnabled = (-not $NoPreview.IsPresent)

    if ($previewEnabled) {
        $listenerTmp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listenerTmp.Start()
        $bridgePort = ([System.Net.IPEndPoint]$listenerTmp.LocalEndpoint).Port
        $listenerTmp.Stop()

        $bridgeToken = [guid]::NewGuid().ToString("N")
        $bridgeJob = Start-LocalBridgeJob `
            -AllowedRoot $resolvedTarget `
            -Port $bridgePort `
            -Token $bridgeToken `
            -EnablePreview $true
    }

    $previewStageHtml = if ($previewEnabled) {
        @(
            '      <div class="live-preview-status" id="livePreviewStatus">' + (Html-Enc (T "No file selected yet.")) + '</div>'
            '      <div class="live-preview-stage" id="livePreviewStage"></div>'
        ) -join "`r`n"
    } else {
        ""
    }

    if ($previewEnabled) {
        $previewTitle = Html-Enc (T "PREVIEW")
        $previewClear = Html-Enc (T "Clear")
        $previewBoxHtml = @(
            '  <div class="live-preview-box" id="livePreviewBox">'
            '    <div class="live-preview-head">'
            '      <span class="live-preview-title" id="livePreviewTitle">' + $previewTitle + '</span>'
            '      <div class="live-preview-actions">'
            '        <button type="button" class="live-clear-btn" id="liveClearFileBtn" style="display:none;">' + $previewClear + '</button>'
            '      </div>'
            '    </div>'
            '    ' + $previewStageHtml
            '  </div>'
        ) -join "`r`n"
    } else {
        $previewBoxHtml = ""
    }

    $jsEnablePreview = if ($previewEnabled) { "true" } else { "false" }

    $jsHelperMismatchBool = if ($majorMismatch) { "true" } else { "false" }
    $jsHelperMismatchMsg = $mismatchMsg | ConvertTo-Json -Compress
    $jsGsEnabled          = if ($gsheetCfg.Enabled) { "true" } else { "false" }
    $jsGsWebAppUrl        = $gsheetCfg.WebAppUrl | ConvertTo-Json -Compress
    $jsGsSpreadsheetId    = $gsheetCfg.SpreadsheetId | ConvertTo-Json -Compress
    $jsGsChunkSize        = [int]$gsheetCfg.ChunkSize
    $jsTopHeaderRow       = ($topGroupRow.ToArray() -join "`t") | ConvertTo-Json -Compress
    $jsSubHeaderRow       = ($subColRow.ToArray() -join "`t") | ConvertTo-Json -Compress
    $jsMaxSafeRows        = [int]$script:MaxSafeRows
    $jsHoverDelayMs       = [int]$HoverDelayMs
    $jsBridgePort         = [int]$bridgePort
    $jsBridgeTokenLiteral = $bridgeToken | ConvertTo-Json -Compress

    $ageTop5Json = "[]"
    $userBirthYearJson = if ($script:UserCfg -and $script:UserCfg.HasBirthYear) {
        [string][int]$script:UserCfg.BirthYear
    } else {
        "null"
    }

    $templateText = Resolve-HtmlTemplateText -BaseDir $ScriptDir -TargetOutDir $OutPath

    $stageLabelMap = @{
        "pre_birth"     = T "LIFE_STAGE_PRE_BIRTH"
        "newborn"       = T "LIFE_STAGE_NEWBORN"
        "toddler"       = T "LIFE_STAGE_TODDLER"
        "elementary"    = T "LIFE_STAGE_ELEMENTARY"
        "middle_school" = T "LIFE_STAGE_MIDDLE_SCHOOL"
        "college"       = T "LIFE_STAGE_COLLEGE"
    }

    $ageTop5Arr = @(
        $yearCounts.GetEnumerator() |
            Where-Object { $_.Key -match '^\d{4}$' } |
            Sort-Object -Property @{ Expression = { [int]$_.Value }; Descending = $true }, @{ Expression = { [string]$_.Key }; Descending = $false } |
            Select-Object -First 5 |
            ForEach-Object {
                $yr = [int]$_.Key
                $age = if ($script:UserCfg -and $script:UserCfg.HasBirthYear) { $yr - [int]$script:UserCfg.BirthYear } else { $null }
                $stage = if ($null -eq $age) {
                    ""
                } elseif ($age -lt 0) {
                    "pre_birth"
                } elseif ($age -eq 0) {
                    "newborn"
                } elseif ($age -le 5) {
                    "toddler"
                } elseif ($age -le 11) {
                    "elementary"
                } elseif ($age -le 14) {
                    "middle_school"
                } else {
                    "college"
                }

                $stageLabel = if (-not [string]::IsNullOrWhiteSpace($stage) -and $stageLabelMap.ContainsKey($stage)) {
                    $stageLabelMap[$stage]
                } else {
                    ""
                }
                $stageRegex = if (-not [string]::IsNullOrWhiteSpace($stage) -and $script:LangRegexMap.ContainsKey($stage)) {
                    $script:LangRegexMap[$stage]
                } else {
                    ""
                }
                $agePad = if ($null -ne $age) { ([Math]::Max(0, [int]$age)).ToString("00") } else { "" }

                [PSCustomObject]@{
                    key        = [string]$_.Key
                    rel_year   = $yr
                    age_approx = $age
                    age_pad    = $agePad
                    life_stage = $stage
                    label      = $stageLabel
                    regex      = $stageRegex
                    count      = [int]$_.Value
                }
            }
    )

    $ageTop5Json = if ($ageTop5Arr.Count -gt 0) {
        ($ageTop5Arr | ConvertTo-Json -Depth 4 -Compress) -replace '</script>', '<\/script>'
    } else {
        "[]"
    }
    $userBirthYearJson = if ($script:UserCfg -and $script:UserCfg.HasBirthYear) {
        [string][int]$script:UserCfg.BirthYear
    } else {
        "null"
    }

    $audioHdrSb = [System.Text.StringBuilder]::new()
    if ($showAudioCheckCols) {
        [void]$audioHdrSb.AppendLine("      <th class='dash-only'>$(Html-Enc $colReplayGain)</th>")
        [void]$audioHdrSb.AppendLine("      <th class='dash-only'>$(Html-Enc $colMeasuredDb)</th>")
        [void]$audioHdrSb.AppendLine("      <th class='dash-only'>$(Html-Enc $colPeakDb)</th>")
        [void]$audioHdrSb.AppendLine("      <th class='dash-only'>$(Html-Enc $colGainAdjust)</th>")
    }
    $audioCheckHeadersHtml = $audioHdrSb.ToString()

    $rowsSb = [System.Text.StringBuilder]::new([Math]::Max(16384, $total * 1800))
    $syncBadgeCache = @{
        "LOCKED"  = "<span class='badge badge-sync-locked'>LOCKED</span>"
        "PARTIAL" = "<span class='badge badge-sync-partial'>PARTIAL</span>"
        "DRIFT"   = "<span class='badge badge-sync-drift'>DRIFT</span>"
    }




    # 変更後
        $htmlGenSw = [System.Diagnostics.Stopwatch]::StartNew()
        $htmlGenIdx = 0
        $htmlGenStep = [Math]::Max(1, [int][Math]::Floor([Math]::Max(1, $total) / 200))

        foreach ($it in $items) {
            $kindLower       = if ([string]::IsNullOrWhiteSpace($it.kind)) { "file" } else { $it.kind.Trim().ToLowerInvariant() }
            $isImageResOnly  = ($kindLower -eq "image")
            $isNonMediaBlank = ($kindLower -eq "document" -or $kindLower -eq "file")
            $isAudioOnlyRes  = ($kindLower -eq "audio")
            $canShowDuration = ($kindLower -eq "video" -or $kindLower -eq "audio")

            $syncKey = if ($syncBadgeCache.ContainsKey($it.sync_status)) { $it.sync_status } else { "DRIFT" }
            $syncBadgeHtml = $syncBadgeCache[$syncKey]

            $dupCnt = if ($it.PSObject.Properties["dup_count"]) { [int]$it.dup_count } else { 1 }
            $badgesHtml = Format-BadgesCellHtml -Badges $it.badges -DupCount $dupCnt
            $kindCellHtml = Format-KindContainerCell -Kind $it.kind -Container $it.container
            $durHtml = if (-not $canShowDuration) { "<span class='na-val'>-</span>" } else { Format-TextOrNaCell $it.duration }

            $rowCls = "mp-row sync-$($syncKey.ToLowerInvariant()) kind-$kindLower"
            [void]$rowsSb.Append("<tr class='$rowCls' data-seq='$([int]$it.scan_seq)' data-sync='$(Html-Enc $syncKey)' data-kind='$(Html-Enc $kindLower)' data-path='$(Html-Enc $it.full_name)'>")

            # 固定列（File Name / Sync Status）
            [void]$rowsSb.Append("<td class='sticky-col c-fn' title='$(Html-Enc $it.full_name)'>$(Html-Enc $it.file_name)</td>")
            [void]$rowsSb.Append("<td class='sticky-col c-st'>$syncBadgeHtml</td>")

            # RESOLVED DATE (2)
            [void]$rowsSb.Append("<td>$(Format-ResolvedDateCell $it.prime_candidate_created 'dt-res-created' $syncKey $kindLower 'created')</td>")
            [void]$rowsSb.Append("<td>$(Format-ResolvedDateCell $it.prime_candidate_modified 'dt-res-modified' $syncKey $kindLower 'modified')</td>")

            # MUSICBRAINZ (1)
            [void]$rowsSb.Append("<td>$(Format-TextOrNaCell $it.mb_first_release_date)</td>")

            # EMBEDDED TAG (2)
            [void]$rowsSb.Append("<td>$(Format-DateCompareCell $it.tag_shooting_dt $it.prime_candidate_created 'dt-tag-created' $syncKey $kindLower 'created')</td>")
            [void]$rowsSb.Append("<td>$(Format-DateCompareCell $it.tag_create_dt $it.prime_candidate_modified 'dt-tag-modified' $syncKey $kindLower 'modified')</td>")

            # NAME PARSED (2)
            [void]$rowsSb.Append("<td>$(Format-NameParsedCell $it.ext_create_dt $it.prime_candidate_created 'dt-name-created' $syncKey $kindLower 'created')</td>")
            [void]$rowsSb.Append("<td>$(Format-NameParsedCell $it.ext_modify_dt $it.prime_candidate_modified 'dt-name-modified' $syncKey $kindLower 'modified')</td>")

            # FILE SYSTEM (2)
            [void]$rowsSb.Append("<td>$(Format-DateCompareCell $it.fs_created_dt $it.prime_candidate_created 'dt-fs-created' $syncKey $kindLower 'created')</td>")
            [void]$rowsSb.Append("<td>$(Format-DateCompareCell $it.fs_modified_dt $it.prime_candidate_modified 'dt-fs-modified' $syncKey $kindLower 'modified')</td>")

            # GENERAL (4)
            [void]$rowsSb.Append("<td class='dash-only'>$kindCellHtml</td>")
            [void]$rowsSb.Append("<td class='dash-only'>$badgesHtml</td>")
            [void]$rowsSb.Append("<td class='dash-only'>$(Format-TextOrNaCell $it.size_label)</td>")
            [void]$rowsSb.Append("<td class='dash-only'>$durHtml</td>")

            # VIDEO (6) + AUDIO (3 or 7 + 6) + STREAM COMPAT (4)
            if ($isNonMediaBlank) {
                for ($i = 0; $i -lt 6; $i++) { [void]$rowsSb.Append("<td class='dash-only'></td>") }
                $aBlankCols = $(if ($showAudioCheckCols) { 7 } else { 3 }) + $audioAddedCols
                for ($i = 0; $i -lt $aBlankCols; $i++) { [void]$rowsSb.Append("<td class='dash-only'></td>") }
                for ($i = 0; $i -lt 4; $i++) { [void]$rowsSb.Append("<td class='dash-only'></td>") }
            } elseif ($isImageResOnly) {
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-TextOrNaCell $it.resolution)</td>")
                for ($i = 0; $i -lt 5; $i++) { [void]$rowsSb.Append("<td class='dash-only'></td>") }
                $aBlankCols = $(if ($showAudioCheckCols) { 7 } else { 3 }) + $audioAddedCols
                for ($i = 0; $i -lt $aBlankCols; $i++) { [void]$rowsSb.Append("<td class='dash-only'></td>") }
                for ($i = 0; $i -lt 4; $i++) { [void]$rowsSb.Append("<td class='dash-only'></td>") }
            } elseif ($isAudioOnlyRes) {
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-TextOrNaCell $it.resolution)</td>")
                for ($i = 0; $i -lt 5; $i++) { [void]$rowsSb.Append("<td class='dash-only'></td>") }
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioCodecBadge $it.a_codec)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioBitrateCell $it.a_bitrate_kbps)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioSampleRateBadge $it.a_sample_rate)</td>")
                if ($showAudioCheckCols) {
                    [void]$rowsSb.Append("<td class='dash-only'>$(Format-ReplayGainBadge $it.replay_gain_display $it.replay_gain_track $it.replay_gain_album)</td>")
                    [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioDbCell $it.measured_db $it.audio_flag)</td>")
                    [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioDbCell $it.peak_db $it.audio_flag)</td>")
                    [void]$rowsSb.Append("<td class='dash-only'>$(Format-GainAdjustCell $it.gain_db)</td>")
                }
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_artist)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_album)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_tracknumber)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_title)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_composer)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_lyricist)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-YtReadyModeBadge $it.yt_ready_mode $it.codec_tier $it.v_profile $it.v_level $it.v_codec $kindLower $it.v_codec)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-YtBoolCell $it.yt_progressive)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-YtBoolCell $it.yt_cfr)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-YtBoolCell $it.yt_audio_48k)</td>")
            } else {
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-TextOrNaCell $it.resolution)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-TextOrNaCell $it.fps)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-VideoCodecCell $it.v_codec)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-VideoBitrateCell $it.v_bitrate_kbps)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-ColorSpaceBadge $it.color_space)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-HdrModeBadge $it.hdr_mode)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioCodecBadge $it.a_codec)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioBitrateCell $it.a_bitrate_kbps)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioSampleRateBadge $it.a_sample_rate)</td>")
                if ($showAudioCheckCols) {
                    [void]$rowsSb.Append("<td class='dash-only'>$(Format-ReplayGainBadge $it.replay_gain_display $it.replay_gain_track $it.replay_gain_album)</td>")
                    [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioDbCell $it.measured_db $it.audio_flag)</td>")
                    [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioDbCell $it.peak_db $it.audio_flag)</td>")
                    [void]$rowsSb.Append("<td class='dash-only'>$(Format-GainAdjustCell $it.gain_db)</td>")
                }
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_artist)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_album)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_tracknumber)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_title)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_composer)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-AudioTagCell $it.audio_lyricist)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-YtReadyModeBadge $it.yt_ready_mode $it.codec_tier $it.v_profile $it.v_level $it.v_codec)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-YtBoolCell $it.yt_progressive)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-YtBoolCell $it.yt_cfr)</td>")
                [void]$rowsSb.Append("<td class='dash-only'>$(Format-YtBoolCell $it.yt_audio_48k)</td>")
            }

            # SOURCE / TOOLING (2)
            [void]$rowsSb.Append("<td class='dash-only'>$(Format-CameraCell $it.camera_model)</td>")
            [void]$rowsSb.Append("<td class='dash-only'>$(Format-EncoderToolCell $it.edit_software)</td>")

            [void]$rowsSb.Append("</tr>")

            $htmlGenIdx++
            if (($htmlGenIdx % $htmlGenStep -eq 0) -or ($htmlGenIdx -eq $total)) {
                $pctHtml = if ($total -gt 0) { [int][Math]::Min(100, [Math]::Round(($htmlGenIdx / [double]$total) * 100)) } else { 100 }
                $estHtml = Format-EstRemainText -Stopwatch $htmlGenSw -Done ([int64]$htmlGenIdx) -Total ([int64][Math]::Max(1, $total))
                Write-Progress -Activity "CHRONO-PULSE HTML Build" -Status "$pctHtml% ($htmlGenIdx/$total) | $estHtml" -PercentComplete $pctHtml
            }
        }

        Write-Progress -Activity "CHRONO-PULSE HTML Build" -Completed






    $jsLifeStageRegexMap = if ($null -ne $script:LangRegexMap -and $script:LangRegexMap.Count -gt 0) {
        ($script:LangRegexMap | ConvertTo-Json -Compress) -replace '</script>', '<\/script>'
    } else {
        "{}"
    }

    $replacements = [ordered]@{
        "__LANG_CODE__"                 = (Html-Enc $script:ActiveLangCode)
        "__THEME_PREF__"                = (Html-Enc $Theme)
        "__INIT_MODE__"                 = (Html-Enc $initModeLower)
        "__DOC_TITLE_STAMP__"           = $docTitleStamp
        "__SCRIPT_VER_FULL__"           = (Html-Enc "$ScriptVersion ($ScriptRelease)")
        "__EXTERNAL_CSS__"              = $externalCssText
        "__LBL_SYNC_MODE__"             = (Html-Enc $lblSyncMode)
        "__LBL_DASH_MODE__"             = (Html-Enc $lblDashMode)
        "__LBL_STATUS_BTN__"            = (Html-Enc $lblStatusBtn)
        "__TITLE_CHART_SW__"            = (Html-Enc (T "Switch right summary pane between TOP 5 RELICS and TIMELINE CHART"))
        "__LBL_CHART_SW_BTN__"          = (Html-Enc $lblChartSwBtn)
        "__GSHEET_BTN_CLS__"            = (Html-Enc $gsheetBtnCls)
        "__GSHEET_BTN_TIP__"            = (Html-Enc $gsheetBtnTip)
        "__GSHEET_ARIA_DISABLED__"      = ([string](-not $gsheetCfg.Enabled)).ToLowerInvariant()
        "__TITLE_SCRIPT_BTN__"          = (Html-Enc (T "Download APPLY & UNDO scripts (enabled when PARTIAL or DRIFT is selected with >= 1 row)"))
        "__LBL_SCRIPT_BTN__"            = (Html-Enc (T "Script"))
        "__LBL_GUIDE_LINK__"            = (Html-Enc (T "description"))
        "__LBL_MEM_WARN__"              = (Html-Enc $lblMemWarn)
        "__LBL_LIGHT__"                 = (Html-Enc $lblLight)
        "__LBL_DARK__"                  = (Html-Enc $lblDark)
        "__LBL_AUTO__"                  = (Html-Enc $lblAuto)
        "__DRAWER_BODY_HTML__"          = $drawerBodyHtml
        "__TITLE_SHOWN_CARD__"          = (Html-Enc (T "Click to load 500 more rows (initial: 100)"))
        "__LBL_SHOWN__"                 = (Html-Enc $lblShown)
        "__LBL_LOAD_MORE__"             = (Html-Enc $lblLoadMore)
        "__INIT_DISP_FORMATTED__"       = $initDispFormatted
        "__TOTAL_FORMATTED__"           = $totalFormatted
        "__LBL_MAX_FETCH__"             = (Html-Enc $lblMaxFetch)
        "__MAX_SAFE_ROWS_FORMATTED__"   = $maxSafeRowsFormatted
        "__LBL_TOTAL__"                 = (Html-Enc $lblTotal)
        "__LBL_LOCKED__"                = (Html-Enc $lblLocked)
        "__LBL_PARTIAL__"               = (Html-Enc $lblPartial)
        "__LBL_DRIFT__"                 = (Html-Enc $lblDrift)
        "__LBL_TOP5_TITLE__"            = (Html-Enc $lblTop5Title)
        "__LBL_ALL_LOADED_TAG__"        = (Html-Enc $lblAllLoadedTag)
        "__LBL_CHART_TITLE__"           = (Html-Enc $lblChartTitle)
        "__LBL_ALL__"                   = (Html-Enc (T "ALL"))
        "__TOTAL__"                     = [string]$total
        "__LOCKED__"                    = [string]$locked
        "__PARTIAL__"                   = [string]$partial
        "__DRIFT__"                     = [string]$drift
        "__KIND_OPTIONS_HTML__"         = $kindOptionsHtml
        "__MISMATCH_ITEMS__"            = [string]$mismatchItems
        "__GPS_ITEMS__"                 = [string]$gpsItems
        "__AUDIO_ITEMS__"               = [string]$audioItems
        "__LBL_CLEAR_FILTER__"          = (Html-Enc $lblClearFilter)
        "__LBL_ROWS__"                  = (Html-Enc (T "Rows"))
        "__RESOLVED_TARGET__"           = (Html-Enc $resolvedTarget)
        "__GRP_RESOLVED_DATE__"         = (Html-Enc $grpResolvedDate)
        "__GRP_MUSICBRAINZ__"           = (Html-Enc $grpMusicBrainz)
        "__GRP_EMBEDDED_TAG__"          = (Html-Enc $grpEmbeddedTag)
        "__GRP_NAME_PARSED__"           = (Html-Enc $grpNameParsed)
        "__GRP_FILE_SYSTEM__"           = (Html-Enc $grpFileSystem)
        "__GRP_GENERAL__"               = (Html-Enc $grpGeneral)
        "__GRP_VIDEO__"                 = (Html-Enc $grpVideo)
        "__AUDIO_GROUP_COLSPAN__"       = [string]$audioGroupColspan
        "__GRP_AUDIO__"                 = (Html-Enc $grpAudio)
        "__GRP_STREAM_COMPAT__"         = (Html-Enc $grpStreamCompat)
        "__GRP_SOURCE_TOOL__"           = (Html-Enc $grpSourceTool)
        "__COL_FILE_NAME__"             = (Html-Enc $colFileName)
        "__COL_SYNC_STATUS__"           = (Html-Enc $colSyncStatus)
        "__COL_CREATED__"               = (Html-Enc $colCreated)
        "__COL_MODIFIED__"              = (Html-Enc $colModified)
        "__COL_RELEASED__"              = (Html-Enc $colReleased)
        "__COL_CAPTURED__"              = (Html-Enc $colCaptured)
        "__COL_TYPE_FORMAT__"           = (Html-Enc $colTypeFormat)
        "__COL_BADGES__"                = (Html-Enc $colBadges)
        "__COL_FILE_SIZE__"             = (Html-Enc $colFileSize)
        "__COL_DURATION__"              = (Html-Enc $colDuration)
        "__COL_RESOLUTION__"            = (Html-Enc $colResolution)
        "__COL_FPS__"                   = (Html-Enc $colFps)
        "__COL_CODEC__"                 = (Html-Enc $colCodec)
        "__COL_BITRATE__"               = (Html-Enc $colBitrate)
        "__COL_COLOR_SPACE__"           = (Html-Enc $colColorSpace)
        "__COL_HDR__"                   = (Html-Enc $colHdr)
        "__COL_SAMPLE_RATE__"           = (Html-Enc $colSampleRate)
        "__AUDIO_CHECK_HEADERS__"       = $audioCheckHeadersHtml
        "__COL_AUDIO_ARTIST__"          = (Html-Enc $colAudioArtist)
        "__COL_AUDIO_ALBUM__"           = (Html-Enc $colAudioAlbum)
        "__COL_AUDIO_TRACK_NO__"        = (Html-Enc $colAudioTrackNo)
        "__COL_AUDIO_TITLE__"           = (Html-Enc $colAudioTitle)
        "__COL_AUDIO_COMPOSER__"        = (Html-Enc $colAudioComposer)
        "__COL_AUDIO_LYRICIST__"        = (Html-Enc $colAudioLyricist)
        "__COL_PROFILE_TIER__"          = (Html-Enc $colProfileTier)
        "__COL_PROGRESSIVE__"           = (Html-Enc $colProgressive)
        "__COL_CFR__"                   = (Html-Enc $colCfr)
        "__COL_AUDIO_48K__"             = (Html-Enc $colAudio48k)
        "__COL_DEVICE_CAM__"            = (Html-Enc $colDeviceCam)
        "__COL_ENCODER_TOOL__"          = (Html-Enc $colEncoderTool)
        "__ROWS_HTML__"                 = $rowsSb.ToString()
        "__LBL_FILE_INSPECTOR__"        = (Html-Enc (T "FILE INSPECTOR"))
        "__TITLE_PREV_ROW__"            = (Html-Enc (T "Previous matched row"))
        "__TITLE_NEXT_ROW__"            = (Html-Enc (T "Next matched row"))
        "__TITLE_CLOSE__"               = (Html-Enc (T "Close"))
        "__LBL_PINNED__"                = (Html-Enc (T "PINNED"))
        "__PREVIEW_BOX_HTML__"          = $previewBoxHtml
        "__LBL_TAB_TIMELINE__"          = (Html-Enc $lblTabTimeline)
        "__LBL_TAB_SUMMARY__"           = (Html-Enc $lblTabSummary)
        "__LBL_TIME_ORDER_HDR__"        = (Html-Enc $lblTimeOrderHdr)
        "__LBL_SOURCE__"                = (Html-Enc (T "SOURCE"))
        "__JS_MAX_SAFE_ROWS__"          = [string]$jsMaxSafeRows
        "__JS_HOVER_DELAY_MS__"         = [string]$jsHoverDelayMs
        "__JS_PREFIX_LITERAL__"         = $jsPrefixLiteral
        "__JS_INIT_MODE_LITERAL__"      = $jsInitModeLiteral
        "__JS_GS_NOT_CFG_MSG__"         = $jsGsNotCfgMsgLiteral
        "__JS_RAW_HELPER_JSON_B64__"    = $jsRawHelperJsonB64
        "__JS_FULL_TSV_B64__"          = $jsFullTsvB64
        "__JS_I18N_MAP__"               = $jsI18nMap
        "__JS_HELPER_MISMATCH_BOOL__"   = $jsHelperMismatchBool
        "__JS_HELPER_MISMATCH_MSG__"    = $jsHelperMismatchMsg
        "__AGE_TOP5_JSON__"             = $ageTop5Json
        "__USER_BIRTH_YEAR_JSON__"      = $userBirthYearJson
        "__JS_GS_ENABLED__"             = $jsGsEnabled
        "__JS_GS_WEB_APP_URL__"         = $jsGsWebAppUrl
        "__JS_GS_SPREADSHEET_ID__"      = $jsGsSpreadsheetId
        "__JS_GS_CHUNK_SIZE__"          = [string]$jsGsChunkSize
        "__JS_ENABLE_PREVIEW__"         = $jsEnablePreview
        "__JS_BRIDGE_PORT__"            = [string]$jsBridgePort
        "__JS_BRIDGE_TOKEN_LITERAL__"   = $jsBridgeTokenLiteral
        "__JS_TOP_HEADER_ROW__"         = $jsTopHeaderRow
        "__JS_SUB_HEADER_ROW__"         = $jsSubHeaderRow
        "__JS_LIFE_STAGE_REGEX_MAP__" = $jsLifeStageRegexMap
    }

    $htmlFinal = $templateText
    foreach ($kv in $replacements.GetEnumerator()) {
        $htmlFinal = $htmlFinal.Replace([string]$kv.Key, [string]$kv.Value)
    }

    [System.IO.File]::WriteAllText($htmlPath, $htmlFinal, $utf8NoBom)
    Write-MpLog -Stage "WRITE_HTML" -Message "Wrote HTML '$htmlPath' ($total rows)" -Level "DEBUG"

    if ($Open.IsPresent -and (Test-Path -LiteralPath $htmlPath)) {
        Start-Process -FilePath $htmlPath | Out-Null
    }

    if ($previewEnabled -and $null -ne $bridgeJob) {
        Wait-ForBridgeStopEnter -Job $bridgeJob
    }

    Write-MpLog -Stage "DONE" -Message "Completed in $($globalSw.Elapsed.TotalSeconds.ToString('0.00'))s"
} catch {
    Write-MpLog -Stage "ERROR" -Message $_.Exception.Message -Level "ERROR"
    throw
} finally {
    if ($null -ne $zipJob) {
        try { Stop-Job -Job $zipJob -ErrorAction SilentlyContinue } catch {}
        try { Remove-Job -Job $zipJob -Force -ErrorAction SilentlyContinue } catch {}
    }
    if ($null -ne $bridgeJob) {
        try { Stop-Job -Job $bridgeJob -ErrorAction SilentlyContinue } catch {}
        try { Remove-Job -Job $bridgeJob -Force -ErrorAction SilentlyContinue } catch {}
    }
    if ($null -ne $prevConsoleOutEnc) {
        try { [Console]::OutputEncoding = $prevConsoleOutEnc } catch {}
    }
    Flush-MpLog -OutFilePath $resolvedLogPath
}
