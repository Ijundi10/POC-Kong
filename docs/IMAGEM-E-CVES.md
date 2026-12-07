# Imagem do Kong e vulnerabilidades (simulação do crivo do JFrog)

O banco varre toda imagem que entra no JFrog; CVE crítica exige exceção de
diretor. Com o Axway isso virou gargalo ("quase sempre cheio de CVE crítica,
principalmente de SO"). Antes de pedir a entrada da imagem do Kong, escolher a
variante e o patch com base em scan.

## Resultado (Trivy, 11/11/2026)

`scripts/11-scan-images.sh` (Trivy 0.65.0; números conferidos com o 0.76.2):

| Imagem `kong/kong-gateway` | Base | CRITICAL | HIGH | MEDIUM | LOW |
|---|---|---:|---:|---:|---:|
| `3.16.0.2-rhel` | RHEL 10.2 (UBI) | 0 | 0 | 0 | 0 |
| `3.16.0.2-distroless` | Wolfi | 0 | 0 | 3 | 0 |
| `3.16.0.2-ubuntu` | Ubuntu 26.04 | 0 | 2 | 35 | 4 |
| `3.14-rhel` (LTS) | RHEL 9.8 | 0 | 41 | 306 | 273 |
| `3.14.0.6-rhel` (LTS, patch antigo) | RHEL 9.8 | 1 | 131 | 418 | 313 |

Leitura:
- **O patch importa mais que a versão**: o mesmo 3.14 LTS vai de 1 CRITICAL/131 HIGH
  (patch .6) para 0 CRITICAL/41 HIGH (tag flutuante atual). Fixar sempre o patch e
  a data (`3.16.0.2-20261110-rhel`): a Kong republica a imagem com correções de SO.
- A base RHEL 9 do 3.14 traz pacotes que não precisariam estar lá (`vim-minimal`,
  `gdb-gdbserver`, `python3`, `curl`) e concentram CVEs. A 3.16 sai em RHEL 10.
- `distroless` é a menor superfície; `rhel` casa com a política de imagens UBI
  típica de ambientes OpenShift. Levar as duas para o JFrog e deixar o Xray decidir.
- Existem variantes FIPS (`-rhel-fips`, `-distroless-fips-140-3`) se o banco exigir.
- O Xray do banco pode divergir do Trivy (base de CVE e política diferentes).

## Crivo do banco (Red Hat ACS, 16/11/2026)

O banco tentou internalizar as duas variantes:

- `3.16.0.2-rhel` (digest `sha256:1716dc02…`, o mesmo do laboratório): **bloqueada**. 1 violação
  High com 5 CVEs "fixable" no `urllib3` 1.26.19 (CVE-2025-66418, CVE-2025-66471,
  CVE-2026-21441, CVE-2026-97687, CVE-2026-97689; correção upstream 2.6.0 a 2.8.0).
  O componente é o RPM `python3-urllib3-1.26.19-4.el10_2.2` da base UBI (dependência de
  `python3-requests`, dnf e subscription-manager); o Kong não usa Python. O Trivy (base de
  CVE da Red Hat) não apontou essas CVEs em 11/11: provável backport; perguntado à Kong.
- `3.16.0.2-distroless`: **aprovada** (sem High/Critical). Não tem Python, shell, `rm` nem
  gerenciador de pacotes.

Recomendação para a POC: **distroless**. Validada no ARO via Helm (README, "Segunda execução"):
o init container do chart precisa do comando em `luajit` (já no values) e o troubleshooting
é por `oc exec ... -- kong <comando>` ou container efêmero.

## Resposta da Kong (David Gilkey, 16/11/2026)

- **Versão:** POC na `3.16-rhel` (suportada até 15/09/2027, não é LTS). Produção: mirar a
  próxima LTS, **3.18**, prevista para março de 2027.
- **SBOM:** a Kong **não publica** SBOM por release (geração automática no CI está
  planejada). Gerar da imagem, pelo digest que vai ser aprovado: `scripts/12-sbom.sh`.
  O export do GitHub (`github.com/Kong/kong-operator/network/dependencies`) lista só as
  dependências de código, não os pacotes de SO que o JFrog varre.
- **VEX:** a Kong não publica. O banco pode registrar as próprias avaliações em OpenVEX e
  aplicá-las no scan (`scripts/12-sbom.sh bradesco.openvex.json`). Com JFrog Advanced
  Security, a Contextual Analysis faz análise de alcançabilidade.
- **SLA de correção** (conta a partir da nota CVSS ou do fix upstream):

  | Severidade | Prazo |
  |---|---|
  | Crítica (9,0-10,0) | 15 dias |
  | Alta (7,0-8,9) | 30 dias |
  | Média (4,0-6,9) | 90 dias |
  | Baixa (0,1-3,9) | 180 dias |

- Para política de imagem rígida, a Kong recomenda buildar o gateway sobre a base aprovada
  do banco (ex.: UBI 9 endurecida); as CVEs de SO passam a seguir o ciclo de patch do banco.

## SBOM para o time de intake

```bash
./scripts/12-sbom.sh                       # gateway 3.16.0.2-rhel + operator 2.3.4
KONG_OPERATOR_TAG=2.3.x ./scripts/12-sbom.sh
```

Gera `.sbom/<imagem>.cdx.json` (CycloneDX, Trivy) e `.sbom/digests.txt`. São **2 imagens**
a aprovar (gateway + operator); usar o mesmo digest no pedido do JFrog e no deploy.
