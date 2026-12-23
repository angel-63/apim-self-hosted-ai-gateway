# Bicep deployment

This deployment recreates the repository's **CPU Qwen + Azure GPT** reference architecture in a **new resource group**. It uses the README, `policy.xml`, both Kubernetes examples, and all 31 screenshots as source material. It does not import, update, or reuse the original screenshot environment.

`main.bicep` provisions Azure infrastructure and APIM configuration. `deploy-workloads.ps1` installs the Kubernetes workloads afterward; Bicep alone does not run Helm or `kubectl`. No Azure resources are deployed by merely building these files, and no CI/CD workflow is included.

## What is deployed

| Component | Configuration |
|---|---|
| APIM | Classic Developer by default, system identity, `selfhost-gateway` registration. Premium is an explicit option. |
| AKS | Entra authentication, local accounts disabled, OIDC issuer, workload identity, and three Ubuntu node pools. |
| Node pools | `agentpool` for system pods, `nplinux` for gateway/Collector, and `localcpu` for Ollama. Each starts with one node. |
| Model node | `Standard_D4as_v7`, 250 maximum pods, `workload=local-model` label and `workload=local-model:NoSchedule` taint, matching screenshot 06 and the existing manifest. |
| Cloud inference | A new AI Services S0 account and `gpt-4.1-mini`, version `2025-04-14`, deployment. No Foundry project is required. |
| Content Safety | A separate ContentSafety account, F0 by default, identity-authenticated backend, four severity-2 categories, prompt shielding and completion checks. |
| APIM API | API `hybrid-routing-model-v2`, path `hybridv2/openai/v1`, only `POST /chat/completions`, API-scoped subscription, and the shared routing policy. |
| Backends | `hybrid-local-gpt-oss` points to **Qwen/Ollama**, despite its legacy name; `hybrid-cloud-gpt` points to AI Services; `content-safety-backend` points to Content Safety. |
| Identity | A federated user-assigned gateway identity, configuration-reader/validator roles, and resource-scoped inference and Content Safety role assignments. |
| Monitoring | Log Analytics, workspace-based Application Insights, Container Insights data collection, custom token metrics, and body-free API diagnostics. |
| Kubernetes | The existing Ollama/Qwen manifest, the official APIM Helm chart, and an OTel Collector exporting metrics at cluster-internal port 8889. |

The optional `aks\gpt-oss-20b.yaml` remains a separate, undeployed GPU example. The implemented solution and screenshots use CPU Qwen; no GPU nodes, quota increases, or vLLM route changes are assumed.

## Prerequisites and costs

- Azure CLI with Bicep and a signed-in Azure subscription. The Office/Microsoft 365 connection is not used.
- For workload installation: PowerShell 7.2+, Helm 3, `kubectl`, and `kubelogin`, available on `PATH`.
- An existing Microsoft Entra **group object ID** whose members may administer the new AKS cluster, or the installing user's object ID. User access uses an explicit Azure Kubernetes Service RBAC Cluster Admin assignment scoped only to the new cluster; local accounts remain disabled.
- Permission to create the resources, custom role definitions and role assignments in the new resource group, for example Owner. Contributor alone is insufficient.
- Registered providers: `Microsoft.ApiManagement`, `Microsoft.ContainerService`, `Microsoft.CognitiveServices`, `Microsoft.ManagedIdentity`, `Microsoft.OperationalInsights`, and `Microsoft.Insights`.
- Available VM capacity/vCPU quota, access to the selected GPT model/version/SKU, and sufficient model deployment quota. F0 Content Safety is subject to subscription limits.
- Outbound access for AKS image/model downloads, Entra ID, the APIM configuration endpoint, AI Services, Content Safety, and Azure Monitor.

**This is billable infrastructure**, including three AKS VMs, disks/load-balancer networking, APIM, AI inference, and telemetry ingestion. Developer APIM, a single gateway replica, one model replica and Free AKS control-plane tier are evaluation defaults, not a production availability design.

Check model availability and quota in the intended region before deploying:

```powershell
az cognitiveservices model list --location eastus --output table
az cognitiveservices usage list --location eastus --output table
az vm list-skus --location eastus --resource-type virtualMachines `
  --size Standard_D4as_v7 --all --output table
