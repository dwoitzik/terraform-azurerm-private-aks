# Azure Private AKS: Zero-Trust Edition

[![Terraform Registry](https://img.shields.io/badge/registry-dwoitzik%2Fprivate--aks-844FBA?logo=terraform)](https://registry.terraform.io/modules/dwoitzik/private-aks/azurerm/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE.txt)
[![CI](https://github.com/dwoitzik/terraform-azurerm-private-aks/actions/workflows/tf-linter.yml/badge.svg)](https://github.com/dwoitzik/terraform-azurerm-private-aks/actions/workflows/tf-linter.yml)

> **Status: pre-1.0.** CI runs `terraform fmt`, `validate`, and `tflint` on every push, but this has never been through `terraform plan`/`apply` against a real Azure subscription. That proves syntax, not that it works. 0.2.0 is the proof: it passed every check and could not have been created (see [Upgrading from 0.2.x](#upgrading-from-02x)). Reaching 1.0 needs a real plan-and-apply pass, which needs the operator (an Azure subscription, credentials, and someone watching the apply).

A private AKS cluster with no public API endpoint, no public node IPs, and no default outbound path. Every packet a node sends leaves through a firewall you control, not through AKS's default Standard Load Balancer SNAT.

```
                         ┌─────────────────────┐
                         │   Azure Firewall     │  ← you supply the IP
                         │  (existing / NVA)     │
                         └──────────┬───────────┘
                                    │ UDR: 0.0.0.0/0
                         ┌──────────┴───────────┐
                         │   vnet-aks            │
                         │                       │
              ┌──────────┴──────────┐  ┌─────────┴──────────┐
              │  snet-aks-nodes     │  │ snet-private-       │
              │  (NSG, Azure rules) │  │ endpoints            │
              │                     │  │  - ACR (Premium)     │
              │  Private AKS        │  │  - Key Vault         │
              │  (no public FQDN)   │  │                      │
              └─────────────────────┘  └─────────────────────┘
```

This is the missing product between [azure-network-hub-spoke](https://github.com/dwoitzik/terraform-azurerm-hub-spoke) (the network) and [azure-firewall-forced-tunneling](https://github.com/dwoitzik/terraform-azurerm-firewall-forced-tunneling) (the egress control): the workload cluster that sits behind both.

## Features

- **No public API endpoint**: `private_cluster_enabled = true`, `private_cluster_public_fqdn_enabled = false`. Reach the control plane from inside the VNet, a peered network, or a VPN, never from the internet.
- **Forced tunneling by default**: `outbound_type = "userDefinedRouting"` plus a Route Table sending `0.0.0.0/0` through your firewall's private IP. AKS cannot silently fall back to its own outbound path.
- **User-assigned cluster identity**: a private cluster with its own private DNS zone needs one. The module creates it and assigns `Private DNS Zone Contributor` on the zone and `Network Contributor` on the VNet and the route table before the cluster is created.
- **Node subnet NSG without custom rules**: Azure's default rules deny inbound traffic from the internet and allow traffic inside the virtual network and from the Azure Load Balancer. The module adds no deny rule of its own, because NSG rules also apply inside a subnet and AKS does not support blocking traffic between its nodes. Restrict pod traffic with Kubernetes network policies.
- **Opt-in logging**: set `log_analytics_workspace_id` and the AKS control plane logs, the ACR login and repository events and the Key Vault audit log go to that workspace. Default is off.
- **Private-endpoint-only ACR**: Premium SKU, `public_network_access_enabled = false`, `admin_enabled = false`. Nodes pull images via the kubelet's own managed identity (`AcrPull` role), never a shared credential.
- **Private-endpoint-only Key Vault**: RBAC-authorized, `public_network_access_enabled = false`. Kubelet identity gets `Key Vault Secrets User`, ready for the CSI Secrets Store driver.
- **Centralized Private DNS Zones**: `privatelink.<region>.azmk8s.io`, `privatelink.azurecr.io`, `privatelink.vaultcore.azure.net`, all with a DINE-policy-safe `lifecycle.ignore_changes` block so Terraform state doesn't fight Azure Policy remediation (same pattern as the hub-spoke module).
- **Azure CNI + network policy engine**: pod-to-pod NetworkPolicy enforcement. `network_policy` defaults to `azure` (Azure Network Policy Manager), which AKS supports on Linux nodes only until 2028-09-30; set it to `calico` for new clusters you plan to keep.

## Prerequisites

- Terraform `>= 1.5.0`
- Azure CLI (`az login`)
- An active Azure Subscription. Contributor is not enough: the module creates role assignments, so the deploying principal needs `Owner` or `User Access Administrator` (or `Role Based Access Control Administrator`) on the target scope as well
- **An existing firewall or NVA with a known private IP**: this module refuses to guess one for you. If you don't have one yet, deploy [azure-firewall-forced-tunneling](https://github.com/dwoitzik/terraform-azurerm-firewall-forced-tunneling) first.

## Usage

```hcl
provider "azurerm" {
  features {}
}

module "private_aks" {
  source  = "dwoitzik/private-aks/azurerm"
  version = "~> 0.3"

  environment         = "prod"
  firewall_private_ip = "10.0.0.4" # your Azure Firewall / NVA private IP

  acr_name       = "acrprivateexample"      # globally unique, no hyphens
  key_vault_name = "kv-aks-private-example" # globally unique
}
```

The module declares `required_providers` but no `provider` block: you configure `azurerm` (subscription, credentials, `features {}`) in your root module, as above.

At minimum, set `firewall_private_ip` to your firewall's actual private IP, and pick globally-unique `acr_name` / `key_vault_name` values. A complete, runnable configuration lives in [`examples/basic`](examples/basic):

```bash
git clone https://github.com/dwoitzik/terraform-azurerm-private-aks.git
cd terraform-azurerm-private-aks/examples/basic
terraform init
terraform plan
terraform apply
```

### Connect to the private cluster

The API server has no public FQDN. From a machine inside the VNet (or peered/VPN-connected to it):

```bash
az aks get-credentials --resource-group <rg_name>-<environment> --name <aks_cluster_name>-<environment>
kubectl get nodes
```

## Logging

Azure keeps resource logs only once a diagnostic setting routes them somewhere. By default the module creates none. Pass the resource ID of an existing Log Analytics workspace to switch it on:

```hcl
module "private_aks" {
  # ...
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this.id
}
```

That sends `kube-audit-admin`, `kube-apiserver`, `kube-controller-manager` and `guard` from the cluster, `ContainerRegistryLoginEvents` and `ContainerRegistryRepositoryEvents` from the registry and `AuditEvent` from the Key Vault, plus metrics. `kube-audit-admin` leaves out `get` and `list` requests; the full `kube-audit` category is much larger and is not enabled here.

## Upgrading from 0.2.x

0.2.0 could not create a cluster. It combined a system-assigned identity with a custom private DNS zone, and the azurerm provider stops that at apply time with `a user assigned identity or a service principal must be used when using a custom private dns zone`. `terraform validate` does not catch it. So there should be no 0.2.x cluster to upgrade; if you have partial state from a failed apply, 0.3.0 should plan the missing resources on top of it and update the NSG in place.

What changed:

- **Identity**: the cluster now uses a user-assigned identity created by the module, with `Private DNS Zone Contributor` on the AKS private DNS zone and `Network Contributor` on the VNet and the route table ([private cluster with a custom private DNS zone](https://learn.microsoft.com/azure/aks/private-clusters), [managed identity role assignments](https://learn.microsoft.com/azure/aks/use-managed-identity)).
- **NSG**: the `DenyAllInbound` rule at priority 4096 is gone. It also matched traffic inside the node subnet, and Microsoft states that blocking internal subnet traffic with NSGs is not supported for AKS ([outbound network and FQDN rules](https://learn.microsoft.com/azure/aks/outbound-rules-control-egress)). The NSG stays attached with Azure's default rules.
- **New inputs** `log_analytics_workspace_id` (default `null`) and `network_policy` (default `azure`, the 0.2.x value), new output `cluster_identity_principal_id`.

## Upgrading from 0.1.x

0.2.0 moves the module from `terraform/` to the repository root, the standard Terraform Registry layout. Two changes for callers:

- **Source path**: drop the `//terraform` subdirectory. `git::https://github.com/dwoitzik/terraform-azurerm-private-aks.git//terraform?ref=v0.1.0` becomes `dwoitzik/private-aks/azurerm` with `version = "~> 0.2"` (or the Git URL without `//terraform`).
- **Providers**: the module no longer contains a `provider "azurerm"` block. Add one (with `features {}`) to your root module.

Resource addresses, inputs and outputs are unchanged, so no `moved` blocks or state surgery are needed: switch the source, add the provider block, run `terraform init -upgrade`, and `terraform plan` should show no changes.

## Repository Structure

```
.
├── main.tf                   # VNet, subnets, NSG, UDR, Private DNS, the AKS cluster
├── acr.tf                    # Private-endpoint-only Container Registry + AcrPull role
├── keyvault.tf               # Private-endpoint-only Key Vault (RBAC) + Secrets User role
├── variables.tf              # Input variable definitions
├── outputs.tf                # Cluster ID, private FQDN, subnet/registry/vault IDs
├── versions.tf               # Terraform and provider version constraints
├── .tflint.hcl               # azurerm ruleset config
└── examples/
    └── basic/                # Runnable example with the provider block and realistic values
```

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.5.0 |
| <a name="requirement_azurerm"></a> [azurerm](#requirement\_azurerm) | ~> 3.100.0 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_azurerm"></a> [azurerm](#provider\_azurerm) | ~> 3.100.0 |

## Modules

No modules.

## Resources

| Name | Type |
| ---- | ---- |
| [azurerm_container_registry.this](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/container_registry) | resource |
| [azurerm_key_vault.this](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/key_vault) | resource |
| [azurerm_kubernetes_cluster.this](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/kubernetes_cluster) | resource |
| [azurerm_monitor_diagnostic_setting.acr](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/monitor_diagnostic_setting) | resource |
| [azurerm_monitor_diagnostic_setting.aks](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/monitor_diagnostic_setting) | resource |
| [azurerm_monitor_diagnostic_setting.kv](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/monitor_diagnostic_setting) | resource |
| [azurerm_network_security_group.aks_nodes](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/network_security_group) | resource |
| [azurerm_private_dns_zone.acr](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/private_dns_zone) | resource |
| [azurerm_private_dns_zone.aks](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/private_dns_zone) | resource |
| [azurerm_private_dns_zone.kv](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/private_dns_zone) | resource |
| [azurerm_private_dns_zone_virtual_network_link.acr](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/private_dns_zone_virtual_network_link) | resource |
| [azurerm_private_dns_zone_virtual_network_link.aks](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/private_dns_zone_virtual_network_link) | resource |
| [azurerm_private_dns_zone_virtual_network_link.kv](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/private_dns_zone_virtual_network_link) | resource |
| [azurerm_private_endpoint.acr](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/private_endpoint) | resource |
| [azurerm_private_endpoint.kv](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/private_endpoint) | resource |
| [azurerm_resource_group.rg](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/resource_group) | resource |
| [azurerm_role_assignment.aks_acr_pull](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
| [azurerm_role_assignment.aks_dns](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
| [azurerm_role_assignment.aks_kv_secrets_user](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
| [azurerm_role_assignment.aks_route_table](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
| [azurerm_role_assignment.aks_vnet](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
| [azurerm_route_table.aks_egress](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/route_table) | resource |
| [azurerm_subnet.aks_nodes](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/subnet) | resource |
| [azurerm_subnet.private_endpoints](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/subnet) | resource |
| [azurerm_subnet_network_security_group_association.aks_nodes](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/subnet_network_security_group_association) | resource |
| [azurerm_subnet_route_table_association.aks_nodes](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/subnet_route_table_association) | resource |
| [azurerm_user_assigned_identity.aks](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/user_assigned_identity) | resource |
| [azurerm_virtual_network.aks](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/virtual_network) | resource |
| [azurerm_client_config.current](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/data-sources/client_config) | data source |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_environment"></a> [environment](#input\_environment) | The environment name (e.g., dev, test, prod). | `string` | n/a | yes |
| <a name="input_firewall_private_ip"></a> [firewall\_private\_ip](#input\_firewall\_private\_ip) | Private IP of an Azure Firewall (or NVA) to force-tunnel all node egress through<br/>via a User Defined Route. This module never puts the AKS API server or nodes on<br/>the public internet, so this is required, not optional. Pair with<br/>github.com/dwoitzik/azure-firewall-forced-tunneling if you don't already have a<br/>firewall deployed. | `string` | n/a | yes |
| <a name="input_acr_name"></a> [acr\_name](#input\_acr\_name) | Globally unique ACR name (5-50 alphanumeric characters, no hyphens). Only used if deploy\_acr is true. | `string` | `"acrprivatebase"` | no |
| <a name="input_aks_cluster_name"></a> [aks\_cluster\_name](#input\_aks\_cluster\_name) | Name of the AKS cluster. | `string` | `"aks-private-base"` | no |
| <a name="input_aks_subnet_cidr"></a> [aks\_subnet\_cidr](#input\_aks\_subnet\_cidr) | CIDR block for the AKS node subnet. | `list(string)` | <pre>[<br/>  "10.10.1.0/24"<br/>]</pre> | no |
| <a name="input_deploy_acr"></a> [deploy\_acr](#input\_deploy\_acr) | Whether to deploy a private-endpoint-only Container Registry wired to the cluster's kubelet identity. | `bool` | `true` | no |
| <a name="input_deploy_key_vault"></a> [deploy\_key\_vault](#input\_deploy\_key\_vault) | Whether to deploy a private-endpoint-only Key Vault. | `bool` | `true` | no |
| <a name="input_key_vault_name"></a> [key\_vault\_name](#input\_key\_vault\_name) | Globally unique Key Vault name (3-24 alphanumeric/hyphen characters). Only used if deploy\_key\_vault is true. | `string` | `"kv-aks-private-base"` | no |
| <a name="input_kubernetes_version"></a> [kubernetes\_version](#input\_kubernetes\_version) | Kubernetes version. Leave null to use the current AKS default. | `string` | `null` | no |
| <a name="input_location"></a> [location](#input\_location) | Azure Region for the deployment | `string` | `"westeurope"` | no |
| <a name="input_log_analytics_workspace_id"></a> [log\_analytics\_workspace\_id](#input\_log\_analytics\_workspace\_id) | Resource ID of a Log Analytics workspace. When set, the module sends the AKS control plane logs (kube-audit-admin, kube-apiserver, kube-controller-manager, guard), the ACR login and repository events and the Key Vault AuditEvent log to it. Default null: no diagnostic settings. | `string` | `null` | no |
| <a name="input_network_policy"></a> [network\_policy](#input\_network\_policy) | Network policy engine for the cluster: 'azure' (Azure Network Policy Manager, the 0.2.x value) or 'calico'. AKS ends support for Azure Network Policy Manager on Linux nodes on 2028-09-30. | `string` | `"azure"` | no |
| <a name="input_node_count"></a> [node\_count](#input\_node\_count) | Number of nodes in the default node pool. | `number` | `2` | no |
| <a name="input_node_vm_size"></a> [node\_vm\_size](#input\_node\_vm\_size) | VM size for the default node pool. | `string` | `"Standard_D2s_v5"` | no |
| <a name="input_pe_subnet_cidr"></a> [pe\_subnet\_cidr](#input\_pe\_subnet\_cidr) | CIDR block for the Private Endpoint subnet (ACR, Key Vault). | `list(string)` | <pre>[<br/>  "10.10.2.0/24"<br/>]</pre> | no |
| <a name="input_rg_name"></a> [rg\_name](#input\_rg\_name) | Name of the Resource Group | `string` | `"rg-aks-private-base"` | no |
| <a name="input_sku_tier"></a> [sku\_tier](#input\_sku\_tier) | AKS control plane SKU tier. 'Free' has no uptime SLA; use 'Standard' for production. | `string` | `"Free"` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | Standard tags to apply to all resources. | `map(string)` | `{}` | no |
| <a name="input_tenant_id"></a> [tenant\_id](#input\_tenant\_id) | Azure AD tenant ID for Key Vault access policies. Only used if deploy\_key\_vault is true. | `string` | `null` | no |
| <a name="input_vnet_cidr"></a> [vnet\_cidr](#input\_vnet\_cidr) | CIDR block for the AKS VNet. | `list(string)` | <pre>[<br/>  "10.10.0.0/16"<br/>]</pre> | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_acr_id"></a> [acr\_id](#output\_acr\_id) | The ID of the Container Registry, if deployed. |
| <a name="output_aks_cluster_id"></a> [aks\_cluster\_id](#output\_aks\_cluster\_id) | The ID of the AKS cluster. |
| <a name="output_aks_cluster_name"></a> [aks\_cluster\_name](#output\_aks\_cluster\_name) | The name of the AKS cluster. |
| <a name="output_aks_private_fqdn"></a> [aks\_private\_fqdn](#output\_aks\_private\_fqdn) | The private FQDN of the AKS API server. Only resolvable from inside the VNet (or a peered/connected network). |
| <a name="output_aks_subnet_id"></a> [aks\_subnet\_id](#output\_aks\_subnet\_id) | The ID of the AKS node subnet. |
| <a name="output_cluster_identity_principal_id"></a> [cluster\_identity\_principal\_id](#output\_cluster\_identity\_principal\_id) | Principal ID of the user-assigned identity of the cluster control plane. |
| <a name="output_key_vault_id"></a> [key\_vault\_id](#output\_key\_vault\_id) | The ID of the Key Vault, if deployed. |
| <a name="output_private_endpoint_subnet_id"></a> [private\_endpoint\_subnet\_id](#output\_private\_endpoint\_subnet\_id) | The ID of the subnet used for Private Endpoints (ACR, Key Vault). |
| <a name="output_vnet_id"></a> [vnet\_id](#output\_vnet\_id) | The ID of the AKS Virtual Network. |
<!-- END_TF_DOCS -->

## Known Limitations

This template deliberately keeps scope minimal:

- **You must already have a firewall.** This module does not deploy one. See [azure-firewall-forced-tunneling](https://github.com/dwoitzik/terraform-azurerm-firewall-forced-tunneling).
- **Single node pool.** No separate system/user node pool split, no spot node pools, no cluster autoscaler wiring. Extend `main.tf` for production multi-pool topologies.
- **Never applied.** Everything above is checked with `terraform validate`, TFLint and Checkov and against the provider source and Microsoft's documentation, not against a subscription. Role assignments can take a few minutes to propagate; if the first apply fails at the cluster with an authorization error, run it again.
- **Node subnet is not locked down by an NSG.** Inbound from the internet is denied by Azure's default rule, everything inside the virtual network (including peered networks) is allowed. "Zero-Trust" in the title refers to the private API server, the forced egress path and the private endpoints, not to segmentation inside the VNet.
- **Azure Network Policy Manager is on its way out.** The default `network_policy = "azure"` is supported on Linux nodes until 2028-09-30 ([network policies in AKS](https://learn.microsoft.com/azure/aks/use-network-policies)).
- **No Azure AD / Entra RBAC integration wired up**: cluster auth is the AKS-managed local accounts path by default. Add `azure_active_directory_role_based_access_control` yourself if you need Entra-integrated `kubectl` auth.
- **`sku_tier` defaults to `Free`**: no uptime SLA. Set it to `Standard` for production.

---

## Write-up

Why `outbound_type = "userDefinedRouting"` matters for a zero-trust cluster, how the Private DNS zones fit together, and what the firewall has to allow for AKS to work at all:

**[Private AKS on Azure: No Public API Server, No Public Node IPs, No Default Outbound](https://woitzik.dev/blog/azure-private-aks-zero-trust/)**

Regulated environments (ISO 27001, NIS2, KRITIS) need proof that a workload cluster can't reach the internet except through an inspected path, and that the control plane isn't sitting on a public IP anyone can port-scan. Both are the actual default here, not a hardening step you have to remember to apply later.

---

## License

MIT. Free to use, modify, and distribute.

*Built by [David Woitzik](https://woitzik.dev) · [LinkedIn](https://linkedin.com/in/david-woitzik)*
