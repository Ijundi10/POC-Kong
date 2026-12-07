# Kong — pre-POC Bradesco (ARO + Konnect)

Ambiente **interno da Vertigo** que reproduz a arquitetura da POC do Kong no
Bradesco, para chegarmos às sessões de instalação e teste já conhecendo os
problemas. O banco conduz a POC no ambiente dele; nós apoiamos de forma
consultiva.

```
                       Traffic Manager (DNS, ativo-ativo)          Konnect (SaaS)
                        │                       │                  Control Plane "bradesco-pre-poc"
          ┌─────────────▼─────────┐  ┌──────────▼────────────┐      ▲  config (decK) / telemetria
          │ ARO aro-a (3 zonas)   │  │ ARO aro-b (3 zonas)   │      │  WSS 443, saída
          │  Azure LB → kong-dp   │  │  Azure LB → kong-dp   │──────┘
          │   (Kong Operator,     │  │   (mesmo CP, mesma    │
          │    HPA 3-9 x 4 vCPU)  │  │    config)            │
          │  mock-backend, mock-idp│  │  mock-backend, mock-idp│
          │  JMeter (Job), OTel    │  │  JMeter (Job), OTel    │
          └──────────┬────────────┘  └───────────┬───────────┘
                     │   peering                 │
                     └──────────► hub ◄──────────┘
                     Azure Managed Redis (private endpoint) = cota comum
                     ACR = papel do JFrog (nenhuma imagem vem da internet)
```

| Peça | Onde | Papel no banco |
|---|---|---|
| 2 AROs multi-zona, hub-spoke | `terraform/azure` | "Dois AROs em HA, multi-zona, ativo-ativo" |
| Control Plane + cert do DP + system account | `terraform/konnect` | Konnect com DPs dentro de casa |
| Kong Operator + DataPlane | `openshift/operator`, `openshift/kong` | "Ver como o operator pode ser criado" |
| Config do gateway (APIOps) | `deck/kong.yaml` | Deploy via CI/CD sem intervenção manual |
| Backend de teste + IdP JWKS | `services/`, `openshift/backend` | "API de teste com backend simplificado" |
| JMeter | `jmeter/`, `openshift/loadtest` | "JMeter metralhando o gateway" |
| Redis compartilhado | `terraform/azure/shared.tf` | Redis do Tech Service (cota centralizada) |
| ACR + scan de CVE | `scripts/03`, `scripts/11` | JFrog + varredura de vulnerabilidade |
| Observabilidade | `openshift/observability` | Dynatrace/OneAgent, logs para AIOps |
| Traffic Manager | `terraform/global-lb` | Dois datacenters ativo-ativo |

O diagrama mostra a arquitetura do banco (perfil de carga). **O padrão do
repositório é o perfil funcional, com 1 ARO**, para controlar custo:

| Perfil | Clusters | Workers | Kong por cluster | Quota DSv5 | Custo aprox.* | Para quê |
|---|---|---|---|---|---|---|
| **Funcional** (padrão) | `aro-a` | 3 × D8s_v5 | 2-4 pods × 2 vCPU | 56 vCPU (48 após instalar) | ~US$ 6/h | Operator, CRs, plugins, Redis, smoke tests |
| Carga / ativo-ativo | `aro-a` + `aro-b` | 3 × D16s_v5 | 3-9 pods × 4 vCPU | 160 vCPU (144 após instalar) | ~US$ 18/h | JMeter, failover, cota comum entre clusters |

\* Preços públicos da Azure em brazilsouth, pay-as-you-go, sem impostos: VMs + licença do
ARO (só nos workers) + discos + rede, mais Redis B1, ACR e Traffic Manager.
**O ARO não pode ser desligado: cobra cheio enquanto existir.** Suba, valide e rode
`./scripts/99-teardown.sh --sim` ao fim de cada dia.

Para o perfil de carga: copie `terraform/azure/terraform.tfvars.example` para
`terraform.tfvars`, descomente o bloco `clusters` e volte o Kong no `.env`
(valores no próprio `.env.example`).

## Pré-requisitos

- `az` ≥ 2.90 (logado como Owner, ou Contributor + User Access Administrator, na subscription), `terraform` ≥ 1.6,
  `oc`, `helm`, `deck` ≥ 1.40, `openssl`, `curl`. Docker só para `scripts/11-scan-images.sh` e `scripts/12-sbom.sh`.
