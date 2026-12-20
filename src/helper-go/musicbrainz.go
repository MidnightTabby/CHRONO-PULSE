package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	mbCacheFileName = "mb_cache.json"
	mbUserAgent     = "ChronoPulseHelper/1.02.21.0 (https://github.com/local/chrono-pulse; read-only-audit)"
	mbBaseURL       = "https://musicbrainz.org/ws/2/release-group/"
	mbRateLimitWait = 1100 * time.Millisecond // Average <= 1 req/sec to avoid HTTP 503
	mbFlushInterval = 25                      // Flush cache periodically during long scans
)

var (
	// Strips common edition/remaster noise inside parentheses or brackets for cleaner lookup keys.
	reMBNoiseParens = regexp.MustCompile(`(?i)\s*[\(\[【（][^)\]】）]*(?:remaster|edition|deluxe|limited|bonus|anniversary|paper\s*sleeve|紙ジャケ|初回|限定|リマスター|盤)[^)\]】）]*[\)\]】）]`)
	reMultiSpace    = regexp.MustCompile(`\s+`)
)

// MusicBrainzInfo represents the read-only release date metadata attached to a MediaItem.
// Original media files are NEVER modified; all data is stored externally in mb_cache.json.
type MusicBrainzInfo struct {
	LookupKey        string `json:"lookup_key,omitempty"`
	FirstReleaseDate string `json:"first_release_date,omitempty"`
	ReleaseGroupMBID string `json:"release_group_mbid,omitempty"`
	Title            string `json:"title,omitempty"`
	Status           string `json:"status"` // "hit", "cached", "not_found", "error", "skipped"
	FetchedAt        string `json:"fetched_at,omitempty"`
}

type mbCacheEntry struct {
	ReleaseGroupMBID string `json:"release_group_mbid,omitempty"`
	FirstReleaseDate string `json:"first_release_date,omitempty"`
	Title            string `json:"title,omitempty"`
	NotFound         bool   `json:"not_found,omitempty"`
	FetchedAt        string `json:"fetched_at"`
}

type mbCacheFile struct {
	Version int                     `json:"version"`
	Entries map[string]mbCacheEntry `json:"entries"`
}

type mbClient struct {
	mu          sync.Mutex
	cachePath   string
	cache       *mbCacheFile
	httpClient  *http.Client
	lastReqTime time.Time
	dirtyCount  int
	totalHits   int
	totalMisses int
	totalErrors int
}

func resolveMBCachePath(customPath string) string {
	if strings.TrimSpace(customPath) != "" {
		if abs, err := filepath.Abs(customPath); err == nil {
			return abs
		}
		return customPath
	}
	if exePath, err := os.Executable(); err == nil && strings.TrimSpace(exePath) != "" {
		if resolved, rErr := filepath.EvalSymlinks(exePath); rErr == nil && strings.TrimSpace(resolved) != "" {
			return filepath.Join(filepath.Dir(resolved), mbCacheFileName)
		}
		return filepath.Join(filepath.Dir(exePath), mbCacheFileName)
	}
	return mbCacheFileName
}

func newMBClient(cachePath string) *mbClient {
	p := resolveMBCachePath(cachePath)
	c := &mbClient{
		cachePath: p,
		cache: &mbCacheFile{
			Version: 1,
			Entries: make(map[string]mbCacheEntry),
		},
		httpClient: &http.Client{
			Timeout: 12 * time.Second,
		},
	}
	c.loadCache()
	return c
}

func (c *mbClient) loadCache() {
	data, err := os.ReadFile(c.cachePath)
	if err != nil {
		return
	}
	var loaded mbCacheFile
	if err := json.Unmarshal(data, &loaded); err != nil {
		fmt.Fprintf(os.Stderr, "MB WARN: failed to parse cache '%s': %v (starting fresh)\n", c.cachePath, err)
		return
	}
	if loaded.Entries == nil {
		loaded.Entries = make(map[string]mbCacheEntry)
	}
	c.cache = &loaded
}

func (c *mbClient) saveCacheAtomicLocked() error {
	dir := filepath.Dir(c.cachePath)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	tmpFile, err := os.CreateTemp(dir, ".mb_cache-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmpFile.Name()
	cleanup := func() { _ = os.Remove(tmpName) }

	payload, err := json.MarshalIndent(c.cache, "", "  ")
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
	if err := os.Rename(tmpName, c.cachePath); err != nil {
		cleanup()
		return err
	}
	c.dirtyCount = 0
	return nil
}

func (c *mbClient) Flush() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.dirtyCount == 0 {
		return nil
	}
	return c.saveCacheAtomicLocked()
}

func normalizeMBField(s string, stripNoise bool) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return ""
	}
	if stripNoise {
		s = reMBNoiseParens.ReplaceAllString(s, "")
	}
	s = reMultiSpace.ReplaceAllString(s, " ")
	return strings.ToLower(strings.TrimSpace(s))
}

