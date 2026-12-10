// Package api exposes the public auth/portal account HTTP operations.
//
// Handlers are thin: they parse JSON, call account.Service, and map errors to
// stable status codes and generic messages. They never log request bodies,
// passwords, join codes, verification tokens, or email addresses.
package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"math"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/character"
	"github.com/bestusecase/rpg-godot/services/auth/internal/gamesession"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
	"github.com/bestusecase/rpg-godot/services/auth/internal/townstate"
)

const maxBodyBytes = 16 << 10

const (
	registerAcceptedMessage = "Registration accepted. If the address can be registered, a verification email is on its way."
	registerDelayedMessage  = "Registration accepted, but the verification email could not be sent yet. Try resend later."
	resendAcceptedMessage   = "If that address belongs to an unverified account, a verification email is on its way."
	resendDelayedMessage    = "The request was accepted, but email delivery is delayed. Try resend later."
	resetRequestMessage     = "If that address belongs to an account, a password-reset email is on its way."
)

type handler struct {
	service    *account.Service
	characters *character.Service
	game       *gamesession.Service
	town       *townstate.Service
	logger     *slog.Logger
	reporter   ErrorReporter
}

// ErrorReporter is the alert seam for unexpected handler failures. A nil
// reporter keeps library and test construction unchanged.
type ErrorReporter interface {
	Report(ctx context.Context, operation string, err error)
}

