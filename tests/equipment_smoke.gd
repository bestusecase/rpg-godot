extends Node

## Headless scene-level acceptance suite for the local equipment screen.
## Run: godot --headless --path . res://tests/equipment_smoke.tscn
##
## Boots the real checked-in content pack, the flat arena LevelSimulation, a
## local PlayerCharacter, the Hud, and LocalPresentation. It drives the same
## public equipment/HUD contracts the game uses and never reaches into private
## actor state.

const ContentRegistryScript = preload("res://scripts/content/content_registry.gd")
const EnemyScript = preload("res://scripts/enemy.gd")

const MANIFEST_PATH := "res://content/manifest.json"

var failures: Array[String] = []
var arena: Node
var player: PlayerCharacter
var hud: Hud
var local_client: Node
var registry: ContentRegistry


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	Engine.time_scale = 1.0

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
	var result = ContentRegistryScript.load_and_validate(MANIFEST_PATH)
	_check(result.is_valid(), "checked-in content pack validates")
	if not result.is_valid():
		for error in result.errors:
			printerr("  ", error)
		return
	registry = result.registry
	_test_content_catalogue()

	arena = load("res://tests/flat_arena.tscn").instantiate()
	add_child(arena)
	await _wait(0.25)
	_reacquire()
	_check(player != null, "the simulation spawns the local player")
	_check(hud != null, "the local HUD exists")
	_check(hud.equipment_screen != null, "the HUD binds the equipment screen")
	if player == null or hud == null:
		return
	_park_enemies()

	_test_starting_equipment_and_inventory()
	_test_appearance_matches_equipment()
	await _test_open_movement_and_modal_input()
	await _test_double_click_equip_and_unequip()
	await _test_unarmed_state()
	await _test_two_handed_off_hand_rule()
	await _test_accessories()
	await _test_weapon_hotbar_and_cooldowns()
	await _test_attack_weapon_snapshot()
	await _test_death_and_reset_close_screen()

	arena.queue_free()
	await _wait(0.1)


func _test_content_catalogue() -> void:
	_check(registry.get_ids("equipment").size() == 14, "the pack registers 14 equipment items")
	var catalogue: Array[EquipmentDef] = registry.get_equipment_catalogue()
	_check(catalogue.size() == 14, "the equipment catalogue exposes every cosmetic item")
	for equipment_id in [
		"travellers_hood", "iron_helm", "leather_jerkin", "bronze_cuirass",
		"cloth_leggings", "padded_greaves", "worn_boots", "iron_toed_boots",
		"wooden_buckler", "hand_lantern", "copper_ring", "beaded_bracelet",
		"wolf_fang_charm", "fox_tail_charm",
	]:
		_check(
			registry.get_equipment(equipment_id) != null,
			"equipment '%s' resolves by stable ID" % equipment_id
		)
	var greatsword: WeaponDef = registry.get_weapon("greatsword")
	var bow: WeaponDef = registry.get_weapon("bow")
	_check(greatsword != null and greatsword.two_handed, "the greatsword is two-handed")
	_check(bow != null and bow.two_handed, "the bow is two-handed")


func _test_starting_equipment_and_inventory() -> void:
	var expected := {
		EquipmentSlots.Slot.WEAPON: &"greatsword",
		EquipmentSlots.Slot.HELMET: &"travellers_hood",
		EquipmentSlots.Slot.CHEST: &"leather_jerkin",
		EquipmentSlots.Slot.LEGGINGS: &"cloth_leggings",
		EquipmentSlots.Slot.BOOTS: &"worn_boots",
		EquipmentSlots.Slot.OFF_HAND: &"wooden_buckler",
		EquipmentSlots.Slot.ACCESSORY_1: &"copper_ring",
		EquipmentSlots.Slot.ACCESSORY_2: &"wolf_fang_charm",
	}
	for slot in EquipmentSlots.ALL:
		_check(
			player.get_equipped_item_id(slot) == StringName(expected[slot]),
			"%s starts with %s" % [EquipmentSlots.slot_name(slot), expected[slot]]
		)
	_check(
		player.get_active_weapon_id() == &"greatsword",
		"the starting weapon slot drives the greatsword"
	)
	var inventory_ids := _inventory_ids()
	_check(
		inventory_ids == [
			&"bow",
			&"iron_helm",
			&"bronze_cuirass",
			&"padded_greaves",
			&"iron_toed_boots",
			&"hand_lantern",
			&"beaded_bracelet",
			&"fox_tail_charm",
		],
		"the derived inventory lists every owned item that is not equipped (got %s)"
			% [inventory_ids]
	)
	_check(
		not player.is_off_hand_active(),
		"the starting wooden buckler is inactive behind the two-handed greatsword"
	)


