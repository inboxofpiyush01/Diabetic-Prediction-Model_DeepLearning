# Azure Container App secrets management
param([switch]$Apply)
$ErrorActionPreference = 'Stop'
$name = 'diabetic-prediction-model-deeplearning-main'
$group = 'anycloud-rg'
$port = '8501'
Write-Host '=== Secret names on Container App ==='
az containerapp secret list -n $name -g $group -o table
if (-not $Apply) {
  Write-Host 'Apply from shell env: $env:OPENAI_API_KEY=...; .\deploy\azure-secrets.ps1 -Apply'
  return
}
$pairs = @(); $envs = @("PORT=$port")
foreach ($k in @('CEREBRAS_API_KEY','GROQ_API_KEY','GEMINI_API_KEY','GOOGLE_API_KEY','OPENAI_API_KEY','ANTHROPIC_API_KEY','HF_API_KEY')) {
  $v = [Environment]::GetEnvironmentVariable($k)
  if ($v) { $sn = ($k.ToLower() -replace '_','-'); $pairs += "$sn=$v"; $envs += "$k=secretref:$sn" }
}
if ($pairs.Count -eq 0) { throw 'No API key env vars in this shell' }
az containerapp secret set -n $name -g $group --secrets ($pairs -join ' ')
az containerapp update -n $name -g $group --set-env-vars ($envs -join ' ')
Write-Host 'Secrets applied. Refresh app in ~30s.'
