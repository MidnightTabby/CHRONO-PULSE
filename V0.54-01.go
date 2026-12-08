package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf16"
)

const (
	helperVersion = "0.54-01"
	helperRelease = "0.54-01"

	maxSmallImageReadBytes = 32 * 1024 * 1024
	maxID3TagReadBytes     = 8 * 1024 * 1024
	maxMP4ScanDepth        = 10
	defaultExternalProcs   = 4
)

type KindMask uint32

const (
	KindMaskNone     KindMask = 0
	KindMaskImage    KindMask = 1 << 0
	KindMaskVideo    KindMask = 1 << 1
	KindMaskAudio    KindMask = 1 << 2
	KindMaskDocument KindMask = 1 << 3
	KindMaskFile     KindMask = 1 << 4
	KindMaskAll      KindMask = KindMaskImage | KindMaskVideo | KindMaskAudio | KindMaskDocument | KindMaskFile
)

type CandidateSource string

const (
	SourceShootTag     CandidateSource = "shoot_tag"
	SourceCreateTag    CandidateSource = "create_tag"
	SourceFilename     CandidateSource = "filename"
	SourceFSCreate     CandidateSource = "fs_create"
	SourceFSModified   CandidateSource = "fs_modified"
	SourceStartPlusDur CandidateSource = "start_plus_duration"
)

type KindBenefitProfile struct {
	TargetMask         KindMask
	StartShootScore    int
	StartCreateScore   int
	StartFilenameScore int
	StartFSCreateScore int
	StartFSModScore    int

	EndPlusDurScore     int
	EndFilenameScore    int
	EndCreateTagScore   int
	EndFSModScore       int
	EndFSCreateScore    int
	EndFilenameWithDurP int
}

type DateCandidate struct {
	Source CandidateSource
	Time   time.Time
	Score  int
}

type FeatureBadge struct {
	Code    string `json:"code"`
	Tooltip string `json:"tooltip"`
}

type DateField struct {
	Text   string `json:"text"`
	Source string `json:"source"`
}

type AuditInfo struct {
	SyncStatus   string `json:"sync_status"`
	PrimaryEpoch int64  `json:"primary_epoch"`
	SkewSeconds  int64  `json:"skew_seconds"`
}

type FsEvalInfo struct {
	SyncState                string `json:"sync_state"`
	PrimeCandidateCreateDt   string `json:"prime_candidate_create_dt"`
	PrimeCandidateModifiedDt string `json:"prime_candidate_modified_dt"`
}

type ExtMismatchInfo struct {
	Status string `json:"status,omitempty"`
	Format string `json:"format,omitempty"`
}

type MediaInfo struct {
	Kind       string `json:"kind"`
	Subtype    string `json:"subtype"`
	Codec      string `json:"codec"`
	Resolution string `json:"resolution"`
	Duration   string `json:"duration"`
	HasGPS     bool   `json:"has_gps"`
}

type AudioTagsInfo struct {
	Title         string         `json:"title,omitempty"`
	Artist        string         `json:"artist,omitempty"`
	Album         string         `json:"album,omitempty"`
	Date          string         `json:"date,omitempty"`
	Comment       string         `json:"comment,omitempty"`
	Encoder       string         `json:"encoder,omitempty"`
	HasAlbumArt   bool           `json:"has_album_art,omitempty"`
	HasAtmos      bool           `json:"has_atmos,omitempty"`
	AtmosSource   string         `json:"atmos_source,omitempty"`
	HasDolby51    bool           `json:"has_dolby_51,omitempty"`
	Dolby51Source string         `json:"dolby_51_source,omitempty"`
	Badges        []FeatureBadge `json:"badges,omitempty"`
}

type TagDates struct {
	ShootingDt      DateField `json:"shooting_dt"`
	CreateDt        DateField `json:"create_dt"`
	WritingHardware string    `json:"writing_hardware"`
	EditingSoftware string    `json:"editing_software"`
}

type ExternalDates struct {
	CreateDt   DateField `json:"create_dt"`
	ModifiedDt DateField `json:"modified_dt"`
}

type FsDates struct {
	CreateDt   DateField `json:"create_dt"`
	ModifiedDt DateField `json:"modified_dt"`
}

type DashboardInfo struct {
	FullName        string `json:"full_name"`
	Container       string `json:"container"`
	SizeMB          string `json:"size_mb"`
	Resolution      string `json:"resolution"`
	Duration        string `json:"duration"`
	FPS             string `json:"fps"`
	VCodec          string `json:"v_codec"`
	VProfile        string `json:"v_profile,omitempty"`
	CodecTier       string `json:"codec_tier,omitempty"`
	VLevel          string `json:"v_level,omitempty"`
	VBitrateKbps    string `json:"v_bitrate_kbps"`
	ColorSpace      string `json:"color_space"`
	HDRMode         string `json:"hdr_mode"`
	ACodec          string `json:"a_codec"`
	ABitrateKbps    string `json:"a_bitrate_kbps"`
	ASampleRate     string `json:"a_sample_rate"`
	HasReplayGain   string `json:"has_replay_gain"`
	ReplayGainTrack string `json:"replay_gain_track"`
	ReplayGainAlbum string `json:"replay_gain_album"`
	MeasuredDB      string `json:"measured_db"`
	PeakDB          string `json:"peak_db"`
	AudioFlag       string `json:"audio_flag"`
	YTReadyMode     string `json:"yt_ready_mode"`
	YTProgressive   string `json:"yt_progressive"`
	YTCFR           string `json:"yt_cfr"`
	YTAudio48k      string `json:"yt_audio_48k"`
	CameraModel     string `json:"camera_model"`
	EditingSoftware string `json:"editing_software"`
	HasGPS          bool   `json:"has_gps"`
}

type MediaItem struct {
	FileName      string           `json:"file_name"`
	FullName      string           `json:"full_name"`
	Path          string           `json:"path"`
	SHA256        string           `json:"sha256,omitempty"`
	HasGPS        bool             `json:"has_gps"`
	ExtMismatch   *ExtMismatchInfo `json:"ext_mismatch,omitempty"`
	FeatureBadges []FeatureBadge   `json:"feature_badges,omitempty"`
	Audit         AuditInfo        `json:"audit"`
	FsEval        FsEvalInfo       `json:"fs_eval"`
	Media         MediaInfo        `json:"media"`
	AudioTags     AudioTagsInfo    `json:"audio_tags"`
	Tag           TagDates         `json:"tag"`
	External      ExternalDates    `json:"external"`
	FS            FsDates          `json:"fs"`
	Dashboard     DashboardInfo    `json:"dashboard"`
}

var (
	reDateFull14    = regexp.MustCompile(`(?:^|[^0-9])(19\d{2}|20\d{2})[-_.年/]?(0[1-9]|1[0-2])[-_.月/]?(0[1-9]|[12]\d|3[01])日?[-_T\s]?([01]\d|2[0-3])[-_.時hH:]?([0-5]\d)[-_.分mM:]?([0-5]\d)秒?[sS]?(?:[._]\d{1,4})?(?:[+-]\d{2}:?\d{2}|Z|z)?(?:[^0-9]|$)`)
	reMonthNameTime = regexp.MustCompile(`(?i)(?:^|[^a-z0-9])(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[-_. ]?(0[1-9]|[12]\d|3[01])[-_. ,]+(19\d{2}|20\d{2})[-_T\s]+([01]\d|2[0-3])[-_.時hH:]?([0-5]\d)[-_.分mM:]?([0-5]\d)秒?[sS]?(?:[^0-9]|$)`)
	reDayMonthTime  = regexp.MustCompile(`(?i)(?:^|[^a-z0-9])(0[1-9]|[12]\d|3[01])[-_. ]?(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[-_. ,]+(19\d{2}|20\d{2})[-_T\s]+([01]\d|2[0-3])[-_.時hH:]?([0-5]\d)[-_.分mM:]?([0-5]\d)秒?[sS]?(?:[^0-9]|$)`)
	reMDYFull14     = regexp.MustCompile(`(?:^|[^0-9])(0[1-9]|1[0-2])[-_./]?(0[1-9]|[12]\d|3[01])[-_./]?(19\d{2}|20\d{2})[-_T\s]+([01]\d|2[0-3])[-_.時hH:]?([0-5]\d)[-_.分mM:]?([0-5]\d)秒?[sS]?(?:[^0-9]|$)`)
	reDateYYFull12  = regexp.MustCompile(`(?:^|[^0-9])(\d{2})[-_./]?(0[1-9]|1[0-2])[-_./]?(0[1-9]|[12]\d|3[01])[-_T\s]+([01]\d|2[0-3])[-_.時hH:]?([0-5]\d)[-_.分mM:]?([0-5]\d)秒?[sS]?(?:[^0-9]|$)`)

	reDateYMD8      = regexp.MustCompile(`(?:^|[^0-9])(19\d{2}|20\d{2})[-_.年/]?(0[1-9]|1[0-2])[-_.月/]?(0[1-9]|[12]\d|3[01])日?(?:[^0-9]|$)`)
	reMonthNameDate = regexp.MustCompile(`(?i)(?:^|[^a-z0-9])(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[-_. ]?(0[1-9]|[12]\d|3[01])[-_. ,]+(19\d{2}|20\d{2})(?:[^0-9]|$)`)
	reDayMonthDate  = regexp.MustCompile(`(?i)(?:^|[^a-z0-9])(0[1-9]|[12]\d|3[01])[-_. ]?(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[-_. ,]+(19\d{2}|20\d{2})(?:[^0-9]|$)`)
	reDateMDY8      = regexp.MustCompile(`(?:^|[^0-9])(0[1-9]|1[0-2])[-_./](0[1-9]|[12]\d|3[01])[-_./](19\d{2}|20\d{2})(?:[^0-9]|$)`)

	reUnixMilli13 = regexp.MustCompile(`(?:^|[^0-9])(1[4-9]\d{11}|20\d{11})(?:[^0-9]|$)`)
	reUnixSec10   = regexp.MustCompile(`(?:^|[^0-9])(1[4-9]\d{8}|20\d{8})(?:[^0-9]|$)`)

	reMeanVol = regexp.MustCompile(`mean_volume:\s*([-\d.]+)\s*dB`)
	reMaxVol  = regexp.MustCompile(`max_volume:\s*([-\d.]+)\s*dB`)

	ffprobeAvailableOnce sync.Once
	hasFFprobeBin        bool
	ffmpegAvailableOnce  sync.Once
	hasFFmpegBin         bool
)

