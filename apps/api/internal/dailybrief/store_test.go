package dailybrief

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/migrate"
	_ "github.com/lib/pq"
)

const testScheduleID = "34d26754-2c8f-43fd-b17c-52b61757b3d3"
const testDeviceID = "27317dac-b0c0-4caf-86cd-2d6f92cd393d"

var testContent = json.RawMessage(`{"status":"partial","suggestions":[]}`)

func TestPostgresDailyBriefS02TimeZoneChangeRecomputesOnlyFuture(t *testing.T) {
	store, owner, ctx := liveStore(t)
	now := parseTime(t, "2026-03-07T14:00:00Z")
	settings := Settings{LocalTime: "09:00", TimeZone: "America/New_York", Enabled: true}
	schedule, err := store.SaveSchedule(ctx, owner, testScheduleID, 0, settings, now)
	if err != nil || schedule.NextRunAt == nil || !schedule.NextRunAt.Equal(parseTime(t, "2026-03-08T13:00:00Z")) {
		t.Fatalf("persisted DST next time: %+v, %v", schedule, err)
	}
	settings.TimeZone = "Asia/Tokyo"
	schedule, err = store.SaveSchedule(ctx, owner, testScheduleID, 1, settings, now.Add(time.Hour))
	if err != nil || schedule.NextRunAt == nil || !schedule.NextRunAt.Equal(parseTime(t, "2026-03-08T00:00:00Z")) {
		t.Fatalf("changed zone next time: %+v, %v", schedule, err)
	}
	if early, err := store.ClaimDue(ctx, schedule.NextRunAt.Add(-time.Second), time.Minute); err != nil || early != nil {
		t.Fatalf("claim before changed-zone due time: %+v, %v", early, err)
	}
	claim, err := store.ClaimDue(ctx, *schedule.NextRunAt, time.Minute)
	if err != nil || claim == nil || claim.Revision != 2 || claim.TimeZone != settings.TimeZone || claim.LocalDate != "2026-03-08" {
		t.Fatalf("changed-zone claim: %+v, %v", claim, err)
	}
}

func TestPostgresDailyBriefLifecycle(t *testing.T) {
	store, owner, ctx := liveStore(t)
	createTime := parseTime(t, "2026-11-29T00:55:00Z")
	dueTime := parseTime(t, "2026-11-29T01:00:00Z")
	settings := Settings{LocalTime: "09:00", TimeZone: "Asia/Shanghai", Destination: "Shanghai", Enabled: true, Notify: true}

	schedule, err := store.SaveSchedule(ctx, owner, testScheduleID, 0, settings, createTime)
	if err != nil || schedule.Revision != 1 || schedule.NextRunAt == nil || !schedule.NextRunAt.Equal(dueTime) {
		t.Fatalf("schedule create: %+v, %v", schedule, err)
	}
	replay, err := store.SaveSchedule(ctx, owner, testScheduleID, 0, settings, createTime.Add(time.Minute))
	if err != nil || replay.Revision != schedule.Revision || !replay.NextRunAt.Equal(*schedule.NextRunAt) {
		t.Fatalf("schedule create replay: %+v, %v", replay, err)
	}
	changedReplay := settings
	changedReplay.Destination = "Tokyo"
	if _, err := store.SaveSchedule(ctx, owner, testScheduleID, 0, changedReplay, createTime); !errors.Is(err, ErrConflict) {
		t.Fatalf("changed replay accepted: %v", err)
	}
	if _, err := store.SaveSchedule(ctx, owner+"-foreign", testScheduleID, 1, settings, createTime); !errors.Is(err, ErrNotFound) {
		t.Fatalf("foreign update: %v", err)
	}
	if early, err := store.ClaimDue(ctx, dueTime.Add(-time.Second), time.Minute); err != nil || early != nil {
		t.Fatalf("claim before nine: %+v, %v", early, err)
	}
	if err := store.PutDevice(ctx, owner, testDeviceID, strings.Repeat("ab", 32), "development", true, createTime); err != nil {
		t.Fatal(err)
	}

	var claims []*Occurrence
	var wg sync.WaitGroup
	var mu sync.Mutex
	for range 2 {
		wg.Go(func() {
			claim, err := store.ClaimDue(ctx, dueTime, time.Minute)
			if err != nil {
				t.Error(err)
			}
			if claim != nil {
				mu.Lock()
				claims = append(claims, claim)
				mu.Unlock()
			}
		})
	}
	wg.Wait()
	if len(claims) != 1 || claims[0].LocalDate != "2026-11-29" {
		t.Fatalf("parallel claims: %+v", claims)
	}
	recovered, err := store.ClaimDue(ctx, dueTime.Add(time.Minute), time.Minute)
	if err != nil || recovered == nil || recovered.LocalDate != claims[0].LocalDate || recovered.ClaimToken == claims[0].ClaimToken {
		t.Fatalf("restart claim: %+v, %v", recovered, err)
	}
	if _, err := store.Complete(ctx, *claims[0], testContent, dueTime.Add(time.Minute)); !errors.Is(err, ErrStale) {
		t.Fatalf("old claim completed: %v", err)
	}
	report, err := store.Complete(ctx, *recovered, testContent, dueTime.Add(75*time.Second))
	if err != nil || report.ScheduleID != testScheduleID || report.LocalDate != "2026-11-29" {
		t.Fatalf("report completion: %+v, %v", report, err)
	}
	if got, err := store.GetReport(ctx, owner, report.ID); err != nil || got.ID != report.ID {
		t.Fatalf("read back report: %+v, %v", got, err)
	}
	if _, err := store.GetReport(ctx, owner+"-foreign", report.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("foreign report read: %v", err)
	}
	if third, err := store.ClaimDue(ctx, dueTime.Add(2*time.Minute), time.Minute); err != nil || third != nil {
		t.Fatalf("finished occurrence returned again: %+v, %v", third, err)
	}

	delivery, err := store.ClaimDelivery(ctx, dueTime.Add(2*time.Minute), time.Minute)
	if err != nil || delivery == nil || delivery.ReportID != report.ID {
		t.Fatalf("delivery claim: %+v, %v", delivery, err)
	}
	if active, err := store.DeliveryActive(ctx, *delivery, dueTime.Add(2*time.Minute)); err != nil || !active {
		t.Fatalf("delivery admission: %v, %v", active, err)
	}
	if next, err := store.ClaimDelivery(ctx, dueTime.Add(4*time.Minute), time.Minute); err != nil || next != nil {
		t.Fatalf("unknown delivery retried: %+v, %v", next, err)
	}
	var status string
	if err := store.DB.QueryRowContext(ctx, "SELECT status FROM harness.daily_brief_outbox WHERE id=$1", delivery.ID).Scan(&status); err != nil || status != DeliveryUnknown {
		t.Fatalf("expired dispatch state: %q, %v", status, err)
	}
	settings.LocalTime = "10:00"
	edited, err := store.SaveSchedule(ctx, owner, testScheduleID, 1, settings, dueTime.Add(5*time.Minute))
	want := parseTime(t, "2026-11-30T02:00:00Z")
	if err != nil || edited.NextRunAt == nil || !edited.NextRunAt.Equal(want) {
		t.Fatalf("edit should skip an already delivered day: %+v, %v", edited, err)
	}
}

