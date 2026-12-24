#!/usr/bin/env bash
# Deploy Cognita to Azure Container Apps (consumption plan, scales to zero).
#
#   az login
#   research-assistant/scripts/deploy-azure.sh [image-tag]
#
# Images come from .github/workflows/cognita-images.yml. Secrets are read from
# backend/.env (Groq, Tavily) and backend/.env.gcp (database), both git-ignored,
# and are stored as Container Apps secrets. Safe to re-run to redeploy.
set -euo pipefail

TAG="${1:-latest}"
GROUP="${AZURE_GROUP:-cognita}"
REGION="${AZURE_REGION:-northeurope}"   # Ireland, next to the Supabase database
ENVIRONMENT="${AZURE_ENVIRONMENT:-cognita-env}"
REGISTRY="${IMAGE_REGISTRY:-ghcr.io/princeyadav774623}"
BACKEND="$(cd "$(dirname "$0")/../backend" && pwd)"

die() { echo "error: $*" >&2; exit 1; }

# read_env FILE KEY -> value, without surrounding quotes
read_env() {
  local v
  v="$(sed -nE "s/^(export )?$2=//p" "$1" | tail -1 | tr -d '\r')"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  [ -n "$v" ] || die "$2 is missing from $1"
  printf '%s' "$v"
}

command -v az >/dev/null || die "Azure CLI not found. Run: brew install azure-cli"
az account show >/dev/null 2>&1 || die "not signed in. Run: az login"

GROQ="$(read_env "$BACKEND/.env" GROQ_API_KEY)"
TAVILY="$(read_env "$BACKEND/.env" TAVILY_API_KEY)"
DB_URL="$(read_env "$BACKEND/.env.gcp" DATABASE_URL)"
APP_DB_URL="$(read_env "$BACKEND/.env.gcp" APP_DATABASE_URL)"
SUPABASE="$(read_env "$BACKEND/../frontend/.env.production" VITE_SUPABASE_URL)"

# Over the pooler, not https://<project>.supabase.co: some ISPs block that name,
# which says nothing about whether Azure can reach the project.
PYTHON="$BACKEND/venv/bin/python"
if [ -x "$PYTHON" ]; then
  DB_CHECK="$APP_DB_URL" "$PYTHON" -c '
import os, psycopg2
psycopg2.connect(os.environ["DB_CHECK"], connect_timeout=20).close()' 2>/dev/null \
    || die "cannot connect to the Supabase database. Restore the project first."
fi

echo "Preparing Azure ($REGION)..."
az extension add --name containerapp --upgrade --yes --only-show-errors
az provider register --namespace Microsoft.App --wait
az group create --name "$GROUP" --location "$REGION" --output none
if ! az containerapp env show -n "$ENVIRONMENT" -g "$GROUP" --output none 2>/dev/null; then
  # No Log Analytics workspace: it is billed separately from the free grant.
  az containerapp env create -n "$ENVIRONMENT" -g "$GROUP" --location "$REGION" \
    --logs-destination none --output none
fi
DOMAIN="$(az containerapp env show -n "$ENVIRONMENT" -g "$GROUP" \
  --query properties.defaultDomain --output tsv)"
WEB_URL="https://cognita-web.$DOMAIN"

# Internal ingress: only the web app can reach the API, which trusts
# X-Forwarded-For. One replica at most, because the rate-limit counters and the
# embedded worker are per process. 2 GB because embedding a document peaks near 1 GB.
echo "Deploying the API..."
az containerapp create -n cognita-api -g "$GROUP" --environment "$ENVIRONMENT" \
  --image "$REGISTRY/cognita-api:$TAG" \
  --ingress internal --target-port 8000 \
  --cpu 1 --memory 2Gi --min-replicas 0 --max-replicas 1 \
  --secrets "groq-api-key=$GROQ" "tavily-api-key=$TAVILY" \
    "database-url=$DB_URL" "app-database-url=$APP_DB_URL" \
  --env-vars ENV=production EMBEDDED_WORKER=true LANGCHAIN_TRACING_V2=false \
    "SUPABASE_URL=$SUPABASE" "CORS_ORIGINS_RAW=$WEB_URL" \
    GROQ_MODEL_FAST=openai/gpt-oss-20b GROQ_MODEL_SMART=openai/gpt-oss-120b \
    GROQ_API_KEY=secretref:groq-api-key TAVILY_API_KEY=secretref:tavily-api-key \
    DATABASE_URL=secretref:database-url APP_DATABASE_URL=secretref:app-database-url \
  --output none

echo "Deploying the website..."
az containerapp create -n cognita-web -g "$GROUP" --environment "$ENVIRONMENT" \
  --image "$REGISTRY/cognita-web:$TAG" \
  --ingress external --target-port 80 \
  --cpu 0.25 --memory 0.5Gi --min-replicas 0 --max-replicas 1 \
  --env-vars "BACKEND_URL=https://cognita-api.internal.$DOMAIN" \
  --output none

echo "Checking $WEB_URL ..."
curl -sf -m 90 --retry 3 --retry-all-errors -o /dev/null "$WEB_URL/" \
  || die "the website did not answer. Logs: az containerapp logs show -n cognita-web -g $GROUP"
echo "Website is up: $WEB_URL"
