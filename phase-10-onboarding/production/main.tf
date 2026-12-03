terraform {
  required_version = ">= 1.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.0"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = "32c1e551-2ca1-4005-800a-708959d57556"
}

resource "azurerm_resource_group" "aks" {
  name     = "rg-cloud-course-aks-prod"
  location = "Central India"
}

resource "azurerm_kubernetes_cluster" "main" {
  name                = "mercury-production"
  location            = azurerm_resource_group.aks.location
  resource_group_name = azurerm_resource_group.aks.name
  dns_prefix          = "production"
  # Minor only: AKS picks the newest 1.36 patch
  kubernetes_version = "1.36"

  azure_active_directory_role_based_access_control {
    admin_group_object_ids = ["5629a8e0-b8ca-421c-8185-765b4de0cecb"]
  }

  # Automatic upgrades,  patch level only for stability
  automatic_upgrade_channel = "patch"

  # Node OS auto-upgrade for security patches
  node_os_upgrade_channel = "NodeImage"

  # System node pool for critical Kubernetes components
  # Tainted with CriticalAddonsOnly so user workloads don't schedule here
  default_node_pool {
    name                         = "agentpool"
    node_count                   = 1
    vm_size                      = "Standard_D2s_v4"
    only_critical_addons_enabled = true # Adds CriticalAddonsOnly taint

    upgrade_settings {
      max_surge = "33%" # Microsoft recommended for production
    }
  }

  identity {
    type = "SystemAssigned"
  }

  network_profile {
    network_plugin     = "azure"
    network_policy     = "cilium"
    network_data_plane = "cilium"
  }

  key_vault_secrets_provider {
    secret_rotation_enabled = false
  }

  # Maintenance windows - schedule upgrades during low-traffic periods
  # Microsoft recommends at least 4 hours duration
  maintenance_window_auto_upgrade {
    frequency   = "Weekly"
    interval    = 1
    duration    = 4
    day_of_week = "Sunday"
    start_time  = "02:00"
    utc_offset  = "+00:00"
  }

  maintenance_window_node_os {
    frequency   = "Weekly"
    interval    = 1
    duration    = 4
    day_of_week = "Sunday"
    start_time  = "02:00"
    utc_offset  = "+00:00"
  }
}

# User node pool - for application workloads
# No taint, so pods schedule here by default
resource "azurerm_kubernetes_cluster_node_pool" "user" {
  name                  = "userpool"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.main.id
  vm_size               = "Standard_D2s_v5"
  node_count            = 1

  upgrade_settings {
    max_surge = "33%"
  }
}

## GitOps with Flux
# IMPORTANT: Register provider first: az provider register --namespace Microsoft.KubernetesConfiguration

resource "azurerm_kubernetes_cluster_extension" "flux" {
  name           = "mercury-flux"
  cluster_id     = azurerm_kubernetes_cluster.main.id
  extension_type = "microsoft.flux"

  # The system pool has the CriticalAddonsOnly taint, so Flux needs a user node
  depends_on = [azurerm_kubernetes_cluster_node_pool.user]
}

