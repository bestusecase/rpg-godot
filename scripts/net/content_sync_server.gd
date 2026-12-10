class_name ContentSyncServer
extends RefCounted

## Server half of synchronized content reload (#107).
##
## The server is the authority for the active pack. One update moves through
## three phases:
##
## 1. Stage: validate a candidate through RuntimeContentApplier. The live pack
##    and every actor keep running unchanged.
## 2. Negotiate: send the manifest and every resource as one fingerprinted,
##    chunked bundle to every connected client. Each client validates and
##    stages it locally, then sends `content_ready`.
## 3. Activate: when every connected client has acknowledged the same version,
##    the server applies it at a tick boundary and sends `content_activate`.
##    Clients publish their staged registry on receipt, before the next
##    snapshot reflects the new pack.
##
## A client that fails to validate the candidate, or never acknowledges before
## the offer timeout, leaves the previous compatible pack active. The server
## never drops that client mid-fight; a later offer requires agreement again.

const Bundle = preload("res://scripts/content/content_pack_bundle.gd")

## How long one offer waits for every connected client to stage it.
const OFFER_TIMEOUT_MS := 5000

var applier: RuntimeContentApplier = null
var active_manifest_path := ""
var active_version := ""
var active_fingerprint := ""
var active_source_commit := ""
var active_schema_version := 1

## Current negotiation, empty when no candidate is waiting for acks.
var pending: Dictionary = {}
## Most recent offer result, retained for status and diagnostics.
var last_offer: Dictionary = {}
var status := "none"


func configure(content_applier: RuntimeContentApplier, manifest_path: String) -> void:
	applier = content_applier
	active_manifest_path = manifest_path
	pending = {}
	last_offer = {}
	if applier == null or applier.active == null:
		status = "none"
		return
	active_version = String(applier.active.content_version)
	active_source_commit = String(applier.active.source_commit)
	active_schema_version = int(applier.active.content_schema_version)
	active_fingerprint = Bundle.fingerprint_manifest(manifest_path)
	status = "active"


func advertisement() -> Dictionary:
	if active_version.is_empty():
		return {}
	return NetProtocol.content_advertisement(
		active_version,
		active_fingerprint,
		active_source_commit,
		active_schema_version
	)


func has_pending() -> bool:
	return not pending.is_empty()


func pending_version() -> String:
	return String(pending.get("version", ""))


func pending_fingerprint() -> String:
	return String(pending.get("fingerprint", ""))


func pending_chunks() -> Array:
	return (pending.get("chunks", []) as Array).duplicate()


func pending_total_bytes() -> int:
	return int(pending.get("total_bytes", 0))


## True only when every currently connected client staged the pending version
## and none rejected it. With no connected clients the server may activate on
## its own.
func activation_ready(session_ids: Array) -> bool:
	if not has_pending():
		return false
	var acked: Dictionary = pending.get("acked", {})
	var denied: Dictionary = pending.get("denied", {})
	for id in session_ids:
		if denied.has(int(id)):
			return false
		if not acked.has(int(id)):
			return false
	return true


## Validates a candidate and prepares its wire bundle. A failure leaves the
## active pack untouched and records the candidate as staged/rejected.
func offer(manifest_path: String) -> Dictionary:
	if applier == null:
		return _record_failure("invalid", "", "", ["content applier is not configured"])
	# Read the candidate from its own files first. An exported server's res://
	# tree contains the build's remapped resources, not the newer pack that the
	# data-deploy worker published, so staging straight from the manifest path
	# would validate old data under a new version.
	var pack := Bundle.read_pack(manifest_path)
	if not bool(pack.get("ok", false)):
		return _record_failure(
			"invalid", _candidate_version(manifest_path), "", [String(pack.get("error", ""))]
		)
	var version := _manifest_version(String(pack.get("manifest_text", "")))
	if version.is_empty():
		version = _candidate_version(manifest_path)
	var fingerprint := String(pack.get("fingerprint", ""))
	if version.is_empty() or fingerprint.is_empty():
		return _record_failure("invalid", version, fingerprint, ["content pack has no version"])
	if version == active_version and fingerprint == active_fingerprint:
		var unchanged := {
			"outcome": "up_to_date",
			"version": version,
			"fingerprint": fingerprint,
			"errors": [],
		}
		last_offer = unchanged
		status = "active"
		return unchanged

	# Stage a writable copy whose manifest names user:// files. The live
	# registry then serves the pack's actual values instead of the PCK copies.
	var installed := Bundle.install(
		version, fingerprint, String(pack.get("manifest_text", "")), pack.get("files", []) as Array
	)
	if not bool(installed.get("ok", false)):
		return _record_failure(
			"invalid", version, fingerprint, [String(installed.get("error", ""))]
		)
	var result := applier.stage(String(installed.get("manifest_path", "")))
	if result == null:
		return _record_failure("invalid", version, fingerprint, ["content stage returned no result"])
	if result.outcome != "staged":
		var code := "incompatible" if result.outcome == "incompatible" else "invalid"
		var failed_version := String(result.to_version)
		if failed_version.is_empty():
			failed_version = version
		return _record_failure(code, failed_version, fingerprint, result.errors)

	var chunks: Array[String] = Bundle.encode_chunks(
		String(pack.get("manifest_text", "")), pack.get("files", []) as Array
	)
	pending = {
		"version": version,
		"fingerprint": fingerprint,
		"manifest_path": manifest_path,
		"chunks": chunks,
		"total_bytes": _encoded_size(chunks),
		"acked": {},
		"denied": {},
		"started_ms": Time.get_ticks_msec(),
	}
	status = "negotiating"
	var offer_result := {
		"outcome": "staged",
		"version": version,
		"fingerprint": fingerprint,
		"chunks": chunks.size(),
		"total_bytes": int(pending["total_bytes"]),
		"errors": [],
	}
	last_offer = offer_result
	return offer_result


