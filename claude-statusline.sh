#!/usr/bin/env bash
# claude-statusline — a budget & pace-aware status line for Claude Code
#
# One self-contained file. It renders the status line AND installs/removes itself.
#
#   ./claude-statusline.sh install      wire it into ~/.claude/settings.json
#   ./claude-statusline.sh uninstall    remove it again
#   ./claude-statusline.sh --help       usage
#   ./claude-statusline.sh              render (Claude Code calls this with JSON on stdin)
#
# What it shows:  project/subpath |  branch | model | ctx:used% tokens | 5h | 7d | $cost
#   - model name is colored by family (Opus purple, Sonnet cyan, Haiku green)
#   - ctx turns yellow/red by the WORSE of percent-used or absolute tokens
#     (catches context poisoning even at low % on a 1M window)
#   - 5h / 7d show a vertical gauge that fills as the window elapses, plus the
#     pace deviation: "+12%" = projected 12% OVER the cap, "-65%" = 65% under.
#     Color: >=+30 red | +10..30 orange | +-10 none | -10..-60 green | <=-60 rainbow
#
# Requirements: bash, jq, awk, coreutils `date`/`mktemp`. A Nerd/Powerline font
# for the branch glyph, and a UTF-8 locale (LC_CTYPE) for the gauge blocks.
# git is optional (degrades gracefully).

VERSION="1.0.0"
INSTALL_NAME="statusline-command.sh"