```

Also check the system/gateway VM sizes. Edit `main.bicepparam` for the region and SKUs supported by your subscription. The example uses the observed model version, not a claim that it is available indefinitely. `cloudModelCapacity` uses the selected Azure model/SKU capacity units; APIM independently enforces the policy's **1,000 tokens/minute per subscription**.

## Deploy

From the repository root in PowerShell:

```powershell
az login
az account set --subscription '<subscription-id>'

$env:APIM_PUBLISHER_NAME = '<organization-name>'
$env:APIM_PUBLISHER_EMAIL = '<administrator-email>'
$env:AKS_ADMIN_GROUP_OBJECT_ID = '<existing-Entra-group-object-id>'

$resourceGroup = 'rg-hybrid-ai-gateway'
az group create --name $resourceGroup --location eastus

az deployment group what-if `
  --resource-group $resourceGroup `
  --name hybrid-ai-gateway `
  --parameters .\infra\main.bicepparam

# Review the changes and estimated resource costs before this step.
az deployment group create `
  --resource-group $resourceGroup `
  --name hybrid-ai-gateway `
  --parameters .\infra\main.bicepparam

.\infra\deploy-workloads.ps1 -ResourceGroup $resourceGroup
```

For an operator without an administrator group, leave `AKS_ADMIN_GROUP_OBJECT_ID` unset and set `AKS_ADMIN_USER_OBJECT_ID` to the installing user's object ID instead:

```powershell
Remove-Item Env:\AKS_ADMIN_GROUP_OBJECT_ID -ErrorAction SilentlyContinue
$env:AKS_ADMIN_USER_OBJECT_ID = az ad signed-in-user show --query id --output tsv
```

To select an exact APIM service name, add `--parameters apimName=apim-self-hosted-gateway-test` to both the `what-if` and `create` commands. Other resource names retain their deterministic suffix. Resource names cannot be changed in place; choose the name before the first deployment.

APIM creation can take a substantial amount of time. Wait for the resource-group deployment to succeed before installing workloads. Azure RBAC and federation changes can take time to propagate; if a fresh gateway cannot authenticate, inspect its logs, allow propagation, and rerun the installer. Do not replace identity authentication with embedded keys to bypass a permissions error.

Resource names include a deterministic resource-group-specific suffix. Use the same resource group, deployment name and parameters for subsequent updates. The helper is an explicit, rerunnable installation step, not a continuously running auto-deploy service. It stops on native command failures, waits for rollouts and verifies that Ollama has actually downloaded Qwen. It uses a temporary kubeconfig rather than changing the operator's default cluster context.

### Network exposure

The helper defaults to **ClusterIP** for the gateway, Ollama and Collector. To expose the gateway on an internal AKS load balancer:

```powershell
.\infra\deploy-workloads.ps1 -ResourceGroup $resourceGroup `
  -GatewayExposure InternalLoadBalancer
```

`-GatewayExposure PublicLoadBalancer` explicitly opts into the public service pattern visible in the screenshots. **Trusted client-facing TLS, DNS and access restrictions must be configured separately before sending credentials or sensitive traffic.** The screenshots do not supply a reusable certificate or private key, so none is fabricated. Both HTTP and HTTPS API protocols are enabled to support loopback port-forward testing; do not use plaintext HTTP over an untrusted network.

The AKS control-plane endpoint, APIM control-plane/managed gateway and Azure AI/monitoring endpoints are public by default; this is **not** a private-endpoint or disconnected deployment. `aksApiAuthorizedIpRanges` can restrict control-plane callers. Private endpoints, enterprise network integration and on-premises connectivity require a separate network design.

## Important differences from a literal screenshot copy

**Workload identity, not a copied gateway token.** APIM's system identity is not the identity of a self-hosted gateway pod. Bicep creates a user-assigned identity federated to `system:serviceaccount:apim-gateway:apim-gateway-workload-identity`. Both the APIM managed identity and gateway workload identity receive the required backend roles. The shared policy selects `authentication-provider="WorkloadIdentity"` for self-hosted cloud inference and the built-in provider for managed gateways. The helper pins gateway image `2.13.2` and Helm chart `1.17.2`; the Collector chart/image are `0.185.0`/`0.167.0`.

