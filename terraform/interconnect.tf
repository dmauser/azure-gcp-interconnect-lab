##############################################################################
# Multicloud-managed interconnect (interconnect_mode = "create" only)
#
# Creates the transport itself: the Azure Multicloud Interconnect circuit and
# the paired GCP Partner Cross-Cloud Interconnect transport. Everything here is
# count-gated, so the default "existing" mode produces zero resources in this
# file.
#
# Azure-first handshake:
#
#   azapi_resource.mci                     Azure mints an activationKey for the
#            |                             circuit, scoped to
#            |                             properties.partnerAccountId
#            | activationKey (sensitive: it authorises the pairing)
#            v
#   google_network_connectivity_transport  GCP redeems the key against the
#            |                             azure-eastus remote transport
#            |                             profile, pairing the two clouds
#            | peering_network
#            v
#   google_compute_network_peering         (gcp.tf) lab VPC <-> the transport's
#                                          Google-managed peering network
#
# properties.partnerAccountId is REQUIRED on the create call and is what makes
# the Azure-first direction work at all. Omit it and the PUT is rejected with:
#
#   MultiCloudCircuitActivationKeyOrPartnerAccountIdMissing
#
# The two inputs select the direction of the handshake, and are mutually
# exclusive:
#
#   partnerAccountId -> Azure-first. Azure mints a key for that GCP project.
#                       This is the flow the lab uses.
#   activationKey    -> GCP-first. The transport minted the key
#                       (generated_activation_key) and Azure redeems it.
##############################################################################

# The Azure side. azurerm cannot express this: its sku.tier validator accepts
# only Basic/Local/Premium/Standard and rejects MultiCloud before any API call,
# so the raw ARM surface is the only route.
resource "azapi_resource" "mci" {
  count = var.interconnect_mode == "create" ? 1 : 0

  type      = "Microsoft.Network/expressRouteCircuits@${var.azure_mci_api_version}"
  name      = "erc-${var.prefix}-gcp"
  parent_id = azurerm_resource_group.lab.id

  # The hub region, not the resource group's region: the circuit sits in the
  # region that matches its peering location.
  location = var.azure_hub_location

  # The MultiCloud tier is a preview construct absent from the provider's
  # embedded ARM schema, which would otherwise reject a valid body at plan time.
  schema_validation_enabled = false

  body = {
    sku = {
      name   = "MultiCloud_MeteredData"
      tier   = "MultiCloud"
      family = "MeteredData"
    }
    properties = {
      allowClassicOperations = false

      # Scopes the minted activationKey to the GCP side. Required -- see the
      # header block. It sits at the properties level, NOT inside
      # serviceProviderProperties.
      partnerAccountId = local.azure_partner_account_id

      serviceProviderProperties = {
        # As listed by `az network express-route list-service-providers`:
        # the Multicloud Interconnect provider entry for Google Cloud is "GCP".
        serviceProviderName = "GCP"
        peeringLocation     = var.interconnect_peering_location
        bandwidthInMbps     = var.interconnect_bandwidth_mbps
      }
    }
  }

  # These tags are not decoration. The portal uses them to surface the circuit
  # under Multicloud Interconnect rather than as a plain ExpressRoute circuit.
  tags = merge(local.tags, {
    MultiCloudCircuit  = "true"
    MultiCloudProvider = "GCP"
    MultiCloudRegion   = var.interconnect_peering_location
  })

  # activationKey is only returned on api-version 2025-09-01 and later. See the
  # azure_mci_api_version variable for why lowering it fails silently.
  response_export_values = [
    "properties.activationKey",
    "properties.serviceProviderProvisioningState",
  ]

  # Deleting the GCP transport makes Azure deprovision the circuit
  # asynchronously. A circuit DELETE issued during that window fails with
  # ConflictError "The current operation could not be executed because it is
  # already in progress." -- observed live on the first teardown. Retry it.
  retry = {
    error_message_regex = [
      "ConflictError",
      "already in progress",
    ]
    interval_seconds     = 30
    max_interval_seconds = 120
  }

  timeouts {
    create = "60m"
    delete = "60m"
  }
}

# Destroy-order buffer between the transport and the circuit. The transport
# depends on this, and this depends on the circuit, so on destroy Terraform
# deletes the transport, waits destroy_duration while Azure finishes the
# asynchronous deprovision that triggers, and only then deletes the circuit.
# The retry block above remains the backstop if the deprovision runs longer.
resource "time_sleep" "mci_deprovision" {
  count = var.interconnect_mode == "create" ? 1 : 0

  destroy_duration = "180s"

  depends_on = [azapi_resource.mci]
}

# The GCP side of the pair. The transport is GCP's attach point for Partner
# Cross-Cloud Interconnect; it lands in a Google-managed peering network that
# gcp.tf then peers the lab VPC with.
resource "google_network_connectivity_transport" "lab" {
  count = var.interconnect_mode == "create" ? 1 : 0

  name        = "tr-${var.prefix}-azure"
  region      = var.gcp_region
  description = "Azure to GCP multicloud interconnect ${var.prefix}"

  remote_profile = "https://networkconnectivity.googleapis.com/v1/projects/${var.gcp_project_id}/locations/${var.gcp_region}/remoteTransportProfiles/${var.gcp_remote_transport_profile}"

  # Redeeming Azure's key is what pairs the clouds. Bandwidth is carried
  # inside the key, so it is not set here.
  provided_activation_key = one(azapi_resource.mci[*].output.properties.activationKey)

  # The lab VPC. Immutable: changing it replaces the transport.
  network = google_compute_network.lab.id

  # Prefixes GCP advertises to Azure across the interconnect.
  advertised_routes = [var.gcp_vpc_cidr]

  stack_type = "IPV4_ONLY"

  timeouts {
    create = "60m"
    delete = "60m"
  }

  depends_on = [google_project_service.lab, time_sleep.mci_deprovision]
}

# Pairing is asynchronous. The transport create returns once GCP accepts the
# key; the Azure circuit then sits at serviceProviderProvisioningState
# "Provisioning" while the two providers wire the cross-connect up. Building
# the ExpressRoute connection inside that window fails with:
#
#   ServiceProviderNotProvisioned
#
# depends_on alone does NOT fix it -- that only orders the API calls. This data
# source re-reads the circuit *after* GCP has redeemed the key, so the
# precondition on azurerm_virtual_network_gateway_connection.ergw can fail with
# an actionable message instead of an opaque ARM error; a re-apply a few
# minutes later then completes the lab.
#
# Why not a local-exec waiter: `az ... wait --custom` exits 0 on timeout, and on
# Windows Terraform shells out through `cmd /C`, which corrupts the JMESPath
# quoting -- so the "wait" can silently become a no-op that reports success.
# A precondition cannot be silently wrong.
data "azapi_resource" "mci_state" {
  count = var.interconnect_mode == "create" ? 1 : 0

  type        = "Microsoft.Network/expressRouteCircuits@${var.azure_mci_api_version}"
  resource_id = one(azapi_resource.mci[*].id)

  response_export_values = ["properties.serviceProviderProvisioningState"]

  # Forces the read to happen after the key has been redeemed, not at plan time.
  depends_on = [google_network_connectivity_transport.lab]
}
