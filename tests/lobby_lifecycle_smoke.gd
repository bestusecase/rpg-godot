extends Node

## Lobby token lifecycle on an injected clock (#246).
##
## The in-memory store reads time only through its injected clock, so expiry and
## revocation are proven by advancing a fake clock, never by sleeping. Each
## stale token is refused with its own stable reason, and the game server's
## lobby timeout comes from the store's single TTL.
##
## Run: godot --headless --path . res://tests/lobby_lifecycle_smoke.tscn

const ACCOUNT := 1
const AYLA := 101

var failures: Array[String] = []
var now_ms := 5_000_000
var store: MemoryCharacterStore


func _ready() -> void:
	_run()
	print("")
	if failures.is_empty():
		print("LOBBY LIFECYCLE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("LOBBY LIFECYCLE SMOKE FAIL: ", failure)
		print("LOBBY LIFECYCLE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryCharacterStore.new()
	store.clock_ms = func() -> int: return now_ms
	add_child(store)
	store.seed_character(ACCOUNT, AYLA, "Ayla", "#aabbcc")
	store.select_character(ACCOUNT, AYLA)

	var ttl := store.lobby_ttl_ms()
	_check(ttl == CharacterStore.LOBBY_TTL_MS, "the store reports the one lobby TTL")

	var server := GameServer.new()
	server.character_store = store
	add_child(server)
	_check(server.lobby_timeout_ms() == ttl, "the game-server lobby timeout is the store TTL")
	server.queue_free()

	var opened := _open()
	var token := str(opened.get("lobby_token", ""))
	_check(bool(opened.get("ok", false)), "a lobby opens")
	_check(int(opened.get("expires_in_ms", 0)) == ttl, "the open response carries the TTL")
	now_ms += ttl - 1
	_check(bool(store.lobby_list(token).get("ok", false)), "the lobby is live just before expiry")
	now_ms += 2
	_expect_refusal(store.lobby_list(token), "lobby_expired", "an expired lobby")
	_expect_refusal(store.lobby_enter(token, AYLA), "lobby_expired", "entry with an expired lobby")
	now_ms += 2 * ttl
	_expect_refusal(store.lobby_list(token), "invalid_lobby_token", "a pruned lobby is unknown")

	token = str(_open().get("lobby_token", ""))
	store.revoke_lobbies(ACCOUNT, CharacterStore.LOBBY_LOGGED_OUT)
	_expect_refusal(store.lobby_list(token), "lobby_logged_out", "a logged-out lobby")

	token = str(_open().get("lobby_token", ""))
	store.revoke_lobbies(0, CharacterStore.LOBBY_RESET)
	_expect_refusal(store.lobby_list(token), "lobby_reset", "a reset-revoked lobby")

	_expect_refusal(store.lobby_list("lobby-token-from-another-instance"), "invalid_lobby_token", "a foreign lobby token")

	token = str(_open().get("lobby_token", ""))
	_check(bool(store.lobby_enter(token, AYLA).get("ok", false)), "a live lobby enters")
	_expect_refusal(store.lobby_list(token), "invalid_lobby_token", "a used lobby token")

	for code in ["invalid_lobby_token", "lobby_expired", "lobby_logged_out", "lobby_reset"]:
		_check(CharacterStore.is_lobby_refusal(code), "%s is a lobby refusal" % code)
	_check(not CharacterStore.is_lobby_refusal("character_online"), "character_online is not a lobby refusal")


func _open() -> Dictionary:
	return store.begin_lobby({"game_token": store.issue_game_token(ACCOUNT), "protocol": 1})


func _expect_refusal(result: Dictionary, code: String, label: String) -> void:
	_check(not bool(result.get("ok", true)), "%s is refused" % label)
	_check(str(result.get("code", "")) == code, "%s reports %s (got %s)" % [label, code, result.get("code", "")])


func _check(condition: bool, message: String) -> void:
	if condition:
		print("ok - ", message)
	else:
		failures.append(message)
		printerr("FAIL - ", message)
