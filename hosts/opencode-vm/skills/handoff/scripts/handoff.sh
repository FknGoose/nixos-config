#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: handoff.sh <command> [options]

commands:
  init      create or reuse the current session folder
  path      print the current session folder
  inbox     move files from inbox/ into the current session's inputs/
  list      list session folders
  help      show this help

options:
  --title TITLE        human title for init; normalized to YYYY-MM-DD-<slug>
  --session-id ID      override OPENCODE_SESSION_ID
  --root DIR           override the handoff root
  --no-inbox           do not move inbox/ during init
EOF
}

command="init"
title=""
sid="${OPENCODE_SESSION_ID:-}"
root="${HANDOFF_ROOT:-}"
no_inbox=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    init|path|inbox|list|help)
      command="$1"
      shift
      ;;
    --title)
      [ "$#" -ge 2 ] || { echo "handoff: --title needs a value" >&2; exit 2; }
      title="$2"
      shift 2
      ;;
    --session-id)
      [ "$#" -ge 2 ] || { echo "handoff: --session-id needs a value" >&2; exit 2; }
      sid="$2"
      shift 2
      ;;
    --root)
      [ "$#" -ge 2 ] || { echo "handoff: --root needs a value" >&2; exit 2; }
      root="$2"
      shift 2
      ;;
    --no-inbox)
      no_inbox=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "handoff: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "$root" ]; then
  if [ -d /handoff ]; then
    root=/handoff
  else
    root=/out
  fi
fi

sessions="$root/sessions"
inbox="$root/inbox"

slugify() {
  local value="$1"
  value="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')"
  value="$(printf '%s' "$value" | LC_ALL=C sed -e 's/[^a-z0-9]\+/-/g' -e 's/^-//' -e 's/-$//')"
  value="$(printf '%s' "$value" | cut -c1-64)"
  value="$(printf '%s' "$value" | sed -e 's/-$//')"
  [ -n "$value" ] || value="session"
  printf '%s' "$value"
}

normalize_title() {
  local raw="$1"
  local slug
  slug="$(slugify "$raw")"
  case "$slug" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-*)
      printf '%s' "$slug"
      ;;
    *)
      printf '%s-%s' "$(date +%F)" "$slug"
      ;;
  esac
}

find_session() {
  local wanted="$1"
  [ -d "$sessions" ] || return 0
  grep -rlF --include=SESSION.md "session_id: $wanted" "$sessions" 2>/dev/null |
    head -n 1 || true
}

read_title() {
  local dir="$1"
  sed -n 's/^title: //p' "$dir/SESSION.md" 2>/dev/null | head -n 1 || true
}

set_title() {
  local dir="$1"
  local wanted="$2"
  if grep -q '^title:' "$dir/SESSION.md" 2>/dev/null; then
    sed -i "s|^title: .*|title: $wanted|" "$dir/SESSION.md"
  else
    printf 'title: %s\n' "$wanted" >> "$dir/SESSION.md"
  fi
}

rename_tui() {
  local wanted_sid="$1"
  local wanted_title="$2"
  if ! command -v opencode >/dev/null 2>&1; then
    return 0
  fi
  local payload
  payload="$(jq -n --arg title "$wanted_title" '{title:$title}')"
  if ! opencode api patch "/api/session/$wanted_sid" --data "$payload" >/dev/null 2>&1; then
    echo "handoff: warning: could not rename the TUI session to: $wanted_title" >&2
  fi
}

move_inbox() {
  local dir="$1"
  local inputs="$dir/inputs"
  [ -d "$inbox" ] || return 0
  local first
  first="$(find "$inbox" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)"
  [ -n "$first" ] || return 0
  mkdir -p "$inputs"
  local entry name target
  while IFS= read -r -d '' entry; do
    name="$(basename "$entry")"
    target="$inputs/$name"
    if [ -e "$target" ]; then
      target="$inputs/$name.$(date +%s)"
    fi
    mv "$entry" "$target"
  done < <(find "$inbox" -mindepth 1 -maxdepth 1 -print0)
}

