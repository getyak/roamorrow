package dailybrief

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"strings"
	"time"
)

type Store struct {
	DB *sql.DB
}

const scheduleFields = "id::text, local_time, time_zone, destination, include_footprints, notify, enabled, revision, next_run_at"
const reportFields = "id::text, coalesce(schedule_id::text, ''), local_date::text, time_zone, destination, content, created_at"
const activeScheduleLimit = 10
const retainedScheduleLimit = 50

type scanner interface {
	Scan(...any) error
}

func scheduleFrom(row scanner) (Schedule, error) {
	var result Schedule
	var next sql.NullTime
	err := row.Scan(&result.ID, &result.LocalTime, &result.TimeZone, &result.Destination,
		&result.IncludeFootprints, &result.Notify, &result.Enabled, &result.Revision, &next)
	if next.Valid {
		value := next.Time.UTC()
		result.NextRunAt = &value
	}
	return result, err
}

func reportFrom(row scanner) (Report, error) {
	var report Report
	err := row.Scan(&report.ID, &report.ScheduleID, &report.LocalDate, &report.TimeZone,
		&report.Destination, &report.Content, &report.CreatedAt)
	report.CreatedAt = report.CreatedAt.UTC()
	if errors.Is(err, sql.ErrNoRows) {
		err = ErrNotFound
	}
	return report, err
}

func (s Store) ListSchedules(ctx context.Context, owner string) ([]Schedule, error) {
	rows, err := s.DB.QueryContext(ctx, `SELECT `+scheduleFields+`
		FROM harness.daily_brief_schedules WHERE owner_id=$1 AND deleted_at IS NULL
		ORDER BY enabled DESC, local_time, id`, owner)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	schedules := make([]Schedule, 0)
	for rows.Next() {
		schedule, err := scheduleFrom(rows)
		if err != nil {
			return nil, err
		}
		schedules = append(schedules, schedule)
	}
	return schedules, rows.Err()
}

func (s Store) SaveSchedule(ctx context.Context, owner, id string, expected int64, settings Settings, now time.Time) (Schedule, error) {
	if !ValidID(id) || expected < 0 || owner == "" {
		return Schedule{}, ErrInvalid
	}
	settings, err := ValidateSettings(settings)
	if err != nil {
		return Schedule{}, err
	}
	var next *time.Time
	if settings.Enabled {
		value, err := NextRunAt(settings, now)
		if err != nil {
			return Schedule{}, err
		}
		next = &value
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return Schedule{}, err
	}
	defer tx.Rollback()
	if err := lockOpenOwner(ctx, tx, owner); err != nil {
		return Schedule{}, err
	}

	current, err := selectSchedule(ctx, tx, owner, id)
	creating := errors.Is(err, sql.ErrNoRows)
	if err != nil && !creating {
		return Schedule{}, err
	}
	if creating && expected != 0 {
		return Schedule{}, ErrNotFound
	}
	if !creating {
		if current.Settings == settings && (current.Revision == expected || current.Revision-1 == expected) {
			return current, tx.Commit()
		}
		if current.Revision != expected {
			return Schedule{}, ErrConflict
		}
	}
	if err := checkScheduleLimits(ctx, tx, owner, creating, settings.Enabled && !current.Enabled); err != nil {
		return Schedule{}, err
	}
	if !creating && next != nil {
		value, err := skipDeliveredDate(ctx, tx, owner, id, settings, *next)
		if err != nil {
			return Schedule{}, err
		}
		next = &value
	}
	var result Schedule
	if creating {
		result, err = scheduleFrom(tx.QueryRowContext(ctx, `INSERT INTO harness.daily_brief_schedules
			(owner_id,id,local_time,time_zone,destination,include_footprints,notify,enabled,next_run_at)
			VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)
			ON CONFLICT (owner_id,id) DO NOTHING RETURNING `+scheduleFields,
			owner, id, settings.LocalTime, settings.TimeZone, settings.Destination,
			settings.IncludeFootprints, settings.Notify, settings.Enabled, next))
		if errors.Is(err, sql.ErrNoRows) {
			return Schedule{}, ErrConflict
		}
	} else {
		result, err = scheduleFrom(tx.QueryRowContext(ctx, `UPDATE harness.daily_brief_schedules
			SET local_time=$3,time_zone=$4,destination=$5,include_footprints=$6,notify=$7,
				enabled=$8,next_run_at=$9,revision=revision+1
			WHERE owner_id=$1 AND id=$2 RETURNING `+scheduleFields,
			owner, id, settings.LocalTime, settings.TimeZone, settings.Destination,
			settings.IncludeFootprints, settings.Notify, settings.Enabled, next))
	}
	if err != nil {
		return Schedule{}, err
	}
	if !creating {
		if err := cancelSuperseded(ctx, tx, owner); err != nil {
			return Schedule{}, err
		}
	}
	return result, tx.Commit()
}