- Quota de **56 vCPU DSv5** na região (perfil funcional) ou **160** (perfil de carga). O cluster pronto usa 48/144, mas a instalação do ARO cria uma VM de bootstrap D8s_v5 (+8 vCPU por cluster) que só é removida no fim. `scripts/00-check-prereqs.sh` confere.
- Identidade do ARO: **managed identity** por padrão (`ARO_IDENTITY=managed`), sem app registration no Entra ID e sem secret; o ARO sai do `az aro create --enable-managed-identity` dentro do `01-azure-up.sh`. `ARO_IDENTITY=service_principal` cria tudo pelo Terraform, mas exige permissão de criar app registration (ou uma SP criada por administrador em `ARO_SP_CLIENT_ID`/`ARO_SP_CLIENT_SECRET`). Em tenant corporativo (Vertigo, banco) usuário comum não cria app registration.
- PAT do Konnect da org `BradescoPOCVertigo` (trial; a Kong converte em org de POC com todos os recursos a partir do Org ID).
- Opcional: pull secret da Red Hat (para instalar o operator pelo OperatorHub).

## Subir

```bash
cp .env.example .env      # preencher KONNECT_PAT, AZ_SUBSCRIPTION_ID
./scripts/up-all.sh       # ~60 min (criação dos AROs)
```

Ou passo a passo (todos idempotentes):

```bash
./scripts/00-check-prereqs.sh
./scripts/01-azure-up.sh                 # AROs, ACR, Redis -> grava outputs no .env
./scripts/02-konnect-up.sh               # CP, cert do DP, system account do operator
./scripts/03-mirror-images.sh            # Kong + mocks no ACR (fluxo "JFrog")
./scripts/04-install-operator.sh aro-a   # (e aro-b no perfil de carga)
./scripts/05-deploy-backend.sh aro-a     # (e aro-b)
./scripts/06-deploy-dataplane.sh aro-a   # (e aro-b)
./scripts/07-deck-sync.sh                # config do gateway (vale para todos os clusters)
./scripts/08-smoke-tests.sh              # JWT, escopo, contrato, API key, cota no Redis
./scripts/10-global-lb.sh                # Traffic Manager
./scripts/13-app-gateway.sh              # Application Gateway -> Route do OpenShift (desenho do banco)
./scripts/09-load-test.sh aro-a completo # só no perfil de carga
./scripts/12-sbom.sh                     # SBOM (CycloneDX) do gateway e do operator, por digest
./scripts/99-teardown.sh --sim           # destruir ao fim de cada dia (ARO é caro)
```

Variações de instalação do DP: `KONG_DP_MODE=operator|sem-token|helm` e
`KONG_OPERATOR_INSTALL=helm|olm` ([docs/OPENSHIFT-OPERATOR.md](docs/OPENSHIFT-OPERATOR.md)).

## Acessar o ambiente

URL do console e senha do `kubeadmin` (mudam a cada vez que o ARO é recriado; o nome
do cluster é `<PREFIX>-<cluster>`, ex.: `kongprepoc-aro-a`):

```bash
az aro show -g rg-kongprepoc -n kongprepoc-aro-a --query consoleProfile.url -o tsv
az aro list-credentials -g rg-kongprepoc -n kongprepoc-aro-a -o table
```

No navegador, aceite o aviso de certificado (autoassinado pelo ARO) e entre em
**kube:admin**. Onde olhar:

- **Workloads > Pods**, projeto `bradesco-poc-kong`: pods do Data Plane.
- **Networking > Services**, projeto `bradesco-poc-kong`: `kong-proxy` com o IP do Azure Load Balancer.
- Projeto `kong-system`: o Kong Operator (instalado via Helm, por isso não aparece em
  *Installed Operators*).
- **Observe > Metrics**: métricas `kong_*` (PodMonitor).

Pela linha de comando, os scripts já deixam um kubeconfig por cluster:
`export KUBECONFIG=.kube/aro-a.config && oc get pods -n bradesco-poc-kong`.

Testes manuais: importe [postman/kong-pre-poc.postman_collection.json](postman/kong-pre-poc.postman_collection.json)
no Postman e ajuste `baseUrl` para o `KONG_PROXY_IP_<CLUSTER>` do `.env` (IP do Azure Load Balancer).

## O que já foi validado (sem Azure)

