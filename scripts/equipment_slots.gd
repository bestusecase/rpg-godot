class_name EquipmentSlots
extends RefCounted

## Canonical equipment slot order shared by the character, the equipment screen,
## and the content validator. Slot order is also the inventory sort order.
##
## Weapons live in the weapon slot. Accessories are interchangeable: an item
## whose definition uses either accessory slot may fill either character slot.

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

const ALL: Array[int] = [
	Slot.WEAPON,
	Slot.HELMET,
	Slot.CHEST,
	Slot.LEGGINGS,
	Slot.BOOTS,
	Slot.OFF_HAND,
	Slot.ACCESSORY_1,
	Slot.ACCESSORY_2,
]

const ARMOR_SLOTS: Array[int] = [
	Slot.HELMET,
	Slot.CHEST,
	Slot.LEGGINGS,
	Slot.BOOTS,
]

const WEAPON_SIDE_SLOTS: Array[int] = [
	Slot.WEAPON,
	Slot.OFF_HAND,
	Slot.ACCESSORY_1,
	Slot.ACCESSORY_2,
]

const ACCESSORY_SLOTS: Array[int] = [Slot.ACCESSORY_1, Slot.ACCESSORY_2]

const SLOT_LABELS := {
	Slot.WEAPON: "Weapon",
	Slot.HELMET: "Helmet",
	Slot.CHEST: "Chest",
	Slot.LEGGINGS: "Leggings",
	Slot.BOOTS: "Boots",
	Slot.OFF_HAND: "Off-hand",
	Slot.ACCESSORY_1: "Accessory 1",
	Slot.ACCESSORY_2: "Accessory 2",
}


static func slot_name(slot: int) -> String:
	return String(SLOT_LABELS.get(slot, "Unknown"))


static func is_accessory(slot: int) -> bool:
	return slot == Slot.ACCESSORY_1 or slot == Slot.ACCESSORY_2


## True when an item category may fill the requested character slot.
## Accessories are interchangeable; every other category maps one-to-one.
static func accepts(item_slot: int, target_slot: int) -> bool:
	if is_accessory(item_slot):
		return is_accessory(target_slot)
	return item_slot == target_slot


static func sort_order(slot: int) -> int:
	return ALL.find(slot)
