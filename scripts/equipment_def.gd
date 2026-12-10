class_name EquipmentDef
extends Resource

## Pure-data definition of one cosmetic equipment item. It carries a stable ID,
## a display name, the slot the item belongs to, and the style/colour data the
## shared appearance builder needs. It deliberately has no gameplay stats:
## cosmetic gear never changes combat balance.
##
## Weapons are a separate content type (`WeaponDef`). The unarmed profile is
## built in code and is never an EquipmentDef or an inventory item.

enum Slot {
	WEAPON,
	HELMET,
	CHEST,
	LEGGINGS,
	BOOTS,
	OFF_HAND,
	ACCESSORY_1,
	ACCESSORY_2,
}

## Stable manifest/registry names for the slot enum, in slot order.
const SLOT_NAMES: Array[String] = [
	"weapon",
	"helmet",
	"chest",
	"leggings",
	"boots",
	"off_hand",
	"accessory_1",
	"accessory_2",
]

@export_group("Identity")
@export var id: StringName = &""
@export var display_name: String = ""
@export var slot: Slot = Slot.HELMET

@export_group("Appearance")
## Procedural appearance style used by the shared cosmetic builder.
@export var visual_style: StringName = &""
@export var primary_color: Color = Color(0.55, 0.45, 0.32)
@export var secondary_color: Color = Color(0.30, 0.24, 0.18)


static func is_valid_slot(value: int) -> bool:
	return value >= int(Slot.WEAPON) and value <= int(Slot.ACCESSORY_2)


static func slot_name(value: int) -> String:
	if not is_valid_slot(value):
		return ""
	return SLOT_NAMES[value]


static func is_accessory_slot(value: int) -> bool:
	return value == int(Slot.ACCESSORY_1) or value == int(Slot.ACCESSORY_2)
