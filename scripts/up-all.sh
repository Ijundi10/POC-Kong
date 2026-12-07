#!/usr/bin/env bash
# Sobe o ambiente inteiro na ordem certa (idempotente: pode rodar de novo).
# Tempo tipico: ~60 min (dominado pela criacao dos AROs).
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
"$D/00-check-prereqs.sh"
"$D/01-azure-up.sh"
"$D/02-konnect-up.sh"
"$D/03-mirror-images.sh"
source "$D/lib.sh"
for c in $(cluster_list); do
  "$D/04-install-operator.sh" "$c"
  "$D/05-deploy-backend.sh" "$c"
  "$D/06-deploy-dataplane.sh" "$c"
done
"$D/07-deck-sync.sh" sync
"$D/08-smoke-tests.sh"
"$D/10-global-lb.sh"
echo
echo "Ambiente pronto. Testes de carga: scripts/09-load-test.sh <cluster> <cenario>"
