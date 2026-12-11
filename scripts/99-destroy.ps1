<#
.SYNOPSIS
    Tears down the lab and confirms the expensive resources are actually gone.

.DESCRIPTION
    The ExpressRoute virtual network gateway dominates this lab's Azure cost,
    so this script verifies its deletion rather than trusting a clean
    `terraform destroy` exit code.

    The Multicloud Interconnect circuit and the GCP transport are only managed
    by this repo when interconnect_mode = "create". In that mode Terraform
    destroys both, and this script verifies the billable GCP transport is
    really gone. With the default "existing" mode both are left intact.
#>
[CmdletBinding()]
param(
    [string]$GcpProject,
    [string]$AzureSubscription,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$tfDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'terraform'

# Read everything needed for the post-destroy checks BEFORE destroying,
# because `terraform output` returns nothing once the state is empty.
$tf = terraform -chdir="$tfDir" output -json 2>$null | ConvertFrom-Json

if ($tf -and $tf.resource_names) {
    $names            = $tf.resource_names.value
    $rg               = $names.resource_group
    $prefix           = $names.prefix
    $gcpVpc           = $names.gcp_vpc
    $transportName    = $names.gcp_transport
    $probeGroup       = $names.probe_container_group
    $interconnectMode = $tf.interconnect_mode.value
    $gcpRegion        = $tf.gcp_region.value
    if (-not $GcpProject)        { $GcpProject        = $tf.gcp_project_id.value }
    if (-not $AzureSubscription) { $AzureSubscription = $tf.azure_subscription_id.value }
}
else {
    Write-Host 'No Terraform outputs found - falling back to prefix-based names.' -ForegroundColor Yellow
    $prefix           = Read-Host 'Resource name prefix (e.g. mcilab)'
    $rg               = Read-Host "Azure resource group (default rg-$prefix-gcp)"
    if (-not $rg) { $rg = "rg-$prefix-gcp" }
    $gcpVpc           = "vpc-$prefix"
    $transportName    = "tr-$prefix-azure"
    $probeGroup       = "ci-$prefix-probe"
    $interconnectMode = Read-Host "interconnect_mode used (existing/create)"
    $gcpRegion        = 'us-east4'
    if (-not $GcpProject)        { $GcpProject        = Read-Host 'GCP project id' }
    if (-not $AzureSubscription) { $AzureSubscription = Read-Host 'Azure subscription id' }
}

if (-not $Force) {
    Write-Host "`nThis destroys the lab VNets, VPC, ExpressRoute gateway and both VMs." -ForegroundColor Yellow
    if ($interconnectMode -eq 'create') {
        Write-Host "interconnect_mode = 'create': the Multicloud circuit AND the GCP" -ForegroundColor Yellow
        Write-Host "transport were built by Terraform and WILL ALSO BE DESTROYED." -ForegroundColor Yellow
    }
    else {
        Write-Host 'Your existing interconnect circuit and GCP transport are NOT touched.' -ForegroundColor Yellow
    }
    $answer = Read-Host 'Type DESTROY to continue'
    if ($answer -ne 'DESTROY') { Write-Host 'Aborted.'; exit 1 }
}

Write-Host "`n=== terraform destroy ===" -ForegroundColor Cyan
terraform -chdir="$tfDir" destroy -auto-approve
$tfExit = $LASTEXITCODE

Write-Host "`n=== Verifying the Azure billable resources are gone ===" -ForegroundColor Cyan
$rgExists = az group exists --name $rg --subscription $AzureSubscription -o tsv 2>$null

if ($rgExists -eq 'true') {
    $gws = az network vnet-gateway list --resource-group $rg --subscription $AzureSubscription -o json 2>$null | ConvertFrom-Json
    if ($gws -and $gws.Count -gt 0) {
        Write-Host "  [FAIL] $($gws.Count) virtual network gateway(s) still exist in $rg - YOU ARE STILL BEING BILLED." -ForegroundColor Red
        $gws | ForEach-Object { Write-Host "         - $($_.name) ($($_.sku.name))" -ForegroundColor Red }
        exit 1
    }
    Write-Host "  [ok] no virtual network gateways remain in $rg." -ForegroundColor Green

    if ($probeGroup) {
        $cgs = az container list --resource-group $rg --subscription $AzureSubscription -o json 2>$null | ConvertFrom-Json
        if ($cgs -and $cgs.Count -gt 0) {
            Write-Host "  [FAIL] $($cgs.Count) container group(s) still exist in $rg - STILL BILLING." -ForegroundColor Red
            exit 1
        }
        Write-Host "  [ok] no container groups remain in $rg." -ForegroundColor Green
    }

    if ($interconnectMode -eq 'create') {
        $circuits = az network express-route list --resource-group $rg --subscription $AzureSubscription -o json 2>$null | ConvertFrom-Json
        if ($circuits -and $circuits.Count -gt 0) {
            Write-Host "  [FAIL] $($circuits.Count) ExpressRoute circuit(s) still exist in $rg." -ForegroundColor Red
            $circuits | ForEach-Object { Write-Host "         - $($_.name)" -ForegroundColor Red }
            Write-Host '         Terraform waits and retries if the circuit delete races the' -ForegroundColor Yellow
            Write-Host '         GCP transport delete ("operation already in progress"). If it still' -ForegroundColor Yellow
            Write-Host '         lost, wait for the circuit to read DeProvisioned, then run:' -ForegroundColor Yellow
            Write-Host '           terraform -chdir=terraform destroy' -ForegroundColor Yellow
            exit 1
        }
        Write-Host '  [ok] no Multicloud circuit remains.' -ForegroundColor Green
    }
    Write-Host "  [note] resource group $rg still exists." -ForegroundColor Yellow
}
else {
    Write-Host "  [ok] resource group $rg no longer exists." -ForegroundColor Green
}

Write-Host "`n=== Verifying the GCP side is gone ===" -ForegroundColor Cyan
$vpc = gcloud compute networks describe $gcpVpc --project $GcpProject --format='value(name)' 2>$null
if ($vpc) {
    Write-Host "  [FAIL] VPC $gcpVpc still exists." -ForegroundColor Red
    exit 1
}
Write-Host "  [ok] VPC $gcpVpc no longer exists." -ForegroundColor Green

if ($interconnectMode -eq 'create') {
    $t = gcloud network-connectivity transports describe $transportName --region $gcpRegion `
        --project $GcpProject --format='value(state)' 2>$null
    if ($t) {
        Write-Host "  [FAIL] transport $transportName still present (state: $t) - YOU ARE STILL BEING BILLED." -ForegroundColor Red
        exit 1
    }
    Write-Host "  [ok] transport $transportName no longer exists." -ForegroundColor Green
    Write-Host "`nTeardown complete. The Terraform-built circuit and GCP transport were destroyed.`n" -ForegroundColor Cyan
}
else {
    Write-Host "`nTeardown complete. Your existing circuit and GCP transport are untouched.`n" -ForegroundColor Cyan
}
exit $tfExit
