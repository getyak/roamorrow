package harness

import (
	"context"
	"fmt"
	"strings"
	"time"
)

// checkRepeatWindow is how long the words of one delivered message stay
// reserved in their conversation. Two wake-ups minutes apart that say the
// same thing are one reminder sent twice; a check that says the same thing
// tomorrow is saying it again on purpose.
const checkRepeatWindow = 6 * time.Hour

const (
	// checkRepeatScan bounds how many delivered messages of the window are
	// compared. It has to cover the whole window: a cap that only reads the
	// newest few lets an older copy of the same words through again.
	checkRepeatScan = 200
	// checkAlreadySaidCap is how many of them the model is shown.
	checkAlreadySaidCap = 8
)

// checkSaid is one message an earlier wake-up already delivered into a
// conversation, together with what is known about whether it arrived.
type checkSaid struct {
	id         string
	text       string
	outcome    string
	pushReason string
	at         time.Time
	reminder   bool
	seen       bool
}

// reached reports whether these words can be taken to have arrived. An
// alert whose APNs attempt is ambiguous counts as arrived, because the
// push path never replays an ambiguous send either; an alert that was
// queued and not yet answered counts as arrived too, so a second copy is
// never queued behind one that is still on its way.
func (v checkSaid) reached() bool {
	if v.seen {
		return true
	}
	if v.outcome != "notify" {
		return false
	}
	switch v.pushReason {
	case checkPushAccepted, checkPushQueued, checkPushUnknown, checkPushAlreadySeen:
		return true
	}
	return false
}

// state describes an earlier delivery in words an audit record can keep.
func (v checkSaid) state() string {
	switch {
	case v.seen:
		return "the traveler has read it"
	case v.outcome != "notify":
		return "it is already a note in this conversation"
	case v.pushReason == checkPushAccepted:
		return "its alert was accepted for a device"
	case v.pushReason == checkPushQueued:
		return "its alert is already queued for a device"
	case v.pushReason == checkPushUnknown:
		return "its alert may already have reached a device"
	default:
		return "its alert never reached a device"
	}
}

// normalizeCheckWords makes two messages comparable without turning a
// rewording into a repeat: letter case and spacing say nothing about whether
// the traveler was told the same thing twice. Whitespace is dropped rather
// than collapsed, because Chinese has no spaces between words and a line
// break after a comma must not make the same sentence look new.
func normalizeCheckWords(text string) string {
	return strings.Join(strings.Fields(strings.ToLower(text)), "")
}

// checkWordsForModel keeps the model's view of an earlier message short. The
// comparison itself always uses the whole text.
func checkWordsForModel(text string) string {
	runes := []rune(strings.TrimSpace(text))
	if len(runes) <= 300 {
		return string(runes)
	}
	return string(runes[:300]) + "…"
}

// checkDeliveries reads what this conversation's wake-ups already delivered
// since the given moment, newest first. Only messages a check wrote are
// counted: a reply the model gave in a chat turn answered a question and is
// not a reminder.
func (s *Server) checkDeliveries(ctx context.Context, owner, conversation string, since time.Time, limit int) ([]checkSaid, error) {
	rows, err := s.companionRuns.postgres.db.QueryContext(ctx, `SELECT m.id::text,m.created_at,r.outcome,r.local_reminder,r.seen,r.push_reason,m.text_enc
 FROM harness.companion_messages m JOIN harness.companion_check_results r ON r.owner_id=m.owner_id AND r.id=m.id
 WHERE m.owner_id=$1 AND m.conversation_id=$2 AND m.role='assistant' AND r.outcome IN ('chat','notify') AND m.created_at>=$3
 ORDER BY m.created_at DESC LIMIT $4`, owner, conversation, since, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []checkSaid{}
	for rows.Next() {
		var v checkSaid
		var sealed []byte
		if err = rows.Scan(&v.id, &v.at, &v.outcome, &v.reminder, &v.seen, &v.pushReason, &sealed); err != nil {
			return nil, err
		}
		plain, e := s.crypto.Open(companionMessageAAD(owner, conversation, v.id, "text"), sealed)
		if e != nil {
			// A row that cannot be opened says nothing about these words,
			// and must never cost the traveler this wake-up.
			continue
		}
		v.text = string(plain)
		out = append(out, v)
	}
	return out, rows.Err()
}

// travelerSpokeSince reports whether the traveler wrote anything in this
// conversation after the given moment.
func (s *Server) travelerSpokeSince(ctx context.Context, owner, conversation string, at time.Time) (bool, error) {
	var spoke bool
	err := s.companionRuns.postgres.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM harness.companion_messages
 WHERE owner_id=$1 AND conversation_id=$2 AND role='user' AND created_at>$3)`, owner, conversation, at).Scan(&spoke)
	return spoke, err
}

// checkRepeat answers whether these words were already said to this
// conversation, and records why they are held back. A note is never written
// twice: the traveler already has those words in the conversation. An alert
// is held back only when the same words already reached the traveler, since
// an alert that never reached a device is a promise not yet kept and saying
// it again is how it gets kept. Words the traveler has answered since are
// an answer to them, not a repeat.
func (s *Server) checkRepeat(ctx context.Context, owner, conversation, outcome, message string, said []checkSaid, now time.Time) (string, bool, error) {
	words := normalizeCheckWords(message)
	if words == "" {
		return "", false, nil
	}
	for _, v := range said {
		if normalizeCheckWords(v.text) != words {
			continue
		}
		spoke, err := s.travelerSpokeSince(ctx, owner, conversation, v.at)
		if err != nil {
			return "", false, err
		}
		if spoke {
			return "", false, nil
		}
		if outcome == "notify" && !v.reached() {
			return "", false, nil
		}
		minutes := int(now.Sub(v.at).Minutes())
		if minutes < 0 {
			minutes = 0
		}
		return fmt.Sprintf("the same words were already delivered in this conversation %d minutes ago and %s, so nothing was sent again", minutes, v.state()), true, nil
	}
	return "", false, nil
}
