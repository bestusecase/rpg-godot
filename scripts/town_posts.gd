class_name TownPosts
extends RefCounted

## Deploy-only anchor table for the coastal town.
##
## Spawn posts are named positions on the authored town geometry. A content
## pack selects which named posts the player and enemy rosters use, but the
## anchor coordinates themselves are scene data: a live content update can
## never move a body into water, inside a house, or off the navmesh. Content
## validation resolves every referenced post ID against this table.
##
## IDs are permanent for the lifetime of the anchor. Renaming one is a
## structural change because a content pack may already reference it.

const POSTS := {
	# East gate: the single-player spawn and three co-op entry offsets around it.
	"player_east_gate": Vector3(44.0, 0.05, 14.0),
	"player_east_gate_south": Vector3(46.0, 0.05, 14.0),
	"player_east_gate_west": Vector3(44.0, 0.05, 16.0),
	"player_east_gate_southwest": Vector3(46.0, 0.05, 16.0),
	# Plaza: the summoner boss and its grunt honour guard around the fountain.
	"plaza_summoner": Vector3(8.0, 0.05, 1.0),
	"plaza_grunt_west": Vector3(3.0, 0.05, -2.0),
	"plaza_grunt_east": Vector3(13.0, 0.05, -2.0),
	# Market: the forward scout on the east approach and the stall street.
	"market_forward_scout": Vector3(26.0, 0.05, 18.0),
	"market_stall_street": Vector3(10.0, 0.05, 14.0),
	"market_archer": Vector3(30.0, 0.05, 12.0),
	"market_grunt": Vector3(7.0, 0.05, 9.0),
	# Docks: the two piers, the cargo lane, and the open waterfront.
	"docks_pier_west": Vector3(-20.0, 0.25, 30.0),
	"docks_pier_east": Vector3(-4.0, 0.25, 30.0),
	"docks_cargo_lane": Vector3(-12.0, 0.05, 23.0),
	"docks_waterfront": Vector3(-18.0, 0.05, 21.0),
	# Fields: the tree strip and the crop rows.
	"fields_tree_strip": Vector3(38.0, 0.05, -22.0),
	"fields_crop_rows": Vector3(40.0, 0.05, -26.0),
	"fields_archer": Vector3(33.0, 0.05, -18.0),
	"fields_dagger": Vector3(43.0, 0.05, -17.0),
}


## True when id names a deploy-time spawn anchor. IDs are checked verbatim.
static func has_post(post_id: String) -> bool:
	return POSTS.has(post_id)


## Returns the anchor position, or Vector3.ZERO for an unknown ID. Callers
## validate references before spawning; validation never guesses a fallback.
static func position(post_id: String) -> Vector3:
	return POSTS.get(post_id, Vector3.ZERO)


## Sorted anchor IDs for diagnostics and content authoring.
static func ids() -> Array[String]:
	var names: Array[String] = []
	for post_id in POSTS.keys():
		names.append(String(post_id))
	names.sort()
	return names
