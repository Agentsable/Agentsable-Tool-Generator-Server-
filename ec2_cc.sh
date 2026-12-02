#!/usr/bin/env bash
# ec2_cc.sh — install the two-row Claude Code statusline on this machine.
#
#   row 1  model (+effort) · 5h rate-limit window (used %, reset, time left) · 7d
#   row 2  project · context bar · ctx/sess/tool/5h token counters · cost
#
# Amber and coral on a deep maroon ground, so an EC2 session is unmistakable at
# a glance next to a laptop session. Writes <claude dir>/statusline.py, points
# settings.json at it (every other setting preserved), and renders a sample bar
# so you can see the result immediately.
#
# Safe to re-run: existing files are backed up alongside themselves first.
# Honours CLAUDE_CONFIG_DIR; defaults to ~/.claude.
#
# Usage: ./ec2_cc.sh [--uninstall]
set -euo pipefail

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
SCRIPT="$CLAUDE_DIR/statusline.py"
SETTINGS="$CLAUDE_DIR/settings.json"
STAMP="$(date +%Y%m%d-%H%M%S)"

die() { printf 'ec2_cc: %s\n' "$1" >&2; exit 1; }

command -v python3 >/dev/null 2>&1 || die "python3 is required but not on PATH"
mkdir -p "$CLAUDE_DIR"

# ------------------------------------------------------------------ uninstall
if [ "${1:-}" = "--uninstall" ]; then
  if [ -f "$SETTINGS" ]; then
    python3 - "$SETTINGS" <<'UNINSTALL'
import json, sys
path = sys.argv[1]
try:
    cfg = json.load(open(path))
except Exception:
    raise SystemExit(0)
if isinstance(cfg, dict) and cfg.pop("statusLine", None) is not None:
    with open(path, "w") as fh:
        json.dump(cfg, fh, indent=2)
        fh.write("\n")
    print("ec2_cc: removed statusLine from " + path)
UNINSTALL
  fi
  rm -f "$SCRIPT"
  echo "ec2_cc: uninstalled (the built-in statusline returns on the next render)"
  exit 0
fi

[ "${1:-}" = "" ] || die "unknown argument: $1 (usage: ./ec2_cc.sh [--uninstall])"

# -------------------------------------------------------------- the renderer
if [ -f "$SCRIPT" ]; then
  cp -p "$SCRIPT" "$SCRIPT.bak-$STAMP"
  echo "ec2_cc: backed up $SCRIPT -> $SCRIPT.bak-$STAMP"
fi

cat > "$SCRIPT" <<'STATUSLINE_PY'
#!/usr/bin/env python3
"""Claude Code statusline — two rows.

Row 1: model (+reasoning effort) · 5h rate-limit window (used %, reset clock,
       time left) · 7d window
Row 2: project · context bar · ctx / sess / tool / 5h token counters · cost

Data sources
  - the statusLine JSON on stdin: model, context_window, rate_limits, cost
  - ~/.claude/projects/*/*.jsonl transcripts, parsed incrementally and cached
    in ~/.claude/statusline-cache.json, for the session and 5h-window totals

The raw payload is also mirrored to ~/.claude/cc-tracking/statusline/<cwd>.json,
which is where cc_monitor's statusbar.py looks for it.
"""
import glob
import json
import os
import re
import sys
import time
from datetime import datetime, timezone

CLAUDE_DIR = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
CACHE_PATH = os.path.join(CLAUDE_DIR, "statusline-cache.json")
PROJECTS_DIR = os.path.join(CLAUDE_DIR, "projects")
CAPTURE_DIR = os.path.join(CLAUDE_DIR, "cc-tracking", "statusline")
WINDOW = 5 * 3600          # the 5h rate-limit window
BUCKET = 300               # token counters bucketed to 5 minutes
SCAN_TTL = 3.0             # seconds between full cross-session rescans
BAR_W = 9

# ---------------------------------------------------------------- palette ----
# Amber and coral on a deep maroon ground — deliberately nothing like the cool
# cyan/green/magenta-on-charcoal bar of the other machine, so one glance at the
# hue says which box you are typing into. 256-colour indices only: this terminal
# advertises xterm-256color and sets no COLORTERM, so 24-bit is not assumed.
# Override the ground with CC_STATUSLINE_BG (an SGR body, e.g. "48;5;53").
BG = "\033[%sm" % os.environ.get("CC_STATUSLINE_BG", "48;5;52")
R = "\033[22;39m"      # default foreground, bold off — keeps the background
OFF = "\033[0m"        # end of a painted row
BOLD = "\033[1m"


def c(n):
    return "\033[38;5;%dm" % n


