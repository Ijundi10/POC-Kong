#!/usr/bin/env bash
# Validacao no ARO do laboratorio de seguranca: plugin bradesco-auth entregue por
# ConfigMap no chart kong/kong (distroless, instalador sem cluster-admin) e o
# modelo mTLS ponta a ponta com o Application Gateway.
# Pre-requisitos: 01-azure-up, 02-konnect-up, lab-seguranca/run.sh config.
#
#   aro.sh prep            imagem do node no ACR, ConfigMaps/Secrets, backend de eco
#   aro.sh deploy          Kong via Helm com o plugin (06-deploy-dataplane.sh + overlay)
#   aro.sh test            bateria completa dentro do cluster (Job)
#   aro.sh spoof <exp>     header forjado de OUTRO namespace (exp: 200|403|ERR)
#   aro.sh netpol on|off   NetworkPolicy: proxy so recebe do router
#   aro.sh appgw [exp]     App Gateway com TLS mutuo + testes (exp: status da Route direto)
#   aro.sh allowlist on|off  Route so aceita o IP do App Gateway
#   aro.sh sem-plugin      helm upgrade SEM o plugin, sob trafego, e rollback
source "$(dirname "$0")/../scripts/lib.sh"
load_env
require oc az

CLUSTER="${CLUSTER:-aro-a}"
NS=bradesco-poc-kong
NS_INTRUSO=lab-intruso
LAB_SRC="$ROOT_DIR/lab-seguranca"
LAB="$LAB_SRC/.lab"
export NODE_TAG=22.11.0-alpine
export CERT_HEADER_FORMAT="${CERT_HEADER_FORMAT:-url_encoded}"

lab_files() { # lab_files <ns>: ferramenta, PKI e chaves no namespace
  local ns="$1"
  oc -n "$ns" create configmap lab-tools --from-file=lab.mjs="$LAB_SRC/tools/lab.mjs" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
  oc -n "$ns" create secret generic lab-pki --from-file="$LAB/pki" --dry-run=client -o yaml | oc apply -f - >/dev/null
  oc -n "$ns" create secret generic lab-keys --from-file="$LAB/keys" --dry-run=client -o yaml | oc apply -f - >/dev/null
}

run_job() { # run_job <ns> <nome> <cmd> <kong_url> [spoof_expect]
  local ns="$1" st
  export JOB_NAME="$2" LAB_CMD="$3" KONG_URL="$4" SPOOF_EXPECT="${5:-403}"
  oc -n "$ns" delete job "$JOB_NAME" --ignore-not-found >/dev/null
  render "$LAB_SRC/openshift/lab-job.template.yaml" | oc -n "$ns" apply -f - >/dev/null
  for _ in $(seq 1 60); do
    st="$(oc -n "$ns" get job "$JOB_NAME" -o jsonpath='{.status.succeeded}{.status.failed}' 2>/dev/null || true)"
    [[ -n "$st" ]] && break
    sleep 5
  done
  oc -n "$ns" logs "job/$JOB_NAME"
  [[ "$(oc -n "$ns" get job "$JOB_NAME" -o jsonpath='{.status.succeeded}')" == 1 ]]
}

prep() {
  [[ -d "$LAB/pki" && -d "$LAB/keys" ]] || die "rode antes: lab-seguranca/run.sh config"
  log "Imagem do node (backend de eco e testes) no ACR"
  az acr import -n "${ACR_LOGIN_SERVER%%.*}" --source "docker.io/library/node:$NODE_TAG" \
    --image "library/node:$NODE_TAG" --force -o none
  aro_login "$CLUSTER"
  ensure_pull_secret "$NS"
  log "[$CLUSTER] Plugin bradesco-auth em ConfigMap (handler.lua + schema.lua)"
  oc -n "$NS" create configmap kong-plugin-bradesco-auth --from-file="$LAB_SRC/plugins/bradesco-auth" \
    --dry-run=client -o yaml | oc apply -f -
  lab_files "$NS"
  log "[$CLUSTER] Backend de eco"
  render "$LAB_SRC/openshift/echo.template.yaml" | oc -n "$NS" apply -f -
  oc -n "$NS" rollout status deploy/echo --timeout=5m
}

