<#
.SYNOPSIS
    Validates the private Azure <-> GCP path over the multicloud interconnect.

.DESCRIPTION
    Checks the control plane on both sides (is the transport active, is the
    VPC peering up, are the remote prefixes actually being learned?) and then
    the data plane (can the VMs reach each other over private addresses?).

    Run after `terraform apply`.
#>
[CmdletBinding()]
param(
    [string]$GcpProject,
    [string]$AzureSubscription,
    [switch]$SkipDataPlane
)

$ErrorActionPreference = 'Stop'

$tfDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'terraform'
$tf    = terraform -chdir="$tfDir" output -json | ConvertFrom-Json

if (-not $tf.resource_names) {
    throw "Terraform output 'resource_names' is missing. Run 'terraform apply' with the current configuration first."
}

# Names and identity come from Terraform, never from hardcoded defaults.
$names = $tf.resource_names.value

if (-not $GcpProject)        { $GcpProject        = $tf.gcp_project_id.value }
if (-not $AzureSubscription) { $AzureSubscription = $tf.azure_subscription_id.value }
$gcpRegion = $tf.gcp_region.value

$azPrivate  = $tf.azure_vm_private_ip.value
$azPublic   = $tf.azure_vm_public_ip.value
$gcpPrivate = $tf.gcp_vm_private_ip.value
$gcpPublic  = $tf.gcp_vm_public_ip.value
$gcpUser    = $tf.vm_admin_usernames.value.gcp
$keyPath    = $tf.ssh_private_key_path.value

$interconnectBuilt = $tf.interconnect_built.value
$azureCidr      = $tf.cidrs.value.azure_supernet
$azureSpokeCidr = $tf.cidrs.value.azure_spoke
$gcpCidr        = $tf.cidrs.value.gcp_vpc

if (-not $interconnectBuilt) {
    Write-Host "`n*** DEMO MODE ***" -ForegroundColor Yellow
    Write-Host "create_interconnect = false, so the clouds are NOT joined." -ForegroundColor Yellow
    Write-Host "Every cross-cloud check below is EXPECTED to fail until you set" -ForegroundColor Yellow
    Write-Host "create_interconnect = true and re-run terraform apply.`n" -ForegroundColor Yellow
}

function Test-CidrContains {
    param([string]$Outer, [string]$Inner)
    $o = $Outer -split '/'; $i = $Inner -split '/'
    $outerLen = [int]$o[1]; $innerLen = [int]$i[1]
    if ($innerLen -lt $outerLen) { return $false }
    $toUInt = {
        param($ip)
        $b = ([ipaddress]$ip).GetAddressBytes()
        [array]::Reverse($b)
        [System.BitConverter]::ToUInt32($b, 0)
    }
    if ($outerLen -eq 0) { return $true }
    $shift = 32 - $outerLen
    return (((& $toUInt $o[0]) -shr $shift) -eq ((& $toUInt $i[0]) -shr $shift))
}

$failures = @()

##############################################################################
Write-Host "`n=== Control plane: Azure gateway learned routes ===" -ForegroundColor Cyan
##############################################################################

$rgName = $names.resource_group
$gwName = $names.er_gateway

$learned = az network vnet-gateway list-learned-routes `
    --name $gwName --resource-group $rgName `
    --subscription $AzureSubscription -o json 2>$null | ConvertFrom-Json

if ($learned -and $learned.value) {
    $learned.value |
        Select-Object network, nextHop, origin, asPath, sourcePeer |
        Format-Table -AutoSize | Out-String | Write-Host

    if ($learned.value.network | Where-Object { Test-CidrContains $gcpCidr $_ }) {
        Write-Host "  [ok] Azure is learning a prefix inside $gcpCidr from GCP." -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] Azure is NOT learning anything inside $gcpCidr." -ForegroundColor Red
        $failures += 'Azure gateway is not learning the GCP prefix'
    }
}
else {
    Write-Host "  [FAIL] no learned routes returned; the ExpressRoute connection may still be provisioning." -ForegroundColor Red
    $failures += 'No learned routes on the Azure gateway'
}

##############################################################################
Write-Host "`n=== Control plane: GCP transport ===" -ForegroundColor Cyan
##############################################################################

