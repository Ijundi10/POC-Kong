# Modelos de segurança JWK e mTLS do Bradesco no Kong

Os dois modelos de segurança que o João Dutra listou como prioridade da POC (e-mail de
16/11/2026, itens 1.1 e 1.2), implementados e testados em 18/11/2026 em duas etapas:

1. **Laboratório local** (`lab-seguranca/run.sh`): Data Plane em Docker com a mesma imagem
   `3.16.0.2-distroless` aprovada pelo banco, conectado a um control plane do Konnect.
2. **ARO** (`lab-seguranca/aro.sh`): o desenho do banco de ponta a ponta. São eles:
   - Kong via Helm (chart `kong/kong` 3.4.1, instalador sem cluster-admin), com o plugin entregue por ConfigMap;
   - Route do OpenShift;
   - Application Gateway com TLS mútuo na frente.

## Desenho

```
parceiro ──TLS mútuo──► Application Gateway ──x-client-cert──► Route ──► router ──► Kong
          (certificado    (valida a CA, põe o PEM URL-encoded     (allowlist:     │
           de cliente)     no header, sobrescrevendo o do cliente) só o App GW)   │
                                                                                   │
       jwe-decrypt (1999)      abre o token JWE, se a API exigir                   │
       header-cert-auth (1009) valida o certificado na CA e acha o consumer (mTLS) │
       bradesco-auth (1004)    plugin customizado em Lua: o resto do modelo ◄──────┘
```

O `bradesco-auth` (`lab-seguranca/plugins/bradesco-auth`) é uma reescrita do plugin `jwt` nativo.
Ele reaproveita o parser do `jwt` (`kong.plugins.jwt.jwt_parser`) e implementa o que o banco
faz hoje no Axway. O restante fica com os plugins nativos do Kong.

| Item do Dutra | Onde fica |
|---|---|
| Bearer token do header Authorization | `bradesco-auth` |
| Chave pública **em JWK** guardada no gateway, buscada pelo **iss** | Entidades `key_sets`/`keys` do Kong: um key set por emissor e a chave pelo `kid` (rotação sem janela) |
| Assinatura, `exp`, `nbf`, `iat` (tolerância de relógio configurável) | `bradesco-auth` (lista fechada de algoritmos: bloqueia `alg=none` e a troca RS256 → HS256) |
| Escopos (`scp`) da API **e** do método/path | `bradesco-auth`: `scopes_required` por rota, string ou array JSON |
| Tag `x-brad-scopes` (padrão Axway) | Mantida no Swagger; a esteira converte (ver abaixo) |
| Organização da API × organização do token | `bradesco-auth`: `claims_required` (claim extra, ex.: `org`) |
| Certificado em `x-client-cert` | App Gateway coloca o certificado do TLS no header; `header-cert-auth` (nativo) valida na CA cadastrada |
| Thumbprint do certificado = `cnf.x5t#S256` (ou `x5t#256`) do token | `bradesco-auth` (`mtls_binding: strict`) |
| "PortalExternalClientStore": certificado → credencial do cliente | `header-cert-auth`: certificado → consumer (pelo CN); `custom_id` do consumer = clientId |
| Definir subject, clientId, tipoAutenticacao | Headers para o backend: `X-Authenticated-Subject`, `X-Client-Id`, `X-Tipo-Autenticacao`, `X-Authenticated-Scope`, `X-Token-Issuer` e os `X-Consumer-*` |
| Preservar body e headers originais | Nada é removido; teste confere o hash do body e os headers |
| Abertura de JWE | `jwe-decrypt` (nativo), com a chave privada num key set |

### `x-brad-scopes` na esteira

O conversor `lab-seguranca/conversor/x-brad-para-kong.yq` (yq) lê as tags `x-brad-*` do
Swagger e gera as extensões `x-kong-plugin-*` que o `deck file openapi2kong` entende. Quem
desenvolve a API continua escrevendo no padrão do Axway:

```yaml
x-brad-seguranca: mtls            # jwk | mtls
x-brad-scopes: [openapi.pagamentos]  # escopo da API
x-brad-organizacao: [bradesco-openapi]
paths:
  /pagamentos:
    post:
      x-brad-scopes: [pagamentos.write]   # somado ao da API nesta rota
```

Fluxo da esteira (`run.sh config`): `yq` (x-brad → x-kong) → `deck file openapi2kong` →
`deck gateway validate` → `deck gateway sync` no Konnect.

## Resultado (18/11/2026)

### Bateria funcional: 35 casos + header forjado

Mesmos casos no laboratório local e **dentro do ARO** (Job no namespace do Kong): **35/35 nos dois**.

