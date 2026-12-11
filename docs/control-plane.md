# Reading the control plane

> Building the lab? Start at the [README](../README.md). This document explains what
> the routing actually does, and is the first place to look when the path is up on one
> side but not the other.

## How the two sides exchange prefixes

```mermaid
%%{init: {"theme":"base","themeVariables":{"fontFamily":"Segoe UI, Helvetica, Arial, sans-serif","lineColor":"#8C9AAB","edgeLabelBackground":"#EDF2F7"}}}%%
flowchart LR
    classDef azure fill:#1668C1,stroke:#7CC3FF,stroke-width:1.5px,color:#FFFFFF
    classDef gcp   fill:#1E8E3E,stroke:#81C995,stroke-width:1.5px,color:#FFFFFF
    classDef hop   fill:#334155,stroke:#94A3B8,stroke-width:1.5px,color:#E2E8F0

    AZ["<b>Azure ER gateway</b><br/>AS 65515<br/>10.100.0.0/24 hub<br/>10.100.1.0/24 spoke"]:::azure
    ER["<b>MSEE</b><br/>AS 12076<br/>BGP peers 10.100.0.4 – .7"]:::hop
    TR["<b>Partner Cross-Cloud<br/>Interconnect transport</b><br/>AS 16550<br/>advertisedRoutes 10.200.0.0/16"]:::hop
    PN["<b>Google-managed<br/>peering network</b><br/>MTU 8896"]:::hop
    VPC["<b>vpc-mcilab</b><br/>10.200.1.0/24<br/>MTU 1400"]:::gcp

    AZ -->|"originated, Origin = Network / Igp<br/>spoke included via gateway transit"| ER
    ER -->|"reflected across the managed underlay"| TR
    TR -->|"into the transport's peering network"| PN
    PN -->|"VPC peering, import_custom_routes<br/>installed as DYNAMIC_PEERING_ROUTE"| VPC

    VPC -.->|"VPC peering, export_custom_routes<br/>subnet route 10.200.1.0/24"| PN
    TR -->|"advertisedRoutes = [gcp_vpc_cidr]"| ER
    ER -->|"Origin = EBgp, asPath 12076-16550<br/>4 ECMP next hops 10.100.0.4 – .7"| AZ
```

Both directions have to be independently true. The most common half-broken state is
one direction working and the other missing — ping then fails one way only, which is
easy to misread as a firewall problem.

Two details are specific to the GCP side:

- **What Azure learns is the transport's `advertisedRoutes`, not the VPC subnet.** The
  transport is created with `advertised_routes = [var.gcp_vpc_cidr]`, so Azure receives
  the `10.200.0.0/16` summary. The `10.200.1.0/24` subnet route the VPC exports over the
  peering (dotted edge above) shows up in the peering's `OUTGOING` list, but it is not
  what appears in the Azure gateway's learned routes.
- **The attach point is a VPC peering, not a router.** The transport lands in a
  Google-managed peering network; this repo creates `peer-mcilab-transport` from the lab
  VPC to it with `import_custom_routes = true` and `export_custom_routes = true`. That
  peering is not created for you by GCP — without it, or with import disabled, the Azure
  prefixes never reach the VPC.

## Why dump the learned routes at all

A successful `terraform apply` proves the *resources* exist. It proves nothing about
whether traffic can actually flow. Between "connection created" and "VMs can talk" sit
several silent failure modes:

- The ExpressRoute connection can be `Connected` while BGP has learned **nothing**.
- The spoke VNet can be peered without `use_remote_gateways`, so its prefix is never
  advertised to GCP — the Azure VM is then unreachable even though the hub works.
- The VPC peering can be `ACTIVE` with `importCustomRoutes = false`, so GCP has no return
  path to Azure. **Connectivity fails asymmetrically**, which looks identical to a
  firewall problem from inside the VM.

The route tables are the only place these show up *before* you start debugging `ping`.
They also tell you the path is genuinely private — no public hop, no NAT.

## Dump both sides

```powershell
# Azure: what the ExpressRoute gateway has learned
az network vnet-gateway list-learned-routes `
  --name ergw-mcilab --resource-group rg-mcilab-gcp `
  --subscription <subscription-id> --output table

# GCP: the transport, the peering, and what crosses it
gcloud network-connectivity transports describe tr-mcilab-azure `
  --region us-east4 --project <gcp-project-id>
