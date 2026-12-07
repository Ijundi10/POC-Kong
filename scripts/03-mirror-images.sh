#!/usr/bin/env bash
# Reproduz o fluxo do banco: NENHUMA imagem e puxada da internet pelo
# cluster. Importa a imagem do Kong para o registry interno (ACR, papel do
# JFrog) e builda os mocks direto no ACR (sem Docker local).
source "$(dirname "$0")/lib.sh"
load_env
dp_defaults
require az

: "${MOCK_TAG:=1.0.0}"
ACR_NAME="${ACR_LOGIN_SERVER%%.*}"

log "Importando kong/kong-gateway:${KONG_IMAGE_TAG} para $ACR_LOGIN_SERVER"
az acr import -n "$ACR_NAME" --source "docker.io/kong/kong-gateway:${KONG_IMAGE_TAG}" \
  --image "kong/kong-gateway:${KONG_IMAGE_TAG}" --force

# Imagem alternativa de menor superficie, para comparar no scan.
if [[ "$KONG_IMAGE_TAG" == *-rhel ]]; then
  ALT="${KONG_IMAGE_TAG%-rhel}-distroless"
  az acr import -n "$ACR_NAME" --source "docker.io/kong/kong-gateway:${ALT}" --image "kong/kong-gateway:${ALT}" --force || warn "nao importou $ALT"
fi

log "Build dos mocks no ACR (az acr build)"
az acr build -r "$ACR_NAME" -t "pre-poc/mock-backend:${MOCK_TAG}" "$ROOT_DIR/services/mock-backend"
az acr build -r "$ACR_NAME" -t "pre-poc/mock-idp:${MOCK_TAG}" "$ROOT_DIR/services/mock-idp"
set_env MOCK_TAG "$MOCK_TAG"

az acr repository list -n "$ACR_NAME" -o table
echo
echo "Opcional: scripts/11-scan-images.sh (scan de CVE, simula o crivo do JFrog Xray)"
echo "Proximo passo: scripts/04-install-operator.sh <cluster>   (clusters: $CLUSTERS)"
