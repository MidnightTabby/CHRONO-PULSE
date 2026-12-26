# Chrono-Pulse Media Metadata Analysis & Timeline Integration Pipeline Specification

The Chrono-Pulse pipeline is an enterprise-grade, high-throughput media auditing and metadata synchronization system. It combines a concurrent Go computation engine, a PowerShell orchestration runner, desktop frontends (C# WinForms and Python Tkinter), an interactive HTML5 visual dashboard, and an automated Google Apps Script integration bridge.

This document details the internal architectural mechanics, concurrent execution models, metadata enrichment pipelines, multi-source timestamp synchronization algorithms, feature badge aggregation logic, and multi-format reporting specifications.

---

## 1. System Architecture & Component Interaction

Chrono-Pulse operates through a decoupled, multi-tiered architecture that separates computationally intensive binary file analysis, external subprocess execution, metadata evaluation, and presentation rendering.

### Subsystem Execution Flow

1. **Frontend Layer**: User runtime parameters and directory selections are captured via desktop interfaces (C# WinForms `CPulseMinimal` or Python Tkinter `chrono-pulse-en.py`) or presented interactively via the HTML5 Dashboard.
2. **Orchestration Layer**: The PowerShell engine (`chrono-pulse.ps1`) constructs CLI invocation flags, launches the Go helper, parses progress streams, normalizes schema batches, handles file timestamp synchronization, and hosts an ephemeral local HTTP bridge server.
3. **Computation Engine Layer**: The Go computational binary (`chrono_pulse-helper.exe`) executes multi-threaded file system traversal, native binary header parsing, cryptographic hashing, and external tool execution managed through concurrency semaphores.
4. **Integration Layer**: Direct native parsers evaluate file structures (PNG, HEIC, MP3), while auxiliary subprocesses (ExifTool, FFprobe, FFmpeg) and remote API services (MusicBrainz, Google Apps Script) enrich media metadata.

### Component Subsystem Matrix

The subsystem matrix outlines the primary source components across the repository, their operational stack, and their structural responsibilities within the architecture.

| Subsystem Component | Primary Source File(s) | Implementation Language | Core Operational Responsibility |
| :--- | :--- | :--- | :--- |
| **Go Computation Helper** | `main.go`, `badges.go`, `filename_parse.go`, `mp3_filename_parse.go`, `audio_compat.go`, `musicbrainz.go` | Go | High-speed concurrent directory scanning, checksum generation, native binary header parsing, subprocess semaphore management, MusicBrainz REST querying, and atomic sequence tracking. |
| **PowerShell Runner** | `chrono-pulse.ps1` | PowerShell 5.1+ | Subprocess execution, JSON schema validation, batch record normalization, timestamp sync classification, TSV/JSON/HTML rendering, and HTTP bridge hosting. |
| **Google Apps Script Bridge** | `apps_script_doPost.gs` | JavaScript / GAS | Server-side web endpoint handling HTTP POST requests, implementing script locks, dynamic sheet generation, plain-text cell formatting, and JSON response confirmation. |
| **GUI Frontends** | `MainForm.cs`, `chrono-pulse-en.py` | C# (.NET WinForms) / Python (Tkinter) | Native GUI controllers providing profile configuration, directory selection, runtime parameter assembly, process monitoring, and theme control. |
| **Visual Dashboard** | `chrono-pulse.template.html`, `chrono-pulse.css` | HTML5 / CSS / JavaScript | Interactive web dashboard featuring theme switching (Light/Dark/Auto), dual-mode layout (Sync/Dashboard), timeline visualization, and client-side filtering. |

---

## 2. Go Computational Engine & Concurrent Execution Model

The core computational engine is driven by the Go helper executable (`chrono_pulse-helper.exe`). Designed for parallel throughput, it inspects file system trees, extracts metadata, executes checksum calculations, and coordinates auxiliary sub-processes.

### 2.1 Goroutine Worker Queue & Subprocess Semaphore

Upon startup, the Go engine determines worker concurrency based on system hardware via `runtime.NumCPU()`, unless overridden by the `--workers` CLI parameter.

* **Work Distribution**: Files identified during recursive or single-level directory traversal are packaged into discrete `fileTask` instances containing an index, absolute file path, and `os.FileInfo` structure.
* **Atomic Task Retrieval**: Workers atomically fetch tasks from a shared slice using `atomic.AddUint64(&nextIdx, 1) - 1`.
* **Subprocess Semaphore Throttling**: To prevent system resource exhaustion when invoking external binaries (ExifTool, FFprobe, FFmpeg), all external tool calls are gated through a shared channel semaphore (`extSem := make(chan struct{}, defaultExternalProcs)`), capping concurrent sub-process execution strictly to 2.

### 2.2 Progress Streaming & Atomic Sequence Persistence

* **Stderr Throttling**: Scanning progress is emitted to `os.Stderr` in the format `PROGRESS <done>/<total>`. Emitting is rate-limited to once every 150 milliseconds using `atomic.CompareAndSwapInt64` on UNIX nanosecond timestamps to prevent console I/O bottlenecks.
* **Atomic Sequence Tracking (`seq.json`)**: To maintain global scan ordering across multiple runs:
  1. The engine reads the current sequence number from `seq.json` via `loadLastSeq()`.
  2. `ScanSeq` is assigned as $\text{lastSeq} + 1$.
  3. Upon successful completion, `saveNextSeqAtomic()` writes the updated `nextSeq` value to a temporary file (`.seq-*.tmp`), flushes file buffers to physical storage via `tmpFile.Sync()`, closes the file handle, and executes an atomic file rename (`os.Rename`).

### 2.3 Checksum Calculation Modes

The Go helper provides three selectable cryptographic and non-cryptographic hashing routines:

1. `--sha256`: Computes a standard 256-bit SHA-256 digest over the entire file stream.
2. `--xxhash`: Computes a high-speed XXHash64 64-bit numerical digest.
3. `--hybrid`: Uses SHA-256 for media files (images, video, audio) to guarantee collision resistance, while leveraging XXHash64 for general document types.

### 2.4 MusicBrainz REST API Client

For audio files containing metadata tags (`Artist` and `Album`), the Go engine features a read-only client (`musicbrainz.go`) that queries the official MusicBrainz web service endpoint (`https://musicbrainz.org/ws/2/release-group/`).

* **User Agent Identifiers**: Calls supply a explicit user agent header string `ChronoPulseHelper/1.02.21.0 (https://github.com/local/chrono-pulse; read-only-audit)`.
* **Rate Limiting**: Adheres strictly to web service policy by enforcing a minimum delay of 1,100 milliseconds between consecutive HTTP requests (`mbRateLimitWait = 1100 * time.Millisecond`), ensuring request density remains below 1 request per second per IP address.
* **Atomic JSON Caching (`mb_cache.json`)**: Results are cached locally. During long scans, the cache is periodically flushed to disk every 25 network queries (`mbFlushInterval = 25`) and automatically upon program termination using an atomic temporary write-and-rename operation.
* **Query Sanitization**: Artist and album names are sanitized prior to API execution by stripping edition noise, bracketed extra text, and remaster tags.

---

## 3. Metadata Enrichment & Auxiliary Subprocess Pipeline

Chrono-Pulse combines direct binary parsing with subprocess enrichment. Direct binary inspection executes instantly without spawning external processes; if external tools are available on the system path and `--self-contained` is false, subprocesses enrich missing fields subject to a strict 12-second timeout per file.

### 3.1 Direct Native Binary Parsers

* **PNG Parsing (`parsePNGFile`)**: Reads file headers up to `maxSmallImageReadBytes` (2MB). Validates the 8-byte PNG signature (`0x89 0x50 0x4E 0x47 0x0D 0x0A 0x1A 0x0A`), scans chunk structures (`IHDR` for width/height, `eXIf` for TIFF/EXIF blocks, `tEXt` for creation date and editing software tags), stopping at `IEND`.
* **HEIC Parsing (`parseHEICBoxesWithState`)**: Traverses ISO Base Media File Format (ISOBMFF) box trees (`ftyp`, `meta`, `iloc`, `idat`). Locates Exif item properties, identifies byte order markers (`II` or `MM`), and parses TIFF header structures (`parseTIFFBytes`) to extract camera model, orientation, and capture timestamps.
* **MP3 Header & ID3 Scanning (`parseMP3AudioHeader`)**: Detects ID3v2 preamble signatures (`ID3`), extracts synchsafe tag length headers, skips tag payloads, and inspects MPEG audio frame sync headers (`0xFFE0` mask) to verify audio bitrates and channel parameters.

### 3.2 External Subprocess Integration Reference

When native parsers require supplementation, external binaries are executed as defined in the following specification table.

| External Binary | Go Helper Function | Execution Timeout | Subprocess CLI Flags | Extracted Metadata Attributes |
| :--- | :--- | :--- | :--- | :--- |
| **ExifTool** | `runExiftoolEnrich` | 12 seconds | `-j -n -Make -Model -Software -DateTimeOriginal -CreateDate -GPSLatitude -GPSLongitude` | Camera Make, Camera Model, Editing Software, DateTimeOriginal, CreateDate, GPS presence flag (`HasGPS`). |
| **FFprobe** | `runFFprobeEnrich` | 12 seconds | `-v quiet -print_format json -show_format -show_streams` | Media duration, container format, video/audio codecs, resolution (width x height), FPS, video profile/level, color space, HDR transfer function, sample rate, ReplayGain tags. |
| **FFmpeg** | `runFFmpegAudio` | 12 seconds | `-af volumedetect -f null -` | Audio loudness analysis: measured mean volume (`measured_db`), max peak volume (`peak_db`), volume warnings (`MUTE-VOL`, `LOW-VOL`). |

---

## 4. Timestamp Candidate Evaluation & Synchronization Logic

A core innovation of Chrono-Pulse is its multi-channel timestamp evaluation engine. Media files across storage volumes often suffer from timestamp drift due to file copying, camera clock misalignment, or post-processing edits.

### 4.1 Timestamp Extraction Channels

The system extracts up to 5 distinct timestamp channels for every file:

1. **Embedded Shooting Tag (`tag_shooting_dt`)**: Internal metadata capture timestamp (`EXIF:DateTimeOriginal`).
2. **Embedded Creation Tag (`tag_create_dt`)**: Internal metadata creation timestamp (`EXIF:CreateDate`, QuickTime `creation_time`).
3. **Filename Parsed Timestamp (`ext_create_dt` / `ext_modify_dt`)**: Timestamps extracted from regex pattern matching against file naming conventions (e.g., `IMG_20041015_123000.jpg`, epoch timestamps).
4. **File System Creation Timestamp (`fs_created_dt`)**: Physical file system allocation timestamp (`os.FileInfo` / platform birth time).
5. **File System Modification Timestamp (`fs_modified_dt`)**: Physical file system last write timestamp.

### 4.2 Candidate Scoring & Benefit Profiling Algorithm

The Go engine evaluates all non-zero timestamp candidates using a weighted scoring function (`pickBestCandidate` & `buildBenefitProfile`). Candidate scores vary based on file category and hardware role masks (`RoleMaskCCTV`, `RoleMaskDashcam`, `RoleMaskWebCam`).

$$\text{Score}(T_i) = \text{BaseWeight}(T_i, \text{Kind}) + \text{Bonus}(\text{RoleMask}, \text{HasDuration})$$

For security, surveillance, and dashcam footage, merit automatically shifts from missing internal EXIF tags to regex filename pattern timestamps. For media with valid duration ($d > 0$), calculated end timestamps ($T_{\text{start}} + d$) receive extra weight when evaluating prime modification candidates.

### 4.3 Synchronization Status Classification Mechanics

The skew across all present non-zero timestamps is calculated as:

$$\text{Skew} = \max(T_{\text{present}}) - \min(T_{\text{present}})$$

Given a user-configured tolerance threshold $\tau$ (default $\tau = 30\text{ seconds}$), the synchronization status is classified by `evaluateSyncStatusWithMask` under three distinct operational states:

1. **LOCKED**: All available timestamp channels agree within tolerance:
   $$\text{Skew} \le \tau$$
2. **PARTIAL**: Total skew exceeds tolerance ($\text{Skew} > \tau$), but at least one timestamp channel matches the primary anchor timestamp ($T_{\text{anchor}}$) within tolerance:
   $$\exists T_i \in T_{\text{present}} \quad \text{s.t.} \quad |T_i - T_{\text{anchor}}| \le \tau$$
   $T_{\text{anchor}}$ prioritizes filename timestamp for CCTV/dashcams, and `tag_shooting_dt` $\rightarrow$ `tag_create_dt` $\rightarrow$ `ext_create_dt` for standard files.
3. **DRIFT**: Total skew exceeds tolerance ($\text{Skew} > \tau$) and no candidate timestamp matches the anchor timestamp within tolerance:
   $$\forall T_i \in T_{\text{present}}, \quad |T_i - T_{\text{anchor}}| > \tau$$

---

## 5. Feature Badge Aggregation & Taxonomy

To provide instant operational feedback in user interface components and reports, Chrono-Pulse aggregates descriptive metadata indicators into feature badges via `badgeCollector`. The collector guarantees string deduplication using a case-insensitive hash map (`seen`).

### Feature Badge Reference Taxonomy

The taxonomy reference details all feature badges produced by the collector, including their string codes, triggering conditions, and operational descriptions.

| Badge Code | Category | Trigger Condition / Source | Description & Tooltip Meaning |
| :--- | :--- | :--- | :--- |
| `CP` | Engine Info | Always added by engine | Chrono-Pulse engine version and build release label. |
| `RO` | Audit Mode | Added on MusicBrainz query | Read-Only Audit mode active: original file remains untouched. |
| `ARTIST:<Name>` | Embedded Tag | `meta.Artist != ""` | Embedded audio artist tag. |
| `COMPOSER:<Name>`| Embedded Tag | `meta.Composer != ""` | Embedded audio composer tag. |
| `exiftool` | External Tool | `runExiftoolEnrich == true` | Metadata enriched via ExifTool execution. |
| `ffprobe` | External Tool | `runFFprobeEnrich == true` | Stream metadata enriched via FFprobe execution. |
| `ffmpeg` | External Tool | `runFFmpegAudio == true` | Audio loudness analyzed via FFmpeg `volumedetect`. |
| `MUTE-VOL` | Audio Warning| `audioFlag == "MUTE-VOL"` | Muted audio detected (mean volume $\le -90\text{ dB}$). |
| `LOW-VOL` | Audio Warning| `audioFlag == "LOW-VOL"` | Low audio volume detected (mean volume below threshold). |
| `Atmos` | Audio Tech | `meta.AudioTags.HasAtmos` | Dolby Atmos spatial audio stream detected. |
| `Dolby 5.1` | Audio Tech | `meta.AudioTags.HasDolby51`| Dolby Digital 5.1 surround channel stream present. |
| `Dolby Vision` | Video Tech | `meta.HDRMode` contains Vision | Dolby Vision high dynamic range video profile. |
| `~2000s` / `~2000s?` | Era Estimation| `eraEst.Matched == true` | Estimated ~2000s digital media era based on DCF naming, aspect ratio, resolution, and legacy encoders. |
| `cctv` | Camera Source | `RoleMaskCCTV` set | CCTV source detected; evaluation score shifted to filename timestamp. |
| `dashcam` | Camera Source | `RoleMaskDashcam` set | Dashcam source detected; evaluation score shifted to filename timestamp. |
| `webCam` | Camera Source | `RoleMaskWebCam` set | Webcam source detected; evaluation score shifted to filename timestamp. |
| `Shorts` | Video Format | `Height > Width` (video) | Portrait orientation video adhering to YouTube Shorts specifications. |
| `MB:<ReleaseDate>`| Online Database| MusicBrainz Match | Matched MusicBrainz release group first release date. |
| `MB:NOT_FOUND` | Online Database| MusicBrainz Miss | MusicBrainz release group lookup returned no match. |
| `GPS` | Metadata Tag | `HasGPS == true` | Embedded GPS location metadata tag present. |
| `dup` | Duplicate | Hash duplication | Identical content hash found across multiple scanned files. |

---

## 6. PowerShell Orchestration, Data Normalization & Multi-Format Export

The PowerShell script (`chrono-pulse.ps1`) serves as the primary execution engine. It validates helper binary output, normalizes data schema versions, builds analytical data structures, and writes report artifacts.

### 6.1 Schema Validation & Batch Normalization

* **Schema Version Enforcement (`Test-HelperSchemaVersion`)**: Inspects `audit.schema_version` on incoming JSON arrays. Validates compatibility against `$ExpectedSchemaVersion = 1`, logging warnings if minor mismatches occur.
* **Batch Data Normalization (`Convert-RawStructBatch`)**: To keep memory consumption stable on large datasets (100,000+ files), PowerShell processes raw JSON records in configurable batches (`$BatchSize = 1000`). It maps nested JSON objects (`audit`, `fs_eval`, `media`, `dashboard`) into flat `PSCustomObject` instances.

### 6.2 Multi-Format Export Pipeline

Upon completing metadata analysis, PowerShell creates an output directory (`$OutPath`) and generates 4 synchronized deliverable files using a common timestamp prefix (`c-pulse_YYYYMMDD_HHMMSS`):

1. **Full JSON Record (`*_FULL.json`)**: Raw UTF-8 (without BOM) string dump of all structured Go helper records.
2. **Full TSV Matrix (`*_FULL.tsv`)**: Two-header tab-separated matrix containing primary group headers on row 1 and detailed column labels on row 2, followed by normalized records.
3. **HTML5 Interactive Dashboard (`*_{MODE}.html`)**: Standalone self-contained dashboard populated by substituting data placeholders (`__ROWS_HTML__`, `__JS_RAW_HELPER_JSON_B64__`) into `chrono-pulse.template.html`.
4. **ZIP Archive Bundle (`*_BUNDLE.zip`)**: Created asynchronously via a background PowerShell job (`Start-Job`) after a non-blocking delay (`ZipDelaySec`). Compresses JSON and TSV files into a portable archive.

### 6.3 Local HTTP Bridge Server Architecture

When invoked without `-NoPreview`, PowerShell spins up an ephemeral background TCP server (`Start-LocalBridgeJob`) on a dynamic port (`Loopback`) with a unique GUID security token (`$bridgeToken`).

* **Security Verification**: HTTP requests targeting `/preview` or `/select` must supply the matching `token` parameter. Requests without valid tokens or attempting path traversal outside `$resolvedTarget` are rejected with HTTP 403 / 404 error codes.
* **Streaming & Integration**: The HTML5 dashboard communicates with the bridge server to render binary media previews (images, audio, video) directly within the dashboard UI drawer and to trigger native Windows Explorer file selections.

### 6.4 Google Sheets Integration Pipeline

Chrono-Pulse enables automatic remote data synchronization to Google Sheets via `apps_script_doPost.gs` and `cpulse-gsheet.json`.

* **Client Configuration (`cpulse-gsheet.json`)**:
  * `enabled`: Toggles active export functionality.
  * `webAppUrl`: Target Google Apps Script Web App deployment URL.
  * `chunkSize`: Maximum rows per HTTP POST payload (default 1,000).
* **Server-Side Script Mechanics (`apps_script_doPost.gs`)**:
  1. Receives JSON POST requests containing array data.
  2. Obtains a script lock via `LockService.getScriptLock()` with a 30-second timeout to prevent concurrent write collisions.
  3. Inspects target spreadsheet, creating a timestamped tab if absent.
  4. Sets cell formats to `@` (Plain Text) using `setNumberFormat("@")` to prevent automatic date or numeric truncation.
  5. Appends rows using `sheet.getRange(...).setValues(chunk)` and flushes changes.
  6. Returns a JSON response `{"status": "success", "rowsInserted": N}`.
