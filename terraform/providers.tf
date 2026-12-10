provider "azurerm" {
  # Subscription and tenant are pinned so a stray `az account set` cannot
  # retarget the deployment at the wrong subscription.
  subscription_id = var.azure_subscription_id
  tenant_id       = var.azure_tenant_id

  features {
    virtual_machine {
      delete_os_disk_on_deletion = true
    }
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
}

provider "azapi" {
  subscription_id = var.azure_subscription_id
  tenant_id       = var.azure_tenant_id
}

# Pinned to an explicit project for the same reason: a stray
# `gcloud config set project` must not retarget the lab. Credentials come from
# Application Default Credentials (scripts/gcp-login.ps1).
provider "google" {
  project = var.gcp_project_id
  region  = var.gcp_region

  default_labels = local.gcp_labels
}
