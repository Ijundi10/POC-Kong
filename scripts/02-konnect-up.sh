#!/usr/bin/env bash
# Cria o Control Plane no Konnect, registra o certificado do Data Plane (o
# mesmo para os 2 AROs) e a system account do Kong Operator.
source "$(dirname "$0")/lib.sh"
load_env
require terraform openssl
: "${KONNECT_PAT:?defina KONNECT_PAT no .env}"

CERTS="$ROOT_DIR/certs"
mkdir -p "$CERTS"
if [[ ! -f "$CERTS/dp-cluster.crt" ]]; then
  log "Gerando certificado do Data Plane (certs/dp-cluster.*)"
  # Caminhos relativos: no Git Bash (MSYS_NO_PATHCONV=1, ver lib.sh) o openssl
  # nativo do Windows nao entende /c/...; relativo funciona em todo SO.
  (cd "$CERTS" && openssl req -new -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 \
    -keyout dp-cluster.key -out dp-cluster.crt -days 730 -subj "/CN=kong_clustering") \
    || die "falha ao gerar o certificado do Data Plane"
fi

export TF_VAR_konnect_pat="$KONNECT_PAT"
export TF_VAR_konnect_region="$KONNECT_REGION"
export TF_VAR_control_plane_name="${KONNECT_CONTROL_PLANE_NAME:-bradesco-pre-poc}"

log "Terraform (terraform/konnect)"
cd "$ROOT_DIR/terraform/konnect" || exit 1
terraform init -input=false -upgrade >/dev/null
terraform apply -input=false -auto-approve

CP_HOST="$(strip_host "$(terraform output -raw control_plane_endpoint)")"
TP_HOST="$(strip_host "$(terraform output -raw telemetry_endpoint)")"
set_env KONNECT_CP_ID "$(terraform output -raw control_plane_id)"
set_env KONNECT_OPERATOR_TOKEN "$(terraform output -raw operator_token)"
set_env KONG_CLUSTER_CONTROL_PLANE "${CP_HOST}:443"
set_env KONG_CLUSTER_SERVER_NAME "$CP_HOST"
set_env KONG_CLUSTER_TELEMETRY_ENDPOINT "${TP_HOST}:443"
set_env KONG_CLUSTER_TELEMETRY_SERVER_NAME "$TP_HOST"

echo
echo "Egress que o firewall/proxy do banco precisa liberar a partir dos DPs (TCP 443):"
echo "  $CP_HOST"
echo "  $TP_HOST"
echo "Proximo passo: scripts/03-mirror-images.sh"
