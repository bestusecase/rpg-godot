class_name PlayerEquipment
extends RefCounted

## Owned and equipped item state for one player.
##
## Every character owns both starting weapons and the fourteen starter cosmetic
## items from the moment it is configured. There is no loot, shop, crafting, or
## acquisition in this pass. Each item is unique and has no quantity; the
## inventory is derived as owned items minus equipped items.
##
## The unarmed state is an empty weapon slot, not an inventory item. All changes
## are immediate and return a typed result. A failed change leaves the previous
## equipment untouched so callers can map the message straight to the HUD status
## line.
##
## This class is local-session state only. It has no network protocol, snapshot,
## or save-schema surface yet.

const Slot := EquipmentDef.Slot

const WEAPON_SLOT := Slot.WEAPON
const OFF_HAND_SLOT := Slot.OFF_HAND
const ACCESSORY_SLOTS: Array[int] = [Slot.ACCESSORY_1, Slot.ACCESSORY_2]
const SLOT_ORDER: Array[int] = [
	Slot.WEAPON,
	Slot.HELMET,
	Slot.CHEST,
	Slot.LEGGINGS,
	Slot.BOOTS,
	Slot.OFF_HAND,
	Slot.ACCESSORY_1,
	Slot.ACCESSORY_2,
]

const ACCESSORIES_FULL_MESSAGE := "Both accessory slots are full — unequip one first."
const OFF_HAND_INACTIVE_MESSAGE := "Off-hand inactive while a two-handed weapon is equipped."
const EMPTY_INVENTORY_MESSAGE := "Your inventory is empty — every owned item is equipped."

class Result:
	extends RefCounted

	var ok := false
	var message := ""

	func _init(success: bool = true, text: String = "") -> void:
		ok = success
		message = text


var registry: ContentRegistry = null

var _owned_weapon_ids: Array[String] = []
var _owned_equipment_ids: Array[String] = []
var _content_order: Dictionary = {}
var _equipped: Dictionary = {}


## Binds the equipment model to a validated registry and the character's owned
## catalog. `starting_equipped` maps slot ints to stable item IDs. Unknown or
## non-owned starting IDs are ignored rather than partially applied.
func configure(
	content_registry: ContentRegistry,
	weapon_ids: Array,
	equipment_ids: Array,
	starting_equipped: Dictionary = {}
) -> void:
	registry = content_registry
	_owned_weapon_ids.clear()
	_owned_equipment_ids.clear()
	_content_order.clear()
	_equipped.clear()

	var order_index := 0
	for value in weapon_ids:
		var id := String(value)
		if id.is_empty() or _owned_weapon_ids.has(id):
			continue
		_owned_weapon_ids.append(id)
		_content_order[id] = order_index
		order_index += 1
	for value in equipment_ids:
		var id := String(value)
		if id.is_empty() or _owned_equipment_ids.has(id) or _content_order.has(id):
			continue
		_owned_equipment_ids.append(id)
		_content_order[id] = order_index
		order_index += 1

	for slot_value in starting_equipped.keys():
		var slot := int(slot_value)
		var id := String(starting_equipped[slot_value])
		if not is_owned(id) or not _accepts_slot(id, slot):
			continue
		_set_equipped(slot, id)


## Rebinds the same stable IDs to a newer validated registry after a live
## content update. Owned/equipped selections are preserved.
func rebind_registry(content_registry: ContentRegistry) -> void:
	registry = content_registry


func is_owned(item_id: String) -> bool:
	return _owned_weapon_ids.has(item_id) or _owned_equipment_ids.has(item_id)


func get_owned_weapon_ids() -> Array[String]:
	return _owned_weapon_ids.duplicate()


func get_owned_equipment_ids() -> Array[String]:
	return _owned_equipment_ids.duplicate()


## Stable ID currently equipped in a slot, or an empty string for an empty slot.
func get_equipped_id(slot: int) -> String:
	return String(_equipped.get(slot, ""))


## Resolves the equipped item in a slot to its validated WeaponDef/EquipmentDef.
func get_equipped_resource(slot: int) -> Resource:
	var id := get_equipped_id(slot)
	if id.is_empty() or registry == null:
		return null
	return registry.get_resource(id)


func get_equipped_weapon() -> WeaponDef:
	return get_equipped_resource(WEAPON_SLOT) as WeaponDef


func get_equipped_cosmetics() -> Array[EquipmentDef]:
	var items: Array[EquipmentDef] = []
	for slot in SLOT_ORDER:
		if slot == WEAPON_SLOT:
			continue
		var item := get_equipped_resource(slot) as EquipmentDef
		if item != null:
			items.append(item)
	return items


func is_equipped(item_id: String) -> bool:
	for slot in _equipped.keys():
		if String(_equipped[slot]) == item_id:
			return true
	return false


func get_equipped_slot(item_id: String) -> int:
	for slot in _equipped.keys():
		if String(_equipped[slot]) == item_id:
			return int(slot)
	return -1


