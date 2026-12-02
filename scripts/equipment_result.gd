class_name EquipmentResult
extends RefCounted

## Typed outcome of one equipment command. The HUD displays the result message
## and may branch on the code without inspecting player internals.

enum Code {
	OK,
	UNKNOWN_ITEM,
	NOT_OWNED,
	WRONG_SLOT,
	ACCESSORIES_FULL,
	EMPTY_SLOT,
	OFF_HAND_INACTIVE,
}

var code: Code = Code.OK
var message := ""
var slot := -1
var item_id: StringName = &""


static func success(
	new_slot: int = -1, new_item_id: StringName = &"", new_message := ""
) -> EquipmentResult:
	var result := EquipmentResult.new()
	result.code = Code.OK
	result.slot = new_slot
	result.item_id = new_item_id
	result.message = new_message
	return result


static func failure(new_code: Code, new_message: String) -> EquipmentResult:
	var result := EquipmentResult.new()
	result.code = new_code
	result.message = new_message
	return result


func is_ok() -> bool:
	return code == Code.OK
