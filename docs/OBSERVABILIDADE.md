# Observabilidade: Dynatrace, OTel e logs para AIOps

O banco quer aplicar o **pacote de observabilidade que já existe para gateways**
(OneAgent do Dynatrace), e não depender de OTel: no Axway, o OTel cobria 2 de ~15
critérios que eles acompanham (faltavam métricas internas do pod: threads,
memória). Querem também IA lendo logs do gateway para sugerir otimizações e
antecipar problemas.

## O que o Kong expõe e como chega ao Dynatrace

| Sinal | Origem no Kong | Caminho no banco | Na pre-POC |
|---|---|---|---|
| Métricas do processo/pod (CPU, memória, threads) | Container | OneAgent (padrão do banco) | metrics do OpenShift |
| Métricas do gateway (RPS, latência Kong/upstream, status por rota/consumer, conexões, memória do Lua) | `prometheus` → `:8100/metrics` | Dynatrace lendo Prometheus (anotações no pod ou extensão) | `PodMonitor` + user workload monitoring |
| Traces | `opentelemetry` (W3C) | OTLP direto para `https://<env>.live.dynatrace.com/api/v2/otlp` ou via ActiveGate | collector OTel (`debug`) |
| Log por transação | `file-log` → stdout (JSON) | OneAgent coleta stdout do pod → Dynatrace Logs/Davis | `oc logs` |
| Analytics do produto | Konnect Advanced Analytics | Konnect | Konnect |

Pontos a validar na POC:
- OneAgent full-stack injeta nos processos do container; medir RPS com e sem (custo).
- Mapear os ~15 critérios do banco contra as métricas `kong_*` (pedir a lista ao Ivan).
- Para AIOps: o log JSON do `file-log` já traz latências (kong/upstream), consumer,
  rota, status, IP e correlation-id. Custo de CPU medido no cenário `ACCESS_LOG_ENABLED=true`.
- Trace distribuído: se o banco já propaga `traceparent`, o Kong preserva (`inject: preserve`).

## Ligar o export para um tenant Dynatrace de teste

No ConfigMap `otel-collector` (`openshift/observability/observability.yaml`), descomente
o exporter `otlphttp/dynatrace`, crie o Secret com `DT_ENDPOINT`/`DT_API_TOKEN` e
inclua `otlphttp/dynatrace` em `exporters` do pipeline.
