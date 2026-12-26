package main

import (
	"context"
	"fmt"
	"strings"
)

type badgeCollector struct {
	items []FeatureBadge
	seen  map[string]struct{}
}

func newBadgeCollector() *badgeCollector {
	return &badgeCollector{
		items: make([]FeatureBadge, 0, 8),
		seen:  make(map[string]struct{}, 8),
	}
}

func (c *badgeCollector) add(code, tooltip string) {
	trimmedCode := strings.TrimSpace(code)
	if trimmedCode == "" {
		return
	}
	key := strings.ToLower(trimmedCode)
	if _, exists := c.seen[key]; exists {
		return
	}
	c.seen[key] = struct{}{}
	c.items = append(c.items, FeatureBadge{
		Code:    trimmedCode,
		Tooltip: strings.TrimSpace(tooltip),
	})
}

func (c *badgeCollector) addMusicBrainzBadges(info *MusicBrainzInfo) {
	if info == nil {
		return
	}
	status := strings.ToLower(strings.TrimSpace(info.Status))
	if status == "" || status == "skipped" {
		return
	}

	c.add("RO", "Read-Only Audit: original file untouched (hash preserved)")

	switch status {
	case "hit", "cached":
		dateText := strings.TrimSpace(info.FirstReleaseDate)
		if dateText != "" {
			tip := "MusicBrainz first release: " + dateText
			if title := strings.TrimSpace(info.Title); title != "" {
				tip = fmt.Sprintf("%s (%s)", tip, title)
			}
			c.add("MB:"+dateText, tip)
		} else {
			c.add("MB:"+strings.ToUpper(status), "MusicBrainz matched without release date")
		}
	case "not_found":
		c.add("MB:NOT_FOUND", "MusicBrainz release group not found")
	case "error":
		c.add("MB:ERROR", "MusicBrainz lookup error")
	default:
		c.add("MB:"+strings.ToUpper(status), "MusicBrainz status: "+info.Status)
	}
}

func (c *badgeCollector) finalize() []FeatureBadge {
	if len(c.items) == 0 {
		return nil
	}
	out := make([]FeatureBadge, len(c.items))
	copy(out, c.items)
	return out
}

func finalizeFeatureBadges(items []FeatureBadge) []FeatureBadge {
	collector := newBadgeCollector()
	for _, b := range items {
		collector.add(b.Code, b.Tooltip)
	}
	return collector.finalize()
}

func resolveBadgesForFile(
	ctx context.Context,
	filePath string,
	kind string,
	selfContained bool,
	audioCheck bool,
	extSem chan struct{},
	mb *mbClient,
	meta *nativeMeta,
	roleMask CameraRoleMask,
	eraEst EraEstimate2000s,
	runExiftool func(context.Context, string, *nativeMeta) bool,
	runFFprobe func(context.Context, string, *nativeMeta) bool,
	runFFmpegAudio func(context.Context, string) (string, string, string, bool),
) ([]FeatureBadge, *MusicBrainzInfo, string, string, string) {
	collector := newBadgeCollector()

	collector.add("CP", fmt.Sprintf("Chrono-Pulse Helper v%s (%s)", helperVersion, helperRelease))

	if meta.Artist != "" {
		collector.add("ARTIST:"+meta.Artist, fmt.Sprintf("Artist: %s", meta.Artist))
	}
	if meta.Composer != "" {
		collector.add("COMPOSER:"+meta.Composer, fmt.Sprintf("Composer: %s", meta.Composer))
	}

	if !selfContained && (kind == "image" || kind == "video" || kind == "audio") {
		if etOk, etPath := hasExiftool(); etOk && isExiftoolFolderReady(etPath) {
			extSem <- struct{}{}
			usedExiftool := runExiftool(ctx, filePath, meta)
			<-extSem
			if usedExiftool {
				collector.add("exiftool", "Metadata enriched via exiftool (exiftool_files verified)")
			}
		}
	}

	if !selfContained && (kind == "video" || kind == "audio") {
		extSem <- struct{}{}
		usedFFprobe := runFFprobe(ctx, filePath, meta)
		<-extSem
		if usedFFprobe {
			collector.add("ffprobe", "Metadata enriched via ffprobe")
		}
	}

	measuredDB := "n/a"
	peakDB := "n/a"
	audioFlag := "n/a"

	if !selfContained && audioCheck && (kind == "video" || kind == "audio") {
		extSem <- struct{}{}
		mDB, pDB, aFlg, ok := runFFmpegAudio(ctx, filePath)
		<-extSem
		if ok {
			measuredDB = mDB
			peakDB = pDB
			audioFlag = aFlg
			collector.add("ffmpeg", "Audio loudness analyzed via ffmpeg volumedetect")
			if aFlg == "MUTE-VOL" {
				collector.add("MUTE-VOL", fmt.Sprintf("Muted audio detected (%s)", mDB))
			} else if aFlg == "LOW-VOL" {
				collector.add("LOW-VOL", fmt.Sprintf("Low volume detected (%s)", mDB))
			}
		}
	}

	if meta.AudioTags.HasAtmos {
		collector.add("Atmos", meta.AudioTags.AtmosSource)
	}
	if meta.AudioTags.HasDolby51 {
		collector.add("Dolby 5.1", meta.AudioTags.Dolby51Source)
	}
	if strings.Contains(strings.ToLower(meta.HDRMode), "dolby vision") {
		collector.add("Dolby Vision", meta.HDRMode)
	}

	if eraEst.Matched {
		tip := "Estimated ~2000s (~2000 DCF era to ~2010)"
		if len(eraEst.Reasons) > 0 {
			tip = fmt.Sprintf("Estimated ~2000s (score=%d): %s", eraEst.Score, strings.Join(eraEst.Reasons, ", "))
		}
		collector.add(eraEst.Label, tip)
	}

	if (roleMask & RoleMaskCCTV) != 0 {
		collector.add("cctv", "CCTV source detected; merit shifted to filename timestamp and duration")
	}
	if (roleMask & RoleMaskDashcam) != 0 {
		collector.add("dashcam", "Dashcam source detected; merit shifted to filename timestamp and duration")
	}
	if (roleMask & RoleMaskWebCam) != 0 {
		collector.add("webCam", "WebCam source detected; merit shifted to filename timestamp and duration")
	}

	if kind == "video" && meta.Width > 0 && meta.Height > meta.Width {
		collector.add("Shorts", "Portrait orientation; YouTube Shorts specification applies.")
	}

	var mbInfo *MusicBrainzInfo
	if mb != nil {
		if meta.Artist != "" && meta.Album != "" {
			mbInfo = mb.Lookup(ctx, meta.Artist, meta.Album)
			collector.addMusicBrainzBadges(mbInfo)
		} else {
			mbInfo = &MusicBrainzInfo{Status: "skipped"}
		}
	}

	badges := collector.finalize()
	return badges, mbInfo, measuredDB, peakDB, audioFlag
}
