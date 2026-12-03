output "aks_cluster_name" {
  description = "Name of the private AKS cluster, for `az aks get-credentials`."
  value       = module.private_aks.aks_cluster_name
}

output "aks_private_fqdn" {
  description = "Private FQDN of the AKS API server, resolvable only from inside the VNet or a connected network."
  value       = module.private_aks.aks_private_fqdn
}

output "acr_id" {
  description = "ID of the private-endpoint-only Container Registry."
  value       = module.private_aks.acr_id
}
