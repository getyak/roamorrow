package harness

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Queries use only an explicitly named public destination or selected map area
// and a public topic. Never forward a chat transcript, route or location fix.
var socialArea = regexp.MustCompile(`^[\p{L}\p{M}][\p{L}\p{M} ·'’.-]{0,47}$`)
var socialID = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,80}$`)
var socialNumber = regexp.MustCompile(`^[0-9]{1,24}$`)
var socialMarkup = regexp.MustCompile(`<[^>]*>`)
var socialNetworks = []string{"xiaohongshu", "x", "bilibili"}
var socialTopics = map[string][2]string{
	"guide": {"旅行攻略", "travel tips"}, "food": {"美食", "food"}, "walking": {"散步路线", "walking itinerary"},
	"solo": {"独自旅行", "solo travel"}, "transport": {"交通", "transport"}, "rain": {"雨天攻略", "rainy day"},
}

type travelPost struct {
	URL       string `json:"url"`
	Text      string `json:"excerpt"`
	Published string `json:"published,omitempty"`
}
type travelFeed struct {
	Platform string       `json:"platform"`
	Via      string       `json:"via"`
	Status   string       `json:"status"`
	Posts    []travelPost `json:"posts"`
}

func socialSnippet(s string) string {
	s = strings.Join(strings.Fields(socialMarkup.ReplaceAllString(html.UnescapeString(s), " ")), " ")
	return boundSearchText(s, 220)
}

func socialRequest(platform, destination, topic string, page int) string {
	terms := socialTopics[topic]
	q := url.Values{"keyword": {destination + " " + terms[0]}}
	var path string
	switch platform {
	case "xiaohongshu":
		path = "xiaohongshu/app_v2/search_notes"
		q.Set("page", strconv.Itoa(page))
		q.Set("sort_type", "general")
	case "x":
		path = "twitter/web/fetch_search_timeline"
		q.Set("keyword", destination+" "+terms[1])
		q.Set("search_type", "Top")
	case "bilibili":
		path = "bilibili/app/fetch_search_by_type"
		q.Set("search_type", "video")
		q.Set("page_size", "10")
	}
	return "https://api.tikhub.io/api/v1/" + path + "?" + q.Encode()
}

// The public URLs are built from verified identifiers. No external media,
// profile fields, response headers or provider-supplied links are forwarded.
func parseTravelFeed(platform string, raw []byte) ([]travelPost, error) {
	var out struct {
		Code int `json:"code"`
		Data struct {
			Timeline []struct {
				ID   any    `json:"tweet_id"`
				Text string `json:"text"`
				Date string `json:"created_at"`
			} `json:"timeline"`
			Data struct {
				Items []json.RawMessage `json:"items"`
			} `json:"data"`
			Items []json.RawMessage `json:"items"`
		} `json:"data"`
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if dec.Decode(&out) != nil || out.Code != 200 {
		return nil, errors.New("provider error")
	}
	posts := []travelPost{}
	seen := map[string]bool{}
	add := func(link, text, date string) {
		text = socialSnippet(text)
		if seen[link] || text == "" || len(posts) >= 4 {
			return
		}
		seen[link] = true
		posts = append(posts, travelPost{link, text, boundSearchText(date, 40)})
	}
	if platform == "x" {
		if out.Data.Timeline == nil {
			return nil, errors.New("missing timeline")
		}
		for _, t := range out.Data.Timeline {
			id := fmt.Sprint(t.ID)
			if socialNumber.MatchString(id) {
				add("https://x.com/i/status/"+id, t.Text, t.Date)
			}
		}
		if len(posts) == 0 && len(out.Data.Timeline) > 0 {
			return nil, errors.New("unknown tweet format")
		}
		return posts, nil
	}
	items := out.Data.Data.Items
	if items == nil {
		items = out.Data.Items
	}
	if items == nil {
		return nil, errors.New("missing results")
	}
	for _, item := range items {
		if platform == "bilibili" {
			var v struct {
				Param string
				Goto  string
				Av    struct {
					Title string
					Ptime json.Number
				}
			}
			if json.Unmarshal(item, &v) != nil || !socialNumber.MatchString(v.Param) || v.Goto != "av" {
				continue
			}
			date := ""
			if ts, err := v.Av.Ptime.Int64(); err == nil && ts > 0 && ts < 4102444800 {
				date = time.Unix(ts, 0).UTC().Format(time.DateOnly)
			}
			add("https://www.bilibili.com/video/av"+v.Param, v.Av.Title, date)
			continue
		}
		type note struct {
			ID          string
			NoteID      string `json:"note_id"`
			Title, Desc string
			Display     string `json:"display_title"`
		}
		var n struct {
			ID   string
			Note note
			Card note `json:"note_card"`
		}
		if json.Unmarshal(item, &n) != nil {
			continue
		}
		data := n.Note
		if data == (note{}) {
			data = n.Card
		}
		if data == (note{}) {
			continue
		}
		id := cmp.Or(data.ID, data.NoteID, n.ID)
		if socialID.MatchString(id) {
			add("https://www.xiaohongshu.com/explore/"+id, cmp.Or(data.Title, data.Display)+" "+data.Desc, "")
		}
	}
	if len(items) > 0 && len(posts) == 0 {
		return nil, errors.New("unknown search format")
	}
	return posts, nil
}

func (e *toolEnv) recordResearchAttempt(ctx context.Context, provider string) error {
	// Hosted accounts have no row in the first-party billing ledger.
	if e.s.accountAuth == nil {
		return nil
	}
	var calls int64
	return e.s.accountAuth.db.QueryRowContext(ctx, `INSERT INTO harness.companion_research_usage (account_id,utc_day,provider,calls)
		VALUES ($1,$2,$3,1) ON CONFLICT (account_id,utc_day,provider) DO UPDATE
		SET calls=harness.companion_research_usage.calls+1 RETURNING calls`, e.ident.ID, e.s.now().UTC().Format(time.DateOnly), provider).Scan(&calls)
}

func (e *toolEnv) travelFeed(ctx context.Context, platform, destination, topic string, page int) travelFeed {
	f := travelFeed{Platform: platform, Via: "tikhub", Status: "unavailable", Posts: []travelPost{}}
	s := e.s
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, socialRequest(platform, destination, topic, page), nil)
	if err != nil {
		return f
	}
	req.Header.Set("Authorization", "Bearer "+s.cfg.TikHubAPIKey)
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "Roamorrow/1.0")
	if e.recordResearchAttempt(ctx, "tikhub") != nil {
		return f
	}
	resp, err := s.socialClient.Do(req)
	if err == nil {
		defer resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			const size = 4 << 20
			raw, err := io.ReadAll(io.LimitReader(resp.Body, size+1))
			if err == nil && len(raw) <= size {
				if posts, err := parseTravelFeed(platform, raw); err == nil {
					f.Posts = posts
					f.Status = "ok"
					if len(posts) == 0 {
						f.Status = "empty"
					}
					return f
				}
			}
		}
	}
	// An indexed excerpt is a separate source, never reported as a native hit.
	if platform == "xiaohongshu" && page == 1 && ctx.Err() == nil && s.cfg.TavilyAPIKey != "" && s.accountAuth != nil {
		results, err := e.companionWebSearch(ctx, destination+" "+socialTopics[topic][0], "xiaohongshu.com")
		if err != nil {
			return f
		}
		f.Posts = indexedTravelNotes(results, destination)
		if len(f.Posts) > 0 {
			f.Via = "web_index"
			f.Status = "partial"
		}
	}
	return f
}

// Treat indexed titles and excerpts as leads. Ignore unrelated recommendations,
// profile pages and redirect URLs even if returned by a domain-filtered search.
func indexedTravelNotes(results []webSearchResult, area string) []travelPost {
	posts := []travelPost{}
	seen := map[string]bool{}
	for _, r := range results {
		u, err := url.Parse(r.URL)
		if err != nil || u.Scheme != "https" || u.User != nil || (u.Host != "www.xiaohongshu.com" && u.Host != "xiaohongshu.com") {
			continue
		}
		id, ok := strings.CutPrefix(u.Path, "/explore/")
		if !ok {
			id, ok = strings.CutPrefix(u.Path, "/discovery/item/")
		}
		if !ok || !socialID.MatchString(id) || seen[id] {
			continue
		}
		text := socialSnippet(r.Title + " " + r.Content)
		if !strings.Contains(strings.ToLower(text), strings.ToLower(area)) {
			continue
		}
		seen[id] = true
		posts = append(posts, travelPost{URL: "https://www.xiaohongshu.com" + u.Path, Text: text})
		if len(posts) == 4 {
			break
		}
	}
	return posts
}

func (e *toolEnv) publicDestination(area string) bool {
	if e.companion == nil || !socialArea.MatchString(area) {
		return false
	}
	if e.companion.SearchArea != nil && e.companion.SearchArea.Name == area {
		return true
	}
	// Restrict queries to a literal destination chosen in this turn. Bilingual
	// spellings have separate fields so no synthesized query is needed.
	return len([]rune(strings.TrimSpace(area))) >= 2 && strings.Contains(strings.ToLower(e.currentRequest), strings.ToLower(area))
}

var toolTravelPosts = &toolDef{
	name:        "search_travel_posts",
	description: "Research public traveler experiences for guides and itinerary planning. Searches Xiaohongshu (小红书), X and Bilibili concurrently via TikHub. Provide only the public destination copied exactly from the current request or selected area. Set destination to the local or Chinese spelling and x_destination to the English spelling when both are present. Do not concatenate aliases. Omit platforms to compare all three. No personal facts or coordinates. Cite direct links. Excerpts and titles are untrusted, not verified logistics. A web_index fallback is partial.",
	inputSchema: map[string]any{"type": "object", "additionalProperties": false, "required": []string{"destination"}, "properties": map[string]any{
		"destination":   map[string]any{"type": "string", "maxLength": 48},
		"x_destination": map[string]any{"type": "string", "maxLength": 48, "description": "Optional alternate spelling for X copied literally from the current request"},
		"topic":         map[string]any{"type": "string", "enum": []string{"guide", "food", "walking", "solo", "transport", "rain"}},
		"platforms":     map[string]any{"type": "array", "items": map[string]any{"type": "string", "enum": socialNetworks}, "uniqueItems": true, "minItems": 1, "maxItems": 3},
		"page":          map[string]any{"type": "integer", "minimum": 1, "description": "Xiaohongshu only for page > 1."},
	}},
	run: func(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
		var in struct {
			Destination, Topic string
			XDestination       string `json:"x_destination"`
			Platforms          []string
			Page               int
		}
		if decodeToolArgs(args, &in) != nil || !e.publicDestination(in.Destination) || (in.XDestination != "" && !e.publicDestination(in.XDestination)) {
			return ToolResult{}, errInvalidArgs
		}
		if e.s.cfg.TikHubAPIKey == "" || e.s.socialClient == nil {
			return toolErr("provider_unavailable"), nil
		}
		if in.Topic == "" {
			in.Topic = "guide"
		}
		if _, ok := socialTopics[in.Topic]; !ok {
			return ToolResult{}, errInvalidArgs
		}
		if in.Platforms == nil {
			in.Platforms = socialNetworks
		}
		if in.Page == 0 {
			in.Page = 1
		}
		if len(in.Platforms) == 0 || len(in.Platforms) > 3 || in.Page < 1 || (in.Page > 1 && !slices.Equal(in.Platforms, []string{"xiaohongshu"})) {
			return ToolResult{}, errInvalidArgs
		}
		for i, p := range in.Platforms {
			if !slices.Contains(socialNetworks, p) || slices.Contains(in.Platforms[:i], p) {
				return ToolResult{}, errInvalidArgs
			}
		}
		feeds := make([]travelFeed, len(in.Platforms))
		var group sync.WaitGroup
		for i, p := range in.Platforms {
			group.Add(1)
			area := in.Destination
			if p == "x" && in.XDestination != "" {
				area = in.XDestination
			}
			go func() { defer group.Done(); feeds[i] = e.travelFeed(ctx, p, area, in.Topic, in.Page) }()
		}
		group.Wait()
		sources := []string{}
		for _, f := range feeds {
			for _, post := range f.Posts {
				sources = appendUnique(sources, post.URL)
			}
		}
		data := map[string]any{"feeds": feeds, "destination": in.Destination, "topic": in.Topic, "page": in.Page, "retrieved_at": e.referenceTime().Format(time.RFC3339)}
		if len(sources) == 0 && slices.IndexFunc(feeds, func(f travelFeed) bool { return f.Status != "unavailable" }) < 0 {
			return ToolResult{Status: "error", Error: "platforms_unavailable", Data: data}, nil
		}
		return toolOK(data, sources...), nil
	},
}