gcloud compute networks peerings list --network vpc-mcilab --project <gcp-project-id>
gcloud compute networks peerings list-routes peer-mcilab-transport `
  --network vpc-mcilab --region us-east4 --direction INCOMING --project <gcp-project-id>
```

`scripts/02-verify.ps1` runs the equivalent checks and asserts on them.

For the **full picture** — including the views those commands do not show, namely what
Azure *advertises* and the state of the BGP sessions carrying it — use the dedicated
read-only dump:

```powershell
pwsh scripts/04-routes.ps1                  # bash: ./scripts/04-routes.sh
pwsh scripts/04-routes.ps1 -IncludeGuest    # plus the kernel route table on both VMs
```

It prints nine sections — five Azure, four GCP — plus an optional tenth: learned routes,
BGP peer status, advertised routes per peer, effective routes on the Azure NIC, the
circuit route table at the Microsoft edges, the GCP transport, the VPC peering and its
custom-route flags, the routes imported/exported over that peering, and the VPC routing
table. Each section is independent, so a half-broken path still yields a complete report.
A full live dump is in [sample-routes.txt](sample-routes.txt).

If the Azure VM is deallocated (nightly auto-shutdown), the NIC effective-routes section
says so instead of failing with `NicMustBeAttachedToRunningVm`; start the VM and re-run.

## Circuit route table — the Microsoft edges

The portal shows a **Routes** blade on the MultiCloud circuit itself: the routes held by
the Microsoft edge routers *between* the two clouds, one hop before the gateway.

`az network express-route list-route-tables` **does not work** on these circuits. It
needs an `AzurePrivatePeering`, and a MultiCloud circuit has none, so it fails with
`ExpressRouteBgpPeeringNotFound`. The blade calls a circuit-level action instead:

```text
POST {circuitId}/routeTable?api-version=2026-05-01    body: {}
-> 202 + Location header; poll Location until 200 {"value":[{"network","nextHop"}]}
```

`az rest` does not follow that long-running operation, so `04-routes` (section Azure 5/5)
calls it with a bearer token and polls. Each call answers from **one** Microsoft edge
chosen by the platform (the request body is ignored), so the script samples six times and
merges the unique rows. On a healthy lab:

- **Azure prefixes** (`10.100.0.0/24`, `10.100.1.0/24`) point at the ExpressRoute gateway
  instances in the `GatewaySubnet`.
