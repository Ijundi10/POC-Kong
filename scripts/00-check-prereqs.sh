#!/usr/bin/env bash
# Confere CLIs, login na Azure e quotas minimas antes de gastar 40 min de ARO.
source "$(dirname "$0")/lib.sh"
load_env

log "CLIs"
require az terraform oc helm deck openssl curl awk sed
for c in az terraform oc helm deck; do printf '  %-10s ' "$c"; "$c" version 2>/dev/null | head -1 || true; done
command -v docker >/dev/null && echo "  docker     (opcional: scan de imagens com Trivy)" || warn "docker ausente: scripts/11-scan-images.sh nao vai rodar"

log "Azure"
az account set --subscription "$AZ_SUBSCRIPTION_ID"
az account show --query '{assinatura:name, id:id, usuario:user.name}' -o table

log "Resource providers exigidos pelo ARO"
for p in Microsoft.RedHatOpenShift Microsoft.Compute Microsoft.Storage Microsoft.Authorization Microsoft.Network Microsoft.Cache Microsoft.ContainerRegistry; do
  state="$(az provider show -n "$p" --query registrationState -o tsv 2>/dev/null || echo NotRegistered)"
  printf '  %-30s %s\n' "$p" "$state"
  [[ "$state" == "Registered" ]] || { echo "    registrando..."; az provider register -n "$p" >/dev/null; }
done

log "Quota de vCPU em $AZ_LOCATION (perfil funcional: 56 DSv5 = 3x8 masters + 3x8 workers + 8 do bootstrap da instalacao; perfil de carga: 2 AROs com workers D16 = 160)"
az vm list-usage --location "$AZ_LOCATION" \
  --query "[?contains(name.value,'standardDSv5Family') || name.value=='cores'].{familia:name.localizedValue, uso:currentValue, limite:limit}" -o table

log "Versoes do ARO disponiveis em $AZ_LOCATION"
az aro get-versions --location "$AZ_LOCATION" -o tsv | sort -V | tail -3

[[ -f "${ARO_PULL_SECRET_FILE:-}" ]] || warn "pull secret da Red Hat nao encontrado em ${ARO_PULL_SECRET_FILE:-<vazio>}: sem ele, use KONG_OPERATOR_INSTALL=helm"
echo
echo "OK. Proximo passo: scripts/01-azure-up.sh"