$transport = gcloud network-connectivity transports describe $names.gcp_transport `
    --region $gcpRegion --project $GcpProject --format=json 2>$null | ConvertFrom-Json

if ($transport) {
    Write-Host ("  state={0}  bandwidth={1}  peeringNetwork={2}" -f $transport.state, $transport.bandwidth, $transport.peeringNetwork)
    if ($transport.state -eq 'ACTIVE') {
        Write-Host '  [ok] transport is ACTIVE.' -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] transport state is '$($transport.state)', not ACTIVE." -ForegroundColor Red
        $failures += 'GCP transport is not ACTIVE'
    }
}
else {
    Write-Host "  [FAIL] transport $($names.gcp_transport) not found in $gcpRegion." -ForegroundColor Red
    $failures += 'GCP transport not found'
}

##############################################################################
Write-Host "`n=== Control plane: GCP VPC peering + imported routes ===" -ForegroundColor Cyan
##############################################################################

$peerings = (gcloud compute networks peerings list --network $names.gcp_vpc `
    --project $GcpProject --format=json 2>$null | ConvertFrom-Json).peerings
$peering = $peerings | Where-Object { $_.name -eq $names.gcp_peering }

if ($peering) {
    Write-Host ("  {0}: state={1} ({2})  import={3} export={4}" -f $peering.name, $peering.state, $peering.stateDetails, $peering.importCustomRoutes, $peering.exportCustomRoutes)
    if ($peering.state -eq 'ACTIVE') {
        Write-Host '  [ok] peering is ACTIVE.' -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] peering state is '$($peering.state)'." -ForegroundColor Red
        $failures += 'GCP VPC peering is not ACTIVE'
    }

    $imported = gcloud compute networks peerings list-routes $names.gcp_peering `
        --network $names.gcp_vpc --region $gcpRegion --direction INCOMING `
        --project $GcpProject --format=json 2>$null | ConvertFrom-Json

    if ($imported) {
        $imported | Select-Object destRange, type, nextHopRegion, priority, imported |
            Format-Table -AutoSize | Out-String | Write-Host
    }

    $spoke = $imported | Where-Object { $_.destRange -eq $azureSpokeCidr }
    $any   = $imported | Where-Object { $_.destRange -and (Test-CidrContains $azureCidr $_.destRange) }
    if ($spoke) {
        Write-Host "  [ok] GCP imports $azureSpokeCidr over the peering." -ForegroundColor Green
    }
    elseif ($any) {
        Write-Host "  [FAIL] GCP imports $($any.destRange -join ', ') but not the spoke prefix $azureSpokeCidr." -ForegroundColor Red
        $failures += 'GCP has not imported the Azure spoke prefix'
    }
    else {
        Write-Host "  [FAIL] GCP imports no prefix inside $azureCidr." -ForegroundColor Red
        $failures += 'GCP has not imported the Azure prefixes'
    }
}
else {
    Write-Host "  [FAIL] peering $($names.gcp_peering) not found on $($names.gcp_vpc)." -ForegroundColor Red
    $failures += 'GCP VPC peering not found'
}

##############################################################################
if (-not $SkipDataPlane) {
    Write-Host "`n=== Data plane: VM to VM over private addresses ===" -ForegroundColor Cyan

    # Terraform writes the key with inherited ACLs, which OpenSSH rejects as
    # "UNPROTECTED PRIVATE KEY FILE". Strip inheritance first.
    if (Test-Path $keyPath) {
        $winPath = (Resolve-Path $keyPath).Path
        icacls $winPath /inheritance:r /grant:r "$($env:USERNAME):(R)" | Out-Null
    }

    $sshOpts = @('-i', $keyPath, '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null', '-o', 'ConnectTimeout=15')

    # The Azure VM has a nightly auto-shutdown and also hosts the latency
    # collector. A deallocated VM otherwise surfaces as an SSH timeout that
    # looks exactly like an NSG, firewall or routing fault.
    $azVmState = az vm get-instance-view --name $names.azure_vm --resource-group $rgName `
        --subscription $AzureSubscription --query "instanceView.statuses[?starts_with(code,'PowerState/')].displayStatus | [0]" -o tsv 2>$null
    $gcpVmState = gcloud compute instances describe $names.gcp_vm --zone $names.gcp_zone `
        --project $GcpProject --format='value(status)' 2>$null
    $vmsUp = $true
    if ($azVmState -ne 'VM running') {
        Write-Host "  [FAIL] Azure VM $($names.azure_vm) is '$azVmState' (auto-shutdown?). Start it with:" -ForegroundColor Red
        Write-Host "         az vm start -g $rgName -n $($names.azure_vm) --subscription $AzureSubscription" -ForegroundColor Red
        $failures += "Azure VM is not running ($azVmState)"
        $vmsUp = $false
    }
    if ($gcpVmState -ne 'RUNNING') {
        Write-Host "  [FAIL] GCP VM $($names.gcp_vm) is '$gcpVmState'. Start it with:" -ForegroundColor Red
        Write-Host "         gcloud compute instances start $($names.gcp_vm) --zone $($names.gcp_zone) --project $GcpProject" -ForegroundColor Red
        $failures += "GCP VM is not running ($gcpVmState)"
        $vmsUp = $false
    }
    if (-not $vmsUp) { Write-Host '  skipping the VM-to-VM pings until both VMs are running.' -ForegroundColor Yellow }
}

