package harness

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode"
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
	// checkRepeatSimilar is how much of two messages has to be the same
	// character pairs before the second one counts as the first one said
	// again in other words. It is deliberately high: the server can only
	// recognize a copy that barely moved, and must never hold back advice
	// that says something else. A rewording the model chooses is the model's
	// judgment to make; this only catches the copies it makes by accident.
	checkRepeatSimilar = 0.92
	// checkResendSimilar is the looser bar for recognizing that an alert
	// whose arrival nobody knows was already said again. It never holds
	// anything back by itself: it only decides whether the one re-send the
	// server allows is still available.
	checkResendSimilar = 0.6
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

// ambiguous reports whether nobody knows whether this alert arrived: the
// push worker died between claiming the send and hearing back, and the
// server never replays such a send. The traveler may never have seen it,
// so the advice may still be worth one more try.
func (v checkSaid) ambiguous() bool {
	return !v.seen && v.outcome == "notify" && v.pushReason == checkPushUnknown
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

// checkFigures lists the numbers a message states, in order. A moved time
// or count is news, not a rewording: a re-computed departure time is exactly
// what a check exists to send, and it must never be held back as a repeat.
func checkFigures(words string) []string {
	var out []string
	var cur strings.Builder
	for _, r := range words {
		if unicode.IsDigit(r) {
			cur.WriteRune(r)
			continue
		}
		if cur.Len() > 0 {
			out = append(out, cur.String())
			cur.Reset()
		}
	}
	if cur.Len() > 0 {
		out = append(out, cur.String())
	}
	return out
}

// checkBigrams counts the character pairs of a message. Characters, not
// words: the traveler writes Chinese, which has no spaces to split on.
func checkBigrams(words string) map[string]int {
	runes := []rune(words)
	out := make(map[string]int, len(runes))
	for i := 0; i+1 < len(runes); i++ {
		out[string(runes[i:i+2])]++
	}
	return out
}

// checkSameAdvice reports whether two normalized messages tell the traveler
// the same thing: the same words, or a copy that keeps every figure and at
// least bar of the character pairs. Figures are compared first and exactly.
func checkSameAdvice(a, b string, bar float64) bool {
	if a == b {
		return true
	}
	if !slices.Equal(checkFigures(a), checkFigures(b)) {
		return false
	}
	x, y := checkBigrams(a), checkBigrams(b)
	if len(x) == 0 || len(y) == 0 {
		return false
	}
	shared, total := 0, 0
	for pair, n := range x {
		total += n
		if m, ok := y[pair]; ok {
			shared += min(n, m)
		}
	}
	for _, n := range y {
		total += n
	}
	return 2*float64(shared) >= bar*float64(total)
}

// checkResentSince reports whether a later delivery already said this
// advice again. The bar is deliberately loose: the point is not to judge
// the wording but to know that the one re-send an ambiguous alert is
// allowed has been used.
func checkResentSince(newer []checkSaid, v checkSaid) bool {
	words := normalizeCheckWords(v.text)
	for _, w := range newer {
		if checkSameAdvice(normalizeCheckWords(w.text), words, checkResendSimilar) {
			return true
		}
	}
	return false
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

// checkBriefSaid is one thing a daily brief that reached a device
// already told this traveler.
type checkBriefSaid struct {
	text  string
	at    time.Time
	state string
}

// checkBriefWords reads the advice the daily briefs that reached a device
// already gave this traveler. A brief that never arrived has not been
// said, so its advice is not held back here.
func (s *Server) checkBriefWords(ctx context.Context, owner string, now time.Time) ([]checkBriefSaid, error) {
	briefs, err := s.recentBriefs(ctx, owner, now)
	if err != nil {
		return nil, err
	}
	var out []checkBriefSaid
	for _, b := range briefs {
		if !b.reached {
			continue
		}
		for _, text := range b.suggestions {
			out = append(out, checkBriefSaid{text: text, at: b.at, state: b.state})
		}
	}
	return out, nil
}

// checkRepeatVerdict is what the repeat guard decided about one message.
type checkRepeatVerdict struct {
	// held is why these words were not sent; empty when they may go out.
	held string
	// resent records why a message that repeats an earlier alert in other
	// words was still let out. Audit only: the traveler never sees it.
	resent string
}

// repeated reports whether the message was held back.
func (v checkRepeatVerdict) repeated() bool { return v.held != "" }

// checkRepeat answers whether these words were already said to this
// conversation, and records why they are held back. A note is never written
// twice: the traveler already has those words in the conversation. An alert
// is held back only when the same advice already reached the traveler, since
// an alert that never reached a device is a promise not yet kept and saying
// it again is how it gets kept. Words the traveler has answered since are
// an answer to them, not a repeat. Advice that only changed its wording is
// the same advice, with one exception: an alert whose arrival nobody knows
// may be said once more in other words, because the traveler may never have
// seen the first one.
func (s *Server) checkRepeat(ctx context.Context, owner, conversation, outcome, message string, said []checkSaid, now time.Time) (checkRepeatVerdict, error) {
	words := normalizeCheckWords(message)
	if words == "" {
		return checkRepeatVerdict{}, nil
	}
	var verdict checkRepeatVerdict
	for i, v := range said {
		earlier := normalizeCheckWords(v.text)
		if !checkSameAdvice(earlier, words, checkRepeatSimilar) {
			continue
		}
		spoke, err := s.travelerSpokeSince(ctx, owner, conversation, v.at)
		if err != nil {
			return checkRepeatVerdict{}, err
		}
		if spoke {
			continue
		}
		if outcome == "notify" && !v.reached() {
			continue
		}
		minutes := int(now.Sub(v.at).Minutes())
		if minutes < 0 {
			minutes = 0
		}
		if earlier == words {
			verdict.held = fmt.Sprintf("the same words were already delivered in this conversation %d minutes ago and %s, so nothing was sent again", minutes, v.state())
			return verdict, nil
		}
		if outcome == "notify" && v.ambiguous() && !checkResentSince(said[:i], v) {
			if verdict.resent == "" {
				verdict.resent = fmt.Sprintf("the same advice was sent again in other words %d minutes after an alert whose arrival is unknown; this is the one re-send the server allows", minutes)
			}
			continue
		}
		verdict.held = fmt.Sprintf("the same advice was already delivered %d minutes ago in other words and %s, so nothing was sent again", minutes, v.state())
		return verdict, nil
	}
	// The daily brief is the other channel that speaks to this traveler.
	// Only what it actually delivered counts as said: a brief whose alert
	// never reached a device has not told anybody anything.
	briefs, err := s.checkBriefWords(ctx, owner, now)
	if err != nil {
		return checkRepeatVerdict{}, err
	}
	for _, b := range briefs {
		if !checkSameAdvice(normalizeCheckWords(b.text), words, checkRepeatSimilar) {
			continue
		}
		spoke, err := s.travelerSpokeSince(ctx, owner, conversation, b.at)
		if err != nil {
			return checkRepeatVerdict{}, err
		}
		if spoke {
			continue
		}
		minutes := int(now.Sub(b.at).Minutes())
		if minutes < 0 {
			minutes = 0
		}
		verdict.held = fmt.Sprintf("the daily brief already told the traveler this %d minutes ago and %s, so nothing was sent again", minutes, b.state)
		return verdict, nil
	}
	return verdict, nil
}
