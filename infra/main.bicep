targetScope = 'resourceGroup'

@description('Azure region for APIM, AKS, and monitoring. The screenshots use eastus.')
param location string = resourceGroup().location

@description('Lowercase alphanumeric prefix for new resource names. Use a new resource group; this template does not import the screenshot environment.')
@minLength(2)
@maxLength(12)
param namePrefix string = 'hybridai'

@description('API Management service name. Defaults to a resource-group-specific name; override for a named test deployment.')
@minLength(1)
@maxLength(50)
param apimName string = 'apim-${namePrefix}-${uniqueString(resourceGroup().id, namePrefix)}'

@description('Organization name required by API Management.')
@minLength(1)
param publisherName string

@description('Administrator email required by API Management.')
@minLength(3)
param publisherEmail string

@description('Object IDs of existing Microsoft Entra groups whose members administer AKS. Supply these or aksAdminUserObjectId for workload installation.')
param aksAdminGroupObjectIds array = []

@description('Optional Microsoft Entra user object ID receiving AKS RBAC Cluster Admin on this cluster only, for operators without an administrator group.')
param aksAdminUserObjectId string = ''

@description('Classic APIM tier supporting self-hosted gateways. Developer is for evaluation, not production.')
@allowed([
  'Developer'
  'Premium'
])
param apimSku string = 'Developer'

@description('APIM self-hosted gateway registration name, matching screenshot 01.')
param gatewayName string = 'selfhost-gateway'

@description('API resource name, matching screenshots 10 and 14.')
@minLength(1)
@maxLength(80)
param apiName string = 'hybrid-routing-model-v2'

@description('Client-facing API path, matching the requests in screenshots 16-31.')
param apiPath string = 'hybridv2/openai/v1'

@description('Optional AKS Kubernetes version. Empty lets AKS select its current default; the screenshot version is not pinned.')
param kubernetesVersion string = ''

@description('Optional CIDRs allowed to reach the public AKS API server. Empty leaves it publicly reachable but still requires Entra authentication.')
param aksApiAuthorizedIpRanges array = []

@description('System node VM size. Confirm regional availability and vCPU quota before deployment.')
param systemVmSize string = 'Standard_D2as_v5'

@description('Gateway node VM size. Confirm regional availability and vCPU quota before deployment.')
param gatewayVmSize string = 'Standard_D2as_v5'

@description('CPU model node VM size shown in screenshot 06. Override if unavailable in the selected region.')
param modelVmSize string = 'Standard_D4as_v7'

@description('Azure region for the new AI Services account. Confirm gpt-4.1-mini availability and quota there.')
param aiLocation string = location

@description('Azure region for the new Content Safety account.')
param contentSafetyLocation string = location

@description('Content Safety pricing tier. F0 matches screenshot 07; use S0 if the subscription already has a free account or needs higher limits.')
@allowed([
  'F0'
  'S0'
])
param contentSafetySku string = 'F0'

@description('Model version visible in screenshot 25. Check the regional model catalog before deployment.')
param cloudModelVersion string = '2025-04-14'

@description('Deployment SKU for gpt-4.1-mini. Confirm support and quota in the target subscription; GlobalStandard may process outside the resource region.')
param cloudModelSku string = 'GlobalStandard'

@description('Azure model deployment capacity in the selected model/SKU capacity units, not the APIM per-subscription token limit.')
@minValue(1)
param cloudModelCapacity int = 10

@description('Log client IPs in API diagnostics. Disabled for privacy; screenshot 15 has this enabled.')
param logClientIp bool = false

@description('Tags applied to Azure resources.')
param tags object = {
  solution: 'apim-self-hosted-ai-gateway'
}

var suffix = uniqueString(resourceGroup().id, namePrefix)
var resourceName = '${namePrefix}-${suffix}'
var gatewayNamespace = 'apim-gateway'
var gatewayServiceAccountName = 'apim-gateway-workload-identity'
var gatewayNodePoolName = 'nplinux'
var localModelUrl = 'http://ollama.local-model.svc.cluster.local:11434/v1'
var cognitiveServicesAudience = 'https://cognitiveservices.azure.com'
var openAiUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'
)
var cognitiveServicesUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'a97b65f3-24c7-4388-baec-2e87135dc908'
)
var nodePoolDefaults = {
  count: 1
  osType: 'Linux'
  osSKU: 'Ubuntu'
  type: 'VirtualMachineScaleSets'
  osDiskSizeGB: 128
  maxPods: 250
  enableAutoScaling: false
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${resourceName}'
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    features: {
      enableLogAccessUsingOnlyResourcePermissions: true
    }
    publicNetworkAccessForIngestion: 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${resourceName}'
  location: location
  kind: 'web'
  tags: tags
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: workspace.id
    IngestionMode: 'LogAnalytics'
    DisableIpMasking: false
    // Supported by the service but missing from the published component types.
    #disable-next-line BCP037
    CustomMetricsOptedInType: 'WithDimensions'
  }
}

