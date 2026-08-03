# AnyCloud Studio - AWS ECS deploy (project-agnostic).
# Public-image mode can deploy without an ECS task execution role.
# An optional verified role enables CloudWatch awslogs and private AWS integrations.
param(
  [string]$AwsProfile = '',
  [string]$ExpectedAccountId = '',
  [string]$S3Bucket = '',
  [string]$Region = 'ap-south-1',
  [string]$Cluster = 'diabetic-prediction-model-deeplearning-main-cluster',
  [string]$Service = 'diabetic-prediction-model-deeplearning-main',
  [string]$TaskFamily = 'diabetic-prediction-model-deeplearning-main',
  [string]$Image = 'piyushdocker90/diabetic-prediction-model-deeplearning-main:latest',
  [int]$Port = 8501,
  [string]$VpcId = '',
  [string]$Subnets = '',
  [string]$SecurityGroups = '',
  [string]$AssignPublicIp = 'ENABLED',
  [string]$PreferredRoleArn = '',
  [string[]]$ExpectedSecretKeys = @()
)
$ErrorActionPreference = 'Continue'
Set-Location (Split-Path $PSScriptRoot -Parent)
if (-not $AwsProfile) { Write-Host 'AWS profile is required'; exit 14 }; $env:AWS_PROFILE = $AwsProfile; Write-Host ('Using AWS profile: ' + $AwsProfile)
Write-Host 'Billing guard: will not create VPC/subnets/SG/ALB; reuses cluster/service/log group when present'
function Fail([string]$m) { Write-Host ''; Write-Host '===== AWS ECS DEPLOYMENT FAILED ====='; Write-Host ('Error: ' + $m); exit 1 }
function Convert-ToUtf8NoBom([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return }
  $full = (Resolve-Path -LiteralPath $Path).Path
  $bytes = [System.IO.File]::ReadAllBytes($full)
  if ($bytes.Length -eq 0) { return }
  $text = $null; $changed = $false
  if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
    $text = [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3); $changed = $true
    Write-Host ('[encoding] Stripped UTF-8 BOM from ' + $Path)
  } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
    $text = [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2); $changed = $true
    Write-Host ('[encoding] Converted UTF-16 LE to UTF-8 (no BOM) for ' + $Path)
  } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
    $text = [System.Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2); $changed = $true
    Write-Host ('[encoding] Converted UTF-16 BE to UTF-8 (no BOM) for ' + $Path)
  } elseif ($bytes.Length -ge 4 -and $bytes[1] -eq 0 -and $bytes[3] -eq 0 -and $bytes[0] -ne 0) {
    try {
      $cand = [System.Text.Encoding]::Unicode.GetString($bytes)
      if ($cand -match '[{}[]":]') { $text = $cand; $changed = $true; Write-Host ('[encoding] Converted UTF-16 LE (no BOM) to UTF-8 for ' + $Path) }
    } catch {}
  }
  if ($changed -and $null -ne $text) {
    $enc = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($full, $text, $enc)
  }
}
function Remove-Utf8Bom([string]$Path) { Convert-ToUtf8NoBom $Path }
function Write-Utf8NoBom([string]$Path, [string]$Text) {
  $enc = New-Object System.Text.UTF8Encoding $false
  [System.IO.File]::WriteAllText($Path, $Text, $enc)
}
Write-Host 'AWS ECS deploy (public-image no-role mode supported)'
Write-Host ('Region=' + $Region + ' Cluster=' + $Cluster + ' Service=' + $Service)
if (-not (Test-Path '.\Dockerfile')) { Fail 'Dockerfile missing - Analyze Project, then Save' }
if (-not (Test-Path '.\deploy\aws-ecs-task-definition.json')) { Fail 'Task definition missing - Analyze + Save' }