// buildMBLookupKey builds the canonical "Artist ∩ Album" cache key.
func buildMBLookupKey(artist, album string) string {
	na := normalizeMBField(artist, false)
	nb := normalizeMBField(album, true)
	if na == "" || nb == "" {
		return ""
	}
	return na + "|" + nb
}

type mbSearchResponse struct {
	ReleaseGroups []struct {
		ID               string `json:"id"`
		Title            string `json:"title"`
		FirstReleaseDate string `json:"first-release-date"`
	} `json:"release-groups"`
}

func (c *mbClient) queryAPI(ctx context.Context, artist, album string) (mbCacheEntry, bool, error) {
	// Rate limiting (MusicBrainz requires <= 1 req/sec per IP)
	now := time.Now()
	if !c.lastReqTime.IsZero() {
		elapsed := now.Sub(c.lastReqTime)
		if elapsed < mbRateLimitWait {
			wait := mbRateLimitWait - elapsed
			timer := time.NewTimer(wait)
			select {
			case <-ctx.Done():
				timer.Stop()
				return mbCacheEntry{}, false, ctx.Err()
			case <-timer.C:
			}
		}
	}
	c.lastReqTime = time.Now()

	q := fmt.Sprintf(`artist:"%s" AND releasegroup:"%s"`, artist, album)
	u := mbBaseURL + "?query=" + url.QueryEscape(q) + "&fmt=json&limit=1"

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return mbCacheEntry{}, false, err
	}
	req.Header.Set("User-Agent", mbUserAgent)
	req.Header.Set("Accept", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return mbCacheEntry{}, false, err
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusServiceUnavailable || resp.StatusCode == http.StatusTooManyRequests {
		return mbCacheEntry{}, false, fmt.Errorf("musicbrainz rate limited (HTTP %d)", resp.StatusCode)
	}
	if resp.StatusCode != http.StatusOK {
		return mbCacheEntry{}, false, fmt.Errorf("musicbrainz HTTP %d", resp.StatusCode)
	}

	var parsed mbSearchResponse
	if err := json.NewDecoder(resp.Body).Decode(&parsed); err != nil {
		return mbCacheEntry{}, false, err
	}

	fetchedAt := time.Now().UTC().Format(time.RFC3339)
	if len(parsed.ReleaseGroups) == 0 {
		return mbCacheEntry{
			NotFound:  true,
			FetchedAt: fetchedAt,
		}, false, nil
	}

	rg := parsed.ReleaseGroups[0]
	return mbCacheEntry{
		ReleaseGroupMBID: rg.ID,
		FirstReleaseDate: rg.FirstReleaseDate,
		Title:            rg.Title,
		NotFound:         false,
		FetchedAt:        fetchedAt,
	}, true, nil
}

// Lookup resolves the first release date for (artist, album) using local mb_cache.json first.
// Original audio files are strictly untouched (Read-Only Audit).
func (c *mbClient) Lookup(ctx context.Context, artist, album string) *MusicBrainzInfo {
	key := buildMBLookupKey(artist, album)
	if key == "" {
		return &MusicBrainzInfo{Status: "skipped"}
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	if entry, ok := c.cache.Entries[key]; ok {
		c.totalHits++
		if entry.NotFound {
			return &MusicBrainzInfo{
				LookupKey: key,
				Status:    "not_found",
				FetchedAt: entry.FetchedAt,
			}
		}
		return &MusicBrainzInfo{
			LookupKey:        key,
			FirstReleaseDate: entry.FirstReleaseDate,
			ReleaseGroupMBID: entry.ReleaseGroupMBID,
			Title:            entry.Title,
			Status:           "cached",
			FetchedAt:        entry.FetchedAt,
		}
	}

	c.totalMisses++
	cleanAlbum := normalizeMBField(album, true)
	entry, found, err := c.queryAPI(ctx, strings.TrimSpace(artist), cleanAlbum)
	if err != nil {
		c.totalErrors++
		fmt.Fprintf(os.Stderr, "MB WARN [%s]: %v\n", key, err)
		return &MusicBrainzInfo{
			LookupKey: key,
			Status:    "error",
		}
	}

	c.cache.Entries[key] = entry
	c.dirtyCount++
	if c.dirtyCount >= mbFlushInterval {
		if saveErr := c.saveCacheAtomicLocked(); saveErr != nil {
			fmt.Fprintf(os.Stderr, "MB WARN: failed to flush cache '%s': %v\n", c.cachePath, saveErr)
		}
	}

	if !found || entry.NotFound {
		return &MusicBrainzInfo{
			LookupKey: key,
			Status:    "not_found",
			FetchedAt: entry.FetchedAt,
		}
	}
	return &MusicBrainzInfo{
		LookupKey:        key,
		FirstReleaseDate: entry.FirstReleaseDate,
		ReleaseGroupMBID: entry.ReleaseGroupMBID,
		Title:            entry.Title,
		Status:           "hit",
		FetchedAt:        entry.FetchedAt,
	}
}
