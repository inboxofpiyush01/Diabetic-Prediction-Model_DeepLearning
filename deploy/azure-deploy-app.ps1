param(
  [string]$Name = "diabetic-prediction-model-deeplearning-main",
  [string]$Group = "anycloud-rg",
  [string]$EnvName = "diabetic-prediction-model-deeplearning-main-env",
  [string]$Image = "acsmartllmgateway.azurecr.io/diabetic-prediction-model-deeplearning-main:latest",
  [string]$Server = "acsmartllmgateway.azurecr.io",
  [string]$Acr = "acsmartllmgateway",
  [string]$Port = "8501",
  [string]$KvName = "kvdiabeticpredictionmo",
  [string]$Location = "eastus"
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-AcsStep([string]$Message) { Write-Host ('>>> ' + $Message) }
function Write-AcsInfo([string]$Message) { Write-Host ('    ' + $Message) }
function Fail-Acs {
  param([string]$Message, [int]$Code = 1)
  Write-Host ''
  Write-Host '===== AZURE APP DEPLOY FAILED =====' -ForegroundColor Red
  Write-Host ('Error: ' + $Message)
  Write-Host 'Check: az login, Docker, Key Vault / App providers Registered, Runtime API keys, Dockerfile, env marker from step 8'
  exit $Code
}

try {
  Write-Host '===== Deploy + secrets management + Key Vault ====='
  $marker = Join-Path $env:TEMP 'anycloud-azure-env-id.txt'
  $envResourceId = $null
  if (Test-Path -LiteralPath $marker) {
    $envResourceId = (Get-Content -LiteralPath $marker -Raw).Trim()
  }
  if (-not $envResourceId) { $envResourceId = $EnvName }
  if (-not $envResourceId) { Fail-Acs 'No environment id. Re-run step 8 (azure-ensure-env.ps1) first.' 12 }
  Write-AcsInfo ('environment=' + $envResourceId)

  if (-not (Get-Command az -ErrorAction SilentlyContinue)) { Fail-Acs 'Azure CLI (az) not found on PATH.' 3 }

  Write-AcsStep 'Reading ACR credentials...'
  $u = az acr credential show --name $Acr --query username -o tsv
  if ($LASTEXITCODE -ne 0 -or -not $u) { Fail-Acs ('Could not read ACR username for ' + $Acr + '. Enable admin user: az acr update -n ' + $Acr + ' --admin-enabled true') 13 }
  $pw = az acr credential show --name $Acr --query passwords[0].value -o tsv
  if ($LASTEXITCODE -ne 0 -or -not $pw) { Fail-Acs ('Could not read ACR password for ' + $Acr) 14 }

  Write-AcsStep 'Create or update Container App...'
  $ErrorActionPreference = 'Continue'
  $exists = az containerapp show --name $Name --resource-group $Group -o none 2>$null
  $showCode = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  if ($showCode -eq 0) {
    Write-AcsInfo 'App exists — updating image/scale'
    az containerapp update --name $Name --resource-group $Group --image $Image --cpu 0.5 --memory 1.0Gi --min-replicas 1 --max-replicas 3 --only-show-errors
    if ($LASTEXITCODE -ne 0) { Fail-Acs 'containerapp update failed' 15 }
  } else {
    Write-AcsInfo 'App missing — creating'
    az containerapp create --name $Name --resource-group $Group --environment $envResourceId --image $Image --target-port $Port --ingress external --transport auto --registry-server $Server --registry-username $u --registry-password $pw --cpu 0.5 --memory 1.0Gi --min-replicas 1 --max-replicas 3 --env-vars PORT=$Port --only-show-errors
    if ($LASTEXITCODE -ne 0) { Fail-Acs ('containerapp create failed (environment=' + $envResourceId + '). Confirm env is Succeeded and image was pushed.') 16 }
  }

  Write-AcsStep 'Configuring ingress + registry...'
  az containerapp ingress enable --name $Name --resource-group $Group --type external --target-port $Port --transport auto --only-show-errors
  if ($LASTEXITCODE -ne 0) { Write-AcsInfo 'ingress enable soft-failed (may already be set)' }
  az containerapp registry set --name $Name --resource-group $Group --server $Server --username $u --password $pw --only-show-errors
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'containerapp registry set failed' 17 }

  Write-AcsStep 'Assigning system-managed identity...'
  az containerapp identity assign --name $Name --resource-group $Group --system-assigned --only-show-errors | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'identity assign failed' 18 }
  $principalId = az containerapp identity show --name $Name --resource-group $Group --query principalId -o tsv
  if (-not $principalId) { Fail-Acs 'managed identity principalId missing after assign' 19 }
  Write-AcsInfo ('principalId=' + $principalId)

  Write-AcsStep 'Ensuring Key Vault...'
  $subscriptionId = az account show --query id -o tsv 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $subscriptionId) { Fail-Acs 'Could not determine the active Azure subscription.' 22 }
  $ErrorActionPreference = 'Continue'
  $existingKvGroup = az keyvault show --name $KvName --query resourceGroup -o tsv 2>$null
  $kvExists = ($LASTEXITCODE -eq 0 -and $existingKvGroup -eq $Group)
  $ErrorActionPreference = 'Stop'
  if (-not $kvExists) {
    # Key Vault DNS names are global. Derive a stable subscription-scoped
    # fallback instead of failing on another tenant or a soft-deleted vault.
    $seed = $subscriptionId + '|' + $Group + '|' + $Name
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $suffix = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($seed))).Replace('-', '').ToLower()).Substring(0, 8) } finally { $sha.Dispose() }
    $prefixLength = 24 - 1 - $suffix.Length
    $prefix = ($KvName.ToLower() -replace '[^a-z0-9-]', '').Trim('-')
    if ($prefix.Length -gt $prefixLength) { $prefix = $prefix.Substring(0, $prefixLength).TrimEnd('-') }
    if ($prefix.Length -lt 3) { $prefix = 'anycloudkv' }
    $candidate = $prefix + '-' + $suffix
    $ErrorActionPreference = 'Continue'
    $candidateGroup = az keyvault show --name $candidate --query resourceGroup -o tsv 2>$null
    $candidateExists = ($LASTEXITCODE -eq 0 -and $candidateGroup -eq $Group)
    $ErrorActionPreference = 'Stop'
    if ($candidateExists) { Write-AcsInfo ('Reusing collision-safe Key Vault ' + $candidate); $KvName = $candidate; $kvExists = $true }
    else {
      $available = az keyvault check-name --name $candidate --query nameAvailable -o tsv 2>$null
      if ($LASTEXITCODE -ne 0) { Fail-Acs ('Could not check Key Vault name availability for ' + $candidate) 22 }
      if ($available -ne 'true') { Fail-Acs ('Both preferred and deterministic Key Vault names are unavailable. Preferred=' + $KvName + ', fallback=' + $candidate + '. Check soft-deleted vaults with: az keyvault list-deleted') 22 }
      Write-AcsInfo ('Preferred name unavailable; using collision-safe Key Vault ' + $candidate)
      $KvName = $candidate
    }
  }
  if (-not $kvExists) {
    az keyvault create --name $KvName --resource-group $Group --location $Location --enable-rbac-authorization false --only-show-errors
    if ($LASTEXITCODE -ne 0) { Fail-Acs ('Key Vault create failed for collision-safe name ' + $KvName + '. Check permissions, policy, and soft-deleted vaults.') 22 }
  }
  az keyvault set-policy --name $KvName --object-id $principalId --secret-permissions get list --only-show-errors
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'keyvault set-policy for managed identity failed' 23 }
  $ErrorActionPreference = 'Continue'
  $upn = az account show --query user.name -o tsv 2>$null
  if ($upn) { az keyvault set-policy --name $KvName --secret-permissions get list set delete --upn $upn --only-show-errors 2>$null | Out-Null }
  $ErrorActionPreference = 'Stop'

  Write-AcsStep 'Writing secrets to Key Vault...'
  $SecretValue = [Environment]::GetEnvironmentVariable('CEREBRAS_API_KEY', 'Process')
  if (-not $SecretValue) { Fail-Acs 'Session secret value is missing for CEREBRAS_API_KEY. Re-enter Runtime API keys and deploy again.' 20 }
  az keyvault secret set --vault-name $KvName --name 'cerebras-api-key' --value $SecretValue --only-show-errors | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'Key Vault rejected secret CEREBRAS_API_KEY.' 20 }
  $SecretValue = $null
  $SecretValue = [Environment]::GetEnvironmentVariable('GROQ_API_KEY', 'Process')
  if (-not $SecretValue) { Fail-Acs 'Session secret value is missing for GROQ_API_KEY. Re-enter Runtime API keys and deploy again.' 20 }
  az keyvault secret set --vault-name $KvName --name 'groq-api-key' --value $SecretValue --only-show-errors | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'Key Vault rejected secret GROQ_API_KEY.' 20 }
  $SecretValue = $null
  $SecretValue = [Environment]::GetEnvironmentVariable('GEMINI_API_KEY', 'Process')
  if (-not $SecretValue) { Fail-Acs 'Session secret value is missing for GEMINI_API_KEY. Re-enter Runtime API keys and deploy again.' 20 }
  az keyvault secret set --vault-name $KvName --name 'gemini-api-key' --value $SecretValue --only-show-errors | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'Key Vault rejected secret GEMINI_API_KEY.' 20 }
  $SecretValue = $null
  $SecretValue = [Environment]::GetEnvironmentVariable('OPENAI_API_KEY', 'Process')
  if (-not $SecretValue) { Fail-Acs 'Session secret value is missing for OPENAI_API_KEY. Re-enter Runtime API keys and deploy again.' 20 }
  az keyvault secret set --vault-name $KvName --name 'openai-api-key' --value $SecretValue --only-show-errors | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'Key Vault rejected secret OPENAI_API_KEY.' 20 }
  $SecretValue = $null
  $SecretValue = [Environment]::GetEnvironmentVariable('ANTHROPIC_API_KEY', 'Process')
  if (-not $SecretValue) { Fail-Acs 'Session secret value is missing for ANTHROPIC_API_KEY. Re-enter Runtime API keys and deploy again.' 20 }
  az keyvault secret set --vault-name $KvName --name 'anthropic-api-key' --value $SecretValue --only-show-errors | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'Key Vault rejected secret ANTHROPIC_API_KEY.' 20 }
  $SecretValue = $null
  Write-AcsStep 'Attaching Key Vault secret refs on Container App...'
  $ErrorActionPreference = 'Continue'
  az containerapp secret set --name $Name --resource-group $Group --secrets cerebras-api-key=keyvaultref:https://$KvName.vault.azure.net/secrets/cerebras-api-key,identityref:system groq-api-key=keyvaultref:https://$KvName.vault.azure.net/secrets/groq-api-key,identityref:system gemini-api-key=keyvaultref:https://$KvName.vault.azure.net/secrets/gemini-api-key,identityref:system openai-api-key=keyvaultref:https://$KvName.vault.azure.net/secrets/openai-api-key,identityref:system anthropic-api-key=keyvaultref:https://$KvName.vault.azure.net/secrets/anthropic-api-key,identityref:system --only-show-errors
  $secCode = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  if ($secCode -ne 0) {
    Write-AcsInfo 'Key Vault refs failed — falling back to direct secret values'
    Fail-Acs 'Container App rejected the Key Vault secret references; direct-value fallback is disabled.' 20
  }
  az containerapp update --name $Name --resource-group $Group --set-env-vars PORT=8501 CEREBRAS_API_KEY=secretref:cerebras-api-key GROQ_API_KEY=secretref:groq-api-key GEMINI_API_KEY=secretref:gemini-api-key OPENAI_API_KEY=secretref:openai-api-key ANTHROPIC_API_KEY=secretref:anthropic-api-key --only-show-errors
  if ($LASTEXITCODE -ne 0) { Fail-Acs 'containerapp update --set-env-vars failed' 21 }

  Write-AcsStep 'Validating secrets...'
  $ErrorActionPreference = 'Continue'
  $secJson = az containerapp secret list --name $Name --resource-group $Group -o json 2>$null
  $ErrorActionPreference = 'Stop'
  if ($secJson -notmatch '"name"\s*:\s*"cerebras-api-key"') { Fail-Acs 'Container App secret reference missing for CEREBRAS_API_KEY.' 24 }
  if ($secJson -notmatch '"name"\s*:\s*"groq-api-key"') { Fail-Acs 'Container App secret reference missing for GROQ_API_KEY.' 24 }
  if ($secJson -notmatch '"name"\s*:\s*"gemini-api-key"') { Fail-Acs 'Container App secret reference missing for GEMINI_API_KEY.' 24 }
  if ($secJson -notmatch '"name"\s*:\s*"openai-api-key"') { Fail-Acs 'Container App secret reference missing for OPENAI_API_KEY.' 24 }
  if ($secJson -notmatch '"name"\s*:\s*"anthropic-api-key"') { Fail-Acs 'Container App secret reference missing for ANTHROPIC_API_KEY.' 24 }
  if ($secJson -match 'keyVaultUrl') { Write-AcsInfo 'OK: Key Vault URLs present on Container App secrets' }
  elseif ($env:ANYCLOUD_SECRET_NAMES) { Fail-Acs 'Key Vault secret references were not visible after update.' 24 }

  Write-AcsStep 'Restarting latest revision...'
  $ErrorActionPreference = 'Continue'
  $rev = az containerapp revision list --name $Name --resource-group $Group --query '[0].name' -o tsv 2>$null
  if ($rev) { az containerapp revision restart --name $Name --resource-group $Group --revision $rev --only-show-errors }
  $ErrorActionPreference = 'Stop'
  Start-Sleep -Seconds 12

  Write-AcsStep 'Status + logs'
  az containerapp show --name $Name --resource-group $Group --query '{status:properties.runningStatus,fqdn:properties.configuration.ingress.fqdn}' -o json
  $ErrorActionPreference = 'Continue'
  az containerapp logs show --name $Name --resource-group $Group --tail 40 --type console 2>$null
  $fqdn = az containerapp show --name $Name --resource-group $Group --query properties.configuration.ingress.fqdn -o tsv 2>$null
  $ErrorActionPreference = 'Stop'
  if (-not $fqdn) { Fail-Acs 'Container App did not return a public FQDN.' 25 }
  $healthUrl='https://'+$fqdn; $healthy=$false
  for($probe=1;$probe -le 12;$probe++){try{$response=Invoke-WebRequest -UseBasicParsing -Uri $healthUrl -TimeoutSec 15;if([int]$response.StatusCode -ge 200 -and [int]$response.StatusCode -lt 500){$healthy=$true;break}}catch{};if($probe -lt 12){Start-Sleep -Seconds 10}}
  if(-not $healthy){Fail-Acs ('Application did not pass HTTP readiness at '+$healthUrl) 26}
  Write-Host ('PUBLIC URL: ' + $healthUrl)
  Write-Host ('Key Vault: https://' + $KvName + '.vault.azure.net/')
  Write-Host 'Done.'
  exit 0
}
catch {
  $msg = $_.Exception.Message
  if (-not $msg) { $msg = [string]$_ }
  Fail-Acs $msg 1
}