func kindToMask(kind string) KindMask {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "image":
		return KindMaskImage
	case "video":
		return KindMaskVideo
	case "audio":
		return KindMaskAudio
	case "document":
		return KindMaskDocument
	default:
		return KindMaskFile
	}
}

func defaultBenefitProfile(kind string) KindBenefitProfile {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "image":
		return KindBenefitProfile{
			TargetMask:          KindMaskImage,
			StartShootScore:     120,
			StartCreateScore:    90,
			StartFilenameScore:  75,
			StartFSCreateScore:  25,
			StartFSModScore:     35,
			EndPlusDurScore:     60,
			EndFilenameScore:    50,
			EndCreateTagScore:   55,
			EndFSModScore:       70,
			EndFSCreateScore:    20,
			EndFilenameWithDurP: -65,
		}
	case "video":
		return KindBenefitProfile{
			TargetMask:          KindMaskVideo,
			StartShootScore:     100,
			StartCreateScore:    105,
			StartFilenameScore:  85,
			StartFSCreateScore:  25,
			StartFSModScore:     35,
			EndPlusDurScore:     115,
			EndFilenameScore:    65,
			EndCreateTagScore:   50,
			EndFSModScore:       60,
			EndFSCreateScore:    20,
			EndFilenameWithDurP: -70,
		}
	case "audio":
		return KindBenefitProfile{
			TargetMask:          KindMaskAudio,
			StartShootScore:     80,
			StartCreateScore:    95,
			StartFilenameScore:  85,
			StartFSCreateScore:  25,
			StartFSModScore:     40,
			EndPlusDurScore:     110,
			EndFilenameScore:    60,
			EndCreateTagScore:   45,
			EndFSModScore:       65,
			EndFSCreateScore:    20,
			EndFilenameWithDurP: -70,
		}
	default:
		return KindBenefitProfile{
			TargetMask:          KindMaskAll,
			StartShootScore:     90,
			StartCreateScore:    90,
			StartFilenameScore:  80,
			StartFSCreateScore:  30,
			StartFSModScore:     40,
			EndPlusDurScore:     95,
			EndFilenameScore:    55,
			EndCreateTagScore:   50,
			EndFSModScore:       65,
			EndFSCreateScore:    25,
			EndFilenameWithDurP: -60,
		}
	}
}

func pickBestCandidate(cands []DateCandidate) (DateCandidate, bool) {
	if len(cands) == 0 {
		return DateCandidate{}, false
	}
	best := cands[0]
	for _, c := range cands[1:] {
		if c.Time.IsZero() {
			continue
		}
		if best.Time.IsZero() || c.Score > best.Score {
			best = c
		}
	}
	if best.Time.IsZero() {
		return DateCandidate{}, false
	}
	return best, true
}

func resolveStartAndEndCandidates(
	kind string,
	tagShoot time.Time,
	tagCreate time.Time,
	extCreate time.Time,
	extMod time.Time,
	fsCreate time.Time,
	fsMod time.Time,
	durationSec float64,
) (primeCreate time.Time, primeMod time.Time, startSrc CandidateSource, endSrc CandidateSource) {
	mask := kindToMask(kind)
	prof := defaultBenefitProfile(kind)
	active := (prof.TargetMask & mask) != 0

	var startCands []DateCandidate
	addStart := func(src CandidateSource, t time.Time, score int) {
		if t.IsZero() {
			return
		}
		if !active {
			score = 10
		}
		startCands = append(startCands, DateCandidate{
			Source: src,
			Time:   t,
			Score:  score,
		})
	}

	addStart(SourceShootTag, tagShoot, prof.StartShootScore)
	addStart(SourceCreateTag, tagCreate, prof.StartCreateScore)
	addStart(SourceFilename, extCreate, prof.StartFilenameScore)
	addStart(SourceFSCreate, fsCreate, prof.StartFSCreateScore)
	addStart(SourceFSModified, fsMod, prof.StartFSModScore)

	bestStart, okStart := pickBestCandidate(startCands)
	if !okStart {
		primeCreate = fsCreate
		startSrc = SourceFSCreate
	} else {
		primeCreate = bestStart.Time
		startSrc = bestStart.Source
	}

	var endCands []DateCandidate
	hasValidDuration := durationSec > 0 && !math.IsNaN(durationSec) && !math.IsInf(durationSec, 0)

	addEnd := func(src CandidateSource, t time.Time, baseScore int) {
		if t.IsZero() {
			return
		}
		score := baseScore
		if !active {
			score = 10
		}
		if src == startSrc && src != SourceStartPlusDur {
			score -= 35
		}
		endCands = append(endCands, DateCandidate{
			Source: src,
			Time:   t,
			Score:  score,
		})
	}

	if hasValidDuration {
		durEnd := primeCreate.Add(time.Duration(math.Round(durationSec * float64(time.Second))))
		addEnd(SourceStartPlusDur, durEnd, prof.EndPlusDurScore)
	}

	if !extMod.IsZero() {
		fnEndScore := prof.EndFilenameScore
		if hasValidDuration {
			fnEndScore += prof.EndFilenameWithDurP
		}
		addEnd(SourceFilename, extMod, fnEndScore)
	}

	addEnd(SourceCreateTag, tagCreate, prof.EndCreateTagScore)
	addEnd(SourceFSModified, fsMod, prof.EndFSModScore)
	addEnd(SourceFSCreate, fsCreate, prof.EndFSCreateScore)

	bestEnd, okEnd := pickBestCandidate(endCands)
	if !okEnd {
		primeMod = fsMod
		endSrc = SourceFSModified
	} else {
		primeMod = bestEnd.Time
		endSrc = bestEnd.Source
	}

	return primeCreate, primeMod, startSrc, endSrc
}

func evaluateSyncStatus(
	kind string,
	tagShoot time.Time,
	tagCreate time.Time,
	extCreate time.Time,
	fsCreate time.Time,
	fsMod time.Time,
	tol int64,
) (syncStatus string, skew int64) {
	syncStatus = "DRIFT"

	var refTag time.Time
	if !tagShoot.IsZero() {
		refTag = tagShoot
	} else if !tagCreate.IsZero() {
		refTag = tagCreate
	}

	if !refTag.IsZero() {
		diffCreate := absInt64(refTag.Unix() - fsCreate.Unix())
		diffMod := absInt64(refTag.Unix() - fsMod.Unix())
		skew = diffCreate

		createOK := diffCreate <= tol
		modOK := diffMod <= tol

		if createOK && modOK {
			syncStatus = "LOCKED"
		} else if createOK || modOK {
			syncStatus = "PARTIAL"
		} else {
			syncStatus = "DRIFT"
		}
		return syncStatus, skew
	}

	if !extCreate.IsZero() {
		diffCreate := absInt64(extCreate.Unix() - fsCreate.Unix())
		skew = diffCreate
		if diffCreate <= tol {
			syncStatus = "PARTIAL"
		} else {
			syncStatus = "DRIFT"
		}
		return syncStatus, skew
	}

	_ = kind
	diffFs := absInt64(fsCreate.Unix() - fsMod.Unix())
	skew = diffFs
	if diffFs <= tol {
		syncStatus = "LOCKED"
	} else {
		syncStatus = "PARTIAL"
	}
	return syncStatus, skew
}

func calcFileSHA256(f *os.File) string {
	if f == nil {
		return ""
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return ""
	}
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return ""
	}
	return hex.EncodeToString(h.Sum(nil))
}

