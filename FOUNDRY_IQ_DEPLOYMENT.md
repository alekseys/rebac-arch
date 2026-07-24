# Foundry IQ with Knowledge Bases — Deployment Guide

If you don't have `Microsoft.Authorization/roleAssignments/write` permission on the subscription, use this two-step process:

## Step 1: Deploy without role assignments

```powershell
azd env select ekg3
azd env set DEPLOY_FOUNDRY true
azd env set DEPLOY_KNOWLEDGE true
azd env set SKIP_ROLE_ASSIGNMENTS true
azd up
```

This deploys all resources **but skips ALL role assignments**:
- ✗ Container apps won't be able to pull images from ACR yet
- ✗ AI Search won't have permissions to read the blob data
- ✗ AI Search won't have permissions to call Foundry's OpenAI models

The resources are created but non-functional until you add the role assignments in step 2.

## Step 2: Create all role assignments (requires elevated permissions)

Once deployed, an admin (or you after getting elevated permissions) must run:

```powershell
./scripts/setup-knowledge-roles.ps1 -ResourceGroup "rg-ekg3" -SubscriptionId "b9c57f9a-d9b6-4fa9-8180-ab85d7f2b672"
```

This script creates three role assignments:
1. **AcrPull** on the ACR registry → allows container apps to pull images
2. **Storage Blob Data Reader** on storage → allows AI Search to read HR blob data
3. **Cognitive Services OpenAI User** on Foundry → allows AI Search to call OpenAI models

After this runs, everything will be fully functional.

## One-step deployment (if you have permissions)

If you already have `Microsoft.Authorization/roleAssignments/write` permission, deploy directly:

```powershell
azd env select ekg3
azd env set DEPLOY_FOUNDRY true
azd env set DEPLOY_KNOWLEDGE true
azd up
```

(Don't set `SKIP_ROLE_ASSIGNMENTS` or set it to `false`)

All role assignments will be created automatically, and the system will be fully functional after deployment.

