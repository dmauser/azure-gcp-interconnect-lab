#!/usr/bin/env bash
set -euo pipefail

##############################################################################
# Validates the private Azure <-> GCP path over the multicloud interconnect.
#
# Checks the control plane on both sides (is the transport active, is the VPC
# peering up, are the remote prefixes actually being learned?) and then the
# data plane (can the VMs reach each other over private addresses?).
#
# Run after `terraform apply`.
##############################################################################

GCP_PROJECT=''
AZURE_SUBSCRIPTION=''
SKIP_DATA_PLANE=false

FAILED=()

##############################################################################
# Output helpers
##############################################################################

if [[ -t 1 ]]; then
    C_CYAN=$'\033[36m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_RED=$'\033[31m'
    C_RESET=$'\033[0m'
else
    C_CYAN=''
    C_GREEN=''
    C_YELLOW=''
    C_RED=''
    C_RESET=''
fi

Write-Step() { printf '\n%s=== %s ===%s\n' "$C_CYAN" "$1" "$C_RESET"; }
Write-Ok()   { printf '%s  [ok] %s%s\n' "$C_GREEN" "$1" "$C_RESET"; }
Write-Warn() { printf '%s  [warn] %s%s\n' "$C_YELLOW" "$1" "$C_RESET"; }
Write-Bad()  { printf '%s  [FAIL] %s%s\n' "$C_RED" "$1" "$C_RESET"; }
Write-Color() { printf '%s%s%s\n' "$1" "$2" "$C_RESET"; }
Add-Failure() { FAILED+=("$1"); }

Assert-Clean() {
    local stage=$1
    if ((${#FAILED[@]} > 0)); then
        printf '\n%s%s cannot continue:%s\n' "$C_RED" "$stage" "$C_RESET" >&2
        local item
        for item in "${FAILED[@]}"; do
            printf '%s  - %s%s\n' "$C_RED" "$item" "$C_RESET" >&2
        done
        printf '%s%s failed. Fix the items above and re-run.%s\n' "$C_RED" "$stage" "$C_RESET" >&2
        exit 1
    fi
}

usage() {
    cat <<'EOF'
Usage: scripts/02-verify.sh [options]

Validates the private Azure <-> GCP path over the multicloud interconnect.
Run after `terraform apply`.

Options:
  --gcp-project ID
      GCP project to query. Defaults to the Terraform gcp_project_id output.
  --azure-subscription ID
      Azure subscription to query. Defaults to the Terraform
      azure_subscription_id output.
  --skip-data-plane
      Skip SSH-driven VM-to-VM ping, MTU, and traceroute checks.
  -h, --help
      Show this help.
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
            --gcp-project|-GcpProject)
                GCP_PROJECT=${2-}; shift 2 ;;
            --gcp-project=*)
                GCP_PROJECT=${1#*=}; shift ;;
            --azure-subscription|-AzureSubscription)
                AZURE_SUBSCRIPTION=${2-}; shift 2 ;;
            --azure-subscription=*)
                AZURE_SUBSCRIPTION=${1#*=}; shift ;;
            --skip-data-plane|-SkipDataPlane)
                SKIP_DATA_PLANE=true; shift ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                printf 'Unknown option: %s\n\n' "$1" >&2
                usage >&2
                exit 2 ;;
        esac
    done
}

Require-Tool() {
    local name=$1
    local hint=$2

    if ! command -v "$name" >/dev/null 2>&1; then
        Write-Bad "$name not found  ->  $hint" >&2
        Add-Failure "$name not found  ->  $hint"
    fi
}

# gcloud, az and jq on Windows can emit CRLF; strip CRs.
No-Cr() { printf '%s' "${1//$'\r'/}"; }

Tf-Value() {
    No-Cr "$(jq -r "$1 // empty" <<<"$tf_json")"
}

Join-By() {
    local delimiter=$1
    shift
    local first=true
    local item

    for item in "$@"; do
        if [[ "$first" == true ]]; then
            printf '%s' "$item"
            first=false
        else
            printf '%s%s' "$delimiter" "$item"
        fi
    done
}

ip_to_uint() {
    local ip=$1
    local a b c d
    local IFS=.

    read -r a b c d <<<"$ip"
    printf '%u' "$((((10#$a) << 24) + ((10#$b) << 16) + ((10#$c) << 8) + (10#$d)))"
}

Test-CidrContains() {
    local outer=$1
    local inner=$2
    local outer_ip=${outer%/*}
    local outer_len=${outer#*/}
    local inner_ip=${inner%/*}
    local inner_len=${inner#*/}
    local shift_bits
    local outer_uint
    local inner_uint

    # Only IPv4 CIDRs are comparable here, as in the ps1.
    [[ "$outer" =~ ^[0-9]+(\.[0-9]+){3}/[0-9]+$ ]] || return 1
    [[ "$inner" =~ ^[0-9]+(\.[0-9]+){3}/[0-9]+$ ]] || return 1

    if ((inner_len < outer_len)); then
        return 1
    fi
    if ((outer_len == 0)); then
        return 0
    fi

    shift_bits=$((32 - outer_len))
    outer_uint=$(ip_to_uint "$outer_ip")
    inner_uint=$(ip_to_uint "$inner_ip")
    (( (outer_uint >> shift_bits) == (inner_uint >> shift_bits) ))
}

Column-Table() {
    if command -v column >/dev/null 2>&1; then
        column -t -s $'\t'
    else
        cat
    fi
}

# Renders a JSON array as an aligned table of the named properties, like
# Select-Object | Format-Table.
Show-Table() {
    local rows=$1
    shift
    local props_json
    props_json=$(printf '%s\n' "$@" | jq -R . | jq -s -c .)

    printf '\n'
    jq -r --argjson props "$props_json" '
        def cell:
            if . == null then ""
            elif type == "array" then map(tostring) | join(" ")
            else tostring end;
        ($props, ($props | map("-" * length))),
        (.[]? as $r | $props | map(. as $p | $r[$p] | cell))
        | @tsv
    ' <<<"$rows" | tr -d '\r' | Column-Table
    printf '\n'
}

parse_args "$@"

Require-Tool 'jq' 'install jq 1.6 or newer'
Require-Tool 'az' 'install Azure CLI'
Require-Tool 'gcloud' 'install the Google Cloud SDK'
Require-Tool 'terraform' 'install Terraform 1.5 or newer'
if [[ "$SKIP_DATA_PLANE" != true ]]; then
    Require-Tool 'ssh' 'install OpenSSH client'
fi
Assert-Clean 'Tooling'

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
TF_DIR="$REPO_ROOT/terraform"

tf_json=$(terraform -chdir="$TF_DIR" output -json)

if ! jq -e 'has("resource_names") and (.resource_names.value != null)' >/dev/null <<<"$tf_json"; then
    printf "%sTerraform output 'resource_names' is missing. Run 'terraform apply' with the current configuration first.%s\n" "$C_RED" "$C_RESET" >&2
    exit 1
fi

# Names and identity come from Terraform, never from hardcoded defaults.
if [[ -z "$GCP_PROJECT" ]]; then
    GCP_PROJECT=$(Tf-Value '.gcp_project_id.value')
fi
if [[ -z "$AZURE_SUBSCRIPTION" ]]; then
    AZURE_SUBSCRIPTION=$(Tf-Value '.azure_subscription_id.value')
fi
gcp_region=$(Tf-Value '.gcp_region.value')

az_private=$(Tf-Value '.azure_vm_private_ip.value')
az_public=$(Tf-Value '.azure_vm_public_ip.value')
gcp_private=$(Tf-Value '.gcp_vm_private_ip.value')
gcp_public=$(Tf-Value '.gcp_vm_public_ip.value')
gcp_user=$(Tf-Value '.vm_admin_usernames.value.gcp')
key_path=$(Tf-Value '.ssh_private_key_path.value')

interconnect_built=$(No-Cr "$(jq -r '.interconnect_built.value // false' <<<"$tf_json")")
azure_cidr=$(Tf-Value '.cidrs.value.azure_supernet')
azure_spoke_cidr=$(Tf-Value '.cidrs.value.azure_spoke')
gcp_cidr=$(Tf-Value '.cidrs.value.gcp_vpc')

rg_name=$(Tf-Value '.resource_names.value.resource_group')
gw_name=$(Tf-Value '.resource_names.value.er_gateway')
gcp_transport=$(Tf-Value '.resource_names.value.gcp_transport')
gcp_vpc=$(Tf-Value '.resource_names.value.gcp_vpc')
gcp_peering=$(Tf-Value '.resource_names.value.gcp_peering')
azure_vm=$(Tf-Value '.resource_names.value.azure_vm')
gcp_vm=$(Tf-Value '.resource_names.value.gcp_vm')
gcp_zone=$(Tf-Value '.resource_names.value.gcp_zone')
az_vm_state=''
vms_up=true

if [[ "$interconnect_built" != 'true' ]]; then
    printf '\n'
    Write-Color "$C_YELLOW" '*** DEMO MODE ***'
    Write-Color "$C_YELLOW" 'create_interconnect = false, so the clouds are NOT joined.'
    Write-Color "$C_YELLOW" 'Every cross-cloud check below is EXPECTED to fail until you set'
    Write-Color "$C_YELLOW" 'create_interconnect = true and re-run terraform apply.'
    printf '\n'
fi

##############################################################################
Write-Step 'Control plane: Azure gateway learned routes'
##############################################################################

learned_json=$(az network vnet-gateway list-learned-routes \
    --name "$gw_name" --resource-group "$rg_name" \
    --subscription "$AZURE_SUBSCRIPTION" -o json 2>/dev/null || true)

if [[ -n "$learned_json" ]] && jq -e '(.value // []) | length > 0' >/dev/null 2>&1 <<<"$learned_json"; then
    Show-Table "$(jq -c '.value' <<<"$learned_json")" network nextHop origin asPath sourcePeer

    learned_match=false
    while IFS= read -r network; do
        network=$(No-Cr "$network")
        if [[ -n "$network" ]] && Test-CidrContains "$gcp_cidr" "$network"; then
            learned_match=true
            break
        fi
    done < <(jq -r '.value[]?.network // empty' <<<"$learned_json")

    if [[ "$learned_match" == true ]]; then
        Write-Ok "Azure is learning a prefix inside $gcp_cidr from GCP."
    else
        Write-Bad "Azure is NOT learning anything inside $gcp_cidr."
        Add-Failure 'Azure gateway is not learning the GCP prefix'
    fi
else
    Write-Bad 'no learned routes returned; the ExpressRoute connection may still be provisioning.'
    Add-Failure 'No learned routes on the Azure gateway'
fi

##############################################################################
Write-Step 'Control plane: GCP transport'
##############################################################################

transport_json=$(gcloud network-connectivity transports describe "$gcp_transport" \
    --region "$gcp_region" --project "$GCP_PROJECT" --format=json 2>/dev/null || true)

if [[ -n "$transport_json" ]] && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$transport_json"; then
    transport_state=$(No-Cr "$(jq -r '.state // ""' <<<"$transport_json")")
    transport_bw=$(No-Cr "$(jq -r '.bandwidth // ""' <<<"$transport_json")")
    transport_pn=$(No-Cr "$(jq -r '.peeringNetwork // ""' <<<"$transport_json")")
    printf '  state=%s  bandwidth=%s  peeringNetwork=%s\n' "$transport_state" "$transport_bw" "$transport_pn"
    if [[ "$transport_state" == 'ACTIVE' ]]; then
        Write-Ok 'transport is ACTIVE.'
    else
        Write-Bad "transport state is '$transport_state', not ACTIVE."
        Add-Failure 'GCP transport is not ACTIVE'
    fi
else
    Write-Bad "transport $gcp_transport not found in $gcp_region."
    Add-Failure 'GCP transport not found'
fi

##############################################################################
Write-Step 'Control plane: GCP VPC peering + imported routes'
##############################################################################

peerings_raw=$(gcloud compute networks peerings list --network "$gcp_vpc" \
    --project "$GCP_PROJECT" --format=json 2>/dev/null || true)
peering_json='null'
if [[ -n "$peerings_raw" ]] && jq -e . >/dev/null 2>&1 <<<"$peerings_raw"; then
    peering_json=$(jq -c --arg name "$gcp_peering" \
        '[(if type == "array" then .[] else . end) | .peerings[]? | select(.name == $name)][0] // null' \
        <<<"$peerings_raw")
fi

if [[ "$peering_json" != 'null' ]]; then
    p_name=$(No-Cr "$(jq -r '.name // ""' <<<"$peering_json")")
    p_state=$(No-Cr "$(jq -r '.state // ""' <<<"$peering_json")")
    p_details=$(No-Cr "$(jq -r '.stateDetails // ""' <<<"$peering_json")")
    p_import=$(No-Cr "$(jq -r '.importCustomRoutes // "" | tostring' <<<"$peering_json")")
    p_export=$(No-Cr "$(jq -r '.exportCustomRoutes // "" | tostring' <<<"$peering_json")")
    printf '  %s: state=%s (%s)  import=%s export=%s\n' "$p_name" "$p_state" "$p_details" "$p_import" "$p_export"
    if [[ "$p_state" == 'ACTIVE' ]]; then
        Write-Ok 'peering is ACTIVE.'
    else
        Write-Bad "peering state is '$p_state'."
        Add-Failure 'GCP VPC peering is not ACTIVE'
    fi

    imported_json=$(gcloud compute networks peerings list-routes "$gcp_peering" \
        --network "$gcp_vpc" --region "$gcp_region" --direction INCOMING \
        --project "$GCP_PROJECT" --format=json 2>/dev/null || true)
    if [[ -z "$imported_json" ]] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$imported_json"; then
        imported_json='[]'
    fi

    if jq -e 'length > 0' >/dev/null <<<"$imported_json"; then
        Show-Table "$imported_json" destRange type nextHopRegion priority imported
    fi

    spoke_found=false
    any_cidrs=()
    while IFS= read -r dest; do
        dest=$(No-Cr "$dest")
        [[ -z "$dest" ]] && continue
        if [[ "$dest" == "$azure_spoke_cidr" ]]; then
            spoke_found=true
        fi
        if Test-CidrContains "$azure_cidr" "$dest"; then
            any_cidrs+=("$dest")
        fi
    done < <(jq -r '.[]?.destRange // empty' <<<"$imported_json")

    if [[ "$spoke_found" == true ]]; then
        Write-Ok "GCP imports $azure_spoke_cidr over the peering."
    elif ((${#any_cidrs[@]} > 0)); then
        Write-Bad "GCP imports $(Join-By ', ' "${any_cidrs[@]}") but not the spoke prefix $azure_spoke_cidr."
        Add-Failure 'GCP has not imported the Azure spoke prefix'
    else
        Write-Bad "GCP imports no prefix inside $azure_cidr."
        Add-Failure 'GCP has not imported the Azure prefixes'
    fi
else
    Write-Bad "peering $gcp_peering not found on $gcp_vpc."
    Add-Failure 'GCP VPC peering not found'
fi

##############################################################################
if [[ "$SKIP_DATA_PLANE" != true ]]; then
    Write-Step 'Data plane: VM to VM over private addresses'

    # Terraform writes the key world-readable on some hosts, which OpenSSH
    # rejects as "UNPROTECTED PRIVATE KEY FILE". Tighten it first.
    if [[ -n "$key_path" && -f "$key_path" ]]; then
        chmod 600 "$key_path" 2>/dev/null || true
    fi

    ssh_opts=(-i "$key_path" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15)

    # The Azure VM has a nightly auto-shutdown and also hosts the latency
    # collector. A deallocated VM otherwise surfaces as an SSH timeout that
    # looks exactly like an NSG, firewall or routing fault.
    az_vm_state=$(az vm get-instance-view --name "$azure_vm" --resource-group "$rg_name" \
        --subscription "$AZURE_SUBSCRIPTION" \
        --query "instanceView.statuses[?starts_with(code,'PowerState/')].displayStatus | [0]" \
        -o tsv 2>/dev/null | tr -d '\r') || az_vm_state=''
    gcp_vm_state=$(gcloud compute instances describe "$gcp_vm" --zone "$gcp_zone" \
        --project "$GCP_PROJECT" --format='value(status)' 2>/dev/null | tr -d '\r') || gcp_vm_state=''
    if [[ "$az_vm_state" != 'VM running' ]]; then
        Write-Bad "Azure VM $azure_vm is '$az_vm_state' (auto-shutdown?). Start it with:"
        Write-Color "$C_RED" "         az vm start -g $rg_name -n $azure_vm --subscription $AZURE_SUBSCRIPTION"
        Add-Failure "Azure VM is not running ($az_vm_state)"
        vms_up=false
    fi
    if [[ "$gcp_vm_state" != 'RUNNING' ]]; then
        Write-Bad "GCP VM $gcp_vm is '$gcp_vm_state'. Start it with:"
        Write-Color "$C_RED" "         gcloud compute instances start $gcp_vm --zone $gcp_zone --project $GCP_PROJECT"
        Add-Failure "GCP VM is not running ($gcp_vm_state)"
        vms_up=false
    fi
    if [[ "$vms_up" != true ]]; then
        Write-Color "$C_YELLOW" '  skipping the VM-to-VM pings until both VMs are running.'
    fi
fi

if [[ "$SKIP_DATA_PLANE" != true && "$vms_up" == true ]]; then
    # Each remote command exits with the PING result, not the trailing probe:
    # the shell's exit code is its last command, and a traceroute or MTU probe
    # that "succeeds" would otherwise mask a 100% packet-loss ping.
    printf '\n'
    Write-Color "$C_YELLOW" "  Azure ($az_private) -> GCP ($gcp_private)"
    set +e
    ssh_out=$(ssh "${ssh_opts[@]}" "azureuser@$az_public" "ping -c 4 -W 3 $gcp_private; rc=\$?; echo '--- MTU probe (1400) ---'; ping -M do -s 1372 -c 2 -W 3 $gcp_private || rc=1; exit \$rc" 2>&1)
    ssh_exit=$?
    set -e
    printf '%s\n' "$ssh_out"
    if ((ssh_exit != 0)); then
        Add-Failure 'Azure -> GCP ping failed'
    fi

    printf '\n'
    Write-Color "$C_YELLOW" "  GCP ($gcp_private) -> Azure ($az_private)"
    set +e
    ssh_out=$(ssh "${ssh_opts[@]}" "$gcp_user@$gcp_public" "ping -c 4 -W 3 $az_private; rc=\$?; echo '--- traceroute ---'; traceroute -n -w 2 -m 8 $az_private; exit \$rc" 2>&1)
    ssh_exit=$?
    set -e
    printf '%s\n' "$ssh_out"
    if ((ssh_exit != 0)); then
        Add-Failure 'GCP -> Azure ping failed'
    fi
fi

##############################################################################
probe_enabled=$(No-Cr "$(jq -r '.resource_names.value.probe_enabled // false' <<<"$tf_json")")
if [[ "$probe_enabled" == 'true' ]]; then
    Write-Step 'Latency probe'

    probe_group=$(Tf-Value '.resource_names.value.probe_container_group')

    cg_state=$(az container show --name "$probe_group" \
        --resource-group "$rg_name" --subscription "$AZURE_SUBSCRIPTION" \
        --query "containers[0].instanceView.currentState.state" -o tsv 2>/dev/null || true)
    cg_state=$(No-Cr "$cg_state")

    if [[ "$cg_state" == 'Running' ]]; then
        Write-Ok "hub prober $probe_group is running."
    else
        Write-Bad "hub prober $probe_group is '$cg_state', not Running."
        Add-Failure 'latency probe container group is not running'
    fi

    probe_url=$(Tf-Value '.probe_dashboard_url.value')
    probe_url=${probe_url%"${probe_url##*[!/]}"}
    set +e
    probe_summary=$(curl -fsS --max-time 20 "$probe_url/api/summary?window=15m" 2>&1)
    curl_exit=$?
    set -e
    if ((curl_exit == 0)) && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$probe_summary"; then
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            Write-Ok "$(No-Cr "$line")"
        done < <(jq -r 'to_entries[] | "\(.key) reporting (\(.value.samples) samples in 15m)."' <<<"$probe_summary")

        reporting=$(No-Cr "$(jq -r 'keys | length' <<<"$probe_summary")")
        if ((reporting < 2)); then
            Write-Warn "only $reporting vantage point(s) reporting; expected 2."
        fi
    else
        Write-Warn "collector unreachable at $probe_url : $(No-Cr "$(sed -n '1p' <<<"$probe_summary")")"
        if [[ -n "$az_vm_state" && "$az_vm_state" != 'VM running' ]]; then
            Write-Color "$C_YELLOW" '         The collector runs on the Azure VM, which is not running - start it first.'
        fi
    fi
fi

##############################################################################
Write-Step 'Summary'
if ((${#FAILED[@]} == 0)); then
    Write-Color "$C_GREEN" '  All checks passed - the private cross-cloud path is up.'
    exit 0
fi

Write-Color "$C_RED" "  ${#FAILED[@]} check(s) failed:"
for failure in "${FAILED[@]}"; do
    Write-Color "$C_RED" "    - $failure"
done
exit 1
