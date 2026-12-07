output "resource_group" {
  value = azurerm_resource_group.this.name
}

output "clusters" {
  description = "Endpoints de cada ARO. Credencial kubeadmin: az aro list-credentials -g <rg> -n <nome>."
  value = {
    for k, c in azurerm_redhat_openshift_cluster.this : k => {
      name        = c.name
      console_url = c.console_url
      api_url     = c.api_server_profile[0].url
      ingress_ip  = c.ingress_profile[0].ip_address
    }
  }
}

output "cluster_names" {
  value = join(" ", keys(var.clusters))
}

# aro_identity = managed: uma linha por cluster para o `az aro create` do
# scripts/01-azure-up.sh (bash 3, sem jq). Formato:
# chave|nome|subnet_master_id|subnet_worker_id|worker_vm|worker_count|master_vm|visibilidade|dominio
output "aro_cli_specs" {
  value = local.use_sp ? "" : join("\n", [
    for k, c in var.clusters : join("|", [
      k, "${var.prefix}-${k}", azurerm_subnet.master[k].id, azurerm_subnet.worker[k].id,
      c.worker_vm_size, tostring(c.worker_count), var.master_vm_size, var.api_visibility,
      "${replace(k, "-", "")}${random_string.suffix.result}",
    ])
  ])
}

output "acr_login_server" {
  value = azurerm_container_registry.this.login_server
}

output "acr_admin_username" {
  value = azurerm_container_registry.this.admin_username
}

output "acr_admin_password" {
  value     = azurerm_container_registry.this.admin_password
  sensitive = true
}

output "redis_host" {
  value = var.enable_managed_redis ? azurerm_managed_redis.this[0].hostname : ""
}

output "redis_port" {
  value = var.enable_managed_redis ? azurerm_managed_redis.this[0].default_database[0].port : 0
}

output "redis_password" {
  value     = var.enable_managed_redis ? azurerm_managed_redis.this[0].default_database[0].primary_access_key : ""
  sensitive = true
}
