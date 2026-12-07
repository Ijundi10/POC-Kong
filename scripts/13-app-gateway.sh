#!/usr/bin/env bash
# Application Gateway na frente das Routes do Kong (desenho do banco para
# dois clusters). Usa os hosts gravados por 06-deploy-dataplane.sh.
# Uso: 13-app-gateway.sh [Https|Http]   (protocolo ate o router; padrao Https)
#      APPGW_MTLS_CA=lab-seguranca/.lab/pki/ca.crt 13-app-gateway.sh   (+ listener mTLS)
# Com 1 cluster valida o caminho App Gateway -> Route -> Kong e o probe,
# nao o balanceamento entre clusters.
source "$(dirname "$0")/lib.sh"
load_env
require terraform curl
PROTO="${1:-Https}"

MAP="{"; sep=""
for c in $(cluster_list); do
  v="KONG_ROUTE_HOST_$(cluster_var "$c")"
  [[ -n "${!v:-}" ]] || die "sem $v -- rode 06-deploy-dataplane.sh $c"
  MAP="${MAP}${sep}\"$c\":\"${!v}\""; sep=","
done
MAP="${MAP}}"

export TF_VAR_subscription_id="$AZ_SUBSCRIPTION_ID" TF_VAR_resource_group="$AZ_RESOURCE_GROUP" \
  TF_VAR_prefix="$PREFIX" TF_VAR_vnet_name="vnet-${PREFIX}-hub" TF_VAR_backends="$MAP" \
  TF_VAR_backend_protocol="$PROTO"
# TLS mutuo (modelo mTLS do banco): APPGW_MTLS_CA=<PEM da CA dos clientes>
# liga o listener HTTPS :443 que exige certificado e o repassa em x-client-cert.
if [[ -n "${APPGW_MTLS_CA:-}" ]]; then
  [[ -f "$APPGW_MTLS_CA" ]] || die "APPGW_MTLS_CA nao encontrado: $APPGW_MTLS_CA"
  require openssl
  if [[ ! -f "$ROOT_DIR/certs/appgw-listener.pfx" || -z "${APPGW_PFX_PASSWORD:-}" ]]; then
    log "Certificado do listener HTTPS (autoassinado, certs/appgw-listener.pfx)"
    set_env APPGW_PFX_PASSWORD "$(openssl rand -hex 16)"
    (cd "$ROOT_DIR/certs" && openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
      -keyout appgw-listener.key -out appgw-listener.crt -subj "/CN=appgw.lab.bradesco" 2>/dev/null \
      && openssl pkcs12 -export -inkey appgw-listener.key -in appgw-listener.crt -out appgw-listener.pfx \
        -passout "pass:$APPGW_PFX_PASSWORD" -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1) \
      || die "falha ao gerar o PFX do listener"
  fi
  TF_VAR_mtls_client_ca_pem="$(cat "$APPGW_MTLS_CA")"
  TF_VAR_listener_pfx_b64="$(openssl base64 -A -in "$ROOT_DIR/certs/appgw-listener.pfx")"
  TF_VAR_listener_pfx_password="$APPGW_PFX_PASSWORD"
  export TF_VAR_mtls_client_ca_pem TF_VAR_listener_pfx_b64 TF_VAR_listener_pfx_password
fi

cd "$ROOT_DIR/terraform/app-gateway" || exit 1
terraform init -input=false -upgrade >/dev/null
log "Application Gateway (Standard_v2) -- leva ~10 min"
terraform apply -input=false -auto-approve
IP="$(terraform output -raw public_ip)"
set_env APPGW_IP "$IP"

log "Saude dos backends (probe /health)"
az network application-gateway show-backend-health -g "$AZ_RESOURCE_GROUP" -n "agw-${PREFIX}" \
  --query "backendAddressPools[].backendHttpSettingsCollection[].servers[].{host:address,saude:health,detalhe:healthProbeLog}" -o table || true

echo
echo "Entrada via Application Gateway: http://$IP"
[[ -n "${APPGW_MTLS_CA:-}" ]] && echo "Entrada com TLS mutuo:          https://$IP (certificado de cliente da CA $APPGW_MTLS_CA)"
echo "Teste: curl -i http://$IP/health"
echo "Smoke test pelo App Gateway: SMOKE_BASES=\"<cluster>=http://$IP\" scripts/08-smoke-tests.sh"
