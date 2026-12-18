#!/usr/bin/python3
# AI Dock helper for the Claude CLI (Claude Code).
# Claude Code runs its status-line command after each reply and passes session info as JSON on stdin.
# This keeps ONLY the plan rate limits (5-hour / weekly usage) and saves them for the Pock widget.
# It prints nothing, so your status line stays empty.
import json, os, sys, time

DIR = os.path.expanduser("~/Library/Application Support/AIDock")
try:
    rl = json.load(sys.stdin).get("rate_limits")
    if rl:
        os.makedirs(DIR, exist_ok=True)
        tmp = os.path.join(DIR, ".claude-rate-limits.tmp")
        with open(tmp, "w") as f:
            json.dump({"t": int(time.time() * 1000), "rate_limits": rl}, f)
        os.replace(tmp, os.path.join(DIR, "claude-rate-limits.json"))
except Exception:
    pass
