#!/usr/bin/env bash
set -euo pipefail

##############################################################################
# Dumps every routing table on both ends of the interconnect.
#
# A read-only diagnostic. Where 02-verify answers "is the path up?" with a
# pass/fail, this answers "what does each device actually believe?" and prints
# it, including the two views 02-verify never shows: what Azure ADVERTISES to
# GCP, and the BGP session state behind it.
#
# Sections:
#   Azure  1. ExpressRoute gateway learned routes (what Azure received)
#          2. BGP peer status (the sessions carrying them)
#          3. Advertised routes per peer (what Azure sent)
#          4. Effective routes on the VM NIC (what the data plane uses)
#          5. ExpressRoute circuit route table (what the Microsoft edges hold)
#   GCP    6. Partner Cross-Cloud Interconnect transport
#          7. VPC peering to the transport and its custom-route settings
#          8. Routes imported/exported over that peering
#          9. VPC routing table (what the subnet uses)
#   Guest 10. Kernel routing table on both VMs (--include-guest)
#
# Every section is independent. One failing section prints a warning and the
# rest still run, because a half-broken path is exactly when you need this.
##############################################################################

GCP_PROJECT=''
AZURE_SUBSCRIPTION=''
INCLUDE_GUEST=false
OUT_FILE=''
JSON_OUTPUT=false

FAILED=()

##############################################################################
# Output helpers
##############################################################################

if [[ -t 2 ]]; then
    C_CYAN=$'\033[36m'
    C_WHITE=$'\033[97m'
    C_YELLOW=$'\033[33m'
    C_DARKGRAY=$'\033[90m'
    C_RED=$'\033[31m'
    C_RESET=$'\033[0m'
else
    C_CYAN=''
    C_WHITE=''
    C_YELLOW=''
    C_DARKGRAY=''
    C_RED=''
    C_RESET=''
fi

Write-Section() {
    if [[ "$JSON_OUTPUT" == true ]]; then return; fi
    printf '\n%s=== %s ===%s\n' "$C_CYAN" "$1" "$C_RESET" >&2
}

Write-Bad()  {
    printf '%s  [FAIL] %s%s\n' "$C_RED" "$1" "$C_RESET" >&2
}
Add-Failure() { FAILED+=("$1"); }

Write-Note() {
    if [[ "$JSON_OUTPUT" == true ]]; then return; fi

    local text=$1
    local color=${2-DarkGray}
    local prefix=$C_DARKGRAY

    if [[ "$color" == 'Yellow' ]]; then
        prefix=$C_YELLOW
    fi

    printf '%s  %s%s\n' "$prefix" "$text" "$C_RESET" >&2
}

Write-Sub() {
    if [[ "$JSON_OUTPUT" == true ]]; then return; fi
    printf '%s  %s%s\n' "$C_YELLOW" "$1" "$C_RESET" >&2
}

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
Usage: scripts/04-routes.sh [options]

Dumps every routing table on both ends of the interconnect.
Run after `terraform apply`.

Options:
  --gcp-project ID
      GCP project to query. Defaults to the Terraform gcp_project_id output.
  --azure-subscription ID
      Azure subscription to query. Defaults to the Terraform
      azure_subscription_id output.
  --include-guest
      Also SSH to both VMs and print their kernel routing tables.
  --out-file PATH
      Also write the full transcript to a file.
  --json
      Emit one JSON object with every section instead of formatted tables.
  -h, --help
      Show this help.

Examples:
  scripts/04-routes.sh
  scripts/04-routes.sh --include-guest --out-file routes.txt
  scripts/04-routes.sh --json | jq .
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
            --include-guest|-IncludeGuest)
                INCLUDE_GUEST=true; shift ;;
            --out-file|-OutFile)
                OUT_FILE=${2-}; shift 2 ;;
            --out-file=*)
                OUT_FILE=${1#*=}; shift ;;
            --json|-Json)
                JSON_OUTPUT=true; shift ;;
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
        Write-Bad "$name not found  ->  $hint"
        Add-Failure "$name not found  ->  $hint"
    fi
}

