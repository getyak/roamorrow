package harness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
	"github.com/getyak/solo-compass/api/migrate"
)

const (
	dailyBriefFixtureToken = "daily-brief-fixture"
	dailyBriefOtherToken   = "daily-brief-other"
)

type dailyBriefPostgresFixture struct {
	t            *testing.T
	db           *sql.DB
	h            *testHarness
	owner, other string
	clock        time.Time
}

func newDailyBriefPostgresFixture(t *testing.T) *dailyBriefPostgresFixture {
	t.Helper()
	dsn := os.Getenv("DAILY_BRIEF_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires dedicated Daily Brief PostgreSQL")
	}
	parsed, err := url.Parse(dsn)
	if err != nil || parsed.Hostname() != "127.0.0.1" ||
		(parsed.Path != "/daily_brief_eval" && !strings.HasPrefix(parsed.Path, "/daily_brief_eval_")) {
		t.Fatal("dedicated loopback Daily Brief database required")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal("could not open dedicated database")
	}
	t.Cleanup(func() { _ = db.Close() })
	var database string
	if err := db.QueryRow("SELECT current_database()").Scan(&database); err != nil ||
		"/"+database != parsed.Path {
		t.Fatal("could not verify dedicated database identity")
	}
	if err := migrate.Run(db, "../../migrations/harness"); err != nil {
		t.Fatalf("migrate: %v", err)
	}
	owner := fmt.Sprintf("daily-brief-eval-api-%d", time.Now().UnixNano())
	other := owner + "-other"
	for _, id := range []string{owner, other} {
		t.Cleanup(func() {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			tx, err := db.BeginTx(ctx, nil)
			if err == nil {
				defer tx.Rollback()
				err = dailybrief.ClearOwner(ctx, tx, id, time.Now())
				if err == nil {
					_, err = tx.ExecContext(ctx, "DELETE FROM harness.daily_brief_privacy WHERE owner_id=$1", id)
				}
				if err == nil {
					err = tx.Commit()
				}
			}
			if err != nil {
				t.Error("could not clean test owner")
			}
		})
	}

	h := newTestHarness(t)
	h.auth(dailyBriefFixtureToken, owner, "fixture@example.test")
	h.auth(dailyBriefOtherToken, other, "other@example.test")
	fixture := &dailyBriefPostgresFixture{
		t: t, db: db, h: h, owner: owner, other: other,
		clock: time.Date(2026, 11, 29, 0, 59, 59, 0, time.UTC),
	}
	h.srv.now = func() time.Time { return fixture.clock }
	h.srv.cfg.DailyBriefEnabled = true
	h.srv.store = NewPostgresStore(db)
	h.srv.domainDB = db
	h.srv.initDailyBrief()
	h.srv.dailyBriefCafes = dailyBriefCafeFunc(func(context.Context, string) ([]dailyBriefCafe, error) {
		return nil, errDailyBriefOverpass
	})
	return fixture
}

func (f *dailyBriefPostgresFixture) request(method, suffix, token string, body any, status int) string {
	f.t.Helper()
	response := doJSON(f.t, f.h, method, dailyBriefPath+suffix, token, body)
	if response.Code != status {
		f.t.Fatalf("%s %s = %d, expected %d (%s)", method, suffix, response.Code, status, response.Body)
	}
	return response.Body.String()
}

