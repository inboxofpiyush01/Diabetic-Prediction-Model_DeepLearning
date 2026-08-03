# AnyCloud AWS ECS - diagnostic steps (run anytime)
param(
  [string]$AwsProfile = '',
  [string]$S3Bucket = '',
  [string]$Region = 'ap-south-1',
  [string]$Cluster = 'diabetic-prediction-model-deeplearning-main-cluster',
  [string]$Service = 'diabetic-prediction-model-deeplearning-main',
  [string]$TaskFamily = 'diabetic-prediction-model-deeplearning-main',
  [string]$LogGroup = '/ecs/diabetic-prediction-model-deeplearning-main'
)
$ErrorActionPreference = 'Continue'
if ($env:AWS_PROFILE) { Write-Host ('Profile=' + $env:AWS_PROFILE) }
Write-Host '===== AWS ECS DIAGNOSTICS ====='
Write-Host ('Region=' + $Region + ' Cluster=' + $Cluster + ' Service=' + $Service)
Write-Host ''
Write-Host '[1] Caller identity'
aws sts get-caller-identity --region $Region
Write-Host ''
Write-Host '[2] Cluster status'
aws ecs describe-clusters --region $Region --clusters $Cluster --query 'clusters[0].{name:clusterName,status:status,services:activeServicesCount,tasks:runningTasksCount}' --output table
Write-Host ''
Write-Host '[3] Service status + events'
aws ecs describe-services --region $Region --cluster $Cluster --services $Service --query 'services[0].{status:status,running:runningCount,pending:pendingCount,desired:desiredCount,taskDef:taskDefinition}' --output table
aws ecs describe-services --region $Region --cluster $Cluster --services $Service --query 'services[0].events[0:10].[createdAt,message]' --output table
Write-Host ''
Write-Host '[4] Task definition (latest)'
aws ecs describe-task-definition --region $Region --task-definition $TaskFamily --query 'taskDefinition.{family:family,revision:revision,cpu:cpu,memory:memory,role:executionRoleArn,network:networkMode,status:status}' --output table
aws ecs describe-task-definition --region $Region --task-definition $TaskFamily --query 'taskDefinition.containerDefinitions[0].{name:name,image:image,port:portMappings[0].containerPort,health:healthCheck.command}' --output json
Write-Host ''
Write-Host '[5] Running tasks'
aws ecs list-tasks --region $Region --cluster $Cluster --service-name $Service --desired-status RUNNING --output table
Write-Host ''
Write-Host '[6] Stopped tasks + reasons'
$stopped = aws ecs list-tasks --region $Region --cluster $Cluster --service-name $Service --desired-status STOPPED --query 'taskArns[0:5]' --output text 2>$null
if ($stopped) {
  aws ecs describe-tasks --region $Region --cluster $Cluster --tasks ($stopped -split '\s+') --query 'tasks[].{arn:taskArn,stopped:stoppedReason,stopCode:stopCode,containers:containers[].{name:name,reason:reason,exit:exitCode,status:lastStatus}}' --output json
} else { Write-Host 'No stopped tasks found.' }
Write-Host ''
Write-Host '[7] CloudWatch log group'
aws logs describe-log-groups --region $Region --log-group-name-prefix $LogGroup --query 'logGroups[0].{name:logGroupName,storedBytes:storedBytes,retention:retentionInDays}' --output table
Write-Host ''
Write-Host '[8] Analyze CloudWatch Logs (tail last 30 min)'
aws logs tail $LogGroup --region $Region --since 30m --format short 2>$null
if ($LASTEXITCODE -ne 0) { Write-Host 'No log streams yet (tasks may never have started).' }
Write-Host ''
Write-Host '[9] CloudWatch Logs Insights - recent errors (last 1h)'
$end = [int][double]::Parse((Get-Date -UFormat %s))
$start = $end - 3600
$qid = aws logs start-query --region $Region --log-group-name $LogGroup --start-time $start --end-time $end --query-string 'fields @timestamp, @message | filter @message like /(?i)(error|exception|traceback|failed|fatal)/ | sort @timestamp desc | limit 20' --query queryId --output text 2>$null
if ($qid) { Start-Sleep -Seconds 3; aws logs get-query-results --region $Region --query-id $qid --output json }
Write-Host ''
Write-Host '===== DIAGNOSTICS COMPLETE ====='
Write-Host ('Insights queries file: deploy/aws-cloudwatch-insights-queries.json')
Write-Host ('Task definition file:  deploy/aws-ecs-task-definition.json')
