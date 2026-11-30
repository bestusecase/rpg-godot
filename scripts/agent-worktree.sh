#!/usr/bin/env bash
# Create, locate, and remove isolated git worktrees for parallel agent work.
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
REPO_NAME="$(basename "$ROOT")"
WORKTREE_ROOT="${WORKTREE_ROOT:-$(dirname "$ROOT")/${REPO_NAME}-worktrees}"

# Branch names may contain slashes; map them to flat directory names.
dir_for_branch() {
  printf '%s/%s' "$WORKTREE_ROOT" "${1//\//-}"
}

usage() {
  cat <<'EOF'
Usage: scripts/agent-worktree.sh <command> [args]

Commands:
  create <branch> [base]   Create a worktree and branch from <base> (default: main)
  path <branch>            Print the worktree path for <branch>
  list                     List worktrees
  remove <branch>          Remove the worktree and its local branch
EOF
}

cleanup() {
  local branch="${1:?branch name required}"
  local dir
  dir="$(dir_for_branch "$branch")"

  if git worktree list --porcelain | grep -Fqx "worktree $dir"; then
    git worktree remove "$dir"
  else
    echo "No worktree found at $dir" >&2
  fi

  # Squash merges rewrite history, so a merged branch is not an ancestor of
  # main and needs a force delete. The worktree removal above already refuses
  # to run while changes are dirty.
  if git show-ref --verify --quiet "refs/heads/$branch"; then
    git branch -D "$branch"
  fi
}

case "${1:-}" in
  create)
    branch="${2:?branch name required}"
    base="${3:-main}"
    dir="$(dir_for_branch "$branch")"

    if [ -e "$dir" ]; then
      echo "Worktree path already exists: $dir" >&2
      exit 1
    fi
    if git show-ref --verify --quiet "refs/heads/$branch"; then
      echo "Branch already exists: $branch" >&2
      exit 1
    fi

    git fetch origin "$base"
    mkdir -p "$WORKTREE_ROOT"
    git worktree add -b "$branch" "$dir" "origin/$base"
    echo
    echo "Worktree ready: $dir"
    ;;
  path)
    dir_for_branch "${2:?branch name required}"
    echo
    ;;
  list)
    git worktree list
    ;;
  remove)
    cleanup "${2:?branch name required}"
    ;;
  *)
    usage
    exit 1
    ;;
esac