func TestPostgresDailyBriefS01S04RunsFromAuthenticatedSchedule(t *testing.T) {
	f := newDailyBriefPostgresFixture(t)
	h, db, owner := f.h, f.db, f.owner
	var notifications int
	h.srv.dailyBrief.push = func(ctx context.Context, delivery dailybrief.Delivery) briefPushOutcome {
		report, err := h.srv.dailyBrief.store.GetReport(ctx, owner, delivery.ReportID)
		if err != nil || report.LocalDate != "2026-11-29" {
			t.Fatalf("notification admitted before the correct report was readable: %v", err)
		}
		notifications++
		return briefPushOutcome{state: dailybrief.DeliveryAccepted}
	}

	send := func(method, suffix string, body any, status int) string {
		t.Helper()
		return f.request(method, suffix, dailyBriefFixtureToken, body, status)
	}
	send(http.MethodPut, "/schedules/"+dailyBriefTestID, map[string]any{
		"expectedRevision": 0, "localTime": "09:00", "timeZone": "Asia/Shanghai",
		"destination": "Shanghai", "includeFootprints": false, "notify": true, "enabled": true,
	}, http.StatusOK)
	send(http.MethodPut, "/devices/0201b739-c562-4114-9eb8-6c0075d8e676", map[string]any{
		"token": strings.Repeat("12", 32), "environment": "development", "enabled": true,
	}, http.StatusNoContent)

	ctx := context.Background()
	if err := h.srv.dailyBrief.generate(ctx); err != nil {
		t.Fatal(err)
	}
	if got := send(http.MethodGet, "/reports", nil, http.StatusOK); got != `{"reports":[]}` {
		t.Fatalf("report ran early: %s", got)
	}
	f.clock = f.clock.Add(time.Second)
	for range 2 {
		if err := h.srv.dailyBrief.generate(ctx); err != nil {
			t.Fatal(err)
		}
		if err := h.srv.dailyBrief.deliver(ctx); err != nil {
			t.Fatal(err)
		}
	}
	var reports struct{ Reports []dailybrief.Report }
	reportJSON := send(http.MethodGet, "/reports", nil, http.StatusOK)
	if err := json.Unmarshal([]byte(reportJSON), &reports); err != nil || len(reports.Reports) != 1 || notifications != 1 {
		t.Fatalf("expected one report and delivery: reports=%d notifications=%d err=%v", len(reports.Reports), notifications, err)
	}
	report := reports.Reports[0]
	var content dailyBriefContent
	if err := json.Unmarshal(report.Content, &content); err != nil || len(content.Cafes) != 0 ||
		!strings.Contains(string(report.Content), "cafe_provider_unavailable") {
		t.Fatalf("provider outage was not reflected in the committed report: %v", err)
	}
	f.request(http.MethodGet, "/reports/"+report.ID, dailyBriefOtherToken, nil, http.StatusNotFound)
	send(http.MethodGet, "/reports/"+report.ID, nil, http.StatusOK)

	manualID := "23EDB67D-A5DA-4E51-8907-552C19DEE22C"
	manualInput := map[string]any{
		"requestId": manualID, "timeZone": "Asia/Shanghai", "destination": "Shanghai", "includeFootprints": false,
	}
	manual := send(http.MethodPost, "/reports", manualInput, http.StatusOK)
	manualInput["requestId"] = strings.ToLower(manualID)
	if replay := send(http.MethodPost, "/reports", manualInput, http.StatusOK); replay != manual {
		t.Fatal("manual request alias did not replay the existing report")
	}
	manualInput["destination"] = "Tokyo"
	send(http.MethodPost, "/reports", manualInput, http.StatusConflict)

	f.clock = f.clock.AddDate(0, 0, 1)
	temporaryError := errors.New("synthetic generation interruption")
	h.srv.dailyBrief.build = func(context.Context, string, string, string, string, bool) (json.RawMessage, error) {
		return nil, temporaryError
	}
	if err := h.srv.dailyBrief.generate(ctx); !errors.Is(err, temporaryError) {
		t.Fatalf("interrupted generation: %v", err)
	}
	if err := h.srv.dailyBrief.deliver(ctx); err != nil {
		t.Fatal(err)
	}
	var state string
	if err := db.QueryRow(`SELECT status FROM harness.daily_brief_occurrences
		WHERE owner_id=$1 AND schedule_id=$2 AND local_date='2026-11-30'`, owner, dailyBriefTestID).Scan(&state); err != nil ||
		notifications != 1 || state != "pending" {
		t.Fatalf("unfinished run should retry without notification: state=%q notifications=%d err=%v", state, notifications, err)
	}
}
