output "azure_vm_public_ip" {
  description = "Public IP of the Azure VM (SSH entry point)."
  value       = azurerm_public_ip.vm.ip_address
}

output "azure_vm_private_ip" {
  description = "Private IP of the Azure VM - this is the address GCP must reach."
  value       = azurerm_network_interface.vm.private_ip_address
}

output "gcp_vm_public_ip" {
  description = "Ephemeral public IP of the GCE VM (SSH entry point)."
  value       = google_compute_instance.vm.network_interface[0].access_config[0].nat_ip
}

output "gcp_vm_private_ip" {
  description = "Private IP of the GCE VM - this is the address Azure must reach."
  value       = google_compute_instance.vm.network_interface[0].network_ip
}

output "ssh_private_key_path" {
  description = "Private key authorised on both VMs."
  value       = local.private_key_path
}

output "allowed_public_ip" {
  description = "Public IP allowed to SSH in. Re-apply if your IP changes."
  value       = local.my_cidr
}

output "gcp_transport_name" {
  description = "Partner Cross-Cloud Interconnect transport the lab VPC peers with, whether supplied or created."
  value       = local.transport_name
}

output "gcp_transport_peering_network" {
  description = "Google-managed peering network of the transport; the lab VPC peers with it."
  value       = local.transport_peering_network
}

output "express_route_circuit_id" {
  description = "Multicloud Interconnect circuit the lab gateway was connected to, whether supplied or created."
  value       = local.circuit_id
}

output "interconnect_mode" {
  description = "Whether the interconnect pair was brought by the operator (\"existing\") or built by Terraform (\"create\")."
  value       = var.interconnect_mode
}

output "gcp_transport_state" {
  description = "State of the GCP transport as last read. Null unless interconnect_mode = \"create\"."
  value       = one(google_network_connectivity_transport.lab[*].state)
}

# The activation key authorises pairing this Azure circuit with a GCP project,
# so it is treated as a credential: sensitive, and never echoed by the scripts
# or committed anywhere.
output "interconnect_activation_key" {
  description = "Activation key minted by Azure and redeemed on the GCP side. Null unless interconnect_mode = \"create\"."
  value       = one(azapi_resource.mci[*].output.properties.activationKey)
  sensitive   = true
}

output "interconnect_built" {
  description = "Whether Terraform joined the two clouds, or left that for a live demo."
  value       = var.create_interconnect
}
# Consumed by scripts/02-verify and scripts/99-destroy so that resource names
# live in exactly one place. Hardcoding them in the scripts meant a prefix
# change silently broke verification against names that no longer existed.
output "resource_names" {
  description = "Names of the resources the helper scripts need to address."
  value = {
    resource_group = azurerm_resource_group.lab.name
    er_gateway     = azurerm_virtual_network_gateway.ergw.name

    # one(...) rather than [0]: during a refresh-only plan after a partial apply
    # the resource can be declared with count = 1 yet have zero instances in
    # state, and [0] then hard-fails with "Invalid index" -- which blocks the
    # very recovery procedure you need it for. one() yields null instead.
    er_connection = one(azurerm_virtual_network_gateway_connection.ergw[*].name)
    hub_vnet      = azurerm_virtual_network.hub.name
    spoke_vnet    = azurerm_virtual_network.lab.name
    azure_vm      = azurerm_linux_virtual_machine.vm.name
    gcp_vm        = google_compute_instance.vm.name
    gcp_zone      = google_compute_instance.vm.zone
    gcp_vpc       = google_compute_network.lab.name
    gcp_subnet    = google_compute_subnetwork.vm.name
    gcp_peering   = one(google_compute_network_peering.transport[*].name)
    gcp_transport = local.transport_name
    er_circuit    = one(azapi_resource.mci[*].name)
    prefix        = var.prefix

    probe_enabled         = var.enable_latency_probe
    probe_container_group = one(azurerm_container_group.probe[*].name)
    probe_subnet          = one(azurerm_subnet.probe[*].name)
    probe_dashboard_port  = var.probe_dashboard_port
  }
}

output "probe_dashboard_url" {
  description = <<-EOT
    Latency dashboard. Served from the spoke VM's public IP and locked by NSG to
    my_public_ip, because the hub prober only ever gets a private address and
    this subscription cannot host a Container App or App Service in East US.
  EOT
  value       = var.enable_latency_probe ? "http://${azurerm_public_ip.vm.ip_address}:${var.probe_dashboard_port}/" : null
}

output "dashboard_url" {
  description = "Azure portal link to the interconnect workbook (Connection Monitor, ER gateway BGP metrics, Traffic Analytics)."
  value       = var.enable_observability ? "https://portal.azure.com/#resource${azurerm_application_insights_workbook.interconnect[0].id}/workbook" : null
}

output "probe_vantage_points" {
  description = "Where each prober runs, and therefore what its numbers mean."
  value = var.enable_latency_probe ? {
    hub   = "azure-hub-${var.azure_hub_location} (Container Instances, beside the ExpressRoute gateway - the honest interconnect number)"
    spoke = "azure-spoke-${var.azure_location} (VM - includes the inter-region hop the region split forces)"
  } : null
}

# Same rationale as resource_names: the helper scripts should never carry their
# own copy of an identifier or a CIDR that Terraform already knows.
output "azure_subscription_id" {
  description = "Subscription the lab was deployed into."
  value       = var.azure_subscription_id
}

output "vm_admin_usernames" {
  description = "SSH usernames for each VM."
  value = {
    azure = var.azure_vm_admin_username
    gcp   = var.gcp_vm_admin_username
  }
}

output "gcp_project_id" {
  description = "GCP project the lab was deployed into."
  value       = var.gcp_project_id
}

output "gcp_region" {
  description = "GCP region hosting the lab subnet and the transport."
  value       = var.gcp_region
}

output "cidrs" {
  description = "Address spaces the verification script asserts on."
  value = {
    azure_supernet = var.azure_supernet_cidr
    azure_hub      = var.azure_hub_vnet_cidr
    azure_spoke    = var.azure_vnet_cidr
    gcp_vpc        = var.gcp_vpc_cidr
    gcp_subnet     = var.gcp_subnet_cidr
  }
}

output "next_steps" {
  description = "Copy-paste commands to validate the private cross-cloud path."
  value       = <<-EOT
    ${var.create_interconnect ? "" : "\n    !! DEMO MODE - the clouds are NOT joined yet.\n    !! Cross-cloud ping is EXPECTED to fail until you run:\n    !!   terraform apply -var create_interconnect=true\n"}
    ── SSH ────────────────────────────────────────────────────────────────────
    Azure : ssh -i "${local.private_key_path}" ${var.azure_vm_admin_username}@${azurerm_public_ip.vm.ip_address}
    GCP   : ssh -i "${local.private_key_path}" ${var.gcp_vm_admin_username}@${google_compute_instance.vm.network_interface[0].access_config[0].nat_ip}

    ── Test the private path (run from inside each VM) ─────────────────────────
    From Azure -> GCP : ping -c 4 ${google_compute_instance.vm.network_interface[0].network_ip}
    From GCP -> Azure : ping -c 4 ${azurerm_network_interface.vm.private_ip_address}

    MTU probe (1400 MTU => 1372 byte payload must succeed, 1373 must fail):
      ping -M do -s 1372 -c 2 <remote-private-ip>

    Confirm the path never leaves private space:
      traceroute -n <remote-private-ip>

    Throughput (server side first, then client):
      iperf3 -s
      iperf3 -c <remote-private-ip> -t 10

    ── Control plane checks (run from your workstation) ────────────────────────
    pwsh scripts/02-verify.ps1

  EOT
}
