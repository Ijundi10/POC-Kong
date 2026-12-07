#!/usr/bin/env bash
# Sobe backend mock + IdP mock em UM cluster. Uso: 05-deploy-backend.sh aro-a
# A chave de assinatura do IdP e gerada UMA vez (certs/) e aplicada nos dois
# clusters: token emitido no aro-a precisa valer no aro-b.
source "$(dirname "$0")/lib.sh"
CLUSTER="${1:?uso: $0 <cluster>}"
load_env
require oc az openssl
: "${BACKEND_REPLICAS:=2}"
: "${BACKEND_LATENCY_MS:=20}"
: "${MOCK_TAG:=1.0.0}"

KEY="$ROOT_DIR/certs/mock-idp-signing.key"
if [[ ! -f "$KEY" ]]; then
  log "Gerando chave RSA do IdP mock (compartilhada entre clusters)"
  # Relativo: ver 02-konnect-up.sh (openssl nativo no Git Bash).
  (cd "$ROOT_DIR/certs" && openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
    -out mock-idp-signing.key) || die "falha ao gerar a chave do IdP mock"
fi
CLIENTS="${IDP_CLIENTS:-app-mobile:app-mobile-secret:contas.read pix.write,parceiro-x:parceiro-x-secret:contas.read}"

aro_login "$CLUSTER"
ensure_pull_secret bradesco-poc-backend

oc -n bradesco-poc-backend create secret generic mock-idp \
  --from-file=signing.key="$KEY" --from-literal=clients="$CLIENTS" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null

export CLUSTER_KEY="$CLUSTER" REGISTRY="$ACR_LOGIN_SERVER" MOCK_TAG BACKEND_REPLICAS BACKEND_LATENCY_MS
log "[$CLUSTER] Aplicando backend"
render "$ROOT_DIR/openshift/backend/backend.template.yaml" | oc apply -f -
oc -n bradesco-poc-backend rollout status deploy/mock-backend --timeout=300s
oc -n bradesco-poc-backend rollout status deploy/mock-idp --timeout=300s

log "[$CLUSTER] Observabilidade (collector OTel + PodMonitor)"
oc apply -f "$ROOT_DIR/openshift/observability/enable-user-workload.yaml" || warn "sem permissao para ligar user workload monitoring"
oc get ns bradesco-poc-kong >/dev/null 2>&1 || oc create ns bradesco-poc-kong >/dev/null
oc apply -f "$ROOT_DIR/openshift/observability/observability.yaml"
echo
echo "Proximo passo: scripts/06-deploy-dataplane.sh $CLUSTER"