// New returns the account, character, game-session, and town-state API mux.
// Mount it at /api/v1/ on the portal mux. Character endpoints authenticate
// through the account session service before touching roster rows. Game entry
// consumes a single-use handoff token before any character state is attached.
// Town-state endpoints are service-internal: the auth listener is loopback-only
// and only the dedicated game server calls them.
func New(
	service *account.Service,
	characters *character.Service,
	game *gamesession.Service,
	town *townstate.Service,
	logger *slog.Logger,
	reporters ...ErrorReporter,
) http.Handler {
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	var reporter ErrorReporter
	if len(reporters) > 0 {
		reporter = reporters[0]
	}
	h := &handler{
		service: service, characters: characters, game: game, town: town,
		logger: logger, reporter: reporter,
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/api/v1/register", h.register)
	mux.HandleFunc("/api/v1/verify", h.verify)
	mux.HandleFunc("/api/v1/resend", h.resend)
	mux.HandleFunc("/api/v1/reset-request", h.resetRequest)
	mux.HandleFunc("/api/v1/reset-complete", h.resetComplete)
	mux.HandleFunc("/api/v1/login", h.login)
	mux.HandleFunc("/api/v1/logout", h.logout)
	mux.HandleFunc("/api/v1/session", h.session)
	mux.HandleFunc("/api/v1/session/validate", h.session)
	mux.HandleFunc("/api/v1/game-token", h.issueGameToken)
	mux.HandleFunc("/api/v1/game-token/consume", h.consumeGameToken)
	mux.HandleFunc("/api/v1/characters/list", h.listCharacters)
	mux.HandleFunc("/api/v1/characters/create", h.createCharacter)
	mux.HandleFunc("/api/v1/characters/select", h.selectCharacter)
	mux.HandleFunc("/api/v1/characters/delete", h.deleteCharacter)
	mux.HandleFunc("/api/v1/game/enter", h.enterGame)
	mux.HandleFunc("/api/v1/game/save", h.saveGame)
	mux.HandleFunc("/api/v1/game/switch", h.switchGame)
	mux.HandleFunc("/api/v1/game/leave", h.leaveGame)
	mux.HandleFunc("/api/v1/game/death", h.dieGame)
	mux.HandleFunc("/api/v1/game/town/load", h.loadTown)
	mux.HandleFunc("/api/v1/game/town/save", h.saveTown)
	// The dead archive is public: it carries only a display name and death
	// time, so any player (or prospective player) may read it without a
	// session. Both paths share one handler for launcher and documentation
	// convenience.
	mux.HandleFunc("/api/v1/archive", h.listArchive)
	mux.HandleFunc("/api/v1/archive/list", h.listArchive)
	return mux
}

type registerRequest struct {
	Email    string `json:"email"`
	Password string `json:"password"`
	JoinCode string `json:"join_code"`
}

type registerResponse struct {
	Status   string `json:"status"`
	Delivery string `json:"delivery"`
	Message  string `json:"message"`
}

type verifyRequest struct {
	Token string `json:"token"`
}

type verifyResponse struct {
	Status  string `json:"status"`
	Message string `json:"message"`
}

type resendRequest struct {
	Email string `json:"email"`
}

type resendResponse struct {
	Status   string `json:"status"`
	Delivery string `json:"delivery"`
	Message  string `json:"message"`
}

type resetRequest struct {
	Email string `json:"email"`
}

type resetRequestResponse struct {
	Status  string `json:"status"`
	Message string `json:"message"`
}

type resetCompleteRequest struct {
	Token    string `json:"token"`
	Password string `json:"password"`
}

type resetCompleteResponse struct {
	Status  string `json:"status"`
	Message string `json:"message"`
}

type loginRequest struct {
	Email    string `json:"email"`
	Password string `json:"password"`
}

type loginResponse struct {
	Status    string `json:"status"`
	Token     string `json:"token"`
	ExpiresAt string `json:"expires_at"`
	AccountID int64  `json:"account_id"`
	Email     string `json:"email"`
	SessionID int64  `json:"session_id"`
}

type logoutResponse struct {
	Status  string `json:"status"`
	Message string `json:"message"`
}

type sessionResponse struct {
	Status    string `json:"status"`
	AccountID int64  `json:"account_id"`
	Email     string `json:"email"`
	SessionID int64  `json:"session_id"`
	ExpiresAt string `json:"expires_at"`
}

type gameTokenResponse struct {
	Status    string `json:"status"`
	Token     string `json:"token"`
	ExpiresAt string `json:"expires_at"`
}

type gamePrincipalResponse struct {
	Status    string `json:"status"`
	AccountID int64  `json:"account_id"`
	Email     string `json:"email"`
	SessionID int64  `json:"session_id"`
}

type errorResponse struct {
	Status string `json:"status"`
	Error  string `json:"error"`
}

type characterRequest struct {
	Name      string `json:"name"`
	BodyColor string `json:"body_color"`
}

type characterIDRequest struct {
	CharacterID int64 `json:"character_id"`
}

type characterDeleteRequest struct {
	CharacterID int64  `json:"character_id"`
	Name        string `json:"name"`
}

type characterResponse struct {
	ID        int64  `json:"id"`
	Name      string `json:"name"`
	BodyColor string `json:"body_color"`
	CreatedAt string `json:"created_at"`
}

type characterListResponse struct {
	Status     string              `json:"status"`
	Characters []characterResponse `json:"characters"`
	SelectedID int64               `json:"selected_id"`
	Limit      int                 `json:"limit"`
}

type characterWriteResponse struct {
	Status     string            `json:"status"`
	Character  characterResponse `json:"character"`
	SelectedID int64             `json:"selected_id"`
	Message    string            `json:"message,omitempty"`
}

type characterDeleteResponse struct {
	Status     string `json:"status"`
	Name       string `json:"name"`
	SelectedID int64  `json:"selected_id"`
	Message    string `json:"message"`
}

type gameEnterRequest struct {
	GameToken   string `json:"game_token"`
	CharacterID int64  `json:"character_id"`
	Protocol    int    `json:"protocol"`
	ServerID    string `json:"server_id"`
}

type gameState struct {
	Health            float64          `json:"health"`
	Position          [3]float64       `json:"position"`
	EquippedWeaponID  string           `json:"equipped_weapon_id"`
	SkillCooldowns    map[string]int64 `json:"skill_cooldowns"`
	DodgeCharges      int              `json:"dodge_charges"`
	DodgeRechargeAtMS int64            `json:"dodge_recharge_at_ms"`
	DodgeCooldownAtMS int64            `json:"dodge_cooldown_at_ms"`
	LastCombatAtMS    int64            `json:"last_combat_at_ms"`
	Deaths            int64            `json:"deaths"`
	PlayedSeconds     float64          `json:"played_seconds"`
}

func (state gameState) toDomain() gamesession.State {
	return gamesession.State{
		Health:            state.Health,
		Position:          state.Position,
		EquippedWeaponID:  state.EquippedWeaponID,
		SkillCooldowns:    state.SkillCooldowns,
		DodgeCharges:      state.DodgeCharges,
		DodgeRechargeAtMS: state.DodgeRechargeAtMS,
		DodgeCooldownAtMS: state.DodgeCooldownAtMS,
		LastCombatAtMS:    state.LastCombatAtMS,
		Deaths:            state.Deaths,
		PlayedSeconds:     state.PlayedSeconds,
	}
}

type gameSaveRequest struct {
	State gameState `json:"state"`
}

type gameDeathRequest struct {
	CharacterID int64 `json:"character_id"`
}

type gameDeathResponse struct {
	Status   string `json:"status"`
	Name     string `json:"name"`
	DiedAt   string `json:"died_at"`
	Archived bool   `json:"archived"`
}

type deadCharacterResponse struct {
	Name   string `json:"name"`
	DiedAt string `json:"died_at"`
}

type archiveListResponse struct {
	Status     string                  `json:"status"`
	Characters []deadCharacterResponse `json:"characters"`
	Limit      int                     `json:"limit"`
}

type gameSwitchRequest struct {
	CharacterID int64     `json:"character_id"`
	State       gameState `json:"state"`
}

type gameCharacterResponse struct {
	ID        int64     `json:"id"`
	Name      string    `json:"name"`
	BodyColor string    `json:"body_color"`
	CreatedAt string    `json:"created_at"`
	State     gameState `json:"state"`
}

type gameEnterResponse struct {
	Status    string                `json:"status"`
	Token     string                `json:"token"`
	ExpiresAt string                `json:"expires_at"`
	AccountID int64                 `json:"account_id"`
	SessionID int64                 `json:"session_id"`
	Character gameCharacterResponse `json:"character"`
}

type gameSaveResponse struct {
	Status    string                `json:"status"`
	Character gameCharacterResponse `json:"character"`
}

type townSaveRequest struct {
	ServerID string          `json:"server_id"`
	Town     townstate.State `json:"town"`
}

type townLoadResponse struct {
	Status string           `json:"status"`
	Found  bool             `json:"found"`
	Town   *townstate.State `json:"town,omitempty"`
}

func gameCharacterDTO(value gamesession.Character) gameCharacterResponse {
	return gameCharacterResponse{
		ID:        value.ID,
		Name:      value.Name,
		BodyColor: value.BodyColor,
		CreatedAt: formatTime(value.CreatedAt),
		State: gameState{
			Health:            value.State.Health,
			Position:          value.State.Position,
			EquippedWeaponID:  value.State.EquippedWeaponID,
			SkillCooldowns:    value.State.SkillCooldowns,
			DodgeCharges:      value.State.DodgeCharges,
			DodgeRechargeAtMS: value.State.DodgeRechargeAtMS,
			DodgeCooldownAtMS: value.State.DodgeCooldownAtMS,
			LastCombatAtMS:    value.State.LastCombatAtMS,
			Deaths:            value.State.Deaths,
			PlayedSeconds:     value.State.PlayedSeconds,
		},
	}
}

func (h *handler) register(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request registerRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	result, err := h.service.Register(r.Context(), account.RegisterRequest{
		Email:    request.Email,
		Password: request.Password,
		JoinCode: request.JoinCode,
		ClientIP: clientIP(r),
	})
	if err != nil {
		h.writeError(w, r, "register", err)
		return
	}

	message := registerAcceptedMessage
	if result.Delivery == account.DeliveryDelayed {
		message = registerDelayedMessage
	}
	writeJSON(w, http.StatusAccepted, registerResponse{
		Status:   "accepted",
		Delivery: string(result.Delivery),
		Message:  message,
	})
}

func (h *handler) verify(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request verifyRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	if err := h.service.Verify(r.Context(), request.Token, clientIP(r)); err != nil {
		h.writeError(w, r, "verify", err)
		return
	}
	writeJSON(w, http.StatusOK, verifyResponse{
		Status:  "verified",
		Message: "Email verified. You can continue to character selection.",
	})
}

func (h *handler) resend(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request resendRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	result, err := h.service.Resend(r.Context(), account.ResendRequest{
		Email:    request.Email,
		ClientIP: clientIP(r),
	})
	if err != nil {
		h.writeError(w, r, "resend", err)
		return
	}

	message := resendAcceptedMessage
	if result.Delivery == account.DeliveryDelayed {
		message = resendDelayedMessage
	}
	writeJSON(w, http.StatusAccepted, resendResponse{
		Status:   "accepted",
		Delivery: string(result.Delivery),
		Message:  message,
	})
}

func (h *handler) resetRequest(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request resetRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	// The service sends a message only for a registered address, but the
	// response is identical either way. Delivery state is deliberately not
	// exposed here because it would distinguish a known account from an unknown
	// one when the provider is unavailable.
	if _, err := h.service.RequestPasswordReset(r.Context(), account.ResetRequest{
		Email:    request.Email,
		ClientIP: clientIP(r),
	}); err != nil {
		h.writeError(w, r, "reset-request", err)
		return
	}

	writeJSON(w, http.StatusAccepted, resetRequestResponse{
		Status:  "accepted",
		Message: resetRequestMessage,
	})
}

func (h *handler) resetComplete(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request resetCompleteRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	if err := h.service.CompletePasswordReset(r.Context(), account.CompleteResetRequest{
		Token:    request.Token,
		Password: request.Password,
		ClientIP: clientIP(r),
	}); err != nil {
		h.writeError(w, r, "reset-complete", err)
		return
	}
	writeJSON(w, http.StatusOK, resetCompleteResponse{
		Status:  "password_reset",
		Message: "Password updated. Sign in with the new password.",
	})
}

func (h *handler) login(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request loginRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	result, err := h.service.Login(r.Context(), account.LoginRequest{
		Email:    request.Email,
		Password: request.Password,
		ClientIP: clientIP(r),
	})
	if err != nil {
		h.writeError(w, r, "login", err)
		return
	}

	writeJSON(w, http.StatusOK, loginResponse{
		Status:    "authenticated",
		Token:     result.Token,
		ExpiresAt: formatTime(result.ExpiresAt),
		AccountID: result.Principal.AccountID,
		Email:     result.Principal.Email,
		SessionID: result.Principal.SessionID,
	})
}

func (h *handler) logout(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	// Logout is deliberately idempotent and non-disclosing: an absent,
	// unknown, expired, or already-revoked token all receive the same success.
	if err := h.service.Logout(r.Context(), presentedToken(w, r)); err != nil {
		h.writeError(w, r, "logout", err)
		return
	}
	writeJSON(w, http.StatusOK, logoutResponse{
		Status:  "logged_out",
		Message: "The session has been revoked.",
	})
}

func (h *handler) session(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	info, err := h.service.ValidateSession(r.Context(), presentedToken(w, r))
	if err != nil {
		h.writeError(w, r, "session", err)
		return
	}
	writeJSON(w, http.StatusOK, sessionResponse{
		Status:    "valid",
		AccountID: info.AccountID,
		Email:     info.Email,
		SessionID: info.SessionID,
		ExpiresAt: formatTime(info.ExpiresAt),
	})
}

func (h *handler) issueGameToken(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	token, err := h.service.IssueGameToken(r.Context(), presentedToken(w, r))
	if err != nil {
		h.writeError(w, r, "game-token", err)
		return
	}
	writeJSON(w, http.StatusOK, gameTokenResponse{
		Status:    "issued",
		Token:     token.Token,
		ExpiresAt: formatTime(token.ExpiresAt),
	})
}

func (h *handler) consumeGameToken(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	principal, err := h.service.ConsumeGameToken(r.Context(), presentedToken(w, r))
	if err != nil {
		h.writeError(w, r, "game-token-consume", err)
		return
	}
	writeJSON(w, http.StatusOK, gamePrincipalResponse{
		Status:    "accepted",
		AccountID: principal.AccountID,
		Email:     principal.Email,
		SessionID: principal.SessionID,
	})
}

func (h *handler) listCharacters(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	roster, err := h.characters.List(r.Context(), principal.AccountID)
	if err != nil {
		h.writeError(w, r, "characters-list", err)
		return
	}
	characters := make([]characterResponse, 0, len(roster.Characters))
	for _, value := range roster.Characters {
		characters = append(characters, characterDTO(value))
	}
	writeJSON(w, http.StatusOK, characterListResponse{
		Status:     "ok",
		Characters: characters,
		SelectedID: roster.SelectedID,
		Limit:      roster.Limit,
	})
}

func (h *handler) createCharacter(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	var request characterRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	created, err := h.characters.Create(r.Context(), principal.AccountID, request.Name, request.BodyColor)
	if err != nil {
		h.writeError(w, r, "characters-create", err)
		return
	}
	writeJSON(w, http.StatusCreated, characterWriteResponse{
		Status:     "created",
		Character:  characterDTO(created),
		SelectedID: h.selectedCharacterID(r, principal.AccountID),
		Message:    "Character created.",
	})
}

func (h *handler) selectCharacter(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	var request characterIDRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	selected, err := h.characters.Select(r.Context(), principal.AccountID, request.CharacterID)
	if err != nil {
		h.writeError(w, r, "characters-select", err)
		return
	}
	writeJSON(w, http.StatusOK, characterWriteResponse{
		Status:     "selected",
		Character:  characterDTO(selected),
		SelectedID: selected.ID,
		Message:    "Character selected.",
	})
}

func (h *handler) deleteCharacter(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	var request characterDeleteRequest
	if !decodeJSON(w, r, &request) {
		return
	}

	deleted, err := h.characters.Delete(r.Context(), principal.AccountID, request.CharacterID, request.Name)
	if err != nil {
		h.writeError(w, r, "characters-delete", err)
		return
	}
	writeJSON(w, http.StatusOK, characterDeleteResponse{
		Status:     "deleted",
		Name:       deleted.Name,
		SelectedID: h.selectedCharacterID(r, principal.AccountID),
		Message:    "Character deleted. The slot is free for a new character.",
	})
}

// enterGame validates the game handoff token before the game session service
// creates an online character. An incompatible protocol is rejected first, so a
// stale client never burns a single-use token.
func (h *handler) enterGame(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}

	var request gameEnterRequest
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
	if h.game == nil {
		writeJSON(w, http.StatusServiceUnavailable, errorResponse{
			Status: "error",
			Error:  "game sessions are not configured",
		})
		return
	}

	principal, err := h.service.ConsumeGameToken(r.Context(), request.GameToken)
	if err != nil {
		h.writeError(w, r, "game-enter", err)
		return
	}

	session, err := h.game.Enter(r.Context(), gamesession.EnterRequest{
		AccountID:   principal.AccountID,
		SessionID:   principal.SessionID,
		CharacterID: request.CharacterID,
		Protocol:    request.Protocol,
		ServerID:    request.ServerID,
	})
	if err != nil {
		h.writeError(w, r, "game-enter", err)
		return
	}
	writeJSON(w, http.StatusOK, gameEnterResponse{
		Status:    "entered",
		Token:     session.Token,
		ExpiresAt: formatTime(session.ExpiresAt),
		AccountID: session.AccountID,
		SessionID: principal.SessionID,
		Character: gameCharacterDTO(session.Character),
	})
}

