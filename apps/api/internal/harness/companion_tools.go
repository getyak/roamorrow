package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"
)

const (
	companionSearchMinRadius     = 100
	companionSearchMaxRadius     = 5000
	companionSearchDefaultRadius = 1000
	companionSearchResultLimit   = 60
	companionOverpassLimit       = 256 << 10
	companionWebResultsLimit     = 6
	companionWebSnippetLimit     = 400
	companionRouteLimit          = 20
	companionEventWindow         = 90 * 24 * time.Hour
)

var (
	errCompanionSearchUnavailable = errors.New("companion: place search unavailable")
	errCompanionWebUnavailable    = errors.New("companion: web search unavailable")
)

// companionPlaceCategoryFilters maps a supported category to the fixed
// Overpass tag filters it stands for. The model never contributes raw query
// syntax, only one of these names.
var companionPlaceCategoryFilters = map[string][]string{
	"attraction":  {`["tourism"~"^(attraction|viewpoint)$"]`},
	"bank":        {`["amenity"="bank"]`},
	"bar":         {`["amenity"~"^(bar|pub|nightclub)$"]`},
	"cafe":        {`["amenity"="cafe"]`},
	"clinic":      {`["amenity"~"^(clinic|doctors|hospital)$"]`},
	"food":        {`["amenity"~"^(restaurant|fast_food|cafe|bar|pub|ice_cream|bakery)$"]`},
	"hotel":       {`["tourism"~"^(hotel|hostel|guest_house)$"]`},
	"laundry":     {`["shop"="laundry"]`},
	"museum":      {`["tourism"~"^(museum|gallery)$"]`},
	"park":        {`["leisure"~"^(park|garden|nature_reserve)$"]`},
	"pharmacy":    {`["amenity"="pharmacy"]`},
	"post":        {`["amenity"="post_office"]`},
	"restaurant":  {`["amenity"~"^(restaurant|fast_food)$"]`},
	"shop":        {`["shop"]`},
	"supermarket": {`["shop"~"^(supermarket|convenience|greengrocer)$"]`},
	"toilets":     {`["amenity"="toilets"]`},
	"transit":     {`["public_transport"~"^(station|stop_position)$"]`, `["railway"~"^(station|subway_entrance|halt)$"]`, `["highway"="bus_stop"]`},
	"viewpoint":   {`["tourism"="viewpoint"]`},
}