func _test_appearance_matches_equipment() -> void:
	_check(
		player.visual.get_node_or_null("Equipment_Helmet") != null,
		"the world model shows the equipped helmet"
	)
	_check(
		player.visual.get_node_or_null("Equipment_Chest") != null,
		"the world model shows the equipped chest"
	)
	_check(
		player.visual.get_node_or_null("Equipment_Leggings") != null,
		"the world model shows the equipped leggings"
	)
	_check(
		player.visual.get_node_or_null("Equipment_Boots") != null,
		"the world model shows the equipped boots"
	)
	_check(
		player.visual.get_node_or_null("Equipment_Accessory1") != null,
		"the world model shows accessory 1"
	)
	_check(
		player.visual.get_node_or_null("Equipment_Accessory2") != null,
		"the world model shows accessory 2"
	)
	_check(
		player.visual.get_node_or_null("Equipment_OffHand") == null,
		"the world model omits the inactive off-hand"
	)
	var preview := hud.equipment_screen.preview_root
	_check(preview.get_node_or_null("Equipment_Helmet") != null, "the preview shows the helmet")
	_check(preview.get_node_or_null("Equipment_Chest") != null, "the preview shows the chest")
	_check(preview.get_node_or_null("Equipment_OffHand") == null, "the preview omits the inactive off-hand")
	_check(preview.get_node_or_null("SwordPivot") != null, "the preview owns the greatsword pivot")
	_check(preview.get_node_or_null("BowPivot") != null, "the preview owns the bow pivot")


func _test_open_movement_and_modal_input() -> void:
	await _send_action("equipment")
	_check(hud.is_equipment_open(), "I opens the equipment screen")
	_check(player.modal_input, "opening the screen sets the player's modal input flag")
	_check(not hud.health_bar.visible, "the normal health bar is hidden")
	_check(not hud.hotbar.visible, "the normal hotbar is hidden")
	_check(not hud.crosshair.visible, "the reticle is hidden")
	_check(not hud.controls_label.visible, "the controls text is hidden")
	_check(hud.equipment_screen.compact_health_bar.visible, "the compact health bar stays visible")
	_check(
		hud.controls_label.text.contains("I  equipment"),
		"the controls text names the equipment key"
	)

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	var start := player.global_position
	Input.action_press("move_forward")
	await _wait(0.3)
	Input.action_release("move_forward")
	await _wait(0.05)
	_check(
		player.global_position.distance_to(start) > 0.2,
		"movement stays live while the screen is open"
	)

	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	await _wait(0.1)
	Input.action_press("move_forward")
	Input.action_press("dodge")
	await _wait(0.5)
	var sprint_speed := Vector2(player.velocity.x, player.velocity.z).length()
	Input.action_release("dodge")
	Input.action_release("move_forward")
	_check(sprint_speed > 6.0, "sprint stays live while the screen is open (speed %.1f)" % sprint_speed)
	_check(player.state == PlayerCharacter.State.NORMAL, "the held sprint key does not start a dodge")
	await _wait(0.1)

	var yaw_before := player.camera_yaw.rotation.y
	var motion := InputEventMouseMotion.new()
	motion.relative = Vector2(240.0, 0.0)
	Input.parse_input_event(motion)
	await _wait(0.05)
	_check(
		is_equal_approx(player.camera_yaw.rotation.y, yaw_before),
		"camera look is ignored while the screen is open"
	)

	await _press_and_release("attack")
	_check(not player.is_attacking(), "attack input is ignored while the screen is open")
	await _press_and_release("jump")
	_check(player.velocity.y <= 0.1, "jump input is ignored while the screen is open")
	await _press_and_release("skill_1")
	_check(
		player.state != PlayerCharacter.State.SKILL,
		"skill input is ignored while the screen is open"
	)

	await _send_action("ui_cancel")
	_check(not hud.is_equipment_open(), "Esc closes the equipment screen")
	_check(not player.modal_input, "closing the screen clears the modal input flag")
	_check(hud.health_bar.visible and hud.hotbar.visible and hud.crosshair.visible, "the normal HUD returns")


