package harness

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode"
)

const (
	dailyBriefOSMSource          = "OpenStreetMap contributors"
	dailyBriefOSMAttribution     = "https://www.openstreetmap.org/copyright"
	dailyBriefOverpassLimit      = 96 << 10
	dailyBriefCafeCandidateLimit = 3
)

var (
	errDailyBriefAreaAmbiguous = errors.New("more than one administrative area matched the destination")
	errDailyBriefAreaNotFound  = errors.New("destination did not match an administrative area")
	errDailyBriefOverpass      = errors.New("public cafe search unavailable")
)

type dailyBriefOverpass struct {
	endpoint string
	client   *http.Client
}

type dailyBriefCafeFallback struct {
	primary      dailyBriefCafeProvider
	fallback     dailyBriefCafeProvider
	destinations map[string]string
}

func newDailyBriefCafeSource(primaryURL, fallbackURL, fallbackDestinations string) dailyBriefCafeProvider {
	primary := newDailyBriefCafeProvider(primaryURL)
	fallback := newDailyBriefCafeProvider(fallbackURL)
	if primary == nil || fallback == nil || primaryURL == fallbackURL {
		return primary
	}
	destinations := make(map[string]string)
	for _, city := range strings.Split(fallbackDestinations, ",") {
		city = strings.TrimSpace(city)
		if !validDailyBriefPublicDestination(city) {
			return primary
		}
		destinations[strings.ToLower(city)] = city
	}
	return &dailyBriefCafeFallback{primary: primary, fallback: fallback, destinations: destinations}
}

func (p *dailyBriefCafeFallback) FindDailyBriefCafes(ctx context.Context, destination string) ([]dailyBriefCafe, error) {
	cafes, err := p.primary.FindDailyBriefCafes(ctx, destination)
	city, covered := p.destinations[strings.ToLower(destination)]
	if !covered || !errors.Is(err, errDailyBriefOverpass) || ctx.Err() != nil {
		return cafes, err
	}
	regional, fallbackErr := p.fallback.FindDailyBriefCafes(ctx, city)
	if fallbackErr == nil && len(regional) > 0 {
		return regional, nil
	}
	return cafes, err
}

// This address comes from deployment configuration. The product does not send
// any daily-brief workload to a public Overpass instance by default.
func newDailyBriefCafeProvider(endpoint string) dailyBriefCafeProvider {
	u, err := url.Parse(strings.TrimSpace(endpoint))
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return nil
	}
	return &dailyBriefOverpass{endpoint: u.String(), client: noRedirectClient(8 * time.Second)}
}

type dailyBriefOverpassElement struct {
	Type string            `json:"type"`
	ID   int64             `json:"id"`
	Tags map[string]string `json:"tags"`
}

func (p *dailyBriefOverpass) FindDailyBriefCafes(ctx context.Context, destination string) ([]dailyBriefCafe, error) {
	if !validDailyBriefPublicDestination(destination) {
		return nil, errDailyBriefAreaNotFound
	}
	quoted := strconv.Quote(destination)
	query := `[out:json][timeout:5][maxsize:33554432];
(
  area["boundary"="administrative"]["name"=` + quoted + `];
  area["boundary"="administrative"]["name:en"=` + quoted + `];
  area["boundary"="administrative"]["name:zh"=` + quoted + `];
)->.destination;
.destination out ids 2;
nwr["amenity"="cafe"]["name"](area.destination);
out tags qt 8;`
	form := url.Values{"data": {query}}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, p.endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, errDailyBriefOverpass
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "Roamorrow-DailyBrief/1.0 (https://roamorrow.com)")
	res, err := p.client.Do(req)
	if err != nil {
		return nil, errDailyBriefOverpass
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return nil, errDailyBriefOverpass
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, dailyBriefOverpassLimit+1))
	if err != nil || len(data) > dailyBriefOverpassLimit {
		return nil, errDailyBriefOverpass
	}
	var decoded struct {
		Remark   string                      `json:"remark"`
		Elements []dailyBriefOverpassElement `json:"elements"`
	}
	if json.Unmarshal(data, &decoded) != nil || decoded.Remark != "" || decoded.Elements == nil {
		return nil, errDailyBriefOverpass
	}
	return dailyBriefOverpassCafes(decoded.Elements)
}

func validDailyBriefPublicDestination(destination string) bool {
	if destination == "" || len([]rune(destination)) > 100 {
		return false
	}
	hasLetter := false
	for _, part := range destination {
		if unicode.IsLetter(part) {
			hasLetter = true
			continue
		}
		if !unicode.IsNumber(part) && !unicode.IsMark(part) && !strings.ContainsRune(" -–'’.,·()", part) {
			return false
		}
	}
	return hasLetter
}

func dailyBriefOverpassCafes(elements []dailyBriefOverpassElement) ([]dailyBriefCafe, error) {
	boundaries := make(map[int64]bool, 2)
	for _, element := range elements {
		if element.Type == "area" && element.ID > 0 {
			boundaries[element.ID] = true
		}
	}
	switch len(boundaries) {
	case 0:
		return nil, errDailyBriefAreaNotFound
	case 1:
	default:
		return nil, errDailyBriefAreaAmbiguous
	}
	candidates := make([]dailyBriefCafe, 0, dailyBriefCafeCandidateLimit)
	seen := make(map[string]bool, dailyBriefCafeCandidateLimit)
	for _, element := range elements {
		if element.ID <= 0 || element.Tags["amenity"] != "cafe" {
			continue
		}
		switch element.Type {
		case "node", "way", "relation":
		default:
			continue
		}
		name := cleanDailyBriefText(element.Tags["name"], 120)
		osmID := strconv.FormatInt(element.ID, 10)
		id := "osm:" + element.Type + ":" + osmID
		if name == "" || seen[id] {
			continue
		}
		seen[id] = true
		address := element.Tags["addr:full"]
		if strings.TrimSpace(address) == "" {
			address = element.Tags["addr:housenumber"] + " " + element.Tags["addr:street"]
		}
		candidates = append(candidates, dailyBriefCafe{
			ID: id, Name: name, Address: cleanDailyBriefText(address, 160),
			MapsURL: "https://www.openstreetmap.org/" + element.Type + "/" + osmID,
			Source:  dailyBriefOSMSource, AttributionURL: dailyBriefOSMAttribution,
		})
		if len(candidates) == dailyBriefCafeCandidateLimit {
			break
		}
	}
	return candidates, nil
}
