# RPG

A Godot action RPG in development.

## Play the combat prototype

```sh
./run.sh
```

- `WASD` move, mouse aim
- `LMB` three-hit combo
- `Shift` dodge / hold to sprint
- `1` full-3D dash attack
- `R` reload after death or clear
- `Esc` release the mouse

See [`docs/COMBAT_PROTOTYPE.md`](docs/COMBAT_PROTOTYPE.md) for the full kit,
enemy stats, and architecture.

## Tests

```sh
godot --headless --path . res://tests/combat_smoke.tscn
```

## Development workflow

`main` is integration-only. Read [`AGENTS.md`](AGENTS.md) before starting work.