resource aks 'Microsoft.ContainerService/managedClusters@2025-02-01' = {
  name: 'aks-${resourceName}'
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  sku: {
    name: 'Base'
    tier: 'Free'
  }
  properties: {
    dnsPrefix: 'aks-${resourceName}'
    ...(empty(kubernetesVersion)
      ? {}
      : {
          kubernetesVersion: kubernetesVersion
        })
    enableRBAC: true
    disableLocalAccounts: true
    aadProfile: {
      managed: true
      enableAzureRBAC: true
      adminGroupObjectIDs: aksAdminGroupObjectIds
      tenantID: tenant().tenantId
    }
    apiServerAccessProfile: {
      authorizedIPRanges: aksApiAuthorizedIpRanges
      enablePrivateCluster: false
    }
    oidcIssuerProfile: {
      enabled: true
    }
    securityProfile: {
      workloadIdentity: {
        enabled: true
      }
    }
    autoUpgradeProfile: {
      upgradeChannel: 'patch'
      nodeOSUpgradeChannel: 'NodeImage'
    }
    agentPoolProfiles: [
      {
        ...nodePoolDefaults
        name: 'agentpool'
        mode: 'System'
        vmSize: systemVmSize
        nodeTaints: [
          'CriticalAddonsOnly=true:NoSchedule'
        ]
      }
      {
        ...nodePoolDefaults
        name: gatewayNodePoolName
        mode: 'User'
        vmSize: gatewayVmSize
        nodeLabels: {
          workload: 'apim-gateway'
        }
      }
      {
        ...nodePoolDefaults
        name: 'localcpu'
        mode: 'User'
        vmSize: modelVmSize
        nodeLabels: {
          workload: 'local-model'
        }
        nodeTaints: [
          'workload=local-model:NoSchedule'
        ]
      }
    ]
    networkProfile: {
      networkPlugin: 'azure'
      networkPluginMode: 'overlay'
      loadBalancerSku: 'standard'
      outboundType: 'loadBalancer'
      serviceCidr: '10.0.0.0/16'
      dnsServiceIP: '10.0.0.10'
      podCidr: '10.244.0.0/16'
    }
    storageProfile: {
      diskCSIDriver: {
        enabled: true
      }
    }
    addonProfiles: {
      omsagent: {
        enabled: true
        config: {
          logAnalyticsWorkspaceResourceID: workspace.id
          useAADAuth: 'true'
        }
      }
    }
  }
}

resource aksAdminUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(aksAdminUserObjectId)) {
  name: guid(aks.id, aksAdminUserObjectId, 'aks-rbac-cluster-admin')
  scope: aks
  properties: {
    roleDefinitionId: subscriptionResourceId(
      'Microsoft.Authorization/roleDefinitions',
      'b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b'
    )
    principalId: aksAdminUserObjectId
    principalType: 'User'
  }
}

resource containerLogs 'Microsoft.Insights/dataCollectionRules@2023-03-11' = {
  name: 'dcr-${resourceName}'
  location: location
  kind: 'Linux'
  tags: tags
  properties: {
    dataSources: {
      extensions: [
        {
          name: 'ContainerInsightsExtension'
          extensionName: 'ContainerInsights'
          streams: [
            'Microsoft-ContainerInsights-Group-Default'
          ]
          extensionSettings: {
            dataCollectionSettings: {
              interval: '1m'
              namespaceFilteringMode: 'Off'
              enableContainerLogV2: true
            }
          }
        }
      ]
    }
    destinations: {
      logAnalytics: [
        {
          name: 'containerInsightsWorkspace'
          workspaceResourceId: workspace.id
        }
      ]
    }
    dataFlows: [
      {
        streams: [
          'Microsoft-ContainerInsights-Group-Default'
        ]
        destinations: [
          'containerInsightsWorkspace'
        ]
      }
    ]
  }
}

resource containerLogsAssociation 'Microsoft.Insights/dataCollectionRuleAssociations@2023-03-11' = {
  name: 'container-insights'
  scope: aks
  properties: {
    dataCollectionRuleId: containerLogs.id
  }
}

