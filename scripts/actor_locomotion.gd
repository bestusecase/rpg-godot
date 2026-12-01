class_name ActorLocomotion
extends RefCounted

## One locomotion request produced by the move-set runtime and applied by the
## actor body. The body remains the only owner of gravity and `move_and_slide`;
## the runtime only describes what should happen this tick.

enum Mode {
	## Assign velocity, but do not move this tick (start/end-of-action handoff).
	NONE,
	## Set the requested velocity and call `move_and_slide`.
	SLIDE,
	## Trace a dash step with collide-and-slide. The body owns the CharacterBody
	## API; the runtime owns the dash distance and direction.
	DASH,
}

enum Vertical {
	## Leave the current vertical velocity alone.
	PRESERVE,
	## Use `vertical_velocity` exactly.
	SET,
	## Let the body apply gravity to the current vertical velocity.
	GRAVITY,
}

var mode := Mode.NONE
var vertical := Vertical.PRESERVE
## When true the body keeps its current planar velocity; otherwise
## `planar_velocity` replaces the x/z components.
var preserve_planar := false
var planar_velocity := Vector3.ZERO
var vertical_velocity := 0.0
var dash_dir := Vector3.ZERO
var dash_step := 0.0
