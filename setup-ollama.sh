#!/usr/bin/env bash
###############################################################################
# setup-ollama.sh
# Oracle Linux: provisiona Ollama em Docker servindo UM ÚNICO modelo Qwen3.5
# da library oficial (https://ollama.com/library/qwen3.5).
# Otimizado para servidor 8 vCPU / 48 GB RAM, CPU-only.
#
# Uso:
#   ./setup-ollama.sh                          # modelo default (qwen3.5:latest)
#   OLLAMA_MODEL=qwen3.5:4b ./setup-ollama.sh  # override
#
# Requisitos de host: bash >= 4, curl, docker + docker compose plugin, awk, sed.
# Python/jq NÃO são requeridos.
###############################################################################
set -Eeuo pipefail

# ---------- Configuração ------------------------------------------------------
: "${OLLAMA_MODEL:=qwen3.5:latest}"
: "${OLLAMA_ALIAS:=qwen35-tuned}"
: "${OLLAMA_PORT:=11434}"
: "${OLLAMA_IMAGE:=ollama/ollama:latest}"
: "${OLLAMA_BIND:=127.0.0.1}"
: "${OLLAMA_ORIGINS:=http://127.0.0.1}"
: "${WEBUI_PORT:=3000}"
: "${MIN_DISK_GB:=20}"
: "${PULL_TIMEOUT:=1800}"

readonly OLLAMA_MODEL OLLAMA_ALIAS OLLAMA_PORT OLLAMA_IMAGE OLLAMA_BIND OLLAMA_ORIGINS WEBUI_PORT MIN_DISK_GB PULL_TIMEOUT
readonly PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly DATA_DIR="${PROJECT_DIR}/data"
readonly OLLAMA_DIR="${DATA_DIR}/ollama"
readonly WEBUI_DIR="${DATA_DIR}/open-webui"
readonly ENV_FILE="${PROJECT_DIR}/.env"
readonly MODELFILE_SRC="${PROJECT_DIR}/Modelfile.qwen35"

