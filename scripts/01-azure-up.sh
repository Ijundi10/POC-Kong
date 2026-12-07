#!/usr/bin/env bash
# Provisiona a infraestrutura Azure: hub-spoke, AROs multi-zona (padrao: 1,
# perfil funcional; 2 no perfil de carga, ver terraform.tfvars.example), ACR
# (papel do JFrog) e Azure Managed Redis com private endpoint. Os AROs sobem
# em paralelo (~40-50 min). Grava os outputs relevantes no .env.
#
# ARO_IDENTITY=managed (padrao): o Terraform cria rede/Redis/ACR e o ARO sai
# do `az aro create --enable-managed-identity` (sem app registration no
# Entra ID e sem secret). ARO_IDENTITY=service_principal: tudo no Terraform.
source "$(dirname "$0")/lib.sh"
load_env
require az terraform
: "${ARO_IDENTITY:=managed}"

az account set --subscription "$AZ_SUBSCRIPTION_ID"

if [[ -z "${ARO_VERSION:-}" ]]; then
  ARO_VERSION="$(az aro get-versions --location "$AZ_LOCATION" -o tsv | sort -V | tail -1)"
  [[ -n "$ARO_VERSION" ]] || die "nao consegui listar versoes do ARO em $AZ_LOCATION"
  set_env ARO_VERSION "$ARO_VERSION"
fi

PULL_SECRET=""
if [[ -n "${ARO_PULL_SECRET_FILE:-}" && -f "$ROOT_DIR/${ARO_PULL_SECRET_FILE#./}" ]]; then
  PULL_SECRET="$ROOT_DIR/${ARO_PULL_SECRET_FILE#./}"
else
  warn "sem pull secret da Red Hat: OperatorHub certificado indisponivel (use KONG_OPERATOR_INSTALL=helm)"
fi

export TF_VAR_subscription_id="$AZ_SUBSCRIPTION_ID"
export TF_VAR_location="$AZ_LOCATION"
export TF_VAR_prefix="$PREFIX"
export TF_VAR_aro_version="$ARO_VERSION"
export TF_VAR_aro_identity="$ARO_IDENTITY"
export TF_VAR_aro_sp_client_id="${ARO_SP_CLIENT_ID:-}" TF_VAR_aro_sp_client_secret="${ARO_SP_CLIENT_SECRET:-}"
if [[ -n "$PULL_SECRET" ]]; then
  TF_VAR_aro_pull_secret="$(tr -d '\n' < "$PULL_SECRET")"
  export TF_VAR_aro_pull_secret
fi

log "Terraform (terraform/azure) -- ARO $ARO_VERSION em $AZ_LOCATION, identidade: $ARO_IDENTITY"
cd "$ROOT_DIR/terraform/azure" || exit 1
terraform init -input=false -upgrade >/dev/null
terraform apply -input=false -auto-approve

log "Gravando outputs no .env"
RG="$(terraform output -raw resource_group)"
set_env AZ_RESOURCE_GROUP "$RG"
set_env CLUSTERS "$(terraform output -raw cluster_names)"
set_env ACR_LOGIN_SERVER "$(terraform output -raw acr_login_server)"
set_env ACR_USERNAME "$(terraform output -raw acr_admin_username)"
set_env ACR_PASSWORD "$(terraform output -raw acr_admin_password)"
set_env REDIS_HOST "$(terraform output -raw redis_host)"
set_env REDIS_PORT "$(terraform output -raw redis_port)"
set_env REDIS_PASSWORD "$(terraform output -raw redis_password)"

if [[ "$ARO_IDENTITY" == "managed" ]]; then
  SPECS="$(terraform output -raw aro_cli_specs)"
  CREATED=""
  while IFS='|' read -r key name msub wsub wvm wcount mvm vis domain; do
    [[ -n "$key" ]] || continue
    if az aro show -g "$RG" -n "$name" -o none 2>/dev/null; then
      echo "ARO $name ja existe ($(az aro show -g "$RG" -n "$name" --query provisioningState -o tsv))"
      continue
    fi
    log "az aro create $name (managed identity, workers ${wcount}x $wvm) -- ~40 min"
    args=(-g "$RG" -n "$name" --master-subnet "$msub" --worker-subnet "$wsub"
      --version "$ARO_VERSION" --enable-managed-identity --domain "$domain"
      --master-vm-size "$mvm" --worker-vm-size "$wvm" --worker-count "$wcount"
      --apiserver-visibility "$vis" --ingress-visibility "$vis" --tags projeto=kong-pre-poc --no-wait)
    [[ -n "$PULL_SECRET" ]] && args+=(--pull-secret "@$PULL_SECRET")
    az aro create "${args[@]}"
    CREATED="$CREATED $name"
  done <<< "$SPECS"
  for name in $CREATED; do
    log "Aguardando $name"
    az aro wait -g "$RG" -n "$name" --created --interval 60 --timeout 7200 \
      || die "$name nao ficou pronto: az aro show -g $RG -n $name --query provisioningState"
  done
  for key in $(terraform output -raw cluster_names); do
    az aro show -g "$RG" -n "${PREFIX}-${key}" \
      --query '{nome:name, estado:provisioningState, console:consoleProfile.url, api:apiserverProfile.url}' -o table
  done
else
  terraform output clusters
fi
echo
echo "Proximo passo: scripts/02-konnect-up.sh"
