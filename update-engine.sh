#!/usr/bin/env bash
# Update an existing 3-lane Azure Container Apps Background Engine in place.
# Auto-detects the existing Resource Group and job prefix matching ORG_URL, updates all 5 jobs
# without recreating the Managed Identity or Dataverse Application User, and runs Bootstrap.
set -euo pipefail

ORG_URL="${ORG_URL:-}"
RESOURCE_GROUP="${RESOURCE_GROUP:-}"
CONTAINER_IMAGE="${CONTAINER_IMAGE:-}"
DEFAULT_PUBLIC_IMAGE="ghcr.io/techdio/dqa-engine:latest"
DUPES_MERGE_CONCURRENCY="${DUPES_MERGE_CONCURRENCY:-3}"
DATA_HEALTH_CONCURRENCY="${DATA_HEALTH_CONCURRENCY:-3}"
SYS_MAINT_CONCURRENCY="${SYS_MAINT_CONCURRENCY:-2}"
TEMPLATE_VERSION="${TEMPLATE_VERSION:-2}"

SUB_NAME=$(az account show --query "name" -o tsv | tr -d '\r')
SUB_ID=$(az account show --query "id" -o tsv | tr -d '\r')
echo "Active Azure subscription: $SUB_NAME ($SUB_ID)"
SUB_COUNT=$(az account list --query "length([?state=='Enabled'])" -o tsv 2>/dev/null | tr -d '\r' || echo "1")
if [[ "$SUB_COUNT" -gt 1 ]]; then
  echo ""
  echo "Available subscriptions:"
  az account list --query "[?state=='Enabled'].{Name:name, Id:id, Default:isDefault}" -o table
  echo ""
  read -r -p "Subscription name or ID [Enter to keep '$SUB_NAME']: " SUB_INPUT
  if [[ -n "$SUB_INPUT" ]]; then
    az account set --subscription "$SUB_INPUT"
    SUB_NAME=$(az account show --query "name" -o tsv | tr -d '\r')
    SUB_ID=$(az account show --query "id" -o tsv | tr -d '\r')
    echo "Using subscription: $SUB_NAME ($SUB_ID)"
  fi
fi

AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az extension add --name containerapp --only-show-errors --output none 2>/dev/null || true

FOUND_RG=""
FOUND_PREFIX=""
FOUND_IMAGE=""

echo "Scanning subscription for existing Data Quality App background engine jobs..."
JOBS_JSON=$(AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job list \
  --query "[?ends_with(name, '-dupes-merge')].{rg:resourceGroup, name:name, org:properties.template.containers[0].env[?name=='OrgUrl'].value | [0], image:properties.template.containers[0].image}" \
  -o json 2>/dev/null || echo "[]")

