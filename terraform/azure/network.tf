# Topologia hub-spoke:
#   - hub (var.location): subnet "shared" com o private endpoint do Redis;
#   - um spoke por ARO, com as subnets master/worker exigidas pelo ARO;
#   - peering hub <-> cada spoke (o Redis e o unico recurso compartilhado).
# Os spokes NAO se enxergam entre si -- igual ao cenario do banco, em que cada
# ARO tem seu proprio workload e so a cota (Redis) e comum.

resource "random_string" "suffix" {
  length  = 5
  upper   = false
  special = false
}

resource "azurerm_resource_group" "this" {
  name     = "rg-${var.prefix}"
  location = var.location
  tags     = var.tags
}

resource "azurerm_virtual_network" "hub" {
  name                = "vnet-${var.prefix}-hub"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  address_space       = [var.hub_vnet_cidr]
  tags                = var.tags
}

resource "azurerm_subnet" "shared" {
  name                 = "snet-shared"
  resource_group_name  = azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.hub.name
  address_prefixes     = [cidrsubnet(var.hub_vnet_cidr, 8, 1)]
}

resource "azurerm_virtual_network" "spoke" {
  for_each            = var.clusters
  name                = "vnet-${var.prefix}-${each.key}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.this.name
  address_space       = [each.value.vnet_cidr]
  tags                = var.tags
}

resource "azurerm_subnet" "master" {
  for_each             = var.clusters
  name                 = "snet-master"
  resource_group_name  = azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.spoke[each.key].name
  address_prefixes     = [each.value.master_subnet]
  service_endpoints    = ["Microsoft.Storage", "Microsoft.ContainerRegistry"]
  # Exigencia do ARO: o RP cria um Private Link Service na subnet dos masters.
  private_link_service_network_policies_enabled = false
}

resource "azurerm_subnet" "worker" {
  for_each             = var.clusters
  name                 = "snet-worker"
  resource_group_name  = azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.spoke[each.key].name
  address_prefixes     = [each.value.worker_subnet]
  service_endpoints    = ["Microsoft.Storage", "Microsoft.ContainerRegistry"]
}

resource "azurerm_virtual_network_peering" "hub_to_spoke" {
  for_each                  = var.clusters
  name                      = "hub-to-${each.key}"
  resource_group_name       = azurerm_resource_group.this.name
  virtual_network_name      = azurerm_virtual_network.hub.name
  remote_virtual_network_id = azurerm_virtual_network.spoke[each.key].id
  allow_forwarded_traffic   = true
}

resource "azurerm_virtual_network_peering" "spoke_to_hub" {
  for_each                  = var.clusters
  name                      = "${each.key}-to-hub"
  resource_group_name       = azurerm_resource_group.this.name
  virtual_network_name      = azurerm_virtual_network.spoke[each.key].name
  remote_virtual_network_id = azurerm_virtual_network.hub.id
  allow_forwarded_traffic   = true
}