# ----------------------------------------------------------------------------
# small helpers
# ----------------------------------------------------------------------------
config_dir() { printf '%s' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"; }

need() {
  command -v "$1" >/dev/null 2>&1 || {
    printf 'error: required command "%s" not found in PATH\n' "$1" >&2
    exit 1
  }
}

self_path() {
  local src="${BASH_SOURCE[0]}"
  cd "$(dirname "$src")" >/dev/null 2>&1 && printf '%s/%s' "$(pwd)" "$(basename "$src")"
}

# ----------------------------------------------------------------------------
# rendering — palette + helpers (no `set -e` here; missing data degrades gracefully)
# ----------------------------------------------------------------------------
RED=$'\033[38;5;196m'
ORANGE=$'\033[38;5;208m'
YLW=$'\033[38;5;220m'        # bright gold (plain \033[33m renders brown)
GRN=$'\033[38;5;40m'
BAR_EDGE=$'\033[38;5;245m'   # grey gauge frame
RST=$'\033[0m'
RAINBOW=(196 202 208 214 226 46 51 21 129 201)
VBLOCKS=(" " "▁" "▂" "▃" "▄" "▅" "▆" "▇" "█")   # 0..8 eighths, bottom-up

rainbow_text() {
  # $1=text  $2=gradient offset (optional) — keeps a gradient continuous across
  # non-rainbow segments (e.g. the grey gauge frame)
  local text="$1" off=${2:-0}
  local len=${#text} out="" i c
  for ((i=0; i<len; i++)); do
    c=${RAINBOW[$(( (off + i) % ${#RAINBOW[@]} ))]}
    out+="\033[38;5;${c}m${text:$i:1}"
  done
  printf "%b\033[0m" "$out"
}

build_gauge() {
  # $1=color mode (red|orange|grn|*)  $2=level 0..8
  # a single block rises bottom->top as the window elapses, framed by a full
  # block on each side (same glyph => symmetric, solid => touches the fill)
  local mode=$1 level=$2 vb c
  vb=${VBLOCKS[$level]}
  case "$mode" in
    red)    c=$RED ;;
    orange) c=$ORANGE ;;
    grn)    c=$GRN ;;
    *)      c=$RST ;;          # on pace / too early: terminal default
  esac
  printf "%s█%s%s%s█%s" "$BAR_EDGE" "$c" "$vb" "$BAR_EDGE" "$RST"
}

render_window() {
  # $1=label  $2=used%  $3=resets_at  $4=window_secs   (reads global `now`)
  local label=$1 used=$2 resets=$3 win=$4
  [ -z "$used" ] && return
  local used_fmt cls signed level dev gauge
  used_fmt=$(printf "%.0f" "$used")

  cls="none"; signed=0; level=0
  if [ -n "$resets" ]; then
    read cls signed level <<< "$(awk -v used="$used" -v resets="$resets" -v now="$now" -v win="$win" 'BEGIN {
      r = resets - now; if (r < 0) r = 0; if (r > win) r = win
      fe = (win - r) / win                        # fraction of window elapsed
      level = int(fe * 8 + 0.5)                    # gauge rises as time elapses
      if (level < 0) level = 0; if (level > 8) level = 8
      if (fe < 0.05) { cls = "none"; signed = 0 } # too early to project pace
      else {
        signed = used / fe - 100                  # +over / -under the cap
        if      (signed >= 30)  cls = "red"
        else if (signed >= 10)  cls = "orange"
        else if (signed > -10)  cls = "grey"      # on pace — no color
        else if (signed > -60)  cls = "grn"
        else                    cls = "rainbow"
      }
      printf "%s %.0f %d", cls, signed, level
    }')"
  fi
  dev=$(printf "%+d%%" "$signed")   # "+12%" / "-65%"

  # used%, gauge fill, and dev share the pace color; rainbow runs one continuous
  # gradient across the field (label included) but leaves the grey frame alone
  case "$cls" in
    none)    gauge=$(build_gauge none "$level"); printf "%s:%s%% %s" "$label" "$used_fmt" "$gauge" ;;
    grey)    gauge=$(build_gauge grey "$level"); printf "%s:%s%% %s %s" "$label" "$used_fmt" "$gauge" "$dev" ;;
    rainbow) local p1="${label}:${used_fmt}% " cen="${VBLOCKS[$level]}" cc
             # p1 and dev are ASCII (safe to slice per-byte); the center block is
             # multibyte, so color it as ONE unit rather than slicing it through
             # rainbow_text — that keeps the rainbow path correct even under a
             # C/POSIX LC_CTYPE (where ${text:i:1} would split the glyph's bytes).
             cc=${RAINBOW[$(( (${#p1} + 1) % ${#RAINBOW[@]} ))]}
             printf '%s%s█\033[38;5;%sm%s%s█%s%s' \
               "$(rainbow_text "$p1" 0)" \
               "$BAR_EDGE" \
               "$cc" "$cen" \
               "$BAR_EDGE" \
               "$RST" \
               "$(rainbow_text " ${dev}" $(( ${#p1} + 3 )) )" ;;
    red)     gauge=$(build_gauge red    "$level"); printf "%s:%s%s%%%s %s %s%s%s" "$label" "$RED"    "$used_fmt" "$RST" "$gauge" "$RED"    "$dev" "$RST" ;;
    orange)  gauge=$(build_gauge orange "$level"); printf "%s:%s%s%%%s %s %s%s%s" "$label" "$ORANGE" "$used_fmt" "$RST" "$gauge" "$ORANGE" "$dev" "$RST" ;;
    grn)     gauge=$(build_gauge grn    "$level"); printf "%s:%s%s%%%s %s %s%s%s" "$label" "$GRN"    "$used_fmt" "$RST" "$gauge" "$GRN"    "$dev" "$RST" ;;
  esac
}

render() {
  # Force C numeric locale so awk and printf agree on '.' as the decimal
  # separator (some locales use ',' which breaks printf %f).
  export LC_NUMERIC=C
  need jq
  need awk

  local input now
  input=$(cat)
  now=$(date +%s)

  # --- project root (+ subpath) ---
  local cwd repo_root proj_name rel display_cwd
  cwd=$(printf '%s' "$input" | jq -r '.cwd // .workspace.current_dir // ""' 2>/dev/null)
  repo_root=$(GIT_OPTIONAL_LOCKS=0 git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)
  if [ -n "$repo_root" ]; then
    proj_name=$(basename "$repo_root")
    rel=${cwd#"$repo_root"}            # "" at root, "/src/foo" in a subdir
    display_cwd="${proj_name}${rel}"
  else
    display_cwd=$(basename "$cwd")
  fi

  # --- git: main vs other branch (symbol + color, no name on main) ---
  local GLYPH branch git_str hash
  GLYPH=$''   # powerline branch glyph (needs a Nerd/Powerline font)
  branch=$(GIT_OPTIONAL_LOCKS=0 git -C "$cwd" symbolic-ref --short HEAD 2>/dev/null)
  git_str=""
  if [ -n "$branch" ]; then
    if [ "$branch" = main ] || [ "$branch" = master ]; then
      git_str="${GRN}${GLYPH}${RST}"
    else
      git_str="${ORANGE}${GLYPH} ${branch}${RST}"
    fi
  else
    hash=$(GIT_OPTIONAL_LOCKS=0 git -C "$cwd" rev-parse --short HEAD 2>/dev/null)
    [ -n "$hash" ] && git_str="${ORANGE}${GLYPH} ${hash}${RST}"
  fi

  # --- model (color by family: Opus purple, Sonnet cyan, Haiku green) ---
  # lowercase via tr (not ${var,,}) so this works on bash 3.2 (stock macOS)
  local model model_lc model_str
  model=$(printf '%s' "$input" | jq -r '.model.display_name // ""' 2>/dev/null)
  model_str=""
  if [ -n "$model" ]; then
    model_lc=$(printf '%s' "$model" | tr '[:upper:]' '[:lower:]')
    case "$model_lc" in
      *opus*)   model_str=$'\033[38;5;135m'"${model}${RST}" ;;   # purple
      *sonnet*) model_str=$'\033[38;5;45m'"${model}${RST}"  ;;   # cyan
      *haiku*)  model_str=$'\033[38;5;78m'"${model}${RST}"  ;;   # green
      *)        model_str="$model" ;;
    esac
  fi

  # --- session cost (always gold) ---
  local cost cost_str
  cost=$(printf '%s' "$input" | jq -r '.cost.total_cost_usd // empty' 2>/dev/null)
  cost_str=""
  [ -n "$cost" ] && cost_str="${YLW}$(printf '$%.2f' "$cost")${RST}"

  # --- context USED % + token count ---
  # Color by the worse of percent-used and absolute tokens: a fat context
  # poisons the model even at low % on a 1M window, so tokens floor the severity.
  #   tokens >=160k or used >=80% -> red | tokens >=90k or used >=60% -> yellow
  local ctx_used in_tok out_tok tokens ctx_str used_fmt tok_lbl ctx_col
  ctx_used=$(printf '%s' "$input" | jq -r '.context_window.used_percentage // empty' 2>/dev/null)
  in_tok=$(printf '%s' "$input" | jq -r '.context_window.total_input_tokens // 0' 2>/dev/null)
  out_tok=$(printf '%s' "$input" | jq -r '.context_window.total_output_tokens // 0' 2>/dev/null)
  # Sanitize JSON-derived numerics before they reach arithmetic / printf: only
  # accept the shapes we expect (integers for tokens, a decimal for the percent).
  # Token counts feed (( )), so a non-integer there is both a crash and a code-
  # injection primitive — reject anything that isn't pure digits. Defensive: the
  # values come from Claude Code and are normally clean, but this is a public tool.
  case "$in_tok"   in (''|*[!0-9]*)  in_tok=0 ;;  esac
  case "$out_tok"  in (''|*[!0-9]*)  out_tok=0 ;; esac
  case "$ctx_used" in (*[!0-9.]*)    ctx_used="" ;; esac
  tokens=$(( in_tok + out_tok ))
  ctx_str=""
  if [ -n "$ctx_used" ] || [ "$tokens" -gt 0 ]; then
    used_fmt=$(printf "%.0f" "${ctx_used:-0}")
    if [ "$tokens" -ge 1000 ]; then tok_lbl="$(( tokens / 1000 ))k"; else tok_lbl="${tokens}"; fi
    if   [ "$tokens" -ge 160000 ] || [ "$used_fmt" -ge 80 ]; then ctx_col="$RED"
    elif [ "$tokens" -ge 90000 ]  || [ "$used_fmt" -ge 60 ]; then ctx_col="$YLW"
    else ctx_col=""
    fi
    if [ -n "$ctx_col" ]; then
      ctx_str="ctx:${ctx_col}${used_fmt}% ${tok_lbl}${RST}"
    else
      ctx_str="ctx:${used_fmt}% ${tok_lbl}"
    fi
  fi

  # --- 5h / 7d (pace by projection) ---
  local five_used five_resets five_str seven_used seven_resets seven_str
  five_used=$(printf '%s' "$input" | jq -r '.rate_limits.five_hour.used_percentage // empty' 2>/dev/null)
  five_resets=$(printf '%s' "$input" | jq -r '.rate_limits.five_hour.resets_at // empty' 2>/dev/null)
  five_str=$(render_window "5h" "$five_used" "$five_resets" 18000)

  seven_used=$(printf '%s' "$input" | jq -r '.rate_limits.seven_day.used_percentage // empty' 2>/dev/null)
  seven_resets=$(printf '%s' "$input" | jq -r '.rate_limits.seven_day.resets_at // empty' 2>/dev/null)
  seven_str=$(render_window "7d" "$seven_used" "$seven_resets" 604800)

  # --- assemble ---
  local parts=() part out=""
  parts+=("$display_cwd")
  [ -n "$git_str" ]    && parts+=("$git_str")
  [ -n "$model_str" ]  && parts+=("$model_str")
  [ -n "$ctx_str" ]    && parts+=("$ctx_str")
  [ -n "$five_str" ]   && parts+=("$five_str")
  [ -n "$seven_str" ]  && parts+=("$seven_str")
  [ -n "$cost_str" ]   && parts+=("$cost_str")

  for part in "${parts[@]}"; do
    [ -z "$out" ] && out="$part" || out="$out | $part"
  done
  printf "%s" "$out"
}