- Mocks: token RS256 verificado contra o JWKS; caos propagado para todos os workers.
- `deck file validate` (decK 1.70) com substituição de env.
- `terraform validate` nos 3 stacks (azurerm 4.81, azuread 3.10, konnect 3.28).
- CRs do Kong (`KonnectAPIAuthConfiguration`, `KonnectGatewayControlPlane` Mirror,
  `KonnectExtension`, `DataPlane`) em `kubectl apply --dry-run=server` contra os CRDs
  do chart `kong-operator` 1.4.3 (KO 2.3.4). Pegou 2 bugs reais (ver doc do operator).
- Plano JMeter executado contra o mock (~15k RPS local, asserções ok).
- Scan de CVE das imagens do Kong ([docs/IMAGEM-E-CVES.md](docs/IMAGEM-E-CVES.md)).
- `shellcheck` nos scripts.

## Primeira execução na Azure (16/11/2026)

Passos 00 a 08 executados em 1 ARO 4.21.22 (managed identity, workers D4s_v5 por quota
de 48 vCPU DSv5), Kong 3.16.0.2-rhel com 1 vCPU × 2 pods, Konnect org `BradescoPOCVertigo`.
Smoke tests: todos OK nos modos `operator`, `sem-token` e `helm`. Upgrade 3.16.0.1 → 3.16.0.2
sem falhas (9.152 requisições geradas de dentro da Azure); os timeouts de ~0,24% medidos da
estação de trabalho eram da internet. `analytics_enabled=off`: a telemetria cai e a config continua.

O que quebrou e foi corrigido (relevante também para o banco):
- **Tenant corporativo não deixa usuário criar app registration** → ARO com managed identity
  (padrão agora). O azurerm 4.x não suporta isso no recurso do ARO; o cluster sai do `az aro create`.
- **Quota**: a instalação usa +8 vCPU de bootstrap (56 e não 48 no perfil funcional).
- **Git Bash**: binários nativos (az, oc, helm, deck, openssl, curl) não entendem `/c/...` nem
  `/dev/null` com a conversão de caminhos desligada → `lib.sh` usa `C:/...` e `$DEVNULL`.
- **decK 1.70** removeu `gateway validate --online` (já é online).
- **Bug de config**: service `pix` com `/pix` no url + `strip_path: false` → 404 no backend.
- **`ulimit -n` soft = 1024** nos pods do OpenShift (hard 524288): o Kong limitava cada worker a
  ~1024 conexões → `KONG_NGINX_MAIN_WORKER_RLIMIT_NOFILE=65536` nos 3 modos.
- **`proxy-cache` removido**: em memória é por pod e não serve ao banco; se o banco pedir cache,
  o plugin é o `proxy-cache-advanced` com o Redis.

O que se confirmou:
- Kong Operator 2.3.4 via Helm no OpenShift 4.21, com os CRDs do Gateway API desligados; modo Mirror ok.
- DataPlane conectado ao Konnect pela KonnectExtension; config aplicada por decK (44 entidades),
  incluindo os plugins Enterprise (`openid-connect`, `rate-limiting-advanced`, `request-validator`).
- **Cota no Azure Managed Redis**: 429 exatamente na 31ª chamada (limite 30/min), com as
  chamadas espalhadas pelos 2 pods: o contador é o do Redis, não o local de cada pod.
- Traffic Manager (`10-global-lb.sh`) com 1 endpoint: DNS e health probe ok (Online em ~75 s).

## Segunda execução: o desenho que o banco escolheu (17/11/2026)

Retorno do banco (Ivan, 16/11): instalação via **Helm** (sem operator, sem cluster-admin), imagem
**distroless** (a rhel foi barrada no Red Hat ACS por CVEs do `urllib3` da base RHEL), entrada
pela **Route do OpenShift** e **Application Gateway** na frente dos 2 clusters. Validado em 1 ARO
4.21.22 com `KONG_DP_MODE=helm`, `KONG_IMAGE_TAG=3.16.0.2-distroless`, `HELM_INSTALLER=namespace`:

