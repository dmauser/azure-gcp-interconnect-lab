#!/usr/bin/env bash
set -euo pipefail

##############################################################################
# Tears down the lab and confirms the expensive resources are actually gone.
#
# The ExpressRoute virtual network gateway dominates this lab's Azure cost, so
# this script verifies its deletion rather than trusting a clean
# `terraform destroy` exit code.
#
# The Multicloud Interconnect circuit and the GCP transport are only managed by
# this repo when interconnect_mode = "create". In that mode Terraform destroys
# both, and this script verifies the billable GCP transport is really gone.
# With the default "existing" mode both are left intact.
##############################################################################

GCP_PROJECT=''
AZURE_SUBSCRIPTION=''
FORCE=false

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

Write-Color() {
    local color=$1
    shift
    printf '%s%s%s\n' "$color" "$*" "$C_RESET"
}

Read-Host() {
    local prompt=$1
    local value=''
    read -r -p "$prompt: " value || true
    printf '%s' "${value//$'\r'/}"
}

usage() {
    cat <<'EOF'
Usage: scripts/99-destroy.sh [options]

Tears down the lab and confirms the expensive resources are actually gone.

Options:
  --gcp-project ID
      GCP project to verify. Defaults to the Terraform gcp_project_id output.
  --azure-subscription ID
      Azure subscription to verify. Defaults to the Terraform
      azure_subscription_id output.
  --force
      Skip the DESTROY confirmation prompt.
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
            --force|-Force)
                FORCE=true; shift ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                printf 'Unknown option: %s\n\n' "$1" >&2
                usage >&2
                exit 2 ;;
        esac
    done
}

parse_args "$@"

if ! command -v jq >/dev/null 2>&1; then
    Write-Color "$C_RED" 'jq not found  ->  install jq 1.6 or newer'
    exit 1
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
TF_DIR="$REPO_ROOT/terraform"

