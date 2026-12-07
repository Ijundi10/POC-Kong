# ---------------------------------------------------------------------------
# ACR -- faz o papel do JFrog do banco: os clusters SO puxam imagem daqui.
# O fluxo "importar imagem do Kong -> escanear -> publicar no registry
# interno" (scripts/03-mirror-images.sh + 09-scan-images.sh) reproduz o
# gargalo de aprovacao de imagem que o banco relatou.
# ---------------------------------------------------------------------------
resource "azurerm_container_registry" "this" {
  name                = "acr${var.prefix}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.this.name
  location            = var.location
  sku                 = "Standard"
  # Pre-POC: usuario admin para criar o pull secret no OpenShift sem
  # depender de identidade gerenciada no ARO.
  admin_enabled = true
  tags          = var.tags
}

# ---------------------------------------------------------------------------
# Azure Managed Redis -- contador de cota COMUM aos dois AROs (o "Redis do
# Tech Service" do banco). Sem acesso publico: private endpoint no hub +
# zona DNS privada linkada nas VNets dos clusters.
#
# clustering_policy = EnterpriseCluster expoe UM endpoint (proxy do Redis
# Enterprise), o que deixa o Kong usar a config Redis "standalone"
# (host/port). Com OSSCluster seria preciso config redis.cluster_nodes.
# ---------------------------------------------------------------------------
resource "azurerm_managed_redis" "this" {
  count               = var.enable_managed_redis ? 1 : 0
  name                = "amr-${var.prefix}-${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.this.name
  location            = var.location
  sku_name            = var.managed_redis_sku

  high_availability_enabled = true
  public_network_access     = "Disabled"

  default_database {
    clustering_policy                  = "EnterpriseCluster"
    client_protocol                    = "Encrypted"
    access_keys_authentication_enabled = true
  }

  tags = var.tags
}

resource "azurerm_private_dns_zone" "redis" {
  count               = var.enable_managed_redis ? 1 : 0
  name                = "privatelink.redis.azure.net"
  resource_group_name = azurerm_resource_group.this.name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "redis_hub" {
  count                 = var.enable_managed_redis ? 1 : 0
  name                  = "link-hub"
  resource_group_name   = azurerm_resource_group.this.name
  private_dns_zone_name = azurerm_private_dns_zone.redis[0].name
  virtual_network_id    = azurerm_virtual_network.hub.id
}

resource "azurerm_private_dns_zone_virtual_network_link" "redis_spoke" {
  for_each              = var.enable_managed_redis ? var.clusters : {}
  name                  = "link-${each.key}"
  resource_group_name   = azurerm_resource_group.this.name
  private_dns_zone_name = azurerm_private_dns_zone.redis[0].name
  virtual_network_id    = azurerm_virtual_network.spoke[each.key].id
}

resource "azurerm_private_endpoint" "redis" {
  count               = var.enable_managed_redis ? 1 : 0
  name                = "pe-${var.prefix}-redis"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  subnet_id           = azurerm_subnet.shared.id
  tags                = var.tags

  private_service_connection {
    name                           = "psc-redis"
    private_connection_resource_id = azurerm_managed_redis.this[0].id
    subresource_names              = ["redisEnterprise"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "redis"
    private_dns_zone_ids = [azurerm_private_dns_zone.redis[0].id]
  }
}
