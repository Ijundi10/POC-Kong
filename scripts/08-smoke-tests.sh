#!/usr/bin/env bash
# Valida, em cada cluster, o caminho completo que o banco quer ver:
# JWT/JWKS, escopo, contrato, cache, API key e -- o ponto central do Redis --
# a COTA COMPARTILHADA entre os dois AROs.
source "$(dirname "$0")/lib.sh"
load_env
require curl
: "${PARCEIRO_LEGADO_APIKEY:?}"

PASS=0; FAIL=0
check() { # check <descricao> <esperado> <obtido>
  if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  \033[32mOK\033[0m   %-55s %s\n' "$1" "$3"
  else FAIL=$((FAIL+1)); printf '  \033[31mFALHA\033[0m %-55s esperado=%s obtido=%s\n' "$1" "$2" "$3"; fi
}
code() { curl -sk -o "$DEVNULL" -w '%{http_code}' "$@"; }

BASES=()
if [[ -n "${SMOKE_BASES:-}" ]]; then
  # Outra entrada (Route, App Gateway): SMOKE_BASES="aro-a=http://<ip-appgw>" ou "aro-a=https://<host-route>"
  read -r -a BASES <<< "$SMOKE_BASES"
else
  for c in $(cluster_list); do
    v="KONG_PROXY_IP_$(cluster_var "$c")"
    ip="${!v:-}"
    [[ -n "$ip" ]] || { warn "sem $v no .env (rode 06-deploy-dataplane.sh $c)"; continue; }
    BASES+=("$c=https://$ip")
  done
fi
[[ ${#BASES[@]} -gt 0 ]] || die "nenhum cluster com DP publicado"

for entry in "${BASES[@]}"; do
  c="${entry%%=*}"; B="${entry#*=}"
  log "Cluster $c ($B)"
  check "/health responde pelo backend do proprio cluster" "$c" \
    "$(curl -sk -D - -o "$DEVNULL" "$B/health" | tr -d '\r' | sed -n 's/^[Xx]-[Bb]ackend-[Cc]luster: //p')"

  TOKEN="$(get_token "$B")"
  [[ -n "$TOKEN" ]] && check "token client_credentials via /oauth/token" ok ok || check "token client_credentials via /oauth/token" ok vazio
  TOKEN_PX="$(get_token "$B" parceiro-x parceiro-x-secret)"

  check "contas sem token -> 401"                 401 "$(code "$B/contas/123/saldo")"
  check "contas token adulterado -> 401"          401 "$(code -H "Authorization: Bearer ${TOKEN}x" "$B/contas/123/saldo")"
  check "contas com token (JWKS) -> 200"          200 "$(code -H "Authorization: Bearer $TOKEN" "$B/contas/123/saldo")"
  check "client_id do token chega no backend"     1 \
    "$(curl -sk -H "Authorization: Bearer $TOKEN" "$B/contas/123/saldo" | grep -c '"client_id":"app-mobile"')"
  check "correlation-id devolvido ao cliente"     1 \
    "$(curl -sk -D - -o "$DEVNULL" -H "Authorization: Bearer $TOKEN" "$B/contas/1/saldo" | grep -ci '^x-correlation-id:')"
  check "pix valido -> 201"                       201 "$(code -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d '{"valor":10.5,"chave_destino":"x@y.com"}' "$B/pix/pagamentos")"
  check "pix fora do contrato -> 400 (no Kong)"   400 "$(code -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d '{"valor":"dez","campo_extra":1}' "$B/pix/pagamentos")"
  check "pix sem escopo pix.write -> 403"         403 "$(code -X POST -H "Authorization: Bearer $TOKEN_PX" -H 'Content-Type: application/json' \
    -d '{"valor":1,"chave_destino":"a"}' "$B/pix/pagamentos")"
  check "legado com API key -> 200"               200 "$(code -H "apikey: $PARCEIRO_LEGADO_APIKEY" "$B/legado/contas/9/saldo")"
  check "legado sem API key -> 401"               401 "$(code "$B/legado/contas/9/saldo")"
done

log "Cota compartilhada (parceiro-x = 30 req/min, contador no Redis, sync_rate=0)"
echo "  Alternando chamadas entre os clusters; o 429 deve aparecer na ~31a chamada SOMADA, nao por cluster."
FIRST_B="${BASES[0]#*=}"
TOKEN_PX="$(get_token "$FIRST_B" parceiro-x parceiro-x-secret)"
ok=0; limited=0; first429=""
for i in $(seq 1 40); do
  entry="${BASES[$(( i % ${#BASES[@]} ))]}"
  r="$(code -H "Authorization: Bearer $TOKEN_PX" "${entry#*=}/contas/1/saldo")"
  if [[ "$r" == 200 ]]; then ok=$((ok+1)); elif [[ "$r" == 429 ]]; then limited=$((limited+1)); [[ -z "$first429" ]] && first429="$i (${entry%%=*})"; fi
done
echo "  200=$ok 429=$limited primeiro 429 na chamada $first429"
check "cota global respeitada (<=30 OK em 40)" 1 "$([[ $ok -le 30 && $limited -ge 10 ]] && echo 1 || echo 0)"
echo "  (se rodar de novo em menos de 1 min, tudo vira 429 -- janela deslizante de 60 s)"

echo
echo "Resultado: $PASS OK, $FAIL falha(s)"
[[ $FAIL -eq 0 ]]