MODEL_C = BOLD + c(214)     # amber, the anchor hue
EFFORT_C = c(217)           # dusty rose
SEP_C = c(95)               # faint dividers
WIN_C = c(230)              # "5h" / "7d" labels
CLOCK_C = c(138)
LEFT_C = c(223)
PROJ_C = BOLD + c(209)      # coral
BAR_ON = c(223)
BAR_OFF = c(95)
PCT_C = c(231)
DIM_C = c(138)
WARN_C = BOLD + c(231)      # red would vanish into maroon; white shouts
LABEL_C = c(181)            # ctx / sess / tool / 5h
UP_C = c(229)               # pale yellow, tokens in
DOWN_C = c(210)             # salmon, tokens out
COST_C = c(181)
# Health ramp escalates by brightness rather than hue, for the same reason.
GREEN, YELLOW, RED = c(180), c(214), BOLD + c(231)

_ANSI = re.compile(r"(\033\[[0-9;]*m)")


def term_width():
    """Columns, for painting a full-width bar; 0 when we cannot tell."""
    v = os.environ.get("COLUMNS", "")
    if v.isdigit():
        return int(v)
    try:
        import fcntl
        import struct
        import termios
        with open("/dev/tty") as tty:
            packed = fcntl.ioctl(tty, termios.TIOCGWINSZ, b"\0" * 8)
            return struct.unpack("hhhh", packed)[1]
    except Exception:
        return 0


def paint(row, width):
    """One row on the shared background, padded — or clipped — to the edge.

    Clipping here rather than letting the terminal wrap keeps the trailing
    reset attached, so the background never bleeds past the bar.
    """
    if width <= 0:
        return BG + row + OFF
    out, vis = [], 0
    for part in _ANSI.split(row):
        if part is None:
            continue
        if _ANSI.fullmatch(part):
            out.append(part)
            continue
        if vis + len(part) > width:
            out.append(part[:width - vis])
            vis = width
            break
        out.append(part)
        vis += len(part)
    return BG + "".join(out) + " " * (width - vis) + OFF


# ------------------------------------------------------------- formatting ----
def fmt_tokens(n):
    n = int(n or 0)
    if n < 1000:
        return str(n)
    if n < 1_000_000:
        return "%.1fk" % (n / 1000.0)
    return "%.1fM" % (n / 1_000_000.0)


def pct_color(p):
    if p is None:
        return LEFT_C
    if p >= 85:
        return RED
    if p >= 60:
        return YELLOW
    return GREEN


def fmt_left(seconds):
    seconds = int(max(0, seconds))
    h, m = seconds // 3600, (seconds % 3600) // 60
    if h:
        return "%dh%02dm" % (h, m)
    return "%dm" % m


def parse_ts(v):
    if v is None:
        return None
    if isinstance(v, (int, float)):
        return datetime.fromtimestamp(v if v < 1e12 else v / 1000.0, timezone.utc)
    try:
        return datetime.fromisoformat(str(v).replace("Z", "+00:00"))
    except Exception:
        return None


def munge(path):
    return re.sub(r"[^a-zA-Z0-9]", "-", (path or "").rstrip("/"))


def atomic_write(path, text):
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = "%s.%d.tmp" % (path, os.getpid())
        with open(tmp, "w") as fh:
            fh.write(text)
        os.replace(tmp, path)
    except Exception:
        pass


