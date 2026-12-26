package main

import "strings"

const (
	muteVolThresholdDB = -60.0
	lowVolThresholdDB  = -24.0
)

func ensureAudioVolumeBadge(badges []FeatureBadge, audioFlag string, measuredDB string) []FeatureBadge {
	flag := strings.ToUpper(strings.TrimSpace(audioFlag))
	if flag != "MUTE-VOL" && flag != "LOW-VOL" {
		return badges
	}
	for _, b := range badges {
		if strings.EqualFold(b.Code, flag) {
			return badges
		}
	}
	tooltip := "Low average volume detected"
	if flag == "MUTE-VOL" {
		tooltip = "Near-silent / muted audio detected"
	}
	if s := strings.TrimSpace(measuredDB); s != "" && !strings.EqualFold(s, "n/a") {
		tooltip = tooltip + " (" + s + ")"
	}
	return append(badges, FeatureBadge{
		Code:    flag,
		Tooltip: tooltip,
	})
}