// saveGame persists durable state and renews the online lease.
func (h *handler) saveGame(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	runToken := presentedToken(w, r)
	var request gameSaveRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if h.game == nil {
		writeJSON(w, http.StatusServiceUnavailable, errorResponse{
			Status: "error",
			Error:  "game sessions are not configured",
		})
		return
	}
	character, err := h.game.Save(r.Context(), runToken, request.State.toDomain())
	if err != nil {
		h.writeError(w, r, "game-save", err)
		return
	}
	writeJSON(w, http.StatusOK, gameSaveResponse{
		Status:    "saved",
		Character: gameCharacterDTO(character),
	})
}

// switchGame saves the outgoing character and attaches the selected one in one
// transaction.
func (h *handler) switchGame(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	runToken := presentedToken(w, r)
	var request gameSwitchRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if h.game == nil {
		writeJSON(w, http.StatusServiceUnavailable, errorResponse{
			Status: "error",
			Error:  "game sessions are not configured",
		})
		return
	}
	character, err := h.game.Switch(
		r.Context(), runToken, request.CharacterID, request.State.toDomain(),
	)
	if err != nil {
		h.writeError(w, r, "game-switch", err)
		return
	}
	writeJSON(w, http.StatusOK, gameSaveResponse{
		Status:    "switched",
		Character: gameCharacterDTO(character),
	})
}

