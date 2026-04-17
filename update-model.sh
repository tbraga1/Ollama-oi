#!/usr/bin/env bash
# update-model.sh — troca o modelo base sem reexecutar todo o setup.
# Uso: ./update-model.sh qwen3.5:4b [alias]
set -Eeuo pipefail

NEW_MODEL="${1:-}"
NEW_ALIAS="${2:-qwen35-tuned}"
[[ -z "${NEW_MODEL}" ]] && {
    echo "Uso: $0 <model-tag> [alias]"
    echo "Ex.: $0 qwen3.5:35b-a3b"
    exit 1
}

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${PROJECT_DIR}/.env"
MODELFILE="${PROJECT_DIR}/Modelfile.qwen35"
PORT="$(grep -E '^OLLAMA_PORT=' "${ENV_FILE}" 2>/dev/null | cut -d= -f2)"
PORT="${PORT:-11434}"

log() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[ERRO]\033[0m %s\n' "$*" >&2; exit 1; }

docker ps --format '{{.Names}}' | grep -q '^ollama$' \
    || die "Container 'ollama' não está rodando. Execute ./setup-ollama.sh primeiro."

log "Pull do novo modelo '${NEW_MODEL}'..."
timeout 1800 docker exec ollama ollama pull "${NEW_MODEL}" \
    || die "Falha no pull de ${NEW_MODEL}."

log "Recriando alias '${NEW_ALIAS}' baseado em '${NEW_MODEL}'..."
docker cp "${MODELFILE}" ollama:/tmp/Modelfile
docker exec ollama sh -c "sed -i 's|^FROM .*|FROM ${NEW_MODEL}|' /tmp/Modelfile"
docker exec ollama ollama create "${NEW_ALIAS}" -f /tmp/Modelfile
docker exec ollama rm -f /tmp/Modelfile

log "Removendo modelos extras (single-model policy)..."
KEEP1="${NEW_ALIAS}:latest"
KEEP2="${NEW_MODEL}"
[[ "${KEEP2}" == *:* ]] || KEEP2="${KEEP2}:latest"
docker exec ollama ollama list | awk 'NR>1 && NF>0 {print $1}' | while read -r m; do
    [[ "${m}" == "${KEEP1}" || "${m}" == "${KEEP2}" ]] && continue
    log "  rm ${m}"
    docker exec ollama ollama rm "${m}" >/dev/null 2>&1 || true
done

# Atualiza .env
if [[ -f "${ENV_FILE}" ]]; then
    if grep -q '^OLLAMA_MODEL=' "${ENV_FILE}"; then
        sed -i.bak "s|^OLLAMA_MODEL=.*|OLLAMA_MODEL=${NEW_MODEL}|" "${ENV_FILE}" && rm -f "${ENV_FILE}.bak"
    else
        echo "OLLAMA_MODEL=${NEW_MODEL}" >>"${ENV_FILE}"
    fi
fi

log "Pré-aquecendo..."
curl -fsS --max-time 120 "http://127.0.0.1:${PORT}/api/generate" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"${NEW_ALIAS}\",\"prompt\":\"ok\",\"stream\":false,\"keep_alive\":-1}" \
    >/dev/null && log "Modelo '${NEW_ALIAS}' residente." \
    || log "Warmup falhou — modelo carregará na 1ª requisição real."

log "Pronto. Use: curl http://127.0.0.1:${PORT}/api/generate -d '{\"model\":\"${NEW_ALIAS}\",...}'"
