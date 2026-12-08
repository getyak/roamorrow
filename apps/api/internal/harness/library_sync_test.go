package harness

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
	"golang.org/x/crypto/bcrypt"
)

func TestLibrarySyncLive(t *testing.T) {
	dsn := os.Getenv("FOOTPRINTS_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("disposable Harness PostgreSQL required")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	router := gin.New()
	server := NewServer(Config{FirstPartyAuth: true}, NewPostgresStore(db), db)
	now := time.Now().UTC().Truncate(time.Second)
	server.now = func() time.Time { return now }
	server.Register(router)

	request := func(method, path, bearer string, payload any, status int) []byte {
		t.Helper()
		body, err := json.Marshal(payload)
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequest(method, path, bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		w := httptest.NewRecorder()
		router.ServeHTTP(w, req)
		if w.Code != status {
			t.Fatalf("%s %s returned %d, want %d", method, path, w.Code, status)
		}
		return w.Body.Bytes()
	}
	account := func() (string, string) {
		t.Helper()
		id := testAccountUUID()
		email := id + "@example.test"
		hash, err := bcrypt.GenerateFromPassword([]byte("library fixture password"), bcrypt.DefaultCost)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec(`INSERT INTO harness.accounts (id, email, email_verified_at, password_hash)
			VALUES ($1,$2,$3,$4)`, id, email, now, string(hash)); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			cleanup, err := sql.Open("postgres", dsn)
			if err == nil {
				defer cleanup.Close()
				_, err = cleanup.Exec("DELETE FROM harness.accounts WHERE id=$1", id)
			}
			if err != nil {
				t.Error(err)
			}
		})
		raw := request(http.MethodPost, "/auth/v1/token?grant_type=password", "",
			gin.H{"email": email, "password": "library fixture password"}, http.StatusOK)
		var tokens accountTokens
		if err := json.Unmarshal(raw, &tokens); err != nil || tokens.Access == "" {
			t.Fatal("could not authenticate test account")
		}
		return id, tokens.Access
	}
	accountID, bearer := account()
	_, unrelated := account()
	const path = "/v1/library/sync"
	write := func(token string, status int, mutations ...gin.H) []libraryAcknowledgement {
		t.Helper()
		raw := request(http.MethodPost, path, token, gin.H{"mutations": mutations}, status)
		if status != http.StatusOK {
			return nil
		}
		var envelope struct {
			Acknowledgements []libraryAcknowledgement `json:"acknowledgements"`
		}
		if err := json.Unmarshal(raw, &envelope); err != nil || len(envelope.Acknowledgements) != len(mutations) {
			t.Fatal("each saved mutation needs a canonical acknowledgement")
		}
		return envelope.Acknowledgements
	}
	type delta struct {
		Records []struct {
			Kind   string          `json:"kind"`
			Record json.RawMessage `json:"record"`
		} `json:"records"`
		Cursor int64 `json:"next_cursor"`
	}
	read := func(token, path string) delta {
		t.Helper()
		raw := request(http.MethodGet, path, token, nil, http.StatusOK)
		var result delta
		if err := json.Unmarshal(raw, &result); err != nil {
			t.Fatal(err)
		}
		return result
	}

	favorite := gin.H{"mutation_id": testAccountUUID(), "modified_at": now.Add(-time.Minute),
		"kind": "favorite", "record": gin.H{"experience_id": "test-place", "favorited_at": now.Add(-time.Minute)}}
	itinerary := gin.H{"mutation_id": testAccountUUID(), "modified_at": now, "kind": "itinerary", "record": gin.H{
		"id": "test-itinerary", "title": "Test itinerary", "city_code": "cmi", "start_date": "2026-12-04",
		"end_date": "2026-12-04", "experience_ids": []string{"test-place"}, "created_at": now,
	}}
	request(http.MethodGet, path, "", nil, http.StatusUnauthorized)
	write(bearer, http.StatusOK, favorite, itinerary)
	initial := read(bearer, path)
	if len(initial.Records) != 2 || initial.Cursor == 0 || len(read(unrelated, path).Records) != 0 {
		t.Fatal("initial library must only be visible to its owner")
	}
	write(bearer, http.StatusOK, favorite, itinerary)
	replay := read(bearer, path)
	if len(replay.Records) != 2 || initial.Cursor != replay.Cursor {
		t.Fatal("an identical retry must not allocate another visible change")
	}
	favorite["record"] = gin.H{"experience_id": "changed", "favorited_at": nil}
	write(bearer, http.StatusConflict, favorite)
	tombstone := gin.H{"mutation_id": testAccountUUID(), "modified_at": now, "kind": "favorite",
		"record": gin.H{"experience_id": "test-place", "favorited_at": nil}}
	stale := gin.H{"mutation_id": testAccountUUID(), "modified_at": now.Add(-time.Minute), "kind": "favorite",
		"record": gin.H{"experience_id": "test-place", "favorited_at": now.Add(-time.Minute)}}
	write(bearer, http.StatusOK, tombstone)
	final := read(bearer, path)
	if final.Cursor <= replay.Cursor || len(final.Records) != 2 || final.Records[1].Kind != "favorite" {
		t.Fatal("expected the newest favorite as the last committed change")
	}
	var favoriteState libraryFavorite
	if err := json.Unmarshal(final.Records[1].Record, &favoriteState); err != nil ||
		favoriteState.ExperienceID != "test-place" || favoriteState.FavoritedAt != nil {
		t.Fatal("stale offline writes must not resurrect a removed favorite")
	}
	for range 2 {
		ack := write(bearer, http.StatusOK, stale)[0]
		if !ack.Superseded || ack.Current.Cursor != final.Cursor {
			t.Fatal("an offline edit and its retry must reconcile to the previously pulled winner")
		}
		if err := json.Unmarshal(ack.Current.Value, &favoriteState); err != nil || favoriteState.FavoritedAt != nil {
			t.Fatal("a stale write acknowledgement must contain the canonical tombstone")
		}
	}

	tombstone["mutation_id"] = testAccountUUID()
	tombstone["record"] = gin.H{"experience_id": "another"}
	write(unrelated, http.StatusBadRequest, tombstone)
	tombstone["record"] = gin.H{"experience_id": "another", "owner_id": accountID}
	write(unrelated, http.StatusBadRequest, tombstone)
	if len(read(unrelated, path).Records) != 0 {
		t.Fatal("an invalid owner field must leave the library unchanged")
	}
}
