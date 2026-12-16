# Chrono-Pulse (C-PULSE) Architecture

Chrono-Pulse (C-PULSE) is a modular media auditing and timestamp synchronization system combining a concurrent Go scanning engine, a PowerShell orchestrator and report generator, native/cross-platform desktop GUIs, a variable-driven HTML/CSS single-page dashboard, and optional Google Sheets webhook logging.

---

## Repository Layout

- `src/`: Implementation files across the Go helper engine, PowerShell orchestrator, C# WinForms frontend, Python GUI launcher, CSS stylesheet, and integration scripts.
- `locales/`: Localization dictionaries (such as `ja.lang.json`).
- `docs/`: Project documentation, usage instructions, and architecture notes.
- `.gitignore`: Excludes build outputs and large binaries (`bin/`, `obj/`, `publish-single/`, `*.exe`).

---

## System Components

| Component | Source Files | Responsibilities |
| :--- | :--- | :--- |
| **Go Metadata Helper** | `main_*.go`, `platform_*.go` (`go.mod` / `go.sum`) | Concurrent worker-pool scanning, OS/system noise exclusion (`shouldSkipSystemFile`), platform file timestamps (`platform_windows.go`, `platform_darwin.go`, `platform_linux.go`), native binary/metadata parsing, camera/filename role detection (`CameraRoleMask`), optional checksums (`SHA-256`, `XXHash64`, `Hybrid`) and audio checks, and JSON output on `stdout` (`schema_version = 1`). |
| **PowerShell Orchestrator** | `chrono-pulse_*.ps1` | Major/schema version guards (`Test-HelperPs1MajorMismatch` / `Test-HelperSchemaVersion`), safe path resolution and preview checks (`Resolve-SafeTargetPath` / `Assert-PreviewAllowed`), batch normalization, report generation (`*_FULL.tsv`, `*_FULL.json`, self-contained HTML dashboards, and `APPLY` / `ROLLBACK` scripts), optional local preview server (`127.0.0.1`), and sync payloads (`chrono-pulse_gsheet.json`). |
| **C# WinForms Frontend** | `MainForm_*.cs` | Windows desktop GUI with asynchronous scan execution, progress/ETA display, theme palettes, and direct timestamp apply / undo history (`UndoEntry`). |
| **Python GUI Launcher** | `chrono-pulse-en_*.py` | Cross-platform Tkinter frontend that locates the Go helper binary, runs scans in a background thread, hosts a local preview HTTP bridge (`SafeHTTPRequestHandler`), and opens generated dashboards in the browser. |
| **CSS & HTML Dashboard UI** | `chrono-pulse_*.css` + generated HTML SPA | Variable-driven styling (`Light` / `Dark` themes via CSS custom properties) for self-contained SPA dashboards with summary/filter cards, incremental row rendering, inspector drawer, and timeline view. |
| **Google Apps Script Bridge** | `apps_script_doPost.gs` | Webhook handler (`doPost(e)`) using `LockService` to receive JSON payloads (`spreadsheetId`, `headers`, `rows`, `prefix`, `mode`) and write audit matrices to Google Sheets. |

---

## System Data Flow

```text
+-----------------------------------------------------------------------------+
|                        Target Media & Storage                             |
|                (Local Drives, External Disks, SMB / NAS)                    |
+-----------------------------------------------------------------------------+
                                      |
                                      v
+-----------------------------------------------------------------------------+
|                Go Helper Engine (main_*.go + platform_*.go)                 |
|  - Filters OS/system noise & reads platform file timestamps               |
|  - Parses embedded tags & filename dates; evaluates CameraRoleMask        |
|  - Optionally computes SHA-256 / XXHash64 / Hybrid hashes & audio checks  |
|  - Streams structured JSON records to stdout (schema_version = 1)           |
+-----------------------------------------------------------------------------+
                 |                                           |
                 v                                           v
+--------------------------------+            +-------------------------------+
|     PowerShell Orchestrator    |            |    Desktop GUI Frontends      |
|  - Guards version & paths      |            |  - C# WinForms App            |
|  - Outputs TSV / JSON / HTML   |            |  - Python Tkinter Launcher    |
|  - Emits APPLY & ROLLBACK ps1  |            |  - Direct Apply & Undo        |
|  - Optional GSheet webhook     |            +-------------------------------+
+--------------------------------+
```

---

## Design Principles & Safety Guardrails

- **Self-Contained Execution (`--self-contained`):** Supports native metadata inspection without requiring external CLI tools (`exiftool`, `ffprobe`, `ffmpeg`), while allowing external binaries when needed.
- **Version & Path Guardrails:** Major version and schema checks prevent mismatched components from silently misreading data, while path normalization and preview checks guard against path traversal and unintended exposure.
- **Reversible Operations:** Both generated PowerShell scripts (`*_APPLY.ps1` / `*_ROLLBACK.ps1`) and the C# GUI undo stack are designed so timestamp updates can be previewed first and reverted cleanly.
- **Repository Hygiene:** Large compiled artifacts (`*.exe`, `publish-single/`, `bin/`, `obj/`) stay ignored in Git so clones remain fast and within hosting size limits.