The configuration API additionally requires the two custom roles described in [Microsoft's workload identity guide](https://learn.microsoft.com/azure/api-management/self-hosted-gateway-enable-workload-identity). Only backend RBAC assignments, as shown in screenshot 08, would not complete this setup. No gateway token, model key or client subscription key is stored in the parameter file or exported in deployment outputs.

**Backend schema gap.** The Content Safety backend uses `credentials.managedIdentity.resource`, following [Azure's published AI gateway backend example](https://github.com/Azure/terraform-ai-gateway-landing-zone/blob/main/stacks/gateway-config/backends.tf). That service property is absent from the published Bicep backend types, so its targeted `BCP037` suppression is intentional. A live deployment with the pinned gateway `2.13.2` successfully handled benign cloud and Qwen requests with this identity-authenticated backend. Verify request and completion enforcement, including rejection cases, in each target environment before accepting the deployment. Do not disable Content Safety or substitute a key silently.

**Custom metric dimensions.** Application Insights opts into `WithDimensions` as well as enabling `metrics: true` on the API diagnostic. The component types also omit this service setting, so a separate targeted `BCP037` suppression follows [Microsoft's AI Gateway sample](https://github.com/Azure-Samples/AI-Gateway/blob/main/modules/monitor/v1/appinsights.bicep). No portal-only opt-in is left implicit.

**One shared, deployable policy.** `main.bicep` loads the root `policy.xml`; there is no second routing implementation. The XML is escaped for deployment, the request-body variable holds a supported string value rather than a `JObject`, client subscription query credentials are removed before forwarding, and token metrics use five custom dimensions (the documented maximum), omitting the previous client-IP dimension.

**Privacy-conscious diagnostics.** Sampling is 100%, errors are always logged, custom metrics are enabled, response routing headers are recorded, and request/response body capture is zero bytes on both sides. Client IP logging defaults off even though screenshot 15 enables it; set `logClientIp = true` only if approved. The Collector has only a metrics pipeline, with logs/traces pipelines removed.

Container Insights uses managed identity authentication and the cluster's DCR association. It does not require the retired Monitoring Metrics Publisher assignment or an `omsagent.identity` property, which current AKS clusters may not expose. See [Container Insights authentication](https://learn.microsoft.com/azure/azure-monitor/containers/container-insights-authentication).

**Private routing is not private moderation.** As in the original policy, Content Safety evaluates both local and cloud traffic, including private-marked prompts/completions. This sends that content to Azure. A fully local guardrail is not included. `GlobalStandard` cloud model deployments also have separate data-processing-location considerations.

## Verify against the screenshots

Confirm a healthy gateway heartbeat in **APIM > Self-hosted gateways** before inference testing. To test the default ClusterIP service, get an operator kubeconfig and start a loopback port forward:

```powershell
$aksName = az deployment group show --resource-group $resourceGroup `
  --name hybrid-ai-gateway --query properties.outputs.workloads.value.aksName --output tsv
az aks get-credentials --resource-group $resourceGroup --name $aksName
kubelogin convert-kubeconfig --login azurecli
kubectl port-forward --namespace apim-gateway `
  service/azure-api-management-gateway 8080:80
```

In another PowerShell terminal, retrieve the key for **hybrid-ai-clients** from APIM **Subscriptions** and enter it without echoing:

```powershell
$headers = @{ 'api-key' = Read-Host 'APIM subscription key' -MaskInput }
$body = @{
  model = 'auto'
  messages = @(@{ role = 'user'; content = '[Public] Reply with hello.' })
  max_tokens = 30
  stream = $false
} | ConvertTo-Json -Depth 5

$response = Invoke-WebRequest `
  -Uri 'http://127.0.0.1:8080/hybridv2/openai/v1/chat/completions' `
  -Method Post -ContentType 'application/json' -Headers $headers -Body $body
$response.StatusCode
$response.Headers['x-model-route']
Remove-Variable headers
```

Use your configured `apiPath` if it differs from the default.

| Screenshot evidence | Deployment mapping / acceptance check |
|---|---|
| 01-02: gateway registration/configuration | `gateway` resource and identity-authenticated Helm installation. Verify the heartbeat; no screenshot token is reused. |
| 03-04: OTel port-forward and metrics | `kubectl port-forward -n observability service/opentelemetry-collector 8889:8889`, then inspect `http://127.0.0.1:8889/metrics` after traffic and the export interval. |
| 05-06: model node pool | AKS `localcpu`, matching SKU/taint/label, and the existing Ollama manifest's node selector/toleration. |
| 07-08: Content Safety endpoint/RBAC | Dedicated account/backend and Cognitive Services User assignments for the APIM and gateway identities. |
| 09-10: language-model API import | Minimal OpenAPI import with the observed API name/path. The local URL uses `http`, matching the actual Kubernetes service, not the wizard screenshot's HTTPS text. |
| 11: backend entities | All three policy-referenced backend IDs exist. The local backend retains the policy's legacy ID rather than the wizard-generated screenshot ID. |
| 12-14: policy and gateway API assignment | One API-scope policy and a gateway/API association. Unused OpenAI operations visible in the portal import are intentionally not exposed. |
| 15: diagnostics | Application Insights logger, 100% sampling, custom metrics and routing response headers, without payload/credential capture. |
| 16-20: safety rejection and exceptions | Use approved synthetic safety tests. Expect HTTP 403, Content Safety exceptions, and no model inference for a blocked prompt. Test completion blocking separately. |
| 21-23: rate rejection | With a test subscription, exceed the policy limit and verify HTTP 429 plus the `llm-token-limit` exception. Content Safety F0 throttling is a separate limit. |
| 24-28: public/cloud route and token metrics | A benign `auto` request returns 200, `x-model-route: cloud`, `x-route-reason: cloud-default`, and token usage in `AppMetrics`. |
| 29-31: private/local route | A benign `[Private]` request returns 200, `x-model-route: local`, `x-route-reason: privacy-marker`, and a Qwen response. Verify explicit Qwen requests too. |

Also verify missing/invalid credentials return 401 and an unsupported model returns 400 for an otherwise benign request. Query `AppRequests`, `AppExceptions`, `AppMetrics` and `ContainerLogV2` in the workspace; telemetry is asynchronous. Screenshots are acceptance references, not proof that a new deployment has passed these runtime checks.

## Local checks and offline rendering

The regression checks compile Bicep, check the deployed policy/API/diagnostic contracts, exercise offline workload-value rendering and verify installer failure propagation. They do not create Azure resources:

```powershell
python -B -m unittest discover -s .\tests -v
az bicep build --file .\infra\main.bicep --stdout | Out-Null
az bicep build-params --file .\infra\main.bicepparam --stdout | Out-Null
```

`build-params` requires the publisher variables and either the group or user environment variable above. For rendering without contacting Azure, save deployment outputs with the same `properties.outputs` shape returned by the command below, then supply that file to the helper:

```powershell
az deployment group show --resource-group $resourceGroup `
  --name hybrid-ai-gateway --query properties.outputs --output json |
  Set-Content -Encoding utf8 .\deployment-outputs.json

.\infra\deploy-workloads.ps1 -DeploymentOutputsFile .\deployment-outputs.json `
  -RenderOnly -OutputDirectory .\rendered-workloads
```

Use a new/empty output directory. Generated Helm values contain only non-secret configuration; keep local output files out of commits. Render-only mode reads no keys and does not install anything.

## References

- [Self-hosted gateway workload identity](https://learn.microsoft.com/azure/api-management/self-hosted-gateway-enable-workload-identity)
- [Backend authentication policy and self-hosted workload identity](https://learn.microsoft.com/azure/api-management/authentication-managed-identity-policy)
- [LLM content safety prerequisites](https://learn.microsoft.com/azure/api-management/llm-content-safety-policy)
- [Token metric prerequisites and five-dimension limit](https://learn.microsoft.com/azure/api-management/llm-emit-token-metric-policy)
- [Application Insights custom-metric prerequisites](https://learn.microsoft.com/azure/api-management/api-management-howto-app-insights#emit-custom-metrics)
- [AKS Microsoft Entra authentication](https://learn.microsoft.com/azure/aks/enable-authentication-microsoft-entra-id)
