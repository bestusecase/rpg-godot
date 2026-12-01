class_name ContentPackStore
extends RefCounted

## Stages content candidates away from the live registry and swaps them in
## atomically while retaining the previous pack for rollback.
##
## This class has no Node, scene-tree, input, or tick dependency. It is designed
## for the deploy worker, the dedicated server, a connected client, and tests
## to share one activation path.
##
## Lifecycle:
##     var store := ContentPackStore.new()
##     var staged := store.stage("res://content/manifest.json")
##     if staged.is_staged():
##         store.activate(staged)
##
## stage() builds a fresh ContentRegistry from the candidate manifest and
## validates it. It never reads or mutates active or previous, so a broken
## candidate cannot disturb live content. activate() then swaps the two object
## references. The swap is two plain assignments inside one synchronous
## function call on the main thread; there is no await, signal, or engine
## callback between them, and the candidate registry is fully built and
## immutable by convention before publication. A simulation tick therefore
## observes either the whole old pack or the whole new pack, never a partially
## applied one. The store is not thread-safe; stage and activate from the main
## thread (or guard calls externally).
##
## Outcomes:
## - STAGED: the candidate validated but is not live yet.
## - ACTIVATED: the candidate is live; the old active pack moved to previous.
## - INVALID: the candidate is malformed or fails schema, ID, reference, range,
##   or resource validation.
## - INCOMPATIBLE: the candidate is well-formed but its compatibility range
##   excludes this build's protocol or content schema.
## - ROLLED_BACK: a successful activation was reversed; active now holds the
##   retained previous pack.

const Registry = preload("res://scripts/content/content_registry.gd")

const CURRENT_PROTOCOL_VERSION := Registry.CURRENT_PROTOCOL_VERSION
const CURRENT_CONTENT_SCHEMA_VERSION := Registry.CURRENT_CONTENT_SCHEMA_VERSION

## The live pack. Null until the first successful activation.
var active: ContentRegistry = null
## The pack that was active before the most recent activation or rollback.
var previous: ContentRegistry = null
## The most recent staging, activation, or rollback result.
var last_result: StagingResult = null
## Validation messages from the most recent operation; empty on success.
var last_errors: Array[String] = []


class StagingResult:
	extends RefCounted

	enum Outcome {
		NONE,
		STAGED,
		ACTIVATED,
		INVALID,
		INCOMPATIBLE,
		ROLLED_BACK,
	}

	var outcome: Outcome = Outcome.NONE
	## The inactive, fully validated registry for a STAGED or ACTIVATED
	## candidate. For a ROLLED_BACK result it is the restored active registry.
	## Null for INVALID and INCOMPATIBLE outcomes.
	var registry: ContentRegistry = null
	## Human-readable, deterministic validation messages. Empty on success.
	var errors: Array[String] = []

	func is_staged() -> bool:
		return outcome == Outcome.STAGED

	func is_activated() -> bool:
		return outcome == Outcome.ACTIVATED

	func is_rolled_back() -> bool:
		return outcome == Outcome.ROLLED_BACK

	func is_invalid() -> bool:
		return outcome == Outcome.INVALID

	func is_incompatible() -> bool:
		return outcome == Outcome.INCOMPATIBLE

	## True for both failure classifications. Use is_invalid() and
	## is_incompatible() to tell a broken pack from a future one.
	func is_failure() -> bool:
		return is_invalid() or is_incompatible()

	func outcome_name() -> String:
		match outcome:
			Outcome.STAGED:
				return "staged"
			Outcome.ACTIVATED:
				return "activated"
			Outcome.INVALID:
				return "invalid"
			Outcome.INCOMPATIBLE:
				return "incompatible"
			Outcome.ROLLED_BACK:
				return "rolled_back"
		return "none"

	func error_text() -> String:
		return "\n".join(PackedStringArray(errors))


## Validates a candidate manifest in a fresh inactive registry. The active and
## previous packs are never read or changed by this call.
##
## Staging defaults to CACHE_MODE_IGNORE: a candidate must be validated from its
## own files, not from a previously cached instance of a changed .tres that the
## active pack still holds. Callers may pass CACHE_MODE_REUSE when they know the
## pack shares unchanged resources with the active pack.
func stage(
	manifest_path: String,
	local_protocol_version: int = CURRENT_PROTOCOL_VERSION,
	local_content_schema_version: int = CURRENT_CONTENT_SCHEMA_VERSION,
	cache_mode: ResourceLoader.CacheMode = ResourceLoader.CACHE_MODE_IGNORE
) -> StagingResult:
	var result := StagingResult.new()
	var loaded := Registry.load_and_validate(
		manifest_path,
		local_protocol_version,
		cache_mode,
		local_content_schema_version
	)
	result.errors.assign(loaded.errors)

	if loaded.is_valid():
		result.outcome = StagingResult.Outcome.STAGED
		result.registry = loaded.registry
	elif loaded.failure == Registry.Failure.INCOMPATIBLE:
		result.outcome = StagingResult.Outcome.INCOMPATIBLE
	else:
		result.outcome = StagingResult.Outcome.INVALID

	last_result = result
	last_errors.assign(result.errors)
	return result


## Publishes a previously staged candidate. Returns false without changing the
## store when the result is not a successful staging (failed, already
## activated, or null). The previous active pack is retained for rollback.
func activate(staged: StagingResult) -> bool:
	if staged == null or not staged.is_staged() or staged.registry == null:
		return false
	previous = active
	active = staged.registry
	staged.outcome = StagingResult.Outcome.ACTIVATED
	last_result = staged
	last_errors.clear()
	return true


## Stages and, when valid, immediately activates a candidate. This is the
## convenience path for pollers that have no safe-boundary scheduling to do.
func stage_and_activate(
	manifest_path: String,
	local_protocol_version: int = CURRENT_PROTOCOL_VERSION,
	local_content_schema_version: int = CURRENT_CONTENT_SCHEMA_VERSION,
	cache_mode: ResourceLoader.CacheMode = ResourceLoader.CACHE_MODE_IGNORE
) -> StagingResult:
	var result := stage(
		manifest_path, local_protocol_version, local_content_schema_version, cache_mode
	)
	if result.is_staged():
		activate(result)
	return result


func can_rollback() -> bool:
	return previous != null


## Swaps the retained previous pack back into active. Returns false when there
## is no previous pack, leaving the store untouched. Calling it again swaps the
## two packs back, so a rollback can itself be rolled forward. Each call records
## a fresh ROLLED_BACK result whose registry is the pack it just restored.
func rollback() -> bool:
	if previous == null:
		return false
	var replaced := active
	active = previous
	previous = replaced
	var result := StagingResult.new()
	result.outcome = StagingResult.Outcome.ROLLED_BACK
	result.registry = active
	last_result = result
	last_errors.clear()
	return true


## Name of the most recent operation's outcome ("none" before any operation).
## This is useful for deploy-worker status output and test diagnostics.
func last_outcome_name() -> String:
	if last_result == null:
		return "none"
	return last_result.outcome_name()