func hasFFprobe() bool {
	ffprobeAvailableOnce.Do(func() {
		_, err := exec.LookPath("ffprobe")
		hasFFprobeBin = (err == nil)
	})
	return hasFFprobeBin
}

func hasFFmpeg() bool {
	ffmpegAvailableOnce.Do(func() {
		_, err := exec.LookPath("ffmpeg")
		hasFFmpegBin = (err == nil)
	})
	return hasFFmpegBin
}

func parseMonthAbbrev(m string) int {
	switch strings.ToLower(strings.TrimSpace(m)) {
	case "jan":
		return 1
	case "feb":
		return 2
	case "mar":
		return 3
	case "apr":
		return 4
	case "may":
		return 5
	case "jun":
		return 6
	case "jul":
		return 7
	case "aug":
		return 8
	case "sep":
		return 9
	case "oct":
		return 10
	case "nov":
		return 11
	case "dec":
		return 12
	default:
		return 0
	}
}

func getFileCreateTime(info os.FileInfo, fallback time.Time) time.Time {
	if info == nil {
		return fallback
	}
	if !info.ModTime().IsZero() {
		return fallback
	}
	return fallback
}

func formatLocalTime(t time.Time) string {
	if t.IsZero() {
		return "n/a"
	}
	return t.Local().Format("2006-01-02 15:04:05")
}

func absInt64(v int64) int64 {
	if v < 0 {
		return -v
	}
	return v
}

func formatDuration(sec float64) string {
	if sec <= 0 || math.IsNaN(sec) || math.IsInf(sec, 0) {
		return "n/a"
	}
	total := int(math.Round(sec))
	h := total / 3600
	m := (total % 3600) / 60
	s := total % 60
	if h > 0 {
		return fmt.Sprintf("%02d:%02d:%02d", h, m, s)
	}
	return fmt.Sprintf("%02d:%02d", m, s)
}

func resolveYouTubeTierLabel(width, height int, isProgressive bool) string {
	if width <= 0 || height <= 0 || !isProgressive {
		return ""
	}
	h := height
	switch {
	case h >= 4320 || width >= 7680:
		return "4320p (8K)"
	case h >= 2160 || width >= 3840:
		return "2160p (4K)"
	case h >= 1440 || width >= 2560:
		return "1440p (2K)"
	case h >= 1080 || width >= 1920:
		return "1080p"
	case h >= 720 || width >= 1280:
		return "720p"
	case h >= 480:
		return "480p"
	case h >= 360:
		return "360p"
	case h >= 240:
		return "240p"
	case h >= 144:
		return "144p"
	default:
		return ""
	}
}

func inferCodecTier(vCodec, vProfile string) string {
	vc := strings.ToLower(strings.TrimSpace(vCodec))
	vp := strings.ToLower(strings.TrimSpace(vProfile))
	if strings.Contains(vc, "hevc") || strings.Contains(vc, "h.265") || strings.Contains(vc, "h265") || strings.Contains(vc, "av1") || strings.Contains(vc, "av01") {
		if strings.Contains(vp, "high tier") {
			return "High Tier"
		}
		return "Main Tier"
	}
	return ""
}

func classifyKindByExt(ext string) (string, string) {
	e := strings.ToLower(strings.TrimPrefix(ext, "."))
	switch e {
	case "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "ts", "mts", "m2ts", "3gp", "mpg", "mpeg":
		return "video", e
	case "jpg", "jpeg", "png", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "avif", "raw", "cr2", "nef", "arw", "dng":
		return "image", e
	case "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "wma", "aiff", "aif", "alac":
		return "audio", e
	case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "csv", "tsv", "json", "xml", "html", "htm":
		return "document", e
	default:
		if e == "" {
			return "file", "unknown"
		}
		return "file", e
	}
}

func detectSignatureByHeader(head []byte) (kind string, format string, ok bool) {
	if len(head) < 4 {
		return "", "", false
	}
	if len(head) >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF {
		return "image", "JPEG", true
	}
	if len(head) >= 8 && bytes.Equal(head[:8], []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}) {
		return "image", "PNG", true
	}
	if len(head) >= 6 && (bytes.Equal(head[:6], []byte("GIF87a")) || bytes.Equal(head[:6], []byte("GIF89a"))) {
		return "image", "GIF", true
	}
	if len(head) >= 2 && head[0] == 'B' && head[1] == 'M' {
		return "image", "BMP", true
	}
	if len(head) >= 12 && bytes.Equal(head[:4], []byte("RIFF")) && bytes.Equal(head[8:12], []byte("WEBP")) {
		return "image", "WEBP", true
	}
	if len(head) >= 12 && bytes.Equal(head[:4], []byte("RIFF")) && bytes.Equal(head[8:12], []byte("WAVE")) {
		return "audio", "WAV", true
	}
	if len(head) >= 12 && bytes.Equal(head[:4], []byte("RIFF")) && bytes.Equal(head[8:12], []byte("AVI ")) {
		return "video", "AVI", true
	}
	if len(head) >= 4 && bytes.Equal(head[:4], []byte("fLaC")) {
		return "audio", "FLAC", true
	}
	if len(head) >= 4 && bytes.Equal(head[:4], []byte("OggS")) {
		return "audio", "OGG", true
	}
	if len(head) >= 3 && bytes.Equal(head[:3], []byte("ID3")) {
		return "audio", "MP3", true
	}
	if len(head) >= 2 && head[0] == 0xFF && (head[1]&0xE0) == 0xE0 {
		return "audio", "MP3", true
	}
	if len(head) >= 4 && bytes.Equal(head[:4], []byte{0x1A, 0x45, 0xDF, 0xA3}) {
		if bytes.Contains(head, []byte("webm")) {
			return "video", "WEBM", true
		}
		return "video", "MKV", true
	}
	if len(head) >= 5 && bytes.Equal(head[:5], []byte("%PDF-")) {
		return "document", "PDF", true
	}
	if len(head) >= 12 && bytes.Equal(head[4:8], []byte("ftyp")) {
		brand := string(head[8:12])
		switch brand {
		case "qt  ":
			return "video", "MOV", true
		case "M4A ", "M4B ":
			return "audio", "M4A", true
		case "heic", "heix", "hevc", "hevx", "mif1":
			return "image", "HEIC", true
		case "avif", "avis":
			return "image", "AVIF", true
		default:
			return "video", "MP4", true
		}
	}
	return "", "", false
}

func checkExtensionMismatch(ext string, head []byte) *ExtMismatchInfo {
	e := strings.ToLower(strings.TrimPrefix(ext, "."))
	if e == "" {
		return nil
	}
	expectedKind, _ := classifyKindByExt(e)
	if expectedKind == "file" {
		return nil
	}
	actualKind, actualFmt, ok := detectSignatureByHeader(head)
	if !ok {
		if expectedKind == "video" || expectedKind == "image" || expectedKind == "audio" || e == "pdf" {
			return &ExtMismatchInfo{
				Status: "UNKNOWN_SIGNATURE",
				Format: "unknown",
			}
		}
		return nil
	}
	if actualKind != expectedKind {
		return &ExtMismatchInfo{
			Status: "MISMATCH",
			Format: fmt.Sprintf("Ext=.%s (%s) vs Actual=%s (%s)", e, expectedKind, actualFmt, actualKind),
		}
	}
	return nil
}

func findNonOverlappingMatches(re *regexp.Regexp, s string) [][]int {
	var out [][]int
	offset := 0
	for offset < len(s) {
		loc := re.FindStringSubmatchIndex(s[offset:])
		if len(loc) < 4 {
			break
		}
		shifted := make([]int, len(loc))
		for i, v := range loc {
			if v >= 0 {
				shifted[i] = v + offset
			} else {
				shifted[i] = -1
			}
		}
		out = append(out, shifted)

		nextOffset := shifted[3]
		if nextOffset <= offset {
			nextOffset = offset + 1
		}
		offset = nextOffset
	}
	return out
}

