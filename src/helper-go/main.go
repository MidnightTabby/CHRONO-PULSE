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
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf16"

	"github.com/cespare/xxhash/v2"
)

const (
	helperVersion          = "1.04.01.0"
	helperRelease          = "1.04.01.0" // 新しいリリース識別子へ更新
	helperSchemaVersion    = 1           // JSONスキーマやCLI契約が変わった場合のみインクリメント
	maxSmallImageReadBytes = 32 * 1024 * 1024
	maxID3TagReadBytes     = 8 * 1024 * 1024
	maxMP4ScanDepth        = 10
	defaultExternalProcs   = 4
	era2000sScoreThreshold = 35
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

// CameraRoleMask represents union (U) and intersection (n) masks for camera/recording sources.
type CameraRoleMask uint32

const (
	RoleMaskNone    CameraRoleMask = 0
	RoleMaskCCTV    CameraRoleMask = 1 << 0
	RoleMaskDashcam CameraRoleMask = 1 << 1
	RoleMaskWebCam  CameraRoleMask = 1 << 2
	RoleMaskHasPair CameraRoleMask = 1 << 3
	RoleMaskHasDur  CameraRoleMask = 1 << 4
	RoleMaskHasName CameraRoleMask = 1 << 5
)

type CPulseProfileFile struct {
	Version int           `json:"version"`
	Profile CPulseProfile `json:"profile"`
}

type CPulseProfile struct {
	BirthYear    int    `json:"birth_year"`
	AgeReckoning bool   `json:"age_reckoning"`
	RegionHint   string `json:"region_hint,omitempty"`
}

type ResolvedAgeProfile struct {
	Enabled      bool
	BirthYear    int
	AgeReckoning bool
	Source       string
}

func loadCPulseProfile(customPath string) ResolvedAgeProfile {
	var candidates []string
	if strings.TrimSpace(customPath) != "" {
		candidates = append(candidates, strings.TrimSpace(customPath))
	}
	if exePath, err := os.Executable(); err == nil && strings.TrimSpace(exePath) != "" {
		if resolved, rErr := filepath.EvalSymlinks(exePath); rErr == nil && strings.TrimSpace(resolved) != "" {
			candidates = append(candidates, filepath.Join(filepath.Dir(resolved), "cpulse_profile.json"))
		}
		candidates = append(candidates, filepath.Join(filepath.Dir(exePath), "cpulse_profile.json"))
	}
	if wd, err := os.Getwd(); err == nil && strings.TrimSpace(wd) != "" {
		candidates = append(candidates, filepath.Join(wd, "cpulse_profile.json"))
	}

	for _, p := range candidates {
		data, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		var pf CPulseProfileFile
		if err := json.Unmarshal(data, &pf); err != nil {
			continue
		}
		if pf.Profile.BirthYear >= 1900 && pf.Profile.BirthYear <= 2100 {
			return ResolvedAgeProfile{
				Enabled:      true,
				BirthYear:    pf.Profile.BirthYear,
				AgeReckoning: pf.Profile.AgeReckoning,
				Source:       filepath.Base(p),
			}
		}
	}
	return ResolvedAgeProfile{}
}

func resolveReferenceYear(kind string, meta nativeMeta, primeCreate time.Time, fsCreate time.Time) int {
	if strings.EqualFold(kind, "audio") && len(meta.Year) >= 4 {
		if yr, err := strconv.Atoi(meta.Year[:4]); err == nil && yr >= 1900 && yr <= 2100 {
			return yr
		}
	}
	if !primeCreate.IsZero() {
		yr := primeCreate.Local().Year()
		if yr >= 1900 && yr <= 2100 {
			return yr
		}
	}
	if !meta.ShootTime.IsZero() {
		yr := meta.ShootTime.Local().Year()
		if yr >= 1900 && yr <= 2100 {
			return yr
		}
	}
	if !meta.CreateTime.IsZero() {
		yr := meta.CreateTime.Local().Year()
		if yr >= 1900 && yr <= 2100 {
			return yr
		}
	}
	if !fsCreate.IsZero() {
		yr := fsCreate.Local().Year()
		if yr >= 1900 && yr <= 2100 {
			return yr
		}
	}
	return 0
}

func classifyLifeStage(age int) string {
	switch {
	case age < 0:
		return "pre_birth"
	case age == 0:
		return "newborn"
	case age <= 5:
		return "toddler"
	case age <= 11:
		return "elementary"
	case age <= 14:
		return "middle_school"
	default:
		return "college"
	}
}

func computeAgeMetadata(
	profile ResolvedAgeProfile,
	kind string,
	meta nativeMeta,
	primeCreate time.Time,
	fsCreate time.Time,
) (ageApprox *int, relYear *int, lifeStage string, ageLabel string, ageSource string) {
	if !profile.Enabled || profile.BirthYear <= 0 {
		return nil, nil, "", "", ""
	}
	refYear := resolveReferenceYear(kind, meta, primeCreate, fsCreate)
	if refYear <= 0 {
		return nil, nil, "", "", ""
	}
	diff := refYear - profile.BirthYear
	ry := diff
	relYear = &ry

	age := diff
	if profile.AgeReckoning && age >= 0 {
		age = diff + 1
	}
	aa := age
	ageApprox = &aa

	lifeStage = classifyLifeStage(diff)
	ageLabel = fmt.Sprintf("%d (%d / %s)", refYear, age, lifeStage)
	ageSource = profile.Source
	return ageApprox, relYear, lifeStage, ageLabel, ageSource
}

type FeatureBadge struct {
	Code    string `json:"code"`
	Tooltip string `json:"tooltip"`
}

type EraEstimate2000s struct {
	Matched bool     `json:"matched"`
	Label   string   `json:"label,omitempty"`
	Score   int      `json:"score"`
	Reasons []string `json:"reasons,omitempty"`
}

type DateField struct {
	Text   string `json:"text"`
	Source string `json:"source"`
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

type AuditInfo struct {
	SchemaVersion int    `json:"schema_version"`
	SyncStatus    string `json:"sync_status"`
	PrimaryEpoch  int64  `json:"primary_epoch"`
	SkewSeconds   int64  `json:"skew_seconds"`
}

type FsEvalInfo struct {
	SyncState                string `json:"sync_state"`
	PrimeCandidateCreateDt   string `json:"prime_candidate_create_dt"`
	PrimeCandidateModifiedDt string `json:"prime_candidate_modified_dt"`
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
	HasAtmos      bool           `json:"has_atmos"`
	AtmosSource   string         `json:"atmos_source"`
	HasDolby51    bool           `json:"has_dolby_51"`
	Dolby51Source string         `json:"dolby_51_source"`
	Title         string         `json:"title,omitempty"`
	Artist        string         `json:"artist,omitempty"`
	Album         string         `json:"album,omitempty"`
	Year          string         `json:"year,omitempty"`
	TrackNumber   string         `json:"tracknumber,omitempty"`
	Composer      string         `json:"composer,omitempty"`
	Lyricist      string         `json:"lyricist,omitempty"`
	Badges        []FeatureBadge `json:"badges,omitempty"`
}

type DashboardInfo struct {
	FullName        string `json:"full_name"`
	Container       string `json:"container"`
	SizeMB          string `json:"size_mb"`
	Resolution      string `json:"resolution"`
	Duration        string `json:"duration"`
	FPS             string `json:"fps"`
	VCodec          string `json:"v_codec"`
	VProfile        string `json:"v_profile"`
	CodecTier       string `json:"codec_tier"`
	VLevel          string `json:"v_level"`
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
	Title           string `json:"audio_title,omitempty"`
	Artist          string `json:"audio_artist,omitempty"`
	Album           string `json:"audio_album,omitempty"`
	Year            string `json:"audio_year,omitempty"`
	TrackNumber     string `json:"audio_tracknumber,omitempty"`
	Composer        string `json:"audio_composer,omitempty"`
	Lyricist        string `json:"audio_lyricist,omitempty"`
	YTReadyMode     string `json:"yt_ready_mode"`
	YTProgressive   string `json:"yt_progressive"`
	YTCFR           string `json:"yt_cfr"`
	YTAudio48k      string `json:"yt_audio_48k"`
	CameraModel     string `json:"camera_model"`
	EditingSoftware string `json:"editing_software"`
	HasGPS          bool   `json:"has_gps"`
}

type MediaItem struct {
	ScanSeq       int               `json:"scan_seq"`
	ScanDatetime  string            `json:"scan_datetime"`
	FileName      string            `json:"file_name"`
	FullName      string            `json:"full_name"`
	Path          string            `json:"path"`
	SHA256        string            `json:"sha256,omitempty"`
	XXHash        *XxHashValue      `json:"xxhash_hash,omitempty"`
	Hybrid        *HybridHash       `json:"hybrid_hash,omitempty"`
	ExtMismatch   bool              `json:"ext_mismatch"`
	FeatureBadges []FeatureBadge    `json:"feature_badges"`
	AgeApprox     *int              `json:"age_approx,omitempty"`
	RelYear       *int              `json:"rel_year,omitempty"`
	LifeStage     string            `json:"life_stage,omitempty"`
	AgeLabel      string            `json:"age_label,omitempty"`
	AgeReckoning  bool              `json:"age_reckoning,omitempty"`
	AgeSource     string            `json:"age_source,omitempty"`
	Era2000s      *EraEstimate2000s `json:"era_2000s,omitempty"`
	Audit         AuditInfo         `json:"audit"`
	FsEval        FsEvalInfo        `json:"fs_eval"`
	Media         MediaInfo         `json:"media"`
	AudioTags     AudioTagsInfo     `json:"audio_tags,omitempty"`
	Tag           TagDates          `json:"tag"`
	External      ExternalDates     `json:"external"`
	FS            FsDates           `json:"fs"`
	Dashboard     DashboardInfo     `json:"dashboard"`
	MusicBrainz   *MusicBrainzInfo  `json:"musicbrainz,omitempty"`
}

type CandidateSource string

const (
	SourceShootTag     CandidateSource = "shoot_tag"
	SourceCreateTag    CandidateSource = "create_tag"
	SourceFilename     CandidateSource = "filename"
	SourceFSCreate     CandidateSource = "fs_create"
	SourceFSModified   CandidateSource = "fs_modified"
	SourceStartPlusDur CandidateSource = "start_plus_duration"
)

type DateCandidate struct {
	Time   time.Time
	Score  int
	Source CandidateSource
}

type KindBenefitProfile struct {
	TargetMask          KindMask
	StartShootScore     int
	StartCreateScore    int
	StartFilenameScore  int
	StartFSCreateScore  int
	StartFSModScore     int
	EndPlusDurScore     int
	EndFilenameScore    int
	EndCreateTagScore   int
	EndFSModScore       int
	EndFSCreateScore    int
	EndFilenameWithDurP int
}

type nativeMeta struct {
	ShootTime       time.Time
	CreateTime      time.Time
	YearOnlyCreate  bool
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
	Title           string
	Artist          string
	Album           string
	Year            string
	TrackNumber     string
	Composer        string
	Lyricist        string
	HasGPS          bool
	AudioTags       AudioTagsInfo
	JPEGSOFMarker   byte
	MeasuredDB      string
	PeakDB          string
	AudioFlag       string
}

var (
	exiftoolAvailableOnce sync.Once
	exiftoolAvailableBin  bool
	exiftoolAvailablePath string
	ffprobeAvailableOnce  sync.Once
	ffprobeAvailableBin   bool
	ffprobeAvailablePath  string
	ffmpegAvailableOnce   sync.Once
	ffmpegAvailableBin    bool
	ffmpegAvailablePath   string

	reDCF2000sName = regexp.MustCompile(
		`(?i)^(?:IMG|DSC|DSCF|DSCN|PICT|MVI|MOV)_[0-9]{3,5}\.[A-Z0-9]+$`,
	)
	reLegacyVideoEncoder2000s = regexp.MustCompile(
		`(?i)(?:lavf5[0-2]\.|x264 core [0-9]{1,2}\b|quicktime|handbrake 0\.[0-8])`,
	)
	era2000sStart = time.Date(2000, 1, 1, 0, 0, 0, 0, time.UTC)
	era2010sEnd   = time.Date(2010, 12, 31, 23, 59, 59, 0, time.UTC)
)

func isPost2010Year(t time.Time) bool {
	if t.IsZero() {
		return false
	}
	return t.UTC().Year() >= 2011
}

func isWithin2000To2010(t time.Time) bool {
	if t.IsZero() {
		return false
	}
	u := t.UTC()
	return !u.Before(era2000sStart) && !u.After(era2010sEnd)
}

func evaluateEra2000sEstimate(kind, fileName string, meta *nativeMeta, extCreate time.Time, fsMod time.Time) EraEstimate2000s {
	kindLower := strings.ToLower(strings.TrimSpace(kind))
	if kindLower != "image" && kindLower != "video" {
		return EraEstimate2000s{Matched: false, Score: 0}
	}

	var shootT, createT time.Time
	var w, h int
	var hasEXIF bool
	var camModel, editSW, vCodec, vProfile string
	var sofMarker byte

	if meta != nil {
		shootT = meta.ShootTime
		createT = meta.CreateTime
		w = meta.Width
		h = meta.Height
		camModel = meta.CameraModel
		editSW = meta.EditingSoftware
		vCodec = meta.VCodec
		vProfile = meta.VProfile
		sofMarker = meta.JPEGSOFMarker
		hasEXIF = !shootT.IsZero() || !createT.IsZero() || strings.TrimSpace(camModel) != "" || meta.HasGPS
	}

	if isPost2010Year(shootT) || isPost2010Year(extCreate) {
		return EraEstimate2000s{Matched: false, Score: 0}
	}
	if shootT.IsZero() && extCreate.IsZero() && isPost2010Year(createT) {
		return EraEstimate2000s{Matched: false, Score: 0}
	}

	score := 0
	var reasons []string

	if isWithin2000To2010(shootT) || isWithin2000To2010(createT) || isWithin2000To2010(extCreate) {
		score += 30
		reasons = append(reasons, "date_2000_2010")
	} else if shootT.IsZero() && extCreate.IsZero() {
		score += 15
		reasons = append(reasons, "missing_shoot_or_name_date")
	}

	if reDCF2000sName.MatchString(fileName) {
		score += 20
		reasons = append(reasons, "dcf_naming")
	}
	if hasEXIF || strings.TrimSpace(camModel) != "" {
		score += 10
		reasons = append(reasons, "exif_or_camera")
	}

	if w > 0 && h > 0 {
		ratio := math.Max(float64(w)/float64(h), float64(h)/float64(w))
		if math.Abs(ratio-1.5) <= 0.04 || math.Abs(ratio-(4.0/3.0)) <= 0.04 {
			score += 15
			reasons = append(reasons, "ratio_3_2_or_4_3")
		}
		maxDim := w
		if h > maxDim {
			maxDim = h
		}
		if maxDim <= 1600 {
			score += 10
			reasons = append(reasons, fmt.Sprintf("max_dim_%d", maxDim))
		}
	}

	switch kindLower {
	case "image":
		if sofMarker == 0xC0 {
			score += 5
			reasons = append(reasons, "jpeg_sof0_baseline")
		} else if sofMarker == 0xC2 {
			score += 5
			reasons = append(reasons, "jpeg_sof2_progressive")
		}
	case "video":
		enc := strings.TrimSpace(editSW + " " + vCodec + " " + vProfile)
		if enc != "" && reLegacyVideoEncoder2000s.MatchString(enc) {
			score += 20
			reasons = append(reasons, "legacy_video_encoder")
		}
		if !createT.IsZero() && !fsMod.IsZero() {
			if math.Abs(fsMod.Sub(createT).Hours()) > 24*30 {
				score += 10
				reasons = append(reasons, "video_tag_fs_drift")
			}
		}
	}

	if score < era2000sScoreThreshold {
		return EraEstimate2000s{
			Matched: false,
			Score:   score,
			Reasons: reasons,
		}
	}

	return EraEstimate2000s{
		Matched: true,
		Label:   "est. 2000's",
		Score:   score,
		Reasons: reasons,
	}
}

func resolveToolBinary(names []string) string {
	var searchDirs []string
	if exePath, err := os.Executable(); err == nil && strings.TrimSpace(exePath) != "" {
		if absExe, absErr := filepath.Abs(exePath); absErr == nil {
			searchDirs = append(searchDirs, filepath.Dir(absExe))
		} else {
			searchDirs = append(searchDirs, filepath.Dir(exePath))
		}
	}
	if wd, err := os.Getwd(); err == nil && strings.TrimSpace(wd) != "" {
		searchDirs = append(searchDirs, wd)
	}
	for _, dir := range searchDirs {
		for _, name := range names {
			cand := filepath.Join(dir, name)
			if fi, err := os.Stat(cand); err == nil && !fi.IsDir() {
				if absCand, absErr := filepath.Abs(cand); absErr == nil {
					return absCand
				}
				return cand
			}
		}
	}
	for _, name := range names {
		if p, err := exec.LookPath(name); err == nil && strings.TrimSpace(p) != "" {
			if absP, absErr := filepath.Abs(p); absErr == nil {
				return absP
			}
			return p
		}
	}
	return ""
}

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

func buildBenefitProfile(kind string, roleMask CameraRoleMask, hasDur bool) KindBenefitProfile {
	prof := defaultBenefitProfile(kind)
	isCam := (roleMask & (RoleMaskCCTV | RoleMaskDashcam | RoleMaskWebCam)) != 0
	hasName := (roleMask & RoleMaskHasName) != 0

	if isCam && hasName {
		prof.StartFilenameScore = 115
		prof.StartCreateScore = 95
		prof.StartShootScore = 90
	}

	if isCam && hasDur {
		prof.EndPlusDurScore = 118
		prof.EndFilenameScore = 60
		prof.EndFilenameWithDurP = -75
	} else if hasDur {
		prof.EndFilenameWithDurP = -70
	}

	return prof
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

func resolveStartAndEndCandidatesWithMask(
	kind string,
	roleMask CameraRoleMask,
	tagShoot time.Time,
	tagCreate time.Time,
	extCreate time.Time,
	extMod time.Time,
	fsCreate time.Time,
	fsMod time.Time,
	durationSec float64,
) (primeCreate time.Time, primeMod time.Time, startSrc CandidateSource, endSrc CandidateSource) {
	_ = kindToMask(kind)
	hasDur := durationSec > 0 && !math.IsNaN(durationSec) && !math.IsInf(durationSec, 0)
	effMask := roleMask
	if !extCreate.IsZero() || !extMod.IsZero() {
		effMask |= RoleMaskHasName
	}
	if hasDur {
		effMask |= RoleMaskHasDur
	}

	prof := buildBenefitProfile(kind, effMask, hasDur)

	startCands := make([]DateCandidate, 0, 5)
	if !tagShoot.IsZero() {
		startCands = append(startCands, DateCandidate{Time: tagShoot, Score: prof.StartShootScore, Source: SourceShootTag})
	}
	if !tagCreate.IsZero() {
		startCands = append(startCands, DateCandidate{Time: tagCreate, Score: prof.StartCreateScore, Source: SourceCreateTag})
	}
	if !extCreate.IsZero() {
		startCands = append(startCands, DateCandidate{Time: extCreate, Score: prof.StartFilenameScore, Source: SourceFilename})
	}
	if !fsCreate.IsZero() {
		startCands = append(startCands, DateCandidate{Time: fsCreate, Score: prof.StartFSCreateScore, Source: SourceFSCreate})
	}
	if !fsMod.IsZero() {
		startCands = append(startCands, DateCandidate{Time: fsMod, Score: prof.StartFSModScore, Source: SourceFSModified})
	}

	bestStart, okStart := pickBestCandidate(startCands)
	if okStart {
		primeCreate = bestStart.Time
		startSrc = bestStart.Source
	}

	endCands := make([]DateCandidate, 0, 5)
	if okStart && hasDur {
		endCands = append(endCands, DateCandidate{
			Time:   bestStart.Time.Add(time.Duration(math.Round(durationSec * float64(time.Second)))),
			Score:  prof.EndPlusDurScore,
			Source: SourceStartPlusDur,
		})
	}
	if !extMod.IsZero() {
		sc := prof.EndFilenameScore
		if hasDur {
			sc += prof.EndFilenameWithDurP
		}
		endCands = append(endCands, DateCandidate{Time: extMod, Score: sc, Source: SourceFilename})
	}
	if !tagCreate.IsZero() {
		endCands = append(endCands, DateCandidate{Time: tagCreate, Score: prof.EndCreateTagScore, Source: SourceCreateTag})
	}
	if !fsMod.IsZero() {
		endCands = append(endCands, DateCandidate{Time: fsMod, Score: prof.EndFSModScore, Source: SourceFSModified})
	}
	if !fsCreate.IsZero() {
		endCands = append(endCands, DateCandidate{Time: fsCreate, Score: prof.EndFSCreateScore, Source: SourceFSCreate})
	}

	bestEnd, okEnd := pickBestCandidate(endCands)
	if okEnd {
		primeMod = bestEnd.Time
		endSrc = bestEnd.Source
	} else if okStart {
		primeMod = bestStart.Time
		endSrc = bestStart.Source
	}

	return primeCreate, primeMod, startSrc, endSrc
}

func evaluateSyncStatusWithMask(
	kind string,
	roleMask CameraRoleMask,
	tagShoot time.Time,
	tagCreate time.Time,
	extCreate time.Time,
	fsCreate time.Time,
	fsMod time.Time,
	tolSec int64,
) (string, int64) {
	_ = kind
	if tolSec <= 0 {
		tolSec = 30
	}
	present := make([]time.Time, 0, 5)
	for _, t := range []time.Time{tagShoot, tagCreate, extCreate, fsCreate, fsMod} {
		if !t.IsZero() {
			present = append(present, t)
		}
	}
	if len(present) <= 1 {
		return "LOCKED", 0
	}
	minT, maxT := present[0], present[0]
	for _, t := range present[1:] {
		if t.Before(minT) {
			minT = t
		}
		if t.After(maxT) {
			maxT = t
		}
	}
	skew := int64(math.Abs(maxT.Sub(minT).Seconds()))
	if skew <= tolSec {
		return "LOCKED", skew
	}

	var anchor time.Time
	isCamWithName := ((roleMask & (RoleMaskCCTV | RoleMaskDashcam | RoleMaskWebCam)) != 0) && !extCreate.IsZero()
	if isCamWithName {
		anchor = extCreate
	} else {
		anchor = tagShoot
		if anchor.IsZero() {
			anchor = tagCreate
		}
		if anchor.IsZero() {
			anchor = extCreate
		}
	}

	if !anchor.IsZero() {
		for _, t := range []time.Time{tagShoot, tagCreate, extCreate, fsCreate, fsMod} {
			if t.IsZero() {
				continue
			}
			diff := int64(math.Abs(t.Sub(anchor).Seconds()))
			if diff <= tolSec {
				return "PARTIAL", skew
			}
		}
	}
	return "DRIFT", skew
}

func formatLocalTime(t time.Time) string {
	if t.IsZero() {
		return "n/a"
	}
	return t.Local().Format("2006-01-02 15:04:05")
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

func checkExtensionMismatch(ext string, head []byte) bool {
	if len(head) < 4 {
		return false
	}
	e := strings.ToLower(strings.TrimPrefix(ext, "."))
	isJPEG := len(head) >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF
	isPNG := len(head) >= 8 && bytes.Equal(head[:8], []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A})
	isGIF := len(head) >= 6 && (bytes.Equal(head[:6], []byte("GIF87a")) || bytes.Equal(head[:6], []byte("GIF89a")))
	isPDF := len(head) >= 4 && bytes.Equal(head[:4], []byte("%PDF"))
	switch e {
	case "jpg", "jpeg":
		return !isJPEG
	case "png":
		return !isPNG
	case "gif":
		return !isGIF
	case "pdf":
		return !isPDF
	default:
		return false
	}
}

func getFileCreateTime(info os.FileInfo, fallback time.Time) time.Time {
	if info == nil {
		return fallback
	}
	pt := getPlatformCreationTime(info)
	if !pt.IsZero() {
		return pt.Local()
	}
	return fallback
}

func extractMusicBrainzReleaseTime(mb *MusicBrainzInfo) time.Time {
	if mb == nil {
		return time.Time{}
	}
	return parseMusicBrainzReleaseDate(mb.FirstReleaseDate)
}

func parseMusicBrainzReleaseDate(raw string) time.Time {
	s := strings.TrimSpace(raw)
	if s == "" || strings.EqualFold(s, "n/a") {
		return time.Time{}
	}
	if t := parseExifDateStr(s); !t.IsZero() {
		return t
	}
	loc := time.Local
	for _, lay := range []string{"2006-01", "2006"} {
		if t, err := time.ParseInLocation(lay, s, loc); err == nil && !t.IsZero() {
			return t.Local()
		}
	}
	return time.Time{}
}

func parseExifDateStr(raw string) time.Time {
	s := strings.TrimSpace(raw)
	s = strings.Trim(s, "\x00\"'")
	if s == "" {
		return time.Time{}
	}
	loc := time.Local
	layouts := []string{
		"2006:01:02 15:04:05",
		"2006-01-02 15:04:05",
		"2006-01-02T15:04:05-07:00",
		"2006-01-02T15:04:05Z07:00",
		"2006-01-02T15:04:05",
		"2006:01:02",
		"2006-01-02",
	}
	for _, lay := range layouts {
		if strings.Contains(lay, "-07:00") || strings.Contains(lay, "Z07:00") {
			if t, err := time.Parse(lay, s); err == nil && !t.IsZero() {
				return t.Local()
			}
		} else if t, err := time.ParseInLocation(lay, s, loc); err == nil && !t.IsZero() {
			return t.Local()
		}
	}
	return time.Time{}
}

func parseTIFFBytes(tiff []byte, meta *nativeMeta) {
	if len(tiff) < 8 {
		return
	}
	var bo binary.ByteOrder
	switch string(tiff[:2]) {
	case "II":
		bo = binary.LittleEndian
	case "MM":
		bo = binary.BigEndian
	default:
		return
	}
	if bo.Uint16(tiff[2:4]) != 0x002A {
		return
	}
	ifd0Off := int(bo.Uint32(tiff[4:8]))
	var parseIFD func(off int, depth int)
	parseIFD = func(off int, depth int) {
		if depth > 4 || off <= 0 || off+2 > len(tiff) {
			return
		}
		count := int(bo.Uint16(tiff[off : off+2]))
		entryStart := off + 2
		if entryStart+count*12 > len(tiff) {
			return
		}
		for i := 0; i < count; i++ {
			p := entryStart + i*12
			tag := bo.Uint16(tiff[p : p+2])
			typ := bo.Uint16(tiff[p+2 : p+4])
			num := int(bo.Uint32(tiff[p+4 : p+8]))
			valRaw := tiff[p+8 : p+12]
			valOff := int(bo.Uint32(valRaw))

			unitSize := 1
			switch typ {
			case 1, 2, 7:
				unitSize = 1
			case 3:
				unitSize = 2
			case 4, 9:
				unitSize = 4
			case 5, 10:
				unitSize = 8
			}
			totalBytes := num * unitSize
			var dataSlice []byte
			if totalBytes <= 4 {
				dataSlice = valRaw[:totalBytes]
			} else if valOff > 0 && valOff+totalBytes <= len(tiff) {
				dataSlice = tiff[valOff : valOff+totalBytes]
			}

			switch tag {
			case 0x0100, 0xA002:
				if typ == 3 && len(dataSlice) >= 2 {
					if meta.Width == 0 {
						meta.Width = int(bo.Uint16(dataSlice))
					}
				} else if (typ == 4 || typ == 9) && len(dataSlice) >= 4 {
					if meta.Width == 0 {
						meta.Width = int(bo.Uint32(dataSlice))
					}
				}
			case 0x0101, 0xA003:
				if typ == 3 && len(dataSlice) >= 2 {
					if meta.Height == 0 {
						meta.Height = int(bo.Uint16(dataSlice))
					}
				} else if (typ == 4 || typ == 9) && len(dataSlice) >= 4 {
					if meta.Height == 0 {
						meta.Height = int(bo.Uint32(dataSlice))
					}
				}
			case 0x010F:
				if len(dataSlice) > 0 && meta.CameraModel == "" {
					meta.CameraModel = strings.TrimSpace(strings.TrimRight(string(dataSlice), "\x00"))
				}
			case 0x0110:
				if len(dataSlice) > 0 {
					model := strings.TrimSpace(strings.TrimRight(string(dataSlice), "\x00"))
					if model != "" {
						if meta.CameraModel != "" && !strings.Contains(strings.ToLower(model), strings.ToLower(meta.CameraModel)) {
							meta.CameraModel = strings.TrimSpace(meta.CameraModel + " " + model)
						} else {
							meta.CameraModel = model
						}
					}
				}
			case 0x0131:
				if len(dataSlice) > 0 && meta.EditingSoftware == "" {
					meta.EditingSoftware = strings.TrimSpace(strings.TrimRight(string(dataSlice), "\x00"))
				}
			case 0x0132:
				if len(dataSlice) > 0 && meta.CreateTime.IsZero() {
					meta.CreateTime = parseExifDateStr(string(dataSlice))
				}
			case 0x9003:
				if len(dataSlice) > 0 && meta.ShootTime.IsZero() {
					meta.ShootTime = parseExifDateStr(string(dataSlice))
				}
			case 0x9004:
				if len(dataSlice) > 0 {
					t := parseExifDateStr(string(dataSlice))
					if !t.IsZero() {
						if meta.ShootTime.IsZero() {
							meta.ShootTime = t
						} else if meta.CreateTime.IsZero() {
							meta.CreateTime = t
						}
					}
				}
			case 0x8825, 0x8769:
				if len(valRaw) >= 4 {
					parseIFD(int(bo.Uint32(valRaw)), depth+1)
				}
			}
			if depth >= 1 && (tag == 0x0001 || tag == 0x0002 || tag == 0x0003 || tag == 0x0004) {
				meta.HasGPS = true
			}
		}
	}
	parseIFD(ifd0Off, 0)
}

func findTIFFHeader(buf []byte) int {
	for i := 0; i <= len(buf)-8; i++ {
		if (buf[i] == 'I' && buf[i+1] == 'I' && buf[i+2] == 0x2A && buf[i+3] == 0x00) ||
			(buf[i] == 'M' && buf[i+1] == 'M' && buf[i+2] == 0x00 && buf[i+3] == 0x2A) {
			return i
		}
	}
	return -1
}

func parseTIFFFile(f *os.File, fileSize int64, meta *nativeMeta) {
	readSize := fileSize
	if readSize > maxSmallImageReadBytes {
		readSize = maxSmallImageReadBytes
	}
	if readSize < 8 {
		return
	}
	buf := make([]byte, readSize)
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		return
	}
	if n >= 8 {
		parseTIFFBytes(buf[:n], meta)
	}
}

func parseWebPFile(f *os.File, fileSize int64, meta *nativeMeta) {
	readSize := fileSize
	if readSize > maxSmallImageReadBytes {
		readSize = maxSmallImageReadBytes
	}
	if readSize < 12 {
		return
	}
	buf := make([]byte, readSize)
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		return
	}
	data := buf[:n]
	if len(data) < 12 || string(data[:4]) != "RIFF" || string(data[8:12]) != "WEBP" {
		return
	}
	pos := 12
	for pos+8 <= len(data) {
		chunkFourCC := string(data[pos : pos+4])
		chunkSize := int(binary.LittleEndian.Uint32(data[pos+4 : pos+8]))
		chunkDataStart := pos + 8
		chunkDataEnd := chunkDataStart + chunkSize
		if chunkDataEnd > len(data) {
			chunkDataEnd = len(data)
		}
		if chunkDataStart >= chunkDataEnd {
			break
		}
		cData := data[chunkDataStart:chunkDataEnd]

		switch chunkFourCC {
		case "VP8X":
			if len(cData) >= 10 {
				meta.Width = 1 + int(uint32(cData[4])|uint32(cData[5])<<8|uint32(cData[6])<<16)
				meta.Height = 1 + int(uint32(cData[7])|uint32(cData[8])<<8|uint32(cData[9])<<16)
			}
		case "VP8 ":
			if len(cData) >= 10 && cData[3] == 0x9d && cData[4] == 0x01 && cData[5] == 0x2a {
				if meta.Width == 0 {
					meta.Width = int(uint16(cData[6]) | uint16(cData[7]&0x3f)<<8)
				}
				if meta.Height == 0 {
					meta.Height = int(uint16(cData[8]) | uint16(cData[9]&0x3f)<<8)
				}
			}
		case "VP8L":
			if len(cData) >= 5 && cData[0] == 0x2f {
				val := binary.LittleEndian.Uint32(cData[1:5])
				if meta.Width == 0 {
					meta.Width = int(val&0x3FFF) + 1
				}
				if meta.Height == 0 {
					meta.Height = int((val>>14)&0x3FFF) + 1
				}
			}
		case "EXIF", "Exif":
			if len(cData) >= 8 {
				if tiffIdx := findTIFFHeader(cData); tiffIdx >= 0 {
					parseTIFFBytes(cData[tiffIdx:], meta)
				}
			}
		}

		chunkLenPadded := chunkSize
		if chunkLenPadded%2 != 0 {
			chunkLenPadded++
		}
		pos = chunkDataStart + chunkLenPadded
	}
}

func parseGIFFile(f *os.File, fileSize int64, meta *nativeMeta) {
	if fileSize < 10 {
		return
	}
	var buf [10]byte
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	if _, err := io.ReadFull(f, buf[:]); err != nil {
		return
	}
	sig := string(buf[:6])
	if sig == "GIF87a" || sig == "GIF89a" {
		meta.Width = int(binary.LittleEndian.Uint16(buf[6:8]))
		meta.Height = int(binary.LittleEndian.Uint16(buf[8:10]))
	}
}

func parseBMPFile(f *os.File, fileSize int64, meta *nativeMeta) {
	if fileSize < 26 {
		return
	}
	var buf [26]byte
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	if _, err := io.ReadFull(f, buf[:]); err != nil {
		return
	}
	if string(buf[:2]) == "BM" {
		dibHeaderSize := binary.LittleEndian.Uint32(buf[14:18])
		if dibHeaderSize == 12 {
			meta.Width = int(binary.LittleEndian.Uint16(buf[18:20]))
			meta.Height = int(binary.LittleEndian.Uint16(buf[20:22]))
		} else if dibHeaderSize >= 16 {
			w := int(int32(binary.LittleEndian.Uint32(buf[18:22])))
			h := int(int32(binary.LittleEndian.Uint32(buf[22:26])))
			if w < 0 {
				w = -w
			}
			if h < 0 {
				h = -h
			}
			meta.Width = w
			meta.Height = h
		}
	}
}

func parseJPEGFile(f *os.File, size int64, meta *nativeMeta) {
	if size < 4 {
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
		marker := buf[pos+1]
		pos += 2
		if marker == 0xD9 || marker == 0xDA {
			break
		}
		if marker >= 0xD0 && marker <= 0xD7 {
			continue
		}
		if pos+2 > len(buf) {
			break
		}
		segLen := int(binary.BigEndian.Uint16(buf[pos : pos+2]))
		if segLen < 2 || pos+segLen > len(buf) {
			break
		}
		segData := buf[pos+2 : pos+segLen]
		if marker == 0xE1 && len(segData) >= 6 && bytes.Equal(segData[:6], []byte("Exif\x00\x00")) {
			parseTIFFBytes(segData[6:], meta)
		} else if (marker == 0xC0 || marker == 0xC2) && len(segData) >= 5 {
			if meta.JPEGSOFMarker == 0 {
				meta.JPEGSOFMarker = marker
			}
			meta.Height = int(binary.BigEndian.Uint16(segData[1:3]))
			meta.Width = int(binary.BigEndian.Uint16(segData[3:5]))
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

func mp4EpochToTime(sec uint64) time.Time {
	const mp4ToUnixOffset int64 = 2082844800
	if sec == 0 {
		return time.Time{}
	}
	unixSec := int64(sec) - mp4ToUnixOffset
	if unixSec <= 0 {
		return time.Time{}
	}
	return time.Unix(unixSec, 0).Local()
}

type heicItemExtent struct {
	offset int64
	length int64
}

type heicMetaState struct {
	metaBaseOffset int64
	exifItemIDs    map[uint32]bool
	itemExtents    map[uint32][]heicItemExtent
	bestW          int
	bestH          int
}

func readUintN(buf []byte, off int, n int) (uint64, bool) {
	if n <= 0 || n > 8 || off < 0 || off+n > len(buf) {
		return 0, false
	}
	var v uint64
	for i := 0; i < n; i++ {
		v = (v << 8) | uint64(buf[off+i])
	}
	return v, true
}

func parseHEICIinfBox(buf []byte, state *heicMetaState) {
	if len(buf) < 6 || state == nil {
		return
	}
	ver := buf[0]
	var entryCount int
	off := 4
	if ver == 0 {
		if len(buf) < 6 {
			return
		}
		entryCount = int(binary.BigEndian.Uint16(buf[4:6]))
		off = 6
	} else {
		if len(buf) < 8 {
			return
		}
		entryCount = int(binary.BigEndian.Uint32(buf[4:8]))
		off = 8
	}
	if entryCount > 4096 {
		entryCount = 4096
	}
	for i := 0; i < entryCount && off+8 <= len(buf); i++ {
		eSize := int(binary.BigEndian.Uint32(buf[off : off+4]))
		if eSize < 12 || off+eSize > len(buf) {
			break
		}
		if string(buf[off+4:off+8]) == "infe" && eSize >= 12 {
			infVer := buf[off+8]
			var itemID uint32
			var typeOff int
			if infVer == 2 && off+14 <= len(buf) {
				itemID = uint32(binary.BigEndian.Uint16(buf[off+12 : off+14]))
				typeOff = off + 14
			} else if infVer >= 3 && off+16 <= len(buf) {
				itemID = binary.BigEndian.Uint32(buf[off+12 : off+16])
				typeOff = off + 16
			}
			if itemID > 0 && typeOff+4 <= off+eSize {
				iType := strings.ToLower(string(buf[typeOff : typeOff+4]))
				if iType == "exif" {
					state.exifItemIDs[itemID] = true
				}
			}
		}
		off += eSize
	}
}

func parseHEICIlocBox(buf []byte, state *heicMetaState) {
	if len(buf) < 8 || state == nil {
		return
	}
	ver := buf[0]
	offsetSize := int((buf[4] >> 4) & 0x0F)
	lengthSize := int(buf[4] & 0x0F)
	baseOffsetSize := int((buf[5] >> 4) & 0x0F)
	indexSize := 0
	if ver == 1 || ver == 2 {
		indexSize = int(buf[5] & 0x0F)
	}
	pos := 6
	var itemCount int
	if ver < 2 {
		if pos+2 > len(buf) {
			return
		}
		itemCount = int(binary.BigEndian.Uint16(buf[pos : pos+2]))
		pos += 2
	} else {
		if pos+4 > len(buf) {
			return
		}
		itemCount = int(binary.BigEndian.Uint32(buf[pos : pos+4]))
		pos += 4
	}
	if itemCount > 4096 {
		itemCount = 4096
	}
	for i := 0; i < itemCount; i++ {
		var itemID uint32
		if ver < 2 {
			v, ok := readUintN(buf, pos, 2)
			if !ok {
				return
			}
			itemID = uint32(v)
			pos += 2
		} else {
			v, ok := readUintN(buf, pos, 4)
			if !ok {
				return
			}
			itemID = uint32(v)
			pos += 4
		}
		var constrMethod uint16
		if ver == 1 || ver == 2 {
			if pos+2 > len(buf) {
				return
			}
			constrMethod = binary.BigEndian.Uint16(buf[pos:pos+2]) & 0x0F
			pos += 2
		}
		if pos+2 > len(buf) {
			return
		}
		pos += 2
		var baseOff uint64
		if baseOffsetSize > 0 {
			v, ok := readUintN(buf, pos, baseOffsetSize)
			if !ok {
				return
			}
			baseOff = v
			pos += baseOffsetSize
		}
		if pos+2 > len(buf) {
			return
		}
		extCount := int(binary.BigEndian.Uint16(buf[pos : pos+2]))
		pos += 2
		if extCount > 4096 {
			extCount = 4096
		}
		var exts []heicItemExtent
		for e := 0; e < extCount; e++ {
			if indexSize > 0 {
				if pos+indexSize > len(buf) {
					return
				}
				pos += indexSize
			}
			var extOff uint64
			if offsetSize > 0 {
				v, ok := readUintN(buf, pos, offsetSize)
				if !ok {
					return
				}
				extOff = v
				pos += offsetSize
			}
			var extLen uint64
			if lengthSize > 0 {
				v, ok := readUintN(buf, pos, lengthSize)
				if !ok {
					return
				}
				extLen = v
				pos += lengthSize
			}
			var absOff int64
			switch constrMethod {
			case 1:
				absOff = state.metaBaseOffset + int64(baseOff+extOff)
			default:
				absOff = int64(baseOff + extOff)
			}
			if absOff > 0 && extLen > 0 && extLen <= 16*1024*1024 {
				exts = append(exts, heicItemExtent{offset: absOff, length: int64(extLen)})
			}
		}
		if len(exts) > 0 {
			state.itemExtents[itemID] = exts
		}
	}
}

func parseHEICExifBuffer(buf []byte, meta *nativeMeta) {
	if len(buf) < 8 {
		return
	}
	tiffIdx := -1
	for i := 0; i+8 <= len(buf) && i < 64; i++ {
		if (buf[i] == 'I' && buf[i+1] == 'I' && buf[i+2] == 0x2A && buf[i+3] == 0x00) ||
			(buf[i] == 'M' && buf[i+1] == 'M' && buf[i+2] == 0x00 && buf[i+3] == 0x2A) {
			tiffIdx = i
			break
		}
	}
	if tiffIdx >= 0 {
		parseTIFFBytes(buf[tiffIdx:], meta)
	}
}

func parseHEICBoxesWithState(f *os.File, start int64, end int64, depth int, meta *nativeMeta, state *heicMetaState) {
	if depth > maxMP4ScanDepth || end <= start {
		return
	}
	pos := start
	for pos+8 <= end {
		if _, err := f.Seek(pos, io.SeekStart); err != nil {
			return
		}
		var hdr [8]byte
		if _, err := io.ReadFull(f, hdr[:]); err != nil {
			return
		}
		boxSize := int64(binary.BigEndian.Uint32(hdr[0:4]))
		boxType := string(hdr[4:8])
		hdrLen := int64(8)
		if boxSize == 1 {
			var ext [8]byte
			if _, err := io.ReadFull(f, ext[:]); err != nil {
				return
			}
			boxSize = int64(binary.BigEndian.Uint64(ext[:]))
			hdrLen = 16
		} else if boxSize == 0 {
			boxSize = end - pos
		}
		if boxSize < hdrLen || pos+boxSize > end {
			break
		}
		payloadStart := pos + hdrLen
		payloadEnd := pos + boxSize

		switch boxType {
		case "meta", "iprp", "ipco", "grpl", "iref":
			childStart := payloadStart
			if boxType == "meta" && payloadEnd-payloadStart >= 4 {
				childStart += 4
				if state != nil {
					state.metaBaseOffset = payloadStart
				}
			}
			parseHEICBoxesWithState(f, childStart, payloadEnd, depth+1, meta, state)

		case "iinf":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 6 && bodyLen <= 4*1024*1024 && state != nil {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					parseHEICIinfBox(buf, state)
				}
			}

		case "iloc":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 8 && bodyLen <= 4*1024*1024 && state != nil {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					parseHEICIlocBox(buf, state)
				}
			}

		case "ispe":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 12 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					w := int(binary.BigEndian.Uint32(buf[4:8]))
					h := int(binary.BigEndian.Uint32(buf[8:12]))
					if w > 0 && h > 0 && state != nil {
						if w*h > state.bestW*state.bestH {
							state.bestW = w
							state.bestH = h
						}
					}
					if meta.Width == 0 || meta.Height == 0 {
						meta.Width = w
						meta.Height = h
					}
				}
			}

		case "Exif", "exif":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 8 && bodyLen <= 16*1024*1024 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					parseHEICExifBuffer(buf, meta)
				}
			}
		}

		pos = payloadEnd
	}
}

