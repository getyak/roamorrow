package harness

import (
	"context"
	"encoding/json"
	"testing"
	"time"
)

// The chat turn uses the same store path, so a correction the traveler just
// typed retires the errand immediately instead of waiting for a wake-up.
func TestChatManageCheckRetiresFromTheTravelersOwnWords(t *testing.T) {
	f, r := newCheckFixture(t)
	s := f.h.srv
	ctx := context.Background()
	r.Goal = "提醒我取寄存行李"
	r.Mode = "daily"
	r.Clock = "18:00"
	r.At = nil
	r.Reminder = false
	var v checkState
	f.check("PUT", "", r, 200, &v)
	env := &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, check: &checkRunContext{conversation: r.Conversation}}
	args := json.RawMessage(`{"id":"` + r.ID + `","action":"resolve","reason":"用户说行李已经拿了"}`)
	out, err := chatManageCheckTool.run(ctx, env, args)
	if err != nil || out.Status != "ok" {
		t.Fatalf("chat retirement failed: %v %+v", err, out)
	}
	stored, err := s.readCheck(ctx, f.owner, r.ID)
	if err != nil {
		t.Fatal(err)
	}
	if stored.Enabled || stored.Next != nil || stored.Resolved == nil {
		t.Fatalf("still scheduled after the traveler said it is done: %+v", stored)
	}

	// A fixed reminder stays the promise of the traveler, even from chat.
	fixed := r
	fixed.ID = checkSiblingID
	fixed.Revision = 0
	fixed.Reminder = true
	fixed.Mode = "once"
	at := f.clock.Add(2 * time.Hour)
	fixed.At = &at
	f.check("PUT", "", fixed, 200, nil)
	fixedArgs := json.RawMessage(`{"id":"` + fixed.ID + `","action":"resolve","reason":"已经打过了"}`)
	out, err = chatManageCheckTool.run(ctx, env, fixedArgs)
	if err != nil || out.Error != "fixed_reminder" {
		t.Fatalf("a fixed reminder must be refused: %v %+v", err, out)
	}

	// Another conversation's plan is out of reach.
	other := &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, check: &checkRunContext{conversation: "11111111-1111-4111-8111-111111111112"}}
	out, err = chatManageCheckTool.run(ctx, other, args)
	if err != nil || out.Error != "not_found" {
		t.Fatalf("cross-conversation edit was not refused: %v %+v", err, out)
	}
}
