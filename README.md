**mediapulse** is a unified media audit and timestamp management toolkit designed to replace external CLI dependencies with a fast, portable, self-contained workflow.

With **mediapulse**, you no longer need separate external tools such as **exiftool**, **ffprobe** (Probe), **ffmpeg**, or **iTextSharp**—core inspection, metadata extraction, and media auditing can be handled cleanly under one roof.

---

## Core Pillars

### 1. Cross-Platform / Lightweight Helper
Exploring standalone Go helpers for zero-dependency portability across **Windows**, **macOS**, and **Chromebook (Linux)**.
- Single-binary execution without external runtime or helper installations.
- Fast byte-level sniffing and targeted metadata extraction tailored for media and document workflows.

### 2. MediaDashboard (Audit & Reporting)
Fast PowerShell & media-inspection dashboard outputting **unquoted TSV** (alongside rich summary reports) to audit footage specs, **HDR/FPS quirks**, **audio levels**, and **YouTube readiness**.
- Built for high-volume directories and NAS environments with predictable, low-overhead execution.
- Surfaces metadata gaps, filename/internal timestamp mismatches, and format quirks at a glance.

### 3. MediaTimestampFixer (Timestamp Standardization)
Portable PowerShell script to standardize media file timestamps from **filenames**, **XML sidecars**, or **embedded metadata**—with **video duration offset support**.
- Aligns file creation/modification times consistently across photo and video archives.
- Leverages the internal Go helper (`mediapluse`) for fast metadata lookup with clean fallback/integration paths.

---

## Migration Roadmap
*Phase 1* — Helper & Dashboard Integration: Consolidate the Go helper and MediaDashboard so metadata extraction runs natively without external exiftool / ffprobe / ffmpeg / iTextSharp dependencies.

*Phase 2* — Timestamp Fixer Integration: Integrate MediaTimestampFixer onto the same helper foundation for fast, consistent timestamp standardization.
