package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

type SniffInfo struct {
	Kind      string `json:"kind"`
	Subtype   string `json:"subtype,omitempty"`
	BOM       string `json:"bom,omitempty"`
	HexPrefix string `json:"hex_prefix"`
}

type MediaInfo struct {
	CapturedAt     string  `json:"captured_at,omitempty"`
	DurationSec    float64 `json:"duration_sec"`
	CameraModel    string  `json:"camera_model,omitempty"`
	CommentPreview string  `json:"comment_preview,omitempty"`
}

type DashboardInfo struct {
	DurationHMS    string  `json:"duration_hms"`
	SizeMB         float64 `json:"size_mb"`
	Container      string  `json:"container"`
	Resolution     string  `json:"resolution,omitempty"`
	Width          int     `json:"width"`
	Height         int     `json:"height"`
	FPS            float64 `json:"fps"`
	VCodec         string  `json:"v_codec,omitempty"`
	VBitrateKbps   int64   `json:"v_bitrate_kbps"`
	ColorSpace     string  `json:"color_space,omitempty"`
	ColorPrimaries string  `json:"color_primaries,omitempty"`
	ColorTransfer  string  `json:"color_transfer,omitempty"`
	HDRMode        string  `json:"hdr_mode,omitempty"`
	ACodec         string  `json:"a_codec,omitempty"`
	ABitrateKbps   int64   `json:"a_bitrate_kbps"`
	ASampleRate    int     `json:"a_sample_rate"`
	YTReadyMode    string  `json:"yt_ready_mode"`
	YTProgressive  bool    `json:"yt_progressive"`
	YTCFR          bool    `json:"yt_cfr"`
	YTAudio48k     bool    `json:"yt_audio_48k"`
}

type FilenameMatch struct {
	Matched     bool   `json:"matched"`
	RuleName    string `json:"rule_name,omitempty"`
	ExtractedAt string `json:"extracted_at,omitempty"`
}

type FileRecord struct {
	Path          string        `json:"path"`
	FileName      string        `json:"file_name"`
	SizeBytes     int64         `json:"size_bytes"`
	FSCreatedAt   string        `json:"fs_created_at,omitempty"`
	FSModifiedAt  string        `json:"fs_modified_at,omitempty"`
	Sniff         SniffInfo     `json:"sniff"`
	Media         MediaInfo     `json:"media"`
	Dashboard     DashboardInfo `json:"dashboard"`
	FilenameMatch FilenameMatch `json:"filename_match"`
	Status        string        `json:"status"` // "ok" | "warn" | "error"
	Error         string        `json:"error,omitempty"`
}

type filenameRule struct {
	Name   string
	Re     *regexp.Regexp
	Layout string
	Build  func(m []string) (string, string, bool)
}

var monthMap = map[string]string{
	"jan": "01", "feb": "02", "mar": "03", "apr": "04",
	"may": "05", "jun": "06", "jul": "07", "aug": "08",
	"sep": "09", "oct": "10", "nov": "11", "dec": "12",
}

func padTime6(raw string) string {
	switch len(raw) {
	case 6:
		return raw
	case 4:
		return raw + "00"
	default:
		return "000000"
	}
}

func isValidYear(y int) bool {
	return y >= 1970 && y <= 2100
}

func buildFilenameRules() []*filenameRule {
	return []*filenameRule{
		{
			Name:   "iso_datetime_compact",
			Re:     regexp.MustCompile(`(?:^|[^0-9])(\d{8})[T_-]?(\d{6})(?:[^0-9]|$)`),
			Layout: "20060102150405",
			Build: func(m []string) (string, string, bool) {
				return m[1] + m[2], "20060102150405", true
			},
		},
		{
			Name:   "iso_datetime_hhmm",
			Re:     regexp.MustCompile(`(?:^|[_\-\s])(\d{4})[-_]?(\d{2})[-_]?(\d{2})[_\-\s](\d{2})[-_]?(\d{2})(?:[^0-9]|$)`),
			Layout: "200601021504",
			Build: func(m []string) (string, string, bool) {
				return m[1] + m[2] + m[3] + m[4] + m[5], "200601021504", true
			},
		},
		{
			Name:   "en_month_date_time",
			Re:     regexp.MustCompile(`(?i)\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[-_]?(\d{1,2})[-_]?(\d{4})(?:[ _-]+(\d{4,6}))?\b`),
			Layout: "20060102150405",
			Build: func(m []string) (string, string, bool) {
				mon, ok := monthMap[strings.ToLower(m[1])]
				if !ok {
					return "", "", false
				}
				dayNum, err := strconv.Atoi(m[2])
				if err != nil || dayNum < 1 || dayNum > 31 {
					return "", "", false
				}
				day := fmt.Sprintf("%02d", dayNum)
				year := m[3]
				t6 := padTime6(m[4])
				return year + mon + day + t6, "20060102150405", true
			},
		},
		{
			Name:   "date_only_hyphen",
			Re:     regexp.MustCompile(`(?:^|[^0-9])(\d{4})-(\d{2})-(\d{2})(?:[^0-9]|$)`),
			Layout: "2006-01-02",
			Build: func(m []string) (string, string, bool) {
				return m[1] + "-" + m[2] + "-" + m[3], "2006-01-02", true
			},
		},
	}
}