func TestPostgresDailyBriefMissedRetryAndEdit(t *testing.T) {
	store, owner, ctx := liveStore(t)
	now := parseTime(t, "2026-11-28T00:55:00Z")
	settings := Settings{LocalTime: "09:00", TimeZone: "Asia/Shanghai", Enabled: true}
	if _, err := store.SaveSchedule(ctx, owner, testScheduleID, 0, settings, now); err != nil {
		t.Fatal(err)
	}
	now = parseTime(t, "2026-11-28T03:30:00Z")
	if claim, err := store.ClaimDue(ctx, now, time.Minute); err != nil || claim != nil {
		t.Fatalf("expired occurrence claimed: %+v, %v", claim, err)
	}
	var status string
	if err := store.DB.QueryRowContext(ctx, "SELECT status FROM harness.daily_brief_occurrences WHERE owner_id=$1 AND schedule_id=$2 AND local_date='2026-11-28'", owner, testScheduleID).Scan(&status); err != nil || status != "missed" {
		t.Fatalf("missed receipt: %q, %v", status, err)
	}
	now = parseTime(t, "2026-11-29T01:40:00Z")
	first, err := store.ClaimDue(ctx, now, time.Minute)
	if err != nil || first == nil || first.LocalDate != "2026-11-29" {
		t.Fatalf("catch-up claim: %+v, %v", first, err)
	}
	if err := store.Retry(ctx, *first, now, now.Add(30*time.Second)); err != nil {
		t.Fatal(err)
	}
	if claim, err := store.ClaimDue(ctx, now.Add(time.Second), time.Minute); err != nil || claim != nil {
		t.Fatalf("backoff ignored: %+v, %v", claim, err)
	}
	second, err := store.ClaimDue(ctx, now.Add(30*time.Second), time.Minute)
	if err != nil || second == nil || first.ClaimToken == second.ClaimToken {
		t.Fatalf("retry lease: %+v, %v", second, err)
	}
	settings.LocalTime = "10:00"
	edited, err := store.SaveSchedule(ctx, owner, testScheduleID, 1, settings, now.Add(time.Minute))
	if err != nil || edited.Revision != 2 || !edited.NextRunAt.Equal(parseTime(t, "2026-11-29T02:00:00Z")) {
		t.Fatalf("edit schedule: %+v, %v", edited, err)
	}
	if _, err := store.Complete(ctx, *second, testContent, now.Add(time.Minute)); !errors.Is(err, ErrStale) {
		t.Fatalf("old revision committed: %v", err)
	}
	if claim, err := store.ClaimDue(ctx, *edited.NextRunAt, time.Minute); err != nil || claim == nil || claim.Revision != 2 || claim.LocalDate != second.LocalDate {
		t.Fatalf("scheduled date was not released by edit: %+v, %v", claim, err)
	}
}