func _test_double_click_equip_and_unequip() -> void:
	await _send_action("equipment")
	var helm_card = _inventory_card(&"iron_helm")
	_check(helm_card != null, "the iron helm appears in the inventory")
	if helm_card == null:
		return
	_single_click(helm_card)
	await _wait(0.05)
	_check(
		player.get_equipped_item_id(EquipmentSlots.Slot.HELMET) == &"travellers_hood",
		"a single click does not equip"
	)
	_double_click(helm_card)
	await _wait(0.05)
	_check(
		player.get_equipped_item_id(EquipmentSlots.Slot.HELMET) == &"iron_helm",
		"double-clicking an inventory card equips it"
	)
	_check(
		player.get_equipped_item(EquipmentSlots.Slot.HELMET) == registry.get_equipment("iron_helm"),
		"the equipped helmet is the validated registry resource"
	)
	_check(
		_inventory_ids().has(&"travellers_hood"),
		"the previously equipped helmet returns to the inventory"
	)
	_check(
		player.visual.get_node("Equipment_Helmet").get_meta("equipment_id") == "iron_helm",
		"the world appearance updates to the new helmet"
	)
	_check(
		hud.equipment_screen.preview_root.get_node("Equipment_Helmet").get_meta("equipment_id") == "iron_helm",
		"the preview appearance updates to the new helmet"
	)

	var hood_card = _inventory_card(&"travellers_hood")
	_check(hood_card != null, "the displaced hood appears in the inventory")
	if hood_card != null:
		_single_click(hood_card)
		_check(
			player.get_equipped_item_id(EquipmentSlots.Slot.HELMET) == &"iron_helm",
			"single-clicking another card still does not equip"
		)

	var helmet_slot = hud.equipment_screen.slot_cards[EquipmentSlots.Slot.HELMET]
	_double_click(helmet_slot)
	await _wait(0.05)
	_check(
		player.get_equipped_item_id(EquipmentSlots.Slot.HELMET).is_empty(),
		"double-clicking an equipped slot unequips it"
	)
	_check(
		player.visual.get_node_or_null("Equipment_Helmet") == null,
		"emptying a cosmetic slot removes its appearance"
	)
	_check(
		hud.equipment_screen.preview_root.get_node_or_null("Equipment_Helmet") == null,
		"emptying a cosmetic slot removes it from the preview"
	)
	var empty_helm = _inventory_card(&"travellers_hood")
	_check(empty_helm != null, "the unequipped hood is back in the inventory")
	if empty_helm != null:
		_double_click(empty_helm)
		await _wait(0.05)
		_check(
			player.get_equipped_item_id(EquipmentSlots.Slot.HELMET) == &"travellers_hood",
			"equipping the hood restores the appearance"
		)
		_check(
			player.visual.get_node_or_null("Equipment_Helmet") != null,
			"the restored helmet is visible in the world"
		)
	await _send_action("equipment")