// leaveGame saves the final state and releases the online lease.
func (h *handler) leaveGame(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	runToken := presentedToken(w, r)
	var request gameSaveRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if h.game == nil {
		writeJSON(w, http.StatusServiceUnavailable, errorResponse{
			Status: "error",
			Error:  "game sessions are not configured",
		})
		return
	}
	character, err := h.game.Leave(r.Context(), runToken, request.State.toDomain())
	if err != nil {
		h.writeError(w, r, "game-leave", err)
		return
	}
	writeJSON(w, http.StatusOK, gameSaveResponse{
		Status:    "left",
		Character: gameCharacterDTO(character),
	})
}

// dieGame permanently removes the online character and writes exactly one
// public archive record in one transaction. The run token authenticates the
// game server, exactly like save and leave. A retried call after a lost
// response is idempotent through the attached character id.
func (h *handler) dieGame(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	runToken := presentedToken(w, r)
	var request gameDeathRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if h.game == nil {
		writeJSON(w, http.StatusServiceUnavailable, errorResponse{
			Status: "error",
			Error:  "game sessions are not configured",
		})
		return
	}
	archived, err := h.game.Die(r.Context(), runToken, request.CharacterID)
	if err != nil {
		h.writeError(w, r, "game-death", err)
		return
	}
	writeJSON(w, http.StatusOK, gameDeathResponse{
		Status:   "dead",
		Name:     archived.Name,
		DiedAt:   formatTime(archived.DiedAt),
		Archived: true,
	})
}

