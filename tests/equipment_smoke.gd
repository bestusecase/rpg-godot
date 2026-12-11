extends Node

## Headless scene-level acceptance test for the local equipment screen.
## Run: godot --headless --path . res://tests/equipment_smoke.tscn
##
## Boots the checked-in content pack, a LevelSimulation (flat arena), a
## PlayerCharacter, the Hud, and the LocalPresentation layer. It exercises the
## same public contracts the game uses: stable content IDs, the equipment
## commands/queries, modal input, unarmed combat, cosmetics, and the HUD.

const ContentRegistryScript = preload("res://scripts/content/content_registry.gd")
const InputSetupScript = preload("res://scripts/input_setup.gd")

const MANIFEST_PATH := "res://content/manifest.json"
const ARENA_SCENE := "res://tests/flat_arena.tscn"

const EXPECTED_EQUIPMENT_IDS: Array[String] = [
	"travellers_hood",
	"iron_helm",
	"leather_jerkin",
	"bronze_cuirass",
	"cloth_leggings",
	"padded_greaves",
	"worn_boots",
	"iron_toed_boots",
	"wooden_buckler",
	"hand_lantern",
	"copper_ring",
	"beaded_bracelet",
	"wolf_fang_charm",
	"fox_tail_charm",
]

var failures: Array[String] = []
var registry: ContentRegistry
var arena: LevelSimulation
var player: PlayerCharacter
var hud: Hud
var presentation: LocalPresentation


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("EQUIPMENT SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("EQUIPMENT SMOKE FAIL: ", failure)
		print("EQUIPMENT SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _test_content()
	if registry == null:
		return
	await _boot_scene()
	if player == null:
		return

	_test_starting_wardrobe()
	await _test_open_and_modal_input()
	await _test_inventory_and_equip_double_click()
	await _test_unarmed()
	await _test_cosmetics_and_two_handed_off_hand()
	_test_accessories()
	await _test_hotbar_and_cooldowns()
	await _test_death_closes_screen()
	await _test_run_end_and_reset_close_screen()

	arena.queue_free()
	await _wait(0.05)


func _test_content() -> void:
	var result = ContentRegistryScript.load_and_validate(MANIFEST_PATH)
	_check(result.is_valid(), "checked-in content pack validates")
	if not result.is_valid():
		for error in result.errors:
			printerr("  ", error)
		return
	registry = result.registry

	var ids: Array[String] = registry.get_ids_in_order("equipment")
	_check(ids.size() == 14, "the pack registers 14 cosmetic EquipmentDefs (got %d)" % ids.size())
	_check(_same_ids(ids, EXPECTED_EQUIPMENT_IDS), "equipment content order matches the starter wardrobe")
	for id in EXPECTED_EQUIPMENT_IDS:
		var definition: EquipmentDef = registry.get_equipment(id)
		_check(definition != null, "equipment '%s' resolves by stable ID" % id)
		if definition != null:
			_check(
				EquipmentDef.is_valid_slot(int(definition.slot)) and
					definition.slot != EquipmentDef.Slot.WEAPON,
				"equipment '%s' declares a valid cosmetic slot" % id
			)
			_check(not definition.display_name.is_empty(), "equipment '%s' has a display name" % id)
			_check(not String(definition.visual_style).is_empty(), "equipment '%s' has a visual style" % id)

	var greatsword: WeaponDef = registry.get_weapon("greatsword")
	var bow: WeaponDef = registry.get_weapon("bow")
	_check(greatsword != null and greatsword.two_handed, "the greatsword is data-defined as two-handed")
	_check(bow != null and bow.two_handed, "the bow is data-defined as two-handed")


func _boot_scene() -> void:
	var setup := InputSetupScript.new()
	add_child(setup)
	await _wait(0.05)

	arena = load(ARENA_SCENE).instantiate()
	add_child(arena)
	await _wait(0.25)
	player = arena.get_node_or_null("Player") as PlayerCharacter
	hud = arena.get_node_or_null("HUD") as Hud
	presentation = arena.get_node_or_null("LocalClient") as LocalPresentation
	_check(player != null, "the arena spawns a local player")
	_check(hud != null, "the arena owns the HUD")
	_check(presentation != null, "the arena owns the local presentation layer")
	if player == null or hud == null or presentation == null:
		player = null
		return
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)


func _test_starting_wardrobe() -> void:
	var equipment := player.get_equipment()
	_check(equipment != null, "the player owns an equipment model")
	if equipment == null:
		return

	_check(player.get_active_weapon_id() == &"greatsword", "the greatsword starts equipped")
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.HELMET) == "travellers_hood",
		"the traveller's hood starts equipped"
	)
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.CHEST) == "leather_jerkin",
		"the leather jerkin starts equipped"
	)
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.LEGGINGS) == "cloth_leggings",
		"the cloth leggings start equipped"
	)
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.BOOTS) == "worn_boots",
		"the worn boots start equipped"
	)
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.OFF_HAND) == "wooden_buckler",
		"the wooden buckler starts equipped"
	)
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.ACCESSORY_1) == "copper_ring",
		"the copper ring starts in the first accessory slot"
	)
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.ACCESSORY_2) == "wolf_fang_charm",
		"the wolf fang charm starts in the second accessory slot"
	)
	_check(not equipment.is_off_hand_active(), "the two-handed starting weapon makes the off-hand inactive")

	var expected_inventory: Array[String] = [
		"bow",
		"iron_helm",
		"bronze_cuirass",
		"padded_greaves",
		"iron_toed_boots",
		"hand_lantern",
		"beaded_bracelet",
		"fox_tail_charm",
	]
	_check(
		_same_ids(equipment.get_inventory_ids(), expected_inventory),
		"the derived inventory matches owned minus equipped"
	)
	_check(
		player.appearance.has_cosmetic("travellers_hood"),
		"the world appearance shows the equipped cosmetic"
	)
	_check(
		not player.appearance.get_cosmetic_node("wooden_buckler").visible,
		"the inactive off-hand is hidden on the world appearance"
	)


