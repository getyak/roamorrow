package harness

import (
	"context"
	"encoding/json"
	"fmt"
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
	args := json.RawMessage(fmt.Sprintf(`{"id":"%s","action":"resolve","revision":%d,"reason":"用户说行李已经拿了"}`, r.ID, v.Revision))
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
	var fixedState checkState
	f.check("PUT", "", fixed, 200, &fixedState)
	fixedArgs := json.RawMessage(fmt.Sprintf(`{"id":"%s","action":"resolve","revision":%d,"reason":"已经打过了"}`, fixed.ID, fixedState.Revision))
	out, err = chatManageCheckTool.run(ctx, env, fixedArgs)
	if err != nil || out.Error != "fixed_reminder" {
		t.Fatalf("a fixed reminder must be refused: %v %+v", err, out)
	}

	// An edit decided on the version the chat turn read before the retirement
	// is refused, not applied on top.
	staleArgs := json.RawMessage(fmt.Sprintf(`{"id":"%s","action":"reopen","revision":%d,"reason":"其实还没拿"}`, r.ID, v.Revision))
	out, err = chatManageCheckTool.run(ctx, env, staleArgs)
	if err != nil || out.Error != "stale" {
		t.Fatalf("an older version was not refused from chat: %v %+v", err, out)
	}
	stored, err = s.readCheck(ctx, f.owner, r.ID)
	if err != nil || stored.Resolved == nil || stored.Enabled {
		t.Fatalf("a refused edit changed the task: %+v %v", stored, err)
	}

	// Another conversation's plan is out of reach, and the answer says
	// nothing about what exists there.
	other := &toolEnv{s: s, ident: Identity{ID: f.owner}, forModel: true, check: &checkRunContext{conversation: "11111111-1111-4111-8111-111111111112"}}
	out, err = chatManageCheckTool.run(ctx, other, staleArgs)
	if err != nil || out.Error != "not_found" {
		t.Fatalf("cross-conversation edit was not refused: %v %+v", err, out)
	}
}
