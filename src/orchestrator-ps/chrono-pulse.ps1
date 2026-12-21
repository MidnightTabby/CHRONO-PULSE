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
    [switch]$Fast,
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

$ScriptVersion = "1.02.72.0"
$ScriptRelease = "1.02.72.0"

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
$script:LastLogMs = 0L

$ScriptDir = if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    $PSScriptRoot
} else {
    (Get-Location).Path
}

$script:LangDict = @{}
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
            foreach ($prop in $obj.PSObject.Properties) {
                if (-not [string]::IsNullOrWhiteSpace($prop.Name) -and $null -ne $prop.Value) {
                    $dict[$prop.Name] = [string]$prop.Value
                }
            }

            if ($dict.Count -gt 0) {
                $script:LangDict = $dict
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
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"
    $line = "[$ts] [$Level] [$Stage] $Message"
    [void]$script:LogBuffer.Add($line)
    if ($ConsoleLog.IsPresent -or ($TraceLog.IsPresent -and $Level -eq "DEBUG")) {
        Write-Host $line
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
        [switch]$Fast,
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
    if ($Fast.IsPresent) {
        $argsList.Add("--fast")
    }
    if ($AudioCheck.IsPresent -and -not $Fast.IsPresent) {
        $argsList.Add("--audio-check")
    }
    if ($Sha256.IsPresent -and -not $Fast.IsPresent) {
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
    $isInteractiveConsole = $true
    try {
        $isInteractiveConsole = (-not [Console]::IsOutputRedirected)
    } catch {
        $isInteractiveConsole = $false
    }
    $barRendered = $false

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
                Write-Progress -Activity $ActivityLabel -Status "$doneCnt / $totCnt files ($pct%)" -PercentComplete $pct
                if ($isInteractiveConsole -and -not $ConsoleLog.IsPresent) {
                    $barWidth = 28
                    $filled = [int][Math]::Round(($pct / 100.0) * $barWidth)
                    if ($filled -gt $barWidth) { $filled = $barWidth }
                    $empty = $barWidth - $filled
                    $barStr = ("#" * $filled) + ("-" * $empty)
                    [Console]::Write("`r[$barStr] $pct% ($doneCnt/$totCnt)   ")
                    $barRendered = $true
                }
            } else {
                [void]$stderrLines.Add($errLine)
            }
        }

        $proc.WaitForExit()
        $stdoutText = if ($null -ne $stdoutTask) { $stdoutTask.GetAwaiter().GetResult() } else { "" }
        $exitCode = $proc.ExitCode

        if ($barRendered) {
            [Console]::WriteLine("")
        }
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
        if ($barRendered) {
            try { Write-Progress -Activity $ActivityLabel -Completed } catch {}
        }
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

function Get-SyncBadgeClass([string]$SyncUp) {
    switch ($SyncUp) {
        "LOCKED"  { return "badge-sync-locked" }
        "PARTIAL" { return "badge-sync-partial" }
        default   { return "badge-sync-drift" }
    }
}

function Format-ResolvedDateCell([string]$DtStr, [string]$ClsPrefix, [string]$SyncUp, [string]$Kind) {
    if ([string]::IsNullOrWhiteSpace($DtStr) -or (Test-IsNaOrUnknown $DtStr)) {
        return "<span class='na-val'>n/a</span>"
    }
    $syncCls = if ($SyncUp -eq "LOCKED") { "$ClsPrefix-locked" } elseif ($SyncUp -eq "PARTIAL") { "$ClsPrefix-partial" } else { "$ClsPrefix-draft" }
    return "<span class='$ClsPrefix $syncCls'>$(Html-Enc $DtStr.Trim())</span>"
}

function Format-DateCompareCell([string]$DtStr, [string]$RefDtStr, [string]$ClsPrefix, [string]$SyncUp, [string]$Kind) {
    if ([string]::IsNullOrWhiteSpace($DtStr) -or (Test-IsNaOrUnknown $DtStr)) {
        return "<span class='na-val'>n/a</span>"
    }
    $clean = $DtStr.Trim()
    if (-not [string]::IsNullOrWhiteSpace($RefDtStr) -and $clean -eq $RefDtStr.Trim()) {
        $syncCls = if ($SyncUp -eq "LOCKED") { "$ClsPrefix-locked" } elseif ($SyncUp -eq "PARTIAL") { "$ClsPrefix-partial" } else { "$ClsPrefix-draft" }
        return "<span class='$ClsPrefix $syncCls'>$(Html-Enc $clean)</span>"
    }
    return "<span class='dt-cand-italic'>$(Html-Enc $clean)</span>"
}

function Format-NameParsedCell([string]$DtStr, [string]$RefDtStr, [string]$ClsPrefix, [string]$SyncUp, [string]$Kind) {
    return Format-DateCompareCell $DtStr $RefDtStr $ClsPrefix $SyncUp $Kind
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
    $hiddenBadgeCodes = @("CP", "CHRONO-PULSE", "MEDIAPULSE")

    if ($null -ne $Badges -and $Badges.Count -gt 0) {
        foreach ($b in $Badges) {
            if ($null -eq $b) { continue }
            $code = [string]$b.Code
            if ([string]::IsNullOrWhiteSpace($code)) { continue }
            $up = $code.Trim().ToUpperInvariant()
            if ($hiddenBadgeCodes -contains $up) { continue }

            $tip = [string]$b.Tooltip
            $extraCls = if ($up -eq "MISSMATCH" -or $up -eq "MISMATCH") { " badge-mismatch" } elseif ($up -eq "GPS") { " badge-gps" } else { "" }
            [void]$sbB.Append("<span class='badge$extraCls' title='$(Html-Enc $tip)'>$(Html-Enc $code)</span>")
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

function Format-YtReadyModeBadge([string]$Mode, [string]$Tier, [string]$Prof, [string]$Lvl, [string]$Codec) {
    $cleanParts = @(
        @($Mode, $Tier, $Prof, $Lvl) |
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
    return "<span class='cam-detail'>$(Html-Enc $Val.Trim())</span>"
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

        function Get-OptProp([object]$Obj, [string]$PropName) {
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

function Get-GoogleSheetConfig {
    param([string]$BaseDir)
    $cfgPath = Join-Path $BaseDir "mediapulse_gsheet.json"
    $defaultCfg = [PSCustomObject]@{
        Enabled       = $false
        WebAppUrl     = ""
        SpreadsheetId = ""
        ChunkSize     = 1000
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
        return [PSCustomObject]@{
            Enabled       = ($enabled -and (-not [string]::IsNullOrWhiteSpace($url)))
            WebAppUrl     = $url.Trim()
            SpreadsheetId = [string]$obj.spreadsheetId
            ChunkSize     = $chunk
        }
    } catch {
        return $defaultCfg
    }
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
        -Fast:$Fast `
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
    for ($offset = 0; $offset -lt $rawRecords.Count; $offset += $BatchSize) {
        $end = [Math]::Min($offset + $BatchSize - 1, $rawRecords.Count - 1)
        $chunk = $rawRecords[$offset..$end]
        $converted = Convert-RawStructBatch -BatchRecords $chunk
        foreach ($c in @($converted)) { [void]$normalized.Add($c) }
        $pct = [int][Math]::Min(100, [Math]::Round((($end + 1) / [Math]::Max(1, $rawRecords.Count)) * 100))
        Write-Progress -Activity "CHRONO-PULSE $helperVerText (Batch=$BatchSize)" -Status "$($end + 1) / $($rawRecords.Count)" -PercentComplete $pct
    }

    Write-Progress -Activity "CHRONO-PULSE $helperVerText" -Completed

    $items = $normalized.ToArray()
    Apply-DuplicateCounts -Items $items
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

    $zipJob = $null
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
        $kindLower = if ([string]::IsNullOrWhiteSpace($it.kind)) { "file" } else { $it.kind.Trim().ToLowerInvariant() }
        $isNonMediaBlank = ($kindLower -eq "image" -or $kindLower -eq "document" -or $kindLower -eq "file")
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
        $hiddenBadgeCodesTsv = @("CP", "CHRONO-PULSE", "MEDIAPULSE")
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
            $aCols = $(if ($showAudioCheckCols) { 7 } else { 3 }) + $audioAddedCols
            for ($i = 0; $i -lt $aCols; $i++) { [void]$rowVals.Add("") }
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

    Write-MpLog -Stage "WRITE_TSV" -Message "Wrote TSV '$tsvPath' ($total rows)" -Level "DEBUG"
    $gsheetCfg = Get-GoogleSheetConfig -BaseDir $ScriptDir
    $gsheetNotConfiguredMsg = T "Please configure mediapulse_gsheet.json with a valid webAppUrl to enable GoogleSheet export."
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

    $mpInfo = Build-ToolBadgeInfo -BaseTip "CHRONO-PULSE Go/PS engine" -CandidateNames @("mediapulse-helper-v100-01.exe", "mediapulse-helper-v100.exe", "mediapulse.exe") -PreferredPath $helperExe -AlwaysLitOnHelper $true -ActiveHelperPath $helperExe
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
    $fastLitClass   = if ($Fast.IsPresent)       { " is-lit" } else { " is-unlit" }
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
    $fmStatusPill = New-StatusHelperPill "ffmpeg"       "meta-badge-fast"      $fmBadgeCount $fmInfo
    $etStatusPill = New-StatusHelperPill "exiftool"     "meta-badge-audio"     $etBadgeCount $etInfo
    $itStatusPill = New-StatusHelperPill "itextsharp"   "meta-badge-batch"     $itBadgeCount $itInfo
    $mbInfo = Build-ToolBadgeInfo -BaseTip "MusicBrainz release lookup" -CandidateNames @() -AlwaysLitOnHelper $false
    # 1. 集計変数の初期化（$mpBadgeCount などの近く）


    # 2. foreach ($it in $items) ループ内の集計処理に追加
    $hasMb = (-not [string]::IsNullOrWhiteSpace($it.mb_first_release_date)) -and (-not (Test-IsNaOrUnknown $it.mb_first_release_date))
    foreach ($b in @($it.badges)) {
        if ($null -eq $b) { continue }
        $bUp = ([string]$b.Code).ToUpperInvariant()
        if ($bUp -eq "MUSICBRAINZ" -or $bUp -eq "MB") { $hasMb = $true }
        # ...既存の集計処理...
    }
    if ($hasMb) { $mbBadgeCount++ }

    # 3. $mbStatusPill の生成部分を置換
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
        "<span class='meta-badge meta-badge-fast$fastLitClass'>fast</span>" +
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
    $bridgeJob = $null
    $previewEnabled = (-not $NoPreview.IsPresent)
    $jsEnablePreview = if ($previewEnabled) { "true" } else { "false" }

    if ($previewEnabled) {
        $tcpProbe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $tcpProbe.Start()
        $bridgePort = ([System.Net.IPEndPoint]$tcpProbe.LocalEndpoint).Port
        $tcpProbe.Stop()
        $bridgeToken = [guid]::NewGuid().ToString("N")
        $bridgeJob = Start-LocalBridgeJob -AllowedRoot $resolvedTarget -Port $bridgePort -Token $bridgeToken -EnablePreview $true
    }

    $previewStageHtml = if ($previewEnabled) {
@"
      <div class="live-preview-status" id="livePreviewStatus">$(Html-Enc (T "No file selected yet."))</div>
      <div class="live-preview-stage" id="livePreviewStage"></div>
"@
    } else {
        ""
    }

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

    $sb = [System.Text.StringBuilder]::new([Math]::Max(65536, $total * 2400))
    [void]$sb.AppendLine(@"
<!DOCTYPE html>
<html lang="$(Html-Enc $script:ActiveLangCode)" data-theme-pref="$(Html-Enc $Theme)" data-view-mode="$(Html-Enc $initModeLower)" data-chart-mode="relics">
<head>
<meta charset="UTF-8">
<title>CHRONO-PULSE_${docTitleStamp}_Ver$(Html-Enc "$ScriptVersion ($ScriptRelease)").html</title>
<style>
$externalCssText
</style>
</head>
<body>
<div class="top">
  <div class="title-row">
    <h2><span class="brand-title">CHRONO-PULSE</span></h2>
    <div class="mode-switch" id="viewModeSwitch" role="group" aria-label="View mode">
      <button type="button" data-view-mode="sync">$(Html-Enc $lblSyncMode)</button>
      <button type="button" data-view-mode="dashboard">$(Html-Enc $lblDashMode)</button>
    </div>
    <button type="button" class="status-toggle-btn" id="statusDrawerBtn" aria-expanded="false" aria-controls="statusDrawer">$(Html-Enc $lblStatusBtn) ▾</button>
    <button type="button" class="chart-sw-toggle" id="chartSwBtn" aria-pressed="false" title="$(Html-Enc (T 'Switch right summary pane between TOP 5 RELICS and TIMELINE CHART'))">$(Html-Enc $lblChartSwBtn)</button>
    <span class="selected-badge-slot" id="selectedBadgeSlot">
      <span class="badge locked-badge" id="exportedSelectedBadge" style="display:none;"></span>
    </span>
    <span class="export-links">
      <button type="button" class="export-link" id="dlHtmlBtn">html</button>|<button type="button" class="export-link" id="dlTsvBtn">tsv</button>|<button type="button" class="export-link" id="dlJsonBtn">json(full)</button>|<button type="button" class="$(Html-Enc $gsheetBtnCls)" id="dlGsheetBtn" title="$(Html-Enc $gsheetBtnTip)" aria-disabled="$([string](-not $gsheetCfg.Enabled)).ToLowerInvariant()">GoogleSheet</button>
    </span>
    <span class="script-badge-slot">
      <span class="script-badge disabled" id="scriptBadgeBtn" title="$(Html-Enc (T 'Download APPLY & UNDO scripts (enabled when PARTIAL or DRIFT is selected with >= 1 row)'))">$(Html-Enc (T "Script"))</span>
      <a class="script-guide-link is-disabled" id="scriptGuideLink" href="https://github.com/MidnightTabby/MediaDashboard/blob/main/public/How%20to%20Use%20the%20CHRONO-PULSE%20Apply%20Script.md" target="_blank" rel="noopener noreferrer" aria-disabled="true" tabindex="-1">$(Html-Enc (T "description"))</a>
    </span>
  </div>

  <div class="top-center">
    <div class="mem-warn" id="memWarnBanner" role="alert">$(Html-Enc $lblMemWarn)</div>
  </div>

  <div class="theme-btns" id="themeBtns">
    <button type="button" data-t="Light">$(Html-Enc $lblLight)</button>
    <button type="button" data-t="Dark">$(Html-Enc $lblDark)</button>
    <button type="button" data-t="Auto">$(Html-Enc $lblAuto)</button>
  </div>
</div>

<div class="status-drawer-wrap" id="statusDrawer">
  <div class="status-drawer-inner">
    <div class="status-drawer-card">
      $drawerBodyHtml
    </div>
  </div>
</div>

<div class="summary-pane" id="summaryPane">
  <div class="starters-pair">
    <div class="card shown-gauge-card" id="card-SHOWN" role="button" tabindex="0" title="$(Html-Enc (T 'Click to load 500 more rows (initial: 100)'))">
      <div class="k"><span>$(Html-Enc $lblShown)</span><span class="shown-action-pill" id="shownActionPill">$(Html-Enc $lblLoadMore)</span></div>
      <div class="starter-num-row">
        <span class="starter-num-main" id="shownCountVal">$initDispFormatted</span>
        <span class="starter-num-sub" id="shownSubTotal">/ $totalFormatted</span>
      </div>
      <div class="max-fetch-hint">$(Html-Enc $lblMaxFetch): $maxSafeRowsFormatted</div>
    </div>
    <div class="card" id="card-TOTAL">
      <div class="k"><span>$(Html-Enc $lblTotal)</span></div>
      <div class="starter-num-row">
        <span class="starter-num-main" id="totalCountVal">$totalFormatted</span>
      </div>
      <div class="total-breakdown-list">
        <span>$(Html-Enc $lblLocked): $locked</span>
        <span>$(Html-Enc $lblPartial): $partial</span>
        <span>$(Html-Enc $lblDrift): $drift</span>
      </div>
    </div>
  </div>

  <div class="top5-typefmt-panel" id="top5TypeFormatPanel">
    <div id="relicsChartView">
      <div class="top5-typefmt-header"><span>$(Html-Enc $lblTop5Title)</span><span class="chart-query-tag" id="relicsQueryTag">$(Html-Enc $lblAllLoadedTag)</span></div>
      <div class="top5-bar-list" id="relicsBarList"></div>
    </div>
    <div id="timeChartView">
      <div class="top5-typefmt-header"><span>$(Html-Enc $lblChartTitle)</span><span class="chart-query-tag" id="timeQueryTag">$(Html-Enc $lblAllLoadedTag)</span></div>
      <div class="top5-bar-list" id="timeBarList"></div>
    </div>
  </div>
</div>

<div class="query-select-bar" id="querySelectBar">
  <div class="select-cluster">
    <select id="syncSelect" aria-label="Sync status filter">
      <option value="">$(Html-Enc (T "ALL")) SYNC ($total)</option>
      <option value="LOCKED">$(Html-Enc $lblLocked) ($locked)</option>
      <option value="PARTIAL">$(Html-Enc $lblPartial) ($partial)</option>
      <option value="DRIFT">$(Html-Enc $lblDrift) ($drift)</option>
    </select>
    <span class="select-count-pill" id="syncSelectCount">$total</span>
  </div>

  <div class="select-cluster">
    <select id="kindSelect" aria-label="Kind filter">
$kindOptionsHtml    </select>
    <span class="select-count-pill" id="kindSelectCount">$total</span>
  </div>

  <div class="select-cluster">
    <select id="flagSelect" aria-label="Flag badge filter">
      <option value="">$(Html-Enc (T "ALL")) FLAGS ($total)</option>
      <option value="missmatch">MISMATCH ($mismatchItems)</option>
      <option value="gps">GPS ($gpsItems)</option>
      <option value="audio">AUDIO ($audioItems)</option>
    </select>
    <span class="select-count-pill" id="flagSelectCount">$total</span>
  </div>
  <div class="select-cluster">
    <select id="badgeSelect" aria-label="Badge filter">
      <option value="">$(Html-Enc (T "ALL")) BADGES ($total)</option>
    </select>
    <span class="select-count-pill" id="badgeSelectCount">$total</span>
  </div>
  <div class="select-cluster query-search-cluster">
    <input type="search" id="querySearchInput" placeholder="Query (filename / badge / artist / composer)" autocomplete="off" aria-label="Query text search" style="padding:4px 8px;border-radius:6px;border:1px solid var(--border);background:var(--bg);color:var(--text);font-size:11px;min-width:220px;">
  </div>

  <button type="button" class="clear-query-btn" id="clearFilterBtn">$(Html-Enc $lblClearFilter)</button>
</div>

<div class="limit-msg-box" id="limitMsgBox" role="alert">
  <div class="limit-msg-icon">&#9888;</div>
  <div class="limit-msg-body" id="limitMsgText"></div>
</div>

<div class="status-msg-box" id="statusMsgBox" role="status" aria-live="polite">
  <span class="status-spinner" id="statusSpinner"></span>
  <span id="statusMsgText"></span>
</div>

<div class="table-toolbar" id="rowLimitBar">
  <span>$(Html-Enc (T "Rows")):</span>
  <button type="button" class="row-limit-btn" data-row-limit="15">15</button>
  <button type="button" class="row-limit-btn" data-row-limit="50">50</button>
  <button type="button" class="row-limit-btn active" data-row-limit="100">100</button>
</div>

<div class="wrap" id="tblWrap">
<table id="mpTbl">
  <thead>
    <tr class="hdr-top">
      <th class="sticky-col c-fn" title="$(Html-Enc $resolvedTarget)">$(Html-Enc $resolvedTarget)</th>
      <th class="sticky-col c-st"></th>
      <th class="grp-accent-red" colspan="2">$(Html-Enc $grpResolvedDate)</th>
      <th class="grp-accent-red-orange" colspan="1">$(Html-Enc $grpMusicBrainz)</th>
      <th class="grp-accent-orange" colspan="2">$(Html-Enc $grpEmbeddedTag)</th>
      <th class="grp-accent-yellow" colspan="2">$(Html-Enc $grpNameParsed)</th>
      <th class="grp-accent-green" colspan="2">$(Html-Enc $grpFileSystem)</th>
      <th class="grp-accent-blue dash-only" colspan="4">$(Html-Enc $grpGeneral)</th>
      <th class="grp-accent-indigo dash-only" colspan="6">$(Html-Enc $grpVideo)</th>
      <th class="grp-accent-violet dash-only" colspan="$audioGroupColspan">$(Html-Enc $grpAudio)</th>
      <th class="grp-accent-red dash-only" colspan="4">$(Html-Enc $grpStreamCompat)</th>
      <th class="grp-accent-orange dash-only" colspan="2">$(Html-Enc $grpSourceTool)</th>
    </tr>
    <tr class="hdr-sub">
      <th class="sticky-col c-fn">$(Html-Enc $colFileName)</th>
      <th class="sticky-col c-st">$(Html-Enc $colSyncStatus)</th>
      <th>$(Html-Enc $colCreated)</th>
      <th>$(Html-Enc $colModified)</th>
      <th>$(Html-Enc $colReleased)</th>
      <th>$(Html-Enc $colCaptured)</th>
      <th>$(Html-Enc $colCreated)</th>
      <th>$(Html-Enc $colCreated)</th>
      <th>$(Html-Enc $colModified)</th>
      <th>$(Html-Enc $colCreated)</th>
      <th>$(Html-Enc $colModified)</th>
      <th class="dash-only">$(Html-Enc $colTypeFormat)</th>
      <th class="dash-only">$(Html-Enc $colBadges)</th>
      <th class="dash-only">$(Html-Enc $colFileSize)</th>
      <th class="dash-only">$(Html-Enc $colDuration)</th>
      <th class="dash-only">$(Html-Enc $colResolution)</th>
      <th class="dash-only">$(Html-Enc $colFps)</th>
      <th class="dash-only">$(Html-Enc $colCodec)</th>
      <th class="dash-only">$(Html-Enc $colBitrate)</th>
      <th class="dash-only">$(Html-Enc $colColorSpace)</th>
      <th class="dash-only">$(Html-Enc $colHdr)</th>
      <th class="dash-only">$(Html-Enc $colCodec)</th>
      <th class="dash-only">$(Html-Enc $colBitrate)</th>
      <th class="dash-only">$(Html-Enc $colSampleRate)</th>
"@)
    if ($showAudioCheckCols) {
        [void]$sb.AppendLine(@"
      <th class="dash-only">$(Html-Enc $colReplayGain)</th>
      <th class="dash-only">$(Html-Enc $colMeasuredDb)</th>
      <th class="dash-only">$(Html-Enc $colPeakDb)</th>
      <th class="dash-only">$(Html-Enc $colGainAdjust)</th>
"@)
    }
    [void]$sb.AppendLine(@"
      <th class="dash-only">$(Html-Enc $colAudioArtist)</th>
      <th class="dash-only">$(Html-Enc $colAudioAlbum)</th>
      <th class="dash-only">$(Html-Enc $colAudioTrackNo)</th>
      <th class="dash-only">$(Html-Enc $colAudioTitle)</th>
      <th class="dash-only">$(Html-Enc $colAudioComposer)</th>
      <th class="dash-only">$(Html-Enc $colAudioLyricist)</th>
      <th class="dash-only">$(Html-Enc $colProfileTier)</th>
      <th class="dash-only">$(Html-Enc $colProgressive)</th>
      <th class="dash-only">$(Html-Enc $colCfr)</th>
      <th class="dash-only">$(Html-Enc $colAudio48k)</th>
      <th class="dash-only">$(Html-Enc $colDeviceCam)</th>
      <th class="dash-only">$(Html-Enc $colEncoderTool)</th>
    </tr>
  </thead>
  <tbody>
"@)

    $syncBadgeCache = @{
        "LOCKED"  = "<span class='badge badge-sync-locked'>LOCKED</span>"
        "PARTIAL" = "<span class='badge badge-sync-partial'>PARTIAL</span>"
        "DRIFT"   = "<span class='badge badge-sync-drift'>DRIFT</span>"
    }

    foreach ($it in $items) {
        $kindLower = if ([string]::IsNullOrWhiteSpace($it.kind)) { "file" } else { $it.kind.Trim().ToLowerInvariant() }
        $isNonMediaBlank = ($kindLower -eq "image" -or $kindLower -eq "document" -or $kindLower -eq "file")
        $isAudioOnlyRes  = ($kindLower -eq "audio")
        $canShowDuration = ($kindLower -eq "video" -or $kindLower -eq "audio")

        $syncUp = $it.sync_status.ToUpperInvariant()
        $syncBadge = if ($syncBadgeCache.ContainsKey($syncUp)) { $syncBadgeCache[$syncUp] } else { "<span class='badge $(Get-SyncBadgeClass $syncUp)'>$(Html-Enc $syncUp)</span>" }

        $pCreateHtml = Format-ResolvedDateCell $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $pModHtml    = Format-ResolvedDateCell $it.prime_candidate_modified "dt-match-modified" $syncUp "modified"
        $mbRelHtml   = Format-ResolvedDateCell $it.mb_first_release_date "dt-match-created" $syncUp "created"
        $tShootHtml  = Format-DateCompareCell $it.tag_shooting_dt $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $tCreateHtml = Format-DateCompareCell $it.tag_create_dt   $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $eCreateHtml = Format-NameParsedCell  $it.ext_create_dt   $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $fCreateHtml = Format-DateCompareCell $it.fs_created_dt   $it.prime_candidate_created  "dt-match-created"  $syncUp "created"
        $eModHtml    = Format-NameParsedCell  $it.ext_modify_dt   $it.prime_candidate_modified "dt-match-modified" $syncUp "modified"
        $fModHtml    = Format-DateCompareCell $it.fs_modified_dt  $it.prime_candidate_modified "dt-match-modified" $syncUp "modified"


        $badgesArr = $it.badges
        $dataBadges = ""
        if ($null -ne $badgesArr -and $badgesArr.Count -gt 0) {
            $badgeSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $hiddenBadgeSet = @("cp", "chrono-pulse", "mediapulse")
            foreach ($b in $badgesArr) {
                if ($null -eq $b) { continue }
                $codeNorm = ([string]$b.Code).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($codeNorm)) { continue }
                if ($hiddenBadgeSet -contains $codeNorm) { continue }
                [void]$badgeSet.Add($codeNorm)
            }
            $dataBadges = (($badgeSet | Sort-Object) -join ",")
        }
        $gpsAttr = if ($it.has_gps) { "1" } else { "0" }

        $kForRelic = if ([string]::IsNullOrWhiteSpace($it.kind)) { "file" } else { $it.kind.Trim().ToLowerInvariant() }
        $cForRelic = if ([string]::IsNullOrWhiteSpace($it.container)) { "" } else { $it.container.Trim().ToLowerInvariant() }
        $relicLabel = if (-not [string]::IsNullOrWhiteSpace($cForRelic) -and (-not (Test-IsNaOrUnknown $cForRelic)) -and $cForRelic -ne "-") {
            "$kForRelic/$cForRelic"
        } else {
            $kForRelic
        }

        $dur = $it.duration
        $fnEnc = Html-Enc $it.file_name
        $fullEnc = Html-Enc $it.full_name

        [void]$sb.Append("<tr data-sync='").Append($syncUp).Append("' data-kind='").Append($kindLower).Append("' data-relic='").Append((Html-Enc $relicLabel)).Append("' data-badges='").Append((Html-Enc $dataBadges)).Append("' data-gps='").Append($gpsAttr).Append("' data-fullpath='").Append($fullEnc).Append("' data-sha256='").Append((Html-Enc $it.sha256)).AppendLine("'>")
        [void]$sb.Append("<td class='sticky-col c-fn' title='").Append($fullEnc).Append("'>").Append($fnEnc).AppendLine("</td>")
        [void]$sb.Append("<td class='sticky-col c-st'>").Append($syncBadge).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($pCreateHtml).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($pModHtml).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($mbRelHtml).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($tShootHtml).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($tCreateHtml).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($eCreateHtml).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($eModHtml).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($fCreateHtml).AppendLine("</td>")
        [void]$sb.Append("<td>").Append($fModHtml).AppendLine("</td>")

        $durCellHtml = if (-not $canShowDuration) { "" } elseif ([string]::IsNullOrWhiteSpace($dur) -or (Test-IsNaOrUnknown $dur) -or $dur.Trim() -eq "-") { "<span class='na-val'>n/a</span>" } else { Html-Enc $dur.Trim() }

        $dupCntHtml = if ($it.PSObject.Properties["dup_count"]) { [int]$it.dup_count } else { 1 }
        [void]$sb.Append("<td class='dash-only'>").Append((Format-KindContainerCell $it.kind $it.container)).AppendLine("</td>")
        [void]$sb.Append("<td class='dash-only'>").Append((Format-BadgesCellHtml $badgesArr $dupCntHtml)).AppendLine("</td>")
        [void]$sb.Append("<td class='dash-only'>").Append((Format-TextOrNaCell $it.size_label)).AppendLine("</td>")
        [void]$sb.Append("<td class='dash-only'>").Append($durCellHtml).AppendLine("</td>")

        if ($isNonMediaBlank) {
            for ($i = 0; $i -lt 6; $i++) { [void]$sb.AppendLine("<td class='dash-only'></td>") }
            for ($i = 0; $i -lt 3; $i++) { [void]$sb.AppendLine("<td class='dash-only'></td>") }
            if ($showAudioCheckCols) {
                for ($i = 0; $i -lt 4; $i++) { [void]$sb.AppendLine("<td class='dash-only'></td>") }
            }
            for ($i = 0; $i -lt 6; $i++) { [void]$sb.AppendLine("<td class='dash-only'></td>") }
            for ($i = 0; $i -lt 4; $i++) { [void]$sb.AppendLine("<td class='dash-only'></td>") }
        } elseif ($isAudioOnlyRes) {
            [void]$sb.Append("<td class='dash-only'>").Append((Format-TextOrNaCell $it.resolution)).AppendLine("</td>")
            for ($i = 0; $i -lt 5; $i++) { [void]$sb.AppendLine("<td class='dash-only'></td>") }
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioCodecBadge $it.a_codec)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioBitrateCell $it.a_bitrate_kbps)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioSampleRateBadge $it.a_sample_rate)).AppendLine("</td>")
            if ($showAudioCheckCols) {
                [void]$sb.Append("<td class='dash-only'>").Append((Format-ReplayGainBadge $it.replay_gain_display $it.replay_gain_track $it.replay_gain_album)).AppendLine("</td>")
                [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioDbCell $it.measured_db $it.audio_flag)).AppendLine("</td>")
                [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioDbCell $it.peak_db $it.audio_flag)).AppendLine("</td>")
                [void]$sb.Append("<td class='dash-only'>").Append((Format-GainAdjustCell $it.gain_db)).AppendLine("</td>")
            }
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_artist)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_album)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_tracknumber)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_title)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_composer)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_lyricist)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-YtReadyModeBadge $it.yt_ready_mode $it.codec_tier $it.v_profile $it.v_level $it.v_codec)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-YtBoolCell $it.yt_progressive)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-YtBoolCell $it.yt_cfr)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-YtBoolCell $it.yt_audio_48k)).AppendLine("</td>")
        } else {
            [void]$sb.Append("<td class='dash-only'>").Append((Format-TextOrNaCell $it.resolution)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-TextOrNaCell $it.fps)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-VideoCodecCell $it.v_codec)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-VideoBitrateCell $it.v_bitrate_kbps)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-ColorSpaceBadge $it.color_space)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-HdrModeBadge $it.hdr_mode)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioCodecBadge $it.a_codec)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioBitrateCell $it.a_bitrate_kbps)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioSampleRateBadge $it.a_sample_rate)).AppendLine("</td>")
            if ($showAudioCheckCols) {
                [void]$sb.Append("<td class='dash-only'>").Append((Format-ReplayGainBadge $it.replay_gain_display $it.replay_gain_track $it.replay_gain_album)).AppendLine("</td>")
                [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioDbCell $it.measured_db $it.audio_flag)).AppendLine("</td>")
                [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioDbCell $it.peak_db $it.audio_flag)).AppendLine("</td>")
                [void]$sb.Append("<td class='dash-only'>").Append((Format-GainAdjustCell $it.gain_db)).AppendLine("</td>")
            }
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_artist)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_album)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_tracknumber)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_title)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_composer)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-AudioTagCell $it.audio_lyricist)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-YtReadyModeBadge $it.yt_ready_mode $it.codec_tier $it.v_profile $it.v_level $it.v_codec)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-YtBoolCell $it.yt_progressive)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-YtBoolCell $it.yt_cfr)).AppendLine("</td>")
            [void]$sb.Append("<td class='dash-only'>").Append((Format-YtBoolCell $it.yt_audio_48k)).AppendLine("</td>")
        }

        [void]$sb.Append("<td class='dash-only'>").Append((Format-CameraCell $it.camera_model)).AppendLine("</td>")
        [void]$sb.Append("<td class='dash-only'>").Append((Format-EncoderToolCell $it.edit_software)).AppendLine("</td>")
        [void]$sb.AppendLine("</tr>")
    }

    [void]$sb.AppendLine(@"
        </tbody>
      </table>
    </div>
<div class="side-inspector-backdrop" id="sideInspectorBackdrop"></div>
<aside class="side-inspector-drawer" id="sideInspector" aria-label="File inspector">
  <div class="demo-insp-top">
    <div class="demo-insp-left">
      <span class="demo-status-pill is-locked" id="demoStatusPill">LOCKED</span>
      <div class="detail-inspector-title" id="detailTitle">$(Html-Enc (T "FILE INSPECTOR"))</div>
    </div>
    <div class="demo-nav-group">
      <button type="button" class="demo-nav-btn" id="detailPrevBtn" title="$(Html-Enc (T 'Previous matched row'))">‹</button>
      <button type="button" class="demo-nav-btn" id="detailNextBtn" title="$(Html-Enc (T 'Next matched row'))">›</button>
      <button type="button" class="demo-nav-btn" id="detailCloseBtn" title="$(Html-Enc (T 'Close'))">✕</button>
    </div>
  </div>

  <div class="demo-fullpath-line" id="detailFullPath"></div>
  <span class="detail-pin-tag" id="detailPinTag" style="display:none;">$(Html-Enc (T "PINNED"))</span>
"@)

    if ($previewEnabled) {
        [void]$sb.AppendLine(@"
  <div class="live-preview-box" id="livePreviewBox">
    <div class="live-preview-head">
      <span class="live-preview-title" id="livePreviewTitle">$(Html-Enc (T "PREVIEW"))</span>
      <div class="live-preview-actions">
        <button type="button" class="live-clear-btn" id="liveClearFileBtn" style="display:none;">$(Html-Enc (T "Clear"))</button>
      </div>
    </div>
$previewStageHtml
  </div>
"@)
    }

[void]$sb.AppendLine(@"
<div class="demo-tab-bar" role="tablist" aria-label="Inspector tab">
    <button type="button" class="demo-tab-btn active" id="tabTimeOrderBtn" role="tab" aria-selected="true" data-insp-tab="timeline">$(Html-Enc $lblTabTimeline)</button>
    <button type="button" class="demo-tab-btn" id="tabSummaryBtn" role="tab" aria-selected="false" data-insp-tab="summary">$(Html-Enc $lblTabSummary)</button>
  </div>

  <div id="inspTabTimeline" class="time-order-box">
    <div class="time-order-head">
      <div>
        <div class="time-order-title">$(Html-Enc $lblTimeOrderHdr)</div>
        <div class="time-order-sub" id="timeOrderSyncHint"></div>
      </div>
      <div class="duration-external-pill" id="durationExternalPill">
        <span>$(Html-Enc $colDuration)</span>
        <strong id="externalDurationVal">n/a</strong>
      </div>
      <div class="trust-badge-pill is-low" id="trustBadgePill"></div>
    </div>
    <div class="dual-axis-header">
      <span>$(Html-Enc (T "SOURCE"))</span>
      <div class="dual-pane-hdr"><span>← $(Html-Enc $colCreated)</span><span>IN</span></div>
      <div class="dual-pane-hdr"><span>$(Html-Enc $colModified)</span><span>OUT →</span></div>
    </div>
    <div id="relTimelineLanes"></div>
  </div>

  <div id="inspTabSummary" style="display:none;">
    <div class="demo-chip-row" id="demoSummaryChips"></div>
    <div class="detail-list" id="detailGrid"></div>
  </div>
</aside>
<div class="endpoint-tip" id="endpointTooltip" role="tooltip"></div>

<script>
(function () {
  var MAX_SAFE_ROWS = $jsMaxSafeRows;
  var HOVER_DELAY_MS = $jsHoverDelayMs;
  var OUT_PREFIX = $jsPrefixLiteral;
  var INIT_MODE = $jsInitModeLiteral;
  var GSHEET_NOT_CONFIGURED_MSG = $jsGsNotCfgMsgLiteral;
  var RAW_HELPER_JSON_B64 = "$jsRawHelperJsonB64";
  var FULL_TSV_B64 = "$jsFullTsvB64";
  var I18N = $jsI18nMap;
  var HELPER_PS1_MAJOR_MISMATCH = $jsHelperMismatchBool;
  var HELPER_MISMATCH_MSG = $jsHelperMismatchMsg;
  var AGE_TOP5_DATA = __AGE_TOP5_JSON__;
  var USER_BIRTH_YEAR_DATA = __USER_BIRTH_YEAR_JSON__;
  var GSHEET_CFG = {
    enabled: $jsGsEnabled,
    webAppUrl: $jsGsWebAppUrl,
    spreadsheetId: $jsGsSpreadsheetId,
    chunkSize: $jsGsChunkSize
  };
  var BRIDGE_CFG = {
    enabled: $jsEnablePreview,
    port: $jsBridgePort,
    token: $jsBridgeTokenLiteral
  };
  var TOP_HDR_ROW = $jsTopHeaderRow;
  var SUB_HDR_ROW = $jsSubHeaderRow;

  var YEAR_COUNTS = {};
  var RELIC_COUNTS_ALL = {};
  var RELIC_COUNTS_SHOWN = {};
  var TOTAL_ROWS_COUNT = 0;
  var INITIAL_SHOWN_LIMIT = 100;
  var FETCH_STEP = 500;
  var currentShownLimit = INITIAL_SHOWN_LIMIT;
  var activeRowLimit = 100;
  var allRowEntries = [];
  var filteredRowEntries = [];
  var selectedRowIndex = -1;
  var pinnedRowIndex = -1;
  var hoverTimer = null;
  var isDraggingScrollbar = false;
  var scriptLocked = false;
  var statusBannerTimer = null;
  var activeInspectorTab = "timeline";

  var html = document.documentElement;
  var wrap = document.getElementById("tblWrap");
  var tbody = document.querySelector("#mpTbl tbody");
  var sideInspector = document.getElementById("sideInspector");
  var sideBackdrop = document.getElementById("sideInspectorBackdrop");
  var endpointTooltip = document.getElementById("endpointTooltip");
  var livePreviewBox = document.getElementById("livePreviewBox");
  var livePreviewTitle = document.getElementById("livePreviewTitle");
  var liveClearFileBtn = document.getElementById("liveClearFileBtn");
  var livePreviewStatus = document.getElementById("livePreviewStatus");
  var livePreviewStage = document.getElementById("livePreviewStage");

  function t(k) { return (I18N && Object.prototype.hasOwnProperty.call(I18N, k)) ? I18N[k] : k; }
  function escHtml(s) {
    return String(s == null ? "" : s)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function decodeBase64Utf8(b64) {
    var bin = atob(b64);
    var bytes = new Uint8Array(bin.length);
    for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    return new TextDecoder("utf-8").decode(bytes);
  }

  var RAW_HELPER_JSON_TEXT = decodeBase64Utf8(RAW_HELPER_JSON_B64);
  var FULL_TSV_TEXT = decodeBase64Utf8(FULL_TSV_B64);

  var THEME_STORAGE_KEY = "chrono_pulse_theme_pref";

  function getSystemDark() {
    return !!(window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches);
  }

  function readSavedThemePref() {
    try {
      var saved = window.localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === "Light" || saved === "Dark" || saved === "Auto") return saved;
    } catch (e) {}
    return null;
  }

  function saveThemePref(pref) {
    try {
      window.localStorage.setItem(THEME_STORAGE_KEY, pref);
    } catch (e) {}
  }

  function applyTheme(pref) {
    var normalized = (pref === "Dark" || pref === "Light" || pref === "Auto") ? pref : "Auto";
    var dark = (normalized === "Dark") ? true : (normalized === "Light") ? false : getSystemDark();

    html.setAttribute("data-theme", dark ? "dark" : "light");
    html.setAttribute("data-theme-pref", normalized);
    saveThemePref(normalized);

    var btns = document.querySelectorAll("#themeBtns button[data-t]");
    for (var i = 0; i < btns.length; i++) {
      var isActive = btns[i].getAttribute("data-t") === normalized;
      btns[i].classList.toggle("active", isActive);
      btns[i].setAttribute("aria-pressed", isActive ? "true" : "false");
    }
    syncStickyOffsets();
  }

  var themeBtnsEl = document.getElementById("themeBtns");
  if (themeBtnsEl) {
    themeBtnsEl.addEventListener("click", function (ev) {
      var b = ev.target.closest("button[data-t]");
      if (!b) return;
      ev.preventDefault();
      applyTheme(b.getAttribute("data-t"));
    });
  }

  if (window.matchMedia) {
    var darkMq = window.matchMedia("(prefers-color-scheme: dark)");
    var onSystemThemeChange = function () {
      if ((html.getAttribute("data-theme-pref") || "Auto") === "Auto") {
        applyTheme("Auto");
      }
    };
    if (typeof darkMq.addEventListener === "function") {
      darkMq.addEventListener("change", onSystemThemeChange);
    } else if (typeof darkMq.addListener === "function") {
      darkMq.addListener(onSystemThemeChange);
    }
  }

  applyTheme(readSavedThemePref() || html.getAttribute("data-theme-pref") || "Auto");

  function applyViewMode(mode) {
    var m = (String(mode || "").toLowerCase() === "sync") ? "sync" : "dashboard";
    html.setAttribute("data-view-mode", m);
    var btns = document.querySelectorAll("#viewModeSwitch button[data-view-mode]");
    for (var i = 0; i < btns.length; i++) {
      btns[i].classList.toggle("active", btns[i].getAttribute("data-view-mode") === m);
    }
    syncStickyOffsets();
  }
  document.getElementById("viewModeSwitch").addEventListener("click", function (ev) {
    var b = ev.target.closest("button[data-view-mode]");
    if (b) applyViewMode(b.getAttribute("data-view-mode"));
  });
  applyViewMode(INIT_MODE);

  var statusDrawerBtn = document.getElementById("statusDrawerBtn");
  var statusDrawer = document.getElementById("statusDrawer");
  statusDrawerBtn.addEventListener("click", function () {
    var isOpen = statusDrawer.classList.toggle("is-open");
    statusDrawerBtn.classList.toggle("is-open", isOpen);
    statusDrawerBtn.setAttribute("aria-expanded", isOpen ? "true" : "false");
  });

  var chartSwBtn = document.getElementById("chartSwBtn");
  function applyChartMode(mode) {
    var m = (mode === "chart") ? "chart" : "relics";
    html.setAttribute("data-chart-mode", m);
    chartSwBtn.classList.toggle("is-chart-active", m === "chart");
    chartSwBtn.setAttribute("aria-pressed", m === "chart" ? "true" : "false");
    renderChartPanels();
  }
  chartSwBtn.addEventListener("click", function () {
    var cur = html.getAttribute("data-chart-mode") || "relics";
    applyChartMode(cur === "relics" ? "chart" : "relics");
  });

  function showStatusBanner(msg, state, autoHideMs) {
    var box = document.getElementById("statusMsgBox");
    var txt = document.getElementById("statusMsgText");
    if (!box || !txt) return;
    if (statusBannerTimer) { clearTimeout(statusBannerTimer); statusBannerTimer = null; }
    box.classList.remove("is-success", "is-error");
    if (state === "success") box.classList.add("is-success");
    else if (state === "error") box.classList.add("is-error");
    txt.textContent = msg;
    box.classList.add("show");
    if (autoHideMs && autoHideMs > 0) {
      statusBannerTimer = setTimeout(function () {
        box.classList.remove("show", "is-success", "is-error");
      }, autoHideMs);
    }
  }

  function syncStickyOffsets() {
    var fnTh = document.querySelector("thead tr.hdr-sub th.c-fn");
    var stThs = document.querySelectorAll("th.c-st, td.c-st");
    if (fnTh) {
      var w = Math.round(fnTh.getBoundingClientRect().width);
      if (w > 40) {
        html.style.setProperty("--sticky-fn-w", w + "px");
        for (var i = 0; i < stThs.length; i++) {
          stThs[i].style.left = w + "px";
        }
      }
    }
  }

  function parseDtMs(val) {
    if (!val) return NaN;
    var s = String(val).trim();
    if (!s || /^(n\/a|na|none|null|unknown|und|-)$/i.test(s)) return NaN;
    var m = s.match(/^(\d{4})[-\/:](\d{1,2})[-\/:](\d{1,2})(?:[T\s]+(\d{1,2}):(\d{1,2})(?::(\d{1,2}(?:\.\d+)?))?)?/);
    if (m) {
      var yr = parseInt(m[1], 10);
      var mo = parseInt(m[2], 10) - 1;
      var dy = parseInt(m[3], 10);
      var hr = m[4] ? parseInt(m[4], 10) : 0;
      var mi = m[5] ? parseInt(m[5], 10) : 0;
      var sc = m[6] ? parseFloat(m[6]) : 0;
      var ms = Math.round((sc - Math.floor(sc)) * 1000);
      var d = new Date(yr, mo, dy, hr, mi, Math.floor(sc), ms);
      if (!isNaN(d.getTime())) return d.getTime();
    }
    var p = Date.parse(s);
    return isNaN(p) ? NaN : p;
  }

  function normalizeText(v) {
    if (v == null) return "";
    var s = String(v).trim();
    if (!s || /^(n\/a|na|none|null|unknown|und|-)$/i.test(s)) return "";
    return s;
  }

  function getStrPath(obj, keys) {
    if (!obj || !keys) return "";
    var cur = obj;
    for (var i = 0; i < keys.length; i++) {
      if (cur == null) return "";
      cur = cur[keys[i]];
    }
    if (cur == null) return "";
    if (typeof cur === "object" && cur.text != null) return normalizeText(cur.text);
    return normalizeText(cur);
  }

  function pickFirstNonEmpty(candidates) {
    for (var i = 0; i < candidates.length; i++) {
      var v = normalizeText(candidates[i]);
      if (v) return v;
    }
    return "";
  }

  function parseFilenameDateText(rawName) {
    var name = String(rawName || "").replace(/\.[^.]+$/, "");
    var m = name.match(/(?:^|[^0-9])(20\d{2}|19\d{2})[-_]?([01]\d)[-_. ]?([0-3]\d)(?:[T_\- ]?([0-2]\d)[:_.-]?([0-5]\d)(?:[:_.-]?([0-5]\d))?)?(?:[^0-9]|$)/);
    if (!m) return "";
    var out = m[1] + "-" + m[2] + "-" + m[3];
    if (m[4] && m[5]) {
      out += " " + m[4] + ":" + m[5] + (m[6] ? ":" + m[6] : ":00");
    }
    return out;
  }

  function buildMetaIndexMap() {
    var map = Object.create(null);
    try {
      var arr = JSON.parse(RAW_HELPER_JSON_TEXT || "[]");
      if (Array.isArray(arr)) {
        for (var i = 0; i < arr.length; i++) {
          var r = arr[i];
          if (!r) continue;
          var fn = normalizeText(r.file_name);
          var full = pickFirstNonEmpty([r.full_name, r.path, fn]);
          if (full && !map[full]) map[full] = r;
          if (fn && !map[fn]) map[fn] = r;
        }
      }
    } catch (e) {}
    return map;
  }
  var META_BY_KEY = buildMetaIndexMap();

  function getRowMeta(entry) {
    if (!entry) return null;
    if (entry.fullPath && META_BY_KEY[entry.fullPath]) return META_BY_KEY[entry.fullPath];
    if (entry.fileName && META_BY_KEY[entry.fileName]) return META_BY_KEY[entry.fileName];
    return null;
  }

  var rawTrs = Array.prototype.slice.call(tbody.querySelectorAll("tr"));
  TOTAL_ROWS_COUNT = rawTrs.length;

  rawTrs.forEach(function (tr, idx) {
    var cells = tr.querySelectorAll("td");
    var fnCell = cells[0] || null;
    var fnText = fnCell ? (fnCell.textContent || "").trim() : "";
    var fullPath = tr.getAttribute("data-fullpath") || (fnCell ? fnCell.getAttribute("title") : "") || fnText;
    var syncAttr = (tr.getAttribute("data-sync") || "DRIFT").toUpperCase();
    var kindAttr = (tr.getAttribute("data-kind") || "file").toLowerCase();
    var relicAttr = (tr.getAttribute("data-relic") || kindAttr).toLowerCase();
    var badgesAttr = (tr.getAttribute("data-badges") || "").toLowerCase();
    var gpsAttr = tr.getAttribute("data-gps") === "1";

    var pCreateTxt = cells[2] ? normalizeText(cells[2].textContent) : "";
    var pModTxt    = cells[3] ? normalizeText(cells[3].textContent) : "";
    var mbRelTxt   = cells[4] ? normalizeText(cells[4].textContent) : "";
    var tShootTxt  = cells[5] ? normalizeText(cells[5].textContent) : "";
    var tCreateTxt = cells[6] ? normalizeText(cells[6].textContent) : "";
    var eCreateTxt = cells[7] ? normalizeText(cells[7].textContent) : "";
    var eModTxt    = cells[8] ? normalizeText(cells[8].textContent) : "";
    var fCreateTxt = cells[9] ? normalizeText(cells[9].textContent) : "";
    var fModTxt    = cells[10] ? normalizeText(cells[10].textContent) : "";

    var typeFmtTxt = cells[11] ? normalizeText(cells[11].textContent) : "";
    var sizeTxt    = cells[13] ? normalizeText(cells[13].textContent) : "";
    var durTxt     = cells[14] ? normalizeText(cells[14].textContent) : "";

    var dtRef = mbRelTxt || pCreateTxt || fModTxt || fCreateTxt || tShootTxt || eCreateTxt || "";
    var yr = "n/a";
    var ym = dtRef.match(/^(\d{4})/);
    if (ym) yr = ym[1];
    YEAR_COUNTS[yr] = (YEAR_COUNTS[yr] || 0) + 1;
    RELIC_COUNTS_ALL[relicAttr] = (RELIC_COUNTS_ALL[relicAttr] || 0) + 1;

    allRowEntries.push({
      index: idx,
      tr: tr,
      fileName: fnText,
      fullPath: fullPath,
      sync: syncAttr,
      kind: kindAttr,
      relic: relicAttr,
      badgesCsv: badgesAttr,
      hasGps: gpsAttr,
      year: yr,
      pCreate: pCreateTxt,
      pMod: pModTxt,
      mbRelease: mbRelTxt,
      tShoot: tShootTxt,
      tCreate: tCreateTxt,
      eCreate: eCreateTxt,
      eMod: eModTxt,
      fCreate: fCreateTxt,
      fMod: fModTxt,
      typeFmt: typeFmtTxt,
      size: sizeTxt,
      duration: durTxt
    });
  });

  (function populateBadgeSelect() {
    var badgeSelect = document.getElementById("badgeSelect");
    if (!badgeSelect) return;
    var badgeCounts = Object.create(null);
    for (var i = 0; i < allRowEntries.length; i++) {
      var raw = (allRowEntries[i].badgesCsv || "").trim();
      if (!raw) continue;
      var parts = raw.split(",");
      var seenInRow = Object.create(null);
      for (var j = 0; j < parts.length; j++) {
        var k = parts[j].trim().toLowerCase();
        if (!k || seenInRow[k]) continue;
        seenInRow[k] = true;
        badgeCounts[k] = (badgeCounts[k] || 0) + 1;
      }
    }
    var keys = Object.keys(badgeCounts).sort(function (a, b) {
      if (badgeCounts[b] !== badgeCounts[a]) return badgeCounts[b] - badgeCounts[a];
      return a.localeCompare(b);
    });
    for (var m = 0; m < keys.length; m++) {
      var code = keys[m];
      var opt = document.createElement("option");
      opt.value = code;
      opt.textContent = code + " (" + badgeCounts[code] + ")";
      badgeSelect.appendChild(opt);
    }
  })();

  function formatAgeMetaLabel(ageObj) {
      if (!ageObj) return "";
      if (typeof ageObj === "string") return ageObj;
      var yr = ageObj.rel_year != null ? ageObj.rel_year : (ageObj.year != null ? ageObj.year : "");
      var age = ageObj.age_approx != null ? ageObj.age_approx : (ageObj.age != null ? ageObj.age : "");
      var stageRaw = String(ageObj.life_stage || ageObj.stage || "").trim();
      var stage = stageRaw ? (stageRaw.charAt(0).toUpperCase() + stageRaw.slice(1).replace(/_/g, " ")) : "";
      var head = (yr !== "" && age !== "") ? (yr + " (" + age + ")") : (yr !== "" ? String(yr) : "");
      return (head + (stage ? " " + stage : "")).trim();
    }

    function renderTop5BarList(targetEl, countsObj, isChart, metaByKey) {
      if (!targetEl) return;
      var entries = Object.keys(countsObj).map(function (k) { return [k, countsObj[k]]; });
      entries.sort(function (a, b) {
        if (b[1] !== a[1]) return b[1] - a[1];
        return String(a[0]).localeCompare(String(b[0]));
      });
      var top5 = entries.slice(0, 5);
      if (top5.length === 0) {
        targetEl.innerHTML = "<div class='top5-bar-empty'>" + escHtml(t("NO_ITEMS")) + "</div>";
        return;
      }
      var maxVal = Math.max.apply(null, top5.map(function (x) { return x[1]; }));
      if (maxVal <= 0) maxVal = 1;
      var fillCls = isChart ? "top5-bar-fill is-chart" : "top5-bar-fill";
      var htmlRows = top5.map(function (pair) {
        var key = pair[0];
        var cnt = pair[1];
        var pct = Math.max(4, Math.round((cnt / maxVal) * 100));
        var metaTxt = (metaByKey && metaByKey[key]) ? formatAgeMetaLabel(metaByKey[key]) : "";
        return "<div class='top5-bar-row'>" +
          "<span class='top5-bar-label-left' title='" + escHtml(key) + "'>" + escHtml(key) + "</span>" +
          "<span class='top5-bar-track'><span class='" + fillCls + "' style='width:" + pct + "%'></span></span>" +
          "<span class='top5-bar-val'>" + cnt + "</span>" +
          "<span class='top5-meta' title='" + escHtml(metaTxt) + "'>" + escHtml(metaTxt) + "</span>" +
          "</div>";
      });
      targetEl.innerHTML = htmlRows.join("");
    }

  function renderChartPanels() {
    var badgeEl = document.getElementById("badgeSelect");
    var queryEl = document.getElementById("querySearchInput");
    var hasFilter = !!(
      document.getElementById("syncSelect").value ||
      document.getElementById("kindSelect").value ||
      document.getElementById("flagSelect").value ||
      (badgeEl && badgeEl.value) ||
      (queryEl && queryEl.value.trim())
    );
    var tagTxt = hasFilter ? t("Active filter") : t("ALL");
    var rTag = document.getElementById("relicsQueryTag");
    var tTag = document.getElementById("timeQueryTag");
    if (rTag) rTag.textContent = tagTxt;
    if (tTag) tTag.textContent = tagTxt;

    var relicMap = hasFilter ? RELIC_COUNTS_SHOWN : RELIC_COUNTS_ALL;
    renderTop5BarList(document.getElementById("relicsBarList"), relicMap, false);

    var yearMap = {};
    var pool = hasFilter ? filteredRowEntries : allRowEntries;
    for (var i = 0; i < pool.length; i++) {
      var y = pool[i].year || "n/a";
      yearMap[y] = (yearMap[y] || 0) + 1;
    }
    renderTop5BarList(document.getElementById("timeBarList"), yearMap, true);
  }

  function getEffectiveRowCap(matchedTotal) {
    var safeCap = Math.min(matchedTotal, MAX_SAFE_ROWS);
    var desired = (currentShownLimit > INITIAL_SHOWN_LIMIT)
      ? Math.max(activeRowLimit, currentShownLimit)
      : Math.min(activeRowLimit, currentShownLimit);
    return Math.max(0, Math.min(safeCap, desired));
  }

  function updateShownGaugeCard(visibleCount, matchedTotal) {
    var card = document.getElementById("card-SHOWN");
    var valEl = document.getElementById("shownCountVal");
    var subEl = document.getElementById("shownSubTotal");
    var pillEl = document.getElementById("shownActionPill");
    if (!card || !valEl || !subEl || !pillEl) return;

    var cap = getEffectiveRowCap(matchedTotal);
    var shown = Math.min(visibleCount, cap);
    valEl.textContent = shown.toLocaleString();
    subEl.textContent = "/ " + matchedTotal.toLocaleString();

    var denom = Math.max(1, Math.min(matchedTotal, MAX_SAFE_ROWS));
    var pct = Math.max(0, Math.min(100, Math.round((shown / denom) * 100)));
    card.style.setProperty("--fill-pct", pct + "%");

    card.classList.remove("is-complete", "is-limit-reached");

    var isOverLimit = matchedTotal > MAX_SAFE_ROWS;
    var reachedCap = (currentShownLimit >= MAX_SAFE_ROWS) || (shown >= MAX_SAFE_ROWS);

    if (isOverLimit && reachedCap) {
      card.classList.add("is-limit-reached");
      pillEl.textContent = t("LIMIT");
      card.setAttribute(
        "title",
        t("LIMIT_REACHED_TOOLTIP")
          .replace(/\{LIMIT\}/g, MAX_SAFE_ROWS.toLocaleString())
          .replace(/\{SHOWN\}/g, shown.toLocaleString())
          .replace(/\{TOTAL\}/g, matchedTotal.toLocaleString())
      );
    } else if (shown >= matchedTotal) {
      card.classList.add("is-complete");
      pillEl.textContent = t("ALL");
      card.setAttribute(
        "title",
        t("ALL_LOADED_TOOLTIP")
          .replace(/\{TOTAL\}/g, matchedTotal.toLocaleString())
          .replace(/\{LIMIT\}/g, MAX_SAFE_ROWS.toLocaleString())
      );
    } else {
      pillEl.textContent = t("+500");
      var maxAllowedForQuery = Math.min(matchedTotal, MAX_SAFE_ROWS);
      var nextShown = Math.min(maxAllowedForQuery, Math.max(shown, currentShownLimit) + FETCH_STEP);
      var remaining = Math.max(0, maxAllowedForQuery - shown);
      card.setAttribute(
        "title",
        t("LOAD_MORE_TOOLTIP")
          .replace(/\{STEP\}/g, String(FETCH_STEP))
          .replace(/\{NEXT\}/g, nextShown.toLocaleString())
          .replace(/\{LIMIT\}/g, MAX_SAFE_ROWS.toLocaleString())
          .replace(/\{REMAINING\}/g, remaining.toLocaleString())
      );
    }
  }

  function refreshLimitWarningBanner(matchedTotal) {
    var box = document.getElementById("limitMsgBox");
    var txt = document.getElementById("limitMsgText");
    if (!box || !txt) return;
    if (matchedTotal > MAX_SAFE_ROWS) {
      var msg = t("LIMIT_BOX_MSG")
        .replace(/\{LIMIT\}/g, MAX_SAFE_ROWS.toLocaleString())
        .replace(/\{TOTAL\}/g, matchedTotal.toLocaleString());
      txt.textContent = msg;
      box.classList.add("show");
    } else {
      box.classList.remove("show");
    }
  }

  function applyFilters() {
    var syncVal = (document.getElementById("syncSelect").value || "").toUpperCase();
    var kindVal = (document.getElementById("kindSelect").value || "").toLowerCase();
    var flagVal = (document.getElementById("flagSelect").value || "").toLowerCase();
    var badgeEl = document.getElementById("badgeSelect");
    var badgeVal = badgeEl ? (badgeEl.value || "").trim().toLowerCase() : "";
    var queryEl = document.getElementById("querySearchInput");
    var queryRaw = queryEl ? (queryEl.value || "").trim().toLowerCase() : "";
    var queryTerms = queryRaw ? queryRaw.split(/\s+/) : [];

    filteredRowEntries = [];
    RELIC_COUNTS_SHOWN = {};

    for (var i = 0; i < allRowEntries.length; i++) {
      var e = allRowEntries[i];
      var matchSync = !syncVal || e.sync === syncVal;
      var matchKind = !kindVal || e.kind === kindVal;
      var matchFlag = true;
      if (flagVal === "missmatch") {
        matchFlag = (e.badgesCsv.indexOf("missmatch") !== -1 || e.badgesCsv.indexOf("mismatch") !== -1);
      } else if (flagVal === "gps") {
        matchFlag = e.hasGps || (e.badgesCsv.indexOf("gps") !== -1);
      } else if (flagVal === "audio") {
        matchFlag = (e.kind === "audio" || e.badgesCsv.indexOf("audio") !== -1);
      }

      var matchBadge = true;
      if (badgeVal) {
        var rowBadges = (e.badgesCsv || "").split(",").map(function (s) { return s.trim().toLowerCase(); });
        matchBadge = rowBadges.indexOf(badgeVal) !== -1;
      }

      var matchQuery = true;
      if (queryTerms.length > 0) {
        var haystack = [
          e.fileName || "",
          e.fullPath || "",
          e.badgesCsv || "",
          e.typeFmt || "",
          e.mbRelease || "",
          e.tr ? (e.tr.textContent || "") : ""
        ].join(" ").toLowerCase();
        for (var q = 0; q < queryTerms.length; q++) {
          if (haystack.indexOf(queryTerms[q]) === -1) {
            matchQuery = false;
            break;
          }
        }
      }

      if (matchSync && matchKind && matchFlag && matchBadge && matchQuery) {
        filteredRowEntries.push(e);
        RELIC_COUNTS_SHOWN[e.relic] = (RELIC_COUNTS_SHOWN[e.relic] || 0) + 1;
      }
    }

    var effectiveCap = getEffectiveRowCap(filteredRowEntries.length);
    var shownNow = 0;

    for (var j = 0; j < allRowEntries.length; j++) {
      allRowEntries[j].tr.style.display = "none";
    }
    for (var k = 0; k < effectiveCap; k++) {
      filteredRowEntries[k].tr.style.display = "";
      shownNow++;
    }

    var sc = document.getElementById("syncSelectCount");
    var kc = document.getElementById("kindSelectCount");
    var fc = document.getElementById("flagSelectCount");
    var bc = document.getElementById("badgeSelectCount");
    if (sc) sc.textContent = filteredRowEntries.length;
    if (kc) kc.textContent = filteredRowEntries.length;
    if (fc) fc.textContent = filteredRowEntries.length;
    if (bc) bc.textContent = filteredRowEntries.length;

    scriptLocked = false;
    updateShownGaugeCard(shownNow, filteredRowEntries.length);
    refreshLimitWarningBanner(filteredRowEntries.length);
    renderChartPanels();
    updateScriptButtonState();
    syncStickyOffsets();
  }

  var queryDebounceTimer = null;
  document.getElementById("syncSelect").addEventListener("change", applyFilters);
  document.getElementById("kindSelect").addEventListener("change", applyFilters);
  document.getElementById("flagSelect").addEventListener("change", applyFilters);
  document.getElementById("badgeSelect").addEventListener("change", applyFilters);
  document.getElementById("querySearchInput").addEventListener("input", function () {
    clearTimeout(queryDebounceTimer);
    queryDebounceTimer = setTimeout(applyFilters, 80);
  });
  document.getElementById("querySearchInput").addEventListener("keydown", function (ev) {
    if (ev.key === "Escape") {
      this.value = "";
      applyFilters();
    }
  });

  document.getElementById("clearFilterBtn").addEventListener("click", function () {
    document.getElementById("syncSelect").value = "";
    document.getElementById("kindSelect").value = "";
    document.getElementById("flagSelect").value = "";
    var badgeEl = document.getElementById("badgeSelect");
    var queryEl = document.getElementById("querySearchInput");
    if (badgeEl) badgeEl.value = "";
    if (queryEl) queryEl.value = "";
    currentShownLimit = INITIAL_SHOWN_LIMIT;
    applyFilters();
  });

  document.getElementById("card-SHOWN").addEventListener("click", function () {
    var matchedTotal = filteredRowEntries.length;
    if (matchedTotal > MAX_SAFE_ROWS && currentShownLimit >= MAX_SAFE_ROWS) {
      refreshLimitWarningBanner(matchedTotal);
      updateShownGaugeCard(Math.min(matchedTotal, MAX_SAFE_ROWS), matchedTotal);
      return;
    }
    if (currentShownLimit >= matchedTotal && matchedTotal <= MAX_SAFE_ROWS) {
      return;
    }
    var baseLimit = Math.max(currentShownLimit, activeRowLimit);
    currentShownLimit = Math.min(MAX_SAFE_ROWS, baseLimit + FETCH_STEP);
    activeRowLimit = currentShownLimit;
    var rBtns = document.querySelectorAll("#rowLimitBar .row-limit-btn");
    for (var i = 0; i < rBtns.length; i++) {
      rBtns[i].classList.toggle("active", parseInt(rBtns[i].getAttribute("data-row-limit"), 10) === activeRowLimit);
    }
    applyFilters();
  });

  document.getElementById("rowLimitBar").addEventListener("click", function (ev) {
    var btn = ev.target.closest("button[data-row-limit]");
    if (!btn) return;
    var lim = parseInt(btn.getAttribute("data-row-limit"), 10);
    if (!lim || isNaN(lim)) return;
    activeRowLimit = Math.min(MAX_SAFE_ROWS, lim);
    currentShownLimit = activeRowLimit;
    var rBtns = document.querySelectorAll("#rowLimitBar .row-limit-btn");
    for (var i = 0; i < rBtns.length; i++) {
      rBtns[i].classList.toggle("active", parseInt(rBtns[i].getAttribute("data-row-limit"), 10) === activeRowLimit);
    }
    applyFilters();
  });

  function triggerDownloadBlob(filename, contentStr, mimeType) {
    var blob = new Blob([contentStr], { type: mimeType || "text/plain;charset=utf-8" });
    var url = URL.createObjectURL(blob);
    var a = document.createElement("a");
    a.href = url;
    a.download = filename;
    document.body.appendChild(a);
    a.click();
    setTimeout(function () {
      document.body.removeChild(a);
      URL.revokeObjectURL(url);
    }, 250);
  }

  document.getElementById("dlTsvBtn").addEventListener("click", function () {
    triggerDownloadBlob(OUT_PREFIX + "_FULL.tsv", FULL_TSV_TEXT, "text/tab-separated-values;charset=utf-8");
  });

  document.getElementById("dlJsonBtn").addEventListener("click", function () {
    triggerDownloadBlob(OUT_PREFIX + "_FULL.json", RAW_HELPER_JSON_TEXT, "application/json;charset=utf-8");
  });

  document.getElementById("dlHtmlBtn").addEventListener("click", function () {
    html.setAttribute("data-html-export", "1");
    var htmlDoc = "<!DOCTYPE html>\n" + document.documentElement.outerHTML;
    html.removeAttribute("data-html-export");
    triggerDownloadBlob(OUT_PREFIX + "_EXPORT.html", htmlDoc, "text/html;charset=utf-8");
  });

  document.getElementById("dlGsheetBtn").addEventListener("click", function () {
    if (!GSHEET_CFG.enabled || !GSHEET_CFG.webAppUrl) {
      showStatusBanner(GSHEET_NOT_CONFIGURED_MSG, "error", 5000);
      return;
    }
    showStatusBanner(t("GSHEET_SENDING").replace(/\{COUNT\}/g, String(filteredRowEntries.length)), "info", 0);
    fetch(GSHEET_CFG.webAppUrl, {
      method: "POST",
      mode: "no-cors",
      headers: { "Content-Type": "text/plain;charset=utf-8" },
      body: JSON.stringify({
        spreadsheetId: GSHEET_CFG.spreadsheetId || "",
        prefix: OUT_PREFIX,
        rows: filteredRowEntries.map(function (e) {
          return {
            file_name: e.fileName,
            full_path: e.fullPath,
            sync_status: e.sync,
            created: e.pCreate,
            modified: e.pMod,
            mb_release_date: e.mbRelease,
            kind: e.kind
          };
        })
      })
    }).then(function () {
      showStatusBanner(t("GSHEET_SENT").replace(/\{COUNT\}/g, String(filteredRowEntries.length)), "success", 4500);
    }).catch(function (err) {
      showStatusBanner(t("GSHEET_FAILED") + ": " + (err && err.message ? err.message : String(err)), "error", 5000);
    });
  });

  var GUIDE_MD_URL = "https://github.com/MidnightTabby/MediaDashboard/blob/main/public/How%20to%20Use%20the%20CHRONO-PULSE%20Apply%20Script.md";

  function updateScriptButtonState() {
    var btn = document.getElementById("scriptBadgeBtn");
    var guideLink = document.getElementById("scriptGuideLink");
    var syncVal = (document.getElementById("syncSelect").value || "").toUpperCase();
    var canGenerate = (!scriptLocked) && (syncVal === "PARTIAL" || syncVal === "DRIFT") && (filteredRowEntries.length >= 1);

    if (btn) {
      btn.classList.toggle("disabled", !canGenerate);
      btn.setAttribute("aria-disabled", canGenerate ? "false" : "true");
    }
    if (guideLink) {
      guideLink.classList.toggle("is-disabled", !canGenerate);
      guideLink.setAttribute("aria-disabled", canGenerate ? "false" : "true");
      guideLink.setAttribute("tabindex", canGenerate ? "0" : "-1");
    }
  }

  document.getElementById("scriptBadgeBtn").addEventListener("click", function () {
    if (this.classList.contains("disabled")) return;
    var lines = [];
    lines.push("# CHRONO-PULSE APPLY SCRIPT");
    lines.push("# Generated for " + filteredRowEntries.length + " filtered rows.");
    lines.push("# Guide: " + GUIDE_MD_URL);
    lines.push("");
    for (var i = 0; i < filteredRowEntries.length; i++) {
      var r = filteredRowEntries[i];
      if (!r.fullPath) continue;
      var escapedPath = r.fullPath.replace(/'/g, "''");
      if (r.pMod) {
        lines.push("if (Test-Path -LiteralPath '" + escapedPath + "') { (Get-Item -LiteralPath '" + escapedPath + "').LastWriteTime = [datetime]'" + r.pMod + "' }");
      }
      if (r.pCreate) {
        lines.push("if (Test-Path -LiteralPath '" + escapedPath + "') { (Get-Item -LiteralPath '" + escapedPath + "').CreationTime = [datetime]'" + r.pCreate + "' }");
      }
    }
    triggerDownloadBlob(OUT_PREFIX + "_APPLY.ps1", lines.join("\r\n"), "text/plain;charset=utf-8");
    scriptLocked = true;
    updateScriptButtonState();
    showStatusBanner(t("APPLY_GENERATED").replace(/\{COUNT\}/g, String(filteredRowEntries.length)), "success", 4000);
  });

  function hideEndpointTooltip() {
    if (!endpointTooltip) return;
    endpointTooltip.classList.remove("is-visible");
  }

  function showEndpointTooltip(anchorEl, headText, dtText, reasonText) {
    if (!endpointTooltip || !anchorEl) return;
    endpointTooltip.innerHTML =
      "<div class='endpoint-tip-head'>" + escHtml(headText) + "</div>" +
      "<div class='endpoint-tip-dt'>" + escHtml(dtText || "n/a") + "</div>" +
      "<div class='endpoint-tip-reason'>" + escHtml(reasonText || "") + "</div>";
    var rect = anchorEl.getBoundingClientRect();
    var tipW = 300;
    var tipH = 74;
    var left = Math.min(window.innerWidth - tipW - 14, Math.max(12, rect.left + (rect.width / 2) - (tipW / 2)));
    var top = rect.top - tipH - 8;
    if (top < 10) {
      top = Math.min(window.innerHeight - tipH - 12, rect.bottom + 8);
    }
    endpointTooltip.style.left = left + "px";
    endpointTooltip.style.top = top + "px";
    endpointTooltip.classList.add("is-visible");
  }

  function buildLinkedTimelineModel(entry) {
    var meta = getRowMeta(entry);
    var syncStatus = (entry.sync || "DRIFT").toUpperCase();

    var candCreate = pickFirstNonEmpty([
      getStrPath(meta, ["prime_candidate_created"]),
      getStrPath(meta, ["fs_eval", "prime_candidate_create_dt"]),
      entry.pCreate
    ]);
    var candMod = pickFirstNonEmpty([
      getStrPath(meta, ["prime_candidate_modified"]),
      getStrPath(meta, ["fs_eval", "prime_candidate_modified_dt"]),
      entry.pMod
    ]);

    var tagShoot = pickFirstNonEmpty([
      getStrPath(meta, ["tag", "shooting_dt"]),
      getStrPath(meta, ["tag_shooting_dt"]),
      entry.tShoot
    ]);
    var tagCreate = pickFirstNonEmpty([
      getStrPath(meta, ["tag", "create_dt"]),
      getStrPath(meta, ["tag_create_dt"]),
      entry.tCreate
    ]);
    var mbRelease = pickFirstNonEmpty([
      entry.mbRelease,
      getStrPath(meta, ["musicbrainz",
      "first_release_date"])
    ]);
    var tagMod = pickFirstNonEmpty([
      getStrPath(meta, ["tag", "modify_dt"]),
      getStrPath(meta, ["tag", "modified_dt"]),
      getStrPath(meta, ["tag_modify_dt"])
    ]);

    var nameCreate = pickFirstNonEmpty([
      getStrPath(meta, ["external", "create_dt"]),
      getStrPath(meta, ["ext_create_dt"]),
      entry.eCreate,
      parseFilenameDateText(entry.fileName)
    ]);
    var nameMod = pickFirstNonEmpty([
      getStrPath(meta, ["external", "modified_dt"]),
      getStrPath(meta, ["ext_modify_dt"]),
      entry.eMod
    ]);

    var fsCreate = pickFirstNonEmpty([
      getStrPath(meta, ["fs", "create_dt"]),
      getStrPath(meta, ["fs_created_dt"]),
      entry.fCreate
    ]);
    var fsMod = pickFirstNonEmpty([
      getStrPath(meta, ["fs", "modified_dt"]),
      getStrPath(meta, ["fs_modified_dt"]),
      entry.fMod
    ]);

    var createdSource = pickFirstNonEmpty([
      getStrPath(meta, ["fs_eval", "create_source"]),
      getStrPath(meta, ["audit", "create_source"])
    ]) || (tagShoot ? "EXIF/Tag DateTimeOriginal" : (tagCreate ? "Embedded Tag CreateDate" : (nameCreate ? "Filename Timestamp" : (fsCreate ? "FS CreationTime" : "Resolved Candidate"))));

    var modifiedSource = pickFirstNonEmpty([
      getStrPath(meta, ["fs_eval", "modified_source"]),
      getStrPath(meta, ["audit", "modified_source"])
    ]) || (fsMod ? "FS LastWriteTime" : (nameMod ? "Filename/External Modify" : (tagMod ? "Embedded Tag Modify" : "Resolved Candidate")));

    var hasFilenameDt = !!(nameCreate || nameMod);
    var isPartialWithFilename = (syncStatus === "PARTIAL" && hasFilenameDt);

    function shouldHighlightCreated(valStr, isNameLane) {
      if (!valStr) return false;
      if (isNameLane && isPartialWithFilename) return true;
      if (candCreate && valStr === candCreate) return true;
      if (syncStatus === "LOCKED" && valStr) return true;
      return false;
    }

    function shouldHighlightModified(valStr, isNameLane) {
      if (!valStr) return false;
      if (isNameLane && isPartialWithFilename) return true;
      if (candMod && valStr === candMod) return true;
      if (syncStatus === "LOCKED" && valStr) return true;
      return false;
    }

    var lanes = [
      {
        key: "cand",
        label: t("LANE_CAND"),
        isName: false,
        inDt: candCreate,
        inLabel: candCreate ? "CAND-C" : "n/a",
        inStrong: shouldHighlightCreated(candCreate, false),
        inReason: candCreate ? ("Resolved Created (" + createdSource + ")") : "No candidate created timestamp",
        outDt: candMod,
        outLabel: candMod ? "CAND-M" : "n/a",
        outStrong: shouldHighlightModified(candMod, false),
        outReason: candMod ? ("Resolved Modified (" + modifiedSource + ")") : "No candidate modified timestamp"
      },
      {
        key: "mb",
        label: "RELEASED",
        isName: false,
        inDt: mbRelease,
        inLabel: mbRelease ? "MB-REL" : "n/a",
        inStrong: !!(mbRelease && candCreate && mbRelease === candCreate),
        inReason: mbRelease ? ("MusicBrainz Release (Adopted): " + mbRelease) : "No MusicBrainz release date",
        outDt: mbRelease,
        outLabel: mbRelease ? "MB-REL" : "n/a",
        outStrong: !!(mbRelease && candMod && mbRelease === candMod),
        outReason: mbRelease ? ("MusicBrainz Release (Adopted): " + mbRelease) : "No MusicBrainz release date"
      },
      {
        key: "tag",
        label: t("LANE_TAG"),
        isName: false,
        inDt: tagShoot || tagCreate,
        inLabel: tagShoot ? "SHOOT" : (tagCreate ? "TAG-C" : "n/a"),
        inStrong: shouldHighlightCreated(tagShoot || tagCreate, false),
        inReason: tagShoot
          ? ("EXIF/Tag Shooting: " + tagShoot + (tagCreate && tagCreate !== tagShoot ? " / Create: " + tagCreate : ""))
          : (tagCreate ? ("Embedded Tag Create: " + tagCreate) : "No embedded capture/create tag"),
        outDt: tagMod || tagCreate || tagShoot,
        outLabel: tagMod ? "TAG-M" : ((tagCreate || tagShoot) ? "TAG-REF" : "n/a"),
        outStrong: shouldHighlightModified(tagMod || tagCreate || tagShoot, false),
        outReason: tagMod
          ? ("Embedded Tag Modify: " + tagMod)
          : ((tagCreate || tagShoot) ? ("Tag reference date: " + (tagCreate || tagShoot)) : "No embedded modify tag")
      },
      {
        key: "name",
        label: t("LANE_NAME"),
        isName: true,
        inDt: nameCreate,
        inLabel: nameCreate ? "NAME-C" : "n/a",
        inStrong: shouldHighlightCreated(nameCreate, true),
        inReason: nameCreate
          ? ("Filename/External Date: " + nameCreate + (isPartialWithFilename ? " [PARTIAL filenameDt linked]" : ""))
          : "No timestamp parsed from filename",
        outDt: nameMod || nameCreate,
        outLabel: nameMod ? "NAME-M" : (nameCreate ? "NAME-DT" : "n/a"),
        outStrong: shouldHighlightModified(nameMod || nameCreate, true),
        outReason: nameMod
          ? ("Filename/External Modify: " + nameMod)
          : (nameCreate ? ("Filename date token: " + nameCreate + (isPartialWithFilename ? " [PARTIAL filenameDt linked]" : "")) : "No filename modify timestamp")
      },
      {
        key: "fs",
        label: t("LANE_FS"),
        isName: false,
        inDt: fsCreate,
        inLabel: fsCreate ? "FS-C" : "n/a",
        inStrong: shouldHighlightCreated(fsCreate, false),
        inReason: fsCreate ? ("FileSystem Created: " + fsCreate) : "No FS creation timestamp",
        outDt: fsMod,
        outLabel: fsMod ? "FS-M" : "n/a",
        outStrong: shouldHighlightModified(fsMod, false),
        outReason: fsMod ? ("FileSystem Modified: " + fsMod) : "No FS modified timestamp"
      }
    ];

    var allMs = [];
    for (var i = 0; i < lanes.length; i++) {
      var m1 = parseDtMs(lanes[i].inDt);
      var m2 = parseDtMs(lanes[i].outDt);
      if (!isNaN(m1)) allMs.push(m1);
      if (!isNaN(m2)) allMs.push(m2);
    }
    var minMs = allMs.length ? Math.min.apply(null, allMs) : NaN;
    var maxMs = allMs.length ? Math.max.apply(null, allMs) : NaN;

    function calcPosPct(dtStr, fallbackPct) {
      var ms = parseDtMs(dtStr);
      if (isNaN(ms) || isNaN(minMs) || isNaN(maxMs) || maxMs === minMs) return fallbackPct;
      var ratio = (ms - minMs) / (maxMs - minMs);
      return Math.round(14 + Math.max(0, Math.min(1, ratio)) * 72);
    }

    for (var j = 0; j < lanes.length; j++) {
      lanes[j].inPosPct = calcPosPct(lanes[j].inDt, 28);
      lanes[j].outPosPct = calcPosPct(lanes[j].outDt, 72);
    }

    var confidenceTier = "low";
    var confidenceLabel = "LOW";
    if (mbRelease || (syncStatus === "LOCKED" && (tagShoot || tagCreate))) {
      confidenceTier = "high";
      confidenceLabel = "HIGH";
    } else if (syncStatus === "LOCKED" || tagShoot || tagCreate) {
      confidenceTier = "mid";
      confidenceLabel = "MEDIUM";
    }

    var syncHint = (syncStatus === "LOCKED")
      ? t("SYNC_LOCKED_MSG")
      : ((syncStatus === "PARTIAL") ? t("SYNC_PARTIAL_MSG") : t("SYNC_DRIFT_MSG"));

    var durOuter = normalizeText(entry.duration) || getStrPath(meta, ["dashboard", "duration"]) || getStrPath(meta, ["media", "duration"]) || "n/a";

    return {
      lanes: lanes,
      syncStatus: syncStatus,
      syncHint: syncHint,
      durationOuter: durOuter,
      confidenceTier: confidenceTier,
      confidenceLabel: confidenceLabel
    };
  }

  function syncLaneConnectors(lanesHost) {
    var host = lanesHost || document.getElementById("relTimelineLanes");
    if (!host) return;
    var hostRect = host.getBoundingClientRect();
    if (hostRect.width <= 0) return;

    var rows = host.querySelectorAll(".linked-lane-row");
    for (var i = 0; i < rows.length; i++) {
      var row = rows[i];
      var oldLine = row.querySelector(".rel-connector-line");
      if (oldLine) oldLine.parentNode.removeChild(oldLine);

      var tracks = row.querySelectorAll(".linked-track");
      if (tracks.length < 2) continue;

      var leftMarker = tracks[0].querySelector(".rel-marker.is-strong:not(.is-na)");
      var rightMarker = tracks[1].querySelector(".rel-marker.is-strong:not(.is-na)");
      if (!leftMarker || !rightMarker) continue;

      var rowRect = row.getBoundingClientRect();
      var lRect = leftMarker.getBoundingClientRect();
      var rRect = rightMarker.getBoundingClientRect();

      var startX = (lRect.left + lRect.width / 2) - rowRect.left;
      var endX = (rRect.left + rRect.width / 2) - rowRect.left;
      var leftPx = Math.min(startX, endX);
      var widthPx = Math.abs(endX - startX);
      if (widthPx < 2) continue;

      var lineEl = document.createElement("span");
      lineEl.className = "rel-connector-line";
      lineEl.style.left = Math.round(leftPx) + "px";
      lineEl.style.width = Math.round(widthPx) + "px";
      row.insertBefore(lineEl, row.firstChild);
    }
  }

  function renderInspectorTimeline(entry) {
    var model = buildLinkedTimelineModel(entry);
    var hintEl = document.getElementById("timeOrderSyncHint");
    var durEl = document.getElementById("externalDurationVal");
    var trustEl = document.getElementById("trustBadgePill");
    var lanesHost = document.getElementById("relTimelineLanes");
    if (!lanesHost) return;

    if (hintEl) hintEl.textContent = model.syncHint;
    if (durEl) durEl.textContent = model.durationOuter;
    if (trustEl) {
      trustEl.className = "trust-badge-pill is-" + model.confidenceTier;
      trustEl.textContent = "↓ " + t("TRUST_PREFIX") + " · " + model.confidenceLabel;
    }

    var htmlLanes = [];
    for (var i = 0; i < model.lanes.length; i++) {
      var l = model.lanes[i];
      var rowSpacingStyle = (i < model.lanes.length - 1) ? " style='margin-bottom:10px;'" : "";

      var leftMarkerHtml = l.inDt
        ? "<span class='rel-marker " + (l.inStrong ? "is-strong" : "is-dim") + "'" +
          " style='left:" + l.inPosPct + "%'" +
          " data-tip-head='" + escHtml(l.label + " · " + t("KV_SYNC_STATUS") + " (IN)") + "'" +
          " data-tip-dt='" + escHtml(l.inDt) + "'" +
          " data-tip-reason='" + escHtml(l.inReason) + "'>" + escHtml(l.inLabel) + "</span>"
        : "<span class='rel-marker is-na' style='left:28%'>n/a</span>";

      var rightMarkerHtml = l.outDt
        ? "<span class='rel-marker " + (l.outStrong ? "is-strong" : "is-dim") + "'" +
          " style='left:" + l.outPosPct + "%'" +
          " data-tip-head='" + escHtml(l.label + " · " + t("KV_SYNC_STATUS") + " (OUT)") + "'" +
          " data-tip-dt='" + escHtml(l.outDt) + "'" +
          " data-tip-reason='" + escHtml(l.outReason) + "'>" + escHtml(l.outLabel) + "</span>"
        : "<span class='rel-marker is-na' style='left:72%'>n/a</span>";

      htmlLanes.push(
        "<div class='linked-lane-row'" + rowSpacingStyle + ">" +
          "<div class='rel-lane-label' title='" + escHtml(l.label) + "'>" + escHtml(l.label) + "</div>" +
          "<div class='linked-track'>" + leftMarkerHtml + "</div>" +
          "<div class='linked-track'>" + rightMarkerHtml + "</div>" +
        "</div>"
      );
    }
    lanesHost.innerHTML = htmlLanes.join("");
    syncLaneConnectors(lanesHost);
    setTimeout(syncLaneConnectors, 360);

    var markers = lanesHost.querySelectorAll(".rel-marker[data-tip-dt]");
    for (var m = 0; m < markers.length; m++) {
      markers[m].addEventListener("mouseenter", function () {
        showEndpointTooltip(
          this,
          this.getAttribute("data-tip-head") || "",
          this.getAttribute("data-tip-dt") || "",
          this.getAttribute("data-tip-reason") || ""
        );
      });
      markers[m].addEventListener("mouseleave", hideEndpointTooltip);
    }
  }

  function renderInspectorSummary(entry) {
    var meta = getRowMeta(entry);
    var chipsEl = document.getElementById("demoSummaryChips");
    var gridEl = document.getElementById("detailGrid");
    if (!chipsEl || !gridEl) return;

    var chips = [];
    if (entry.kind) chips.push(t("KIND_PREFIX") + ": " + entry.kind);
    if (entry.typeFmt) chips.push(t("FORMAT_PREFIX") + ": " + entry.typeFmt);
    if (entry.size) chips.push(t("SIZE_PREFIX") + ": " + entry.size);
    if (entry.duration) chips.push(t("DURATION_PREFIX") + ": " + entry.duration);
    chipsEl.innerHTML = chips.map(function (c) {
      return "<span class='demo-meta-chip'>" + escHtml(c) + "</span>";
    }).join("");

    var candPair = (entry.pCreate || "n/a") + " / " + (entry.pMod || "n/a");
    var mbRelVal = entry.mbRelease || getStrPath(meta, ["musicbrainz", "first_release_date"]) || "n/a";
    var tagPair  = (entry.tCreate || "n/a") + " / " + (entry.tMod || "n/a");
    var namePair = (entry.eCreate || "n/a") + " / " + (entry.eMod || "n/a");
    var fsPair   = (entry.fCreate || "n/a") + " / " + (entry.fMod || "n/a");

    var camDev      = getStrPath(meta, ["dashboard", "camera_model"]) || "n/a";
    var encTool     = getStrPath(meta, ["dashboard", "editing_software"]) || "n/a";
    var devToolPair = camDev + " / " + encTool;

    var shaVal   = entry.tr.getAttribute("data-sha256") || "n/a";
    var xxhVal   = getStrPath(meta, ["xxhash"]) || getStrPath(meta, ["dashboard", "xxhash"]) || entry.tr.getAttribute("data-xxhash") || "n/a";
    var hashPair = shaVal + " / " + xxhVal;

    var kvRows = [
      [t("KV_FILE_NAME"), entry.fileName],
      [t("KV_FULL_PATH"), entry.fullPath],
      [t("KV_SYNC_STATUS"), entry.sync],
      [t("KV_CAND_PAIR"), candPair],
      [t("KV_MB_RELEASE"), mbRelVal],
      [t("KV_TAG_SHOOT"), entry.tShoot || "n/a"],
      [t("KV_TAG_PAIR"), tagPair],
      [t("KV_NAME_PAIR"), namePair],
      [t("KV_FS_PAIR"), fsPair],
      [t("KV_DEV_TOOL_PAIR"), devToolPair],
      [t("KV_HASH_PAIR"), hashPair]
    ];

    gridEl.style.paddingBottom = "20px";
    gridEl.innerHTML = kvRows.map(function (kv, idx) {
      var extraStyle = (idx === kvRows.length - 1) ? " style='margin-bottom:6px;'" : "";
      return "<div class='detail-kv'" + extraStyle + "><div class='dk'>" + escHtml(kv[0]) + "</div><div class='dv'>" + escHtml(kv[1]) + "</div></div>";
    }).join("");
  }

  function setInspectorTab(tabName) {
    activeInspectorTab = (tabName === "summary") ? "summary" : "timeline";
    var btnT = document.getElementById("tabTimeOrderBtn");
    var btnS = document.getElementById("tabSummaryBtn");
    var paneT = document.getElementById("inspTabTimeline");
    var paneS = document.getElementById("inspTabSummary");
    if (btnT) {
      btnT.classList.toggle("active", activeInspectorTab === "timeline");
      btnT.setAttribute("aria-selected", activeInspectorTab === "timeline" ? "true" : "false");
    }
    if (btnS) {
      btnS.classList.toggle("active", activeInspectorTab === "summary");
      btnS.setAttribute("aria-selected", activeInspectorTab === "summary" ? "true" : "false");
    }
    if (paneT) paneT.style.display = (activeInspectorTab === "timeline") ? "" : "none";
    if (paneS) paneS.style.display = (activeInspectorTab === "summary") ? "" : "none";
  }

  var tabTimeBtn = document.getElementById("tabTimeOrderBtn");
  var tabSumBtn = document.getElementById("tabSummaryBtn");
  if (tabTimeBtn) {
    tabTimeBtn.addEventListener("click", function () { setInspectorTab("timeline"); });
  }
  if (tabSumBtn) {
    tabSumBtn.addEventListener("click", function () { setInspectorTab("summary"); });
  }

  function getBridgeBaseUrl() {
    if (!BRIDGE_CFG.enabled || !BRIDGE_CFG.port) return "";
    return "http://127.0.0.1:" + BRIDGE_CFG.port;
  }

  function buildBridgeUrl(endpoint, filePath) {
    var base = getBridgeBaseUrl();
    if (!base) return "";
    return base + endpoint + "?token=" + encodeURIComponent(BRIDGE_CFG.token || "") + "&path=" + encodeURIComponent(filePath || "");
  }

  function clearLivePreviewMedia() {
    if (!livePreviewStage) return;
    var mediaEls = livePreviewStage.querySelectorAll("audio, video");
    for (var i = 0; i < mediaEls.length; i++) {
      try {
        mediaEls[i].pause();
        mediaEls[i].removeAttribute("src");
        mediaEls[i].load();
      } catch (e) {}
    }
    livePreviewStage.innerHTML = "";
  }

  function renderLivePreviewMedia(entry) {
    if (!BRIDGE_CFG.enabled || !livePreviewBox || !livePreviewStage) return;
    clearLivePreviewMedia();

    var fp = entry ? entry.fullPath : "";
    if (!fp) {
      if (livePreviewStatus) livePreviewStatus.textContent = t("NO_FILE_PATH");
      return;
    }

    var ext = (fp.split(".").pop() || "").toLowerCase();
    var url = buildBridgeUrl("/preview", fp);
    if (livePreviewStatus) livePreviewStatus.textContent = t("SOURCE_PREFIX") + ": " + fp;

    function attachLoadError(el) {
      if (!el) return;
      el.addEventListener("error", function () {
        if (livePreviewStage.querySelector(".live-preview-thumb-caption")) return;
        var code = (el.error && el.error.code) ? el.error.code : 0;
        var cap = document.createElement("div");
        cap.className = "live-preview-thumb-caption";
        cap.textContent = "Preview load failed (code=" + code + ").";
        livePreviewStage.appendChild(cap);
      }, { once: true });
    }

    if (["jpg", "jpeg", "png", "gif", "webp", "bmp"].indexOf(ext) !== -1) {
      var img = document.createElement("img");
      img.className = "live-preview-img";
      img.alt = "Preview";
      attachLoadError(img);
      img.src = url;
      livePreviewStage.appendChild(img);
    } else if (["mp4", "m4v", "mov", "webm"].indexOf(ext) !== -1) {
      var vid = document.createElement("video");
      vid.className = "live-preview-media";
      vid.controls = true;
      vid.preload = "metadata";
      attachLoadError(vid);
      vid.src = url;
      livePreviewStage.appendChild(vid);
    } else if (["mp3", "m4a", "aac", "wav", "ogg", "flac"].indexOf(ext) !== -1) {
      var aud = document.createElement("audio");
      aud.className = "live-preview-audio";
      aud.controls = true;
      aud.preload = "metadata";
      attachLoadError(aud);
      aud.src = url;
      livePreviewStage.appendChild(aud);
    } else if (ext === "pdf") {
      var iframe = document.createElement("iframe");
      iframe.className = "live-preview-pdf";
      iframe.src = url;
      livePreviewStage.appendChild(iframe);
    } else {
      var cap = document.createElement("div");
      cap.className = "live-preview-thumb-caption";
      cap.textContent = t("PREVIEW_UNAVAILABLE") + " ." + (ext || "file") + ".";
      livePreviewStage.appendChild(cap);
    }
  }

  if (liveClearFileBtn) {
    liveClearFileBtn.addEventListener("click", function () {
      if (livePreviewStage) livePreviewStage.innerHTML = "";
      if (livePreviewStatus) livePreviewStatus.textContent = t("PREVIEW_CLEARED");
    });
  }

  function openInspectorForRow(rowIdx, pin) {
    var entry = allRowEntries[rowIdx];
    if (!entry) return;
    selectedRowIndex = rowIdx;
    if (pin) pinnedRowIndex = rowIdx;

    for (var i = 0; i < allRowEntries.length; i++) {
      allRowEntries[i].tr.classList.toggle("is-selected", i === selectedRowIndex);
    }

    var pill = document.getElementById("demoStatusPill");
    var titleEl = document.getElementById("detailTitle");
    var pathEl = document.getElementById("detailFullPath");
    var pinTag = document.getElementById("detailPinTag");

    var st = (entry.sync || "DRIFT").toUpperCase();
    if (pill) {
      pill.textContent = st;
      pill.className = "demo-status-pill is-" + (st === "LOCKED" ? "locked" : (st === "PARTIAL" ? "partial" : "drift"));
    }
    var expBadge = document.getElementById("exportedSelectedBadge");
    if (expBadge) {
      expBadge.textContent = st;
      expBadge.className = "badge " + (st === "LOCKED" ? "badge-sync-locked" : (st === "PARTIAL" ? "badge-sync-partial" : "badge-sync-drift"));
      expBadge.style.display = "";
    }
    if (titleEl) titleEl.textContent = entry.fileName || "FILE INSPECTOR";
    if (pathEl) pathEl.textContent = entry.fullPath || "";
    if (pinTag) pinTag.style.display = (pinnedRowIndex === rowIdx) ? "inline-block" : "none";

    if (BRIDGE_CFG.enabled) {
      renderLivePreviewMedia(entry);
    }
    renderInspectorTimeline(entry);
    renderInspectorSummary(entry);

    if (sideInspector) {
      sideInspector.style.paddingBottom = "12px";
    }
    var timeBox = document.querySelector("#inspTabTimeline.time-order-box");
    if (timeBox) {
      timeBox.style.paddingBottom = "10px";
      timeBox.style.marginBottom = "8px";
    }

    sideInspector.classList.add("is-open");
    sideBackdrop.classList.add("is-open");
    setTimeout(syncLaneConnectors, 360);
  }

  function closeInspector() {
    hideEndpointTooltip();
    sideInspector.classList.remove("is-open");
    sideBackdrop.classList.remove("is-open");
    var expBadge = document.getElementById("exportedSelectedBadge");
    if (expBadge) expBadge.style.display = "none";
    pinnedRowIndex = -1;
  }

  document.getElementById("detailCloseBtn").addEventListener("click", closeInspector);
  sideBackdrop.addEventListener("click", closeInspector);

  function stepSelectedRow(delta) {
    if (filteredRowEntries.length === 0) return;
    var pos = -1;
    for (var i = 0; i < filteredRowEntries.length; i++) {
      if (filteredRowEntries[i].index === selectedRowIndex) { pos = i; break; }
    }
    if (pos === -1) pos = 0;
    else pos = (pos + delta + filteredRowEntries.length) % filteredRowEntries.length;
    openInspectorForRow(filteredRowEntries[pos].index, true);
  }

  document.getElementById("detailPrevBtn").addEventListener("click", function () { stepSelectedRow(-1); });
  document.getElementById("detailNextBtn").addEventListener("click", function () { stepSelectedRow(1); });

  document.addEventListener("keydown", function (ev) {
    if (ev.key === "Escape" && sideInspector.classList.contains("is-open")) {
      closeInspector();
    }
  });

  tbody.addEventListener("click", function (ev) {
    var tr = ev.target.closest("tr");
    if (!tr) return;
    var idx = allRowEntries.findIndex(function (e) { return e.tr === tr; });
    if (idx !== -1) openInspectorForRow(idx, true);
  });

  tbody.addEventListener("mouseover", function (ev) {
    if (isDraggingScrollbar || pinnedRowIndex !== -1) return;
    var tr = ev.target.closest("tr");
    if (!tr) return;
    var idx = allRowEntries.findIndex(function (e) { return e.tr === tr; });
    if (idx === -1) return;
    clearTimeout(hoverTimer);
    hoverTimer = setTimeout(function () {
      if (!isDraggingScrollbar && pinnedRowIndex === -1) {
        openInspectorForRow(idx, false);
      }
    }, HOVER_DELAY_MS);
  });

  tbody.addEventListener("mouseleave", function () {
    clearTimeout(hoverTimer);
  });

  if (wrap) {
    wrap.addEventListener("mousedown", function (ev) {
      var rect = wrap.getBoundingClientRect();
      if (ev.clientX > rect.right - 18 || ev.clientY > rect.bottom - 18) {
        isDraggingScrollbar = true;
      }
    });
  }
  window.addEventListener("mouseup", function () { isDraggingScrollbar = false; });

  window.addEventListener("resize", function () {
    syncStickyOffsets();
    syncLaneConnectors();
  });

  var bridgePingTimer = null;

  function sendBridgePing() {
    if (!BRIDGE_CFG.enabled || !BRIDGE_CFG.port) return;
    var pingUrl = "http://127.0.0.1:" + BRIDGE_CFG.port + "/ping?token=" + encodeURIComponent(BRIDGE_CFG.token || "");
    fetch(pingUrl, { method: "GET", mode: "cors", cache: "no-store", keepalive: true }).catch(function () {});
  }

  function startBridgeHeartbeat() {
    if (!BRIDGE_CFG.enabled || !BRIDGE_CFG.port) return;
    sendBridgePing();
    if (bridgePingTimer) clearInterval(bridgePingTimer);
    bridgePingTimer = setInterval(sendBridgePing, 5000);
  }

  startBridgeHeartbeat();

  // === STABLE_50_51_PANEL_SYNC ===
  function syncStablePanelsRightEdge() {
    var summaryPane = document.querySelector(".summary-pane");
    var tbl = document.getElementById("mpTbl");
    if (!summaryPane) return;

    var leftPad = window.innerWidth <= 640 ? 8 : 14;
    var maxViewportWidth = Math.max(280, document.documentElement.clientWidth - (leftPad * 2));

    if (window.innerWidth > 820 && tbl) {
      var subThs = tbl.querySelectorAll("thead tr.hdr-sub th");
      if (subThs && subThs.length >= 7) {
        var paneRect = summaryPane.getBoundingClientRect();
        var capRect = subThs[4].getBoundingClientRect();
        var creRect = subThs[5].getBoundingClientRect();
        var targetRightX = (capRect.right + creRect.left) / 2;
        var desiredWidth = Math.round(targetRightX - paneRect.left);
        var minReasonable = 480;
        if (desiredWidth >= minReasonable) {
          var clampedTop5 = Math.min(desiredWidth, maxViewportWidth);
          summaryPane.style.setProperty("--top5-align-width", clampedTop5 + "px");
        }
      }
    } else {
      summaryPane.style.removeProperty("--top5-align-width");
    }

    var alignedWidth = Math.min(
      Math.max(280, Math.round(summaryPane.getBoundingClientRect().width || maxViewportWidth)),
      maxViewportWidth
    );

    var targets = document.querySelectorAll(".query-select-bar, .limit-msg-box, .status-msg-box");
    targets.forEach(function (el) {
      el.style.setProperty("--panel-right-align-width", alignedWidth + "px");
    });
  }

  window.addEventListener("load", function () {
    syncStablePanelsRightEdge();
    setTimeout(syncStablePanelsRightEdge, 60);
  });
  window.addEventListener("resize", syncStablePanelsRightEdge);

  applyFilters();
  syncStickyOffsets();
  if (HELPER_PS1_MAJOR_MISMATCH && HELPER_MISMATCH_MSG) {
    showStatusBanner(HELPER_MISMATCH_MSG, "error", 0);
  }
})();
</script>
</body>
</html>
"@
)

    $htmlFinal = $sb.ToString()
    $htmlFinal = $htmlFinal.Replace("var AGE_TOP5_DATA = __AGE_TOP5_JSON__;", "var AGE_TOP5_DATA = $ageTop5Json;")
    $htmlFinal = $htmlFinal.Replace("var USER_BIRTH_YEAR_DATA = __USER_BIRTH_YEAR_JSON__;", "var USER_BIRTH_YEAR_DATA = $userBirthYearJson;")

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
