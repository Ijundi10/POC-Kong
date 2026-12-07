# Kong no OpenShift (ARO): operator, alternativas e armadilhas

Versões validadas em 11/11/2026: chart `kong/kong-operator` **1.4.3** (Kong Operator
**2.3.4**), `kong/kong-gateway` **3.16.0.2**, chart `kong/kong` 3.4.1. Os CRs deste
repo passaram em `kubectl apply --dry-run=server` contra os CRDs reais desse chart.

## Três formas de rodar o Data Plane (`KONG_DP_MODE`)

| Modo | O que é | Precisa de | Quando usar |
|---|---|---|---|
| `operator` (padrão) | `DataPlane` + `KonnectExtension`. O CP criado pelo Terraform é referenciado em modo **Mirror** (`KonnectGatewayControlPlane.spec.source: Mirror`) | Operator + token de **system account** com Admin só neste CP | Caminho recomendado pela Kong; status do Konnect visível no CR |
| `sem-token` | `DataPlane` do operator com as variáveis de hybrid mode explícitas | Operator; **nenhuma** credencial do Konnect no cluster | Se a segurança vetar token de API no OpenShift |
| `helm` | Chart `kong/kong` (sem operator, sem CRDs) | Só um namespace | Se o banco não liberar instalar operator/CRDs |

Em todos os modos, o **certificado do DP** é gerado uma vez, registrado no Konnect
pelo Terraform e montado como Secret (`konnect-client-tls`), igual nos 2 AROs.

## Instalação do operator

**Helm** (o que a documentação da Kong usa):

```bash
helm repo add kong https://charts.konghq.com
helm upgrade --install kong-operator kong/kong-operator -n kong-system --create-namespace \
  -f openshift/operator/helm-values.yaml
```

**OperatorHub/OLM** (o que um time de plataforma OpenShift costuma preferir):
`KONG_OPERATOR_INSTALL=olm ./scripts/04-install-operator.sh aro-a`. Precisa do
catálogo `certified-operators` (ARO criado **com o pull secret da Red Hat**). O
script descobre o pacote/canal, cria a Subscription com `installPlanApproval: Manual`
e aprova o InstallPlan, igual a um fluxo com aprovação.

### Armadilhas encontradas na validação

1. **CRDs do Gateway API**: o chart instala por padrão os CRDs *standard* do
   Gateway API (v1.6.2). Validado aqui: num cluster que já tem esses CRDs com a
   `ValidatingAdmissionPolicy` `safe-upgrades`, a instalação é negada. No
   OpenShift 4.19+ o Gateway API passa a ser gerenciado pelo Ingress Operator
   (confirmar no ARO do banco com `oc get crd gateways.gateway.networking.k8s.io -o yaml`).
   Como a POC não usa Gateway API, os values deste repo desligam:
   `gwapi-standard-crds.enabled=false`.
2. **Valores `off` sem aspas** no YAML viram booleano e o CRD do DataPlane rejeita
   (`env[].value must be of type string`). Os templates já usam aspas.
3. **Webhooks**: o chart cria webhook de conversão e de validação com certificado
   autoassinado (ou cert-manager). Em cluster com política de webhooks, avisar a
   plataforma antes.
4. **apiVersions mudam entre versões do operator**. Antes de aplicar no banco:
   ```bash
   oc api-resources --api-group=konnect.konghq.com
   oc api-resources --api-group=gateway-operator.konghq.com
   oc explain konnectgatewaycontrolplane.spec.mirror
   ```
   KO 2.3.4: `KonnectAPIAuthConfiguration` v1alpha1, `KonnectGatewayControlPlane` v1alpha2,
   `KonnectExtension` v1alpha2, `DataPlane` v1beta1.
5. **Secret do certificado em modo Manual** precisa dos labels
   `konghq.com/secret=true` e `konghq.com/konnect-dp-cert=true` (o script aplica).
6. **SCC**: a imagem `-rhel` roda com UID arbitrário do `restricted-v2`. No chart
   `kong/kong` o `runAsUser: 1000` padrão é rejeitado: os values do plano C removem.

## Tuning do DataPlane (evita o "enterprise = community")

| Ajuste | Valor | Por quê |
|---|---|---|
| `requests` = `limits` de CPU | 4 vCPU (perfil de teste) | QoS Guaranteed; sem throttling de cgroup. |
| `KONG_NGINX_WORKER_PROCESSES` | = vCPU do pod | `auto` enxerga os cores do node, não o limit. |
| `KONG_DEDICATED_CONFIG_PROCESSING` | `on` | Config grande (~45 mil entidades no PRD) fora do caminho da requisição. |
| `KONG_PROXY_ACCESS_LOG` | `off` no teste de carga | Log estruturado vem do plugin `file-log` (ligável). |
| Keepalive upstream | pool 1024, 100k req, idle 60 s | Backend fecha em 65 s (> 60 s): evita 502 por corrida. |
| `topologySpreadConstraints` por zona | maxSkew 1 | DPs nas 3 zonas do ARO. |
| HPA do DataPlane | 3 a 9 pods, CPU 60% | Headroom de 40% (premissa da planilha). |
| PDB | maxUnavailable 1 | Upgrade do OpenShift/Kong sem derrubar o gateway. |

## Exposição

- **Service LoadBalancer** (padrão): Azure LB L4 direto no Kong, TLS termina no Kong.
  Mede o gateway sem o router.
- **Route passthrough** (`openshift/kong/30-route-passthrough.yaml`): passa pelo
  HAProxy do OpenShift. Medir os dois e perguntar ao banco qual é o padrão.
- **Global**: Traffic Manager (DNS, TTL 10 s) na frente dos 2 AROs
  (`scripts/10-global-lb.sh`), probe em `/health`.

## Conferência pós-instalação

```bash
oc -n bradesco-poc-kong get dataplane,konnectextension,konnectgatewaycontrolplane
oc -n bradesco-poc-kong describe konnectextension konnect-bradesco   # Ready / ControlPlaneRefValid
oc -n bradesco-poc-kong logs -l poc.vertigo.com.br/dataplane=kong-dp --tail=100 | grep -i clustering
```
No Konnect: Gateway Manager → `bradesco-pre-poc` → Data Plane Nodes, com label `cluster=aro-a|aro-b`.
