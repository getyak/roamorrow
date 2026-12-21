package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/getyak/solo-compass/api/internal/dailybrief"
)

// seedCheckDelivery writes one message a wake-up already delivered into this
// conversation, as the server itself would have written it.
func seedCheckDelivery(t *testing.T, f *dailyBriefPostgresFixture, s *Server, checkID, conversation string, at time.Time, seq int, text string) {
	t.Helper()
	id := checkMessageID(900 + seq)
	sealed, err := s.crypto.Seal(companionMessageAAD(f.owner, conversation, id, "text"), []byte(text))
	if err != nil {
		t.Fatal(err)
	}
	if _, err = f.db.Exec(`INSERT INTO harness.companion_messages(owner_id,conversation_id,id,role,text_enc,created_at)
		VALUES($1,$2,$3,'assistant',$4,$5)`, f.owner, conversation, id, sealed, at); err != nil {
		t.Fatal(err)
	}
	if _, err = f.db.Exec(`INSERT INTO harness.companion_check_results(owner_id,check_id,id,revision,occurred_at,outcome,seen,local_reminder,context_enc,trace_enc,runtime,push_reason)
		VALUES($1,$2,$3,$4,$5,'chat',FALSE,FALSE,NULL,NULL,$6,'')`, f.owner, checkID, id, 900+seq, at, s.cfg.CompanionRuntime); err != nil {
		t.Fatal(err)
	}
}

