#Requires -Version 7.0
[CmdletBinding(DefaultParameterSetName = 'Azure')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Azure')]
    [string]$ResourceGroup,

    [Parameter(ParameterSetName = 'Azure')]
    [string]$DeploymentName = 'hybrid-ai-gateway',

    [Parameter(Mandatory, ParameterSetName = 'File')]
    [string]$DeploymentOutputsFile,

    [ValidateSet('ClusterIP', 'InternalLoadBalancer', 'PublicLoadBalancer')]
    [string]$GatewayExposure = 'ClusterIP',

    [string]$GatewayChartVersion = '1.17.2',
    [string]$CollectorChartVersion = '0.185.0',
    [string]$OutputDirectory,
    [switch]$RenderOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

function Invoke-Checked {
    param(
        [string]$Command,
        [string[]]$Arguments
    )

    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Command failed with exit code $LASTEXITCODE."
    }
}

if (-not $RenderOnly) {
    foreach ($command in @('az', 'kubectl', 'kubelogin', 'helm')) {
        if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
            throw "Required command '$command' was not found. See infra\README.md for prerequisites."
        }
    }
}

if ($PSCmdlet.ParameterSetName -eq 'File') {
    $outputs = Get-Content -LiteralPath $DeploymentOutputsFile -Raw | ConvertFrom-Json
}
else {
    $outputs = Invoke-Checked az @(
        'deployment', 'group', 'show',
        '--resource-group', $ResourceGroup,
        '--name', $DeploymentName,
        '--query', 'properties.outputs',
        '--output', 'json',
        '--only-show-errors'
    ) | Out-String | ConvertFrom-Json
}

$workloadsProperty = $outputs.PSObject.Properties['workloads']
if ($null -eq $workloadsProperty -or $null -eq $workloadsProperty.Value.PSObject.Properties['value']) {
    throw 'Deployment outputs must contain workloads.value from infra\main.bicep.'
}
$settings = $workloadsProperty.Value.value
foreach ($name in @(
    'resourceGroupName', 'aksName', 'gatewayName', 'gatewayConfigurationUrl',
    'gatewayIdentityClientId', 'gatewayNamespace', 'gatewayServiceAccountName',
    'gatewayNodePoolName', 'tenantId', 'apiPath'
)) {
    $property = $settings.PSObject.Properties[$name]
    if ($null -eq $property -or [string]::IsNullOrWhiteSpace([string]$property.Value)) {
        throw "Deployment output workloads.value.$name is required."
    }
}

$serviceAnnotations = @{}
if ($GatewayExposure -eq 'InternalLoadBalancer') {
    $serviceAnnotations['service.beta.kubernetes.io/azure-load-balancer-internal'] = 'true'
}
if ($GatewayExposure -eq 'PublicLoadBalancer') {
    Write-Warning 'This exposes the gateway publicly. Configure trusted TLS and network restrictions before sending credentials or sensitive traffic.'
}

$gatewayValues = @{
    fullnameOverride = 'azure-api-management-gateway'
    replicaCount = 1
    image = @{ tag = '2.13.2' }
    gateway = @{
        name = $settings.gatewayName
        configuration = @{ uri = $settings.gatewayConfigurationUrl }
        auth = @{
            type = 'WorkloadIdentity'
            azureAd = @{ app = @{ id = $settings.gatewayIdentityClientId } }
        }
    }
    secret = @{ createSecret = $false }
    serviceAccount = @{
        create = $true
        name = $settings.gatewayServiceAccountName
        annotations = @{ 'azure.workload.identity/tenant-id' = $settings.tenantId }
    }
    nodeSelector = @{ agentpool = $settings.gatewayNodePoolName }
    highAvailability = @{ enabled = $false }
    observability = @{
        opentelemetry = @{
            enabled = $true
            collector = @{ uri = 'http://opentelemetry-collector.observability.svc.cluster.local:4317' }
        }
        logs = @{ std = @{ format = 'json'; level = 'info'; useColor = $false } }
    }
    service = @{
        type = $(if ($GatewayExposure -eq 'ClusterIP') { 'ClusterIP' } else { 'LoadBalancer' })
        annotations = $serviceAnnotations
        ports = @{ http = 80; https = 443 }
    }
    resources = @{
        requests = @{ cpu = '500m'; memory = '512Mi' }
        limits = @{ cpu = '1500m'; memory = '1536Mi' }
    }
}

