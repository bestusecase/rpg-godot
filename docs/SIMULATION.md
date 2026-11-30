# Simulation and presentation

The town and arena share one authoritative simulation. Local play and the
planned dedicated server run the same world code; only the presentation adapter
differs.

## Seam

| Layer | Script | Owns |
| --- | --- | --- |
| Simulation | `scripts/simulation/level_simulation.gd` | Environment and geometry hooks, navmesh bake, player slots, enemy slots, world tick, environmental death, enemy clear state, run outcome |
| Town rules | `scripts/town.gd` | Coastal geometry, spawn layout, fountain animation, harbour kill plane |
| Arena rules | `scripts/arena.gd` | Tier geometry, spawn layout |
| Local client | `scripts/client/local_presentation.gd` | HUD wiring, end overlay, client-local hitstop, mouse capture, `R` reset |

`LevelSimulation` never reads the HUD, never pauses the scene tree, and never
reloads a scene. It emits `run_ended(outcome, title, color)` and
`run_reset`. The local adapter turns those into an overlay and a fresh HUD bind.

## Actor slots

- `spawn_player_slot(slot_id, position, local_control)` creates a player body.
  A headless server sets `local_control` to false and keeps the slot in the
  simulation.
- `spawn_enemy(name, position, brute)` creates a grunt or brute from the shared
  scene and the archetype profile.
- Brute stats no longer live as inline scene overrides; the profile is in
  `LevelSimulation.BRUTE_PROFILE` so a server-only scene can spawn the same
  roster.
- Enemy death removes the enemy from the active slot array immediately, even
  while the corpse finishes its short visual tween.

## Headless zero-player workflow

Set `spawn_local_player = false` before adding a `town.gd` node, or instantiate
it directly:

```gdscript
var sim = load("res://scripts/town.gd").new()
sim.spawn_local_player = false
add_child(sim)
await get_tree().process_frame
sim.simulation_ticks # advances without a client
sim.reset()          # replaces actors in place; no HUD or camera required
```

`tests/town_smoke.tscn` exercises this path every run.

## Run outcomes

- Clearing every enemy sets `run_outcome = "clear"` and emits `run_ended`.
- The last living player dying sets `run_outcome = "death"` and emits
  `run_ended`. A co-op world will keep running while another slot is alive.
- The world keeps ticking after both outcomes. Only the client overlays change.
- `R` while the run is ended calls `reset()`: actors are freed and respawned,
  geometry and navmesh stay, and the HUD rebinds to the new player.
