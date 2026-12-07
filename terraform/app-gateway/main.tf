# Application Gateway na frente das Routes do OpenShift: o desenho que o
# banco usa para dois clusters (Ivan, 16/11). Etapa separada, como o
# global-lb, porque o host da Route so existe depois do DataPlane
# (scripts/06 grava KONG_ROUTE_HOST_<CLUSTER> no .env; scripts/13 passa aqui).
#
# Cliente -> App Gateway (HTTP :80) -> Route *.apps do ARO (HTTPS, router
# do OpenShift) -> Service do Kong -> pods. O host de cada Route vai no
# Host header (pick_host_name_from_backend_address) para o router achar a
# Route. Health probe em /health (rota do Kong para o backend do cluster).
terraform {
  required_version = ">= 1.6.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.40"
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

variable "vnet_name" {
  description = "VNet onde o App Gateway ganha uma subnet dedicada (a hub da pre-POC)."
  type        = string
}

variable "subnet_cidr" {
  type    = string
  default = "10.0.2.0/24"
}

variable "backends" {
  description = "Mapa cluster => host da Route do Kong (kong-proxy-...apps...)."
  type        = map(string)
}

variable "backend_protocol" {
  description = "Https (TLS ate o router, certificado *.apps precisa ser confiavel) ou Http."
  type        = string
  default     = "Https"
}

# --- TLS mutuo (opcional): listener HTTPS :443 que exige certificado de cliente
# emitido pela CA informada e repassa o certificado ao Kong no header
# x-client-cert (variavel {var_client_certificate}, PEM). Desenho do modelo
# mTLS do banco: o TLS do parceiro termina aqui, nao no Kong.
variable "mtls_client_ca_pem" {
  description = "CA (PEM) dos certificados de cliente. Vazio = sem listener mTLS."
  type        = string
  default     = ""
}

variable "listener_pfx_b64" {
  description = "Certificado do listener HTTPS (PFX em base64)."
  type        = string
  default     = ""
  sensitive   = true
}

variable "listener_pfx_password" {
  type      = string
  default   = ""
  sensitive = true
}

variable "client_cert_header" {
  type    = string
  default = "x-client-cert"
}

data "azurerm_resource_group" "this" {
  name = var.resource_group
}

resource "azurerm_subnet" "appgw" {
  name                 = "snet-appgw"
  resource_group_name  = var.resource_group
  virtual_network_name = var.vnet_name
  address_prefixes     = [var.subnet_cidr]
}

resource "azurerm_public_ip" "appgw" {
  name                = "pip-${var.prefix}-appgw"
  resource_group_name = var.resource_group
  location            = data.azurerm_resource_group.this.location
  allocation_method   = "Static"
  sku                 = "Standard"
}

locals {
  port = var.backend_protocol == "Https" ? 443 : 80
  mtls = var.mtls_client_ca_pem != ""
}

resource "azurerm_application_gateway" "this" {
  name                = "agw-${var.prefix}"
  resource_group_name = var.resource_group
  location            = data.azurerm_resource_group.this.location

  sku {
    name     = "Standard_v2"
    tier     = "Standard_v2"
    capacity = 1
  }

  gateway_ip_configuration {
    name      = "gwip"
    subnet_id = azurerm_subnet.appgw.id
  }

  frontend_ip_configuration {
    name                 = "public"
    public_ip_address_id = azurerm_public_ip.appgw.id
  }

  frontend_port {
    name = "http"
    port = 80
  }

  backend_address_pool {
    name  = "kong-routes"
    fqdns = values(var.backends)
  }

  probe {
    name                                      = "kong-health"
    protocol                                  = var.backend_protocol
    path                                      = "/health"
    interval                                  = 10
    timeout                                   = 5
    unhealthy_threshold                       = 2
    pick_host_name_from_backend_http_settings = true
    match {
      status_code = ["200-399"]
    }
  }

  backend_http_settings {
    name                                = "kong-route"
    protocol                            = var.backend_protocol
    port                                = local.port
    cookie_based_affinity               = "Disabled"
    request_timeout                     = 60
    pick_host_name_from_backend_address = true
    probe_name                          = "kong-health"
  }

  http_listener {
    name                           = "http"
    frontend_ip_configuration_name = "public"
    frontend_port_name             = "http"
    protocol                       = "Http"
  }

  request_routing_rule {
    name                       = "kong"
    priority                   = 100
    rule_type                  = "Basic"
    http_listener_name         = "http"
    backend_address_pool_name  = "kong-routes"
    backend_http_settings_name = "kong-route"
  }

  # Politica TLS explicita (a padrao antiga do v2 esta descontinuada).
  ssl_policy {
    policy_type = "Predefined"
    policy_name = "AppGwSslPolicy20220101"
  }

  dynamic "frontend_port" {
    for_each = local.mtls ? [1] : []
    content {
      name = "https"
      port = 443
    }
  }

  dynamic "ssl_certificate" {
    for_each = local.mtls ? [1] : []
    content {
      name     = "listener"
      data     = var.listener_pfx_b64
      password = var.listener_pfx_password
    }
  }

  dynamic "trusted_client_certificate" {
    for_each = local.mtls ? [1] : []
    content {
      name = "ca-clientes"
      data = base64encode(var.mtls_client_ca_pem)
    }
  }

  dynamic "ssl_profile" {
    for_each = local.mtls ? [1] : []
    content {
      name                                = "mtls"
      trusted_client_certificate_names    = ["ca-clientes"]
      verify_client_certificate_issuer_dn = false
      ssl_policy {
        policy_type = "Predefined"
        policy_name = "AppGwSslPolicy20220101"
      }
    }
  }

  dynamic "http_listener" {
    for_each = local.mtls ? [1] : []
    content {
      name                           = "https-mtls"
      frontend_ip_configuration_name = "public"
      frontend_port_name             = "https"
      protocol                       = "Https"
      ssl_certificate_name           = "listener"
      ssl_profile_name               = "mtls"
    }
  }

  # O "set" do rewrite substitui o header se o cliente mandar um x-client-cert
  # proprio (anti-forja); o valor e o certificado apresentado no TLS.
  dynamic "rewrite_rule_set" {
    for_each = local.mtls ? [1] : []
    content {
      name = "certificado-para-header"
      rewrite_rule {
        name          = "x-client-cert"
        rule_sequence = 100
        request_header_configuration {
          header_name  = var.client_cert_header
          header_value = "{var_client_certificate}"
        }
      }
    }
  }

  dynamic "request_routing_rule" {
    for_each = local.mtls ? [1] : []
    content {
      name                       = "kong-mtls"
      priority                   = 110
      rule_type                  = "Basic"
      http_listener_name         = "https-mtls"
      backend_address_pool_name  = "kong-routes"
      backend_http_settings_name = "kong-route"
      rewrite_rule_set_name      = "certificado-para-header"
    }
  }
}

output "public_ip" {
  value = azurerm_public_ip.appgw.ip_address
}
