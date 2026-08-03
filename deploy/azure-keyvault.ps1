# Azure Key Vault integration
$ErrorActionPreference = 'Stop'
$name = 'diabetic-prediction-model-deeplearning-main'; $group = 'anycloud-rg'; $loc = 'eastus'; $kv = 'kvdiabeticpredictionmo'
Write-Host "Key Vault: $kv"
if (-not (az keyvault show -n $kv -g $group 2>$null)) { az keyvault create -n $kv -g $group -l $loc --enable-rbac-authorization false }
az containerapp identity assign -n $name -g $group --system-assigned | Out-Null
$principalId = az containerapp identity show -n $name -g $group --query principalId -o tsv
az keyvault set-policy -n $kv --object-id $principalId --secret-permissions get list
Write-Host 'List:'; az keyvault secret list --vault-name $kv -o table
Write-Host "Set example: az keyvault secret set --vault-name $kv --name openai-api-key --value YOUR_KEY"
Write-Host "Link: az containerapp secret set -n $name -g $group --secrets openai-api-key=keyvaultref:https://$kv.vault.azure.net/secrets/openai-api-key,identityref:system"
