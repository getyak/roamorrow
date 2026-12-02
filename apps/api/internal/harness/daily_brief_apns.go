package harness

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"sync"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

var briefAppleID = regexp.MustCompile(`^[A-Z0-9]{10}$`)
var briefAppleTopic = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9.-]{0,127}$`)

type briefPushOutcome struct {
	state        string
	invalidToken bool
}

type briefAPNs struct {
	client         *http.Client
	developmentURL string
	productionURL  string
	topic          string
	providerToken  func() (string, error)
}

type briefAppleSigner struct {
	teamID, keyID string
	key           *ecdsa.PrivateKey
	mu            sync.Mutex
	token         string
	issuedAt      time.Time
}

func newBriefAPNs(cfg Config) *briefAPNs {
	if !briefAppleID.MatchString(cfg.DailyBriefAPNsTeam) || !briefAppleID.MatchString(cfg.DailyBriefAPNsKeyID) ||
		!briefAppleTopic.MatchString(cfg.DailyBriefAPNsTopic) {
		return nil
	}
	decoded, err := base64.StdEncoding.DecodeString(cfg.DailyBriefAPNsKey)
	if err != nil {
		return nil
	}
	if block, _ := pem.Decode(decoded); block != nil {
		decoded = block.Bytes
	}
	parsed, err := x509.ParsePKCS8PrivateKey(decoded)
	key, ok := parsed.(*ecdsa.PrivateKey)
	if err != nil || !ok || key.Curve.Params().Name != "P-256" {
		return nil
	}
	signer := &briefAppleSigner{teamID: cfg.DailyBriefAPNsTeam, keyID: cfg.DailyBriefAPNsKeyID, key: key}
	return &briefAPNs{
		client: noRedirectClient(10 * time.Second), topic: cfg.DailyBriefAPNsTopic, providerToken: signer.get,
		developmentURL: "https://api.sandbox.push.apple.com", productionURL: "https://api.push.apple.com",
	}
}

func (s *briefAppleSigner) get() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	if s.token != "" && now.Sub(s.issuedAt) < 45*time.Minute {
		return s.token, nil
	}
	header, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": s.keyID})
	claims, _ := json.Marshal(map[string]any{"iss": s.teamID, "iat": now.Unix()})
	encoding := base64.RawURLEncoding
	input := encoding.EncodeToString(header) + "." + encoding.EncodeToString(claims)
	digest := sha256.Sum256([]byte(input))
	r, sig, err := ecdsa.Sign(rand.Reader, s.key, digest[:])
	if err != nil {
		return "", err
	}
	raw := make([]byte, 64)
	r.FillBytes(raw[:32])
	sig.FillBytes(raw[32:])
	s.token = input + "." + encoding.EncodeToString(raw)
	s.issuedAt = now
	return s.token, nil
}

func (s *briefAPNs) send(ctx context.Context, delivery dailybrief.Delivery) briefPushOutcome {
	baseURL := s.productionURL
	if delivery.Environment == "development" {
		baseURL = s.developmentURL
	}
	payload, _ := json.Marshal(map[string]any{
		"aps": map[string]any{
			"alert": map[string]string{
				"title":   "Roamorrow",
				"loc-key": "dailyBrief.pushReady",
			},
			"sound": "default",
		},
		"type": "daily_travel_brief", "reportId": delivery.ReportID,
	})
	token, err := s.providerToken()
	if err != nil {
		return briefPushOutcome{state: dailybrief.DeliveryFailed}
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, baseURL+"/3/device/"+delivery.Token, bytes.NewReader(payload))
	if err != nil {
		return briefPushOutcome{state: dailybrief.DeliveryFailed}
	}
	request.Header.Set("authorization", "bearer "+token)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("apns-topic", s.topic)
	request.Header.Set("apns-push-type", "alert")
	request.Header.Set("apns-priority", "10")
	request.Header.Set("apns-id", delivery.ID)
	request.Header.Set("apns-collapse-id", delivery.ID)
	request.Header.Set("apns-expiration", strconv.FormatInt(delivery.ExpiresAt.Unix(), 10))
	response, err := s.client.Do(request)
	if err != nil {
		// The connection may have closed after Apple accepted the push.
		return briefPushOutcome{state: dailybrief.DeliveryUnknown}
	}
	defer response.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 1024))
	switch response.StatusCode {
	case http.StatusOK:
		return briefPushOutcome{state: dailybrief.DeliveryAccepted}
	case http.StatusGone:
		return briefPushOutcome{state: dailybrief.DeliveryFailed, invalidToken: true}
	case http.StatusTooManyRequests, http.StatusInternalServerError, http.StatusServiceUnavailable:
		return briefPushOutcome{state: dailybrief.DeliveryPending}
	default:
		return briefPushOutcome{state: dailybrief.DeliveryFailed}
	}
}