func _test_open_and_modal_input() -> void:
	await _press_key(KEY_I)
	_check(hud.is_equipment_open(), "I opens the equipment screen")
	_check(player.modal_input, "the equipment screen sets the modal input flag")
	_check(hud.equipment_panel.visible, "the equipment panel is visible")
	_check(not hud.health_bar.visible, "the normal health bar hides while the screen is open")
	_check(not hud.hotbar.visible, "the hotbar hides while the screen is open")
	_check(not hud.crosshair.visible, "the reticle hides while the screen is open")
	_check(not hud.controls_label.visible, "the controls text hides while the screen is open")
	_check(hud.equipment_health_bar.visible, "a compact health bar stays visible inside the screen")
	for slot in [EquipmentDef.Slot.HELMET, EquipmentDef.Slot.WEAPON]:
		_check(
			hud.equipment_slot_holders.has(slot),
			"the character sheet lays out slot %d" % slot
		)

	# Movement and sprint stay live while the screen is open.
	var before := player.global_position
	Input.action_press("move_forward")
	for _i in 30:
		await get_tree().physics_frame
	Input.action_release("move_forward")
	_check(
		player.global_position.distance_to(before) > 0.4,
		"movement remains live while the equipment screen is open"
	)

	Input.action_press("move_forward")
	Input.action_press("dodge")
	for _i in 30:
		await get_tree().physics_frame
	var sprint_speed := Vector2(player.velocity.x, player.velocity.z).length()
	Input.action_release("dodge")
	Input.action_release("move_forward")
	_check(
		sprint_speed > player.walk_speed + 1.0,
		"sprint remains live while the equipment screen is open (%.1f)" % sprint_speed
	)
	await _wait(0.1)

	# Combat and camera look are suppressed.
	var yaw_before := player.camera_yaw.rotation.y
	var motion := InputEventMouseMotion.new()
	motion.relative = Vector2(120.0, 0.0)
	Input.parse_input_event(motion)
	await get_tree().process_frame
	_check(
		is_equal_approx(player.camera_yaw.rotation.y, yaw_before),
		"camera look is ignored while the equipment screen is open"
	)

	Input.action_press("attack")
	for _i in 4:
		await get_tree().physics_frame
	Input.action_release("attack")
	_check(not player.is_attacking(), "attack input is ignored while the equipment screen is open")
	Input.action_press("skill_1")
	for _i in 4:
		await get_tree().physics_frame
	Input.action_release("skill_1")
	_check(
		player.get_combat_snapshot().state == CombatEnums.State.NORMAL,
		"skill input is ignored while the equipment screen is open"
	)

	# I and Esc both close and restore the normal HUD.
	await _press_key(KEY_ESCAPE)
	_check(not hud.is_equipment_open(), "Esc closes the equipment screen")
	_check(not player.modal_input, "closing clears the modal input flag")
	_check(hud.health_bar.visible, "the normal health bar returns on close")
	_check(hud.hotbar.visible, "the hotbar returns on close")

	await _press_key(KEY_I)
	_check(hud.is_equipment_open(), "the screen reopens with I")
	await _press_key(KEY_I)
	_check(not hud.is_equipment_open(), "I also closes the screen")


