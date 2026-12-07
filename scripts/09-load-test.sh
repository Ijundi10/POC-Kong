#!/usr/bin/env bash
# Teste de carga com JMeter DENTRO do cluster (Job com N pods geradores).
# Uso: 09-load-test.sh <cluster> <cenario>
# Cenarios:
#   sem-plugins  proxy puro                         -> teto do gateway
#   auth         + openid-connect (JWT/JWKS)
#   completo     + rate-limiting-advanced (Redis) + transformer
#   payload-10k  auth + resposta de 10 KB (premissa da planilha)
#   contas       API de negocio (backend com latencia)
#   pix          POST com validacao de contrato
# Variaveis: JMETER_PODS (4) THREADS por pod (100) DURATION s (300) RAMPUP s (60)
#            TARGET=svc (padrao, Service interno -> mede o Kong) | lb (IP publico)
source "$(dirname "$0")/lib.sh"
CLUSTER="${1:?uso: $0 <cluster> <cenario>}"
SCENARIO="${2:?uso: $0 <cluster> <cenario>}"
load_env
require oc az curl
: "${JMETER_PODS:=4}" "${THREADS:=100}" "${DURATION:=300}" "${RAMPUP:=60}" "${TARGET:=svc}"

# shellcheck disable=SC2089,SC2090  # BODY e JSON literal, de proposito
METHOD=GET; BODY=""; EXPECT=200
case "$SCENARIO" in
  sem-plugins) P=/perf/sem-plugins ;;
  auth)        P=/perf/auth ;;
  completo)    P=/perf/completo ;;
  payload-10k) P='/perf/payload?kb=10&latency=0' ;;
  contas)      P=/contas/123/saldo ;;
  pix)         P=/pix/pagamentos; METHOD=POST; EXPECT=201; BODY='{"valor":10.5,"chave_destino":"carga@poc.com"}' ;;
  *) die "cenario desconhecido: $SCENARIO" ;;
esac

v="KONG_PROXY_IP_$(cluster_var "$CLUSTER")"
LB_IP="${!v:?rode 06-deploy-dataplane.sh $CLUSTER}"
TOKEN="$(get_token "https://$LB_IP")"
[[ -n "$TOKEN" ]] || die "nao consegui token em https://$LB_IP/oauth/token"

if [[ "$TARGET" == "lb" ]]; then
  TARGET_HOST="$LB_IP"; TARGET_PORT=443
else
  TARGET_HOST="kong-proxy.bradesco-poc-kong.svc.cluster.local"; TARGET_PORT=443
  [[ "${KONG_DP_MODE:-operator}" == "helm" ]] && TARGET_HOST="kong-dp-kong-proxy.bradesco-poc-kong.svc.cluster.local"
fi

aro_login "$CLUSTER"
NS=bradesco-poc-loadtest
oc get ns "$NS" >/dev/null 2>&1 || oc create ns "$NS" >/dev/null
oc -n "$NS" create configmap jmeter-plan --from-file="$ROOT_DIR/jmeter/kong-poc.jmx" --dry-run=client -o yaml | oc apply -f - >/dev/null
oc -n "$NS" delete job "jmeter-$SCENARIO" --ignore-not-found >/dev/null

export SCENARIO JMETER_PODS THREADS DURATION RAMPUP TARGET_HOST TARGET_PORT TOKEN METHOD BODY EXPECT
export TARGET_PROTOCOL=https JMETER_PATH="$P"
log "[$CLUSTER] JMeter: $SCENARIO ($JMETER_PODS pods x $THREADS threads, ${DURATION}s) -> $TARGET_HOST$P"
render "$ROOT_DIR/openshift/loadtest/jmeter-job.template.yaml" | oc apply -f -

echo "Acompanhe: oc -n $NS logs -f -l scenario=$SCENARIO --max-log-requests=$JMETER_PODS"
echo "           oc -n bradesco-poc-kong adm top pods   (CPU dos DPs durante a carga)"
oc -n "$NS" wait --for=condition=complete "job/jmeter-$SCENARIO" --timeout="$((DURATION + RAMPUP + 300))s" \
  || warn "job nao completou no tempo -- veja os logs"

log "[$CLUSTER] Resultado consolidado ($SCENARIO)"
oc -n "$NS" logs -l "scenario=$SCENARIO" --tail=-1 --max-log-requests="$JMETER_PODS" | grep 'summary =' | awk '
  { match($0, /= *[0-9.]+\/s/); rps=substr($0, RSTART+1, RLENGTH-3)+0
    match($0, /Avg: *[0-9]+/); avg=substr($0, RSTART+4, RLENGTH-4)+0
    match($0, /Err: *[0-9]+/); err=substr($0, RSTART+4, RLENGTH-4)+0
    match($0, /summary = *[0-9]+/); n=substr($0, RSTART+10, RLENGTH-10)+0
    T+=rps; N+=n; E+=err; A+=avg*n; pods++ }
  END { if (pods==0) { print "  sem linhas de summary"; exit }
        printf "  geradores=%d  RPS total=%.0f  requisicoes=%d  erros=%d (%.2f%%)  latencia media=%.1f ms\n", pods, T, N, E, (N?100*E/N:0), (N?A/N:0) }'
echo "Registre o RPS e a CPU dos pods do Kong na aba Premissas da planilha (TPS por pod medido em PoC)."
