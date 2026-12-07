#!/usr/bin/env bash
# Traffic Manager na frente dos AROs (ativo-ativo). Usa os IPs gravados
# por 06-deploy-dataplane.sh. Uso: 10-global-lb.sh [Weighted|Priority]
# No perfil funcional (1 cluster) o TM tem um endpoint so: valida DNS e o
# health probe, nao o failover entre clusters.
source "$(dirname "$0")/lib.sh"
load_env
require terraform
ROUTING="${1:-Weighted}"

MAP="{"; sep=""
for c in $(cluster_list); do
  v="KONG_PROXY_IP_$(cluster_var "$c")"
  [[ -n "${!v:-}" ]] || die "sem $v -- rode 06-deploy-dataplane.sh $c"
  MAP="${MAP}${sep}\"$c\":\"${!v}\""; sep=","
done
MAP="${MAP}}"

export TF_VAR_subscription_id="$AZ_SUBSCRIPTION_ID" TF_VAR_resource_group="$AZ_RESOURCE_GROUP" \
  TF_VAR_prefix="$PREFIX" TF_VAR_endpoints="$MAP" TF_VAR_routing_method="$ROUTING"
cd "$ROOT_DIR/terraform/global-lb" || exit 1
terraform init -input=false -upgrade >/dev/null
terraform apply -input=false -auto-approve
FQDN="$(terraform output -raw fqdn)"
set_env GLOBAL_FQDN "$FQDN"
echo
echo "Endpoint global: https://$FQDN  (TTL 10 s, probe em /health)"
echo "Teste de failover: oc -n bradesco-poc-kong scale dataplane/kong-dp --replicas=0 num cluster e observe o TM tirar o endpoint."
