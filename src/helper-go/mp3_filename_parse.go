package main

import (
	"path/filepath"
	"regexp"
	"strings"
)

// MP3FilenameMeta holds delimiter-parsed fields extracted solely from MP3 filenames.
// Space-only patterns (e.g. "artist album title.mp3") are intentionally excluded.
type MP3FilenameMeta struct {
	Artist  string
	Album   string
	Track   string
	Title   string
	Year    string
	Pattern string
	Matched bool
}

var (
	// artist - [yyyy] album - title.mp3
	reMP3DashBracketYear = regexp.MustCompile(`^(.+?)\s+-\s+[\[\(【（](\d{4})[\]\)】）]\s*(.+?)\s+-\s+(.+)$`)
	// artist - album - 01 - title.mp3
	reMP3Dash4Track = regexp.MustCompile(`^(.+?)\s+-\s+(.+?)\s+-\s+(\d{1,3})\s+-\s+(.+)$`)
	// artist - (album) title.mp3
	reMP3DashParenAlbum = regexp.MustCompile(`^(.+?)\s+-\s+\(([^)]+)\)\s+(.+)$`)
	// artist - album - title.mp3
	reMP3Dash3 = regexp.MustCompile(`^(.+?)\s+-\s+(.+?)\s+-\s+(.+)$`)
	// artist_album_title.mp3
	reMP3Under3 = regexp.MustCompile(`^([^_]+)_([^_]+)_(.+)$`)
	// Title (yyyy).mp3 (hint only; does not supply Artist/Album)
	reMP3TitleYear = regexp.MustCompile(`^(.+?)\s*[\(\[【（](\d{4})[\)\]】）]\s*$`)
)

// parseMP3ArtistAlbumTitle extracts structured metadata from an MP3 filename using
// explicit delimiter patterns only. Returns Matched=false if the file is not .mp3
// or does not match a supported delimiter pattern.
func parseMP3ArtistAlbumTitle(fileName string) MP3FilenameMeta {
	if !strings.EqualFold(filepath.Ext(fileName), ".mp3") {
		return MP3FilenameMeta{}
	}
	base := strings.TrimSpace(strings.TrimSuffix(fileName, filepath.Ext(fileName)))
	if base == "" {
		return MP3FilenameMeta{}
	}

	if m := reMP3DashBracketYear.FindStringSubmatch(base); len(m) == 5 {
		return MP3FilenameMeta{
			Artist:  strings.TrimSpace(m[1]),
			Year:    strings.TrimSpace(m[2]),
			Album:   strings.TrimSpace(m[3]),
			Title:   strings.TrimSpace(m[4]),
			Pattern: "dash_bracket_year",
			Matched: true,
		}
	}
	if m := reMP3Dash4Track.FindStringSubmatch(base); len(m) == 5 {
		return MP3FilenameMeta{
			Artist:  strings.TrimSpace(m[1]),
			Album:   strings.TrimSpace(m[2]),
			Track:   strings.TrimSpace(m[3]),
			Title:   strings.TrimSpace(m[4]),
			Pattern: "dash_4_track",
			Matched: true,
		}
	}
	if m := reMP3DashParenAlbum.FindStringSubmatch(base); len(m) == 4 {
		return MP3FilenameMeta{
			Artist:  strings.TrimSpace(m[1]),
			Album:   strings.TrimSpace(m[2]),
			Title:   strings.TrimSpace(m[3]),
			Pattern: "dash_paren_album",
			Matched: true,
		}
	}
	if m := reMP3Dash3.FindStringSubmatch(base); len(m) == 4 {
		return MP3FilenameMeta{
			Artist:  strings.TrimSpace(m[1]),
			Album:   strings.TrimSpace(m[2]),
			Title:   strings.TrimSpace(m[3]),
			Pattern: "dash_3",
			Matched: true,
		}
	}
	if m := reMP3Under3.FindStringSubmatch(base); len(m) == 4 {
		return MP3FilenameMeta{
			Artist:  strings.TrimSpace(m[1]),
			Album:   strings.TrimSpace(m[2]),
			Title:   strings.TrimSpace(m[3]),
			Pattern: "underscore_3",
			Matched: true,
		}
	}
	if m := reMP3TitleYear.FindStringSubmatch(base); len(m) == 3 {
		return MP3FilenameMeta{
			Title:   strings.TrimSpace(m[1]),
			Year:    strings.TrimSpace(m[2]),
			Pattern: "title_year_hint",
			Matched: false, // Hint only: Artist/Album absent
		}
	}

	return MP3FilenameMeta{}
}