// A grant the traveler withdraws while the wake-up is deciding has to stop the
// read itself. Refusing only the delivery would still have read on their
// behalf, and the provider call would already have happened.
func TestAGrantWithdrawnDuringTheWakeUpStopsTheRead(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	s.cfg.GoogleRoutesAPIKey = "fixture"
	s.cfg.GoogleRoutesAccount = f.owner
	calls := 0
	payload := `{"routes":[{"legs":[{"distanceMeters":2400,"duration":"1800s"}]}]}`
	s.socialClient.Transport = travelRoundTrip(func(*http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(payload))}, nil
	})

	r.Goal = "在 Kyoto 赶船：从 Hotel 到 Pier 之前提醒我动身"
	r.Mode = "interval"
	r.Minutes = 30
	r.At = nil
	r.Routes = true
	r.TravelTime = true
	var v checkState
	f.check("PUT", "", r, 200, &v)

	events := []string{
		toolEvent("call-read", "list_schedules", `{}`),
		toolEvent("call-route", "check_travel_time", `{"city":"Kyoto","country":"JP","stops":["Hotel","Pier"],"mode":"drive"}`),
		completeEvent(`{"outcome":"notify","message":"去码头现在要 30 分钟。","reason":"the traveler needs this now"}`),
	}
	receipts := make(chan string, 4)
	withdrawn := make(chan error, 1)
	ts := httptest.NewServer(http.HandlerFunc(func(res http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/v1/companion/run":
			flusher, _ := res.(http.Flusher)
			for _, event := range events {
				io.WriteString(res, event+"\n")
				if flusher != nil {
					flusher.Flush()
				}
			}
		case "/v1/companion/receipt":
			var body struct {
				ID string `json:"id"`
			}
			_ = json.NewDecoder(req.Body).Decode(&body)
			if body.ID == "call-read" {
				// The traveler turns route reads off in the app between the
				// model's first read and the route it asks for next.
				item, err := s.readCheck(req.Context(), f.owner, r.ID)
				if err == nil {
					edited := item.checkRule
					edited.Revision = item.Revision
					edited.Routes = false
					edited.TravelTime = false
					_, err = s.saveCheck(req.Context(), f.owner, edited)
				}
				select {
				case withdrawn <- err:
				default:
				}
			}
			select {
			case receipts <- body.ID:
			default:
			}
			res.WriteHeader(http.StatusOK)
		default:
			res.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(ts.Close)
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != r.ID {
		t.Fatalf("claim: %v %s", err, c.Item.ID)
	}
	err = s.runCheck(ctx, c)
	if !errors.Is(err, dailybrief.ErrStale) {
		t.Fatalf("a wake-up on a task that changed must not deliver: %v", err)
	}
	if e := <-withdrawn; e != nil {
		t.Fatalf("the traveler could not withdraw the grant: %v", e)
	}
	if calls != 0 {
		t.Fatalf("the provider was read after the grant was withdrawn: %d", calls)
	}
}

// What a wake-up reads and sends follows the task as it is now, not as it was
// when it was claimed.
func TestTheWakeUpFollowsTheTaskAsItIsNow(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	s.cfg.GoogleRoutesAPIKey = "fixture"
	s.cfg.GoogleRoutesAccount = f.owner
	calls := 0
	s.socialClient.Transport = travelRoundTrip(func(*http.Request) (*http.Response, error) {
		calls++
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"routes":[]}`))}, nil
	})

	r.Goal = "在 Kyoto 赶船：从 Hotel 到 Pier 之前提醒我动身"
	r.Mode = "interval"
	r.Minutes = 30
	r.At = nil
	r.Routes = true
	r.TravelTime = true
	var v checkState
	f.check("PUT", "", r, 200, &v)

	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != r.ID {
		t.Fatalf("claim: %v %s", err, c.Item.ID)
	}
	// The traveler turns route reads off right after the claim.
	edited := v.checkRule
	edited.Revision = c.Item.Revision
	edited.Routes = false
	edited.TravelTime = false
	f.check("PUT", "", edited, 200, nil)

	ts, worker := newScriptedCheckWorker(t, completeEvent(`{"outcome":"chat","message":"路上还顺利。","reason":"nothing new"}`))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	if err = s.runCheck(ctx, c); !errors.Is(err, dailybrief.ErrStale) {
		t.Fatalf("a wake-up on a task that changed must not deliver: %v", err)
	}
	select {
	case <-worker.runBody:
		t.Fatal("a stale claim still disclosed the changed task to the model")
	default:
	}
	if calls != 0 {
		t.Fatalf("the provider was read after the grant was withdrawn: %d", calls)
	}
}

// The repeat scan has to cover the whole window. A cap that only reads the
// newest few lets an older copy of the same words through again.
func TestTheRepeatScanCoversTheWholeWindow(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "晚上赶船，算好最迟出发时间"
	r.Mode = "once"
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)

	const advice = "去码头现在要 25 分钟，最迟 16:55 出发。"
	for i := 0; i < 12; i++ {
		text := fmt.Sprintf("第 %d 条别的提醒。", i)
		if i == 0 {
			// The oldest message of the window is the one this wake-up repeats.
			text = advice
		}
		seedCheckDelivery(t, f, s, v.ID, r.Conversation, f.clock.Add(-time.Duration(12-i)*time.Minute), i, text)
	}

	decision, err := json.Marshal(map[string]string{"outcome": "chat", "message": advice, "reason": "still true"})
	if err != nil {
		t.Fatal(err)
	}
	ts, _ := newScriptedCheckWorker(t, completeEvent(string(decision)))
	s.cfg.DailyBriefWorkerURL = ts.URL
	s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

	f.clock = *v.Next
	c, err := s.claimCheck(ctx)
	if err != nil || c.Item.ID != r.ID {
		t.Fatalf("claim: %v %s", err, c.Item.ID)
	}
	if err = s.runCheck(ctx, c); err != nil {
		t.Fatal(err)
	}
	var outcome string
	if err = f.db.QueryRow(`SELECT outcome FROM harness.companion_check_results WHERE owner_id=$1 AND id=$2`, f.owner, c.Lease).Scan(&outcome); err != nil {
		t.Fatal(err)
	}
	if outcome != "quiet" {
		t.Fatalf("the same words were sent again: %s", outcome)
	}
}

// A saved route's duration is what was recorded when it was saved. Without a
// route provider nothing can check it against the road as it is now, and the
// result has to say so in the place the model reads it.
func TestSavedRouteDurationsSayTheyAreUnverified(t *testing.T) {
	f, _ := newCheckFixture(t)
	s := f.h.srv
	e := &toolEnv{s: s, ident: Identity{ID: f.owner}, referenceAt: f.clock}
	out, err := toolGetRecentRoutes.run(context.Background(), e, json.RawMessage(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	page, _ := out.Data.(map[string]any)
	if page == nil || page["durationsVerified"] != false {
		t.Fatalf("an unverifiable account was not told so: %+v", out.Data)
	}
	if note, _ := page["note"].(string); !strings.Contains(note, "how long the trip takes now") {
		t.Fatalf("the note does not say what is unverified: %+v", page["note"])
	}

	// An account the provider can serve is not told its routes are unverified.
	s.cfg.GoogleRoutesAPIKey = "fixture"
	s.cfg.GoogleRoutesAccount = f.owner
	out, err = toolGetRecentRoutes.run(context.Background(), e, json.RawMessage(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	page, _ = out.Data.(map[string]any)
	if _, ok := page["durationsVerified"]; ok {
		t.Fatalf("a served account was told its routes are unverified: %+v", page)
	}
}
