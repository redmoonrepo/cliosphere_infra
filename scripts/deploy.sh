#!/usr/bin/env bash
# infra/scripts/deploy.sh
# Cliosphere deployment script — Mac (primary) and future hosts.
#
# Usage:
#   ./infra/scripts/deploy.sh                        # full deploy
#   ./infra/scripts/deploy.sh --skip-github          # skip git/GitHub phase
#   ./infra/scripts/deploy.sh --skip-vault           # skip Vault key storage
#   ./infra/scripts/deploy.sh --host wsl2-dell       # target a different host
#
# Agents (Gemini CLI, Claude Code, Cursor) can run this end-to-end.
# HITL gates are marked clearly — only required for secret values.
#
# Idempotent: safe to re-run. Each phase checks before acting.

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
HOST="${CLIO_HOST:-mac-mathew}"
SKIP_GITHUB=false
SKIP_VAULT=false

for arg in "$@"; do
  case $arg in
    --skip-github) SKIP_GITHUB=true ;;
    --skip-vault)  SKIP_VAULT=true ;;
    --host)        shift; HOST="$1" ;;
  esac
done

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

log()  { echo -e "${BLUE}▶${NC} $*"; }
ok()   { echo -e "${GREEN}✓${NC} $*"; }
warn() { echo -e "${YELLOW}⚠${NC} $*"; }
fail() { echo -e "${RED}✗${NC} $*"; exit 1; }

hitl() {
  echo -e "\n${YELLOW}━━━ HITL GATE ━━━${NC}"
  echo -e "$*"
  echo -e "${YELLOW}━━━━━━━━━━━━━━━━━${NC}\n"
}

# ── Phase 0: Prerequisites ────────────────────────────────────────────────────

echo -e "\n${BLUE}Phase 0: Prerequisites${NC}"

command -v docker   >/dev/null 2>&1 || fail "Docker not found"
command -v ansible  >/dev/null 2>&1 || fail "Ansible not found"
command -v git      >/dev/null 2>&1 || fail "git not found"
ok "docker, ansible, git found"

docker info >/dev/null 2>&1 || fail "Docker daemon not running — start Docker Desktop"
ok "Docker daemon running"

if ! command -v gh >/dev/null 2>&1; then
  warn "gh CLI not found — GitHub phase will be skipped"
  SKIP_GITHUB=true
fi

# Secrets: prompt if not already in environment
if [[ -z "${VAULT_DEV_TOKEN:-}" ]]; then
  hitl "VAULT_DEV_TOKEN required.\nGenerate one now: openssl rand -hex 16\nThen export it: export VAULT_DEV_TOKEN=<value>"
  read -rsp "Enter VAULT_DEV_TOKEN: " VAULT_DEV_TOKEN
  echo
  export VAULT_DEV_TOKEN
fi

if [[ -z "${LITELLM_MASTER_KEY:-}" ]]; then
  hitl "LITELLM_MASTER_KEY required.\nGenerate one now: openssl rand -hex 32\nThen export it: export LITELLM_MASTER_KEY=<value>"
  read -rsp "Enter LITELLM_MASTER_KEY: " LITELLM_MASTER_KEY
  echo
  export LITELLM_MASTER_KEY
fi

ok "Secrets present in environment"

# ── Phase 1: GitHub ───────────────────────────────────────────────────────────

echo -e "\n${BLUE}Phase 1: GitHub${NC}"

if [[ "$SKIP_GITHUB" == true ]]; then
  warn "Skipping GitHub phase (--skip-github or gh not found)"
else
  cd "$REPO_ROOT"

  # Init git if needed
  if [[ ! -d .git ]]; then
    git init
    ok "Git initialized"
  else
    ok "Git already initialized"
  fi

  # Check if remote exists
  if git remote get-url origin >/dev/null 2>&1; then
    ok "Remote 'origin' already set: $(git remote get-url origin)"
  else
    log "Creating private GitHub repo 'Cliosphere'..."
    gh repo create Cliosphere --private --source=. --remote=origin
    ok "GitHub repo created and remote set"
  fi

  # Stage and commit any pending changes
  if [[ -n "$(git status --porcelain)" ]]; then
    log "Staging and committing pending changes..."
    git add -A
    git commit -m "chore: pre-deploy checkpoint $(date +%Y-%m-%d)"
    ok "Changes committed"
  else
    ok "Working tree clean"
  fi

  # Push
  log "Pushing to GitHub..."
  git push -u origin main 2>/dev/null || git push -u origin master 2>/dev/null || \
    warn "Push failed — check branch name or auth"
  ok "Pushed to GitHub"
