# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

---

## What This Is

**claude-statusline** — a single, self-contained bash status line for [Claude Code](https://claude.com/claude-code). It renders the status line **and** installs/removes itself. One file does everything: render, install, uninstall. A small **optional** Python helper (`session_spend.py`) prices subsession spend; the bash script works without it.

What it shows (left to right): `project/subpath |  branch | model | ctx:used% tokens | 5h gauge | 7d gauge | $cost`. Model is colored by family (Opus purple, Sonnet cyan, Haiku green); `ctx` turns gold/red by the worse of percent-used or absolute tokens; the `5h`/`7d` windows show a vertical gauge that fills as the window elapses plus a signed pace deviation. The `$cost` field shows Claude's authoritative session cost **plus** the priced cost of this session's subsessions (subagents + workflow agents), e.g. `$0.42 (+$0.31 sub)` — falling back to the plain session cost when the subsession feature can't run.

---

## File Layout

```
claude-statusline.sh   ← THE STATUS LINE — render + install + uninstall in one file
session_spend.py       ← OPTIONAL helper: prices this session's subagents subtree (subsession cost)
README.md              ← user-facing docs (mirror behavior changes here)
CLAUDE.md              ← this file
LICENSE                ← MIT
.gitignore
```

`claude-statusline.sh` is the **single source of truth** for rendering and wiring. There is no build step, no separate render/install scripts, no config files. `session_spend.py` is a self-contained, optional sidecar — the bash script degrades gracefully to the plain session cost without it, so it must never be a hard dependency. `install` copies it alongside the script if present; `uninstall` removes it.

Dispatch is at the bottom (`case "${1:-}"`):
- no args → `render` (this is how Claude Code calls it, with session JSON on stdin)
- `install` / `uninstall` → manage `settings.json` wiring
- `--help` / `--version`

---

## Dependencies & Display Requirements

- **Runtime:** `bash`, `jq`, `awk`, coreutils `date`/`mktemp`. `git` is optional (degrades gracefully). `python3` is optional too — used **only** for the subsession-cost add-on via `session_spend.py`; if absent (or the helper is missing/errors) the cost field shows the plain `.cost.total_cost_usd`. `need <cmd>` guards required tools (`need jq` + `need awk` in render; `need jq` in install/uninstall). **Never `need python3`** — that would make an optional feature a hard dependency.
- **Display:** a **UTF-8 locale** (`LC_CTYPE`) for the gauge blocks (`▁▂▃▄▅▆▇█`), and a **Nerd/Powerline font** for the ` ` branch glyph (otherwise it renders as a box). These are display concerns only — never assume a particular terminal when reasoning about correctness.
- **bash version:** target **bash 3.2** (stock macOS `/bin/bash`). Avoid bash-4-only features: no `${var,,}`/`${var^^}`, no associative arrays, no `&>>`. Lowercase with `tr`, not parameter expansion.

---

## Testing — ALWAYS Sandbox `CLAUDE_CONFIG_DIR`

**Never run `install`/`uninstall` against the real `~/.claude`.** They mutate `settings.json` and copy/delete files. Always point them at a throwaway dir:

```bash
export CLAUDE_CONFIG_DIR=$(mktemp -d)
./claude-statusline.sh install
cat "$CLAUDE_CONFIG_DIR/settings.json"        # inspect the wiring
ls -la "$CLAUDE_CONFIG_DIR"                    # statusline-command.sh + backup(s)
./claude-statusline.sh uninstall
rm -rf "$CLAUDE_CONFIG_DIR"
```

`config_dir()` reads `${CLAUDE_CONFIG_DIR:-$HOME/.claude}`, so setting the env var fully redirects all install/uninstall I/O into the temp dir.

### Render-testing — pipe session JSON on stdin

Running with no args reads Claude Code's session JSON from stdin and prints one line. To test rendering, pipe a sample JSON. Inspect colors with `| cat -v` to see the raw ANSI escapes.

```bash
./claude-statusline.sh < sample.json
cat sample.json | ./claude-statusline.sh | cat -v
```

Ready-to-copy sample JSON (covers every field the script reads):

```json
{
  "cwd": "/home/you/Programming/claude-statusline",
  "workspace": { "current_dir": "/home/you/Programming/claude-statusline" },
  "transcript_path": "/home/you/.claude/projects/-home-you-Programming-claude-statusline/<session-id>.jsonl",
  "session_id": "<session-id>",
  "model": { "display_name": "Opus 4.8" },
  "cost": { "total_cost_usd": 0.42 },
  "context_window": {
    "used_percentage": 35,
    "total_input_tokens": 60000,
    "total_output_tokens": 10000
  },
  "rate_limits": {
    "five_hour": { "used_percentage": 45, "resets_at": 9999999999 },
    "seven_day": { "used_percentage": 62, "resets_at": 9999999999 }
  }
}
```

Vary the inputs to exercise branches: drop `resets_at` (or set it far in the future) to land in the "too early to project" path; raise `used_percentage` against a near-future reset time to flip pace color (red/orange/grey/green/rainbow); bump tokens past 90k/160k or `used_percentage` past 60/80 to flip `ctx` color. `resets_at` is a Unix epoch second and pace depends on `now=$(date +%s)`, so use a far-future value for stable output.

For the **subsession cost** add-on, point `transcript_path` at a real session transcript that has a `subagents/` subtree (or drop it and set `cwd`+`session_id`, which the script reconstructs the project path from). To verify the number, compare the script's `(+$x sub)` against the helper run directly: `python3 session_spend.py --transcript <path>`. To exercise the fallbacks: set `CLAUDE_STATUSLINE_SUBAGENT_COST=0` (feature off), remove `python3` from PATH, rename `session_spend.py` away, or drop `transcript_path`/`session_id` — every one of these must land on the plain `$cost` with no error.

---

## Key Invariants / Conventions (Non-Negotiable)

1. **In render mode, write NOTHING to stdout except the final status line.** Claude Code captures stdout verbatim and displays it. Any stray `echo`/`printf`/debug output corrupts the line — send diagnostics to stderr. `render()` must **not** run under `set -e`: missing JSON fields must degrade gracefully (empty field, line still renders), never abort. (install/uninstall *do* use `set -euo pipefail`.)

2. **`settings.json` edits must preserve all other keys, and back up first.** Use `jq` to set/delete only `.statusLine` (`.statusLine = {type:"command", command:$cmd}` on install, `del(.statusLine)` on uninstall), writing through a `mktemp` temp file via a combined `if jq … > "$tmp" && mv "$tmp" "$settings"; then :; else rm -f "$tmp"; exit 1; fi` guard. The `&& mv` inside the `if` is deliberate: it routes a failure of **either** the jq write **or** the `mv` to the one cleanup branch, so no temp file leaks even if `mv` fails (e.g. read-only mount). Do **not** clean up with an EXIT `trap` — `tmp` is `local` and out of scope when the trap fires, which throws `unbound variable` under `set -u`. Always `cp` the existing `settings.json` to `settings.json.bak.<timestamp>` before mutating, and validate it with `jq empty` first. Never clobber unrelated user settings.

3. **Keep gauge edges symmetric** — the gauge is framed by the **same glyph on both sides** (a full `█` block in grey). When touching `build_gauge`/`render_window`, both edges must stay identical so the gauge reads cleanly (mirror eighth-block glyphs render lopsided in many fonts — that's why we use the same full block both sides).

4. **Pace = projected end-of-window usage − 100.** `projected = used% ÷ (fraction of window elapsed)`; the shown deviation is `projected − 100`. `+12%` = 12% over the cap (running out early), `-65%` = 65% under. Below **5% elapsed** it's "too early to project": no color, deviation suppressed. Color thresholds: `>=+30` red, `+10..+30` orange, `-10..+10` grey/none, `-10..-60` green, `<=-60` rainbow. Window sizes: `18000`s (5h), `604800`s (7d).

5. **`export LC_NUMERIC=C` in render.** awk and `printf %f` must agree on `.` as the decimal separator; some locales use `,` and break `printf`. Set at the top of `render()` — keep it. Note the script does **not** force `LC_CTYPE`: the multibyte gauge block must never be sliced per-byte (`${text:i:1}` is byte-wise under a C/POSIX `LC_CTYPE` and would split the glyph into mojibake). `build_gauge` emits the block as one literal token, and the rainbow branch colors the center block as a single unit (only the ASCII label/percent/deviation go through `rainbow_text`'s per-char slicing) — so rendering is correct regardless of the inherited `LC_CTYPE`. Keep it that way: never feed a multibyte string to `rainbow_text`.

6. **Sanitize JSON-derived numerics before arithmetic/printf.** `total_input_tokens`/`total_output_tokens` feed `(( ))`, so a non-integer value is both a crash and a shell-injection primitive — reject anything that isn't pure digits (`case "$v" in (''|*[!0-9]*) v=0 ;; esac`) before the arithmetic. `used_percentage` is similarly constrained to digits/dot before `printf %.0f`. These values normally come clean from Claude Code, but this is a public tool — keep the guards.

7. **All paths/config via `CLAUDE_CONFIG_DIR`** through `config_dir()`. No hardcoded `~/.claude`. No personal data or machine-specific values in the script.

8. **Subsession cost is opt-out, fail-safe, and additive — never re-price the main transcript.** The combined cost is `Claude's .cost.total_cost_usd` (authoritative, matches `/cost`) **plus** `session_spend.py`'s price of the `subagents/**` subtree **only**. Re-pricing the main transcript would risk disagreeing with `/cost` and double-counting, so the base is taken verbatim. `subsession_cost()` must degrade to nothing (caller falls back to the plain cost) on every failure: feature toggled off (`CLAUDE_STATUSLINE_SUBAGENT_COST` ∈ {`0`,`false`,`off`,`no`,empty}), `python3` not on PATH, helper file missing, helper exits non-zero, or helper output isn't a clean non-negative decimal `> 0`. It must **never** `need python3`, never run under `set -e`, and never write to stdout except by returning the number the caller adds. The combine is done in `awk` (relying on the already-exported `LC_NUMERIC=C`). The helper itself prints **exactly one number** to stdout and nothing else (diagnostics to stderr / silence), exits `0` with `0` when there are no subagents, and exits non-zero printing nothing on real errors — so the caller can trust stdout. Its pricing/dedup is copied (not imported) from the verified ccusage / live-spend-watch logic; keep `RATES`/`rate_for`/the `(message.id, requestId)`-keep-fatter dedup in lockstep with that engine. The offset cache under `${XDG_CACHE_HOME:-~/.cache}/claude-statusline/` is a pure optimization — a cold full rescan of `subagents/**` must give the identical number, and any cache problem silently falls back to a rescan.

---

## How Install / Uninstall Wiring Works

`install` (`cmd_install`):
1. Validates an existing `settings.json` with `jq empty` (fails fast if malformed).
2. `dir = ${CLAUDE_CONFIG_DIR:-~/.claude}`; `mkdir -p` it.
3. Copies the script to `$dir/statusline-command.sh` (`INSTALL_NAME`) and `chmod +x` (skips the copy if already running from `$dest`). `self_path()` resolves the running script's absolute path.
4. Best-effort copies `session_spend.py` (`HELPER_NAME`) from beside the script into `$dir` so the installed status line can find it (`subsession_cost()` looks for the helper next to itself). A missing source helper must **not** fail the install — the feature degrades gracefully.
5. Ensures `settings.json` exists (`{}` if not), backs it up to `settings.json.bak.<timestamp>`, then sets `.statusLine` via `jq` through a temp file.

`uninstall` (`cmd_uninstall`): if `settings.json` is valid JSON, backs it up and `jq 'del(.statusLine)'`; then removes the installed `statusline-command.sh` and `session_spend.py`.

Both run under `set -euo pipefail` (only render is lenient). Takes effect on the next Claude Code UI refresh.

---

## Versioning

Bump `VERSION` (top of `claude-statusline.sh`) on any behavior change, and mirror the change in `README.md`. It's surfaced by `--version`, `--help`, and the install confirmation message.
