<h1 align="center">Azure ⇄ Google Cloud Multicloud Interconnect Lab</h1>

<p align="center">
  Private, minimum-cost VM-to-VM connectivity between <b>Azure</b> and <b>Google Cloud</b><br/>
  over a <b>Google Cloud Partner Cross-Cloud Interconnect</b> transport paired with an
  <b>Azure Multicloud Interconnect</b> circuit.
</p>

<p align="center">
  <img alt="Terraform" src="https://img.shields.io/badge/Terraform-1.6%2B-7B42BC?logo=terraform&logoColor=white">
  <img alt="Azure" src="https://img.shields.io/badge/Azure-ExpressRoute-0078D4?logo=microsoftazure&logoColor=white">
  <img alt="Google Cloud" src="https://img.shields.io/badge/Google%20Cloud-Cross--Cloud%20Interconnect-4285F4?logo=googlecloud&logoColor=white">
  <img alt="Deploy time" src="https://img.shields.io/badge/deploy-~30%E2%80%9345%20min-blue">
</p>

---

## TL;DR

Private VM-to-VM connectivity between Azure East US and Google Cloud `us-east4`, with
**no VPN, no BGP to configure, no VLANs and no partner router**. Terraform builds both
landing zones; Microsoft and Google own the underlay in between.

