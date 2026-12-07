#!/usr/bin/env bash
# Ledgerline on Azure — build the image and push it to ACR.
#
# Run from the repo root on your own machine, after the infrastructure
# exists (or let azure/scripts/deploy.sh call this script for you):
#   bash azure/scripts/build-and-push.sh
#
# Steps:
#   1. Builds the app image from the repo Dockerfile (ledgerline:local).
#   2. Adds the Application Insights Java agent on top of it
#      (azure/docker/Dockerfile.appinsights) so requests, traces and
#      exceptions flow to App Insights with no code changes. The agent
#      reads APPLICATIONINSIGHTS_CONNECTION_STRING from the environment.
#      Set SKIP_APPINSIGHTS_AGENT=1 to skip this step.
#   3. Tags and pushes the result to ACR as ledgerline:<IMAGE_TAG>.
#
# Prerequisites: Docker, Azure CLI logged in (az login), jq.
set -euo pipefail

PREFIX="${PREFIX:-ledgerline}"
ENVIRONMENT="${ENVIRONMENT:-prod}"
NAME="${PREFIX}-${ENVIRONMENT}"
RG="rg-${NAME}"
IMAGE_TAG="${IMAGE_TAG:-latest}"
ACR_NAME="acr${NAME//-/}"

command -v docker >/dev/null 2>&1 || { echo "ERROR: docker is not installed." >&2; exit 1; }
command -v az >/dev/null 2>&1 || { echo "ERROR: az is not installed." >&2; exit 1; }
az account show >/dev/null 2>&1 || { echo "ERROR: not logged in to Azure. Run 'az login' first." >&2; exit 1; }

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT"

echo "Building ledgerline:local from the repo Dockerfile..."
docker build -t ledgerline:local .

IMAGE="ledgerline:local"
if [ "${SKIP_APPINSIGHTS_AGENT:-0}" != "1" ]; then
  AGENT_JAR="azure/docker/applicationinsights-agent.jar"
  if [ ! -f "$AGENT_JAR" ]; then
    echo "Downloading Application Insights Java agent (3.7.0)..."
    curl -sL --max-time 120 -o "$AGENT_JAR" \
      "https://github.com/microsoft/ApplicationInsights-Java/releases/download/3.7.0/applicationinsights-agent-3.7.0.jar"
  fi
  echo "Adding the Application Insights agent to the image..."
  docker build -f azure/docker/Dockerfile.appinsights -t ledgerline:azure .
  IMAGE="ledgerline:azure"
fi

ACR_LOGIN_SERVER="$(az acr show --resource-group "$RG" --name "$ACR_NAME" --query loginServer -o tsv)"
echo "Pushing to ${ACR_LOGIN_SERVER}/ledgerline:${IMAGE_TAG}..."
az acr login --name "$ACR_NAME" -o none
docker tag "$IMAGE" "${ACR_LOGIN_SERVER}/ledgerline:${IMAGE_TAG}"
docker push "${ACR_LOGIN_SERVER}/ledgerline:${IMAGE_TAG}"

echo "Pushed ${ACR_LOGIN_SERVER}/ledgerline:${IMAGE_TAG}"
echo "Deploy or update the Container App with:"
echo "  az containerapp update --resource-group $RG --name ca-${NAME} --image ${ACR_LOGIN_SERVER}/ledgerline:${IMAGE_TAG}"
