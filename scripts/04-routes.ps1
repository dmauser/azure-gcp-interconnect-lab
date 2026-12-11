<#
.SYNOPSIS
    Dumps every routing table on both ends of the interconnect.

.DESCRIPTION
    A read-only diagnostic. Where 02-verify answers "is the path up?" with a
    pass/fail, this answers "what does each device actually believe?" and
    prints it, including the two views 02-verify never shows: what Azure
    ADVERTISES to GCP, and the BGP session state behind it.

    Sections:
      Azure  1. ExpressRoute gateway learned routes (what Azure received)
             2. BGP peer status (the sessions carrying them)
             3. Advertised routes per peer (what Azure sent)
             4. Effective routes on the VM NIC (what the data plane uses)
             5. ExpressRoute circuit route table (what the Microsoft edges hold)
      GCP    6. Partner Cross-Cloud Interconnect transport
             7. VPC peering to the transport and its custom-route settings
             8. Routes imported/exported over that peering
             9. VPC routing table (what the subnet uses)
      Guest 10. Kernel routing table on both VMs (-IncludeGuest)

    Every section is independent. One failing section prints a warning and the
    rest still run, because a half-broken path is exactly when you need this.

.PARAMETER IncludeGuest
    Also SSH to both VMs and print their kernel routing tables.

.PARAMETER OutFile
    Also write the full transcript to a file.

.PARAMETER Json
    Emit one JSON object with every section instead of formatted tables.

.EXAMPLE
    pwsh scripts/04-routes.ps1

.EXAMPLE
    pwsh scripts/04-routes.ps1 -IncludeGuest -OutFile routes.txt

.EXAMPLE
    pwsh scripts/04-routes.ps1 -Json | ConvertFrom-Json
