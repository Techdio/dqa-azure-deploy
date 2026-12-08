# Data Quality App — Azure Container Apps Deployment

Public infrastructure templates for deploying the event-driven, scale-to-zero background engine for the Dynamics 365 Data Quality App (Techdio ApS) into **your own Azure tenant**.

## What this deploys

- **3 isolated Azure Container Apps Jobs** that scale to zero when idle (DuplicatesAndMerge, DataHealth, SystemMaintenance)
- **Bootstrap and hourly sweep jobs** for initial registration, schedule backfill, and health monitoring
- **Azure Service Bus (Basic)** queues for instant wake-up events
- **Azure Blob Storage** (private container, shared-key access disabled) for long-job checkpointing and resume
- **User-Assigned Managed Identity** (secretless same-tenant authentication to Dataverse, Service Bus, and Blob Storage)
- **Container image:** `ghcr.io/techdio/dqa-engine:latest` (public image; can be overridden to a private Azure Container Registry)

Zero customer data, environment URLs, or credentials are hosted by or transmitted to Techdio.

## How to deploy

### Option 1: Guided setup inside Dynamics 365 (recommended)

Open **Scheduled Jobs > Engine setup** inside the Data Quality App. The page generates a pre-filled Azure Cloud Shell command locally in your browser (works in both PowerShell and Bash).

### Option 2: Azure Portal template form

Open the static Azure Portal deployment form directly in your own tenant:

[Deploy to Azure](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FTechdio%2Fdqa-azure-deploy%2Fmain%2Fazuredeploy-aca.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2FTechdio%2Fdqa-azure-deploy%2Fmain%2FcreateUiDefinition.json)

## Files

- `main.bicep` — Bicep source template
- `azuredeploy-aca.json` — Compiled static ARM template
- `createUiDefinition.json` — Azure Portal deployment form definition
- `deploy-cloudshell.sh` — Interactive Azure Cloud Shell deployment script
