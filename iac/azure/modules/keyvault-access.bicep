// Key Vault Secrets User for each host's system-assigned identity.
// Deployed after the VMs so their principal IDs exist.

param vaultName string

@description('System-assigned principal IDs, one per host.')
param principalIds array

var secretsUserRoleId = '4633458b-17de-408a-b874-0445c86b69e6'  // Key Vault Secrets User

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: vaultName
}

resource assignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = [ for pid in principalIds: {
  name: guid(vault.id, pid, secretsUserRoleId)
  scope: vault
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', secretsUserRoleId)
    principalId: pid
    principalType: 'ServicePrincipal'
  }
} ]
