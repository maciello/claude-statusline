#!/usr/bin/env python3
"""Subsession spend for one Claude Code session — prints ONLY a single USD number.

This is an OPTIONAL helper for claude-statusline. It prices the *subagents
subtree* of one session — everything Claude Code records under
<session>/subagents/ (direct subagents, teammate agents, AND workflow agents) —
so the status line can show "this session + its subsessions" cost. It is self-contained:
stdlib only, no third-party imports required (uses orjson if importable, but
works without it), and it does not import the live-spend-watch engine.

Pricing/dedup methodology is copied from and verified against:
  - ccusage (`ccusage claude`)
  - live-spend-watch (`claude_spend_watch.py`) — verified to 0.000% vs ccusage

Key facts mirrored exactly from that engine:
  - transcripts carry NO costUSD; cost is computed from tokens.
  - only `type == "assistant"` records carry usage.
  - tokens = message.usage.{input_tokens, output_tokens,
    cache_creation_input_tokens, cache_read_input_tokens}.
  - RATES per 1,000,000 tokens = (input, output, cache_read, cache_write).
  - cost = it/1e6*in + ot/1e6*out + cr/1e6*cache_read + cc/1e6*cache_write.
  - DEDUP on (message.id, requestId), keeping the record with the higher total
    tokens (fork/resume copies must not double-count).

Scope: prices `<projectdir>/<session-id>/subagents/**/*.jsonl` ONLY. It never
touches the main transcript — the caller adds Claude's authoritative
`.cost.total_cost_usd` (which matches `/cost`) to this number, so re-pricing the
main transcript here would risk disagreeing with `/cost` and double-counting.

Usage:
    session_spend.py --subagents-dir <dir>
    session_spend.py --transcript <path/to/<session-id>.jsonl>
    session_spend.py --project-dir <dir> --session-id <id>

Contract (so the caller can fall back safely):
  - prints exactly one line: the subagents-only USD (e.g. "0.4231"), nothing else.
  - exits 0 with "0" when there are no subagent transcripts.
  - exits non-zero and prints NOTHING on a real error (bad args, unreadable dir).

A per-session offset cache (byte offsets + dedup map + running total) lives under
${XDG_CACHE_HOME:-$HOME/.cache}/claude-statusline/ so warm calls only process
appended bytes. Correctness never depends on the cache: a cold full rescan of
subagents/** gives the same number. The cache is purely an optimization, and any
cache problem silently falls back to a full rescan.
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import json
import os
import sys

try:
    import orjson as _fastjson  # faster if present; optional

    def _loads(b):
        return _fastjson.loads(b)
except Exception:  # stdlib fallback — plenty fast for our line sizes

    def _loads(b):
        return json.loads(b)


# (input, output, cache_read, cache_write) USD per 1,000,000 tokens.
# Copied verbatim from live-spend-watch / ccusage. opus is 5/25 (NOT 15/75) for
# the 4.x line — LiteLLM-verified. Do not "fix" these.
RATES = {
    "claude-opus-4-8": (5.00, 25.00, 0.50, 6.25),
    "claude-opus-4-7": (5.00, 25.00, 0.50, 6.25),
    "claude-opus-4-0": (5.00, 25.00, 0.50, 6.25),
    "claude-sonnet-4-6": (3.00, 15.00, 0.30, 3.75),
    "claude-sonnet-4-5": (3.00, 15.00, 0.30, 3.75),
    "claude-sonnet-4-0": (3.00, 15.00, 0.30, 3.75),
    "claude-3-5-sonnet-20241022": (3.00, 15.00, 0.30, 3.75),
    "claude-haiku-4-5": (1.00, 5.00, 0.10, 1.25),
    "claude-haiku-4-5-20251001": (1.00, 5.00, 0.10, 1.25),
    "claude-haiku-4-0": (1.00, 5.00, 0.10, 1.25),
    "claude-3-5-haiku-20241022": (0.80, 4.00, 0.08, 1.00),
    "claude-3-opus-20240229": (15.00, 75.00, 1.50, 18.75),
}

CACHE_VERSION = 2  # bump if the cache schema or pricing logic changes


def rate_for(model):
    """Resolve a model name to its (in, out, cache_read, cache_write) rate.

    Exact match first, then prefix/substring match so unseen point-versions
    still price, then a family-substring fallback. Mirrors the engine."""
    if model in RATES:
        return RATES[model]
    for known, v in RATES.items():
        if model.startswith(known) or known.startswith(model):
            return v
    if "opus" in model:
        return (5.00, 25.00, 0.50, 6.25)
    if "sonnet" in model:
        return (3.00, 15.00, 0.30, 3.75)
    if "haiku" in model:
        return (1.00, 5.00, 0.10, 1.25)
    return None


class Counter:
    """Running subsession spend + per-file byte offsets + global dedup map.

    `seen` maps (message.id, requestId) -> (total_tokens, cost). On a fatter
    duplicate we add only the delta, exactly like ccusage's
    should_replace_deduped_entry. The cache persists `total`, `offsets`, and
    `seen` between calls so warm runs process only appended bytes."""

    def __init__(self):
        self.total = 0.0
        self.seen = {}        # (mid, rid) -> [toks, cost]
        self.offsets = {}     # path -> bytes consumed

    def consume(self, raw):
        # Cheap pre-filter: skip lines that cannot be a usage record without
        # parsing them. Correctness is still guaranteed by the type check below.
        if b'"usage"' not in raw or b"output_tokens" not in raw:
            return
        try:
            r = _loads(raw)
        except Exception:
            return
        if r.get("type") != "assistant":
            return
        m = r.get("message") or {}
        u = m.get("usage")
        if not isinstance(u, dict):
            return
        mid = m.get("id")
        if not mid:
            return
        rid = r.get("requestId")
        # A parseable line with a junk (truthy non-int) token value must be
        # SKIPPED, not fatal — same contract as the _loads try/except above.
        # Falsy values ([], null, "") still coerce to 0 (engine parity); a
        # truthy non-int ("abc", [1,2]) would raise and, via the top-level
        # blanket except, abort the whole run and drop every valid record.
        try:
            it = int(u.get("input_tokens") or 0)
            ot = int(u.get("output_tokens") or 0)
            cc = int(u.get("cache_creation_input_tokens") or 0)
            cr = int(u.get("cache_read_input_tokens") or 0)
        except (TypeError, ValueError):
            return
        toks = it + ot + cc + cr
        key = "%s\x00%s" % (mid, rid)  # str key so it survives JSON cache round-trip
        prev = self.seen.get(key)
        if prev is not None and toks <= prev[0]:
            return  # exact dup or a thinner streamed record -> keep the fatter one
        model = m.get("model") or "?"
        rate = rate_for(model)
        if rate is None:
            cost = 0.0  # unpriced model counts as $0 (same as the engine)
        else:
            ci, co, crr, cw = rate
            cost = it / 1e6 * ci + ot / 1e6 * co + cr / 1e6 * crr + cc / 1e6 * cw
        delta = cost - (prev[1] if prev else 0.0)
        self.total += delta
        self.seen[key] = [toks, cost]

    def scan_file(self, path):
        """Process bytes appended since last offset. Partial-line safe."""
        try:
            size = os.path.getsize(path)
        except OSError:
            return
        off = self.offsets.get(path, 0)
        if size < off:  # rotated/truncated -> re-read from start
            off = 0
        if size == off:
            self.offsets[path] = off
            return
        try:
            with open(path, "rb") as f:
                f.seek(off)
                data = f.read(size - off)
        except OSError:
            return
        nl = data.rfind(b"\n")
        if nl == -1:  # no complete line yet; leave offset, wait for more
            return
        self.offsets[path] = off + nl + 1  # only advance past complete lines
        for line in data[: nl + 1].split(b"\n"):
            if line:
                self.consume(line)


def discover(subagents_dir):
    """All *.jsonl under the subagents subtree (recursive). Excludes .meta.json
    et al. by extension. Sorted for deterministic processing."""
    pat = os.path.join(subagents_dir, "**", "*.jsonl")
    return sorted(glob.glob(pat, recursive=True))


def cache_path(subagents_dir):
    cdir = os.environ.get("XDG_CACHE_HOME") or os.path.join(
        os.path.expanduser("~"), ".cache"
    )
    cdir = os.path.join(cdir, "claude-statusline")
    # key on the absolute subagents dir so distinct sessions never collide
    key = hashlib.sha256(os.path.abspath(subagents_dir).encode("utf-8")).hexdigest()[:16]
    return cdir, os.path.join(cdir, "subspend-%s.json" % key)


def load_cache(counter, cache_file):
    """Seed counter from cache if present & well-formed. Returns True on success.

    On any problem we leave the counter empty and return False, so the caller
    does a full cold rescan — correctness never depends on the cache."""
    try:
        with open(cache_file, "rb") as f:
            blob = json.loads(f.read())
    except Exception:
        return False
    if not isinstance(blob, dict) or blob.get("v") != CACHE_VERSION:
        return False
    try:
        counter.total = float(blob["total"])
        counter.offsets = {str(k): int(v) for k, v in blob["offsets"].items()}
        counter.seen = {
            str(k): [int(t), float(c)] for k, (t, c) in blob["seen"].items()
        }
    except Exception:
        counter.total = 0.0
        counter.offsets = {}
        counter.seen = {}
        return False
    return True


def save_cache(counter, cdir, cache_file):
    """Best-effort cache write via temp file + rename. Never raises to caller."""
    tmp = None
    try:
        os.makedirs(cdir, exist_ok=True)
        blob = {
            "v": CACHE_VERSION,
            "total": counter.total,
            "offsets": counter.offsets,
            "seen": counter.seen,
        }
        tmp = "%s.tmp.%d" % (cache_file, os.getpid())
        with open(tmp, "w") as f:
            json.dump(blob, f)
        os.replace(tmp, cache_file)
    except Exception:
        if tmp is not None:
            try:
                os.remove(tmp)
            except Exception:
                pass


def resolve_subagents_dir(args):
    """Work out the subagents dir from whichever inputs were given.

    Precedence: explicit --subagents-dir > (--project-dir + --session-id) >
    derive from --transcript (project dir = dirname, session id = basename
    without .jsonl). Returns an absolute path or None."""
    if args.subagents_dir:
        return args.subagents_dir
    project_dir = args.project_dir
    session_id = args.session_id
    if args.transcript:
        if not project_dir:
            project_dir = os.path.dirname(args.transcript)
        if not session_id:
            base = os.path.basename(args.transcript)
            if base.endswith(".jsonl"):
                base = base[: -len(".jsonl")]
            session_id = base
    if project_dir and session_id:
        return os.path.join(project_dir, session_id, "subagents")
    return None


def main():
    ap = argparse.ArgumentParser(add_help=True, description=__doc__)
    ap.add_argument("--subagents-dir", help="path to <session>/subagents")
    ap.add_argument("--transcript", help="path to the main transcript <session-id>.jsonl")
    ap.add_argument("--project-dir", help="the project dir holding <session-id>/")
    ap.add_argument("--session-id", help="the session id (transcript basename w/o .jsonl)")
    ap.add_argument("--no-cache", action="store_true", help="ignore the offset cache (full rescan)")
    args = ap.parse_args()

    subagents_dir = resolve_subagents_dir(args)
    if not subagents_dir:
        # Not enough info to locate the subtree — a real error; print nothing.
        return 2

    # No subagents dir yet (e.g. session has spawned no subsessions) -> $0.
    if not os.path.isdir(subagents_dir):
        sys.stdout.write("0\n")
        return 0

    files = discover(subagents_dir)
    if not files:
        sys.stdout.write("0\n")
        return 0

    counter = Counter()
    cdir, cache_file = cache_path(subagents_dir)
    used_cache = False
    if not args.no_cache:
        used_cache = load_cache(counter, cache_file)

    # If a cached file shrank/vanished (rotation, manual deletion), the cached
    # total/offsets/dedup are no longer trustworthy -> drop the cache and rescan.
    if used_cache:
        for p, off in list(counter.offsets.items()):
            try:
                if not os.path.exists(p) or os.path.getsize(p) < off:
                    counter.__init__()
                    used_cache = False
                    break
            except OSError:
                counter.__init__()
                used_cache = False
                break

    for fp in files:
        counter.scan_file(fp)

    total = counter.total
    if total < 0:
        total = 0.0

    if not args.no_cache:
        save_cache(counter, cdir, cache_file)

    # Exactly one number, no thousands separators, fixed 4 dp. The caller adds
    # this to Claude's authoritative total and formats the combined value.
    sys.stdout.write("%.4f\n" % total)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except Exception:
        # Any unexpected failure: print nothing, exit non-zero -> caller falls back.
        sys.exit(1)