func TestPostgresDailyBriefFootprintDeletionFencesStaleWork(t *testing.T) {
	store, owner, ctx := liveStore(t)
	now := parseTime(t, "2026-11-29T00:55:00Z")
	due := parseTime(t, "2026-11-29T01:00:00Z")
	settings := Settings{LocalTime: "09:00", TimeZone: "Asia/Shanghai", IncludeFootprints: true, Enabled: true}
	if _, err := store.SaveSchedule(ctx, owner, testScheduleID, 0, settings, now); err != nil {
		t.Fatal(err)
	}
	epoch, err := store.FootprintEpoch(ctx, owner)
	if err != nil {
		t.Fatal(err)
	}
	oldReport, err := store.SaveManualReport(ctx, owner, testDeviceID, "2026-11-29", settings.TimeZone, "Shanghai", true, epoch, testContent, now)
	if err != nil {
		t.Fatal(err)
	}
	claim, err := store.ClaimDue(ctx, due, time.Minute)
	if err != nil || claim == nil || claim.FootprintEpoch != epoch {
		t.Fatalf("claim epoch: %+v, %v", claim, err)
	}
	tx, err := store.DB.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if err := ClearFootprintDerived(ctx, tx, owner, due); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if _, err := store.GetReport(ctx, owner, oldReport.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("private report retained: %v", err)
	}
	if _, err := store.Complete(ctx, *claim, testContent, due.Add(time.Second)); !errors.Is(err, ErrStale) {
		t.Fatalf("stale private schedule completed: %v", err)
	}
	if _, err := store.SaveManualReport(ctx, owner, testDeviceID, "2026-11-29", settings.TimeZone, "Shanghai", true, epoch, testContent, due); !errors.Is(err, ErrStale) {
		t.Fatalf("stale manual report wrote: %v", err)
	}
	schedules, err := store.ListSchedules(ctx, owner)
	if err != nil || len(schedules) != 1 || schedules[0].IncludeFootprints || !schedules[0].Enabled {
		t.Fatalf("cleared scope after deletion: %+v, %v", schedules, err)
	}
}