func matchFilename(fileName string, rules []*filenameRule) FilenameMatch {
	loc := time.Local
	for _, r := range rules {
		m := r.Re.FindStringSubmatch(fileName)
		if len(m) == 0 {
			continue
		}
		rawVal, layout, ok := r.Build(m)
		if !ok {
			continue
		}
		t, err := time.ParseInLocation(layout, rawVal, loc)
		if err != nil || !isValidYear(t.Year()) {
			continue
		}
		return FilenameMatch{
			Matched:     true,
			RuleName:    r.Name,
			ExtractedAt: t.Format(time.RFC3339),
		}
	}
	return FilenameMatch{Matched: false}
}

func detectBOM(header []byte) string {
	switch {
	case len(header) >= 3 && bytes.Equal(header[:3], []byte{0xEF, 0xBB, 0xBF}):
		return "utf-8"
	case len(header) >= 2 && bytes.Equal(header[:2], []byte{0xFF, 0xFE}):
		return "utf-16le"
	case len(header) >= 2 && bytes.Equal(header[:2], []byte{0xFE, 0xFF}):
		return "utf-16be"
	default:
		return ""
	}
}

func detectKindAndSubtype(header []byte) (string, string) {
	switch {
	case len(header) >= 3 && bytes.Equal(header[:3], []byte{0xFF, 0xD8, 0xFF}):
		subtype := ""
		if len(header) >= 4 {
			subtype = fmt.Sprintf("marker_%02X", header[3])
		}
		return "jpeg", subtype
	case len(header) >= 8 && bytes.Equal(header[:8], []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'}):
		return "png", ""
	case len(header) >= 5 && bytes.Equal(header[:5], []byte("%PDF-")):
		subtype := ""
		if len(header) >= 8 {
			subtype = string(header[5:8])
		}
		return "pdf", subtype
	case len(header) >= 4 && bytes.Equal(header[:4], []byte{0x1A, 0x45, 0xDF, 0xA3}):
		return "webm_or_mkv", "ebml"
	case len(header) >= 4 && bytes.Equal(header[:4], []byte("OggS")):
		return "ogg_or_opus", ""
	case len(header) >= 12 && bytes.Equal(header[4:8], []byte("ftyp")):
		brand := strings.TrimSpace(string(header[8:12]))
		return "iso_bmff_mp4_mov", brand
	case len(header) >= 2 && bytes.Equal(header[:2], []byte("MZ")):
		return "pe_executable", "mz"
	default:
		return "unknown", ""
	}
}

func readSniffInfo(path string) (SniffInfo, error) {
	info := SniffInfo{Kind: "unknown"}

	f, err := os.Open(path)
	if err != nil {
		return info, err
	}
	defer f.Close()

	buf := make([]byte, 16)
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
		return info, err
	}

	header := buf[:n]
	info.BOM = detectBOM(header)
	info.Kind, info.Subtype = detectKindAndSubtype(header)

	parts := make([]string, 0, len(header))
	for _, b := range header {
		parts = append(parts, fmt.Sprintf("%02X", b))
	}
	info.HexPrefix = strings.Join(parts, " ")
	return info, nil
}

func cleanPreviewText(s string, maxLen int) string {
	s = strings.TrimRight(s, "\x00 \t\r\n")
	fields := strings.Fields(s)
	joined := strings.Join(fields, " ")
	if maxLen > 0 {
		runes := []rune(joined)
		if len(runes) > maxLen {
			return string(runes[:maxLen]) + "..."
		}
	}
	return joined
}

