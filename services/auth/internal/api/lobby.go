package api

// Server-brokered character lobby (#234).
//
// The game token is exchanged once for a short-lived opaque lobby token. The
// game server presents that token while the player lists, creates, selects,
// deletes, and finally enters. The Godot client never sees the token, the
// account session, or the portal URL. All character validation stays in
// character.Service.

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"net/http"
	"sync"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/gamesession"
)

const lobbyTTL = 5 * time.Minute

var errInvalidLobbyToken = errors.New("lobby token is invalid or expired")

type lobbyEntry struct {
	accountID int64
	sessionID int64
	expiresAt time.Time
}

type lobbyStore struct {
	mu      sync.Mutex
	entries map[string]lobbyEntry
}

func newLobbyStore() *lobbyStore {
	return &lobbyStore{entries: map[string]lobbyEntry{}}
}

func (s *lobbyStore) issue(accountID, sessionID int64) (string, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	token := base64.RawURLEncoding.EncodeToString(raw)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(time.Now())
	s.entries[token] = lobbyEntry{
		accountID: accountID,
		sessionID: sessionID,
		expiresAt: time.Now().Add(lobbyTTL),
	}
	return token, nil
}

func (s *lobbyStore) resolve(token string) (lobbyEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(time.Now())
	entry, ok := s.entries[token]
	if !ok || time.Now().After(entry.expiresAt) {
		return lobbyEntry{}, errInvalidLobbyToken
	}
	return entry, nil
}

func (s *lobbyStore) revoke(token string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.entries, token)
}

func (s *lobbyStore) revokeAccount(accountID int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for token, entry := range s.entries {
		if entry.accountID == accountID {
			delete(s.entries, token)
		}
	}
}

func (s *lobbyStore) revokeAll() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.entries = map[string]lobbyEntry{}
}

func (s *lobbyStore) pruneLocked(now time.Time) {
	for token, entry := range s.entries {
		if now.After(entry.expiresAt) {
			delete(s.entries, token)
		}
	}
}

type lobbyOpenRequest struct {
	GameToken string `json:"game_token"`
	Protocol  int    `json:"protocol"`
	ServerID  string `json:"server_id"`
}

type lobbyResponse struct {
	Status     string              `json:"status"`
	Characters []characterResponse `json:"characters"`
	SelectedID int64               `json:"selected_id"`
	Limit      int                 `json:"limit"`
	LobbyToken string              `json:"lobby_token,omitempty"`
	AccountID  int64               `json:"account_id,omitempty"`
}

type lobbyEnterRequest struct {
	CharacterID int64  `json:"character_id"`
	Protocol    int    `json:"protocol"`
	ServerID    string `json:"server_id"`
}

// openLobby consumes the single-use game token and returns an authenticated
// lobby plus the account's roster. A stale protocol is rejected before the
// token is consumed.
func (h *handler) openLobby(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	var request lobbyOpenRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if request.Protocol != gamesession.ProtocolVersion {
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "incompatible_protocol",
			Error:  "game protocol is incompatible with this service",
		})
		return
	}
	if h.game == nil || h.characters == nil {
		writeJSON(w, http.StatusServiceUnavailable, errorResponse{
			Status: "error",
			Error:  "character lobby is not configured",
		})
		return
	}
	principal, err := h.service.ConsumeGameToken(r.Context(), request.GameToken)
	if err != nil {
		h.writeError(w, r, "game-lobby-open", err)
		return
	}
	token, err := h.lobbies.issue(principal.AccountID, principal.SessionID)
	if err != nil {
		h.writeError(w, r, "game-lobby-open", err)
		return
	}
	response, err := h.lobbyState(r.Context(), principal.AccountID)
	if err != nil {
		h.writeError(w, r, "game-lobby-list", err)
		return
	}
	response.LobbyToken = token
	response.AccountID = principal.AccountID
	writeJSON(w, http.StatusOK, response)
}

