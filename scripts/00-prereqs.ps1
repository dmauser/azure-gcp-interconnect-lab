<#
.SYNOPSIS
    Prerequisite check for the azure-gcp-interconnect-lab.

.DESCRIPTION
    Verifies Azure CLI / Terraform / gcloud are present and authenticated,
    makes sure Application Default Credentials exist (the google Terraform
    provider uses ADC, NOT the gcloud user login), enables the GCP APIs the
    lab needs, and reports the public IP that will be allow-listed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$AzureSubscription,
    [Parameter(Mandatory)][string]$GcpProject
)

$ErrorActionPreference = 'Stop'

function Test-Tool {
    param([string]$Name, [string]$InstallHint)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if (-not $cmd) {
        Write-Host "  [MISSING] $Name  -> $InstallHint" -ForegroundColor Red
        return $false
    }
    Write-Host "  [ok] $Name  ($($cmd.Source))" -ForegroundColor Green
    return $true
}

Write-Host "`n=== Tooling ===" -ForegroundColor Cyan
$ok = $true
$ok = (Test-Tool -Name 'az'        -InstallHint 'winget install --id Microsoft.AzureCLI') -and $ok
$ok = (Test-Tool -Name 'terraform' -InstallHint 'winget install --id Hashicorp.Terraform') -and $ok
$ok = (Test-Tool -Name 'gcloud'    -InstallHint 'winget install --id Google.CloudSDK') -and $ok
if (-not $ok) { throw 'Install the missing tools and re-run.' }

Write-Host "`n=== Azure ===" -ForegroundColor Cyan
$acct = az account show --subscription $AzureSubscription -o json 2>$null | ConvertFrom-Json
if (-not $acct) {
    Write-Host '  Not signed in (or no access to that subscription). Launching az login...' -ForegroundColor Yellow
    az login --only-show-errors | Out-Null
    $acct = az account show --subscription $AzureSubscription -o json | ConvertFrom-Json
}
Write-Host "  [ok] $($acct.name) / $($acct.id) as $($acct.user.name)" -ForegroundColor Green

$provider = az provider show --namespace Microsoft.Network --subscription $AzureSubscription --query registrationState -o tsv
Write-Host "  [ok] Microsoft.Network: $provider" -ForegroundColor Green

Write-Host "`n=== GCP ===" -ForegroundColor Cyan
& (Join-Path $PSScriptRoot 'gcp-login.ps1') -GcpProject $GcpProject

Write-Host "`n=== Access ===" -ForegroundColor Cyan
try {
    $myIp = (Invoke-RestMethod -Uri 'https://ifconfig.me/ip' -TimeoutSec 15).ToString().Trim()
    Write-Host "  [ok] your public IP is $myIp -> $myIp/32 will be allow-listed for SSH" -ForegroundColor Green
}
catch {
    Write-Host '  [warn] could not auto-detect your public IP; set my_public_ip in terraform.tfvars' -ForegroundColor Yellow
}

Write-Host "`nPrerequisites satisfied. Next: pwsh scripts/00-configure.ps1`n" -ForegroundColor Cyan
