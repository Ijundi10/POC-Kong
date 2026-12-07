variable "subscription_id" {
  description = "Subscription Azure onde o ambiente sera criado."
  type        = string
}

variable "prefix" {
  description = "Prefixo dos recursos (minusculo, sem espacos)."
  type        = string
  default     = "kongprepoc"
}

variable "location" {
  description = "Regiao do resource group, do hub (Redis/ACR). Os clusters podem estar em outras regioes (ver var.clusters)."
  type        = string
  default     = "brazilsouth"
}

variable "aro_version" {
  description = "Versao do OpenShift do ARO. Precisa estar na lista de 'az aro get-versions --location <regiao>' -- scripts/01-azure-up.sh descobre a mais recente e passa via TF_VAR_aro_version."
  type        = string
}

variable "aro_pull_secret" {
  description = "Pull secret da Red Hat (console.redhat.com/openshift/install/pull-secret). SEM ele o ARO nao enxerga o catalogo 'certified-operators' do OperatorHub -- e e la que esta o Kong Operator certificado. Opcional se a instalacao for via Helm."
  type        = string
  default     = ""
  sensitive   = true
}

variable "clusters" {
  description = <<-EOT
    Clusters ARO do ambiente. Cada ARO ja nasce multi-zona (o ARO distribui
    masters e workers nas 3 zonas da regiao automaticamente).
    PADRAO = perfil FUNCIONAL: 1 cluster, workers D8s_v5 (56 vCPU DSv5 na instalacao, 48 depois; de
    quota, ~US$ 6/h). Valida operator, plugins, Redis e smoke tests.
    O banco usa DOIS AROs ativo-ativo: para o teste ativo-ativo/failover e
    para carga, use o perfil de CARGA do terraform.tfvars.example
    (aro-a + aro-b com workers D16s_v5, 160 vCPU na instalacao, ~US$ 18/h).
    vnet_cidr nao pode sobrepor o hub nem o outro cluster (ha peering).
  EOT
  type = map(object({
    location      = string
    vnet_cidr     = string
    master_subnet = string
    worker_subnet = string
    # Funcional: 3 x 8 vCPU = 24 vCPU por cluster, suficiente para Kong
    # (2-4 pods x 2 vCPU) + backend + IdP + OpenShift. Para teste de carga use
    # Standard_D16s_v5: com D8s_v5 o JMeter disputa CPU com o Kong e o teste
    # mede o gerador, nao o gateway. Trocar o tamanho RECRIA o cluster.
    worker_vm_size = optional(string, "Standard_D8s_v5")
    worker_count   = optional(number, 3)
  }))
  default = {
    aro-a = {
      location      = "brazilsouth"
      vnet_cidr     = "10.10.0.0/16"
      master_subnet = "10.10.0.0/23"
      worker_subnet = "10.10.2.0/23"
    }
  }
}

variable "master_vm_size" {
  description = "VM dos masters do ARO (minimo suportado: 8 vCPU)."
  type        = string
  default     = "Standard_D8s_v5"
}

variable "hub_vnet_cidr" {
  description = "VNet hub (private endpoints do Redis). Fica em var.location."
  type        = string
  default     = "10.0.0.0/16"
}

variable "enable_managed_redis" {
  description = "Cria o Azure Managed Redis compartilhado (contador de cota comum entre os 2 AROs). O Azure Cache for Redis classico esta bloqueado para novas instancias desde out/2026."
  type        = bool
  default     = true
}

variable "managed_redis_sku" {
  description = "SKU do Azure Managed Redis. Balanced_B1 basta para a pre-POC."
  type        = string
  default     = "Balanced_B1"
}

variable "api_visibility" {
  description = "Visibilidade da API do OpenShift e do ingress (Public/Private). Na pre-POC, Public para operar sem VPN/bastion."
  type        = string
  default     = "Public"
}

variable "tags" {
  type = map(string)
  default = {
    projeto     = "kong-pre-poc-bradesco"
    managed-by  = "terraform"
    descartavel = "sim"
  }
}

variable "aro_sp_client_id" {
  description = <<-EOT
    (aro_identity = service_principal) Client ID de uma SP JA EXISTENTE. Use quando a
    conta que roda o Terraform nao pode criar app registration no Entra ID
    (tenant corporativo). Vazio = o Terraform cria a SP.
  EOT
  type        = string
  default     = ""
}

variable "aro_sp_client_secret" {
  description = "Secret da SP existente (so com aro_sp_client_id)."
  type        = string
  default     = ""
  sensitive   = true
}

variable "aro_identity" {
  description = <<-EOT
    Identidade do ARO: "managed" (padrao; managed identities, cluster criado
    pelo scripts/01-azure-up.sh via az aro create --enable-managed-identity,
    sem app registration nem secret) ou "service_principal" (cluster criado
    pelo Terraform; exige permissao de criar app registration ou uma SP
    passada em aro_sp_client_id/secret).
  EOT
  type        = string
  default     = "managed"
  validation {
    condition     = contains(["managed", "service_principal"], var.aro_identity)
    error_message = "aro_identity deve ser managed ou service_principal."
  }
}
