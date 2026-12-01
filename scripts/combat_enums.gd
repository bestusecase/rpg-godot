class_name CombatEnums
extends RefCounted

## Canonical combat state values shared by the actor, the move-set runtime, and
## the skill-cast module. `PlayerCharacter` keeps same-named enums for existing
## call sites; their order must match this file (asserted by the move-set smoke
## test).

enum State { NORMAL, DODGE, SKILL, DEAD }
enum AttackPhase { WINDUP, ACTIVE, RECOVERY }
enum SkillPhase { WINDUP, CHARGE, ACTIVE, RECOVERY, HOP_UP, DROP, DIVE, IMPACT, LAUNCH, BURST }