# Read everything needed for the post-destroy checks BEFORE destroying,
# because `terraform output` returns nothing once the state is empty.
tf_json=$(terraform -chdir="$TF_DIR" output -json 2>/dev/null || true)
tf_json=${tf_json//$'\r'/}

Tf-Value() {
    local v
    v=$(jq -r "$1 // empty" <<<"$tf_json" 2>/dev/null || true)
    printf '%s' "${v//$'\r'/}"
}

if [[ -n "$tf_json" ]] && jq -e '.resource_names.value != null' >/dev/null 2>&1 <<<"$tf_json"; then
    rg=$(Tf-Value '.resource_names.value.resource_group')
    prefix=$(Tf-Value '.resource_names.value.prefix')
    gcp_vpc=$(Tf-Value '.resource_names.value.gcp_vpc')
    transport_name=$(Tf-Value '.resource_names.value.gcp_transport')
    probe_group=$(Tf-Value '.resource_names.value.probe_container_group')
    interconnect_mode=$(Tf-Value '.interconnect_mode.value')
    gcp_region=$(Tf-Value '.gcp_region.value')
    if [[ -z "$GCP_PROJECT" ]]; then GCP_PROJECT=$(Tf-Value '.gcp_project_id.value'); fi
    if [[ -z "$AZURE_SUBSCRIPTION" ]]; then AZURE_SUBSCRIPTION=$(Tf-Value '.azure_subscription_id.value'); fi
else
    Write-Color "$C_YELLOW" 'No Terraform outputs found - falling back to prefix-based names.'
    prefix=$(Read-Host 'Resource name prefix (e.g. mcilab)')
    rg=$(Read-Host "Azure resource group (default rg-$prefix-gcp)")
    rg=${rg:-rg-$prefix-gcp}
    gcp_vpc="vpc-$prefix"
    transport_name="tr-$prefix-azure"
    probe_group="ci-$prefix-probe"
    interconnect_mode=$(Read-Host 'interconnect_mode used (existing/create)')
    gcp_region='us-east4'
    if [[ -z "$GCP_PROJECT" ]]; then GCP_PROJECT=$(Read-Host 'GCP project id'); fi
    if [[ -z "$AZURE_SUBSCRIPTION" ]]; then AZURE_SUBSCRIPTION=$(Read-Host 'Azure subscription id'); fi
fi
: "$prefix"

if [[ "$FORCE" != true ]]; then
    printf '\n'
    Write-Color "$C_YELLOW" 'This destroys the lab VNets, VPC, ExpressRoute gateway and both VMs.'
    if [[ "$interconnect_mode" == 'create' ]]; then
        Write-Color "$C_YELLOW" "interconnect_mode = 'create': the Multicloud circuit AND the GCP"
        Write-Color "$C_YELLOW" 'transport were built by Terraform and WILL ALSO BE DESTROYED.'
    else
        Write-Color "$C_YELLOW" 'Your existing interconnect circuit and GCP transport are NOT touched.'
    fi
    answer=$(Read-Host 'Type DESTROY to continue')
    if [[ "$answer" != 'DESTROY' ]]; then
        echo 'Aborted.'
        exit 1
    fi
fi

printf '\n'
Write-Color "$C_CYAN" '=== terraform destroy ==='
set +e
terraform -chdir="$TF_DIR" destroy -auto-approve
tf_exit=$?
set -e

printf '\n'
Write-Color "$C_CYAN" '=== Verifying the Azure billable resources are gone ==='
rg_exists=$(az group exists --name "$rg" --subscription "$AZURE_SUBSCRIPTION" -o tsv 2>/dev/null || true)
rg_exists=${rg_exists//$'\r'/}

# Returns a JSON array from an az list command, or [] when it fails.
Az-List() {
    local out
    out=$("$@" -o json 2>/dev/null || true)
    out=${out//$'\r'/}
    if [[ -n "$out" ]] && jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out"; then
        printf '%s' "$out"
    else
        printf '[]'
    fi
}

if [[ "$rg_exists" == 'true' ]]; then
    gws=$(Az-List az network vnet-gateway list --resource-group "$rg" --subscription "$AZURE_SUBSCRIPTION")
    gw_count=$(jq 'length' <<<"$gws")
    if ((gw_count > 0)); then
        Write-Color "$C_RED" "  [FAIL] $gw_count virtual network gateway(s) still exist in $rg - YOU ARE STILL BEING BILLED."
        while IFS= read -r line; do
            Write-Color "$C_RED" "         - $line"
        done < <(jq -r '.[] | "\(.name) (\(.sku.name // ""))"' <<<"$gws" | tr -d '\r')
        exit 1
    fi
    Write-Color "$C_GREEN" "  [ok] no virtual network gateways remain in $rg."

    if [[ -n "$probe_group" ]]; then
        cgs=$(Az-List az container list --resource-group "$rg" --subscription "$AZURE_SUBSCRIPTION")
        cg_count=$(jq 'length' <<<"$cgs")
        if ((cg_count > 0)); then
            Write-Color "$C_RED" "  [FAIL] $cg_count container group(s) still exist in $rg - STILL BILLING."
            exit 1
        fi
        Write-Color "$C_GREEN" "  [ok] no container groups remain in $rg."
    fi

    if [[ "$interconnect_mode" == 'create' ]]; then
        circuits=$(Az-List az network express-route list --resource-group "$rg" --subscription "$AZURE_SUBSCRIPTION")
        circuit_count=$(jq 'length' <<<"$circuits")
        if ((circuit_count > 0)); then
            Write-Color "$C_RED" "  [FAIL] $circuit_count ExpressRoute circuit(s) still exist in $rg."
            while IFS= read -r line; do
                Write-Color "$C_RED" "         - $line"
            done < <(jq -r '.[].name' <<<"$circuits" | tr -d '\r')
            Write-Color "$C_YELLOW" '         Terraform waits and retries if the circuit delete races the'
            Write-Color "$C_YELLOW" '         GCP transport delete ("operation already in progress"). If it still'
            Write-Color "$C_YELLOW" '         lost, wait for the circuit to read DeProvisioned, then run:'
            Write-Color "$C_YELLOW" '           terraform -chdir=terraform destroy'
            exit 1
        fi
        Write-Color "$C_GREEN" '  [ok] no Multicloud circuit remains.'
    fi
    Write-Color "$C_YELLOW" "  [note] resource group $rg still exists."
else
    Write-Color "$C_GREEN" "  [ok] resource group $rg no longer exists."
fi

printf '\n'
Write-Color "$C_CYAN" '=== Verifying the GCP side is gone ==='
vpc=$(gcloud compute networks describe "$gcp_vpc" --project "$GCP_PROJECT" --format='value(name)' 2>/dev/null || true)
vpc=${vpc//$'\r'/}
if [[ -n "$vpc" ]]; then
    Write-Color "$C_RED" "  [FAIL] VPC $gcp_vpc still exists."
    exit 1
fi
Write-Color "$C_GREEN" "  [ok] VPC $gcp_vpc no longer exists."

if [[ "$interconnect_mode" == 'create' ]]; then
    t=$(gcloud network-connectivity transports describe "$transport_name" --region "$gcp_region" \
        --project "$GCP_PROJECT" --format='value(state)' 2>/dev/null || true)
    t=${t//$'\r'/}
    if [[ -n "$t" ]]; then
        Write-Color "$C_RED" "  [FAIL] transport $transport_name still present (state: $t) - YOU ARE STILL BEING BILLED."
        exit 1
    fi
    Write-Color "$C_GREEN" "  [ok] transport $transport_name no longer exists."
    printf '\n'
    Write-Color "$C_CYAN" 'Teardown complete. The Terraform-built circuit and GCP transport were destroyed.'
    printf '\n'
else
    printf '\n'
    Write-Color "$C_CYAN" 'Teardown complete. Your existing circuit and GCP transport are untouched.'
    printf '\n'
fi
exit "$tf_exit"