- **The GCP prefix** (`10.200.0.0/16`, the transport's `advertisedRoutes`) points across
  the interconnect underlay toward the Google side, one next hop per link. A link that
  never appears across runs is worth checking against the BGP peer status.
- The table is exposed by the platform, not configured: there is still no peering or
  BGP session to set up.

The same circuit also exposes metrics in Azure Monitor — `MultiCloudBitsInPerSecond` /
`MultiCloudBitsOutPerSecond` and `PerDeviceQosDropBitsIn/OutPerSecond` (non-zero means
traffic hit the provisioned bandwidth). The
[interconnect dashboard](../README.md#interconnect-dashboard) charts them next to the
gateway's BGP route counts.

## Azure side — what a healthy result looks like

```
network       origin  asPath      sourcePeer  nextHop    weight
-------       ------  ------      ----------  -------    ------
10.100.0.0/24 Network             10.100.0.13             32768
10.100.1.0/24 Network             10.100.0.13             32768
10.200.0.0/16 EBgp    12076-16550 10.100.0.7  10.100.0.7  32769
10.200.0.0/16 EBgp    12076-16550 10.100.0.5  10.100.0.5  32769
10.200.0.0/16 EBgp    12076-16550 10.100.0.4  10.100.0.4  32769
10.200.0.0/16 EBgp    12076-16550 10.100.0.6  10.100.0.6  32769
```

How to read it:

| Field | Meaning | Why it matters |
|---|---|---|
| `origin = Network` | Locally originated Azure prefixes | **Both `10.100.0.0/24` (hub) and `10.100.1.0/24` (spoke) must appear.** If the spoke is missing, `use_remote_gateways` didn't take and GCP will never learn the VM's subnet. This is the single most important line to check in a hub/spoke build. |
| `origin = EBgp` | Learned from an external peer | Confirms real BGP with the GCP side, not a static route. |
| `asPath = 12076-16550` | `12076` = Microsoft's ExpressRoute ASN, `16550` = Google's partner interconnect ASN | End-to-end proof the prefix came **from the GCP transport through the Microsoft underlay**. |
| `10.200.0.0/16`, not `/24` | The transport's `advertisedRoutes` | Azure sees the summary from `gcp_vpc_cidr`, not the `10.200.1.0/24` subnet. Expected. |
| 4 rows for `10.200.0.0/16` | Four next hops: `10.100.0.4` – `.7` | One BGP session per MSEE peer. Seeing fewer than four means sessions are down — traffic may still flow, but you've lost redundancy. |
| `nextHop` inside `10.100.0.0/27` | The GatewaySubnet | The path stays on private addressing — no public hop. |

The advertised side, per peer, should carry both Azure /24s with AS `65515`:

```
network       origin asPath nextHop
-------       ------ ------ -------
10.100.0.0/24 Igp    65515  10.100.0.13
10.100.1.0/24 Igp    65515  10.100.0.13
```

Note the ASNs are *not* something this repo configures. `12076` is Microsoft's, `16550`
is Google's, and `65515` is the Azure gateway's default. There is no BGP session to set
up on either side — see
[The one thing to understand first](../README.md#the-one-thing-to-understand-first).

## GCP side — what a healthy result looks like

**Transport** — must be `ACTIVE`:

```
name            state  bandwidth remoteProfile advertised    peeringNetwork
----            -----  --------- ------------- ----------    --------------
tr-mcilab-azure ACTIVE BPS_1G    azure-eastus  10.200.0.0/16 projects/<project-number>/global/networks/transport-…
```

**VPC peering** — `ACTIVE`, with both custom-route flags `True`:

```
name                  state  importCustomRoutes exportCustomRoutes stackType
----                  -----  ------------------ ------------------ ---------
peer-mcilab-transport ACTIVE               True               True IPV4_ONLY
```

**Routes over the peering:**

```
  INCOMING
destRange     type                  nextHopRegion priority imported
---------     ----                  ------------- -------- --------
10.100.0.0/24 DYNAMIC_PEERING_ROUTE us-east4             0     True
10.100.0.0/24 DYNAMIC_PEERING_ROUTE us-east4             0     True
10.100.1.0/24 DYNAMIC_PEERING_ROUTE us-east4             0     True
10.100.1.0/24 DYNAMIC_PEERING_ROUTE us-east4             0     True

  OUTGOING
destRange     type                 nextHopRegion priority imported
---------     ----                 ------------- -------- --------
10.200.1.0/24 SUBNET_PEERING_ROUTE us-east4             0     True
```

- `DYNAMIC_PEERING_ROUTE` is the proof the Azure prefixes arrived **via BGP** across the
  interconnect and were then imported over the peering — not hand-written static routes.
- **Both Azure /24s must be present**, and `10.100.1.0/24` specifically — that's the
  subnet the Azure VM lives in. `02-verify.ps1` asserts on the spoke prefix for exactly
  this reason.
- **Each Azure prefix appears twice.** That is two paths for the same prefix, not a
  duplicate-config error.
- `imported = False` on an `INCOMING` row means GCP received the route but did not
  install it.
- `gcloud compute routes list` for the VPC shows only the subnet and default-internet
  routes. Peering-imported dynamic routes **do not** appear there — read them with
  `peerings list-routes` instead.

ExpressRoute advertises the **individual VNet prefixes**, never the `10.100.0.0/16`
supernet. The supernet exists only to keep the GCP firewall rule
(`fw-mcilab-from-azure`) simple.

## Also worth checking

```powershell
# The peering network the transport reports, by project NUMBER
gcloud network-connectivity transports describe tr-mcilab-azure `
  --region us-east4 --project <gcp-project-id> --format="value(peeringNetwork)"

# The Azure circuit's provider-side state - must be Provisioned
az network express-route show -n erc-mcilab-gcp -g rg-mcilab-gcp `
  --subscription <subscription-id> --query serviceProviderProvisioningState -o tsv
```

A transport stuck short of `ACTIVE`, or a circuit still at `Provisioning`, is the usual
reason Azure sees no GCP prefix. In `interconnect_mode = "create"` both take roughly 15
minutes to settle after creation — see the two-apply note in the
[README](../README.md#where-the-interconnect-comes-from).
