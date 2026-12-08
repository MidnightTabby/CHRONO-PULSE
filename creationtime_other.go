//go:build !windows

package main

import (
	"os"
	"time"
)

func getPlatformCreationTime(info os.FileInfo) time.Time {
	return time.Time{}
}