| Grupo | Casos | Destaques |
|---|---|---|
| JWK | 19 | 2 emissores (RS256 e ES256) achados pelo `iss`; rotação de chave pelo `kid`; emissor, `kid` ou assinatura desconhecidos → 401; `alg=none` e ataque HS256 com a chave pública → 401; expirado → 401 (tolerância de 30 s respeitada); sem escopo da API ou do método → 403; organização errada → 403; `X-Client-Id` forjado pelo cliente é sobrescrito; body e headers chegam intactos |
| mTLS | 10 | token vinculado ao certificado → 200 com `X-Tipo-Autenticacao: mTLS` e clientId do consumer; token de outro certificado, sem `cnf` ou sem header → 401; certificado de outra CA, sem cadastro ou inválido → 401; token de outro cliente com o certificado certo → 403 |
| JWE | 6 | JWE (RSA-OAEP/A256GCM) com JWS dentro → 200; JWE para outra chave → 403; JWE válido com JWS forjado → 401 |

O plugin registra o motivo de cada rejeição no log do DP (`run.sh logs`). O cliente recebe
apenas uma mensagem curta e o header `WWW-Authenticate` padrão.

### Ponta a ponta no ARO (App Gateway → Route → Kong)

ARO 4.21, Kong `3.16.0.2-distroless` via Helm (instalador com papel `admin` só no namespace),
plugin por ConfigMap, Application Gateway Standard_v2 com listener HTTPS + SSL profile (CA dos
parceiros) + rewrite `x-client-cert = {var_client_certificate}`.

| Caso | Resultado |
|---|---|
| Parceiro com certificado no TLS + token vinculado | **200**, backend recebe `X-Tipo-Autenticacao: mTLS` e o clientId |
| Sem certificado / certificado de outra CA | **400 no App Gateway** (não chega ao Kong) |
| Certificado do parceiro 001 + `x-client-cert` forjado com o do 002 | **401**: o rewrite do App Gateway sobrescreve o header do cliente |
| Certificado da CA certa, parceiro sem cadastro | 401 |
| Token de outro certificado | 401 |
| API JWK pelo mesmo listener | 200 (certificado ignorado) |
| Route chamada direto, sem App Gateway, com header forjado | **200 sem proteção** → **conexão recusada** com allowlist do IP do App Gateway na Route |
| Pod de outro namespace com header forjado direto no Service | **200 sem proteção** → **bloqueado** com NetworkPolicy |
| Header forjado pelo LoadBalancer do Service | 403 (o IP do nó não está em `trusted_ips`) |
| `helm upgrade` sem o plugin, sob tráfego | Pod novo fica `Running` mas nunca `Ready`; rollout trava; **816/816 requisições atendidas** pelos pods antigos; `helm rollback` normaliza |

## O que o laboratório antecipou

| # | Achado | Impacto para o banco | O que fazer |
|---|---|---|---|
| 1 | **O App Gateway entrega o certificado como PEM URL-encoded** (`-----BEGIN%20CERTIFICATE-----%0A...`) | Com `base64_encoded` no `header-cert-auth`, todo mTLS falha com 500 | `certificate_header_format: url_encoded` no `header-cert-auth` e no `bradesco-auth` (padrão do conversor) |
| 2 | **Route exposta = certificado forjável.** O `header-cert-auth` confia no header vindo do router; quem chamar a Route direto, sem App Gateway, consegue forjar `x-client-cert` | Contorna todo o modelo mTLS | Allowlist na Route (`haproxy.router.openshift.io/ip_whitelist` com o IP de saída do App Gateway) ou ingress privado só alcançável pelo App Gateway |
| 3 | **`trusted_ips` precisa cobrir o router**, que roda na rede de pods: na prática a rede do cluster inteira, então qualquer pod do cluster pode forjar o header | Mesmo efeito do item 2, de dentro do cluster | NetworkPolicy no namespace do Kong: entrada só do router, do host network (probes) e do próprio namespace (`lab-seguranca/openshift/networkpolicy.yaml`, cabe no papel `admin`) |
| 4 | **Um DP sem o código do plugin customizado rejeita a config inteira**, não só as rotas que usam o plugin | No ARO, com o chart: o pod novo nunca fica Ready e o rollout trava sem derrubar o tráfego (readiness `/status/ready`). Fora do Kubernetes, ou num pod que suba sozinho, ele responde 404 em tudo | Plugin e versão iguais nos 2 AROs **antes** do `deck sync` que o referencia; publicar o plugin numa etapa separada da esteira de APIs; alerta para pod Kong não Ready |
| 5 | **O schema do `header-cert-auth` no Konnect grava `ssl_verify=false`**, e o DP 3.16 vem com `tls_certificate_verify=on`: a config inteira é rejeitada | Mesmo efeito do item 4, causado por um valor padrão | Declarar `ssl_verify: true` (já no conversor). Depois de cada sync, conferir o log `unable to update running config` |
| 6 | **O nome do key set no Konnect só aceita `[0-9a-zA-Z.-_~]`**; um `iss` em formato de URL não serve como nome | Define a convenção de cadastro das chaves | Regra adotada: `iss` sem `https://` e com `/` e `:` trocados por `~` (`https://sso.bradesco/oauth2` → `sso.bradesco~oauth2`) |
| 7 | **`jwe-decrypt` 3.16.0.2 não aceita `RSA-OAEP-256`** (responde 500); aceita `RSA-OAEP` | Depende do algoritmo que o banco usa hoje no JWE | Perguntar o `alg`/`enc` usados. Se for `RSA-OAEP-256`, confirmar com a Kong a versão que suporta |
| 8 | Certificado inválido no header com `base64_encoded` → `header-cert-auth` responde **500**; com `url_encoded` responde 401 | Com o formato do App Gateway o comportamento é o correto | Nenhuma ação além do item 1 |
| 9 | `kong.client.authenticate()` não cria os headers `X-Consumer-*` | Plugin customizado precisa repetir o contrato dos nativos | Já no `bradesco-auth` |
| 10 | O chart não reinicia os pods quando o ConfigMap do plugin muda (não há checksum do ConfigMap no pod) | Código novo do plugin só vale depois de reiniciar os pods | Na esteira de plugins: `oc rollout restart deploy/<kong>` ou uma anotação com o hash do código em `podAnnotations` |

