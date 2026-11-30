# RPG Godot

An open-world, classless action RPG built in Godot.

## Documents

- [Game design document](GAME_DESIGN.md) — vision, systems, and future development notes.
- [Combat prototype](docs/COMBAT_PROTOTYPE.md) — controls, kit stats, enemy rules, and architecture.
- [Greatsword skill set spec](docs/specs/greatsword-skill-set.md) — design and acceptance criteria for the five-skill bar.
- [Agent guide](AGENTS.md) — branch, worktree, and pull request workflow for parallel development.

## Play the combat prototype

The first playable slice is a 3D over-the-shoulder arena with a stepped
three-ring layout, double jump, 3D dash, and air slash:

```sh
./run.sh
```

`run.sh` uses `$HOME/Applications/godot/godot`; override it with
`GODOT_BIN=/path/to/godot ./run.sh`.

- `WASD` move, mouse aim
- `Space` jump; press again in midair for the double jump
- `LMB` three-hit combo on the ground; air slash while airborne
- `Shift` dodge / hold to sprint
- `1`–`5` greatsword skills
- `R` reload after death or clear
- `Esc` release the mouse

See [`docs/COMBAT_PROTOTYPE.md`](docs/COMBAT_PROTOTYPE.md) for the full kit,
enemy awareness rules, skill set, arena layout, and architecture.

## Tests

```sh
godot --headless --path . res://tests/combat_smoke.tscn
```

## Getting started

1. Install [Godot 4](https://godotengine.org/) (the prototype targets 4.7.2, Forward+).
2. Open `project.godot` in the editor, or launch it with `./run.sh`.
3. Enable the repository hooks once per clone:

   ```sh
   git config core.hooksPath .githooks
   ```

## Development workflow

`main` is integration-only. Read [`AGENTS.md`](AGENTS.md) before starting work.
