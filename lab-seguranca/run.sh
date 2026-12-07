#!/usr/bin/env bash
# Laboratorio de seguranca (JWK, mTLS, JWE) com o plugin customizado bradesco-auth.
# Data Plane local em Docker (mesma imagem distroless do banco) conectado a um CP
# do Konnect -- a licenca Enterprise (header-cert-auth, jwe-decrypt) vem do Konnect.
# Nao precisa de ARO. Pre-requisito: CP criado por scripts/02-konnect-up.sh.
#
#   lab-seguranca/run.sh up      config + dp
#   lab-seguranca/run.sh config  PKI + chaves + schema no Konnect + esteira (yq + decK)
#   lab-seguranca/run.sh dp      DP local em Docker + backend de eco
#   lab-seguranca/run.sh test    bateria de testes (e o teste de header forjado)
#   lab-seguranca/run.sh logs    motivos de rejeicao registrados pelo plugin
#   lab-seguranca/run.sh down    remove os containers (o CP sai no 99-teardown)
source "$(dirname "$0")/../scripts/lib.sh"
load_env
require docker openssl

LAB_SRC="$ROOT_DIR/lab-seguranca"
LAB="$LAB_SRC/.lab"
NET=lab-seg
SUBNET=172.30.0.0/24
IP_KONG=172.30.0.2
IP_ECHO=172.30.0.5
IP_APPGW=172.30.0.10      # papel do Application Gateway: unico IP em trusted_ips
IP_INTRUSO=172.30.0.20
CA_ID=6f1c1a52-6a0e-4c4f-9a3e-2b1f6c0b7e01
TAG=lab-seguranca
NODE_IMG=node:22.11.0-alpine
YQ_IMG=mikefarah/yq:4.44.3
DECK_IMG=kong/deck:v1.70.0
KONG_IMG="kong/kong-gateway:${KONG_IMAGE_TAG:-3.16.0.2-distroless}"
APIS="contas-jwk pagamentos-mtls cartoes-jwe"
# Como o balanceador entrega o certificado em x-client-cert (header-cert-auth).
export CERT_HEADER_FORMAT="${CERT_HEADER_FORMAT:-url_encoded}"

node_run() { docker run --rm -v "$LAB_SRC:/w" -w /w "$@"; }
deck_run() {
  docker run --rm -v "$LAB_SRC:/w" -w /w "$DECK_IMG" "$@" \
    --konnect-addr "https://${KONNECT_REGION}.api.konghq.com" --konnect-token "$KONNECT_PAT" \
    --konnect-control-plane-name "${KONNECT_CONTROL_PLANE_NAME:-bradesco-pre-poc}"
}

pki() {
  # CA do banco (simulada), 3 clientes dela e 1 cliente de outra CA.
  mkdir -p "$LAB/pki"
  cd "$LAB/pki" || exit 1
  printf 'extendedKeyUsage=clientAuth\nkeyUsage=digitalSignature\n' > client.ext
  for ca in ca outra-ca; do
    [[ -f "$ca.crt" ]] && continue
    openssl req -x509 -new -nodes -newkey rsa:2048 -keyout "$ca.key" -out "$ca.crt" -days 365 \
      -subj "/O=Lab Bradesco/CN=${ca} lab" -addext "basicConstraints=critical,CA:TRUE" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
  done
  sign() { # sign <cn> <ca>
    [[ -f "$1.crt" ]] && return
    openssl req -new -nodes -newkey rsa:2048 -keyout "$1.key" -out "$1.csr" -subj "/O=Lab Bradesco/CN=$1" 2>/dev/null
    openssl x509 -req -in "$1.csr" -CA "$2.crt" -CAkey "$2.key" -CAcreateserial -out "$1.crt" -days 180 \
      -extfile client.ext 2>/dev/null
    rm -f "$1.csr"
  }
  sign parceiro-mtls-001 ca
  sign parceiro-mtls-002 ca
  sign parceiro-sem-cadastro ca
  sign parceiro-outra-ca outra-ca
  cd - >/dev/null || exit 1
}

config() {
  : "${KONNECT_PAT:?}" "${KONNECT_CP_ID:?rode scripts/02-konnect-up.sh}"
  mkdir -p "$LAB/gerado"

  log "PKI (CA e certificados de cliente) e chaves dos emissores"
  pki
  node_run "$NODE_IMG" node tools/lab.mjs keys

  log "Schema do plugin bradesco-auth no Konnect"
  node_run -e KONNECT_PAT -e KONNECT_REGION -e KONNECT_CP_ID "$NODE_IMG" node tools/lab.mjs upload-schema

  log "Esteira: x-brad-* -> x-kong-plugin-* -> openapi2kong"
  local files=(.lab/kong-base.json) a
  for a in $APIS; do
    docker run --rm -e CA_ID="$CA_ID" -e CERT_HEADER_FORMAT -v "$LAB_SRC:/w" -w /w "$YQ_IMG" \
      --from-file conversor/x-brad-para-kong.yq "openapi/$a.yaml" > "$LAB/gerado/$a.oas.yaml"
    docker run --rm -v "$LAB_SRC:/w" -w /w "$DECK_IMG" file openapi2kong \
      -s ".lab/gerado/$a.oas.yaml" -o ".lab/gerado/$a.kong.yaml" --select-tag "$TAG"
    files+=(".lab/gerado/$a.kong.yaml")
  done

  log "decK -> Konnect (select tag $TAG)"
  deck_run gateway validate "${files[@]}"
  deck_run gateway sync "${files[@]}"
}