func _test_inventory_and_equip_double_click() -> void:
	await _press_key(KEY_I)
	_check(hud.is_equipment_open(), "the equipment screen is open for the inventory test")

	_check(
		_find_card(hud.equipment_inventory, "bow") != null,
		"the unequipped bow appears as an inventory card"
	)
	var single := InputEventMouseButton.new()
	single.button_index = MOUSE_BUTTON_LEFT
	single.pressed = true
	_check(
		not Hud.EquipmentCard.is_double_click(single),
		"a single click is not an equip gesture"
	)
	var double := InputEventMouseButton.new()
	double.button_index = MOUSE_BUTTON_LEFT
	double.pressed = true
	double.double_click = true
	_check(
		Hud.EquipmentCard.is_double_click(double),
		"a double click is the equip gesture"
	)
	_check(
		_double_click(hud.equipment_inventory, "bow"),
		"double-clicking the bow inventory card equips it"
	)
	await _wait(0.05)
	_check(player.get_active_weapon_id() == &"bow", "double-clicking equips the bow")
	_check(
		player.get_equipment().get_equipped_id(EquipmentDef.Slot.WEAPON) == "bow",
		"the weapon slot now holds the bow"
	)
	_check(
		not player.get_equipment().get_inventory_ids().has("bow"),
		"the equipped bow leaves the inventory"
	)
	_check(
		player.get_equipment().get_inventory_ids().has("greatsword"),
		"the unequipped greatsword returns to the inventory"
	)
	_check(player.is_bow_visible(), "the world appearance switches to the bow")
	_check(hud.skill_slots[0].name_label.text == "Evasive", "the hotbar rebuilds for the bow")
	_check(
		not hud.hotbar.visible,
		"the rebuilt hotbar stays hidden while the equipment sheet is open"
	)

	_check(
		_double_click(hud.equipment_slot_holders[EquipmentDef.Slot.WEAPON], "bow"),
		"double-clicking the equipped weapon returns it to the inventory"
	)
	await _wait(0.05)
	_check(
		player.get_equipment().get_equipped_id(EquipmentDef.Slot.WEAPON).is_empty(),
		"the weapon slot is empty after unequipping"
	)