func _test_unarmed_state() -> void:
	await _send_action("equipment")
	var result := hud.unequip_slot(EquipmentSlots.Slot.WEAPON)
	_check(result.is_ok(), "the weapon slot can be emptied")
	_check(player.is_unarmed(), "an empty weapon slot enters unarmed")
	_check(player.get_active_weapon_id().is_empty(), "unarmed reports no equipped weapon ID")
	_check(player.get_active_weapon() != null, "unarmed still supplies a code-built profile")
	_check(
		player.get_active_skill_set_id().is_empty(),
		"unarmed exposes no content skill-set stable ID"
	)
	_check(hud.skill_slots.size() == 5, "the unarmed hotbar keeps five slots")
	var all_empty := true
	for slot in hud.skill_slots:
		if slot.skill != null:
			all_empty = false
	_check(all_empty, "every unarmed hotbar slot is empty")
	_check(not player.is_sword_visible(), "unarmed shows no sword mesh")
	_check(not player.is_bow_visible(), "unarmed shows no bow mesh")
	var unarmed := player.get_active_weapon()
	_check(unarmed.light1_damage == 6.0, "unarmed light 1 deals half greatsword damage")
	_check(unarmed.light2_damage == 7.0, "unarmed light 2 deals half greatsword damage")
	_check(unarmed.finisher_damage == 17.5, "unarmed finisher deals half greatsword damage")
	_check(unarmed.air_slash_damage == 6.0, "unarmed air slash deals half greatsword damage")
	_check(
		unarmed.air_mode == WeaponDef.AirMode.AIR_SLASH,
		"unarmed keeps an airborne attack"
	)
	_check(player.is_off_hand_active(), "the off-hand is active while unarmed")
	_check(
		player.visual.get_node_or_null("Equipment_OffHand") != null,
		"the off-hand appears on the character while unarmed"
	)
	_check(
		hud.equipment_screen.preview_root.get_node_or_null("Equipment_OffHand") != null,
		"the off-hand appears in the preview while unarmed"
	)
	_check(
		_inventory_ids().has(&"greatsword") and _inventory_ids().has(&"bow"),
		"both weapons return to the inventory while unarmed"
	)
	await _send_action("equipment")

	var target = _first_enemy()
	if target != null:
		_stage_melee_target(target)
		await _press_and_release("attack")
		await _wait(0.3)
		_check(
			is_equal_approx(target.health, 74.0),
			"the unarmed light attack deals 6 (hp=%.1f)" % target.health
		)
		await _wait(0.4)
		target.health = 80.0

	player.global_position = Vector3(0.0, 3.0, 0.0)
	player.velocity = Vector3.ZERO
	player.stage_air_state(1)
	await _wait(0.12)
	await _press_and_release("attack")
	await _wait(0.03)
	_check(
		player.get_combat_snapshot().air_slash_active,
		"unarmed LMB in midair starts the air attack"
	)
	player.set_physics_process(false)
	player.cancel_actions()
	player.global_position = Vector3(0.0, 0.05, 0.0)
	player.velocity = Vector3.ZERO
	player.set_physics_process(true)
	await _wait(0.1)


func _test_two_handed_off_hand_rule() -> void:
	await _send_action("equipment")
	_check(hud.equip_item(&"greatsword").is_ok(), "the greatsword can be equipped again")
	_check(not player.is_off_hand_active(), "a two-handed weapon makes the off-hand inactive")
	_check(
		player.get_equipped_item_id(EquipmentSlots.Slot.OFF_HAND) == &"wooden_buckler",
		"the inactive off-hand stays in its slot"
	)
	_check(
		player.visual.get_node_or_null("Equipment_OffHand") == null,
		"the inactive off-hand is hidden on the character"
	)
	_check(
		hud.equipment_screen.preview_root.get_node_or_null("Equipment_OffHand") == null,
		"the inactive off-hand is hidden in the preview"
	)
	var off_hand_card = hud.equipment_screen.slot_cards[EquipmentSlots.Slot.OFF_HAND]
	_check(off_hand_card.dimmed, "the inactive off-hand slot is dimmed")
	_check(off_hand_card.name_label.text.contains("inactive"), "the inactive off-hand is labelled")
	_check(
		not player.can_equip_item_in_slot(&"bow", EquipmentSlots.Slot.OFF_HAND),
		"a weapon cannot fill the off-hand slot"
	)
	_check(
		player.can_equip_item_in_slot(&"hand_lantern", EquipmentSlots.Slot.OFF_HAND),
		"a cosmetic off-hand item fits the off-hand slot"
	)
	_check(
		hud.unequip_slot(EquipmentSlots.Slot.WEAPON).is_ok(),
		"the two-handed weapon can be removed"
	)
	_check(player.is_off_hand_active(), "removing the two-handed weapon reactivates the off-hand")
	_check(
		player.visual.get_node_or_null("Equipment_OffHand") != null,
		"the reactivated off-hand returns to the character"
	)
	await _send_action("equipment")


