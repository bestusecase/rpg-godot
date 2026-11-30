class_name WeaponSkillSet
extends Resource

## An ordered weapon skill loadout. Index 0 is hotbar slot 1. A null entry is
## drawn as an empty slot and ignored by input.

@export var id: StringName = &""
@export var display_name: String = ""
@export var skills: Array[SkillDef] = []