dp() {
  : "${KONG_CLUSTER_CONTROL_PLANE:?rode scripts/02-konnect-up.sh}"
  [[ -f "$ROOT_DIR/certs/dp-cluster.crt" ]] || die "certs/dp-cluster.crt ausente (gerado pelo 02-konnect-up.sh)"
  log "Data Plane local ($KONG_IMG) + backend de eco"
  docker rm -f lab-kong lab-echo >/dev/null 2>&1 || true
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create --subnet "$SUBNET" "$NET" >/dev/null
  docker run -d --name lab-echo --network "$NET" --ip "$IP_ECHO" --network-alias echo \
    -v "$LAB_SRC:/w" -w /w "$NODE_IMG" node tools/lab.mjs echo >/dev/null
  # O plugin entra como arquivo montado (no OpenShift: ConfigMap montado pelo chart,
  # plugins.configMaps). Imagem continua a aprovada no ACS.
  docker run -d --name lab-kong --network "$NET" --ip "$IP_KONG" --network-alias kong \
    -p 127.0.0.1:18000:8000 \
    -v "$LAB_SRC/plugins/bradesco-auth:/opt/plugins/kong/plugins/bradesco-auth:ro" \
    -v "$ROOT_DIR/certs:/etc/kong-cluster:ro" \
    -e KONG_ROLE=data_plane -e KONG_DATABASE=off -e KONG_KONNECT_MODE=on -e KONG_VITALS=off \
    -e KONG_CLUSTER_MTLS=pki \
    -e KONG_CLUSTER_CONTROL_PLANE="$KONG_CLUSTER_CONTROL_PLANE" \
    -e KONG_CLUSTER_SERVER_NAME="$KONG_CLUSTER_SERVER_NAME" \
    -e KONG_CLUSTER_TELEMETRY_ENDPOINT="$KONG_CLUSTER_TELEMETRY_ENDPOINT" \
    -e KONG_CLUSTER_TELEMETRY_SERVER_NAME="$KONG_CLUSTER_TELEMETRY_SERVER_NAME" \
    -e KONG_CLUSTER_CERT=/etc/kong-cluster/dp-cluster.crt \
    -e KONG_CLUSTER_CERT_KEY=/etc/kong-cluster/dp-cluster.key \
    -e KONG_CLUSTER_DP_LABELS=cluster:lab-seguranca,ambiente:local \
    -e KONG_LUA_SSL_TRUSTED_CERTIFICATE=system \
    -e KONG_LUA_PACKAGE_PATH="/opt/plugins/?.lua;;" \
    -e KONG_PLUGINS=bundled,bradesco-auth \
    -e KONG_TRUSTED_IPS="$IP_APPGW/32" \
    -e KONG_LOG_LEVEL=info \
    "$KONG_IMG" >/dev/null

  log "Aguardando a config chegar do Konnect"
  local i code
  for i in $(seq 1 60); do
    code="$(curl -s -o "$DEVNULL" -w '%{http_code}' http://127.0.0.1:18000/contas/1/saldo || true)"
    [[ "$code" == 401 ]] && { echo "  DP pronto (rota respondeu 401 sem token) em ~$((i * 2)) s"; return 0; }
    sleep 2
  done
  docker logs --tail 40 lab-kong
  die "DP nao recebeu a config (ultimo HTTP $code)"
}

run_tests() {
  local rc=0
  docker run --rm --network "$NET" --ip "$IP_APPGW" -e CERT_HEADER_FORMAT -v "$LAB_SRC:/w" -w /w "$NODE_IMG" node tools/lab.mjs test || rc=1
  docker run --rm --network "$NET" --ip "$IP_INTRUSO" -v "$LAB_SRC:/w" -w /w "$NODE_IMG" node tools/lab.mjs spoof || rc=1
  return $rc
}

case "${1:-}" in
  up)     config; dp ;;
  config) config ;;
  dp)     dp ;;
  test) run_tests ;;
  logs) docker logs lab-kong 2>&1 | grep -E 'token rejeitado|bradesco-auth|\[error\]' | tail -40 ;;
  down) docker rm -f lab-kong lab-echo >/dev/null 2>&1 || true
        docker network rm "$NET" >/dev/null 2>&1 || true
        echo "containers removidos (CP do Konnect: scripts/99-teardown.sh)" ;;
  *) die "uso: $0 up|config|dp|test|logs|down" ;;
esac