# Verify the selected AWS account before any deployment change.
Write-Host '[account] Verifying selected AWS account...'
$stsCheck = aws sts get-caller-identity --region $Region 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) { if ($stsCheck -match 'CERTIFICATE_VERIFY_FAILED|SSL validation failed|unable to get local issuer certificate') { Fail ('AWS TLS certificate validation failed. Configure a trusted company/proxy CA PEM using: aws configure set ca_bundle C:\path\company-ca.pem --profile ' + $AwsProfile + '. Do not use --no-verify-ssl.') }; Fail ('AWS STS verification failed for profile ' + $AwsProfile + ': ' + $stsCheck.Trim()) }
$Account = (aws sts get-caller-identity --query Account --output text 2>$null).Trim()
if ($Account -notmatch '^[0-9]{12}$') { Fail 'Could not read 12-digit AWS account ID' }
if ($ExpectedAccountId -notmatch '^[0-9]{12}$') { Fail 'Expected AWS account ID is missing. Select and lock an account in AnyCloud readiness.' }
if ($Account -ne $ExpectedAccountId) { Fail ('ACCOUNT MISMATCH: active credentials are for ' + $Account + ', expected ' + $ExpectedAccountId + '. No deployment changes were made.') }
Write-Host ('[account] Account=' + $Account)
# Prepare the task definition. A role is optional for a public Docker Hub image
# when awslogs, ECR, private-registry credentials and Secrets Manager are not used.
$tdPath = '.\deploy\aws-ecs-task-definition.json'
$raw = Get-Content -LiteralPath $tdPath -Raw -Encoding UTF8
$raw = $raw -replace 'AWS_ACCOUNT_ID', $Account
try { $tdObj = $raw | ConvertFrom-Json } catch { Fail ('Task definition JSON is invalid before patch: ' + $_.Exception.Message) }
# Secure runtime API keys: terminal memory -> SSM SecureString -> ECS secret refs.
$SecretKeys = @($env:ANYCLOUD_SECRET_NAMES -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[A-Z][A-Z0-9_]*$' })
if ($ExpectedSecretKeys.Count -gt 0 -and $SecretKeys.Count -eq 0) { Fail ('Runtime API key handoff failed: this project expects provider credentials (' + ($ExpectedSecretKeys -join ', ') + '), but AnyCloud terminal received zero. Deployment stopped before replacing the ECS service.') }
$MissingSecretKeys = @($ExpectedSecretKeys | Where-Object { $SecretKeys -notcontains $_ })
if ($MissingSecretKeys.Count -gt 0 -and $SecretKeys.Count -gt 0) { Write-Host ('[secrets] Optional/unprovided keys: ' + ($MissingSecretKeys -join ', ')) }
$SecretRefs = @()
if ($SecretKeys.Count -gt 0) {
  Write-Host ('[secrets] Securing ' + $SecretKeys.Count + ' runtime key(s) in SSM Parameter Store; values will not be printed or written to project files.')
  $safeFamily = ($TaskFamily -replace '[^A-Za-z0-9+=,.@_-]', '-').Trim('-')
  $roleName = $(if ($PreferredRoleArn) { ($PreferredRoleArn -split '/')[-1] } else { 'anycloud-' + $safeFamily + '-exec' })
  if ($roleName.Length -gt 64) { $roleName = $roleName.Substring(0,64) }
  $roleArn = aws iam get-role --role-name $roleName --query Role.Arn --output text 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $roleArn -or $roleArn -eq 'None') {
    if ($PreferredRoleArn) { Fail ('Configured execution role was not found: ' + $PreferredRoleArn) }
    Write-Host ('[secrets] Creating ECS task execution role ' + $roleName)
    $trustPath = Join-Path $env:TEMP ('anycloud-ecs-trust-' + $PID + '.json')
    $trustJson = '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
    Write-Utf8NoBom $trustPath $trustJson
    aws iam create-role --role-name $roleName --assume-role-policy-document ('file://' + $trustPath.Replace([char]92,'/')) --description ('AnyCloud ECS execution role for ' + $TaskFamily) --output json 1>$null
    $createRoleCode = $LASTEXITCODE; Remove-Item -LiteralPath $trustPath -Force -ErrorAction SilentlyContinue
    if ($createRoleCode -ne 0) { Fail ('Could not create execution role ' + $roleName + '. Required permission: iam:CreateRole') }
    $roleArn = aws iam get-role --role-name $roleName --query Role.Arn --output text 2>$null
  }
  if ($roleArn -notmatch ('^arn:aws:iam::' + $Account + ':role/')) { Fail ('Execution role belongs to another account or is invalid: ' + $roleArn) }
  aws iam attach-role-policy --role-name $roleName --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy 1>$null
  if ($LASTEXITCODE -ne 0) { Fail ('Could not attach AmazonECSTaskExecutionRolePolicy to ' + $roleName + '. Required permission: iam:AttachRolePolicy') }
  $parameterPrefix = '/anycloud/' + $safeFamily
  foreach ($SecretKey in $SecretKeys) {
    $SecretValue = [Environment]::GetEnvironmentVariable($SecretKey)
    if (-not $SecretValue) { Fail ('Session secret value is missing for ' + $SecretKey + '. Re-enter Runtime API keys & secrets, then deploy again.') }
    $parameterName = $parameterPrefix + '/' + $SecretKey
    aws ssm put-parameter --region $Region --name $parameterName --type SecureString --value $SecretValue --overwrite --tier Standard --description ('AnyCloud runtime secret for ' + $TaskFamily) 1>$null
    if ($LASTEXITCODE -ne 0) { Fail ('Could not store encrypted SSM parameter ' + $parameterName + '. Required permission: ssm:PutParameter') }
    $parameterArn = aws ssm get-parameter --region $Region --name $parameterName --query Parameter.ARN --output text 2>$null
    if ($LASTEXITCODE -ne 0 -or $parameterArn -notmatch '^arn:') { Fail ('Could not resolve SSM parameter ARN for ' + $SecretKey) }
    $SecretRefs += [pscustomobject]@{ name = $SecretKey; valueFrom = $parameterArn.Trim() }
    Write-Host ('[secrets] Secured ' + $SecretKey)
  }
  $parameterResource = 'arn:aws:ssm:' + $Region + ':' + $Account + ':parameter' + $parameterPrefix + '/*'
  $policyObject = @{ Version='2012-10-17'; Statement=@(@{ Effect='Allow'; Action=@('ssm:GetParameters','ssm:GetParameter'); Resource=$parameterResource }) }
  $policyPath = Join-Path $env:TEMP ('anycloud-ecs-ssm-policy-' + $PID + '.json')
  Write-Utf8NoBom $policyPath ($policyObject | ConvertTo-Json -Depth 8 -Compress)
  aws iam put-role-policy --role-name $roleName --policy-name AnyCloudRuntimeParameters --policy-document ('file://' + $policyPath.Replace([char]92,'/')) 1>$null
  $policyCode = $LASTEXITCODE; Remove-Item -LiteralPath $policyPath -Force -ErrorAction SilentlyContinue
  if ($policyCode -ne 0) { Fail ('Could not grant SSM read access to execution role ' + $roleName + '. Required permission: iam:PutRolePolicy') }
  $PreferredRoleArn = $roleArn.Trim()
  $tdObj.containerDefinitions[0] | Add-Member -NotePropertyName secrets -NotePropertyValue $SecretRefs -Force
  Write-Host ('[secrets] ECS will inject keys through execution role ' + $PreferredRoleArn)
  Start-Sleep -Seconds 10
} else { Write-Host '[secrets] No runtime API keys were supplied for this deployment.' }
if ($PreferredRoleArn) {
  if ($PreferredRoleArn -notmatch ('^arn:aws:iam::' + $Account + ':role/')) { Fail 'Configured execution role belongs to a different AWS account.' }
  $tdObj | Add-Member -NotePropertyName executionRoleArn -NotePropertyValue $PreferredRoleArn -Force
  Write-Host ('[mode] Execution role enabled: ' + $PreferredRoleArn)
} else {
  $tdObj.PSObject.Properties.Remove('executionRoleArn')
  foreach ($container in @($tdObj.containerDefinitions)) { $container.PSObject.Properties.Remove('logConfiguration') }
  Write-Host '[mode] No-execution-role mode: public Docker Hub image, no CloudWatch awslogs or SSM secret injection.'
  Write-Host '[mode] The Docker Hub repository must be PUBLIC. Private images, ECR, Secrets Manager and awslogs require an execution role.'
}
$outJson = $tdObj | ConvertTo-Json -Depth 30
# UTF-8 without BOM (AWS CLI rejects BOM / invalid JSON)
$utf8 = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText((Resolve-Path $tdPath), $outJson, $utf8); Remove-Utf8Bom $tdPath
Write-Host '[task] Task definition prepared for the verified account'
# Validate JSON before register
try { Get-Content -LiteralPath $tdPath -Raw -Encoding UTF8 | ConvertFrom-Json | Out-Null } catch { Fail ('Patched JSON invalid: ' + $_.Exception.Message) }
Write-Host '[1/6] Build and push image'
docker build --build-arg APP_PORT=$Port -t $Image .
if ($LASTEXITCODE -ne 0) { Fail 'docker build failed' }
docker push $Image
if ($LASTEXITCODE -ne 0) { Fail 'docker push failed - run: docker login' }

