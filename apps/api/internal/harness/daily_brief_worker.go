package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

type dailyBriefWorker struct {
	endpoint, token string
	client          *http.Client
}

func privateAgentWorkerOrigin(origin, token string) string {
	u, err := url.Parse(origin)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" ||
		(u.Path != "" && u.Path != "/") || len(token) < 32 {
		return ""
	}
	hostname := u.Hostname()
	if u.Scheme != "https" && (u.Scheme != "http" ||
		(hostname != "agent-worker" && hostname != "127.0.0.1" && hostname != "::1")) {
		return ""
	}
	return strings.TrimRight(origin, "/")
}

func newDailyBriefWorker(origin, token string) dailyBriefSuggestionRanker {
	origin = privateAgentWorkerOrigin(origin, token)
	if origin == "" {
		return nil
	}
	return &dailyBriefWorker{
		endpoint: origin + "/v1/brief-suggestions",
		token:    token, client: noRedirectClient(28 * time.Second),
	}
}

func (w *dailyBriefWorker) RankDailyBrief(ctx context.Context, input dailyBriefRankingInput) (string, error) {
	if len(input.Cafes) == 0 {
		return "", nil
	}
	body, err := json.Marshal(struct {
		LocalDate         string           `json:"localDate"`
		TimeZone          string           `json:"timeZone"`
		Destination       string           `json:"destination"`
		FootprintCoverage string           `json:"footprintCoverage"`
		VisitCount        int              `json:"visitCount"`
		Cafes             []dailyBriefCafe `json:"cafes"`
	}{input.LocalDate, input.TimeZone, input.Destination, input.FootprintCoverage, input.VisitCount, input.Cafes})
	if err != nil {
		return "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, w.endpoint, bytes.NewReader(body))
	if err != nil {
		return "", errors.New("daily brief worker request unavailable")
	}
	req.Header.Set("Authorization", "Bearer "+w.token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := w.client.Do(req)
	if err != nil {
		return "", errors.New("daily brief worker unavailable")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", errors.New("daily brief worker unavailable")
	}
	var result struct {
		CafeID string `json:"cafeId"`
	}
	decoder := json.NewDecoder(io.LimitReader(resp.Body, 2048))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&result); err != nil || decoder.Decode(new(any)) != io.EOF {
		return "", errors.New("invalid daily brief worker result")
	}
	return result.CafeID, nil
}