func _test_accessories() -> void:
	await _send_action("equipment")
	_check(hud.unequip_slot(EquipmentSlots.Slot.ACCESSORY_1).is_ok(), "accessory 1 can be emptied")
	_check(hud.unequip_slot(EquipmentSlots.Slot.ACCESSORY_2).is_ok(), "accessory 2 can be emptied")
	_check(
		hud.equip_item(&"beaded_bracelet").is_ok(),
		"an accessory equips into the first empty accessory slot"
	)
	_check(
		player.get_equipped_item_id(EquipmentSlots.Slot.ACCESSORY_1) == &"beaded_bracelet",
		"the first accessory fills slot 1"
	)
	_check(
		hud.equip_item(&"fox_tail_charm").is_ok(),
		"a second accessory fills the remaining slot"
	)
	_check(
		player.get_equipped_item_id(EquipmentSlots.Slot.ACCESSORY_2) == &"fox_tail_charm",
		"the second accessory fills slot 2"
	)
	var before_ids := _inventory_ids()
	var blocked := hud.equip_item(&"copper_ring")
	_check(not blocked.is_ok(), "a third accessory is rejected when both slots are full")
	_check(
		blocked.code == EquipmentResult.Code.ACCESSORIES_FULL,
		"the rejection reports the full-accessory rule"
	)
	_check(
		blocked.message == "Both accessory slots are full — unequip one first.",
		"the full-accessory message is explicit"
	)
	_check(
		hud.equipment_screen.status_label.text == blocked.message,
		"the status line shows the blocked action"
	)
	_check(
		_inventory_ids() == before_ids,
		"the blocked accessory leaves the equipment untouched"
	)
	_check(
		hud.unequip_slot(EquipmentSlots.Slot.ACCESSORY_1).is_ok(),
		"an accessory can be removed after the rejection"
	)
	_check(
		player.get_equipped_item_id(EquipmentSlots.Slot.ACCESSORY_1).is_empty(),
		"the removed accessory slot is empty"
	)
	_check(
		hud.equipment_screen.status_label.text.is_empty(),
		"a successful action clears the status line"
	)
	_check(hud.equip_item(&"copper_ring").is_ok(), "the rejected accessory fits the freed slot")
	_check(
		player.get_equipped_item_id(EquipmentSlots.Slot.ACCESSORY_1) == &"copper_ring",
		"the accessory fills the first empty slot after one is freed"
	)
	await _send_action("equipment")


func _test_weapon_hotbar_and_cooldowns() -> void:
	await _send_action("equipment")
	_check(hud.equip_item(&"greatsword").is_ok(), "the greatsword is equipped for the cooldown check")
	player.set_skill_cooldown(0, 4.0)
	_check(hud.equip_item(&"bow").is_ok(), "equipping the bow succeeds")
	_check(
		hud.skill_slots[0].name_label.text == "Evasive",
		"the hotbar rebuilds for the bow"
	)
	_check(not hud.hotbar.visible, "a rebuilt hotbar stays hidden behind the open sheet")
	await _wait(0.25)
	_check(hud.equip_item(&"greatsword").is_ok(), "re-equipping the greatsword succeeds")
	_check(
		hud.skill_slots[0].name_label.text == "Dash",
		"the hotbar rebuilds for the greatsword"
	)
	_check(
		player.get_skill_remaining()[0] < 3.8,
		"the greatsword cooldown kept ticking while the bow was equipped"
	)
	await _send_action("equipment")


func _test_attack_weapon_snapshot() -> void:
	var target = _first_enemy()
	if target == null:
		_check(false, "an enemy is available for the weapon snapshot check")
		return
	target.health = 80.0
	_stage_melee_target(target)
	_check(hud.equip_item(&"greatsword").is_ok(), "the snapshot check starts on the greatsword")
	await _press_and_release("attack")
	_check(player.is_attacking(), "the greatsword attack starts")
	var result := hud.equip_item(&"bow")
	_check(result.is_ok(), "the bow can be equipped during the windup")
	_check(
		player.get_combat_snapshot().sword_visible and not player.get_combat_snapshot().bow_visible,
		"the in-flight attack keeps the greatsword mesh"
	)
	_check(hud.equip_item(&"iron_helm").is_ok(), "a cosmetic can be equipped during the windup")
	_check(
		player.visual.get_node("Equipment_Helmet").get_meta("equipment_id") == "travellers_hood",
		"a cosmetic change waits for the in-flight action"
	)
	_check(
		hud.equipment_screen.preview_root.get_node("Equipment_Helmet").get_meta("equipment_id")
			== "travellers_hood",
		"the preview does not get ahead of the in-flight action"
	)
	await _wait(0.3)
	_check(
		is_equal_approx(target.health, 68.0),
		"the in-flight attack deals greatsword damage, not bow damage (hp=%.1f)" % target.health
	)
	await _wait(0.4)
	_check(
		player.get_combat_snapshot().bow_visible and not player.get_combat_snapshot().sword_visible,
		"the bow appears after the attack settles"
	)
	_check(
		player.visual.get_node("Equipment_Helmet").get_meta("equipment_id") == "iron_helm",
		"the deferred cosmetic appears after the attack settles"
	)
	_check(
		hud.equipment_screen.preview_root.get_node("Equipment_Helmet").get_meta("equipment_id")
			== "iron_helm",
		"the preview catches up after the attack settles"
	)
	target.health = 80.0
	hud.equip_item(&"greatsword")


