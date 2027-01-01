# C-PULSE: Chrono-Pulse Media Metadata & Timestamp Synchronization Engine

**C-PULSE (Chrono-Pulse)** is a multi-language media metadata processing, timestamp synchronization, and timeline auditing suite. It combines <a href="compatibilities.md" target="_blank">a high-speed Go parallel analysis engine</a>, a C# WinForms desktop management tool, a Python/Tkinter launcher, PowerShell orchestration scripts, and a Google Apps Script cloud integration bridge.

---
<p align="center">
  <img src="images/Dashboard.png" alt="html Dashboard" width="67%">
</p>

## Table of Contents

- [Overview](#overview)
- [Key Features](#key-features)
- [System Architecture](#system-architecture)
- [Source File Directory](#source-file-directory)
- [Configuration Files](#configuration-files)
- [Prerequisites & Dependencies](#prerequisites--dependencies)
- [Installation & Usage](#installation--usage)
  - [1. Building and Running the Go Engine](#1-building-and-running-the-go-engine)
  - [2. Launching the Python GUI Launcher](#2-launching-the-python-gui-launcher)
  - [3. Running the C# Desktop Application](#3-running-the-c-desktop-application)
  - [4. PowerShell Script Execution](#4-powershell-script-execution)
- [Cloud Synchronization (Google Sheets Integration)](#cloud-synchronization-google-sheets-integration)
- [Safety, Rate Limiting & Performance](#safety-rate-limiting--performance)

---

## Overview

Managing digital media archives often involves inconsistent timestamp metadata, missing metadata tags, corrupted filenames, and desynchronized file creation dates across recording devices. C-PULSE inspects digital media files, extracts embedded metadata using external tools (FFmpeg, FFprobe, ExifTool), categorizes files with dynamic visual badges, validates audio quality, queries release dates via MusicBrainz, and synchronizes file system timestamps with verified embedded metadata.

---

## Key Features
<p align="center">
  <img src="images/TimeOrder.png" alt="Time Order" width="67%">
</p>

- **High-Speed Parallel Parsing (Go Engine)**: Multi-threaded processing of media libraries to extract technical specifications, compute file hashes, inspect audio loudness, and calculate media age metrics.
- **Filename Regex & Device Pattern Recognition**: Extracts full timestamps, calendar dates, and Unix epoch markers from file naming conventions while identifying hardware camera device categories.
- **Audio Metadata & Quality Verification**: Detects muted and low-volume audio streams using decibel evaluation thresholds, appending warning badges with precise decibel readings.
- **Timestamp Sync Status Classification**: Evaluates embedded tags, filename dates, and filesystem modification times to categorize files into synchronization states:
  - `LOCKED`: Embedded metadata, filename timestamps, and file system modification times match perfectly.
  - `PARTIAL`: Minor timestamp discrepancy detected within acceptable tolerance limits.
  - `DRIFT`: Major timestamp mismatch requiring resolution.
- **2000s Legacy Media Scoring Algorithm**: Evaluates legacy digital camera attributes using DCF naming conventions, low resolution metrics, legacy encoder signatures, and aspect ratios.
- **Read-Only MusicBrainz Integration**: Queries release dates for music tracks while maintaining a local JSON cache and strictly adhering to rate-limiting rules (1 request per second).
- **Multi-Interface Control**:
  - **Python / Tkinter GUI (`chrono-pulse-en.py`)**: Graphical launcher to configure execution profiles, detect system dependencies, and invoke PowerShell orchestration scripts.
  - **C# WinForms Application (`MainForm.cs`)**: Native desktop interface (`CPulseMinimal` / `C-PULSE SIMPLE`) featuring multi-threaded folder scanning, real-time auditing, dark/light theme toggle, and snapshot rollback capabilities.
  - **PowerShell Orchestration Engine (`chrono-pulse.ps1`)**: Powers dataset generation (JSON/TSV), local HTTP server streaming, and HTML5 dashboard rendering.
- **Automated Cloud Reporting**: Transmits structured media audit records directly to Google Spreadsheets via an asynchronous Google Apps Script webhook bridge.

---

## System Architecture

C-PULSE organizes processing responsibilities across specialized execution layers:

1. **Frontend & Control Layer**:
   - **Python/Tkinter Launcher (`chrono-pulse-en.py`)**: Environment inspector and parameter builder.
   - **C# WinForms GUI (`MainForm.cs`)**: Desktop UI (`CPulseMinimal`) supporting folder scanning, theme selection, and timeline synchronization.
2. **Analysis & Core Engine Layer**:
   - **Go Parallel Engine (`main.go`, `badges.go`, `audio_compat.go`, `filename_parse.go`, `mp3_filename_parse.go`, `musicbrainz.go`)**: High-speed metadata extraction, regex parsing, decibel audio checks, and rate-limited API lookups.
3. **Orchestration & Presentation Layer**:
   - **PowerShell Engine (`chrono-pulse.ps1`)**: Orchestrates helper execution, dataset assembly, local HTTP server streaming, and HTML5 dashboard generation (`chrono-pulse.css`).
4. **Cloud Integration Layer**:
   - **Google Apps Script Webhook (`apps_script_doPost.gs`)**: Handles HTTP POST requests, locks concurrent operations, and appends formatted rows to Google Sheets.

---

## Source File Directory

The project codebase is organized into modular source files across Go, C#, Python, PowerShell, Google Apps Script, CSS, and JSON configurations:

| File Name | Primary Language | Description & Core Responsibility |
| :--- | :--- | :--- |
| `main.go` | Go | Core execution entry point; orchestrates parallel directory processing, FFmpeg/ExifTool integration, extension validation, and metadata timeline generation. |
| `badges.go` | Go | Feature badge aggregator; extracts metadata signals, validates tool outputs, deduplicates indicators, and attaches contextual tooltips for UI display. |
| `audio_compat.go` | Go | Audio analysis module; evaluates decibel levels against threshold limits to append warning badges for muted or low-volume audio streams. |
| `filename_parse.go` | Go | Regular expression engine; parses timestamps, epoch markers, and camera device signatures from file paths. |
| `mp3_filename_parse.go` | Go | Audio filename parser; uses regular expressions to extract performer, album title, release year, and track numbers from unstructured filenames. |
| `musicbrainz.go` | Go | Read-only client for the MusicBrainz database; features query sanitization, local JSON caching, and strict 1-req/sec rate limiting. |
| `MainForm.cs` | C# (.NET WinForms) | Desktop application frontend (`CPulseMinimal`); manages folder selection, theme switching, multi-threaded metadata analysis, and snapshot rollback logs. |
| `chrono-pulse-en.py` | Python (Tkinter) | Front-end controller; auto-detects FFmpeg/FFprobe binaries, manages profile configurations, and executes PowerShell commands. |
| `chrono-pulse.ps1` | PowerShell | Automation and orchestration script; processes helper output, hosts a local HTTP bridge, exports TSV/JSON bundles, and builds HTML dashboards. |
| `chrono-pulse.css` | CSS | Complete stylesheet for the HTML5 visual dashboard; supports dark and light theme variables, sticky headers, dynamic cards, and side drawers. |
| `apps_script_doPost.gs` | Google Apps Script | Webhook endpoint script for Google Sheets; processes incoming POST payloads, manages concurrent execution locks, and writes formatted rows. |

---

## Configuration Files

The behavior of C-PULSE is governed by structured JSON configuration files:

- **`user.json` / `cpulse_profile.json`**: Controls scoring rules, timeline calculations, and feature toggles (such as activating 2000s media evaluation weights and filename date extraction rules).
- **`cpulse-gsheet.json`**: Configures the cloud synchronization bridge, storing the Google Apps Script Web App URL and the global export toggle (`enabled: true/false`).

- **`seq.json`**: Sequence tracker file containing state identifiers to maintain continuity across execution runs.
- **`**.lang.json`**: Localization dictionary providing translations for Japanese UI elements, technical metadata fields, error messages, and operational status indicators.
#### Support Languages (order by prioritize languages):
``` text
en, zh_cn, zh_tw, hi, es, fr, ar, bn, pt, id, ur, ru,
de, ja, pcm, mr, vi, te, sw, tr, pnb, tl, ta, yue,
fa, ko, am, th, jv, it, gu, kn, yo, pl, ml
 ```
 
---

## Prerequisites & Dependencies

Before running C-PULSE, ensure your environment meets the following requirements:

- **Go**: Version 1.18 or higher (for compiling the core parsing binary).
- **PowerShell**: PowerShell 5.1 or PowerShell Core 7.x+.
- **Python**: Python 3.8+ with standard `tkinter` support.
- **.NET Framework / .NET Desktop SDK**: Version 4.8 or .NET 6.0+ (for compiling `MainForm.cs`).
- **External CLI Tools**:
  - `ffmpeg` & `ffprobe` (for audio/video technical metadata extraction and volume inspection).
  - `exiftool` (for photo/video camera tags and embedded creation dates).

---

## Installation & Usage

### 1. Building and Running the Go Engine

Compile the Go engine into an executable helper binary:

```bash
# Compile executable binary
go build -o cpulse_helper.exe main.go badges.go audio_compat.go filename_parse.go mp3_filename_parse.go musicbrainz.go

# Run direct analysis on target media directory
./cpulse_helper.exe -dir "/path/to/media/library" -out "metadata_output.json"
```

### 2. Launching the Python GUI Launcher
<p align="center">
  <img src="images/Quick.png" alt="Quick Launcher" width="67%">
</p>
Launch the interactive Tkinter front-end:

```bash
python chrono-pulse-en.py
```
#### Sync & Dashboard:
```text
📁 portable/
 ├── ⚙️ chrono-pulse-helper.exe       # helper
 ├── 📜 chrono-pulse.template.html    #
 ├── 📜 chrono-pulse.css              #
 ├── ⚙️ chrono-pulse-en.exe           # Python GUI Launcher
 ├── 📜 chrono-pulse.ps1              #
 ├── 📜 **.lang.json                  # Optional: language
 ├── ⚙️ ffprobe.exe                   # Optional: if already in System PATH
 └── ⚙️ ffmpeg.exe                    # Optional: only needed with -AudioCheck
 ```

The launcher automatically detects installed system tools (`ffmpeg`, `ffprobe`), configures thread allocation, and generates the underlying PowerShell execution command.

### 3. Running the C# Desktop Application
<p align="center">
  <img src="images/Simple.png" alt="one single Simple Application" width="67%">
</p>
Build the solution using MSBuild or Visual Studio, then launch the standalone executable:

```bash
# Build using MSBuild
msbuild CPulseMinimal.csproj /p:Configuration=Release

# Launch application
./bin/Release/CPulseMinimal.exe
```
#### Simply changes the file system create datetime and modified datetime:
```text
📁 portable/
 ├── ⚙️ chrono-pulse-helper.exe          # helper
 ├── ⚙️ cPulseSimple.exe                 # C# Desktop Application
 ├── ⚙️ cPulseSimple.dll                 #
 ├── 📜 cPulseSimple.runtimeconfig.json  #
 └── 📜 **.lang.json                     # Optional language
```
### 4. PowerShell Script Execution

Run the orchestration engine directly in PowerShell:

```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope Process
.\chrono-pulse.ps1 -TargetDir "C:\MediaLibrary" -Profile "cpulse_profile.json" -GenerateDashboard
```

---

## Cloud Synchronization (Google Sheets Integration)

C-PULSE allows export of media audit results to a Google Sheet:

1. Deploy `apps_script_doPost.gs` in Google Apps Script as a Web App.
2. Configure your `cpulse-gsheet.json` file with your Web App URL.
3. During audit execution, data batches are sent asynchronously to the Google Apps Script webhook, which uses Google Apps Script locking to prevent concurrent editing collisions and automatically creates timestamped worksheet tabs.

---

## Safety, Rate Limiting & Performance

- **Atomic File Operations**: Disk flushes for MusicBrainz local caches and snapshot rollback logs use atomic writes to prevent data corruption during unexpected shutdowns.
- **Read-Only Database Queries**: MusicBrainz integration strictly limits API queries to 1 request per second and operates in read-only mode, preserving local media files without tag mutation.
- **Concurrency Locking**: The Google Apps Script cloud sync uses server-side script locking to guarantee clean sequential row insertion during multi-threaded batch posts.
