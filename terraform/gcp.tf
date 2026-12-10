##############################################################################
# GCP side
#
# Custom-mode VPC -> one regional subnet -> e2-micro Ubuntu VM.
#
# The interconnect attach point on GCP is the Partner Cross-Cloud Interconnect
# "transport" (interconnect.tf). Each transport owns a Google-managed peering
# network; the lab VPC reaches Azure by VPC Network Peering to it with custom
# route import/export. The peering itself carries no charge.
##############################################################################

# The APIs the lab needs. Enabled here rather than by hand so a fresh project
# works on the first apply. disable_on_destroy = false: turning an API off on
# destroy would break anything else in the project that uses it.
resource "google_project_service" "lab" {
  for_each = toset([
    "compute.googleapis.com",
    "networkconnectivity.googleapis.com",
  ])

  project            = var.gcp_project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_compute_network" "lab" {
  name                    = "vpc-${var.prefix}"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"

  # ExpressRoute carries at most a 1400-byte payload and never fragments.
  # Setting the VPC MTU makes GCE's DHCP hand the VM that MTU directly, so the
  # clamp survives reboots without any guest-side help. The transport's own
  # peering network runs at 8896; a mismatch across a VPC peering is allowed
  # and only produces a warning.
  mtu = var.mtu

  depends_on = [google_project_service.lab]
}

resource "google_compute_subnetwork" "vm" {
  name          = "snet-${var.prefix}-vm"
  region        = var.gcp_region
  network       = google_compute_network.lab.id
  ip_cidr_range = var.gcp_subnet_cidr
}

##############################################################################
# VPC Network Peering to the transport's peering network
##############################################################################

# Attaches this VPC to the interconnect. The transport owns a Google-managed
# peering network; peering to it with custom-route exchange is what puts the
# Azure prefixes (learned over the interconnect) into this VPC's routing table
# and exports the subnet route back. Gated by create_interconnect, so demo mode
# leaves the clouds unjoined.
resource "google_compute_network_peering" "transport" {
  count = var.create_interconnect ? 1 : 0

  name    = "peer-${var.prefix}-transport"
  network = google_compute_network.lab.self_link

  # The transport reports peeringNetwork as a relative path
  # (projects/<p>/global/networks/<n>); the peering API wants a full URL.
  peer_network = startswith(local.transport_peering_network, "https://") ? local.transport_peering_network : "https://www.googleapis.com/compute/v1/${local.transport_peering_network}"

  import_custom_routes = true
  export_custom_routes = true
  stack_type           = "IPV4_ONLY"

  lifecycle {
    # The transport reports its peering network by project NUMBER; the peering
    # API stores it by project ID. Same network, different string -> a
    # perpetual forced replacement that drops the data path on every apply.
    # Ignore the cosmetic diff and replace only when the network name (unique
    # per transport) actually changes.
    ignore_changes       = [peer_network]
    replace_triggered_by = [terraform_data.transport_peer_network_name[count.index]]
  }
}

resource "terraform_data" "transport_peer_network_name" {
  count = var.create_interconnect ? 1 : 0
  input = element(split("/", local.transport_peering_network), length(split("/", local.transport_peering_network)) - 1)
}

##############################################################################
# Firewall
#
# GCP VPCs ship with implied deny-all ingress / allow-all egress, so only the
# ingress allows are declared.
##############################################################################

resource "google_compute_firewall" "ssh" {
  name        = "fw-${var.prefix}-ssh"
  network     = google_compute_network.lab.id
  description = "SSH from the operator public IP and from IAP TCP forwarding"
  direction   = "INGRESS"

  # 35.235.240.0/20 is Identity-Aware Proxy's TCP-forwarding range, so
  # `gcloud compute ssh --tunnel-through-iap` still works if the operator's
  # public IP changes mid-lab.
  source_ranges = [local.my_cidr, "35.235.240.0/20"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# The interconnect test path: everything from the Azure hub and spoke VNets.
resource "google_compute_firewall" "from_azure" {
  name          = "fw-${var.prefix}-from-azure"
  network       = google_compute_network.lab.id
  description   = "All traffic from the Azure VNets over the interconnect"
  direction     = "INGRESS"
  source_ranges = [var.azure_supernet_cidr]

  allow {
    protocol = "all"
  }
}

##############################################################################
# Compute Engine VM
##############################################################################

resource "google_compute_instance" "vm" {
  name         = "vm-${var.prefix}-gcp"
  zone         = var.gcp_zone
  machine_type = var.gcp_machine_type

  boot_disk {
    initialize_params {
      image = data.google_compute_image.ubuntu.self_link
      size  = 10
      type  = "pd-standard"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.vm.id

    # Ephemeral public IP for operator SSH only; the interconnect path is
    # private.
    access_config {}
  }

  metadata = {
    ssh-keys               = "${var.gcp_vm_admin_username}:${local.ssh_public_key}"
    block-project-ssh-keys = "true"
  }

  metadata_startup_script = templatefile("${path.module}/cloudinit/gcp-vm.sh.tftpl", {
    mtu = var.mtu
  })

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  lifecycle {
    # data.google_compute_image.ubuntu resolves to the newest image in the
    # family, which moves on Canonical's schedule. Without this, an unrelated
    # apply would recreate the VM and change its private IP -- invalidating
    # latency baselines and the target the probes point at. Taint the VM to
    # pick up a newer image on purpose.
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }
}
