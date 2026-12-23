using 'main.bicep'

param location = 'eastus'
param namePrefix = 'hybridai'
param publisherName = readEnvironmentVariable('APIM_PUBLISHER_NAME')
param publisherEmail = readEnvironmentVariable('APIM_PUBLISHER_EMAIL')
var aksAdminGroupObjectId = readEnvironmentVariable('AKS_ADMIN_GROUP_OBJECT_ID', '')
param aksAdminGroupObjectIds = empty(aksAdminGroupObjectId) ? [] : [aksAdminGroupObjectId]
param aksAdminUserObjectId = readEnvironmentVariable('AKS_ADMIN_USER_OBJECT_ID', '')

param apimSku = 'Developer'
param systemVmSize = 'Standard_D2as_v5'
param gatewayVmSize = 'Standard_D2as_v5'
param modelVmSize = 'Standard_D4as_v7'
param contentSafetySku = 'F0'
param cloudModelVersion = '2025-04-14'
param cloudModelSku = 'GlobalStandard'
param cloudModelCapacity = 10