# ----------------------------------------------------------------------------
# install / uninstall
# ----------------------------------------------------------------------------
cmd_install() {
  set -euo pipefail
  need jq
  local dir dest settings self ts tmp
  dir=$(config_dir)
  dest="$dir/$INSTALL_NAME"
  settings="$dir/settings.json"
  ts=$(date +%Y%m%d-%H%M%S)

  # fail fast (before touching anything) if an existing settings.json is broken
  if [ -f "$settings" ] && ! jq empty "$settings" 2>/dev/null; then
    printf 'error: %s is not valid JSON; fix or remove it before installing\n' "$settings" >&2
    exit 1
  fi

  mkdir -p "$dir"

  self=$(self_path)
  if [ "$self" != "$dest" ]; then
    cp "$self" "$dest"
  fi
  chmod +x "$dest"

  [ -f "$settings" ] || printf '{}\n' > "$settings"
  cp "$settings" "$settings.bak.$ts"
  tmp=$(mktemp "${TMPDIR:-/tmp}/claude-statusline.XXXXXX")   # explicit template: BSD/macOS mktemp needs one
  if jq --arg cmd "$dest" '.statusLine = {type:"command", command:$cmd}' "$settings" > "$tmp" \
       && mv "$tmp" "$settings"; then
    :
  else
    rm -f "$tmp"; printf 'error: failed to update %s\n' "$settings" >&2; exit 1
  fi

  printf 'claude-statusline %s installed.\n' "$VERSION"
  printf '  script:   %s\n' "$dest"
  printf '  settings: %s  (backup: %s)\n' "$settings" "$settings.bak.$ts"
  printf '  it takes effect on the next Claude Code UI refresh.\n'
  printf '\nNotes:\n'
  printf '  - needs a UTF-8 locale for the gauge blocks, and a Nerd/Powerline\n'
  printf '    font for the  branch glyph (otherwise it shows a box).\n'
}

