terraform {
  required_version = ">= 1.6.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    # Creates the Azure Multicloud Interconnect circuit in interconnect_mode
    # "create". azurerm cannot: its sku.tier validator only accepts
    # Basic/Local/Premium/Standard and rejects MultiCloud outright.
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.0"
    }
    # GCP landing zone plus the Partner Cross-Cloud Interconnect transport
    # (google_network_connectivity_transport).
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.4"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
    # Destroy-order delay between the GCP transport and the Azure circuit.
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
  }
}
