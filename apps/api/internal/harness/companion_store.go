package harness

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
)

// companionOwnerTables lists the companion tables that are scoped by
// owner_id. None of them declares a foreign key, so an account deletion has
// to remove the rows of every one of them explicitly.
var companionOwnerTables = []string{
	"companion_conversations",
	"companion_messages",
	"companion_runs",
	"companion_notes",
	"companion_routes",
	"companion_reminders",
	"companion_signals",
	"companion_events",
	"companion_check_devices",
	"companion_checks",
	// A pinned island's binding declares no foreign key either, and it
	// holds a sealed push token: an account deletion must not leave the
	// server able to keep updating a deleted traveler's lock screen.
	"companion_check_activities",
}

// companionCursor is the position of the last delivered row of an ordered
// feed. The rows of one batch can share their created_at, so the cursor
// carries the row identity as well: a plain timestamp would skip a tied row.
type companionCursor struct {
	CreatedAt time.Time
	ID        string
}

// encodeCompanionCursor packs a position into one opaque string.
func encodeCompanionCursor(createdAt time.Time, id string) string {
	raw := createdAt.UTC().Format(time.RFC3339Nano) + "|" + id
	return base64.RawURLEncoding.EncodeToString([]byte(raw))
}

// decodeCompanionCursor reads a position. A plain RFC3339 instant is
// accepted too: older clients send the timestamp they received, and a
// timestamp alone is still a usable position.
func decodeCompanionCursor(raw string) (companionCursor, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return companionCursor{}, false
	}
	decoded, err := base64.RawURLEncoding.DecodeString(trimmed)
	if err != nil {
		instant, err := time.Parse(time.RFC3339, trimmed)
		if err != nil {
			return companionCursor{}, false
		}
		return companionCursor{CreatedAt: instant.UTC()}, true
	}
	parts := strings.SplitN(string(decoded), "|", 2)
	if len(parts) != 2 {
		return companionCursor{}, false
	}
	instant, err := time.Parse(time.RFC3339Nano, parts[0])
	if err != nil {
		return companionCursor{}, false
	}
	return companionCursor{CreatedAt: instant.UTC(), ID: parts[1]}, true
}

const (
	// A live worker renews its lease. Recovery attempts exclude ordinary device resumes.
	companionRunLease = 300 * time.Second
	// companionRunRetention is how long a run stays readable.
	companionRunRetention = 30 * 24 * time.Hour
	// companionRunMaxAttempts limits failed worker claims. Each authenticated
	// device resume is subtracted from the attempt count. The last failed
	// claim releases the active run slot.
	companionRunMaxAttempts = 8
	// companionRunWaitWindow bounds how long a run may stay parked on a device
	// tool call. A device that never answers (the app was killed) must not
	// keep the run's slot forever.
	companionRunWaitWindow = 10 * time.Minute
	// companionRunLeaseGrace is the slack after a lease expiry before a run is
	// declared abandoned.
	companionRunLeaseGrace = 30 * time.Second
	// companionHistoryLimit is the size of the model context window. The
	// device reads its own pages on top of it.
	companionHistoryLimit = 20
	// companionHistoryMaxLimit bounds one device facing page.
	companionHistoryMaxLimit = 100
	companionMaxActiveRuns   = 3
	companionMaxStoredRuns   = 200
)

var (
	errCompanionConflict = errors.New("companion run identity is already in use")
	errCompanionLimit    = errors.New("companion run limit reached")
	errCompanionAccess   = errors.New("companion run access changed")
	errCompanionLease    = errors.New("companion run claim expired or lost")
)

// companionKey identifies one run inside one conversation of one owner.
type companionKey struct{ owner, conversation, id string }

func (k companionKey) aad(purpose string) []byte {
	return TokenAAD(k.owner, "companion/"+k.conversation+"/"+k.id+"/"+purpose)
}

func companionMessageAAD(owner, conversation, id, purpose string) []byte {
	return TokenAAD(owner, "companion/"+conversation+"/message/"+id+"/"+purpose)
}

