# Plugins da POC: o que já está configurado e por quê

O banco vai traduzir as policies mais usuais do Axway (João Dutra). Ainda não
temos a lista; o que segue é o conjunto que cobre o que foi citado (validação de
JWK, cota comum entre clusters, observabilidade/logs) mais o que costuma aparecer
em policies de banco. Tudo em `deck/kong.yaml`, aplicado via decK (APIOps).

## Mapa policy típica do Axway → Kong

| Policy (Axway / necessidade) | Plugin Kong | Onde no deck | Observação |
|---|---|---|---|
| Validar JWT por JWKS ("validação de JWK") | `openid-connect` (auth_methods: bearer) | contas, pix, perf-auth, perf-completo | Valida assinatura localmente com cache do JWKS; sem introspection. `audience_required`, `scopes_required`. |
| Autorização por escopo | `openid-connect` `scopes_required` | pix (`pix.write`) | 403 se faltar escopo. |
| Identificar a aplicação cliente | `openid-connect` `consumer_claim: client_id` → Consumer | contas, pix | Permite cota e métricas por aplicação/parceiro. |
| Repassar identidade ao backend | `openid-connect` `upstream_headers_claims` | `x-client-id` | O backend mock ecoa no corpo. |
| Cota/quota compartilhada entre gateways | `rate-limiting-advanced` strategy `redis` | contas, pix, consumer `parceiro-x` | O ponto do Redis do Ivan. `sync_rate` 0 (exato) x 1 (assíncrono). |
| Spike arrest local | `rate-limiting` policy `local` | cotacoes, legado | Sem Redis, para comparação. |
| API key de parceiro legado | `key-auth` | legado | Comum em policies herdadas. |
| Validação de contrato/payload | `request-validator` (JSON Schema) | pix | Rejeita no gateway (400) antes do backend. Alternativa: `oas-validation` com o OpenAPI de `openapi/`. |
| Limite de tamanho | `request-size-limiting` | pix (16 KB) | |
| Mediação de headers | `request-transformer-advanced`, `response-transformer` | pix, perf-completo | Esconde `X-Backend-Pod`. |
| Correlação | `correlation-id` (global) | global | `X-Correlation-ID` ponta a ponta. |
| Métricas | `prometheus` (global) | global | `:8100/metrics`, lido pelo Dynatrace/OpenShift. |
| Tracing | `opentelemetry` (global, ligável) | global | W3C; `DECK_OTEL_ENABLED`. |
| Log de transação | `file-log` → stdout (global, ligável) | global | JSON por requisição, insumo para AIOps. |

Os modelos de segurança JWK e mTLS que o João Dutra enviou (16/11) estão em
[SEGURANCA-JWK-MTLS.md](SEGURANCA-JWK-MTLS.md): plugin customizado `bradesco-auth` +
`header-cert-auth` + `jwe-decrypt`, testados em `lab-seguranca/`.

Fora do deck por enquanto: IP allow-list (`ip-restriction`), assinatura/
reemissão de token (`jwt-signer`), cache de resposta (no cenário do banco seria o
`proxy-cache-advanced` com o Redis; o `proxy-cache` em memória é por pod e foi removido),
transformações de payload XML/SOAP, e qualquer
lógica que vire **plugin customizado** (Lua/Go/JS) — esse é o custo de migração
que o Anderson pediu para estimar.

## Rotas de performance

Mesma rota de backend (`/perf/echo`, resposta mínima sem latência), cadeias diferentes:

| Rota | Cadeia | Mede |
|---|---|---|
| `/perf/sem-plugins` | só globais | teto do gateway |
| `/perf/auth` | + OIDC/JWKS | custo da validação de JWT |
| `/perf/completo` | + rate-limiting-advanced (Redis) + transformer | custo da cota comum |
| `/perf/payload?kb=10` | OIDC + resposta de 10 KB | premissa de payload da planilha |

## Perguntas para a sessão com o João Dutra

1. Lista das 10-15 policies mais usadas, com o que cada uma faz (não precisa do código).
2. Quantas usam lógica própria (scripts Groovy/JS no Policy Studio) x filtros nativos.
3. IdP e formato dos tokens (issuer, JWKS público?, claims usados para autorização).
4. Como a cota é definida hoje (por app? por produto? janela?) e onde fica o contador.
5. Há assinatura de mensagem, criptografia de payload ou mTLS com parceiros?
