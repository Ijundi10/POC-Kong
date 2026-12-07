#!/usr/bin/env bash
# Instala o Kong Operator em UM cluster. Uso: 04-install-operator.sh aro-a
#   KONG_OPERATOR_INSTALL=helm (padrao) -> chart kong/kong-operator
#   KONG_OPERATOR_INSTALL=olm           -> OperatorHub (certified-operators)
# Com KONG_DP_MODE=helm o operator nao e necessario (sai sem fazer nada).
source "$(dirname "$0")/lib.sh"
CLUSTER="${1:?uso: $0 <cluster> (ex.: aro-a)}"
load_env
require oc az helm
: "${KONG_OPERATOR_INSTALL:=helm}"
: "${KONG_DP_MODE:=operator}"

if [[ "$KONG_DP_MODE" == "helm" ]]; then
  echo "KONG_DP_MODE=helm: DataPlane via chart kong/kong, operator nao e usado."
  exit 0
fi

aro_login "$CLUSTER"

if [[ "$KONG_OPERATOR_INSTALL" == "olm" ]]; then
  log "[$CLUSTER] Procurando o pacote do Kong no OperatorHub"
  oc get packagemanifests -n openshift-marketplace -o name | grep -i kong || die "nenhum pacote Kong no catalogo -- o cluster tem o pull secret da Red Hat? (ou use KONG_OPERATOR_INSTALL=helm)"
  : "${OLM_PACKAGE:=$(oc get packagemanifests -n openshift-marketplace -o name | grep -i kong | grep -i operator | head -1 | sed 's#.*/##')}"
  : "${OLM_CHANNEL:=$(oc get packagemanifest "$OLM_PACKAGE" -n openshift-marketplace -o jsonpath='{.status.defaultChannel}')}"
  export OLM_PACKAGE OLM_CHANNEL
  echo "pacote=$OLM_PACKAGE canal=$OLM_CHANNEL"
  render "$ROOT_DIR/openshift/operator/olm-subscription.template.yaml" | oc apply -f -
  echo "Aguardando InstallPlan (aprovacao manual, igual ao processo do banco)..."
  for _ in $(seq 1 30); do
    IP="$(oc get installplan -n kong-system -o jsonpath='{.items[?(@.spec.approved==false)].metadata.name}' 2>/dev/null || true)"
    [[ -n "$IP" ]] && break
    sleep 10
  done
  [[ -n "${IP:-}" ]] || die "InstallPlan nao apareceu"
  oc patch installplan "$IP" -n kong-system --type merge -p '{"spec":{"approved":true}}'
  oc wait --for=jsonpath='{.status.phase}'=Succeeded csv --all -n kong-system --timeout=600s
else
  log "[$CLUSTER] helm install kong/kong-operator"
  helm repo add kong https://charts.konghq.com >/dev/null 2>&1 || true
  helm repo update kong >/dev/null
  helm upgrade --install kong-operator kong/kong-operator -n kong-system --create-namespace \
    -f "$ROOT_DIR/openshift/operator/helm-values.yaml" --wait --timeout 10m
fi

log "[$CLUSTER] CRDs do Konnect/DataPlane disponiveis (confira as apiVersions dos manifestos)"
oc api-resources --api-group=konnect.konghq.com --no-headers | awk '{print "  " $1, $(NF-2)}' || true
oc api-resources --api-group=gateway-operator.konghq.com --no-headers | awk '{print "  " $1, $(NF-2)}' || true
oc explain konnectgatewaycontrolplane.spec.mirror >/dev/null 2>&1 && echo "  modo Mirror suportado" || warn "esta versao do operator nao tem spec.mirror -- use KONG_DP_MODE=sem-token"
oc get pods -n kong-system
echo
echo "Proximo passo: scripts/05-deploy-backend.sh $CLUSTER"