## Records one client's staging verdict. A rejection abandons the candidate
## immediately; the live pack and every other client stay untouched.
func ready(
	connection_id: int, version: String, fingerprint: String, ok: bool, code: String = ""
) -> Dictionary:
	if not has_pending():
		return {"outcome": "ignored", "reason": "no pending offer"}
	if version != pending_version() or fingerprint != pending_fingerprint():
		return {"outcome": "ignored", "reason": "ready names a different version"}
	if ok:
		var acked: Dictionary = pending.get("acked", {})
		acked[connection_id] = true
		pending["acked"] = acked
		return {
			"outcome": "acked",
			"version": version,
			"connection": connection_id,
		}

	var denied: Dictionary = pending.get("denied", {})
	denied[connection_id] = code if not code.is_empty() else "content_incompatible"
	pending["denied"] = denied
	var detail := String(denied[connection_id])
	status = "staged"
	if applier != null:
		applier.discard_pending()
	pending = {}
	return {
		"outcome": "denied",
		"version": version,
		"connection": connection_id,
		"code": detail,
	}


## Drops an offer that no client acknowledged within the timeout. The previous
## compatible version remains active; the next offer must negotiate again.
func expire(now_ms: int) -> Dictionary:
	if not has_pending():
		return {}
	var started := int(pending.get("started_ms", now_ms))
	if now_ms - started < OFFER_TIMEOUT_MS:
		return {}
	var version := pending_version()
	var fingerprint := pending_fingerprint()
	if applier != null:
		applier.discard_pending()
	pending = {}
	status = "timeout"
	return {
		"outcome": "timeout",
		"version": version,
		"fingerprint": fingerprint,
		"code": "content_ack_timeout",
	}


## Abandons the pending candidate without changing the active pack. Used when
## the applier reports a failure between staging and activation.
func abandon(code: String) -> Dictionary:
	var version := pending_version()
	if applier != null:
		applier.discard_pending()
	pending = {}
	status = "staged"
	return {"outcome": "abandoned", "version": version, "code": code}


func note_activated(version: String, fingerprint: String) -> void:
	# A later late join must receive the pack that is actually active, not the
	# checked-in manifest the process started with.
	var activated_path := String(pending.get("manifest_path", ""))
	if not activated_path.is_empty():
		active_manifest_path = activated_path
	active_version = version
	active_fingerprint = fingerprint
	if applier != null and applier.active != null:
		active_source_commit = String(applier.active.source_commit)
		active_schema_version = int(applier.active.content_schema_version)
	status = "active"
	pending = {}


## Rebuilds the active pack bundle for a client that joined with a stale or
## missing local content version.
func active_bundle() -> Dictionary:
	if active_manifest_path.is_empty():
		return {"ok": false, "error": "no active content manifest"}
	var pack := Bundle.read_pack(active_manifest_path)
	if not bool(pack.get("ok", false)):
		return pack
	var chunks: Array[String] = Bundle.encode_chunks(
		String(pack.get("manifest_text", "")), pack.get("files", []) as Array
	)
	return {
		"ok": true,
		"version": active_version,
		"fingerprint": String(pack.get("fingerprint", "")),
		"chunks": chunks,
		"total_bytes": _encoded_size(chunks),
		"reason": "active",
	}


func _record_failure(
	code: String, version: String, fingerprint: String, errors: Array
) -> Dictionary:
	status = "staged"
	var result := {
		"outcome": code,
		"version": version,
		"fingerprint": fingerprint,
		"errors": errors.duplicate(),
	}
	last_offer = result
	return result


## Version carried by the pack bytes the server is about to distribute. The
## install cache and negotiation use it before the registry exists.
func _manifest_version(manifest_text: String) -> String:
	var parsed: Variant = JSON.parse_string(manifest_text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return ""
	return String((parsed as Dictionary).get("content_version", ""))


## Best-effort version for diagnostics when validation rejects the candidate
## before it produces a registry.
func _candidate_version(manifest_path: String) -> String:
	var file := FileAccess.open(manifest_path, FileAccess.READ)
	if file == null:
		return ""
	var parsed: Variant = JSON.parse_string(file.get_as_text())
	file.close()
	if typeof(parsed) != TYPE_DICTIONARY:
		return ""
	return String((parsed as Dictionary).get("content_version", ""))


func _encoded_size(chunks: Array) -> int:
	var total := 0
	for chunk in chunks:
		total += String(chunk).length()
	return total