func skipDeliveredDate(ctx context.Context, tx *sql.Tx, owner, id string, settings Settings, next time.Time) (time.Time, error) {
	location, err := loadLocation(settings.TimeZone)
	if err != nil {
		return time.Time{}, err
	}
	var delivered bool
	err = tx.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM harness.daily_brief_occurrences
		WHERE owner_id=$1 AND schedule_id=$2 AND local_date=$3 AND status='completed')`,
		owner, id, next.In(location).Format(time.DateOnly)).Scan(&delivered)
	if err != nil || !delivered {
		return next, err
	}
	return NextRunAt(settings, next)
}

func checkScheduleLimits(ctx context.Context, tx *sql.Tx, owner string, creating, enabling bool) error {
	if !creating && !enabling {
		return nil
	}
	var retained, active int
	err := tx.QueryRowContext(ctx, `SELECT count(*), count(*) FILTER (WHERE enabled)
		FROM harness.daily_brief_schedules WHERE owner_id=$1 AND deleted_at IS NULL`, owner).Scan(&retained, &active)
	if err == nil && (creating && retained >= retainedScheduleLimit || enabling && active >= activeScheduleLimit) {
		return ErrConflict
	}
	return err
}

func (s Store) DeleteSchedule(ctx context.Context, owner, id string, expected int64, now time.Time) error {
	if !ValidID(id) || expected < 1 || owner == "" {
		return ErrInvalid
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := lockOpenOwner(ctx, tx, owner); err != nil {
		return err
	}
	var revision int64
	var deleted sql.NullTime
	err = tx.QueryRowContext(ctx, `SELECT revision,deleted_at FROM harness.daily_brief_schedules
		WHERE owner_id=$1 AND id=$2 FOR UPDATE`, owner, id).Scan(&revision, &deleted)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	}
	if err != nil {
		return err
	}
	if deleted.Valid && revision == expected+1 {
		return tx.Commit()
	}
	if deleted.Valid || revision != expected {
		return ErrConflict
	}
	if _, err := tx.ExecContext(ctx, `UPDATE harness.daily_brief_schedules SET enabled=false,
		next_run_at=NULL,deleted_at=$3,revision=revision+1 WHERE owner_id=$1 AND id=$2`, owner, id, now); err != nil {
		return err
	}
	if err := cancelSuperseded(ctx, tx, owner); err != nil {
		return err
	}
	return tx.Commit()
}

func selectSchedule(ctx context.Context, tx *sql.Tx, owner, id string) (Schedule, error) {
	return scheduleFrom(tx.QueryRowContext(ctx, `SELECT `+scheduleFields+`
		FROM harness.daily_brief_schedules WHERE owner_id=$1 AND id=$2 AND deleted_at IS NULL FOR UPDATE`, owner, id))
}

func cancelSuperseded(ctx context.Context, tx *sql.Tx, owner string) error {
	_, err := tx.ExecContext(ctx, `UPDATE harness.daily_brief_occurrences o SET status='canceled',claim_token=NULL,lease_until=NULL
		FROM harness.daily_brief_schedules s WHERE o.owner_id=$1 AND s.owner_id=o.owner_id AND s.id=o.schedule_id
			AND o.status IN ('pending','running') AND (o.schedule_revision<>s.revision OR NOT s.enabled)`, owner)
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `UPDATE harness.daily_brief_outbox b SET status='skipped',claim_token=NULL,lease_until=NULL
		FROM harness.daily_brief_reports r JOIN harness.daily_brief_schedules s
			ON s.owner_id=r.owner_id AND s.id=r.schedule_id
		WHERE b.owner_id=$1 AND r.owner_id=b.owner_id AND r.id=b.report_id
			AND b.status='pending' AND (b.schedule_revision<>s.revision OR NOT s.enabled OR NOT s.notify)`, owner)
	return err
}

func (s Store) GetReport(ctx context.Context, owner, id string) (Report, error) {
	if owner == "" || !ValidID(id) {
		return Report{}, ErrInvalid
	}
	return reportFrom(s.DB.QueryRowContext(ctx, `SELECT `+reportFields+`
		FROM harness.daily_brief_reports WHERE owner_id=$1 AND id=$2`, owner, id))
}

func (s Store) ListReports(ctx context.Context, owner string, limit int) ([]Report, error) {
	if owner == "" || limit < 1 || limit > 100 {
		return nil, ErrInvalid
	}
	rows, err := s.DB.QueryContext(ctx, `SELECT `+reportFields+`
		FROM harness.daily_brief_reports WHERE owner_id=$1 ORDER BY created_at DESC,id LIMIT $2`, owner, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	reports := make([]Report, 0)
	for rows.Next() {
		report, err := reportFrom(rows)
		if err != nil {
			return nil, err
		}
		reports = append(reports, report)
	}
	return reports, rows.Err()
}

func (s Store) SaveManualReport(ctx context.Context, owner, requestID, localDate, timeZone, destination string, footprints bool, epoch int64, content json.RawMessage, now time.Time) (Report, error) {
	if owner == "" || !ValidID(requestID) || !validContent(content) {
		return Report{}, ErrInvalid
	}
	if _, err := time.Parse(time.DateOnly, localDate); err != nil {
		return Report{}, ErrInvalid
	}
	settings, err := ValidateSettings(Settings{LocalTime: "09:00", TimeZone: timeZone, Destination: destination})
	if err != nil {
		return Report{}, err
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return Report{}, err
	}
	defer tx.Rollback()
	if err := lockCurrentScope(ctx, tx, owner, footprints, epoch); err != nil {
		return Report{}, err
	}
	var existingFootprints bool
	err = tx.QueryRowContext(ctx, `SELECT include_footprints FROM harness.daily_brief_reports
		WHERE owner_id=$1 AND id=$2`, owner, requestID).Scan(&existingFootprints)
	var result Report
	switch {
	case err == nil:
		result, err = reportFrom(tx.QueryRowContext(ctx, `SELECT `+reportFields+`
			FROM harness.daily_brief_reports WHERE owner_id=$1 AND id=$2`, owner, requestID))
		if err == nil && (result.ScheduleID != "" || existingFootprints != footprints ||
			result.TimeZone != settings.TimeZone || result.Destination != settings.Destination) {
			return Report{}, ErrConflict
		}
	case errors.Is(err, sql.ErrNoRows):
		result, err = reportFrom(tx.QueryRowContext(ctx, `INSERT INTO harness.daily_brief_reports
			(owner_id,id,local_date,time_zone,destination,include_footprints,content,created_at)
			VALUES($1,$2,$3,$4,$5,$6,$7,$8) RETURNING `+reportFields,
			owner, requestID, localDate, settings.TimeZone, settings.Destination, footprints, string(content), now))
	}
	if err != nil {
		return Report{}, err
	}
	return result, tx.Commit()
}

func validContent(content json.RawMessage) bool {
	trimmed := strings.TrimSpace(string(content))
	return len(content) <= 64<<10 && strings.HasPrefix(trimmed, "{") && json.Valid(content)
}