func parseHEICBoxes(f *os.File, start int64, end int64, depth int, meta *nativeMeta) {
	state := &heicMetaState{
		exifItemIDs: make(map[uint32]bool),
		itemExtents: make(map[uint32][]heicItemExtent),
	}
	parseHEICBoxesWithState(f, start, end, depth, meta, state)
	if state.bestW > 0 && state.bestH > 0 {
		meta.Width = state.bestW
		meta.Height = state.bestH
	}
	for itemID := range state.exifItemIDs {
		exts := state.itemExtents[itemID]
		for _, ext := range exts {
			if ext.length < 8 || ext.length > 16*1024*1024 {
				continue
			}
			if _, err := f.Seek(ext.offset, io.SeekStart); err != nil {
				continue
			}
			buf := make([]byte, ext.length)
			if _, err := io.ReadFull(f, buf); err == nil {
				parseHEICExifBuffer(buf, meta)
			}
		}
	}
}

type mp4ScanState struct {
	trackKind      string
	hasVideoSample bool
	trackTimeScale uint64
	trackDurSec    float64
	trackSampleSum uint64
	trackSampleDur uint64
	trackSampleCnt uint64
	trackDataBytes uint64
	videoDurSec    float64
	videoDataBytes uint64
	audioDurSec    float64
	audioDataBytes uint64
}