$collectorValues = @{
    fullnameOverride = 'opentelemetry-collector'
    mode = 'deployment'
    replicaCount = 1
    image = @{ repository = 'otel/opentelemetry-collector-contrib'; tag = '0.167.0' }
    command = @{ name = 'otelcol-contrib' }
    nodeSelector = @{ agentpool = $settings.gatewayNodePoolName }
    service = @{ type = 'ClusterIP' }
    resources = @{
        requests = @{ cpu = '100m'; memory = '128Mi' }
        limits = @{ cpu = '500m'; memory = '512Mi' }
    }
    config = @{
        receivers = @{
            jaeger = $null
            zipkin = $null
            prometheus = $null
            otlp = @{ protocols = @{
                grpc = @{ endpoint = '${env:MY_POD_IP}:4317' }
                http = $null
            } }
        }
        exporters = @{
            debug = $null
            prometheus = @{
                endpoint = '0.0.0.0:8889'
                namespace = 'azure_apim'
                send_timestamps = $true
            }
        }
        service = @{ pipelines = @{
            logs = $null
            traces = $null
            metrics = @{
                receivers = @('otlp')
                processors = @('memory_limiter', 'batch')
                exporters = @('prometheus')
            }
        } }
    }
    ports = @{
        'otlp-http' = @{ enabled = $false }
        'jaeger-compact' = @{ enabled = $false }
        'jaeger-thrift' = @{ enabled = $false }
        'jaeger-grpc' = @{ enabled = $false }
        zipkin = @{ enabled = $false }
        'prom-exporter' = @{
            enabled = $true
            containerPort = 8889
            servicePort = 8889
            protocol = 'TCP'
        }
    }
}

$temporaryDirectory = [string]::IsNullOrWhiteSpace($OutputDirectory)
if ($RenderOnly -and $temporaryDirectory) {
    throw 'Specify -OutputDirectory when using -RenderOnly.'
}
if ($temporaryDirectory) {
    $OutputDirectory = Join-Path ([IO.Path]::GetTempPath()) "apim-workloads-$([guid]::NewGuid())"
}
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
if ((Test-Path -LiteralPath $OutputDirectory) -and
    @(Get-ChildItem -LiteralPath $OutputDirectory -Force).Count -gt 0) {
    throw 'OutputDirectory must be new or empty to avoid overwriting existing files.'
}
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$gatewayValuesPath = Join-Path $OutputDirectory 'gateway-values.json'
$collectorValuesPath = Join-Path $OutputDirectory 'collector-values.json'
$kubeconfig = Join-Path $OutputDirectory 'kubeconfig'

try {
    $gatewayValues | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $gatewayValuesPath -Encoding utf8
    $collectorValues | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $collectorValuesPath -Encoding utf8
    if ($RenderOnly) {
        Write-Host "Rendered non-secret Helm values to $OutputDirectory"
        return
    }

    # Isolate cluster credentials; do not change the operator's default kubeconfig or current context.
    Invoke-Checked az @(
        'aks', 'get-credentials',
        '--resource-group', $settings.resourceGroupName,
        '--name', $settings.aksName,
        '--file', $kubeconfig,
        '--only-show-errors'
    )
    Invoke-Checked kubelogin @('convert-kubeconfig', '--login', 'azurecli', '--kubeconfig', $kubeconfig)
    Invoke-Checked kubectl @('--kubeconfig', $kubeconfig, 'auth', 'can-i', '*', '*', '--all-namespaces')

    Invoke-Checked helm @(
        'upgrade', '--install', 'opentelemetry-collector', 'opentelemetry-collector',
        '--repo', 'https://open-telemetry.github.io/opentelemetry-helm-charts',
        '--version', $CollectorChartVersion,
        '--namespace', 'observability', '--create-namespace',
        '--values', $collectorValuesPath, '--kubeconfig', $kubeconfig,
        '--wait', '--atomic', '--timeout', '10m'
    )

    $modelManifest = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\aks\ollama-qwen.yaml'))
    Invoke-Checked kubectl @('--kubeconfig', $kubeconfig, 'apply', '-f', $modelManifest)
    Invoke-Checked kubectl @(
        '--kubeconfig', $kubeconfig, 'rollout', 'status', 'deployment/ollama',
        '--namespace', 'local-model', '--timeout=20m'
    )
    Invoke-Checked kubectl @(
        '--kubeconfig', $kubeconfig, 'exec', 'deployment/ollama',
        '--namespace', 'local-model', '--', 'ollama', 'show', 'qwen2.5:0.5b'
    )

    Invoke-Checked helm @(
        'upgrade', '--install', 'azure-api-management-gateway', 'azure-api-management-gateway',
        '--repo', 'https://azure.github.io/api-management-self-hosted-gateway/helm-charts/',
        '--version', $GatewayChartVersion,
        '--namespace', $settings.gatewayNamespace, '--create-namespace',
        '--values', $gatewayValuesPath, '--kubeconfig', $kubeconfig,
        '--wait', '--atomic', '--timeout', '15m'
    )
    Write-Host "Workloads installed. Confirm the APIM gateway heartbeat and run the route checks in infra\README.md."
}
finally {
    if (Test-Path -LiteralPath $kubeconfig) {
        Remove-Item -LiteralPath $kubeconfig -Force
    }
    if ($temporaryDirectory) {
        foreach ($path in @($gatewayValuesPath, $collectorValuesPath)) {
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Force
            }
        }
        Remove-Item -LiteralPath $OutputDirectory
    }
}
