#!/usr/bin/env bash
set -euo pipefail

##############################################################################
# One-stop prerequisite check, cloud sign-in and configuration for the
# Azure <-> GCP Multicloud Interconnect lab.
#
# Run this first. Nothing else in the repo works until it succeeds.
#
# It refuses to continue unless every prerequisite is genuinely satisfied:
#
#   1. Tooling        - terraform, az, gcloud present and new enough
#   2. Azure identity - signed in, and a subscription actively selected
#   3. GCP identity   - gcloud + Application Default Credentials, a project
#                       with billing, and the required APIs enabled
#   4. Interconnect   - an existing MultiCloud circuit on the Azure side and
#                       its Partner Cross-Cloud Interconnect transport on GCP,
#                       or opt-in to have Terraform create the pair
#   5. Capacity       - the chosen VM region can actually run the VM size
#
# It then writes terraform/terraform.tfvars with YOUR identifiers. Nothing in
# this repo ships with anyone else's subscription or project baked in.
##############################################################################

SUBSCRIPTION_ID=''
GCP_PROJECT=''
GCP_REGION='us-east4'
GCP_ZONE='us-east4-a'
PREFIX='mcilab'
CIRCUIT_NAME=''
CIRCUIT_RG=''
TRANSPORT_NAME=''
VM_LOCATION='eastus2'
VM_SIZE='Standard_B1s'

# Where the interconnect itself comes from.
#   existing - bring your own circuit + GCP transport (default)
#   create   - Terraform builds the pair (provisions a BILLED GCP transport)
# Left empty to prompt based on what discovery actually finds.
INTERCONNECT_MODE=''

# Interconnect peering location used only when creating a new pair.
PEERING_LOCATION_CHOICE='useast'

# Build the landing zones but leave the two clouds unjoined, so the link
# itself can be created live in front of an audience.
DEMO_MODE=false

# Fail instead of prompting. For CI.
NON_INTERACTIVE=false

FORCE=false

FAILED=()

##############################################################################
# Output helpers
##############################################################################

