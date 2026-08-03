AnyCloud Azure deploy - complete checklist
==========================================

1) Wait for provider registration
3) Azure Container Registry basics (Basic SKU, docker push - no ACR Tasks)
4) Local deploy: deploy\azure-deploy.cmd
5) Check Container App logs (az containerapp logs show --type console|system)
6) Use Azure Monitor (metrics Requests/Replicas/RestartCount + Log Analytics)
7) Error handling block (try/catch + recovery checklist on failure)
8) Monitor deployment health (FQDN + runningStatus)
9) GitHub Actions fallback: .github/workflows/azure-container-apps.yml
10) Azure DevOps Pipelines: azure-pipelines.yml (service connection anycloud-azure)
7) Optional ACR Tasks quota only if you force --source yourself

Health commands:
  az containerapp show -n <app> -g <rg>
  az containerapp revision list -n <app> -g <rg> -o table
  az containerapp logs show -n <app> -g <rg> --follow

ACR basics:
  az acr login --name <acr>
  az acr repository show-tags --name <acr> --repository <app>
