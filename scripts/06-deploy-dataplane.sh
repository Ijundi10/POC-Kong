#!/usr/bin/env bash
# Sobe o Data Plane do Kong em UM cluster. Uso: 06-deploy-dataplane.sh aro-a
#   KONG_DP_MODE=operator  (padrao) DataPlane + KonnectExtension (CP em Mirror)
#   KONG_DP_MODE=sem-token          DataPlane do operator, sem token Konnect no cluster
#   KONG_DP_MODE=helm               chart kong/kong, sem operator (plano C)
source "$(dirname "$0")/lib.sh"
CLUSTER="${1:?uso: $0 <cluster>}"
load_env
dp_defaults
require oc az
: "${KONG_DP_MODE:=operator}"
: "${KONG_CLUSTER_CONTROL_PLANE:?rode scripts/02-konnect-up.sh}"
NS=bradesco-poc-kong
export CLUSTER_KEY="$CLUSTER"

aro_login "$CLUSTER"
ensure_pull_secret "$NS"

log "[$CLUSTER] Secret do certificado do DP (mesmo cert registrado no Konnect)"
oc -n "$NS" create secret tls konnect-client-tls \
  --cert="$ROOT_DIR/certs/dp-cluster.crt" --key="$ROOT_DIR/certs/dp-cluster.key" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null
# Labels exigidos pelo operator para reconciliar o Secret (modo Manual).
oc -n "$NS" label secret konnect-client-tls konghq.com/secret=true konghq.com/konnect-dp-cert=true --overwrite >/dev/null

case "$KONG_DP_MODE" in
  operator)
    export KONNECT_OPERATOR_TOKEN KONNECT_CP_ID KONNECT_REGION
    log "[$CLUSTER] Konnect CRs (auth, CP em Mirror, KonnectExtension)"
    render "$ROOT_DIR/openshift/kong/10-konnect.template.yaml" | oc apply -f -
    oc -n "$NS" wait --for=condition=Programmed konnectgatewaycontrolplane/bradesco-pre-poc --timeout=180s \
      || warn "CP mirror nao ficou Programmed -- veja: oc -n $NS describe konnectgatewaycontrolplane"
    log "[$CLUSTER] DataPlane ($KONG_IMAGE, ${KONG_CPU} vCPU, ${KONG_MIN_REPLICAS}-${KONG_MAX_REPLICAS} pods)"
    render "$ROOT_DIR/openshift/kong/20-dataplane.template.yaml" | oc apply -f -
    ;;
  sem-token)
    log "[$CLUSTER] DataPlane sem token do Konnect no cluster"
    render "$ROOT_DIR/openshift/kong/21-dataplane-sem-token.template.yaml" | oc apply -f -
    ;;
  helm)
    require helm
    export KONG_IMAGE_REPO="${ACR_LOGIN_SERVER}/kong/kong-gateway"
    : "${HELM_INSTALLER:=namespace}"
    helm repo add kong https://charts.konghq.com >/dev/null 2>&1 || true
    helm repo update kong >/dev/null
    VALUES="$(mktemp)"
    render "$ROOT_DIR/openshift/helm-fallback/values-dataplane.template.yaml" > "$VALUES"
    # --skip-crds: o chart traz CRDs do ingress controller (desligado aqui);
    # sem a flag o helm tenta criar recurso de cluster e exige cluster-admin.
    HELM_ARGS=(upgrade --install kong-dp kong/kong -n "$NS" -f "$VALUES" --skip-crds --wait --timeout 10m)
    # Overlays opcionais (ex.: lab-seguranca/openshift/values-plugin.yaml), separados por espaco.
    for extra in ${HELM_EXTRA_VALUES:-}; do HELM_ARGS+=(-f "$extra"); done
    if [[ "$HELM_INSTALLER" == "namespace" ]]; then
      # Simula o time da POC sem cluster-admin: a plataforma cria o namespace,
      # os secrets e da o papel "admin" SO neste namespace a uma identidade;
      # o helm roda com o token dela.
      log "[$CLUSTER] Identidade de instalacao restrita ao namespace (ClusterRole admin via RoleBinding)"
      oc -n "$NS" create sa kong-installer --dry-run=client -o yaml | oc apply -f - >/dev/null
      oc -n "$NS" create rolebinding kong-installer-admin --clusterrole=admin \
        --serviceaccount="$NS:kong-installer" --dry-run=client -o yaml | oc apply -f - >/dev/null
      INSTALLER_TOKEN="$(oc -n "$NS" create token kong-installer --duration=1h)"
      for check in "create customresourcedefinitions" "create clusterroles" "create pods -n default"; do
        # shellcheck disable=SC2086
        echo "  pode $check? $(oc auth can-i $check --token="$INSTALLER_TOKEN" 2>/dev/null || true)"
      done
      HELM_ARGS+=(--kube-token "$INSTALLER_TOKEN")
    fi
    log "[$CLUSTER] helm kong/kong ($KONG_IMAGE_TAG, instalador: $HELM_INSTALLER)"
    helm "${HELM_ARGS[@]}"
    rm -f "$VALUES"
    ;;
  *) die "KONG_DP_MODE invalido: $KONG_DP_MODE" ;;
esac

log "[$CLUSTER] Aguardando IP do LoadBalancer"
SVC=kong-proxy
[[ "$KONG_DP_MODE" == "helm" ]] && SVC=kong-dp-kong-proxy
IP=""
for _ in $(seq 1 60); do
  IP="$(oc -n "$NS" get svc "$SVC" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [[ -n "$IP" ]] && break
  sleep 5
done
[[ -n "$IP" ]] || die "Service $SVC sem IP externo"
set_env "KONG_PROXY_IP_$(cluster_var "$CLUSTER")" "$IP"

log "[$CLUSTER] Route do OpenShift (entrada padrao do banco)"
export KONG_PROXY_SVC="$SVC"
render "$ROOT_DIR/openshift/kong/30-route.template.yaml" | oc apply -f - >/dev/null
ROUTE_HOST="$(oc -n "$NS" get route kong-proxy -o jsonpath='{.spec.host}')"
set_env "KONG_ROUTE_HOST_$(cluster_var "$CLUSTER")" "$ROUTE_HOST"

oc -n "$NS" get pods -o wide
echo
echo "Proxy do Kong em $CLUSTER: https://$IP  (http://$IP)"
echo "Via Route do OpenShift:    https://$ROUTE_HOST"
echo "Confira o DP conectado no Konnect: Gateway Manager > ${KONNECT_CONTROL_PLANE_NAME:-bradesco-pre-poc} > Data Plane Nodes (label cluster=$CLUSTER)"
echo "Proximo passo (uma vez, vale para os 2 clusters): scripts/07-deck-sync.sh"
