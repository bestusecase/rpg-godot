# Agent Guide

This repository is developed by multiple agents in parallel. Follow these rules
so concurrent work never collides.

## Ground rules

1. **Never work directly on `main`.** `main` is the integration branch. A
   shared pre-push hook rejects direct pushes to it; all work happens on a
   short-lived branch and lands through a pull request.
2. **One task = one branch = one worktree.** Never share a worktree between
   agents. Two agents editing the same checkout will corrupt each other's work.
3. **Read `GAME_DESIGN.md` before implementing gameplay.** Treat the
   **Future Development** section as design notes, not approved scope.
4. **Keep PRs small and focused.** One system or fix per PR makes review and
   merge conflicts manageable.

## Starting work

Use your agent harness's worktree tool if it has one (for example OpenCode's
`worktree_create`). Otherwise:

```sh
./scripts/agent-worktree.sh create feat/skills-system
cd "$(./scripts/agent-worktree.sh path feat/skills-system)"
```

This creates a sibling worktree at `../RPG GODOT-worktrees/feat-skills-system`
from the latest `origin/main`, on a new branch.

Then, inside the worktree:

```sh
# do the work
git add -A
git commit -m "Add weapon skill data model"
git push -u origin HEAD
gh pr create --fill --base main
```

## Branch names

| Prefix     | Use for                        |
| ---------- | ------------------------------ |
| `feat/`    | New gameplay or systems        |
| `fix/`     | Bug fixes                      |
| `refactor/`| Internal restructuring         |
| `docs/`    | Documentation only             |
| `chore/`   | Tooling, CI, housekeeping      |

## Finishing work

1. Push the branch and open a PR against `main`.
2. Confirm the PR has no merge conflicts. If `main` moved, merge `origin/main`
   into your branch and resolve conflicts **in the worktree**, never on `main`.
3. Squash-merge the PR (`gh pr merge --squash --delete-branch`).
4. Remove the worktree: `./scripts/agent-worktree.sh remove <branch>`.

## Repository protection

GitHub does not offer server-side branch protection on free private repos, so
`main` is guarded by the tracked `.githooks/pre-push` hook. Every clone must
enable it once:

```sh
git config core.hooksPath .githooks
```

Do not bypass it with `--no-verify` or `ALLOW_MAIN_PUSH=1` unless you are
performing intentional repository administration.

## Godot notes

- The `.godot/` directory is machine-local cache. Never commit it.
- Open the project in Godot once to regenerate the cache after pulling.
- Commit `.tscn`, `.tres`, and `.uid` files; they are source, not build output.
- If two PRs touch the same `.tscn`, prefer regenerating the scene in the editor
  over hand-merging the text.

## Agent skills

### Issue tracker

Issues and specs live in GitHub Issues for `bestusecase/rpg-godot`, driven by the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

Five canonical roles (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`) map to same-named labels. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context layout: one `GLOSSARY.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.
