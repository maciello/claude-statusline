# claude-statusline

A budget & pace-aware [status line](https://code.claude.com/docs/en/statusline) for
[Claude Code](https://claude.com/claude-code). One self-contained bash script that
renders the line **and** installs/removes itself.

```
the-harvester-v3 |  main | Opus 4.8 | ctx:35% 70k | 5h:45% █▄█ -10% | 7d:62% █▆█ +18% | $0.42
```

*(colors don't show in markdown — see what each field means below)*

It's built to answer the questions you actually have mid-session: *am I burning my
rate limit too fast? is my context getting poisoned? how much has this cost?* —
without making you parse clock digits or do mental math.

## What it shows

| Field | Meaning |
|---|---|
| `the-harvester-v3/src/...` | repo root + subpath (just the project, not the whole `$HOME` path) |
| ` main` | git branch — **green** glyph on `main`/`master`, **orange** glyph + name on any other branch (so worktrees/feature branches stand out) |
| `Opus 4.8` | model, colored by family — **Opus** purple, **Sonnet** cyan, **Haiku** green |
| `ctx:35% 70k` | context **used** %, and the live token count |
| `5h:45% █▄█ -10%` | 5-hour rate-limit window |
| `7d:62% █▆█ +18%` | 7-day rate-limit window |
| `$0.42` | session cost so far (always gold) |

### The pace gauge (the clever bit)

For each rate-limit window the middle figure is **not** raw usage — it's the
*signed deviation from on-track pace*:

```
projected end-of-window usage = used% ÷ (fraction of window elapsed)
shown value                   = projected − 100
```

- `+12%` → at this burn rate you'll finish the window **12% over** the cap (i.e. you'll run out early)
- `-65%` → you'll finish **65% under** — lots of headroom
- a low raw % burned early still flags red, because the *rate* is what runs you out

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

### Context poisoning

`ctx` is colored by the **worse** of percent-used or absolute tokens — so a fat
context flags even at a low % on a 1M-token window:

- `>= 160k tokens` or `>= 80%` → red
- `>= 90k tokens` or `>= 60%` → yellow

## Install

Needs **bash**, **jq**, **awk**, and coreutils **`date`**. For the prettiest
result use a **UTF-8 locale** (for the gauge blocks) and a **Nerd/Powerline
font** (for the ` ` branch glyph — otherwise it renders as a box).

```bash
git clone https://github.com/<you>/claude-statusline.git
cd claude-statusline
./claude-statusline.sh install
```

…or just grab the single file:

```bash
curl -O https://raw.githubusercontent.com/<you>/claude-statusline/main/claude-statusline.sh
chmod +x claude-statusline.sh
./claude-statusline.sh install
```

Install copies the script to `${CLAUDE_CONFIG_DIR:-~/.claude}/statusline-command.sh`
and sets the `statusLine` entry in your `settings.json` (backing the old one up to
`settings.json.bak.<timestamp>` first). It takes effect on the next UI refresh.

## Uninstall

```bash
./claude-statusline.sh uninstall
```

Removes the `statusLine` key (with a backup) and deletes the installed script.

## Customize

- Honors `CLAUDE_CONFIG_DIR` if you keep Claude Code config somewhere other than `~/.claude`.
- Thresholds, colors, and window sizes are plain variables / `case` arms near the
  top of the script — edit and re-run `install`.

## How it works

Claude Code pipes [session JSON](https://code.claude.com/docs/en/statusline) to the
script on stdin on every UI refresh; the script reads the fields it needs with `jq`
and prints one ANSI-colored line. Running it with no arguments renders; running it
with `install` / `uninstall` manages the `settings.json` wiring.

## License

MIT — see [LICENSE](LICENSE).