type bitReader struct {
	data []byte
	pos  int
}

func (r *bitReader) readBits(n int) (uint32, bool) {
	if n <= 0 || n > 32 || r.pos+n > len(r.data)*8 {
		return 0, false
	}
	var v uint32
	for i := 0; i < n; i++ {
		byteIdx := r.pos / 8
		bitIdx := 7 - (r.pos % 8)
		bit := (r.data[byteIdx] >> bitIdx) & 1
		v = (v << 1) | uint32(bit)
		r.pos++
	}
	return v, true
}

func (r *bitReader) remainingBits() int {
	return len(r.data)*8 - r.pos
}

func detectDolbyAtmosInEC3Entry(entry []byte) (bool, string) {
	if len(entry) < 16 {
		return false, ""
	}
	payload := entry[8:]

	low := strings.ToLower(string(payload))
	if strings.Contains(low, "atmos") || strings.Contains(low, "joc") {
		return true, "mp4:stsd:ec-3-joc"
	}

	for i := 0; i+12 <= len(payload); i++ {
		if string(payload[i+4:i+8]) != "dec3" {
			continue
		}
		boxSize := int(binary.BigEndian.Uint32(payload[i : i+4]))
		if boxSize < 12 || i+boxSize > len(payload) {
			break
		}
		decPayload := payload[i+8 : i+boxSize]
		if len(decPayload) < 3 {
			continue
		}

		br := &bitReader{data: decPayload}
		if _, ok := br.readBits(13); !ok {
			continue
		}
		numIndSub, ok := br.readBits(5)
		if !ok {
			continue
		}

		var totalDepSub uint32
		for s := 0; s < int(numIndSub); s++ {
			if _, ok := br.readBits(18); !ok {
				break
			}
			numDepSub, ok := br.readBits(4)
			if !ok {
				break
			}
			totalDepSub += numDepSub
			if numDepSub > 0 {
				if _, ok := br.readBits(9); !ok {
					break
				}
			} else {
				if _, ok := br.readBits(1); !ok {
					break
				}
			}
		}

		if totalDepSub > 0 && br.remainingBits() >= 1 {
			return true, "mp4:stsd:dec3-joc"
		}
		if br.remainingBits() >= 6 {
			remBytes := decPayload[br.pos/8:]
			for _, b := range remBytes {
				if b != 0 {
					return true, "mp4:stsd:dec3-ext"
				}
			}
		}
	}
	return false, ""
}