func _test_unarmed() -> void:
	_check(player.get_active_weapon_id() == &"", "an empty weapon slot reports no stable weapon ID")
	_check(player.get_equipped_weapon() == null, "an empty weapon slot has no equipped weapon")
	_check(player.skill_set == null, "unarmed has no weapon skill set")
	_check(hud.skill_slots.size() == 5, "unarmed still renders five hotbar slots")
	for slot in hud.skill_slots:
		_check(slot.skill == null, "unarmed hotbar slot is empty")
	_check(not player.is_sword_visible() and not player.is_bow_visible(), "unarmed shows no weapon mesh")

	var unarmed := player.get_active_weapon()
	_check(unarmed != null, "the unarmed profile exists")
	if unarmed != null:
		_check(unarmed.light1_damage == 6.0, "unarmed light 1 deals 6")
		_check(unarmed.light2_damage == 7.0, "unarmed light 2 deals 7")
		_check(unarmed.finisher_damage == 17.5, "unarmed finisher deals 17.5")
		_check(unarmed.air_slash_damage == 6.0, "unarmed air slash deals 6")
		_check(unarmed.light_windup == 0.12 and unarmed.finisher_recovery == 0.45, "unarmed reuses greatsword timing")

	_check(player.is_off_hand_active(), "the off-hand is active while unarmed")
	_check(
		player.appearance.get_cosmetic_node("wooden_buckler").visible,
		"the off-hand cosmetic appears while unarmed"
	)

	# A real unarmed air attack lands half the greatsword air-slash damage.
	# Combat is suppressed while the sheet is open, so close it for the attack
	# and reopen it for the remaining HUD assertions.
	presentation.close_equipment()
	await _wait(0.03)
	var target := _enemy("Grunt2")
	_park_all_except([target])
	target.set_physics_process(false)
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	player.stage_air_state(1)
	player.set_aim(0.0, 0.0)
	Input.action_press("jump")
	await get_tree().physics_frame
	Input.action_release("jump")
	await get_tree().physics_frame
	await get_tree().physics_frame
	target.stage_at_post(player.global_position + Vector3(0.0, 0.0, -1.0), 1)
	target.health = 80.0
	_check(not player.get_combat_snapshot().on_floor, "the player is airborne for the unarmed air attack")
	Input.action_press("attack")
	await get_tree().physics_frame
	Input.action_release("attack")
	await _wait(0.35)
	_check(
		target.health == 74.0,
		"the unarmed air attack deals 6 damage (hp=%.1f)" % target.health
	)
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	player.cancel_actions()
	await _wait(0.1)
	await _press_key(KEY_I)
	_check(hud.is_equipment_open(), "the equipment screen reopens after the air attack")


func _test_cosmetics_and_two_handed_off_hand() -> void:
	# Equip the greatsword again: two-handed makes the off-hand inactive.
	_check(player.equip_item("greatsword").ok, "the greatsword equips from the inventory")
	_check(not player.is_off_hand_active(), "a two-handed weapon makes the off-hand inactive")
	_check(
		not player.appearance.get_cosmetic_node("wooden_buckler").visible,
		"the inactive off-hand is hidden on the world model"
	)
	_check(
		not hud.equipment_preview.has_cosmetic("wooden_buckler"),
		"the preview omits the inactive off-hand entirely"
	)
	var off_hand_card := _find_card(
		hud.equipment_slot_holders[EquipmentDef.Slot.OFF_HAND], "wooden_buckler"
	)
	_check(off_hand_card != null, "the off-hand slot still shows its item")
	if off_hand_card != null:
		_check(off_hand_card.modulate.a < 0.6, "the inactive off-hand card is dimmed")

	# A weapon never lands in the off-hand slot.
	var off_hand_before := player.get_equipment().get_equipped_id(EquipmentDef.Slot.OFF_HAND)
	player.equip_item("bow")
	_check(
		player.get_equipment().get_equipped_id(EquipmentDef.Slot.OFF_HAND) == off_hand_before,
		"equipping a weapon leaves the off-hand item in place"
	)
	_check(player.get_active_weapon_id() == &"bow", "the weapon goes to the weapon slot instead")

	# Cosmetic swap updates both the world model and the preview.
	_check(
		player.appearance.has_cosmetic("travellers_hood"),
		"the hood is on the world model before the swap"
	)
	_check(player.equip_item("iron_helm").ok, "the iron helm equips from the inventory")
	await _wait(0.05)
	_check(player.appearance.has_cosmetic("iron_helm"), "the world model swaps to the iron helm")
	_check(
		not player.appearance.has_cosmetic("travellers_hood"),
		"the world model drops the swapped-out hood"
	)
	_check(hud.equipment_preview.has_cosmetic("iron_helm"), "the preview swaps to the iron helm")
	_check(
		player.get_equipment().get_inventory_ids().has("travellers_hood"),
		"the swapped-out hood returns to the inventory"
	)

	# Emptying a cosmetic slot removes its appearance and re-equipping restores it.
	_check(
		player.unequip_slot(EquipmentDef.Slot.HELMET).ok,
		"a cosmetic helmet slot can be emptied"
	)
	_check(
		not player.appearance.has_cosmetic("iron_helm"),
		"emptying the slot removes its appearance"
	)
	_check(player.equip_item("iron_helm").ok, "the helmet re-equips")
	_check(player.appearance.has_cosmetic("iron_helm"), "re-equipping restores the appearance")


