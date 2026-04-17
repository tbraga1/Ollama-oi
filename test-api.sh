#!/usr/bin/env bash
# test-api.sh — valida endpoints do Ollama servindo Qwen3.5.
# Sem dependência de python3. Usa jq se disponível; cai para cat como fallback.
set -Eeuo pipefail

HOST="${1:-http://127.0.0.1:11434}"
MODEL="${2:-qwen35-tuned}"

pp() {
    if command -v jq >/dev/null 2>&1; then
        jq .
    else
        cat
    fi
}

hr() { printf -- '--- %s ---\n' "$*"; }

fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

hr "1. /api/version"
curl -fsS --max-time 5 "${HOST}/api/version" | pp || fail "/api/version"
echo

hr "2. /api/tags (modelos locais)"
curl -fsS --max-time 10 "${HOST}/api/tags" | pp || fail "/api/tags"
echo

hr "3. /api/generate (nativo)"
curl -fsS --max-time 120 "${HOST}/api/generate" \
    -H 'Content-Type: application/json' \
    -d "{
          \"model\": \"${MODEL}\",
          \"prompt\": \"List three differences between HTTP/1.1 and HTTP/2.\",
          \"stream\": false,
          \"options\": {\"temperature\": 0.3, \"num_predict\": 200}
        }" | pp || fail "/api/generate"
echo

hr "4. /v1/chat/completions (OpenAI-compat)"
curl -fsS --max-time 120 "${HOST}/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d "{
          \"model\": \"${MODEL}\",
          \"messages\": [
            {\"role\": \"system\", \"content\": \"You are a concise senior engineer.\"},
            {\"role\": \"user\",   \"content\": \"Give me a 3-line summary of what a context window is.\"}
          ],
          \"temperature\": 0.2
        }" | pp || fail "/v1/chat/completions"
echo

hr "5. /api/ps (modelos residentes)"
curl -fsS --max-time 5 "${HOST}/api/ps" | pp || fail "/api/ps"
echo

echo "Todos os testes passaram."
