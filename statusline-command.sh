#!/usr/bin/env bash
# Claude Code status line, two rows, truecolor
#
#  Row 1  ▌ repo  ⎇ branch  ·  ◆ model ◔ effort  ·  +added −removed vs main  ·  $cost
#  Row 2  ctx ███░░░ 12%  │  ctx 53k ↑45k ↓8k  │  today 1.2M  │  5h ██░░ 8%  7d █░░░ 2%
#
# The diff segment shows only when main or origin/main exists. "today" is dimmed while its cache is older than 5 minutes.

# Decimal point and number formats stay C whatever the user's locale (printf "%.0f" fails on "8.5" under fr_FR)
export LC_ALL=C

# ── Today's tokens, all sessions: the scan runs detached ───────────────────────
# Claude Code cancels a status line run when a new update arrives, so the scan is its own process,
# started by the script with --scan-today, and only one runs at a time across sessions (a mkdir lock)
CACHE="${TMPDIR:-/tmp}/claude-statusline-alltokens.cache"
LOCK="$CACHE.lock"
scan_today() {
  if ! mkdir "$LOCK" 2>/dev/null; then
    # A scan killed before it could remove its lock leaves it behind: one older than 10 minutes is taken over
    [ -n "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ] || exit 0
    rm -rf "$LOCK" && mkdir "$LOCK" 2>/dev/null || exit 0
  fi
  trap 'rm -f "$CACHE.tmp.$$"; rmdir "$LOCK" 2>/dev/null' EXIT
  local start
  start=$(date -v0H -v0M -v0S +%s 2>/dev/null || date -d 'today 00:00' +%s)
  find "$HOME/.claude/projects" -name '*.jsonl' -mtime -1 -print0 2>/dev/null \
    | xargs -0 cat 2>/dev/null \
    | jq -rn --argjson start "$start" '
        [inputs | select(.type == "assistant" and .message.usage != null
                         and ((.timestamp // "1970-01-01T00:00:00Z" | sub("\\.[0-9]+"; "") | fromdateiso8601) >= $start))
         | {id: (.message.id // .uuid), u: .message.usage}]
        | unique_by(.id)
        | map((.u.input_tokens // 0) + (.u.output_tokens // 0)
              + (.u.cache_creation_input_tokens // 0))
        | add // 0' > "$CACHE.tmp.$$" 2>/dev/null \
    && mv "$CACHE.tmp.$$" "$CACHE"
}
if [ "${1:-}" = "--scan-today" ]; then
  scan_today
  exit 0
fi

# Runs a command in a session of its own, so cancelling this script does not stop it
detach() {
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup "$@" </dev/null >/dev/null 2>&1 &
  elif command -v perl >/dev/null 2>&1; then
    nohup perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or exit 1' "$@" </dev/null >/dev/null 2>&1 &
  else
    nohup "$@" </dev/null >/dev/null 2>&1 &
  fi
  disown 2>/dev/null
}

input=$(cat)

# Without jq nothing can be read: one plain line, no error
if ! command -v jq >/dev/null 2>&1; then
  printf 'claude (status line needs jq)\n'
  exit 0
fi

ESC=$'\033'
RST="${ESC}[0m"
BOLD="${ESC}[1m"
fg() { printf '%s[38;2;%s;%s;%sm' "$ESC" "$1" "$2" "$3"; }

# ── Palette ──────────────────────────────────────────────────────────────────
C_ACCENT=$(fg 99 179 237)   # sky blue: repo
C_BRANCH=$(fg 154 230 180)  # mint: branch
C_LABEL=$(fg 113 128 150)   # slate: labels
C_TEXT=$(fg 226 232 240)    # near white: values
C_SEP=$(fg 74 85 104)       # separators
C_TRACK=$(fg 45 55 72)      # empty bar track
C_ADD=$(fg 72 207 130)
C_DEL=$(fg 245 101 101)
C_COST=$(fg 246 201 100)
C_TODAY=$(fg 183 148 244)
C_OK=$(fg 72 207 130)
C_WARN=$(fg 246 173 85)
C_BAD=$(fg 245 101 101)
DIM="${ESC}[2m"
C_OPUS=$(fg 237 137 54)    # model family accents
C_SONNET=$(fg 79 209 197)
C_HAIKU=$(fg 154 230 180)
C_FABLE=$(fg 237 100 166)

SEP=" ${C_SEP}│${RST} "
DOT=" ${C_SEP}·${RST} "

# ── JSON extraction (single jq pass) ─────────────────────────────────────────
eval "$(echo "$input" | jq -r '
  @sh "repo_name=\(.workspace.repo.name // (.workspace.project_dir // "" | split("/") | last) // "claude")",
  @sh "cwd=\(.workspace.current_dir // .cwd // ".")",
  @sh "model_id=\(.model.id // "")",
  @sh "model_name=\(.model.display_name // .model.id // "")",
  @sh "effort=\(.effort.level // "")",
  @sh "thinking=\(.thinking.enabled // false)",
  @sh "ctx_raw=\(.context_window.used_percentage // 0)",
  @sh "total_input=\(.context_window.total_input_tokens // 0)",
  @sh "total_output=\(.context_window.total_output_tokens // 0)",
  @sh "cost_raw=\(.cost.total_cost_usd // 0)",
  @sh "five_h=\(.rate_limits.five_hour.used_percentage // "")",
  @sh "seven_d=\(.rate_limits.seven_day.used_percentage // "")"
')"
[ -z "$repo_name" ] && repo_name="claude"
ctx_pct=$(printf "%.0f" "$ctx_raw")

# Model accent by family, falling back to plain text
case "$(printf '%s %s' "$model_id" "$model_name" | tr '[:upper:]' '[:lower:]')" in
  *opus*)   C_MODEL=$C_OPUS ;;
  *sonnet*) C_MODEL=$C_SONNET ;;
  *haiku*)  C_MODEL=$C_HAIKU ;;
  *fable*)  C_MODEL=$C_FABLE ;;
  *)        C_MODEL=$C_TEXT ;;
esac

# ── Helpers ──────────────────────────────────────────────────────────────────
# Level color: green < 60, amber < 85, red otherwise
level_color() {
  if [ "$1" -lt 60 ]; then printf '%s' "$C_OK"
  elif [ "$1" -lt 85 ]; then printf '%s' "$C_WARN"
  else printf '%s' "$C_BAD"
  fi
}

# bar <pct> <width>: solid blocks in level color over a dim track
bar() {
  local pct=$1 width=$2 filled i out=""
  [ "$pct" -gt 100 ] && pct=100
  filled=$(( (pct * width + 50) / 100 ))
  [ "$pct" -gt 0 ] && [ "$filled" -eq 0 ] && filled=1
  out="$(level_color "$pct")"
  for ((i = 0; i < width; i++)); do
    if [ "$i" -lt "$filled" ]; then out+="$(level_color "$pct")█"; else out+="${C_TRACK}░"; fi
  done
  printf '%s%s' "$out" "$RST"
}

# 1234 -> 1.2k, 1234567 -> 1.2M
fmt_tokens() {
  awk -v n="$1" 'BEGIN {
    if (n >= 1000000)    printf "%.1fM", n / 1000000
    else if (n >= 10000) printf "%.0fk", n / 1000
    else if (n >= 1000)  printf "%.1fk", n / 1000
    else                 printf "%d", n
  }'
}

# usage_segment <label> <pct-or-empty>
usage_segment() {
  if [ -z "$2" ]; then
    printf '%s%s%s %s–%s' "$C_LABEL" "$1" "$RST" "$C_SEP" "$RST"
    return
  fi
  local p
  p=$(printf "%.0f" "$2")
  printf '%s%s%s %s %s%s%d%%%s' "$C_LABEL" "$1" "$RST" "$(bar "$p" 6)" "$BOLD" "$(level_color "$p")" "$p" "$RST"
}

# ── Git: branch + lines changed vs main (commits + uncommitted) ──────────────
branch=""
added=0
deleted=0
base=""
if git --no-optional-locks -C "$cwd" rev-parse --git-dir >/dev/null 2>&1; then
  branch=$(git --no-optional-locks -C "$cwd" branch --show-current 2>/dev/null)
  [ -z "$branch" ] && branch=$(git --no-optional-locks -C "$cwd" rev-parse --short HEAD 2>/dev/null)

  # origin/main first, else main; with neither there is no base and no diff segment
  base_ref=""
  if git --no-optional-locks -C "$cwd" rev-parse --verify -q origin/main >/dev/null; then base_ref=origin/main
  elif git --no-optional-locks -C "$cwd" rev-parse --verify -q main >/dev/null; then base_ref=main
  fi
  [ -n "$base_ref" ] && base=$(git --no-optional-locks -C "$cwd" merge-base HEAD "$base_ref" 2>/dev/null)
  if [ -n "$base" ]; then
    read -r added deleted < <(
      git --no-optional-locks -C "$cwd" diff --numstat "$base" 2>/dev/null \
        | awk '$1 ~ /^[0-9]+$/ {a+=$1} $2 ~ /^[0-9]+$/ {d+=$2} END {print a+0, d+0}'
    )
  fi
fi

# ── Tokens used today on this machine, all sessions (cached, scanned detached) ─
if [ ! -f "$CACHE" ] || [ -n "$(find "$CACHE" -mmin +1 2>/dev/null)" ]; then
  [ -d "$LOCK" ] || detach bash "$0" --scan-today
fi
all_tokens=$(cat "$CACHE" 2>/dev/null || echo 0)
# Older than 5 minutes (or none yet): the number is dimmed, since scans have not kept up
C_TODAY_NOW="${BOLD}${C_TODAY}"
if [ ! -f "$CACHE" ] || [ -n "$(find "$CACHE" -mmin +5 2>/dev/null)" ]; then C_TODAY_NOW="${DIM}${C_TODAY}"; fi

cost=$(awk -v c="$cost_raw" 'BEGIN { printf (c < 1 ? "$%.3f" : "$%.2f"), c }')

# ── Row 1: identity ──────────────────────────────────────────────────────────
printf '%s▌%s %s%s%s' "$C_ACCENT" "$RST" "${BOLD}${C_ACCENT}" "$repo_name" "$RST"
[ -n "$branch" ] && printf '  %s⎇%s %s%s%s' "$C_LABEL" "$RST" "$C_BRANCH" "$branch" "$RST"
[ -n "$model_name" ] && printf '%s%s◆%s %s%s%s' "$DOT" "$C_MODEL" "$RST" "${BOLD}${C_MODEL}" "$model_name" "$RST"
# Thinking level: effort when the model supports it, otherwise just on/off
if [ -n "$effort" ]; then
  printf ' %s◔%s %s%s%s' "$C_LABEL" "$RST" "$C_TEXT" "$effort" "$RST"
elif [ "$thinking" = "true" ]; then
  printf ' %s◔%s %sthinking%s' "$C_LABEL" "$RST" "$C_TEXT" "$RST"
fi
[ -n "$base" ] && printf '%s%s+%d%s %s−%d%s' "$DOT" "$C_ADD" "$added" "$RST" "$C_DEL" "$deleted" "$RST"
printf '%s%s%s%s' "$DOT" "$C_COST" "$cost" "$RST"
printf '\n'

# ── Row 2: usage ─────────────────────────────────────────────────────────────
# used_percentage is already relative to the auto-compact window, so the bar needs no compact marker
printf '%sctx%s %s %s%s%d%%%s' "$C_LABEL" "$RST" "$(bar "$ctx_pct" 10)" "$BOLD" "$(level_color "$ctx_pct")" "$ctx_pct" "$RST"
# Tokens in the context now (from the most recent API response), not session totals
printf '%s%sctx%s %s%s%s %s↑%s ↓%s%s' "$SEP" "$C_LABEL" "$RST" "${BOLD}${C_TEXT}" "$(fmt_tokens "$((total_input + total_output))")" "$RST" \
  "$C_LABEL" "$(fmt_tokens "$total_input")" "$(fmt_tokens "$total_output")" "$RST"
printf '%s%stoday%s %s%s%s' "$SEP" "$C_LABEL" "$RST" "$C_TODAY_NOW" "$(fmt_tokens "$all_tokens")" "$RST"
printf '%s%s  %s' "$SEP" "$(usage_segment 5h "$five_h")" "$(usage_segment 7d "$seven_d")"
printf '\n'