## Plugin customizado: como entra no ambiente do banco

- **Código no DP**: ConfigMap com `handler.lua` e `schema.lua`, montado pelo chart:

  ```yaml
  plugins:
    configMaps:
      - pluginName: bradesco-auth
        name: kong-plugin-bradesco-auth
  ```

  O chart monta em `/opt/kong/plugins/bradesco-auth` e põe o plugin em `KONG_PLUGINS`. A
  imagem continua a mesma aprovada no ACS, sem rebuild nem novo crivo. Validado no ARO com o
  instalador restrito ao namespace.
- **Schema no Konnect**: o `schema.lua` vai para o control plane (`/core-entities/plugin-schemas`,
  `tools/lab.mjs upload-schema`). Sem ele, o decK rejeita a config que usa o plugin.
- **Streaming de plugin (3.15+)**: o Konnect distribui o código sem ConfigMap, mas roda em
  sandbox, aceita só `handler.lua` + `schema.lua` e não permite `require` de outros módulos. O
  `bradesco-auth` usa o parser do `jwt` e o OpenSSL do Kong, então **não roda em streaming**.
- **Linguagem**: Lua é o único caminho que não mexe na imagem. Go, Python e JavaScript exigem
  runtime ou binário dentro da imagem (a distroless não tem Python nem Node) e, portanto, uma
  imagem própria com novo crivo no ACS.
- **Troubleshooting na distroless**: sem `ls`/`sh`; para conferir o plugin montado, o `luajit`
  da própria imagem (`oc exec <pod> -c proxy -- /usr/local/openresty/luajit/bin/luajit -e ...`).

### E o JAR externo (item 3 do Dutra)?

O Kong não executa Java. Os caminhos possíveis:

1. **Reescrever em Lua** a lógica do JAR, como o `bradesco-auth` fez com a validação do token.
   Roda dentro do gateway, sem salto de rede.
2. **Expor o JAR como serviço** (pod ao lado) e chamá-lo pelo plugin `request-callout` (3.10+).
   Mantém o código Java, mas soma uma ida à rede por requisição; a latência precisa ser medida.

Para validação de JWT, o caminho 1 cobre o caso: o `bradesco-auth` tem cerca de 370 linhas de
Lua, metade delas comentários e mensagens de erro.

## Como rodar

```bash
./scripts/02-konnect-up.sh            # CP no Konnect (se ainda nao existir)
lab-seguranca/run.sh up               # PKI, chaves, schema, esteira (yq + decK), DP local
lab-seguranca/run.sh test             # 35 casos + header forjado
lab-seguranca/run.sh down             # remove os containers

# ARO (depois de 01-azure-up e run.sh config)
lab-seguranca/aro.sh prep             # imagem do node no ACR, ConfigMaps, backend de eco
lab-seguranca/aro.sh deploy           # Kong via Helm com o plugin
lab-seguranca/aro.sh test             # 35 casos dentro do cluster
lab-seguranca/aro.sh netpol on        # NetworkPolicy do proxy
lab-seguranca/aro.sh spoof ERR        # header forjado de outro namespace (200 sem netpol)
lab-seguranca/aro.sh appgw 200        # App Gateway com TLS mutuo + testes (~15 min na 1a vez)
lab-seguranca/aro.sh allowlist on     # Route so aceita o App Gateway
APPGW_SKIP_TF=1 lab-seguranca/aro.sh appgw ERR
lab-seguranca/aro.sh sem-plugin       # upgrade sem o plugin, sob trafego, e rollback
```

Chaves, certificados e configs geradas ficam em `lab-seguranca/.lab/` (fora do git). A chave
privada do JWE vai em texto no key set apenas no laboratório; no banco ela seria uma referência
de vault (o campo `jwk` aceita `{vault://...}`, ex.: Azure Key Vault).

## Fora deste laboratório

- **Custo do plugin sob carga**: medir no ARO com o JMeter (`/perf/*`), comparando com o `jwt` nativo.
- **Migração de credenciais e certificados** (item 2 do Dutra): consumers, `custom_id` e CA certificates
  podem ser criados em lote por decK ou pela API do Konnect; falta testar volume.
- **2 clusters atrás do mesmo App Gateway**: a pre-POC tem 1 ARO; o ConfigMap do plugin e a allowlist
  precisam estar nos dois.
