package transport

import (
	"fmt"
	"strconv"
	"strings"
	"time"
)

// FormatByteCount writes a size in decimal units, as the Swift app did: "999 bytes", "2 KB", "33.6 MB".
func FormatByteCount(n int64) string {
	switch {
	case n == 0:
		return "Zero KB"
	case n == 1:
		return "1 byte"
	case n < 1000:
		return strconv.FormatInt(n, 10) + " bytes"
	case n < 999_500:
		return fmt.Sprintf("%.0f KB", float64(n)/1e3)
	case n < 999_950_000:
		return trimZeros(fmt.Sprintf("%.1f", float64(n)/1e6)) + " MB"
	}
	return trimZeros(fmt.Sprintf("%.2f", float64(n)/1e9)) + " GB"
}

func trimZeros(s string) string { return strings.TrimSuffix(strings.TrimRight(s, "0"), ".") }

// FormatDuration writes a duration in seconds and milliseconds: "12ms", "1s 500ms".
func FormatDuration(d time.Duration) string {
	ms := d.Round(time.Millisecond).Milliseconds()
	switch {
	case ms < 1000:
		return fmt.Sprintf("%dms", ms)
	case ms%1000 == 0:
		return fmt.Sprintf("%ds", ms/1000)
	}
	return fmt.Sprintf("%ds %dms", ms/1000, ms%1000)
}
