// Azure Monitor Agent on the VMs, plus the data collection rule that tells it what to send.
//
// This is the host-level half: syslog and performance counters. The application half is the
// Application Insights Java agent inside the TAK containers, which Ansible configures.
// Both land in the same workspace, so a grid-size alert and a disk-full alert are one query
// away from each other.

param location string
param namePrefix string
param workspaceId string

@description('Names of VMs already deployed in this resource group.')
param vmNames array

param tags object = {}

resource dcr 'Microsoft.Insights/dataCollectionRules@2022-06-01' = {
  name: '${namePrefix}-HOSTS-DCR'
  location: location
  tags: tags
  kind: 'Linux'
  properties: {
    dataSources: {
      syslog: [
        {
          name: 'syslog'
          streams: [ 'Microsoft-Syslog' ]
          // daemon carries systemd units - tak-overlay, tak-heal, tak-cluster-key.
          // local0 is where we point HAProxy and tak-coherence.
          facilityNames: [ 'auth', 'authpriv', 'cron', 'daemon', 'kern', 'local0', 'syslog', 'user' ]
          logLevels: [ 'Warning', 'Error', 'Critical', 'Alert', 'Emergency' ]
        }
      ]
      performanceCounters: [
        {
          name: 'perf'
          streams: [ 'Microsoft-Perf' ]
          samplingFrequencyInSeconds: 60
          counterSpecifiers: [
            'Processor(*)\\% Processor Time'
            'Memory(*)\\% Used Memory'
            'Memory(*)\\Available MBytes Memory'
            // /var/lib/docker is a separate disk; filling it takes TAK down with it.
            'Logical Disk(*)\\% Used Space'
            'Logical Disk(*)\\Free Megabytes'
            'Logical Disk(*)\\Disk Read Bytes/sec'
            'Logical Disk(*)\\Disk Write Bytes/sec'
            'Network(*)\\Total Bytes Transmitted'
            'Network(*)\\Total Bytes Received'
          ]
        }
      ]
    }
    destinations: {
      logAnalytics: [
        {
          name: 'law'
          workspaceResourceId: workspaceId
        }
      ]
    }
    dataFlows: [
      {
        streams: [ 'Microsoft-Syslog' ]
        destinations: [ 'law' ]
      }
      {
        streams: [ 'Microsoft-Perf' ]
        destinations: [ 'law' ]
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' existing = [ for name in vmNames: {
  name: name
} ]

resource ama 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = [ for (name, i) in vmNames: {
  parent: vm[i]
  name: 'AzureMonitorLinuxAgent'
  location: location
  properties: {
    publisher: 'Microsoft.Azure.Monitor'
    type: 'AzureMonitorLinuxAgent'
    typeHandlerVersion: '1.33'
    autoUpgradeMinorVersion: true
    enableAutomaticUpgrade: true
  }
} ]

resource association 'Microsoft.Insights/dataCollectionRuleAssociations@2022-06-01' = [ for (name, i) in vmNames: {
  name: '${name}-dcra'
  scope: vm[i]
  properties: {
    dataCollectionRuleId: dcr.id
  }
  dependsOn: [ ama[i] ]
} ]

output dataCollectionRuleId string = dcr.id