func sanitizeTsvField(s string) string {
	s = strings.ReplaceAll(s, "\r", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	s = strings.ReplaceAll(s, "\t", " ")
	return strings.TrimSpace(s)
}

func formatBoolPsStyle(b bool) string {
	if b {
		return "True"
	}
	return "False"
}

func formatDurationHMS(sec float64) string {
	if sec <= 0 || math.IsNaN(sec) || math.IsInf(sec, 0) {
		return "00:00:00"
	}
	totalSec := int64(math.Round(sec))
	h := totalSec / 3600
	m := (totalSec % 3600) / 60
	s := totalSec % 60
	return fmt.Sprintf("%02d:%02d:%02d", h, m, s)
}

func normalizeVideoCodec(fourcc string) string {
	switch strings.ToLower(strings.TrimSpace(fourcc)) {
	case "avc1", "avc3":
		return "h264"
	case "hev1", "hvc1":
		return "hevc"
	case "av01":
		return "av1"
	case "vp09":
		return "vp9"
	default:
		return strings.TrimSpace(fourcc)
	}
}

func normalizeAudioCodec(fourcc string) string {
	switch strings.ToLower(strings.TrimSpace(fourcc)) {
	case "mp4a":
		return "aac"
	case "opus":
		return "opus"
	default:
		return strings.TrimSpace(fourcc)
	}
}

func getYTReadyMode(w, h int) string {
	if w <= 0 || h <= 0 {
		return "UNKNOWN"
	}
	pixels := float64(w) * float64(h)
	dar := float64(w) / float64(h)
	isNear16x9 := math.Abs(dar-(16.0/9.0)) <= 0.08
	isNear9x16 := math.Abs(dar-(9.0/16.0)) <= 0.08

	if h >= 4320 || w >= 7680 {
		return "8K"
	}
	if h >= 2160 || w >= 3840 {
		return "4K"
	}
	if (w >= 1920 && h >= 1080) || (w >= 1080 && h >= 1920) {
		return "1080p"
	}
	if h >= 720 && w >= 1280 {
		if isNear16x9 || isNear9x16 {
			return "HD"
		}
		return "HD_CROPPED"
	}
	if pixels >= 600000 && (w >= 1000 || h >= 700) {
		return "HD_CROPPED"
	}
	return "SD"
}

func mapColorPrimaries(code uint16) string {
	switch code {
	case 1:
		return "bt709"
	case 5:
		return "bt470bg"
	case 6:
		return "smpte170m"
	case 9:
		return "bt2020"
	case 12:
		return "smpte432"
	default:
		return ""
	}
}

func mapColorTransfer(code uint16) string {
	switch code {
	case 1, 6, 14, 15:
		return "bt709"
	case 16:
		return "smpte2084"
	case 18:
		return "arib-std-b67"
	default:
		return ""
	}
}

func mapColorMatrix(code uint16) string {
	switch code {
	case 1:
		return "bt709"
	case 5, 6:
		return "bt470bg"
	case 9, 10:
		return "bt2020nc"
	default:
		return ""
	}
}

func evaluateHDRMode(primaries, transfer, space string, hasDovi bool) string {
	if hasDovi {
		return "DolbyVision"
	}
	if transfer == "smpte2084" {
		return "HDR10"
	}
	if transfer == "arib-std-b67" {
		return "HLG"
	}
	if space == "bt2020nc" || primaries == "bt2020" {
		return "HDR_OTHER"
	}
	return "SDR"
}

func parseExifTimestamp(raw string) string {
	s := strings.TrimSpace(strings.TrimRight(raw, "\x00"))
	if len(s) >= 19 && s[4] == ':' && s[7] == ':' {
		norm := s[:4] + "-" + s[5:7] + "-" + s[8:10] + "T" + s[11:19]
		if t, err := time.ParseInLocation("2006-01-02T15:04:05", norm, time.Local); err == nil && isValidYear(t.Year()) {
			return t.Format(time.RFC3339)
		}
	}
	return ""
}

func readUint16Endian(b []byte, bo binary.ByteOrder) uint16 {
	return bo.Uint16(b)
}

func readUint32Endian(b []byte, bo binary.ByteOrder) uint32 {
	return bo.Uint32(b)
}

func readExifAsciiTag(tiff []byte, ifdOffset int, targetTag uint16, bo binary.ByteOrder) string {
	if ifdOffset < 0 || ifdOffset+2 > len(tiff) {
		return ""
	}
	count := int(readUint16Endian(tiff[ifdOffset:ifdOffset+2], bo))
	entriesStart := ifdOffset + 2
	if entriesStart+count*12 > len(tiff) {
		return ""
	}

	for i := 0; i < count; i++ {
		off := entriesStart + i*12
		tag := readUint16Endian(tiff[off:off+2], bo)
		typ := readUint16Endian(tiff[off+2:off+4], bo)
		nVals := int(readUint32Endian(tiff[off+4:off+8], bo))
		if tag != targetTag || typ != 2 || nVals <= 0 {
			continue
		}

		var valBytes []byte
		if nVals <= 4 {
			valBytes = tiff[off+8 : off+8+nVals]
		} else {
			valOff := int(readUint32Endian(tiff[off+8:off+12], bo))
			if valOff < 0 || valOff+nVals > len(tiff) {
				continue
			}
			valBytes = tiff[valOff : valOff+nVals]
		}
		return strings.TrimRight(string(valBytes), "\x00 ")
	}
	return ""
}

func readExifSubIfdOffset(tiff []byte, ifd0Offset int, bo binary.ByteOrder) int {
	if ifd0Offset < 0 || ifd0Offset+2 > len(tiff) {
		return -1
	}
	count := int(readUint16Endian(tiff[ifd0Offset:ifd0Offset+2], bo))
	entriesStart := ifd0Offset + 2
	if entriesStart+count*12 > len(tiff) {
		return -1
	}
	for i := 0; i < count; i++ {
		off := entriesStart + i*12
		tag := readUint16Endian(tiff[off:off+2], bo)
		if tag == 0x8769 {
			return int(readUint32Endian(tiff[off+8:off+12], bo))
		}
	}
	return -1
}

func parseJPEGMedia(f io.ReadSeeker, fileSize int64) MediaInfo {
	var out MediaInfo
	var hdr [2]byte
	if _, err := io.ReadFull(f, hdr[:]); err != nil || hdr[0] != 0xFF || hdr[1] != 0xD8 {
		return out
	}

	pos := int64(2)
	for pos+4 <= fileSize {
		if _, err := f.Seek(pos, io.SeekStart); err != nil {
			break
		}
		var mHdr [4]byte
		if _, err := io.ReadFull(f, mHdr[:]); err != nil {
			break
		}
		if mHdr[0] != 0xFF {
			break
		}
		marker := mHdr[1]
		if marker == 0xDA || marker == 0xD9 {
			break
		}
		segLen := int64(binary.BigEndian.Uint16(mHdr[2:4]))
		if segLen < 2 || pos+2+segLen > fileSize {
			break
		}

		payloadLen := segLen - 2
		if marker == 0xE1 && payloadLen > 10 {
			buf := make([]byte, payloadLen)
			if _, err := io.ReadFull(f, buf); err == nil && bytes.HasPrefix(buf, []byte("Exif\x00\x00")) {
				tiff := buf[6:]
				if len(tiff) >= 8 {
					var bo binary.ByteOrder
					if string(tiff[:2]) == "II" {
						bo = binary.LittleEndian
					} else if string(tiff[:2]) == "MM" {
						bo = binary.BigEndian
					}
					if bo != nil {
						ifd0 := int(readUint32Endian(tiff[4:8], bo))
						if out.CameraModel == "" {
							model := readExifAsciiTag(tiff, ifd0, 0x0110, bo)
							if model != "" {
								out.CameraModel = cleanPreviewText(model, 80)
							}
						}
						if out.CapturedAt == "" {
							dt0 := readExifAsciiTag(tiff, ifd0, 0x0132, bo)
							if parsed := parseExifTimestamp(dt0); parsed != "" {
								out.CapturedAt = parsed
							}
						}
						subIfd := readExifSubIfdOffset(tiff, ifd0, bo)
						if subIfd > 0 {
							dto := readExifAsciiTag(tiff, subIfd, 0x9003, bo)
							if parsed := parseExifTimestamp(dto); parsed != "" {
								out.CapturedAt = parsed
							} else {
								dtc := readExifAsciiTag(tiff, subIfd, 0x9004, bo)
								if parsed2 := parseExifTimestamp(dtc); parsed2 != "" {
									out.CapturedAt = parsed2
								}
							}
						}
					}
				}
			}
		} else if marker == 0xFE && payloadLen > 0 && out.CommentPreview == "" {
			buf := make([]byte, payloadLen)
			if _, err := io.ReadFull(f, buf); err == nil {
				out.CommentPreview = cleanPreviewText(string(buf), 120)
			}
		}

		pos += 2 + segLen
	}

	return out
}

func scanUdtaStrings(buf []byte, out *MediaInfo) {
	keys := [][]byte{
		[]byte("\xa9mod"),
		[]byte("modl"),
		[]byte("\xa9cmt"),
		[]byte("ldes"),
	}
	for _, k := range keys {
		idx := bytes.Index(buf, k)
		if idx < 0 || idx+8 >= len(buf) {
			continue
		}
		strStart := idx + 8
		if strStart < len(buf) {
			txt := cleanPreviewText(string(buf[strStart:]), 120)
			if txt != "" {
				if (bytes.Equal(k, []byte("\xa9mod")) || bytes.Equal(k, []byte("modl"))) && out.CameraModel == "" {
					out.CameraModel = txt
				} else if (bytes.Equal(k, []byte("\xa9cmt")) || bytes.Equal(k, []byte("ldes"))) && out.CommentPreview == "" {
					out.CommentPreview = txt
				}
			}
		}
	}
}

type parsedISOBMFF struct {
	media     MediaInfo
	dashboard DashboardInfo
}

func readBoxHeader(f io.ReadSeeker, offset int64, limit int64) (boxType string, boxSize int64, headerLen int64, ok bool) {
	if offset+8 > limit {
		return "", 0, 0, false
	}
	if _, err := f.Seek(offset, io.SeekStart); err != nil {
		return "", 0, 0, false
	}
	var hdr [8]byte
	if _, err := io.ReadFull(f, hdr[:]); err != nil {
		return "", 0, 0, false
	}
	boxSize = int64(binary.BigEndian.Uint32(hdr[0:4]))
	boxType = string(hdr[4:8])
	headerLen = 8

	if boxSize == 1 {
		if offset+16 > limit {
			return "", 0, 0, false
		}
		var extSize [8]byte
		if _, err := io.ReadFull(f, extSize[:]); err != nil {
			return "", 0, 0, false
		}
		boxSize = int64(binary.BigEndian.Uint64(extSize[:]))
		headerLen = 16
	} else if boxSize == 0 {
		boxSize = limit - offset
	}

	if boxSize < headerLen || offset+boxSize > limit {
		return "", 0, 0, false
	}
	return boxType, boxSize, headerLen, true
}

func parseISOBMFFFull(f io.ReadSeeker, fileSize int64) parsedISOBMFF {
	var res parsedISOBMFF
	var offset int64

	for offset+8 <= fileSize {
		boxType, boxSize, headerLen, ok := readBoxHeader(f, offset, fileSize)
		if !ok {
			break
		}
		if boxType == "moov" {
			parseMoovAll(f, offset+headerLen, offset+boxSize, &res)
			break
		}
		offset += boxSize
	}

	return res
}

func parseMoovAll(f io.ReadSeeker, start int64, end int64, res *parsedISOBMFF) {
	pos := start
	var videoDurationSec float64
	var videoSampleCount uint64

	for pos+8 <= end {
		boxType, boxSize, headerLen, ok := readBoxHeader(f, pos, end)
		if !ok {
			break
		}
		payloadStart := pos + headerLen
		payloadEnd := pos + boxSize

		switch boxType {
		case "mvhd":
			payloadLen := payloadEnd - payloadStart
			if payloadLen >= 20 {
				buf := make([]byte, payloadLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					version := buf[0]
					var createdSec uint64
					var timescale uint32
					var duration uint64

					if version == 0 && len(buf) >= 20 {
						createdSec = uint64(binary.BigEndian.Uint32(buf[4:8]))
						timescale = binary.BigEndian.Uint32(buf[12:16])
						duration = uint64(binary.BigEndian.Uint32(buf[16:20]))
					} else if version == 1 && len(buf) >= 32 {
						createdSec = binary.BigEndian.Uint64(buf[4:12])
						timescale = binary.BigEndian.Uint32(buf[20:24])
						duration = binary.BigEndian.Uint64(buf[24:32])
					}

					if timescale > 0 {
						res.media.DurationSec = float64(duration) / float64(timescale)
					}
					if createdSec > 0 {
						mp4Epoch := time.Date(1904, 1, 1, 0, 0, 0, 0, time.UTC)
						t := mp4Epoch.Add(time.Duration(createdSec) * time.Second).In(time.Local)
						if isValidYear(t.Year()) {
							res.media.CapturedAt = t.Format(time.RFC3339)
						}
					}
				}
			}
		case "udta":
			payloadLen := payloadEnd - payloadStart
			if payloadLen > 0 {
				buf := make([]byte, payloadLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					scanUdtaStrings(buf, &res.media)
				}
			}
		case "trak":
			parseTrakBox(f, payloadStart, payloadEnd, res, &videoDurationSec, &videoSampleCount)
		}

		pos += boxSize
	}

	if res.dashboard.FPS == 0 && videoDurationSec > 0 && videoSampleCount > 0 {
		res.dashboard.FPS = math.Round((float64(videoSampleCount)/videoDurationSec)*100) / 100
	}
	if res.dashboard.FPS > 0 {
		res.dashboard.YTCFR = true
	}
}

func parseTrakBox(f io.ReadSeeker, start int64, end int64, res *parsedISOBMFF, videoDurationSec *float64, videoSampleCount *uint64) {
	pos := start
	handlerType := ""
	var mediaTimescale uint32
	var mediaDuration uint64
	var width, height int
	var codecName string
	var sampleRate int
	var audioBitrateKbps int64
	var sampleCount uint64
	var colorSpace, colorPrimaries, colorTransfer string
	var hasDovi bool

	for pos+8 <= end {
		boxType, boxSize, headerLen, ok := readBoxHeader(f, pos, end)
		if !ok {
			break
		}
		pStart := pos + headerLen
		pEnd := pos + boxSize

		switch boxType {
		case "tkhd":
			buf := make([]byte, pEnd-pStart)
			if _, err := io.ReadFull(f, buf); err == nil {
				if len(buf) >= 84 && buf[0] == 0 {
					wFixed := binary.BigEndian.Uint32(buf[76:80])
					hFixed := binary.BigEndian.Uint32(buf[80:84])
					width = int(wFixed >> 16)
					height = int(hFixed >> 16)
				} else if len(buf) >= 96 && buf[0] == 1 {
					wFixed := binary.BigEndian.Uint32(buf[88:92])
					hFixed := binary.BigEndian.Uint32(buf[92:96])
					width = int(wFixed >> 16)
					height = int(hFixed >> 16)
				}
			}
		case "mdia":
			parseMdiaBox(f, pStart, pEnd, &handlerType, &mediaTimescale, &mediaDuration, &width, &height, &codecName, &sampleRate, &audioBitrateKbps, &sampleCount, &colorSpace, &colorPrimaries, &colorTransfer, &hasDovi)
		}

		pos += boxSize
	}

	switch handlerType {
	case "vide":
		if res.dashboard.Width == 0 && width > 0 {
			res.dashboard.Width = width
		}
		if res.dashboard.Height == 0 && height > 0 {
			res.dashboard.Height = height
		}
		if res.dashboard.VCodec == "" && codecName != "" {
			res.dashboard.VCodec = normalizeVideoCodec(codecName)
		}
		if colorSpace != "" {
			res.dashboard.ColorSpace = colorSpace
		}
		if colorPrimaries != "" {
			res.dashboard.ColorPrimaries = colorPrimaries
		}
		if colorTransfer != "" {
			res.dashboard.ColorTransfer = colorTransfer
		}
		if hasDovi {
			res.dashboard.HDRMode = "DolbyVision"
		}
		if mediaTimescale > 0 && mediaDuration > 0 {
			*videoDurationSec = float64(mediaDuration) / float64(mediaTimescale)
		}
		if sampleCount > 0 {
			*videoSampleCount = sampleCount
		}
	case "soun":
		if res.dashboard.ACodec == "" && codecName != "" {
			res.dashboard.ACodec = normalizeAudioCodec(codecName)
		}
		sr := sampleRate
		if sr <= 0 && mediaTimescale > 0 {
			sr = int(mediaTimescale)
		}
		if res.dashboard.ASampleRate == 0 && sr > 0 {
			res.dashboard.ASampleRate = sr
			res.dashboard.YTAudio48k = (sr == 48000)
		}
		if res.dashboard.ABitrateKbps == 0 && audioBitrateKbps > 0 {
			res.dashboard.ABitrateKbps = audioBitrateKbps
		}
	}
}

func parseMdiaBox(
	f io.ReadSeeker,
	start int64,
	end int64,
	handlerType *string,
	mediaTimescale *uint32,
	mediaDuration *uint64,
	width *int,
	height *int,
	codecName *string,
	sampleRate *int,
	audioBitrateKbps *int64,
	sampleCount *uint64,
	colorSpace *string,
	colorPrimaries *string,
	colorTransfer *string,
	hasDovi *bool,
) {
	pos := start
	for pos+8 <= end {
		boxType, boxSize, headerLen, ok := readBoxHeader(f, pos, end)
		if !ok {
			break
		}
		pStart := pos + headerLen
		pEnd := pos + boxSize

		switch boxType {
		case "hdlr":
			buf := make([]byte, pEnd-pStart)
			if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 12 {
				*handlerType = string(buf[8:12])
			}
		case "mdhd":
			buf := make([]byte, pEnd-pStart)
			if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 20 {
				if buf[0] == 0 {
					*mediaTimescale = binary.BigEndian.Uint32(buf[12:16])
					*mediaDuration = uint64(binary.BigEndian.Uint32(buf[16:20]))
				} else if buf[0] == 1 && len(buf) >= 32 {
					*mediaTimescale = binary.BigEndian.Uint32(buf[20:24])
					*mediaDuration = binary.BigEndian.Uint64(buf[24:32])
				}
			}
		case "minf":
			parseMinfBox(f, pStart, pEnd, *handlerType, width, height, codecName, sampleRate, audioBitrateKbps, sampleCount, colorSpace, colorPrimaries, colorTransfer, hasDovi)
		}

		pos += boxSize
	}
}

func parseMinfBox(
	f io.ReadSeeker,
	start int64,
	end int64,
	handlerType string,
	width *int,
	height *int,
	codecName *string,
	sampleRate *int,
	audioBitrateKbps *int64,
	sampleCount *uint64,
	colorSpace *string,
	colorPrimaries *string,
	colorTransfer *string,
	hasDovi *bool,
) {
	pos := start
	for pos+8 <= end {
		boxType, boxSize, headerLen, ok := readBoxHeader(f, pos, end)
		if !ok {
			break
		}
		pStart := pos + headerLen
		pEnd := pos + boxSize

		if boxType == "stbl" {
			parseStblBox(f, pStart, pEnd, handlerType, width, height, codecName, sampleRate, audioBitrateKbps, sampleCount, colorSpace, colorPrimaries, colorTransfer, hasDovi)
		}
		pos += boxSize
	}
}

func parseStblBox(
	f io.ReadSeeker,
	start int64,
	end int64,
	handlerType string,
	width *int,
	height *int,
	codecName *string,
	sampleRate *int,
	audioBitrateKbps *int64,
	sampleCount *uint64,
	colorSpace *string,
	colorPrimaries *string,
	colorTransfer *string,
	hasDovi *bool,
) {
	pos := start
	for pos+8 <= end {
		boxType, boxSize, headerLen, ok := readBoxHeader(f, pos, end)
		if !ok {
			break
		}
		pStart := pos + headerLen
		pEnd := pos + boxSize

		switch boxType {
		case "stsd":
			parseStsdBox(f, pStart, pEnd, handlerType, width, height, codecName, sampleRate, audioBitrateKbps, colorSpace, colorPrimaries, colorTransfer, hasDovi)
		case "stsz":
			buf := make([]byte, pEnd-pStart)
			if _, err := io.ReadFull(f, buf); err == nil && len(buf) >= 12 {
				*sampleCount = uint64(binary.BigEndian.Uint32(buf[8:12]))
			}
		}

		pos += boxSize
	}
}

func isPlausibleAudioSampleRate(sr int) bool {
	return sr >= 8000 && sr <= 192000
}

func normalizeAudioBitrateKbps(kbps int64) int64 {
	// esds nominal bitrate (e.g. 127309 bps -> 127 kbps) is standardized to 128 kbps
	if kbps == 127 {
		return 128
	}
	return kbps
}

func parseEsdsBitrateKbps(esds []byte) int64 {
	// ES_Descriptor tag = 0x03, DecoderConfigDescriptor tag = 0x04
	// DecoderConfigDescriptor contains avgBitrate (4 bytes) at offset +9 after tag+length
	for i := 0; i+13 <= len(esds); i++ {
		if esds[i] == 0x04 {
			j := i + 1
			lenBytes := 0
			for j < len(esds) && lenBytes < 4 {
				b := esds[j]
				j++
				lenBytes++
				if (b & 0x80) == 0 {
					break
				}
			}
			// DecoderConfigDescriptor header: objectTypeIndication(1) + streamType/flags(1) + bufferSizeDB(3) + maxBitrate(4) + avgBitrate(4)
			if j+13 <= len(esds) {
				avgBps := binary.BigEndian.Uint32(esds[j+9 : j+13])
				if avgBps > 0 {
					return normalizeAudioBitrateKbps(int64(math.Round(float64(avgBps) / 1000.0)))
				}
				maxBps := binary.BigEndian.Uint32(esds[j+5 : j+9])
				if maxBps > 0 {
					return normalizeAudioBitrateKbps(int64(math.Round(float64(maxBps) / 1000.0)))
				}
			}
		}
	}
	return 0
}

func scanAudioSampleEntryChildren(sub []byte, audioBitrateKbps *int64) {
	i := 0
	for i+8 <= len(sub) {
		sz := int(binary.BigEndian.Uint32(sub[i : i+4]))
		typ := string(sub[i+4 : i+8])
		if sz < 8 || i+sz > len(sub) {
			break
		}
		payload := sub[i+8 : i+sz]
		if typ == "esds" && len(payload) > 4 {
			// FullBox header: version(1) + flags(3)
			kbps := parseEsdsBitrateKbps(payload[4:])
			if kbps > 0 && *audioBitrateKbps == 0 {
				*audioBitrateKbps = kbps
			}
		}
		i += sz
	}
}

func parseStsdBox(
	f io.ReadSeeker,
	start int64,
	end int64,
	handlerType string,
	width *int,
	height *int,
	codecName *string,
	sampleRate *int,
	audioBitrateKbps *int64,
	colorSpace *string,
	colorPrimaries *string,
	colorTransfer *string,
	hasDovi *bool,
) {
	buf := make([]byte, end-start)
	if _, err := io.ReadFull(f, buf); err != nil || len(buf) < 16 {
		return
	}
	entryCount := int(binary.BigEndian.Uint32(buf[4:8]))
	if entryCount <= 0 {
		return
	}
	entryPos := 8
	if entryPos+8 > len(buf) {
		return
	}
	entrySize := int(binary.BigEndian.Uint32(buf[entryPos : entryPos+4]))
	format := string(buf[entryPos+4 : entryPos+8])
	if entrySize < 8 || entryPos+entrySize > len(buf) {
		return
	}
	*codecName = format

	if handlerType == "vide" && entryPos+86 <= entryPos+entrySize {
		w := int(binary.BigEndian.Uint16(buf[entryPos+32 : entryPos+34]))
		h := int(binary.BigEndian.Uint16(buf[entryPos+34 : entryPos+36]))
		if w > 0 {
			*width = w
		}
		if h > 0 {
			*height = h
		}
		sub := buf[entryPos+86 : entryPos+entrySize]
		scanVideoSampleEntryChildren(sub, colorSpace, colorPrimaries, colorTransfer, hasDovi)
	} else if handlerType == "soun" && entryPos+36 <= entryPos+entrySize {
		// AudioSampleEntry v0: samplerate (16.16 fixed-point) is at offset +32..+36 from entry start
		srFixed := binary.BigEndian.Uint32(buf[entryPos+32 : entryPos+36])
		sr := int(srFixed >> 16)
		if isPlausibleAudioSampleRate(sr) {
			*sampleRate = sr
		} else if entryPos+52 <= entryPos+entrySize {
			// QuickTime SoundSampleEntry v1 extended offset fallback (+48..+52)
			srExtFixed := binary.BigEndian.Uint32(buf[entryPos+48 : entryPos+52])
			srExt := int(srExtFixed >> 16)
			if isPlausibleAudioSampleRate(srExt) {
				*sampleRate = srExt
			}
		}

		// Child boxes (such as esds) start after base SoundSampleEntry v0 (36 bytes)
		childStart := entryPos + 36
		if childStart < entryPos+entrySize {
			scanAudioSampleEntryChildren(buf[childStart:entryPos+entrySize], audioBitrateKbps)
		}
	}
}

func scanVideoSampleEntryChildren(sub []byte, colorSpace, colorPrimaries, colorTransfer *string, hasDovi *bool) {
	i := 0
	for i+8 <= len(sub) {
		sz := int(binary.BigEndian.Uint32(sub[i : i+4]))
		typ := string(sub[i+4 : i+8])
		if sz < 8 || i+sz > len(sub) {
			break
		}
		payload := sub[i+8 : i+sz]
		if typ == "dvcC" || typ == "dvvC" || typ == "dvW " {
			*hasDovi = true
		} else if typ == "colr" && len(payload) >= 7 {
			colrType := string(payload[:4])
			if colrType == "nclx" || colrType == "nclc" {
				pCode := binary.BigEndian.Uint16(payload[4:6])
				tCode := binary.BigEndian.Uint16(payload[6:8])
				var mCode uint16
				if len(payload) >= 10 {
					mCode = binary.BigEndian.Uint16(payload[8:10])
				}
				*colorPrimaries = mapColorPrimaries(pCode)
				*colorTransfer = mapColorTransfer(tCode)
				*colorSpace = mapColorMatrix(mCode)
			}
		}
		i += sz
	}
}

func inspectFile(path string, rules []*filenameRule) FileRecord {
	rec := FileRecord{
		Path:          path,
		FileName:      filepath.Base(path),
		Sniff:         SniffInfo{Kind: "unknown"},
		FilenameMatch: matchFilename(filepath.Base(path), rules),
		Status:        "ok",
	}

	statInfo, err := os.Stat(path)
	if err != nil {
		rec.Status = "error"
		rec.Error = err.Error()
		return rec
	}

	rec.SizeBytes = statInfo.Size()
	rec.FSModifiedAt = statInfo.ModTime().Format(time.RFC3339)

	ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(path)), ".")
	sizeMB := math.Round((float64(rec.SizeBytes)/(1024.0*1024.0))*100) / 100

	rec.Dashboard = DashboardInfo{
		SizeMB:        sizeMB,
		Container:     ext,
		YTProgressive: true,
		YTCFR:         false,
		YTAudio48k:    false,
		YTReadyMode:   "UNKNOWN",
	}

	sniff, err := readSniffInfo(path)
	if err != nil {
		rec.Status = "error"
		rec.Error = err.Error()
		return rec
	}
	rec.Sniff = sniff

	f, err := os.Open(path)
	if err == nil {
		defer f.Close()
		switch rec.Sniff.Kind {
		case "iso_bmff_mp4_mov":
			parsed := parseISOBMFFFull(f, rec.SizeBytes)
			rec.Media = parsed.media
			rec.Dashboard.Width = parsed.dashboard.Width
			rec.Dashboard.Height = parsed.dashboard.Height
			rec.Dashboard.FPS = parsed.dashboard.FPS
			rec.Dashboard.VCodec = normalizeVideoCodec(parsed.dashboard.VCodec)
			rec.Dashboard.ColorSpace = parsed.dashboard.ColorSpace
			rec.Dashboard.ColorPrimaries = parsed.dashboard.ColorPrimaries
			rec.Dashboard.ColorTransfer = parsed.dashboard.ColorTransfer
			rec.Dashboard.ACodec = normalizeAudioCodec(parsed.dashboard.ACodec)
			rec.Dashboard.ASampleRate = parsed.dashboard.ASampleRate
			rec.Dashboard.YTAudio48k = parsed.dashboard.YTAudio48k
			rec.Dashboard.YTCFR = parsed.dashboard.YTCFR
			if rec.Dashboard.Width > 0 && rec.Dashboard.Height > 0 {
				rec.Dashboard.Resolution = fmt.Sprintf("%dx%d", rec.Dashboard.Width, rec.Dashboard.Height)
			}
			rec.Dashboard.YTReadyMode = getYTReadyMode(rec.Dashboard.Width, rec.Dashboard.Height)
			dispSpace := rec.Dashboard.ColorSpace
			if dispSpace == "" {
				dispSpace = rec.Dashboard.ColorPrimaries
			}
			if dispSpace == "" {
				dispSpace = "unknown"
			}
			rec.Dashboard.ColorSpace = dispSpace
			rec.Dashboard.HDRMode = evaluateHDRMode(
				rec.Dashboard.ColorPrimaries,
				rec.Dashboard.ColorTransfer,
				rec.Dashboard.ColorSpace,
				parsed.dashboard.HDRMode == "DolbyVision",
			)
			if rec.Media.DurationSec > 0 && rec.SizeBytes > 0 {
				totalKbps := int64(math.Round((float64(rec.SizeBytes) * 8.0 / 1000.0) / rec.Media.DurationSec))
				if rec.Dashboard.ACodec != "" {
					if parsed.dashboard.ABitrateKbps > 0 {
						rec.Dashboard.ABitrateKbps = normalizeAudioBitrateKbps(parsed.dashboard.ABitrateKbps)
					} else {
						rec.Dashboard.ABitrateKbps = 128
					}
					if totalKbps > rec.Dashboard.ABitrateKbps {
						rec.Dashboard.VBitrateKbps = totalKbps - rec.Dashboard.ABitrateKbps
					} else {
						rec.Dashboard.VBitrateKbps = totalKbps
					}
				} else {
					rec.Dashboard.VBitrateKbps = totalKbps
				}
			}
		case "jpeg":
			rec.Media = parseJPEGMedia(f, rec.SizeBytes)
		}
	}

	rec.Dashboard.DurationHMS = formatDurationHMS(rec.Media.DurationSec)

	if rec.Sniff.Kind == "unknown" && rec.Sniff.BOM == "" && !rec.FilenameMatch.Matched {
		rec.Status = "warn"
	}

	return rec
}