// companionPlaceCategoryEnum lists the supported categories for the schema.
func companionPlaceCategoryEnum() []string {
	names := make([]string, 0, len(companionPlaceCategoryFilters))
	for name := range companionPlaceCategoryFilters {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}

// companionDefaultPlaceCategories is the broad set used when the model does
// not name a category.
func companionDefaultPlaceCategories() []string {
	return []string{"food", "cafe", "restaurant", "shop", "supermarket", "attraction", "museum", "park", "transit", "pharmacy"}
}

// companionCityKitTopic is one practical city topic the city kit covers.
type companionCityKitTopic struct {
	Name     string
	Keywords []string
}

var companionCityKitTopics = []companionCityKitTopic{
	{Name: "transport", Keywords: []string{"transport", "subway", "metro", "bus", "train", "taxi", "uber", "grab", "交通", "地铁", "公交", "打车", "出行"}},
	{Name: "payment", Keywords: []string{"payment", "cash", "credit card", "visa", "mastercard", "alipay", "wechat pay", "支付", "现金", "刷卡", "支付宝", "微信支付"}},
	{Name: "connectivity", Keywords: []string{"wifi", "wi-fi", "sim card", "esim", "roaming", "internet", "network", "网络", "流量", "上网", "无线"}},
	{Name: "safety", Keywords: []string{"safety", "safe", "scam", "pickpocket", "security", "安全", "诈骗", "治安", "偷窃"}},
	{Name: "tipping", Keywords: []string{"tip", "tipping", "gratuity", "小费", "打赏"}},
}

// companionCityKitTopicNames lists the supported city kit topics.
func companionCityKitTopicNames() []string {
	names := make([]string, 0, len(companionCityKitTopics))
	for _, topic := range companionCityKitTopics {
		names = append(names, topic.Name)
	}
	return names
}

// companionOverpassElement is one Overpass result element.
type companionOverpassElement struct {
	Type   string  `json:"type"`
	ID     int64   `json:"id"`
	Lat    float64 `json:"lat"`
	Lon    float64 `json:"lon"`
	Center struct {
		Lat float64 `json:"lat"`
		Lon float64 `json:"lon"`
	} `json:"center"`
	Tags map[string]string `json:"tags"`
}

// companionPlace is one searched place in the tool result.
type companionSearchPlace struct {
	ID             string            `json:"id"`
	Name           string            `json:"name"`
	Category       string            `json:"category"`
	Latitude       float64           `json:"latitude"`
	Longitude      float64           `json:"longitude"`
	DistanceMeters float64           `json:"distance_meters"`
	Address        string            `json:"address,omitempty"`
	MapsURL        string            `json:"maps_url"`
	Tags           map[string]string `json:"tags,omitempty"`
}

// validCompanionOverpassEndpoint accepts only a plain https endpoint.
func validCompanionOverpassEndpoint(endpoint string) bool {
	u, err := url.Parse(strings.TrimSpace(endpoint))
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil ||
		u.RawQuery != "" || u.Fragment != "" {
		return false
	}
	return true
}

// validCompanionPlaceQuery keeps the free-text fragment printable and short.
func validCompanionPlaceQuery(query string) bool {
	if query == "" || len([]rune(query)) > 80 {
		return false
	}
	for _, r := range query {
		switch {
		case unicode.IsLetter(r), unicode.IsNumber(r):
		case r == ' ', r == '-', r == '\'', r == '.', r == ',', r == '&', r == '/':
		default:
			return false
		}
	}
	return true
}

// validCompanionWebQuery keeps a web query printable and bounded.
func validCompanionWebQuery(query string) bool {
	if len([]rune(query)) < 2 || len([]rune(query)) > 200 {
		return false
	}
	for _, r := range query {
		if unicode.IsControl(r) {
			return false
		}
	}
	return true
}

// companionOverpassQuery renders the fixed Overpass query for the chosen
// categories around one bound origin. No model text reaches the query.
func companionOverpassQuery(filters []string, radius int, latitude, longitude float64) string {
	around := fmt.Sprintf("(around:%d,%.6f,%.6f)", radius, latitude, longitude)
	var b strings.Builder
	b.WriteString("[out:json][timeout:12][maxsize:33554432];\n")
	if len(filters) == 1 {
		// A selective tag can use the provider index directly.
		fmt.Fprintf(&b, "nwr%s[\"name\"]%s->.hits;\n", filters[0], around)
	} else {
		// Broad questions previously triggered a separate spatial scan per
		// category. Restrict the candidate set once, then filter in memory.
		fmt.Fprintf(&b, "nwr[\"name\"]%s->.nearby;\n(\n", around)
		for _, filter := range filters {
			fmt.Fprintf(&b, "  nwr.nearby%s;\n", filter)
		}
		b.WriteString(")->.hits;\n")
	}
	b.WriteString(".hits out tags center qt ")
	b.WriteString(strconv.Itoa(companionSearchResultLimit))
	b.WriteString(";\n")
	return b.String()
}

// companionOverpassFetch runs one Overpass query. A 200 response that carries
// an HTML error page instead of JSON is never treated as data.
func (s *Server) companionOverpassFetch(ctx context.Context, client *http.Client, endpoint, query string) ([]companionOverpassElement, error) {
	form := url.Values{"data": {query}}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, errCompanionSearchUnavailable
	}
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Accept", "application/json")
	request.Header.Set("User-Agent", "Roamorrow-Companion/1.0 (https://roamorrow.com)")
	response, err := client.Do(request)
	if err != nil {
		return nil, errCompanionSearchUnavailable
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, errCompanionSearchUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, companionOverpassLimit+1))
	if err != nil || len(data) > companionOverpassLimit {
		return nil, errCompanionSearchUnavailable
	}
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		// A proxy or instance error page. Never parse it as data.
		return nil, errCompanionSearchUnavailable
	}
	var decoded struct {
		Remark   string                     `json:"remark"`
		Elements []companionOverpassElement `json:"elements"`
	}
	if json.Unmarshal(trimmed, &decoded) != nil || decoded.Remark != "" || decoded.Elements == nil {
		return nil, errCompanionSearchUnavailable
	}
	return decoded.Elements, nil
}

// A city allowlist is not permission to forward arbitrary device locations.
// A separate rectangular coverage area is opt-in, in GeoJSON bbox order.
func (s *Server) companionFallback(area *companionArea, latitude, longitude float64) string {
	if area != nil && strings.TrimSpace(area.Name) != "" {
		for _, city := range strings.Split(s.cfg.DailyBriefOverpassFallbackDestinations, ",") {
			if strings.EqualFold(strings.TrimSpace(city), strings.TrimSpace(area.Name)) {
				return strings.TrimSpace(s.cfg.DailyBriefOverpassFallbackURL)
			}
		}
	}
	parts := strings.Split(s.cfg.CompanionOverpassBounds, ",")
	if len(parts) != 4 {
		return ""
	}
	var box [4]float64
	for i, part := range parts {
		value, err := strconv.ParseFloat(strings.TrimSpace(part), 64)
		if err != nil {
			return ""
		}
		box[i] = value
	}
	west, south, east, north := box[0], box[1], box[2], box[3]
	if validCompanionCoordinate(south, west) && validCompanionCoordinate(north, east) &&
		west < east && south < north && west <= longitude && longitude <= east && south <= latitude && latitude <= north {
		return strings.TrimSpace(s.cfg.CompanionOverpassRegionURL)
	}
	return ""
}

