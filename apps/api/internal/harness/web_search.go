package harness

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
)

const tavilySearchURL = "https://api.tavily.com/search"

type webSearchResult struct {
	Title   string `json:"title"`
	URL     string `json:"url"`
	Content string `json:"content"`
}

func boundSearchText(value string, limit int) string {
	runes := []rune(strings.TrimSpace(value))
	if len(runes) > limit {
		return string(runes[:limit])
	}
	return string(runes)
}

func normalizeWebResults(results []webSearchResult) []webSearchResult {
	clean := make([]webSearchResult, 0, 6)
	seen := make(map[string]bool)
	for _, result := range results {
		link := strings.TrimSpace(result.URL)
		parsed, err := url.Parse(link)
		if err != nil || len(link) > 2048 || parsed.Hostname() == "" || parsed.User != nil ||
			(parsed.Scheme != "https" && parsed.Scheme != "http") || seen[link] {
			continue
		}
		seen[link] = true
		clean = append(clean, webSearchResult{Title: boundSearchText(result.Title, 200), URL: link, Content: boundSearchText(result.Content, 1500)})
		if len(clean) == 6 {
			break
		}
	}
	return clean
}

func (s *Server) handleWebSearch(c *gin.Context) {
	if s.cfg.TavilyAPIKey == "" {
		failJSON(c, http.StatusServiceUnavailable, "web search unavailable")
		return
	}
	var input struct {
		Query string `json:"query"`
		Topic string `json:"topic"`
		Days  *int   `json:"days,omitempty"`
	}
	if decodeStrict(c, &input, 4096) != nil {
		failJSON(c, 400, "invalid search query")
		return
	}
	input.Query = strings.TrimSpace(input.Query)
	if input.Topic == "" {
		input.Topic = "general"
	}
	if input.Query == "" || utf8.RuneCountInString(input.Query) > 500 || input.Topic != "general" && input.Topic != "news" {
		failJSON(c, 400, "invalid search query")
		return
	}
	identity, _ := IdentityFrom(c)
	release, err := s.limiter.Acquire(identity.ID)
	if err != nil {
		failJSON(c, 429, "search request limited")
		return
	}
	defer release()
	ctx := c.Request.Context()
	now := s.now().UTC()
	var charged int
	err = s.accountAuth.db.QueryRowContext(ctx, `INSERT INTO harness.web_search_usage (account_id,utc_day,calls)
		VALUES ($1,$2,1) ON CONFLICT (account_id,utc_day) DO UPDATE SET calls=harness.web_search_usage.calls+1
		WHERE harness.web_search_usage.calls<100 RETURNING calls`, identity.ID, now.Format(time.DateOnly)).Scan(&charged)
	if errors.Is(err, sql.ErrNoRows) {
		failJSON(c, 429, "daily search limit reached")
		return
	}
	if err != nil {
		failJSON(c, 503, "web search unavailable")
		return
	}

	payload := map[string]any{"query": input.Query, "topic": input.Topic, "max_results": 6, "search_depth": "advanced"}
	if input.Topic == "news" && input.Days != nil {
		days := max(1, min(30, *input.Days))
		payload["start_date"] = now.AddDate(0, 0, -days).Format(time.DateOnly)
	}
	raw, _ := json.Marshal(payload)
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, tavilySearchURL, bytes.NewReader(raw))
	if err != nil {
		failJSON(c, 502, "search provider unavailable")
		return
	}
	request.Header.Set("Authorization", "Bearer "+s.cfg.TavilyAPIKey)
	request.Header.Set("Content-Type", "application/json")
	response, err := s.webSearchClient.Do(request)
	if err != nil {
		failJSON(c, 502, "search provider unavailable")
		return
	}
	defer response.Body.Close()
	var output struct {
		Results []webSearchResult `json:"results"`
	}
	const replyLimit = 512 << 10
	data, err := io.ReadAll(io.LimitReader(response.Body, replyLimit+1))
	if response.StatusCode != 200 || err != nil || len(data) > replyLimit || json.Unmarshal(data, &output) != nil || output.Results == nil {
		failJSON(c, 502, "search provider response unavailable")
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(200, gin.H{"results": normalizeWebResults(output.Results)})
}