func TestPostgresDailyBriefScheduleLimitAndAccountClosure(t *testing.T) {
	store, owner, ctx := liveStore(t)
	now := parseTime(t, "2026-11-29T00:55:00Z")
	settings := Settings{LocalTime: "09:00", TimeZone: "Asia/Shanghai", Enabled: true}
	id := func(index int) string {
		return fmt.Sprintf("34d26754-2c8f-43fd-b17c-%012d", index)
	}
	for index := range activeScheduleLimit {
		if _, err := store.SaveSchedule(ctx, owner, id(index), 0, settings, now); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := store.SaveSchedule(ctx, owner, id(activeScheduleLimit), 0, settings, now); !errors.Is(err, ErrConflict) {
		t.Fatalf("extra active schedule admitted: %v", err)
	}
	paused := settings
	paused.Enabled = false
	if _, err := store.SaveSchedule(ctx, owner, id(activeScheduleLimit), 0, paused, now); err != nil {
		t.Fatal(err)
	}
	if _, err := store.SaveSchedule(ctx, owner, id(activeScheduleLimit), 1, settings, now); !errors.Is(err, ErrConflict) {
		t.Fatalf("enable exceeded active limit: %v", err)
	}
	if err := store.DeleteSchedule(ctx, owner, id(0), 1, now); err != nil {
		t.Fatal(err)
	}
	if err := store.DeleteSchedule(ctx, owner, id(0), 1, now); err != nil {
		t.Fatalf("delete replay: %v", err)
	}
	if _, err := store.SaveSchedule(ctx, owner, id(activeScheduleLimit), 1, settings, now); err != nil {
		t.Fatalf("free active slot not reclaimed: %v", err)
	}
	report, err := store.SaveManualReport(ctx, owner, testDeviceID, "2026-11-29", settings.TimeZone, "Shanghai", false, 0, testContent, now)
	if err != nil {
		t.Fatal(err)
	}
	tx, err := store.DB.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if err := ClearOwner(ctx, tx, owner, now); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if _, err := store.GetReport(ctx, owner, report.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("report remained after account closure: %v", err)
	}
	if _, err := store.SaveManualReport(ctx, owner, testDeviceID, "2026-11-29", settings.TimeZone, "Shanghai", false, 0, testContent, now); !errors.Is(err, ErrStale) {
		t.Fatalf("manual run recreated closed account report: %v", err)
	}
	if _, err := store.SaveSchedule(ctx, owner, id(0), 0, settings, now); !errors.Is(err, ErrStale) {
		t.Fatalf("closed account created a schedule: %v", err)
	}
}

func TestPostgresDailyBriefDeviceRebindAndPauseFencePush(t *testing.T) {
	store, owner, ctx := liveStore(t)
	other := owner + "-other"
	t.Cleanup(func() {
		if _, err := store.DB.Exec("DELETE FROM harness.daily_brief_devices WHERE owner_id=$1", other); err != nil {
			t.Error(err)
		}
	})
	now := parseTime(t, "2026-11-29T00:55:00Z")
	due := parseTime(t, "2026-11-29T01:00:00Z")
	settings := Settings{LocalTime: "09:00", TimeZone: "Asia/Shanghai", Enabled: true, Notify: true}
	token := strings.Repeat("ef", 32)
	if _, err := store.SaveSchedule(ctx, owner, testScheduleID, 0, settings, now); err != nil {
		t.Fatal(err)
	}
	if err := store.PutDevice(ctx, owner, testDeviceID, token, "production", true, now); err != nil {
		t.Fatal(err)
	}
	occurrence, err := store.ClaimDue(ctx, due, time.Minute)
	if err != nil || occurrence == nil {
		t.Fatalf("occurrence: %+v, %v", occurrence, err)
	}
	if _, err := store.Complete(ctx, *occurrence, testContent, due.Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	delivery, err := store.ClaimDelivery(ctx, due.Add(2*time.Second), time.Minute)
	if err != nil || delivery == nil {
		t.Fatalf("delivery: %+v, %v", delivery, err)
	}
	if err := store.PutDevice(ctx, other, testDeviceID, token, "production", true, due); err != nil {
		t.Fatal(err)
	}
	if active, err := store.DeliveryActive(ctx, *delivery, due.Add(3*time.Second)); err != nil || active {
		t.Fatalf("old account's pending push retained after rebind: %v, %v", active, err)
	}
	if err := store.DisableDeviceToken(ctx, *delivery, due); err != nil {
		t.Fatal(err)
	}
	var deviceOwner string
	err = store.DB.QueryRowContext(ctx, "SELECT owner_id FROM harness.daily_brief_devices WHERE id=$1", testDeviceID).Scan(&deviceOwner)
	if err != nil || deviceOwner != other {
		t.Fatalf("old receipt disabled a new account binding: %q, %v", deviceOwner, err)
	}
	settings.Enabled = false
	if _, err := store.SaveSchedule(ctx, owner, testScheduleID, 1, settings, due); err != nil {
		t.Fatal(err)
	}
	retryAt := due.Add(time.Minute)
	if err := store.FinishDelivery(ctx, *delivery, DeliveryPending, due.Add(3*time.Second), &retryAt); err != nil {
		t.Fatal(err)
	}
	var status string
	err = store.DB.QueryRowContext(ctx, "SELECT status FROM harness.daily_brief_outbox WHERE id=$1", delivery.ID).Scan(&status)
	if err != nil || status != DeliverySkipped {
		t.Fatalf("stale retry not skipped: %q, %v", status, err)
	}
}

func liveStore(t *testing.T) (Store, string, context.Context) {
	t.Helper()
	dsn := os.Getenv("DAILY_BRIEF_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("requires an isolated daily_brief_eval PostgreSQL database")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	t.Cleanup(cancel)
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal("invalid daily brief test database configuration")
	}
	t.Cleanup(func() { _ = db.Close() })
	db.SetMaxOpenConns(6)
	var name string
	if err := db.QueryRowContext(ctx, "SELECT current_database()").Scan(&name); err != nil || (name != "daily_brief_eval" && !strings.HasPrefix(name, "daily_brief_eval_")) {
		t.Fatal("daily brief tests require a dedicated daily_brief_eval database")
	}
	if err := migrate.Run(db, "../../migrations/harness"); err != nil {
		t.Fatal(err)
	}
	owner := fmt.Sprintf("daily-brief-eval-%d", time.Now().UnixNano())
	t.Cleanup(func() {
		cleanup, finish := context.WithTimeout(context.Background(), 5*time.Second)
		defer finish()
		for _, table := range []string{"daily_brief_outbox", "daily_brief_reports", "daily_brief_occurrences", "daily_brief_schedules", "daily_brief_devices", "daily_brief_privacy"} {
			if _, err := db.ExecContext(cleanup, "DELETE FROM harness."+table+" WHERE owner_id=$1", owner); err != nil {
				t.Error("could not remove daily brief fixture", err)
			}
		}
	})
	return Store{DB: db}, owner, ctx
}