cmd_uninstall() {
  set -euo pipefail
  need jq
  local dir dest settings ts tmp
  dir=$(config_dir)
  dest="$dir/$INSTALL_NAME"
  settings="$dir/settings.json"
  ts=$(date +%Y%m%d-%H%M%S)

  if [ -f "$settings" ]; then
    if jq empty "$settings" 2>/dev/null; then
      cp "$settings" "$settings.bak.$ts"
      tmp=$(mktemp "${TMPDIR:-/tmp}/claude-statusline.XXXXXX")   # explicit template: BSD/macOS mktemp needs one
      if jq 'del(.statusLine)' "$settings" > "$tmp" && mv "$tmp" "$settings"; then
        printf 'removed statusLine from %s  (backup: %s)\n' "$settings" "$settings.bak.$ts"
      else
        rm -f "$tmp"; printf 'error: failed to update %s\n' "$settings" >&2; exit 1
      fi
    else
      printf 'warning: %s is not valid JSON; leaving it untouched\n' "$settings" >&2
    fi
  fi
  if [ -f "$dest" ]; then
    rm -f "$dest"
    printf 'removed %s\n' "$dest"
  fi
  printf 'claude-statusline uninstalled.\n'
}

usage() {
  cat <<EOF
claude-statusline $VERSION — budget & pace-aware status line for Claude Code

usage:
  $(basename "${BASH_SOURCE[0]}") install      install into \${CLAUDE_CONFIG_DIR:-~/.claude}
  $(basename "${BASH_SOURCE[0]}") uninstall    remove it (restores settings.json)
  $(basename "${BASH_SOURCE[0]}") --help       this help
  $(basename "${BASH_SOURCE[0]}") --version    print version
  $(basename "${BASH_SOURCE[0]}")              render (Claude Code invokes this with JSON on stdin)

install/uninstall back up settings.json to settings.json.bak.<timestamp> first.
EOF
}

# ----------------------------------------------------------------------------
# dispatch — no args means "render" (that's how Claude Code calls it)
# ----------------------------------------------------------------------------
case "${1:-}" in
  install)        cmd_install ;;
  uninstall)      cmd_uninstall ;;
  -h|--help|help) usage ;;
  -v|--version)   printf '%s\n' "$VERSION" ;;
  "")             render ;;
  *)              printf 'unknown command: %s\n\n' "$1" >&2; usage; exit 1 ;;
esac
