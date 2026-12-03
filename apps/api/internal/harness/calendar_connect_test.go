package harness

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

func TestCalendarCoordinationConnectKeepsScopesOnlyForOriginalGoogleAccount(t *testing.T) {
	h := newTestHarness(t)
	h.auth("owner", "user", "owner@example.test")
	const path = "/v1/travel/calendar/coordination-connect"
	ctx := t.Context()
	body := map[string]bool{"write": true}
	if w := doJSON(t, h, "POST", path, "owner", body); w.Code != http.StatusForbidden {
		t.Fatal("a connection was requested before explicit account context consent")
	}
	if err := h.store.SaveProfile(ctx, Profile{UserID: "user", AIContextConsent: true}); err != nil {
		t.Fatal(err)
	}
	if err := h.store.ReplaceConnection(ctx, "user", 0, StoredTokens{
		GoogleSubject: "original-google", Scopes: []string{ScopeGmailReadonly},
	}); err != nil {
		t.Fatal(err)
	}
	h.google.exchange = func(string, string) (TokenSet, error) {
		return TokenSet{AccessToken: "fixture-access", RefreshToken: "fixture-refresh", Expiry: time.Now().Add(time.Hour),
			Scopes: []string{ScopeGmailReadonly, ScopeCalendarReadonly, ScopeCalendarEventsOwned}}, nil
	}
	start := func() string {
		w := doJSON(t, h, "POST", path, "owner", body)
		if w.Code != 200 {
			t.Fatalf("could not start explicit calendar authorization: %d", w.Code)
		}
		authorizer, err := url.Parse(decodeBody(t, w)["authorization_url"].(string))
		if err != nil {
			t.Fatal(err)
		}
		scopes := strings.Fields(authorizer.Query().Get("scope"))
		if !containsScope(scopes, ScopeGmailReadonly) || !containsScope(scopes, ScopeCalendarReadonly) ||
			!containsScope(scopes, ScopeCalendarEventsOwned) {
			t.Fatal("existing mail permission was discarded")
		}
		return authorizer.Query().Get("state")
	}
	finish := func(state string) {
		w := httptest.NewRecorder()
		h.engine.ServeHTTP(w, httptest.NewRequest("GET", "/v1/harness/google/callback?code=fixture&state="+url.QueryEscape(state), nil))
	}
	h.google.subject = "unrelated-google"
	finish(start())
	old, err := h.store.GetTokens(ctx, "user")
	if err != nil || old.GoogleSubject != "original-google" || containsScope(old.Scopes, ScopeCalendarEventsOwned) {
		t.Fatal("a different provider account inherited the stored scopes")
	}
	h.google.subject = "original-google"
	finish(start())
	upgraded, err := h.store.GetTokens(ctx, "user")
	if err != nil || upgraded.Generation != old.Generation+1 || !containsScope(upgraded.Scopes, ScopeCalendarEventsOwned) ||
		!containsScope(upgraded.Scopes, ScopeGmailReadonly) {
		t.Fatal("the verified original account did not retain its selected scopes")
	}
	stale := start()
	if _, err := h.store.Disconnect(ctx, "user"); err != nil {
		t.Fatal(err)
	}
	finish(stale)
	if _, err := h.store.GetTokens(ctx, "user"); !errors.Is(err, ErrNotFound) {
		t.Fatal("a callback resurrected a disconnected account")
	}
}

func TestCalendarCoordinationConnectReadDoesNotInheritUnselectedScopes(t *testing.T) {
	h := newTestHarness(t)
	h.auth("owner", "user", "owner@example.test")
	if err := h.store.SaveProfile(context.Background(), Profile{UserID: "user", AIContextConsent: true}); err != nil {
		t.Fatal(err)
	}
	w := doJSON(t, h, "POST", "/v1/travel/calendar/coordination-connect", "owner", map[string]bool{"write": false})
	if w.Code != 200 {
		t.Fatalf("could not start read consent: %d", w.Code)
	}
	authorizer, err := url.Parse(decodeBody(t, w)["authorization_url"].(string))
	if err != nil {
		t.Fatal(err)
	}
	scopes := strings.Fields(authorizer.Query().Get("scope"))
	if !containsScope(scopes, ScopeCalendarReadonly) || containsScope(scopes, ScopeGmailReadonly) ||
		containsScope(scopes, ScopeCalendarEventsOwned) {
		t.Fatal("calendar-only authorization requested additional scopes")
	}
}
