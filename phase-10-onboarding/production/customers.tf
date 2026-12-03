## Customer Onboarding
# Add a customer name to this list to provision their entire infrastructure
# Terraform will create: storage container, Key Vault secrets, and GitOps manifests

locals {
  # Add new customers here - just add a name to the list!
  customers = toset([
    "customer1",
  ])

  # Configuration shared across all customers
  environment = "production"
  domain      = "mercury-prod.azimsattykov.org"
  # Relative to this folder, so it works in any clone on any machine
  gitops_repo_path = "${path.root}/../../phase-5-gitops/mercury-gitops"

  # Sorted customer list for consistent ordering in kustomization
  customers_sorted = sort(tolist(local.customers))
}

# Create all customer resources using for_each
module "customer" {
  source   = "../modules/customer-onboarding"
  for_each = local.customers

  # Customer identifier
  customer_name = each.key
  environment   = local.environment

  # Azure resources (from this phase)
  key_vault_id                              = azurerm_key_vault.mercury_vault.id
  storage_account_id                        = azurerm_storage_account.cnpg_backups.id
  storage_account_name                      = azurerm_storage_account.cnpg_backups.name
  storage_account_primary_connection_string = azurerm_storage_account.cnpg_backups.primary_connection_string

  # Key Vault CSI configuration
  keyvault_name                   = azurerm_key_vault.mercury_vault.name
  keyvault_tenant_id              = data.azurerm_client_config.current.tenant_id
  aks_keyvault_identity_client_id = azurerm_kubernetes_cluster.main.key_vault_secrets_provider[0].secret_identity[0].client_id

  # GitOps
  gitops_repo_path = local.gitops_repo_path
  domain           = local.domain

  # Sizing: one database instance per customer, so a single user node has disk room
  db_instances = 1
  n8n_version  = "2.43.6"
  # db_storage_size  = "1Gi"
  # n8n_storage_size = "1Gi"

  depends_on = [azurerm_role_assignment.kv_admin]
}

# Generate the production kustomization that includes all customers
resource "local_file" "production_kustomization" {
  filename = "${local.gitops_repo_path}/apps/production/kustomization.yaml"
  content  = <<-YAML
    apiVersion: kustomize.config.k8s.io/v1beta1
    kind: Kustomization
    resources:
    %{for customer in local.customers_sorted~}
      - ${customer}
    %{endfor~}
  YAML

  depends_on = [module.customer]
}
