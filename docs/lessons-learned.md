# Lessons learned

Everything below was learned by hitting it — either on the live run of this lab
(East US ↔ us-east4, `interconnect_mode = "create"`) or while porting it from
[azure-aws-interconnect-lab](https://github.com/dmauser/azure-aws-interconnect-lab).
GCP-specific lessons come first, ordered by how much time they cost; the Azure-side
lessons that carried over unchanged follow.

> Building the lab? Start at the [README](../README.md). This document is the
> post-mortem — read it when something breaks, or before you build the same thing
> somewhere else.

## 1. `create` mode needs **two applies** — and that is by design

The pairing is asynchronous on both sides. The live run, start to finish:

| Step | What happened |
|---|---|
| First apply | ExpressRoute gateway takes **~25 min** to build. The Azure circuit and the GCP transport are created; GCP redeems Azure's activation key. |
| First apply ends | **Fails on purpose** at the precondition on `azurerm_virtual_network_gateway_connection.ergw`: the circuit still reports `serviceProviderProvisioningState = Provisioning`. |
| ~15 min after creation | GCP transport reaches `ACTIVE`; Azure circuit reaches `Provisioned`. |
| Second plan + apply | Converges. The ExpressRoute connection is created in **6m30s**. |

Building the connection inside that window fails with `ServiceProviderNotProvisioned`.
`depends_on` does not help — it only orders the API calls, it does not wait for the two
providers to finish wiring the cross-connect.

The lab therefore re-reads the circuit through `data.azapi_resource.mci_state` *after*
the transport exists, and puts a precondition on the connection that fails with an
actionable message ("Nothing is broken and nothing needs cleaning up. Wait a few minutes
and re-run…") plus the exact `az network express-route show` command to track progress.

**Why not a `local-exec` waiter?** It was ruled out in the AWS lab and the reasoning is
codified in `interconnect.tf`: `az ... wait --custom` exits 0 on timeout, and on Windows
Terraform shells out through `cmd /C`, which corrupts the JMESPath quoting — so the
"wait" can silently become a no-op that reports success. A precondition cannot be
silently wrong.

> **Rule of thumb:** in `create` mode, plan for ~25 min + a short wait + ~7 min. The
> first red apply is the expected path, not a failure.

## 2. The VPC peering forced a replacement on **every** plan

The worst bug the live run found, because it is invisible until the second apply — and
every replacement **drops the data path**.

The transport and the peering API describe the same Google-managed network with two
different strings:

| Source | Value |
|---|---|
| Transport `peeringNetwork` | `projects/<project-number>/global/networks/transport-<hash>-vpc` |
| Stored `peer_network` on the peering | `projects/<tenant-project-id>/global/networks/transport-<hash>-vpc` (a Google tenant project ID ending `-tp`) |

Same network, different identifier — so Terraform saw a diff on `peer_network` every
plan and, since the field forces replacement, tore the peering down and rebuilt it.

The fix, in `gcp.tf`:

```hcl
lifecycle {
  ignore_changes       = [peer_network]
  replace_triggered_by = [terraform_data.transport_peer_network_name[count.index]]
}
```

`terraform_data.transport_peer_network_name` holds only the last path segment — the
network *name*, which is unique per transport and identical in both representations.
The peering is now replaced only when the transport genuinely changes. After the fix,
`terraform plan -detailed-exitcode` returns **0** (no changes) on a converged lab.

A second, smaller format trap sits on the same field: the transport reports
`peeringNetwork` as a **relative** path (`projects/<p>/global/networks/<n>`), while the
peering API wants a **full URL**. `gcp.tf` prefixes
`https://www.googleapis.com/compute/v1/` when the value is not already a URL.

## 3. The VPC peering is **not** created for you

Redeeming the activation key gives you a transport that lands in a **Google-managed
peering network**. Nothing connects that network to your VPC. You must create a
`google_compute_network_peering` from the lab VPC to the transport's `peering_network`
yourself, with **both** custom-route flags on:

- `import_custom_routes = true` — brings the Azure prefixes (learned over BGP) into the
  VPC. Without it the peering is `ACTIVE`, GCP has no route to Azure, and connectivity
  fails **one way only**.
- `export_custom_routes = true` — exports routes back across the peering.

The lab gates this peering on `create_interconnect`, alongside the ExpressRoute
connection, so demo mode leaves the clouds unjoined.

## 4. There is no Terraform data source for a transport

`hashicorp/google` has a `google_network_connectivity_transport` **resource** but no
data source. In `interconnect_mode = "existing"` the lab therefore cannot look up the
transport's peering network — it has to be supplied as
`gcp_transport_peering_network`.

Reading it through the `http` provider with a bearer token was considered and rejected:
the access token would end up in Terraform state. Instead, `scripts/00-configure` and
`scripts/01-discover.ps1` read it with
`gcloud network-connectivity transports describe <name> --region <region>
--format='value(peeringNetwork)'`, and a guardrail precondition in `data.tf` refuses to
plan without it, quoting that exact command.

## 5. Azure learns the transport's **summary**, not the subnet

The Azure ExpressRoute gateway learned **`10.200.0.0/16`** — the value the transport was
created with in `advertised_routes = [var.gcp_vpc_cidr]` — not the `10.200.1.0/24`
subnet. The `/24` *is* exported over the VPC peering (it shows as
`SUBNET_PEERING_ROUTE` in the peering's `OUTGOING` list), but it is not what crosses to
Azure.

Two consequences:

- `gcp_vpc_cidr` is a **planning range**, not a GCP construct — GCP VPCs are global and
  have no CIDR of their own. It must still contain `gcp_subnet_cidr` (a `data.tf`
  precondition enforces this), because only the summary is advertised.
- When checking Azure's learned routes, look for the `/16`. `02-verify` asserts "a
  prefix inside 10.200.0.0/16" for exactly this reason.

## 6. Reading the BGP output: two ASNs you did not configure, and doubled routes

From the live dump ([sample-routes.txt](sample-routes.txt)):

- Azure's learned `10.200.0.0/16` carries **AS path `12076-16550`** — `12076` is
  Microsoft's ExpressRoute ASN, `16550` is Google's partner interconnect ASN. It arrives
  via **four** MSEE BGP peers, `10.100.0.4` – `10.100.0.7`.
- Azure advertises `10.100.0.0/24` (hub) and `10.100.1.0/24` (spoke) with **AS 65515**.
- On the GCP side, each Azure prefix appears **twice** as a `DYNAMIC_PEERING_ROUTE` in
  the peering's `INCOMING` list — two paths for one prefix, not a duplicate-config error.
- `gcloud compute routes list` shows only the subnet and default-internet routes for the
  VPC. Peering-imported dynamic routes live in
  `gcloud compute networks peerings list-routes`, which is what `04-routes` uses.

None of these ASNs are set anywhere in this repo. See [control-plane.md](control-plane.md).

## 7. The latency window: 91% loss that wasn't

Right after the second apply, `05-latency` reported **91% loss** with its default 1-hour
window. Nothing was wrong. The probe had been running since the *first* apply, long
before the ExpressRoute connection existed, so most samples in that hour were genuine
timeouts on a path that was not yet built.

Narrow the window after bringing the link up:

```powershell
pwsh scripts/05-latency.ps1 -Window 5m      # bash: ./scripts/05-latency.sh --window 5m
```

Over a 5-minute window the same probe showed **0% loss**. The dashboard has the same
effect: a 15-minute window shortly after bring-up still showed ~28% loss from pre-link
samples.

## 8. Terraform authenticates with ADC, not your `gcloud` login

The google provider uses **Application Default Credentials**, which are separate from
`gcloud auth login`. A perfectly valid gcloud user session with no ADC fails at plan
time with *"could not find default credentials"*.

`scripts/gcp-login.ps1` (called by `00-prereqs.ps1`; `00-configure` performs the same
checks in its GCP sign-in stage) checks both, runs
`gcloud auth application-default login` if needed, sets the ADC **quota project** so API
calls bill to the lab project, and enables the two APIs the lab needs (`compute` and
`networkconnectivity`). The `gcloud` minimum enforced by `00-configure` is **550.0.0**,
for the `network-connectivity transports` command group.

## 9. The Azure-first handshake, and the knobs that look optional but aren't

The lab uses the **Azure-first** direction: Azure mints the activation key, GCP redeems
it. Several details had to be right for that to work (all codified in
`interconnect.tf` / `variables.tf`):

| Detail | Why it matters |
|---|---|
| `properties.partnerAccountId` | **Required** on the circuit create, at the `properties` level — not inside `serviceProviderProperties`. Omit it and the PUT fails with `MultiCloudCircuitActivationKeyOrPartnerAccountIdMissing`. The lab defaults it to `gcp_project_id` (overridable via `azure_partner_account_id`); the live run paired successfully with that default. |
| `partnerAccountId` vs `activationKey` | Mutually exclusive: `partnerAccountId` = Azure-first (this lab); `activationKey` = GCP-first, where the transport's `generated_activation_key` would be redeemed by Azure. |
| `azure_mci_api_version` ≥ `2025-09-01` (default `2026-05-01`) | `activationKey` is simply **absent** from the response on 2025-05-01 and earlier — not empty, not an error. GCP would be handed a null and the pairing would fail with no obvious cause. |
| `serviceProviderName = "GCP"` | The provider entry as listed by `az network express-route list-service-providers`. Its peering locations are `germanywc`, `useast`, `useast2euap` and `uswest`; East US is `useast`. |
| azapi, not azurerm | azurerm's `sku.tier` validator accepts only Basic/Local/Premium/Standard and rejects `MultiCloud` before any API call. `schema_validation_enabled = false` is also needed, because the MultiCloud tier is absent from azapi's embedded schema. |
| Circuit tags `MultiCloudCircuit` / `MultiCloudProvider` / `MultiCloudRegion` | Not decoration — the portal uses them to show the circuit under Multicloud Interconnect rather than as a plain ExpressRoute circuit. |
| Transport `bandwidth` | Not set: the bandwidth is carried inside the activation key. |
| Transport `remote_profile` | Must be the **full URL** `https://networkconnectivity.googleapis.com/v1/projects/<p>/locations/us-east4/remoteTransportProfiles/azure-eastus`. |

## 10. 1 Gbps is the only size there is

Azure lists the GCP provider at **1 Gbps only**, and the `azure-eastus` remote transport
profile supports **`BPS_1G` only** and is marked *Preview*. Asking for anything else
yields an opaque API rejection, so a `data.tf` precondition pins
`interconnect_bandwidth_mbps` to `1000` in `create` mode.

## 11. MTU: let the VPC hand it out

ExpressRoute carries at most a **1400-byte payload** and never fragments. On Azure the
VM is clamped by cloud-init (`set-lab-mtu.sh`, run by `lab-mtu.service`). On GCP the lab
sets the **VPC** MTU to `var.mtu` (1400; GCP's minimum is 1300), which makes GCE's DHCP
hand the VM that MTU directly — the clamp survives reboots with no guest-side help.

The transport's own peering network runs at **8896**. An MTU mismatch across a VPC
peering is allowed and only produces a warning, so the 1400 VPC peers with it fine.

Live result: a 1400-byte DF ping (`ping -M do -s 1372`) from the Azure spoke VM to the
GCP VM succeeds. `02-verify` runs that probe on every pass.

## 12. Azure-side lessons that carried over from the AWS lab

These were learned on the AWS build and apply unchanged, because the Azure half of the
lab is the same. They are codified in this repo; the full stories are in the
[AWS lab's lessons-learned](https://github.com/dmauser/azure-aws-interconnect-lab/blob/main/docs/lessons-learned.md).

| Lesson | Where it's codified here |
|---|---|
| A `MultiCloud` circuit behaves as a **Local** circuit: it only accepts a gateway from the one designated region for its peering location (`useast` → East US). A gateway anywhere else builds fine in ~25 min, *then* fails at the connection with `InvalidParameter`; there is no Standard/Premium upgrade path. | `azure.tf` header, `variables.tf`, `00-configure` (peering-location → hub-region map). |
| The lab subscription could not deploy VMs in East US (every VM SKU `NotAvailableForSubscription` at Location scope). Gateways are not VMs, so the gateway is fine there. | `azure.tf` header; `00-configure` checks VM SKU restrictions (a `Location` restriction fails, `Zone` is OK). |
| The two constraints collide → **hub/spoke**: hub (East US) holds the ER gateway, spoke (East US 2) holds the VM, peered with gateway transit. | `azure.tf`. |
| Container Apps (`AKSCapacityHeavyUsage`) and App Service (quota 0) were blocked in East US on that subscription; VNet-injected **Container Instances** works, but only gets a private IP — hence probe in the hub, dashboard on the VM. | `latency-probe.tf` header. |
| ACI rejects a container group whose `ipAddress` has no ports (`400 MissingIpAddressPorts`), so the outbound-only prober declares a dummy port. | `latency-probe.tf`. |
| Azure injects `ip_tags = { FirstPartyUsage = "/Unprivileged" }` on the VM's public IP; Terraform reads it as drift and forces replacement every plan. | `ignore_changes = [ip_tags]` in `azure.tf`. |
| VNet flow logs need storage **shared-key** access, which tenant policy may rewrite to `false` (Modify effect) and only surface later as `403 KeyBasedAuthenticationNotPermitted`. A `SecurityControl=Ignore` tag exempts the account in that tenant. | `enable_flow_logs = false` by default; `observability.tf`. |
| `[0]` indexing on count-gated resources breaks `terraform apply -refresh-only` when the count is 0. | `one(...)` throughout `data.tf` / `outputs.tf`. |
| `create`-mode teardown races: deleting the GCP transport triggers an async Azure deprovision, and the immediately following circuit DELETE fails with `ConflictError` "operation already in progress" (hit live; circuit left `Failed`/`DeProvisioned`). | `interconnect.tf`: `time_sleep.mci_deprovision` (180 s `destroy_duration` between the deletes) plus an azapi `retry` on `ConflictError`; `99-destroy` still flags a leftover circuit. |
| The Connection Monitor cannot be updated in place once the VM is replaced (azurerm *"Provider produced inconsistent final plan"*). | `replace_triggered_by = [azurerm_linux_virtual_machine.vm]` in `observability.tf`. |

## 13. Small things that still cost real time

| Trap | Reality |
|---|---|
| GCP firewall defaults | VPCs ship with implied deny-all ingress / allow-all egress, so only the two ingress allows are declared (`fw-mcilab-ssh`, `fw-mcilab-from-azure`). `fw-mcilab-ssh` also admits IAP's `35.235.240.0/20`. |
| GCE boot image drift | The `ubuntu-2404-lts-amd64` family moves; the GCP VM ignores boot-image changes so a new image release doesn't replace the VM. |
| Required GCP roles | Creating the transport and the peering needs `roles/networkconnectivity.transportAdmin` and `roles/compute.networkAdmin` (or owner/editor). |
| GCP APIs | `compute.googleapis.com` and `networkconnectivity.googleapis.com` must be enabled; `google_project_service` uses `disable_on_destroy = false` so teardown never disables them. |
| MTU probe | `ping -M do -s 1372` (1400 total) must pass. The `next_steps` output notes that `-s 1373` must fail. |
| Gateway timing | ~25 min to create. Timeouts are set generously; expect to wait. |
| Existing-mode limits | `01-discover` checks the circuit is `Provisioned`, has **zero** gateway connections (preview allows exactly one) and that the transport is `ACTIVE`. |
| Coexisting with the AWS lab | The sibling `azure-aws-interconnect-lab` also uses prefix `mcilab` and owns `rg-mcilab-azure`. This lab's resource group defaults to `rg-<prefix>-gcp` (override: `azure_resource_group_name`), so both labs can run in one subscription. Every other Azure name only has to be unique within its resource group. |
| Live script coverage | All `.ps1` scripts and their bash twins (`02-verify`, `04-routes`, `05-latency`) passed against the live lab, the bash ones under Git Bash on Windows. |

## What the live run measured

| Check | Result |
|---|---|
| Azure spoke VM `10.100.1.4` ↔ GCP VM `10.200.1.2` | 0% loss, **~8 ms** RTT both directions, TTL 62 |
| 1400-byte DF ping | Succeeds |
| Hub vantage (`azure-hub-eastus`), 5-min window | ICMP p50 **3.54 ms**, tcp/22 p50 **5.7 ms** |
| Spoke vantage (`azure-spoke-eastus2`), 5-min window | ICMP p50 **7.85 ms**, tcp/22 p50 **9.6 ms** |
| Region-split cost | **~3.85 ms (~40%)** of the spoke's figure is the eastus2 → eastus hop |

## Gotchas quick reference

- First `create` apply fails at the connection precondition → wait ~15 min, re-plan, re-apply.
- Peering replaced on every plan → project number vs tenant project ID in `peer_network`; fixed with `ignore_changes` + `replace_triggered_by`.
- `importCustomRoutes = false` → GCP has no route to Azure; ping fails one way.
- Azure learns `10.200.0.0/16` (transport `advertisedRoutes`), not the `/24`.
- `existing` mode needs `gcp_transport_peering_network` — there is no transport data source.
- Terraform uses ADC, not `gcloud auth login`.
- `05-latency` loss right after bring-up → use `-Window 5m` / `--window 5m`.
- 1 Gbps only; `azure_mci_api_version` ≥ `2025-09-01`.
- Gateway must be in the circuit's designated region (East US for `useast`).
- `create`-mode destroy may need a second run.
