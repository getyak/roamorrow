package harness

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// Two wake-ups of one conversation can decide at the same moment. Each read
// what had been delivered before it started, so neither saw the other's words:
// the repeat guard alone would let both send the same sentence.
func TestConcurrentWakeUpsNeverSayTheSameWordsTwice(t *testing.T) {
	const words = "最迟 16:55 出发。"

	// run wakes two checks of one conversation at the same moment and lets
	// both reach the model before either may finish.
	run := func(t *testing.T, decision map[string]string, alert bool) {
		f, first := newCheckFixture(t)
		s := f.h.srv
		ctx := context.Background()
		if alert {
			attachCheckAPNs(t, s)
			f.check("PUT", "/devices/"+first.ID, map[string]any{
				"token": strings.Repeat("a3", 32), "environment": "development", "enabled": true,
			}, 204, nil)
		}
		second := first
		second.ID = checkSiblingID
		second.Revision = 0
		var a, b checkState
		f.check("PUT", "", first, 200, &a)
		f.check("PUT", "", second, 200, &b)
		if a.Next == nil || b.Next == nil {
			t.Fatal("both checks must be scheduled")
		}
		f.clock = *a.Next

		event := decisionEvent(t, decision)
		arrived := make(chan struct{}, 2)
		release := make(chan struct{})
		ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/v1/companion/run" {
				w.WriteHeader(http.StatusOK)
				return
			}
			arrived <- struct{}{}
			<-release
			io.WriteString(w, event+"\n")
		}))
		defer ts.Close()
		s.cfg.DailyBriefWorkerURL = ts.URL
		s.cfg.DailyBriefWorkerToken = strings.Repeat("x", 40)

		c1, err := s.claimCheck(ctx)
		if err != nil {
			t.Fatal(err)
		}
		c2, err := s.claimCheck(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if c1.Item.ID == c2.Item.ID {
			t.Fatal("the same check was claimed twice")
		}

		var wg sync.WaitGroup
		errs := make(chan error, 2)
		for _, claim := range []checkClaim{c1, c2} {
			wg.Add(1)
			go func(c checkClaim) {
				defer wg.Done()
				errs <- s.runCheck(ctx, c)
			}(claim)
		}
		for range 2 {
			select {
			case <-arrived:
			case <-time.After(30 * time.Second):
				t.Fatal("both wake-ups did not reach the model")
			}
		}
		close(release)
		wg.Wait()
		close(errs)
		for err := range errs {
			if err != nil {
				t.Fatalf("a concurrent wake-up failed: %v", err)
			}
		}

		var feed checkFeed
		f.check("GET", "?conversation="+first.Conversation, nil, 200, &feed)
		if len(feed.Messages) != 1 || feed.Messages[0].Text != words {
			t.Fatalf("the same words were delivered %d times: %+v", len(feed.Messages), feed.Messages)
		}
		var emitted, queued int
		if err := f.db.QueryRow(`SELECT count(*) FILTER (WHERE outcome IN ('chat','notify')),
 count(*) FILTER (WHERE push_state='pending') FROM harness.companion_check_results WHERE owner_id=$1`,
			f.owner).Scan(&emitted, &queued); err != nil {
			t.Fatal(err)
		}
		if emitted != 1 {
			t.Fatalf("%d results say the same words were delivered", emitted)
		}
		if alert && queued != 1 {
			t.Fatalf("the same alert was queued %d times", queued)
		}
	}

	t.Run("note", func(t *testing.T) {
		run(t, map[string]string{"outcome": "chat", "message": words}, false)
	})
	t.Run("alert", func(t *testing.T) {
		run(t, map[string]string{"outcome": "notify", "message": words}, true)
	})
}
