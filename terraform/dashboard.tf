##############################################################################
# Interconnect dashboard - Azure Monitor Workbook
#
# One page that answers "is the interconnect healthy, and if not, which layer
# broke?" without running 02-verify or 04-routes:
#
#   1. Data plane    Connection Monitor: status, RTT, loss, jitter, and the
#                    traceroute path (a path change is how asymmetric routing
#                    or a failover first shows up).
#   2. Control plane ExpressRoute gateway platform metrics: routes learned from
#                    / advertised to each BGP peer, route churn, throughput,
#                    CPU. Losing gcp_vpc_cidr here explains a data-plane
#                    failure before anyone opens a shell.
#   3. Interconnect  ExpressRoute circuit and connection metrics: bits in/out
#                    on the Multicloud Interconnect itself and QoS drops, which
#                    is where the provisioned bandwidth cap shows up. Only when a
#                    circuit is known (and, for the connection, attached).
#   4. Traffic       Traffic Analytics flows to/from the GCP VPC. Only included
#                    when flow logs and Traffic Analytics are both enabled,
#                    because the NTANetAnalytics table does not exist otherwise.
#
# Workbooks are free; every panel reads data the lab already collects, so this
# adds no ingestion cost. It is gated on enable_observability because every
# log panel needs the workspace.
#
# The workbook JSON is built with jsonencode rather than a template file so the
# optional traffic section can be concat()'d in, and so no string here needs
# escaping. Workbook parameters such as {TimeRange} are plain braces and pass
# through HCL untouched; only a dollar or percent sign before a brace would be
# interpreted as interpolation.
##############################################################################