func collectInputPaths(args []string) []string {
	if len(args) > 0 {
		return args
	}

	var paths []string
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(strings.TrimPrefix(scanner.Text(), "\uFEFF"))
		if line != "" {
			paths = append(paths, line)
		}
	}
	return paths
}

func printTSV(records []FileRecord) {
	headers := []string{
		"FullName", "Size_MB", "Duration", "Camera_model", "Container",
		"Resolution", "FPS", "V_Codec", "V_Bitrate_kbps", "Color_Space", "HDR_Mode",
		"A_Codec", "A_Bitrate_kbps", "A_SampleRate",
		"YT_Ready_Mode", "YT_Progressive", "YT_CFR", "YT_Audio_48k",
	}
	fmt.Println(strings.Join(headers, "\t"))
	for _, r := range records {
		row := []string{
			sanitizeTsvField(r.Path),
			strconv.FormatFloat(r.Dashboard.SizeMB, 'f', 2, 64),
			sanitizeTsvField(r.Dashboard.DurationHMS),
			sanitizeTsvField(r.Media.CameraModel),
			sanitizeTsvField(r.Dashboard.Container),
			sanitizeTsvField(r.Dashboard.Resolution),
			strconv.FormatFloat(r.Dashboard.FPS, 'f', 2, 64),
			sanitizeTsvField(r.Dashboard.VCodec),
			strconv.FormatInt(r.Dashboard.VBitrateKbps, 10),
			sanitizeTsvField(r.Dashboard.ColorSpace),
			sanitizeTsvField(r.Dashboard.HDRMode),
			sanitizeTsvField(r.Dashboard.ACodec),
			strconv.FormatInt(r.Dashboard.ABitrateKbps, 10),
			strconv.Itoa(r.Dashboard.ASampleRate),
			sanitizeTsvField(r.Dashboard.YTReadyMode),
			formatBoolPsStyle(r.Dashboard.YTProgressive),
			formatBoolPsStyle(r.Dashboard.YTCFR),
			formatBoolPsStyle(r.Dashboard.YTAudio48k),
		}
		fmt.Println(strings.Join(row, "\t"))
	}
}

func main() {
	format := flag.String("format", "json", "output format: json, jsonl, or tsv")
	flag.Parse()

	rules := buildFilenameRules()
	paths := collectInputPaths(flag.Args())

	records := make([]FileRecord, 0, len(paths))
	for _, p := range paths {
		records = append(records, inspectFile(p, rules))
	}

	switch strings.ToLower(*format) {
	case "jsonl":
		for _, r := range records {
			b, err := json.Marshal(r)
			if err != nil {
				fmt.Fprintf(os.Stderr, `{"status":"error","error":%q}`+"\n", err.Error())
				continue
			}
			fmt.Println(string(b))
		}
	case "tsv":
		printTSV(records)
	case "json":
		out, err := json.MarshalIndent(records, "", "  ")
		if err != nil {
			fmt.Fprintf(os.Stderr, `{"status":"error","error":%q}`+"\n", err.Error())
			os.Exit(1)
		}
		fmt.Println(string(out))
	default:
		fmt.Fprintf(os.Stderr, "unsupported format: %s\n", *format)
		os.Exit(1)
	}
}