#>
[CmdletBinding()]
param(
    [string]$GcpProject,
    [string]$AzureSubscription,
    [switch]$IncludeGuest,
    [string]$OutFile,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$tfDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'terraform'
$tf    = terraform -chdir="$tfDir" output -json | ConvertFrom-Json

if (-not $tf.resource_names) {
    throw "Terraform output 'resource_names' is missing. Run 'terraform apply' with the current configuration first."
}

$names = $tf.resource_names.value

if (-not $GcpProject)        { $GcpProject        = $tf.gcp_project_id.value }
$gcpRegion = $tf.gcp_region.value
if (-not $AzureSubscription) { $AzureSubscription = $tf.azure_subscription_id.value }

$rgName  = $names.resource_group
$gwName  = $names.er_gateway
$nicName = "nic-$($names.prefix)-vm"

# Collected for -Json. Each key is filled in by its section, or left null if
# that section could not be read.
$data = [ordered]@{
    learnedRoutes   = $null
    bgpPeers        = $null
    advertisedRoutes= $null
    nicEffective    = $null
    circuitRoutes   = $null
    gcpTransport    = $null
    gcpPeering      = $null
    gcpPeeringRoutes= $null
    gcpVpcRoutes    = $null
    guestRoutes     = $null
}

if ($Json) { $InformationPreference = 'SilentlyContinue' }

function Write-Section {
    param([string]$Text)
    if ($Json) { return }
    Write-Host ''
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}

function Write-Note {
    param([string]$Text, [string]$Color = 'DarkGray')
    if ($Json) { return }
    Write-Host "  $Text" -ForegroundColor $Color
}

function Show-Table {
    param($Rows, [string[]]$Properties)
    if ($Json) { return }
    if (-not $Rows -or @($Rows).Count -eq 0) {
        Write-Note '(empty)' 'Yellow'
        return
    }
    $Rows | Select-Object $Properties | Format-Table -AutoSize | Out-String | Write-Host
}

if ($OutFile) { Start-Transcript -Path $OutFile -Force | Out-Null }

try {
    if (-not $Json) {
        Write-Host ''
        Write-Host "Routing dump  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor White
        Write-Host "  gateway : $gwName ($rgName)"
        Write-Host "  gcp     : project $GcpProject, VPC $($names.gcp_vpc)"
    }

    ##########################################################################
    Write-Section 'Azure 1/5  ExpressRoute gateway - LEARNED routes (inbound)'
    ##########################################################################
    try {
        $learned = (az network vnet-gateway list-learned-routes `
                --name $gwName --resource-group $rgName `
                --subscription $AzureSubscription -o json 2>$null | ConvertFrom-Json).value
        $data.learnedRoutes = $learned
        Show-Table $learned @('network', 'origin', 'asPath', 'sourcePeer', 'nextHop', 'weight')
        Write-Note 'origin Network = local VNet prefix; origin EBgp = learned across the interconnect.'
    }
    catch {
        Write-Note "could not read learned routes: $($_.Exception.Message)" 'Yellow'
    }

    ##########################################################################
    Write-Section 'Azure 2/5  BGP peer status'
    ##########################################################################
    $peers = @()
    try {
        $peers = (az network vnet-gateway list-bgp-peer-status `
                --name $gwName --resource-group $rgName `
                --subscription $AzureSubscription -o json 2>$null | ConvertFrom-Json).value
        $data.bgpPeers = $peers
        Show-Table $peers @('neighbor', 'asn', 'state', 'connectedDuration', 'routesReceived', 'messagesSent', 'messagesReceived')
        Write-Note 'A short connectedDuration means the session recently re-established.'
    }
    catch {
        Write-Note "could not read BGP peer status: $($_.Exception.Message)" 'Yellow'
    }

    ##########################################################################
    Write-Section 'Azure 3/5  ExpressRoute gateway - ADVERTISED routes (outbound)'
    ##########################################################################
    # The direction 02-verify never checks. If GCP cannot reach the Azure
    # spoke, the cause is almost always that the spoke prefix is missing here,
    # which means gateway transit on the hub/spoke peering is not set up.
    $advertised = [ordered]@{}
    $remotePeers = @($peers | Where-Object { $_.state -eq 'Connected' -and $_.neighbor } | Select-Object -ExpandProperty neighbor)
    if (-not $remotePeers) { Write-Note 'no connected BGP peers, skipping.' 'Yellow' }

    foreach ($peer in $remotePeers) {
        if (-not $Json) { Write-Host "  peer $peer" -ForegroundColor Yellow }
        try {
            $adv = (az network vnet-gateway list-advertised-routes `
                    --name $gwName --resource-group $rgName `
                    --subscription $AzureSubscription --peer $peer -o json 2>$null | ConvertFrom-Json).value
            $advertised[$peer] = $adv
            Show-Table $adv @('network', 'origin', 'asPath', 'nextHop')
        }
        catch {
            Write-Note "could not read advertised routes for ${peer}: $($_.Exception.Message)" 'Yellow'
        }
    }
    $data.advertisedRoutes = $advertised

    ##########################################################################
    Write-Section 'Azure 4/5  Effective routes on the VM NIC (data plane)'
    ##########################################################################
    # Learned routes are the gateway's view. This is what the VM's traffic
    # actually follows, after peering, NSGs and system routes are applied.
    try {
        $effOut = @(az network nic show-effective-route-table `
                --name $nicName --resource-group $rgName `
                --subscription $AzureSubscription -o json 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $msg = ($effOut | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | Select-Object -First 1)
            if ("$msg" -match 'NicMustBeAttachedToRunningVm') {
                throw 'the Azure VM is not running (auto-shutdown?). Start it with az vm start, then re-run.'
            }
            throw "$msg"
        }
        $eff = (($effOut | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n" | ConvertFrom-Json).value
        $data.nicEffective = $eff
        $rows = $eff | ForEach-Object {
            [pscustomobject]@{
                source    = $_.source
                state     = $_.state
                addressPrefix = ($_.addressPrefix -join ',')
                nextHopType   = $_.nextHopType
                nextHopIp     = ($_.nextHopIpAddress -join ',')
            }
        }
        Show-Table $rows @('source', 'state', 'addressPrefix', 'nextHopType', 'nextHopIp')
        Write-Note 'nextHopType VirtualNetworkGateway on the GCP prefix is the one that matters.'
    }
    catch {
        Write-Note "could not read effective routes for ${nicName}: $($_.Exception.Message)" 'Yellow'
    }
    ##########################################################################
    Write-Section 'Azure 5/5  ExpressRoute circuit route table (Microsoft edges)'
    ##########################################################################
    # The portal's circuit "Routes" blade. A MultiCloud circuit has no
    # AzurePrivatePeering, so `az network express-route list-route-tables`
    # fails with ExpressRouteBgpPeeringNotFound. The blade instead calls the
    # circuit-level POST .../routeTable action (async, 202 + Location). Each
    # call answers from ONE Microsoft edge picked by the platform - the request
    # body is ignored - so sample it a few times and merge the unique rows.
    try {
        $circuitId = $tf.express_route_circuit_id.value
        if (-not $circuitId) { throw 'Terraform output express_route_circuit_id is empty.' }
        $token = az account get-access-token --subscription $AzureSubscription --query accessToken -o tsv 2>$null
        if (-not $token) { throw 'could not get an ARM access token.' }
        $hdr = @{ Authorization = "Bearer $token" }
        $uri = "https://management.azure.com$circuitId/routeTable?api-version=2026-05-01"
        $seen = [ordered]@{}
        foreach ($i in 1..6) {
            $r = Invoke-WebRequest -Method Post -Uri $uri -Headers $hdr -ContentType 'application/json' -Body '{}' -SkipHttpErrorCheck
            if ($r.StatusCode -ne 202) { throw "routeTable returned HTTP $($r.StatusCode): $($r.Content)" }
            $loc = [string]$r.Headers.Location
            $deadline = (Get-Date).AddSeconds(60)
            do {
                Start-Sleep -Seconds 2
                $x = Invoke-WebRequest -Uri $loc -Headers $hdr -SkipHttpErrorCheck
            } while ($x.StatusCode -eq 202 -and (Get-Date) -lt $deadline)
            if ($x.StatusCode -ne 200) { throw "routeTable result returned HTTP $($x.StatusCode)" }
            foreach ($route in ($x.Content | ConvertFrom-Json).value) {
                $seen["$($route.network)|$($route.nextHop)"] = [pscustomobject]@{ network = $route.network; nextHop = $route.nextHop }
            }
        }
        $circuitRows = @($seen.Values | Sort-Object network, nextHop)
        $data.circuitRoutes = $circuitRows
        Show-Table $circuitRows @('network', 'nextHop')
        Write-Note 'Merged from 6 samples, one Microsoft edge each. GCP prefixes point across the interconnect links,'
        Write-Note 'Azure prefixes at the ER gateway instances in GatewaySubnet. A link missing from one run can just be sampling.'
    }
    catch {
        Write-Note "could not read the circuit route table: $($_.Exception.Message)" 'Yellow'
    }

    ##########################################################################
    Write-Section 'GCP 1/4  Partner Cross-Cloud Interconnect transport'
    ##########################################################################
    try {
        $t = gcloud network-connectivity transports describe $names.gcp_transport `
                --region $gcpRegion --project $GcpProject --format=json 2>$null | ConvertFrom-Json
        $data.gcpTransport = $t
        if ($t) {
            Show-Table @([pscustomobject]@{
                    name           = ($t.name -split '/')[-1]
                    state          = $t.state
                    bandwidth      = $t.bandwidth
                    remoteProfile  = ($t.remoteProfile -split '/')[-1]
                    advertised     = ($t.advertisedRoutes -join ', ')
                    peeringNetwork = $t.peeringNetwork
                }) @('name', 'state', 'bandwidth', 'remoteProfile', 'advertised', 'peeringNetwork')
            Write-Note 'advertisedRoutes is what GCP sends to Azure, on top of anything exported over the peering.'
        }
        else { Write-Note "transport $($names.gcp_transport) not found." 'Yellow' }
    }
    catch {
        Write-Note "could not read the transport: $($_.Exception.Message)" 'Yellow'
    }

    ##########################################################################
    Write-Section 'GCP 2/4  VPC peering to the transport'
    ##########################################################################
    try {
        $p = (gcloud compute networks peerings list --network $names.gcp_vpc `
                --project $GcpProject --format=json 2>$null | ConvertFrom-Json).peerings
        $data.gcpPeering = $p
        Show-Table $p @('name', 'state', 'stateDetails', 'importCustomRoutes', 'exportCustomRoutes', 'stackType')
        Write-Note 'importCustomRoutes must be true, or the Azure prefixes never reach the VPC.'
    }
    catch {
        Write-Note "could not read the VPC peering: $($_.Exception.Message)" 'Yellow'
    }

    ##########################################################################
    Write-Section 'GCP 3/4  Routes over the peering (INCOMING = from Azure, OUTGOING = to Azure)'
    ##########################################################################
    $pr = [ordered]@{}
    foreach ($dir in @('INCOMING', 'OUTGOING')) {
        try {
            $rows = gcloud compute networks peerings list-routes $names.gcp_peering `
                    --network $names.gcp_vpc --region $gcpRegion --direction $dir `
                    --project $GcpProject --format=json 2>$null | ConvertFrom-Json
            $pr[$dir] = $rows
            if (-not $Json) { Write-Host "  $dir" -ForegroundColor Yellow }
            Show-Table $rows @('destRange', 'type', 'nextHopRegion', 'priority', 'imported')
        }
        catch {
            Write-Note "could not read $dir peering routes: $($_.Exception.Message)" 'Yellow'
        }
    }
    $data.gcpPeeringRoutes = $pr
    Write-Note 'imported=false on an INCOMING row means GCP received it but did not install it.'

    ##########################################################################
    Write-Section 'GCP 4/4  VPC routing table'
    ##########################################################################
    try {
        $vr = gcloud compute routes list --filter="network~/$($names.gcp_vpc)$" `
                --project $GcpProject --format=json 2>$null | ConvertFrom-Json
        $data.gcpVpcRoutes = $vr
        $rows = $vr | ForEach-Object {
            [pscustomobject]@{
                name      = $_.name
                destRange = $_.destRange
                priority  = $_.priority
                nextHop   = (@($_.nextHopGateway, $_.nextHopPeering, $_.nextHopNetwork, $_.nextHopIp) | Where-Object { $_ } | Select-Object -First 1) -replace '^.*/', ''
            }
        }
        Show-Table $rows @('name', 'destRange', 'priority', 'nextHop')
        Write-Note 'Lists static and subnet routes only. Peering-imported dynamic routes appear in section 3.'
    }
    catch {
        Write-Note "could not read VPC routes: $($_.Exception.Message)" 'Yellow'
    }

    ##########################################################################
    if ($IncludeGuest) {
        Write-Section 'Guest  kernel routing tables'
        ##########################################################################
        $keyPath = $tf.ssh_private_key_path.value
        if (Test-Path $keyPath) {
            $winPath = (Resolve-Path $keyPath).Path
            icacls $winPath /inheritance:r /grant:r "$($env:USERNAME):(R)" | Out-Null
        }
        $sshOpts = @('-i', $keyPath, '-o', 'StrictHostKeyChecking=no',
                     '-o', 'UserKnownHostsFile=/dev/null', '-o', 'ConnectTimeout=15')
        $guest = [ordered]@{}
        foreach ($t in @(
                @{ Name = 'azure'; User = 'azureuser'; Host = $tf.azure_vm_public_ip.value },
                @{ Name = 'gcp';   User = $tf.vm_admin_usernames.value.gcp; Host = $tf.gcp_vm_public_ip.value })) {
            if (-not $t.Host) { continue }
            if (-not $Json) { Write-Host "  $($t.Name) VM ($($t.Host))" -ForegroundColor Yellow }
            $out = & ssh @sshOpts "$($t.User)@$($t.Host)" 'ip route show; echo "--- mtu ---"; ip link show | grep -E "^[0-9]+: (eth|ens)"' 2>&1
            $guest[$t.Name] = $out
            if (-not $Json) { $out | ForEach-Object { Write-Host "    $_" } }
        }
        $data.guestRoutes = $guest
    }

    if ($Json) { $data | ConvertTo-Json -Depth 12 }
}
finally {
    if ($OutFile) {
        Stop-Transcript | Out-Null

        # Start-Transcript wraps the output in a header/footer banner that records the
        # local username, machine name and full command line. These dumps get pasted
        # into bug reports, so strip the banners and leave only the routing output -
        # this also matches what 04-routes.sh writes via tee.
        $content = @(Get-Content -LiteralPath $OutFile)
        $banners = @(0..($content.Count - 1) | Where-Object { $content[$_] -match '^\*{10,}$' })
        if ($banners.Count -ge 2) {
            $first = $banners[1] + 1
            $last  = if ($banners.Count -ge 3) { $banners[2] - 1 } else { $content.Count - 1 }
            $body  = if ($last -ge $first) { $content[$first..$last] } else { @() }
            while ($body.Count -and [string]::IsNullOrWhiteSpace($body[0]))  { $body = $body[1..($body.Count - 1)] }
            while ($body.Count -and [string]::IsNullOrWhiteSpace($body[-1])) { $body = $body[0..($body.Count - 2)] }
            Set-Content -LiteralPath $OutFile -Value $body
        }
    }
}
