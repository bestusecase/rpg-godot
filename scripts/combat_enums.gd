class_name CombatEnums
extends RefCounted

## Canonical combat state values shared by the actors, the move-set runtime, the
## skill-cast module, and the enemy modules. `PlayerCharacter` and
## `EnemyCharacter` expose same-named enum aliases for existing call sites.

enum State { NORMAL, DODGE, SKILL, DEAD }
enum AttackPhase { WINDUP, ACTIVE, RECOVERY }
enum SkillPhase { WINDUP, CHARGE, ACTIVE, RECOVERY, HOP_UP, DROP, DIVE, IMPACT, LAUNCH, BURST }
## Enemy action states. CHASE stays first so existing scene-level tests can
## select it directly; IDLE and RETURN keep their original appended order.
enum EnemyState { CHASE, WINDUP, ACTIVE, RECOVER, STUN, CARRIED, DEAD, IDLE, RETURN }