func parseFilenameTimes(baseName string) (time.Time, time.Time) {
	loc := time.Local
	type indexedTime struct {
		pos int
		t   time.Time
	}
	var indexed []indexedTime

	addMatch := func(pos, y, mo, d, h, mi, s int) {
		if mo < 1 || mo > 12 || d < 1 || d > 31 || h < 0 || h > 23 || mi < 0 || mi > 59 || s < 0 || s > 59 {
			return
		}
		t := time.Date(y, time.Month(mo), d, h, mi, s, 0, loc)
		if t.Year() == y && int(t.Month()) == mo && t.Day() == d {
			indexed = append(indexed, indexedTime{pos: pos, t: t})
		}
	}

	for _, idx := range findNonOverlappingMatches(reDateFull14, baseName) {
		y, _ := strconv.Atoi(baseName[idx[2]:idx[3]])
		mo, _ := strconv.Atoi(baseName[idx[4]:idx[5]])
		d, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
		h, _ := strconv.Atoi(baseName[idx[8]:idx[9]])
		mi, _ := strconv.Atoi(baseName[idx[10]:idx[11]])
		s, _ := strconv.Atoi(baseName[idx[12]:idx[13]])
		addMatch(idx[2], y, mo, d, h, mi, s)
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reMonthNameTime, baseName) {
			mo := parseMonthAbbrev(baseName[idx[2]:idx[3]])
			d, _ := strconv.Atoi(baseName[idx[4]:idx[5]])
			y, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
			h, _ := strconv.Atoi(baseName[idx[8]:idx[9]])
			mi, _ := strconv.Atoi(baseName[idx[10]:idx[11]])
			s, _ := strconv.Atoi(baseName[idx[12]:idx[13]])
			addMatch(idx[2], y, mo, d, h, mi, s)
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reDayMonthTime, baseName) {
			d, _ := strconv.Atoi(baseName[idx[2]:idx[3]])
			mo := parseMonthAbbrev(baseName[idx[4]:idx[5]])
			y, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
			h, _ := strconv.Atoi(baseName[idx[8]:idx[9]])
			mi, _ := strconv.Atoi(baseName[idx[10]:idx[11]])
			s, _ := strconv.Atoi(baseName[idx[12]:idx[13]])
			addMatch(idx[2], y, mo, d, h, mi, s)
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reMDYFull14, baseName) {
			mo, _ := strconv.Atoi(baseName[idx[2]:idx[3]])
			d, _ := strconv.Atoi(baseName[idx[4]:idx[5]])
			y, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
			h, _ := strconv.Atoi(baseName[idx[8]:idx[9]])
			mi, _ := strconv.Atoi(baseName[idx[10]:idx[11]])
			s, _ := strconv.Atoi(baseName[idx[12]:idx[13]])
			addMatch(idx[2], y, mo, d, h, mi, s)
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reDateYYFull12, baseName) {
			yy, _ := strconv.Atoi(baseName[idx[2]:idx[3]])
			mo, _ := strconv.Atoi(baseName[idx[4]:idx[5]])
			d, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
			h, _ := strconv.Atoi(baseName[idx[8]:idx[9]])
			mi, _ := strconv.Atoi(baseName[idx[10]:idx[11]])
			s, _ := strconv.Atoi(baseName[idx[12]:idx[13]])
			addMatch(idx[2], 2000+yy, mo, d, h, mi, s)
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reDateYMD8, baseName) {
			y, _ := strconv.Atoi(baseName[idx[2]:idx[3]])
			mo, _ := strconv.Atoi(baseName[idx[4]:idx[5]])
			d, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
			addMatch(idx[2], y, mo, d, 0, 0, 0)
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reMonthNameDate, baseName) {
			mo := parseMonthAbbrev(baseName[idx[2]:idx[3]])
			d, _ := strconv.Atoi(baseName[idx[4]:idx[5]])
			y, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
			addMatch(idx[2], y, mo, d, 0, 0, 0)
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reDayMonthDate, baseName) {
			d, _ := strconv.Atoi(baseName[idx[2]:idx[3]])
			mo := parseMonthAbbrev(baseName[idx[4]:idx[5]])
			y, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
			addMatch(idx[2], y, mo, d, 0, 0, 0)
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reDateMDY8, baseName) {
			mo, _ := strconv.Atoi(baseName[idx[2]:idx[3]])
			d, _ := strconv.Atoi(baseName[idx[4]:idx[5]])
			y, _ := strconv.Atoi(baseName[idx[6]:idx[7]])
			addMatch(idx[2], y, mo, d, 0, 0, 0)
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reUnixMilli13, baseName) {
			ms, err := strconv.ParseInt(baseName[idx[2]:idx[3]], 10, 64)
			if err == nil && ms >= 946684800000 && ms <= 4102444800000 {
				t := time.UnixMilli(ms).In(loc)
				indexed = append(indexed, indexedTime{pos: idx[2], t: t})
			}
		}
	}

	if len(indexed) == 0 {
		for _, idx := range findNonOverlappingMatches(reUnixSec10, baseName) {
			sec, err := strconv.ParseInt(baseName[idx[2]:idx[3]], 10, 64)
			if err == nil && sec >= 946684800 && sec <= 4102444800 {
				t := time.Unix(sec, 0).In(loc)
				indexed = append(indexed, indexedTime{pos: idx[2], t: t})
			}
		}
	}

	if len(indexed) == 0 {
		return time.Time{}, time.Time{}
	}

	sort.Slice(indexed, func(i, j int) bool {
		return indexed[i].pos < indexed[j].pos
	})

	var unique []time.Time
	for _, it := range indexed {
		if len(unique) == 0 || !unique[len(unique)-1].Equal(it.t) {
			unique = append(unique, it.t)
		}
	}

	if len(unique) == 1 {
		return unique[0], time.Time{}
	}
	return unique[0], unique[len(unique)-1]
}

type nativeMeta struct {
	ShootTime       time.Time
	CreateTime      time.Time
	CameraModel     string
	EditingSoftware string
	Width           int
	Height          int
	DurationSec     float64
	FPS             float64
	VCodec          string
	VProfile        string
	CodecTier       string
	VLevel          string
	VBitrateKbps    float64
	ColorSpace      string
	HDRMode         string
	ACodec          string
	ABitrateKbps    float64
	ASampleRate     int
	HasReplayGain   bool
	ReplayGainTrack string
	ReplayGainAlbum string
	HasGPS          bool
	AudioTags       AudioTagsInfo
}

func parseExifDateStr(s string) time.Time {
	s = strings.TrimSpace(strings.Trim(s, "\x00"))
	if len(s) < 10 {
		return time.Time{}
	}
	s = strings.ReplaceAll(s, "/", "-")
	if len(s) >= 19 && s[4] == ':' && s[7] == ':' {
		s = s[:4] + "-" + s[5:7] + "-" + s[8:]
	}
	layouts := []string{
		"2006-01-02 15:04:05-07:00",
		"2006-01-02 15:04:05Z07:00",
		"2006-01-02 15:04:05",
		"2006-01-02T15:04:05-07:00",
		"2006-01-02T15:04:05Z",
		"2006-01-02T15:04:05",
		"2006-01-02",
	}
	for _, l := range layouts {
		if t, err := time.ParseInLocation(l, s, time.Local); err == nil {
			if t.Year() >= 1970 && t.Year() <= 2100 {
				return t
			}
		}
	}
	return time.Time{}
}

func readUint16(b []byte, le bool) uint16 {
	if le {
		return binary.LittleEndian.Uint16(b)
	}
	return binary.BigEndian.Uint16(b)
}

func readUint32(b []byte, le bool) uint32 {
	if le {
		return binary.LittleEndian.Uint32(b)
	}
	return binary.BigEndian.Uint32(b)
}

func parseTIFFBytes(data []byte, meta *nativeMeta) {
	if len(data) < 8 {
		return
	}
	var le bool
	if data[0] == 'I' && data[1] == 'I' {
		le = true
	} else if data[0] == 'M' && data[1] == 'M' {
		le = false
	} else {
		return
	}
	if readUint16(data[2:4], le) != 42 {
		return
	}
	ifd0Off := int(readUint32(data[4:8], le))
	visited := make(map[int]bool)

	var makeStr, modelStr string

	var walkIFD func(off int, depth int)
	walkIFD = func(off int, depth int) {
		if depth > 6 || off <= 0 || off+2 > len(data) || visited[off] {
			return
		}
		visited[off] = true
		count := int(readUint16(data[off:off+2], le))
		pos := off + 2
		for i := 0; i < count; i++ {
			if pos+12 > len(data) {
				break
			}
			tag := readUint16(data[pos:pos+2], le)
			typ := readUint16(data[pos+2:pos+4], le)
			cnt := int(readUint32(data[pos+4:pos+8], le))
			valBytes := data[pos+8 : pos+12]
			pos += 12

			typeSize := 1
			switch typ {
			case 3, 8:
				typeSize = 2
			case 4, 9, 11:
				typeSize = 4
			case 5, 10, 12:
				typeSize = 8
			}
			totalLen := cnt * typeSize
			var raw []byte
			if totalLen <= 4 {
				raw = valBytes[:totalLen]
			} else {
				valOff := int(readUint32(valBytes, le))
				if valOff > 0 && valOff+totalLen <= len(data) {
					raw = data[valOff : valOff+totalLen]
				}
			}

			readIntVal := func() int {
				if typ == 3 && len(raw) >= 2 {
					return int(readUint16(raw, le))
				}
				if typ == 4 && len(raw) >= 4 {
					return int(readUint32(raw, le))
				}
				return 0
			}

			switch tag {
			case 0x0100: // ImageWidth
				if w := readIntVal(); w > 0 && meta.Width == 0 {
					meta.Width = w
				}
			case 0x0101: // ImageLength
				if h := readIntVal(); h > 0 && meta.Height == 0 {
					meta.Height = h
				}
			case 0x010F: // Make
				if len(raw) > 0 {
					makeStr = strings.TrimSpace(strings.Trim(string(raw), "\x00"))
				}
			case 0x0110: // Model
				if len(raw) > 0 {
					modelStr = strings.TrimSpace(strings.Trim(string(raw), "\x00"))
				}
			case 0x0131: // Software
				if len(raw) > 0 && meta.EditingSoftware == "" {
					meta.EditingSoftware = strings.TrimSpace(strings.Trim(string(raw), "\x00"))
				}
			case 0x0132: // DateTime
				if len(raw) > 0 && meta.CreateTime.IsZero() {
					meta.CreateTime = parseExifDateStr(string(raw))
				}
			case 0x9003: // DateTimeOriginal
				if len(raw) > 0 {
					if t := parseExifDateStr(string(raw)); !t.IsZero() {
						meta.ShootTime = t
					}
				}
			case 0x9004: // CreateDate / DateTimeDigitized
				if len(raw) > 0 {
					if t := parseExifDateStr(string(raw)); !t.IsZero() {
						meta.CreateTime = t
					}
				}
			case 0xA002: // ExifImageWidth
				if w := readIntVal(); w > 0 {
					meta.Width = w
				}
			case 0xA003: // ExifImageHeight
				if h := readIntVal(); h > 0 {
					meta.Height = h
				}
			case 0x8769: // ExifIFDPointer
				if sub := readIntVal(); sub > 0 {
					walkIFD(sub, depth+1)
				}
			case 0x8825: // GPSInfoIFDPointer
				if sub := readIntVal(); sub > 0 {
					meta.HasGPS = true
				}
			}
		}
	}

	walkIFD(ifd0Off, 0)
	if makeStr != "" || modelStr != "" {
		if makeStr != "" && modelStr != "" && !strings.HasPrefix(strings.ToLower(modelStr), strings.ToLower(makeStr)) {
			meta.CameraModel = makeStr + " " + modelStr
		} else if modelStr != "" {
			meta.CameraModel = modelStr
		} else {
			meta.CameraModel = makeStr
		}
	}
}

