AnyCloud AWS ECS - package section
==================================

PACKAGE FILES
  Dockerfile
  deploy/AWS-ECS-PACKAGE.json
  deploy/aws-ecs-task-definition.json
  deploy/aws-ecs-deploy.ps1
  deploy/aws-cloudwatch-insights-queries.json
  deploy/AWS-ECS-README.txt

REQUIRED SETTINGS
  awsRegion, awsCluster, awsService, dockerUser

OPTIONAL EXECUTION ROLE
  Leave awsRole blank for a PUBLIC Docker Hub image with no CloudWatch awslogs.
  Set awsRole only when ECR, private-registry auth, Secrets Manager or awslogs is required.
ARN FORMAT EXAMPLES (optional awsRole)
  Execution role: arn:aws:iam::123456789012:role/ecsTaskExecutionRole
  Task role:      arn:aws:iam::123456789012:role/ecsTaskRole
  Pattern:        arn:aws:iam::ACCOUNT_ID:role/ROLE_NAME
  Account ID:     aws sts get-caller-identity --query Account --output text
  List ECS roles: aws iam list-roles --query Roles[?contains(RoleName,'ecs')].Arn

FARGATE NETWORKING
  networkMode=awsvpc (task definition) - required for Fargate
  Each task ENI lands in awsSubnets; SG controls port access

VPC CONFIGURATION
  awsVpcId            vpc-xxxxxxxx
  awsSubnets          subnet-a,subnet-b (2+ AZs)
  awsSecurityGroups   sg-xxx (inbound app port)
  awsAssignPublicIp   ENABLED (demo) | DISABLED (private+NAT)
  VPC DNS hostnames + DNS resolution: enabled
  Routes: 0.0.0.0/0 -> IGW (public) or NAT (private)
  Discover: aws ec2 describe-vpcs | describe-subnets | describe-security-groups

TRANSIT GATEWAY (optional multi-VPC / hybrid)
  awsTransitGatewayId   tgw-xxxxxxxx
  awsTgwAttachmentId    tgw-attach-xxxxxxxx
  Create TGW:   aws ec2 create-transit-gateway
  Attach VPC:   aws ec2 create-transit-gateway-vpc-attachment --transit-gateway-id tgw-XXX --vpc-id vpc-XXX --subnet-ids subnet-a subnet-b
  Routes: add other VPC CIDRs in subnet route tables targeting tgw-XXX
  Verify: aws ec2 describe-transit-gateway-attachments

APPLICATION HEALTH CHECK
  Generic task definitions do not assume Python, curl, or wget exists.
  AnyCloud probes the resolved public URL after the Fargate task starts.
  For load-balanced production, configure an ALB target-group health path.

AWS CLI
  aws --version
  aws configure     # or aws sso login
  docker login

DEPLOY
  Analyze Project -> Save -> Deploy selected clouds (AWS ECS)
  Or:  .\deploy\aws-ecs-deploy.ps1

BEST PRACTICES
  - Public-image mode omits executionRoleArn and awslogs
  - If enabling an execution role, use a real existing ARN
  - Restrict SG to ALB/clients; allow egress 443 for registry pulls
  - Prefer immutable image tags over :latest in production
  - Use SSM/Secrets Manager for production API keys
  - Force new deployment on each task definition revision
  - CloudWatch Logs/Insights are available only when an execution role is configured

LOGS / INSIGHTS
  aws logs tail /ecs/diabetic-prediction-model-deeplearning-main --follow
  Queries: deploy/aws-cloudwatch-insights-queries.json


TROUBLESHOOTING
  1 aws sts get-caller-identity   else aws configure
  2 docker info && docker login
  3 Analyze Project -> Save
  4 AWS ECS settings: region cluster service dockerUser; role is optional
  5 No-role mode requires a PUBLIC Docker Hub repository
  6 New service: VPC subnets security group (same VPC)
  7 aws ecs describe-services / aws logs tail /ecs/<app>



ANALYZE CLOUDWATCH LOGS
  File: deploy/aws-cloudwatch-insights-queries.json
  Script: deploy/aws-ecs-diagnostics.ps1  (steps 7-9)
  Quick: aws logs tail /ecs/diabetic-prediction-model-deeplearning-main --region ap-south-1 --follow
  Insights: see queries recent-events, errors-and-exceptions, by-stream, startup, health-failures

ECS TASK DEFINITIONS
  File: deploy/aws-ecs-task-definition.json
  Guide: deploy/aws-ecs-task-definition-guide.txt
  Deploy registers a new revision after no-role/optional-role normalization

DIAGNOSTIC STEPS
  Run: powershell -File .\deploy\aws-ecs-diagnostics.ps1
  Covers: identity, cluster, service events, task def, running/stopped tasks,
          CloudWatch tail, Logs Insights error query
  Also auto-runs on deploy when service fails to stabilize

OFFICIAL LINKS
  ECS getting started: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/getting-started.html
  Fargate: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/AWS_Fargate.html
  Task execution role: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task_execution_IAM_role.html
  Fargate networking: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/fargate-task-networking.html
  CloudWatch Logs: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/using_awslogs.html
  Fargate Spot: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/fargate-capacity-providers.html
  AWS CLI install: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
  ECS console: https://console.aws.amazon.com/ecs/v2/clusters
  IAM roles: https://console.aws.amazon.com/iam/home#/roles