if [[ -t 2 ]]; then
    C_CYAN=$'\033[36m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_DARKGRAY=$'\033[90m'
    C_RED=$'\033[31m'
    C_RESET=$'\033[0m'
else
    C_CYAN=''
    C_GREEN=''
    C_YELLOW=''
    C_DARKGRAY=''
    C_RED=''
    C_RESET=''
fi

Write-Step() { printf '\n%s=== %s ===%s\n' "$C_CYAN" "$1" "$C_RESET" >&2; }
Write-Ok()   { printf '%s  [ok]   %s%s\n' "$C_GREEN" "$1" "$C_RESET" >&2; }
Write-Warn() { printf '%s  [warn] %s%s\n' "$C_YELLOW" "$1" "$C_RESET" >&2; }
Write-Info() { printf '%s         %s%s\n' "$C_DARKGRAY" "$1" "$C_RESET" >&2; }
Write-Bad()  {
    printf '%s  [FAIL] %s%s\n' "$C_RED" "$1" "$C_RESET" >&2
    FAILED+=("$1")
}

# Equivalent of a PowerShell `throw`: print in red and stop.
Die() {
    printf '%s%s%s\n' "$C_RED" "$1" "$C_RESET" >&2
    exit 1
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

# gcloud and az on Windows emit CRLF; strip CRs and surrounding whitespace.
Trim() {
    local s=${1//$'\r'/}
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

Read-Default() {
    local prompt=$1
    local default=${2-}
    local answer=''

    if [[ "$NON_INTERACTIVE" == true ]]; then
        printf '%s' "$default"
        return
    fi

    printf '%s [%s] ' "$prompt" "$default" >&2
    IFS= read -r answer
    answer=$(Trim "$answer")
    if [[ -z "$answer" ]]; then
        printf '%s' "$default"
    else
        printf '%s' "$answer"
    fi
}

Is-Yes() {
    [[ "$1" =~ ^([yY]|[yY][eE][sS])$ ]]
}

# Numbered menu. Returns the selected object.
Select-Item() {
    local items_json=$1
    local label_filter=$2
    local what=$3
    local count
    count=$(jq 'length' <<<"$items_json")

    if ((count == 0)); then
        printf 'null'
        return
    fi
    if ((count == 1)); then
        jq -c '.[0]' <<<"$items_json"
        return
    fi
    if [[ "$NON_INTERACTIVE" == true ]]; then
        Die "Multiple $what found and --non-interactive was supplied. Pass the value explicitly."
    fi

    printf '\n%s  Multiple %s found:%s\n' "$C_YELLOW" "$what" "$C_RESET" >&2
    local i label sel
    for ((i = 0; i < count; i++)); do
        label=$(jq -r ".[$i] | $label_filter" <<<"$items_json")
        printf '    [%d] %s\n' "$((i + 1))" "$(Trim "$label")" >&2
    done
    while true; do
        printf '  Select 1-%d ' "$count" >&2
        IFS= read -r sel
        sel=$(Trim "$sel")
        if [[ "$sel" =~ ^[0-9]+$ ]] && ((sel >= 1 && sel <= count)); then
            jq -c ".[$((sel - 1))]" <<<"$items_json"
            return
        fi
    done
}

usage() {
    cat <<'EOF'
Usage: scripts/00-configure.sh [options]

One-stop prerequisite check, cloud sign-in, interconnect discovery/selection,
capacity validation, and terraform/terraform.tfvars generation for the
Azure <-> GCP Multicloud Interconnect lab.

Options:
  --subscription-id ID
      Azure subscription to use. If omitted interactively, you choose from
      enabled subscriptions; in --non-interactive mode the current subscription
      is used.
  --gcp-project ID
      GCP project to deploy into. Defaults to the gcloud configured project.
  --gcp-region REGION
      GCP region for the lab subnet and the transport. Default: us-east4.
  --gcp-zone ZONE
      GCP zone for the VM. Default: us-east4-a.
  --prefix PREFIX
      Resource name prefix. Must be 3-12 lowercase letters/digits, starting
      with a letter. Default: mcilab.
  --circuit-name NAME
      Existing Azure ExpressRoute / Multicloud Interconnect circuit name.
      Use with --circuit-rg.
  --circuit-rg RESOURCE_GROUP
      Resource group containing --circuit-name.
  --transport-name NAME
      Existing GCP Partner Cross-Cloud Interconnect transport to use in
      existing mode.
  --vm-location REGION
      Azure region for the spoke VNet and Linux VM. Default: eastus2.
  --vm-size SIZE
      Azure Linux VM size to validate. Default: Standard_B1s.
  --interconnect-mode existing|create
      Where the interconnect comes from. existing attaches to a circuit and
      GCP transport you already own. create lets Terraform build the pair
      (provisions a BILLED GCP transport).
  --peering-location LOCATION
      Interconnect peering location used only with --interconnect-mode create.
      Default: useast.
  --demo-mode
      Build landing zones but leave the two clouds unjoined.
  --non-interactive
      Never prompt. Fail when an answer cannot be derived safely.
  --force
      Skip overwrite/project confirmation prompts. In --non-interactive create
      mode, also serves as the explicit billing confirmation.
  -h, --help
      Show this help.

Examples:
  scripts/00-configure.sh
  scripts/00-configure.sh --subscription-id 00000000-0000-0000-0000-000000000000 \
      --gcp-project my-project --prefix mcilab --non-interactive
  # interconnect_mode = "create" provisions a GCP transport that GCP bills,
  # so non-interactive runs need --force as the billing confirmation.
  scripts/00-configure.sh --interconnect-mode create --non-interactive --force
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
            --subscription-id|-SubscriptionId)
                SUBSCRIPTION_ID=${2-}; shift 2 ;;
            --subscription-id=*)
                SUBSCRIPTION_ID=${1#*=}; shift ;;
            --gcp-project|-GcpProject)
                GCP_PROJECT=${2-}; shift 2 ;;
            --gcp-project=*)
                GCP_PROJECT=${1#*=}; shift ;;
            --gcp-region|-GcpRegion)
                GCP_REGION=${2-}; shift 2 ;;
            --gcp-region=*)
                GCP_REGION=${1#*=}; shift ;;
            --gcp-zone|-GcpZone)
                GCP_ZONE=${2-}; shift 2 ;;
            --gcp-zone=*)
                GCP_ZONE=${1#*=}; shift ;;
            --prefix|-Prefix)
                PREFIX=${2-}; shift 2 ;;
            --prefix=*)
                PREFIX=${1#*=}; shift ;;
            --circuit-name|-CircuitName)
                CIRCUIT_NAME=${2-}; shift 2 ;;
            --circuit-name=*)
                CIRCUIT_NAME=${1#*=}; shift ;;
            --circuit-rg|-CircuitRg)
                CIRCUIT_RG=${2-}; shift 2 ;;
            --circuit-rg=*)
                CIRCUIT_RG=${1#*=}; shift ;;
            --transport-name|-TransportName)
                TRANSPORT_NAME=${2-}; shift 2 ;;
            --transport-name=*)
                TRANSPORT_NAME=${1#*=}; shift ;;
            --vm-location|-VmLocation)
                VM_LOCATION=${2-}; shift 2 ;;
            --vm-location=*)
                VM_LOCATION=${1#*=}; shift ;;
            --vm-size|-VmSize)
                VM_SIZE=${2-}; shift 2 ;;
            --vm-size=*)
                VM_SIZE=${1#*=}; shift ;;
            --interconnect-mode|-InterconnectMode)
                INTERCONNECT_MODE=${2-}; shift 2 ;;
            --interconnect-mode=*)
                INTERCONNECT_MODE=${1#*=}; shift ;;
            --peering-location|--peering-location-choice|-PeeringLocationChoice)
                PEERING_LOCATION_CHOICE=${2-}; shift 2 ;;
            --peering-location=*|--peering-location-choice=*)
                PEERING_LOCATION_CHOICE=${1#*=}; shift ;;
            --demo-mode|-DemoMode)
                DEMO_MODE=true; shift ;;
            --non-interactive|-NonInteractive)
                NON_INTERACTIVE=true; shift ;;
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

