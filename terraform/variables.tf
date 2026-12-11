##############################################################################
# Naming / tagging
##############################################################################

variable "prefix" {
  description = "Prefix applied to every resource name."
  type        = string
  default     = "mcilab"
}

variable "azure_resource_group_name" {
  description = "Azure resource group for the lab. Null derives rg-<prefix>-gcp (rg-mcilab-gcp), named for the cloud it connects to so it cannot collide with other mcilab labs (e.g. the Azure<->AWS one, which uses rg-<prefix>-aws or, on older builds, rg-<prefix>-azure) in the same subscription. Labs built before this variable existed used rg-<prefix>-azure: pin that here to keep them from being replaced."
  type        = string
  default     = null
}

variable "tags" {
  description = "Extra tags merged into the default tag set on both clouds."
  type        = map(string)
  default     = {}
}

##############################################################################
# Lab mode
##############################################################################

variable "interconnect_mode" {
  description = <<-EOT
    Where the multicloud-managed interconnect itself comes from. This is a
    DIFFERENT layer from create_interconnect, and the distinction matters:

      interconnect_mode   - who owns the CIRCUIT PAIR (Azure MCI circuit +
                            GCP Partner Cross-Cloud Interconnect transport).
                            The transport itself.
      create_interconnect - whether this lab ATTACHES to that transport
                            (ER connection + GCP VPC Network Peering to the
                            transport's peering network).

    "existing" (default) - bring your own. You already created the Azure
        Multicloud Interconnect circuit and its paired GCP transport, by hand
        or otherwise. Supply express_route_circuit_id and gcp_transport_name.
        Terraform never creates or destroys them.

    "create" - Terraform builds the pair for you, Azure-first:
        1. azapi creates the Azure MultiCloud circuit (serviceProviderName
           "GCP") and reads back the activation key Azure mints for it.
        2. google_network_connectivity_transport redeems that activation key
           against the matching remote transport profile, which is what
           actually pairs the two clouds.

    COST WARNING: "create" is not free. Azure MCI carries no Azure service or
    egress charge during preview, but the GCP transport is billed on the
    Google Cloud side at the requested bandwidth. "existing" stays the default
    so a first `terraform apply` can never quietly provision a billed 1 Gbps
    transport.
  EOT
  type        = string
  default     = "existing"

  validation {
    condition     = contains(["existing", "create"], var.interconnect_mode)
    error_message = "interconnect_mode must be either \"existing\" or \"create\"."
  }
}

variable "create_interconnect" {
  description = <<-EOT
    Whether Terraform builds the two resources that actually join the clouds:
    the Azure ExpressRoute connection and the GCP VPC Network Peering from
    the lab VPC to the transport's Google-managed peering network.

    true  - build everything, end to end. The lab is live after one apply.

    false - "demo mode". Build both landing zones and the ExpressRoute gateway,
            but leave the clouds unjoined, so cross-cloud ping fails. Flip this
            to true and re-apply to complete the link in front of an audience.

    Demo mode still builds the ExpressRoute gateway, because that is the slow
    resource (~25 min) and nobody wants to watch it. What remains is the
    interesting part: the connection (~13 min) and the VPC peering.
  EOT
  type        = bool
  default     = true
}

##############################################################################
# Azure
##############################################################################

variable "azure_subscription_id" {
  description = <<-EOT
    Azure subscription that will own the lab AND that owns the existing
    Multicloud Interconnect circuit. No default on purpose: run
    scripts/00-configure to detect it and write terraform.tfvars.
  EOT
  type        = string
}

variable "azure_tenant_id" {
  description = <<-EOT
    Entra ID tenant of the subscription above. Leave null to let the azurerm
    provider infer it from your current az login.
  EOT
  type        = string
  default     = null
}

variable "azure_location" {
  description = <<-EOT
    Azure region for the SPOKE VNet and the Linux VM.

    This does NOT have to match the gateway region, and often cannot. Some
    subscriptions report every VM SKU as NotAvailableForSubscription at Location
    scope in the gateway's region, which is what forced the hub/spoke split
    here. Check before you change it:

      az vm list-skus -l <region> --size Standard_B1s --output table

    The ExpressRoute gateway cannot live here; see azure_hub_location.
  EOT
  type        = string
  default     = "eastus2"
}

variable "azure_hub_location" {
  description = <<-EOT
    Azure region for the HUB VNet and the ExpressRoute gateway.

    The lab circuit is a MultiCloud-tier circuit, which the platform treats as a
    LOCAL ExpressRoute circuit. A Local circuit can only be connected to the one
    designated Azure region for its peering location -- "useast" maps to East US.
    Connecting a gateway from any other region fails with:

      InvalidParameter: your circuit in useast cannot be connected to <region>
      on a Local circuit.

    MultiCloud tier has no Standard/Premium upgrade path, so this MUST be the
    region that matches your circuit's serviceProviderProperties.peeringLocation.
    scripts/00-configure reads that off the circuit and sets this for you.
    Gateways are not virtual machines, so a subscription's VM SKU restriction in
    this region does not apply here.
  EOT
  type        = string
  default     = "eastus"
}

variable "express_route_circuit_id" {
  description = <<-EOT
    Resource ID of an EXISTING Azure Multicloud Interconnect circuit.
    Passed as a plain string rather than looked up with a data source because
    the MultiCloud SKU tier is a preview construct.

    REQUIRED when interconnect_mode = "existing"; this lab then never creates or
    destroys the circuit. IGNORED when interconnect_mode = "create", where the
    circuit is built by azapi instead.

    No default on purpose: scripts/00-configure discovers it for you.
  EOT
  type        = string
  default     = null
}

variable "azure_vnet_cidr" {
  description = <<-EOT
    Spoke VNet address space (holds the Linux VM). Must not overlap the hub VNet,
    because the two are peered. Kept inside 10.100.0.0/16 so the GCP firewall
    rule and the Azure/GCP non-overlap guardrail need no special casing.
  EOT
  type        = string
  default     = "10.100.1.0/24"
}

variable "azure_vm_subnet_cidr" {
  description = "Azure workload subnet, inside azure_vnet_cidr."
  type        = string
  default     = "10.100.1.0/24"
}

variable "azure_hub_vnet_cidr" {
  description = <<-EOT
    Hub VNet address space (holds only the GatewaySubnet). Must not overlap the
    spoke VNet.
  EOT
  type        = string
  default     = "10.100.0.0/24"
}

variable "azure_supernet_cidr" {
  description = <<-EOT
    Supernet covering both the hub and spoke VNets. Used for the GCP firewall
    rule and the Azure/GCP overlap guardrail, so adding another Azure spoke
    inside this range needs no GCP-side change. ExpressRoute still
    advertises the individual VNet prefixes, not this supernet.
  EOT
  type        = string
  default     = "10.100.0.0/16"
}

variable "azure_gateway_subnet_cidr" {
  description = "GatewaySubnet, inside azure_hub_vnet_cidr. /27 is the documented minimum for an ExpressRoute gateway."
  type        = string
  default     = "10.100.0.0/27"
}

variable "azure_ergw_sku" {
  description = <<-EOT
    ExpressRoute virtual network gateway SKU. Standard is the cheapest
    ExpressRoute-capable SKU (~USD 0.19/hr, indicative) and is ~85% of the Azure-side cost.
  EOT
  type        = string
  default     = "Standard"
}

variable "azure_vm_size" {
  description = "Azure VM size. Standard_B1s is the cheapest burstable size with 1 GB RAM."
  type        = string
  default     = "Standard_B1s"
}

variable "azure_vm_admin_username" {
  description = "Admin username on the Azure VM."
  type        = string
  default     = "azureuser"
}

variable "azure_auto_shutdown_time" {
  description = "Daily auto-shutdown time for the Azure VM (HHmm, 24h). Set to null to disable."
  type        = string
  default     = "2000"
}

variable "azure_auto_shutdown_timezone" {
  description = "Windows timezone name for the auto-shutdown schedule."
  type        = string
  default     = "Central Standard Time"
}

##############################################################################
# GCP
##############################################################################

variable "gcp_project_id" {
  description = <<-EOT
    Google Cloud project that will own the lab VPC, the VM and (in
    interconnect_mode = "create") the Partner Cross-Cloud Interconnect
    transport. Pinned on the google provider so a stray
    `gcloud config set project` cannot retarget the lab. No default on
    purpose: scripts/00-configure detects it from gcloud.
  EOT
  type        = string
}

variable "gcp_region" {
  description = <<-EOT
    GCP region hosting the lab subnet, the VM and the transport. Must be the
    region local to the interconnect: the azure-eastus remote transport
    profile lives in us-east4 (Ashburn), facing Azure's "useast" peering
    location.
  EOT
  type        = string
  default     = "us-east4"
}

variable "gcp_zone" {
  description = "GCP zone for the VM, inside gcp_region."
  type        = string
  default     = "us-east4-a"
}

variable "gcp_transport_name" {
  description = <<-EOT
    Name of an EXISTING Partner Cross-Cloud Interconnect transport
    (networkconnectivity.googleapis.com) in gcp_region, already paired with
    express_route_circuit_id.

    REQUIRED when interconnect_mode = "existing"; the lab reads its
    peeringNetwork and peers the lab VPC to it, but never creates or destroys
    the transport. Discover it with scripts/01-discover.

    IGNORED when interconnect_mode = "create", where the transport is created.
  EOT
  type        = string
  default     = null
}

variable "gcp_transport_peering_network" {
  description = <<-EOT
    peeringNetwork of the EXISTING transport -- the Google-managed VPC the lab
    VPC peers with (projects/<tenant-project>/global/networks/<name>).
    hashicorp/google has no data source for transports, so this is supplied
    rather than looked up; scripts/00-configure fills it in. REQUIRED when
    interconnect_mode = "existing" and create_interconnect = true.
  EOT
  type        = string
  default     = null
}

variable "gcp_remote_transport_profile" {
  description = <<-EOT
    Remote transport profile ID (the far-side cloud + region the transport
    lands on). List them with:

      gcloud network-connectivity transports remote-profiles list \
        --region=us-east4

    "azure-eastus" pairs with Azure peering location "useast". Only used when
    interconnect_mode = "create".
  EOT
  type        = string
  default     = "azure-eastus"
}

variable "azure_partner_account_id" {
  description = <<-EOT
    Value Azure stores as the circuit's partnerAccountId -- the identifier of
    the GCP side it will be paired with. Leave null to use gcp_project_id
    (the GCP project ID, which is what pairs successfully in practice).
    Only used when interconnect_mode = "create".
  EOT
  type        = string
  default     = null
}

variable "gcp_vpc_cidr" {
  description = <<-EOT
    Aggregate GCP address space. GCP VPCs are global and have no CIDR of their
    own, so this is a planning range: the subnet must sit inside it, it must
    not overlap azure_supernet_cidr, and it is the prefix the transport
    advertises to Azure.
  EOT
  type        = string
  default     = "10.200.0.0/16"
}

variable "gcp_subnet_cidr" {
  description = "GCP workload subnet in gcp_region, inside gcp_vpc_cidr."
  type        = string
  default     = "10.200.1.0/24"
}

variable "gcp_machine_type" {
  description = "Compute Engine machine type. e2-micro is the cheapest general-purpose shape."
  type        = string
  default     = "e2-micro"
}

variable "gcp_vm_admin_username" {
  description = "Linux user the generated SSH key is authorised for on the GCE VM."
  type        = string
  default     = "gcpuser"
}

##############################################################################
# interconnect_mode = "create" only
##############################################################################

variable "interconnect_bandwidth_mbps" {
  description = <<-EOT
    Bandwidth of the interconnect pair, in Mbps. Azure Multicloud Interconnect
    and the azure-eastus remote transport profile both offer 1 Gbps only
    during preview, so 1000 is the sole safe value today. Billed on the GCP
    side. Only used when interconnect_mode = "create".
  EOT
  type        = number
  default     = 1000
}

variable "interconnect_peering_location" {
  description = <<-EOT
    Interconnect peering location, as Azure names it (for example "useast").
    This is NOT an Azure region: it selects the physical facility where the two
    clouds meet, and it is what forces azure_hub_location, because a MultiCloud
    circuit behaves as a LOCAL circuit and only accepts a gateway from the one
    matching region. Only used when interconnect_mode = "create".
  EOT
  type        = string
  default     = "useast"
}

variable "azure_mci_api_version" {
  description = <<-EOT
    ARM API version used to create and read the MultiCloud circuit.

    Do not lower this without checking. The circuit's activationKey property --
    the token that pairs Azure with GCP -- is simply ABSENT from the response on
    2025-05-01 and earlier. It is not empty, it is not an error: the field is not
    returned at all, so the GCP side would be handed a null and the pairing would
    fail with no obvious cause. 2025-09-01 is the earliest version that returns it;
    2026-05-01 (the default) was verified to return it and the circuit routeTable.
  EOT
  type        = string
  default     = "2026-05-01"
}

##############################################################################
# Access
##############################################################################

variable "my_public_ip" {
  description = <<-EOT
    Your public IP in CIDR form (e.g. 203.0.113.4/32) for the SSH allow rules.
    Leave null to auto-detect via https://ifconfig.me/ip.
  EOT
  type        = string
  default     = null
}

variable "ssh_public_key" {
  description = <<-EOT
    Existing SSH public key material to authorise on both VMs.
    Leave null to generate a lab-scoped RSA 4096 key into ../ssh/.
  EOT
  type        = string
  default     = null
}

##############################################################################
# Tuning
##############################################################################

variable "mtu" {
  description = <<-EOT
    MTU applied to both VMs. ExpressRoute supports a maximum TCP/UDP payload of
    1400 bytes and does not support fragmentation, so 1400 avoids PMTU blackholes.
  EOT
  type        = number
  default     = 1400
}

##############################################################################
# Observability
##############################################################################

variable "enable_observability" {
  description = <<-EOT
    Create the VNet flow log, Log Analytics workspace and Network Watcher
    Connection Monitor. Set false to run the lab as a pure connectivity test
    with no ingestion cost.
  EOT
  type        = bool
  default     = true
}

variable "enable_flow_logs" {
  description = <<-EOT
    Create the VNet flow log and its storage account. Requires
    enable_observability = true.

    Defaults to FALSE because flow logs write to blob storage using SHARED KEY
    authentication, and many subscriptions deny that through Azure Policy
    ("Storage accounts should prevent shared key access").

    Where that policy uses a DENY effect, the storage account cannot be created
    and the apply fails outright. Where it uses a MODIFY effect -- as in this
    lab's tenant -- the create SUCCEEDS with allowSharedKeyAccess silently
    rewritten to false, and the breakage only appears later as:

      403 KeyBasedAuthenticationNotPermitted

    azurerm_storage_account.flowlogs carries a SecurityControl=Ignore tag that
    exempts it from the Modify-effect policy, which is what makes this switch
    usable here. That tag is a Microsoft-internal convention, not a documented
    Azure feature, and has no effect in tenants that do not look for it.

    There is no Entra-only alternative for flow logs today. Set this to true
    only if shared key access is permitted -- or exemptible -- in your
    subscription. Leaving it false still gives you the Log Analytics workspace
    and the Connection Monitor, which is the part that actually proves the
    cross-cloud path.
  EOT
  type        = bool
  default     = false
}

variable "enable_traffic_analytics" {
  description = <<-EOT
    Enrich the flow logs with Traffic Analytics. Requires enable_observability.
    Adds Log Analytics ingestion cost on top of raw flow log storage.
  EOT
  type        = bool
  default     = true
}

variable "flow_log_retention_days" {
  description = <<-EOT
    Days of raw flow logs retained in the storage account. Kept short because
    this is a lab; the workspace retention is separate and fixed at 30 days,
    which is the minimum billable value.
  EOT
  type        = number
  default     = 7

  validation {
    condition     = var.flow_log_retention_days >= 1 && var.flow_log_retention_days <= 365
    error_message = "flow_log_retention_days must be between 1 and 365."
  }
}

##############################################################################
# Latency probe
#
# Separate from enable_observability on purpose. The Connection Monitor proves
# the path works; this measures how fast it is, from a region the Connection
# Monitor cannot source from because it needs an agent on a VM.
##############################################################################

variable "enable_latency_probe" {
  description = <<-EOT
    Deploy the two-vantage latency probe: a Container Instances group in the hub
    (East US, beside the ExpressRoute gateway) plus a collector and web
    dashboard on the spoke VM.

    This is what separates interconnect latency from the eastus2 -> eastus hop
    that the forced region split adds. Measured on this lab (East US -> us-east4,
    TCP/22): p50 ~5.7 ms from the hub versus ~9.6 ms from the spoke.

    COST: the container group runs continuously -- a probe that stops measuring
    is useless -- so it bills for vCPU-seconds and GB-seconds around the clock.
    It is far cheaper than the ExpressRoute gateway but it is not free. Set
    false to drop it.
  EOT
  type        = bool
  default     = true
}

variable "azure_probe_subnet_cidr" {
  description = <<-EOT
    Subnet for the probe container group, inside azure_hub_vnet_cidr and not
    overlapping azure_gateway_subnet_cidr.

    Container Instances requires the subnet be delegated to
    Microsoft.ContainerInstance/containerGroups, and a delegated subnet cannot
    host anything else, so this cannot share the GatewaySubnet.
  EOT
  type        = string
  default     = "10.100.0.32/27"
}

variable "probe_image" {
  description = <<-EOT
    Container image for the prober.

    Must come from mcr.microsoft.com. Pulling from Docker Hub fails in this
    subscription with RegistryErrorResponse from index.docker.io, and ACI gives
    no way to retry past it. The prober is pure standard library, so any image
    with a python3 on PATH works.
  EOT
  type        = string
  default     = "mcr.microsoft.com/azurelinux/base/python:3.12"
}

variable "probe_cpu" {
  description = "vCPU allocated to the probe container group. The workload is a sleep loop; this is the floor, not a sizing decision."
  type        = number
  default     = 0.5
}

variable "probe_memory_gb" {
  description = "Memory in GB allocated to the probe container group."
  type        = number
  default     = 0.5
}

variable "probe_interval_seconds" {
  description = "Seconds between probe cycles at each vantage point."
  type        = number
  default     = 5
}

variable "probe_retention_days" {
  description = "Days of raw samples the collector keeps on the VM before compaction drops them."
  type        = number
  default     = 7
}

variable "probe_tcp_port" {
  description = <<-EOT
    Destination TCP port for the connect-RTT probe. 22 is used because sshd is
    already listening on the GCE VM and the VPC firewall already permits it
    from the Azure supernet, so the probe needs no new rules.
  EOT
  type        = number
  default     = 22
}

variable "probe_dashboard_port" {
  description = <<-EOT
    Port the collector serves the dashboard on. Reachable two ways: privately
    from the hub container group across the peering, and publicly on the VM's
    public IP restricted by NSG to probe_dashboard_allowed_cidrs.
  EOT
  type        = number
  default     = 8080
}

variable "probe_dashboard_allowed_cidrs" {
  description = <<-EOT
    Source CIDRs permitted to reach the dashboard port. Leave null to allow only
    my_public_ip, which is the secure default.

    Set to ["0.0.0.0/0"] to share the dashboard with colleagues. Understand what
    that does before you do it:

      * The dashboard is plain HTTP with no authentication. There is no TLS
        because this VM has a bare public IP and no DNS name, so there is
        nothing to put a certificate on.
      * Anyone who finds the address can read your topology, your CIDRs and the
        GCP target's private IP.
      * It does NOT expose the write path. The collector rejects POST /ingest
        from anything outside COLLECTOR_INGEST_CIDRS, so an internet reader
        cannot poison the measurements or fill the disk. That check is in the
        application, not the NSG, because both rules share one port.
      * SSH stays restricted to my_public_ip regardless of this setting.

    Treat an open value as temporary and set it back to null when the sharing is
    done.
  EOT
  type        = list(string)
  default     = null
}
