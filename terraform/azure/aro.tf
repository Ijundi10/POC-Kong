# Azure Red Hat OpenShift -- o "ARO do Marketplace da Azure" citado pelo
# banco. Cada cluster ja nasce multi-zona: em regioes com Availability Zones
# o ARO espalha os 3 masters e os workers pelas zonas 1/2/3.
#
# Identidade (var.aro_identity):
#  - managed (padrao): managed identities (GA desde 02/2026). O cluster NAO e
#    criado aqui: o azurerm 4.x so suporta service principal no recurso do
#    ARO. O scripts/01-azure-up.sh cria com `az aro create
#    --enable-managed-identity`, usando o output aro_cli_specs. Nao precisa
#    de permissao de app registration no Entra ID nem de secret.
#  - service_principal: SP dedicada do cluster, criada aqui ou passada por um
#    administrador (aro_sp_client_id/secret).
# Nos dois casos o SP do Resource Provider do ARO ("Azure Red Hat OpenShift
# RP", app id fixo) precisa de Network Contributor na VNet; sem isso o
# deploy falha depois de ~30 min.

data "azuread_client_config" "current" {}

data "azuread_service_principal" "aro_rp" {
  client_id = "f1dd0a37-89c6-4e07-bcd1-ffd3d43d8875"
}

locals {
  use_sp    = var.aro_identity == "service_principal"
  create_sp = local.use_sp && var.aro_sp_client_id == ""
  # one(): null quando o recurso tem count 0 (evita indice invalido).
  sp_client_id     = local.create_sp ? one(azuread_application.aro[*].client_id) : var.aro_sp_client_id
  sp_client_secret = local.create_sp ? one(azuread_service_principal_password.aro[*].value) : var.aro_sp_client_secret
  sp_object_id     = local.create_sp ? one(azuread_service_principal.aro[*].object_id) : one(data.azuread_service_principal.aro_existing[*].object_id)
}

data "azuread_service_principal" "aro_existing" {
  count     = local.use_sp && !local.create_sp ? 1 : 0
  client_id = var.aro_sp_client_id
}

resource "azuread_application" "aro" {
  count        = local.create_sp ? 1 : 0
  display_name = "sp-${var.prefix}-aro"
  owners       = [data.azuread_client_config.current.object_id]
}

resource "azuread_service_principal" "aro" {
  count     = local.create_sp ? 1 : 0
  client_id = azuread_application.aro[0].client_id
  owners    = [data.azuread_client_config.current.object_id]
}

resource "azuread_service_principal_password" "aro" {
  count                = local.create_sp ? 1 : 0
  service_principal_id = azuread_service_principal.aro[0].id
}

resource "azurerm_role_assignment" "aro_sp_network" {
  for_each             = local.use_sp ? var.clusters : {}
  scope                = azurerm_virtual_network.spoke[each.key].id
  role_definition_name = "Network Contributor"
  principal_id         = local.sp_object_id
}

resource "azurerm_role_assignment" "aro_rp_network" {
  for_each             = var.clusters
  scope                = azurerm_virtual_network.spoke[each.key].id
  role_definition_name = "Network Contributor"
  principal_id         = data.azuread_service_principal.aro_rp.object_id
}

resource "azurerm_redhat_openshift_cluster" "this" {
  for_each            = local.use_sp ? var.clusters : {}
  name                = "${var.prefix}-${each.key}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.this.name
  tags                = var.tags

  cluster_profile {
    # Dominio SEM ponto => o ARO cria <dominio>.<regiao>.aroapp.io com DNS
    # gerenciado (nao precisa de zona DNS propria).
    domain      = "${replace(each.key, "-", "")}${random_string.suffix.result}"
    version     = var.aro_version
    pull_secret = var.aro_pull_secret != "" ? var.aro_pull_secret : null
    # managed_resource_group_name fica implicito (aro-<dominio>)
  }

  network_profile {
    pod_cidr     = "10.128.0.0/14"
    service_cidr = "172.30.0.0/16"
  }

  main_profile {
    vm_size   = var.master_vm_size
    subnet_id = azurerm_subnet.master[each.key].id
  }

  worker_profile {
    vm_size      = each.value.worker_vm_size
    disk_size_gb = 128
    node_count   = each.value.worker_count
    subnet_id    = azurerm_subnet.worker[each.key].id
  }

  api_server_profile {
    visibility = var.api_visibility
  }

  ingress_profile {
    visibility = var.api_visibility
  }

  service_principal {
    client_id     = local.sp_client_id
    client_secret = local.sp_client_secret
  }

  depends_on = [
    azurerm_role_assignment.aro_sp_network,
    azurerm_role_assignment.aro_rp_network,
  ]

  timeouts {
    create = "120m"
    delete = "90m"
  }
}
