#!/usr/bin/env bash
# infra/scripts/agent_trigger.sh
# Dispatches a spec task to clio-antigravity (Antigravity CLI headless mode).
#
# Usage:
#   ./infra/scripts/agent_trigger.sh <task-name>
#
# Example:
#   ./infra/scripts/agent_trigger.sh 20260610-024-verify-agy-headless
#
# Pipeline role:
#   Called by OpenClaw PostToolUse/FileCreate hook when a new spec lands in
#   runtime/tasks/<task>/. Reads requirements.md + tasks.md, builds prompt,
#   dispatches to clio-antigravity via `agy -p` (headless), captures output,
#   writes review.md.
#
# Dependencies:
#   - agy (Antigravity CLI) in PATH
#
# Note: agy -p returns plain text stdout. --output-format json is not supported.
#
# Exit codes:
#   0  -- success, review.md written
#   1  -- general error or API failure
#   42 -- input error (bad task name, missing spec files, missing dependency)
#   53 -- turn limit exceeded

set -euo pipefail

# -- Config -------------------------------------------------------------------

CLIO_ROOT="${CLIO_ROOT:-/Users/dmattis/Cliosphere}"
TASKS_DIR="${CLIO_ROOT}/runtime/tasks"
AGENT_CMD="${AGENT_CMD:-agy}"  # override for testing: AGENT_CMD=echo

# -- Args ---------------------------------------------------------------------

if [[ $# -lt 1 ]]; then
  echo "Usage: agent_trigger.sh <task-name>" >&2
  exit 42
fi

TASK_NAME="$1"
TASK_DIR="${TASKS_DIR}/${TASK_NAME}"
REQUIREMENTS="${TASK_DIR}/requirements.md"
TASKS_FILE="${TASK_DIR}/tasks.md"
REVIEW_FILE="${TASK_DIR}/review.md"

# -- Pre-flight checks --------------------------------------------------------

if [[ ! -d "${TASK_DIR}" ]]; then
  echo "ERROR: Task directory not found: ${TASK_DIR}" >&2
  exit 42
fi

if [[ ! -f "${REQUIREMENTS}" ]]; then
  echo "ERROR: requirements.md not found in ${TASK_DIR}" >&2
  exit 42
fi

if [[ ! -f "${TASKS_FILE}" ]]; then
  echo "ERROR: tasks.md not found in ${TASK_DIR}" >&2
  exit 42
fi

echo "Dispatching task: ${TASK_NAME}" >&2
echo "Spec: ${REQUIREMENTS}" >&2

# -- Build prompt -------------------------------------------------------------
# NOTE: Constraints come AFTER spec content (recency bias -- LLMs weight end of
# context more heavily; constraints at the end reinforce compliance).

PROMPT=$(cat <<EOF
You are clio-antigravity. A spec task has been dispatched to you from the Cliosphere SDD pipeline.

Read the following spec in full before taking any action:

--- requirements.md ---
$(cat "${REQUIREMENTS}")

--- tasks.md ---
$(cat "${TASKS_FILE}")

---

Now execute the task. Operational constraints (strictly follow):

- CONTEXT ONLY: Reason only from the spec files above and the files they reference. Do not use training memory to fill gaps.
- MINIMAL DIFF: Touch only the files listed in requirements.md §2. No refactoring, renaming, or formatting changes outside task scope.
- EXISTING CODE IS LAW: Do not rename, move, or restructure anything not explicitly required by the spec.
- NO PLACEHOLDERS: No TODOs, stubs, mocks, or "# rest of code here". Complete implementation only.
- STOP CONDITION: If your confidence in the correct approach falls below ~80% on any step, stop. Write a clarification request to ${REVIEW_FILE} with verdict BLOCKED and exit. Do not guess.

When complete:
1. Write ${REVIEW_FILE} using the review.md template format (verdict, FR checklist with evidence, self-critique, test output).
2. Check off completed steps in ${TASKS_FILE}.
3. Emit "TASK COMPLETE: ${TASK_NAME}" as your final line of stdout.
EOF
)

# -- Auth preflight ----------------------------------------------------------

echo "Running auth preflight..." >&2
if ! "${AGENT_CMD}" -p "ping" --print-timeout 15s > /dev/null 2>&1; then
  echo "ERROR: agy auth check failed. Re-authentication requires a browser OAuth flow." >&2
  echo "Run 'agy' interactively to re-authenticate, then retry." >&2
  exit 42
fi
echo "Auth preflight passed." >&2

# -- Dispatch to clio-antigravity ---------------------------------------------

# Run from CLIO_ROOT so AGENTS.md loads and clio-antigravity boots with full identity.
cd "${CLIO_ROOT}"

# Use mktemp for both stdout and stderr -- safe for concurrent invocations
TMPFILE=$(mktemp /tmp/agent_trigger_XXXXXX.txt)
STDERRFILE=$(mktemp /tmp/agent_trigger_XXXXXX.stderr)
trap 'rm -f "${TMPFILE}" "${STDERRFILE}"' EXIT

set +e
"${AGENT_CMD}" -p "${PROMPT}" > "${TMPFILE}" 2>"${STDERRFILE}"
AGY_EXIT=$?
set -e

# -- Handle result ------------------------------------------------------------

if [[ ${AGY_EXIT} -eq 0 ]]; then
  RESPONSE=$(cat "${TMPFILE}")

  if [[ -z "${RESPONSE}" ]]; then
    echo "WARNING: agy returned exit 0 but stdout was empty" >&2
  fi

  # Write review.md only if agent didn't write it directly
  if [[ ! -f "${REVIEW_FILE}" ]]; then
    {
      echo "# review.md -- ${TASK_NAME}"
      echo "# Written by agent_trigger.sh (agent did not write review.md directly)"
      echo "# $(date -u +%Y-%m-%dT%H:%M:%SZ)"
      echo ""
      echo "${RESPONSE}"
    } > "${REVIEW_FILE}"
  fi

  # Stdout: context fed back to OpenClaw
  echo "TASK COMPLETE: ${TASK_NAME}"
  echo "Review written to: ${REVIEW_FILE}"
  echo ""
  echo "--- Agent output summary (first 20 lines) ---"
  echo "${RESPONSE}" | head -20

  exit 0

elif [[ ${AGY_EXIT} -eq 53 ]]; then
  echo "ERROR: Turn limit exceeded for task ${TASK_NAME}" >&2
  cat "${STDERRFILE}" >&2
  exit 53

else
  echo "ERROR: agy exited with code ${AGY_EXIT} for task ${TASK_NAME}" >&2
  cat "${STDERRFILE}" >&2
  {
    echo "# review.md -- ${TASK_NAME}"
    echo "# FAILED -- agy exit code ${AGY_EXIT}"
    echo "# $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo ""
    echo "## Error output"
    echo ""
    cat "${STDERRFILE}"
  } > "${REVIEW_FILE}"
  exit ${AGY_EXIT}
fi
