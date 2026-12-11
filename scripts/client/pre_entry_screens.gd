class_name PreEntryScreens
extends RefCounted

## Turns each stable pre-entry rejection into one recoverable in-game screen.
##
## The server's reason is always shown. The actions follow the code:
## server full and unreachable offer Retry and Quit; unavailable offers Retry
## (Quit stays available on every screen); already online and character online
## offer only Quit; an unusable session says to sign in again, offers only Quit,
## and exits by itself after the fixed delay so the launcher can clear it.
## Incompatibility never shows a screen: the caller exits so the launcher can
## update. An expired or revoked lobby is owned by the character screen.

## Seconds a session-ending screen stays up before the process exits. The
## character screen uses the same delay for an expired or revoked lobby.
const EXIT_DELAY_SECONDS := 8.0

const SESSION_CODES: Array[String] = [
	"invalid_game_token", "missing_game_token", "session_expired", "invalid_session",
]
const UNREACHABLE_CODES: Array[String] = ["unreachable", "handshake_timeout"]
const UNAVAILABLE_CODES: Array[String] = [
	"auth_unavailable", "invalid_auth_response", "lobby_open_failed", "character_entry_failed",
]


## True for a version/content mismatch: the caller exits for the launcher.
static func exits_immediately(code: String) -> bool:
	return NetProtocol.is_update_required(code)


## True when this presenter owns the code. Lobby expiry and revocation belong to
## the character screen.
static func handles(code: String) -> bool:
	return not CharacterStore.is_lobby_refusal(code)


## The screen for `code`: title, text, and which actions it offers.
static func describe(code: String, message: String) -> Dictionary:
	var reason := message.strip_edges()
	if SESSION_CODES.has(code):
		return {
			"title": "SESSION EXPIRED",
			"message": (reason + "\n" if not reason.is_empty() else "")
				+ "Your session is no longer valid. Sign in again from the launcher.",
			"retry": false,
			"auto_exit": true,
		}
	if code == "server_full":
		return {"title": "THE TOWN IS FULL", "message": _or(reason, "The town has no free slot."), "retry": true, "auto_exit": false}
	if code == "already_online":
		return {"title": "ALREADY SIGNED IN", "message": _or(reason, "This account is already online elsewhere."), "retry": false, "auto_exit": false}
	if code == "character_online":
		return {"title": "CHARACTER ALREADY ONLINE", "message": _or(reason, "Another character on this account is already online."), "retry": false, "auto_exit": false}
	if UNREACHABLE_CODES.has(code):
		return {"title": "CANNOT REACH THE TOWN", "message": _or(reason, "The server could not be reached."), "retry": true, "auto_exit": false}
	if UNAVAILABLE_CODES.has(code):
		return {"title": "TOWN TEMPORARILY UNAVAILABLE", "message": _or(reason, "The town cannot take players right now."), "retry": true, "auto_exit": false}
	return {"title": "CANNOT ENTER THE TOWN", "message": _or(reason, "The server refused the connection."), "retry": false, "auto_exit": false}


## Shows the screen for `code` on the HUD and returns its description.
static func present(
	hud: Hud, code: String, message: String, exit_delay := EXIT_DELAY_SECONDS
) -> Dictionary:
	var screen := describe(code, message)
	hud.show_status(
		String(screen["title"]),
		String(screen["message"]),
		bool(screen["retry"]),
		exit_delay if bool(screen["auto_exit"]) else 0.0
	)
	return screen


static func _or(value: String, fallback: String) -> String:
	return value if not value.is_empty() else fallback
