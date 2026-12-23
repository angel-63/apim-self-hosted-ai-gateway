import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
BOOTSTRAP = ROOT / "infra" / "deploy-workloads.ps1"


class InfrastructureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        az = shutil.which("az")
        cls.az = az
        cls.pwsh = shutil.which("pwsh")
        if not az or not cls.pwsh:
            raise RuntimeError("Tests require Azure CLI with Bicep and PowerShell 7.")
        build = subprocess.run(
            [az, "bicep", "build", "--file", str(ROOT / "infra" / "main.bicep"), "--stdout"],
            capture_output=True,
            text=True,
        )
        if build.returncode:
            raise RuntimeError(build.stderr)
        cls.template = json.loads(build.stdout)
        cls.resources = cls.template["resources"]
        cls.policy = ET.parse(ROOT / "policy.xml").getroot()

    def resource(self, resource_type):
        matches = [r for r in self.resources if r["type"] == resource_type]
        self.assertEqual(len(matches), 1, resource_type)
        return matches[0]

    def loaded_text(self, value):
        variable = re.fullmatch(r"\[variables\('([^']+)'\)\]", value)
        return self.template["variables"][variable[1]] if variable else value

    def settings(self):
        variables = self.template["variables"]
        return {
            "resourceGroupName": "test-rg",
            "aksName": "test-aks",
            "gatewayName": "test-gateway",
            "gatewayConfigurationUrl": "https://example.configuration.azure-api.net",
            "gatewayIdentityClientId": "11111111-1111-1111-1111-111111111111",
            "gatewayNamespace": variables["gatewayNamespace"],
            "gatewayServiceAccountName": variables["gatewayServiceAccountName"],
            "gatewayNodePoolName": variables["gatewayNodePoolName"],
            "tenantId": "22222222-2222-2222-2222-222222222222",
            "apiPath": "hybridv2/openai/v1",
        }

    def run_bootstrap(self, folder, settings, *extra):
        outputs_file = folder / "outputs.json"
        outputs_file.write_text(json.dumps({"workloads": {"value": settings}}), encoding="utf-8")
        return subprocess.run(
            [
                self.pwsh,
                "-NoProfile",
                "-File",
                str(BOOTSTRAP),
                "-DeploymentOutputsFile",
                str(outputs_file),
                "-OutputDirectory",
                str(folder / "rendered"),
                "-RenderOnly",
                *extra,
            ],
            capture_output=True,
            text=True,
        )

    def test_policy_backend_references_exist_and_policy_is_reused(self):
        backends = [r for r in self.resources if r["type"].endswith("/backends")]
        references = {
            element.attrib["backend-id"]
            for element in self.policy.iter()
            if "backend-id" in element.attrib
        }
        for backend_id in references:
            self.assertTrue(any(backend_id in r["name"] for r in backends), backend_id)
        deployed_policy = self.resource("Microsoft.ApiManagement/service/apis/policies")
        self.assertEqual(
            ET.tostring(ET.fromstring(self.loaded_text(deployed_policy["properties"]["value"]))),
            ET.tostring(self.policy),
        )
        self.assertLessEqual(len(self.policy.findall(".//llm-emit-token-metric/dimension")), 5)
        body_variable = self.policy.find("./inbound/set-variable[@name='requestBody']")
        self.assertIn("As<string>", body_variable.attrib["value"])
        self.assertIsNotNone(self.policy.find(".//authentication-managed-identity[@authentication-provider='WorkloadIdentity']"))

    def test_openapi_import_supports_chat_usage_and_subscription_authentication(self):
        api = self.resource("Microsoft.ApiManagement/service/apis")["properties"]
        definition = json.loads(self.loaded_text(api["value"]))
        operation = definition["paths"]["/chat/completions"]["post"]
        schemas = definition["components"]["schemas"]
        self.assertEqual(operation["operationId"], "createChatCompletion")
        self.assertEqual(
            operation["requestBody"]["content"]["application/json"]["schema"]["$ref"],
            "#/components/schemas/CreateChatCompletionRequest",
        )
        self.assertIn("messages", schemas["CreateChatCompletionRequest"]["required"])
        usage = schemas["CreateChatCompletionResponse"]["properties"]["usage"]["properties"]
        self.assertTrue({"prompt_tokens", "completion_tokens", "total_tokens"} <= usage.keys())
        self.assertTrue(api["subscriptionRequired"])
        self.assertEqual(api["subscriptionKeyParameterNames"]["header"], "api-key")
        for name in ("api-key", "Authorization", "Ocp-Apim-Subscription-Key"):
            self.assertIsNotNone(self.policy.find(f".//set-header[@name='{name}'][@exists-action='delete']"))
        self.assertIsNotNone(self.policy.find(".//set-query-parameter[@name='subscription-key'][@exists-action='delete']"))

    def test_diagnostics_do_not_log_bodies_or_credentials(self):
        diagnostics = self.resource("Microsoft.ApiManagement/service/apis/diagnostics")["properties"]
        self.assertTrue(diagnostics["metrics"])
        app_insights = self.resource("Microsoft.Insights/components")["properties"]
        self.assertEqual(app_insights["CustomMetricsOptedInType"], "WithDimensions")
        for pipeline in ("frontend", "backend"):
            for direction in ("request", "response"):
                message = diagnostics[pipeline][direction]
                self.assertEqual(message["body"]["bytes"], 0)
                self.assertFalse(
                    {"authorization", "api-key", "ocp-apim-subscription-key"}
                    & {header.lower() for header in message["headers"]}
                )
        self.assertIn("x-model-route", diagnostics["frontend"]["response"]["headers"])

    def test_operator_access_is_optional_and_cluster_scoped(self):
        assignments = [
            resource for resource in self.resources
            if resource["type"] == "Microsoft.Authorization/roleAssignments"
            and resource["properties"]["principalId"] == "[parameters('aksAdminUserObjectId')]"
        ]
        self.assertEqual(len(assignments), 1)
        assignment = assignments[0]
        self.assertIn("aksAdminUserObjectId", assignment["condition"])
        self.assertIn("Microsoft.ContainerService/managedClusters", assignment["scope"])
        self.assertEqual(assignment["properties"]["principalType"], "User")

    def test_container_insights_does_not_depend_on_legacy_addon_identity(self):
        association = self.resource("Microsoft.Insights/dataCollectionRuleAssociations")
        self.assertIn("dataCollectionRuleId", association["properties"])
        for resource in self.resources:
            if resource["type"] == "Microsoft.Authorization/roleAssignments":
                self.assertNotIn("omsagent", json.dumps(resource["properties"]))

    def test_parameters_support_either_group_or_user_operator(self):
        object_id = "33333333-3333-3333-3333-333333333333"
        for identity in ("GROUP", "USER"):
            with self.subTest(identity=identity), tempfile.TemporaryDirectory() as temporary:
                environment = os.environ.copy()
                environment["APIM_PUBLISHER_NAME"] = "Example organization"
                environment["APIM_PUBLISHER_EMAIL"] = "platform@example.com"
                for name in ("AKS_ADMIN_GROUP_OBJECT_ID", "AKS_ADMIN_USER_OBJECT_ID"):
                    environment.pop(name, None)
                environment[f"AKS_ADMIN_{identity}_OBJECT_ID"] = object_id
                parameters_file = Path(temporary) / "parameters.json"
                result = subprocess.run(
                    [
                        self.az, "bicep", "build-params",
                        "--file", str(ROOT / "infra" / "main.bicepparam"),
                        "--outfile", str(parameters_file),
                    ],
                    capture_output=True,
                    text=True,
                    env=environment,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                parameters = json.loads(parameters_file.read_text(encoding="utf-8-sig"))["parameters"]
                self.assertEqual(
                    parameters["aksAdminGroupObjectIds"]["value"],
                    [object_id] if identity == "GROUP" else [],
                )
                self.assertEqual(
                    parameters["aksAdminUserObjectId"]["value"],
                    object_id if identity == "USER" else "",
                )

    def test_rendered_workload_identity_and_networking_match_infrastructure(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            settings = self.settings()
            result = self.run_bootstrap(folder, settings)
            self.assertEqual(result.returncode, 0, result.stderr)
            gateway = json.loads((folder / "rendered" / "gateway-values.json").read_text(encoding="utf-8-sig"))
            collector = json.loads((folder / "rendered" / "collector-values.json").read_text(encoding="utf-8-sig"))
            self.assertEqual(gateway["gateway"]["auth"]["type"], "WorkloadIdentity")
            self.assertEqual(gateway["gateway"]["auth"]["azureAd"]["app"]["id"], settings["gatewayIdentityClientId"])
            self.assertEqual(gateway["serviceAccount"]["name"], settings["gatewayServiceAccountName"])
            self.assertFalse(gateway["secret"]["createSecret"])
            self.assertNotIn("key", gateway["gateway"]["auth"])
            for workload in (gateway, collector):
                self.assertEqual(workload["nodeSelector"]["agentpool"], settings["gatewayNodePoolName"])
                self.assertEqual(workload["service"]["type"], "ClusterIP")
            self.assertIsNone(collector["config"]["service"]["pipelines"]["logs"])
            self.assertIsNone(collector["config"]["service"]["pipelines"]["traces"])
            federation = self.resource("Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials")
            self.assertIn("gatewayNamespace", federation["properties"]["subject"])
            self.assertIn("gatewayServiceAccountName", federation["properties"]["subject"])

    def test_internal_load_balancer_requires_explicit_selection(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            result = self.run_bootstrap(folder, self.settings(), "-GatewayExposure", "InternalLoadBalancer")
            self.assertEqual(result.returncode, 0, result.stderr)
            values = json.loads((folder / "rendered" / "gateway-values.json").read_text(encoding="utf-8-sig"))
            self.assertEqual(values["service"]["type"], "LoadBalancer")
            self.assertEqual(
                values["service"]["annotations"]["service.beta.kubernetes.io/azure-load-balancer-internal"],
                "true",
            )

    def test_missing_identity_output_fails_before_rendering(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            settings = self.settings()
            del settings["gatewayIdentityClientId"]
            result = self.run_bootstrap(folder, settings)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("workloads.value.gatewayIdentityClientId is required", result.stderr)
            self.assertFalse((folder / "rendered").exists())

    def test_failed_install_stops_before_model_or_gateway_deployment(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            outputs_file = folder / "outputs.json"
            outputs_file.write_text(json.dumps({"workloads": {"value": self.settings()}}), encoding="utf-8")
            script = r"""
param($Bootstrap, $Outputs, $Commands)
function global:az { $global:LASTEXITCODE = 0 }
function global:kubelogin { $global:LASTEXITCODE = 0 }
function global:kubectl {
    Add-Content -LiteralPath $Commands -Value ($args -join ' ')
    $global:LASTEXITCODE = 0
}
function global:helm { $global:LASTEXITCODE = 23 }
& $Bootstrap -DeploymentOutputsFile $Outputs
"""
            harness = folder / "failed-install.ps1"
            harness.write_text(script, encoding="utf-8")
            commands = folder / "commands.txt"
            result = subprocess.run(
                [self.pwsh, "-NoProfile", "-File", str(harness), str(BOOTSTRAP), str(outputs_file), str(commands)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("helm failed with exit code 23", result.stderr)
            self.assertNotIn(" apply ", commands.read_text(encoding="utf-8"))
            self.assertNotIn("Workloads installed", result.stdout)


if __name__ == "__main__":
    unittest.main()
