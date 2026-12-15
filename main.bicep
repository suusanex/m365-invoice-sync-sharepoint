@description('新しい専用 Automation アカウント名')
param accountName string
param location string = resourceGroup().location

resource automation 'Microsoft.Automation/automationAccounts@2023-11-01' = {
  name: accountName
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    sku: {
      name: 'Basic'
    }
    disableLocalAuth: true
  }
}

output principalId string = automation.identity.principalId!