version_lt() {
    local left=$1
    local right=$2
    local IFS=.
    local -a l r
    read -r -a l <<<"${left%%[-+]*}"
    read -r -a r <<<"${right%%[-+]*}"
    local i lv rv
    for ((i = 0; i < 3; i++)); do
        lv=${l[i]:-0}
        rv=${r[i]:-0}
        lv=${lv//[^0-9]/}
        rv=${rv//[^0-9]/}
        lv=${lv:-0}
        rv=${rv:-0}
        if ((10#$lv < 10#$rv)); then return 0; fi
        if ((10#$lv > 10#$rv)); then return 1; fi
    done
    return 1
}

Test-Tool() {
    local name=$1
    local hint=$2
    local minimum=${3-}
    local version_cmd=${4-}
    local v=''

    if ! command -v "$name" >/dev/null 2>&1; then
        Write-Bad "$name not found  ->  $hint"
        return
    fi
    if [[ -n "$version_cmd" ]]; then
        if v=$(eval "$version_cmd" 2>/dev/null); then
            v=$(Trim "$v")
            if [[ -n "$v" && -n "$minimum" ]] && version_lt "$v" "$minimum"; then
                Write-Bad "$name $v is older than the required $minimum  ->  $hint"
                return
            fi
            if [[ -n "$v" ]]; then
                Write-Ok "$name $v"
            else
                Write-Ok "$name (version undetermined)"
            fi
            return
        fi
        Write-Ok "$name (version undetermined)"
        return
    fi
    Write-Ok "$name"
}

json_truthy() {
    jq -e 'if type == "array" then length > 0 else . != null end' >/dev/null 2>&1 <<<"${1:-null}"
}

parse_args "$@"

##############################################################################
# 1. Tooling
##############################################################################

Write-Step 'Tooling'

if ((BASH_VERSINFO[0] < 4)); then
    Write-Bad "bash ${BASH_VERSION} is older than the required 4.0.0"
fi

# jq is a bash-only dependency; it must be checked first because the version
# probes below depend on it.
Test-Tool 'jq' 'winget install --id jqlang.jq' '1.6.0' \
    'jq --version | sed -n "s/^jq-\([0-9][0-9.]*\).*/\1/p"'
Assert-Clean 'Tooling'

Test-Tool 'terraform' 'winget install --id Hashicorp.Terraform' '1.6.0' \
    'terraform version -json | jq -r ".terraform_version // empty"'
Test-Tool 'az' 'winget install --id Microsoft.AzureCLI' '2.50.0' \
    'az version -o json | jq -r ".[\"azure-cli\"] // empty"'
# `gcloud network-connectivity transports` needs a recent SDK.
Test-Tool 'gcloud' 'winget install --id Google.CloudSDK' '550.0.0' \
    'gcloud version --format=json | jq -r ".[\"Google Cloud SDK\"] // empty"'

if command -v ssh >/dev/null 2>&1; then
    Write-Ok 'ssh'
else
    Write-Warn 'ssh not found - you will not be able to log in to the VMs to test the path'
fi

Assert-Clean 'Tooling'

##############################################################################
# 2. Azure identity and subscription selection
##############################################################################

Write-Step 'Azure sign-in'

acct_json=$(az account show -o json 2>/dev/null || true)
if ! json_truthy "$acct_json"; then
    if [[ "$NON_INTERACTIVE" == true ]]; then
        Die 'Not signed in to Azure and --non-interactive was supplied. Run: az login'
    fi
    Write-Warn 'not signed in - launching az login'
    az login --only-show-errors >/dev/null
    acct_json=$(az account show -o json 2>/dev/null || true)
fi
if ! json_truthy "$acct_json"; then
    Die 'az login did not produce a usable session.'
fi
acct_user=$(Trim "$(jq -r '.user.name // ""' <<<"$acct_json")")
Write-Ok "signed in as $acct_user"

# Actively select the subscription rather than trusting whatever was current.
if [[ -z "$SUBSCRIPTION_ID" ]]; then
    subs_json=$(az account list --all -o json | jq '[.[] | select(.state == "Enabled")]')
    subs_count=$(jq 'length' <<<"$subs_json")
    if ((subs_count == 0)); then
        Write-Bad 'no enabled subscriptions on this account'
        Assert-Clean 'Azure'
    fi

    printf '\n%s  Subscriptions available:%s\n' "$C_CYAN" "$C_RESET" >&2
    current_sub=$(Trim "$(jq -r '.id' <<<"$acct_json")")
    default_selection=1
    for ((i = 0; i < subs_count; i++)); do
        sub_id=$(Trim "$(jq -r ".[$i].id" <<<"$subs_json")")
        sub_name=$(Trim "$(jq -r ".[$i].name" <<<"$subs_json")")
        marker=' '
        if [[ "$sub_id" == "$current_sub" ]]; then
            marker='*'
            default_selection=$((i + 1))
        fi
        printf '    [%d]%s %s  (%s)\n' "$((i + 1))" "$marker" "$sub_name" "$sub_id" >&2
    done
    Write-Info '* = currently selected'

    if [[ "$NON_INTERACTIVE" == true ]]; then
        SUBSCRIPTION_ID=$current_sub
    else
        sel=$(Read-Default "  Select subscription 1-$subs_count" "$default_selection")
        if [[ ! "$sel" =~ ^[0-9]+$ ]] || ((sel < 1 || sel > subs_count)); then
            Die "Invalid selection '$sel'."
        fi
        SUBSCRIPTION_ID=$(Trim "$(jq -r ".[$((sel - 1))].id" <<<"$subs_json")")
    fi
fi

az account set --subscription "$SUBSCRIPTION_ID"
acct_json=$(az account show -o json)
selected_sub=$(Trim "$(jq -r '.id' <<<"$acct_json")")
if [[ "$selected_sub" != "$SUBSCRIPTION_ID" ]]; then
    Write-Bad "failed to select subscription $SUBSCRIPTION_ID"
fi
Assert-Clean 'Azure'

TENANT_ID=$(Trim "$(jq -r '.tenantId' <<<"$acct_json")")
acct_name=$(Trim "$(jq -r '.name' <<<"$acct_json")")
Write-Ok "using $acct_name / $selected_sub"
Write-Info "tenant $TENANT_ID"

##############################################################################
# 3. GCP identity
#
# Terraform's google provider uses Application Default Credentials, which are
# separate from `gcloud auth login`. Both are checked.
##############################################################################

Write-Step 'GCP sign-in'

Gcloud-Active-Account() {
    Trim "$(gcloud auth list --filter='status:ACTIVE' --format='value(account)' 2>/dev/null || true)"
}

Adc-Usable() {
    local token
    token=$(gcloud auth application-default print-access-token 2>/dev/null || true)
    [[ -n "$(Trim "$token")" ]]
}

g_account=$(Gcloud-Active-Account)
if [[ -z "$g_account" ]]; then
    if [[ "$NON_INTERACTIVE" == true ]]; then
        Die 'No active gcloud account and --non-interactive was supplied. Run: gcloud auth login'
    fi
    Write-Warn 'no active gcloud account - launching gcloud auth login'
    gcloud auth login --quiet
    g_account=$(Gcloud-Active-Account)
fi
if [[ -z "$g_account" ]]; then
    Write-Bad 'gcloud has no active account'
    Assert-Clean 'GCP'
fi
Write-Ok "gcloud account $g_account"

if ! Adc-Usable; then
    if [[ "$NON_INTERACTIVE" == true ]]; then
        Die 'No Application Default Credentials. Run: gcloud auth application-default login'
    fi
    Write-Warn 'no Application Default Credentials - launching gcloud auth application-default login'
    gcloud auth application-default login --quiet
fi
if ! Adc-Usable; then
    Write-Bad 'Application Default Credentials are still unusable'
else
    Write-Ok 'Application Default Credentials present'
fi

if [[ -z "$GCP_PROJECT" ]]; then
    current_project=$(Trim "$(gcloud config get-value project 2>/dev/null || true)")
    projects_json=$(gcloud projects list --format=json 2>/dev/null || true)
    if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${projects_json:-null}"; then
        projects_json='[]'
    fi
    projects_count=$(jq 'length' <<<"$projects_json")
    if ((projects_count > 0)) && [[ "$NON_INTERACTIVE" != true ]]; then
        printf '\n%s  GCP projects available:%s\n' "$C_CYAN" "$C_RESET" >&2
        jq -r '.[] | "    - \(.projectId)  (\(.name))"' <<<"$projects_json" | tr -d '\r' >&2
    fi
    GCP_PROJECT=$(Read-Default '  GCP project to use' "$current_project")
fi
if [[ -z "$GCP_PROJECT" ]]; then
    Write-Bad 'no GCP project selected'
    Assert-Clean 'GCP'
fi

proj_json=$(gcloud projects describe "$GCP_PROJECT" --format=json 2>/dev/null || true)
if ! json_truthy "$proj_json"; then
    Write-Bad "project '$GCP_PROJECT' is not visible to $g_account"
    Assert-Clean 'GCP'
fi
proj_id=$(Trim "$(jq -r '.projectId // ""' <<<"$proj_json")")
proj_number=$(Trim "$(jq -r '.projectNumber // ""' <<<"$proj_json")")
Write-Ok "project $proj_id (number $proj_number)"

billing=$(Trim "$(gcloud billing projects describe "$GCP_PROJECT" --format='value(billingEnabled)' 2>/dev/null || true)")
if [[ "$billing" == 'True' ]]; then
    Write-Ok 'billing enabled'
else
    Write-Warn "could not confirm billing on $GCP_PROJECT (got '$billing') - compute and transports need it"
fi

gcloud auth application-default set-quota-project "$GCP_PROJECT" --quiet >/dev/null 2>&1 || true
if gcloud services enable compute.googleapis.com networkconnectivity.googleapis.com --project "$GCP_PROJECT" --quiet; then
    Write-Ok 'compute + networkconnectivity APIs enabled'
else
    Write-Bad 'could not enable the compute / networkconnectivity APIs'
fi

Assert-Clean 'GCP'

if [[ "$NON_INTERACTIVE" != true && "$FORCE" != true ]]; then
    confirm=$(Read-Default "  Deploy the GCP side into project $GCP_PROJECT? (y/n)" 'y')
    if ! Is-Yes "$confirm"; then
        Die 'Aborted at GCP project confirmation.'
    fi
fi

##############################################################################
# 4. The interconnect - Azure side
#
# Two supported shapes, and the script picks between them from what it actually
# finds rather than assuming:
#   existing - attach to a circuit you already own (default, nothing billed)
#   create   - build the Azure circuit here, then pair GCP to it in stage 7
##############################################################################

Write-Step 'Azure Multicloud Interconnect circuit'

if [[ -n "$CIRCUIT_NAME" && -n "$CIRCUIT_RG" ]]; then
    circuit_one=$(az network express-route show --name "$CIRCUIT_NAME" --resource-group "$CIRCUIT_RG" -o json)
    circuits_json=$(jq -n --argjson circuit "$circuit_one" '[$circuit]')
else
    all_circuits_json=$(az network express-route list -o json)
    circuits_json=$(jq '[.[] | select(.sku.tier == "MultiCloud" and .serviceProviderProperties.serviceProviderName == "GCP")]' <<<"$all_circuits_json")
    circuits_count=$(jq 'length' <<<"$circuits_json")
    all_count=$(jq 'length' <<<"$all_circuits_json")
    if ((circuits_count == 0 && all_count > 0)); then
        Write-Warn 'no MultiCloud-tier GCP circuit found; falling back to all ExpressRoute circuits'
        circuits_json=$all_circuits_json
    fi
fi
circuits_count=$(jq 'length' <<<"$circuits_json")

# Decide the mode before touching anything else.
if [[ -z "$INTERCONNECT_MODE" ]]; then
    if ((circuits_count > 0)); then
        Write-Ok "found $circuits_count candidate circuit(s) in this subscription"
        Write-Info 'Choose "existing" to attach to one of them, or "create" to build a new pair.'
        if [[ "$NON_INTERACTIVE" == true ]]; then
            INTERCONNECT_MODE='existing'
        else
            ans=$(Read-Default '  Interconnect mode (existing/create)' 'existing')
            INTERCONNECT_MODE=$(tr '[:upper:]' '[:lower:]' <<<"$ans")
            INTERCONNECT_MODE=$(Trim "$INTERCONNECT_MODE")
        fi
    else
        Write-Warn 'no ExpressRoute / Multicloud Interconnect circuit found in this subscription'
        if [[ "$NON_INTERACTIVE" == true ]]; then
            Write-Bad 'nothing to attach to, and --interconnect-mode was not specified'
            Assert-Clean 'Interconnect discovery'
        fi
        Write-Info 'Terraform can create the circuit and its GCP transport for you.'
        ans=$(Read-Default '  Create a new interconnect pair? (y/n)' 'y')
        if Is-Yes "$ans"; then
            INTERCONNECT_MODE='create'
        else
            INTERCONNECT_MODE='existing'
        fi
    fi
else
    # Mirrors the ps1 ValidateSet, which is case-insensitive.
    INTERCONNECT_MODE=$(tr '[:upper:]' '[:lower:]' <<<"$INTERCONNECT_MODE")
    INTERCONNECT_MODE=$(Trim "$INTERCONNECT_MODE")
fi

if [[ "$INTERCONNECT_MODE" != 'existing' && "$INTERCONNECT_MODE" != 'create' ]]; then
    Die "InterconnectMode must be 'existing' or 'create', got '$INTERCONNECT_MODE'."
fi

CIRCUIT_ID=''
circuit_json=''
circuit_name=''
PEERING_LOCATION=''

if [[ "$INTERCONNECT_MODE" == 'create' ]]; then
    ##########################################################################
    # create: nothing to discover on Azure yet, but the operator must opt in
    # to the GCP charge with their eyes open.
    ##########################################################################
    Write-Warn 'interconnect_mode = "create": Terraform will build a NEW interconnect pair.'
    Write-Info 'Azure Multicloud Interconnect carries no Azure service or egress charge in preview,'
    Write-Info 'but the GCP Partner Cross-Cloud Interconnect transport is BILLED by Google.'
    Write-Info 'Destroying the lab removes both sides again.'
    Write-Info 'The transport redeems the Azure activation key during the same apply; pairing'
    Write-Info 'normally completes within minutes. If the first apply stops on the precondition'
    Write-Info 'saying the circuit is still Provisioning, wait and re-run terraform apply.'

    if [[ "$NON_INTERACTIVE" == true ]]; then
        if [[ "$FORCE" != true ]]; then
            Die 'interconnect_mode = "create" provisions a billed GCP transport; re-run with --force to confirm in --non-interactive mode'
        fi
        Write-Info '--force supplied; proceeding with billed GCP transport creation'
    else
        confirm=$(Read-Default '  Understood - provision a billed GCP transport? (y/n)' 'n')
        if ! Is-Yes "$confirm"; then
            Die 'Aborted - re-run and choose "existing" to attach to a circuit you already own.'
        fi
    fi

    PEERING_LOCATION=$(Read-Default '  Interconnect peering location' "$PEERING_LOCATION_CHOICE")
    Write-Ok "will create a MultiCloud circuit at peering location '$PEERING_LOCATION'"
else
    ##########################################################################
    # existing: attach to what is already there
    ##########################################################################
    if ((circuits_count == 0)); then
        Write-Bad 'no ExpressRoute / Multicloud Interconnect circuit found in this subscription'
        Write-Info 'Re-run with --interconnect-mode create to have Terraform build one.'
        Assert-Clean 'Interconnect discovery'
    fi

    circuit_json=$(Select-Item "$circuits_json" \
        '"\(.name)  (rg \(.id | split("/")[4]), tier \(.sku.tier), \(.serviceProviderProperties.peeringLocation))"' \
        'circuits')

    CIRCUIT_ID=$(Trim "$(jq -r '.id' <<<"$circuit_json")")
    PEERING_LOCATION=$(Trim "$(jq -r '.serviceProviderProperties.peeringLocation // ""' <<<"$circuit_json")")
    circuit_name=$(Trim "$(jq -r '.name' <<<"$circuit_json")")
    circuit_tier=$(Trim "$(jq -r '.sku.tier' <<<"$circuit_json")")
    circuit_state=$(Trim "$(jq -r '.serviceProviderProvisioningState // ""' <<<"$circuit_json")")
    Write-Ok "$circuit_name  tier=$circuit_tier  peeringLocation=$PEERING_LOCATION"
    Write-Info "$CIRCUIT_ID"

    if [[ "$circuit_state" != 'Provisioned' ]]; then
        Write-Bad "circuit is '$circuit_state', expected 'Provisioned'"
    fi

    # Multicloud Interconnect preview allows exactly ONE gateway connection.
    existing_json=$(jq '[.peerings[]? | .connections[]?]' <<<"$circuit_json")
    existing_count=$(jq 'length' <<<"$existing_json")
    if ((existing_count > 0)); then
        Write-Bad "circuit already has $existing_count gateway connection(s); the limit is 1"
        for ((i = 0; i < existing_count; i++)); do
            existing_name=$(Trim "$(jq -r ".[$i].name // empty" <<<"$existing_json")")
            Write-Info "existing: $existing_name"
        done
    else
        Write-Ok 'the single allowed gateway-connection slot is free'
    fi
fi

##############################################################################
# 5. Hub region - forced by the circuit, not a free choice
##############################################################################

Write-Step 'Hub region'

# A MultiCloud-tier circuit behaves as a LOCAL circuit: it can only be connected
# to the one Azure region designated for its peering location.
declare -A PEERING_TO_REGION=(
    [useast]='eastus'
    [useast2]='eastus2'
    [uswest]='westus'
    [uswest2]='westus2'
    [uswest3]='westus3'
    [ussouthcentral]='southcentralus'
    [usnorthcentral]='northcentralus'
    [europewest]='westeurope'
    [europenorth]='northeurope'
    [uksouth]='uksouth'
    [asiasoutheast]='southeastasia'
    [asiaeast]='eastasia'
    [australiaeast]='australiaeast'
    [japaneast]='japaneast'
    [canadacentral]='canadacentral'
    [indiacentral]='centralindia'
)

key=$(tr '[:upper:]' '[:lower:]' <<<"$PEERING_LOCATION")
key=${key// /}
if [[ -n "$key" && -n "${PEERING_TO_REGION[$key]+set}" ]]; then
    HUB_LOCATION=${PEERING_TO_REGION[$key]}
    Write-Ok "peering location '$PEERING_LOCATION' maps to Azure region '$HUB_LOCATION'"
else
    Write-Warn "peering location '$PEERING_LOCATION' is not in the known map"
    HUB_LOCATION=$(Read-Default '  Azure region for the ExpressRoute gateway' 'eastus')
fi
Write-Info 'The gateway MUST be in this region. A Local circuit refuses connections from anywhere else.'

##############################################################################
# 6. VM region capacity - the other thing that silently breaks applies
##############################################################################

Write-Step 'VM region capacity'

VM_LOCATION=$(Read-Default '  Azure region for the spoke VNet and Linux VM' "$VM_LOCATION")

skus_json=$(az vm list-skus --location "$VM_LOCATION" --size "$VM_SIZE" --output json 2>/dev/null || true)
sku_json=$(jq -c --arg size "$VM_SIZE" '[.[] | select(.name == $size)][0] // null' <<<"${skus_json:-[]}" 2>/dev/null || printf 'null')

if [[ "$sku_json" == 'null' ]]; then
    Write-Warn "could not read SKU data for $VM_SIZE in $VM_LOCATION - continuing, but apply may fail"
else
    location_blocked=$(jq -r 'any(.restrictions[]?; .type == "Location")' <<<"$sku_json")
    zone_blocked=$(jq -r 'any(.restrictions[]?; .type == "Zone")' <<<"$sku_json")
    location_blocked=$(Trim "$location_blocked")
    zone_blocked=$(Trim "$zone_blocked")
    if [[ "$location_blocked" == true ]]; then
        Write-Bad "$VM_SIZE is NotAvailableForSubscription in $VM_LOCATION (Location-scope restriction)"
        Write-Info 'Pick another region. This is a subscription-level block, not a capacity blip.'
    elif [[ "$zone_blocked" == true ]]; then
        Write-Ok "$VM_SIZE available in $VM_LOCATION (zone-restricted only, which does not affect this non-zonal VM)"
    else
        Write-Ok "$VM_SIZE available in $VM_LOCATION with no restrictions"
    fi
fi

Assert-Clean 'Azure validation'

##############################################################################
# 7. The interconnect - GCP side
##############################################################################

Write-Step 'GCP Partner Cross-Cloud Interconnect transport'

TRANSPORT_PEERING_NETWORK=''

if [[ "$INTERCONNECT_MODE" == 'create' ]]; then
    Write-Ok 'skipped - Terraform will create the transport and redeem the Azure activation key'
    profiles_json=$(gcloud network-connectivity remote-transport-profiles list --region "$GCP_REGION" \
        --project "$GCP_PROJECT" --format=json 2>/dev/null || true)
    if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${profiles_json:-null}"; then
        profiles_json='[]'
    fi
    azure_profiles_json=$(jq '[.[] | select((.name // "") | test("azure"; "i"))]' <<<"$profiles_json")
    azure_profiles_count=$(jq 'length' <<<"$azure_profiles_json")
    if ((azure_profiles_count > 0)); then
        while IFS= read -r line; do
            Write-Info "$(Trim "$line")"
        done < <(jq -r '.[] | "remote profile: \(.name | split("/") | last)  (\((.supportedBandwidths // []) | join(",")))"' <<<"$azure_profiles_json")
    else
        Write-Warn "no Azure remote transport profile visible in $GCP_REGION - the preview may not be enabled for $GCP_PROJECT"
    fi
else
    transports_json=$(gcloud network-connectivity transports list --region "$GCP_REGION" \
        --project "$GCP_PROJECT" --format=json 2>/dev/null || true)
    if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${transports_json:-null}"; then
        transports_json='[]'
    fi
    if [[ -n "$TRANSPORT_NAME" ]]; then
        transports_json=$(jq --arg name "$TRANSPORT_NAME" '[.[] | select((.name | split("/") | last) == $name)]' <<<"$transports_json")
    fi
    transports_count=$(jq 'length' <<<"$transports_json")
    if ((transports_count == 0)); then
        Write-Bad "no transport found in $GCP_PROJECT / $GCP_REGION"
    else
        transport_json=$(Select-Item "$transports_json" \
            '"\(.name | split("/") | last)  (\(.state), \(.bandwidth))"' \
            'transports')
        TRANSPORT_NAME=$(Trim "$(jq -r '.name | split("/") | last' <<<"$transport_json")")
        TRANSPORT_PEERING_NETWORK=$(Trim "$(jq -r '.peeringNetwork // ""' <<<"$transport_json")")
        transport_state=$(Trim "$(jq -r '.state // ""' <<<"$transport_json")")
        Write-Ok "$TRANSPORT_NAME  state=$transport_state"
        Write-Info "peering network: $TRANSPORT_PEERING_NETWORK"
        if [[ "$transport_state" != 'ACTIVE' ]]; then
            Write-Bad "transport state is '$transport_state', expected 'ACTIVE'"
        fi
        if [[ -z "$TRANSPORT_PEERING_NETWORK" ]]; then
            Write-Bad 'transport reports no peeringNetwork'
        fi
    fi
fi

Assert-Clean 'GCP validation'

##############################################################################
# 8. Access
##############################################################################

Write-Step 'Access'

MY_IP=''
if MY_IP=$(curl -fsS --max-time 15 'https://ifconfig.me/ip' 2>/dev/null); then
    MY_IP=$(Trim "$MY_IP")
    if [[ -n "$MY_IP" ]]; then
        Write-Ok "your public IP is $MY_IP - $MY_IP/32 will be allow-listed for SSH"
    fi
else
    MY_IP=''
fi
if [[ -z "$MY_IP" ]]; then
    Write-Warn 'could not auto-detect your public IP; Terraform will retry at apply time'
fi

##############################################################################
# 9. Write terraform.tfvars
##############################################################################

Write-Step 'Writing configuration'

PREFIX=$(Read-Default '  Resource name prefix' "$PREFIX")
if [[ ! "$PREFIX" =~ ^[a-z][a-z0-9]{2,11}$ ]]; then
    Die "Prefix '$PREFIX' must be 3-12 chars, lowercase letters and digits, starting with a letter."
fi

if [[ "$DEMO_MODE" == true ]]; then
    CREATE_INTERCONNECT='false'
else
    CREATE_INTERCONNECT='true'
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
TFVARS_PATH="$REPO_ROOT/terraform/terraform.tfvars"

if [[ -e "$TFVARS_PATH" && "$FORCE" != true && "$NON_INTERACTIVE" != true ]]; then
    overwrite=$(Read-Default "  $TFVARS_PATH exists. Overwrite? (y/n)" 'y')
    if ! Is-Yes "$overwrite"; then
        Die 'Aborted - existing terraform.tfvars left untouched.'
    fi
fi

generated_at=$(date '+%Y-%m-%d %H:%M:%S')
{
    printf '# Generated by scripts/00-configure.sh on %s.\n' "$generated_at"
    printf '# This file holds YOUR identifiers and is gitignored. Do not commit it.\n'
    printf '\n'
    printf '# --- Identity -------------------------------------------------------------\n'
    printf 'azure_subscription_id = "%s"\n' "$SUBSCRIPTION_ID"
    printf 'azure_tenant_id       = "%s"\n' "$TENANT_ID"
    printf 'gcp_project_id        = "%s"\n' "$GCP_PROJECT"
    printf '\n'
    printf '# --- Interconnect ---------------------------------------------------------\n'
    printf 'interconnect_mode = "%s"\n' "$INTERCONNECT_MODE"

    if [[ "$INTERCONNECT_MODE" == 'create' ]]; then
        printf '# Terraform creates BOTH sides of the pair and destroys them on teardown.\n'
        printf '# The GCP transport is billed by Google.\n'
        printf 'interconnect_peering_location = "%s"\n' "$PEERING_LOCATION"
    else
        printf '# Brought by you; never created or destroyed by this lab.\n'
        printf 'express_route_circuit_id = "%s"\n' "$CIRCUIT_ID"
        printf 'gcp_transport_name            = "%s"\n' "$TRANSPORT_NAME"
        printf 'gcp_transport_peering_network = "%s"\n' "$TRANSPORT_PEERING_NETWORK"
    fi

    printf '\n'
    printf '# --- Placement ------------------------------------------------------------\n'
    printf "# Hub is forced by the circuit peering location '%s'.\n" "$PEERING_LOCATION"
    printf 'azure_hub_location = "%s"\n' "$HUB_LOCATION"
    printf 'azure_location     = "%s"\n' "$VM_LOCATION"
    printf 'gcp_region         = "%s"\n' "$GCP_REGION"
    printf 'gcp_zone           = "%s"\n' "$GCP_ZONE"
    printf '\n'
    printf '# --- Naming ---------------------------------------------------------------\n'
    printf 'prefix = "%s"\n' "$PREFIX"
    printf '\n'
    printf '# --- Lab mode -------------------------------------------------------------\n'
    printf '# false = build both landing zones but leave the clouds unjoined (demo mode).\n'
    printf 'create_interconnect = %s\n' "$CREATE_INTERCONNECT"
    if [[ -n "$MY_IP" ]]; then
        printf '\n'
        printf '# --- Access ---------------------------------------------------------------\n'
        printf 'my_public_ip = "%s/32"\n' "$MY_IP"
    fi
} >"$TFVARS_PATH"
Write-Ok "wrote $TFVARS_PATH"

##############################################################################
# Summary
##############################################################################

printf '\n%s=== Ready ===%s\n' "$C_CYAN" "$C_RESET"
printf '  Azure subscription : %s (%s)\n' "$acct_name" "$SUBSCRIPTION_ID"
printf '  GCP project        : %s (%s)\n' "$GCP_PROJECT" "$GCP_REGION"
printf '  Interconnect       : %s\n' "$INTERCONNECT_MODE"
if [[ "$INTERCONNECT_MODE" == 'create' ]]; then
    printf '%s  Circuit            : will be CREATED at peering location %s%s\n' "$C_YELLOW" "$PEERING_LOCATION" "$C_RESET"
    printf '%s  Transport          : will be CREATED%s\n' "$C_YELLOW" "$C_RESET"
    printf '%s  Billing            : GCP transport is chargeable%s\n' "$C_YELLOW" "$C_RESET"
else
    printf '  Circuit            : %s\n' "$circuit_name"
    printf '  Transport          : %s\n' "$TRANSPORT_NAME"
fi
printf '  Gateway region     : %s  (forced by peering location)\n' "$HUB_LOCATION"
printf '  VM region          : %s\n' "$VM_LOCATION"
printf '  Prefix             : %s\n' "$PREFIX"
if [[ "$DEMO_MODE" == true ]]; then
    printf '%s  Mode               : DEMO - clouds will NOT be joined%s\n' "$C_YELLOW" "$C_RESET"
fi

printf '\n%sNext:%s\n' "$C_CYAN" "$C_RESET"
printf '  cd terraform\n'
printf '  terraform init\n'
printf '  terraform apply\n'
printf '\n'
