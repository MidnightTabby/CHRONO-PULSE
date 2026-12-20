package main

import (
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

var (
	// Precompiled linear-time regular expressions (compiled once at package init)
	reFilenameFull14 = regexp.MustCompile(`(20\d{2}|19\d{2})[-_.]?([01]\d)[-_.]?([0-3]\d)[T_\s-]?([0-2]\d)[:_.-]?([0-5]\d)[:_.-]?([0-5]\d)`)
	reFilenameDate8  = regexp.MustCompile(`(20\d{2}|19\d{2})[-_.]?([01]\d)[-_.]?([0-3]\d)`)
	reEpochMs13      = regexp.MustCompile(`(?:^|[^0-9])(1[5-9]\d{11}|20\d{11})(?:$|[^0-9])`)
	reEpochSec10     = regexp.MustCompile(`(?:^|[^0-9])(1[5-9]\d{8}|20\d{8})(?:$|[^0-9])`)

	reStartEndPair14 = regexp.MustCompile(
		`((?:19|20)\d{2})[-_]?([01]\d)[-_. ]?([0-3]\d)[T_\s-]?([0-2]\d)[:_.-]?([0-5]\d)[:_.-]?([0-5]\d)` +
			`[^0-9]+` +
			`((?:19|20)\d{2})[-_]?([01]\d)[-_. ]?([0-3]\d)[T_\s-]?([0-2]\d)[:_.-]?([0-5]\d)[:_.-]?([0-5]\d)`,
	)
	reStartEndPair8 = regexp.MustCompile(
		`((?:19|20)\d{2})[-_.]?([01]\d)[-_.]?([0-3]\d)` +
			`[^0-9]+` +
			`((?:19|20)\d{2})[-_.]?([01]\d)[-_.]?([0-3]\d)`,
	)

	reCCTVPattern = regexp.MustCompile(
		`(?i)(?:^|[_-])(?:cctv|nvr|dvr|doorbell|ch\d{1,2})(?:$|[_-]|[^a-z0-9])` +
			`|` +
			`(?:^|[/\\_-])(?:hikvision|dahua|axis|hanwha|wisenet|bosch|avigilon|ring|arlo|nest|verkada|reolink|wyze|lorex|amcrest)(?:$|[/\\_-]|\d)`,
	)
	reDashcamPattern = regexp.MustCompile(
		`(?i)(?:^|[_-])(?:dashcam|dash_cam|100event|102saved|103parkm|104tlpse|105unsvd)(?:$|[_-]|[^a-z0-9])` +
			`|` +
			`(?:^|[/\\_-])(?:garmin|blackvue|vantrue|rexing|nextbase|viofo|thinkware|cobra|rove|samsara|nexar)(?:$|[/\\_-]|\d)` +
			`|` +
			`(?:^|[/\\_-])nr\d+(?:$|[_-])` +
			`|` +
			`_(?:[0-9]{3})?(?:nf|ef|if|pf|mf|nr|er|ir|pr|mr|f|r|a|b|c)$`,
	)
	reWebCamPattern = regexp.MustCompile(
		`(?i)(?:^|[_-])(?:webcam|web_cam|uvc)(?:$|[_-]|[^a-z0-9])`,
	)
)

func parseValidYMDHMS(yrS, moS, dyS, hrS, miS, seS string, loc *time.Location) time.Time {
	yr, err1 := strconv.Atoi(yrS)
	mo, err2 := strconv.Atoi(moS)
	dy, err3 := strconv.Atoi(dyS)
	hr, err4 := strconv.Atoi(hrS)
	mi, err5 := strconv.Atoi(miS)
	se, err6 := strconv.Atoi(seS)
	if err1 != nil || err2 != nil || err3 != nil || err4 != nil || err5 != nil || err6 != nil {
		return time.Time{}
	}
	if mo < 1 || mo > 12 || dy < 1 || dy > 31 || hr > 23 || mi > 59 || se > 59 {
		return time.Time{}
	}
	return time.Date(yr, time.Month(mo), dy, hr, mi, se, 0, loc)
}

func detectCameraAndFilenameMask(kind, filePath, baseNoExt, hwInfo string) (roleMask CameraRoleMask, startT time.Time, endT time.Time) {
	loc := time.Local

	if m := reStartEndPair14.FindStringSubmatch(baseNoExt); len(m) == 13 {
		s := parseValidYMDHMS(m[1], m[2], m[3], m[4], m[5], m[6], loc)
		e := parseValidYMDHMS(m[7], m[8], m[9], m[10], m[11], m[12], loc)
		if !s.IsZero() && !e.IsZero() {
			startT = s
			endT = e
			roleMask |= RoleMaskHasPair
		}
	}

	if startT.IsZero() && endT.IsZero() {
		if m8 := reStartEndPair8.FindStringSubmatch(baseNoExt); len(m8) == 7 {
			s := parseValidYMDHMS(m8[1], m8[2], m8[3], "0", "0", "0", loc)
			e := parseValidYMDHMS(m8[4], m8[5], m8[6], "0", "0", "0", loc)
			if !s.IsZero() && !e.IsZero() {
				startT = s
				endT = e
				roleMask |= RoleMaskHasPair
			}
		}
	}

	if strings.EqualFold(strings.TrimSpace(kind), "video") {
		combined := filePath + " " + baseNoExt + " " + hwInfo
		if reCCTVPattern.MatchString(combined) {
			roleMask |= RoleMaskCCTV
		}
		if reDashcamPattern.MatchString(combined) {
			roleMask |= RoleMaskDashcam
		}
		if reWebCamPattern.MatchString(combined) {
			roleMask |= RoleMaskWebCam
		}
	}

	return roleMask, startT, endT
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

	for _, m := range findNonOverlappingMatches(reFilenameFull14, baseName) {
		t := parseValidYMDHMS(
			baseName[m[2]:m[3]],
			baseName[m[4]:m[5]],
			baseName[m[6]:m[7]],
			baseName[m[8]:m[9]],
			baseName[m[10]:m[11]],
			baseName[m[12]:m[13]],
			loc,
		)
		if !t.IsZero() {
			indexed = append(indexed, indexedTime{pos: m[0], t: t})
		}
	}

	if len(indexed) == 0 {
		for _, m := range findNonOverlappingMatches(reFilenameDate8, baseName) {
			t := parseValidYMDHMS(
				baseName[m[2]:m[3]],
				baseName[m[4]:m[5]],
				baseName[m[6]:m[7]],
				"0", "0", "0",
				loc,
			)
			if !t.IsZero() {
				indexed = append(indexed, indexedTime{pos: m[0], t: t})
			}
		}
	}

	if len(indexed) == 0 {
		for _, m := range findNonOverlappingMatches(reEpochMs13, baseName) {
			if ms, err := strconv.ParseInt(baseName[m[2]:m[3]], 10, 64); err == nil {
				sec := ms / 1000
				nsec := (ms % 1000) * int64(time.Millisecond)
				t := time.Unix(sec, nsec).In(loc)
				indexed = append(indexed, indexedTime{pos: m[0], t: t})
			}
		}
	}

	if len(indexed) == 0 {
		for _, m := range findNonOverlappingMatches(reEpochSec10, baseName) {
			if sec, err := strconv.ParseInt(baseName[m[2]:m[3]], 10, 64); err == nil {
				t := time.Unix(sec, 0).In(loc)
				indexed = append(indexed, indexedTime{pos: m[0], t: t})
			}
		}
	}

	if len(indexed) == 0 {
		return time.Time{}, time.Time{}
	}
	sort.Slice(indexed, func(i, j int) bool {
		return indexed[i].pos < indexed[j].pos
	})
	first := indexed[0].t
	if len(indexed) == 1 {
		return first, time.Time{}
	}
	last := indexed[len(indexed)-1].t
	return first, last
}