MATCH=$(python3 -c '
import json, sys
jobs = json.loads(sys.argv[1] or "[]")
want_org = (sys.argv[2] or "").strip().rstrip("/").lower()
want_rg = (sys.argv[3] or "").strip().lower()
picked = None
for j in jobs:
    rg = (j.get("rg") or "").strip()
    name = (j.get("name") or "").strip()
    org = (j.get("org") or "").strip().rstrip("/").lower()
    if want_rg and rg.lower() == want_rg:
        picked = j
        break
    if want_org and org == want_org:
        picked = j
        break
if picked is None and len(jobs) == 1 and not want_rg:
    picked = jobs[0]
if picked:
    pfx = (picked.get("name") or "")[:-len("-dupes-merge")]
    print((picked.get("rg") or "") + "|" + pfx + "|" + (picked.get("image") or ""))
' "$JOBS_JSON" "$ORG_URL" "$RESOURCE_GROUP")

if [[ -n "$MATCH" ]]; then
  IFS='|' read -r FOUND_RG FOUND_PREFIX FOUND_IMAGE <<< "$MATCH"
fi

if [[ -n "$FOUND_RG" ]]; then
  echo "Found engine '$FOUND_PREFIX' in resource group '$FOUND_RG'."
  read -r -p "Azure Resource Group name [$FOUND_RG]: " RG_INPUT
  RESOURCE_GROUP="${RG_INPUT:-$FOUND_RG}"
else
  if [[ -z "$RESOURCE_GROUP" ]]; then
    if [[ -n "$ORG_URL" ]]; then
      ORG_SLUG=$(echo "$ORG_URL" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s#\..*$##' | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//' | cut -c1-40)
      RESOURCE_GROUP="rg-dqa-engine-${ORG_SLUG}"
    else
      RESOURCE_GROUP="rg-dqa-engine"
    fi
  fi
  read -r -p "Azure Resource Group name [$RESOURCE_GROUP]: " RG_INPUT
  RESOURCE_GROUP="${RG_INPUT:-$RESOURCE_GROUP}"
fi

# Re-query selected resource group to confirm exact job prefix & current image.
RG_JOB_JSON=$(AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job list \
  --resource-group "$RESOURCE_GROUP" \
  --query "[?ends_with(name, '-dupes-merge')].{name:name, image:properties.template.containers[0].image}" \
  -o json 2>/dev/null || echo "[]")

RG_MATCH=$(python3 -c '
import json, sys
jobs = json.loads(sys.argv[1] or "[]")
if jobs:
    name = (jobs[0].get("name") or "").strip()
    pfx = name[:-len("-dupes-merge")]
    print(pfx + "|" + (jobs[0].get("image") or "").strip())
' "$RG_JOB_JSON")

if [[ -z "$RG_MATCH" ]]; then
  echo "No background engine jobs (*-dupes-merge) found in resource group '$RESOURCE_GROUP'."
  echo "Check your subscription (az account show) or Resource Group name and try again."
  exit 1
fi

IFS='|' read -r JOB_PREFIX CURRENT_IMAGE <<< "$RG_MATCH"

TARGET_IMAGE="$CONTAINER_IMAGE"
if [[ -z "$TARGET_IMAGE" ]]; then
  if [[ -z "$CURRENT_IMAGE" || "$CURRENT_IMAGE" == ghcr.io/techdio/dqa-engine* ]]; then
    TARGET_IMAGE="$DEFAULT_PUBLIC_IMAGE"
  else
    # Preserve private ACR image path while updating template & concurrency settings.
    TARGET_IMAGE="$CURRENT_IMAGE"
  fi
fi

echo ""
echo "Updating engine '$JOB_PREFIX' in '$RESOURCE_GROUP'..."
echo "  Image:    $TARGET_IMAGE"
echo "  Ceilings: DuplicatesAndMerge=$DUPES_MERGE_CONCURRENCY, DataHealth=$DATA_HEALTH_CONCURRENCY, SystemMaintenance=$SYS_MAINT_CONCURRENCY"
echo "  Template: v$TEMPLATE_VERSION"
echo ""

AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job update \
  --name "${JOB_PREFIX}-dupes-merge" \
  --resource-group "$RESOURCE_GROUP" \
  --image "$TARGET_IMAGE" \
  --max-executions "$DUPES_MERGE_CONCURRENCY" \
  --set-env-vars "EngineLaneMaxConcurrency=${DUPES_MERGE_CONCURRENCY}" "EngineTemplateVersion=${TEMPLATE_VERSION}" \
  --output none

AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job update \
  --name "${JOB_PREFIX}-data-health" \
  --resource-group "$RESOURCE_GROUP" \
  --image "$TARGET_IMAGE" \
  --max-executions "$DATA_HEALTH_CONCURRENCY" \
  --set-env-vars "EngineLaneMaxConcurrency=${DATA_HEALTH_CONCURRENCY}" "EngineTemplateVersion=${TEMPLATE_VERSION}" \
  --output none

AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job update \
  --name "${JOB_PREFIX}-sys-maint" \
  --resource-group "$RESOURCE_GROUP" \
  --image "$TARGET_IMAGE" \
  --max-executions "$SYS_MAINT_CONCURRENCY" \
  --set-env-vars "EngineLaneMaxConcurrency=${SYS_MAINT_CONCURRENCY}" "EngineTemplateVersion=${TEMPLATE_VERSION}" \
  --output none

AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job update \
  --name "${JOB_PREFIX}-sweep" \
  --resource-group "$RESOURCE_GROUP" \
  --image "$TARGET_IMAGE" \
  --set-env-vars "EngineTemplateVersion=${TEMPLATE_VERSION}" \
  --output none

AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job update \
  --name "${JOB_PREFIX}-bootstrap" \
  --resource-group "$RESOURCE_GROUP" \
  --image "$TARGET_IMAGE" \
  --set-env-vars "EngineTemplateVersion=${TEMPLATE_VERSION}" \
  --output none

echo "Starting ${JOB_PREFIX}-bootstrap to register the updated engine version..."
AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt az containerapp job start \
  --name "${JOB_PREFIX}-bootstrap" \
  --resource-group "$RESOURCE_GROUP" \
  --output none

echo "Update complete. Return to Scheduled Jobs > Engine setup to confirm you are on the latest version."