## Derived inventory: every owned item that is not currently equipped. Items are
## sorted by fixed slot order, then by their content (manifest) order.
func get_inventory_ids() -> Array[String]:
	var ids: Array[String] = []
	for slot in SLOT_ORDER:
		var bucket: Array[String] = []
		for candidate in _owned_catalog():
			if is_equipped(candidate):
				continue
			if _sort_slot_for(candidate) != slot:
				continue
			bucket.append(candidate)
		bucket.sort_custom(_sort_by_content_order)
		ids.append_array(bucket)
	return ids


## Equips one owned item into its slot. A weapon goes to the weapon slot; an
## accessory fills the first empty accessory slot and is rejected when both are
## occupied. Equipping into an occupied slot returns the previous item to the
## derived inventory automatically.
func equip_item(item_id: String) -> Result:
	if registry == null:
		return Result.new(false, "Equipment is unavailable without validated content.")
	if not is_owned(item_id):
		return Result.new(false, "You do not own '%s'." % _display_name(item_id))

	if is_equipped(item_id):
		return Result.new(true, "")

	var target := _target_slot_for(item_id)
	if target < 0:
		if _is_accessory_item(item_id):
			return Result.new(false, ACCESSORIES_FULL_MESSAGE)
		return Result.new(false, "'%s' cannot be equipped." % _display_name(item_id))

	_set_equipped(target, item_id)
	return Result.new(true, "")


## Clears one slot. Empty slots are legal and return a successful no-op.
func unequip_slot(slot: int) -> Result:
	if slot < 0 or slot >= EquipmentDef.SLOT_NAMES.size():
		return Result.new(false, "Unknown equipment slot.")
	_equipped.erase(slot)
	return Result.new(true, "")


func is_off_hand_active() -> bool:
	var weapon := get_equipped_weapon()
	return weapon == null or not weapon.two_handed


func get_status_message() -> String:
	if get_equipped_id(OFF_HAND_SLOT).is_empty():
		return ""
	if not is_off_hand_active():
		return OFF_HAND_INACTIVE_MESSAGE
	return ""


## Returns the display name for a stable item ID, or the ID itself when the
## registry cannot resolve it.
func get_item_name(item_id: String) -> String:
	var name := _display_name(item_id)
	return name if not name.is_empty() else item_id


## Resolves an owned item ID to its validated WeaponDef/EquipmentDef resource.
func get_item_resource(item_id: String) -> Resource:
	return registry.get_resource(item_id) if registry != null else null


func get_item_slot(item_id: String) -> int:
	return _sort_slot_for(item_id)


func _set_equipped(slot: int, item_id: String) -> void:
	# An item is unique, so never leave it in two slots at once.
	for existing in _equipped.keys():
		if int(existing) != slot and String(_equipped[existing]) == item_id:
			_equipped.erase(existing)
	_equipped[slot] = item_id


func _owned_catalog() -> Array[String]:
	var ids: Array[String] = []
	ids.append_array(_owned_weapon_ids)
	ids.append_array(_owned_equipment_ids)
	return ids


func _accepts_slot(item_id: String, slot: int) -> bool:
	var declared := _declared_slot(item_id)
	if declared < 0:
		return false
	if EquipmentDef.is_accessory_slot(declared):
		return EquipmentDef.is_accessory_slot(slot)
	return declared == slot


func _target_slot_for(item_id: String) -> int:
	if _owned_weapon_ids.has(item_id):
		return WEAPON_SLOT
	var declared := _declared_slot(item_id)
	if declared < 0 or declared == Slot.WEAPON:
		return -1
	if EquipmentDef.is_accessory_slot(declared):
		for slot in ACCESSORY_SLOTS:
			if get_equipped_id(slot).is_empty():
				return slot
		return -1
	return declared


## The slot an item declares in content. Weapons report the weapon slot;
## cosmetic items report their own slot (accessories keep their declared
## accessory slot for inventory ordering but may equip into either).
func _declared_slot(item_id: String) -> int:
	if _owned_weapon_ids.has(item_id):
		return WEAPON_SLOT
	var equipment := _equipment_for(item_id)
	return int(equipment.slot) if equipment != null else -1


func _sort_slot_for(item_id: String) -> int:
	return _declared_slot(item_id)


func _is_accessory_item(item_id: String) -> bool:
	return EquipmentDef.is_accessory_slot(_declared_slot(item_id))


func _equipment_for(item_id: String) -> EquipmentDef:
	if registry == null:
		return null
	return registry.get_equipment(item_id)


func _display_name(item_id: String) -> String:
	if registry == null:
		return ""
	var resource := registry.get_resource(item_id)
	if resource is WeaponDef:
		return (resource as WeaponDef).display_name
	if resource is EquipmentDef:
		return (resource as EquipmentDef).display_name
	return ""


func _sort_by_content_order(left: String, right: String) -> bool:
	var left_index := int(_content_order.get(left, 1 << 30))
	var right_index := int(_content_order.get(right, 1 << 30))
	if left_index == right_index:
		return left < right
	return left_index < right_index