# Runs a CLI command and captures stdout into the named variable. stderr is
# discarded, as in the ps1 (2>$null); the exit code is returned.
Run-Command() {
    local __outvar=$1
    shift

    local output exit_code

    set +e
    output=$("$@" 2>/dev/null)
    exit_code=$?
    set -e

    # The Azure CLI and gcloud emit CRLF on Windows. Normalise every captured
    # stream so no caller has to think about it.
    output=${output//$'\r'/}

    printf -v "$__outvar" '%s' "$output"
    return "$exit_code"
}

Is-Json() {
    [[ -n "$1" ]] && jq -e . >/dev/null 2>&1 <<<"$1"
}

Column-Table() {
    if command -v column >/dev/null 2>&1; then
        column -t -s $'\t'
    else
        cat
    fi
}

Lines-To-Json() {
    local text=$1

    jq -Rn --arg text "$text" '$text | if . == "" then [] else split("\n") end'
}

# Renders a JSON array as an aligned table of the named properties, like
# Select-Object | Format-Table. Prints (empty) for null or [].
Show-Table() {
    local rows=$1
    shift
    if [[ "$JSON_OUTPUT" == true ]]; then return; fi

    if ! jq -e '(. // []) | (if type == "array" then length > 0 else true end)' >/dev/null 2>&1 <<<"$rows"; then
        Write-Note '(empty)' 'Yellow'
        return
    fi

    local props_json
    props_json=$(printf '%s\n' "$@" | jq -R . | jq -s -c .)

    {
        printf '\n'
        jq -r --argjson props "$props_json" '
            def cell:
                if . == null then ""
                elif type == "array" then map(tostring) | join(" ")
                else tostring end;
            ($props, ($props | map("-" * length))),
            ((if type == "array" then .[] else . end) as $r | $props | map(. as $p | $r[$p] | cell))
            | @tsv
        ' <<<"$rows" | tr -d '\r' | Column-Table
        printf '\n'
    } >&2
}

parse_args "$@"

# Mirrors the ps1 transcript. Unlike Start-Transcript, tee adds no banner, so
# there is nothing to strip afterwards.
if [[ -n "$OUT_FILE" ]]; then
    if [[ "$JSON_OUTPUT" == true ]]; then
        exec > >(tee "$OUT_FILE") 2> >(tee -a "$OUT_FILE" >&2)
    else
        exec > >(tee "$OUT_FILE") 2>&1
    fi
fi

Require-Tool 'jq' 'install jq 1.6 or newer'
Require-Tool 'terraform' 'install Terraform 1.5 or newer'
Assert-Clean 'Tooling'

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
TF_DIR="$REPO_ROOT/terraform"

tf_json=$(terraform -chdir="$TF_DIR" output -json)
tf_json=${tf_json//$'\r'/}

if ! jq -e 'has("resource_names") and (.resource_names.value != null)' >/dev/null <<<"$tf_json"; then
    printf "%sTerraform output 'resource_names' is missing. Run 'terraform apply' with the current configuration first.%s\n" "$C_RED" "$C_RESET" >&2
    exit 1
fi

Tf-Value() {
    local v
    v=$(jq -r "$1 // empty" <<<"$tf_json")
    printf '%s' "${v//$'\r'/}"
}

if [[ -z "$GCP_PROJECT" ]]; then
    GCP_PROJECT=$(Tf-Value '.gcp_project_id.value')
fi
gcp_region=$(Tf-Value '.gcp_region.value')
if [[ -z "$AZURE_SUBSCRIPTION" ]]; then
    AZURE_SUBSCRIPTION=$(Tf-Value '.azure_subscription_id.value')
fi

rg_name=$(Tf-Value '.resource_names.value.resource_group')
gw_name=$(Tf-Value '.resource_names.value.er_gateway')
prefix=$(Tf-Value '.resource_names.value.prefix')
nic_name="nic-$prefix-vm"
gcp_vpc=$(Tf-Value '.resource_names.value.gcp_vpc')
gcp_peering=$(Tf-Value '.resource_names.value.gcp_peering')
gcp_transport=$(Tf-Value '.resource_names.value.gcp_transport')
circuit_id=$(Tf-Value '.express_route_circuit_id.value')

# Collected for --json. Each key is filled in by its section, or left null if
# that section could not be read.
learned_routes_json='null'
bgp_peers_json='null'
advertised_routes_json='{}'
nic_effective_json='null'
circuit_routes_json='null'
gcp_transport_json='null'
gcp_peering_json='null'
gcp_peering_routes_json='{}'
gcp_vpc_routes_json='null'
guest_routes_json='null'

learned_raw=''
peers_raw=''
adv_raw=''
eff_raw=''
transport_raw=''
peering_raw=''
pr_raw=''
vr_raw=''

if [[ "$JSON_OUTPUT" != true ]]; then
    printf '\n%sRouting dump  %s%s\n' "$C_WHITE" "$(date '+%Y-%m-%d %H:%M:%S')" "$C_RESET" >&2
    printf '  gateway : %s (%s)\n' "$gw_name" "$rg_name" >&2
    printf '  gcp     : project %s, VPC %s\n' "$GCP_PROJECT" "$gcp_vpc" >&2
fi

##############################################################################
Write-Section 'Azure 1/5  ExpressRoute gateway - LEARNED routes (inbound)'
##############################################################################
if Run-Command learned_raw az network vnet-gateway list-learned-routes \
    --name "$gw_name" --resource-group "$rg_name" \
    --subscription "$AZURE_SUBSCRIPTION" -o json && Is-Json "$learned_raw"; then
    learned_routes_json=$(jq -c '.value // null' <<<"$learned_raw")
    Show-Table "$learned_routes_json" network origin asPath sourcePeer nextHop weight
    Write-Note 'origin Network = local VNet prefix; origin EBgp = learned across the interconnect.'
else
    Write-Note "could not read learned routes: command failed (exit $?)" 'Yellow'
fi

##############################################################################
Write-Section 'Azure 2/5  BGP peer status'
##############################################################################
if Run-Command peers_raw az network vnet-gateway list-bgp-peer-status \
    --name "$gw_name" --resource-group "$rg_name" \
    --subscription "$AZURE_SUBSCRIPTION" -o json && Is-Json "$peers_raw"; then
    bgp_peers_json=$(jq -c '.value // null' <<<"$peers_raw")
    Show-Table "$bgp_peers_json" neighbor asn state connectedDuration routesReceived messagesSent messagesReceived
    Write-Note 'A short connectedDuration means the session recently re-established.'
else
    Write-Note "could not read BGP peer status: command failed (exit $?)" 'Yellow'
fi

##############################################################################
Write-Section 'Azure 3/5  ExpressRoute gateway - ADVERTISED routes (outbound)'
##############################################################################
# The direction 02-verify never checks. If GCP cannot reach the Azure spoke, the
# cause is almost always that the spoke prefix is missing here, which means
# gateway transit on the hub/spoke peering is not set up.
remote_peers=()
# tr -d '\r' is load-bearing on Windows: jq/az can emit CRLF, mapfile -t strips
# only the LF, and feeding the surviving CR back as --peer fails with
# "The IP address was not valid or not specified."
mapfile -t remote_peers < <(jq -r '.[]? | select(.state == "Connected" and (.neighbor // "") != "") | .neighbor' <<<"$bgp_peers_json" | tr -d '\r')

if ((${#remote_peers[@]} == 0)); then
    Write-Note 'no connected BGP peers, skipping.' 'Yellow'
fi

for peer in "${remote_peers[@]}"; do
    Write-Sub "peer $peer"

    if Run-Command adv_raw az network vnet-gateway list-advertised-routes \
        --name "$gw_name" --resource-group "$rg_name" \
        --subscription "$AZURE_SUBSCRIPTION" --peer "$peer" -o json && Is-Json "$adv_raw"; then
        adv_value=$(jq -c '.value // null' <<<"$adv_raw")
        advertised_routes_json=$(jq -c --arg peer "$peer" --argjson adv "$adv_value" '. + {($peer): $adv}' <<<"$advertised_routes_json")
        Show-Table "$adv_value" network origin asPath nextHop
    else
        Write-Note "could not read advertised routes for ${peer}: command failed (exit $?)" 'Yellow'
    fi
done

##############################################################################
Write-Section 'Azure 4/5  Effective routes on the VM NIC (data plane)'
##############################################################################
# Learned routes are the gateway's view. This is what the VM's traffic actually
# follows, after peering, NSGs and system routes are applied.
if Run-Command eff_raw az network nic show-effective-route-table \
    --name "$nic_name" --resource-group "$rg_name" \
    --subscription "$AZURE_SUBSCRIPTION" -o json && Is-Json "$eff_raw"; then
    nic_effective_json=$(jq -c '.value // null' <<<"$eff_raw")
    eff_rows=$(jq -c '[(. // [])[] | {
            source,
            state,
            addressPrefix: ((.addressPrefix // []) | map(tostring) | join(",")),
            nextHopType,
            nextHopIp: ((.nextHopIpAddress // []) | map(tostring) | join(","))
        }]' <<<"$nic_effective_json")
    Show-Table "$eff_rows" source state addressPrefix nextHopType nextHopIp
    Write-Note 'nextHopType VirtualNetworkGateway on the GCP prefix is the one that matters.'
else
    # Run-Command drops stderr, so re-run once to see why it failed.
    eff_err=$(az network nic show-effective-route-table \
        --name "$nic_name" --resource-group "$rg_name" \
        --subscription "$AZURE_SUBSCRIPTION" -o json 2>&1 >/dev/null || true)
    if [[ "$eff_err" == *NicMustBeAttachedToRunningVm* ]]; then
        Write-Note 'could not read effective routes: the Azure VM is not running (auto-shutdown?). Start it with az vm start, then re-run.' 'Yellow'
    else
        Write-Note "could not read effective routes for ${nic_name}: $(printf '%s' "${eff_err//$'\r'/}" | head -n 1)" 'Yellow'
    fi
fi

##############################################################################
Write-Section 'Azure 5/5  ExpressRoute circuit route table (Microsoft edges)'
##############################################################################
# The portal's circuit "Routes" blade. A MultiCloud circuit has no
# AzurePrivatePeering, so `az network express-route list-route-tables` fails
# with ExpressRouteBgpPeeringNotFound. The blade instead calls the
# circuit-level POST .../routeTable action (async, 202 + Location). Each call
# answers from ONE Microsoft edge picked by the platform - the request body is
# ignored - so sample a few times and merge the unique rows.
Get-Circuit-Routes() {
    local token uri resp status loc body samples='[]' i deadline
    [[ -n "$circuit_id" ]] || { echo 'Terraform output express_route_circuit_id is empty.'; return 1; }
    command -v curl >/dev/null 2>&1 || { echo 'curl is not installed.'; return 1; }
    token=$(az account get-access-token --subscription "$AZURE_SUBSCRIPTION" \
        --query accessToken -o tsv 2>/dev/null | tr -d '\r') || true
    [[ -n "$token" ]] || { echo 'could not get an ARM access token.'; return 1; }
    uri="https://management.azure.com${circuit_id}/routeTable?api-version=2026-05-01"
    for i in 1 2 3 4 5 6; do
        # -D - puts the response headers on stdout; the status code follows them.
        resp=$(curl -sS -o /dev/null -D - -w '\n%{http_code}' -X POST \
            -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
            -d '{}' "$uri") || { echo 'routeTable POST failed.'; return 1; }
        resp=${resp//$'\r'/}
        status=${resp##*$'\n'}
        if [[ "$status" != 202 ]]; then
            echo "routeTable returned HTTP $status"; return 1
        fi
        loc=$(awk 'tolower($1) == "location:" {print $2}' <<<"$resp")
        [[ -n "$loc" ]] || { echo 'routeTable returned no Location header.'; return 1; }
        deadline=$((SECONDS + 60))
        while :; do
            sleep 2
            body=$(curl -sS -w '\n%{http_code}' -H "Authorization: Bearer $token" "$loc") || body=$'\n000'
            status=${body##*$'\n'}
            body=${body%$'\n'*}
            [[ "$status" == 202 && $SECONDS -lt $deadline ]] || break
        done
        if [[ "$status" != 200 ]]; then
            echo "routeTable result returned HTTP $status"; return 1
        fi
        samples=$(jq -c --argjson s "$samples" '$s + [.value[]? | {network, nextHop}]' <<<"$body")
    done
    jq -c 'unique_by([.network, .nextHop]) | sort_by(.network, .nextHop)' <<<"$samples"
}

if circuit_out=$(Get-Circuit-Routes); then
    circuit_routes_json=$circuit_out
    Show-Table "$circuit_routes_json" network nextHop
    Write-Note 'Merged from 6 samples, one Microsoft edge each. GCP prefixes point across the interconnect links,'
    Write-Note 'Azure prefixes at the ER gateway instances in GatewaySubnet. A link missing from one run can just be sampling.'
else
    Write-Note "could not read the circuit route table: $circuit_out" 'Yellow'
fi

##############################################################################
Write-Section 'GCP 1/4  Partner Cross-Cloud Interconnect transport'
##############################################################################
if Run-Command transport_raw gcloud network-connectivity transports describe "$gcp_transport" \
    --region "$gcp_region" --project "$GCP_PROJECT" --format=json && Is-Json "$transport_raw"; then
    gcp_transport_json=$(jq -c . <<<"$transport_raw")
    t_row=$(jq -c '{
            name: ((.name // "") | split("/") | last),
            state,
            bandwidth,
            remoteProfile: ((.remoteProfile // "") | split("/") | last),
            advertised: ((.advertisedRoutes // []) | map(tostring) | join(", ")),
            peeringNetwork
        }' <<<"$gcp_transport_json")
    Show-Table "[$t_row]" name state bandwidth remoteProfile advertised peeringNetwork
    Write-Note 'advertisedRoutes is what GCP sends to Azure, on top of anything exported over the peering.'
else
    Write-Note "transport $gcp_transport not found." 'Yellow'
fi

##############################################################################
Write-Section 'GCP 2/4  VPC peering to the transport'
##############################################################################
if Run-Command peering_raw gcloud compute networks peerings list --network "$gcp_vpc" \
    --project "$GCP_PROJECT" --format=json && Is-Json "$peering_raw"; then
    gcp_peering_json=$(jq -c '[(if type == "array" then .[] else . end) | .peerings[]?] | if length == 0 then null else . end' <<<"$peering_raw")
    Show-Table "$gcp_peering_json" name state stateDetails importCustomRoutes exportCustomRoutes stackType
    Write-Note 'importCustomRoutes must be true, or the Azure prefixes never reach the VPC.'
else
    Write-Note "could not read the VPC peering: command failed (exit $?)" 'Yellow'
fi

##############################################################################
Write-Section 'GCP 3/4  Routes over the peering (INCOMING = from Azure, OUTGOING = to Azure)'
##############################################################################
for dir in INCOMING OUTGOING; do
    if Run-Command pr_raw gcloud compute networks peerings list-routes "$gcp_peering" \
        --network "$gcp_vpc" --region "$gcp_region" --direction "$dir" \
        --project "$GCP_PROJECT" --format=json; then
        if Is-Json "$pr_raw"; then
            pr_rows=$(jq -c . <<<"$pr_raw")
        else
            pr_rows='null'
        fi
        gcp_peering_routes_json=$(jq -c --arg dir "$dir" --argjson rows "$pr_rows" '. + {($dir): $rows}' <<<"$gcp_peering_routes_json")
        Write-Sub "$dir"
        Show-Table "$pr_rows" destRange type nextHopRegion priority imported
    else
        Write-Note "could not read $dir peering routes: command failed (exit $?)" 'Yellow'
    fi
done
Write-Note 'imported=false on an INCOMING row means GCP received it but did not install it.'

##############################################################################
Write-Section 'GCP 4/4  VPC routing table'
##############################################################################
if Run-Command vr_raw gcloud compute routes list --filter="network~/$gcp_vpc\$" \
    --project "$GCP_PROJECT" --format=json && Is-Json "$vr_raw"; then
    gcp_vpc_routes_json=$(jq -c . <<<"$vr_raw")
    vr_rows=$(jq -c '[(. // [])[] | {
            name,
            destRange,
            priority,
            nextHop: (([.nextHopGateway, .nextHopPeering, .nextHopNetwork, .nextHopIp]
                       | map(select(. != null and . != "")) | .[0] // "") | tostring | sub("^.*/"; ""))
        }]' <<<"$gcp_vpc_routes_json")
    Show-Table "$vr_rows" name destRange priority nextHop
    Write-Note 'Lists static and subnet routes only. Peering-imported dynamic routes appear in section 3.'
else
    Write-Note "could not read VPC routes: command failed (exit $?)" 'Yellow'
fi

##############################################################################
if [[ "$INCLUDE_GUEST" == true ]]; then
    Write-Section 'Guest  kernel routing tables'
    ##############################################################################

    guest_routes_json='{}'
    key_path=$(Tf-Value '.ssh_private_key_path.value')
    azure_public=$(Tf-Value '.azure_vm_public_ip.value')
    gcp_public=$(Tf-Value '.gcp_vm_public_ip.value')
    gcp_user=$(Tf-Value '.vm_admin_usernames.value.gcp')

    if [[ -n "$key_path" && -f "$key_path" ]]; then
        chmod 600 "$key_path" 2>/dev/null || true
    fi

    ssh_opts=(-i "$key_path" -o StrictHostKeyChecking=no
              -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15)

    for target in "azure azureuser $azure_public" "gcp $gcp_user $gcp_public"; do
        read -r guest_name guest_user guest_host <<<"$target"
        if [[ -z "${guest_host:-}" ]]; then
            continue
        fi

        Write-Sub "$guest_name VM ($guest_host)"

        set +e
        guest_out=$(ssh "${ssh_opts[@]}" "$guest_user@$guest_host" 'ip route show; echo "--- mtu ---"; ip link show | grep -E "^[0-9]+: (eth|ens)"' 2>&1)
        set -e
        guest_out=${guest_out//$'\r'/}

        guest_lines_json=$(Lines-To-Json "$guest_out")
        guest_routes_json=$(jq -c --arg name "$guest_name" --argjson lines "$guest_lines_json" '. + {($name): $lines}' <<<"$guest_routes_json")

        if [[ "$JSON_OUTPUT" != true ]]; then
            while IFS= read -r line; do
                printf '    %s\n' "$line" >&2
            done <<<"$guest_out"
        fi
    done
fi

if [[ "$JSON_OUTPUT" == true ]]; then
    jq -n \
        --argjson learnedRoutes "$learned_routes_json" \
        --argjson bgpPeers "$bgp_peers_json" \
        --argjson advertisedRoutes "$advertised_routes_json" \
        --argjson nicEffective "$nic_effective_json" \
        --argjson circuitRoutes "$circuit_routes_json" \
        --argjson gcpTransport "$gcp_transport_json" \
        --argjson gcpPeering "$gcp_peering_json" \
        --argjson gcpPeeringRoutes "$gcp_peering_routes_json" \
        --argjson gcpVpcRoutes "$gcp_vpc_routes_json" \
        --argjson guestRoutes "$guest_routes_json" \
        '{
            learnedRoutes: $learnedRoutes,
            bgpPeers: $bgpPeers,
            advertisedRoutes: $advertisedRoutes,
            nicEffective: $nicEffective,
            circuitRoutes: $circuitRoutes,
            gcpTransport: $gcpTransport,
            gcpPeering: $gcpPeering,
            gcpPeeringRoutes: $gcpPeeringRoutes,
            gcpVpcRoutes: $gcpVpcRoutes,
            guestRoutes: $guestRoutes
        }'
fi
