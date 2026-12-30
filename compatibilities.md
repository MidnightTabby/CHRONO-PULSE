# Chrono-Pulse Go Helper Compatibility Specification

This document details the feature support, file format compatibility, metadata extraction capabilities, and integration matrix for the **Go Computation Engine (`chrono_pulse-helper.exe`)**.

---

## 1. Execution Modes & Processing Matrix

The Go Helper operates in two primary execution modes: **Self-Contained Mode** (native binary header parsers only, zero external dependencies) and **Enriched Mode** (supplements **Native** parsers using ExifTool, FFprobe, and FFmpeg via a 2-worker semaphore).

| Feature / Metadata Dimension | Self-Contained Mode (Native Parsers) | Enriched Mode (+ External Binaries) | Primary Source / Subsystem |
| :--- | :--- | :--- | :--- |
| **File Traversal & Progress** | **Native** `os.Walk` / Directory Scan | **Native** `os.Walk` / Directory Scan | `main.go` |
| **Atomic Sequence Control** | **Native** `seq.json` tracking | **Native** `seq.json` tracking | `main.go` |
| **File Signature & Mismatch** | **Native** magic byte validation (JPG, PNG, GIF, PDF) | **Native** magic byte validation | `main.go` |
| **Cryptographic Hashes** | SHA-256, XXHash64, Hybrid | SHA-256, XXHash64, Hybrid | `main.go` |
| **Image Resolution & Header** | JPG, PNG, HEIC, TIFF, WEBP, GIF, BMP, RAW | Enriched via ExifTool | `main.go` (Native Parsers) |
| **Exif & Camera Make/Model** | TIFF IFD, HEIC Exif, JPG Exif | Enriched via ExifTool | `main.go` / `runExiftoolEnrich` |
| **Editing Software Tag** | TIFF `0x0131`, PNG `tEXt`, MP4 encoder box | Enriched via ExifTool / FFprobe | `main.go` / **Native** & Subprocesses |
| **GPS Metadata Tag** | TIFF EXIF GPS IFD (`0x8825`/`0x8769`) | Enriched via ExifTool (`-GPSLatitude`, `-GPSLongitude`) | `main.go` / `runExiftoolEnrich` |
| **Video Resolution & Codec** | MP4, MOV, 3GP (avcC, colr, btrt) | Enriched via FFprobe (MKV, WebM, AVI, etc.) | `main.go` / `runFFprobeEnrich` |
| **Video Profile, Level & Tier** | **Native** H.264 avcC box / CodecTier inference | Enriched via FFprobe | `main.go` / `runFFprobeEnrich` |
| **Color Space & HDR Mode** | **Native** MP4 `colr` NCLX box | Enriched via FFprobe (ColorTrc, Primaries) | `main.go` / `runFFprobeEnrich` |
| **Audio Codec & Bitrate** | MP3, M4A, WAV (PCM, IEEE float, ALaw, uLaw) | Enriched via FFprobe (AAC, FLAC, OGG, OPUS) | `main.go` / `runFFprobeEnrich` |
| **Audio Loudness Analysis** | Not available (requires FFmpeg) | Enriched via FFmpeg `volumedetect` (Mean/Peak dB) | `audio_compat.go` / `runFFmpegAudio` |
| **Audio Spatial/Surround Tech** | Dolby Atmos & Dolby 5.1 tag inspection | Enriched stream metadata | `badges.go` |
| **ReplayGain Metadata** | ReplayGain track/album gain parsing | Enriched via FFprobe stream tags | `main.go` / `runFFprobeEnrich` |
| **ID3 & Filename Audio Tags** | ID3v2, MP3 Filename Regex | **Native** + Enriched metadata | `mp3_filename_parse.go` |
| **Filename Regex Timestamps** | 5-channel regex timestamp extraction | 5-channel regex timestamp extraction | `filename_parse.go` |
| **Timestamp Sync Status** | `LOCKED`, `PARTIAL`, `DRIFT` (RoleMask weighted) | `LOCKED`, `PARTIAL`, `DRIFT` | `main.go` |
| **MusicBrainz REST Query** | Read-Only REST API & Local JSON Cache | Read-Only REST API & Local JSON Cache | `musicbrainz.go` |
| **2000s Era Estimation** | **Native** DCF name/resolution/encoder scoring | **Native** DCF name/resolution/encoder scoring | `main.go` |
| **YouTube Readiness Badges** | Shorts (portrait), 1080p/4K/8K, CFR, 48kHz | Shorts, 1080p/4K/8K, CFR, 48kHz | `badges.go` / `main.go` |

---