// loadTown returns the durable town timeline. The endpoint is service-internal
// (loopback only) and is called by the dedicated game server before it starts
// accepting players, so a restart can resume a cleared town without a scene
// reload. A database with no timeline row is a normal first run.
func (h *handler) loadTown(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	if h.town == nil {
		writeJSON(w, http.StatusServiceUnavailable, errorResponse{
			Status: "error",
			Error:  "town state is not configured",
		})
		return
	}
	var request struct {
		ServerID string `json:"server_id"`
	}
	if !decodeJSON(w, r, &request) {
		return
	}
	state, found, err := h.town.Load(r.Context())
	if err != nil {
		h.writeError(w, r, "town-load", err)
		return
	}
	response := townLoadResponse{Status: "ok", Found: found}
	if found {
		response.Town = &state
	}
	writeJSON(w, http.StatusOK, response)
}

// saveTown stores the complete roster, health/alive state, and absolute
// clear/respawn deadline in one world_state transaction.
func (h *handler) saveTown(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	if h.town == nil {
		writeJSON(w, http.StatusServiceUnavailable, errorResponse{
			Status: "error",
			Error:  "town state is not configured",
		})
		return
	}
	var request townSaveRequest
	if !decodeJSON(w, r, &request) {
		return
	}
	if err := h.town.Save(r.Context(), request.Town); err != nil {
		h.writeError(w, r, "town-save", err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "saved"})
}

