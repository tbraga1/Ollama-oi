# Ollama + Qwen3.5 (Oracle Linux, CPU-only)

Stack para servir o modelo **[qwen3.5](https://ollama.com/library/qwen3.5)** (multimodal text/image) da biblioteca oficial do Ollama em Docker, otimizado para um servidor Oracle Linux com **8 vCPU / 48 GB RAM**, **sem GPU**, rodando **um único modelo** dedicado.

O setup já aponta para `qwen3.5:latest` (== `9b`, ~6.6 GB em Q4_K_M) e faz `ollama pull` automaticamente no primeiro `up`.

## Arquivos

| Arquivo              | Função                                                            |
|----------------------|-------------------------------------------------------------------|
| `setup-ollama.sh`    | Valida Docker, tuna o host, sobe o stack, faz `pull` e smoke test.|
| `docker-compose.yml` | Serviço `ollama` (CPU-limitado) + `open-webui` opcional.          |
| `Modelfile.qwen35`   | Tag local `qwen35-tuned` com parâmetros otimizados para CPU 8c.   |
| `test-api.sh`        | Valida API REST (nativa + OpenAI-compat).                         |

## Uso

```bash
chmod +x setup-ollama.sh test-api.sh
./setup-ollama.sh            # faz pull de qwen3.5:latest, cria tag otimizada, pré-aquece e testa
./test-api.sh                # valida endpoints
```

Trocar o tamanho do modelo via env var:

```bash
OLLAMA_MODEL=qwen3.5:4b        ./setup-ollama.sh   # latência mínima
OLLAMA_MODEL=qwen3.5:latest    ./setup-ollama.sh   # default (9b, ~6.6 GB)
OLLAMA_MODEL=qwen3.5:27b-q4_K_M ./setup-ollama.sh  # melhor qualidade denso
OLLAMA_MODEL=qwen3.5:35b-a3b   ./setup-ollama.sh   # MoE, ativa 3B -> excelente em CPU
```

## Escolha do tamanho (8 vCPU / 48 GB, Q4_K_M salvo indicação)

| Tag                       | Disco  | RAM em uso | Tokens/s (CPU 8c) | Recomendação                    |
|---------------------------|--------|------------|-------------------|---------------------------------|
| `qwen3.5:4b`              | 3.4 GB | ~5 GB      | ~15–20            | Latência mínima, tarefas simples|
| `qwen3.5:latest` (9b)     | 6.6 GB | ~9 GB      | ~9–13             | **Default** — melhor custo/qualidade |
| `qwen3.5:27b-q4_K_M`      | 17 GB  | ~20 GB     | ~3–5              | Máxima qualidade denso          |
| `qwen3.5:35b-a3b`         | 24 GB  | ~28 GB     | ~12–18*           | MoE — rápido em CPU, alta qualidade |

*MoE ativa somente 3B de parâmetros por token → throughput próximo ao de um 3B denso.*

## Otimizações aplicadas

**Container Ollama** (`docker-compose.yml`):
- `cpus: 8.0` + `cpuset: 0-7` — afinidade determinística.
- `mem_limit: 44g` — deixa ~4 GB para kernel/overhead.
- `OLLAMA_MAX_LOADED_MODELS=1` — um único modelo residente.
- `OLLAMA_NUM_PARALLEL=1` — serializa requests (em CPU, paralelismo fragmenta KV-cache e derruba tokens/s).
- `OLLAMA_NUM_THREAD=8` — threads = vCPUs disponíveis.
- `OLLAMA_KEEP_ALIVE=-1` — modelo residente permanente, zero cold start.
- `OLLAMA_FLASH_ATTENTION=1` — −20–30% de RAM em atenção.
- `OLLAMA_KV_CACHE_TYPE=q8_0` — KV-cache quantizado (−50% RAM sem perda perceptível).
- `OLLAMA_CONTEXT_LENGTH=8192` — sweet-spot latência × capacidade.
- `ulimits.memlock=-1` + `ipc:host` + `shm_size=2g` — mmap sem swap.

**Modelfile** (`Modelfile.qwen35`):
- Template ChatML explícito (`<|im_start|>`/`<|im_end|>`).
- `num_batch=512` — reduz overhead de prompt-processing em CPU.
- `num_gpu=0` — força execução 100% CPU.
- `temperature=0.3` — respostas factuais/técnicas.

**Host Oracle Linux** (aplicado pelo setup):
- `vm.overcommit_memory=1`, `vm.swappiness=10`, `numa_balancing=0`, THP em `madvise`.

## Consumo

**API nativa:**
```bash
curl http://HOST:11434/api/generate \
     -d '{"model":"qwen35-tuned","prompt":"Hello","stream":false}'
```

**OpenAI-compatible** (SDK `openai`, LangChain, etc.):
```python
from openai import OpenAI
client = OpenAI(base_url="http://HOST:11434/v1", api_key="ollama")
r = client.chat.completions.create(
    model="qwen35-tuned",
    messages=[{"role":"user","content":"Explain CRDTs in one paragraph."}],
)
```

**Multimodal (visão — qwen3.5 aceita imagens):**
```bash
curl http://HOST:11434/api/generate \
     -d '{"model":"qwen35-tuned",
          "prompt":"Describe this image.",
          "images":["<base64-encoded-image>"],
          "stream":false}'
```

## Manutenção

```bash
docker compose logs -f ollama              # logs
docker exec ollama ollama list             # modelos instalados
docker exec ollama ollama ps               # modelo carregado em RAM
docker stats ollama                        # CPU / RAM em tempo real
docker compose down                        # parar
docker compose down -v                     # parar + remover volumes
```