write_session() {
  local dir="$1"
  local wanted_sid="$2"
  local wanted_title="$3"
  cat > "$dir/SESSION.md" <<EOF
session_id: $wanted_sid
title: $wanted_title
date: $(date -Iseconds)
inputs: inputs/
EOF
}

host_path() {
  local dir="$1"
  case "$dir" in
    /handoff/*)
      printf '~/Opencode/handoff/%s\n' "${dir#/handoff/}"
      ;;
    /out/*)
      printf '~/Opencode/vm-out/%s\n' "${dir#/out/}"
      ;;
    *)
      printf '%s\n' "$dir"
      ;;
  esac
}

print_paths() {
  local dir="$1"
  printf 'VM:   %s\n' "$dir"
  printf 'HOST: %s\n' "$(host_path "$dir")"
}

case "$command" in
  help)
    usage
    ;;

  path)
    [ -n "$sid" ] || { echo "handoff: OPENCODE_SESSION_ID is not set" >&2; exit 1; }
    found="$(find_session "$sid")"
    [ -n "$found" ] || { echo "handoff: no session folder for $sid" >&2; exit 1; }
    print_paths "$(dirname "$found")"
    ;;

  list)
    [ -d "$sessions" ] || exit 0
    find "$sessions" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort
    ;;

  inbox)
    [ -n "$sid" ] || { echo "handoff: OPENCODE_SESSION_ID is not set" >&2; exit 1; }
    found="$(find_session "$sid")"
    [ -n "$found" ] || { echo "handoff: no session folder for $sid" >&2; exit 1; }
    dir="$(dirname "$found")"
    mkdir -p "$dir/inputs"
    move_inbox "$dir"
    print_paths "$dir"
    ;;

  init)
    [ -n "$sid" ] || { echo "handoff: OPENCODE_SESSION_ID is not set" >&2; exit 1; }
    mkdir -p "$sessions" "$inbox"

    found="$(find_session "$sid")"
    if [ -n "$found" ]; then
      dir="$(dirname "$found")"
      current_title="$(read_title "$dir")"
      [ -n "$current_title" ] || current_title="$(basename "$dir")"

      if [ -n "$title" ]; then
        wanted="$(normalize_title "$title")"
        if [ "$wanted" != "$current_title" ]; then
          target="$sessions/$wanted"
          if [ -e "$target" ] && [ "$target" != "$dir" ]; then
            suffix=2
            while [ -e "$target-$suffix" ]; do
              suffix=$((suffix + 1))
            done
            target="$target-$suffix"
            wanted="$(basename "$target")"
          fi
          if [ "$target" != "$dir" ]; then
            mv "$dir" "$target"
            dir="$target"
          fi
          set_title "$dir" "$wanted"
          current_title="$wanted"
        fi
      fi

      mkdir -p "$dir/inputs"
      rename_tui "$sid" "$current_title"
      [ "$no_inbox" -eq 1 ] || move_inbox "$dir"
      print_paths "$dir"
      exit 0
    fi

    if [ -z "$title" ]; then
      title="$(basename "$PWD")"
    fi
    wanted="$(normalize_title "$title")"
    target="$sessions/$wanted"
    if [ -e "$target" ]; then
      suffix=2
      while [ -e "$target-$suffix" ]; do
        suffix=$((suffix + 1))
      done
      target="$target-$suffix"
      wanted="$(basename "$target")"
    fi
    mkdir -p "$target/inputs"
    write_session "$target" "$sid" "$wanted"
    rename_tui "$sid" "$wanted"
    [ "$no_inbox" -eq 1 ] || move_inbox "$target"
    print_paths "$target"
    ;;

  *)
    usage >&2
    exit 2
    ;;
esac
