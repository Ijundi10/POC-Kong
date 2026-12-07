#!/usr/bin/env bash
# Funcoes comuns dos scripts. Uso: source "$(dirname "$0")/lib.sh"
# Compativel com bash 3 (macOS) e Git Bash (Windows); sem python/jq.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MSYS_NO_PATHCONV=1   # Git Bash: nao converter /caminhos em C:\...
# Git Bash: com a conversao desligada, az/oc/helm/deck/openssl (binarios
# nativos do Windows) nao entendem /c/...; o formato misto C:/... serve para
# eles e para o bash. Vale tambem para os arquivos do mktemp. DEVNULL e o
# /dev/null para ARGUMENTO de binario nativo (curl -o "$DEVNULL"); em
# redirecionamento do shell (>/dev/null) continua /dev/null.
DEVNULL=/dev/null
if command -v cygpath >/dev/null 2>&1; then
  ROOT_DIR="$(cygpath -m "$ROOT_DIR")"
  TMPDIR="$(cygpath -m "${TMPDIR:-/tmp}")"
  export TMPDIR
  DEVNULL=NUL
fi
export DEVNULL
ENV_FILE="$ROOT_DIR/.env"

log()  { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mAVISO: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERRO: %s\033[0m\n' "$*" >&2; exit 1; }

# Carrega o .env TODA vez que um script precisa (alguns scripts reescrevem o
# .env no meio da execucao -- nunca confie numa copia carregada no inicio).
load_env() {
  [[ -f "$ENV_FILE" ]] || die ".env nao encontrado. Copie .env.example para .env e preencha."
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
  : "${PREFIX:=kongprepoc}"
  : "${KONNECT_REGION:=us}"
}

# Grava/atualiza CHAVE=valor no .env preservando o resto do arquivo.
set_env() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp)"
  if grep -q "^${key}=" "$ENV_FILE" 2>/dev/null; then
    awk -v k="$key" -v v="$value" 'BEGIN{FS=OFS="="} $1==k {print k "=" v; next} {print}' "$ENV_FILE" > "$tmp"
  else
    cat "$ENV_FILE" > "$tmp"
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  cat "$tmp" > "$ENV_FILE"
  rm -f "$tmp"
  export "$key=$value"
}

require() {
  local missing=0 c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || { warn "comando nao encontrado: $c"; missing=1; }
  done
  [[ $missing -eq 0 ]] || die "instale as dependencias acima (ver README, secao Pre-requisitos)"
}

# Renderiza um template trocando __VAR__ pelo valor da variavel de ambiente
# VAR. Falha se faltar alguma (melhor do que aplicar YAML com placeholder).
render() {
  awk '
    {
      line = $0
      out = ""
      while (match(line, /__[A-Z0-9_]+__/)) {
        k = substr(line, RSTART + 2, RLENGTH - 4)
        if (!(k in ENVIRON)) { printf "placeholder sem valor: %s (arquivo %s)\n", k, FILENAME > "/dev/stderr"; exit 2 }
        out = out substr(line, 1, RSTART - 1) ENVIRON[k]
        line = substr(line, RSTART + RLENGTH)
      }
      print out line
    }' "$1"
}

strip_host() {
  echo "$1" | sed -E 's#^[a-zA-Z]+://##; s#/$##; s#:[0-9]+$##'
}

# Chave do cluster em formato de variavel: aro-a -> ARO_A
cluster_var() {
  echo "$1" | tr 'a-z-' 'A-Z_'
}

cluster_list() {
  load_env
  [[ -n "${CLUSTERS:-}" ]] || die "CLUSTERS vazio no .env -- rode scripts/01-azure-up.sh"
  echo "$CLUSTERS"
}

# Login no ARO com kubeconfig isolado por cluster (.kube/<cluster>.config),
# para nunca aplicar manifesto no cluster errado.
aro_login() {
  local key="$1" name api pass
  load_env
  name="${PREFIX}-${key}"
  mkdir -p "$ROOT_DIR/.kube"
  export KUBECONFIG="$ROOT_DIR/.kube/${key}.config"
  if oc whoami >/dev/null 2>&1; then
    return 0
  fi
  api="$(az aro show -g "$AZ_RESOURCE_GROUP" -n "$name" --query apiserverProfile.url -o tsv)"
  pass="$(az aro list-credentials -g "$AZ_RESOURCE_GROUP" -n "$name" --query kubeadminPassword -o tsv)"
  # Pre-POC: certificado da API do ARO e autoassinado pelo cluster.
  oc login "$api" -u kubeadmin -p "$pass" --insecure-skip-tls-verify=true >/dev/null
  echo "logado em $key ($api)"
}

ensure_pull_secret() {
  local ns="$1"
  oc get ns "$ns" >/dev/null 2>&1 || oc create ns "$ns" >/dev/null
  oc -n "$ns" create secret docker-registry registry-pull \
    --docker-server="$ACR_LOGIN_SERVER" \
    --docker-username="$ACR_USERNAME" \
    --docker-password="$ACR_PASSWORD" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
}

# Valores padrao do Data Plane (podem ser sobrescritos no .env).
# Perfil funcional (workers D8s_v5). Perfil de carga: 4 vCPU, 8Gi, 1024m, 3-9;
# formato de partida da Kong para PRD: 8 vCPU, 16Gi, 4096m, 3-3.
dp_defaults() {
  : "${KONG_IMAGE_TAG:=3.16.0.2-rhel}"
  : "${KONG_CPU:=2}"
  : "${KONG_MEMORY:=4Gi}"
  : "${KONG_MEM_CACHE_SIZE:=512m}"
  : "${KONG_MIN_REPLICAS:=2}"
  : "${KONG_MAX_REPLICAS:=4}"
  : "${KONG_PROXY_ACCESS_LOG:=off}"
  : "${KONG_TRACING_INSTRUMENTATIONS:=off}"
  : "${KONG_TRACING_SAMPLING_RATE:=0.01}"
  : "${KONG_ANALYTICS_ENABLED:=on}"
  export KONG_IMAGE_TAG KONG_CPU KONG_MEMORY KONG_MEM_CACHE_SIZE KONG_MIN_REPLICAS \
    KONG_MAX_REPLICAS KONG_PROXY_ACCESS_LOG KONG_TRACING_INSTRUMENTATIONS KONG_TRACING_SAMPLING_RATE \
    KONG_ANALYTICS_ENABLED
  export KONG_IMAGE="${ACR_LOGIN_SERVER}/kong/kong-gateway:${KONG_IMAGE_TAG}"
}

# Busca um access_token do IdP mock passando pelo Kong (/oauth/token).
get_token() {
  local base="$1" client="${2:-app-mobile}" secret="${3:-app-mobile-secret}"
  curl -sk -u "${client}:${secret}" -d grant_type=client_credentials "${base}/oauth/token" \
    | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p'
}
