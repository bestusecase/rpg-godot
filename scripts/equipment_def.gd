class_name EquipmentDef
extends Resource

## Pure-data definition of one owned cosmetic item. It has a stable content ID,
## a character-sheet slot, a procedural visual style, and a small palette. It
## deliberately carries no combat stats: cosmetic gear never changes balance.
##
## Runtime ownership and equipped state live on the player character. Accessory
## definitions may name either accessory slot; the character treats both as
## interchangeable destinations.

enum VisualStyle {
	HOOD,
	HELM,
	JERKIN,
	CUIRASS,
	CLOTH_LEGGINGS,
	PADDED_GREAVES,
	BOOTS,
	PLATE_BOOTS,
	BUCKLER,
	LANTERN,
	RING,
	BRACELET,
	CHARM,
	TAIL,
}

@export_group("Identity")
@export var id: StringName = &""
@export var display_name: String = ""
@export var slot: int = EquipmentSlots.Slot.HELMET
@export var visual_style: VisualStyle = VisualStyle.HOOD

@export_group("Palette")
@export var primary_color: Color = Color(0.55, 0.42, 0.28)
@export var secondary_color: Color = Color(0.34, 0.26, 0.18)
@export var accent_color: Color = Color(0.82, 0.70, 0.42)


func get_slot_name() -> String:
	return EquipmentSlots.slot_name(slot)