| | |
|---|---|
| **What you get** | Two Linux VMs reaching each other on **private IPs only** — ~8 ms RTT spoke VM ⇄ GCE, ~5.7 ms TCP p50 from the East US hub |
| **What you need** | An Azure subscription, a GCP project with billing, and an existing [MCI circuit + GCP transport pair](#where-the-interconnect-comes-from) — or let Terraform build one |
| **Cost** | Dominated by the **ExpressRoute gateway** on the Azure side, plus the **GCP transport** in `create` mode — see [Cost](#cost) and [tear it down](#step-4--tear-down) when idle |
| **Time** | ~30 min with an existing pair; ~45 min in `create` mode, which [takes two applies](#where-the-interconnect-comes-from) |

```powershell
pwsh scripts/00-configure.ps1     # tooling, sign-in, discovery, writes terraform.tfvars
cd terraform; terraform init; terraform plan -out=tfplan; terraform apply tfplan
pwsh scripts/02-verify.ps1        # proves the private path end to end
pwsh scripts/05-latency.ps1       # measures what that path costs in milliseconds
pwsh scripts/99-destroy.ps1       # when you are done - most of the cost is hourly
```

**Four things that surprise people:**

- **This is not Megaport or Equinix.** There is no BGP session, VLAN tag, MD5 key or
  Cloud Router to configure. The providers own the underlay. On the GCP side the only
  thing you build is a **VPC peering** to the transport's Google-managed network — and
  you *do* have to build it, with custom-route import/export, or GCP never learns Azure.
- **Azure learns the transport's summary, four times.** The Azure gateway learns
  `10.200.0.0/16` (the transport's `advertisedRoutes`, not the `/24` subnet) once per
  next hop `10.100.0.4` – `.7`, each with `asPath 12076-16550` — Microsoft's ASN, then
  Google's. Fewer than four rows means BGP sessions are down.

  ```powershell
  pwsh scripts/04-routes.ps1                 # both ends, incl. BGP peer status - bash: ./scripts/04-routes.sh

  # or straight from the gateway
  az network vnet-gateway list-learned-routes  -g rg-mcilab-gcp -n ergw-mcilab -o table
  az network vnet-gateway list-bgp-peer-status -g rg-mcilab-gcp -n ergw-mcilab -o table
  ```

  Annotated healthy output for both clouds: [docs/control-plane.md](docs/control-plane.md).
- **The gateway is in East US but the VM is in East US 2** — forced, not a preference. A
  `MultiCloud` circuit is evaluated as a *Local* circuit and attaches only to its peering
  location's region, while the subscription this lab was built on could not deploy VMs in
  East US. That split costs **~3.9 ms, about 40%** of the spoke's measured RTT, which is
  precisely why the [latency probe](#latency-probe) exists.
- **MTU is 1400** on both sides. ExpressRoute caps payload there and will not fragment;
  on GCP the **VPC** MTU is set to 1400 so DHCP hands it to the VM.

---

Two Linux VMs — one in each cloud — talk to each other over **private addresses only**,
with no VPN, no public hops, and no BGP to configure. Terraform builds both landing zones
and attaches them to the Multicloud managed interconnect; four commands take you from an
empty subscription to a verified end-to-end path.

| I want to… | Go to |
|---|---|
| Understand what the path looks like | [Architecture](#architecture) |
| **Check I have everything I need** | **[Prerequisites checklist](#prerequisites-checklist)** |
| Know what it costs | [Cost](#cost) |
| **Bring the lab up** | **[Deploy](#deploy)** |
| Prove it actually works | [Verify](#verify) |
| **Measure what the path costs in milliseconds** | **[Latency probe](#latency-probe)** |
| Change region, prefix, or CIDRs | [Configuration](#configuration) |
| Read the routing in detail | [docs/control-plane.md](docs/control-plane.md) |
| See what went wrong along the way | [docs/lessons-learned.md](docs/lessons-learned.md) |

---

## Architecture

### End-to-end topology

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/az-gcp-interconnect-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/az-gcp-interconnect.svg">
    <img src="docs/az-gcp-interconnect.svg" alt="Azure to Google Cloud Multicloud Interconnect — end-to-end path: an Azure spoke VNet peers to a hub VNet holding an ExpressRoute gateway, which connects to a MultiCloud-tier ExpressRoute circuit paired by activation key with a Google Partner Cross-Cloud Interconnect transport over a Multicloud managed interconnect of two edges with two MACsec links each, landing in a Google-managed peering network that is VPC-peered to the lab VPC and its VM. A dashed measurement plane shows a Container Instances prober in the hub and the spoke VM both probing the GCP private IP and reporting to a collector on the VM." width="100%">
  </picture>
</p>

<p align="center">
  <a href="https://app.diagrams.net/?url=https%3A%2F%2Fraw.githubusercontent.com%2Fdmauser%2Fazure-gcp-interconnect-lab%2Fmain%2Fdocs%2Faz-gcp-interconnect.drawio">
    <img alt="Open in diagrams.net" src="https://img.shields.io/badge/Open%20in-diagrams.net-F08705?logo=diagramsdotnet&logoColor=white">
  </a>
</p>

The dotted teal edges are the **measurement plane**. They observe the path; they never
carry it. Nothing about the circuit, the transport, the VPC peering or the gateway changes
when the probe is enabled.

> [!NOTE]
> **Why the VM is in East US 2 while the gateway is in East US.** This is not a design
> choice — it is two constraints colliding. A `MultiCloud` circuit is evaluated as a *Local*
> circuit, so its gateway can only attach to the region matching the circuit's peering
> location (`useast` → East US). But the subscription this lab was built on could not
> deploy VMs in East US (every VM SKU restricted at `Location` scope). Gateways are not
> VMs, so only the VM had to move. Hence the hub/spoke split, and hence the
> [latency probe](#latency-probe) — it measures how much of the end-to-end latency is this
> forced extra hop rather than the interconnect. Full detail in
> [Why hub/spoke instead of one VNet](#why-hubspoke-instead-of-one-vnet).

<details>
<summary><b>Same topology as a Mermaid diagram</b> — renders inline, easier to diff in pull requests</summary>

```mermaid
%%{init: {"theme":"base","themeVariables":{"fontFamily":"Segoe UI, Helvetica, Arial, sans-serif","lineColor":"#8C9AAB","edgeLabelBackground":"#EDF2F7"}}}%%
flowchart TB
    classDef azure  fill:#1668C1,stroke:#7CC3FF,stroke-width:1.5px,color:#FFFFFF
    classDef gcp    fill:#1E8E3E,stroke:#81C995,stroke-width:1.5px,color:#FFFFFF
    classDef fabric fill:#4B5563,stroke:#D1D5DB,stroke-width:1.5px,color:#FFFFFF
    classDef net    fill:#334155,stroke:#94A3B8,stroke-width:1.5px,color:#E2E8F0
    classDef probe  fill:#0E7490,stroke:#67E8F9,stroke-width:1.5px,color:#FFFFFF

    OPERATOR["<b>Operator browser</b><br/>http://&lt;azure vm public ip&gt;:8080<br/><i>NSG-restricted to the operator /32</i>"]:::probe

    subgraph AZURE["☁️ Microsoft Azure · your subscription"]
        direction TB
        AZVM["<b>vm-mcilab-azure</b><br/>Standard_B1s · Ubuntu 24.04<br/>10.100.1.4 · MTU 1400<br/>prober + collector + dashboard :8080<br/><i>spoke vnet-mcilab-spoke · 10.100.1.0/24 · East US 2</i>"]:::azure
        ERGW["<b>ergw-mcilab</b><br/>ExpressRoute gateway · Standard SKU<br/>BGP peers 10.100.0.4 – .7<br/><i>hub vnet-mcilab-hub · GatewaySubnet 10.100.0.0/27 · East US</i><br/><i>must be East US — a MultiCloud circuit is Local to useast</i>"]:::azure
        ACIPROBE["<b>ci-mcilab-probe</b><br/>Container Instances · 0.5 vCPU / 0.5 GB<br/>ICMP + TCP-connect RTT prober<br/><i>snet-mcilab-probe · 10.100.0.32/27 · delegated · East US</i>"]:::probe
        AZSEC["nsg-mcilab-vm<br/>SSH from operator /32<br/>any from 10.200.0.0/16"]:::net
    end

    subgraph EDGE["🔗 Multicloud managed interconnect · existing, or built by Terraform"]
        direction TB
        CKT["<b>Multicloud Interconnect circuit</b><br/>erc-mcilab-gcp · tier MultiCloud<br/>provider GCP · peering location useast · azapi"]:::fabric
        TR["<b>Partner Cross-Cloud Interconnect transport</b><br/>tr-mcilab-azure · profile azure-eastus · BPS_1G<br/>advertisedRoutes 10.200.0.0/16"]:::fabric
        PN["<b>Google-managed peering network</b><br/>transport-…-vpc · MTU 8896"]:::fabric
        subgraph E1["Edge 1 · MACsec"]
            L1["Link 1 · MSEE 1 ⇄ Google edge"]:::fabric
            L2["Link 2 · MSEE 2 ⇄ Google edge"]:::fabric
        end
        subgraph E2["Edge 2 · MACsec"]
            L3["Link 3 · MSEE 3 ⇄ Google edge"]:::fabric
            L4["Link 4 · MSEE 4 ⇄ Google edge"]:::fabric
        end
    end

    subgraph GCPC["🟩 Google Cloud · your project · us-east4"]
        direction TB
        PEER["<b>peer-mcilab-transport</b><br/>VPC Network Peering<br/>import + export custom routes"]:::gcp
        GCPVM["<b>vm-mcilab-gcp</b><br/>e2-micro · Ubuntu 24.04 · us-east4-a<br/>10.200.1.2 · MTU 1400<br/><i>vpc-mcilab (MTU 1400) · snet-mcilab-vm 10.200.1.0/24</i>"]:::gcp
        GCPFW["fw-mcilab-ssh · operator /32 + IAP<br/>fw-mcilab-from-azure · 10.100.0.0/16"]:::net
    end

    AZVM ==>|"VNet peering · allow_gateway_transit + use_remote_gateways"| ERGW
    ERGW ==>|"ExpressRoute connection · conn-mcilab-to-gcp"| CKT
    CKT --- L1 & L2 & L3 & L4
    L1 & L2 & L3 & L4 --- TR
    TR ==> PN
    PN <==>|"DYNAMIC_PEERING_ROUTE in · SUBNET_PEERING_ROUTE out"| PEER
    PEER ==> GCPVM

    AZVM --- AZSEC
    GCPVM --- GCPFW

    ACIPROBE -. "latency samples · HTTP POST over the peering" .-> AZVM
    OPERATOR -. "dashboard · TCP 8080" .-> AZVM
    ACIPROBE -. "ICMP + TCP 22 RTT · East US vantage point" .-> GCPVM
    AZVM -. "ICMP + TCP 22 RTT · East US 2 vantage point" .-> GCPVM

    style AZURE fill:#0F1B2D,stroke:#2E90FA,stroke-width:2px,color:#7CC3FF
    style EDGE  fill:#1A1F27,stroke:#9CA3AF,stroke-width:2px,color:#D1D5DB
    style GCPC  fill:#0F2417,stroke:#34A853,stroke-width:2px,color:#81C995
```

</details>

### The one thing to understand first

This is **not** a Megaport/Equinix cloud-router setup, and it is not a Dedicated or
Partner Interconnect with a Cloud Router either. It uses a Google Cloud
**Partner Cross-Cloud Interconnect** *transport* paired with
[Azure Multicloud Interconnect (Preview)](https://learn.microsoft.com/azure/multicloud-interconnect/overview),
and the two cloud providers own everything in between.

> [!IMPORTANT]
> **There is no BGP session, VLAN, MD5 key, Cloud Router or 169.254.x.x peering to
> configure anywhere in this lab.** Every instinct carried over from a traditional
> ExpressRoute or Cloud Interconnect build is wrong here.

| | |
|---|---|
| **The underlay** | Owned by Microsoft and Google. Pairing happens by **activation key**: Azure mints it on the circuit, the GCP transport redeems it. |
| **GCP attach point** | A transport (`gcloud network-connectivity transports`) that lands in a **Google-managed peering network**. You peer your VPC to it with `import_custom_routes` + `export_custom_routes`. |
| **Azure attach point** | A normal ExpressRoute gateway + connection. |
| **Preview limits** | Exactly **one** gateway connection per circuit; **1 Gbps** only (`BPS_1G` on the `azure-eastus` profile). |

### Why hub/spoke instead of one VNet

Two hard constraints collide, and the hub/spoke shape is the only thing that satisfies
both:

<table>
<tr><th width="50%">1 · The gateway must be in East US</th><th width="50%">2 · The VM could not be in East US</th></tr>
<tr valign="top"><td>

A **MultiCloud-tier** circuit is treated as a **Local** ExpressRoute circuit, and a Local
circuit attaches only to the one Azure region designated for its peering location
(`useast` → **East US**). Connecting a gateway in any other region fails with
`InvalidParameter`, and the MultiCloud tier has **no Standard/Premium upgrade path**.

`scripts/00-configure` maps the circuit's peering location to the required hub region for
you.

</td><td>

The subscription this lab was built on had **no VM capacity in East US** — every VM SKU
was `NotAvailableForSubscription` at `Location` scope — so the VM lands in **East US 2**.

This one is subscription- and time-specific. `00-configure` checks the VM size you pick
(a `Location` restriction fails, a `Zone` restriction is fine). Check yours by hand:

```powershell
az vm list-skus -l eastus --size Standard_B1s --all -o table
```

If East US works for you, set `azure_location = "eastus"`.

</td></tr>
</table>

**Gateways are not virtual machines**, so the gateway is perfectly happy in East US — only
the VM has to move. The spoke reaches GCP through the hub's gateway via peering with
`allow_gateway_transit` + `use_remote_gateways`, and ExpressRoute advertises the spoke
prefix to GCP automatically.

<sub>More in [lesson 12](docs/lessons-learned.md#12-azure-side-lessons-that-carried-over-from-the-aws-lab).</sub>

### What this repo builds

```
                    built by this repo          never touched by this repo
  Azure   ─────────────────────────────────    ──────────────────────────────
          hub VNet + GatewaySubnet                 the MCI circuit *
          ExpressRoute gateway (Standard)
          ExpressRoute connection
          spoke VNet + peering (both ways)
          NSG, public IP, Ubuntu VM
          Container Instances probe (optional)

  GCP     VPC (MTU 1400), subnet                   the Partner Cross-Cloud
          VPC peering to the transport's             Interconnect transport *
            peering network
          firewall rules, Ubuntu VM

  * unless interconnect_mode = "create" — see Configuration
```

```
.
├── terraform/            one root module; Azure and GCP split into separate files
│   ├── interconnect.tf   only used when interconnect_mode = "create"
│   ├── latency-probe.tf  ACI prober in the hub (optional)
│   ├── observability.tf  Log Analytics + Connection Monitor (optional)
│   ├── dashboard.tf      Azure Monitor workbook over the above (with enable_observability)
│   ├── cloudinit/        MTU 1400 clamp, probe + collector on the Azure VM
│   └── probe/            prober.py · collector.py
├── scripts/              00-prereqs · gcp-login · 00-configure · 01-discover · 02-verify
│                         04-routes · 05-latency · 99-destroy · render-diagrams
│                         (.ps1 everywhere, .sh twins for configure/verify/routes/latency/destroy)
└── docs/                 control-plane.md · lessons-learned.md · sample-routes.txt
                          az-gcp-interconnect.drawio (+ light/dark .svg exports)
```

Every script is PowerShell-first; five of them ship a bash twin that takes the same flags.
There is no `03-` — the numbering gap is deliberate.

| Script | PowerShell | bash | What it does |
|---|---|---|---|
| `00-prereqs` | `pwsh scripts/00-prereqs.ps1` | — | Tooling and sign-in check for both clouds, including ADC; reports the public IP that will be allow-listed. |
| `gcp-login` | `pwsh scripts/gcp-login.ps1` | — | Ensures a gcloud session **and** Application Default Credentials, sets the ADC quota project, enables the `compute` and `networkconnectivity` APIs. |
| `00-configure` | `pwsh scripts/00-configure.ps1` | `./scripts/00-configure.sh` | Interactive setup end to end; writes `terraform.tfvars`. |
| `01-discover` | `pwsh scripts/01-discover.ps1` | — | For `existing` mode: finds the circuit and its paired transport, checks both are ready, writes `discovery.json` (gitignored). |
| `02-verify` | `pwsh scripts/02-verify.ps1` | `./scripts/02-verify.sh` | Post-deploy: learned routes, transport, peering + imported routes, ping, MTU, traceroute, probe health. |
| `04-routes` | `pwsh scripts/04-routes.ps1` | `./scripts/04-routes.sh` | Read-only routing dump on both ends. |
| **`05-latency`** | **`pwsh scripts/05-latency.ps1`** | **`./scripts/05-latency.sh`** | **Reads the collector and prints the two vantage points' percentiles. See [Latency probe](#latency-probe).** |
| `99-destroy` | `pwsh scripts/99-destroy.ps1` | `./scripts/99-destroy.sh` | Teardown, plus a check that nothing billable is left in either cloud. |
| `render-diagrams` | `pwsh scripts/render-diagrams.ps1` | — | Re-exports `docs/az-gcp-interconnect.drawio` to the light and dark SVGs (needs draw.io desktop). |

---

## Before you start

> [!IMPORTANT]
> **The lab will not run without all five items below.** `scripts/00-configure` checks
> every one of them and stops with a specific message if something is missing — run it
> first and let it tell you, rather than finding out 25 minutes into a gateway build.

### Prerequisites checklist

| ✔ | You need | How to get it / check it |
|---|---|---|
| 1 | **An Azure subscription** — and its subscription ID | `az login` then `az account show --query id -o tsv` |
| 2 | **A GCP project with billing enabled** — and its project ID | `gcloud projects describe <gcp-project-id>` · `gcloud billing projects describe <gcp-project-id>` |
| 3 | **An Azure Multicloud Interconnect circuit** for provider `GCP` (SKU tier `MultiCloud`), `Provisioned`, with **zero** gateway connections already on it | `az network express-route list --query "[?sku.tier=='MultiCloud'].{name:name,rg:resourceGroup,peering:serviceProviderProperties.peeringLocation}" -o table` |
| 4 | **A Partner Cross-Cloud Interconnect transport**, already paired with that circuit and `ACTIVE`, plus its `peeringNetwork` | `gcloud network-connectivity transports list --region us-east4` → `transports describe <name> --region us-east4 --format="value(state,peeringNetwork)"` |
| 5 | **Permissions in both clouds** | see [Permissions](#permissions) below |

> [!NOTE]
> **Items 3 and 4 already exist?** That is the default — `interconnect_mode = "existing"`,
> and `scripts/00-configure` discovers the circuit, the transport and its peering network
> for you, so you never type them by hand.
>
> **Don't have them yet?** Terraform can build both, Azure-first, with
> `interconnect_mode = "create"`. Then you only need items 1, 2 and 5 — but read the
> [billing warning](#where-the-interconnect-comes-from) first, because the GCP transport is
> billed by Google.

Two more things, both handled for you:

- **SSH key** — an RSA 4096 key generated lab-scoped into `ssh/mcilab.pem` by Terraform.
  Set `ssh_public_key` to reuse your own instead.
- **Your public IP** — auto-detected via `ifconfig.me` and pinned as a `/32` into both the
  NSG and the GCP firewall. Override with `my_public_ip` if detection is wrong (VPN,
  CGNAT, split tunnel).

> [!WARNING]
> **Azure MCI is in preview and allows exactly one gateway connection per circuit.**
> If your circuit already has a connection, this lab cannot attach to it — delete the
> existing connection first, or use a different circuit. `scripts/00-configure` and
> `scripts/01-discover.ps1` both check this explicitly.

### Tooling

| Tool | Minimum | Install (Windows) | Install (macOS/Linux) |
|---|---|---|---|
| Azure CLI | 2.50.0 | `winget install Microsoft.AzureCLI` | `brew install azure-cli` |
| Terraform | 1.6.0 (`versions.tf`) | `winget install Hashicorp.Terraform` | `brew install terraform` |
| Google Cloud CLI | 550.0.0 (for `network-connectivity transports`) | `winget install Google.CloudSDK` | `brew install --cask google-cloud-sdk` |
| `jq` (bash scripts only) | — | — | `brew install jq` |

Run `pwsh scripts/00-prereqs.ps1` to verify all three are installed, on `PATH`, and
signed in. `ssh` is only needed for the data-plane checks in `02-verify` and
`04-routes -IncludeGuest`.

### Permissions

| Cloud | Needs |
|---|---|
| **Azure** | Contributor on the subscription, plus at least Network Contributor on the resource group holding the circuit (`existing` mode). Same subscription, so no circuit authorization key is required. |
| **GCP** | `roles/networkconnectivity.transportAdmin` and `roles/compute.networkAdmin` for the transport and the VPC peering, plus rights to create VMs and firewall rules and to enable services (Owner/Editor on a lab project covers all of it). |

<details>
<summary>Signing in to Google Cloud</summary>

Terraform's google provider authenticates with **Application Default Credentials**, which
are separate from `gcloud auth login`. A valid gcloud session with no ADC fails at plan
time with *"could not find default credentials"*.

```powershell
pwsh scripts/gcp-login.ps1 -GcpProject <gcp-project-id>
```

It checks the gcloud account, runs `gcloud auth application-default login` if ADC is
missing, sets the ADC quota project, and enables `compute.googleapis.com` and
`networkconnectivity.googleapis.com`. `00-configure` performs the same steps.

</details>

### Cost

> [!NOTE]
> The figures below are **indicative**. The only cost figure stated in this repo's code is
> the ExpressRoute gateway's (`~USD 0.19/hr`, in `variables.tf`); the remaining Azure
> lines use the same SKUs as the
> [AWS version of this lab](https://github.com/dmauser/azure-aws-interconnect-lab#cost).
> Re-price everything for your own region.

| Item | ~USD/mo |
|---|---|
| **Azure ExpressRoute gateway (`Standard`)** — ~0.19/hr | **~140** |
| Azure public IP (VM only — the gateway's is platform-managed) | ~4 |
| Azure VM `Standard_B1s` + 30 GB `Standard_LRS`, nightly auto-shutdown | ~9 |
| Azure Container Instances `ci-mcilab-probe` — 0.5 vCPU / 0.5 GB, **always-on** | ~16 |
| GCP `e2-micro` + 10 GB `pd-standard` + ephemeral external IP | small — check GCP pricing |
| Azure MCI circuit + egress | **0** during preview (per `00-configure`) |
| Azure Monitor workbook (interconnect dashboard) | **0** |
| **GCP Partner Cross-Cloud Interconnect transport** (`create` mode) | **billed by Google — not quantified here** |

> [!WARNING]
> **The ExpressRoute gateway is ~85% of the Azure-side cost**, and `Standard` is already
> the cheapest ExpressRoute-capable SKU. It bills hourly from the moment it exists.
> **Run [the teardown](#step-4--tear-down) when you are done.**

> [!IMPORTANT]
> **The [latency probe](#latency-probe) container group is a real recurring cost.** Azure
> Container Instances bills **per vCPU-second and per GB-second** for the lifetime of the
> group, and the probe runs continuously — a probe that stops measuring is useless — so
> the charge scales with uptime rather than traffic. Set `enable_latency_probe = false` if
> you do not want it.

<details>
<summary>Cost choices baked into the design</summary>

- **VPC peering, not a Cloud Router/VLAN attachment** — the transport's peering network is
  the attach point, so there is nothing else to provision on the GCP side.
- **Public IPs, not Azure Bastion or IAP-only access**, locked to your detected `/32`
  (`fw-mcilab-ssh` also admits IAP's `35.235.240.0/20`).
- `Standard_LRS` / `pd-standard` disks, smallest burstable sizes, nightly auto-shutdown on
  the Azure VM (2000 Central Standard Time).
- Flow logs are **off** by default — see [`enable_flow_logs`](#optional-features).

</details>

---

## Deploy

> Total wall-clock: **~30 minutes** with an existing pair, almost all of it the
> ExpressRoute gateway; **~45 minutes** in `create` mode.

### Step 1 — Configure

> First confirm you have everything on the
> **[prerequisites checklist](#prerequisites-checklist)** — most notably an Azure
> subscription, a GCP project with billing, and (by default) an existing interconnect pair.

One interactive script validates your tooling, signs you in to both clouds (including
ADC), picks the subscription and project, chooses the
[interconnect mode](#where-the-interconnect-comes-from), discovers the circuit and the
transport, checks VM capacity in the target region, and writes `terraform.tfvars` for you.
**You should not need to look up a single ID by hand.**

```powershell
pwsh scripts/00-configure.ps1          # bash: ./scripts/00-configure.sh
```

<details>
<summary>Non-interactive, or doing it by hand</summary>

```powershell
# Non-interactive
pwsh scripts/00-configure.ps1 -SubscriptionId <subscription-id> -GcpProject <gcp-project-id> `
  -InterconnectMode existing -CircuitName <circuit> -CircuitRg <rg> -TransportName <transport> -NonInteractive
pwsh scripts/00-configure.ps1 -SubscriptionId <subscription-id> -GcpProject <gcp-project-id> `
  -InterconnectMode create -NonInteractive -Force            # billed, see below

# Or step by step
pwsh scripts/00-prereqs.ps1 -AzureSubscription <subscription-id> -GcpProject <gcp-project-id>
pwsh scripts/01-discover.ps1 -CircuitName <circuit> -CircuitRg <rg> `
  -AzureSubscription <subscription-id> -GcpProject <gcp-project-id>

cd terraform
cp terraform.tfvars.example terraform.tfvars    # then fill in the discovered values
```

bash takes the same options as `--subscription-id`, `--gcp-project`, `--interconnect-mode`,
`--circuit-name`, `--circuit-rg`, `--transport-name`, `--non-interactive`, `--force`, …
</details>

### Step 2 — Build

```powershell
cd terraform
terraform init
terraform plan -out=tfplan
terraform apply tfplan
```

⏱ **~25–30 min.** The ExpressRoute gateway dominates (~25 min on the live run); its
timeouts are set to 90 minutes. This is normal — go and do something else.

In `interconnect_mode = "create"` the first apply **stops on purpose** at the
ExpressRoute connection while the two providers finish pairing — wait, then run
`terraform plan -out=tfplan` / `terraform apply tfplan` again. See
[Where the interconnect comes from](#where-the-interconnect-comes-from).

### Step 3 — Verify

```powershell
cd ..
pwsh scripts/02-verify.ps1             # bash: ./scripts/02-verify.sh
```

See [Verify](#verify) for what it checks and what healthy output looks like.
`terraform output next_steps` prints ready-to-paste SSH and test commands.

### Step 4 — Tear down

```powershell
pwsh scripts/99-destroy.ps1            # bash: ./scripts/99-destroy.sh  (-Force / --force skips the prompt)
```

You are asked to type `DESTROY`. Afterwards the script checks that no gateway and no
container group remain in the resource group and that the VPC is gone — and, in `create`
mode, that the circuit and the transport are gone too (*"YOU ARE STILL BEING BILLED"*
otherwise). In `interconnect_mode = "existing"` the circuit and the transport are left
completely untouched.

---

## Verify

`scripts/02-verify.ps1` checks five things, in this order:

| # | Check | Healthy result |
|---|---|---|
| 1 | Azure gateway learned routes | a prefix inside `10.200.0.0/16` present |
| 2 | GCP transport | state `ACTIVE` |
| 3 | GCP VPC peering + imported routes | peering `ACTIVE`; Azure **spoke** `10.100.1.0/24` imported |
| 4 | Data plane | each VM pings the other's **private** IP; a 1400-byte DF ping passes; `traceroute` from GCP shows no public hops |
| 5 | Latency probe | hub prober running; each vantage point reporting samples |

```
[ok] Azure is learning a prefix inside 10.200.0.0/16 from GCP.
[ok] transport is ACTIVE.
[ok] peering is ACTIVE.
[ok] GCP imports 10.100.1.0/24 over the peering.
All checks passed - the private cross-cloud path is up.
```

On the live run: Azure spoke VM `10.100.1.4` ⇄ GCP VM `10.200.1.2`, **0% loss, ~8 ms
RTT both directions, TTL 62**, and the 1400-byte DF ping (`ping -M do -s 1372`) passed.

> [!NOTE]
> ExpressRoute advertises the **individual VNet prefixes**, not the `10.100.0.0/16`
> supernet. The supernet exists only so the GCP firewall rule can allow the whole Azure
> range in one rule.

`02-verify` checks the power state of both VMs before pinging. If either is stopped
(the Azure VM has a nightly auto-shutdown), it fails with the `az vm start` /
`gcloud compute instances start` command to run instead of timing out on SSH.

### Interconnect dashboard

`terraform/dashboard.tf` deploys an Azure Monitor workbook, **`mcilab - Azure <-> GCP
interconnect`**, whenever `enable_observability = true`. Open it with:

```powershell
terraform -chdir=terraform output -raw dashboard_url
```

It shows, on one page with a time-range picker:

| Section | Source | What to look for |
|---|---|---|
| **Data plane** | Connection Monitor (`NWConnectionMonitorTestResult` / `PathResult`) | Status per test, avg/p95 RTT, failed-check %, ICMP jitter, latest traceroute path |
| **Control plane** | ER gateway platform metrics | Routes learned from / advertised to each BGP peer, route churn, bits/s, CPU, active flows |
| **Interconnect** | ExpressRoute circuit + connection metrics | Multicloud bits in/out on the circuit, **QoS drops** (non-zero = traffic hit the circuit bandwidth), connection bits in/out. The connection panel appears only when `create_interconnect = true` |
| **Traffic** | Traffic Analytics (`NTANetAnalytics`) | Bytes and top flows to/from the GCP VPC (`gcp_vpc_cidr`). Only included when `enable_flow_logs` and `enable_traffic_analytics` are both on |

Reading it:

- **Empty data-plane charts almost always mean the Azure VM is deallocated.** Connection
  Monitor probes *from* that VM, so the nightly auto-shutdown stops the samples. The
  gateway metrics keep reporting regardless.
- **Routes learned from peer dropping to zero** is the control-plane signature of a broken
  interconnect, and it explains a data-plane failure before anyone opens a shell.
- **Several distinct traceroute paths is normal.** The gateway runs multiple instances and
  traceroute lands on different ones. Watch for a *new* next hop, not the count.

What it looks like on the live lab with **Last 6 hours** selected. Avg RTT is about 7.7 ms
for ICMP and 9 ms for TCP/22, with 0% failed checks and four BGP peers (one route learned
and two advertised per peer). There is no route churn and no QoS drops. The traceroute
tile says *No samples in range* because the latest path record is older than 6 hours
(Connection Monitor logs path results far less often than RTT samples); widen the range to
24 hours to see them. The probe dashboard's public IP is
redacted.

![Interconnect dashboard workbook over the last 6 hours: data plane (RTT, failed checks, jitter), control plane (BGP routes learned/advertised, churn, gateway bits/CPU/flows) and circuit/connection throughput with zero QoS drops](docs/workbook-6h.png)

Workbooks are free and every panel reads data the lab already collects, so the dashboard
adds no cost. It is Azure-only: the GCP side of the transport reports to Cloud Monitoring,
which a workbook cannot read. The hub-vantage latency lives on the
[probe dashboard](#latency-probe).

### Dumping every routing table

`02-verify` answers *"is the path up?"*. When you need to see **what each device
actually believes**, use the route dump instead — it is strictly read-only:

```powershell
pwsh scripts/04-routes.ps1                       # bash: ./scripts/04-routes.sh
pwsh scripts/04-routes.ps1 -IncludeGuest         # also SSH for the kernel route tables + MTU
pwsh scripts/04-routes.ps1 -Json | ConvertFrom-Json
pwsh scripts/04-routes.ps1 -OutFile routes.txt   # keep a transcript
```

📄 **Sample output → [`docs/sample-routes.txt`](docs/sample-routes.txt)** — a complete
dump taken from a live deployment of this lab, with the project and subscription
identifiers replaced by placeholders and the Azure platform default routes trimmed.
Compare your run against it: a healthy lab should match it almost line for line.

<details>
<summary>The two lines that prove the interconnect is carrying traffic</summary>

```text
=== Azure 1/5  ExpressRoute gateway - LEARNED routes (inbound) ===

network       origin  asPath      sourcePeer  nextHop    weight
-------       ------  ------      ----------  -------    ------
10.200.0.0/16 EBgp    12076-16550 10.100.0.4  10.100.0.4  32769   <- GCP prefix, learned over BGP

=== GCP 3/4  Routes over the peering (INCOMING = from Azure, OUTGOING = to Azure) ===

destRange     type                  nextHopRegion priority imported
---------     ----                  ------------- -------- --------
10.100.1.0/24 DYNAMIC_PEERING_ROUTE us-east4             0     True   <- Azure prefix, imported
```

`origin EBgp` on the Azure side and `DYNAMIC_PEERING_ROUTE` with `imported True` on the
GCP side are the two facts that distinguish a working interconnect from a merely
*provisioned* one.

</details>

| # | Section | Answers |
|---|---|---|
| Azure 1 | ER gateway **learned** routes | what Azure received from GCP |
| Azure 2 | BGP peer status | are the four sessions up, and how many routes each |
| Azure 3 | ER gateway **advertised** routes, per peer | what Azure sent to GCP |
| Azure 4 | Effective routes on the VM NIC | what the Azure data plane actually uses (says so if the VM is deallocated) |
| Azure 5 | Circuit route table at the Microsoft edges | what the edges between the clouds hold — the portal's circuit **Routes** blade, sampled six times and merged ([how](docs/control-plane.md#circuit-route-table--the-microsoft-edges)) |
| GCP 1 | Transport | state, bandwidth, remote profile, advertised routes, peering network |
| GCP 2 | VPC peering | state and the `importCustomRoutes` / `exportCustomRoutes` flags |
| GCP 3 | Routes over the peering | `INCOMING` (Azure prefixes) and `OUTGOING` (GCP subnet) |
| GCP 4 | VPC routes | static/subnet routes only — peering routes live in section 3 |
| Guest | Kernel routes on both VMs | with `-IncludeGuest`, incl. the 1400 MTU |

> [!TIP]
> Azure 3 and GCP 2 are the ones `02-verify` never shows, and they are where one-way
> failures hide. **If GCP cannot reach the Azure spoke, check Azure 3 first** — a missing
> `10.100.1.0/24` there means gateway transit on the hub/spoke peering is not set up.
> **If Azure cannot reach GCP but GCP is learning nothing, check GCP 2** —
> `importCustomRoutes = False` leaves the peering `ACTIVE` but useless.

Every section runs independently, so a failure in one still prints the rest — which is
precisely what you need when the path is half-broken.

> [!NOTE]
> `-OutFile` writes **only** the routing output. The PowerShell transcript banner — which
> records your username, machine name and full command line — is stripped. The output
> still contains your project ID/number; redact before sharing.

**If only one direction works, or a prefix is missing** →
[docs/control-plane.md](docs/control-plane.md) explains how the two sides exchange
prefixes and how to read the output of each.

---

## Latency probe

`02-verify` answers *"is the path up?"*. The latency probe answers *"what does the path
cost in milliseconds, and how much of that is the lab's own topology?"*

### What it measures

Two vantage points probe the **same** target — the GCE VM's **private** IP across the
interconnect — with the same prober, every 5 seconds by default:

- **ICMP echo** (raw socket), and
- **TCP-connect RTT to port 22**, which is the number that matters, because it measures a
  full handshake through the same path a real application would take.

| Vantage point | Where it runs | Why it exists |
|---|---|---|
| **`azure-hub-eastus`** | `ci-mcilab-probe`, an Azure Container Instances group in `snet-mcilab-probe` (`10.100.0.32/27`), sitting **beside the ExpressRoute gateway** | The floor. This is as close to the circuit as anything in the lab can get. |
| **`azure-spoke-eastus2`** | `vm-mcilab-azure`, the VM that was already there | What a workload in this lab actually experiences, one VNet peering hop further out. |

Both POST their samples over the existing hub↔spoke peering to a collector on
`vm-mcilab-azure` (port `8080`), which also serves the dashboard and keeps 7 days of
samples. **Nothing about the transport layer changes** — the circuit, the transport, the
VPC peering and the gateway are all untouched.

### Results

Measured on the live run over a **5-minute window, 0% loss**, against the GCE VM's
**private** IP:

| Vantage point | ICMP p50 | TCP/22 p50 |
|---|---|---|
| **`azure-hub-eastus`** — ACI, beside the ER gateway | **3.54 ms** | **5.7 ms** |
| `azure-spoke-eastus2` — the existing VM | 7.85 ms | 9.6 ms |

**The forced region split costs ~3.85 ms of RTT at p50 — ~40% of the spoke
measurement.** The dashboard capture below, over a 15-minute window, shows the same
picture at TCP p50: hub 5.69 ms vs spoke 9.59 ms, **+3.90 ms (41%)**.

Read the **p50**, not the tails: this is a shared lab on burstable instances
(`Standard_B1s` and `e2-micro`). ICMP runs consistently below TCP because it is answered
by the kernel rather than by `sshd` accepting a connection.

Your own numbers will differ; regenerate them any time with `05-latency.ps1`.

That is the price of the Local-circuit rule and the East US VM restriction colliding: the
gateway has to live in the hub and the VM in the spoke, and the extra region hop is
measurable. On a subscription that can build VMs in East US, collapsing to a single VNet
should recover most of it.

### Viewing the dashboard

```powershell
pwsh scripts/05-latency.ps1                 # bash: ./scripts/05-latency.sh
pwsh scripts/05-latency.ps1 -Window 5m      # bash: ./scripts/05-latency.sh --window 5m
```

It prints four sections — the hub prober's container state (private IP, restarts), the
collector's health, `samples`/`min`/`p50`/`p95`/`p99`/`max`/`loss%` per vantage point for
`tcp/22` and `icmp`, and the region-split delta — then the URL of the live chart:

```
=== 4/4  Cost of the region split ===
  azure-hub-eastus           p50  <hub p50> ms
  azure-spoke-eastus2        p50  <spoke p50> ms

  region-split cost : <delta> ms  (<n>% of the spoke figure)
  That much of the spoke measurement is the inter-region hop, not the interconnect.

  Live chart: http://<azure vm public ip>:8080
```

`-Window` accepts `15m`, `1h` (default), `6h`, `24h`, `7d` or a number of seconds.

> [!TIP]
> **Use a short window right after bring-up.** The probe starts with the first apply,
> long before the ExpressRoute connection exists. On the live run the default 1-hour
> window reported **91% loss** straight after the second apply — every one of those
> samples was a genuine timeout on a path that was not built yet. `-Window 5m` showed
> **0%**.

The NSG restricts port 8080 to the operator `/32` that `00-configure` detected, exactly
like SSH. If the collector is unreachable, your public IP has probably changed — re-run
`00-configure` (or set `probe_dashboard_allowed_cidrs`) and re-apply.

### What the dashboard looks like

![The latency dashboard, showing the region-split banner, the measured path, per-vantage percentiles and the median-RTT chart](docs/latency-dashboard.png)

Top to bottom:

| Element | What it tells you |
|---|---|
| **Window selector** — `15m` / `1h` / `6h` / `24h` / `7d` | Re-aggregates everything on the page. `7d` is the full retention. |
| **Region-split banner** | The headline: hub p50 vs spoke p50, the delta, and what share of the spoke figure is the inter-region hop rather than the interconnect. |
| **Measured path** | ACI prober → ExpressRoute gateway → Azure Multicloud Interconnect circuit → Partner Cross-Cloud Interconnect transport → VPC peering → GCE `10.200.1.2` in `us-east4`, with each prober's current p50 on its node. |
| **Vantage cards** | Per-vantage percentiles and loss for TCP and ICMP, plus sample counts, so a silently dead prober is obvious. |
| **Median RTT over time** | Both vantage points on one axis. Gaps mean no successful probe in that bucket, so packet loss shows up as a hole rather than a straight line across it. |

> [!NOTE]
> The screenshot is a real capture of this lab shortly after bring-up. The ~28% loss on
> its vantage cards is the pre-link warmup described above, still inside its 15-minute
> window — not a property of the interconnect.

### Sharing the dashboard

To let colleagues see it, widen the NSG source list:

```hcl
# terraform.tfvars
probe_dashboard_allowed_cidrs = ["0.0.0.0/0"]   # null = operator IP only (default)
```

Know what that does before you set it:

- The dashboard is **plain HTTP with no authentication**.
- Anyone who finds the address can read your topology, your CIDRs and the GCE target's
  private IP.
- It does **not** open the write path. The collector rejects ingest from anything outside
  `COLLECTOR_INGEST_CIDRS` (private space by default), and the NSG's ingest rule only
  admits the hub. SSH stays restricted to your own IP regardless of this setting.

Treat an open value as temporary and set it back to `null` when you are done sharing.

### Why the prober runs in ACI and the dashboard on the VM

The probe belongs in the East US hub, beside the gateway — that is the only place it
measures the interconnect rather than the peering, and a `data.tf` precondition refuses a
probe subnet outside the hub. But on the subscription this lab was built on, East US
could not host a VM, Container Apps failed with `AKSCapacityHeavyUsage`, and App Service
reported a quota of 0. **VNet-injected Container Instances works — but only ever gets a
private IP**, so it cannot host the dashboard. Hence the split: prober in the hub where
the latency is, collector and dashboard on the spoke VM where the public IP already
exists.

> [!TIP]
> Container Instances constraints that are load-bearing here:
> - The probe subnet is **delegated** to `Microsoft.ContainerInstance/containerGroups`
>   and can hold nothing else — a precondition rejects overlap with `GatewaySubnet`.
> - It must be **/27 or larger**; smaller is rejected by ACI at create time, after the
>   25-minute gateway build. (Microsoft recommends /24 or larger for VNet-injected ACI;
>   /27 is enough for this single 0.5-vCPU group.)
> - The image is `mcr.microsoft.com/azurelinux/base/python:3.12`, and the group declares
>   a dummy port `8080` because ACI rejects an `ipAddress` with no ports
>   (`MissingIpAddressPorts`). Nothing listens on it.

---

## Configuration

### Where the interconnect comes from

There are **two layers** here, and they are easy to conflate:

| Layer | What it is | Controlled by |
|---|---|---|
| **Transport** | The Azure MCI circuit and its paired GCP Partner Cross-Cloud Interconnect transport | `interconnect_mode` |
| **Attachment** | This lab hooking onto that transport: the ExpressRoute connection and the VPC peering | `create_interconnect` |

<table>
<tr><th width="50%"><code>interconnect_mode = "existing"</code> — default</th><th width="50%"><code>interconnect_mode = "create"</code></th></tr>
<tr valign="top"><td>

Bring your own. You already own a Multicloud Interconnect circuit and its GCP transport;
Terraform only attaches to them and **never creates or destroys them**.

Supply `express_route_circuit_id`, `gcp_transport_name` and
`gcp_transport_peering_network` — `scripts/00-configure` discovers all three for you.
The peering network is needed because `hashicorp/google` has **no data source** for
transports.

This is the default deliberately: it provisions nothing new on the interconnect itself.

</td><td>

Terraform builds the pair itself, Azure-first:

```
azapi_resource.mci                     Azure mints an
        │                              activationKey, scoped
        │                              to partnerAccountId
        ▼
google_network_connectivity_transport  GCP redeems it against
        │                              the azure-eastus profile
        ▼  peering_network
google_compute_network_peering         lab VPC ⇄ transport
```

`partnerAccountId` defaults to your GCP project ID. `terraform destroy` removes both
sides again.

</td></tr>
</table>

> [!IMPORTANT]
> **`create` mode takes two applies.** The circuit and the transport are created quickly,
> but the two providers then take **~15 minutes** to wire the cross-connect up. Until that
> finishes the circuit sits at `serviceProviderProvisioningState = Provisioning` and
> refuses the ExpressRoute connection.
>
> The first apply therefore builds everything (the gateway took ~25 min on the live run)
> and stops on a precondition with a plain-English message. **Nothing is broken and
> nothing needs cleaning up** — wait a few minutes and run `terraform plan -out=tfplan` /
> `terraform apply tfplan` again. On the live run the second apply created the connection
> in 6m30s. Watch the pairing with:
>
> ```powershell
> az network express-route show -n erc-mcilab-gcp -g rg-mcilab-gcp `
>   --subscription <subscription-id> --query serviceProviderProvisioningState -o tsv
> gcloud network-connectivity transports describe tr-mcilab-azure --region us-east4 --format="value(state)"
> ```
>
> **Teardown is ordered for you.** Deleting the GCP transport makes Azure deprovision the
> circuit asynchronously; an immediate circuit DELETE fails with *"operation already in
> progress"* (seen live). Terraform therefore waits 180 s (`time_sleep.mci_deprovision`)
> between the two deletes and retries the circuit delete on that error (azapi `retry`). If
> `99-destroy` still reports a leftover circuit, wait for `DeProvisioned` and run
> `terraform -chdir=terraform destroy`.
>
> Full detail in [lesson 1](docs/lessons-learned.md#1-create-mode-needs-two-applies--and-that-is-by-design).

> [!WARNING]
> **Treat `create` as chargeable.** Azure MCI carries no Azure service or egress charge
> during preview, but the **GCP transport is billed on the Google Cloud side at the
> requested bandwidth** (1 Gbps — the only size offered in preview). This repo does not
> quote a price for it; check Google Cloud's Cross-Cloud Interconnect pricing for your
> region. `scripts/00-configure` makes you confirm the charge explicitly (or pass
> `-Force` with `-NonInteractive`) before it will write `interconnect_mode = "create"`.

<details>
<summary>Why this needs <code>azapi</code>, and what the handshake depends on</summary>

- **`azurerm` cannot create the Azure circuit.** Its `sku.tier` validator accepts only
  Basic/Local/Premium/Standard and rejects `MultiCloud` before any API call. The circuit
  is created through **`azapi`** (`MultiCloud_MeteredData`, provider `GCP`, peering
  location `useast`, 1000 Mbps) with `schema_validation_enabled = false`.
- **`properties.partnerAccountId` is required** for the Azure-first flow. Without it the
  create fails with `MultiCloudCircuitActivationKeyOrPartnerAccountIdMissing`. Override
  the default (`gcp_project_id`) with `azure_partner_account_id`.
- **The GCP side is a plain `google_network_connectivity_transport`** with
  `provided_activation_key`, the full-URL `remote_profile`, `network = vpc-mcilab` and
  `advertised_routes = [gcp_vpc_cidr]`. Bandwidth travels inside the key.

> [!IMPORTANT]
> `azure_mci_api_version` must stay at **`2025-09-01` or later**. On `2025-05-01` and
> earlier the circuit's `activationKey` property is *not returned at all* — not empty, not
> an error, simply absent. GCP would be handed a null key and the pairing would fail with
> nothing obvious to point at. The default is `2026-05-01`, verified against the
> live lab to return the key and the circuit `routeTable`, with no Terraform diff.

</details>

### Existing resources this lab attaches to

In `interconnect_mode = "existing"` these are yours to supply. `scripts/00-configure`
discovers every one of them and writes them to `terraform.tfvars`, which is gitignored —
**nothing below ever needs to be committed.**

| Side | Object | Variable | Discovered by |
|---|---|---|---|
| Azure | Subscription | `azure_subscription_id` | `az account list` picker |
| Azure | MCI circuit | `express_route_circuit_id` | filters `az network express-route list` to `sku.tier == MultiCloud` and provider `GCP`; must be `Provisioned` with no connection |
| Azure | Peering location → gateway region | `azure_hub_location` | mapped from the circuit's peering location (`useast` → `eastus`) |
| GCP | Project | `gcp_project_id` | `gcloud` sign-in; billing checked |
| GCP | Transport | `gcp_transport_name` | `gcloud network-connectivity transports list`; must be `ACTIVE` |
| GCP | Transport's peering network | `gcp_transport_peering_network` | read from the transport's `peeringNetwork` |

### Optional features

| Variable | Default | What it does |
|---|---|---|
| `enable_latency_probe` | `true` | The two-vantage [latency probe](#latency-probe): ACI in the hub plus collector/dashboard on the VM. Always-on cost. |
| `enable_observability` | `true` | Log Analytics workspace `law-mcilab` + Connection Monitor `cm-mcilab-azure-to-gcp` probing the cross-cloud path continuously, plus the [interconnect dashboard](#interconnect-dashboard) workbook. |
| `enable_flow_logs` | `false` | VNet flow logs on the spoke → storage. **Off by default**: flow logs authenticate with the storage *account key*, which many subscriptions deny by policy (`KeyBasedAuthenticationNotPermitted`). |
| `create_interconnect` | `true` | Set `false` for **demo mode**: build both landing zones and the gateway but leave the clouds **unjoined** (no ER connection, no VPC peering), then flip to `true` and re-apply to complete the link live. |
| `azure_auto_shutdown_time` | `"2000"` | Nightly auto-shutdown for the Azure VM (Central Standard Time). `null` disables. |
| `my_public_ip` | auto | Detected via `ifconfig.me` and pinned into the NSG and GCP firewall. Set explicitly if detection is wrong. |
| `mtu` | `1400` | GCP VPC MTU and the Azure guest clamp. |

All variables are documented in
[`terraform/terraform.tfvars.example`](terraform/terraform.tfvars.example) and
[`terraform/variables.tf`](terraform/variables.tf).

### Naming

Every resource name derives from **`var.prefix`** (default `mcilab`, which must match
`^[a-z][a-z0-9]{2,11}$`):

| | Name | | Name |
|---|---|---|---|
| Resource group | `rg-mcilab-gcp` | ER gateway | `ergw-mcilab` |
| Azure VM | `vm-mcilab-azure` | ER connection | `conn-mcilab-to-gcp` |
| Hub / spoke VNet | `vnet-mcilab-hub` / `-spoke` | MCI circuit (`create`) | `erc-mcilab-gcp` |
| GCP VM | `vm-mcilab-gcp` | GCP transport (`create`) | `tr-mcilab-azure` |
| GCP VPC / subnet | `vpc-mcilab` / `snet-mcilab-vm` | VPC peering | `peer-mcilab-transport` |
| Probe container group | `ci-mcilab-probe` | GCP firewall | `fw-mcilab-ssh` / `fw-mcilab-from-azure` |

The resource group is `rg-<prefix>-gcp` — named for the cloud it connects to, so it
cannot collide with another `mcilab` lab (for example the Azure↔AWS one) in the same
subscription. Override it with `azure_resource_group_name`. Labs built before this
default used `rg-mcilab-azure`; pin that value in `terraform.tfvars` to keep such a lab,
because changing the name replaces the group and everything in it.

**The scripts hardcode none of these** — they read the
[`resource_names`](terraform/outputs.tf) output instead (falling back to prefix-derived
names only in `99-destroy`, if state is already gone):

```powershell
terraform output -json resource_names
```

> [!NOTE]
> `var.prefix` feeds the resource group name, so changing it on an existing deployment
> forces a destroy/recreate of everything. Fold a rename into a teardown/rebuild.

---

## Security notes

- `terraform.tfvars`, `*.tfstate*`, `ssh/` and `*.log` are gitignored. No subscription,
  tenant, project or resource identifier is committed anywhere in this repo.
- The lab SSH key is generated by Terraform and therefore **stored in state**. Acceptable
  for a throwaway lab with a local backend; do not copy this pattern into anything real.
- **The interconnect activation key is a credential.** In `interconnect_mode = "create"`,
  Azure mints an `activationKey` on the circuit, and redeeming it is what authorises
  pairing that circuit to a GCP project. It is therefore:
  - a `sensitive = true` output (`interconnect_activation_key`), never printed by
    `terraform apply` or by the helper scripts;
  - present in `terraform.tfstate` like any other sensitive value — one more reason state
    is gitignored;
  - **not** to be pasted into chats, issues, or commit messages. Treat a leaked key like a
    leaked token: destroy the circuit and create a new one.
- Existing-mode discovery deliberately avoids calling the transport API through the
  `http` provider: that would have put a GCP access token into Terraform state.
- Both VMs have public IPs for SSH, locked to your `/32` (plus IAP's range on GCP). The
  Azure→GCP rule (`fw-mcilab-from-azure`) admits `10.100.0.0/16` only.

---

## Further reading

| Document | What's in it |
|---|---|
| **[docs/control-plane.md](docs/control-plane.md)** | How ExpressRoute, the GCP transport and the VPC peering exchange prefixes, what healthy output looks like on each side, and what to check when only one direction works. |
| **[docs/lessons-learned.md](docs/lessons-learned.md)** | What cost real time: the two-apply `create` flow, the VPC peering that replaced itself on every plan, the transport's missing data source, ADC vs `gcloud auth login`, the latency-window trap, MTU — plus the Azure-side lessons inherited from the AWS lab and a gotchas quick reference. |
| **[docs/sample-routes.txt](docs/sample-routes.txt)** | A full `04-routes` dump from the live lab. |

### External references

- [Azure Multicloud Interconnect (Preview)](https://learn.microsoft.com/azure/multicloud-interconnect/overview)
- [Azure MCI availability and limits](https://learn.microsoft.com/azure/multicloud-interconnect/availability-limits)
- [Partner Cross-Cloud Interconnect for managed cloud partners overview](https://docs.cloud.google.com/network-connectivity/docs/interconnect/concepts/partner-cci-for-csp-overview)
- [Google Cloud VPC Network Peering](https://cloud.google.com/vpc/docs/vpc-peering)
- [azure-aws-interconnect-lab](https://github.com/dmauser/azure-aws-interconnect-lab) — the AWS version of this lab
