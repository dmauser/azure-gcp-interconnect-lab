<#
.SYNOPSIS
    Ensures gcloud and Application Default Credentials are ready for the lab.

.DESCRIPTION
    Terraform's google provider authenticates with Application Default
    Credentials (ADC), which is separate from `gcloud auth login`. A valid
    gcloud user session with no ADC fails at plan time with
    "could not find default credentials". This script checks both, sets the
    ADC quota project so API calls bill to the lab project, and enables the
    two APIs the lab needs.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$GcpProject
)

$ErrorActionPreference = 'Stop'

$account = gcloud auth list --filter='status:ACTIVE' --format='value(account)' 2>$null
if (-not $account) {
    Write-Host '  No active gcloud account. Launching gcloud auth login...' -ForegroundColor Yellow
    gcloud auth login --quiet
    $account = gcloud auth list --filter='status:ACTIVE' --format='value(account)'
}
Write-Host "  [ok] gcloud account: $account" -ForegroundColor Green

$token = gcloud auth application-default print-access-token 2>$null
if (-not $token) {
    Write-Host '  No Application Default Credentials. Launching gcloud auth application-default login...' -ForegroundColor Yellow
    gcloud auth application-default login --quiet
}
Write-Host '  [ok] Application Default Credentials present' -ForegroundColor Green

gcloud auth application-default set-quota-project $GcpProject --quiet 2>$null | Out-Null

$proj = gcloud projects describe $GcpProject --format='value(projectId,projectNumber,lifecycleState)' 2>$null
if (-not $proj) { throw "Project '$GcpProject' is not visible to $account." }
Write-Host "  [ok] project $proj" -ForegroundColor Green

$billing = gcloud billing projects describe $GcpProject --format='value(billingEnabled)' 2>$null
if ($billing -ne 'True') {
    Write-Host "  [warn] billing does not appear enabled on $GcpProject (got '$billing'); compute and transports need billing." -ForegroundColor Yellow
}

# Terraform enables these too (google_project_service), but enabling them up
# front avoids the first plan racing API propagation.
gcloud services enable compute.googleapis.com networkconnectivity.googleapis.com --project $GcpProject --quiet
Write-Host '  [ok] compute + networkconnectivity APIs enabled' -ForegroundColor Green