// listArchive returns the public dead archive. No session is required because
// the payload contains only display names and death times.
func (h *handler) listArchive(w http.ResponseWriter, r *http.Request) {
	if !requirePost(w, r) {
		return
	}
	archive, err := h.characters.Archive(r.Context())
	if err != nil {
		h.writeError(w, r, "archive-list", err)
		return
	}
	characters := make([]deadCharacterResponse, 0, len(archive))
	for _, value := range archive {
		characters = append(characters, deadCharacterResponse{
			Name:   value.Name,
			DiedAt: formatTime(value.DiedAt),
		})
	}
	writeJSON(w, http.StatusOK, archiveListResponse{
		Status:     "ok",
		Characters: characters,
		Limit:      character.ArchiveLimit,
	})
}

// authenticate resolves the presented session before any roster operation.
func (h *handler) authenticate(w http.ResponseWriter, r *http.Request) (account.Principal, bool) {
	principal, err := h.service.Authenticate(r.Context(), presentedToken(w, r))
	if err != nil {
		h.writeError(w, r, "characters-authenticate", err)
		return account.Principal{}, false
	}
	return principal, true
}

func (h *handler) selectedCharacterID(r *http.Request, accountID int64) int64 {
	roster, err := h.characters.List(r.Context(), accountID)
	if err != nil {
		// The write already succeeded; the selection hint is best effort.
		return 0
	}
	return roster.SelectedID
}

