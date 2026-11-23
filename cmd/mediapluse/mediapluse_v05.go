package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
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

func parseExifTimestamp(raw string) string {
	s := strings.TrimSpace(strings.TrimRight(raw, "\x00"))
	// 標準 Exif 形式 "YYYY:MM:DD HH:MM:SS"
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
		if tag == 0x8769 { // ExifIFDPointer
			return int(readUint32Endian(tiff[off+8:off+12], bo))
		}
	}
	return -1
}

// JPEG から Exif (撮影日時・機種) と COM コメントを抜粋取得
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
		if marker == 0xE1 && payloadLen > 10 { // APP1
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
							model := readExifAsciiTag(tiff, ifd0, 0x0110, bo) // Model
							if model != "" {
								out.CameraModel = cleanPreviewText(model, 80)
							}
						}
						if out.CapturedAt == "" {
							dt0 := readExifAsciiTag(tiff, ifd0, 0x0132, bo) // DateTime
							if parsed := parseExifTimestamp(dt0); parsed != "" {
								out.CapturedAt = parsed
							}
						}
						subIfd := readExifSubIfdOffset(tiff, ifd0, bo)
						if subIfd > 0 {
							dto := readExifAsciiTag(tiff, subIfd, 0x9003, bo) // DateTimeOriginal
							if parsed := parseExifTimestamp(dto); parsed != "" {
								out.CapturedAt = parsed
							} else {
								dtc := readExifAsciiTag(tiff, subIfd, 0x9004, bo) // DateTimeDigitized
								if parsed2 := parseExifTimestamp(dtc); parsed2 != "" {
									out.CapturedAt = parsed2
								}
							}
						}
					}
				}
			}
		} else if marker == 0xFE && payloadLen > 0 && out.CommentPreview == "" { // COM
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

// ISO-BMFF (MP4 / MOV) のトップレベルボックスを走査して moov -> mvhd / udta から尺・作成日時・機種・コメントを取得
func parseISOBMFFMedia(f io.ReadSeeker, fileSize int64) MediaInfo {
	var out MediaInfo
	var offset int64

	for offset+8 <= fileSize {
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			break
		}
		var hdr [8]byte
		if _, err := io.ReadFull(f, hdr[:]); err != nil {
			break
		}

		boxSize := int64(binary.BigEndian.Uint32(hdr[0:4]))
		boxType := string(hdr[4:8])
		headerLen := int64(8)

		if boxSize == 1 {
			var extSize [8]byte
			if _, err := io.ReadFull(f, extSize[:]); err != nil {
				break
			}
			boxSize = int64(binary.BigEndian.Uint64(extSize[:]))
			headerLen = 16
		} else if boxSize == 0 {
			boxSize = fileSize - offset
		}

		if boxSize < headerLen || offset+boxSize > fileSize {
			break
		}

		if boxType == "moov" {
			return parseMoovBox(f, offset+headerLen, offset+boxSize)
		}

		offset += boxSize
	}

	return out
}

func parseMoovBox(f io.ReadSeeker, start int64, end int64) MediaInfo {
	var out MediaInfo
	pos := start

	for pos+8 <= end {
		if _, err := f.Seek(pos, io.SeekStart); err != nil {
			break
		}
		var hdr [8]byte
		if _, err := io.ReadFull(f, hdr[:]); err != nil {
			break
		}

		boxSize := int64(binary.BigEndian.Uint32(hdr[0:4]))
		boxType := string(hdr[4:8])
		if boxSize < 8 || pos+boxSize > end {
			break
		}

		if boxType == "mvhd" {
			payloadLen := boxSize - 8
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
						out.DurationSec = float64(duration) / float64(timescale)
					}

					// MP4/MOV の基準時刻は 1904-01-01 UTC
					if createdSec > 0 {
						mp4Epoch := time.Date(1904, 1, 1, 0, 0, 0, 0, time.UTC)
						t := mp4Epoch.Add(time.Duration(createdSec) * time.Second).In(time.Local)
						if isValidYear(t.Year()) {
							out.CapturedAt = t.Format(time.RFC3339)
						}
					}
				}
			}
		} else if boxType == "udta" {
			payloadLen := boxSize - 8
			if payloadLen > 0 {
				buf := make([]byte, payloadLen)
				if _, err := io.ReadFull(f, buf); err == nil {
					scanUdtaStrings(buf, &out)
				}
			}
		}

		pos += boxSize
	}

	return out
}

func extractMediaInfo(path string, kind string, fileSize int64) MediaInfo {
	f, err := os.Open(path)
	if err != nil {
		return MediaInfo{}
	}
	defer f.Close()

	switch kind {
	case "iso_bmff_mp4_mov":
		return parseISOBMFFMedia(f, fileSize)
	case "jpeg":
		return parseJPEGMedia(f, fileSize)
	default:
		return MediaInfo{}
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

	sniff, err := readSniffInfo(path)
	if err != nil {
		rec.Status = "error"
		rec.Error = err.Error()
		return rec
	}
	rec.Sniff = sniff
	rec.Media = extractMediaInfo(path, rec.Sniff.Kind, rec.SizeBytes)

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

func main() {
	format := flag.String("format", "json", "output format: json or jsonl")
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