// listLobby returns the current roster for an authenticated lobby.
func (h *handler) listLobby(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	entry, ok := h.authorizeLobby(w, r)
	if !ok {
		return
	}
	response, err := h.lobbyState(r.Context(), entry.accountID)
	if err != nil {
		h.writeError(w, r, "game-lobby-list", err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

func (h *handler) createLobbyCharacter(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	entry, ok := h.authorizeLobby(w, r)
	if !ok {
		return
	}
	var request characterRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	created, err := h.characters.Create(r.Context(), entry.accountID, request.Name, request.BodyColor)
	if err != nil {
		h.writeError(w, r, "game-lobby-create", err)
		return
	}
	// Creating a character selects it so the player can enter immediately.
	if _, err := h.characters.Select(r.Context(), entry.accountID, created.ID); err != nil {
		h.writeError(w, r, "game-lobby-create", err)
		return
	}
	response, err := h.lobbyState(r.Context(), entry.accountID)
	if err != nil {
		h.writeError(w, r, "game-lobby-create", err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

func (h *handler) selectLobbyCharacter(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	entry, ok := h.authorizeLobby(w, r)
	if !ok {
		return
	}
	var request characterIDRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if _, err := h.characters.Select(r.Context(), entry.accountID, request.CharacterID); err != nil {
		h.writeError(w, r, "game-lobby-select", err)
		return
	}
	response, err := h.lobbyState(r.Context(), entry.accountID)
	if err != nil {
		h.writeError(w, r, "game-lobby-select", err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

func (h *handler) deleteLobbyCharacter(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	entry, ok := h.authorizeLobby(w, r)
	if !ok {
		return
	}
	var request characterDeleteRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if _, err := h.characters.Delete(
		r.Context(), entry.accountID, request.CharacterID, request.Name,
	); err != nil {
		h.writeError(w, r, "game-lobby-delete", err)
		return
	}
	response, err := h.lobbyState(r.Context(), entry.accountID)
	if err != nil {
		h.writeError(w, r, "game-lobby-delete", err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

// enterLobby consumes the lobby token and attaches the chosen character. A
// reused or expired token is refused with a stable code.
func (h *handler) enterLobby(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	var request lobbyEnterRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if request.Protocol != gamesession.ProtocolVersion {
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "incompatible_protocol",
			Error:  "game protocol is incompatible with this service",
		})
		return
	}
	token := presentedToken(w, r)
	entry, err := h.lobbies.resolve(token)
	if err != nil {
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_lobby_token",
			Error:  "lobby token is invalid or expired",
		})
		return
	}
	// Choosing a character from the screen also persists the account's saved
	// selection. The lobby token is revoked only after a successful attach so a
	// transient character_online refusal can be retried without relaunching.
	if request.CharacterID > 0 {
		if _, err := h.characters.Select(r.Context(), entry.accountID, request.CharacterID); err != nil {
			h.writeError(w, r, "game-lobby-enter", err)
			return
		}
	}
	session, err := h.game.Enter(r.Context(), gamesession.EnterRequest{
		AccountID:   entry.accountID,
		SessionID:   entry.sessionID,
		CharacterID: request.CharacterID,
		Protocol:    request.Protocol,
		ServerID:    request.ServerID,
	})
	if err != nil {
		h.writeError(w, r, "game-lobby-enter", err)
		return
	}
	h.lobbies.revoke(token)
	writeJSON(w, http.StatusOK, gameEnterResponse{
		Status:    "entered",
		Token:     session.Token,
		ExpiresAt: formatTime(session.ExpiresAt),
		AccountID: session.AccountID,
		SessionID: entry.sessionID,
		Character: gameCharacterDTO(session.Character),
	})
}

func (h *handler) authorizeLobby(w http.ResponseWriter, r *http.Request) (lobbyEntry, bool) {
	entry, err := h.lobbies.resolve(presentedToken(w, r))
	if err != nil {
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_lobby_token",
			Error:  "lobby token is invalid or expired",
		})
		return lobbyEntry{}, false
	}
	return entry, true
}

func (h *handler) lobbyState(ctx context.Context, accountID int64) (lobbyResponse, error) {
	roster, err := h.characters.List(ctx, accountID)
	if err != nil {
		return lobbyResponse{}, err
	}
	characters := make([]characterResponse, 0, len(roster.Characters))
	for _, value := range roster.Characters {
		characters = append(characters, characterDTO(value))
	}
	return lobbyResponse{
		Status:     "ok",
		Characters: characters,
		SelectedID: roster.SelectedID,
		Limit:      roster.Limit,
	}, nil
}