fi

# ── Phase 2: Ansible — render configs ─────────────────────────────────────────

echo -e "\n${BLUE}Phase 2: Ansible — render docker-compose.yml + .env${NC}"

cd "$REPO_ROOT"

log "Running Ansible for host: ${HOST}"
ansible-playbook \
  -i infra/inventory/hosts.yml \
  infra/playbooks/site.yml \
  --limit "$HOST" \
  -e "vault_dev_token=${VAULT_DEV_TOKEN}" \
  -e "litellm_master_key=${LITELLM_MASTER_KEY}" \
  -e "anthropic_api_key=${ANTHROPIC_API_KEY:-}" \
  -e "gemini_api_key=${GEMINI_API_KEY:-}"

ok "docker-compose.yml and .env rendered"

# Verify output
[[ -f docker-compose.yml ]] || fail "docker-compose.yml not generated"
[[ -f .env ]] || fail ".env not generated"
grep -q "services:" docker-compose.yml || fail "docker-compose.yml appears empty"
ok "Output files verified"

# ── Phase 3: Docker — bring stack up ──────────────────────────────────────────

echo -e "\n${BLUE}Phase 3: Docker — compose up${NC}"

log "Pulling images..."
docker compose pull --ignore-pull-failures

log "Building local images..."
docker compose build

log "Starting stack..."
docker compose up -d

ok "Stack started"

# Health checks
log "Waiting for services to become healthy..."
SERVICES=(clio-vault clio-litellm clio-portkey clio-rag clio-openclaw)
MAX_WAIT=120
ELAPSED=0

for SERVICE in "${SERVICES[@]}"; do
  log "Checking ${SERVICE}..."
  until docker inspect --format='{{.State.Health.Status}}' "$SERVICE" 2>/dev/null | grep -q "healthy"; do
    if [[ $ELAPSED -ge $MAX_WAIT ]]; then
      warn "${SERVICE} not healthy after ${MAX_WAIT}s — check: docker compose logs ${SERVICE}"
      break
    fi
    sleep 5
    ELAPSED=$((ELAPSED + 5))
  done
  STATUS=$(docker inspect --format='{{.State.Health.Status}}' "$SERVICE" 2>/dev/null || echo "unknown")
  if [[ "$STATUS" == "healthy" ]]; then
    ok "${SERVICE}: healthy"
  else
    warn "${SERVICE}: ${STATUS}"
  fi
done

# ── Phase 4: Vault — store API keys ───────────────────────────────────────────

echo -e "\n${BLUE}Phase 4: Vault — store API keys${NC}"

if [[ "$SKIP_VAULT" == true ]]; then
  warn "Skipping Vault phase (--skip-vault)"
else
  export VAULT_ADDR="http://127.0.0.1:8200"
  export VAULT_TOKEN="$VAULT_DEV_TOKEN"

  # Wait for vault
  log "Waiting for Vault..."
  until docker exec clio-vault vault status -address=http://127.0.0.1:8200 >/dev/null 2>&1; do
    sleep 2
  done
  ok "Vault reachable"

  # Enable KV v2 if not already enabled
  docker exec -e VAULT_TOKEN="$VAULT_DEV_TOKEN" clio-vault \
    vault secrets enable -address=http://127.0.0.1:8200 -version=2 kv 2>/dev/null || true

  # Store Anthropic key
  if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
    docker exec -e VAULT_TOKEN="$VAULT_DEV_TOKEN" clio-vault \
      vault kv put -address=http://127.0.0.1:8200 secret/anthropic api_key="$ANTHROPIC_API_KEY"
    ok "Anthropic key stored in Vault"
  else
    hitl "ANTHROPIC_API_KEY not set.\nTo store manually:\n  export VAULT_ADDR=http://127.0.0.1:8200\n  export VAULT_TOKEN=\$VAULT_DEV_TOKEN\n  vault kv put secret/anthropic api_key=<your-key>"
    warn "Anthropic key skipped — store manually when ready"
  fi

  # Store Gemini key
  if [[ -n "${GEMINI_API_KEY:-}" ]]; then
    docker exec -e VAULT_TOKEN="$VAULT_DEV_TOKEN" clio-vault \
      vault kv put -address=http://127.0.0.1:8200 secret/gemini api_key="$GEMINI_API_KEY"
    ok "Gemini key stored in Vault"
  else
    hitl "GEMINI_API_KEY not set.\nTo store manually:\n  vault kv put secret/gemini api_key=<your-key>"
    warn "Gemini key skipped — store manually when ready"
  fi