func detectDolbyVisionInSampleEntry(entry []byte) (bool, string) {
	if len(entry) < 16 {
		return false, ""
	}
	payload := entry[8:]
	for i := 0; i+8 <= len(payload); i++ {
		tag := string(payload[i+4 : i+8])
		if tag == "dvcC" || tag == "dvvC" {
			if i+11 <= len(payload) {
				b := payload[i+10]
				profile := (b >> 1) & 0x7F
				if profile > 0 {
					return true, fmt.Sprintf("Dolby Vision (P%d)", profile)
				}
			}
			return true, "Dolby Vision"
		}
	}
	return false, ""
}

func applyColrNCLX(body []byte, meta *nativeMeta) {
	if len(body) < 10 {
		return
	}
	ctype := string(body[0:4])
	if ctype != "nclx" && ctype != "nclc" {
		return
	}
	primaries := binary.BigEndian.Uint16(body[4:6])
	transfer := binary.BigEndian.Uint16(body[6:8])
	matrix := binary.BigEndian.Uint16(body[8:10])

	if meta.ColorSpace == "" {
		switch matrix {
		case 1:
			meta.ColorSpace = "bt709"
		case 5, 6:
			meta.ColorSpace = "bt470bg"
		case 9, 10:
			meta.ColorSpace = "bt2020nc"
		default:
			switch primaries {
			case 1:
				meta.ColorSpace = "bt709"
			case 9:
				meta.ColorSpace = "bt2020"
			}
		}
	}
	if meta.HDRMode == "" {
		switch transfer {
		case 16:
			meta.HDRMode = "HDR10 (PQ)"
		case 18:
			meta.HDRMode = "HLG"
		case 1, 6, 14, 15:
			meta.HDRMode = "SDR"
		}
	}
}

type expGolombReader struct {
	data []byte
	pos  int
}

func (r *expGolombReader) readBit() (uint32, bool) {
	if r.pos >= len(r.data)*8 {
		return 0, false
	}
	b := (r.data[r.pos/8] >> (7 - (r.pos % 8))) & 1
	r.pos++
	return uint32(b), true
}

func (r *expGolombReader) readBits(n int) (uint32, bool) {
	if n < 0 || n > 32 {
		return 0, false
	}
	var v uint32
	for i := 0; i < n; i++ {
		bit, ok := r.readBit()
		if !ok {
			return 0, false
		}
		v = (v << 1) | bit
	}
	return v, true
}

func (r *expGolombReader) readUE() (uint32, bool) {
	zeros := 0
	for {
		bit, ok := r.readBit()
		if !ok {
			return 0, false
		}
		if bit == 0 {
			zeros++
		} else {
			break
		}
		if zeros > 31 {
			return 0, false
		}
	}
	if zeros == 0 {
		return 0, true
	}
	rem, ok := r.readBits(zeros)
	if !ok {
		return 0, false
	}
	return (1 << zeros) - 1 + rem, true
}

func (r *expGolombReader) readSE() (int32, bool) {
	code, ok := r.readUE()
	if !ok {
		return 0, false
	}
	val := int32((code + 1) / 2)
	if code&1 == 0 {
		return -val, true
	}
	return val, true
}

func rbspFromNAL(nal []byte) []byte {
	out := make([]byte, 0, len(nal))
	for i := 0; i < len(nal); i++ {
		if i+2 < len(nal) && nal[i] == 0x00 && nal[i+1] == 0x00 && nal[i+2] == 0x03 {
			out = append(out, 0x00, 0x00)
			i += 2
			continue
		}
		out = append(out, nal[i])
	}
	return out
}

func parseH264SPSColor(spsNAL []byte, meta *nativeMeta) {
	if len(spsNAL) < 4 {
		return
	}
	rbsp := rbspFromNAL(spsNAL[1:])
	if len(rbsp) < 3 {
		return
	}
	profileIDC := rbsp[0]
	r := &expGolombReader{data: rbsp[3:]}
	if _, ok := r.readUE(); !ok {
		return
	}
	if profileIDC == 100 || profileIDC == 110 || profileIDC == 122 || profileIDC == 244 ||
		profileIDC == 44 || profileIDC == 83 || profileIDC == 86 || profileIDC == 118 ||
		profileIDC == 128 || profileIDC == 138 || profileIDC == 144 {
		chromaFormatIDC, ok := r.readUE()
		if !ok {
			return
		}
		if chromaFormatIDC == 3 {
			if _, ok := r.readBit(); !ok {
				return
			}
		}
		if _, ok := r.readUE(); !ok {
			return
		}
		if _, ok := r.readUE(); !ok {
			return
		}
		if _, ok := r.readBit(); !ok {
			return
		}
		seqScalingMatrixPresent, ok := r.readBit()
		if !ok {
			return
		}
		if seqScalingMatrixPresent == 1 {
			limit := 8
			if chromaFormatIDC == 3 {
				limit = 12
			}
			for i := 0; i < limit; i++ {
				present, ok := r.readBit()
				if !ok {
					return
				}
				if present == 1 {
					size := 16
					if i >= 6 {
						size = 64
					}
					lastScale, nextScale := int32(8), int32(8)
					for j := 0; j < size; j++ {
						if nextScale != 0 {
							delta, ok := r.readSE()
							if !ok {
								return
							}
							nextScale = (lastScale + delta + 256) % 256
						}
						if nextScale != 0 {
							lastScale = nextScale
						}
					}
				}
			}
		}
	}
	if _, ok := r.readUE(); !ok {
		return
	}
	pocType, ok := r.readUE()
	if !ok {
		return
	}
	switch pocType {
	case 0:
		if _, ok := r.readUE(); !ok {
			return
		}
	case 1:
		if _, ok := r.readBit(); !ok {
			return
		}
		if _, ok := r.readSE(); !ok {
			return
		}
		if _, ok := r.readSE(); !ok {
			return
		}
		numRef, ok := r.readUE()
		if !ok || numRef > 256 {
			return
		}
		for i := uint32(0); i < numRef; i++ {
			if _, ok := r.readSE(); !ok {
				return
			}
		}
	}
	if _, ok := r.readUE(); !ok {
		return
	}
	if _, ok := r.readBit(); !ok {
		return
	}
	if _, ok := r.readUE(); !ok {
		return
	}
	if _, ok := r.readUE(); !ok {
		return
	}
	frameMbsOnly, ok := r.readBit()
	if !ok {
		return
	}
	if frameMbsOnly == 0 {
		if _, ok := r.readBit(); !ok {
			return
		}
	}
	if _, ok := r.readBit(); !ok {
		return
	}
	frameCropping, ok := r.readBit()
	if !ok {
		return
	}
	if frameCropping == 1 {
		for i := 0; i < 4; i++ {
			if _, ok := r.readUE(); !ok {
				return
			}
		}
	}
	vuiPresent, ok := r.readBit()
	if !ok || vuiPresent == 0 {
		return
	}
	aspectRatioPresent, ok := r.readBit()
	if !ok {
		return
	}
	if aspectRatioPresent == 1 {
		idc, ok := r.readBits(8)
		if !ok {
			return
		}
		if idc == 255 {
			if _, ok := r.readBits(32); !ok {
				return
			}
		}
	}
	overscanPresent, ok := r.readBit()
	if !ok {
		return
	}
	if overscanPresent == 1 {
		if _, ok := r.readBit(); !ok {
			return
		}
	}
	videoSignalTypePresent, ok := r.readBit()
	if !ok || videoSignalTypePresent == 0 {
		return
	}
	if _, ok := r.readBits(3); !ok {
		return
	}
	if _, ok := r.readBit(); !ok {
		return
	}
	colorDescPresent, ok := r.readBit()
	if !ok || colorDescPresent == 0 {
		return
	}
	primaries, ok1 := r.readBits(8)
	transfer, ok2 := r.readBits(8)
	matrix, ok3 := r.readBits(8)
	if !ok1 || !ok2 || !ok3 {
		return
	}
	buf := []byte{
		'n', 'c', 'l', 'x',
		0, byte(primaries),
		0, byte(transfer),
		0, byte(matrix),
	}
	applyColrNCLX(buf, meta)
}

func parseSampleEntryAVCCColor(entry []byte, meta *nativeMeta) {
	if meta.ColorSpace != "" && meta.HDRMode != "" {
		return
	}
	if len(entry) < 86 {
		return
	}
	payload := entry[78:]
	for i := 0; i+16 <= len(payload); i++ {
		if string(payload[i+4:i+8]) != "avcC" {
			continue
		}
		sz := int(binary.BigEndian.Uint32(payload[i : i+4]))
		if sz < 16 || i+sz > len(payload) {
			break
		}
		cfg := payload[i+8 : i+sz]
		if len(cfg) < 8 {
			break
		}
		numSPS := int(cfg[5] & 0x1F)
		off := 6
		for s := 0; s < numSPS && off+2 <= len(cfg); s++ {
			spsLen := int(binary.BigEndian.Uint16(cfg[off : off+2]))
			off += 2
			if spsLen <= 0 || off+spsLen > len(cfg) {
				break
			}
			parseH264SPSColor(cfg[off:off+spsLen], meta)
			off += spsLen
		}
		return
	}
}

func parseSampleEntryColr(entry []byte, meta *nativeMeta) {
	if len(entry) < 94 {
		return
	}
	sub := entry[86:]
	for i := 0; i+12 <= len(sub); {
		sz := int(binary.BigEndian.Uint32(sub[i : i+4]))
		if sz < 8 || i+sz > len(sub) {
			break
		}
		if string(sub[i+4:i+8]) == "colr" && sz >= 18 {
			applyColrNCLX(sub[i+8:i+sz], meta)
			return
		}
		i += sz
	}
}

func parseMP4EncoderBox(f *os.File, start, end int64, meta *nativeMeta) {
	if meta == nil || meta.EditingSoftware != "" || end-start <= 8 || end-start > 1024*1024 {
		return
	}
	if _, err := f.Seek(start, io.SeekStart); err != nil {
		return
	}
	buf := make([]byte, end-start)
	if _, err := io.ReadFull(f, buf); err != nil {
		return
	}

	for i := 0; i+16 <= len(buf); {
		sz := int(binary.BigEndian.Uint32(buf[i : i+4]))
		if sz < 16 || i+sz > len(buf) {
			i++
			continue
		}
		if string(buf[i+4:i+8]) == "\xa9too" {
			sub := buf[i+8 : i+sz]
			for j := 0; j+16 <= len(sub); {
				dsz := int(binary.BigEndian.Uint32(sub[j : j+4]))
				if dsz < 16 || j+dsz > len(sub) {
					break
				}
				if string(sub[j+4:j+8]) == "data" {
					val := cleanEncoderValue(string(sub[j+16 : j+dsz]))
					if val != "" {
						meta.EditingSoftware = val
						return
					}
				}
				j += dsz
			}
		}
		i += sz
	}
}

func applyMP4BtrtBox(entry []byte, isAudio bool, meta *nativeMeta) {
	if len(entry) < 20 || meta == nil {
		return
	}
	payload := entry[8:]
	for i := 0; i+20 <= len(payload); i++ {
		if string(payload[i+4:i+8]) != "btrt" {
			continue
		}
		maxBr := binary.BigEndian.Uint32(payload[i+12 : i+16])
		avgBr := binary.BigEndian.Uint32(payload[i+16 : i+20])
		br := avgBr
		if br == 0 {
			br = maxBr
		}
		if br > 0 {
			kbps := float64(br) / 1000.0
			if isAudio && meta.ABitrateKbps <= 0 {
				meta.ABitrateKbps = kbps
			} else if !isAudio && meta.VBitrateKbps <= 0 {
				meta.VBitrateKbps = kbps
			}
		}
		return
	}
}

func cleanEncoderValue(raw string) string {
	val := strings.TrimSpace(raw)
	low := strings.ToLower(val)
	if val == "" || low == "data" || low == "n/a" || low == "none" || len(val) < 2 || len(val) > 128 {
		return ""
	}
	return val
}

