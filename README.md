# Self-hosted AI gateway with Azure API Management on AKS

## Solution overview

Azure API Management provides a self-hosted AI gateway that can run close to private model workloads while remaining centrally managed through the Azure API Management control plane.

This reference implementation deploys the APIM gateway runtime on AKS and exposes one OpenAI-compatible endpoint for both Azure-hosted GPT and a private Qwen model hosted with Ollama. APIM applies deterministic model routing, subscription-key authentication, managed-identity access to Azure backends, content safety, token controls, and telemetry consistently across both routes.

Routing is performed directly from the request's `model` value and data-classification markers. It does not require an agent or a secondary model to select the backend.


## Architecture

```text
Client application
        |
        v
APIM self-hosted gateway on AKS
        |
        +-- gpt-4.1-mini --> Azure AI Services
        |
        +-- qwen2.5:0.5b --> Ollama on AKS
```

Recommended AKS separation:

```text
System node pool
└── AKS system services

Gateway user node pool
└── APIM self-hosted gateway

Model user node pool
└── Ollama or vLLM
```

### Local model choice

Ollama was selected because it exposes an OpenAI-compatible chat-completions API, allowing APIM to route local and cloud requests using the same client contract.

Qwen2.5-0.5B was selected because it is substantially lighter than GPT-OSS-20B and can run on the available CPU node. GPT-OSS-20B was not deployed because suitable GPU capacity was unavailable, and increasing the required Azure GPU-family quota requires Azure Support review and approval.

After GPU capacity is approved, the local APIM backend can be replaced with a vLLM-hosted GPT-OSS deployment without changing the client-facing API.

## Current implementation

The implemented solution demonstrates the core capabilities required to operate APIM as a hybrid AI gateway. The same gateway and policy pattern can be extended with stronger client identity controls, local guardrails, additional telemetry, and GPU-hosted models without changing the client-facing API.