# ------------------------------------------------ transcript aggregation -----
def line_counters(obj):
    """(bucket_key, up, down, tool_up_est, tool_down) for one transcript line."""
    ts = parse_ts(obj.get("timestamp"))
    key = str(int(ts.timestamp()) // BUCKET * BUCKET) if ts else None
    kind = obj.get("type")
    msg = obj.get("message") or {}

    if kind == "assistant":
        u = msg.get("usage") or {}
        up = (u.get("input_tokens") or 0) + (u.get("cache_creation_input_tokens") or 0)
        down = u.get("output_tokens") or 0
        tool_down = 0
        content = msg.get("content")
        if isinstance(content, list):
            for blk in content:
                if isinstance(blk, dict) and blk.get("type") == "tool_use":
                    tool_down = down
                    break
        return key, up, down, 0, tool_down

    if kind == "user":
        content = msg.get("content")
        chars = 0
        if isinstance(content, list):
            for blk in content:
                if isinstance(blk, dict) and blk.get("type") == "tool_result":
                    try:
                        chars += len(json.dumps(blk.get("content") or ""))
                    except Exception:
                        pass
        return key, 0, 0, chars // 4, 0

    return key, 0, 0, 0, 0


def blank_entry():
    return {"off": 0, "sess_up": 0, "sess_down": 0,
            "tool_up": 0, "tool_down": 0, "buckets": {}}


def ingest(path, entry, cutoff):
    """Read the bytes appended since we last looked, folding them into entry."""
    try:
        size = os.path.getsize(path)
    except OSError:
        return entry
    off = entry.get("off", 0)
    if size < off:                       # truncated / rewritten — start over
        entry = blank_entry()
        off = 0
    if size == off:
        return entry
    try:
        with open(path, "rb") as fh:     # byte offsets, so resumption is exact
            fh.seek(off)
            chunk = fh.read()
    except OSError:
        return entry
    tail = chunk.rfind(b"\n")
    if tail < 0:                         # no complete line yet
        return entry
    consumed = tail + 1
    buckets = entry["buckets"]
    for line in chunk[:consumed].decode("utf-8", "replace").splitlines():
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except Exception:
            continue
        key, up, down, tool_up, tool_down = line_counters(obj)
        entry["sess_up"] += up
        entry["sess_down"] += down
        entry["tool_up"] += tool_up
        entry["tool_down"] += tool_down
        if key and (up or down) and int(key) >= cutoff:
            b = buckets.get(key)
            if b:
                b[0] += up
                b[1] += down
            else:
                buckets[key] = [up, down]
    entry["off"] = off + consumed
    return entry


def aggregate(transcript, window_start):
    """Session totals for `transcript` plus 5h-window totals across all sessions."""
    now = time.time()
    keep = int(now - WINDOW - 3600)      # prune buckets older than the window +1h
    try:
        with open(CACHE_PATH) as fh:
            cache = json.load(fh)
    except Exception:
        cache = {}
    files = cache.get("files") or {}
    dirty = False

    targets = [transcript] if transcript else []
    if now - (cache.get("scan_ts") or 0) > SCAN_TTL:
        cache["scan_ts"] = now
        dirty = True
        for p in glob.glob(os.path.join(PROJECTS_DIR, "*", "*.jsonl")):
            try:
                if p in files or os.path.getmtime(p) >= now - WINDOW:
                    targets.append(p)
            except OSError:
                pass

    for p in dict.fromkeys(targets):
        entry = files.get(p) or blank_entry()
        before = (entry.get("off"), entry.get("sess_up"), entry.get("sess_down"))
        entry = ingest(p, entry, keep)
        entry["buckets"] = {k: v for k, v in entry["buckets"].items() if int(k) >= keep}
        files[p] = entry
        if (entry["off"], entry["sess_up"], entry["sess_down"]) != before:
            dirty = True

    for p in list(files):
        if not os.path.exists(p):
            files.pop(p, None)
            dirty = True

    win_up = win_down = 0
    start = int(window_start)
    for entry in files.values():
        for k, (u, d) in entry["buckets"].items():
            if int(k) >= start:
                win_up += u
                win_down += d

    if dirty:
        cache["files"] = files
        atomic_write(CACHE_PATH, json.dumps(cache))

    me = files.get(transcript) or blank_entry()
    return me, win_up, win_down


# -------------------------------------------------------------- rendering ----
def reasoning_effort(payload):
    """Effort level; `effort.level` today, with older/other spellings tolerated."""
    eff = payload.get("effort")
    if isinstance(eff, dict) and eff.get("level"):
        return eff["level"]
    if isinstance(eff, str) and eff:
        return eff
    for src in (payload.get("model") or {}, payload):
        for k, v in src.items():
            if isinstance(v, str) and v and "effort" in k:
                return v
    return None


def window_bits(rl, name):
    w = (rl or {}).get(name) or {}
    pct = w.get("used_percentage")
    return pct, parse_ts(w.get("resets_at"))


def render(payload):
    ws = payload.get("workspace") or {}
    cwd = ws.get("current_dir") or payload.get("cwd") or ""
    cw = payload.get("context_window") or {}
    rl = payload.get("rate_limits") or {}

    five_pct, five_reset = window_bits(rl, "five_hour")
    seven_pct, _ = window_bits(rl, "seven_day")
    window_start = (five_reset.timestamp() - WINDOW) if five_reset else time.time() - WINDOW

    me, win_up, win_down = aggregate(payload.get("transcript_path") or "", window_start)

    # ---- row 1 ----
    row1 = [MODEL_C + ((payload.get("model") or {}).get("display_name") or "claude") + R]
    effort = reasoning_effort(payload)
    if effort:
        row1.append(EFFORT_C + "(" + effort + ")" + R)
    row1.append(SEP_C + "·" + R)
    row1.append(WIN_C + "5h" + R + " " + pct_color(five_pct) +
                ("%d%%" % round(five_pct) if five_pct is not None else "–") + R)
    if five_reset:
        local = five_reset.astimezone()
        row1.append(CLOCK_C + "↻" + local.strftime("%H:%M") + R)
        row1.append(LEFT_C + fmt_left(five_reset.timestamp() - time.time()) + R)
    row1.append(SEP_C + "·" + R)
    row1.append(WIN_C + "7d" + R + " " + pct_color(seven_pct) +
                ("%d%%" % round(seven_pct) if seven_pct is not None else "–") + R)

    # ---- row 2 ----
    ctx_size = cw.get("context_window_size") or 200000
    ctx_pct = cw.get("used_percentage")
    ctx_up = cw.get("total_input_tokens") or 0
    ctx_down = cw.get("total_output_tokens") or 0
    if ctx_pct is None:
        ctx_pct = 100.0 * ctx_up / ctx_size if ctx_size else 0.0
    filled = max(0, min(BAR_W, int(ctx_pct / 100.0 * BAR_W)))
    bar = (DIM_C + "[" + R + BAR_ON + "#" * filled + R +
           BAR_OFF + "-" * (BAR_W - filled) + R + DIM_C + "]" + R)

    name = os.path.basename(cwd.rstrip("/")) or payload.get("session_name") or "?"

    def pair(label, up, down, approx=False):
        return (LABEL_C + label + R + " " +
                UP_C + "↑" + ("~" if approx else "") + fmt_tokens(up) + R + " " +
                DOWN_C + "↓" + fmt_tokens(down) + R)

    row2 = [PROJ_C + name + R, " " + bar,
            PCT_C + "%d%%" % round(ctx_pct) + R,
            DIM_C + "of " + fmt_tokens(ctx_size) + R]
    if payload.get("exceeds_200k_tokens"):
        row2.append(WARN_C + "!" + R)
    row2.append(" " + pair("ctx", ctx_up, ctx_down))
    row2.append(" " + pair("sess", me["sess_up"], me["sess_down"]))
    row2.append(" " + pair("tool", me["tool_up"], me["tool_down"], approx=True))
    row2.append(" " + pair("5h", win_up, win_down))
    cost = ((payload.get("cost") or {}).get("total_cost_usd"))
    if cost is not None:
        row2.append(COST_C + "$%.2f" % cost + R)

    width = term_width()
    rows = [" ".join(row1), " ".join(row2)]
    return "\n".join(paint(r, width) for r in rows)


def main():
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw)
    except Exception:
        payload = {}
    cwd = (payload.get("workspace") or {}).get("current_dir") or payload.get("cwd")
    if cwd:
        atomic_write(os.path.join(CAPTURE_DIR, munge(cwd) + ".json"), raw)
    try:
        sys.stdout.write(render(payload))
    except Exception as exc:
        name = os.path.basename((cwd or "").rstrip("/")) or "?"
        sys.stdout.write(paint("%s%s%s %s(statusline: %s)%s"
                               % (PROJ_C, name, R, DIM_C, exc, R), term_width()))


