// Azure Monitor: Log Analytics workspace, workspace-based Application Insights, and
// optionally an Azure Monitor Private Link Scope so telemetry never leaves the VNet.
//
// Classic Application Insights is retired, so this is workspace-based - the workspace is
// the store and App Insights is a view over it. One workspace, one component, one bill.
//
// The reason this is worth having is not JVM charts. It is that the cluster's own
// invariants - grid size agreeing across nodes, coherence state, heal restarts - become
// queryable and alertable instead of living in `docker logs` on whichever host you
// happened to ssh into.

param location string
param namePrefix string

@description('Days to retain. 30 is included; beyond that is charged per GB per month.')
@minValue(30)
@maxValue(730)
param retentionDays int = 90

@description('''Daily ingestion cap in GB. TAK messaging is chatty and Log Analytics bills
per GB ingested, so this is a guard rail rather than a nicety. -1 disables the cap, which
is how people get a surprise invoice.''')
param dailyCapGb int = 5

@description('''Route telemetry through an Azure Monitor Private Link Scope. Required when
the hosts have no outbound internet path - which is the default here.''')
param usePrivateLink bool = true

param peSubnetId string = ''
param vnetId string = ''

@description('''Private-only blocks ingestion and query over public networks for resources
in the scope. Correct for this build, but it also affects anything else in the VNet that
talks to Azure Monitor - check before setting it on a shared network.''')
@allowed([ 'Open', 'PrivateOnly' ])
param accessMode string = 'PrivateOnly'

param tags object = {}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${namePrefix}-LAW'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: retentionDays
    workspaceCapping: {
      dailyQuotaGb: dailyCapGb <= 0 ? json('-1') : json(string(dailyCapGb))
    }
    publicNetworkAccessForIngestion: usePrivateLink ? 'Disabled' : 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
    features: {
      disableLocalAuth: false
    }
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: '${namePrefix}-APPI'
  location: location
  tags: tags
  kind: 'java'
  properties: {
    Application_Type: 'other'
    WorkspaceResourceId: workspace.id
    IngestionMode: 'LogAnalytics'
    publicNetworkAccessForIngestion: usePrivateLink ? 'Disabled' : 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
    // Local auth stays on: the Java agent authenticates with the connection string.
    // Turning it off means every JVM needs a managed identity and an Entra token, which
    // is a larger change than it sounds inside a container.
    DisableLocalAuth: false
  }
}

// --- private link -----------------------------------------------------------

resource ampls 'Microsoft.Insights/privateLinkScopes@2021-07-01-preview' = if (usePrivateLink) {
  name: '${namePrefix}-AMPLS'
  location: 'global'
  tags: tags
  properties: {
    accessModeSettings: {
      ingestionAccessMode: accessMode
      queryAccessMode: 'Open'
    }
  }
}

resource scopedWorkspace 'Microsoft.Insights/privateLinkScopes/scopedResources@2021-07-01-preview' = if (usePrivateLink) {
  parent: ampls
  name: 'scoped-law'
  properties: { linkedResourceId: workspace.id }
}

resource scopedAppInsights 'Microsoft.Insights/privateLinkScopes/scopedResources@2021-07-01-preview' = if (usePrivateLink) {
  parent: ampls
  name: 'scoped-appi'
  properties: { linkedResourceId: appInsights.id }
}

// Azure Monitor needs five zones, not one. Missing any of them produces a deployment that
// looks healthy and silently sends nothing.
var monitorZones = [
  'privatelink.monitor.azure.com'
  'privatelink.oms.opinsights.azure.com'
  'privatelink.ods.opinsights.azure.com'
  'privatelink.agentsvc.azure-automation.net'
  'privatelink.blob.${environment().suffixes.storage}'
]

resource zones 'Microsoft.Network/privateDnsZones@2020-06-01' = [ for z in monitorZones: if (usePrivateLink) {
  name: z
  location: 'global'
  tags: tags
} ]

resource zoneLinks 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = [ for (z, i) in monitorZones: if (usePrivateLink) {
  name: '${z}/${namePrefix}-MONITOR-LINK'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnetId }
  }
  dependsOn: [ zones[i] ]
} ]

resource pe 'Microsoft.Network/privateEndpoints@2023-11-01' = if (usePrivateLink) {
  name: '${namePrefix}-MONITOR-PE'
  location: location
  tags: tags
  properties: {
    subnet: { id: peSubnetId }
    privateLinkServiceConnections: [
      {
        name: 'monitor'
        properties: {
          privateLinkServiceId: ampls.id
          groupIds: [ 'azuremonitor' ]
        }
      }
    ]
  }
}

resource peDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = if (usePrivateLink) {
  parent: pe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [ for (z, i) in monitorZones: {
      name: replace(z, '.', '-')
      properties: { privateDnsZoneId: zones[i].id }
    } ]
  }
  dependsOn: [ zoneLinks ]
}

output workspaceId string = workspace.id
output workspaceName string = workspace.name
output workspaceCustomerId string = workspace.properties.customerId
output appInsightsName string = appInsights.name
output appInsightsId string = appInsights.id
#disable-next-line outputs-should-not-contain-secrets
output appInsightsConnectionString string = appInsights.properties.ConnectionString
