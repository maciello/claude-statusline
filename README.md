# claude-statusline

A budget & pace-aware [status line](https://code.claude.com/docs/en/statusline) for
[Claude Code](https://claude.com/claude-code). One self-contained bash script that
renders the line **and** installs/removes itself.

```
the-harvester-v3 |  feat/pace | Opus 4.8 | ctx:35% 70k | 5h:45% █▄█ -10% | 7d:62% █▄█ +18% | $0.42 (+$0.31 sub)
```

*(colors don't show in markdown — see what each field means below)*

It's built to answer the questions you actually have mid-session: *am I burning my
rate limit too fast? is my context getting poisoned? how much has this cost?* —
without making you parse clock digits or do mental math.

## What it shows

| Field | Meaning |
|---|---|
| `the-harvester-v3/src/...` | repo root + subpath (just the project, not the whole `$HOME` path) |
| ` feat/pace` | git branch — on `main`/`master` just a **green** glyph (no name); on any other branch the **orange** glyph **+ branch name** (shown above, so worktrees/feature branches stand out); in a detached HEAD the orange glyph + the short commit hash |
| `Opus 4.8` | model, colored by family — **Opus** purple, **Sonnet** cyan, **Haiku** green |
| `ctx:35% 70k` | context **used** %, and the live token count |
| `5h:45% █▄█ -10%` | 5-hour rate-limit window |
| `7d:62% █▄█ +18%` | 7-day rate-limit window |
| `$0.42 (+$0.31 sub)` | session cost so far (always gold) — the **combined** total of this session **plus its subsessions** (subagents, teammates, workflow agents), with the subsession portion called out in grey. Falls back to just `$0.42` when there are no subsessions or python3 isn't available |

### The pace gauge (the clever bit)

For each rate-limit window the middle figure is **not** raw usage — it's the
*signed deviation from on-track pace*:

```
projected end-of-window usage = used% ÷ (fraction of window elapsed)
shown value                   = projected − 100
```

- `+12%` → at this burn rate you'll finish the window **12% over** the cap (i.e. you'll run out early)
- `-65%` → you'll finish **65% under** — lots of headroom
- once a window is **at least ~5% elapsed**, a low raw % burned still flags red if the *rate* projects you over the cap

Color encodes how far off pace you are:

| Deviation | Color | Meaning |
|---|---|---|
| `>= +30%` | red | burning way too fast |
| `+10%..+30%` | orange | a bit hot, ease off |
| `-10%..+10%` | none (default) | on pace |
| `-10%..-60%` | green | comfortable headroom |
| `<= -60%` | rainbow | barely touching it — go ham |

The `█▄█` is a vertical gauge that **fills up as the window elapses** (empty at the
start, full at reset), framed in grey so you can see how far it can still rise.

In the **very first ~5%** of a window (the first ~15 min of the 5h window, ~8.4 h
of the 7d window) there isn't enough elapsed time to project a meaningful pace, so
the deviation is **omitted** and the field stays neutral — e.g. `5h:3% █▁█`. The
deviation is likewise absent if the window's reset time isn't available yet.

### Context poisoning

`ctx` is colored by the **worse** of percent-used or absolute tokens — so a fat
context flags even at a low % on a 1M-token window:

- `>= 160k tokens` or `>= 80%` → red
- `>= 90k tokens` or `>= 60%` → gold *(same color as the cost field — 256-color 220)*

### Subsession cost (this session + its subagents)

Claude Code's `.cost.total_cost_usd` (the number `/cost` shows) only counts the
**main** session — it does **not** include the subsessions it spawns (subagents,
teammates, workflow agents). When you fan work out to a swarm of agents, the real
spend can be many times the headline number.

The cost field fixes that. It shows the **combined** total:

```
$cost  =  Claude's session cost  +  priced(this session's subagents subtree)
                  $0.42 (+$0.31 sub)   →  $0.73 total, $0.31 of it subsessions
```

- The base (`$0.42` part) is Claude's authoritative figure — it always agrees with `/cost`.
- The `(+$0.31 sub)` part is computed by the optional **`session_spend.py`** helper,
  which prices every `*.jsonl` under `<project>/<session-id>/subagents/**` (direct
  subagents *and* workflow agents) from token counts, using the same verified rates
  and `(message.id, requestId)` dedup as [ccusage](https://github.com/ryoppippi/ccusage).
  The main transcript is **never** re-priced, so the base can't disagree with `/cost`.
- If there are no subsessions, or the helper/python3 isn't available, the field
  shows just `$0.42` — exactly as before.

**This is the only feature that needs `python3`, and it's optional.** Disable it
entirely with `CLAUDE_STATUSLINE_SUBAGENT_COST=0` (also accepts `false`/`off`/`no`).
The helper keeps a small per-session cache under
`${XDG_CACHE_HOME:-~/.cache}/claude-statusline/` so warm refreshes only process
newly-appended transcript bytes; the cache is purely an optimization — correctness
never depends on it.

## Install

Needs **bash**, **jq**, **awk**, and coreutils **`date`**/**`mktemp`**. For the
prettiest result use a **UTF-8 locale** (`LC_CTYPE`, for the gauge blocks) and a
**Nerd/Powerline font** (for the ` ` branch glyph — otherwise it renders as a box).
**`python3` is optional** — needed only for the subsession-cost add-on (`$0.42
(+$0.31 sub)`); without it the cost field shows the plain session cost.

```bash
git clone https://github.com/maciello/claude-statusline.git
cd claude-statusline
./claude-statusline.sh install
```

…or just grab the single file:

```bash
curl -O https://raw.githubusercontent.com/maciello/claude-statusline/main/claude-statusline.sh
chmod +x claude-statusline.sh
./claude-statusline.sh install
```

Install copies the script to `${CLAUDE_CONFIG_DIR:-~/.claude}/statusline-command.sh`
(and, if it's sitting alongside, the optional `session_spend.py` helper) and sets
the `statusLine` entry in your `settings.json`. The current `settings.json` is
always backed up to `settings.json.bak.<timestamp>` first; if it doesn't exist yet
it's created (as an empty `{}`). It takes effect on the next UI refresh.

Other commands: `./claude-statusline.sh --help` for usage, `--version` to print
the version.

## Uninstall

```bash
./claude-statusline.sh uninstall
```

Removes the `statusLine` key (with a backup) and deletes the installed script
(and the `session_spend.py` helper, if it was installed alongside).

## Customize

- Honors `CLAUDE_CONFIG_DIR` if you keep Claude Code config somewhere other than `~/.claude`.
- Thresholds, colors, and window sizes are plain variables / `case` arms near the
  top of the script — edit and re-run `install`.
- `CLAUDE_STATUSLINE_SUBAGENT_COST=0` turns off the subsession-cost add-on (the
  `(+$x sub)` part), leaving the plain session cost. It's on by default.

## How it works

Claude Code pipes [session JSON](https://code.claude.com/docs/en/statusline) to the
script on stdin on every UI refresh; the script reads the fields it needs with `jq`
and prints one ANSI-colored line. Running it with no arguments renders; running it
with `install` / `uninstall` manages the `settings.json` wiring.

For the cost field it anchors on `.transcript_path` (falling back to reconstructing
the path from `.cwd` + `.session_id`) to locate the session's `subagents/` subtree,
then shells out to the optional `session_spend.py` helper to price it. The helper
prints a single number to stdout; any failure (missing python3, missing helper,
unknown path, non-numeric output) makes the cost field fall back silently to
Claude's plain `.cost.total_cost_usd`.

## License

MIT — see [LICENSE](LICENSE).