func _test_accessories() -> void:
	var equipment := player.get_equipment()
	# Empty the first accessory slot, then equip an inventory accessory: it fills
	# the first empty accessory slot.
	_check(
		player.unequip_slot(EquipmentDef.Slot.ACCESSORY_1).ok,
		"the first accessory slot can be emptied"
	)
	_check(equipment.get_inventory_ids().has("copper_ring"), "the unequipped ring returns to the inventory")
	_check(player.equip_item("beaded_bracelet").ok, "an accessory equips from the inventory")
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.ACCESSORY_1) == "beaded_bracelet",
		"the accessory fills the first empty accessory slot"
	)

	var blocked := player.equip_item("copper_ring")
	_check(not blocked.ok, "equipping an accessory with both slots full is blocked")
	_check(
		blocked.message.contains("Both accessory slots are full"),
		"the blocked accessory action explains the rule"
	)
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.ACCESSORY_1) == "beaded_bracelet"
			and equipment.get_equipped_id(EquipmentDef.Slot.ACCESSORY_2) == "wolf_fang_charm",
		"the blocked accessory action leaves both slots untouched"
	)
	hud.equip_equipment_item("copper_ring")
	_check(
		hud.equipment_status.text.contains("Both accessory slots are full"),
		"the HUD status line shows the blocked accessory message"
	)

	# Accessories fit either slot interchangeably.
	_check(player.unequip_slot(EquipmentDef.Slot.ACCESSORY_2).ok, "the second accessory slot can be emptied")
	_check(player.equip_item("copper_ring").ok, "the ring can fill either accessory slot")
	_check(
		equipment.get_equipped_id(EquipmentDef.Slot.ACCESSORY_2) == "copper_ring",
		"an accessory fills the only empty accessory slot"
	)
	_check(player.unequip_slot(EquipmentDef.Slot.ACCESSORY_1).ok, "the first accessory slot can be emptied again")
	_check(player.equip_item("beaded_bracelet").ok, "the bracelet re-equips")
	_check(player.unequip_slot(EquipmentDef.Slot.ACCESSORY_2).ok, "the second slot can be emptied")
	_check(player.equip_item("wolf_fang_charm").ok, "the wolf fang charm re-equips")


func _test_hotbar_and_cooldowns() -> void:
	_check(player.equip_item("bow").ok, "the bow equips for the cooldown test")
	await _wait(0.05)
	_check(hud.skill_slots[0].name_label.text == "Evasive", "the hotbar rebuilds on a weapon change")
	player.set_skill_cooldown(0, 4.0)
	_check(player.get_skill_remaining()[0] > 3.9, "the bow skill starts on cooldown")

	_check(player.equip_item("greatsword").ok, "the greatsword equips while the bow cools down")
	await _wait(0.3)
	_check(player.equip_item("bow").ok, "the bow re-equips")
	await _wait(0.05)
	_check(
		player.get_skill_remaining()[0] < 3.8,
		"per-weapon cooldowns keep ticking while the weapon is in the inventory"
	)
	_check(player.equip_item("greatsword").ok, "the greatsword restores the starting weapon")


