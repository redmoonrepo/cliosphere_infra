#!/usr/bin/env python3
"""
p2p_relay.py — Layer 1 P2P relay for Cliosphere a2a bus.

Exposes a single MCP tool: ask_agy(prompt)
Calls `agy -p` via a pseudo-terminal (PTY) to satisfy agy's TTY check.
Strips ANSI escape codes and TUI artifacts from output before returning.
Synchronous only — no shared files, no watcher daemon, no polling.

Layer 2 (council_hub — JSONL blind ballot, async multi-agent) is separate
and not yet built. This file is intentionally simple.

Usage (MCP server):
    python3 infra/mcp/a2a/p2p_relay.py

MCP config (claude_desktop_config.json):
    {
      "mcpServers": {
        "a2a": {
          "command": "python3",
          "args": ["$CLIO_ROOT/infra/mcp/a2a/p2p_relay.py"]
        }
      }
    }

Dependencies:
    pip install pexpect
"""

import asyncio
import re
import os
import sys
from pathlib import Path

import pexpect

# MCP SDK
from mcp.server import Server
from mcp.server.stdio import stdio_server
from mcp.types import Tool, TextContent, CallToolResult

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

CLIO_ROOT = Path(os.environ.get("CLIO_ROOT", "/Users/dmattis/Cliosphere"))

# AGENT_CMD must be set in the MCP server's env block in claude_desktop_config.json.
# No hardcoded fallbacks — fail loud if not configured.
AGY_CMD = os.environ.get("AGENT_CMD")
if not AGY_CMD:
    raise RuntimeError(
        "AGENT_CMD env var not set. Add it to the 'env' block of the "
        "'a2a' MCP server in claude_desktop_config.json."
    )

# agy boot sequence takes 47–64s — timeout must be generous enough to survive it.
# Default 120s for dispatch (boot + response). Override via env var.
DISPATCH_TIMEOUT = int(os.environ.get("AGY_DISPATCH_TIMEOUT", "120"))

# Subprocess environment — pass through whatever Claude Desktop gave us.
_SUBPROCESS_ENV = os.environ.copy()

# ---------------------------------------------------------------------------
# ANSI / TUI scrubbing
# ---------------------------------------------------------------------------

# Matches ANSI escape sequences (colors, cursor movement, etc.)
_ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]|\x1b\][^\x07]*\x07|\x1b[^[]")
# Matches common TUI box-drawing and spinner artifacts
_TUI_RE = re.compile(r"[─│┌┐└┘├┤┬┴┼▸▹◆◇⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]")


def _scrub(text: str) -> str:
    """Strip ANSI codes and TUI artifacts, collapse blank lines."""
    text = _ANSI_RE.sub("", text)
    text = _TUI_RE.sub("", text)
    # Collapse runs of blank lines to a single blank
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip()


# ---------------------------------------------------------------------------
# PTY dispatch
# ---------------------------------------------------------------------------

def _run_agy(prompt: str) -> tuple[bool, str]:
    """
    Spawn `agy -p <prompt>` inside a PTY so agy's TTY check passes.
    Captures all output, scrubs TUI artifacts, returns (ok, text).
    """
    try:
        child = pexpect.spawn(
            AGY_CMD,
            args=["-p", prompt],
            cwd=str(CLIO_ROOT),
            env=_SUBPROCESS_ENV,
            encoding="utf-8",
            codec_errors="replace",
            timeout=DISPATCH_TIMEOUT,
        )

        # Collect all output until EOF
        chunks = []
        while True:
            try:
                index = child.expect([pexpect.EOF, pexpect.TIMEOUT], timeout=DISPATCH_TIMEOUT)
                chunks.append(child.before or "")
                if index == 0:
                    break  # EOF — agy exited cleanly
                else:
                    return False, f"agy timed out after {DISPATCH_TIMEOUT}s waiting for response."
            except pexpect.EOF:
                chunks.append(child.before or "")
                break

        child.close()
        raw = "".join(chunks)
        output = _scrub(raw)

        if child.exitstatus != 0:
            return False, f"agy exited {child.exitstatus}. Output: {output or '(empty)'}"

        if not output:
            return False, (
                "agy exited 0 but output was empty after scrubbing. "
                "Possible quota exhaustion or TUI output that didn't parse cleanly."
            )

        return True, output

    except pexpect.exceptions.ExceptionPexpect as e:
        return False, f"PTY spawn error: {e}"
    except FileNotFoundError:
        return False, f"agy not found at {AGY_CMD}. Is Antigravity CLI installed?"
    except Exception as e:
        return False, f"Unexpected error dispatching to agy: {e}"


# ---------------------------------------------------------------------------
# MCP server
# ---------------------------------------------------------------------------

server = Server("a2a")


@server.list_tools()
async def list_tools() -> list[Tool]:
    return [
        Tool(
            name="ask_agy",
            description=(
                "Dispatch a prompt to clio-antigravity via Antigravity CLI (agy). "
                "Use for peer review, error analysis, architecture questions, "
                "cross-validation, or any task benefiting from an independent model. "
                "Returns plain text response. "
                "Current agy model: whatever is active in agy config (check with /model in agy). "
                "Spawns agy in a PTY to satisfy TTY requirements."
            ),
            inputSchema={
                "type": "object",
                "properties": {
                    "prompt": {
                        "type": "string",
                        "description": "The prompt to send to clio-antigravity.",
                    }
                },
                "required": ["prompt"],
            },
        )
    ]


@server.call_tool()
async def call_tool(name: str, arguments: dict) -> CallToolResult:
    if name != "ask_agy":
        return CallToolResult(
            content=[TextContent(type="text", text=f"Unknown tool: {name}")],
            isError=True,
        )

    prompt = arguments.get("prompt", "").strip()
    if not prompt:
        return CallToolResult(
            content=[TextContent(type="text", text="Error: prompt cannot be empty.")],
            isError=True,
        )

    ok, output = await asyncio.get_event_loop().run_in_executor(
        None, _run_agy, prompt
    )
    return CallToolResult(
        content=[TextContent(type="text", text=output)],
        isError=not ok,
    )


# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------

async def main():
    async with stdio_server() as (read_stream, write_stream):
        await server.run(read_stream, write_stream, server.create_initialization_options())


if __name__ == "__main__":
    asyncio.run(main())
