#!/usr/bin/env bash
# Simula o crivo de vulnerabilidade do JFrog (Xray) com Trivy, comparando
# variantes da imagem do Kong. Nao precisa de Azure, so Docker.
# Uso: 11-scan-images.sh [tag ...]   (padrao: rhel, distroless e ubuntu da versao atual + LTS)
source "$(dirname "$0")/lib.sh"
require docker
TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy:0.65.0}"

if [[ $# -gt 0 ]]; then
  TAGS=("$@")
else
  TAGS=(3.16.0.2-rhel 3.16.0.2-distroless 3.16.0.2-ubuntu 3.14-rhel)
fi

OUT="$ROOT_DIR/.scan"
mkdir -p "$OUT"
docker volume create trivy-cache >/dev/null

printf '\n%-28s %9s %6s %7s %5s  %s\n' "imagem kong/kong-gateway" CRITICAL HIGH MEDIUM LOW "base"
for t in "${TAGS[@]}"; do
  f="$OUT/kong-$t.json"
  docker run --rm -v trivy-cache:/root/.cache -v /var/run/docker.sock:/var/run/docker.sock \
    "$TRIVY_IMAGE" image --quiet --scanners vuln --format json "kong/kong-gateway:$t" > "$f" 2>"$f.err" \
    || { warn "falha no scan de $t (veja $f.err)"; continue; }
  cnt() { grep -o "\"Severity\": \"$1\"" "$f" | wc -l | tr -d ' '; }
  base="$(grep -m1 -o '"Target": "[^"]*"' "$f" | sed 's/.*(\(.*\))"/\1/')"
  printf '%-28s %9s %6s %7s %5s  %s\n' "$t" "$(cnt CRITICAL)" "$(cnt HIGH)" "$(cnt MEDIUM)" "$(cnt LOW)" "$base"
done
echo
echo "JSON completo em $OUT/. O Xray do banco pode divergir (base de CVEs e politica diferentes):"
echo "use isto para escolher a variante e fixar o patch ANTES de abrir o pedido no JFrog."
