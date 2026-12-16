//go:build darwin

package main

import (
	"os"
	"syscall"
	"time"
)

func getPlatformCreationTime(info os.FileInfo) time.Time {
	if info == nil {
		return time.Time{}
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); ok && stat.Birthtimespec.Sec > 0 {
		return time.Unix(stat.Birthtimespec.Sec, stat.Birthtimespec.Nsec).Local()
	}
	return time.Time{}
}