func characterDTO(value character.Character) characterResponse {
	return characterResponse{
		ID:        value.ID,
		Name:      value.Name,
		BodyColor: value.BodyColor,
		CreatedAt: formatTime(value.CreatedAt),
	}
}

func (h *handler) writeError(w http.ResponseWriter, r *http.Request, operation string, err error) {
	var (
		rateErr          *account.RateLimitError
		characterRateErr *character.RateLimitError
	)
	switch {
	case errors.As(err, &rateErr), errors.As(err, &characterRateErr):
		retryAfter := time.Duration(0)
		switch {
		case rateErr != nil:
			retryAfter = rateErr.RetryAfter
		case characterRateErr != nil:
			retryAfter = characterRateErr.RetryAfter
		}
		seconds := int(math.Ceil(retryAfter.Seconds()))
		if seconds < 1 {
			seconds = 1
		}
		w.Header().Set("Retry-After", strconv.Itoa(seconds))
		writeJSON(w, http.StatusTooManyRequests, errorResponse{
			Status: "rate_limited",
			Error:  "too many attempts; try again later",
		})
	case errors.Is(err, account.ErrInvalidJoinCode):
		writeJSON(w, http.StatusForbidden, errorResponse{
			Status: "rejected",
			Error:  "invalid join code",
		})
	case errors.Is(err, account.ErrInvalidEmail):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "rejected",
			Error:  "invalid email address",
		})
	case errors.Is(err, password.ErrTooShort), errors.Is(err, password.ErrTooLong):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "rejected",
			Error:  err.Error(),
		})
	case errors.Is(err, account.ErrInvalidToken):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "rejected",
			Error:  "verification code is invalid or expired",
		})
	case errors.Is(err, account.ErrInvalidResetToken):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "rejected",
			Error:  "password reset code is invalid or expired",
		})
	case errors.Is(err, account.ErrInvalidCredentials):
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_credentials",
			Error:  "email or password is incorrect",
		})
	case errors.Is(err, account.ErrSessionActive):
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "already_online",
			Error:  "this account already has an active session; log out from the other launcher first",
		})
	case errors.Is(err, account.ErrInvalidSession), errors.Is(err, account.ErrEmailUnverified):
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_session",
			Error:  "session is invalid or expired",
		})
	case errors.Is(err, account.ErrInvalidGameToken):
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_game_token",
			Error:  "game token is invalid or expired",
		})
	case errors.Is(err, character.ErrInvalidName):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "invalid_character_name",
			Error:  "character names are 3-16 characters using letters, numbers, spaces, hyphens, and apostrophes",
		})
	case errors.Is(err, character.ErrInvalidBodyColor):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "invalid_body_color",
			Error:  "body colour must be a hex colour (#rgb, #rrggbb, #rrggbbaa) or a colour name",
		})
	case errors.Is(err, character.ErrDuplicateName):
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "duplicate_character_name",
			Error:  "another character already uses that name",
		})
	case errors.Is(err, character.ErrLimitReached):
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "character_limit",
			Error:  "this account already has three living characters; delete one first",
		})
	case errors.Is(err, character.ErrNameMismatch):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "name_mismatch",
			Error:  "the typed name does not match this character",
		})
	case errors.Is(err, character.ErrNotFound):
		writeJSON(w, http.StatusNotFound, errorResponse{
			Status: "character_not_found",
			Error:  "character not found",
		})
	case errors.Is(err, gamesession.ErrInvalidRunToken):
		writeJSON(w, http.StatusUnauthorized, errorResponse{
			Status: "invalid_game_token",
			Error:  "game session is invalid or expired",
		})
	case errors.Is(err, gamesession.ErrCharacterNotFound),
		errors.Is(err, gamesession.ErrNoSelectedCharacter):
		writeJSON(w, http.StatusNotFound, errorResponse{
			Status: "character_not_found",
			Error:  "character not found",
		})
	case errors.Is(err, gamesession.ErrCharacterOnline):
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "character_online",
			Error:  "another character for this account is already online",
		})
	case errors.Is(err, gamesession.ErrIncompatibleProtocol):
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "incompatible_protocol",
			Error:  "game protocol is incompatible with this service",
		})
	case errors.Is(err, gamesession.ErrInvalidState):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "invalid_game_state",
			Error:  "character state is invalid",
		})
	case errors.Is(err, townstate.ErrInvalidState):
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "invalid_town_state",
			Error:  "town state is invalid",
		})
	case errors.Is(err, townstate.ErrUnsupportedVersion):
		writeJSON(w, http.StatusConflict, errorResponse{
			Status: "unsupported_town_state_version",
			Error:  "town state version is unsupported",
		})
	default:
		// Log the cause without request input. The client gets no storage,
		// account, or token details.
		h.logger.Error("account request failed", "operation", operation, "error", err)
		if h.reporter != nil {
			h.reporter.Report(r.Context(), operation, err)
		}
		writeJSON(w, http.StatusInternalServerError, errorResponse{
			Status: "error",
			Error:  "request could not be completed",
		})
	}
}