## 2. Supported File Types & **Native** Parser Capabilities

| File Extension | File Category | **Native** Header Parsing Support | Extracted Metadata (Self-Contained) | Enriched Metadata Capabilities |
| :--- | :--- | :--- | :--- | :--- |
| `.jpg`, `.jpeg` | Image | **Native** (EXIF / TIFF IFD / SOF Marker) | Width, Height, Camera Model, Editing Software, Shoot/Create Date, GPS | Camera Make/Model fallback, EXIF Date verification via ExifTool |
| `.png` | Image | **Native** (IHDR, eXIf, tEXt chunks) | Width, Height, Software, Creation Date, EXIF block | ExifTool metadata fallback |
| `.heic`, `.heif`, `.avif` | Image | **Native** (ISOBMFF box tree: `ftyp`, `meta`, `iloc`, `ispe`, `Exif`) | Width, Height, Camera Model, Creation Date, EXIF TIFF block | ExifTool fallback for extended camera tags |
| `.tif`, `.tiff` | Image / RAW | **Native** (TIFF IFD0 / EXIF IFD) | Width, Height, Camera Model, Software, Creation Date, GPS | ExifTool fallback |
| `.webp` | Image | **Native** (RIFF chunks: `VP8`, `VP8L`, `VP8X`, `EXIF`) | Width, Height, EXIF TIFF payload | ExifTool fallback |
| `.gif` | Image | **Native** (Header `GIF87a`/`GIF89a`) | Width, Height | File signature validation |
| `.bmp` | Image | **Native** (DIB Header `BM`) | Width, Height | File signature validation |
| `.cr2`, `.nef`, `.arw`, `.dng` | RAW Image | **Native** (TIFF IFD Header) | Width, Height, Camera Model, Creation Date | ExifTool deep RAW metadata extraction |
| `.mp4`, `.m4v`, `.mov`, `.3gp` | Video / Container | **Native** (ISOBMFF box tree: `ftyp`, `mvhd`, `tkhd`, `colr`, `avcC`, `btrt`) | Width, Height, Duration, Video Codec, Profile/Level, Color Space, HDR Mode, Bitrate | FFprobe deep stream inspection (FPS, ColorTrc, Audio Codec) |
| `.mkv`, `.webm` | Video / Container | Extension & Subtype Classification | Subtype classification (`video/mkv`, `video/webm`), YouTube readiness | FFprobe full video/audio codec, duration, FPS, color space extraction |
| `.avi`, `.wmv`, `.flv`, `.ts`, `.mts`, `.m2ts` | Video | Extension Classification | Subtype classification | FFprobe full video/audio stream metadata enrichment |
| `.mpg`, `.mpeg` | Video | **Native** (MPEG-2 Program Stream headers) | Packet header classification | FFprobe stream inspection |
| `.mp3` | Audio | **Native** (ID3v2 preamble + MPEG sync frame scan + Regex filename parser) | ID3v2 tags, Bitrate, Sample Rate, Artist, Album, Title, Track#, Year | FFprobe tag enrichment, FFmpeg volume detection |
| `.m4a` | Audio | **Native** (MP4 container parser) | Audio bitrate, Duration, Sample rate | FFprobe stream inspection, FFmpeg volume detection |
| `.wav` | Audio | **Native** (RIFF `fmt` / `data` chunks) | Audio Codec (PCM, IEEE float, ALaw, uLaw), Sample Rate, Bitrate, Duration | FFprobe stream inspection, FFmpeg volume detection |
| `.aac`, `.flac`, `.ogg`, `.opus`, `.wma`, `.aiff`, `.alac` | Audio | Extension Classification | Subtype classification | FFprobe full audio codec, sample rate, bitrate, ReplayGain; FFmpeg volume detection |
| `.pdf` | Document | **Native** (Signature `%PDF`) | Extension mismatch verification, SHA256/XXHash/Hybrid hashes | File hash and sequence audit |
| `.doc`, `.docx`, `.xls`, `.xlsx`, `.ppt`, `.pptx`, `.txt`, `.md`, `.csv`, `.tsv`, `.json`, `.xml`, `.html` | Document | Extension Classification | Extension classification, SHA256/XXHash/Hybrid hashes | File hash and sequence audit |

---

## 3. Metadata Attribute Support Matrix (Go Helper Perspective)

This matrix consolidates all metadata attributes collected by the Go Helper, detailing whether each attribute is retrieved natively, via external tools, or through combined fallback evaluation.