// companionAssistantMessageID derives the stable identifier of the assistant
// answer of one run. The run id itself is never reused as a message id: the
// answer of a run and the run would share one identity. The derived value is a
// valid UUID, so a replayed run always writes the same message row.
func companionAssistantMessageID(runID string) string {
	sum := sha256.Sum256([]byte("harness/companion/assistant/" + runID))
	b := sum[:16]
	b[6] = (b[6] & 0x0f) | 0x50 // version 5
	b[8] = (b[8] & 0x3f) | 0x80 // RFC 4122 variant
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// companionTurnContext is the authoritative current-turn UI state the device
// froze when the user sent the message. Historical claims never override it.
type companionTurnContext struct {
	SelectedTrip        bool                      `json:"selected_trip,omitempty"`
	PrivateRecords      bool                      `json:"private_records,omitempty"`
	CatalogVersion      int                       `json:"catalog_version,omitempty"`
	OriginExpiresAt     *time.Time                `json:"origin_expires_at,omitempty"`
	MultiStop           bool                      `json:"multi_stop,omitempty"`
	PrivateEvidence     bool                      `json:"private_evidence,omitempty"`
	FollowUps           []companionFollowUpRef    `json:"follow_ups,omitempty"`
	History             []companionContextMessage `json:"history,omitempty"`
	Locale              string                    `json:"locale,omitempty"`
	UsesCurrentLocation bool                      `json:"uses_current_location,omitempty"`
	Location            *companionFix             `json:"location,omitempty"`
	SearchArea          *companionArea            `json:"search_area,omitempty"`
	PlaceScope          *companionPlace           `json:"place_scope,omitempty"`
	Attachments         []string                  `json:"attachments,omitempty"`
	DeviceTools         []string                  `json:"device_tools,omitempty"`
	LocalTime           string                    `json:"local_time,omitempty"`
	TimeZone            string                    `json:"time_zone,omitempty"`
}

type companionFollowUpRef struct {
	ID    string `json:"id"`
	Title string `json:"title"`
}

type companionContextMessage struct {
	Role string `json:"role"`
	Text string `json:"text"`
}

type companionFix struct {
	Latitude    float64 `json:"latitude"`
	Longitude   float64 `json:"longitude"`
	Accuracy    float64 `json:"accuracy,omitempty"`
	Approximate bool    `json:"approximate,omitempty"`
}

type companionArea struct {
	Name      string  `json:"name"`
	Latitude  float64 `json:"latitude"`
	Longitude float64 `json:"longitude"`
}

type companionPlace struct {
	Name      string  `json:"name"`
	Latitude  float64 `json:"latitude,omitempty"`
	Longitude float64 `json:"longitude,omitempty"`
}

type companionMessage struct {
	ID        string    `json:"id"`
	Role      string    `json:"role"`
	Text      string    `json:"text"`
	CreatedAt time.Time `json:"created_at"`
}

type companionTrace struct {
	LocationAnswered bool                    `json:"location_answered,omitempty"`
	Validation       *companionArgumentIssue `json:"validation,omitempty"`
	Presentation     json.RawMessage         `json:"presentation,omitempty"`
	Name             string                  `json:"name"`
	Status           string                  `json:"status"`
}

type companionPendingTool struct {
	CallID    string          `json:"call_id"`
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

// A previous search in the same turn may still be cited in the reply. Keep
// destination facts separate from the latest card's origin and route.
type companionMapPlace struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	Category  string  `json:"category,omitempty"`
	Latitude  float64 `json:"latitude"`
	Longitude float64 `json:"longitude"`
}

// companionCards carries the structured payloads the device renders as cards.
// The model never writes them; they come from verified tool results only.
type companionCards struct {
	Mentions    []companionMapPlace `json:"mentions,omitempty"`
	Places      json.RawMessage     `json:"places,omitempty"`
	PlaceOrigin string              `json:"place_origin,omitempty"`
	Route       json.RawMessage     `json:"route,omitempty"`
}

type companionResult struct {
	Reply   string           `json:"reply"`
	Trace   []companionTrace `json:"tool_calls"`
	Sources []string         `json:"sources"`
	Cards   *companionCards  `json:"cards,omitempty"`
}

// Private evidence is available for delivery from the run, never copied
// into the long-lived conversation archive.
func (r companionResult) readPrivateRecords() bool {
	for _, call := range r.Trace {
		switch call.Name {
		case "list_saved_places", "get_travel_preferences", tripPace, tripRead, tripDraft, tripEdit, journalView, "recall_memory", "check_visit_history", "list_schedules", "get_recent_routes", "get_traveler_profile":
			return true
		case "get_footprint_day", "get_footprint_timeline":
			if call.Status == "ok" {
				return true
			}
		}
	}
	return false
}

type companionRun struct {
	ID             string                `json:"id"`
	ConversationID string                `json:"conversation_id"`
	MessageID      string                `json:"message_id"`
	Status         string                `json:"status"`
	Phase          string                `json:"phase"`
	ToolCalls      int                   `json:"tool_calls"`
	Failure        string                `json:"error,omitempty"`
	Result         *companionResult      `json:"result,omitempty"`
	Pending        *companionPendingTool `json:"pending_tool,omitempty"`
	Context        *companionTurnContext `json:"-"`
}

// companionCheckpoint is private resumable state. The caller encrypts it
// before persisting and never exposes the transcript as progress.
type companionCheckpoint struct {
	// An already selected operation waiting on a fresh device sample. It stays
	// in the encrypted checkpoint and never changes the model's tool call ID.
	AfterFix      *ToolCallReq `json:"after_fix,omitempty"`
	RouteBound    bool         `json:"route_bound,omitempty"`
	Runtime       string       `json:"runtime,omitempty"`
	DeviceResumes int          `json:"device_resumes,omitempty"`
	// Conversation scopes server tools that may only touch this conversation.
	Conversation string                `json:"conversation,omitempty"`
	Context      companionTurnContext  `json:"context"`
	Transcript   []ChatMsg             `json:"transcript"`
	Rounds       int                   `json:"rounds"`
	ToolCalls    int                   `json:"tool_calls"`
	Trace        []companionTrace      `json:"trace"`
	Sources      []string              `json:"sources"`
	Cards        *companionCards       `json:"cards,omitempty"`
	Pending      *companionPendingTool `json:"pending,omitempty"`
}

type claimedCompanionRun struct {
	key        companionKey
	messageID  string
	checkpoint *companionCheckpoint
	attempt    int
}

type companionRunStore struct {
	postgres *PostgresStore
	cipher   *Cipher
}

func (s *companionRunStore) available() bool {
	return s != nil && s.postgres != nil && s.postgres.db != nil && s.cipher != nil
}

// appendMessage stores one encrypted message. Re-sending the same id with the
// same text is idempotent; a different text for the same id is a conflict.
func (s *companionRunStore) appendMessage(ctx context.Context, owner, conversation, id, role, text string, turn *companionTurnContext, now time.Time) error {
	tx, err := s.postgres.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.appendMessageTx(ctx, tx, owner, conversation, id, role, text, turn, now); err != nil {
		return err
	}
	return tx.Commit()
}

// appendMessageTx stores one encrypted message inside a transaction. The
// insert never overwrites an existing row: the stored message is read back and
// compared, so a replayed write stays idempotent instead of failing on the
// unique key, and a different text for the same id stays a conflict.
func (s *companionRunStore) appendMessageTx(ctx context.Context, tx *sql.Tx, owner, conversation, id, role, text string, turn *companionTurnContext, now time.Time) error {
	sealedText, err := s.cipher.Seal(companionMessageAAD(owner, conversation, id, "text"), []byte(text))
	if err != nil {
		return err
	}
	var sealedContext []byte
	if turn != nil {
		raw, err := json.Marshal(turn)
		if err != nil {
			return err
		}
		if sealedContext, err = s.cipher.Seal(companionMessageAAD(owner, conversation, id, "context"), raw); err != nil {
			return err
		}
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO harness.companion_conversations
		(owner_id, conversation_id, created_at, updated_at) VALUES ($1,$2,$3,$3)
		ON CONFLICT (owner_id, conversation_id) DO UPDATE SET updated_at=EXCLUDED.updated_at`,
		owner, conversation, now); err != nil {
		return err
	}
	// A concurrent replay of the same message must not fail on the unique
	// key: the row that is already stored decides the outcome.
	if _, err := tx.ExecContext(ctx, `INSERT INTO harness.companion_messages
		(owner_id, conversation_id, id, role, text_enc, context_enc, created_at)
		VALUES ($1,$2,$3,$4,$5,$6,$7)
		ON CONFLICT (owner_id, conversation_id, id) DO NOTHING`,
		owner, conversation, id, role, sealedText, sealedContext, now); err != nil {
		return err
	}
	var existing []byte
	if err := tx.QueryRowContext(ctx, `SELECT text_enc FROM harness.companion_messages
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3`, owner, conversation, id).Scan(&existing); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return errors.New("harness: companion message was not stored")
		}
		return err
	}
	plain, err := s.cipher.Open(companionMessageAAD(owner, conversation, id, "text"), existing)
	if err != nil {
		return err
	}
	if string(plain) != text {
		return errCompanionConflict
	}
	return nil
}

// history returns the most recent messages in chronological order.
func (s *companionRunStore) history(ctx context.Context, owner, conversation string, limit int) ([]companionMessage, error) {
	if limit <= 0 || limit > 100 {
		limit = companionHistoryLimit
	}
	rows, err := s.postgres.db.QueryContext(ctx, `SELECT id, role, text_enc, created_at FROM (
		SELECT id, role, text_enc, created_at FROM harness.companion_messages
		WHERE owner_id=$1 AND conversation_id=$2
		ORDER BY created_at DESC, id DESC LIMIT $3) recent
		ORDER BY created_at, id`, owner, conversation, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []companionMessage{}
	for rows.Next() {
		var msg companionMessage
		var sealed []byte
		if err := rows.Scan(&msg.ID, &msg.Role, &sealed, &msg.CreatedAt); err != nil {
			return nil, err
		}
		plain, err := s.cipher.Open(companionMessageAAD(owner, conversation, msg.ID, "text"), sealed)
		if err != nil {
			// A row that cannot be opened was written for another key or was
			// tampered with. It is skipped instead of failing the whole
			// history and hiding every readable message with it.
			continue
		}
		msg.Text = string(plain)
		out = append(out, msg)
	}
	return out, rows.Err()
}

// historySince returns the messages of a conversation created after since,
// oldest first. A scheduled check uses it to see what the traveler changed
// since its last wake-up without receiving the whole transcript: the window,
// the message count and every message length are bounded.
func (s *companionRunStore) historySince(ctx context.Context, owner, conversation string, since time.Time, limit, maxRunes int) ([]companionMessage, error) {
	if limit <= 0 || limit > 50 {
		limit = 12
	}
	if maxRunes <= 0 || maxRunes > 2000 {
		maxRunes = 400
	}
	rows, err := s.postgres.db.QueryContext(ctx, `SELECT id, role, text_enc, created_at FROM (
		SELECT id, role, text_enc, created_at FROM harness.companion_messages
		WHERE owner_id=$1 AND conversation_id=$2 AND created_at > $3
		ORDER BY created_at DESC, id DESC LIMIT $4) recent
		ORDER BY created_at, id`, owner, conversation, since, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []companionMessage{}
	for rows.Next() {
		var msg companionMessage
		var sealed []byte
		if err := rows.Scan(&msg.ID, &msg.Role, &sealed, &msg.CreatedAt); err != nil {
			return nil, err
		}
		plain, err := s.cipher.Open(companionMessageAAD(owner, conversation, msg.ID, "text"), sealed)
		if err != nil {
			continue
		}
		text := []rune(string(plain))
		if len(text) > maxRunes {
			text = text[:maxRunes]
		}
		msg.Text = string(text)
		out = append(out, msg)
	}
	return out, rows.Err()
}

// historyPage returns one page of a conversation, oldest first. The page
// holds the newest messages before the cursor, so a device can walk back
// through a conversation that is longer than one page. The returned cursor
// points at the oldest message of the page and is empty when the page is
// empty: the caller keeps its own position then.
func (s *companionRunStore) historyPage(ctx context.Context, owner, conversation string,
	limit int, before *companionCursor) ([]companionMessage, *companionCursor, error) {
	if limit <= 0 || limit > companionHistoryMaxLimit {
		limit = companionHistoryLimit
	}
	query := `SELECT id::text, role, text_enc, created_at FROM (
		SELECT id, role, text_enc, created_at FROM harness.companion_messages
		WHERE owner_id=$1 AND conversation_id=$2
		ORDER BY created_at DESC, id::text DESC LIMIT $3) recent
		ORDER BY created_at, id::text`
	args := []any{owner, conversation, limit}
	if before != nil && before.ID != "" {
		// The row identity travels with the cursor: the messages of one
		// turn can share their created_at, and a plain timestamp would
		// skip the tied ones.
		query = `SELECT id::text, role, text_enc, created_at FROM (
			SELECT id, role, text_enc, created_at FROM harness.companion_messages
			WHERE owner_id=$1 AND conversation_id=$2 AND (created_at, id::text) < ($3, $4)
			ORDER BY created_at DESC, id::text DESC LIMIT $5) recent
			ORDER BY created_at, id::text`
		args = []any{owner, conversation, before.CreatedAt, before.ID, limit}
	} else if before != nil {
		query = `SELECT id::text, role, text_enc, created_at FROM (
			SELECT id, role, text_enc, created_at FROM harness.companion_messages
			WHERE owner_id=$1 AND conversation_id=$2 AND created_at < $3
			ORDER BY created_at DESC, id::text DESC LIMIT $4) recent
			ORDER BY created_at, id::text`
		args = []any{owner, conversation, before.CreatedAt, limit}
	}
	rows, err := s.postgres.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	out := []companionMessage{}
	for rows.Next() {
		var msg companionMessage
		var sealed []byte
		if err := rows.Scan(&msg.ID, &msg.Role, &sealed, &msg.CreatedAt); err != nil {
			return nil, nil, err
		}
		plain, err := s.cipher.Open(companionMessageAAD(owner, conversation, msg.ID, "text"), sealed)
		if err != nil {
			// A row that cannot be opened was written for another key or
			// was tampered with. It is skipped instead of failing the whole
			// page and hiding every readable message with it.
			continue
		}
		msg.Text = string(plain)
		out = append(out, msg)
	}
	if err := rows.Err(); err != nil {
		return nil, nil, err
	}
	if len(out) == 0 {
		return out, nil, nil
	}
	oldest := out[0]
	next := &companionCursor{CreatedAt: oldest.CreatedAt, ID: oldest.ID}
	return out, next, nil
}

// message returns one stored message by its identity. A run looks its own
// user message up this way: the conversation can grow past the context
// window while the run waits in the queue.
func (s *companionRunStore) message(ctx context.Context, owner, conversation, id string) (companionMessage, error) {
	var msg companionMessage
	var sealed []byte
	err := s.postgres.db.QueryRowContext(ctx, `SELECT id::text, role, text_enc, created_at
		FROM harness.companion_messages
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3`,
		owner, conversation, id).Scan(&msg.ID, &msg.Role, &sealed, &msg.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return companionMessage{}, ErrNotFound
	}
	if err != nil {
		return companionMessage{}, err
	}
	plain, err := s.cipher.Open(companionMessageAAD(owner, conversation, msg.ID, "text"), sealed)
	if err != nil {
		return companionMessage{}, err
	}
	msg.Text = string(plain)
	return msg, nil
}

// create stores the user message and queues the run in one transaction. A
// rejected run (limit, access, conflict) therefore never leaves an unanswered
// message in the conversation that the next turn would show the model.
func (s *companionRunStore) create(ctx context.Context, key companionKey, messageID, text string, turn companionTurnContext, now time.Time) (companionRun, error) {
	tx, err := s.postgres.db.BeginTx(ctx, nil)
	if err != nil {
		return companionRun{}, err
	}
	defer tx.Rollback()
	if err := lockCompanionWrite(ctx, tx, key.owner); err != nil {
		if errors.Is(err, errCompanionAccountDeleting) {
			return companionRun{}, errCompanionAccess
		}
		return companionRun{}, err
	}

	if err := s.appendMessageTx(ctx, tx, key.owner, key.conversation, messageID, "user", text, nil, now); err != nil {
		return companionRun{}, err
	}
	if _, err := s.enqueueTx(ctx, tx, key, messageID, turn, now); err != nil {
		return companionRun{}, err
	}
	if err := tx.Commit(); err != nil {
		return companionRun{}, err
	}
	return s.read(ctx, key, now)
}

// enqueueTx queues one run inside a transaction. It reports whether the run
// already existed for the same message.
func (s *companionRunStore) enqueueTx(ctx context.Context, tx *sql.Tx, key companionKey, messageID string, turn companionTurnContext, now time.Time) (bool, error) {
	var existingMessage string
	err := tx.QueryRowContext(ctx, `SELECT message_id FROM harness.companion_runs
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND expires_at>$4`,
		key.owner, key.conversation, key.id, now).Scan(&existingMessage)
	switch {
	case err == nil:
		if existingMessage != messageID {
			return false, errCompanionConflict
		}
		return true, nil
	case !errors.Is(err, sql.ErrNoRows):
		return false, err
	}
	var total, active int
	// The active count ignores rows that already outlived their window: a
	// stuck run must never block the next conversation of its owner.
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*), COUNT(*) FILTER (WHERE status IN ('queued','running','waiting')
		AND NOT (status='waiting' AND updated_at<$3)
		AND NOT (status='running' AND lease_until IS NOT NULL AND lease_until<$4))
		FROM harness.companion_runs WHERE owner_id=$1 AND expires_at>$2`,
		key.owner, now, now.Add(-companionRunWaitWindow), now.Add(-companionRunLeaseGrace)).Scan(&total, &active); err != nil {
		return false, err
	}
	if total >= companionMaxStoredRuns || active >= companionMaxActiveRuns {
		return false, errCompanionLimit
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM harness.companion_runs WHERE owner_id=$1 AND expires_at<=$2`,
		key.owner, now); err != nil {
		return false, err
	}
	seed, err := json.Marshal(companionCheckpoint{Context: turn, Trace: []companionTrace{}, Sources: []string{}})
	if err != nil {
		return false, err
	}
	sealedSeed, err := s.cipher.Seal(key.aad("checkpoint"), seed)
	if err != nil {
		return false, err
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO harness.companion_runs
		(owner_id, conversation_id, id, message_id, status, phase, checkpoint_enc, created_at, updated_at, expires_at)
		VALUES ($1,$2,$3,$4,'queued','queued',$5,$6,$6,$7)`,
		key.owner, key.conversation, key.id, messageID, sealedSeed, now, now.Add(companionRunRetention)); err != nil {
		return false, err
	}
	return false, nil
}

const companionRunColumns = `conversation_id, id, message_id, status, phase, failure, tool_calls, checkpoint_enc, result_enc`

func (s *companionRunStore) read(ctx context.Context, key companionKey, now time.Time) (companionRun, error) {
	row := s.postgres.db.QueryRowContext(ctx, `SELECT `+companionRunColumns+`
		FROM harness.companion_runs
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND expires_at>$4`,
		key.owner, key.conversation, key.id, now)
	return s.scan(key, row)
}

type companionScanner interface{ Scan(...any) error }

func (s *companionRunStore) scan(key companionKey, row companionScanner) (companionRun, error) {
	var run companionRun
	var checkpoint, result []byte
	err := row.Scan(&run.ConversationID, &run.ID, &run.MessageID, &run.Status, &run.Phase,
		&run.Failure, &run.ToolCalls, &checkpoint, &result)
	if errors.Is(err, sql.ErrNoRows) {
		return companionRun{}, ErrNotFound
	}
	if err != nil {
		return companionRun{}, err
	}
	if len(checkpoint) != 0 {
		plain, err := s.cipher.Open(key.aad("checkpoint"), checkpoint)
		if err != nil {
			return companionRun{}, err
		}
		var state companionCheckpoint
		if err := json.Unmarshal(plain, &state); err != nil {
			return companionRun{}, err
		}
		run.Pending = state.Pending
	}
	if len(result) != 0 {
		plain, err := s.cipher.Open(key.aad("result"), result)
		if err != nil {
			return companionRun{}, err
		}
		var reply companionResult
		if err := json.Unmarshal(plain, &reply); err != nil {
			return companionRun{}, err
		}
		run.Result = &reply
	}
	return run, nil
}

// claim hands one queued run to a worker. A run that used up its attempt
// budget is not executed again: it lands in a terminal state, so a stuck run
// can never hold one of the owner's active run slots until it expires.
func (s *companionRunStore) claim(ctx context.Context, now time.Time) (*claimedCompanionRun, error) {
	tx, err := s.postgres.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	var run claimedCompanionRun
	var checkpoint []byte
	err = tx.QueryRowContext(ctx, `SELECT owner_id, conversation_id, id, message_id, attempts, checkpoint_enc
		FROM harness.companion_runs
		WHERE expires_at>$1
		AND (status='queued' OR (status='running' AND lease_until<=$1))
		ORDER BY created_at, owner_id, conversation_id, id
		LIMIT 1 FOR UPDATE SKIP LOCKED`, now).
		Scan(&run.key.owner, &run.key.conversation, &run.key.id, &run.messageID, &run.attempt, &checkpoint)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var previous companionCheckpoint
	if len(checkpoint) > 0 && run.attempt+1 >= companionRunMaxAttempts {
		if plain, err := s.cipher.Open(run.key.aad("checkpoint"), checkpoint); err == nil {
			_ = json.Unmarshal(plain, &previous)
		}
	}
	if run.attempt+1-previous.DeviceResumes >= companionRunMaxAttempts {
		if _, err := tx.ExecContext(ctx, `UPDATE harness.companion_runs
			SET status='failed', phase='finished', failure='attempt_budget', attempts=$4,
			    lease_until=NULL, checkpoint_enc=NULL, updated_at=$5
			WHERE (owner_id,conversation_id,id)=($1,$2,$3)`,
			run.key.owner, run.key.conversation, run.key.id, run.attempt+1, now); err != nil {
			return nil, err
		}
		if err := tx.Commit(); err != nil {
			return nil, err
		}
		return nil, nil
	}
	if _, err := tx.ExecContext(ctx, `UPDATE harness.companion_runs
		SET status='running', phase=CASE WHEN checkpoint_enc IS NULL THEN 'planning' ELSE phase END,
		    failure='', attempts=$4, lease_until=$5, updated_at=$6
		WHERE (owner_id,conversation_id,id)=($1,$2,$3) AND attempts=$7`,
		run.key.owner, run.key.conversation, run.key.id, run.attempt+1,
		now.Add(companionRunLease), now, run.attempt); err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	run.attempt++
	state := &companionCheckpoint{}
	if len(checkpoint) != 0 {
		plain, err := s.cipher.Open(run.key.aad("checkpoint"), checkpoint)
		if err != nil {
			return nil, s.finish(ctx, run, now, "failed", "checkpoint_unavailable", nil)
		}
		if err := json.Unmarshal(plain, state); err != nil {
			return nil, s.finish(ctx, run, now, "failed", "checkpoint_unavailable", nil)
		}
	}
	run.checkpoint = state
	return &run, nil
}

// reapAbandoned fails the runs nobody works on anymore. A run that waits
// longer than the wait window for a device answer, or whose lease expired
// beyond the grace period, can never make progress. It is failed instead of
// holding one of the owner's active run slots until it expires.
func (s *companionRunStore) reapAbandoned(ctx context.Context, now time.Time) error {
	_, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.companion_runs
		SET status='failed', phase='finished', failure='abandoned', lease_until=NULL, checkpoint_enc=NULL, updated_at=$1
		WHERE expires_at>$1
		AND ((status='waiting' AND updated_at<$2)
		  OR (status='running' AND lease_until IS NOT NULL AND lease_until<$3))`,
		now, now.Add(-companionRunWaitWindow), now.Add(-companionRunLeaseGrace))
	return err
}

func (s *companionRunStore) pruneExpired(ctx context.Context, now time.Time) error {
	_, err := s.postgres.db.ExecContext(ctx, `WITH expired AS (
  SELECT owner_id, conversation_id, id FROM harness.companion_runs
  WHERE expires_at<=$1 ORDER BY expires_at LIMIT 500 FOR UPDATE SKIP LOCKED
 ) DELETE FROM harness.companion_runs AS run USING expired
 WHERE (run.owner_id, run.conversation_id, run.id) = (expired.owner_id, expired.conversation_id, expired.id)`, now)
	return err
}

// A claim is fenced by attempt number and lease in the same SQL statement.
const companionClaimWhere = `(owner_id,conversation_id,id)=($1,$2,$3) AND attempts=$4
	AND lease_until>$5 AND expires_at>$5 AND status='running'`

// leaseDeadline returns the expiry of the lease of a claimed run. A run whose
// claim was taken over by another worker, or whose run already expired, has no
// lease: the zero time tells the caller to stop working on it.
func (s *companionRunStore) leaseDeadline(ctx context.Context, run claimedCompanionRun, now time.Time) (time.Time, error) {
	var deadline sql.NullTime
	err := s.postgres.db.QueryRowContext(ctx, `SELECT lease_until FROM harness.companion_runs
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND attempts=$4 AND status='running'
		AND expires_at>$5`,
		run.key.owner, run.key.conversation, run.key.id, run.attempt, now).Scan(&deadline)
	if errors.Is(err, sql.ErrNoRows) {
		return time.Time{}, nil
	}
	if err != nil {
		return time.Time{}, err
	}
	if !deadline.Valid {
		return time.Time{}, nil
	}
	return deadline.Time.UTC(), nil
}

// renew extends the lease of a claimed run. The update is fenced by the claim
// predicate, so a run whose claim was lost is never renewed.
func (s *companionRunStore) renew(ctx context.Context, run claimedCompanionRun, now time.Time) (bool, error) {
	result, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.companion_runs
		SET lease_until=$6, updated_at=$7 WHERE `+companionClaimWhere,
		run.key.owner, run.key.conversation, run.key.id, run.attempt, now,
		now.Add(companionRunLease), now)
	if err != nil {
		return false, err
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return false, err
	}
	return affected == 1, nil
}

