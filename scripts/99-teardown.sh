#!/usr/bin/env bash
# Destroi TUDO (Traffic Manager, AROs, Redis, ACR, CP no Konnect).
# ARO custa caro parado: rode ao fim de cada bateria de testes.
# Uso: 99-teardown.sh --sim
source "$(dirname "$0")/lib.sh"
[[ "${1:-}" == "--sim" ]] || die "isto apaga o ambiente inteiro. Confirme com: $0 --sim"
load_env
require terraform

if [[ -f "$ROOT_DIR/terraform/global-lb/terraform.tfstate" ]]; then
  log "Traffic Manager"
  ( cd "$ROOT_DIR/terraform/global-lb" || exit 1
    TF_VAR_subscription_id="$AZ_SUBSCRIPTION_ID" TF_VAR_resource_group="$AZ_RESOURCE_GROUP" TF_VAR_endpoints='{}' \
      terraform destroy -input=false -auto-approve )
fi

if [[ -f "$ROOT_DIR/terraform/app-gateway/terraform.tfstate" ]]; then
  log "Application Gateway"
  ( cd "$ROOT_DIR/terraform/app-gateway" || exit 1
    TF_VAR_subscription_id="$AZ_SUBSCRIPTION_ID" TF_VAR_resource_group="$AZ_RESOURCE_GROUP" \
      TF_VAR_prefix="$PREFIX" TF_VAR_vnet_name="vnet-${PREFIX}-hub" TF_VAR_backends='{}' \
      terraform destroy -input=false -auto-approve )
fi

log "Konnect (control plane, cert, system account)"
( cd "$ROOT_DIR/terraform/konnect" || exit 1
  TF_VAR_konnect_pat="$KONNECT_PAT" TF_VAR_konnect_region="$KONNECT_REGION" terraform destroy -input=false -auto-approve )

# ARO_IDENTITY=managed: o ARO foi criado pelo az aro create, fora do state do
# Terraform. Apagar antes, senao o destroy trava nas subnets em uso. As
# managed identities ficam no resource group e saem junto com ele.
if [[ "${ARO_IDENTITY:-managed}" == "managed" && -n "${AZ_RESOURCE_GROUP:-}" ]]; then
  require az
  for c in ${CLUSTERS:-}; do
    if az aro show -g "$AZ_RESOURCE_GROUP" -n "${PREFIX}-${c}" -o none 2>/dev/null; then
      log "az aro delete ${PREFIX}-${c} -- leva ~30 min"
      az aro delete -g "$AZ_RESOURCE_GROUP" -n "${PREFIX}-${c}" --yes
    fi
  done
fi

log "Azure (AROs, Redis, ACR, redes) -- leva ~30 min"
( cd "$ROOT_DIR/terraform/azure" || exit 1
  TF_VAR_subscription_id="$AZ_SUBSCRIPTION_ID" TF_VAR_aro_version="${ARO_VERSION:-x}" \
    TF_VAR_aro_identity="${ARO_IDENTITY:-managed}" terraform destroy -input=false -auto-approve )

rm -rf "$ROOT_DIR/.kube"
for k in KONNECT_CP_ID KONNECT_OPERATOR_TOKEN CLUSTERS GLOBAL_FQDN; do set_env "$k" ""; done
echo "Ambiente destruido. Certificados em certs/ foram mantidos."
