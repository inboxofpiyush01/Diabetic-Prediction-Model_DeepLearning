param(
  [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$EnvName,
  [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Group,
  [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Location
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-AcsStep([string]$Message) { Write-Host ('>>> ' + $Message) }
function Write-AcsInfo([string]$Message) { Write-Host ('    ' + $Message) }
function Fail-Acs {
  param([string]$Message, [int]$Code = 1)
  Write-Host ''
  Write-Host '===== AZURE ENVIRONMENT ENSURE FAILED =====' -ForegroundColor Red
  Write-Host ('Error: ' + $Message)
  Write-Host 'Remediation:'
  Write-Host '  1) az account show          (must be logged in)'
  Write-Host '  2) az provider show -n Microsoft.App --query registrationState -o tsv  (Registered)'
  Write-Host '  3) Portal > Container Apps environments — delete Failed envs or free regional quota'
  Write-Host '  4) Or switch Azure location (e.g. centralindia / eastus) and retry'
  exit $Code
}

try {
  Write-Host '===== Ensure managed environment is Succeeded ====='
  $envName = $EnvName.Trim()
  $group = $Group.Trim()
  $locResolved = $Location.Trim()
  if (-not $envName -or -not $group -or -not $locResolved) {
    Fail-Acs 'EnvName, Group, and Location are required and cannot be blank.' 2
  }

  Write-AcsStep ('Parameters: env=' + $envName + ' rg=' + $group + ' location=' + $locResolved)

  if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    Fail-Acs 'Azure CLI (az) not found on PATH. Install Azure CLI and re-open the terminal.' 3
  }
  $acct = az account show -o json 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $acct) {
    Fail-Acs 'Not logged in to Azure. Run: az login' 4
  }

  $marker = Join-Path $env:TEMP 'anycloud-azure-env-id.txt'
  if (Test-Path -LiteralPath $marker) {
    Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
  }

  function Get-AcsProp($obj, [string]$name) {
    if ($null -eq $obj) { return $null }
    $prop = $obj.PSObject.Properties[$name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
  }
  function Get-AcsNestedProp($obj, [string]$parent, [string]$child) {
    $p = Get-AcsProp $obj $parent
    if ($null -eq $p) { return $null }
    return Get-AcsProp $p $child
  }
  function Get-AcsEnvLocation($obj) {
    $loc = Get-AcsProp $obj 'location'
    if (-not $loc) { $loc = Get-AcsNestedProp $obj 'properties' 'location' }
    return [string]$loc
  }
  function Get-AcsEnvStateName($obj) {
    $st = Get-AcsNestedProp $obj 'properties' 'provisioningState'
    if (-not $st) { $st = Get-AcsProp $obj 'provisioningState' }
    return [string]$st
  }
  function Get-AcsEnvRg($obj, [string]$fallback) {
    $rg = Get-AcsProp $obj 'resourceGroup'
    if (-not $rg) { $rg = Get-AcsNestedProp $obj 'properties' 'resourceGroup' }
    if (-not $rg) {
      $id = [string](Get-AcsProp $obj 'id')
      if ($id -match '/resourceGroups/([^/]+)/') { $rg = $Matches[1] }
    }
    if (-not $rg) { $rg = $fallback }
    return [string]$rg
  }

  function Get-AcsEnvState([string]$n, [string]$rg) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $raw = az containerapp env show --name $n --resource-group $rg -o json 2>$null
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($code -ne 0 -or -not $raw) { return $null }
    try { return ($raw | ConvertFrom-Json) } catch { return $null }
  }

  function Get-AcsRegionalEnvs([string]$wantLoc) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $allRaw = az containerapp env list -o json 2>$null
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($code -ne 0 -or -not $allRaw) { return @() }
    try { $all = @($allRaw | ConvertFrom-Json) } catch { return @() }
    $want = ([string]$wantLoc).ToLower().Replace(' ', '')
    $matched = @()
    foreach ($item in $all) {
      $loc = (Get-AcsEnvLocation $item).ToLower().Replace(' ', '')
      if ((-not $want) -or ($loc -eq $want)) { $matched += $item }
    }
    return $matched
  }

  function Resolve-AcsResourceGroupFromId([string]$id, [string]$fallback) {
    if ($id -match '/resourceGroups/([^/]+)/') { return $Matches[1] }
    return $fallback
  }

  function Select-AcsReusableEnv($regional, [string]$preferredName) {
    $sameName = @($regional | Where-Object { [string](Get-AcsProp $_ 'name') -eq $preferredName })
    if ($sameName.Count -gt 0 -and (Get-AcsEnvStateName $sameName[0]) -eq 'Succeeded') {
      return $sameName[0]
    }
    $succeeded = @($regional | Where-Object { (Get-AcsEnvStateName $_) -eq 'Succeeded' })
    if ($succeeded.Count -eq 1) { return $succeeded[0] }
    if ($succeeded.Count -gt 1) {
      $pick = @($succeeded | Where-Object { [string](Get-AcsProp $_ 'name') -eq $preferredName })
      if ($pick.Count -gt 0) { return $pick[0] }
      return $succeeded[0]
    }
    return $null
  }

  $envResourceId = $null
  $envRg = $group
  $envExists = $false
  $envState = $null

  Write-AcsStep 'Checking for existing environment in target resource group...'
  $obj = Get-AcsEnvState $envName $group
  if ($obj) {
    $envExists = $true
    $envState = Get-AcsEnvStateName $obj
    $envResourceId = [string](Get-AcsProp $obj 'id')
    $envRg = $group
    Write-AcsInfo ('Found: provisioningState=' + $envState)
  } else {
    Write-AcsInfo 'Not found in target RG.'
  }

  if ($envExists -and $envState -ne 'Succeeded') {
    Write-AcsStep ('Unhealthy environment (' + $envState + ') — removing dependent apps + environment...')
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $appNames = @(az containerapp list --resource-group $group --query "[?contains(properties.environmentId, '$envName')].name" -o tsv 2>$null)
    $ErrorActionPreference = $prev
    foreach ($a in $appNames) {
      $a = ([string]$a).Trim()
      if (-not $a) { continue }
      Write-AcsInfo ('Deleting container app: ' + $a)
      $ErrorActionPreference = 'Continue'
      az containerapp delete --name $a --resource-group $group --yes --only-show-errors 2>$null | Out-Null
      $ErrorActionPreference = $prev
    }
    Write-AcsInfo 'Deleting managed environment...'
    $ErrorActionPreference = 'Continue'
    az containerapp env delete --name $envName --resource-group $group --yes --only-show-errors 2>$null | Out-Null
    $delCode = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($delCode -ne 0) {
      Write-AcsInfo 'Soft delete failed — forcing resource delete...'
      $ErrorActionPreference = 'Continue'
      az resource delete --name $envName --resource-group $group --resource-type 'Microsoft.App/managedEnvironments' --only-show-errors 2>$null | Out-Null
      $ErrorActionPreference = $prev
    }
    $delDeadline = (Get-Date).AddMinutes(10)
    do {
      if (-not (Get-AcsEnvState $envName $group)) {
        Write-AcsInfo 'Failed environment removed.'
        break
      }
      if ((Get-Date) -gt $delDeadline) {
        Fail-Acs 'Timed out waiting for failed environment deletion (10 min). Delete it in Azure Portal, then retry.' 5
      }
      Write-AcsInfo 'Waiting for environment deletion...'
      Start-Sleep -Seconds 15
    } while ($true)
    $envExists = $false
    $envState = $null
    $envResourceId = $null
  }

  if (-not $envExists) {
    Write-AcsStep ('Scanning region ' + $locResolved + ' for reusable environments (quota-safe)...')
    $regional = @(Get-AcsRegionalEnvs $locResolved)
    Write-AcsInfo ('Regional environments found: ' + $regional.Count)
    $reuse = Select-AcsReusableEnv $regional $envName
    if ($reuse) {
      $envResourceId = [string](Get-AcsProp $reuse 'id')
      $envRg = Get-AcsEnvRg $reuse $group
      $envName = [string](Get-AcsProp $reuse 'name')
      $envExists = $true
      Write-AcsStep ('Reusing regional environment: name=' + $envName + ' rg=' + $envRg)
      Write-AcsInfo ('id=' + $envResourceId)
    } else {
      Write-AcsStep ('Creating environment ' + $envName + ' in ' + $locResolved + ' / RG ' + $group + ' (often 5-15 minutes)...')
      $prev = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      $createOut = az containerapp env create --name $envName --resource-group $group --location $locResolved --only-show-errors 2>&1 | Out-String
      $createCode = $LASTEXITCODE
      $ErrorActionPreference = $prev
      if ($createCode -ne 0) {
        Write-Host $createOut
        $isQuota = ($createOut -match 'MaxNumberOfRegionalEnvironmentsInSubExceeded') -or ($createOut -match 'cannot have more than')
        if ($isQuota) {
          Write-AcsStep 'Regional environment quota exceeded — listing environments in region...'
          $regional = @(Get-AcsRegionalEnvs $locResolved)
          foreach ($e in $regional) {
            Write-AcsInfo ((Get-AcsProp $e 'name') + '  rg=' + (Get-AcsEnvRg $e '?') + '  state=' + (Get-AcsEnvStateName $e))
          }
          $reuse = Select-AcsReusableEnv $regional $envName
          if ($reuse) {
            $envResourceId = [string](Get-AcsProp $reuse 'id')
            $envRg = Get-AcsEnvRg $reuse $group
            $envName = [string](Get-AcsProp $reuse 'name')
            $envExists = $true
            Write-AcsStep ('Reusing after quota error: ' + $envName + ' in ' + $envRg)
          } else {
            Fail-Acs ('Region ' + $locResolved + ' is at Container Apps environment quota and no Succeeded env is available. Delete one in Portal, point Azure resource group at an existing env RG, or choose another region.') 6
          }
        } else {
          Fail-Acs ('az containerapp env create failed (exit ' + $createCode + '). Check capacity/region or Activity Log. Output above may help.') 7
        }
      } else {
        $envExists = $true
        $envRg = $group
        Write-AcsInfo 'Create accepted — waiting for provisioningState=Succeeded...'
      }
    }
  }

  if (-not $envResourceId) {
    $obj2 = Get-AcsEnvState $envName $envRg
    if ($obj2) {
      $id2 = Get-AcsProp $obj2 'id'
      if ($id2) { $envResourceId = [string]$id2 }
    }
    if (-not $envResourceId) { $envResourceId = $envName }
  }

  Write-AcsStep 'Waiting until provisioningState=Succeeded (timeout 20 min)...'
  $readyDeadline = (Get-Date).AddMinutes(20)
  do {
    $stObj = Get-AcsEnvState $envName $envRg
    if ($stObj) { $st = Get-AcsEnvStateName $stObj } else { $st = 'Missing' }
    Write-AcsInfo ('rg=' + $envRg + ' state=' + $st)
    if ($st -eq 'Succeeded') {
      if ($stObj) {
        $sid = Get-AcsProp $stObj 'id'
        if ($sid) { $envResourceId = [string]$sid }
      }
      break
    }
    if ($st -eq 'Failed' -or $st -eq 'Canceled' -or $st -eq 'Missing') {
      Fail-Acs ('Environment ended in state ' + $st + ' (rg=' + $envRg + '). Delete it in Portal or try another region.') 8
    }
    if ((Get-Date) -gt $readyDeadline) {
      Fail-Acs 'Timed out waiting for provisioningState=Succeeded (20 min). Check Azure Portal Activity Log for the managed environment.' 9
    }
    Start-Sleep -Seconds 20
  } while ($true)

  if (-not $envResourceId) {
    Fail-Acs 'Environment is Succeeded but resource id could not be resolved.' 10
  }

  try {
    [System.IO.File]::WriteAllText($marker, [string]$envResourceId)
  } catch {
    Fail-Acs ('Could not write env id marker file: ' + $marker + ' — ' + $_.Exception.Message) 11
  }
  Write-Host ('Managed environment is Succeeded — using --environment ' + $envResourceId)
  Write-AcsInfo ('Marker: ' + $marker)
  exit 0
}
catch {
  $msg = $_.Exception.Message
  if (-not $msg) { $msg = [string]$_ }
  Fail-Acs $msg 1
}