func (s *companionRunStore) save(ctx context.Context, run claimedCompanionRun, now time.Time, phase string, state companionCheckpoint) error {
	payload, err := json.Marshal(state)
	if err != nil {
		return err
	}
	sealed, err := s.cipher.Seal(run.key.aad("checkpoint"), payload)
	if err != nil {
		return err
	}
	result, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.companion_runs
		SET phase=$6, model_rounds=$7, tool_calls=$8, checkpoint_enc=$9, updated_at=$5
		WHERE `+companionClaimWhere,
		run.key.owner, run.key.conversation, run.key.id, run.attempt, now, phase,
		state.Rounds, state.ToolCalls, sealed)
	if err != nil {
		return err
	}
	if affected, err := result.RowsAffected(); err != nil {
		return err
	} else if affected != 1 {
		return errCompanionLease
	}
	return nil
}

// wait parks a run until the device answers the pending tool call.
func (s *companionRunStore) wait(ctx context.Context, run claimedCompanionRun, now time.Time, state companionCheckpoint) error {
	payload, err := json.Marshal(state)
	if err != nil {
		return err
	}
	sealed, err := s.cipher.Seal(run.key.aad("checkpoint"), payload)
	if err != nil {
		return err
	}
	result, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.companion_runs
		SET status='waiting', phase='waiting', failure='', model_rounds=$6, tool_calls=$7,
		    checkpoint_enc=$8, lease_until=NULL, updated_at=$5
		WHERE `+companionClaimWhere,
		run.key.owner, run.key.conversation, run.key.id, run.attempt, now,
		state.Rounds, state.ToolCalls, sealed)
	if err != nil {
		return err
	}
	if affected, err := result.RowsAffected(); err != nil {
		return err
	} else if affected != 1 {
		return errCompanionLease
	}
	return nil
}

