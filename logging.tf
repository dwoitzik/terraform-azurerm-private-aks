# ==========================================
# Diagnostic settings (opt-in)
# ==========================================

# Azure keeps resource logs only once a diagnostic setting routes them
# somewhere. Without var.log_analytics_workspace_id there is no record of who
# called the Kubernetes API, read a secret or pulled an image.
resource "azurerm_monitor_diagnostic_setting" "aks" {
  count = var.log_analytics_workspace_id == null ? 0 : 1

  name                       = "diag-aks"
  target_resource_id         = azurerm_kubernetes_cluster.this.id
  log_analytics_workspace_id = var.log_analytics_workspace_id

  # kube-audit-admin leaves out get and list requests. The full kube-audit
  # category is far larger; add it yourself if you need read access logged.
  enabled_log {
    category = "kube-audit-admin"
  }

  enabled_log {
    category = "kube-apiserver"
  }

  enabled_log {
    category = "kube-controller-manager"
  }

  enabled_log {
    category = "guard"
  }

  metric {
    category = "AllMetrics"
  }
}

resource "azurerm_monitor_diagnostic_setting" "acr" {
  count = var.deploy_acr && var.log_analytics_workspace_id != null ? 1 : 0

  name                       = "diag-acr"
  target_resource_id         = azurerm_container_registry.this[0].id
  log_analytics_workspace_id = var.log_analytics_workspace_id

  enabled_log {
    category = "ContainerRegistryLoginEvents"
  }

  enabled_log {
    category = "ContainerRegistryRepositoryEvents"
  }

  metric {
    category = "AllMetrics"
  }
}

resource "azurerm_monitor_diagnostic_setting" "kv" {
  count = var.deploy_key_vault && var.log_analytics_workspace_id != null ? 1 : 0

  name                       = "diag-kv"
  target_resource_id         = azurerm_key_vault.this[0].id
  log_analytics_workspace_id = var.log_analytics_workspace_id

  enabled_log {
    category = "AuditEvent"
  }

  metric {
    category = "AllMetrics"
  }
}
