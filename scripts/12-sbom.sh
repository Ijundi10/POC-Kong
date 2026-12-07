#!/usr/bin/env bash
# SBOM das imagens que o banco vai aprovar no JFrog (gateway + operator).
# A Kong nao publica SBOM nem VEX por release: a recomendacao (David, 16/11)
# e gerar o SBOM da imagem com Trivy/Syft, FIXADO PELO DIGEST que vai ser
# aprovado. Nao precisa de Azure, so Docker.
# Uso: 12-sbom.sh [arquivo.openvex.json]
#   Com um OpenVEX do banco, roda tambem o scan aplicando as avaliacoes dele.
source "$(dirname "$0")/lib.sh"
require docker
: "${KONG_IMAGE_TAG:=3.16.0.2-rhel}"
: "${KONG_OPERATOR_TAG:=2.3.4}"   # chart kong/kong-operator 1.4.3
TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy:0.65.0}"
VEX_FILE="${1:-}"

OUT="$ROOT_DIR/.sbom"
mkdir -p "$OUT"
docker volume create trivy-cache >/dev/null
SUMMARY="$OUT/digests.txt"
: > "$SUMMARY"

trivy() {
  docker run --rm -v trivy-cache:/root/.cache -v "$OUT:/out" "$TRIVY_IMAGE" "$@"
}

for img in "kong/kong-gateway:$KONG_IMAGE_TAG" "kong/kong-operator:$KONG_OPERATOR_TAG"; do
  log "$img"
  docker pull -q "$img" >/dev/null || { warn "falha no pull de $img"; continue; }
  ref="$(docker image inspect --format '{{index .RepoDigests 0}}' "$img")"
  [[ "$ref" == *@sha256:* ]] || { warn "sem digest para $img"; continue; }
  echo "$img  $ref" >> "$SUMMARY"
  name="$(echo "${img#kong/}" | tr ':' '-')"
  # Pelo digest (registry), nao pela tag: tag e mutavel, o digest e o que o JFrog aprova.
  trivy image --quiet --format cyclonedx --output "/out/$name.cdx.json" "$ref" \
    || { warn "falha no SBOM de $img"; continue; }
  echo "  SBOM: .sbom/$name.cdx.json"
  if [[ -n "$VEX_FILE" ]]; then
    cp "$VEX_FILE" "$OUT/bradesco.openvex.json"
    trivy image --quiet --scanners vuln --severity HIGH,CRITICAL \
      --vex /out/bradesco.openvex.json "$ref" | tee "$OUT/$name.vex-scan.txt"
  fi
done

echo
cat "$SUMMARY"
echo
echo "Entregar ao time de intake: .sbom/*.cdx.json + .sbom/digests.txt."
echo "Use o MESMO digest no pedido do JFrog e no deploy (KONG_IMAGE_TAG)."