locals {
  dashboard_enabled = var.enable_observability
  dashboard_traffic = local.flow_logs == 1 && var.enable_traffic_analytics

  workspace_resource_type  = "microsoft.operationalinsights/workspaces"
  gateway_resource_type    = "microsoft.network/virtualnetworkgateways"
  circuit_resource_type    = "microsoft.network/expressroutecircuits"
  connection_resource_type = "microsoft.network/connections"

  wb_circuit_id    = local.circuit_id
  wb_connection_id = one(azurerm_virtual_network_gateway_connection.ergw[*].id)

  # Workbook metric aggregation codes: 1 = Sum, 3 = Max, 4 = Average.
  wb_sum = 1
  wb_max = 3
  wb_avg = 4

  wb_default_range_ms = 86400000

  wb_header = {
    type = 1
    name = "header"
    content = {
      # Paragraphs joined by a blank line. Not compact(): it would also strip
      # the separators and collapse the markdown into one paragraph.
      json = join("\n\n", [for p in [
        "## Azure <-> GCP Interconnect - ${var.prefix}",
        "Azure VM `${azurerm_linux_virtual_machine.vm.name}` (${var.azure_location}) -> hub ExpressRoute gateway `${azurerm_virtual_network_gateway.ergw.name}` (${var.azure_hub_location}) -> Multicloud Interconnect -> Partner Cross-Cloud Interconnect transport -> VPC peering -> GCE VM `${google_compute_instance.vm.network_interface[0].network_ip}` (${var.gcp_zone}).",
        "Empty charts usually mean the Azure VM is deallocated by auto-shutdown: Connection Monitor probes from that VM, so no VM means no samples.",
        var.enable_latency_probe ? "Hub-vantage latency (beside the gateway) lives on the probe dashboard: http://${azurerm_public_ip.vm.ip_address}:${var.probe_dashboard_port}/" : null,
      ] : p if p != null])
    }
  }

  wb_params = {
    type = 9
    name = "parameters"
    content = {
      version      = "KqlParameterItem/1.0"
      style        = "pills"
      queryType    = 0
      resourceType = local.workspace_resource_type
      parameters = [
        {
          id         = "6f0c2d44-1c1e-4b8e-9a53-3b8f8f1f7a01"
          version    = "KqlParameterItem/1.0"
          name       = "TimeRange"
          label      = "Time range"
          type       = 4
          isRequired = true
          value      = { durationMs = local.wb_default_range_ms }
          typeSettings = {
            allowCustom = true
            selectableValues = [
              { durationMs = 3600000 },
              { durationMs = 21600000 },
              { durationMs = 86400000 },
              { durationMs = 259200000 },
              { durationMs = 604800000 },
            ]
          }
        },
      ]
    }
  }

  wb_section = {
    for k, v in {
      data         = "### 1. Data plane - Connection Monitor (Azure VM -> GCP VM private IP)"
      control      = "### 2. Control plane - ExpressRoute gateway"
      interconnect = "### 3. Interconnect - ExpressRoute circuit and connection (QoS drops appear when traffic exceeds the circuit bandwidth)"
      traffic      = "### 4. Traffic - flows between the spoke and the GCP VPC (Traffic Analytics)"
      } : k => {
      type    = 1
      name    = "section-${k}"
      content = { json = v }
    }
  }

  # --- Data plane ------------------------------------------------------------

  # one()/coalesce() rather than [0]: locals are evaluated even when
  # enable_observability = false and the monitor has zero instances.
  wb_cm_name   = lower(coalesce(one(azurerm_network_connection_monitor.cross_cloud[*].name), "none"))
  wb_cm_filter = "where tolower(ConnectionMonitorResourceId) endswith '/${local.wb_cm_name}'"
  wb_cm_table  = "NWConnectionMonitorTestResult | ${local.wb_cm_filter}"

  wb_log_queries = [
    {
      name  = "cm-status"
      title = "Current status per test"
      width = "100"
      viz   = "table"
      query = <<-KQL
        ${local.wb_cm_table}
        | where TimeGenerated {TimeRange}
        | summarize arg_max(TimeGenerated, TestResult),
                    AvgRttMs  = round(avg(todouble(AvgRoundTripTimeMs)), 2),
                    P95RttMs  = round(percentile(todouble(AvgRoundTripTimeMs), 95), 2),
                    LossPct   = round(100.0 * sum(toint(ChecksFailed)) / max_of(sum(toint(ChecksTotal)), 1), 2)
                    by Test = TestConfigurationName, Protocol
        | project Test, Protocol, Status = TestResult, AvgRttMs, P95RttMs, LossPct, LastSample = TimeGenerated
      KQL
    },
    {
      name  = "cm-rtt"
      title = "Average round-trip time (ms)"
      width = "50"
      viz   = "timechart"
      query = <<-KQL
        ${local.wb_cm_table}
        | where TimeGenerated {TimeRange}
        | summarize RttMs = avg(todouble(AvgRoundTripTimeMs)) by bin(TimeGenerated, {TimeRange:grain}), TestConfigurationName
      KQL
    },
    {
      name  = "cm-loss"
      title = "Failed checks (%)"
      width = "50"
      viz   = "timechart"
      query = <<-KQL
        ${local.wb_cm_table}
        | where TimeGenerated {TimeRange}
        | summarize LossPct = 100.0 * sum(toint(ChecksFailed)) / max_of(sum(toint(ChecksTotal)), 1)
                    by bin(TimeGenerated, {TimeRange:grain}), TestConfigurationName
      KQL
    },
    {
      name  = "cm-jitter"
      title = "ICMP jitter (ms)"
      width = "50"
      viz   = "timechart"
      query = <<-KQL
        ${local.wb_cm_table}
        | where TimeGenerated {TimeRange} and Protocol == "ICMP"
        | extend Jitter = todouble(JitterMs)
        | where isnotnull(Jitter)
        | summarize JitterMs = avg(Jitter) by bin(TimeGenerated, {TimeRange:grain})
      KQL
    },
    {
      # DistinctPaths counts hop lists seen in the window. Several is normal -
      # the ExpressRoute gateway runs multiple instances and traceroute lands
      # on different ones - so watch for a change in the path, not the count
      # itself: a new next hop is how an MSEE failover or asymmetric routing
      # first shows up.
      name  = "cm-path"
      title = "Traceroute path (latest) and distinct paths seen in range"
      width = "50"
      viz   = "table"
      query = <<-KQL
        NWConnectionMonitorPathResult
        | where TimeGenerated {TimeRange}
        | ${local.wb_cm_filter}
        | summarize arg_max(TimeGenerated, HopAddresses, PathTestResult),
                    DistinctPaths = dcount(HopAddresses)
                    by Test = TestConfigurationName
        | extend Path = strcat_array(parse_json(HopAddresses), "  ->  ")
        | project Test, Result = PathTestResult, DistinctPaths, Path, LastSample = TimeGenerated
      KQL
    },
  ]

  # --- Control plane ---------------------------------------------------------

  wb_gateway_metrics = [
    {
      name   = "gw-routes-learned"
      title  = "Routes learned from peer (by BGP peer)"
      metric = "ExpressRouteGatewayCountOfRoutesLearnedFromPeer"
      agg    = local.wb_max
      split  = "BgpPeerAddress"
    },
    {
      name   = "gw-routes-advertised"
      title  = "Routes advertised to peer (by BGP peer)"
      metric = "ExpressRouteGatewayCountOfRoutesAdvertisedToPeer"
      agg    = local.wb_max
      split  = "BgpPeerAddress"
    },
    {
      name   = "gw-route-churn"
      title  = "Route changes (churn)"
      metric = "ExpressRouteGatewayFrequencyOfRoutesChanged"
      agg    = local.wb_sum
      split  = null
    },
    {
      name   = "gw-bps"
      title  = "Bits received per second"
      metric = "ExpressRouteGatewayBitsPerSecond"
      agg    = local.wb_avg
      split  = null
    },
    {
      name   = "gw-cpu"
      title  = "Gateway CPU (%)"
      metric = "ExpressRouteGatewayCpuUtilization"
      agg    = local.wb_avg
      split  = "roleInstance"
    },
    {
      name   = "gw-flows"
      title  = "Active flows"
      metric = "ExpressRouteGatewayActiveFlows"
      agg    = local.wb_avg
      split  = null
    },
  ]

  # --- Interconnect ----------------------------------------------------------

  # The circuit exposes MultiCloud* throughput and per-device QoS drops, the
  # connection plain BitsIn/Out. QoS drops are the signal that traffic hit the
  # provisioned bandwidth (interconnect_bandwidth_mbps). The GCP side of the
  # transport reports to Cloud Monitoring, which a workbook cannot read.
  # A for-filter rather than cond ? [] : [...]: the two branches of a
  # conditional must have the same tuple type, and an empty tuple does not.
  wb_interconnect_metrics = [for m in [
    {
      name    = "erc-bps"
      title   = "Circuit throughput (Multicloud bits in / out per second)"
      metrics = ["MultiCloudBitsInPerSecond", "MultiCloudBitsOutPerSecond"]
      agg     = local.wb_avg
      rtype   = local.circuit_resource_type
      rid     = local.wb_circuit_id
    },
    {
      name    = "erc-qos-drops"
      title   = "Circuit QoS drops (bits in / out per second) - non-zero means the bandwidth cap is hit"
      metrics = ["PerDeviceQosDropBitsInPerSecond", "PerDeviceQosDropBitsOutPerSecond"]
      agg     = local.wb_max
      rtype   = local.circuit_resource_type
      rid     = local.wb_circuit_id
    },
    {
      name    = "conn-bps"
      title   = "Gateway connection throughput (bits in / out per second)"
      metrics = ["BitsInPerSecond", "BitsOutPerSecond"]
      agg     = local.wb_avg
      rtype   = local.connection_resource_type
      rid     = local.wb_connection_id
    },
  ] : m if m.rid != null]

  # --- Traffic (optional) ----------------------------------------------------

  wb_gcp_match = "(ipv4_is_in_range(SrcIp, '${var.gcp_vpc_cidr}') or ipv4_is_in_range(DestIp, '${var.gcp_vpc_cidr}'))"

  wb_traffic_queries = [
    {
      name  = "ta-bytes"
      title = "Bytes to/from the GCP VPC"
      width = "50"
      viz   = "timechart"
      query = <<-KQL
        NTANetAnalytics
        | where TimeGenerated {TimeRange} and SubType == "FlowLog"
        | where ${local.wb_gcp_match}
        | extend Direction = iff(ipv4_is_in_range(DestIp, '${var.gcp_vpc_cidr}'), "Azure -> GCP", "GCP -> Azure")
        | summarize Bytes = sum(BytesSrcToDest + BytesDestToSrc) by bin(TimeGenerated, {TimeRange:grain}), Direction
      KQL
    },
    {
      name  = "ta-top"
      title = "Top flows to/from the GCP VPC"
      width = "50"
      viz   = "table"
      query = <<-KQL
        NTANetAnalytics
        | where TimeGenerated {TimeRange} and SubType == "FlowLog"
        | where ${local.wb_gcp_match}
        | summarize Bytes = sum(BytesSrcToDest + BytesDestToSrc),
                    Flows = sum(AllowedInFlows + AllowedOutFlows + DeniedInFlows + DeniedOutFlows)
                    by SrcIp, DestIp, DestPort, L4Protocol, FlowStatus
        | top 20 by Bytes
      KQL
    },
  ]

  wb_log_item = {
    for q in concat(local.wb_log_queries, [for t in local.wb_traffic_queries : t if local.dashboard_traffic]) : q.name => {
      type        = 3
      name        = q.name
      customWidth = q.width
      content = {
        version                  = "KqlItem/1.0"
        title                    = q.title
        query                    = trimspace(q.query)
        size                     = 0
        timeContextFromParameter = "TimeRange"
        queryType                = 0
        resourceType             = local.workspace_resource_type
        crossComponentResources  = [one(azurerm_log_analytics_workspace.lab[*].id)]
        visualization            = q.viz
        noDataMessage            = "No samples in range - is vm-${var.prefix}-azure running?"
      }
    }
  }

  wb_metric_item = {
    for m in local.wb_gateway_metrics : m.name => {
      type        = 10
      name        = m.name
      customWidth = "50"
      content = {
        version                  = "MetricsItem/2.0"
        title                    = m.title
        size                     = 0
        chartType                = 2
        resourceType             = local.gateway_resource_type
        metricScope              = 0
        resourceIds              = [azurerm_virtual_network_gateway.ergw.id]
        timeContextFromParameter = "TimeRange"
        timeContext              = { durationMs = local.wb_default_range_ms }
        metrics = [merge(
          {
            namespace   = local.gateway_resource_type
            metric      = "${local.gateway_resource_type}--${m.metric}"
            aggregation = m.agg
          },
          m.split == null ? {} : { splitBy = m.split },
        )]
      }
    }
  }

  wb_interconnect_item = {
    for m in local.wb_interconnect_metrics : m.name => {
      type        = 10
      name        = m.name
      customWidth = "50"
      content = {
        version                  = "MetricsItem/2.0"
        title                    = m.title
        size                     = 0
        chartType                = 2
        resourceType             = m.rtype
        metricScope              = 0
        resourceIds              = [m.rid]
        timeContextFromParameter = "TimeRange"
        timeContext              = { durationMs = local.wb_default_range_ms }
        metrics = [for metric in m.metrics : {
          namespace   = m.rtype
          metric      = "${m.rtype}--${metric}"
          aggregation = m.agg
        }]
      }
    }
  }

  workbook = {
    version = "Notebook/1.0"
    items = concat(
      [local.wb_header, local.wb_params, local.wb_section.data],
      [for q in local.wb_log_queries : local.wb_log_item[q.name]],
      [local.wb_section.control],
      [for m in local.wb_gateway_metrics : local.wb_metric_item[m.name]],
      [for i in concat(
        [local.wb_section.interconnect],
        [for m in local.wb_interconnect_metrics : local.wb_interconnect_item[m.name]],
      ) : i if length(local.wb_interconnect_metrics) > 0],
      local.dashboard_traffic ? concat(
        [local.wb_section.traffic],
        [for q in local.wb_traffic_queries : local.wb_log_item[q.name] if local.dashboard_traffic],
      ) : [],
    )
    isLocked            = false
    fallbackResourceIds = [lower(coalesce(one(azurerm_log_analytics_workspace.lab[*].id), "none"))]
  }
}

resource "azurerm_application_insights_workbook" "interconnect" {
  count = local.dashboard_enabled ? 1 : 0

  # Workbook names must be GUIDs. uuidv5 keeps it stable across applies without
  # another random resource in state.
  name                = uuidv5("url", "${azurerm_resource_group.lab.id}/workbooks/${var.prefix}-interconnect")
  resource_group_name = azurerm_resource_group.lab.name
  location            = var.azure_location
  display_name        = "${var.prefix} - Azure <-> GCP interconnect"

  # Pinning the source to the workspace makes it appear under the workspace's
  # Workbooks blade as well as the resource group. The API lowercases it.
  source_id = lower(one(azurerm_log_analytics_workspace.lab[*].id))
  data_json = jsonencode(local.workbook)
  tags      = local.tags
}