resource aiServices 'Microsoft.CognitiveServices/accounts@2025-06-01' = {
  name: 'ai-${resourceName}'
  location: aiLocation
  kind: 'AIServices'
  tags: tags
  sku: {
    name: 'S0'
  }
  properties: {
    customSubDomainName: 'ai-${resourceName}'
    disableLocalAuth: true
    publicNetworkAccess: 'Enabled'
  }
}

resource cloudModel 'Microsoft.CognitiveServices/accounts/deployments@2025-06-01' = {
  parent: aiServices
  name: 'gpt-4.1-mini'
  sku: {
    name: cloudModelSku
    capacity: cloudModelCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: 'gpt-4.1-mini'
      version: cloudModelVersion
    }
    versionUpgradeOption: 'OnceCurrentVersionExpired'
  }
}

resource contentSafety 'Microsoft.CognitiveServices/accounts@2025-06-01' = {
  name: 'cs-${resourceName}'
  location: contentSafetyLocation
  kind: 'ContentSafety'
  tags: tags
  sku: {
    name: contentSafetySku
  }
  properties: {
    customSubDomainName: 'cs-${resourceName}'
    disableLocalAuth: true
    publicNetworkAccess: 'Enabled'
  }
}

resource apim 'Microsoft.ApiManagement/service@2024-05-01' = {
  name: apimName
  location: location
  tags: tags
  sku: {
    name: apimSku
    capacity: 1
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    publisherName: publisherName
    publisherEmail: publisherEmail
    virtualNetworkType: 'None'
    publicNetworkAccess: 'Enabled'
  }
}

resource gatewayIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-gateway-${resourceName}'
  location: location
  tags: tags
}

resource gatewayFederation 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = {
  parent: gatewayIdentity
  name: 'aks-gateway'
  properties: {
    issuer: aks.properties.oidcIssuerProfile.issuerURL
    subject: 'system:serviceaccount:${gatewayNamespace}:${gatewayServiceAccountName}'
    audiences: [
      'api://AzureADTokenExchange'
    ]
  }
}

// Configuration API authorization needs these two roles in addition to backend inference roles.
resource configurationValidatorRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, 'apim-configuration-validator')
  properties: {
    roleName: 'APIM configuration validator ${suffix}'
    description: 'Allows the APIM configuration API to check gateway identity role assignments.'
    type: 'CustomRole'
    assignableScopes: [
      resourceGroup().id
    ]
    permissions: [
      {
        actions: [
          'Microsoft.Authorization/*/read'
        ]
        notActions: []
        dataActions: []
        notDataActions: []
      }
    ]
  }
}

resource configurationReaderRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, 'apim-gateway-configuration-reader')
  properties: {
    roleName: 'APIM gateway configuration reader ${suffix}'
    description: 'Allows the gateway workload identity to download self-hosted gateway configuration.'
    type: 'CustomRole'
    assignableScopes: [
      resourceGroup().id
    ]
    permissions: [
      {
        actions: []
        notActions: []
        dataActions: [
          'Microsoft.ApiManagement/service/gateways/getConfiguration/action'
        ]
        notDataActions: []
      }
    ]
  }
}

resource configurationValidatorAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, apim.id, configurationValidatorRole.id)
  properties: {
    roleDefinitionId: configurationValidatorRole.id
    principalId: apim.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource configurationReaderAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(apim.id, gatewayIdentity.id, configurationReaderRole.id)
  scope: apim
  properties: {
    roleDefinitionId: configurationReaderRole.id
    principalId: gatewayIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

var backendPrincipals = {
  apim: apim.identity.principalId
  gateway: gatewayIdentity.properties.principalId
}
var backendIdentityIds = {
  apim: apim.id
  gateway: gatewayIdentity.id
}

resource modelAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for principalName in ['apim', 'gateway']: {
    name: guid(aiServices.id, backendIdentityIds[principalName], openAiUserRoleId)
    scope: aiServices
    properties: {
      roleDefinitionId: openAiUserRoleId
      principalId: backendPrincipals[principalName]
      principalType: 'ServicePrincipal'
    }
  }
]

resource safetyAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for principalName in ['apim', 'gateway']: {
    name: guid(contentSafety.id, backendIdentityIds[principalName], cognitiveServicesUserRoleId)
    scope: contentSafety
    properties: {
      roleDefinitionId: cognitiveServicesUserRoleId
      principalId: backendPrincipals[principalName]
      principalType: 'ServicePrincipal'
    }
  }
]

resource gateway 'Microsoft.ApiManagement/service/gateways@2024-05-01' = {
  parent: apim
  name: gatewayName
  properties: {
    description: 'Self-hosted AI gateway on AKS'
    locationData: {
      name: location
    }
  }
}