func parseMP4BoxesWithState(f *os.File, start int64, end int64, depth int, meta *nativeMeta, st *mp4ScanState) {
	if depth > maxMP4ScanDepth || end <= start {
		return
	}
	pos := start
	for pos+8 <= end {
		if _, err := f.Seek(pos, io.SeekStart); err != nil {
			return
		}
		var hdr [8]byte
		if _, err := io.ReadFull(f, hdr[:]); err != nil {
			return
		}
		boxSize := int64(binary.BigEndian.Uint32(hdr[0:4]))
		boxType := string(hdr[4:8])
		hdrLen := int64(8)
		if boxSize == 1 {
			var ext [8]byte
			if _, err := io.ReadFull(f, ext[:]); err != nil {
				return
			}
			boxSize = int64(binary.BigEndian.Uint64(ext[:]))
			hdrLen = 16
		} else if boxSize == 0 {
			boxSize = end - pos
		}
		if boxSize < hdrLen || pos+boxSize > end {
			break
		}
		payloadStart := pos + hdrLen
		payloadEnd := pos + boxSize

		switch boxType {
		case "trak":
			trkState := &mp4ScanState{
				videoDurSec:    st.videoDurSec,
				videoDataBytes: st.videoDataBytes,
				audioDurSec:    st.audioDurSec,
				audioDataBytes: st.audioDataBytes,
			}
			parseMP4BoxesWithState(f, payloadStart, payloadEnd, depth+1, meta, trkState)
			isVideoTrack := trkState.trackKind == "vide" || (trkState.trackKind != "soun" && trkState.hasVideoSample)
			if isVideoTrack {
				effDur := trkState.trackDurSec
				if effDur <= 0 && trkState.trackSampleDur > 0 && trkState.trackTimeScale > 0 {
					effDur = float64(trkState.trackSampleDur) / float64(trkState.trackTimeScale)
				}
				if effDur > st.videoDurSec {
					st.videoDurSec = effDur
				}
				if meta.DurationSec <= 0 && effDur > 0 {
					meta.DurationSec = effDur
				}
				if trkState.trackDataBytes > 0 {
					st.videoDataBytes += trkState.trackDataBytes
				}
				if meta.FPS <= 0 {
					var fps float64
					if trkState.trackSampleSum > 0 && trkState.trackTimeScale > 0 && trkState.trackSampleDur > 0 {
						fps = calcFPSFromSTTS(uint32(trkState.trackTimeScale), trkState.trackSampleSum, trkState.trackSampleDur)
					}
					sampleCnt := trkState.trackSampleSum
					if sampleCnt == 0 {
						sampleCnt = trkState.trackSampleCnt
					}
					if (fps <= 0.5 || fps >= 240.0) && sampleCnt > 0 && effDur > 0 {
						fps = float64(sampleCnt) / effDur
					} else if (fps <= 0.5 || fps >= 240.0) && sampleCnt > 0 && meta.DurationSec > 0 {
						fps = float64(sampleCnt) / meta.DurationSec
					}
					if fps > 0.5 && fps < 240.0 {
						meta.FPS = fps
					}
				}
			} else if trkState.trackKind == "soun" {
				effDur := trkState.trackDurSec
				if effDur <= 0 && trkState.trackSampleDur > 0 && trkState.trackTimeScale > 0 {
					effDur = float64(trkState.trackSampleDur) / float64(trkState.trackTimeScale)
				}
				if effDur > st.audioDurSec {
					st.audioDurSec = effDur
				}
				if trkState.trackDataBytes > 0 {
					st.audioDataBytes += trkState.trackDataBytes
				}
			}
		case "moov", "mdia", "minf", "stbl", "meta":
			childStart := payloadStart
			if boxType == "meta" && payloadEnd-payloadStart >= 4 {
				childStart += 4
			}
			parseMP4BoxesWithState(f, childStart, payloadEnd, depth+1, meta, st)
		case "hdlr":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 12 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 12 {
					st.trackKind = string(buf[8:12])
				}
			}
		case "mdhd":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 20 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					ver := buf[0]
					if ver == 1 && len(buf) >= 32 {
						scale := uint64(binary.BigEndian.Uint32(buf[20:24]))
						dur := binary.BigEndian.Uint64(buf[24:32])
						if scale > 0 {
							st.trackTimeScale = scale
						}
						if scale > 0 && dur > 0 {
							st.trackDurSec = float64(dur) / float64(scale)
						}
					} else if ver == 0 && len(buf) >= 20 {
						scale := uint64(binary.BigEndian.Uint32(buf[12:16]))
						dur := uint64(binary.BigEndian.Uint32(buf[16:20]))
						if scale > 0 {
							st.trackTimeScale = scale
						}
						if scale > 0 && dur > 0 {
							st.trackDurSec = float64(dur) / float64(scale)
						}
					}
				}
			}
		case "stts":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 8 && st.trackKind == "vide" {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 8 {
					entryCount := int(binary.BigEndian.Uint32(buf[4:8]))
					if entryCount > 500000 {
						entryCount = 500000
					}
					var totalSamples uint64
					var totalDelta uint64
					off := 8
					for i := 0; i < entryCount && off+8 <= len(buf); i++ {
						sampleCount := uint64(binary.BigEndian.Uint32(buf[off : off+4]))
						sampleDelta := uint64(binary.BigEndian.Uint32(buf[off+4 : off+8]))
						totalSamples += sampleCount
						totalDelta += sampleCount * sampleDelta
						off += 8
					}
					st.trackSampleSum = totalSamples
					st.trackSampleDur = totalDelta
				}
			}
		case "stsz":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 12 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 12 {
					constSampleSize := uint64(binary.BigEndian.Uint32(buf[4:8]))
					sampleCount := int(binary.BigEndian.Uint32(buf[8:12]))
					if sampleCount > 0 {
						st.trackSampleCnt = uint64(sampleCount)
					}
					if constSampleSize > 0 && sampleCount > 0 {
						st.trackDataBytes = constSampleSize * uint64(sampleCount)
					} else {
						if sampleCount > 500000 {
							sampleCount = 500000
						}
						var sumBytes uint64
						off := 12
						for i := 0; i < sampleCount && off+4 <= len(buf); i++ {
							sumBytes += uint64(binary.BigEndian.Uint32(buf[off : off+4]))
							off += 4
						}
						st.trackDataBytes = sumBytes
					}
				}
			}
		case "colr":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 4 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 4 {
					applyColrNCLX(buf, meta)
				}
			}
		case "mvhd":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 20 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					ver := buf[0]
					if ver == 1 && len(buf) >= 32 {
						cTime := binary.BigEndian.Uint64(buf[4:12])
						scale := uint64(binary.BigEndian.Uint32(buf[20:24]))
						dur := binary.BigEndian.Uint64(buf[24:32])
						if meta.CreateTime.IsZero() {
							meta.CreateTime = mp4EpochToTime(cTime)
						}
						if scale > 0 && meta.DurationSec <= 0 {
							meta.DurationSec = float64(dur) / float64(scale)
						}
					} else if ver == 0 && len(buf) >= 20 {
						cTime := uint64(binary.BigEndian.Uint32(buf[4:8]))
						scale := uint64(binary.BigEndian.Uint32(buf[12:16]))
						dur := uint64(binary.BigEndian.Uint32(buf[16:20]))
						if meta.CreateTime.IsZero() {
							meta.CreateTime = mp4EpochToTime(cTime)
						}
						if scale > 0 && meta.DurationSec <= 0 {
							meta.DurationSec = float64(dur) / float64(scale)
						}
					}
				}
			}
		case "tkhd":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 80 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					ver := buf[0]
					if ver == 0 && len(buf) >= 84 {
						w := float64(binary.BigEndian.Uint32(buf[76:80])) / 65536.0
						h := float64(binary.BigEndian.Uint32(buf[80:84])) / 65536.0
						if w > 0 && h > 0 && (meta.Width == 0 || meta.Height == 0) {
							meta.Width = int(math.Round(w))
							meta.Height = int(math.Round(h))
						}
					} else if ver == 1 && len(buf) >= 96 {
						w := float64(binary.BigEndian.Uint32(buf[88:92])) / 65536.0
						h := float64(binary.BigEndian.Uint32(buf[92:96])) / 65536.0
						if w > 0 && h > 0 && (meta.Width == 0 || meta.Height == 0) {
							meta.Width = int(math.Round(w))
							meta.Height = int(math.Round(h))
						}
					}
				}
			}
		case "udta":
			parseMP4EncoderBox(f, payloadStart, payloadEnd, meta)
			parseMP4BoxesWithState(f, payloadStart, payloadEnd, depth+1, meta, st)
		case "stsd":
			bodyLen := payloadEnd - payloadStart
			if bodyLen >= 8 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 8 {
					entryCount := int(binary.BigEndian.Uint32(buf[4:8]))
					off := 8
					for i := 0; (entryCount <= 0 || i < entryCount) && off+8 <= len(buf); i++ {
						entrySize := int(binary.BigEndian.Uint32(buf[off : off+4]))
						if entrySize < 8 || off+entrySize > len(buf) {
							break
						}
						entry := buf[off : off+entrySize]
						entryType := string(entry[4:8])
						switch entryType {
						case "avc1", "avc3":
							st.hasVideoSample = true
							if meta.VCodec == "" {
								meta.VCodec = "h264"
							}
							parseAVCCProfileLevel(entry, meta)
							applyMP4BtrtBox(entry, false, meta)
							if okDV, dvLabel := detectDolbyVisionInSampleEntry(entry); okDV && meta.HDRMode == "" {
								meta.HDRMode = dvLabel
							}
							parseSampleEntryColr(entry, meta)
							parseSampleEntryAVCCColor(entry, meta)
						case "hev1", "hvc1":
							st.hasVideoSample = true
							if meta.VCodec == "" {
								meta.VCodec = "hevc"
							}
							applyMP4BtrtBox(entry, false, meta)
							if okDV, dvLabel := detectDolbyVisionInSampleEntry(entry); okDV && meta.HDRMode == "" {
								meta.HDRMode = dvLabel
							}
						case "dvh1", "dvhe":
							st.hasVideoSample = true
							if meta.VCodec == "" {
								meta.VCodec = "hevc"
							}
							applyMP4BtrtBox(entry, false, meta)
							if _, dvLabel := detectDolbyVisionInSampleEntry(entry); dvLabel != "" {
								meta.HDRMode = dvLabel
							} else if meta.HDRMode == "" {
								meta.HDRMode = "Dolby Vision"
							}
						case "av01":
							st.hasVideoSample = true
							if meta.VCodec == "" {
								meta.VCodec = "av1"
							}
							applyMP4BtrtBox(entry, false, meta)
							if okDV, dvLabel := detectDolbyVisionInSampleEntry(entry); okDV && meta.HDRMode == "" {
								meta.HDRMode = dvLabel
							}
						case "mp4a", "lpcm", "sowt", "twos", "alac", "ac-3", "ec-3", "Opus":
							applyMP4BtrtBox(entry, true, meta)
							if meta.ACodec == "" {
								switch entryType {
								case "mp4a":
									meta.ACodec = "aac"
								case "ec-3":
									meta.ACodec = "eac3"
								case "ac-3":
									meta.ACodec = "ac3"
								case "Opus":
									meta.ACodec = "opus"
								case "alac":
									meta.ACodec = "alac"
								default:
									meta.ACodec = entryType
								}
							}
							if meta.ASampleRate == 0 {
								if sr := extractMP4AudioSampleRate(entry); sr > 0 {
									meta.ASampleRate = sr
								}
							}
							if entryType == "ec-3" {
								if okAtmos, src := detectDolbyAtmosInEC3Entry(entry); okAtmos {
									meta.AudioTags.HasAtmos = true
									meta.AudioTags.AtmosSource = src
								} else if !meta.AudioTags.HasDolby51 {
									meta.AudioTags.HasDolby51 = true
									meta.AudioTags.Dolby51Source = "mp4:stsd:ec-3"
								}
							} else if entryType == "ac-3" && !meta.AudioTags.HasDolby51 {
								meta.AudioTags.HasDolby51 = true
								meta.AudioTags.Dolby51Source = "mp4:stsd:ac-3"
							}
						}
						off += entrySize
					}
				}
			}
		}
		pos = payloadEnd
	}
}

func normalizeAudioSampleRateHz(sr int) int {
	if sr >= 4000 && sr <= 384000 {
		return sr
	}
	return 0
}

func extractMP4AudioSampleRate(entry []byte) int {
	if len(entry) >= 36 {
		rawSR := binary.BigEndian.Uint32(entry[32:36])
		if sr := normalizeAudioSampleRateHz(int(rawSR >> 16)); sr > 0 {
			return sr
		}
	}
	if len(entry) >= 40 {
		ver := binary.BigEndian.Uint16(entry[16:18])
		if ver == 2 {
			bits := binary.BigEndian.Uint64(entry[32:40])
			if bits != 0 {
				fVal := math.Float64frombits(bits)
				if !math.IsNaN(fVal) && !math.IsInf(fVal, 0) {
					if sr := normalizeAudioSampleRateHz(int(math.Round(fVal))); sr > 0 {
						return sr
					}
				}
			}
		}
	}
	if len(entry) > 16 {
		if sr := parseESDSSampleRate(entry[16:]); sr > 0 {
			return sr
		}
	}
	return 0
}

func calcFPSFromSTTS(timescale uint32, totalSamples uint64, totalDuration uint64) float64 {
	if timescale == 0 || totalSamples == 0 || totalDuration == 0 {
		return 0
	}
	return (float64(totalSamples) * float64(timescale)) / float64(totalDuration)
}

func parseESDSSampleRate(payload []byte) int {
	idxTable := []int{
		96000, 88200, 64000, 48000, 44100, 32000,
		24000, 22050, 16000, 12000, 11025, 8000, 7350,
	}
	for i := 0; i+4 <= len(payload); i++ {
		if string(payload[i:i+4]) == "esds" {
			bodyStart := i + 8
			if bodyStart+2 <= len(payload) {
				p := bodyStart
				if p+4 <= len(payload) && payload[p] <= 2 {
					p += 4
				}
				for p+2 <= len(payload) {
					tag := payload[p]
					p++
					var descLen int
					for k := 0; k < 4 && p < len(payload); k++ {
						b := payload[p]
						p++
						descLen = (descLen << 7) | int(b&0x7f)
						if (b & 0x80) == 0 {
							break
						}
					}
					if p+descLen > len(payload) {
						break
					}
					if tag == 0x05 && descLen >= 2 {
						b0 := payload[p]
						freqIdx := int(((b0 & 0x07) << 1) | (payload[p+1] >> 7))
						if freqIdx >= 0 && freqIdx < len(idxTable) {
							if sr := normalizeAudioSampleRateHz(idxTable[freqIdx]); sr > 0 {
								return sr
							}
						}
						if freqIdx == 0x0f && p+4 <= len(payload) {
							freq := int(uint32(payload[p+1])<<16 | uint32(payload[p+2])<<8 | uint32(payload[p+3]))
							if sr := normalizeAudioSampleRateHz(freq); sr > 0 {
								return sr
							}
						}
					}
					if tag == 0x03 {
						if descLen >= 3 {
							p += 3
						}
					} else if tag == 0x04 {
						if descLen >= 13 {
							p += 13
						}
					} else {
						p += descLen
					}
				}
			}
		}
	}
	return 0
}

func formatAudioSampleRateKHz(sampleRateHz int) string {
	if normalizeAudioSampleRateHz(sampleRateHz) == 0 {
		return "n/a"
	}
	khz := float64(sampleRateHz) / 1000.0
	s := strconv.FormatFloat(khz, 'f', 3, 64)
	s = strings.TrimRight(s, "0")
	s = strings.TrimRight(s, ".")
	return s + "kHz"
}

func formatTrackNumber(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	parts := strings.SplitN(s, "/", 2)
	cur := strings.TrimSpace(parts[0])
	if cur == "" {
		return ""
	}
	if len(parts) == 1 {
		return cur
	}
	tot := strings.TrimSpace(parts[1])
	if tot == "" {
		return cur
	}
	return fmt.Sprintf("%s /%s", cur, tot)
}

func decodeID3Text(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	enc := raw[0]
	payload := raw[1:]
	switch enc {
	case 0, 3:
		if idx := bytes.IndexByte(payload, 0); idx >= 0 {
			payload = payload[:idx]
		}
		return strings.TrimSpace(string(payload))
	case 1, 2:
		if len(payload) < 2 {
			return ""
		}
		var bo binary.ByteOrder = binary.LittleEndian
		startIdx := 0
		if payload[0] == 0xFF && payload[1] == 0xFE {
			bo = binary.LittleEndian
			startIdx = 2
		} else if payload[0] == 0xFE && payload[1] == 0xFF {
			bo = binary.BigEndian
			startIdx = 2
		} else if enc == 2 {
			bo = binary.BigEndian
		}
		u16 := make([]uint16, 0, (len(payload)-startIdx)/2)
		for i := startIdx; i+1 < len(payload); i += 2 {
			ch := bo.Uint16(payload[i : i+2])
			if ch == 0 {
				break
			}
			u16 = append(u16, ch)
		}
		return strings.TrimSpace(string(utf16.Decode(u16)))
	default:
		return ""
	}
}