if (-not $SkipDataPlane -and $vmsUp) {
    # Each remote command exits with the PING result, not the trailing probe:
    # the shell's exit code is its last command, and a traceroute or MTU probe
    # that "succeeds" would otherwise mask a 100% packet-loss ping.
    Write-Host "`n  Azure ($azPrivate) -> GCP ($gcpPrivate)" -ForegroundColor Yellow
    $out = & ssh @sshOpts "azureuser@$azPublic" "ping -c 4 -W 3 $gcpPrivate; rc=`$?; echo '--- MTU probe (1400) ---'; ping -M do -s 1372 -c 2 -W 3 $gcpPrivate || rc=1; exit `$rc" 2>&1
    $out | Write-Host
    if ($LASTEXITCODE -ne 0) { $failures += 'Azure -> GCP ping failed' }

    Write-Host "`n  GCP ($gcpPrivate) -> Azure ($azPrivate)" -ForegroundColor Yellow
    $out = & ssh @sshOpts "$gcpUser@$gcpPublic" "ping -c 4 -W 3 $azPrivate; rc=`$?; echo '--- traceroute ---'; traceroute -n -w 2 -m 8 $azPrivate; exit `$rc" 2>&1
    $out | Write-Host
    if ($LASTEXITCODE -ne 0) { $failures += 'GCP -> Azure ping failed' }
}

##############################################################################
if ($names.probe_enabled) {
    Write-Host "`n=== Latency probe ===" -ForegroundColor Cyan

    $cgState = az container show --name $names.probe_container_group `
        --resource-group $rgName --subscription $AzureSubscription `
        --query "containers[0].instanceView.currentState.state" -o tsv 2>$null

    if ($cgState -eq 'Running') {
        Write-Host "  [ok] hub prober $($names.probe_container_group) is running." -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] hub prober $($names.probe_container_group) is '$cgState', not Running." -ForegroundColor Red
        $failures += 'latency probe container group is not running'
    }

    $probeUrl = ($tf.probe_dashboard_url.value).TrimEnd('/')
    try {
        $summary = Invoke-RestMethod -Uri "$probeUrl/api/summary?window=15m" -TimeoutSec 20
        $reporting = @($summary.PSObject.Properties.Name)
        foreach ($v in $reporting) {
            Write-Host "  [ok] $v reporting ($($summary.$v.samples) samples in 15m)." -ForegroundColor Green
        }
        if ($reporting.Count -lt 2) {
            Write-Host "  [warn] only $($reporting.Count) vantage point(s) reporting; expected 2." -ForegroundColor Yellow
        }
    }
    catch {
        Write-Host "  [warn] collector unreachable at $probeUrl : $($_.Exception.Message)" -ForegroundColor Yellow
        if ($azVmState -and $azVmState -ne 'VM running') {
            Write-Host '         The collector runs on the Azure VM, which is not running - start it first.' -ForegroundColor Yellow
        }
    }
}

##############################################################################
Write-Host "`n=== Summary ===" -ForegroundColor Cyan
if ($failures.Count -eq 0) {
    Write-Host '  All checks passed - the private cross-cloud path is up.' -ForegroundColor Green
    exit 0
}
Write-Host "  $($failures.Count) check(s) failed:" -ForegroundColor Red
$failures | ForEach-Object { Write-Host "    - $_" -ForegroundColor Red }
exit 1