if __name__ == "__main__":
    main()
STATUSLINE_PY
chmod +x "$SCRIPT"
echo "ec2_cc: wrote $SCRIPT"

# ------------------------------------------------------------------ settings
if [ -f "$SETTINGS" ]; then
  cp -p "$SETTINGS" "$SETTINGS.bak-$STAMP"
  echo "ec2_cc: backed up $SETTINGS -> $SETTINGS.bak-$STAMP"
fi

python3 - "$SETTINGS" "$SCRIPT" <<'MERGE'
import json, os, sys
path, script = sys.argv[1], sys.argv[2]
cfg = {}
if os.path.exists(path):
    try:
        cfg = json.load(open(path))
    except Exception:
        cfg = {}          # unparseable settings: the backup keeps the original
if not isinstance(cfg, dict):
    cfg = {}
cfg["statusLine"] = {"type": "command",
                     "command": "python3 %s" % script,
                     "padding": 0}          # padding 0 keeps the bar flush left
with open(path, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
print("ec2_cc: wired statusLine into " + path)
MERGE

# ----------------------------------------------------------------- smoke test
echo "ec2_cc: sample render —"
COLUMNS="${COLUMNS:-100}" python3 "$SCRIPT" <<'SAMPLE'
{"session_id": "sample", "transcript_path": "", "cwd": "/srv/example",
 "effort": {"level": "high"},
 "model": {"id": "claude-opus-5[1m]", "display_name": "Opus 5 (1M context)"},
 "workspace": {"current_dir": "/srv/example"},
 "exceeds_200k_tokens": true,
 "context_window": {"context_window_size": 1000000, "used_percentage": 28,
                    "total_input_tokens": 278100, "total_output_tokens": 538},
 "rate_limits": {"five_hour": {"used_percentage": 30, "resets_at": 1788808800},
                 "seven_day": {"used_percentage": 4}},
 "cost": {"total_cost_usd": 2.34}}
SAMPLE
echo
echo "ec2_cc: done — the bar appears on the next render (no restart needed)."