func parseWAVFile(f *os.File, fileSize int64, meta *nativeMeta) {
	if fileSize < 12 || f == nil {
		return
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	var riffHdr [12]byte
	if _, err := io.ReadFull(f, riffHdr[:]); err != nil {
		return
	}
	if string(riffHdr[0:4]) != "RIFF" || string(riffHdr[8:12]) != "WAVE" {
		return
	}
	var dataChunkBytes uint64
	pos := int64(12)
	for pos+8 <= fileSize {
		if _, err := f.Seek(pos, io.SeekStart); err != nil {
			break
		}
		var chHdr [8]byte
		if _, err := io.ReadFull(f, chHdr[:]); err != nil {
			break
		}
		chunkID := string(chHdr[0:4])
		chunkSize := int64(binary.LittleEndian.Uint32(chHdr[4:8]))
		if chunkSize < 0 {
			break
		}
		payloadStart := pos + 8
		payloadEnd := payloadStart + chunkSize
		if payloadEnd > fileSize {
			payloadEnd = fileSize
		}
		bodyLen := payloadEnd - payloadStart

		switch chunkID {
		case "fmt ":
			if bodyLen >= 16 {
				buf := make([]byte, bodyLen)
				if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 16 {
					fmtTag := binary.LittleEndian.Uint16(buf[0:2])
					sampleRate := int(binary.LittleEndian.Uint32(buf[4:8]))
					byteRate := uint64(binary.LittleEndian.Uint32(buf[8:12]))
					bitsPerSample := int(binary.LittleEndian.Uint16(buf[14:16]))

					if sampleRate > 0 && meta.ASampleRate == 0 {
						meta.ASampleRate = sampleRate
					}
					switch fmtTag {
					case 0x0001:
						switch bitsPerSample {
						case 8:
							meta.ACodec = "pcm_u8"
						case 16:
							meta.ACodec = "pcm_s16le"
						case 24:
							meta.ACodec = "pcm_s24le"
						case 32:
							meta.ACodec = "pcm_s32le"
						default:
							meta.ACodec = "pcm_s16le"
						}
					case 0x0003:
						if bitsPerSample == 64 {
							meta.ACodec = "pcm_f64le"
						} else {
							meta.ACodec = "pcm_f32le"
						}
					case 0x0006:
						meta.ACodec = "pcm_alaw"
					case 0x0007:
						meta.ACodec = "pcm_mulaw"
					case 0xFFFE:
						if bodyLen >= 26 {
							subFmt := binary.LittleEndian.Uint16(buf[24:26])
							if subFmt == 0x0003 {
								meta.ACodec = "pcm_f32le"
							} else {
								switch bitsPerSample {
								case 24:
									meta.ACodec = "pcm_s24le"
								case 32:
									meta.ACodec = "pcm_s32le"
								default:
									meta.ACodec = "pcm_s16le"
								}
							}
						} else {
							meta.ACodec = "pcm_s16le"
						}
					default:
						if meta.ACodec == "" {
							meta.ACodec = fmt.Sprintf("wav_0x%04x", fmtTag)
						}
					}
					if byteRate > 0 && meta.ABitrateKbps <= 0 {
						meta.ABitrateKbps = float64(byteRate*8) / 1000.0
					}
				}
			}
		case "data":
			dataChunkBytes = uint64(bodyLen)
		}

		padded := chunkSize
		if padded%2 != 0 {
			padded++
		}
		nextPos := payloadStart + padded
		if nextPos <= pos {
			break
		}
		pos = nextPos
	}

	if meta.ASampleRate > 0 && dataChunkBytes > 0 && meta.DurationSec <= 0 && meta.ABitrateKbps > 0 {
		bytesPerSec := (meta.ABitrateKbps * 1000.0) / 8.0
		if bytesPerSec > 0 {
			meta.DurationSec = float64(dataChunkBytes) / bytesPerSec
		}
	}
}

func parseMPEG2PSFile(f *os.File, fileSize int64, meta *nativeMeta) {
	if f == nil || fileSize < 16 {
		return
	}
	scanLen := fileSize
	if scanLen > 8*1024*1024 {
		scanLen = 8 * 1024 * 1024
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	buf := make([]byte, scanLen)
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.ErrUnexpectedEOF {
		return
	}
	buf = buf[:n]

	fpsTable := [16]float64{
		0, 23.976, 24, 25, 29.97, 30, 50, 59.94, 60,
	}
	mpeg1SR := [4]int{44100, 48000, 32000, 0}
	mpeg2SR := [4]int{22050, 24000, 16000, 0}
	mp2Bitrates := [16]int{0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0}

	var foundSeq bool
	for i := 0; i+12 <= len(buf); i++ {
		if buf[i] != 0x00 || buf[i+1] != 0x00 || buf[i+2] != 0x01 {
			continue
		}
		sc := buf[i+3]

		if sc == 0xB3 && !foundSeq {
			foundSeq = true
			if meta.VCodec == "" {
				meta.VCodec = "mpeg2video"
			}
			w := int(buf[i+4])<<4 | int(buf[i+5]>>4)
			h := int(buf[i+5]&0x0F)<<8 | int(buf[i+6])
			if w > 0 && h > 0 && (meta.Width == 0 || meta.Height == 0) {
				meta.Width = w
				meta.Height = h
			}
			frCode := buf[i+7] & 0x0F
			if int(frCode) < len(fpsTable) && fpsTable[frCode] > 0 && meta.FPS <= 0 {
				meta.FPS = fpsTable[frCode]
			}
			brUnits := uint32(buf[i+8])<<10 | uint32(buf[i+9])<<2 | uint32(buf[i+10]>>6)
			if brUnits > 0 && meta.VBitrateKbps <= 0 {
				meta.VBitrateKbps = float64(brUnits) * 0.4
			}
		}

		if sc == 0xB5 && i+5 < len(buf) {
			extID := (buf[i+4] >> 4) & 0x0F
			if extID == 2 && i+10 < len(buf) {
				colorDesc := (buf[i+4] >> 0) & 0x01
				if colorDesc == 1 {
					prim := buf[i+5]
					trc := buf[i+6]
					mat := buf[i+7]
					applyColrNCLX([]byte{
						'n', 'c', 'l', 'x',
						0, prim,
						0, trc,
						0, mat,
					}, meta)
				}
			}
		}

		if sc >= 0xC0 && sc <= 0xDF && meta.ACodec == "" {
			pesLen := int(binary.BigEndian.Uint16(buf[i+4 : i+6]))
			end := i + 6 + pesLen
			if pesLen <= 0 || end > len(buf) {
				end = i + 2048
				if end > len(buf) {
					end = len(buf)
				}
			}
			for p := i + 6; p+4 <= end; p++ {
				if buf[p] == 0xFF && (buf[p+1]&0xE0) == 0xE0 {
					ver := (buf[p+1] >> 3) & 0x03
					layer := (buf[p+1] >> 1) & 0x03
					brIdx := (buf[p+2] >> 4) & 0x0F
					srIdx := (buf[p+2] >> 2) & 0x03
					if (ver == 3 || ver == 2) && (layer == 2 || layer == 3) && brIdx > 0 && brIdx < 15 && srIdx < 3 {
						if layer == 2 {
							meta.ACodec = "mp2"
						} else {
							meta.ACodec = "mp1"
						}
						if ver == 3 {
							meta.ASampleRate = mpeg1SR[srIdx]
						} else {
							meta.ASampleRate = mpeg2SR[srIdx]
						}
						if br := mp2Bitrates[brIdx]; br > 0 && meta.ABitrateKbps <= 0 {
							meta.ABitrateKbps = float64(br)
						}
						break
					}
				}
			}
		}
	}

	if meta.DurationSec <= 0 && meta.VBitrateKbps > 0 && fileSize > 0 {
		totalKbps := meta.VBitrateKbps + meta.ABitrateKbps
		if totalKbps > 0 {
			meta.DurationSec = (float64(fileSize) * 8.0) / (totalKbps * 1000.0)
		}
	}
}

func parseMP3AudioHeader(f *os.File, fileSize int64, meta *nativeMeta) {
	if fileSize < 16 || f == nil {
		return
	}
	var searchStart int64 = 0
	if _, err := f.Seek(0, io.SeekStart); err == nil {
		var id3Hdr [10]byte
		if n, err := io.ReadFull(f, id3Hdr[:]); err == nil && n == 10 && string(id3Hdr[0:3]) == "ID3" {
			tagSize := int64((int(id3Hdr[6]&0x7f) << 21) | (int(id3Hdr[7]&0x7f) << 14) | (int(id3Hdr[8]&0x7f) << 7) | int(id3Hdr[9]&0x7f))
			searchStart = 10 + tagSize
		}
	}
	if searchStart >= fileSize-4 {
		searchStart = 0
	}
	scanLen := fileSize - searchStart
	if scanLen > 256*1024 {
		scanLen = 256 * 1024
	}
	if scanLen < 4 {
		return
	}
	if _, err := f.Seek(searchStart, io.SeekStart); err != nil {
		return
	}
	buf := make([]byte, scanLen)
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.ErrUnexpectedEOF {
		return
	}
	buf = buf[:n]

	mpeg1Bitrates := []int{0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0}
	mpeg2Bitrates := []int{0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0}
	mpeg1SampleRates := []int{44100, 48000, 32000, 0}
	mpeg2SampleRates := []int{22050, 24000, 16000, 0}
	mpeg25SampleRates := []int{11025, 12000, 8000, 0}

	for i := 0; i+4 <= len(buf); i++ {
		if buf[i] == 0xFF && (buf[i+1]&0xE0) == 0xE0 {
			verBits := (buf[i+1] >> 3) & 0x03
			layerBits := (buf[i+1] >> 1) & 0x03
			brIdx := (buf[i+2] >> 4) & 0x0F
			srIdx := (buf[i+2] >> 2) & 0x03
			padBit := (buf[i+2] >> 1) & 0x01
			chanMode := (buf[i+3] >> 6) & 0x03

			if verBits == 1 || layerBits != 1 || brIdx == 0 || brIdx == 15 || srIdx == 3 {
				continue
			}
			var sr int
			var br int
			var spf int
			switch verBits {
			case 3:
				sr = mpeg1SampleRates[srIdx]
				br = mpeg1Bitrates[brIdx]
				spf = 1152
			case 2:
				sr = mpeg2SampleRates[srIdx]
				br = mpeg2Bitrates[brIdx]
				spf = 576
			case 0:
				sr = mpeg25SampleRates[srIdx]
				br = mpeg2Bitrates[brIdx]
				spf = 576
			}
			if sr <= 0 || br <= 0 {
				continue
			}
			if meta.ACodec == "" {
				meta.ACodec = "mp3"
			}
			if meta.ASampleRate == 0 {
				meta.ASampleRate = sr
			}
			frameBytes := (spf/8*br*1000)/sr + int(padBit)
			if frameBytes < 24 {
				frameBytes = 24
			}

			xingOff := i + 4
			if verBits == 3 {
				if chanMode == 3 {
					xingOff += 17
				} else {
					xingOff += 32
				}
			} else {
				if chanMode == 3 {
					xingOff += 9
				} else {
					xingOff += 17
				}
			}

			if xingOff+8 <= len(buf) {
				tag4 := string(buf[xingOff : xingOff+4])
				if tag4 == "Xing" || tag4 == "Info" {
					flags := binary.BigEndian.Uint32(buf[xingOff+4 : xingOff+8])
					p := xingOff + 8
					var totalFrames uint32
					var totalBytes uint32
					if (flags & 0x0001) != 0 {
						if p+4 <= len(buf) {
							totalFrames = binary.BigEndian.Uint32(buf[p : p+4])
							p += 4
						}
					}
					if (flags & 0x0002) != 0 {
						if p+4 <= len(buf) {
							totalBytes = binary.BigEndian.Uint32(buf[p : p+4])
							p += 4
						}
					}
					if totalFrames > 0 && sr > 0 {
						durSec := float64(uint64(totalFrames)*uint64(spf)) / float64(sr)
						if durSec > 0 {
							if meta.DurationSec <= 0 {
								meta.DurationSec = durSec
							}
							if totalBytes > 0 && meta.ABitrateKbps <= 0 {
								meta.ABitrateKbps = (float64(totalBytes) * 8.0) / (durSec * 1000.0)
							}
						}
					}
				}
			}

			if meta.ABitrateKbps <= 0 {
				meta.ABitrateKbps = float64(br)
			}
			if meta.DurationSec <= 0 {
				audioBytes := fileSize - searchStart
				if audioBytes > 0 && meta.ABitrateKbps > 0 {
					meta.DurationSec = (float64(audioBytes) * 8.0) / (meta.ABitrateKbps * 1000.0)
				}
			}
			break
		}
	}
}

func parseID3v2File(f *os.File, size int64, meta *nativeMeta) {
	if size < 16 {
		return
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return
	}
	var hdr [10]byte
	if _, err := io.ReadFull(f, hdr[:]); err != nil {
		return
	}
	if string(hdr[:3]) != "ID3" {
		return
	}
	verMajor := hdr[3]
	tagSize := int64((int(hdr[6]&0x7f) << 21) | (int(hdr[7]&0x7f) << 14) | (int(hdr[8]&0x7f) << 7) | int(hdr[9]&0x7f))
	readLimit := tagSize
	if readLimit > maxID3TagReadBytes {
		readLimit = maxID3TagReadBytes
	}
	if 10+readLimit > size {
		readLimit = size - 10
	}
	if readLimit <= 0 {
		return
	}
	buf := make([]byte, readLimit)
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.ErrUnexpectedEOF {
		return
	}
	buf = buf[:n]
	if meta.ACodec == "" {
		meta.ACodec = "mp3"
	}
	pos := 0
	for pos+10 <= len(buf) {
		frameID := string(buf[pos : pos+4])
		var fSize int
		if verMajor == 4 {
			fSize = (int(buf[pos+4]&0x7f) << 21) | (int(buf[pos+5]&0x7f) << 14) | (int(buf[pos+6]&0x7f) << 7) | int(buf[pos+7]&0x7f)
		} else {
			fSize = int(binary.BigEndian.Uint32(buf[pos+4 : pos+8]))
		}
		pos += 10
		if fSize <= 0 || pos+fSize > len(buf) {
			break
		}
		fData := buf[pos : pos+fSize]
		switch frameID {
		case "TIT2":
			if txt := decodeID3Text(fData); txt != "" && meta.Title == "" {
				meta.Title = txt
			}
		case "TPE1":
			if txt := decodeID3Text(fData); txt != "" && meta.Artist == "" {
				meta.Artist = txt
			}
		case "TALB":
			if txt := decodeID3Text(fData); txt != "" && meta.Album == "" {
				meta.Album = txt
			}
		case "TRCK":
			if txt := decodeID3Text(fData); txt != "" && meta.TrackNumber == "" {
				meta.TrackNumber = formatTrackNumber(txt)
			}
		case "TCOM":
			if txt := decodeID3Text(fData); txt != "" && meta.Composer == "" {
				meta.Composer = txt
			}
		case "TEXT":
			if txt := decodeID3Text(fData); txt != "" && meta.Lyricist == "" {
				meta.Lyricist = txt
			}
		case "TDRC", "TYER":
			txt := decodeID3Text(fData)
			if txt != "" {
				if len(txt) >= 4 && meta.Year == "" {
					if yr, err := strconv.Atoi(txt[:4]); err == nil && yr >= 1900 && yr <= 2100 {
						meta.Year = txt[:4]
					}
				}
				if meta.CreateTime.IsZero() {
					if t := parseExifDateStr(txt); !t.IsZero() {
						meta.CreateTime = t
						meta.YearOnlyCreate = false
					} else if len(txt) >= 4 {
						if yr, err := strconv.Atoi(txt[:4]); err == nil && yr >= 1970 && yr <= 2100 {
							meta.YearOnlyCreate = true
						}
					}
				}
			}
		case "TSSE":
			txt := decodeID3Text(fData)
			if txt != "" && meta.EditingSoftware == "" {
				meta.EditingSoftware = txt
			}
		case "TXXX":
			txt := decodeID3Text(fData)
			low := strings.ToLower(txt)
			if strings.Contains(low, "replaygain_track_gain") {
				meta.HasReplayGain = true
				if idx := strings.IndexAny(txt, " \t"); idx >= 0 {
					meta.ReplayGainTrack = strings.TrimSpace(txt[idx+1:])
				}
			} else if strings.Contains(low, "replaygain_album_gain") {
				meta.HasReplayGain = true
				if idx := strings.IndexAny(txt, " \t"); idx >= 0 {
					meta.ReplayGainAlbum = strings.TrimSpace(txt[idx+1:])
				}
			}
		}
		pos += fSize
	}
}

type XxHashValue struct {
	Algorithm string `json:"algorithm,omitempty"`
	Value     string `json:"value,omitempty"`
}

type HybridHash struct {
	Mode   string       `json:"mode,omitempty"`
	SHA256 string       `json:"sha256,omitempty"`
	XXHash *XxHashValue `json:"xxhash,omitempty"`
}

func computeXxHash64(f *os.File) (*XxHashValue, error) {
	if f == nil {
		return nil, nil
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	h := xxhash.New()
	if _, err := io.Copy(h, f); err != nil {
		return nil, err
	}
	return &XxHashValue{
		Algorithm: "xxh64",
		Value:     fmt.Sprintf("%016x", h.Sum64()),
	}, nil
}

func buildHybridHash(f *os.File, kind string) (*HybridHash, error) {
	hh := &HybridHash{Mode: "media-sha256-other-xxhash"}
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "image", "video", "audio":
		hh.SHA256 = calcFileSHA256(f)
		return hh, nil
	default:
		x, err := computeXxHash64(f)
		if err != nil {
			return nil, err
		}
		hh.XXHash = x
		return hh, nil
	}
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

func isExiftoolFolderReady(binPath string) bool {
	if strings.TrimSpace(binPath) == "" {
		return false
	}
	dir := filepath.Dir(binPath)
	companionDirs := []string{
		filepath.Join(dir, "exiftool_files"),
	}
	for _, cDir := range companionDirs {
		if fi, err := os.Stat(cDir); err == nil && fi.IsDir() {
			return true
		}
	}
	return false
}

func hasExiftool() (bool, string) {
	exiftoolAvailableOnce.Do(func() {
		p := resolveToolBinary([]string{"exiftool.exe", "exiftool"})
		if strings.TrimSpace(p) == "" || !isExiftoolFolderReady(p) {
			exiftoolAvailableBin = false
			exiftoolAvailablePath = ""
			return
		}
		exiftoolAvailableBin = true
		exiftoolAvailablePath = p
	})
	return exiftoolAvailableBin, exiftoolAvailablePath
}

func runExiftoolEnrich(ctx context.Context, filePath string, meta *nativeMeta) bool {
	ok, binPath := hasExiftool()
	if !ok || strings.TrimSpace(binPath) == "" || !isExiftoolFolderReady(binPath) {
		return false
	}
	cctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, binPath, "-j", "-n", "-Make", "-Model", "-Software", "-DateTimeOriginal", "-CreateDate", "-GPSLatitude", "-GPSLongitude", filePath)
	out, err := cmd.Output()
	if err != nil || len(out) == 0 {
		return false
	}
	var rows []map[string]any
	if err := json.Unmarshal(out, &rows); err != nil || len(rows) == 0 {
		return false
	}
	r := rows[0]
	getStr := func(k string) string {
		if v, exists := r[k]; exists && v != nil {
			s := strings.TrimSpace(fmt.Sprint(v))
			if s != "" && s != "<nil>" {
				return s
			}
		}
		return ""
	}
	if makeStr := getStr("Make"); makeStr != "" && meta.CameraModel == "" {
		meta.CameraModel = makeStr
	}
	if modelStr := getStr("Model"); modelStr != "" {
		if meta.CameraModel != "" && !strings.Contains(strings.ToLower(meta.CameraModel), strings.ToLower(modelStr)) {
			meta.CameraModel = strings.TrimSpace(meta.CameraModel + " " + modelStr)
		} else if meta.CameraModel == "" {
			meta.CameraModel = modelStr
		}
	}
	if swStr := getStr("Software"); swStr != "" && meta.EditingSoftware == "" {
		meta.EditingSoftware = swStr
	}
	if dtOrig := getStr("DateTimeOriginal"); dtOrig != "" && meta.ShootTime.IsZero() {
		if t := parseExifDateStr(dtOrig); !t.IsZero() {
			meta.ShootTime = t
		}
	}
	if dtCr := getStr("CreateDate"); dtCr != "" && meta.CreateTime.IsZero() {
		if t := parseExifDateStr(dtCr); !t.IsZero() {
			meta.CreateTime = t
		}
	}
	if getStr("GPSLatitude") != "" && getStr("GPSLongitude") != "" {
		meta.HasGPS = true
	}
	return true
}

func hasFFprobe() (bool, string) {
	ffprobeAvailableOnce.Do(func() {
		p := resolveToolBinary([]string{"ffprobe.exe", "ffprobe"})
		ffprobeAvailableBin = (p != "")
		ffprobeAvailablePath = p
	})
	return ffprobeAvailableBin, ffprobeAvailablePath
}

func hasFFmpeg() (bool, string) {
	ffmpegAvailableOnce.Do(func() {
		p := resolveToolBinary([]string{"ffmpeg.exe", "ffmpeg"})
		ffmpegAvailableBin = (p != "")
		ffmpegAvailablePath = p
	})
	return ffmpegAvailableBin, ffmpegAvailablePath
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

type ffprobeStream struct {
	CodecType      string            `json:"codec_type"`
	CodecName      string            `json:"codec_name"`
	Profile        string            `json:"profile"`
	Level          int               `json:"level"`
	Width          int               `json:"width"`
	Height         int               `json:"height"`
	RFrameRate     string            `json:"r_frame_rate"`
	AvgFrameRate   string            `json:"avg_frame_rate"`
	BitRate        string            `json:"bit_rate"`
	SampleRate     string            `json:"sample_rate"`
	ColorSpace     string            `json:"color_space"`
	ColorPrimaries string            `json:"color_primaries"`
	ColorTrc       string            `json:"color_transfer"`
	Tags           map[string]string `json:"tags"`
}

type ffprobeFormat struct {
	Duration string            `json:"duration"`
	BitRate  string            `json:"bit_rate"`
	Tags     map[string]string `json:"tags"`
}

type ffprobeOutput struct {
	Streams []ffprobeStream `json:"streams"`
	Format  ffprobeFormat   `json:"format"`
}

func applyReplayGainTags(tags map[string]string, meta *nativeMeta) {
	if meta == nil || len(tags) == 0 {
		return
	}
	for k, v := range tags {
		val := strings.TrimSpace(v)
		if val == "" {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "replaygain_track_gain":
			meta.HasReplayGain = true
			if meta.ReplayGainTrack == "" {
				meta.ReplayGainTrack = val
			}
		case "replaygain_album_gain":
			meta.HasReplayGain = true
			if meta.ReplayGainAlbum == "" {
				meta.ReplayGainAlbum = val
			}
		}
	}
}

func runFFprobeEnrich(ctx context.Context, filePath string, meta *nativeMeta) bool {
	ok, binPath := hasFFprobe()
	if !ok || binPath == "" {
		return false
	}
	cctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, binPath, "-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", filePath)
	out, err := cmd.Output()
	if err != nil || len(out) == 0 {
		return false
	}
	var parsed ffprobeOutput
	if err := json.Unmarshal(out, &parsed); err != nil {
		return false
	}
	if d, err := strconv.ParseFloat(strings.TrimSpace(parsed.Format.Duration), 64); err == nil && d > 0 && meta.DurationSec <= 0 {
		meta.DurationSec = d
	}
	for k, v := range parsed.Format.Tags {
		kl := strings.ToLower(k)
		if (kl == "creation_time" || kl == "date") && meta.CreateTime.IsZero() {
			if t := parseExifDateStr(v); !t.IsZero() {
				meta.CreateTime = t
			}
		} else if kl == "encoder" && meta.EditingSoftware == "" {
			meta.EditingSoftware = strings.TrimSpace(v)
		}
	}
	for _, st := range parsed.Streams {
		switch st.CodecType {
		case "video":
			if st.Width > 0 && st.Height > 0 && (meta.Width == 0 || meta.Height == 0) {
				meta.Width = st.Width
				meta.Height = st.Height
			}
			if st.CodecName != "" && meta.VCodec == "" {
				meta.VCodec = st.CodecName
			}
			if st.Profile != "" && meta.VProfile == "" {
				meta.VProfile = st.Profile
			}
			if st.Level > 0 && meta.VLevel == "" {
				meta.VLevel = strconv.Itoa(st.Level)
			}
			if fps := parseFracFPS(st.AvgFrameRate); fps > 0 && meta.FPS <= 0 {
				meta.FPS = fps
			} else if fps := parseFracFPS(st.RFrameRate); fps > 0 && meta.FPS <= 0 {
				meta.FPS = fps
			}
			if br, err := strconv.ParseFloat(strings.TrimSpace(st.BitRate), 64); err == nil && br > 0 && meta.VBitrateKbps <= 0 {
				meta.VBitrateKbps = br / 1000.0
			}
			if st.ColorSpace != "" && meta.ColorSpace == "" {
				meta.ColorSpace = st.ColorSpace
			}
			if (strings.Contains(strings.ToLower(st.ColorTrc), "smpte2084") || strings.Contains(strings.ToLower(st.ColorTrc), "arib-std-b67")) && meta.HDRMode == "" {
				meta.HDRMode = st.ColorTrc
			}
			if meta.ColorSpace == "" {
				if st.ColorSpace != "" {
					meta.ColorSpace = st.ColorSpace
				} else if st.ColorPrimaries != "" {
					meta.ColorSpace = st.ColorPrimaries
				}
			}
			if meta.HDRMode == "" && st.ColorTrc != "" {
				trc := strings.ToLower(st.ColorTrc)
				switch {
				case strings.Contains(trc, "smpte2084"):
					meta.HDRMode = "HDR10 (PQ)"
				case strings.Contains(trc, "arib-std-b67"):
					meta.HDRMode = "HLG"
				case strings.Contains(trc, "bt709") || strings.Contains(trc, "bt470") || strings.Contains(trc, "iec61966"):
					meta.HDRMode = "SDR"
				}
			}
		case "audio":
			applyReplayGainTags(st.Tags, meta)
			if st.CodecName != "" && meta.ACodec == "" {
				meta.ACodec = st.CodecName
			}
			if br, err := strconv.ParseFloat(strings.TrimSpace(st.BitRate), 64); err == nil && br > 0 && meta.ABitrateKbps <= 0 {
				meta.ABitrateKbps = br / 1000.0
			}
			if sr, err := strconv.Atoi(strings.TrimSpace(st.SampleRate)); err == nil && sr > 0 && meta.ASampleRate == 0 {
				meta.ASampleRate = sr
			}
		}
	}
	applyReplayGainTags(parsed.Format.Tags, meta)
	return true
}

func parseAVCCProfileLevel(entry []byte, meta *nativeMeta) {
	if len(entry) < 16 || meta == nil {
		return
	}
	payload := entry[8:]
	for i := 0; i+11 <= len(payload); i++ {
		if string(payload[i+4:i+8]) != "avcC" {
			continue
		}
		avc := payload[i+8:]
		if len(avc) < 4 || avc[0] != 1 {
			return
		}
		profID := avc[1]
		levelID := avc[3]
		if meta.VProfile == "" {
			switch profID {
			case 66:
				meta.VProfile = "Baseline"
			case 77:
				meta.VProfile = "Main"
			case 88:
				meta.VProfile = "Extended"
			case 100:
				meta.VProfile = "High"
			case 110:
				meta.VProfile = "High 10"
			case 122:
				meta.VProfile = "High 4:2:2"
			case 244:
				meta.VProfile = "High 4:4:4 Predictive"
			}
		}
		if meta.VLevel == "" && levelID > 0 {
			meta.VLevel = strconv.Itoa(int(levelID))
		}
		return
	}
}

func applyFallbackBitrate(totalBytes uint64, durationSec float64, isAudio bool, meta *nativeMeta) {
	if totalBytes == 0 || durationSec <= 0 || meta == nil {
		return
	}
	kbps := (float64(totalBytes) * 8.0) / durationSec / 1000.0
	if isAudio && meta.ABitrateKbps <= 0 {
		meta.ABitrateKbps = kbps
	} else if !isAudio && meta.VBitrateKbps <= 0 {
		meta.VBitrateKbps = kbps
	}
}

func runFFmpegAudioCheck(ctx context.Context, filePath string) (string, string, string, bool) {
	ok, binPath := hasFFmpeg()
	if !ok || binPath == "" {
		return "n/a", "n/a", "n/a", false
	}
	cctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, binPath, "-hide_banner", "-nostats", "-i", filePath, "-af", "volumedetect", "-f", "null", "-")
	var stderrBuf bytes.Buffer
	cmd.Stderr = &stderrBuf
	_ = cmd.Run()
	txt := stderrBuf.String()
	reMean := regexp.MustCompile(`mean_volume:\s*([-\d.]+)\s*dB`)
	reMax := regexp.MustCompile(`max_volume:\s*([-\d.]+)\s*dB`)
	mMean := reMean.FindStringSubmatch(txt)
	mMax := reMax.FindStringSubmatch(txt)
	if len(mMean) < 2 && len(mMax) < 2 {
		return "n/a", "n/a", "n/a", false
	}
	meanStr := "n/a"
	maxStr := "n/a"
	flagStr := "OK"
	if len(mMean) >= 2 {
		meanStr = mMean[1] + " dB"
		if v, err := strconv.ParseFloat(mMean[1], 64); err == nil {
			if v <= muteVolThresholdDB {
				flagStr = "MUTE-VOL"
			} else if v <= lowVolThresholdDB {
				flagStr = "LOW-VOL"
			}
		}
	}
	if len(mMax) >= 2 {
		maxStr = mMax[1] + " dB"
	}
	return meanStr, maxStr, flagStr, true
}

func processSingleFile(
	ctx context.Context,
	filePath string,
	info os.FileInfo,
	tol int64,
	audioCheck bool,
	doSha256 bool,
	doXxhash bool,
	doHybrid bool,
	selfContained bool,
	extSem chan struct{},
	mb *mbClient,
	profile ResolvedAgeProfile,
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
	var xxhashVal *XxHashValue
	var hybridVal *HybridHash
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

		lowerExt := strings.ToLower(strings.TrimPrefix(ext, "."))
		switch lowerExt {
		case "jpg", "jpeg":
			parseJPEGFile(f, info.Size(), &meta)
		case "png":
			parsePNGFile(f, info.Size(), &meta)
		case "heic", "heif", "avif":
			parseHEICBoxes(f, 0, info.Size(), 0, &meta)
		case "tif", "tiff", "cr2", "nef", "arw", "dng":
			parseTIFFFile(f, info.Size(), &meta)
		case "webp":
			parseWebPFile(f, info.Size(), &meta)
		case "gif":
			parseGIFFile(f, info.Size(), &meta)
		case "bmp":
			parseBMPFile(f, info.Size(), &meta)
		case "mp4", "m4v", "mov", "m4a", "3gp":
			st := &mp4ScanState{}
			parseMP4BoxesWithState(f, 0, info.Size(), 0, &meta, st)
			videoDur := st.videoDurSec
			if videoDur <= 0 {
				videoDur = meta.DurationSec
			}
			applyFallbackBitrate(st.videoDataBytes, videoDur, false, &meta)
			audioDur := st.audioDurSec
			if audioDur <= 0 {
				audioDur = meta.DurationSec
			}
			if meta.VBitrateKbps <= 0 && meta.DurationSec > 0 && info.Size() > 0 {
				totalKbps := (float64(info.Size()) * 8.0) / meta.DurationSec / 1000.0
				remKbps := totalKbps - meta.ABitrateKbps
				if remKbps > 0 {
					meta.VBitrateKbps = remKbps
				}
			}
			applyFallbackBitrate(st.audioDataBytes, audioDur, true, &meta)
		case "wav":
			parseWAVFile(f, info.Size(), &meta)
		case "mp3":
			parseID3v2File(f, info.Size(), &meta)
			parseMP3AudioHeader(f, info.Size(), &meta)

			if fnMeta := parseMP3ArtistAlbumTitle(fileName); fnMeta.Matched {
				if meta.Artist == "" && fnMeta.Artist != "" {
					meta.Artist = fnMeta.Artist
				}
				if meta.Album == "" && fnMeta.Album != "" {
					meta.Album = fnMeta.Album
				}
				if meta.Title == "" && fnMeta.Title != "" {
					meta.Title = fnMeta.Title
				}
				if meta.TrackNumber == "" && fnMeta.Track != "" {
					meta.TrackNumber = formatTrackNumber(fnMeta.Track)
				}
				if meta.Year == "" && fnMeta.Year != "" {
					meta.Year = fnMeta.Year
				}
			}
		case "mpg", "mpeg":
			parseMPEG2PSFile(f, info.Size(), &meta)
		}

		if doHybrid {
			if h, hErr := buildHybridHash(f, kind); hErr == nil {
				hybridVal = h
			}

			if doXxhash {
				if x, xErr := computeXxHash64(f); xErr == nil {
					xxhashVal = x
				}
			}
		}
	}
	mismatch := checkExtensionMismatch(ext, headSlice)

	roleMask, extCreate, extMod := detectCameraAndFilenameMask(
		kind,
		filePath,
		baseNoExt,
		meta.CameraModel+" "+meta.EditingSoftware,
	)
	if extCreate.IsZero() && extMod.IsZero() {
		extCreate, extMod = parseFilenameTimes(baseNoExt)
	} else {
		fbStart, fbEnd := parseFilenameTimes(baseNoExt)
		if extCreate.IsZero() {
			extCreate = fbStart
		}
		if extMod.IsZero() {
			extMod = fbEnd
		}
	}

	eraEst := evaluateEra2000sEstimate(kind, fileName, &meta, extCreate, fsMod)
	eraEstPtr := &eraEst

	badges, mbInfo, measuredDB, peakDB, audioFlag := resolveBadgesForFile(
		ctx,
		filePath,
		kind,
		selfContained,
		audioCheck,
		extSem,
		mb,
		&meta,
		roleMask,
		eraEst,
		runExiftoolEnrich,
		runFFprobeEnrich,
		runFFmpegAudioCheck,
	)

	if meta.MeasuredDB == "" && measuredDB != "" && measuredDB != "n/a" {
		meta.MeasuredDB = measuredDB
	}
	if meta.PeakDB == "" && peakDB != "" && peakDB != "n/a" {
		meta.PeakDB = peakDB
	}
	if meta.AudioFlag == "" && audioFlag != "" && audioFlag != "n/a" {
		meta.AudioFlag = audioFlag
	}

	effectiveAudioFlag := meta.AudioFlag
	if effectiveAudioFlag == "" {
		effectiveAudioFlag = audioFlag
	}
	effectiveMeasuredDB := meta.MeasuredDB
	if effectiveMeasuredDB == "" {
		effectiveMeasuredDB = measuredDB
	}
	badges = ensureAudioVolumeBadge(badges, effectiveAudioFlag, effectiveMeasuredDB)

	tagCreateForEval := meta.CreateTime
	if meta.YearOnlyCreate {
		tagCreateForEval = time.Time{}
	}

	primeCreate, primeMod, _, _ := resolveStartAndEndCandidatesWithMask(
		kind,
		roleMask,
		meta.ShootTime,
		tagCreateForEval,
		extCreate,
		extMod,
		fsCreate,
		fsMod,
		meta.DurationSec,
	)

	// MUSICBRAINZ に RELEASED がある場合は RESOLVED DATE の CreateDt / ModifiedDt 共に採用
	if mbRelTime := extractMusicBrainzReleaseTime(mbInfo); !mbRelTime.IsZero() {
		primeCreate = mbRelTime
		primeMod = mbRelTime
	}

	syncStatus, skew := evaluateSyncStatusWithMask(
		kind,
		roleMask,
		meta.ShootTime,
		tagCreateForEval,
		extCreate,
		fsCreate,
		fsMod,
		tol,
	)

	ageApprox, relYear, lifeStage, ageLabel, ageSource := computeAgeMetadata(
		profile,
		kind,
		meta,
		primeCreate,
		fsCreate,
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
	aSrStr := formatAudioSampleRateKHz(meta.ASampleRate)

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
	meta.AudioTags.Title = meta.Title
	meta.AudioTags.Artist = meta.Artist
	meta.AudioTags.Album = meta.Album
	meta.AudioTags.Year = meta.Year
	meta.AudioTags.TrackNumber = meta.TrackNumber
	meta.AudioTags.Composer = meta.Composer
	meta.AudioTags.Lyricist = meta.Lyricist

	return MediaItem{
		MusicBrainz:   mbInfo,
		FileName:      fileName,
		FullName:      filePath,
		Path:          filePath,
		SHA256:        sha256Hex,
		XXHash:        xxhashVal,
		Hybrid:        hybridVal,
		ExtMismatch:   mismatch,
		FeatureBadges: badges,
		AgeApprox:     ageApprox,
		RelYear:       relYear,
		LifeStage:     lifeStage,
		AgeLabel:      ageLabel,
		AgeReckoning:  profile.AgeReckoning,
		AgeSource:     ageSource,
		Era2000s:      eraEstPtr,
		Audit: AuditInfo{
			SchemaVersion: helperSchemaVersion,
			SyncStatus:    syncStatus,
			PrimaryEpoch:  primaryEpoch,
			SkewSeconds:   skew,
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
			CreateDt:        DateField{Text: formatLocalTime(tagCreateForEval), Source: "embedded_tag"},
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
			MeasuredDB:      meta.MeasuredDB,
			PeakDB:          meta.PeakDB,
			AudioFlag:       meta.AudioFlag,
			Title:           meta.Title,
			Artist:          meta.Artist,
			Album:           meta.Album,
			Year:            meta.Year,
			TrackNumber:     meta.TrackNumber,
			Composer:        meta.Composer,
			Lyricist:        meta.Lyricist,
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

type seqState struct {
	LastSeq int `json:"last_seq"`
}

func resolveSeqFilePath() string {
	if exePath, err := os.Executable(); err == nil && strings.TrimSpace(exePath) != "" {
		if resolved, rErr := filepath.EvalSymlinks(exePath); rErr == nil && strings.TrimSpace(resolved) != "" {
			return filepath.Join(filepath.Dir(resolved), "seq.json")
		}
		return filepath.Join(filepath.Dir(exePath), "seq.json")
	}
	return "seq.json"
}

func loadLastSeq(seqPath string) (int, error) {
	data, err := os.ReadFile(seqPath)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	var st seqState
	if err := json.Unmarshal(data, &st); err != nil {
		return 0, err
	}
	if st.LastSeq < 0 {
		return 0, nil
	}
	return st.LastSeq, nil
}

func saveNextSeqAtomic(seqPath string, nextSeq int) error {
	dir := filepath.Dir(seqPath)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}

	tmpFile, err := os.CreateTemp(dir, ".seq-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmpFile.Name()
	cleanup := func() {
		_ = os.Remove(tmpName)
	}

	payload, err := json.MarshalIndent(seqState{LastSeq: nextSeq}, "", "  ")
	if err != nil {
		_ = tmpFile.Close()
		cleanup()
		return err
	}
	payload = append(payload, '\n')

	if _, err := tmpFile.Write(payload); err != nil {
		_ = tmpFile.Close()
		cleanup()
		return err
	}
	if err := tmpFile.Sync(); err != nil {
		_ = tmpFile.Close()
		cleanup()
		return err
	}
	if err := tmpFile.Close(); err != nil {
		cleanup()
		return err
	}
	if err := os.Rename(tmpName, seqPath); err != nil {
		cleanup()
		return err
	}
	return nil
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
	audioCheckFlag := flag.Bool("audio-check", false, "Run ffmpeg volumedetect loudness analysis")
	sha256Flag := flag.Bool("sha256", false, "Compute SHA-256 checksum for each file")
	xxhashFlag := flag.Bool("xxhash", false, "Compute XXHash64 checksum for each file")
	hybridFlag := flag.Bool("hybrid", false, "Compute Hybrid hash (SHA-256 for media, XXHash64 for others)")
	selfContainedFlag := flag.Bool("self-contained", false, "Disable external helper binaries (exiftool/ffprobe/ffmpeg)")
	versionFlag := flag.Bool("version", false, "Print helper version and exit")
	mbFlag := flag.Bool("musicbrainz", false, "Fetch first-release-date from MusicBrainz (Read-Only; uses mb_cache.json)")
	mbCacheFlag := flag.String("mb-cache", "", "Optional custom path for MusicBrainz JSON cache file")
	profileFlag := flag.String("profile", "", "Optional custom path for cpulse_profile.json")
	flag.Parse()
	tol := *toleranceFlag
	if tol < 0 {
		tol = 0
	}
	if *versionFlag {
		fmt.Printf("chrono_pulse-helper version %s (%s, schema=%d)\n", helperVersion, helperRelease, helperSchemaVersion)
		return
	}

	if flag.NArg() < 1 {
		fmt.Fprintln(os.Stderr, "Usage: chrono_pulse-helper [flags] <target_path>")
		os.Exit(2)
	}

	targetArg := flag.Arg(0)
	absTarget, err := filepath.Abs(targetArg)
	if err != nil {
		absTarget = targetArg
	}

	info, err := os.Stat(absTarget)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error accessing target path '%s': %v\n", absTarget, err)
		os.Exit(1)
	}

	var tasks []fileTask
	if !info.IsDir() {
		tasks = append(tasks, fileTask{index: 0, path: absTarget, info: info})
	} else if !*recursiveFlag {
		entries, err := os.ReadDir(absTarget)
		if err != nil {
			fmt.Fprintf(os.Stderr, "Error reading directory '%s': %v\n", absTarget, err)
			os.Exit(1)
		}
		for _, entry := range entries {
			if entry.IsDir() || shouldSkipSystemFile(entry.Name()) {
				continue
			}
			fInfo, err := entry.Info()
			if err != nil || fInfo.IsDir() {
				continue
			}
			tasks = append(tasks, fileTask{
				index: len(tasks),
				path:  filepath.Join(absTarget, entry.Name()),
				info:  fInfo,
			})
		}
	} else {
		_ = filepath.WalkDir(absTarget, func(p string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return nil
			}
			if d.IsDir() || shouldSkipSystemFile(d.Name()) {
				return nil
			}
			fInfo, err := d.Info()
			if err != nil || fInfo.IsDir() {
				return nil
			}
			tasks = append(tasks, fileTask{
				index: len(tasks),
				path:  p,
				info:  fInfo,
			})
			return nil
		})
	}

	results := make([]MediaItem, len(tasks))
	workers := *workersFlag
	if workers < 1 {
		workers = 1
	}

	extSem := make(chan struct{}, defaultExternalProcs)
	ctx := context.Background()
	profile := loadCPulseProfile(*profileFlag)

	var mb *mbClient
	if *mbFlag {
		mb = newMBClient(*mbCacheFlag)
		defer func() {
			if err := mb.Flush(); err != nil {
				fmt.Fprintf(os.Stderr, "MB WARN: final flush failed: %v\n", err)
			}
		}()
	}

	seqPath := resolveSeqFilePath()
	lastSeq, err := loadLastSeq(seqPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error reading seq.json '%s': %v\n", seqPath, err)
		os.Exit(1)
	}
	nextSeq := lastSeq + 1
	scanDatetime := time.Now().UTC().Format("20060102T150405Z")

	totalTasks := uint64(len(tasks))
	var nextIdx uint64
	var completedTasks uint64
	var lastProgressNs int64
	var stderrMu sync.Mutex
	var wg sync.WaitGroup

	emitProgress := func(done uint64, force bool) {
		if totalTasks == 0 {
			return
		}
		nowNs := time.Now().UnixNano()
		if !force {
			prevNs := atomic.LoadInt64(&lastProgressNs)
			if nowNs-prevNs < int64(150*time.Millisecond) {
				return
			}
			if !atomic.CompareAndSwapInt64(&lastProgressNs, prevNs, nowNs) {
				return
			}
		} else {
			atomic.StoreInt64(&lastProgressNs, nowNs)
		}
		stderrMu.Lock()
		fmt.Fprintf(os.Stderr, "PROGRESS %d/%d\n", done, totalTasks)
		stderrMu.Unlock()
	}

	if totalTasks > 0 {
		emitProgress(0, true)
	}

	workerCount := workers
	if workerCount > len(tasks) {
		workerCount = len(tasks)
	}
	for w := 0; w < workerCount; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				idx := int(atomic.AddUint64(&nextIdx, 1) - 1)
				if idx >= len(tasks) {
					return
				}
				t := tasks[idx]
				item := processSingleFile(
					ctx,
					t.path,
					t.info,
					tol,
					*audioCheckFlag,
					*sha256Flag,
					*xxhashFlag,
					*hybridFlag,
					*selfContainedFlag,
					extSem,
					mb,
					profile,
				)
				item.ScanSeq = nextSeq
				item.ScanDatetime = scanDatetime
				results[t.index] = item
				done := atomic.AddUint64(&completedTasks, 1)
				emitProgress(done, done == totalTasks)
			}
		}()
	}
	wg.Wait()

	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(results); err != nil {
		fmt.Fprintf(os.Stderr, "Error encoding JSON: %v\n", err)
		os.Exit(1)
	}

	if err := saveNextSeqAtomic(seqPath, nextSeq); err != nil {
		fmt.Fprintf(os.Stderr, "Error updating seq.json '%s': %v\n", seqPath, err)
		os.Exit(1)
	}
}

func shouldSkipSystemFile(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	if lower == "" {
		return false
	}
	switch lower {
	case "folder.db", "thumbs.db", "desktop.ini", "albumartsmall.jpg", "folder.jpg", ".ds_store":
		return true
	}
	ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(lower)), ".")
	switch ext {
	case "com", "exe", "dll", "ini", "sys", "drv", "ocx", "cpl", "msi", "tmp", "bak", "log", "json", "txt", "bat", "cmd", "ps1", "vbs", "wsf", "scr", "bin", "dat", "cab", "iso", "img", "old", "orig", "save", "bkp", "wbk", "dmp", "mdmp", "etl", "evtx", "cache", "db", "sqlite", "sqlite3", "db-wal", "db-shm", "cfg", "conf", "config", "toml", "yaml", "yml", "xml", "reg", "csv", "tsv", "md", "rtf":
		return true
	}
	return false
}