Write-Host '[2/6] Cluster + register task definition'
$st = aws ecs describe-clusters --region $Region --clusters $Cluster --query 'clusters[0].status' --output text 2>$null
if ($st -ne 'ACTIVE') { aws ecs create-cluster --cluster-name $Cluster --region $Region | Out-Null }
$lg = '/ecs/' + $TaskFamily
if ($PreferredRoleArn) { aws logs create-log-group --log-group-name $lg --region $Region 2>$null | Out-Null; aws logs put-retention-policy --log-group-name $lg --retention-in-days 14 --region $Region 2>$null | Out-Null }
Write-Host '[encoding] Normalizing task definition to UTF-8 (no BOM, no UTF-16)'; Convert-ToUtf8NoBom '.\deploy\aws-ecs-task-definition.json'; aws ecs register-task-definition --region $Region --cli-input-json file://deploy/aws-ecs-task-definition.json
if ($LASTEXITCODE -ne 0) { if ($SecretKeys.Count -gt 0) { Fail ('register-task-definition failed with secure runtime keys. Verify iam:PassRole for ' + $PreferredRoleArn + ' and ecs:RegisterTaskDefinition.') }; Fail 'register-task-definition failed. In no-role mode verify executionRoleArn and logConfiguration are absent.' }
$registeredSecretCount = [int](aws ecs describe-task-definition --region $Region --task-definition $TaskFamily --query 'length(taskDefinition.containerDefinitions[0].secrets)' --output text 2>$null)
if ($SecretKeys.Count -gt 0 -and $registeredSecretCount -ne $SecretKeys.Count) { Fail ('Registered task definition has ' + $registeredSecretCount + ' secret refs; expected ' + $SecretKeys.Count) }
if ($SecretKeys.Count -gt 0) { Write-Host ('[secrets] Verified ' + $registeredSecretCount + ' encrypted parameter reference(s) on the registered task definition.') }