resource "azurerm_kubernetes_flux_configuration" "main" {
  name       = "mercury-system"
  cluster_id = azurerm_kubernetes_cluster.main.id
  namespace  = "flux-system"

  # Public repo: Flux reads it over HTTPS, no deploy key needed
  git_repository {
    url             = "https://github.com/AzirisDev/mercury-workflows.git"
    reference_type  = "branch"
    reference_value = "main"
  }

  kustomizations {
    name                       = "infra-controllers"
    path                       = "./phase-5-gitops/mercury-gitops/infrastructure/controllers/production"
    sync_interval_in_seconds   = 300
    garbage_collection_enabled = true
  }

  kustomizations {
    name                       = "infra-configs"
    path                       = "./phase-5-gitops/mercury-gitops/infrastructure/configs/production"
    sync_interval_in_seconds   = 300
    depends_on                 = ["infra-controllers"]
    garbage_collection_enabled = true
  }

  # Barman Cloud plugin needs cert-manager (infra-configs) ready;
  # apps need the plugin for database backups
  kustomizations {
    name                       = "cnpg-plugin"
    path                       = "./phase-5-gitops/mercury-gitops/infrastructure/cnpg-plugin/production"
    sync_interval_in_seconds   = 300
    depends_on                 = ["infra-configs"]
    garbage_collection_enabled = true
  }

  # Phase 9: Monitoring kustomizations
  kustomizations {
    name                       = "monitoring-controllers"
    path                       = "./phase-5-gitops/mercury-gitops/monitoring/controllers/production"
    sync_interval_in_seconds   = 300
    depends_on                 = ["infra-controllers"]
    garbage_collection_enabled = true

    # grafana-secrets SecretProviderClass uses ${KEYVAULT_NAME} / ${AKS_KEYVAULT_IDENTITY_CLIENT_ID} / ${AZURE_TENANT_ID}
    post_build {
      substitute = {
        KEYVAULT_NAME                   = azurerm_key_vault.mercury_vault.name
        AZURE_TENANT_ID                 = data.azurerm_client_config.current.tenant_id
        AKS_KEYVAULT_IDENTITY_CLIENT_ID = azurerm_kubernetes_cluster.main.key_vault_secrets_provider[0].secret_identity[0].client_id
      }
    }
  }

  kustomizations {
    name                     = "monitoring-configs"
    path                     = "./phase-5-gitops/mercury-gitops/monitoring/configs/production"
    sync_interval_in_seconds = 300
    # Not monitoring-controllers: these are plain ConfigMaps (Grafana alerting).
    # A bad one crashes Grafana -> HelmRelease fails -> controllers not ready,
    # which would block the very fix that lives here (deadlock).
    depends_on                 = ["infra-controllers"]
    garbage_collection_enabled = true
  }

  kustomizations {
    name                       = "apps"
    path                       = "./phase-5-gitops/mercury-gitops/apps/production"
    sync_interval_in_seconds   = 300
    depends_on                 = ["cnpg-plugin"]
    garbage_collection_enabled = true

    post_build {
      substitute = {
        KEYVAULT_NAME                   = azurerm_key_vault.mercury_vault.name
        AZURE_TENANT_ID                 = data.azurerm_client_config.current.tenant_id
        AKS_KEYVAULT_IDENTITY_CLIENT_ID = azurerm_kubernetes_cluster.main.key_vault_secrets_provider[0].secret_identity[0].client_id
      }
    }
  }

  scope = "cluster"

  depends_on = [azurerm_kubernetes_cluster_extension.flux]
}

## Key Vault

data "azurerm_client_config" "current" {}

resource "random_string" "kv_suffix" {
  length  = 4
  special = false
  upper   = false
}

resource "azurerm_key_vault" "mercury_vault" {
  name                = "kv-mercury-prod-${random_string.kv_suffix.result}"
  location            = azurerm_resource_group.aks.location
  resource_group_name = azurerm_resource_group.aks.name
  tenant_id           = data.azurerm_client_config.current.tenant_id
  sku_name            = "standard"

  soft_delete_retention_days = 7
  purge_protection_enabled   = false

  rbac_authorization_enabled = true
  depends_on                 = [azurerm_kubernetes_cluster.main]
}

resource "azurerm_role_assignment" "kv_admin" {
  scope                = azurerm_key_vault.mercury_vault.id
  role_definition_name = "Key Vault Administrator"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_role_assignment" "aks_keyvault_secrets_provider" {
  scope                = azurerm_key_vault.mercury_vault.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_kubernetes_cluster.main.key_vault_secrets_provider[0].secret_identity[0].object_id
}

## Grafana admin password (for monitoring)

resource "random_password" "grafana_admin" {
  length  = 24
  special = false

  lifecycle {
    ignore_changes = all
  }
}

resource "azurerm_key_vault_secret" "grafana_admin_password" {
  name         = "grafana-admin-password"
  value        = random_password.grafana_admin.result
  key_vault_id = azurerm_key_vault.mercury_vault.id

  depends_on = [azurerm_role_assignment.kv_admin]
}

resource "azurerm_key_vault_secret" "grafana_admin_user" {
  name         = "grafana-admin-user"
  value        = "admin"
  key_vault_id = azurerm_key_vault.mercury_vault.id

  depends_on = [azurerm_role_assignment.kv_admin]
}

## Grafana Telegram credentials (dummy values; set the real token with az keyvault secret set)

resource "azurerm_key_vault_secret" "grafana_telegram_bot_token" {
  name         = "grafana-telegram-bot-token"
  value        = "DEMO:dummy-bot-token-replace-me"
  key_vault_id = azurerm_key_vault.mercury_vault.id

  lifecycle {
    ignore_changes = [value]
  }

  depends_on = [azurerm_role_assignment.kv_admin]
}

resource "azurerm_key_vault_secret" "grafana_telegram_chat_id" {
  name         = "grafana-telegram-chat-id"
  value        = "000000000"
  key_vault_id = azurerm_key_vault.mercury_vault.id

  lifecycle {
    ignore_changes = [value]
  }

  depends_on = [azurerm_role_assignment.kv_admin]
}