deploy() {
  aro_login "$CLUSTER"
  TRUSTED_IPS="$(oc get network.config cluster -o jsonpath='{.spec.clusterNetwork[*].cidr}' | tr ' ' ',')"
  [[ -n "$TRUSTED_IPS" ]] || die "nao consegui ler a rede do cluster"
  export TRUSTED_IPS
  echo "trusted_ips = $TRUSTED_IPS (rede de pods do cluster, onde roda o router)"
  mkdir -p "$LAB/gerado"
  render "$LAB_SRC/openshift/values-plugin.template.yaml" > "$LAB/gerado/values-plugin.yaml"
  HELM_EXTRA_VALUES="$LAB/gerado/values-plugin.yaml" KONG_DP_MODE=helm \
    "$ROOT_DIR/scripts/06-deploy-dataplane.sh" "$CLUSTER"
  log "[$CLUSTER] Plugin carregado nos pods?"
  local pod
  pod="$(oc -n "$NS" get pods -l app.kubernetes.io/instance=kong-dp -o jsonpath='{.items[0].metadata.name}')"
  # distroless: sem ls/sh; o luajit da imagem confere o arquivo montado
  oc -n "$NS" exec "$pod" -c proxy -- /usr/local/openresty/luajit/bin/luajit -e \
    'for _, f in ipairs({"handler.lua", "schema.lua"}) do local h = io.open("/opt/kong/plugins/bradesco-auth/" .. f); print(f, h and "montado" or "AUSENTE") end'
  oc -n "$NS" get pod "$pod" -o jsonpath='{range .spec.containers[?(@.name=="proxy")].env[?(@.name=="KONG_PLUGINS")]}{.name}={.value}{"\n"}{end}'
}

# Simula um ARO em que o plugin nao chegou (ConfigMap/values esquecidos num
# upgrade): o pod novo recebe do Konnect uma config que usa bradesco-auth.
# Esperado: o pod novo nunca fica Ready (/status/ready), o rollout trava e os
# pods antigos seguem atendendo. Mede o trafego durante o upgrade e faz rollback.
sem_plugin() {
  aro_login "$CLUSTER"
  local route_var chart out stop codes url
  route_var="KONG_ROUTE_HOST_$(cluster_var "$CLUSTER")"
  # Com a allowlist na Route, so o App Gateway chega nela: usa o listener HTTP dele.
  url="https://${!route_var}/contas/1/saldo"
  [[ -n "${APPGW_IP:-}" ]] && url="http://$APPGW_IP/contas/1/saldo"
  chart="$(helm list -n "$NS" -f '^kong-dp$' -o json | grep -o '"chart":"kong-[0-9.]*"' | sed 's/.*kong-//; s/"//')"
  out="$LAB/gerado/sem-plugin-trafego.txt"; stop="$LAB/gerado/sem-plugin.run"
  : > "$out"; touch "$stop"
  log "Trafego continuo em $url (sem token: 401 = plugin respondeu)"
  ( while [[ -f "$stop" ]]; do
      curl -sk -o "$DEVNULL" -m 5 -w '%{http_code}\n' "$url" >> "$out" || echo 000 >> "$out"
      sleep 0.2
    done ) &
  log "helm upgrade kong-dp SEM o plugin (chart $chart, timeout 4 min)"
  # --reuse-values --set plugins=null NAO remove o bloco (testado): values atuais
  # sem "plugins", aplicados com -f.
  helm get values kong-dp -n "$NS" -o yaml > "$LAB/gerado/values-atuais.yaml"
  docker run --rm -i mikefarah/yq:4.44.3 'del(.plugins)' < "$LAB/gerado/values-atuais.yaml" > "$LAB/gerado/values-sem-plugin.yaml"
  grep -q bradesco-auth "$LAB/gerado/values-sem-plugin.yaml" && die "o plugin continua nos values"
  if helm upgrade kong-dp kong/kong -n "$NS" --version "$chart" -f "$LAB/gerado/values-sem-plugin.yaml" \
      --skip-crds --wait --timeout 4m; then
    warn "o upgrade terminou: o rollout NAO travou"
  else
    echo "upgrade falhou por timeout (esperado: pod novo nunca ficou Ready)"
  fi
  oc -n "$NS" get pods -l app.kubernetes.io/instance=kong-dp -o wide
  local novo
  novo="$(oc -n "$NS" get pods -l app.kubernetes.io/instance=kong-dp --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}')"
  echo "--- pod mais novo ($novo): readiness e log"
  oc -n "$NS" get pod "$novo" -o jsonpath='{range .status.containerStatuses[*]}{.name} ready={.ready}{"\n"}{end}'
  oc -n "$NS" logs "$novo" -c proxy 2>/dev/null | grep -E "not enabled|unable to update running config" | head -3 || true
  log "helm rollback"
  helm rollback kong-dp -n "$NS" --wait --timeout 6m
  sleep 20
  rm -f "$stop"; wait
  codes="$(sort "$out" | uniq -c | tr '\n' ' ')"
  echo "Trafego durante upgrade + rollback ($(wc -l < "$out") requisicoes): $codes"
}

