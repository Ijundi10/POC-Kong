terraform {
  required_version = ">= 1.6.0"
  required_providers {
    konnect = {
      source  = "kong/konnect"
      version = "~> 3.24"
    }
  }
}

provider "konnect" {
  personal_access_token = var.konnect_pat
  server_url            = "https://${var.konnect_region}.api.konghq.com"
}

variable "konnect_pat" {
  description = "PAT do Konnect (kpat_...). Via TF_VAR_konnect_pat, nunca em arquivo."
  type        = string
  sensitive   = true
}

variable "konnect_region" {
  description = "Regiao do Konnect (us, eu, au, me, in, sg). Nao ha regiao Brasil: confirmar com o banco a aceitacao de residencia de dados (config e telemetria) fora do pais."
  type        = string
  default     = "us"
}

variable "control_plane_name" {
  type    = string
  default = "bradesco-pre-poc"
}

variable "dp_cert_path" {
  description = "Certificado publico (PEM) do Data Plane, gerado por scripts/02-konnect-up.sh. O MESMO cert vale para os DPs dos dois AROs (mesmo CP, mesma config)."
  type        = string
  default     = "../../certs/dp-cluster.crt"
}

variable "operator_token_expires_at" {
  description = "Validade do token da system account usada pelo Kong Operator (max. 1 ano)."
  type        = string
  default     = "2027-05-31T00:00:00Z"
}

# Um CP hybrid para os DOIS AROs: e o desenho que o banco descreveu
# ("data plane distribuido entre dois AROs", mesmo workload). Os DPs de cada
# cluster recebem label proprio para separar no Konnect/Analytics.
resource "konnect_gateway_control_plane" "this" {
  name         = var.control_plane_name
  description  = "Pre-POC Kong Bradesco - 2 AROs ativo-ativo (ambiente interno Vertigo)"
  cluster_type = "CLUSTER_TYPE_CONTROL_PLANE"
  # auth_type fica no default (pinned_client_certs): o cert autoassinado do
  # DP e "pinado" no CP. Se o banco exigir PKI propria, trocar para
  # pki_client_certs e registrar a CA em vez do cert.
  labels = {
    managed-by = "terraform"
    projeto    = "pre-poc-bradesco"
  }
}

resource "konnect_gateway_data_plane_client_certificate" "dp" {
  control_plane_id = konnect_gateway_control_plane.this.id
  cert             = file(var.dp_cert_path)
  title            = "aro-dataplanes"
}

# System account de menor privilegio para o Kong Operator (modo Mirror do
# KonnectGatewayControlPlane): so administra ESTE control plane. E a
# alternativa a colocar um PAT pessoal dentro do cluster -- ponto que o
# time de seguranca do banco vai perguntar.
resource "konnect_system_account" "operator" {
  name        = "${var.control_plane_name}-kong-operator"
  description = "Usada pelo Kong Operator nos AROs da pre-POC"
}

resource "konnect_system_account_role" "operator_cp_admin" {
  account_id       = konnect_system_account.operator.id
  role_name        = "Admin"
  entity_type_name = "Control Planes"
  entity_id        = konnect_gateway_control_plane.this.id
  entity_region    = var.konnect_region
}

resource "konnect_system_account_access_token" "operator" {
  account_id = konnect_system_account.operator.id
  name       = "kong-operator"
  expires_at = var.operator_token_expires_at
  depends_on = [konnect_system_account_role.operator_cp_admin]
}

output "control_plane_id" {
  value = konnect_gateway_control_plane.this.id
}

output "control_plane_endpoint" {
  value = konnect_gateway_control_plane.this.config.control_plane_endpoint
}

output "telemetry_endpoint" {
  value = konnect_gateway_control_plane.this.config.telemetry_endpoint
}

output "operator_token" {
  value     = konnect_system_account_access_token.operator.token
  sensitive = true
}
