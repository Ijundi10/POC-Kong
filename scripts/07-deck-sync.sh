#!/usr/bin/env bash
# APIOps: aplica deck/kong.yaml no Control Plane do Konnect. Vale para os
# DOIS clusters de uma vez (mesmo CP). Uso: 07-deck-sync.sh [diff|sync]
# Rodar de novo sem mudar nada deve dar "Created: 0 Updated: 0 Deleted: 0".
source "$(dirname "$0")/lib.sh"
ACTION="${1:-sync}"
load_env
require deck openssl

[[ -n "${REDIS_HOST:-}" ]] || die "REDIS_HOST vazio: o rate-limiting-advanced da config usa Redis (rode 01-azure-up.sh com enable_managed_redis=true)"
if [[ -z "${OIDC_CACHE_SALT:-}" ]]; then
  set_env OIDC_CACHE_SALT "$(openssl rand -hex 16)"
fi

SVC_DOMAIN="svc.cluster.local"
export DECK_BACKEND_URL="http://mock-backend.bradesco-poc-backend.${SVC_DOMAIN}:8080"
export DECK_IDP_URL="http://mock-idp.bradesco-poc-backend.${SVC_DOMAIN}:8080"
export DECK_IDP_ISSUER="$DECK_IDP_URL"
export DECK_OIDC_CACHE_SALT="$OIDC_CACHE_SALT"
export DECK_REDIS_HOST="$REDIS_HOST"
export DECK_REDIS_PORT="${REDIS_PORT:-10000}"
export DECK_REDIS_PASSWORD="$REDIS_PASSWORD"
export DECK_REDIS_SSL="${REDIS_SSL:-true}"
export DECK_RL_LIMIT_PER_MINUTE="${RL_LIMIT_PER_MINUTE:-600000}"
export DECK_RL_SYNC_RATE="${RL_SYNC_RATE:-0.2}"
export DECK_OTEL_ENABLED="${OTEL_ENABLED:-false}"
export DECK_OTEL_TRACES_ENDPOINT="http://otel-collector.bradesco-poc-obs.${SVC_DOMAIN}:4318/v1/traces"
export DECK_ACCESS_LOG_ENABLED="${ACCESS_LOG_ENABLED:-false}"
export DECK_PARCEIRO_LEGADO_APIKEY="${PARCEIRO_LEGADO_APIKEY:?defina PARCEIRO_LEGADO_APIKEY no .env}"

KONNECT_ARGS=(--konnect-addr "https://${KONNECT_REGION}.api.konghq.com" --konnect-token "$KONNECT_PAT"
  --konnect-control-plane-name "${KONNECT_CONTROL_PLANE_NAME:-bradesco-pre-poc}")

deck file validate "$ROOT_DIR/deck/kong.yaml"
deck gateway ping "${KONNECT_ARGS[@]}"
case "$ACTION" in
  diff) deck gateway diff "$ROOT_DIR/deck/kong.yaml" "${KONNECT_ARGS[@]}" ;;
  sync)
    # gateway validate (decK >= 1.4x ja e online; a flag --online saiu) checa
    # os schemas dos plugins contra o CP: pega campo inexistente na versao do
    # Kong antes de quebrar o DP.
    deck gateway validate "$ROOT_DIR/deck/kong.yaml" "${KONNECT_ARGS[@]}"
    deck gateway sync "$ROOT_DIR/deck/kong.yaml" "${KONNECT_ARGS[@]}"
    ;;
  *) die "uso: $0 [diff|sync]" ;;
esac
echo
echo "Proximo passo: scripts/08-smoke-tests.sh"