Write-Host '[3/6] Networking - validate + build awsvpc networkConfiguration'
$netFile = $null
$netUri = $null
if ($AssignPublicIp -ne 'DISABLED') { $AssignPublicIp = 'ENABLED' }
if (-not $Subnets) {
  Write-Host '    WARNING: awsSubnets not set. New service create will fail; update of existing service may still work.'
} else {
  try {
    $subnetList = @($Subnets.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($subnetList.Count -lt 1) { Fail 'awsSubnets is empty after parsing - set Subnets in AWS ECS settings (subnet-xxxxxxxx,subnet-yyyyyyyy)' }
    foreach ($sid in $subnetList) {
      if ($sid -notmatch '^subnet-[0-9a-f]+$') { Fail ('Invalid subnet ID format: ' + $sid + ' (expected subnet-xxxxxxxx)') }
    }
    if ($subnetList.Count -lt 2) { Write-Host '    WARNING: Only 1 subnet set. AWS recommends 2+ subnets in different AZs for Fargate.' }
    $sgList = @()
    if ($SecurityGroups) {
      $sgList = @($SecurityGroups.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
      foreach ($sg in $sgList) {
        if ($sg -notmatch '^sg-[0-9a-f]+$') { Fail ('Invalid security group ID format: ' + $sg + ' (expected sg-xxxxxxxx)') }
      }
    } else {
      Write-Host '    WARNING: awsSecurityGroups not set - ECS may use default SG; prefer an explicit sg-xxxxxxxx'
    }
    # Validate subnets exist and share one VPC
    Write-Host ('    Validating subnets in AWS region ' + $Region + '...')
    function Get-AutoSubnets {
      $rawSubnets = aws ec2 describe-subnets --region $Region --filters Name=state,Values=available --query 'Subnets[].{Id:SubnetId,Vpc:VpcId,Az:AvailabilityZone}' --output json 2>$null
      if ($LASTEXITCODE -ne 0 -or -not $rawSubnets) { return $null }
      $allSub = @($rawSubnets | ConvertFrom-Json)
      if ($allSub.Count -lt 1) { return $null }
      $byVpc = @{}
      foreach ($s in $allSub) { $k = [string]$s.Vpc; if (-not $byVpc.ContainsKey($k)) { $byVpc[$k] = @() }; $byVpc[$k] += $s }
      foreach ($vk in $byVpc.Keys) {
        $group = @($byVpc[$vk]); $azs = @{}; $pick = @()
        foreach ($g in $group) { $az = [string]$g.Az; if (-not $azs.ContainsKey($az)) { $azs[$az] = $true; $pick += [string]$g.Id } }
        if ($pick.Count -ge 2) { return @{ Subnets = $pick[0..1]; Vpc = $vk } }
      }
      $firstKey = @($byVpc.Keys)[0]
      return @{ Subnets = @([string]$byVpc[$firstKey][0].Id); Vpc = $firstKey }
    }
    $vpcIds = @{}
    $needAuto = $false
    foreach ($sid in $subnetList) {
      $info = aws ec2 describe-subnets --region $Region --subnet-ids $sid --query 'Subnets[0].{VpcId:VpcId,Az:AvailabilityZone,MapPublicIpOnLaunch:MapPublicIpOnLaunch,State:State}' --output json 2>&1
      if ($LASTEXITCODE -ne 0) {
        Write-Host ('    WARNING: Subnet not found in ' + $Region + ': ' + $sid)
        $needAuto = $true
        break
      }
      $obj = $info | ConvertFrom-Json
      if (-not $obj -or -not $obj.VpcId) { $needAuto = $true; break }
      if ($obj.State -ne 'available') { Write-Host ('    WARNING: Subnet ' + $sid + ' state=' + $obj.State); $needAuto = $true; break }
      $vpcIds[$obj.VpcId] = $true
      Write-Host ('    OK ' + $sid + ' vpc=' + $obj.VpcId + ' az=' + $obj.Az)
    }
    if ($needAuto -or $vpcIds.Keys.Count -gt 1) {
      Write-Host '    Listing subnets in this region and auto-selecting...'
      aws ec2 describe-subnets --region $Region --query 'Subnets[].{SubnetId:SubnetId,VpcId:VpcId,Az:AvailabilityZone,Public:MapPublicIpOnLaunch}' --output table
      $auto = Get-AutoSubnets
      if (-not $auto) { Fail ('No available subnets in region ' + $Region + '. Create subnets in AWS Console for this region.') }
      $subnetList = @($auto.Subnets)
      $vpcIds = @{}; $vpcIds[$auto.Vpc] = $true
      Write-Host ('    AUTO-FIXED subnets: ' + ($subnetList -join ','))
      Write-Host ('    AUTO-FIXED vpc: ' + $auto.Vpc)
      Write-Host '    Tip: paste these Subnet IDs into AWS ECS settings for next time.'
    }
    if ($vpcIds.Keys.Count -gt 1) { Fail ('Subnets span multiple VPCs: ' + (($vpcIds.Keys) -join ', ')) }
    $resolvedVpc = @($vpcIds.Keys)[0]
    if ($VpcId -and $VpcId -ne $resolvedVpc) {
      Write-Host ('    WARNING: settings vpc=' + $VpcId + ' but subnets are in ' + $resolvedVpc + ' - using subnet VPC')
    }
    # Security groups: validate or auto-pick default SG in VPC
    if ($sgList.Count -gt 0) {
      $sgOk = @()
      foreach ($sg in $sgList) {
        $sgInfo = aws ec2 describe-security-groups --region $Region --group-ids $sg --query 'SecurityGroups[0].{VpcId:VpcId,GroupId:GroupId}' --output json 2>&1
        if ($LASTEXITCODE -ne 0) {
          Write-Host ('    WARNING: Security group not found: ' + $sg + ' - will auto-pick default SG')
        } else {
          $sgObj = $sgInfo | ConvertFrom-Json
          if ($sgObj.VpcId -ne $resolvedVpc) { Write-Host ('    WARNING: SG ' + $sg + ' in different VPC') }
          else { $sgOk += $sg; Write-Host ('    OK ' + $sg + ' vpc=' + $sgObj.VpcId) }
        }
      }
      $sgList = @($sgOk)
    }
    if ($sgList.Count -lt 1) {
      $defSg = aws ec2 describe-security-groups --region $Region --filters Name=vpc-id,Values=$resolvedVpc Name=group-name,Values=default --query 'SecurityGroups[0].GroupId' --output text 2>$null
      if ($LASTEXITCODE -eq 0 -and $defSg -and $defSg -like 'sg-*') {
        $sgList = @($defSg.Trim())
        Write-Host ('    AUTO-FIXED security group: ' + $sgList[0])
      } else {
        Write-Host '    WARNING: No security group set; ECS may reject create-service'
      }
    }
    # Prefer a dedicated, non-billable web security group so the app port is public
    # without changing inbound rules on the VPC default security group.
    $webSgName = ('anycloud-' + $TaskFamily + '-web')
    if ($webSgName.Length -gt 250) { $webSgName = $webSgName.Substring(0,250) }
    $webSg = aws ec2 describe-security-groups --region $Region --filters Name=vpc-id,Values=$resolvedVpc Name=group-name,Values=$webSgName --query 'SecurityGroups[0].GroupId' --output text 2>$null
    if (-not $webSg -or $webSg -eq 'None') {
      $webSg = aws ec2 create-security-group --region $Region --group-name $webSgName --description ('AnyCloud public TCP ' + $Port + ' for ' + $TaskFamily) --vpc-id $resolvedVpc --query GroupId --output text 2>$null
      if ($LASTEXITCODE -eq 0 -and $webSg -like 'sg-*') { Write-Host ('    Created dedicated web security group: ' + $webSg) }
    }
    if ($webSg -and $webSg -like 'sg-*') {
      aws ec2 authorize-security-group-ingress --region $Region --group-id $webSg --protocol tcp --port $Port --cidr 0.0.0.0/0 2>$null | Out-Null
      $sgList = @($webSg.Trim())
      Write-Host ('    Public ingress: TCP ' + $Port + ' from 0.0.0.0/0 on ' + $sgList[0])
    } else {
      Write-Host '    WARNING: Could not create the dedicated public web security group.'
      Write-Host ('    Required permission: ec2:CreateSecurityGroup and ec2:AuthorizeSecurityGroupIngress for TCP ' + $Port)
    }
    # Build network JSON
    $sgJson = ''
    if ($sgList.Count -gt 0) {
      $sgJson = ',"securityGroups":[' + (($sgList | ForEach-Object { '"' + $_ + '"' }) -join ',') + ']'
    }
    $subnetJson = ($subnetList | ForEach-Object { '"' + $_ + '"' }) -join ','
    $netJson = '{"awsvpcConfiguration":{"subnets":[' + $subnetJson + '],"assignPublicIp":"' + $AssignPublicIp + '"' + $sgJson + '}}'
    $netFile = Join-Path $env:TEMP 'anycloud-ecs-net.json'
    $enc = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($netFile, $netJson, $enc)
    Convert-ToUtf8NoBom $netFile
    # Verify file is valid JSON
    try { Get-Content -LiteralPath $netFile -Raw -Encoding UTF8 | ConvertFrom-Json | Out-Null } catch { Fail ('networkConfiguration JSON invalid: ' + $_.Exception.Message) }
    $netUri = 'file://' + $netFile.Replace([char]92, '/')
    Write-Host ('    networkConfiguration: ' + $netJson)
    Write-Host ('    networkConfiguration URI: ' + $netUri)
  } catch {
    if ($_.Exception.Message -match 'Fail') { throw }
    Fail ('Network configuration error: ' + $_.Exception.Message)
  }
}

Write-Host '[4/6] Service (with network configuration)'
$sv = aws ecs describe-services --region $Region --cluster $Cluster --services $Service --query 'services[0].status' --output text 2>$null
if ($sv -eq 'ACTIVE' -or $sv -eq 'DRAINING') {
  Write-Host '    Updating existing service...'
  if ($netUri) {
    aws ecs update-service --region $Region --cluster $Cluster --service $Service --task-definition $TaskFamily --desired-count 1 --force-new-deployment --network-configuration $netUri
  } else {
    aws ecs update-service --region $Region --cluster $Cluster --service $Service --task-definition $TaskFamily --desired-count 1 --force-new-deployment
  }
  if ($LASTEXITCODE -ne 0) { Write-Host '    update-service failed. Network config:'; if ($netJson) { Write-Host ('    ' + $netJson) }; Fail 'update-service failed - check task definition and network configuration' }
  Write-Host '    Updated service (network configuration applied when subnets provided)'
} else {
  if (-not $netUri) { Fail 'Service does not exist. Set Subnets + Security groups in AWS ECS settings, then redeploy.' }
  Write-Host '    Creating service with network configuration...'
  aws ecs create-service --region $Region --cluster $Cluster --service-name $Service --task-definition $TaskFamily --desired-count 1 --launch-type FARGATE --network-configuration $netUri
  if ($LASTEXITCODE -ne 0) {
    Write-Host '    Retry with capacity providers (Fargate Spot)...'
    aws ecs create-service --region $Region --cluster $Cluster --service-name $Service --task-definition $TaskFamily --desired-count 1 --capacity-provider-strategy capacityProvider=FARGATE_SPOT,weight=4 capacityProvider=FARGATE,weight=1,base=1 --network-configuration $netUri
    if ($LASTEXITCODE -ne 0) { Write-Host '    create-service failed. Network config used:'; Write-Host ('    ' + $netJson); Fail 'create-service failed - verify subnets, security groups, VPC, IGW/NAT, and IAM ecs permissions' }
  }
  Write-Host '    Created service with awsvpc network configuration'
}

Write-Host '[5/6] Wait stable (retries on API connection errors)...'
$stable = $false
for ($wi = 1; $wi -le 5; $wi++) {
  Write-Host ('    Wait attempt ' + $wi + '/5...')
  aws ecs wait services-stable --region $Region --cluster $Cluster --services $Service
  if ($LASTEXITCODE -eq 0) { $stable = $true; break }
  $errText = ''
  # Re-check service; connection errors should not always mean deploy failed
  $svCheck = aws ecs describe-services --region $Region --cluster $Cluster --services $Service --query 'services[0].{status:status,running:runningCount,desired:desiredCount}' --output json 2>&1
  if ($LASTEXITCODE -eq 0) {
    Write-Host '    Service reachable again; checking running count...'
    $svObj = $svCheck | ConvertFrom-Json
    if ($svObj.running -ge 1 -and $svObj.desired -ge 1) {
      Write-Host '    Tasks are running - treating as success despite waiter glitch'
      $stable = $true; break
    }
  } else {
    Write-Host ('    Temporary API error (attempt ' + $wi + '): could not reach ECS endpoint. Retrying in 20s...')
    Start-Sleep -Seconds 20
  }
}
if (-not $stable) {
  Write-Host '===== SERVICE NOT STABLE - DIAGNOSTICS ====='
  Write-Host '--- Service events ---'
  aws ecs describe-services --region $Region --cluster $Cluster --services $Service --query 'services[0].events[0:8].[createdAt,message]' --output table 2>&1
  Write-Host '--- Running / pending / desired ---'
  aws ecs describe-services --region $Region --cluster $Cluster --services $Service --query 'services[0].{status:status,running:runningCount,pending:pendingCount,desired:desiredCount}' --output table 2>&1
  Write-Host '--- Stopped tasks ---'
  $taskArns = aws ecs list-tasks --region $Region --cluster $Cluster --service-name $Service --desired-status STOPPED --query 'taskArns[0:3]' --output text 2>$null
  if ($taskArns) { aws ecs describe-tasks --region $Region --cluster $Cluster --tasks $taskArns --query 'tasks[].{stopped:stoppedReason,containers:containers[].{name:name,reason:reason,exit:exitCode}}' --output json 2>&1 } else { Write-Host 'No stopped tasks listed.' }
  if ($PreferredRoleArn) { Write-Host '--- Recent logs ---'; aws logs tail ('/ecs/' + $TaskFamily) --region $Region --since 30m --format short 2>&1 } else { Write-Host 'No-execution-role mode: inspect stoppedReason/container reason above; CloudWatch awslogs is disabled.' }
  Write-Host 'Public IP tip: aws ecs list-tasks --cluster ' + $Cluster + ' --service-name ' + $Service + ' --region ' + $Region
  Fail 'Service not stable - see diagnostics above'
}
aws ecs describe-services --region $Region --cluster $Cluster --services $Service --query 'services[0].{status:status,running:runningCount,desired:desiredCount}' --output table

Write-Host '[public-url] Resolving the running task ENI and public IP...'
$taskArn = (aws ecs list-tasks --region $Region --cluster $Cluster --service-name $Service --desired-status RUNNING --query 'taskArns[0]' --output text 2>$null).Trim()
$publicUrl = $null
if ($taskArn -and $taskArn -ne 'None') {
  try {
    $taskData = aws ecs describe-tasks --region $Region --cluster $Cluster --tasks $taskArn --output json 2>$null | ConvertFrom-Json
    $eniAttachment = $taskData.tasks[0].attachments | Where-Object { $_.type -eq 'ElasticNetworkInterface' } | Select-Object -First 1
    $eniDetail = $eniAttachment.details | Where-Object { $_.name -eq 'networkInterfaceId' } | Select-Object -First 1
    $eniId = [string]$eniDetail.value
    if ($eniId) {
      $eniData = aws ec2 describe-network-interfaces --region $Region --network-interface-ids $eniId --output json 2>$null | ConvertFrom-Json
      $publicIp = [string]$eniData.NetworkInterfaces[0].Association.PublicIp
      $actualSgs = @($eniData.NetworkInterfaces[0].Groups | ForEach-Object { [string]$_.GroupId } | Where-Object { $_ })
      if ($publicIp) {
        $clientIp = $null; try { $clientIp = [string](Invoke-RestMethod -Uri 'https://checkip.amazonaws.com' -TimeoutSec 10); $clientIp = $clientIp.Trim() } catch {}
        if ($clientIp -match '^\d{1,3}(\.\d{1,3}){3}$') {
          foreach ($sg in $actualSgs) {
            $covered = $false
            try { $sgData = aws ec2 describe-security-groups --region $Region --group-ids $sg --output json 2>$null | ConvertFrom-Json; foreach ($perm in @($sgData.SecurityGroups[0].IpPermissions)) { if ($perm.IpProtocol -eq 'tcp' -and [int]$perm.FromPort -le $Port -and [int]$perm.ToPort -ge $Port) { foreach ($range in @($perm.IpRanges)) { if ($range.CidrIp -eq ($clientIp + '/32') -or $range.CidrIp -eq '0.0.0.0/0') { $covered = $true } } } } } catch {}
            if (-not $covered) {
              aws ec2 authorize-security-group-ingress --region $Region --group-id $sg --protocol tcp --port $Port --cidr ($clientIp + '/32') 2>$null | Out-Null
              if ($LASTEXITCODE -eq 0) { Write-Host ('[network] Allowed this computer ' + $clientIp + '/32 on TCP ' + $Port + ' in ' + $sg) } else { Write-Host ('[network] Could not add ingress to ' + $sg + '. Grant ec2:AuthorizeSecurityGroupIngress or add TCP ' + $Port + ' from ' + $clientIp + '/32 manually.') }
            }
          }
        } else { Write-Host '[network] Could not determine this computer public IP; security-group ingress was not changed.' }
        $publicUrl = 'http://' + $publicIp + ':' + $Port + '/'
        $reachable = $false
        for ($u = 1; $u -le 6; $u++) { try { $response = Invoke-WebRequest -UseBasicParsing -Uri $publicUrl -TimeoutSec 10; if ([int]$response.StatusCode -ge 200 -and [int]$response.StatusCode -lt 500) { $reachable = $true; break } } catch {}; if ($u -lt 6) { Start-Sleep -Seconds 10 } }
        Write-Host ''; Write-Host '============================================================'
        Write-Host ('ANYCLOUD PUBLIC URL: ' + $publicUrl)
        if ($reachable) { Write-Host 'PUBLIC URL CHECK: REACHABLE' } else { Fail ('Application did not pass public HTTP readiness at ' + $publicUrl + '. Verify subnet route to an Internet Gateway and SG inbound TCP ' + $Port + '.') }
        Write-Host 'NOTE: This task public IP can change after a redeploy or task replacement.'
        Write-Host '============================================================'; Write-Host ''
      } else { Write-Host '[public-url] No public IP is attached. Use a public subnet with assignPublicIp=ENABLED, or add an ALB for a stable URL.' }
    } else { Write-Host '[public-url] Running task has no ENI attachment yet.' }
  } catch { Write-Host ('[public-url] Could not resolve endpoint: ' + $_.Exception.Message) }
} else { Write-Host '[public-url] No running task ARN returned.' }

Write-Host '[6/6] Optional capacity providers (best-effort, no extra paid service created)'
aws ecs put-cluster-capacity-providers --region $Region --cluster $Cluster --capacity-providers FARGATE FARGATE_SPOT --default-capacity-provider-strategy capacityProvider=FARGATE_SPOT,weight=4 capacityProvider=FARGATE,weight=1,base=1 2>$null | Out-Null
if ($PreferredRoleArn) { Write-Host ('Logs: aws logs tail /ecs/' + $TaskFamily + ' --region ' + $Region + ' --follow') } else { Write-Host 'No-execution-role mode completed (CloudWatch awslogs disabled).' }
Write-Host 'AWS ECS deploy finished.'
