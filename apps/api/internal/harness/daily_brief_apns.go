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
	// status keeps the APNs response code so a failed alert can be explained
	// afterwards instead of collapsing into "failed".
	status int
}

type briefAPNs struct {
	client         *http.Client
	developmentURL string
	productionURL  string
	topic          string
	providerToken  func() (string, error)
	sandboxToken   func() (string, error)
	providerReset  func()
	sandboxReset   func()
}

// resetFor drops a cached provider token so the next attempt signs afresh.
func (s *briefAPNs) resetFor(environment string) {
	if environment == "development" && s.sandboxReset != nil {
		s.sandboxReset()
		return
	}
	if s.providerReset != nil {
		s.providerReset()
	}
}

type briefAppleSigner struct {
	teamID, keyID string
	key           *ecdsa.PrivateKey
	mu            sync.Mutex
	token         string
	issuedAt      time.Time
}

func newAppleSigner(team, keyID, encoded string) *briefAppleSigner {
	if !briefAppleID.MatchString(team) || !briefAppleID.MatchString(keyID) {
		return nil
	}
	decoded, err := base64.StdEncoding.DecodeString(encoded)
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
	return &briefAppleSigner{teamID: team, keyID: keyID, key: key}
}

func newBriefAPNs(cfg Config) *briefAPNs {
	if !briefAppleTopic.MatchString(cfg.DailyBriefAPNsTopic) {
		return nil
	}
	signer := newAppleSigner(cfg.DailyBriefAPNsTeam, cfg.DailyBriefAPNsKeyID, cfg.DailyBriefAPNsKey)
	if signer == nil {
		return nil
	}
	// Older dual-environment credentials keep working. Never fall back when
	// an explicitly configured sandbox credential is malformed.
	var sandbox func() (string, error)
	var sandboxReset func()
	if cfg.DailyBriefAPNsSandboxKeyID != "" || cfg.DailyBriefAPNsSandboxKey != "" {
		dev := newAppleSigner(cfg.DailyBriefAPNsTeam, cfg.DailyBriefAPNsSandboxKeyID, cfg.DailyBriefAPNsSandboxKey)
		if dev == nil {
			return nil
		}
		sandbox = dev.get
		sandboxReset = dev.reset
	}
	return &briefAPNs{
		client: noRedirectClient(10 * time.Second), topic: cfg.DailyBriefAPNsTopic, providerToken: signer.get, sandboxToken: sandbox,
		providerReset: signer.reset, sandboxReset: sandboxReset,
		developmentURL: "https://api.sandbox.push.apple.com", productionURL: "https://api.push.apple.com",
	}
}

func (s *briefAppleSigner) reset() {
	s.mu.Lock()
	s.token, s.issuedAt = "", time.Time{}
	s.mu.Unlock()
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
	return s.sendPayload(ctx, delivery, payload)
}

func (s *briefAPNs) sendCheck(ctx context.Context, delivery dailybrief.Delivery) briefPushOutcome {
	payload, _ := json.Marshal(map[string]any{
		"aps":  map[string]any{"alert": map[string]string{"title": "Roamorrow", "loc-key": "companion.check.message"}, "sound": "default", "category": "sc.check"},
		"type": "companion_check", "messageId": delivery.ID, "conversationId": delivery.ConversationID, "checkId": delivery.CheckID,
	})
	return s.sendPayload(ctx, delivery, payload)
}

func (s *briefAPNs) sendPayload(ctx context.Context, delivery dailybrief.Delivery, payload []byte) briefPushOutcome {
	return s.sendTo(ctx, delivery.Token, delivery.Environment, "alert", s.topic, delivery.ID, delivery.ExpiresAt, payload)
}

// sendActivity drives a Live Activity. The provider token is the same, but
// Apple routes these on their own topic and push type, and the token belongs
// to the activity rather than to the device.
func (s *briefAPNs) sendActivity(ctx context.Context, delivery checkActivityDelivery) briefPushOutcome {
	return s.sendTo(ctx, delivery.Token, delivery.Environment, "liveactivity",
		s.topic+".push-type.liveactivity", delivery.ActivityID, delivery.ExpiresAt, delivery.Payload)
}

func (s *briefAPNs) sendTo(ctx context.Context, deviceToken, environment, pushType, topic, id string, expires time.Time, payload []byte) briefPushOutcome {
	delivery := dailybrief.Delivery{Token: deviceToken, Environment: environment, ID: id, ExpiresAt: expires}
	baseURL := s.productionURL
	provider := s.providerToken
	if delivery.Environment == "development" {
		baseURL = s.developmentURL
		if s.sandboxToken != nil {
			provider = s.sandboxToken
		}
	}
	token, err := provider()
	if err != nil {
		return briefPushOutcome{state: dailybrief.DeliveryFailed}
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, baseURL+"/3/device/"+delivery.Token, bytes.NewReader(payload))
	if err != nil {
		return briefPushOutcome{state: dailybrief.DeliveryFailed}
	}
	request.Header.Set("authorization", "bearer "+token)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("apns-topic", topic)
	request.Header.Set("apns-push-type", pushType)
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
	body, _ := io.ReadAll(io.LimitReader(response.Body, 1024))
	var failure struct {
		Reason string `json:"reason"`
	}
	_ = json.Unmarshal(body, &failure)
	outcome := briefPushOutcome{status: response.StatusCode}
	switch response.StatusCode {
	case http.StatusOK:
		outcome.state = dailybrief.DeliveryAccepted
	case http.StatusGone:
		outcome.state, outcome.invalidToken = dailybrief.DeliveryFailed, true
	case http.StatusBadRequest:
		// A token that belongs to another app or topic is as dead as an
		// unregistered one; keeping it would fail every future alert.
		outcome.state = dailybrief.DeliveryFailed
		switch failure.Reason {
		case "BadDeviceToken", "DeviceTokenNotForTopic", "Unregistered":
			outcome.invalidToken = true
		}
	case http.StatusForbidden:
		if failure.Reason == "ExpiredProviderToken" {
			// Nothing was delivered. Re-sign and let the queue retry.
			s.resetFor(delivery.Environment)
			outcome.state = dailybrief.DeliveryPending
		} else {
			outcome.state = dailybrief.DeliveryFailed
		}
	case http.StatusTooManyRequests, http.StatusInternalServerError, http.StatusServiceUnavailable:
		outcome.state = dailybrief.DeliveryPending
	default:
		outcome.state = dailybrief.DeliveryFailed
	}
	return outcome
}