case "${1:-}" in
  prep)   prep ;;
  deploy) deploy ;;
  test)
    aro_login "$CLUSTER"
    run_job "$NS" lab-seguranca-test test "http://kong-dp-kong-proxy"
    ;;
  spoof)
    aro_login "$CLUSTER"
    oc get ns "$NS_INTRUSO" >/dev/null 2>&1 || oc create ns "$NS_INTRUSO" >/dev/null
    ensure_pull_secret "$NS_INTRUSO"
    lab_files "$NS_INTRUSO"
    run_job "$NS_INTRUSO" lab-seguranca-spoof spoof "http://kong-dp-kong-proxy.$NS.svc" "${2:-200}"
    ;;
  netpol)
    aro_login "$CLUSTER"
    if [[ "${2:-on}" == on ]]; then oc -n "$NS" apply -f "$LAB_SRC/openshift/networkpolicy.yaml"
    else oc -n "$NS" delete -f "$LAB_SRC/openshift/networkpolicy.yaml" --ignore-not-found; fi
    ;;
  appgw)
    if [[ -z "${APPGW_SKIP_TF:-}" ]]; then
      APPGW_MTLS_CA="$LAB/pki/ca.crt" "$ROOT_DIR/scripts/13-app-gateway.sh"
      load_env
    fi
    route_var="KONG_ROUTE_HOST_$(cluster_var "$CLUSTER")"
    docker run --rm -v "$LAB_SRC:/w" -w /w -e CERT_HEADER_FORMAT \
      -e APPGW_URL="https://$APPGW_IP" -e ROUTE_URL="https://${!route_var}" -e ROUTE_EXPECT="${2:-200}" \
      "node:$NODE_TAG" node tools/lab.mjs appgw
    ;;
  allowlist)
    aro_login "$CLUSTER"
    if [[ "${2:-on}" == on ]]; then
      oc -n "$NS" annotate route kong-proxy "haproxy.router.openshift.io/ip_whitelist=$APPGW_IP" --overwrite
    else
      oc -n "$NS" annotate route kong-proxy haproxy.router.openshift.io/ip_whitelist-
    fi
    ;;
  sem-plugin) require helm curl; sem_plugin ;;
  *) die "uso: $0 prep|deploy|test|spoof <exp>|netpol on|off|appgw [exp]|allowlist on|off|sem-plugin" ;;
esac
