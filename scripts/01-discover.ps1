<#
.SYNOPSIS
    Discovers an existing Azure Multicloud Interconnect circuit and the GCP
    Partner Cross-Cloud Interconnect transport paired with it.

.DESCRIPTION
    For interconnect_mode = "existing". Finds the identifiers Terraform needs
    to attach to an interconnect you already own, and validates the
    preconditions that would otherwise fail halfway through an apply:

      * the circuit is provisioned
      * the circuit has ZERO gateway connections (preview limit is exactly one)
      * the GCP transport exists and is ACTIVE
      * the transport's Google-managed peering network is known (the lab VPC
        peers with it; Terraform has no data source for transports)

    Writes discovery.json at the repo root (gitignored).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CircuitName,
    [Parameter(Mandatory)][string]$CircuitRg,
    [Parameter(Mandatory)][string]$AzureSubscription,
    [Parameter(Mandatory)][string]$GcpProject,
    [string]$GcpRegion = 'us-east4',
    [string]$TransportName
)

$ErrorActionPreference = 'Stop'
$result = [ordered]@{}

##############################################################################
Write-Host "`n=== Azure: Multicloud Interconnect circuit ===" -ForegroundColor Cyan
##############################################################################

$circuit = az network express-route show `
    --name $CircuitName --resource-group $CircuitRg `
    --subscription $AzureSubscription -o json | ConvertFrom-Json

if (-not $circuit) { throw "Circuit $CircuitName not found in resource group $CircuitRg." }

Write-Host ("  id          : {0}" -f $circuit.id)
Write-Host ("  sku         : {0} (tier {1})" -f $circuit.sku.name, $circuit.sku.tier)
Write-Host ("  provider    : {0} @ {1}, {2} Mbps" -f `
    $circuit.serviceProviderProperties.serviceProviderName, `
    $circuit.serviceProviderProperties.peeringLocation, `
    $circuit.serviceProviderProperties.bandwidthInMbps)
Write-Host ("  provisioned : {0} / {1}" -f $circuit.serviceProviderProvisioningState, $circuit.circuitProvisioningState)

if ($circuit.sku.tier -ne 'MultiCloud') {
    Write-Host "  [warn] expected SKU tier 'MultiCloud'; this may be a classic ExpressRoute circuit." -ForegroundColor Yellow
}
if ($circuit.serviceProviderProvisioningState -ne 'Provisioned') {
    Write-Host '  [FAIL] circuit is not Provisioned. Complete the activation-key exchange with GCP first.' -ForegroundColor Red
}

$existingConnections = @()
foreach ($p in $circuit.peerings) {
    Write-Host ("  peering     : {0} state={1} vlan={2} peerASN={3}" -f $p.name, $p.state, $p.vlanId, $p.peerASN)
    if ($p.connections) { $existingConnections += $p.connections }
}
if ($existingConnections.Count -gt 0) {
    Write-Host "  [FAIL] circuit already has $($existingConnections.Count) gateway connection(s); the preview limit is 1." -ForegroundColor Red
}
else {
    Write-Host '  [ok] no existing gateway connections - the single allowed slot is free.' -ForegroundColor Green
}

$result.azure = [ordered]@{
    circuitId                        = $circuit.id
    circuitName                      = $circuit.name
    resourceGroup                    = $CircuitRg
    peeringLocation                  = $circuit.serviceProviderProperties.peeringLocation
    bandwidthMbps                    = $circuit.serviceProviderProperties.bandwidthInMbps
    serviceProviderProvisioningState = $circuit.serviceProviderProvisioningState
    existingGatewayConnections       = $existingConnections.Count
}

##############################################################################
Write-Host "`n=== GCP: Partner Cross-Cloud Interconnect transports ===" -ForegroundColor Cyan
##############################################################################

$transports = @(gcloud network-connectivity transports list --region $GcpRegion `
    --project $GcpProject --format=json 2>$null | ConvertFrom-Json)

if (-not $transports -or $transports.Count -eq 0) {
    Write-Host "  [FAIL] no transports in $GcpProject / $GcpRegion." -ForegroundColor Red
}

foreach ($t in $transports) {
    $short = ($t.name -split '/')[-1]
    Write-Host ("  {0}  state={1}  bw={2}  profile={3}" -f $short, $t.state, $t.bandwidth, (($t.remoteProfile -split '/')[-1]))
    Write-Host ("      peeringNetwork: {0}" -f $t.peeringNetwork)
}

$pick = if ($TransportName) {
    $transports | Where-Object { ($_.name -split '/')[-1] -eq $TransportName } | Select-Object -First 1
}
elseif ($transports.Count -eq 1) { $transports[0] }

if ($pick) {
    $short = ($pick.name -split '/')[-1]
    if ($pick.state -ne 'ACTIVE') {
        Write-Host "  [FAIL] transport $short is '$($pick.state)', expected ACTIVE." -ForegroundColor Red
    }
    $result.gcp = [ordered]@{
        project        = $GcpProject
        region         = $GcpRegion
        transportName  = $short
        state          = $pick.state
        peeringNetwork = $pick.peeringNetwork
    }
}

##############################################################################
Write-Host "`n=== Result ===" -ForegroundColor Cyan
##############################################################################

$outFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'discovery.json'
$result | ConvertTo-Json -Depth 10 | Set-Content -Path $outFile -Encoding utf8
Write-Host "  written: $outFile"

if ($pick) {
    Write-Host "`nAdd this to terraform/terraform.tfvars:" -ForegroundColor Green
    Write-Host "  express_route_circuit_id      = `"$($circuit.id)`"" -ForegroundColor Green
    Write-Host "  gcp_transport_name            = `"$($result.gcp.transportName)`"" -ForegroundColor Green
    Write-Host "  gcp_transport_peering_network = `"$($result.gcp.peeringNetwork)`"" -ForegroundColor Green
}
elseif ($transports.Count -gt 1) {
    Write-Host "`nMultiple transports found - re-run with -TransportName to pick one." -ForegroundColor Yellow
}
Write-Host ''