func _test_death_and_reset_close_screen() -> void:
	await _send_action("equipment")
	_check(hud.is_equipment_open(), "the screen is open before death")
	player.take_damage(999.0, Vector3.ZERO)
	await _wait(0.25)
	_check(not hud.is_equipment_open(), "death closes the equipment screen")
	_check(not player.modal_input, "death clears the modal input flag")
	_check(hud.overlay.visible, "the death overlay is visible")
	_check(hud.health_bar.visible, "the normal health bar returns on the end screen")

	Engine.time_scale = 1.0
	arena.reset()
	await _wait(0.25)
	_reacquire()
	_park_enemies()
	await _send_action("equipment")
	_check(hud.is_equipment_open(), "the reset player can open the screen")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.apply_hit(999.0, 1.0, Vector3.ZERO, "finisher")
	await _wait(0.3)
	_check(not hud.is_equipment_open(), "a clear run end closes the equipment screen")
	_check(hud.overlay.visible and hud.title_label.text == "AREA CLEARED", "the clear overlay is visible")
	_check(hud.health_bar.visible, "the normal health bar returns on the clear screen")

	Engine.time_scale = 1.0
	arena.reset()
	await _wait(0.25)
	_reacquire()
	_park_enemies()
	await _send_action("equipment")
	_check(hud.is_equipment_open(), "the post-clear player can open the screen")
	arena.reset()
	await _wait(0.25)
	_reacquire()
	_check(not hud.is_equipment_open(), "reset closes the equipment screen")
	_check(not player.modal_input, "reset clears the modal input flag")


func _reacquire() -> void:
	player = arena.get_node_or_null("Player")
	hud = arena.get_node_or_null("HUD")
	local_client = arena.get_node_or_null("LocalClient")


func _inventory_ids() -> Array:
	var ids: Array = []
	for item in player.get_inventory_items():
		if item is WeaponDef:
			ids.append((item as WeaponDef).id)
		elif item is EquipmentDef:
			ids.append((item as EquipmentDef).id)
	return ids


func _inventory_card(item_id: StringName):
	var screen := hud.equipment_screen
	for card in screen.inventory_cards:
		if card.item_id == item_id:
			return card
	return null


func _double_click(control: Control) -> void:
	var event := InputEventMouseButton.new()
	event.button_index = MOUSE_BUTTON_LEFT
	event.pressed = true
	event.double_click = true
	control.call("handle_gui_input", event)


func _single_click(control: Control) -> void:
	var event := InputEventMouseButton.new()
	event.button_index = MOUSE_BUTTON_LEFT
	event.pressed = true
	event.double_click = false
	control.call("handle_gui_input", event)


func _send_action(action: StringName) -> void:
	var event := InputEventAction.new()
	event.action = action
	event.pressed = true
	Input.parse_input_event(event)
	await _wait(0.06)


func _press_and_release(action: StringName) -> void:
	Input.action_press(action)
	await _wait(0.04)
	Input.action_release(action)
	await _wait(0.02)


func _first_enemy():
	var enemies := get_tree().get_nodes_in_group("enemies")
	return enemies[0] if not enemies.is_empty() else null


func _park_enemies() -> void:
	var index := 0
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-12.0 + float(index) * 0.7, 0.05, 12.0)
		index += 1


func _stage_melee_target(enemy: Node) -> void:
	for other in get_tree().get_nodes_in_group("enemies"):
		if other != enemy:
			other.global_position = Vector3(-12.0, 0.05, 12.0)
	enemy.set_physics_process(false)
	enemy.stage_at_post(player.global_position + Vector3(0.0, 0.0, -1.4), EnemyScript.State.IDLE)
	player.camera_yaw.rotation.y = 0.0
	player.set_aim(0.0, 0.0)
	player.visual.rotation.y = 0.0


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