func requirePost(w http.ResponseWriter, r *http.Request) bool {
	if r.Method == http.MethodPost {
		return true
	}
	w.Header().Set("Allow", "POST")
	writeJSON(w, http.StatusMethodNotAllowed, errorResponse{
		Status: "error",
		Error:  "method not allowed",
	})
	return false
}

func decodeJSON(w http.ResponseWriter, r *http.Request, destination any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
	decoder := json.NewDecoder(r.Body)
	if err := decoder.Decode(destination); err != nil {
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "error",
			Error:  "invalid JSON request body",
		})
		return false
	}
	if err := decoder.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeJSON(w, http.StatusBadRequest, errorResponse{
			Status: "error",
			Error:  "invalid JSON request body",
		})
		return false
	}
	return true
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func formatTime(t time.Time) string {
	return t.UTC().Format(time.RFC3339)
}

// bearerToken reads an Authorization: Bearer credential. Tokens are never
// accepted from URLs or query strings.
func bearerToken(r *http.Request) string {
	scheme, token, found := strings.Cut(strings.TrimSpace(r.Header.Get("Authorization")), " ")
	if !found || !strings.EqualFold(scheme, "Bearer") {
		return ""
	}
	return strings.TrimSpace(token)
}

// presentedToken accepts a bearer credential or, as a compatibility fallback,
// a JSON body containing {"token":"..."}. Query strings and URLs never carry
// tokens. The body is restored after inspection so handlers can use it again.
func presentedToken(w http.ResponseWriter, r *http.Request) string {
	if token := bearerToken(r); token != "" {
		return token
	}
	if r.Body == nil {
		return ""
	}

	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
	raw, err := io.ReadAll(r.Body)
	r.Body = io.NopCloser(bytes.NewReader(raw))
	if err != nil {
		return ""
	}
	var body struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(raw, &body); err != nil || strings.TrimSpace(string(raw)) == "" {
		return ""
	}
	return strings.TrimSpace(body.Token)
}

// clientIP uses the direct peer for ordinary requests. Because the backend is
// loopback-only behind Caddy, a loopback peer is trusted to supply the original
// client address in X-Forwarded-For. Any other peer cannot spoof it.
func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	host = strings.TrimSpace(host)

	ip := net.ParseIP(host)
	if ip != nil && ip.IsLoopback() {
		if forwarded := r.Header.Get("X-Forwarded-For"); forwarded != "" {
			first, _, _ := strings.Cut(forwarded, ",")
			if candidate := net.ParseIP(strings.TrimSpace(first)); candidate != nil {
				return candidate.String()
			}
		}
	}
	return host
}