func _test_death_closes_screen() -> void:
	# Death is temporary in every mode: it still closes the modal sheet and
	# restores the normal HUD behind the respawn screen.
	if hud.is_equipment_open():
		await _press_key(KEY_I)
	_check(not hud.is_equipment_open(), "the screen is closed before the death check")
	await _press_key(KEY_I)
	_check(hud.is_equipment_open(), "the screen opens before a non-ending death")
	player.take_damage(player.max_health * 2.0)
	await _wait(0.1)
	_check(not arena.ended, "death leaves the run running")
	_check(not hud.is_equipment_open(), "death closes the equipment screen")
	_check(not player.modal_input, "death clears the modal input flag")
	_check(hud.health_bar.visible, "death restores the normal HUD widgets")
	_check(hud.hotbar.visible, "death restores the hotbar")
	_check(hud.is_death_visible(), "death opens the respawn screen")

	arena.reset()
	await _wait(0.15)
	player = arena.get_node_or_null("Player") as PlayerCharacter
	hud = arena.get_node_or_null("HUD") as Hud
	presentation = arena.get_node_or_null("LocalClient") as LocalPresentation
	_check(player != null, "reset after death spawns a fresh player")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)


func _test_run_end_and_reset_close_screen() -> void:
	if hud.is_equipment_open():
		await _press_key(KEY_I)
	_check(not hud.is_equipment_open(), "the screen is closed before the death check")
	await _press_key(KEY_I)
	_check(hud.is_equipment_open(), "the screen opens before the lethal hit")
	player.take_damage(player.max_health * 2.0)
	await _wait(0.1)
	_check(not arena.ended, "the lethal hit stays a temporary death")
	_check(hud.is_death_visible(), "the lethal hit opens the respawn screen")
	_check(not hud.is_equipment_open(), "death closes the equipment screen")
	_check(not player.modal_input, "death clears the modal input flag")
	_check(hud.health_bar.visible, "death restores the normal HUD widgets")
	_check(hud.hotbar.visible, "death restores the hotbar")

	arena.reset()
	await _wait(0.15)
	player = arena.get_node_or_null("Player") as PlayerCharacter
	_check(player != null, "reset spawns a fresh player")
	if player == null:
		return
	hud = arena.get_node_or_null("HUD") as Hud
	presentation = arena.get_node_or_null("LocalClient") as LocalPresentation
	_check(not hud.is_death_visible(), "reset hides the death screen")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)

	await _press_key(KEY_I)
	_check(hud.is_equipment_open(), "the screen reopens after reset")
	arena.reset()
	await _wait(0.1)
	_check(not hud.is_equipment_open(), "reset closes the equipment screen")
	_check(hud.health_bar.visible, "reset restores the normal HUD")


# --- Helpers ---------------------------------------------------------------

func _enemy(node_name: String) -> Node:
	return arena.get_node_or_null(node_name)


func _park_all_except(keep: Array) -> void:
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if keep.has(enemy):
			continue
		enemy.global_position = Vector3(-12.0, 0.05, 12.0)


func _find_card(container: Control, item_id: String) -> Control:
	if container == null:
		return null
	for child in container.get_children():
		if typeof(child.get("item_id")) == TYPE_STRING and String(child.get("item_id")) == item_id:
			return child as Control
	return null


func _double_click(container: Control, item_id: String) -> bool:
	var card := _find_card(container, item_id)
	if card == null:
		return false
	card.activate()
	return true


func _press_key(keycode: int) -> void:
	var down := InputEventKey.new()
	down.physical_keycode = keycode
	down.pressed = true
	Input.parse_input_event(down)
	await get_tree().process_frame
	var up := InputEventKey.new()
	up.physical_keycode = keycode
	up.pressed = false
	Input.parse_input_event(up)
	await get_tree().process_frame


func _same_ids(left: Array, right: Array) -> bool:
	if left.size() != right.size():
		return false
	for index in left.size():
		if String(left[index]) != String(right[index]):
			return false
	return true


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
