package admin

import (
	"context"
	"database/sql"
	"fmt"
)

// TownResetReport is the CLI-visible result of clearing the durable town
// timeline. The game server restores a fresh default town when the row is
// absent.
type TownResetReport struct {
	Status           string `json:"status"`
	Key              string `json:"key"`
	Cleared          bool   `json:"cleared"`
	PreviousBytes    int    `json:"previous_bytes"`
	PlayersKnown     bool   `json:"players_known"`
	ConnectedPlayers int    `json:"connected_players"`
	Forced           bool   `json:"forced"`
}

// ResetTown deletes the durable town_timeline row. It refuses when players are
// connected or the connected count is unknown unless force is set. The caller
// supplies the game admin probe result so the policy stays testable without a
// live server.
func (s *Store) ResetTown(
	ctx context.Context,
	actor string,
	force bool,
	playersKnown bool,
	connectedPlayers int,
) (TownResetReport, error) {
	report := TownResetReport{
		Key:              "town_timeline",
		PlayersKnown:     playersKnown,
		ConnectedPlayers: connectedPlayers,
		Forced:           force,
	}
	err := s.writeTx(ctx, func(conn *sql.Conn) error {
		grant, err := s.authorize(ctx, conn, actor, "town.reset", "town_state", report.Key, false, false)
		if err != nil {
			return err
		}
		if !force && (!playersKnown || connectedPlayers > 0) {
			reason := "players connected"
			if !playersKnown {
				reason = "connected player count is unknown"
			}
			_ = s.audit(ctx, conn, grant.Email, grant.Role, "town.reset", "town_state", report.Key,
				ResultDenied, reason)
			return keepAudit(ErrTownOccupied)
		}

		var value string
		err = conn.QueryRowContext(ctx,
			`SELECT value FROM world_state WHERE key = ?`, report.Key,
		).Scan(&value)
		switch {
		case err == nil:
			report.PreviousBytes = len(value)
		case err == sql.ErrNoRows:
			report.PreviousBytes = 0
		default:
			return fmt.Errorf("read town state: %w", err)
		}

		result, err := conn.ExecContext(ctx, `DELETE FROM world_state WHERE key = ?`, report.Key)
		if err != nil {
			return fmt.Errorf("clear town state: %w", err)
		}
		affected, _ := result.RowsAffected()
		report.Cleared = affected > 0
		report.Status = "reset"
		detail := fmt.Sprintf("cleared=%t previous_bytes=%d players_known=%t connected=%d forced=%t",
			report.Cleared, report.PreviousBytes, report.PlayersKnown, report.ConnectedPlayers, force)
		return s.audit(ctx, conn, grant.Email, grant.Role, "town.reset", "town_state", report.Key,
			ResultOK, detail)
	})
	return report, err
}