func (s *companionRunStore) finish(ctx context.Context, run claimedCompanionRun, now time.Time, status, failure string, reply *companionResult) error {
	var sealed []byte
	if reply != nil {
		payload, err := json.Marshal(reply)
		if err != nil {
			return err
		}
		if sealed, err = s.cipher.Seal(run.key.aad("result"), payload); err != nil {
			return err
		}
	}
	tx, err := s.postgres.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := lockCompanionWrite(ctx, tx, run.key.owner); err != nil {
		return err
	}
	result, err := tx.ExecContext(ctx, `UPDATE harness.companion_runs
		SET status=$6, phase='finished', failure=$7, result_enc=$8, checkpoint_enc=NULL, lease_until=NULL, updated_at=$5
		WHERE `+companionClaimWhere,
		run.key.owner, run.key.conversation, run.key.id, run.attempt, now, status, failure, sealed)
	if err != nil {
		return err
	}
	if affected, err := result.RowsAffected(); err != nil {
		return err
	} else if affected != 1 {
		return errCompanionLease
	}
	if reply != nil && !reply.readPrivateRecords() {
		if err := s.appendMessageTx(ctx, tx, run.key.owner, run.key.conversation,
			companionAssistantMessageID(run.key.id), "assistant", reply.Reply, nil, now); err != nil {
			return err
		}
		if _, err = tx.ExecContext(ctx, `UPDATE harness.companion_messages SET reply_to=$4 WHERE owner_id=$1 AND conversation_id=$2 AND id=$3`,
			run.key.owner, run.key.conversation, companionAssistantMessageID(run.key.id), run.messageID); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *companionRunStore) cancel(ctx context.Context, key companionKey, now time.Time) (companionRun, error) {
	if _, err := s.postgres.db.ExecContext(ctx, `UPDATE harness.companion_runs
		SET status='cancelled', phase='finished', failure='', updated_at=$4, lease_until=NULL,
		    checkpoint_enc=NULL, result_enc=NULL
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND expires_at>$4
		AND status IN ('queued','running','waiting')`,
		key.owner, key.conversation, key.id, now); err != nil {
		return companionRun{}, err
	}
	return s.read(ctx, key, now)
}

// submitDeviceResult appends one device tool result to a waiting run and
// requeues it. A mismatched call id or a run that is not waiting is a conflict.
func (s *companionRunStore) submitDeviceResult(ctx context.Context, key companionKey, callID, name string, result json.RawMessage, now time.Time) (companionRun, error) {
	tx, err := s.postgres.db.BeginTx(ctx, nil)
	if err != nil {
		return companionRun{}, err
	}
	defer tx.Rollback()
	var status string
	var checkpoint []byte
	err = tx.QueryRowContext(ctx, `SELECT status, checkpoint_enc FROM harness.companion_runs
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND expires_at>$4
		FOR UPDATE`, key.owner, key.conversation, key.id, now).Scan(&status, &checkpoint)
	if errors.Is(err, sql.ErrNoRows) {
		return companionRun{}, ErrNotFound
	}
	if err != nil {
		return companionRun{}, err
	}
	if status != "waiting" || len(checkpoint) == 0 {
		return companionRun{}, errCompanionConflict
	}
	plain, err := s.cipher.Open(key.aad("checkpoint"), checkpoint)
	if err != nil {
		return companionRun{}, err
	}
	var state companionCheckpoint
	if err := json.Unmarshal(plain, &state); err != nil {
		return companionRun{}, err
	}
	if state.Pending == nil || state.Pending.CallID != callID || state.Pending.Name != name {
		return companionRun{}, errCompanionConflict
	}
	state.acceptDeviceReceipt(result, now)
	payload, err := json.Marshal(state)
	if err != nil {
		return companionRun{}, err
	}
	sealed, err := s.cipher.Seal(key.aad("checkpoint"), payload)
	if err != nil {
		return companionRun{}, err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE harness.companion_runs
		SET status='queued', phase='tools', failure='', checkpoint_enc=$5, updated_at=$4
		WHERE owner_id=$1 AND conversation_id=$2 AND id=$3 AND expires_at>$4`,
		key.owner, key.conversation, key.id, now, sealed); err != nil {
		return companionRun{}, err
	}
	if err := tx.Commit(); err != nil {
		return companionRun{}, err
	}
	return s.read(ctx, key, now)
}

// A private result can only inform local recall and the answer. Freeze the
// narrower tool catalog before saving so crash recovery cannot reopen egress.
func (state *companionCheckpoint) recordDeviceReceipt(name string, result json.RawMessage) {
	if name == "list_saved_places" || name == "get_travel_preferences" || name == "check_visit_history" || name == tripPace || name == tripRead {
		state.Context.PrivateEvidence = true
	}
	if name == "list_saved_places" || name == "recall_memory" {
		state.Context.PrivateRecords = true
	}
	if name == "recall_memory" && state.Context.CatalogVersion >= 2 {
		state.Context.PrivateEvidence = true
	} else if name == "recall_memory" {
		state.Context.DeviceTools = []string{name}
		if len(state.Transcript) > 0 && state.Transcript[0].Role == "system" {
			state.Transcript[0].Content = companionSystemPrompt(state.Context, nil, []string{name})
		}
	}
	var receipt struct {
		Display string `json:"display"`
		Status  string `json:"status"`
	}
	_ = json.Unmarshal(result, &receipt)
	// Keep every receipt in the transcript. A failed follow-up leg must not
	// replace the most recent complete route on the device card.
	if name == "plan_route" && receipt.Status == "ok" {
		if state.Cards == nil {
			state.Cards = &companionCards{}
		}
		state.Cards.Route = append(json.RawMessage(nil), result...)
	}
	for i := len(state.Trace) - 1; i >= 0; i-- {
		call := &state.Trace[i]
		if call.Name != name || call.Status != "waiting" {
			continue
		}
		call.LocationAnswered = name == locationTool && receipt.Status == "ok" && receipt.Display == "position_found"
		switch receipt.Status {
		case "ok", "denied", "error", "unavailable", "partial":
			call.Status = receipt.Status
		default:
			call.Status = "returned"
		}
		break
	}
}