// companionPlaceTags keeps only the tags that help a traveler decide.
func companionPlaceTags(tags map[string]string) map[string]string {
	keep := []string{"opening_hours", "cuisine", "wheelchair", "internet_access", "outdoor_seating", "takeaway"}
	out := map[string]string{}
	for _, key := range keep {
		if value, ok := tags[key]; ok && strings.TrimSpace(value) != "" {
			out[key] = value
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// companionFilterMatches reports whether an element satisfies one fixed
// Overpass tag filter such as ["amenity"="cafe"].
func companionFilterMatches(filter string, tags map[string]string) bool {
	open := strings.Index(filter, "[")
	closing := strings.LastIndex(filter, "]")
	if open < 0 || closing <= open {
		return false
	}
	body := filter[open+1 : closing]
	parts := strings.SplitN(body, "=", 2)
	if len(parts) == 1 {
		// A key-only filter such as ["shop"] matches any value of that key.
		key := strings.Trim(strings.TrimSpace(parts[0]), `"`)
		_, ok := tags[key]
		return ok
	}
	key := strings.Trim(strings.TrimSpace(parts[0]), `"`)
	value := strings.Trim(strings.TrimSpace(parts[1]), `"`)
	actual, ok := tags[key]
	if !ok {
		return false
	}
	if strings.HasPrefix(value, "~") {
		pattern := strings.Trim(value, "~")
		pattern = strings.TrimPrefix(pattern, "^")
		pattern = strings.TrimSuffix(pattern, "$")
		for _, option := range strings.Split(pattern, "|") {
			if actual == option {
				return true
			}
		}
		return false
	}
	return actual == value
}

// toolSearchPlaces is the registry entry for search_places.
var toolSearchPlaces = &toolDef{
	name:        "search_places",
	description: "Find venues around the bound origin. This cannot resolve a position to a city or address. Use it when the traveler asks what is nearby, for a category of venue, or for a specific named place. The search centre is the authorized device position when the traveler allowed it for this turn, otherwise the area the traveler selected. The model never supplies coordinates.",
	inputSchema: map[string]any{
		"type": "object",
		"properties": map[string]any{
			"query": map[string]any{
				"type":        "string",
				"description": "Only for a specific venue name. For general food or drinks omit query and choose categories.",
				"maxLength":   80,
			},
			"categories": map[string]any{
				"type":        "array",
				"description": "Optional venue categories to look for. Omit to search the common categories.",
				"minItems":    1,
				"items":       map[string]any{"type": "string", "enum": companionPlaceCategoryEnum()},
			},
			"radius_meters": map[string]any{
				"type":        "integer",
				"description": "Search radius in meters, 100 to 5000.",
				"minimum":     companionSearchMinRadius,
				"maximum":     companionSearchMaxRadius,
			},
		},
		"additionalProperties": false,
	},
	run: func(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
		var input struct {
			Query        *string   `json:"query"`
			Categories   *[]string `json:"categories"`
			RadiusMeters *int      `json:"radius_meters"`
		}
		if err := decodeToolArgs(args, &input); err != nil {
			return ToolResult{}, err
		}
		radius := companionSearchDefaultRadius
		if input.RadiusMeters != nil {
			if *input.RadiusMeters < companionSearchMinRadius || *input.RadiusMeters > companionSearchMaxRadius {
				return ToolResult{}, errInvalidArgs
			}
			radius = *input.RadiusMeters
		}
		categories := companionDefaultPlaceCategories()
		if input.Categories != nil {
			categories = make([]string, 0, len(*input.Categories))
			seen := map[string]bool{}
			for _, name := range *input.Categories {
				name = strings.ToLower(strings.TrimSpace(name))
				if _, ok := companionPlaceCategoryFilters[name]; !ok {
					return ToolResult{}, errInvalidArgs
				}
				if seen[name] {
					continue
				}
				seen[name] = true
				categories = append(categories, name)
			}
			if len(categories) == 0 {
				return ToolResult{}, errInvalidArgs
			}
		}
		query := ""
		if input.Query != nil {
			query = strings.TrimSpace(*input.Query)
			if !validCompanionPlaceQuery(query) {
				return ToolResult{}, errInvalidArgs
			}
		}
		// The origin is bound by the host. The model never chooses it.
		originSource := ""
		originName := ""
		var latitude, longitude float64
		var area *companionArea
		if fix := e.companionLocation(); fix != nil {
			if expires := e.companion.OriginExpiresAt; expires != nil && !expires.After(e.referenceTime()) {
				return toolErr("expired_location"), nil
			}
			originSource = "authorized_location"
			latitude, longitude = fix.Latitude, fix.Longitude
		} else if selected := e.companionSearchArea(); selected != nil {
			originSource = "selected_area"
			originName = selected.Name
			latitude, longitude = selected.Latitude, selected.Longitude
			area = selected
		} else {
			return toolErr("no_origin"), nil
		}
		if !validCompanionCoordinate(latitude, longitude) {
			return toolErr("no_origin"), nil
		}
		filters := make([]string, 0, len(categories))
		for _, name := range categories {
			filters = append(filters, companionPlaceCategoryFilters[name]...)
		}
		primary := strings.TrimSpace(e.s.cfg.DailyBriefOverpassURL)
		if !validCompanionOverpassEndpoint(primary) {
			return toolErr("search_unavailable"), nil
		}
		// Leave room for transport latency in addition to the 12s query budget.
		client := noRedirectClient(20 * time.Second)
		overpassQuery := companionOverpassQuery(filters, radius, latitude, longitude)
		elements, err := e.s.companionOverpassFetch(ctx, client, primary, overpassQuery)
		provider := "primary"
		if err != nil {
			fallback := e.s.companionFallback(area, latitude, longitude)
			if ctx.Err() != nil || !validCompanionOverpassEndpoint(fallback) || fallback == primary {
				return toolErr("search_unavailable"), nil
			}
			elements, err = e.s.companionOverpassFetch(ctx, client, fallback, overpassQuery)
			if err != nil {
				return toolErr("search_unavailable"), nil
			}
			provider = "fallback"
		}
		exhausted := len(elements) >= companionSearchResultLimit
		places := make([]companionSearchPlace, 0, len(elements))
		seen := map[string]bool{}
		for _, element := range elements {
			if element.Type != "node" && element.Type != "way" && element.Type != "relation" {
				continue
			}
			name := strings.TrimSpace(element.Tags["name"])
			if name == "" || len([]rune(name)) > 160 {
				continue
			}
			id := "osm:" + element.Type + ":" + strconv.FormatInt(element.ID, 10)
			if seen[id] {
				continue
			}
			seen[id] = true
			lat, lon := element.Lat, element.Lon
			if element.Type != "node" {
				lat, lon = element.Center.Lat, element.Center.Lon
			}
			if !validCompanionCoordinate(lat, lon) || (lat == 0 && lon == 0) {
				continue
			}
			place := companionSearchPlace{
				ID:             id,
				Name:           name,
				Latitude:       lat,
				Longitude:      lon,
				DistanceMeters: footprintDistanceMeters([2]float64{longitude, latitude}, [2]float64{lon, lat}),
				MapsURL:        "https://www.openstreetmap.org/" + element.Type + "/" + strconv.FormatInt(element.ID, 10),
				Tags:           companionPlaceTags(element.Tags),
			}
			address := strings.TrimSpace(element.Tags["addr:full"])
			if address == "" {
				address = strings.TrimSpace(element.Tags["addr:housenumber"] + " " + element.Tags["addr:street"])
			}
			place.Address = address
			for _, category := range categories {
				for _, filter := range companionPlaceCategoryFilters[category] {
					if companionFilterMatches(filter, element.Tags) {
						place.Category = category
						break
					}
				}
				if place.Category != "" {
					break
				}
			}
			places = append(places, place)
		}
		if query != "" {
			needle := strings.ToLower(query)
			filtered := make([]companionSearchPlace, 0, len(places))
			for _, place := range places {
				if strings.Contains(strings.ToLower(place.Name), needle) {
					filtered = append(filtered, place)
				}
			}
			places = filtered
		}
		// Nearest first: the device card and the model both read the list from
		// the top, and a shortened model view keeps the closest places.
		sort.SliceStable(places, func(i, j int) bool {
			return places[i].DistanceMeters < places[j].DistanceMeters
		})
		data := map[string]any{
			"origin_source":    originSource,
			"origin_name":      originName,
			"radius_meters":    radius,
			"search_exhausted": exhausted,
			"query":            query,
			"categories":       categories,
			"places":           places,
			"provider":         provider,
			"attribution":      dailyBriefOSMSource,
			"attribution_url":  dailyBriefOSMAttribution,
		}
		if query != "" && len(places) == 0 {
			data["note"] = "no place name in this radius matched the query"
		} else if len(places) == 0 {
			data["note"] = "This provider returned no venues in this radius. Other sources may have coverage."
		}
		return toolOK(data, "openstreetmap"), nil
	},
}

// Companion usage is independent of the standalone public search endpoint.
func (e *toolEnv) companionWebSearch(ctx context.Context, query string, domains ...string) ([]webSearchResult, error) {
	s := e.s
	if s.cfg.TavilyAPIKey == "" || s.accountAuth == nil {
		return nil, errCompanionWebUnavailable
	}
	if err := e.recordResearchAttempt(ctx, "tavily"); err != nil {
		return nil, errCompanionWebUnavailable
	}
	payload := map[string]any{"query": query, "topic": "general",
		"max_results": companionWebResultsLimit, "search_depth": "advanced"}
	if len(domains) > 0 {
		payload["include_domains"] = domains
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return nil, errCompanionWebUnavailable
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, tavilySearchURL, bytes.NewReader(raw))
	if err != nil {
		return nil, errCompanionWebUnavailable
	}
	request.Header.Set("Authorization", "Bearer "+s.cfg.TavilyAPIKey)
	request.Header.Set("Content-Type", "application/json")
	client := *s.webSearchClient
	client.Timeout = 0 // The Companion run owns cancellation. The standalone search still uses its own timeout.
	response, err := client.Do(request)
	if err != nil {
		return nil, errCompanionWebUnavailable
	}
	defer response.Body.Close()
	var output struct {
		Results []webSearchResult `json:"results"`
	}
	const replyLimit = 512 << 10
	data, err := io.ReadAll(io.LimitReader(response.Body, replyLimit+1))
	if response.StatusCode != http.StatusOK || err != nil || len(data) > replyLimit ||
		json.Unmarshal(data, &output) != nil || output.Results == nil {
		return nil, errCompanionWebUnavailable
	}
	return normalizeWebResults(output.Results), nil
}

// companionWebResult renders one search hit for the model.
func companionWebResult(result webSearchResult) map[string]any {
	return map[string]any{
		"title":   result.Title,
		"url":     result.URL,
		"summary": boundSearchText(result.Content, companionWebSnippetLimit),
	}
}

// toolWebSearch is the registry entry for web_search.
var toolWebSearch = &toolDef{
	name:        "web_search",
	description: "Search the public web for facts that are not in the traveler's own records: opening hours, prices, rules, transport news or a venue page. Use it when the answer depends on outside information the other tools cannot supply. It returns titles, links and short excerpts; cite the link you rely on.",
	inputSchema: map[string]any{
		"type":                 "object",
		"required":             []string{"query"},
		"properties":           map[string]any{"query": map[string]any{"type": "string", "minLength": 2, "maxLength": 200}},
		"additionalProperties": false,
	},
	run: func(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
		var input struct {
			Query string `json:"query"`
		}
		if err := decodeToolArgs(args, &input); err != nil {
			return ToolResult{}, err
		}
		query := strings.TrimSpace(input.Query)
		if !validCompanionWebQuery(query) {
			return ToolResult{}, errInvalidArgs
		}
		results, err := e.companionWebSearch(ctx, query)
		if err != nil {
			return toolErr("provider_unavailable"), nil
		}
		sources := []string{}
		items := make([]map[string]any, 0, len(results))
		for _, result := range results {
			items = append(items, companionWebResult(result))
			sources = append(sources, result.URL)
		}
		return toolOK(map[string]any{
			"query":   query,
			"results": items,
			"partial": len(items) >= companionWebResultsLimit,
		}, sources...), nil
	},
}

// toolGetCityKit is the registry entry for get_city_kit.
var toolGetCityKit = &toolDef{
	name:        "get_city_kit",
	description: "Collect the practical facts a traveler needs in one city: transport, payment, connectivity, safety and tipping. Use it when the traveler asks how to get around a city, how to pay, whether there is wifi or what to be careful about. Every statement comes with a source link; a topic that cannot be verified is reported as not verifiable.",
	inputSchema: map[string]any{
		"type":     "object",
		"required": []string{"city"},
		"properties": map[string]any{
			"city": map[string]any{"type": "string", "minLength": 1, "maxLength": 120},
			"topics": map[string]any{
				"type":        "array",
				"description": "Optional subset of the topics to cover. Omit to cover all of them.",
				"items":       map[string]any{"type": "string", "enum": companionCityKitTopicNames()},
			},
		},
		"additionalProperties": false,
	},
	run: func(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
		var input struct {
			City   string    `json:"city"`
			Topics *[]string `json:"topics"`
		}
		if err := decodeToolArgs(args, &input); err != nil {
			return ToolResult{}, err
		}
		city := strings.TrimSpace(input.City)
		if city == "" || len([]rune(city)) > 120 {
			return ToolResult{}, errInvalidArgs
		}
		wanted := companionCityKitTopicNames()
		if input.Topics != nil {
			wanted = make([]string, 0, len(*input.Topics))
			for _, name := range *input.Topics {
				name = strings.ToLower(strings.TrimSpace(name))
				known := false
				for _, topic := range companionCityKitTopics {
					if topic.Name == name {
						known = true
						break
					}
				}
				if !known {
					return ToolResult{}, errInvalidArgs
				}
				wanted = append(wanted, name)
			}
			if len(wanted) == 0 {
				return ToolResult{}, errInvalidArgs
			}
		}
		query := city + " 旅行 交通 支付 网络 安全 小费 travel guide transport payment"
		results, err := e.companionWebSearch(ctx, query)
		if err != nil {
			return toolErr("provider_unavailable"), nil
		}
		evidence := map[string][]map[string]any{}
		for _, result := range results {
			haystack := strings.ToLower(result.Title + " " + result.Content)
			for _, topic := range companionCityKitTopics {
				if len(evidence[topic.Name]) >= 2 {
					continue
				}
				for _, keyword := range topic.Keywords {
					if strings.Contains(haystack, keyword) {
						evidence[topic.Name] = append(evidence[topic.Name], companionWebResult(result))
						break
					}
				}
			}
		}
		topics := make([]map[string]any, 0, len(wanted))
		verified := 0
		for _, name := range wanted {
			found := evidence[name]
			if found == nil {
				found = []map[string]any{}
			}
			status := "not_verifiable"
			if len(found) > 0 {
				status = "verified"
				verified++
			}
			topics = append(topics, map[string]any{"topic": name, "status": status, "evidence": found})
		}
		data := map[string]any{
			"city":    city,
			"topics":  topics,
			"partial": verified < len(wanted),
		}
		if verified == 0 {
			data["note"] = "no web evidence was found for this city; do not state these facts"
		}
		return toolOK(data, "web_search"), nil
	},
}

// toolFindLocalEvents is the registry entry for find_local_events.
var toolFindLocalEvents = &toolDef{
	name:        "find_local_events",
	description: "Find events, exhibitions, festivals or markets in a city for a date range. Use it when the traveler asks what is on, what to do this weekend or whether an event happens during a trip. Every entry comes with a source link; when nothing can be verified the result says so.",
	inputSchema: map[string]any{
		"type":     "object",
		"required": []string{"city"},
		"properties": map[string]any{
			"city": map[string]any{"type": "string", "minLength": 1, "maxLength": 120},
			"from": map[string]any{"type": "string", "description": "First day of the range, YYYY-MM-DD.", "maxLength": 10},
			"to":   map[string]any{"type": "string", "description": "Last day of the range, YYYY-MM-DD.", "maxLength": 10},
		},
		"additionalProperties": false,
	},
	run: func(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
		var input struct {
			City string  `json:"city"`
			From *string `json:"from"`
			To   *string `json:"to"`
		}
		if err := decodeToolArgs(args, &input); err != nil {
			return ToolResult{}, err
		}
		city := strings.TrimSpace(input.City)
		if city == "" || len([]rune(city)) > 120 {
			return ToolResult{}, errInvalidArgs
		}
		const layout = "2006-01-02"
		reference := e.referenceTime().UTC()
		from := reference
		to := reference.AddDate(0, 0, 14)
		if input.From != nil {
			parsed, err := time.Parse(layout, strings.TrimSpace(*input.From))
			if err != nil {
				return ToolResult{}, errInvalidArgs
			}
			from = parsed
		}
		if input.To != nil {
			parsed, err := time.Parse(layout, strings.TrimSpace(*input.To))
			if err != nil {
				return ToolResult{}, errInvalidArgs
			}
			to = parsed
		}
		if !to.After(from) {
			return ToolResult{}, errInvalidArgs
		}
		if to.Sub(from) > companionEventWindow {
			return ToolResult{}, errInvalidArgs
		}
		fromText := from.Format(layout)
		toText := to.Format(layout)
		query := fmt.Sprintf("%s 活动 events %s %s festival exhibition concert", city, fromText, toText)
		results, err := e.companionWebSearch(ctx, query)
		if err != nil {
			return toolErr("provider_unavailable"), nil
		}
		if len(results) < 3 {
			// One narrower attempt; a single thin search must not end the answer.
			extra, extraErr := e.companionWebSearch(ctx, fmt.Sprintf("%s what's on %s %s 展览 演出", city, fromText, toText))
			if extraErr == nil {
				results = append(results, extra...)
			}
		}
		events := make([]map[string]any, 0, len(results))
		for _, result := range results {
			events = append(events, companionWebResult(result))
		}
		status := "verified"
		if len(events) == 0 {
			status = "not_verifiable"
		}
		data := map[string]any{
			"city":    city,
			"from":    fromText,
			"to":      toText,
			"events":  events,
			"status":  status,
			"partial": len(events) >= companionWebResultsLimit,
		}
		if len(events) == 0 {
			data["note"] = "no web evidence was found for this city and date range"
		}
		return toolOK(data, "web_search"), nil
	},
}

// companionReminderNoteLimit bounds the optional detail of a follow-up.
const companionReminderNoteLimit = 2000

// companionReminderResult renders one stored follow-up for the model.
func companionReminderResult(reminder companionReminder) map[string]any {
	due := ""
	if reminder.DueAt != nil {
		due = reminder.DueAt.Format(time.RFC3339)
	}
	return map[string]any{
		"id":                 reminder.ID,
		"title":              reminder.Title,
		"note":               reminder.Note,
		"due_at":             due,
		"status":             reminder.Status,
		"created_at":         reminder.CreatedAt.Format(time.RFC3339),
		"notificationStatus": "stored",
	}
}

// companionParseDueAt parses an optional RFC3339 due time.
func companionParseDueAt(value *string) (*time.Time, error) {
	if value == nil {
		return nil, nil
	}
	trimmed := strings.TrimSpace(*value)
	if trimmed == "" {
		return nil, nil
	}
	parsed, err := time.Parse(time.RFC3339, trimmed)
	if err != nil {
		return nil, errInvalidArgs
	}
	utc := parsed.UTC()
	return &utc, nil
}

// toolManageFollowUp is the registry entry for manage_follow_up.
var toolManageFollowUp = &toolDef{
	name:        "manage_follow_up",
	description: "Store a reminder or a todo for the traveler. Use it when the traveler asks to be reminded, to remember something, to reschedule a reminder or to cancel one. The server only stores it and never pushes a notification, so say that it is stored and that the device shows it.",
	inputSchema: map[string]any{
		"type":     "object",
		"required": []string{"action"},
		"properties": map[string]any{
			"action": map[string]any{"type": "string", "enum": []string{"create", "update", "complete", "cancel"}},
			"id":     map[string]any{"type": "string", "description": "Existing reminder id. Required for update, complete and cancel.", "maxLength": companionDataMaxID},
			"title":  map[string]any{"type": "string", "description": "Short reminder title.", "maxLength": companionDataMaxTitle},
			"note":   map[string]any{"type": "string", "description": "Optional detail.", "maxLength": companionReminderNoteLimit},
			"dueAt":  map[string]any{"type": "string", "description": "Optional due time, RFC3339.", "maxLength": 40},
		},
		"additionalProperties": false,
	},
	run: func(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
		var input struct {
			Action string  `json:"action"`
			ID     *string `json:"id"`
			Title  *string `json:"title"`
			Note   *string `json:"note"`
			DueAt  *string `json:"dueAt"`
		}
		if err := decodeToolArgs(args, &input); err != nil {
			return ToolResult{}, err
		}
		action := strings.ToLower(strings.TrimSpace(input.Action))
		switch action {
		case "create", "update", "complete", "cancel":
		default:
			return ToolResult{}, errInvalidArgs
		}
		store, ok := e.s.companionDataStore()
		if !ok {
			return toolErr("store_unavailable"), nil
		}
		owner := e.ident.ID
		now := e.s.now().UTC()
		// A pending deletion request closes the write path: a follow-up
		// must not come back after the account asked for its removal.
		if err := companionWriteAllowed(ctx, store.db, owner); err != nil {
			if errors.Is(err, errCompanionAccountDeleting) {
				return toolErr("account_deleting"), nil
			}
			return toolErr("store_unavailable"), nil
		}
		switch action {
		case "create":
			title := ""
			if input.Title != nil {
				title = strings.TrimSpace(*input.Title)
			}
			if title == "" || !validCompanionText(title, companionDataMaxTitle) {
				return ToolResult{}, errInvalidArgs
			}
			note := ""
			if input.Note != nil {
				note = strings.TrimSpace(*input.Note)
				if !validCompanionText(note, companionReminderNoteLimit) {
					return ToolResult{}, errInvalidArgs
				}
			}
			due, err := companionParseDueAt(input.DueAt)
			if err != nil {
				return ToolResult{}, err
			}
			// A create never takes the identifier from the model: an invented
			// id must never replace a follow-up the traveler already has. A
			// model id is only used when it really names a stored follow-up,
			// so a repeated create stays an idempotent update.
			if input.ID != nil {
				existingID := strings.TrimSpace(*input.ID)
				if existingID != "" {
					if !validCompanionRecordID(existingID) {
						return ToolResult{}, errInvalidArgs
					}
					existing, readErr := e.s.readCompanionReminder(ctx, store, owner, existingID)
					switch {
					case readErr == nil:
						existing.Title = title
						if input.Note != nil {
							existing.Note = note
						}
						if input.DueAt != nil {
							existing.DueAt = due
						}
						if err := e.s.writeCompanionReminder(ctx, store, owner, existing, now); err != nil {
							return toolErr("store_unavailable"), nil
						}
						return toolOK(companionReminderResult(existing), "companion_reminder"), nil
					case errors.Is(readErr, ErrNotFound):
						// The id names no stored follow-up: a new one is
						// created under a server generated id.
					default:
						return toolErr("store_unavailable"), nil
					}
				}
			}
			id, err := newCompanionRecordID()
			if err != nil {
				return toolErr("store_unavailable"), nil
			}
			reminder := companionReminder{ID: id, Title: title, Note: note, DueAt: due, Status: "open", CreatedAt: now}
			if err := e.s.createCompanionReminder(ctx, store, owner, reminder, now); err != nil {
				return toolErr("store_unavailable"), nil
			}
			return toolOK(companionReminderResult(reminder), "companion_reminder"), nil
		case "update":
			id := ""
			if input.ID != nil {
				id = strings.TrimSpace(*input.ID)
			}
			if !validCompanionRecordID(id) {
				return ToolResult{}, errInvalidArgs
			}
			reminder, err := e.s.readCompanionReminder(ctx, store, owner, id)
			if errors.Is(err, ErrNotFound) {
				return toolErr("not_found"), nil
			}
			if err != nil {
				return toolErr("store_unavailable"), nil
			}
			if input.Title != nil {
				title := strings.TrimSpace(*input.Title)
				if title == "" || !validCompanionText(title, companionDataMaxTitle) {
					return ToolResult{}, errInvalidArgs
				}
				reminder.Title = title
			}
			if input.Note != nil {
				note := strings.TrimSpace(*input.Note)
				if !validCompanionText(note, companionReminderNoteLimit) {
					return ToolResult{}, errInvalidArgs
				}
				reminder.Note = note
			}
			if input.DueAt != nil {
				due, err := companionParseDueAt(input.DueAt)
				if err != nil {
					return ToolResult{}, err
				}
				reminder.DueAt = due
			}
			if err := e.s.writeCompanionReminder(ctx, store, owner, reminder, now); err != nil {
				return toolErr("store_unavailable"), nil
			}
			return toolOK(companionReminderResult(reminder), "companion_reminder"), nil
		default:
			id := ""
			if input.ID != nil {
				id = strings.TrimSpace(*input.ID)
			}
			if !validCompanionRecordID(id) {
				return ToolResult{}, errInvalidArgs
			}
			status := "completed"
			if action == "cancel" {
				status = "cancelled"
			}
			if err := e.s.updateCompanionReminderStatus(ctx, store, owner, id, status, now); err != nil {
				if errors.Is(err, ErrNotFound) {
					return toolErr("not_found"), nil
				}
				return toolErr("store_unavailable"), nil
			}
			reminder, err := e.s.readCompanionReminder(ctx, store, owner, id)
			if err != nil {
				return toolErr("store_unavailable"), nil
			}
			return toolOK(companionReminderResult(reminder), "companion_reminder"), nil
		}
	},
}

// toolGetRecentRoutes is the registry entry for get_recent_routes.
var toolGetRecentRoutes = &toolDef{
	name:        "get_recent_routes",
	description: "Read structured routes saved to the account only. This does not read device GPS samples or visits. Continue with next_offset for older trips. An empty result says nothing about device recording.",
	inputSchema: map[string]any{
		"type": "object",
		"properties": map[string]any{
			"offset": map[string]any{"type": "integer", "minimum": 0},
			"limit":  map[string]any{"type": "integer", "description": "How many routes to return, 1 to 20.", "minimum": 1, "maximum": companionRouteLimit},
			"since":  map[string]any{"type": "string", "description": "Only routes started at or after this RFC3339 instant.", "maxLength": 40},
		},
		"additionalProperties": false,
	},
	run: func(ctx context.Context, e *toolEnv, args json.RawMessage) (ToolResult, error) {
		var input struct {
			Offset int     `json:"offset"`
			Limit  *int    `json:"limit"`
			Since  *string `json:"since"`
		}
		if err := decodeToolArgs(args, &input); err != nil {
			return ToolResult{}, err
		}
		if input.Offset < 0 {
			return ToolResult{}, errInvalidArgs
		}
		limit := 5
		if input.Limit != nil {
			if *input.Limit < 1 || *input.Limit > companionRouteLimit {
				return ToolResult{}, errInvalidArgs
			}
			limit = *input.Limit
		}
		var since *time.Time
		if input.Since != nil {
			parsed, err := time.Parse(time.RFC3339, strings.TrimSpace(*input.Since))
			if err != nil {
				return ToolResult{}, errInvalidArgs
			}
			utc := parsed.UTC()
			since = &utc
		}
		store, ok := e.s.companionDataStore()
		if !ok {
			return toolErr("store_unavailable"), nil
		}
		routes, err := e.s.readCompanionRoutes(ctx, store, e.ident.ID, limit+1, since, input.Offset)
		if err != nil {
			return toolErr("store_unavailable"), nil
		}
		more := len(routes) > limit
		if more {
			routes = routes[:limit]
		}
		items := make([]map[string]any, 0, len(routes))
		for _, route := range routes {
			legs := make([]map[string]any, 0, len(route.Legs))
			for _, leg := range route.Legs {
				legs = append(legs, map[string]any{
					"from":       leg.From,
					"to":         leg.To,
					"distance_m": leg.DistanceM,
					"duration_s": leg.DurationS,
					"mode":       leg.Mode,
				})
			}
			item := map[string]any{
				"id":         route.ID,
				"title":      route.Title,
				"started_at": route.StartedAt.Format(time.RFC3339),
				"mode":       route.Mode,
				"distance_m": route.DistanceM,
				"duration_s": route.DurationS,
				"legs":       legs,
			}
			if route.EndedAt != nil {
				item["ended_at"] = route.EndedAt.Format(time.RFC3339)
			}
			if route.Origin != nil {
				item["origin"] = map[string]any{
					"name": route.Origin.Name,
				}
			}
			if route.Destination != nil {
				item["destination"] = map[string]any{
					"name": route.Destination.Name,
				}
			}
			if route.Summary != "" {
				item["summary"] = route.Summary
			}
			items = append(items, item)
		}
		page := map[string]any{"routes": items, "count": len(items), "partial": more}
		if !e.s.routesEnabledFor(e.ident.ID) {
			// Nothing here can be checked against the road as it is now. Say so
			// in the result itself, so a model that is never offered
			// check_travel_time cannot present a saved duration as how long
			// the trip takes today.
			page["durationsVerified"] = false
			page["note"] = "distance_m and duration_s are the values recorded when each route was saved; no route provider is available for this account, so they say nothing about how long the trip takes now"
		}
		if more {
			page["next_offset"] = input.Offset + len(items)
		}
		return toolOK(page, "companion_routes"), nil
	},
}

// companionRecallRecord is one recalled record with its reference label.