func parseJPEGFile(f *os.File, size int64, meta *nativeMeta) {
	if size <= 4 {
		return
	}
	readLen := size
	if readLen > maxSmallImageReadBytes {
		readLen = maxSmallImageReadBytes
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	buf := make([]byte, readLen)
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.ErrUnexpectedEOF {
		return
	}
	buf = buf[:n]
	if len(buf) < 4 || buf[0] != 0xFF || buf[1] != 0xD8 {
		return
	}
	pos := 2
	for pos+4 <= len(buf) {
		if buf[pos] != 0xFF {
			pos++
			continue
		}
		for pos < len(buf) && buf[pos] == 0xFF {
			pos++
		}
		if pos >= len(buf) {
			break
		}
		marker := buf[pos]
		pos++
		if marker == 0xD9 || marker == 0xDA {
			break
		}
		if pos+2 > len(buf) {
			break
		}
		segLen := int(binary.BigEndian.Uint16(buf[pos : pos+2]))
		if segLen < 2 || pos+segLen > len(buf) {
			break
		}
		seg := buf[pos+2 : pos+segLen]
		if marker == 0xE1 && len(seg) > 6 && bytes.Equal(seg[:6], []byte("Exif\x00\x00")) {
			parseTIFFBytes(seg[6:], meta)
		} else if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) && len(seg) >= 5 {
			h := int(binary.BigEndian.Uint16(seg[1:3]))
			w := int(binary.BigEndian.Uint16(seg[3:5]))
			if w > 0 && h > 0 && meta.Width == 0 {
				meta.Width = w
				meta.Height = h
			}
		}
		pos += segLen
	}
}

func parsePNGFile(f *os.File, size int64, meta *nativeMeta) {
	if size < 24 {
		return
	}
	readLen := size
	if readLen > maxSmallImageReadBytes {
		readLen = maxSmallImageReadBytes
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	buf := make([]byte, readLen)
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.ErrUnexpectedEOF {
		return
	}
	buf = buf[:n]
	if len(buf) < 24 || !bytes.Equal(buf[:8], []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}) {
		return
	}
	pos := 8
	for pos+12 <= len(buf) {
		length := int(binary.BigEndian.Uint32(buf[pos : pos+4]))
		chunkType := string(buf[pos+4 : pos+8])
		if length < 0 || pos+12+length > len(buf) {
			break
		}
		chunkData := buf[pos+8 : pos+8+length]
		switch chunkType {
		case "IHDR":
			if len(chunkData) >= 8 {
				meta.Width = int(binary.BigEndian.Uint32(chunkData[0:4]))
				meta.Height = int(binary.BigEndian.Uint32(chunkData[4:8]))
			}
		case "eXIf":
			parseTIFFBytes(chunkData, meta)
		case "tEXt":
			if idx := bytes.IndexByte(chunkData, 0); idx > 0 {
				k := strings.ToLower(string(chunkData[:idx]))
				v := string(chunkData[idx+1:])
				if strings.Contains(k, "software") && meta.EditingSoftware == "" {
					meta.EditingSoftware = strings.TrimSpace(v)
				} else if (strings.Contains(k, "creation") || strings.Contains(k, "date")) && meta.CreateTime.IsZero() {
					meta.CreateTime = parseExifDateStr(v)
				}
			}
		case "IEND":
			return
		}
		pos += 12 + length
	}
}

func parseMP4Boxes(r io.ReadSeeker, start, end int64, depth int, meta *nativeMeta) {
	if depth > maxMP4ScanDepth || start < 0 || end <= start {
		return
	}
	macEpochDiff := int64(2082844800)
	pos := start
	var hdr [16]byte
	for pos+8 <= end {
		if _, err := r.Seek(pos, io.SeekStart); err != nil {
			return
		}
		if _, err := io.ReadFull(r, hdr[:8]); err != nil {
			return
		}
		boxSize := int64(binary.BigEndian.Uint32(hdr[0:4]))
		boxType := string(hdr[4:8])
		hdrLen := int64(8)
		if boxSize == 1 {
			if pos+16 > end {
				return
			}
			if _, err := io.ReadFull(r, hdr[8:16]); err != nil {
				return
			}
			boxSize = int64(binary.BigEndian.Uint64(hdr[8:16]))
			hdrLen = 16
		} else if boxSize == 0 {
			boxSize = end - pos
		}
		if boxSize < hdrLen || pos+boxSize > end {
			return
		}
		payloadStart := pos + hdrLen
		payloadEnd := pos + boxSize
		payloadLen := payloadEnd - payloadStart

		switch boxType {
		case "moov", "trak", "mdia", "minf", "stbl", "udta", "ilst":
			parseMP4Boxes(r, payloadStart, payloadEnd, depth+1, meta)
		case "meta":
			if payloadLen > 4 {
				parseMP4Boxes(r, payloadStart+4, payloadEnd, depth+1, meta)
			}
		case "mvhd":
			if payloadLen >= 20 {
				b := make([]byte, 32)
				if payloadLen < 32 {
					b = make([]byte, payloadLen)
				}
				if _, err := io.ReadFull(r, b); err == nil {
					ver := b[0]
					if ver == 0 && len(b) >= 20 {
						ctime := int64(binary.BigEndian.Uint32(b[4:8]))
						scale := binary.BigEndian.Uint32(b[12:16])
						dur := binary.BigEndian.Uint32(b[16:20])
						if ctime > macEpochDiff && meta.CreateTime.IsZero() {
							meta.CreateTime = time.Unix(ctime-macEpochDiff, 0).Local()
						}
						if scale > 0 && dur > 0 && meta.DurationSec == 0 {
							meta.DurationSec = float64(dur) / float64(scale)
						}
					} else if ver == 1 && len(b) >= 32 {
						ctime := int64(binary.BigEndian.Uint64(b[4:12]))
						scale := binary.BigEndian.Uint32(b[20:24])
						dur := binary.BigEndian.Uint64(b[24:32])
						if ctime > macEpochDiff && meta.CreateTime.IsZero() {
							meta.CreateTime = time.Unix(ctime-macEpochDiff, 0).Local()
						}
						if scale > 0 && dur > 0 && meta.DurationSec == 0 {
							meta.DurationSec = float64(dur) / float64(scale)
						}
					}
				}
			}
		case "tkhd":
			if payloadLen >= 84 {
				b := make([]byte, 96)
				if payloadLen < 96 {
					b = make([]byte, payloadLen)
				}
				if _, err := io.ReadFull(r, b); err == nil {
					ver := b[0]
					var wRaw, hRaw uint32
					if ver == 0 && len(b) >= 84 {
						wRaw = binary.BigEndian.Uint32(b[76:80])
						hRaw = binary.BigEndian.Uint32(b[80:84])
					} else if ver == 1 && len(b) >= 96 {
						wRaw = binary.BigEndian.Uint32(b[88:92])
						hRaw = binary.BigEndian.Uint32(b[92:96])
					}
					w := int(wRaw >> 16)
					h := int(hRaw >> 16)
					if w > 0 && h > 0 && meta.Width == 0 {
						meta.Width = w
						meta.Height = h
					}
				}
			}
		case "stsd":
			if payloadLen >= 16 {
				b := make([]byte, 16)
				if _, err := io.ReadFull(r, b); err == nil {
					fourcc := string(b[12:16])
					switch fourcc {
					case "avc1", "avc3":
						if meta.VCodec == "" {
							meta.VCodec = "H.264"
						}
					case "hvc1", "hev1":
						if meta.VCodec == "" {
							meta.VCodec = "H.265/HEVC"
						}
					case "av01":
						if meta.VCodec == "" {
							meta.VCodec = "AV1"
						}
					case "vp09":
						if meta.VCodec == "" {
							meta.VCodec = "VP9"
						}
					case "mp4a":
						if meta.ACodec == "" {
							meta.ACodec = "AAC"
						}
					case "ac-3":
						if meta.ACodec == "" {
							meta.ACodec = "AC-3"
						}
						meta.AudioTags.HasDolby51 = true
						meta.AudioTags.Dolby51Source = "MP4 ac-3"
					case "ec-3":
						if meta.ACodec == "" {
							meta.ACodec = "E-AC-3"
						}
						meta.AudioTags.HasAtmos = true
						meta.AudioTags.AtmosSource = "MP4 ec-3"
					}
				}
			}
		case "©too", "too ":
			if payloadLen > 8 && payloadLen <= 512 && meta.EditingSoftware == "" {
				b := make([]byte, payloadLen)
				if _, err := io.ReadFull(r, b); err == nil {
					if idx := bytes.Index(b, []byte("data")); idx >= 0 && idx+12 < len(b) {
						s := strings.TrimSpace(string(b[idx+12:]))
						if s != "" {
							meta.EditingSoftware = s
						}
					}
				}
			}
		case "©xyz":
			meta.HasGPS = true
		}

		pos += boxSize
	}
}

