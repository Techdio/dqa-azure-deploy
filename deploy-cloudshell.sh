#!/usr/bin/env bash
# Deploy the 3-lane, scale-to-zero Azure Container Apps Background Engine into your own Azure tenant.
# Generated locally from Scheduled Jobs > Engine setup; zero environment metadata is sent to Techdio.
set -euo pipefail

ORG_URL="${ORG_URL:-}"
LOCATION="${LOCATION:-westeurope}"
COMPUTE_SIZE="${COMPUTE_SIZE:-Standard}"
AUTH_MODE="${AUTH_MODE:-ManagedIdentity}"
REPLICA_TIMEOUT="${REPLICA_TIMEOUT:-14400}"
DUPES_MERGE_CONCURRENCY="${DUPES_MERGE_CONCURRENCY:-3}"
DATA_HEALTH_CONCURRENCY="${DATA_HEALTH_CONCURRENCY:-3}"
SYS_MAINT_CONCURRENCY="${SYS_MAINT_CONCURRENCY:-2}"
CONTAINER_IMAGE="${CONTAINER_IMAGE:-ghcr.io/techdio/dqa-engine:latest}"
TEMPLATE_URI="${TEMPLATE_URI:-https://raw.githubusercontent.com/Techdio/dqa-azure-deploy/main/azuredeploy-aca.json}"
ACR_SERVER="${ACR_SERVER:-}"
RESOURCE_GROUP="${RESOURCE_GROUP:-}"

SUB_NAME=$(az account show --query "name" -o tsv)
SUB_ID=$(az account show --query "id" -o tsv)
echo "Active Azure subscription: $SUB_NAME ($SUB_ID)"
SUB_COUNT=$(az account list --query "length([?state=='Enabled'])" -o tsv 2>/dev/null || echo "1")
if [[ "$SUB_COUNT" -gt 1 ]]; then
  echo ""
  echo "Available subscriptions:"
  az account list --query "[?state=='Enabled'].{Name:name, Id:id, Default:isDefault}" -o table
  echo ""
  read -r -p "Subscription name or ID [Enter to keep '$SUB_NAME']: " SUB_INPUT
  if [[ -n "$SUB_INPUT" ]]; then
    az account set --subscription "$SUB_INPUT"
    SUB_NAME=$(az account show --query "name" -o tsv)
    SUB_ID=$(az account show --query "id" -o tsv)
    echo "Using subscription: $SUB_NAME ($SUB_ID)"
  fi
fi

if [[ -z "$ORG_URL" ]]; then
  read -r -p "Dataverse environment URL (e.g. https://yourorg.crm4.dynamics.com): " ORG_URL
fi

if [[ -z "$RESOURCE_GROUP" ]]; then
  ORG_SLUG=$(echo "$ORG_URL" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s#\..*$##' | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//' | cut -c1-40)
  if [[ -n "$ORG_SLUG" ]]; then
    RESOURCE_GROUP="rg-dqa-engine-${ORG_SLUG}"
  else
    RESOURCE_GROUP="rg-dqa-engine"
  fi
fi

read -r -p "Azure Resource Group name [$RESOURCE_GROUP]: " RG_INPUT
RESOURCE_GROUP="${RG_INPUT:-$RESOURCE_GROUP}"

CLIENT_ID="${CLIENT_ID:-}"
CLIENT_SECRET="${CLIENT_SECRET:-}"
if [[ "$AUTH_MODE" == "ClientSecret" ]]; then
  [[ -z "$CLIENT_ID" ]] && read -r -p "Entra ID Application (client) ID: " CLIENT_ID
  [[ -z "$CLIENT_SECRET" ]] && read -r -s -p "Entra ID Client Secret: " CLIENT_SECRET && echo ""
fi

REGISTERED=$(az provider list --query "[?registrationState=='Registered'].namespace" -o tsv 2>/dev/null | tr -d '\r' || true)
for NS in Microsoft.App Microsoft.ServiceBus Microsoft.Storage Microsoft.OperationalInsights Microsoft.ManagedIdentity; do
  if ! printf '%s\n' "$REGISTERED" | grep -qiFx "$NS"; then
    echo "Registering Azure resource provider $NS..."
    az provider register --namespace "$NS" --wait --output none
  fi
done

echo "Ensuring resource group '$RESOURCE_GROUP' in '$LOCATION'..."
az group create --name "$RESOURCE_GROUP" --location "$LOCATION" --output none

echo "Deploying 3-lane scale-to-zero background engine (first-time Container Apps Environment setup typically takes 10 to 15 minutes)..."
OUTPUTS=$(az deployment group create \
  --resource-group "$RESOURCE_GROUP" \
  --template-uri "$TEMPLATE_URI" \
  --parameters \
    orgUrl="$ORG_URL" \
    location="$LOCATION" \
    computeSize="$COMPUTE_SIZE" \
    authMode="$AUTH_MODE" \
    clientId="$CLIENT_ID" \
    clientSecret="$CLIENT_SECRET" \
    replicaTimeoutSeconds="$REPLICA_TIMEOUT" \
    duplicatesMergeConcurrency="$DUPES_MERGE_CONCURRENCY" \
    dataHealthConcurrency="$DATA_HEALTH_CONCURRENCY" \
    systemMaintenanceConcurrency="$SYS_MAINT_CONCURRENCY" \
    containerImage="$CONTAINER_IMAGE" \
    acrServer="$ACR_SERVER" \
  --query "properties.outputs" \
  --output json)

MI_CLIENT_ID=$(echo "$OUTPUTS" | python3 -c "import sys,json; print(json.load(sys.stdin)['managedIdentityClientId']['value'])")
BOOTSTRAP_JOB=$(echo "$OUTPUTS" | python3 -c "import sys,json; print(json.load(sys.stdin)['bootstrapJobName']['value'])")

echo ""
echo "Deployment complete."
if [[ "$AUTH_MODE" == "ManagedIdentity" ]]; then
  echo "Managed Identity Application (client) ID: $MI_CLIENT_ID"
  echo ""
  echo "Next step in Power Platform Admin Center (https://admin.powerplatform.microsoft.com):"
  echo "  1. Open your environment > Settings > Users + permissions > Application users."
  echo "  2. Select New app user > Add an app > search by Client ID: $MI_CLIENT_ID"
  echo "  3. Select the root business unit and assign the System Administrator security role, then select Create."
  echo ""
  read -r -p "Press Enter after adding the application user in Power Platform Admin Center..."
fi

echo "Starting initial registration and schedule backfill ($BOOTSTRAP_JOB)..."
AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az extension add --name containerapp --only-show-errors --output none 2>/dev/null || true
AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job start --name "$BOOTSTRAP_JOB" --resource-group "$RESOURCE_GROUP" --output none
echo "Bootstrap started. Return to Scheduled Jobs > Engine setup to confirm Connected (On-Demand)."
