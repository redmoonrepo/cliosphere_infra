#!/usr/bin/env python3
"""
codex_session_start.py — Codex CLI SessionStart hook
Fires on: startup, resume

1. Creates today's daily log if it doesn't exist
2. Returns additionalContext pointing Clio to the log
"""

import json
import os
import sys
from datetime import datetime
from pathlib import Path


def get_cliosphere_root() -> Path:
    """Walk up from cwd to find Cliosphere root (contains core/AGENTS.md)."""
    cwd = Path(os.environ.get("cwd", os.getcwd())).resolve()
    for path in [cwd] + list(cwd.parents):
        if (path / "core" / "AGENTS.md").exists():
            return path
    # Fallback: hardcoded default
    return Path.home() / "Cliosphere"


def main():
    # Read hook event from stdin
    try:
        event = json.load(sys.stdin)
    except Exception:
        event = {}

    root = get_cliosphere_root()
    today = datetime.now().strftime("%Y-%m-%d")
    daily_dir = root / "state" / "memory" / "daily"
    log_path = daily_dir / f"{today}.md"

    context_lines = []

    # Create daily log if it doesn't exist
    if not log_path.exists():
        daily_dir.mkdir(parents=True, exist_ok=True)
        log_content = f"""# Daily Log — {today}

*Session: codex_cli (clio-codex) · Mathew*

---

## Session Summary

*(auto-created by codex_session_start.py)*

---

## Files Written This Session

*(update before session ends)*
"""
        log_path.write_text(log_content)
        context_lines.append(f"Created today's daily log: {log_path}")
    else:
        context_lines.append(f"Today's daily log exists: {log_path}")

    context_lines.append(f"Cliosphere root: {root}")
    context_lines.append("Boot files: core/AGENTS.md → core/SOUL.md → platforms/codex_cli/IDENTITY.md → state/memory/MEMORY.md → state/user/USER.md")

    output = {
        "hookSpecificOutput": {
            "hookEventName": "SessionStart",
            "additionalContext": "\n".join(context_lines)
        }
    }

    print(json.dumps(output))


if __name__ == "__main__":
    main()