func decodeID3Text(enc byte, raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	switch enc {
	case 0, 3:
		return strings.TrimSpace(strings.Trim(string(raw), "\x00"))
	case 1, 2:
		if len(raw) < 2 {
			return ""
		}
		le := (enc == 1)
		start := 0
		if raw[0] == 0xFF && raw[1] == 0xFE {
			le = true
			start = 2
		} else if raw[0] == 0xFE && raw[1] == 0xFF {
			le = false
			start = 2
		}
		b := raw[start:]
		u16 := make([]uint16, 0, len(b)/2)
		for i := 0; i+1 < len(b); i += 2 {
			var v uint16
			if le {
				v = binary.LittleEndian.Uint16(b[i : i+2])
			} else {
				v = binary.BigEndian.Uint16(b[i : i+2])
			}
			if v == 0 {
				break
			}
			u16 = append(u16, v)
		}
		return strings.TrimSpace(string(utf16.Decode(u16)))
	default:
		return strings.TrimSpace(strings.Trim(string(raw), "\x00"))
	}
}

func parseID3v2File(f *os.File, size int64, meta *nativeMeta) {
	if size < 10 {
		return
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	var hdr [10]byte
	if _, err := io.ReadFull(f, hdr[:]); err != nil {
		return
	}
	if !bytes.Equal(hdr[:3], []byte("ID3")) {
		return
	}
	major := hdr[3]
	tagSize := int(hdr[6]&0x7F)<<21 | int(hdr[7]&0x7F)<<14 | int(hdr[8]&0x7F)<<7 | int(hdr[9]&0x7F)
	if tagSize <= 0 {
		return
	}
	if tagSize > maxID3TagReadBytes {
		tagSize = maxID3TagReadBytes
	}
	if int64(tagSize+10) > size {
		tagSize = int(size - 10)
	}
	buf := make([]byte, tagSize)
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.ErrUnexpectedEOF {
		return
	}
	buf = buf[:n]

	pos := 0
	for pos+10 <= len(buf) {
		if buf[pos] == 0 {
			break
		}
		frameID := string(buf[pos : pos+4])
		var frameSize int
		if major == 4 {
			frameSize = int(buf[pos+4]&0x7F)<<21 | int(buf[pos+5]&0x7F)<<14 | int(buf[pos+6]&0x7F)<<7 | int(buf[pos+7]&0x7F)
		} else {
			frameSize = int(binary.BigEndian.Uint32(buf[pos+4 : pos+8]))
		}
		if frameSize <= 0 || pos+10+frameSize > len(buf) {
			break
		}
		payload := buf[pos+10 : pos+10+frameSize]
		switch frameID {
		case "TIT2":
			if len(payload) > 1 {
				meta.AudioTags.Title = decodeID3Text(payload[0], payload[1:])
			}
		case "TPE1":
			if len(payload) > 1 {
				meta.AudioTags.Artist = decodeID3Text(payload[0], payload[1:])
			}
		case "TALB":
			if len(payload) > 1 {
				meta.AudioTags.Album = decodeID3Text(payload[0], payload[1:])
			}
		case "TDRC", "TYER":
			if len(payload) > 1 {
				d := decodeID3Text(payload[0], payload[1:])
				meta.AudioTags.Date = d
				if meta.CreateTime.IsZero() {
					meta.CreateTime = parseExifDateStr(d)
				}
			}
		case "TSSE":
			if len(payload) > 1 {
				enc := decodeID3Text(payload[0], payload[1:])
				meta.AudioTags.Encoder = enc
				if meta.EditingSoftware == "" {
					meta.EditingSoftware = enc
				}
			}
		case "TXXX":
			if len(payload) > 2 {
				txt := decodeID3Text(payload[0], payload[1:])
				parts := strings.SplitN(txt, "\x00", 2)
				if len(parts) == 2 {
					k := strings.ToLower(strings.TrimSpace(parts[0]))
					v := strings.TrimSpace(parts[1])
					if k == "replaygain_track_gain" {
						meta.HasReplayGain = true
						meta.ReplayGainTrack = v
					} else if k == "replaygain_album_gain" {
						meta.HasReplayGain = true
						meta.ReplayGainAlbum = v
					}
				}
			}
		case "APIC":
			meta.AudioTags.HasAlbumArt = true
		}
		pos += 10 + frameSize
	}
}

type ffprobeOutput struct {
	Streams []struct {
		CodecType     string            `json:"codec_type"`
		CodecName     string            `json:"codec_name"`
		Profile       string            `json:"profile"`
		Level         int               `json:"level"`
		Width         int               `json:"width"`
		Height        int               `json:"height"`
		RFrameRate    string            `json:"r_frame_rate"`
		AvgFrameRate  string            `json:"avg_frame_rate"`
		BitRate       string            `json:"bit_rate"`
		SampleRate    string            `json:"sample_rate"`
		Channels      int               `json:"channels"`
		ChannelLayout string            `json:"channel_layout"`
		ColorSpace    string            `json:"color_space"`
		ColorTransfer string            `json:"color_transfer"`
		Tags          map[string]string `json:"tags"`
	} `json:"streams"`
	Format struct {
		Duration string            `json:"duration"`
		BitRate  string            `json:"bit_rate"`
		Tags     map[string]string `json:"tags"`
	} `json:"format"`
}

func parseFracFPS(s string) float64 {
	s = strings.TrimSpace(s)
	if s == "" || s == "0/0" {
		return 0
	}
	parts := strings.Split(s, "/")
	if len(parts) == 2 {
		num, err1 := strconv.ParseFloat(parts[0], 64)
		den, err2 := strconv.ParseFloat(parts[1], 64)
		if err1 == nil && err2 == nil && den > 0 {
			return num / den
		}
		return 0
	}
	v, err := strconv.ParseFloat(s, 64)
	if err != nil {
		return 0
	}
	return v
}

func runFFprobeEnrich(ctx context.Context, filePath string, meta *nativeMeta) bool {
	if !hasFFprobe() {
		return false
	}
	cctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()

	cmd := exec.CommandContext(cctx, "ffprobe",
		"-v", "quiet",
		"-print_format", "json",
		"-show_format",
		"-show_streams",
		filePath,
	)
	out, err := cmd.Output()
	if err != nil || len(out) == 0 {
		return false
	}

	var parsed ffprobeOutput
	if err := json.Unmarshal(out, &parsed); err != nil {
		return false
	}

	if d, err := strconv.ParseFloat(strings.TrimSpace(parsed.Format.Duration), 64); err == nil && d > 0 {
		meta.DurationSec = d
	}

	for k, v := range parsed.Format.Tags {
		kl := strings.ToLower(strings.TrimSpace(k))
		val := strings.TrimSpace(v)
		if val == "" {
			continue
		}
		switch kl {
		case "creation_time":
			if t := parseExifDateStr(val); !t.IsZero() && meta.CreateTime.IsZero() {
				meta.CreateTime = t
			}
		case "encoder", "writing_application":
			if meta.EditingSoftware == "" {
				meta.EditingSoftware = val
			}
		case "com.apple.quicktime.make":
			if meta.CameraModel == "" {
				meta.CameraModel = val
			}
		case "com.apple.quicktime.model":
			if meta.CameraModel != "" && !strings.Contains(strings.ToLower(meta.CameraModel), strings.ToLower(val)) {
				meta.CameraModel = meta.CameraModel + " " + val
			} else {
				meta.CameraModel = val
			}
		case "com.apple.quicktime.location.iso6709", "location":
			meta.HasGPS = true
		case "replaygain_track_gain":
			meta.HasReplayGain = true
			meta.ReplayGainTrack = val
		case "replaygain_album_gain":
			meta.HasReplayGain = true
			meta.ReplayGainAlbum = val
		}
	}

	for _, st := range parsed.Streams {
		switch st.CodecType {
		case "video":
			if st.CodecName == "mjpeg" && meta.Width > 0 && meta.DurationSec > 0 {
				continue
			}
			if st.Width > 0 && st.Height > 0 {
				meta.Width = st.Width
				meta.Height = st.Height
			}
			if st.CodecName != "" {
				meta.VCodec = st.CodecName
			}
			if st.Profile != "" {
				meta.VProfile = st.Profile
			}
			if st.Level > 0 {
				meta.VLevel = fmt.Sprintf("%.1f", float64(st.Level)/10.0)
			}
			if fps := parseFracFPS(st.AvgFrameRate); fps > 0 {
				meta.FPS = fps
			} else if fps := parseFracFPS(st.RFrameRate); fps > 0 {
				meta.FPS = fps
			}
			if br, err := strconv.ParseFloat(strings.TrimSpace(st.BitRate), 64); err == nil && br > 0 {
				meta.VBitrateKbps = br / 1000.0
			}
			if st.ColorSpace != "" {
				meta.ColorSpace = st.ColorSpace
			}
			ct := strings.ToLower(st.ColorTransfer)
			if strings.Contains(ct, "smpte2084") || strings.Contains(ct, "pq") {
				meta.HDRMode = "HDR10/PQ"
			} else if strings.Contains(ct, "arib-std-b67") || strings.Contains(ct, "hlg") {
				meta.HDRMode = "HLG"
			} else if meta.HDRMode == "" {
				meta.HDRMode = "SDR"
			}
		case "audio":
			if st.CodecName != "" {
				meta.ACodec = st.CodecName
			}
			if br, err := strconv.ParseFloat(strings.TrimSpace(st.BitRate), 64); err == nil && br > 0 {
				meta.ABitrateKbps = br / 1000.0
			}
			if sr, err := strconv.Atoi(strings.TrimSpace(st.SampleRate)); err == nil && sr > 0 {
				meta.ASampleRate = sr
			}
			profLow := strings.ToLower(st.Profile)
			if strings.Contains(profLow, "atmos") {
				meta.AudioTags.HasAtmos = true
				meta.AudioTags.AtmosSource = "ffprobe profile"
			} else if st.Channels >= 6 && (st.CodecName == "ac3" || st.CodecName == "eac3" || strings.Contains(st.ChannelLayout, "5.1")) {
				meta.AudioTags.HasDolby51 = true
				meta.AudioTags.Dolby51Source = "ffprobe 5.1"
			}
		}
	}

	if meta.VBitrateKbps == 0 && meta.Width > 0 {
		if fbr, err := strconv.ParseFloat(strings.TrimSpace(parsed.Format.BitRate), 64); err == nil && fbr > 0 {
			vKbps := (fbr / 1000.0) - meta.ABitrateKbps
			if vKbps > 0 {
				meta.VBitrateKbps = vKbps
			}
		}
	}

	return true
}

func runFFmpegAudioCheck(ctx context.Context, filePath string) (measuredDB string, peakDB string, audioFlag string, ok bool) {
	if !hasFFmpeg() {
		return "n/a", "n/a", "n/a", false
	}
	cctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()

	cmd := exec.CommandContext(cctx, "ffmpeg",
		"-hide_banner",
		"-nostats",
		"-i", filePath,
		"-af", "volumedetect",
		"-vn",
		"-f", "null",
		"-",
	)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	_ = cmd.Run()

	logTxt := stderr.String()
	mMean := reMeanVol.FindStringSubmatch(logTxt)
	mMax := reMaxVol.FindStringSubmatch(logTxt)
	if len(mMean) < 2 && len(mMax) < 2 {
		return "n/a", "n/a", "n/a", false
	}

	measuredDB = "n/a"
	peakDB = "n/a"
	audioFlag = "OK"

	if len(mMean) >= 2 {
		if v, err := strconv.ParseFloat(mMean[1], 64); err == nil {
			measuredDB = fmt.Sprintf("%.1f dB", v)
			if v <= -60.0 {
				audioFlag = "MUTE-VOL"
			} else if v <= -28.0 {
				audioFlag = "LOW-VOL"
			}
		}
	}
	if len(mMax) >= 2 {
		if v, err := strconv.ParseFloat(mMax[1], 64); err == nil {
			peakDB = fmt.Sprintf("%.1f dB", v)
		}
	}
	return measuredDB, peakDB, audioFlag, true
}

func processSingleFile(
	ctx context.Context,
	filePath string,
	info os.FileInfo,
	tol int64,
	fast bool,
	audioCheck bool,
	doSha256 bool,
	selfContained bool,
	extSem chan struct{},
) MediaItem {
	fileName := filepath.Base(filePath)
	ext := filepath.Ext(fileName)
	baseNoExt := strings.TrimSuffix(fileName, ext)

	fsMod := info.ModTime().Local()
	fsCreate := getFileCreateTime(info, fsMod)

	kind, subtype := classifyKindByExt(ext)

	var head [512]byte
	var headSlice []byte
	var sha256Hex string
	var meta nativeMeta

	f, err := os.Open(filePath)
	if err == nil {
		defer f.Close()
		n, _ := io.ReadFull(f, head[:])
		if n > 0 {
			headSlice = head[:n]
		}
		if doSha256 {
			sha256Hex = calcFileSHA256(f)
		}

		if !fast {
			switch strings.ToLower(strings.TrimPrefix(ext, ".")) {
			case "jpg", "jpeg":
				parseJPEGFile(f, info.Size(), &meta)
			case "png":
				parsePNGFile(f, info.Size(), &meta)
			case "mp4", "m4v", "mov", "m4a", "3gp":
				parseMP4Boxes(f, 0, info.Size(), 0, &meta)
			case "mp3":
				parseID3v2File(f, info.Size(), &meta)
			}
		}
	}

	mismatch := checkExtensionMismatch(ext, headSlice)

	var badges []FeatureBadge
	addBadge := func(code, tip string) {
		for _, b := range badges {
			if strings.EqualFold(b.Code, code) {
				return
			}
		}
		badges = append(badges, FeatureBadge{Code: code, Tooltip: tip})
	}

	addBadge("MP", fmt.Sprintf("MediaPulse Helper v%s", helperVersion))

	usedFFprobe := false
	usedFFmpeg := false

	if !selfContained && !fast && (kind == "video" || kind == "audio") {
		extSem <- struct{}{}
		usedFFprobe = runFFprobeEnrich(ctx, filePath, &meta)
		<-extSem
		if usedFFprobe {
			addBadge("ffprobe", "Metadata enriched via ffprobe")
		}
	}

	measuredDB := "n/a"
	peakDB := "n/a"
	audioFlag := "n/a"

	if !selfContained && audioCheck && (kind == "video" || kind == "audio") {
		extSem <- struct{}{}
		mDB, pDB, aFlg, ok := runFFmpegAudioCheck(ctx, filePath)
		<-extSem
		if ok {
			usedFFmpeg = true
			measuredDB = mDB
			peakDB = pDB
			audioFlag = aFlg
			addBadge("ffmpeg", "Audio loudness analyzed via ffmpeg volumedetect")
			if aFlg == "MUTE-VOL" {
				addBadge("MUTE-VOL", fmt.Sprintf("Muted audio detected (%s)", mDB))
			} else if aFlg == "LOW-VOL" {
				addBadge("LOW-VOL", fmt.Sprintf("Low volume detected (%s)", mDB))
			}
		}
	}
	_ = usedFFmpeg

	if meta.AudioTags.HasAtmos {
		addBadge("Atmos", meta.AudioTags.AtmosSource)
	}
	if meta.AudioTags.HasDolby51 {
		addBadge("Dolby 5.1", meta.AudioTags.Dolby51Source)
	}

	extCreate, extMod := parseFilenameTimes(baseNoExt)

	primeCreate, primeMod, _, _ := resolveStartAndEndCandidates(
		kind,
		meta.ShootTime,
		meta.CreateTime,
		extCreate,
		extMod,
		fsCreate,
		fsMod,
		meta.DurationSec,
	)

	syncStatus, skew := evaluateSyncStatus(
		kind,
		meta.ShootTime,
		meta.CreateTime,
		extCreate,
		fsCreate,
		fsMod,
		tol,
	)

	resStr := "n/a"
	if meta.Width > 0 && meta.Height > 0 {
		resStr = fmt.Sprintf("%dx%d", meta.Width, meta.Height)
	}
	durStr := formatDuration(meta.DurationSec)
	fpsStr := "n/a"
	if meta.FPS > 0 {
		fpsStr = fmt.Sprintf("%.2f", meta.FPS)
	}
	vBrStr := "n/a"
	if meta.VBitrateKbps > 0 {
		vBrStr = fmt.Sprintf("%.0f", meta.VBitrateKbps)
	}
	aBrStr := "n/a"
	if meta.ABitrateKbps > 0 {
		aBrStr = fmt.Sprintf("%.0f", meta.ABitrateKbps)
	}
	aSrStr := "n/a"
	if meta.ASampleRate > 0 {
		aSrStr = strconv.Itoa(meta.ASampleRate)
	}

	vCodecStr := meta.VCodec
	if vCodecStr == "" {
		vCodecStr = "n/a"
	}
	aCodecStr := meta.ACodec
	if aCodecStr == "" {
		aCodecStr = "n/a"
	}
	cSpaceStr := meta.ColorSpace
	if cSpaceStr == "" {
		cSpaceStr = "n/a"
	}
	hdrStr := meta.HDRMode
	if hdrStr == "" {
		hdrStr = "n/a"
	}

	codecTier := meta.CodecTier
	if codecTier == "" {
		codecTier = inferCodecTier(vCodecStr, meta.VProfile)
	}

	ytProg := "false"
	ytCfr := "false"
	yt48k := "false"
	ytMode := ""
	if kind == "video" {
		isProg := (strings.EqualFold(subtype, "mp4") || strings.EqualFold(subtype, "mov") || strings.EqualFold(subtype, "webm"))
		if isProg {
			ytProg = "true"
		}
		if meta.FPS > 0 {
			ytCfr = "true"
		}
		if meta.ASampleRate == 48000 {
			yt48k = "true"
		}
		ytMode = resolveYouTubeTierLabel(meta.Width, meta.Height, isProg)
	}

	hasRgStr := "No"
	rgTrack := "n/a"
	rgAlbum := "n/a"
	if meta.HasReplayGain {
		hasRgStr = "Yes"
		if meta.ReplayGainTrack != "" {
			rgTrack = meta.ReplayGainTrack
		}
		if meta.ReplayGainAlbum != "" {
			rgAlbum = meta.ReplayGainAlbum
		}
	}

	sizeMB := fmt.Sprintf("%.2f", float64(info.Size())/(1024.0*1024.0))
	container := strings.ToUpper(subtype)

	primaryEpoch := primeCreate.Unix()
	if primeCreate.IsZero() {
		primaryEpoch = fsCreate.Unix()
	}

	meta.AudioTags.Badges = badges

	return MediaItem{
		FileName:      fileName,
		FullName:      filePath,
		Path:          filePath,
		SHA256:        sha256Hex,
		HasGPS:        meta.HasGPS,
		ExtMismatch:   mismatch,
		FeatureBadges: badges,
		Audit: AuditInfo{
			SyncStatus:   syncStatus,
			PrimaryEpoch: primaryEpoch,
			SkewSeconds:  skew,
		},
		FsEval: FsEvalInfo{
			SyncState:                syncStatus,
			PrimeCandidateCreateDt:   formatLocalTime(primeCreate),
			PrimeCandidateModifiedDt: formatLocalTime(primeMod),
		},
		Media: MediaInfo{
			Kind:       kind,
			Subtype:    subtype,
			Codec:      vCodecStr,
			Resolution: resStr,
			Duration:   durStr,
			HasGPS:     meta.HasGPS,
		},
		AudioTags: meta.AudioTags,
		Tag: TagDates{
			ShootingDt:      DateField{Text: formatLocalTime(meta.ShootTime), Source: "embedded_tag"},
			CreateDt:        DateField{Text: formatLocalTime(meta.CreateTime), Source: "embedded_tag"},
			WritingHardware: meta.CameraModel,
			EditingSoftware: meta.EditingSoftware,
		},
		External: ExternalDates{
			CreateDt:   DateField{Text: formatLocalTime(extCreate), Source: "filename"},
			ModifiedDt: DateField{Text: formatLocalTime(extMod), Source: "filename"},
		},
		FS: FsDates{
			CreateDt:   DateField{Text: formatLocalTime(fsCreate), Source: "filesystem"},
			ModifiedDt: DateField{Text: formatLocalTime(fsMod), Source: "filesystem"},
		},
		Dashboard: DashboardInfo{
			FullName:        filePath,
			Container:       container,
			SizeMB:          sizeMB,
			Resolution:      resStr,
			Duration:        durStr,
			FPS:             fpsStr,
			VCodec:          vCodecStr,
			VProfile:        meta.VProfile,
			CodecTier:       codecTier,
			VLevel:          meta.VLevel,
			VBitrateKbps:    vBrStr,
			ColorSpace:      cSpaceStr,
			HDRMode:         hdrStr,
			ACodec:          aCodecStr,
			ABitrateKbps:    aBrStr,
			ASampleRate:     aSrStr,
			HasReplayGain:   hasRgStr,
			ReplayGainTrack: rgTrack,
			ReplayGainAlbum: rgAlbum,
			MeasuredDB:      measuredDB,
			PeakDB:          peakDB,
			AudioFlag:       audioFlag,
			YTReadyMode:     ytMode,
			YTProgressive:   ytProg,
			YTCFR:           ytCfr,
			YTAudio48k:      yt48k,
			CameraModel:     meta.CameraModel,
			EditingSoftware: meta.EditingSoftware,
			HasGPS:          meta.HasGPS,
		},
	}
}

type fileTask struct {
	index int
	path  string
	info  os.FileInfo
}

func main() {
	recursiveFlag := flag.Bool("recursive", false, "Scan subdirectories recursively")
	toleranceFlag := flag.Int64("tolerance", 30, "Timestamp sync tolerance in seconds")
	workersFlag := flag.Int("workers", runtime.NumCPU(), "Number of concurrent worker goroutines")
	fastFlag := flag.Bool("fast", false, "Skip deep metadata parsing for faster scanning")
	audioCheckFlag := flag.Bool("audio-check", false, "Run ffmpeg volumedetect loudness analysis")
	sha256Flag := flag.Bool("sha256", false, "Compute SHA-256 checksum for each file")
	selfContainedFlag := flag.Bool("self-contained", false, "Disable external helper binaries (ffprobe/ffmpeg)")
	versionFlag := flag.Bool("version", false, "Print helper version and exit")
	flag.Parse()

	if *versionFlag {
		fmt.Printf("mediapulse-helper v%s (%s)\n", helperVersion, helperRelease)
		return
	}

	targetPath := "."
	if flag.NArg() > 0 {
		targetPath = flag.Arg(0)
	}

	absTarget, err := filepath.Abs(targetPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error resolving target path: %v\n", err)
		os.Exit(1)
	}

	rootInfo, err := os.Stat(absTarget)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Target path not found: %v\n", err)
		os.Exit(1)
	}

	workers := *workersFlag
	if workers < 1 {
		workers = 1
	}
	tol := *toleranceFlag
	if tol < 0 {
		tol = 0
	}

	var tasks []fileTask
	if !rootInfo.IsDir() {
		tasks = append(tasks, fileTask{index: 0, path: absTarget, info: rootInfo})
	} else if *recursiveFlag {
		idx := 0
		_ = filepath.WalkDir(absTarget, func(p string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil || d == nil || d.IsDir() {
				return nil
			}
			fi, statErr := d.Info()
			if statErr != nil {
				return nil
			}
			tasks = append(tasks, fileTask{index: idx, path: p, info: fi})
			idx++
			return nil
		})
	} else {
		entries, readErr := os.ReadDir(absTarget)
		if readErr != nil {
			fmt.Fprintf(os.Stderr, "Failed to read directory: %v\n", readErr)
			os.Exit(1)
		}
		idx := 0
		for _, d := range entries {
			if d.IsDir() {
				continue
			}
			fi, statErr := d.Info()
			if statErr != nil {
				continue
			}
			tasks = append(tasks, fileTask{index: idx, path: filepath.Join(absTarget, d.Name()), info: fi})
			idx++
		}
	}

	results := make([]MediaItem, len(tasks))
	if len(tasks) > 0 {
		var cursor int64 = -1
		extSem := make(chan struct{}, defaultExternalProcs)
		ctx := context.Background()

		var wg sync.WaitGroup
		numWorkers := workers
		if numWorkers > len(tasks) {
			numWorkers = len(tasks)
		}
		for w := 0; w < numWorkers; w++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for {
					i := int(atomic.AddInt64(&cursor, 1))
					if i >= len(tasks) {
						return
					}
					t := tasks[i]
					results[t.index] = processSingleFile(
						ctx,
						t.path,
						t.info,
						tol,
						*fastFlag,
						*audioCheckFlag,
						*sha256Flag,
						*selfContainedFlag,
						extSem,
					)
				}
			}()
		}
		wg.Wait()
	}

	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(results); err != nil {
		fmt.Fprintf(os.Stderr, "Failed to encode JSON output: %v\n", err)
		os.Exit(1)
	}
}
