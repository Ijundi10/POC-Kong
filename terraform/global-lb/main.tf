# Balanceamento global entre os dois AROs (simula os "dois datacenters
# ativo-ativo"). Etapa separada porque os IPs dos LoadBalancers do Kong so
# existem depois que os DataPlanes sobem (scripts/06-deploy-dataplane.sh
# grava em .env e o scripts/10-global-lb.sh passa aqui).
#
# Traffic Manager e DNS: cada cliente fica "preso" ao IP que resolveu ate o
# TTL expirar. Para teste de carga ativo-ativo, rode JMeter contra cada
# cluster (ou com -Dsun.net.inetaddr.ttl=0 e TTL baixo).
terraform {
  required_version = ">= 1.6.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.40"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

variable "subscription_id" {
  type = string
}

variable "resource_group" {
  type = string
}

variable "prefix" {
  type    = string
  default = "kongprepoc"
}

variable "endpoints" {
  description = "Mapa cluster => IPv4 publico do Service LoadBalancer do Kong."
  type        = map(string)
}

variable "routing_method" {
  description = "Weighted (50/50, ativo-ativo) ou Priority (ativo-passivo)."
  type        = string
  default     = "Weighted"
}

resource "random_string" "dns" {
  length  = 5
  upper   = false
  special = false
}

resource "azurerm_traffic_manager_profile" "kong" {
  name                   = "tm-${var.prefix}"
  resource_group_name    = var.resource_group
  traffic_routing_method = var.routing_method

  dns_config {
    relative_name = "${var.prefix}-${random_string.dns.result}"
    ttl           = 10
  }

  monitor_config {
    protocol                     = "HTTPS"
    port                         = 443
    path                         = "/health"
    interval_in_seconds          = 10
    timeout_in_seconds           = 5
    tolerated_number_of_failures = 2
    expected_status_code_ranges  = ["200-299"]
  }
}

resource "azurerm_traffic_manager_external_endpoint" "kong" {
  for_each   = var.endpoints
  name       = each.key
  profile_id = azurerm_traffic_manager_profile.kong.id
  target     = each.value
  weight     = 100
  priority   = index(keys(var.endpoints), each.key) + 1
}

output "fqdn" {
  value = azurerm_traffic_manager_profile.kong.fqdn
}
