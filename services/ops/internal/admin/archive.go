package admin

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// ArchiveRecord is one public dead-archive row. It intentionally contains no
// email, account id, or other private field. CharacterID is the internal
// idempotency receipt and is visible to operators for support, never over the
// public archive endpoint.
type ArchiveRecord struct {
	ID          int64     `json:"id"`
	Name        string    `json:"name"`
	DiedAt      time.Time `json:"died_at"`
	CharacterID *int64    `json:"character_id,omitempty"`
}

// Archive lists the public dead archive, newest death first, bounded by the
// same 50-record cap the schema enforces.
func (s *Store) Archive(ctx context.Context, actor string, limit int) ([]ArchiveRecord, error) {
	if limit <= 0 || limit > 50 {
		limit = 50
	}
	records := make([]ArchiveRecord, 0, limit)
	err := s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "archive.list", "dead_archive", "all", false, false)
		if err != nil {
			return err
		}
		rows, err := conn.QueryContext(ctx, `
SELECT id, name, died_at, character_id
FROM dead_characters
ORDER BY died_at DESC, id DESC
LIMIT ?`, limit)
		if err != nil {
			return fmt.Errorf("list dead archive: %w", err)
		}
		defer rows.Close()
		for rows.Next() {
			var (
				record      ArchiveRecord
				diedAt      string
				characterID sql.NullInt64
			)
			if err := rows.Scan(&record.ID, &record.Name, &diedAt, &characterID); err != nil {
				return fmt.Errorf("read dead archive row: %w", err)
			}
			parsed, err := parseTimestamp(diedAt)
			if err != nil {
				return fmt.Errorf("parse death time: %w", err)
			}
			record.DiedAt = parsed
			if characterID.Valid {
				value := characterID.Int64
				record.CharacterID = &value
			}
			records = append(records, record)
		}
		if err := rows.Err(); err != nil {
			return fmt.Errorf("list dead archive: %w", err)
		}
		return s.audit(ctx, conn, grant.Email, grant.Role, "archive.list", "dead_archive", "all",
			ResultOK, fmt.Sprintf("returned %d records", len(records)))
	})
	return records, err
}

// ArchiveShow returns one archive record by numeric id or by exact display
// name. A name lookup returns the newest record when a name appears more than
// once over the server's lifetime.
func (s *Store) ArchiveShow(ctx context.Context, actor, query string) (ArchiveRecord, error) {
	query = strings.TrimSpace(query)
	if query == "" {
		return ArchiveRecord{}, errors.New("archive show requires an id or name")
	}
	var record ArchiveRecord
	err := s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "archive.show", "dead_archive", query, false, false)
		if err != nil {
			return err
		}
		var rows *sql.Rows
		if id, parseErr := strconv.ParseInt(query, 10, 64); parseErr == nil && id > 0 {
			rows, err = conn.QueryContext(ctx, `
SELECT id, name, died_at, character_id FROM dead_characters WHERE id = ?`, id)
		} else {
			rows, err = conn.QueryContext(ctx, `
SELECT id, name, died_at, character_id
FROM dead_characters
WHERE name = ? COLLATE NOCASE
ORDER BY died_at DESC, id DESC
LIMIT 1`, query)
		}
		if err != nil {
			return fmt.Errorf("read dead archive row: %w", err)
		}
		defer rows.Close()
		if !rows.Next() {
			if err := rows.Err(); err != nil {
				return fmt.Errorf("read dead archive row: %w", err)
			}
			_ = s.audit(ctx, conn, grant.Email, grant.Role, "archive.show", "dead_archive", query,
				ResultFailed, "record not found")
			return keepAudit(errors.New("dead archive record not found"))
		}
		var (
			diedAt      string
			characterID sql.NullInt64
		)
		if err := rows.Scan(&record.ID, &record.Name, &diedAt, &characterID); err != nil {
			return fmt.Errorf("read dead archive row: %w", err)
		}
		parsed, err := parseTimestamp(diedAt)
		if err != nil {
			return fmt.Errorf("parse death time: %w", err)
		}
		record.DiedAt = parsed
		if characterID.Valid {
			value := characterID.Int64
			record.CharacterID = &value
		}
		return s.audit(ctx, conn, grant.Email, grant.Role, "archive.show", "dead_archive", query,
			ResultOK, fmt.Sprintf("id=%d name=%s", record.ID, record.Name))
	})
	return record, err
}
