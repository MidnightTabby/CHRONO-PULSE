# Chrono-Pulse (C-PULSE) Usage Guide

Chrono-Pulse (C-PULSE) is a cross-platform media audit and timestamp synchronization toolkit designed to inspect metadata, detect timestamp drift across media libraries (local drives, external storage, and SMB/NAS shares), and apply reversible timestamp repairs—including running in self-contained mode without external CLI dependencies when desired.

---

## Core Capabilities

- **Timestamp Auditing (`LOCKED`, `PARTIAL`, `DRIFT`):** Compares file system timestamps (`CreationTime` / `LastWriteTime` / platform birth or modified times) against embedded metadata tags and parsed filename dates within a configurable tolerance window.
- **Native Media & Metadata Inspection:** Extracts image, video, and audio attributes (such as dimensions, camera/device details, GPS presence, duration, sample rate, bitrate, and optional audio loudness checks via `ffmpeg` volumedetect).
- **Reversible Timestamp Repair:** Generates dry-run / apply PowerShell scripts (`c-pulse_*_APPLY.ps1` / `COMMIT.ps1` and `c-pulse_*_ROLLBACK.ps1` / `ROLLBACK.ps1`) or supports direct batch apply and one-click Undo in the native Windows GUI.
- **Reports & Integrations:** Exports `*_FULL.json`, `*_FULL.tsv` (with a two-tier header structure), self-contained HTML dashboards (`*_DASHBOARD.html` / `*_SYNC.html`), and optional Google Sheets sync payloads (`chrono-pulse_gsheet.json` / `apps_script_doPost.gs`).

---

## Running via Go Helper CLI (`chrono_pulse-helper`)

Run the Go metadata helper directly from PowerShell or a terminal to scan a target file or directory and stream JSON results to `stdout`:

```powershell
# Basic scan of a directory
.\chrono_pulse-helper.exe "D:\Media\2026"

# Recursive scan with a 30-second tolerance and hybrid hashing
.\chrono_pulse-helper.exe --recursive --tolerance 30 --hybrid "D:\Media\2026"

# Fast index scan skipping deeper metadata parsing
.\chrono_pulse-helper.exe --fast --recursive "D:\Media\2026"

# Self-contained scan (disables external helper binaries such as exiftool/ffprobe/ffmpeg)
.\chrono_pulse-helper.exe --self-contained --recursive "D:\Media\2026"

# Print helper version and schema info
.\chrono_pulse-helper.exe --version
```

### Go Helper CLI Flags

| Flag | Default | Description |
| :--- | :--- | :--- |
| `--recursive` | `false` | Scan subdirectories recursively |
| `--tolerance` | `30` | Timestamp synchronization tolerance window in seconds |
| `--workers` | `NumCPU` | Number of concurrent worker goroutines |
| `--fast` | `false` | Skip deeper metadata parsing for faster scanning |
| `--audio-check` | `false` | Run loudness analysis (`volumedetect`) when enabled |
| `--sha256` | `false` | Compute streaming SHA-256 checksums for each file |
| `--xxhash` | `false` | Compute XXHash64 checksums |
| `--hybrid` | `false` | Compute SHA-256 for media files and XXHash64 for other files |
| `--self-contained` | `false` | Disable external helper binaries (`exiftool` / `ffprobe` / `ffmpeg`) |
| `--version` | `false` | Print helper version and schema version and exit |

---

## Running via Orchestrator & Desktop Frontends

### PowerShell Orchestrator (`chrono-pulse_*.ps1`)
Use the PowerShell orchestrator to run scans, enforce major/schema version compatibility, normalize batch records, generate reports (`*_FULL.tsv`, `*_FULL.json`, HTML dashboards, and apply/rollback scripts), and launch the browser or local preview bridge:

```powershell
# Example: Run a recursive scan and open the generated HTML dashboard
.\chrono-pulse_1.02.14.0.ps1 -Path "D:\Media\2026" -OutPath ".\out" -Recursive -Open

# Example: Enable the local preview bridge (127.0.0.1) and self-contained mode
.\chrono-pulse_1.02.14.0.ps1 -Path "D:\Media\2026" -OutPath ".\out" -Recursive -SelfContained -Preview -Open
```

*(Match the script filename to the version in `src/`, and pass `-Apply` to apply scripts after reviewing dry-run output.)*

### Desktop Frontends
- **C# WinForms Frontend (`MainForm_*.cs`):** Windows desktop UI with background scan execution (`RunAnalyzeAsync`), progress and ETA tracking, theme switching, and direct timestamp apply / one-click Undo (`RunApplyAsync` / `RunUndoAsync`).
- **Python GUI Launcher (`chrono-pulse-en_*.py`):** Cross-platform Tkinter launcher for selecting a target folder, toggling options (`--recursive`, `--fast`, `--sha256`, `-Preview`, `-Open`), running the helper in a background thread, serving a local preview HTTP bridge, and opening the HTML report.

---

## Applying & Rolling Back Timestamp Fixes Safely

1. **Review the Audit:** Open `*_DASHBOARD.html` or `*_SYNC.html` (or inspect `*_FULL.tsv` / `*_FULL.json`) to filter `LOCKED`, `PARTIAL`, and `DRIFT` items and verify resolved target timestamps.
2. **Test Small First:** When cleaning up large folders or NAS shares, test on a small filtered set first so you can confirm expected `CreationTime` and `LastWriteTime` values.
3. **Dry-Run Before Applying:** Generated `*_APPLY.ps1` / `COMMIT.ps1` scripts run in dry-run mode without arguments; pass `-Apply` only after checking what will change:

```powershell
# Preview changes (Dry-Run)
.\c-pulse_YYYYMMDD_HHMMSS_APPLY.ps1

# Apply timestamp updates
.\c-pulse_YYYYMMDD_HHMMSS_APPLY.ps1 -Apply

# Restore original timestamps if needed
.\c-pulse_YYYYMMDD_HHMMSS_ROLLBACK.ps1
```

4. **Keep Build Artifacts Out of Git:** Compiled binaries and build directories (`bin/`, `obj/`, `publish-single/`, `*.exe`) are excluded via `.gitignore`.
