@echo off
setlocal
echo ===== Azure provider registration =====
az account show || (echo Run az login first & exit /b 1)
az extension add --name containerapp --upgrade --yes
az provider register -n Microsoft.App --wait
az provider register -n Microsoft.OperationalInsights --wait
az provider register -n Microsoft.ContainerRegistry --wait
az provider register -n Microsoft.Storage --wait
az provider register -n Microsoft.Insights --wait
az provider register -n Microsoft.Network --wait
echo Waiting until Registered...
powershell.exe -NoProfile -Command "$providers=@('Microsoft.App','Microsoft.OperationalInsights','Microsoft.ContainerRegistry'); foreach($p in $providers){ $deadline=(Get-Date).AddMinutes(10); do { $s=(az provider show -n $p --query registrationState -o tsv 2>$null); Write-Host ($p+'='+$s); if($s -eq 'Registered'){break}; if((Get-Date) -gt $deadline){Write-Host ('TIMEOUT '+$p); exit 1}; Start-Sleep -Seconds 15 } while($true) }"
echo All required providers Registered.
endlocal