| Metadata Group | Attribute Field | Supported in Go Helper | Detection Mechanism / Source |
| :--- | :--- | :---: | :--- |
| **Audit & State** | `scan_seq` | ✔ | Atomic sequence tracking via `seq.json` (`loadLastSeq` / `saveNextSeqAtomic`) |
| | `scan_datetime` | ✔ | System runtime local timestamp |
| | `sha256` / `xxhash` / `hybrid` | ✔ | **Native** crypto algorithms (`--sha256`, `--xxhash`, `--hybrid`) |
| | `ext_mismatch` | ✔ | Magic byte verification against extension |
| | `sync_status` / `skew_seconds` | ✔ | Multi-channel timestamp evaluation (`LOCKED`, `PARTIAL`, `DRIFT`) |
| **Media Dimensions** | `resolution` (Width x Height) | ✔ | **Native** parsers (JPG, PNG, HEIC, TIFF, WEBP, GIF, BMP, MP4, WAV) + FFprobe fallback |
| | `duration` | ✔ | **Native** MP4/WAV/MP3 duration calculation + FFprobe fallback |
| **Video Technicals** | `vcodec` | ✔ | **Native** MP4 `avcC` box + FFprobe stream inspection |
| | `vprofile` / `vlevel` | ✔ | **Native** MP4 `avcC` profile ID decoding + FFprobe inspection |
| | `codectier` | ✔ | **Native** inference (`Main Tier` / `High Tier` for HEVC/AV1) |
| | `vbitrate_kbps` | ✔ | **Native** MP4 `btrt` box / size-duration fallback + FFprobe |
| | `fps` | ✔ | Enriched via FFprobe `AvgFrameRate` / `RFrameRate` |
| | `colorspace` | ✔ | **Native** MP4 `colr` (NCLX) box + FFprobe `ColorSpace` / `ColorPrimaries` |
| | `hdrmode` | ✔ | **Native** MP4 `colr` box + FFprobe `ColorTrc` (HDR10, HLG, Dolby Vision, SDR) |
| **Audio Technicals** | `acodec` | ✔ | **Native** WAV `fmt` tag / MP4 / MP3 + FFprobe codec detection |
| | `abitrate_kbps` | ✔ | **Native** WAV `byteRate` / MP4 `btrt` / MP3 + FFprobe |
| | `asample_rate` | ✔ | **Native** WAV / MP3 + FFprobe `SampleRate` |
| | `replaygain_track` / `replaygain_album` | ✔ | Enriched via FFprobe stream/format tags (`HasReplayGain`) |
| | `measured_db` / `peak_db` / `audio_flag` | ✔ | Enriched via FFmpeg `volumedetect` (`MUTE-VOL`, `LOW-VOL`) |
| **Embedded ID Tags** | `artist`, `album`, `title` | ✔ | **Native** ID3v2 + MP3 Regex Filename Parser + AudioTags structure |
| | `track_number`, `year` | ✔ | **Native** ID3v2 + MP3 Regex Filename Parser |
| | `composer`, `lyricist` | ✔ | **Native** AudioTags metadata structure |
| **Device & Software** | `camera_model` (Writing Hardware) | ✔ | **Native** TIFF IFD tag `0x010F`/`0x0110` + ExifTool Make/Model fallback |
| | `editing_software` | ✔ | **Native** TIFF `0x0131` / PNG `tEXt` / MP4 encoder + ExifTool / FFprobe |
| | `has_gps` | ✔ | **Native** TIFF EXIF GPS IFD (`0x8825`/`0x8769`) + ExifTool fallback |
| **Timestamps (5-Channels)**| `tag_shooting_dt` | ✔ | Embedded capture time (`EXIF:DateTimeOriginal`) |
| | `tag_create_dt` | ✔ | Embedded creation time (`EXIF:CreateDate` / MP4 `creation_time`) |
| | `ext_create_dt` / `ext_modified_dt` | ✔ | Regex filename timestamp extraction |
| | `fs_create_dt` / `fs_modified_dt` | ✔ | File system allocation / modification timestamps |
| **Integrations & Badges** | `musicbrainz` Release Date | ✔ | Read-Only REST API lookup (`musicbrainz.go`) with local JSON cache |
| | `era_2000s` Estimation | ✔ | **Native** scoring based on DCF naming, aspect ratio, resolution, legacy encoders |
| | `feature_badges` | ✔ | Automated aggregation (`CP`, `RO`, `ARTIST`, `COMPOSER`, `exiftool`, `ffprobe`, `ffmpeg`, `MUTE-VOL`, `LOW-VOL`, `Atmos`, `Dolby 5.1`, `Dolby Vision`, `~2000s`, `cctv`, `dashcam`, `webCam`, `Shorts`, `MB:*`, `GPS`, `dup`) |
