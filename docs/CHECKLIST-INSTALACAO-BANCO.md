# Checklist pré-instalação (para alinhar com Lucas/Ivan antes da sessão)

Objetivo: a sessão remota de instalação (semana de 16/11) não pode parar em
liberação de imagem, firewall ou permissão. Itens em ordem de lead time.

## 1. Imagens (JFrog) — maior lead time
- [ ] `kong/kong-gateway:3.16.0.2-rhel` (ou `-distroless`) aprovada no JFrog. Patch fixo, sem tag flutuante.
- [ ] Se for usar operator: imagem do Kong Operator (versão a confirmar, chart 1.4.x / KO 2.3.x) aprovada.
- [ ] Imagem do backend de teste do banco (ou nossa, base UBI) aprovada.
- [ ] JMeter disponível (imagem no JFrog ou VMs geradoras).

## 2. Rede
- [ ] Egress TCP 443 dos nós/pods dos 2 AROs para os FQDNs do control plane e de telemetria do Konnect (`<id>.<região>.cp.konghq.com`, `<id>.<região>.tp.konghq.com`). Proxy obrigatório? Qual?
- [ ] Região do Konnect aprovada (não há região Brasil).
- [ ] Como o tráfego entra: Route do OpenShift, LoadBalancer, ingress corporativo, balanceador global entre os AROs?
- [ ] Redis do Tech Service: host, porta, TLS (CA pública ou interna?), autenticação, modo cluster, latência a partir dos 2 AROs.

## 3. OpenShift
- [ ] Namespaces da POC nos 2 AROs (já existem, segundo o Ivan) e quotas de CPU/memória (ex.: 3-9 pods de 4 vCPU/8 GiB para o Kong por cluster).
- [ ] Quem instala o operator (exige cluster-admin: CRDs + webhooks) ou se vamos de Helm sem operator.
- [ ] OperatorHub com catálogo certified-operators acessível (se a opção for OLM).
- [ ] Versão do OpenShift (4.19+ gerencia os CRDs do Gateway API: instalar o chart com `gwapi-standard-crds.enabled=false`).
- [ ] SCC padrão `restricted-v2` (imagens Kong rodam sem UID fixo).

## 4. Konnect
- [ ] Organização/trial do Konnect para a POC e usuários do banco com acesso (SSO?).
- [ ] Decisão: token de system account no cluster (operator + KonnectExtension) ou sem token (DataPlane com variáveis).

## 5. Observabilidade
- [ ] OneAgent nos namespaces da POC; Dynatrace lê `:8100/metrics`?
- [ ] Endpoint OTLP do Dynatrace (se forem testar tracing) e padrão de propagação (W3C?).
- [ ] Lista dos ~15 critérios observados hoje nos gateways.

## 6. Insumos funcionais
- [ ] 1-2 APIs de teste + backend simplificado (definidos pelo banco).
- [ ] IdP de teste: issuer, JWKS e um client para gerar tokens.
- [ ] Policies mais usuais do Axway (João Dutra), mesmo que só descritas.
- [ ] Pipeline CI/CD que vai rodar decK/Terraform (ferramenta, runner com acesso ao Konnect).
