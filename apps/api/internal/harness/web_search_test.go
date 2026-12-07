package harness

import (
	"strings"
	"testing"
	"unicode/utf8"
)

func TestNormalizeWebSearchResults(t *testing.T) {
	long := strings.Repeat("旅", 1800)
	results := normalizeWebResults([]webSearchResult{
		{URL: " https://example.org/travel ", Title: " Guide ", Content: long},
		{URL: "https://example.org/travel", Title: "Duplicate"},
		{URL: "javascript:alert(0)", Title: "Unsafe scheme"},
		{URL: "https://creds:secret@example.org", Title: "Embedded credentials"},
	})
	if len(results) != 1 || results[0].Title != "Guide" || utf8.RuneCountInString(results[0].Content) != 1500 {
		t.Fatal("web result sanitation and size limit did not hold")
	}
	if empty := normalizeWebResults(nil); empty == nil || len(empty) != 0 {
		t.Fatal("a completed empty search must serialize as an empty array")
	}
}
