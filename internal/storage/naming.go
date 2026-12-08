package storage

import (
	"strings"
	"unicode"

	"github.com/gbvillarinho/tavo/internal/model"
	"golang.org/x/text/unicode/norm"
)

// File names are readable labels derived from entity names; the JSON name stays authoritative. Names
// are reduced to lowercase ASCII letters, digits and hyphens, which rules out traversal, hidden files
// and case or Unicode-normalization collisions by construction.
const (
	requestSuffix     = ".request.json"
	environmentSuffix = ".env.json"
	// EnvironmentsDirectory holds environment files at the root; it is never loaded as a folder.
	EnvironmentsDirectory = "environments"
	ManifestName          = "collection.json"
	FolderManifestName    = "folder.json"
	OrderStep             = 1024
)

// slug folds name to lowercase ASCII. Diacritics are removed (é → e). Unlike the Swift app, other
// scripts are not transliterated (the Swift app used ICU's Any-Latin), so a name like "Привет" gets the
// fallback; file names are cosmetic, so only new files are affected.
func slug(name, fallback string) string {
	var b strings.Builder
	pendingHyphen := false
	for _, r := range norm.NFD.String(name) {
		if unicode.Is(unicode.Mn, r) {
			continue
		}
		r = unicode.ToLower(r)
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
			if pendingHyphen && b.Len() > 0 {
				b.WriteByte('-')
			}
			pendingHyphen = false
			b.WriteRune(r)
		} else {
			pendingHyphen = true
		}
	}
	s := b.String()
	if len(s) > 64 {
		s = s[:64]
	}
	s = strings.Trim(s, "-")
	if s == "" {
		return fallback
	}
	return s
}

func RequestFileName(name string, id model.ID, existing map[string]bool) string {
	return UniqueName(name, id, requestSuffix, "request", existing)
}

func EnvironmentFileName(name string, id model.ID, existing map[string]bool) string {
	return UniqueName(name, id, environmentSuffix, "environment", existing)
}

// FolderDirectoryName names a folder's directory; "environments" is reserved at the collection root.
func FolderDirectoryName(name string, id model.ID, existing map[string]bool, atRoot bool) string {
	if atRoot {
		withReserved := map[string]bool{EnvironmentsDirectory: true}
		for k := range existing {
			withReserved[k] = true
		}
		existing = withReserved
	}
	return UniqueName(name, id, "", "folder", existing)
}

// UniqueName returns a name that does not collide, case-insensitively, with existing.
func UniqueName(name string, id model.ID, suffix, fallback string, existing map[string]bool) string {
	taken := map[string]bool{}
	for k := range existing {
		taken[strings.ToLower(k)] = true
	}
	base := slug(name, fallback)
	full := strings.ToLower(id.String())
	candidates := []string{base + suffix, base + "-" + full[:8] + suffix, base + "-" + full + suffix}
	for _, c := range candidates {
		if !taken[c] {
			return c
		}
	}
	return candidates[2]
}