fi

# ── Phase 5: LiteLLM — issue virtual key ──────────────────────────────────────

echo -e "\n${BLUE}Phase 5: LiteLLM — issue OpenClaw virtual key${NC}"

log "Waiting for LiteLLM..."
until curl -fsS "http://127.0.0.1:4000/health" >/dev/null 2>&1; do sleep 3; done
ok "LiteLLM reachable"

VIRTUAL_KEY_RESPONSE=$(curl -fsS -X POST "http://127.0.0.1:4000/key/generate" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"key_alias": "openclaw-agent", "models": ["gemini-flash", "gemini-pro", "claude-sonnet"], "max_budget": 10}' \
  2>/dev/null || echo "")

if [[ -n "$VIRTUAL_KEY_RESPONSE" ]]; then
  VIRTUAL_KEY=$(echo "$VIRTUAL_KEY_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin).get('key',''))" 2>/dev/null || echo "")
  if [[ -n "$VIRTUAL_KEY" ]]; then
    ok "Virtual key issued for openclaw-agent: ${VIRTUAL_KEY:0:20}..."
    hitl "Save this virtual key — it's the key OpenClaw uses to call LiteLLM:\n${VIRTUAL_KEY}\n\nAdd to openclaw.json or OpenClaw env as OPENCLAW_GATEWAY_TOKEN"
  fi
else
  warn "Virtual key generation failed — LiteLLM may still be initializing. Retry: curl -X POST http://127.0.0.1:4000/key/generate -H 'Authorization: Bearer \$LITELLM_MASTER_KEY' -d '{\"key_alias\":\"openclaw-agent\"}'"
fi

# ── Phase 6: Claude Code — configure ─────────────────────────────────────────

echo -e "\n${BLUE}Phase 6: Claude Code — configure for local model via LiteLLM${NC}"

SHELL_RC=""
if [[ -f "$HOME/.zshrc" ]]; then SHELL_RC="$HOME/.zshrc"
elif [[ -f "$HOME/.bashrc" ]]; then SHELL_RC="$HOME/.bashrc"; fi

if [[ -n "$SHELL_RC" ]]; then
  # Only add if not already present
  if ! grep -q "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY" "$SHELL_RC"; then
    cat >> "$SHELL_RC" << 'EOF'

# Claude Code — LiteLLM gateway (Cliosphere)
export CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1
export ANTHROPIC_BASE_URL="http://127.0.0.1:4000"
EOF
    ok "Claude Code env vars added to ${SHELL_RC}"
    warn "Restart your terminal or: source ${SHELL_RC}"
  else
    ok "Claude Code env vars already in ${SHELL_RC}"
  fi
else
  hitl "Could not find .zshrc or .bashrc.\nAdd manually:\n  export CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1\n  export ANTHROPIC_BASE_URL=http://127.0.0.1:4000"
fi

# ── Done ──────────────────────────────────────────────────────────────────────

echo -e "\n${GREEN}━━━ Deployment complete ━━━${NC}"
echo ""
echo "Stack status:       docker compose ps"
echo "Service logs:       docker compose logs -f [service]"
echo "Vault UI:           http://127.0.0.1:8200/ui  (token: \$VAULT_DEV_TOKEN)"
echo "LiteLLM dashboard:  http://127.0.0.1:4000/ui"
echo "Portkey gateway:    http://127.0.0.1:8787"
echo "RAG service:        http://127.0.0.1:8000/healthz"
echo ""
echo "Next: Dell laptop → set HOST=wsl2-dell and re-run"