| Ponto | Resultado |
|---|---|
| Helm sem cluster-admin | OK. ServiceAccount com ClusterRole `admin` só via RoleBinding no namespace; `can-i` para CRD, ClusterRole e outro namespace = no. Instalou e fez 2 upgrades. Exige `--skip-crds` (o chart traz `crds/`). |
| Distroless na SCC restricted-v2 | OK (UID atribuído pelo OpenShift, conectado ao Konnect). O init container `clear-stale-pid` do chart roda `rm`, que a distroless não tem: trocado por `luajit` (existe nas 2 variantes). |
| Smoke tests (13 checks) | 13/13 via LoadBalancer, via Route (`*.apps`, certificado público da Microsoft) e via Application Gateway. |
| Application Gateway → Route → Kong | OK. Backend HTTPS com o host da Route, probe `/health`. Kong a 0 réplicas: probe Unhealthy (503 do router), cliente recebe 502; Kong de volta: Healthy e 200. |
| Troubleshooting na distroless | `oc rsh` e `oc debug` não servem (sem shell). Funcionam `oc exec <pod> -c proxy -- kong health` e container efêmero (`kubectl debug pod/<pod> --profile=restricted --target=proxy --image=<ubi>`), que vê os processos e `/proc/1/root/kong_prefix`. O papel `admin` do namespace permite os dois. |
| Reinício do container | OK, sobe de novo no mesmo pod e recebe a config. |
| preStop `kong quit` | Funciona nas 2 variantes (QUIT gracioso). O evento `FailedPreStopHook` aparece **nas duas** (rhel e distroless): o processo principal sai durante o exec do hook. Não é diferença da distroless. |
| Troca de imagem sob tráfego (Route) | distroless → rhel: 1 falha em 1.839; remoção de pod: 1/537 (distroless) e 0/490 (rhel). Medido da estação, pela internet. |
| `urllib3` | Ausente da distroless (sem Python). Na rhel vem do RPM `python3-urllib3-1.26.19-4.el10_2.2`, dependência do dnf/subscription-manager. |

Aviso do Kong 3.16 no log: `sync_rate` 0,2 ("between 0 and 1; a config update is recommended"),
valor sugerido pela Kong em 16/11. Confirmar com a Kong.

**Fora do escopo desta pre-POC (decisão de 16/11):** tudo que exige 2 clusters fica para o
ambiente do banco, que já tem os 2 AROs: failover entre clusters pelo Traffic Manager, cota
somada entre os 2 AROs no mesmo Redis e o mesmo CP alimentando os 2 clusters. Motivo: custo
(o dobro) e quota (2 AROs com workers D4s_v5 pedem ≥ 80 vCPU DSv5; a subscription tem 48).
O perfil de carga do repositório continua pronto para quando houver quota e aprovação.

## Modelos de segurança JWK e mTLS (18/11/2026)

Os dois modelos que o João Dutra priorizou foram implementados num laboratório local
(`lab-seguranca/`): DP distroless em Docker conectado ao Konnect, sem ARO. Um plugin
customizado em Lua (`bradesco-auth`, reescrita do `jwt` nativo) cobre a chave JWK buscada
pelo `iss`, os escopos da API e do método (tag `x-brad-scopes` convertida na esteira), a
organização e o vínculo token ↔ certificado (`cnf.x5t#S256`). O `header-cert-auth` e o
`jwe-decrypt` nativos completam o desenho. Resultado: 35/35 casos no local e no ARO.

No ARO (`lab-seguranca/aro.sh`), o desenho do banco de ponta a ponta:
- plugin entregue por ConfigMap no chart, com a distroless e sem cluster-admin;
- Application Gateway com TLS mútuo, que repassa o certificado como PEM URL-encoded no `x-client-cert`;
- Route com allowlist do App Gateway;
- NetworkPolicy no proxy;
- upgrade sem o plugin sob tráfego: rollout travado, sem erro para o cliente.

Detalhes, achados e como rodar em [docs/SEGURANCA-JWK-MTLS.md](docs/SEGURANCA-JWK-MTLS.md).

## Documentos

- [Checklist pré-instalação para o banco](docs/CHECKLIST-INSTALACAO-BANCO.md)
- [Operator no OpenShift](docs/OPENSHIFT-OPERATOR.md)
- [Segurança JWK e mTLS](docs/SEGURANCA-JWK-MTLS.md) — modelos do Bradesco, plugin customizado `bradesco-auth`
- [Plugins da POC](docs/PLUGINS-POC.md)
- [Imagem e CVEs](docs/IMAGEM-E-CVES.md)
- [Observabilidade](docs/OBSERVABILIDADE.md)
# POC-Kong