# ---------- Logging -----------------------------------------------------------
log()  { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*"; }
err()  { printf '\033[1;31m[ERRO]\033[0m  %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

on_error() {
    local exit_code=$? line=$1
    err "Falha (exit=${exit_code}) na linha ${line} de ${BASH_SOURCE[0]}."
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^ollama$'; then
        err "Últimos logs do container ollama:"
        docker logs --tail=30 ollama 2>&1 | sed 's/^/    /' >&2 || true
    fi
}
trap 'on_error ${LINENO}' ERR

# ---------- Helpers -----------------------------------------------------------
# Extrai valor de campo JSON simples sem dependência externa.
# Uso: json_field <key> < <json>
json_field() {
    local key="$1"
    sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n1
}

# Escapa string para uso em JSON (apenas ", \, newlines — suficiente p/ prompts ASCII).
json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

# Determina quem pode rodar sudo (ou nada).
sudo_if_needed() {
    if [[ $EUID -eq 0 ]]; then
        "$@"
    elif sudo -n true 2>/dev/null; then
        sudo "$@"
    else
        return 1
    fi
}

# ---------- 1. Pré-requisitos -------------------------------------------------
check_docker() {
    log "Verificando Docker..."
    command -v docker >/dev/null 2>&1 \
        || die "Docker ausente. Instale: sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin"
    docker info >/dev/null 2>&1 \
        || die "Daemon Docker não responde. Tente: sudo systemctl enable --now docker"
    docker compose version >/dev/null 2>&1 \
        || die "Compose v2 ausente. Instale: sudo dnf install -y docker-compose-plugin"
    command -v curl >/dev/null 2>&1 \
        || die "curl ausente. Instale: sudo dnf install -y curl"
    log "Docker OK: $(docker --version)"
    log "Compose OK: $(docker compose version --short 2>/dev/null || echo '?')"
}

# ---------- 2. Tuning de host -------------------------------------------------
tune_host() {
    log "Aplicando tunings de kernel para inferência LLM em CPU..."
    if ! sudo_if_needed true 2>/dev/null; then
        warn "Sem privilégio sudo — pulando tunings de kernel (funcional, sub-ótimo)."
        return 0
    fi

    local sysctl_file="/etc/sysctl.d/99-ollama.conf"
    sudo_if_needed tee "${sysctl_file}" >/dev/null <<'EOF'
# Aplicado por setup-ollama.sh — inferência LLM CPU
vm.overcommit_memory = 1
vm.swappiness = 10
EOF
    sudo_if_needed sysctl --system >/dev/null 2>&1 \
        || sudo_if_needed sysctl -p "${sysctl_file}" >/dev/null 2>&1 \
        || warn "sysctl --system falhou; tunings podem não ter sido aplicados."

    if [[ -w /sys/kernel/mm/transparent_hugepage/enabled ]] \
       || sudo_if_needed test -w /sys/kernel/mm/transparent_hugepage/enabled; then
        echo madvise | sudo_if_needed tee /sys/kernel/mm/transparent_hugepage/enabled >/dev/null || true
    fi
    if [[ -w /proc/sys/kernel/numa_balancing ]] \
       || sudo_if_needed test -w /proc/sys/kernel/numa_balancing; then
        echo 0 | sudo_if_needed tee /proc/sys/kernel/numa_balancing >/dev/null || true
    fi
    log "Tunings aplicados (persistidos em ${sysctl_file})."
}

# ---------- 3. Diretórios e verificação de disco -----------------------------
prepare_dirs() {
    log "Preparando ${DATA_DIR}..."
    mkdir -p "${OLLAMA_DIR}" "${WEBUI_DIR}"
    chmod 0755 "${DATA_DIR}" "${OLLAMA_DIR}" "${WEBUI_DIR}" 2>/dev/null || true

    # df -BG --output=avail retorna "Avail\n    123G". Parse robusto:
    local avail
    avail="$(df -P "${DATA_DIR}" | awk 'NR==2 {print $4}')"   # KB
    if [[ -n "${avail}" ]]; then
        local avail_gb=$(( avail / 1024 / 1024 ))
        if (( avail_gb < MIN_DISK_GB )); then
            die "Apenas ${avail_gb} GB livres em ${DATA_DIR}. Requer >= ${MIN_DISK_GB} GB."
        fi
        log "Espaço livre: ${avail_gb} GB (mínimo ${MIN_DISK_GB} GB OK)."
    else
        warn "Não foi possível verificar espaço livre — seguindo."
    fi
}

# ---------- 4. .env (persiste seleção p/ invocações manuais do compose) -----
ensure_env_file() {
    if [[ ! -f "${ENV_FILE}" ]]; then
        log "Gerando ${ENV_FILE} inicial..."
        local secret
        if command -v openssl >/dev/null 2>&1; then
            secret="$(openssl rand -hex 32)"
        else
            secret="$(tr -dc 'a-f0-9' </dev/urandom | head -c 64 || true)"
        fi
        cat >"${ENV_FILE}" <<EOF
# Gerado por setup-ollama.sh — ajuste conforme necessário.
# EM PRODUÇÃO: pine OLLAMA_IMAGE em uma versão exata.
OLLAMA_IMAGE=${OLLAMA_IMAGE}
OLLAMA_MODEL=${OLLAMA_MODEL}
OLLAMA_BIND=${OLLAMA_BIND}
OLLAMA_PORT=${OLLAMA_PORT}
OLLAMA_ORIGINS=${OLLAMA_ORIGINS}
WEBUI_PORT=${WEBUI_PORT}
WEBUI_SECRET_KEY=${secret}
EOF
        chmod 0600 "${ENV_FILE}"
    else
        # Atualiza chaves-chave idempotentemente.
        _upsert_env OLLAMA_MODEL "${OLLAMA_MODEL}"
        _upsert_env OLLAMA_IMAGE "${OLLAMA_IMAGE}"
        _upsert_env OLLAMA_BIND  "${OLLAMA_BIND}"
        _upsert_env OLLAMA_PORT  "${OLLAMA_PORT}"
    fi
}

_upsert_env() {
    local key="$1" val="$2"
    if grep -q "^${key}=" "${ENV_FILE}" 2>/dev/null; then
        sed -i.bak "s|^${key}=.*|${key}=${val}|" "${ENV_FILE}" && rm -f "${ENV_FILE}.bak"
    else
        echo "${key}=${val}" >>"${ENV_FILE}"
    fi
}

# ---------- 5. Stack ----------------------------------------------------------
start_stack() {
    log "Subindo container ollama..."
    cd "${PROJECT_DIR}"
    ensure_env_file
    docker compose pull ollama
    docker compose up -d ollama

    log "Aguardando API em http://127.0.0.1:${OLLAMA_PORT}/api/version..."
    local tries=0
    until curl -fsS --max-time 3 "http://127.0.0.1:${OLLAMA_PORT}/api/version" >/dev/null 2>&1; do
        ((tries++))
        if (( tries > 90 )); then
            err "Ollama não respondeu em 90s. Últimos logs:"
            docker compose logs --tail=80 ollama >&2 || true
            die "Timeout aguardando API."
        fi
        sleep 1
    done
    local ver
    ver="$(curl -fsS "http://127.0.0.1:${OLLAMA_PORT}/api/version" | json_field version)"
    log "Ollama ativo (versão ${ver:-desconhecida})."
}

# ---------- 6. Pull + tag otimizada ------------------------------------------
pull_and_tag() {
    log "Baixando modelo '${OLLAMA_MODEL}' (timeout ${PULL_TIMEOUT}s)..."
    if ! timeout "${PULL_TIMEOUT}" docker exec ollama ollama pull "${OLLAMA_MODEL}"; then
        die "Falha no pull de '${OLLAMA_MODEL}'. Verifique o tag em https://ollama.com/library/ e a conectividade."
    fi

    [[ -f "${MODELFILE_SRC}" ]] || die "Modelfile não encontrado: ${MODELFILE_SRC}"

    log "Criando tag local '${OLLAMA_ALIAS}' com parâmetros otimizados..."
    docker cp "${MODELFILE_SRC}" ollama:/tmp/Modelfile
    # sed com delimitador raro (|) funciona p/ tags qwen; escapa caso contenha '|'.
    local safe_model="${OLLAMA_MODEL//|/\\|}"
    docker exec ollama sh -c "sed -i 's|^FROM .*|FROM ${safe_model}|' /tmp/Modelfile"
    docker exec ollama ollama create "${OLLAMA_ALIAS}" -f /tmp/Modelfile
    docker exec ollama rm -f /tmp/Modelfile
    log "Tag '${OLLAMA_ALIAS}:latest' pronta (baseada em '${OLLAMA_MODEL}')."

    cleanup_extra_models

    warmup
}

# Remove quaisquer modelos locais além do alias otimizado e do base pullado.
cleanup_extra_models() {
    log "Single-model: removendo modelos extras..."
    local keep1="${OLLAMA_ALIAS}:latest"
    local keep2="${OLLAMA_MODEL}"
    # Se OLLAMA_MODEL não tem ":" (sem tag), assume :latest p/ comparar.
    [[ "${keep2}" == *:* ]] || keep2="${keep2}:latest"

    local installed
    installed="$(docker exec ollama ollama list 2>/dev/null | awk 'NR>1 && NF>0 {print $1}' || true)"
    [[ -z "${installed}" ]] && { warn "ollama list vazio — nada a limpar."; return 0; }

    local m
    while IFS= read -r m; do
        [[ -z "${m}" ]] && continue
        if [[ "${m}" == "${keep1}" || "${m}" == "${keep2}" ]]; then
            continue
        fi
        log "  rm ${m}"
        docker exec ollama ollama rm "${m}" >/dev/null 2>&1 || warn "falha removendo ${m}"
    done <<<"${installed}"
}

warmup() {
    log "Pré-aquecendo modelo na RAM..."
    local body
    body="$(printf '{"model":"%s","prompt":"ok","stream":false,"keep_alive":-1}' "${OLLAMA_ALIAS}")"
    curl -fsS --max-time 120 "http://127.0.0.1:${OLLAMA_PORT}/api/generate" \
        -H 'Content-Type: application/json' \
        -d "${body}" >/dev/null \
        || warn "Warmup falhou (não crítico; modelo carregará na 1ª requisição real)."
}

# ---------- 7. Smoke test -----------------------------------------------------
smoke_test() {
    log "Executando teste de inferência..."
    local prompt='Explain in one short paragraph what a context window is in an LLM.'
    local body response content
    body="$(printf '{"model":"%s","prompt":"%s","stream":false,"options":{"num_predict":200}}' \
            "${OLLAMA_ALIAS}" "$(json_escape "${prompt}")")"

    if ! response="$(curl -fsS --max-time 300 \
            -H 'Content-Type: application/json' \
            -d "${body}" \
            "http://127.0.0.1:${OLLAMA_PORT}/api/generate")"; then
        die "API /api/generate falhou."
    fi

    content="$(printf '%s' "${response}" | json_field response)"
    echo "------ Prompt ------"
    echo "${prompt}"
    echo "------ Resposta ------"
    echo "${content:-<sem campo response; raw:> ${response}}"
    echo "----------------------"
    [[ -n "${content}" ]] || die "Resposta vazia — investigar logs do container."
    log "Teste OK."
}

# ---------- 8. Resumo ---------------------------------------------------------
print_summary() {
    local ip
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    [[ -z "${ip}" ]] && ip="127.0.0.1"
    cat <<EOF

==============================================================================
  Ollama + ${OLLAMA_ALIAS}  (base: ${OLLAMA_MODEL})  ATIVO
==============================================================================
  Imagem:             ${OLLAMA_IMAGE}
  Endpoint REST:      http://${OLLAMA_BIND}:${OLLAMA_PORT}   (bind local)
  IP do host:         ${ip}     (exponha via proxy TLS para produção)
  Modelo disponível:  ${OLLAMA_ALIAS}
  Dados persistidos:  ${DATA_DIR}
  Env:                ${ENV_FILE}

  Teste rápido:
    curl http://127.0.0.1:${OLLAMA_PORT}/api/generate \\
         -d '{"model":"${OLLAMA_ALIAS}","prompt":"Hello","stream":false}'

  OpenAI-compatible:
    curl http://127.0.0.1:${OLLAMA_PORT}/v1/chat/completions \\
         -H 'Content-Type: application/json' \\
         -d '{"model":"${OLLAMA_ALIAS}","messages":[{"role":"user","content":"Hi"}]}'

  UI opcional:  docker compose --profile webui up -d   (porta ${WEBUI_PORT})
  Trocar modelo: ./update-model.sh <nova-tag>
  Logs:          docker compose logs -f ollama
  Parar:         docker compose down
==============================================================================
EOF
}

main() {
    log "=== Ollama + Qwen3.5 (Oracle Linux, 8 vCPU / 48 GB, CPU-only) ==="
    log "Modelo: ${OLLAMA_MODEL}  |  Alias: ${OLLAMA_ALIAS}"
    check_docker
    tune_host
    prepare_dirs
    start_stack
    pull_and_tag
    smoke_test
    print_summary
}
main "$@"