// Keep backend IDs aligned with the shared policy.xml, including its legacy local backend name.
resource localBackend 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'hybrid-local-gpt-oss'
  properties: {
    description: 'CPU Qwen model served by Ollama inside AKS'
    protocol: 'http'
    url: localModelUrl
  }
}

resource cloudBackend 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'hybrid-cloud-gpt'
  properties: {
    description: 'Azure AI Services OpenAI v1 endpoint; policy supplies the identity token'
    protocol: 'http'
    url: '${aiServices.properties.endpoint}openai/v1'
    tls: {
      validateCertificateChain: true
      validateCertificateName: true
    }
  }
}

resource contentSafetyBackend 'Microsoft.ApiManagement/service/backends@2024-06-01-preview' = {
  parent: apim
  name: 'content-safety-backend'
  properties: {
    description: 'Azure AI Content Safety with identity authentication'
    protocol: 'http'
    url: 'https://${contentSafety.name}.cognitiveservices.azure.com'
    credentials: {
      // Supported by the service and Azure's AI gateway sample, but absent from the published Bicep types.
      #disable-next-line BCP037
      managedIdentity: {
        resource: cognitiveServicesAudience
      }
    }
    tls: {
      validateCertificateChain: true
      validateCertificateName: true
    }
  }
}

resource api 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apim
  name: apiName
  properties: {
    displayName: 'Hybrid routing model v2'
    description: 'OpenAI-compatible chat completions with deterministic local/cloud model routing'
    apiType: 'http'
    type: 'http'
    path: apiPath
    protocols: [
      'http'
      'https'
    ]
    serviceUrl: localModelUrl
    subscriptionRequired: true
    subscriptionKeyParameterNames: {
      header: 'api-key'
      query: 'subscription-key'
    }
    format: 'openapi+json'
    value: loadTextContent('chat-completions.openapi.json')
  }
}

resource routingPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: api
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: loadTextContent('../policy.xml')
  }
  dependsOn: [
    localBackend
    cloudBackend
    contentSafetyBackend
  ]
}

resource gatewayApi 'Microsoft.ApiManagement/service/gateways/apis@2024-05-01' = {
  parent: gateway
  name: api.name
  dependsOn: [
    routingPolicy
  ]
}

resource clientSubscription 'Microsoft.ApiManagement/service/subscriptions@2024-05-01' = {
  parent: apim
  name: 'hybrid-ai-clients'
  properties: {
    displayName: 'Hybrid AI gateway clients'
    scope: api.id
    state: 'active'
    allowTracing: false
  }
}

resource logger 'Microsoft.ApiManagement/service/loggers@2024-05-01' = {
  parent: apim
  name: 'application-insights'
  properties: {
    loggerType: 'applicationInsights'
    description: 'Workspace-based Application Insights'
    resourceId: appInsights.id
    isBuffered: true
    credentials: {
      instrumentationKey: appInsights.properties.InstrumentationKey
    }
  }
}

resource apiDiagnostics 'Microsoft.ApiManagement/service/apis/diagnostics@2024-05-01' = {
  parent: api
  name: 'applicationinsights'
  properties: {
    loggerId: logger.id
    alwaysLog: 'allErrors'
    metrics: true
    logClientIp: logClientIp
    verbosity: 'information'
    httpCorrelationProtocol: 'Legacy'
    operationNameFormat: 'Name'
    sampling: {
      samplingType: 'fixed'
      percentage: 100
    }
    frontend: {
      request: {
        headers: [
          'User-Agent'
        ]
        body: {
          bytes: 0
        }
      }
      response: {
        headers: [
          'Content-Type'
          'x-model-route'
          'x-route-reason'
        ]
        body: {
          bytes: 0
        }
      }
    }
    backend: {
      request: {
        headers: []
        body: {
          bytes: 0
        }
      }
      response: {
        headers: []
        body: {
          bytes: 0
        }
      }
    }
  }
}

@description('Non-secret inputs consumed by deploy-workloads.ps1. No gateway token, API key, or subscription key is exported.')
output workloads object = {
  resourceGroupName: resourceGroup().name
  aksName: aks.name
  apimName: apim.name
  gatewayName: gateway.name
  gatewayConfigurationUrl: 'https://${apim.name}.configuration.azure-api.net'
  gatewayIdentityClientId: gatewayIdentity.properties.clientId
  gatewayNamespace: gatewayNamespace
  gatewayServiceAccountName: gatewayServiceAccountName
  gatewayNodePoolName: gatewayNodePoolName
  tenantId: tenant().tenantId
  apiPath: apiPath
}

output appInsightsResourceId string = appInsights.id
output logAnalyticsResourceId string = workspace.id
output clientSubscriptionResourceId string = clientSubscription.id
