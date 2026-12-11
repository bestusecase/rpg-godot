#!/usr/bin/env bash
# Per-user installer for the RPG launcher on Linux. Needs no root.
#
# Usage:
#   install.sh [--prefix <dir>] [--command-link] [--binary <file>]
#   install.sh --uninstall [--prefix <dir>]
#
# Without --prefix the XDG user directories are used: $XDG_DATA_HOME (default
# ~/.local/share) for the managed install, menu entry and icon, and ~/.local/bin
# for the optional command link. --prefix <dir> replaces that whole root and
# uses the same relative layout (<dir>/share/..., <dir>/bin). Nothing is ever
# written outside the chosen root. Tests and CI use --prefix.
#
# Files placed (APP_ID is fun.ravine.rpg):
#   <data>/rpg-godot/launcher/            managed root: launcher, install.sh,
#                                         update state, installed client
#   <data>/applications/APP_ID.desktop    menu entry
#   <data>/icons/hicolor/scalable/apps/APP_ID.svg
#   <bin>/player-launcher                 symlink, only with --command-link
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true

APP_ID="fun.ravine.rpg"
BIN_NAME="player-launcher"
MARKER=".rpg-launcher-root"

die() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

note() {
  printf 'note: %s\n' "$*"
}

usage() {
  sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mode=install
prefix=""
want_link=0
binary="$here/$BIN_NAME"

while (($# > 0)); do
  case "$1" in
    --prefix)
      (($# >= 2)) && [[ -n "$2" ]] || die "--prefix needs a directory"
      prefix="$2"
      shift 2
      ;;
    --prefix=*)
      prefix="${1#--prefix=}"
      [[ -n "$prefix" ]] || die "--prefix needs a directory"
      shift
      ;;
    --binary)
      (($# >= 2)) && [[ -n "$2" ]] || die "--binary needs a file"
      binary="$2"
      shift 2
      ;;
    --command-link)
      want_link=1
      shift
      ;;
    --uninstall)
      mode=uninstall
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1 (see --help)"
      ;;
  esac
done

if [[ -n "$prefix" ]]; then
  root="$(realpath -m -- "$prefix")"
  root="${root%/}"
  data_home="$root/share"
  bin_home="$root/bin"
else
  [[ -n "${HOME:-}" ]] || die "HOME is not set; pass --prefix <dir>"
  data_home="${XDG_DATA_HOME:-}"
  [[ "$data_home" == /* ]] || data_home="$HOME/.local/share"
  data_home="${data_home%/}"
  bin_home="${HOME%/}/.local/bin"
fi

managed="$data_home/rpg-godot/launcher"
apps_dir="$data_home/applications"
icon_dir="$data_home/icons/hicolor/scalable/apps"
desktop_file="$apps_dir/$APP_ID.desktop"
icon_file="$icon_dir/$APP_ID.svg"
exe="$managed/$BIN_NAME"
link_path="$bin_home/$BIN_NAME"

case "$managed$bin_home" in
  *[$'\n\r"\\`$']*)
    die "unsupported character in the install path (newline, quote, backslash, backtick or dollar): $managed"
    ;;
esac

uninstall_command() {
  local command
  command="$(printf '%q' "$managed/install.sh") --uninstall"
  if [[ -n "$prefix" ]]; then
    command+=" --prefix $(printf '%q' "$root")"
  fi
  printf '%s' "$command"
}

refresh_caches() {
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q "$apps_dir" >/dev/null 2>&1 \
      || note "could not refresh the desktop database; the menu may update at next login"
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1 && [[ -d "$data_home/icons/hicolor" ]]; then
    gtk-update-icon-cache -q -t -f "$data_home/icons/hicolor" >/dev/null 2>&1 \
      || note "could not refresh the icon cache; the icon may update at next login"
  fi
}

# Is the command link absent or ours? Echo nothing; return 0 when it is safe.
link_is_ours() {
  [[ -L "$link_path" ]] && [[ "$(readlink -- "$link_path")" == "$exe" ]]
}

if [[ "$mode" == uninstall ]]; then
  removed=0
  remove_path() {
    if [[ -e "$1" || -L "$1" ]]; then
      rm -rf -- "$1"
      printf 'removed %s\n' "$1"
      removed=1
    fi
  }
  remove_path "$desktop_file"
  remove_path "$icon_file"
  if link_is_ours; then
    remove_path "$link_path"
  elif [[ -e "$link_path" || -L "$link_path" ]]; then
    note "left $link_path in place; it is not a link to this launcher"
  fi
  if [[ -d "$managed" ]]; then
    if [[ -e "$managed/$MARKER" ]]; then
      remove_path "$managed"
      rmdir "$data_home/rpg-godot" 2>/dev/null || true
    else
      note "left $managed in place; it was not created by this installer"
    fi
  fi
  refresh_caches
  if ((removed == 0)); then
    echo "Nothing to remove: the launcher is not installed under $data_home."
  else
    echo "Uninstalled the launcher."
  fi
  echo "Game saves, settings and any files you created were left in place."
  echo "The operating-system credential store was not touched; run 'player-launcher credential forget' before uninstalling to delete a remembered password."
  exit 0
fi

# --- install ---------------------------------------------------------------

template="$here/$APP_ID.desktop.in"
icon_source="$here/$APP_ID.svg"
[[ -f "$binary" && -x "$binary" ]] || die "launcher executable not found or not executable: $binary (expected beside install.sh, or pass --binary)"
[[ -f "$template" ]] || die "desktop entry template not found: $template"
[[ -f "$icon_source" ]] || die "icon not found: $icon_source"

if ((want_link)) && { [[ -e "$link_path" || -L "$link_path" ]]; } && ! link_is_ours; then
  die "$link_path already exists and is not a link to this launcher; not replacing it"
fi

ensure_dir() {
  mkdir -p -- "$1" 2>/dev/null \
    || die "cannot create $1: the install root is not writable; choose another with --prefix <dir>"
  [[ -w "$1" && -x "$1" ]] \
    || die "cannot write to $1: the install root is not writable; choose another with --prefix <dir>"
}

ensure_dir "$managed"
ensure_dir "$apps_dir"
ensure_dir "$icon_dir"
if ((want_link)); then
  ensure_dir "$bin_home"
fi

temporaries=()
cleanup() {
  if ((${#temporaries[@]} > 0)); then
    rm -f -- "${temporaries[@]}"
  fi
}
trap cleanup EXIT

# Write via a same-directory temporary file and rename, so a running launcher
# is never overwritten in place and an interruption leaves the old file.
publish() {
  local source="$1" destination="$2" file_mode="$3" temporary
  temporary="$(mktemp "$(dirname "$destination")/.install.XXXXXX")"
  temporaries+=("$temporary")
  cat -- "$source" >"$temporary"
  chmod "$file_mode" "$temporary"
  mv -f -- "$temporary" "$destination"
}

previous="fresh"
if [[ -f "$exe" ]]; then
  if cmp -s -- "$binary" "$exe"; then
    previous="current"
  else
    previous="older"
  fi
fi

if [[ ! "$binary" -ef "$exe" ]]; then
  publish "$binary" "$exe" 0755
fi
if [[ ! "$here/install.sh" -ef "$managed/install.sh" ]]; then
  publish "${BASH_SOURCE[0]}" "$managed/install.sh" 0755
fi
: >"$managed/$MARKER"
publish "$icon_source" "$icon_file" 0644

exec_value="${exe//%/%%}"
rendered="$(<"$template")"
rendered="${rendered//@EXEC@/\"$exec_value\"}"
rendered="${rendered//@TRYEXEC@/$exe}"
rendered_file="$(mktemp "$apps_dir/.install.XXXXXX")"
temporaries+=("$rendered_file")
printf '%s\n' "$rendered" >"$rendered_file"
publish "$rendered_file" "$desktop_file" 0644

if ((want_link)); then
  ln -sfn -- "$exe" "$link_path"
fi

refresh_caches

case "$previous" in
  fresh) echo "Installed the launcher." ;;
  current) echo "Launcher is already up to date; reinstalled in place." ;;
  older) echo "Upgraded the launcher; update state and the installed client were kept." ;;
esac
echo "  Launcher:   $exe"
echo "  Menu entry: $desktop_file"
echo "  Icon:       $icon_file"
if ((want_link)); then
  echo "  Command:    $link_path"
  case ":${PATH:-}:" in
    *":$bin_home:"*) ;;
    *) note "$bin_home is not on your PATH" ;;
  esac
fi
echo "To uninstall, run:"
echo "  $(uninstall_command)"