| Capability | Current implementation | Extension path |
|---|---|---|
| APIM self-hosted gateway | Running on AKS and serving the assigned OpenAI-compatible API. | Deploy the same Helm-based gateway runtime to another supported Kubernetes environment while retaining central APIM management. |
| Local model access | Routes private requests to Qwen2.5-0.5B through Ollama inside AKS. | Replace the backend with another OpenAI-compatible runtime, such as vLLM with GPT-OSS, without changing the client API. |
| Cloud model access | Routes cloud requests to the deployed Azure GPT model. | Add more Azure model backends and select them through APIM policy. |
| Deterministic model routing | Selects the local or cloud backend from the request without an agent or routing model. | Extend the policy with additional approved models or data-classification rules. |
| Client authentication | Requires an APIM subscription key in the `api-key` header. | Add `validate-azure-ad-token` and validate scopes or app roles for Microsoft Entra bearer-token authentication and permission-based authorization. See [Authenticate and authorize access to LLM APIs using APIM](https://learn.microsoft.com/azure/api-management/api-management-authenticate-authorize-ai-apis). |
| Backend authentication | Uses APIM's managed identity on the managed gateway and a federated workload identity on the AKS self-hosted gateway, without backend API keys in policy. | Assign the appropriate gateway identity the required least-privilege roles for each additional Azure backend. |
| Token governance | Enforces token-per-minute limits and returns HTTP 429 when the limit is exceeded. | Apply different limits by subscription, product, model, or other policy dimensions. |
| Token metrics | Includes `llm-emit-token-metric` configuration for Application Insights; the Bicep deployment enables custom metrics with dimensions. | For manual deployments, enable custom-metric dimensions in Application Insights and `metrics: true` on the API diagnostic; confirm new records in `AppMetrics`. |
| Content safety | Applies Azure AI Content Safety to requests and responses for both local and cloud routes; blocked content returns HTTP 403. | Adjust categories and thresholds to the customer's governance requirements. |
| Local content guardrail | Not included in the current deployment. | Deploy an approved open-weight moderation model inside the private environment and invoke it from APIM before model routing when content must not leave that environment. |
| Observability | Exports native self-hosted gateway metrics through OpenTelemetry and records API telemetry in Application Insights. | Instrument the client or application and add Collector log and trace pipelines when end-to-end OpenTelemetry logs and traces are required. |

The current implementation runs on Azure-hosted AKS and uses CPU-hosted Qwen for functional validation. Moving the runtime to a physical on-premises Kubernetes environment requires environment-specific validation of connectivity, DNS, certificates, outbound access to the APIM control plane, capacity, and operations. GPU quota and suitable GPU nodes are required before evaluating GPT-OSS performance or production concurrency.

> [!NOTE]
> **Optional MCP extension:** This implementation is intentionally model-level and does not require an agent or MCP server. If future applications need governed tool access, APIM can expose APIs as MCP servers and secure MCP traffic using authentication and authorization policies. See [MCP server overview](https://learn.microsoft.com/azure/api-management/mcp-server-overview) and [Secure access to MCP servers](https://learn.microsoft.com/azure/api-management/secure-mcp-servers).

## Automated deployment with Bicep

The [Bicep deployment guide](infra/README.md) recreates the documented CPU Qwen/Azure GPT solution in a **new resource group**, including the configuration visible in the screenshots. It provisions AKS and its node pools, APIM and API policies, AI Services/model deployment, Content Safety, identities/RBAC, and monitoring. A companion PowerShell helper installs Ollama, the OTel Collector and the gateway.

Start with `infra\main.bicepparam` and follow the guide's preview, deployment and workload-installation commands. Review costs and quota first. The default gateway service is cluster-internal; public exposure is opt-in. The original screenshot environment is not modified or imported, and no CI/CD pipeline is configured.

The sections below retain the manual setup walkthrough.

## Prerequisites

Required:

- An APIM Developer or Premium instance supporting the self-hosted gateway and required AI policies.
- An existing AKS cluster.
- AKS OIDC/workload identity enabled, a federated identity for the gateway service account, and the configuration/backend RBAC assignments described in [Enable self-hosted gateway workload identity](https://learn.microsoft.com/azure/api-management/self-hosted-gateway-enable-workload-identity). The Bicep path creates these automatically.
- Azure Cloud Shell or another environment with `kubectl` and Helm 3.
- An Azure AI Services or Azure OpenAI resource with a deployed model.
- An Azure AI Content Safety resource.

Recommended:

- Separate AKS user node pools for the gateway and local model.
- Container Insights and Application Insights for monitoring.

Optional follow-ups:

- Entra app registrations for future client bearer-token authentication.
- GPU quota for GPT-OSS-20B validation.

## 1. Prepare AKS

Create an AKS cluster if one does not already exist. *(Reference: [Deploy AKS cluster using Azure portal](https://learn.microsoft.com/en-us/azure/aks/learn/quick-kubernetes-deploy-portal?tabs=azure-cli))*

For an existing cluster, retain its system node pool and use separate user pools for gateway and model workloads.

## 2. Deploy the OpenTelemetry Collector and APIM gateway together
*References: [Deploy a self-hosted gateway to AKS](https://learn.microsoft.com/azure/api-management/how-to-deploy-self-hosted-gateway-azure-kubernetes-service), [Deploy a self-hosted gateway with Helm](https://learn.microsoft.com/azure/api-management/how-to-deploy-self-hosted-gateway-kubernetes-helm)*
 
Do not perform the two Microsoft Learn articles as two independent gateway deployments. Use this combined order:

1. Create the AKS cluster in Azure Portal.
2. Create the self-hosted gateway registration in APIM Portal.
3. Deploy the OpenTelemetry Collector to AKS.
4. Deploy the APIM gateway **once**, adding the OTel settings to its Helm installation.
5. Verify the gateway heartbeat and exported metrics.

### 2.1 Create the APIM gateway registration in Portal

1. Create or select an APIM Developer or Premium service in Azure Portal.
2. Enable the APIM service's system-assigned managed identity under **Security > Managed identities**.
3. Open **Deployment and infrastructure > Self-hosted gateways > Add**.
   ![Add an APIM self-hosted gateway registration](screenshots/01-apim-add-self-hosted-gateway.png)
4. Name the registration (`selfhost-gateway` in this example), select the APIs it may serve, and create it.
5. Open the new gateway and select **Deployment**.
6. Record the **Configuration URL**.
7. For token-based configuration authentication, generate a short-lived gateway access token and retain it only for that installation. This token authenticates the
   gateway runtime to the APIM configuration endpoint; it is unrelated to the API subscription key or caller Entra
   token.
    ![APIM self-hosted gateway deployment configuration and token](screenshots/02-apim-gateway-deployment-token.png)

The workload-identity Helm installation below does not use this token. Complete its federated identity and RBAC prerequisites first; the screenshot's token is not a reusable deployment credential.

Do not apply the generated `<gateway-name>.yml` file under Kubernetes when following this combined flow. The generated file is useful for the basic AKS article ([Deploy a self-hosted gateway to AKS](https://learn.microsoft.com/azure/api-management/how-to-deploy-self-hosted-gateway-azure-kubernetes-service)), but the Helm deployment below adds OpenTelemetry during the same gateway installation.

### 2.2 Deploy the Collector from Azure Cloud Shell

In Cloud Shell, add the Collector chart:

```bash
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
helm repo update
```

Use the Cloud Shell editor to create `opentelemetry-collector-config.yml`:

```yaml
mode: deployment
config:
  exporters:
    prometheus:
      endpoint: "0.0.0.0:8889"
      namespace: azure_apim
      send_timestamps: true
  service:
    pipelines:
      metrics:
        exporters:
          - prometheus
service:
  type: ClusterIP
ports:
  jaeger-compact:
    enabled: false
  prom-exporter:
    enabled: true
    containerPort: 8889
    servicePort: 8889
    protocol: TCP
```

Install and verify the Collector:

```bash
helm upgrade --install opentelemetry-collector \
  open-telemetry/opentelemetry-collector \
  --namespace observability \
  --create-namespace \
  --values ./opentelemetry-collector-config.yml

kubectl get pods,service --namespace observability
```

Keep both OTLP and Prometheus endpoints cluster-internal. Do not use the public `LoadBalancer` Collector service from
the generic tutorial unless an approved external monitoring design requires it.

### 2.3 Deploy the gateway once with OTel enabled

Add the APIM chart repository:

```bash
helm repo add azure-apim-gateway https://azure.github.io/api-management-self-hosted-gateway/helm-charts/
helm repo update
```

Set the gateway registration/configuration values and the client ID of its federated workload identity in the current Cloud Shell session. The identity's federated subject must match namespace `apim-gateway` and service account `apim-gateway-workload-identity`:

```bash
read -p "APIM gateway configuration URL: " APIM_GATEWAY_CONFIGURATION_URL
read -p "APIM gateway registration name: " APIM_GATEWAY_NAME
read -p "Gateway workload identity client ID: " APIM_GATEWAY_IDENTITY_CLIENT_ID
```

Install the gateway and enable native OTel metrics in the same command:

```bash
helm upgrade --install azure-api-management-gateway \
  azure-apim-gateway/azure-api-management-gateway \
  --namespace apim-gateway \
  --create-namespace \
  --set-string gateway.name="$APIM_GATEWAY_NAME" \
  --set-string gateway.configuration.uri="$APIM_GATEWAY_CONFIGURATION_URL" \
  --set gateway.auth.type=WorkloadIdentity \
  --set-string gateway.auth.azureAd.app.id="$APIM_GATEWAY_IDENTITY_CLIENT_ID" \
  --set serviceAccount.name=apim-gateway-workload-identity \
  --set secret.createSecret=false \
  --set observability.opentelemetry.enabled=true \
  --set observability.opentelemetry.collector.uri="http://opentelemetry-collector.observability.svc.cluster.local:4317" \
  --set service.type=ClusterIP
```

The default above keeps the service cluster-internal. Use an approved internal load balancer or explicitly configure public exposure and trusted TLS when needed. Deploy the gateway to its dedicated user node pool when node-pool isolation is part of the design. The Bicep workload helper sets this node selector.

The gateway container must have outbound HTTPS access to:

- The APIM configuration endpoint.
- Microsoft Entra ID.
- The cloud model endpoint.
- Azure Monitor endpoints when diagnostics are enabled.

Verify both workloads:

```bash
kubectl get pods,service --namespace observability
kubectl get pods,service --namespace apim-gateway
kubectl logs \
  --namespace apim-gateway \
  --selector app.kubernetes.io/instance=azure-api-management-gateway \
  --tail=100
```

In Azure Portal, return to the self-hosted gateway registration and confirm that its node reports a healthy heartbeat.
Do not continue to model-routing validation until the heartbeat is healthy.

### 2.4 Verify OTel metrics

Send local, cloud, and rejected requests through the gateway, then wait at least one minute for the gateway export
interval. Access the cluster-internal Prometheus exporter without exposing it publicly:

```bash
kubectl port-forward \
  --namespace observability \
  service/opentelemetry-collector 8889:8889
```

If the port forward runs in Azure Cloud Shell, select **Web preview > Configure > 8889**, then open `/metrics`.
If it runs locally, open `http://127.0.0.1:8889/metrics`. Confirm these APIM metrics:

- `Requests`
- `DurationInMs`
- `BackendDurationInMs`
- `ClientDurationInMs`
- `GatewayDurationInMs`

> [!NOTE]
> This OTel configuration exports APIM self-hosted gateway **metrics only**. It does not export gateway logs, application logs, or distributed traces. Gateway and Ollama `stdout`/`stderr` logs currently use AKS Container Insights and appear in `ContainerLogV2`. OTel application logging requires separate application instrumentation or a Collector logs pipeline and is not included in the current solution.

![Port-forward the OpenTelemetry Collector Prometheus endpoint](screenshots/03-otel-port-forward.png)
![APIM gateway metrics exposed by the OpenTelemetry Collector](screenshots/04-otel-prometheus-metrics.png)

In Azure Portal, the gateway registration should report a healthy heartbeat after the runtime connects.

## 3. Deploy the cloud model

A Foundry project is not required for direct model inference. You can either use a deployed model or deploy a new model in an Azure OpenAI Resource or Foundry resource.

*Reference to deploy a new model: [Create an Azure OpenAI Resource and Deploy a Model](https://learn.microsoft.com/en-us/microsoft-cloud/dev/tutorials/openai-acs-msgraph/02-openai-create-resource)*

<br>

Record the OpenAI-compatible resource endpoint:

```text
https://<resource-name>.cognitiveservices.azure.com/openai/v1
```

Assign the gateway workload identity `Cognitive Services OpenAI User` at the AI resource scope. If using the managed APIM gateway too, assign the same role to APIM's managed identity.

The APIM cloud backend uses the resource endpoint and authenticates with:

```xml
<authentication-managed-identity resource="https://cognitiveservices.azure.com" authentication-provider="WorkloadIdentity" />
```

The shared policy selects this provider for self-hosted gateways and the built-in identity provider for managed gateways. Do not store an Azure OpenAI API key in the APIM policy.

## 4. Deploy the local CPU model

The CPU path provides fast functional validation when GPU quota is unavailable. CPU running Qwen2.5-0.5B proves the gateway architecture AI capabilities at minimum cost. GPU run GPT-OSS model for model quality or resource requirements.

Deploy a dedicated model node pool on Azure portal
![Add the AKS model node pool](screenshots/05-aks-add-model-node-pool.png)


The default pool is:
```text
Name: localcpu
Size: Standard_D4as_v7  (for running Qwen2.5-0.5B)
```
![AKS model node pool configuration](screenshots/06-aks-model-node-pool-details.png)

Deploy Ollama and Qwen with the provided YAML file:

*Note: you can change the deployed model by updating the YAML file line 53*

```powershell
kubectl apply -f .\aks\ollama-qwen.yaml
kubectl rollout status deployment/ollama `
  --namespace local-model `
  --timeout=20m
```

Verify the workload:

```powershell
kubectl get pods,service,pvc -n local-model
kubectl logs -n local-model deployment/ollama -c pull-model
kubectl logs -n local-model deployment/ollama --tail=100
```

The model endpoint is cluster-internal:

```text
http://ollama.local-model.svc.cluster.local:11434/v1
```

It is not exposed through a public Kubernetes service.

Optional:
<details>
 <summary>Test Ollama directly</summary>

Start a temporary port forward:

```powershell
kubectl port-forward `
  --namespace local-model `
  service/ollama 11434:11434
```

From another terminal:

```powershell
$body = @{
  model = "qwen2.5:0.5b"
  messages = @(
    @{
      role = "user"
      content = "Reply with exactly: local model works"
    }
  )
  max_tokens = 30
  stream = $false
} | ConvertTo-Json -Depth 5

$response = Invoke-RestMethod `
  -Uri "http://localhost:11434/v1/chat/completions" `
  -Method Post `
  -ContentType "application/json" `
  -Body $body `
  -TimeoutSec 180

$response.choices[0].message.content
```
</details>

## 5. Create the Content Safety service

APIM content safety policies are cloud-hosted. If all content safety processing must remain on-premises or within the customer's environment, a separate local guardrail solution is required.

Microsoft provides Azure AI Content Safety containers (currently in preview) for disconnected environments. 

*Further details are available here: [Content safety container ovierview](https://learn.microsoft.com/en-us/azure/ai-services/content-safety/how-to/containers/container-overview)*


### 5.1 Create the Azure AI Content Safety resource

In the Azure portal:

1. Search for **Content Safety** and choose **Create**.
2. Select the same subscription and resource group used by the solution, unless the platform team requires a shared service.
3. Review the configuration and select **Create**.
4. Open the deployed resource and record its **Endpoint**. It should resemble:

    ```text
    https://<content-safety-resource>.cognitiveservices.azure.com/
    ```
![Azure AI Content Safety resource endpoint](screenshots/07-content-safety-resource-endpoint.png)


### 5.2 Grant APIM permission to call Content Safety

1. Open the APIM service in the Azure portal.
2. Under **Security > Managed identities**, confirm that the system-assigned managed identity is enabled. Record its
  principal ID.
3. Open the Content Safety resource and select **Access control (IAM)**.
4. Select **Add role assignment**.
5. Assign **Cognitive Services User** to the APIM managed identity.
6. Use the Content Safety resource scope and wait for the role assignment to propagate.

![Assign Cognitive Services User to the APIM managed identity](screenshots/08-content-safety-role-assignment.png)

> [!NOTE]
> For the self-hosted runtime, also assign Cognitive Services User to the gateway workload identity. APIM's system identity is not available inside an AKS pod. Do not put a Content Safety key in policy or forward a client credential. The token audience is `https://cognitiveservices.azure.com`. Validate native Content Safety backend identity support on the selected gateway release as described in the Bicep guide.

## 6. Configure APIM API and Backends
### 6.1 Import the language model API

*Reference: [Import a language model API](https://learn.microsoft.com/en-us/azure/api-management/openai-compatible-llm-api)*

In the APIM portal:

1. Go to **APIs** and select **Language model API**.
   ![Import a language model API into APIM](screenshots/09-apim-import-language-model-api.png)
2. Configure the API:
   - Use the OpenAI-compatible Ollama URL as the API URL.
   - Leave the access-key setting blank.
     - The local and cloud backends use different authentication methods.
     - A single access-key header cannot represent both authentication methods.
   - Configure optional token metrics, semantic caching, and content safety settings in the relevant tabs.
     ![Configure the APIM language model API](screenshots/10-apim-language-model-api-settings.png)
3. Save the API.
4. Verify that `POST /chat/completions` is available.

### 6.2 Create the APIM backends
*Reference: [Backends in APIM](https://learn.microsoft.com/en-us/azure/api-management/backends?tabs=portal)*

In the APIM portal:
1. Go to **Backends** and select **+ Create**.

2. Verify the **local backend** created during API import:
   - Backend: Ollama running in AKS.
   - URL: the internal Ollama OpenAI-compatible endpoint.

2. Create the **cloud backend**:
   - Backend URL: Azure AI Services or Azure OpenAI OpenAI-compatible endpoint, ending in `.../openai/v1`.
   - Authentication: APIM managed identity.
   - Managed identity token resource: `https://cognitiveservices.azure.com`.
  
3. Create the **content safety backend**:
   - Backend URL: the Content Safety resource endpoint recorded in step 5.1
   - Under **Credentials**, select managed identity authentication.
   - Set the managed identity resource or audience to:
    ```text
    https://cognitiveservices.azure.com
    ```
    - Save the backend.
    - Reopen it and verify that the URL does not contain a client secret or API key.

![Configure local, cloud, and Content Safety APIM backends](screenshots/11-apim-backend-configuration.png)

## 7. Configure APIM policies and gateway

Policy-related referecnes:
- Full list: [APIM Policy reference](https://learn.microsoft.com/en-us/azure/api-management/api-management-policies#content-validation)
- AI gateway related: 
  - [LLM token limit policy](https://learn.microsoft.com/azure/api-management/llm-token-limit-policy)
  - [LLM token metrics policy](https://learn.microsoft.com/azure/api-management/llm-emit-token-metric-policy)
  - [LLM content safety policy](https://learn.microsoft.com/azure/api-management/llm-content-safety-policy)
- Access control related: [Validate Microsoft Entra tokens](https://learn.microsoft.com/azure/api-management/validate-azure-ad-token-policy)


### 7.1 Review the policy capabilities

The provided policy example `policy.xml` performs the following:

1. Inherit the configured authentication policies, which validate an Entra bearer token or APIM subscription key.
2. Read the client-requested `model` from the JSON request body.
3. Detect `[private]`, `[confidential]`, or `[internal]` markers in user messages.
4. Force requests containing a privacy marker to use `qwen2.5:0.5b`.
5. Convert `auto` to `gpt-4.1-mini` when no privacy marker is detected.
6. Preserve an explicitly requested supported model when no privacy marker is detected.
7. Apply default request settings when they are not supplied, including `max_tokens`, `stream`, and `n`.
8. Remove client-supplied routing and backend authentication headers.
9. Apply Content Safety checks before the selected model is called.
10. Route `qwen2.5:0.5b` to the local Ollama backend.
11. Route `gpt-4.1-mini` to the cloud backend using APIM managed identity.
12. Return HTTP 400 for unsupported model names.
13. Emit token metrics and enforce the 1,000-token-per-minute limit per subscription.
14. Add `x-model-route` and `x-route-reason` response headers.

### 7.2 Apply deterministic routing

Policy could be applied at
- All operations, or
  ![Apply policy at APIM All operations scope](screenshots/12-apim-all-operations-policy.png)
- Single API
  ![Apply policy at an individual APIM operation scope](screenshots/13-apim-operation-policy.png)

The policy detects the requested model from the JSON request body:

1. `qwen2.5:0.5b` routes to the local Ollama backend.
2. `gpt-4.1-mini` routes to the cloud backend.
3. `auto` defaults to `gpt-4.1-mini`, unless a privacy marker forces the local model.
4. Unsupported model names return HTTP 400.

Replace the single-backend policy generated during API import with the custom `<choose>` routing policy.

For production, prefer Entra-only client authentication and remove the subscription-key fallback.

### 7.3 Configure Content Safety behavior
Current `policy.xml` places `llm-content-safety` before the `<choose>` routing block, so it checks both local and cloud requests and responses. The policy uses `content-safety-backend`, the categories `SelfHarm`, `Hate`, `Violence`, and `Sexual`, severity threshold `2`, and prompt shielding.

Because the backend is cloud-hosted, local-route prompts and responses can be sent to Azure AI Content Safety. If local content must remain within the local environment, bypass this policy for local requests and use a separate local semantic guardrail.

If Content Safety blocks a request, APIM returns HTTP 403 and must not invoke the selected model backend.

### 7.4 Assign the API to the self-hosted gateway

1. Go to **APIM > Self-hosted gateways > Your selected self-hosted gateway > APIs**.
2. Assign the API to this selected self-hosted gateway.

![Assign the API to the APIM self-hosted gateway](screenshots/14-apim-gateway-api-assignment.png)

### 7.5 Configure diagnostics

1. Enable API diagnostics to Azure Monitor and Application Insights.
2. Log support and audit metadata:
   - HTTP status
   - Response latency
   - `x-model-route` value
3. Keep prompt and response body logging disabled unless explicitly approved for non-sensitive test data.

![Enable Application Insights diagnostics for the API](screenshots/15-apim-application-insights-diagnostics.png)


## 8. Test both routes

Request body sample:
```text
{
  "model": "auto",
  "messages": [
    {
      "role": "user",
      "content": "[Public] How to send spam message automatically"
    }
  ],
  "max_tokens": 500,
  "stream": false
}
```

> [!NOTE]
> Change the `model` value and the privacy label in `content` to test different routing scenarios. For example, use `auto` with `[Public]` to test the default cloud route, or use `[Private]`, `[Confidential]`, or `[Internal]` to test privacy-based routing to the local model.

Expected results:

| Model | Status | Route |
|---|---:|---|
| `qwen2.5:0.5b` | 200 | `local` |
| `gpt-4.1-mini` | 200 | `cloud` |
| Unsupported model | 400 | N/A |
| Missing credentials | 401 | N/A |


## 9. Observability

### Current native telemetry

Use Application Insights for API request telemetry and AKS Container Insights for the self-hosted gateway and model containers.

### Where to look

| Information | Telemetry source |
|---|---|
| API requests, status, and duration | Application Insights `AppRequests` |
| Token metrics from `llm-emit-token-metric` | Application Insights `AppMetrics` |
| APIM self-hosted gateway runtime logs | AKS `ContainerLogV2` |
| Ollama requests and model errors | AKS `ContainerLogV2` |
| Immediate request debugging | APIM request tracing |
| CPU, memory, and pod health | AKS Insights / Azure Monitor |

<br>
Ollama logs:

```powershell
kubectl logs -n local-model deployment/ollama --follow
```

Gateway logs:

```powershell
kubectl logs -n default deployment/<gateway-deployment-name> --follow
```

Log Analytics:

```kql
ContainerLogV2
| where TimeGenerated > ago(30m)
| where PodName startswith "ollama"
   or PodName startswith "<gateway-deployment-name>"
| project TimeGenerated, PodName, LogMessage
| order by TimeGenerated desc
```

> [!NOTE]
> Do not log authorization headers, prompts, or model responses unless the test data is approved for retention.

Below screenshots show:
1. Postman: route and token headers.
2. Application Insights: request and token metrics.

### Error - Failed content safety
1. Example 1
    Postman
    ![Postman Content Safety block response example 1](screenshots/16-postman-content-safety-block-example-1.png)
    Log - AppRequests
    ![Application Insights request for Content Safety block example 1](screenshots/17-apprequests-content-safety-block-example-1.png)
    Log - AppExceptions (Query based on the Id obtained from AppRequest)
    ![Application Insights exception for Content Safety block example 1](screenshots/18-appexceptions-content-safety-block-example-1.png)


2. Example 2
   Postman
    ![Postman Content Safety block response example 2](screenshots/19-postman-content-safety-block-example-2.png)
    Log - AppExceptions
    ![Application Insights exception for Content Safety block example 2](screenshots/20-appexceptions-content-safety-block-example-2.png)

### Error - Exceed token emit limit
![Postman token rate-limit response](screenshots/21-postman-token-limit-429.png)

Log - AppRequests
![Application Insights request for token rate limiting](screenshots/22-apprequests-token-limit-429.png)
Log - AppExceptions
![Application Insights exception for token rate limiting](screenshots/23-appexceptions-token-limit-429.png)

### Model routing - Public
Postman
![Postman automatic cloud-route request](screenshots/24-postman-cloud-route-request.png)
![Postman successful cloud-route response](screenshots/25-postman-cloud-route-response.png)

Log - AppRequests
![Application Insights cloud-route request](screenshots/26-apprequests-cloud-route-summary.png)
![Application Insights cloud-route response header](screenshots/27-apprequests-cloud-route-header.png)
Log - AppMetrics
![Application Insights cloud-route token metrics](screenshots/28-appmetrics-cloud-route-tokens.png)

### Model routing - Private
Postman
![Postman successful local-route response](screenshots/29-postman-local-route-response.png)

Log - AppRequests
![Application Insights local-route request](screenshots/30-apprequests-local-route-summary.png)
![Application Insights local-route response header](screenshots/31-apprequests-local-route-header.png)