$ErrorActionPreference = 'Stop'
$group = 'anycloud-rg'
$location = 'eastus'
$name = 'diabetic-prediction-model-deeplearning-main'
$port = 8501
$acr = 'ac' + ($name -replace '[^a-z0-9]', '')
if ($acr.Length -lt 5) { $acr = 'anycloudapp' }
if ($acr.Length -gt 40) { $acr = $acr.Substring(0,40) }
$image = "$acr.azurecr.io/${name}:latest"
$envName = "$name-env"
$loginServer = "$acr.azurecr.io"
Set-Location (Split-Path $PSScriptRoot -Parent)
if ($AwsAccessKeyId -and $AwsSecretAccessKey) { $env:AWS_ACCESS_KEY_ID = $AwsAccessKeyId; $env:AWS_SECRET_ACCESS_KEY = $AwsSecretAccessKey; Remove-Item Env:AWS_PROFILE -ErrorAction SilentlyContinue; Write-Host ('Using session Access Key ...'+ $AwsAccessKeyId.Substring([Math]::Max(0,$AwsAccessKeyId.Length-4))) } elseif ($AwsProfile) { $env:AWS_PROFILE = $AwsProfile; Write-Host ('Using AWS profile: ' + $AwsProfile) } else { Write-Host 'Using AWS default profile/credentials' }
Write-Host 'Billing guard: will not create VPC/subnets/SG/ALB; reuses cluster/service/log group when present'
if (-not (Test-Path '.\Dockerfile')) { throw 'Dockerfile missing in project root' }
az account show | Out-Null
az extension add --name containerapp --upgrade --yes | Out-Null
foreach ($p in @('Microsoft.App','Microsoft.OperationalInsights','Microsoft.ContainerRegistry','Microsoft.Storage','Microsoft.Insights','Microsoft.Network')) { az provider register -n $p --wait }
az group create --name $group --location $location --only-show-errors | Out-Null
if (-not (az acr show -n $acr -g $group 2>$null)) { az acr create -n $acr -g $group --location $location --sku Basic --admin-enabled true --only-show-errors }
az acr update -n $acr --admin-enabled true --only-show-errors | Out-Null
az acr login -n $acr
docker build --build-arg APP_PORT=$port -t $image .
docker push $image
New-Item -ItemType Directory -Force -Path '.\deploy' | Out-Null
if (-not (Test-Path '.\deploy\azure-ensure-env.ps1')) { throw 'deploy/azure-ensure-env.ps1 missing - re-run Deploy from AnyCloud (it writes this file automatically)' }
& '.\deploy\azure-ensure-env.ps1' -EnvName $envName -Group $group -Location $location
if ($LASTEXITCODE -ne 0) { throw 'azure-ensure-env.ps1 failed' }
$marker = Join-Path $env:TEMP 'anycloud-azure-env-id.txt'
if (Test-Path -LiteralPath $marker) { $envResourceId = (Get-Content -LiteralPath $marker -Raw).Trim() } else { $envResourceId = $envName }
if (-not $envResourceId) { $envResourceId = $envName }
$u = az acr credential show -n $acr --query username -o tsv
$pw = az acr credential show -n $acr --query passwords[0].value -o tsv
if (az containerapp show -n $name -g $group 2>$null) {
  az containerapp update -n $name -g $group --image $image --set-env-vars PORT=$port --cpu 0.5 --memory 1.0Gi --min-replicas 1 --max-replicas 3 --only-show-errors
} else {
  az containerapp create -n $name -g $group --environment $envResourceId --image $image --target-port $port --ingress external --transport auto --registry-server $loginServer --registry-username $u --registry-password $pw --cpu 0.5 --memory 1.0Gi --min-replicas 1 --max-replicas 3 --env-vars PORT=$port --only-show-errors
}
az containerapp ingress enable -n $name -g $group --type external --target-port $port --transport auto --only-show-errors
az containerapp registry set -n $name -g $group --server $loginServer --username $u --password $pw --only-show-errors
Start-Sleep -Seconds 10
az containerapp show -n $name -g $group -o json
az containerapp revision list -n $name -g $group -o table
az containerapp logs show -n $name -g $group --tail 50 --type console
$fqdn = az containerapp show -n $name -g $group --query properties.configuration.ingress.fqdn -o tsv
Write-Host "PUBLIC URL: https://$fqdn"
