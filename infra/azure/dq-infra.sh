#!/usr/bin/env bash
# ============================================================================
#  DQ App — Azure infrastructure installer
#
#  Usage:
#    ./dq-infra.sh deploy   [clients/<client>-<env>.env]   ask questions (first time), preview, deploy
#                           first the "shared" install (registry, migration queues, AI Foundry),
#                           then one install per environment (dev, qa, prod...)
#    ./dq-infra.sh what-if  [clients/<client>-<env>.env]   preview changes only
#    ./dq-infra.sh outputs   clients/<client>-<env>.env    show URLs / names of an install
#    ./dq-infra.sh migrate   clients/<client>-<env>.env    run the database migration job
#    ./dq-infra.sh destroy   clients/<client>-<env>.env    remove the whole install
#    ./dq-infra.sh recover   <resource-group>              rebuild lost answer files from Azure
#
#  Run in Azure Cloud Shell (Bash) or anywhere with Azure CLI 2.60+ and python3.
#  Answers are saved to clients/<client>-<env>.env (no secrets) so re-runs and
#  destroy use the same values.
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$SCRIPT_DIR/main.bicep"
STATE_DIR="${DQ_STATE_DIR:-$SCRIPT_DIR/clients}"
export PYTHONIOENCODING=utf-8
PROVIDERS=(Microsoft.App Microsoft.ContainerRegistry Microsoft.KeyVault
           Microsoft.DBforPostgreSQL Microsoft.Network Microsoft.ManagedIdentity
           Microsoft.OperationalInsights Microsoft.Storage Microsoft.CognitiveServices)

# ── Helpers ──────────────────────────────────────────────────────────────────
info() { echo "  $*"; }
ok()   { echo "  ✅ $*"; }
warn() { echo "  ⚠️  $*"; }
die()  { echo ""; echo "  ❌ $*" >&2; exit 1; }
step() { echo ""; echo "── $* ──"; }

# ask VAR "Question" [default]
ask() {
  local var="$1" q="$2" def="${3:-}" ans
  if [[ -n "$def" ]]; then read -r -p "  $q [$def]: " ans; ans="${ans:-$def}"
  else read -r -p "  $q: " ans; fi
  printf -v "$var" '%s' "$ans"
}

# ask_secret VAR "Question"   (input hidden; "@/path/file" reads a file)
ask_secret() {
  local var="$1" q="$2" ans
  read -r -s -p "  $q (Enter = not used, @file = read from file): " ans; echo
  if [[ "$ans" == @* ]]; then
    [[ -f "${ans:1}" ]] || die "File not found: ${ans:1}"
    ans="$(cat "${ans:1}")"
  fi
  printf -v "$var" '%s' "${ans:-not-set}"
}

# Words people type to mean "nothing here" for an optional answer.
is_skip_word() {
  local v; v=$(echo "$1" | tr '[:upper:]' '[:lower:]' | xargs)
  [[ -z "$v" || "$v" =~ ^(none|no|n|skip|n/a|na|-|null|empty|new|create|create\ one|create\ new)$ ]]
}

# ask_optional VAR "Question" KIND   (Enter = skip; KIND = ids | id | guid)
#   ids  : comma-separated Azure resource IDs (/subscriptions/...)
#   id   : one Azure resource ID
#   guid : an object/client ID like 11111111-2222-3333-4444-555555555555
ask_optional() {
  local var="$1" q="$2" kind="$3" ans x ok_all parts
  while :; do
    read -r -p "  $q (press Enter to skip): " ans
    if is_skip_word "$ans"; then printf -v "$var" '%s' ""; return; fi
    ans=$(echo "$ans" | tr -d ' ')
    ok_all=1
    case "$kind" in
      ids)  IFS=',' read -ra parts <<< "$ans"
            for x in "${parts[@]}"; do [[ -z "$x" || "$x" == /subscriptions/* ]] || ok_all=0; done ;;
      id)   [[ "$ans" == /subscriptions/* ]] || ok_all=0 ;;
      guid) [[ "$ans" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]] || ok_all=0 ;;
    esac
    if [[ $ok_all -eq 1 ]]; then printf -v "$var" '%s' "$ans"; return; fi
    case "$kind" in
      ids|id) warn "Expected a resource ID starting with /subscriptions/ (or press Enter to skip)." ;;
      guid)   warn "Expected an ID like 11111111-2222-3333-4444-555555555555 (or press Enter to skip)." ;;
    esac
  done
}

confirm() {
  local ans; read -r -p "  $1 (yes/no): " ans
  [[ "$ans" == "yes" ]]
}

py() { python3 - "$@"; }

require_tools() {
  command -v az >/dev/null      || die "Azure CLI (az) not found. Use Azure Cloud Shell or install it."
  command -v python3 >/dev/null || die "python3 not found."
  az bicep version >/dev/null 2>&1 || az bicep install >/dev/null
  az account show >/dev/null 2>&1 || die "Not signed in. Run: az login"
}

save_config() {
  mkdir -p "$STATE_DIR"
  {
    echo "# DQ infra answers for '$CLIENT_NAME-$ENVIRONMENT' — no secrets in this file"
    for v in CLIENT_NAME ENVIRONMENT SUBSCRIPTION_ID LOCATION RESOURCE_GROUP \
             VNET_MODE VNET_ADDRESS_PREFIX \
             EXISTING_VNET_SUBSCRIPTION_ID EXISTING_VNET_RG EXISTING_VNET_NAME \
             APPS_SUBNET_PREFIX PE_SUBNET_PREFIX \
             CREATE_PRIVATE_DNS_ZONES EXTRA_DNS_LINK_VNET_IDS EXISTING_LOG_ANALYTICS_ID \
             PG_ENTRA_ADMIN_TYPE PG_ENTRA_ADMIN_NAME PG_ENTRA_ADMIN_OBJECT_ID \
             APP_REGISTRATION_CLIENT_ID PIPELINE_PRINCIPAL_ID USER_SYNC_CRON \
             PG_SKU_NAME PG_STORAGE_GB \
             SHARED_SUBSCRIPTION_ID SHARED_RESOURCE_GROUP SHARED_ACR_ID \
             MIGRATION_ROLE MIGRATION_STORAGE_ACCOUNT_ID \
             ENVIRONMENTS NEXT_ENVIRONMENT APP_ENVIRONMENT \
             APP_IDENTITY_DEPLOYS FOUNDRY_ACCOUNT_ID FOUNDRY_DEPLOYMENT_NAME \
             DEPLOY_FOUNDRY AI_LOCATION LLM_PROVIDER DATABRICKS_MODEL DATABRICKS_OAUTH_SCOPES \
             APP_SETTINGS_FILE APP_SECRETS_WRITTEN; do
      printf '%s=%q\n' "$v" "${!v:-}"
    done
  } > "$CONFIG"
  ok "Answers saved: $CONFIG"
}

load_config() {
  [[ -f "$CONFIG" ]] || die "Config not found: $CONFIG"
  # shellcheck disable=SC1090
  source "$CONFIG"
  [[ -n "${ENVIRONMENT:-}" ]] || die "ENVIRONMENT missing in $CONFIG (add e.g. ENVIRONMENT=dev)"
  # Older answer files may hold "none", "skip", "create one"... for optional answers.
  local v
  for v in EXTRA_DNS_LINK_VNET_IDS EXISTING_LOG_ANALYTICS_ID PIPELINE_PRINCIPAL_ID; do
    is_skip_word "${!v:-}" && printf -v "$v" '%s' ""
  done
  # Answer files from before the shared install: asked again on the next deploy.
  SHARED_ACR_ID="${SHARED_ACR_ID:-}"
  MIGRATION_ROLE="${MIGRATION_ROLE:-none}"
  MIGRATION_STORAGE_ACCOUNT_ID="${MIGRATION_STORAGE_ACCOUNT_ID:-}"
  ENVIRONMENTS="${ENVIRONMENTS:-}"
  NEXT_ENVIRONMENT="${NEXT_ENVIRONMENT:-}"
  APP_ENVIRONMENT="${APP_ENVIRONMENT:-}"
  # A shared install from before the environment list keeps dev -> qa -> prod.
  if [[ "$ENVIRONMENT" == "shared" && -z "$ENVIRONMENTS" ]]; then ENVIRONMENTS="$DEFAULT_ENVIRONMENTS"; fi
  APP_IDENTITY_DEPLOYS="${APP_IDENTITY_DEPLOYS:-yes}"
  # A mistyped schedule fails the whole deployment (InvalidCronExpression).
  if [[ "$ENVIRONMENT" != "shared" ]] && ! is_cron "${USER_SYNC_CRON:-}"; then
    warn "USER_SYNC_CRON '${USER_SYNC_CRON:-}' in $CONFIG is not a cron schedule: using 0 2 * * * (daily at 02:00 UTC)."
    USER_SYNC_CRON="0 2 * * *"
  fi
  # Answer files from before the size question get the default size.
  PG_SKU_NAME="${PG_SKU_NAME:-$DEFAULT_PG_SKU}"
  PG_STORAGE_GB="${PG_STORAGE_GB:-$DEFAULT_PG_STORAGE_GB}"
  FOUNDRY_ACCOUNT_ID="${FOUNDRY_ACCOUNT_ID:-}"
  FOUNDRY_DEPLOYMENT_NAME="${FOUNDRY_DEPLOYMENT_NAME:-claude-sonnet-4-6}"
  DEPLOY_FOUNDRY="${DEPLOY_FOUNDRY:-yes}"
  AI_LOCATION="${AI_LOCATION:-eastus2}"
  # Answer files from before the LLM provider question: shared follows whether it
  # created Foundry; environments keep AI Foundry (azure), as before.
  if [[ -z "${LLM_PROVIDER:-}" ]]; then
    if [[ "$ENVIRONMENT" == "shared" && "$DEPLOY_FOUNDRY" == "no" ]]; then LLM_PROVIDER="databricks"; else LLM_PROVIDER="azure"; fi
  fi
  DATABRICKS_MODEL="${DATABRICKS_MODEL:-$DEFAULT_DATABRICKS_MODEL}"
  DATABRICKS_OAUTH_SCOPES="${DATABRICKS_OAUTH_SCOPES:-$(default_oauth_scopes "$LLM_PROVIDER")}"
  if [[ "$ENVIRONMENT" == "shared" ]]; then TEMPLATE="$SCRIPT_DIR/shared.bicep"; else TEMPLATE="$SCRIPT_DIR/main.bicep"; fi
  INSTALL="$CLIENT_NAME-$ENVIRONMENT"
  APP_NAME="dqapp-$ENVIRONMENT"
  MIGRATION_JOB="db-migration-$ENVIRONMENT"
  OUTPUTS_FILE="$STATE_DIR/$INSTALL.outputs.json"
}

# ── Validation ───────────────────────────────────────────────────────────────
validate_new_range() {
  py "$1" <<'PY' || die "Invalid VNet range '$1': must be a valid IPv4 network, /25 or larger (e.g. 10.50.0.0/25)."
import ipaddress, sys
n = ipaddress.ip_network(sys.argv[1], strict=True)
sys.exit(0 if n.version == 4 and n.prefixlen <= 25 else 1)
PY
}

# Checks both subnet ranges fit inside the client VNet and don't overlap its subnets.
validate_existing_ranges() {
  local vnet_json
  vnet_json=$(az network vnet show --subscription "$EXISTING_VNET_SUBSCRIPTION_ID" \
    -g "$EXISTING_VNET_RG" -n "$EXISTING_VNET_NAME" \
    --query "{space:addressSpace.addressPrefixes, location:location, subnets:subnets[].{name:name, prefix:addressPrefix, prefixes:addressPrefixes}}" \
    -o json) || die "Cannot read VNet $EXISTING_VNET_RG/$EXISTING_VNET_NAME (check name and your access)."
  VNET_LOCATION=$(echo "$vnet_json" | python3 -c "import json,sys;print(json.load(sys.stdin)['location'])")
  VNET_JSON="$vnet_json" py "$APPS_SUBNET_PREFIX" "$PE_SUBNET_PREFIX" "snet-dq-$CLIENT_NAME-$ENVIRONMENT-apps" "snet-dq-$CLIENT_NAME-$ENVIRONMENT-pe" <<'PY'
import ipaddress, json, os, sys
apps_s, pe_s, apps_name, pe_name = sys.argv[1:5]
v = json.loads(os.environ["VNET_JSON"])
errors = []
try:
    apps = ipaddress.ip_network(apps_s, strict=True)
    pe = ipaddress.ip_network(pe_s, strict=True)
except ValueError as e:
    sys.exit(f"  ❌ {e}")
if apps.prefixlen > 27: errors.append(f"Container Apps subnet {apps} must be /27 or larger (/26 recommended)")
if pe.prefixlen > 28:   errors.append(f"Private endpoint subnet {pe} must be /28 or larger")
if apps.overlaps(pe):   errors.append(f"{apps} and {pe} overlap each other")
space = [ipaddress.ip_network(s) for s in v["space"]]
for n in (apps, pe):
    if not any(n.subnet_of(s) for s in space if s.version == n.version):
        errors.append(f"{n} is outside the VNet address space {v['space']}")
for s in v.get("subnets") or []:
    if s["name"] in (apps_name, pe_name):
        continue  # our own subnets from an earlier run
    for p in ([s["prefix"]] if s.get("prefix") else []) + (s.get("prefixes") or []):
        existing = ipaddress.ip_network(p)
        for n in (apps, pe):
            if n.overlaps(existing):
                errors.append(f"{n} overlaps existing subnet {s['name']} ({existing})")
if errors:
    print("\n".join("  ❌ " + e for e in errors)); sys.exit(1)
print("  ✅ Subnet ranges fit in the VNet and do not overlap")
PY
}

# ── Questions (first run) ────────────────────────────────────────────────────
# ── Environment list ─────────────────────────────────────────────────────────
# The shared install holds the client's environments in promotion order, e.g.
# dev,test,prod. Each environment install takes its migration role and the app's
# stage (its ENVIRONMENT setting) from its position in that list:
#   first  = send   : rules are made here      (app stage dev)
#   middle = relay  : receives, sends onwards  (app stage qa)
#   last   = listen : receives                 (app stage prod)
DEFAULT_ENVIRONMENTS="dev,qa,prod"
DEFAULT_DATABRICKS_MODEL="system.ai.claude-sonnet-5-6"
# Scopes for Databricks service principal tokens: sql (queries and listing SQL
# warehouses; sql:restricted-query cannot list warehouses), plus ai-gateway to
# call the Databricks LLM (ai-gateway:read cannot call the model). Space-separated.
DEFAULT_DATABRICKS_OAUTH_SCOPES="sql"
DEFAULT_DATABRICKS_OAUTH_SCOPES_LLM="ai-gateway sql"
# Earlier defaults: a saved answer equal to one of these moves to the new default.
OLD_DATABRICKS_OAUTH_SCOPES=("sql:restricted-query" "ai-gateway sql:restricted-query")
# default_oauth_scopes LLM_PROVIDER
default_oauth_scopes() {
  if [[ "$1" == "databricks" ]]; then echo "$DEFAULT_DATABRICKS_OAUTH_SCOPES_LLM"; else echo "$DEFAULT_DATABRICKS_OAUTH_SCOPES"; fi
}

# is_cron "0 2 * * *"   (five fields: minute hour day month weekday)
is_cron() {
  [[ "$1" =~ ^[0-9*/,-]+([[:space:]]+[0-9A-Za-z*/,-]+){4}$ ]]
}

# check_environment_list "dev,test,prod"   (warns and returns 1 if it is not usable)
# PostgreSQL size. One default for every environment: General Purpose, 2 vCores,
# 8 GiB, offered in most regions (Burstable B1ms is often restricted and small).
DEFAULT_PG_SKU="Standard_D2ds_v5"
DEFAULT_PG_STORAGE_GB=64

# pg_tier Standard_D2ds_v5 -> GeneralPurpose (B = Burstable, E = Memory Optimized)
pg_tier() {
  case "${1#Standard_}" in
    B*) echo Burstable ;;
    E*) echo MemoryOptimized ;;
    *)  echo GeneralPurpose ;;
  esac
}

# Before deploying: an existing server keeps at least its current storage
# (storage never shrinks, and auto-grow may have grown it); a new server needs
# the region open to PostgreSQL and the size offered there.
check_postgres() {
  local current
  current=$(az postgres flexible-server list -g "$RESOURCE_GROUP" \
    --query "[0].[sku.name, to_string(storage.storageSizeGb)]" -o tsv 2>/dev/null || true)
  if [[ -n "$current" ]]; then
    local cur_sku cur_gb; read -r cur_sku cur_gb <<<"$current"
    if [[ "$cur_gb" =~ ^[0-9]+$ ]] && (( cur_gb > PG_STORAGE_GB )); then
      info "PostgreSQL storage is already ${cur_gb} GB (it cannot shrink): keeping ${cur_gb} GB."
      PG_STORAGE_GB="$cur_gb"; save_config
    fi
    [[ "$cur_sku" != "$PG_SKU_NAME" ]] && warn "PostgreSQL will be resized from $cur_sku to $PG_SKU_NAME (a restart of about a minute)."
    return 0
  fi
  local caps; caps=$(mktemp)
  if ! az postgres flexible-server list-skus --location "$LOCATION" -o json > "$caps" 2>/dev/null; then
    rm -f "$caps"; warn "Could not read the PostgreSQL sizes offered in $LOCATION; deploying anyway."; return 0
  fi
  py "$caps" "$PG_SKU_NAME" "$LOCATION" <<'PY' || { rm -f "$caps"; exit 1; }
import json, sys
path, sku, loc = sys.argv[1:4]
caps = json.load(open(path, encoding="utf-8"))
if any(c.get("restricted") == "Enabled" for c in caps):
    sys.exit(f"  This subscription cannot create PostgreSQL servers in {loc} (region restricted).\n"
             "     Ask Microsoft support for access to the region, or install in another region.")
offered = sorted({s["name"] for c in caps for e in c.get("supportedServerEditions") or []
                  for s in e.get("supportedServerSkus") or []})
if sku not in offered:
    sys.exit(f"  PostgreSQL size {sku} is not offered in {loc}.\n"
             f"     Set PG_SKU_NAME in the answer file to one that is, e.g.: "
             + ", ".join(s for s in ["Standard_D2ds_v5", "Standard_D2ds_v6", "Standard_D2ads_v5", "Standard_B2ms", "Standard_B2s"]
                        if s in offered))
PY
  rm -f "$caps"
  ok "PostgreSQL $PG_SKU_NAME is offered in $LOCATION"
}

check_environment_list() {
  local e seen="," envs=()
  IFS=',' read -ra envs <<< "$1"
  [[ ${#envs[@]} -ge 1 ]] || { warn "Give at least one environment."; return 1; }
  for e in "${envs[@]}"; do
    [[ "$e" =~ ^[a-z][a-z0-9]{1,9}$ ]] || { warn "'$e': use 2-10 lowercase letters/digits, starting with a letter."; return 1; }
    [[ "$e" != "shared" ]] || { warn "'shared' is the shared install, not an environment."; return 1; }
    (( ${#CLIENT_NAME} + ${#e} <= 14 )) || {
      warn "'$e' is too long for client '$CLIENT_NAME': client + environment name may have at most 14 characters (Key Vault names are limited to 24)."
      return 1; }
    [[ "$seen" != *",$e,"* ]] || { warn "'$e' is listed twice."; return 1; }
    seen+="$e,"
  done
}

print_environment_list() {
  local e envs=() queues=()
  IFS=',' read -ra envs <<< "$1"
  info "Promotion order : ${1//,/ -> }   ($(( ${#envs[@]} - 1 )) higher environment(s))"
  for e in "${envs[@]:1}"; do queues+=("dq-migration-$e"); done
  if [[ ${#queues[@]} -gt 0 ]]; then info "Queues          : $(IFS=,; echo "${queues[*]}" | sed 's/,/, /g')"; fi
}

# Sets MIGRATION_ROLE, NEXT_ENVIRONMENT and APP_ENVIRONMENT from the position of
# ENVIRONMENT in ENVIRONMENTS. Returns 1 if ENVIRONMENT is not in the list.
derive_migration() {
  local i n pos=-1 envs=()
  IFS=',' read -ra envs <<< "$ENVIRONMENTS"
  n=${#envs[@]}
  for i in "${!envs[@]}"; do
    if [[ "${envs[$i]}" == "$ENVIRONMENT" ]]; then pos=$i; fi
  done
  [[ $pos -ge 0 ]] || return 1
  NEXT_ENVIRONMENT=""
  if   [[ $n -eq 1 ]];            then MIGRATION_ROLE="none";   APP_ENVIRONMENT="dev"
  elif [[ $pos -eq 0 ]];          then MIGRATION_ROLE="send";   APP_ENVIRONMENT="dev"
  elif [[ $pos -eq $((n - 1)) ]]; then MIGRATION_ROLE="listen"; APP_ENVIRONMENT="prod"
  else                                 MIGRATION_ROLE="relay";  APP_ENVIRONMENT="qa"; fi
  if [[ $pos -lt $((n - 1)) ]]; then NEXT_ENVIRONMENT="${envs[$((pos + 1))]}"; fi
  return 0
}

print_migration() {
  case "$MIGRATION_ROLE" in
    send)   info "Migration role  : send   (rules are made here and sent to dq-migration-$NEXT_ENVIRONMENT)" ;;
    relay)  info "Migration role  : relay  (receives on dq-migration-$ENVIRONMENT, sends to dq-migration-$NEXT_ENVIRONMENT)" ;;
    listen) info "Migration role  : listen (receives on dq-migration-$ENVIRONMENT)" ;;
    *)      info "Migration role  : none   (the only environment)" ;;
  esac
  info "App stage       : $APP_ENVIRONMENT (the app's ENVIRONMENT setting)"
}

# The shared install's environment list: a tag on its storage account.
read_shared_environments() {
  local tag
  tag=$(az storage account show --ids "$MIGRATION_STORAGE_ACCOUNT_ID" --query 'tags."dq-environments"' -o tsv 2>/dev/null || true)
  if [[ -z "$tag" ]]; then
    info "The shared install has no environment list yet (installed before it existed): using $DEFAULT_ENVIRONMENTS."
    info "Re-run the shared install to save its list."
  fi
  ENVIRONMENTS="${tag:-$DEFAULT_ENVIRONMENTS}"
}

# Role, next environment and app stage of this install; stops if its name is not
# in the shared install's list.
resolve_migration() {
  read_shared_environments
  derive_migration || die "Environment '$ENVIRONMENT' is not in the shared install's list (${ENVIRONMENTS//,/, }). Add it there first (re-run the shared install), or use one of those names."
}

questionnaire() {
  step "Client"
  while :; do
    ask CLIENT_NAME "Client short name (lowercase letters/digits, 2-10 chars)"
    [[ "$CLIENT_NAME" =~ ^[a-z0-9]{2,10}$ ]] && break
    warn "Use 2-10 lowercase letters or digits only."
  done
  # The environment names come from the shared install's list. Its answer file is
  # usually on this machine; if not, the list is read from Azure further on.
  local known_envs="" shared_answers="$STATE_DIR/$CLIENT_NAME-shared.env"
  if [[ -f "$shared_answers" ]]; then
    # Load it as the installer does: answers are saved with printf %q, which
    # escapes the commas (dev\,qa\,prod), so a raw grep would keep the backslashes.
    known_envs=$(source "$shared_answers" >/dev/null 2>&1; printf '%s' "${ENVIRONMENTS:-}") || known_envs=""
    known_envs="${known_envs:-$DEFAULT_ENVIRONMENTS}"
  fi
  info "shared = the registry, migration queues and AI Foundry every environment uses (install it first)"
  while :; do
    if [[ -n "$known_envs" ]]; then
      ask ENVIRONMENT "Environment (shared/${known_envs//,//})" "${known_envs%%,*}"
      [[ "$ENVIRONMENT" == "shared" || ",$known_envs," == *",$ENVIRONMENT,"* ]] && break
      warn "Use shared or one of this client's environments: ${known_envs//,/, }."
    else
      ask ENVIRONMENT "Environment (shared, or one of the environments given in the shared install)" "shared"
      [[ "$ENVIRONMENT" == "shared" || "$ENVIRONMENT" =~ ^[a-z][a-z0-9]{1,9}$ ]] && break
      warn "Use shared or an environment name (lowercase letters/digits)."
    fi
  done
  CONFIG="$STATE_DIR/$CLIENT_NAME-$ENVIRONMENT.env"
  [[ -f "$CONFIG" ]] && die "$CONFIG already exists. Re-run with: $0 deploy $CONFIG"

  step "Subscription"
  info "Signed in as: $(az account show --query user.name -o tsv)"
  ask SUBSCRIPTION_ID "Subscription ID" "$(az account show --query id -o tsv)"
  az account set --subscription "$SUBSCRIPTION_ID"
  ok "Using: $(az account show --query name -o tsv)"
  ask RESOURCE_GROUP "Resource group to create for DQ" "rg-dq-$CLIENT_NAME-$ENVIRONMENT"

  if [[ "$ENVIRONMENT" == "shared" ]]; then
    ask LOCATION "Azure region" "eastus2"
    ask_llm_provider "${LLM_PROVIDER:-azure}"
    if [[ "$LLM_PROVIDER" == "azure" ]]; then
      DEPLOY_FOUNDRY="yes"
      info "An AI Foundry account is created. You deploy the Claude model in it by hand."
      ask AI_LOCATION "AI Foundry region (one that offers the Claude models)" "eastus2"
    else
      DEPLOY_FOUNDRY="no"
      info "No AI Foundry account: the app uses the Databricks Unity Gateway."
    fi

    step "Environments"
    info "List this client's environments in promotion order, comma-separated."
    info "Rules are made in the first one and move one step at a time to the last,"
    info "e.g. dev,prod  or  dev,qa,prod  or  dev,test,uat,prod."
    while :; do
      ask ENVIRONMENTS "Environments" "$DEFAULT_ENVIRONMENTS"
      ENVIRONMENTS=$(echo "$ENVIRONMENTS" | tr -d ' ' | tr '[:upper:]' '[:lower:]')
      check_environment_list "$ENVIRONMENTS" || continue
      print_environment_list "$ENVIRONMENTS"
      confirm "Correct?" && break
    done
    save_config
    return
  fi

  ask_shared

  step "Network"
  info "new      = create a VNet for DQ (your network team peers it to your hub)"
  info "existing = add two subnets to one of your VNets"
  while :; do ask VNET_MODE "VNet mode (new/existing)" "new"; [[ "$VNET_MODE" =~ ^(new|existing)$ ]] && break; done

  if [[ "$VNET_MODE" == "new" ]]; then
    while :; do
      ask VNET_ADDRESS_PREFIX "Address range for the new VNet, /25 or larger (e.g. 10.50.0.0/25)"
      validate_new_range "$VNET_ADDRESS_PREFIX" && break
    done
    ask LOCATION "Azure region" "eastus2"
  else
    ask EXISTING_VNET_SUBSCRIPTION_ID "VNet subscription ID" "$SUBSCRIPTION_ID"
    ask EXISTING_VNET_RG "VNet resource group"
    ask EXISTING_VNET_NAME "VNet name"
    while :; do
      ask APPS_SUBNET_PREFIX "Free range for the Container Apps subnet (/27 or larger, /26 recommended)"
      ask PE_SUBNET_PREFIX "Free range for the private endpoint subnet (/28)"
      validate_existing_ranges && break
    done
    LOCATION="$VNET_LOCATION"
    ok "Region taken from the VNet: $LOCATION"
  fi

  step "DNS"
  info "yes = create Azure Private DNS zones and link them to the VNet (simplest)"
  info "no  = your team registers the DNS records in your own DNS"
  ask CREATE_PRIVATE_DNS_ZONES "Create private DNS zones? (yes/no)" "yes"
  [[ "$CREATE_PRIVATE_DNS_ZONES" == "yes" ]] && \
    ask_optional EXTRA_DNS_LINK_VNET_IDS "Extra VNet resource IDs to link the zones to, e.g. your hub/DNS VNet (comma-separated)" ids

  step "Logging"
  info "Skip to create a new Log Analytics workspace for DQ."
  ask_optional EXISTING_LOG_ANALYTICS_ID "Existing Log Analytics workspace resource ID" id

  step "PostgreSQL administrator (Entra ID)"
  while :; do ask PG_ENTRA_ADMIN_TYPE "Admin is a User or a Group?" "User"; [[ "$PG_ENTRA_ADMIN_TYPE" =~ ^(User|Group)$ ]] && break; done
  if [[ "$PG_ENTRA_ADMIN_TYPE" == "User" ]]; then
    ask PG_ENTRA_ADMIN_NAME "Admin user UPN" "$(az ad signed-in-user show --query userPrincipalName -o tsv 2>/dev/null || true)"
    PG_ENTRA_ADMIN_OBJECT_ID=$(az ad user show --id "$PG_ENTRA_ADMIN_NAME" --query id -o tsv) || die "User not found: $PG_ENTRA_ADMIN_NAME"
  else
    ask PG_ENTRA_ADMIN_NAME "Admin group display name"
    PG_ENTRA_ADMIN_OBJECT_ID=$(az ad group show --group "$PG_ENTRA_ADMIN_NAME" --query id -o tsv) || die "Group not found: $PG_ENTRA_ADMIN_NAME"
  fi
  ok "Admin object ID: $PG_ENTRA_ADMIN_OBJECT_ID"
  info "Size: $DEFAULT_PG_SKU is General Purpose, 2 vCores, 8 GiB. It can be changed later in either direction."
  info "Storage grows by itself when nearly full, but can never shrink: start small."
  while :; do
    ask PG_SKU_NAME "PostgreSQL size" "$DEFAULT_PG_SKU"
    [[ "$PG_SKU_NAME" =~ ^Standard_[A-Za-z0-9_]+$ ]] && break
    warn "Use an Azure size name, e.g. $DEFAULT_PG_SKU or Standard_B2ms."
  done
  while :; do
    ask PG_STORAGE_GB "PostgreSQL starting storage in GB (32, 64, 128, 256...)" "$DEFAULT_PG_STORAGE_GB"
    [[ "$PG_STORAGE_GB" =~ ^(32|64|128|256|512|1024|2048|4096)$ ]] && break
    warn "Use one of 32, 64, 128, 256, 512, 1024, 2048 or 4096."
  done

  step "Application"
  ask APP_REGISTRATION_CLIENT_ID "Client ID of the Entra app registration for DQ sign-in"
  # The app identity created by this install also runs the image pipeline: it
  # gets AcrPush on the shared registry, Contributor on the app and migration job
  # and Reader on the resource group. Opt out with APP_IDENTITY_DEPLOYS=no in the
  # answer file (then grant a pipeline identity yourself, POST-INSTALL 5a).
  APP_IDENTITY_DEPLOYS="yes"
  while :; do
    ask USER_SYNC_CRON "User/group sync schedule (UTC cron: minute hour day month weekday)" "0 2 * * *"
    is_cron "$USER_SYNC_CRON" && break
    warn "'$USER_SYNC_CRON' is not a cron schedule. Use five fields, e.g. 0 2 * * * (daily at 02:00 UTC), or press Enter."
  done


  APP_SETTINGS_FILE="$STATE_DIR/$CLIENT_NAME-$ENVIRONMENT.appsettings.json"
  mkdir -p "$STATE_DIR"
  [[ -f "$APP_SETTINGS_FILE" ]] || cp "$SCRIPT_DIR/examples/app-settings.example.json" "$APP_SETTINGS_FILE"
  APP_SECRETS_WRITTEN="no"
  save_config

  echo ""
  info "App settings (non-secret) are in: $APP_SETTINGS_FILE"
  info "Review and edit them now (e.g. 'code $APP_SETTINGS_FILE' in another tab)."
  read -r -p "  Press Enter when done... " _
}

# ── Shared install (registry + migration queues) ─────────────────────────────
# Environment installs use the client's shared resource group: they pull images
# from its registry and move rules through its queues.
ask_shared() {
  step "Shared resources (registry, migration queues, AI Foundry)"
  local shared_cfg="$STATE_DIR/$CLIENT_NAME-shared.env" def_sub def_rg
  def_sub="$SUBSCRIPTION_ID"; def_rg="rg-dq-$CLIENT_NAME-shared"
  if [[ -f "$shared_cfg" ]]; then
    def_sub=$(grep '^SUBSCRIPTION_ID=' "$shared_cfg" | cut -d= -f2-)
    def_rg=$(grep '^RESOURCE_GROUP=' "$shared_cfg" | cut -d= -f2-)
  fi
  while :; do
    ask SHARED_SUBSCRIPTION_ID "Subscription of the shared install" "$def_sub"
    ask SHARED_RESOURCE_GROUP "Resource group of the shared install" "$def_rg"
    find_shared && break
  done

  # Rules move one step at a time along the client's environment list. The role
  # follows from this environment's place in it.
  resolve_migration
  print_environment_list "$ENVIRONMENTS"
  print_migration

  # LLM: the default follows the shared install (Foundry there = azure, none = databricks).
  local def_llm="databricks"; [[ -n "$SHARED_FOUNDRY_ID" ]] && def_llm="azure"
  ask_llm_provider "$def_llm"
  FOUNDRY_ACCOUNT_ID=""
  if [[ "$LLM_PROVIDER" == "databricks" ]]; then
    ask DATABRICKS_MODEL "Databricks Unity Gateway model" "${DATABRICKS_MODEL:-$DEFAULT_DATABRICKS_MODEL}"
    info "Each domain's Databricks identity needs EXECUTE on this model (POST-INSTALL)."
    info "A Databricks service principal also needs the ai-gateway scope and the Workspace access entitlement."
  elif [[ -z "$SHARED_FOUNDRY_ID" ]]; then
    warn "The shared install has no AI Foundry account: this environment will have no LLM."
    warn "Choose databricks, or install shared again with LLM provider azure."
  else
    local use_ai def_ai="no"; [[ "$APP_ENVIRONMENT" == "dev" ]] && def_ai="yes"
    while :; do ask use_ai "Use AI Foundry (${SHARED_FOUNDRY_ID##*/}) in this environment? (yes/no)" "$def_ai"; [[ "$use_ai" =~ ^(yes|no)$ ]] && break; done
    if [[ "$use_ai" == "yes" ]]; then
      FOUNDRY_ACCOUNT_ID="$SHARED_FOUNDRY_ID"
      ask FOUNDRY_DEPLOYMENT_NAME "Name of the Claude model deployment in Foundry" "${FOUNDRY_DEPLOYMENT_NAME:-claude-sonnet-4-6}"
    fi
  fi

  # OAuth scopes the app requests for Databricks service principal tokens.
  # A saved answer is kept unless it is the other provider's default.
  local def_scopes="${DATABRICKS_OAUTH_SCOPES:-}"
  if [[ -z "$def_scopes" || "$def_scopes" == "$DEFAULT_DATABRICKS_OAUTH_SCOPES" || "$def_scopes" == "$DEFAULT_DATABRICKS_OAUTH_SCOPES_LLM" \
        || "$def_scopes" == "${OLD_DATABRICKS_OAUTH_SCOPES[0]}" || "$def_scopes" == "${OLD_DATABRICKS_OAUTH_SCOPES[1]}" ]]; then
    def_scopes=$(default_oauth_scopes "$LLM_PROVIDER")
  fi
  info "Databricks service principals: OAuth scopes, separated by spaces, exactly as assigned in Databricks."
  ask DATABRICKS_OAUTH_SCOPES "Databricks OAuth scopes" "$def_scopes"
  DATABRICKS_OAUTH_SCOPES=$(echo "$DATABRICKS_OAUTH_SCOPES" | tr ',' ' ' | xargs)
}

# ask_llm_provider DEFAULT — sets LLM_PROVIDER to azure or databricks
ask_llm_provider() {
  info "LLM provider = the LLM that writes DQ rules:"
  info "  azure      : AI Foundry in the shared install (Claude model deployed by hand)"
  info "  databricks : Databricks Unity Gateway, signed in as each domain's Databricks identity"
  while :; do
    ask LLM_PROVIDER "LLM provider (azure/databricks)" "$1"
    LLM_PROVIDER=$(echo "$LLM_PROVIDER" | tr -d ' ' | tr '[:upper:]' '[:lower:]')
    [[ "$LLM_PROVIDER" =~ ^(azure|databricks)$ ]] && break
  done
}

# Finds the registry and storage account in the shared resource group.
find_shared() {
  SHARED_ACR_ID=$(az acr list --subscription "$SHARED_SUBSCRIPTION_ID" -g "$SHARED_RESOURCE_GROUP" \
    --query "[?starts_with(name,'crdq')].id | [0]" -o tsv 2>/dev/null || true)
  MIGRATION_STORAGE_ACCOUNT_ID=$(az storage account list --subscription "$SHARED_SUBSCRIPTION_ID" -g "$SHARED_RESOURCE_GROUP" \
    --query "[?starts_with(name,'stdq')].id | [0]" -o tsv 2>/dev/null || true)
  if [[ -z "$SHARED_ACR_ID" || -z "$MIGRATION_STORAGE_ACCOUNT_ID" ]]; then
    warn "No DQ registry/storage account found in $SHARED_RESOURCE_GROUP (or no access)."
    warn "Install it first: $0 deploy   (environment: shared)"
    return 1
  fi
  ok "Registry       : ${SHARED_ACR_ID##*/}"
  ok "Storage account: ${MIGRATION_STORAGE_ACCOUNT_ID##*/}"
  SHARED_FOUNDRY_ID=$(az cognitiveservices account list --subscription "$SHARED_SUBSCRIPTION_ID" -g "$SHARED_RESOURCE_GROUP" \
    --query "[?starts_with(name,'aif-dq')].id | [0]" -o tsv 2>/dev/null || true)
  if [[ -n "$SHARED_FOUNDRY_ID" ]]; then ok "AI Foundry     : ${SHARED_FOUNDRY_ID##*/}"
  else info "AI Foundry     : none in the shared install"; fi
}

# The queues this environment uses must exist in the shared account.
check_migration_queue() {
  local q queues=()
  case "$MIGRATION_ROLE" in
    send)   queues=("dq-migration-$NEXT_ENVIRONMENT") ;;
    relay)  queues=("dq-migration-$ENVIRONMENT" "dq-migration-$NEXT_ENVIRONMENT") ;;
    listen) queues=("dq-migration-$ENVIRONMENT") ;;
    *)      return 0 ;;
  esac
  for q in "${queues[@]}"; do
    az resource show --ids "$MIGRATION_STORAGE_ACCOUNT_ID/queueServices/default/queues/$q" \
      >/dev/null 2>&1 \
      || { warn "Queue $q not found in ${MIGRATION_STORAGE_ACCOUNT_ID##*/}."; return 1; }
    ok "Queue $q found"
  done
}

# ── Deployment pieces ────────────────────────────────────────────────────────
register_providers() {
  step "Resource providers"
  for p in "${PROVIDERS[@]}"; do
    az provider register --namespace "$p" --wait --output none
    ok "$p"
  done
}

collect_secrets() {
  WRITE_APP_SECRETS="false"
  SECRET_AZURE_CLIENT=""; SECRET_SERVICENOW=""; SECRET_CERT=""
  [[ "$1" == "what-if" ]] && return 0
  # First deploy: secrets are required. Later deploys: only when asked to.
  if [[ "$APP_SECRETS_WRITTEN" != "yes" ]] || confirm "Update app secrets in Key Vault?"; then
    step "App secrets (stored only in Key Vault)"
    ask_secret SECRET_AZURE_CLIENT "Entra app client secret"
    ask_secret SECRET_SERVICENOW   "ServiceNow password"
    ask_secret SECRET_CERT         "DQ app certificate"
    WRITE_APP_SECRETS="true"
  fi
}

current_image() {
  az containerapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" \
    --query "properties.template.containers[0].image" -o tsv 2>/dev/null || true
}

# Writes the ARM parameters file (secrets only via environment, file is chmod 600).
write_params() {
  PARAMS_FILE=$(mktemp)
  chmod 600 "$PARAMS_FILE"
  trap 'rm -f "$PARAMS_FILE"' EXIT
  local image; image=$(current_image)
  # The app must run an image from the shared registry.
  if [[ -n "$image" && "$image" != mcr.microsoft.com/k8se/quickstart* ]]; then
    local login; login=$(az resource show --ids "$SHARED_ACR_ID" --query properties.loginServer -o tsv)
    if [[ "$image" != "$login/"* ]]; then
      warn "The app runs $image, which is not in the shared registry $login."
      warn "It is replaced by a placeholder; run the DQ image pipeline afterwards."
      confirm "Continue?" || die "Aborted."
      image=""
    fi
  fi
  PG_PASSWORD=$(py <<'PY'
import secrets, string
a = string.ascii_letters + string.digits
while True:
    p = "".join(secrets.choice(a) for _ in range(32))
    if any(c.islower() for c in p) and any(c.isupper() for c in p) and any(c.isdigit() for c in p):
        print(p); break
PY
)
  APP_IMAGE="$image" PG_PASSWORD="$PG_PASSWORD" WRITE_APP_SECRETS="$WRITE_APP_SECRETS" \
  SECRET_AZURE_CLIENT="$SECRET_AZURE_CLIENT" SECRET_SERVICENOW="$SECRET_SERVICENOW" SECRET_CERT="$SECRET_CERT" \
  APP_IDENTITY_DEPLOYS="$APP_IDENTITY_DEPLOYS" \
  FOUNDRY_ACCOUNT_ID="$FOUNDRY_ACCOUNT_ID" FOUNDRY_DEPLOYMENT_NAME="$FOUNDRY_DEPLOYMENT_NAME" \
  LLM_PROVIDER="$LLM_PROVIDER" DATABRICKS_MODEL="$DATABRICKS_MODEL" DATABRICKS_OAUTH_SCOPES="$DATABRICKS_OAUTH_SCOPES" \
  CLIENT_NAME="$CLIENT_NAME" ENVIRONMENT="$ENVIRONMENT" LOCATION="$LOCATION" VNET_MODE="$VNET_MODE" \
  VNET_ADDRESS_PREFIX="${VNET_ADDRESS_PREFIX:-}" EXISTING_VNET_SUBSCRIPTION_ID="${EXISTING_VNET_SUBSCRIPTION_ID:-}" \
  EXISTING_VNET_RG="${EXISTING_VNET_RG:-}" EXISTING_VNET_NAME="${EXISTING_VNET_NAME:-}" \
  APPS_SUBNET_PREFIX="${APPS_SUBNET_PREFIX:-}" PE_SUBNET_PREFIX="${PE_SUBNET_PREFIX:-}" \
  CREATE_PRIVATE_DNS_ZONES="$CREATE_PRIVATE_DNS_ZONES" EXTRA_DNS_LINK_VNET_IDS="${EXTRA_DNS_LINK_VNET_IDS:-}" \
  EXISTING_LOG_ANALYTICS_ID="${EXISTING_LOG_ANALYTICS_ID:-}" \
  PG_ENTRA_ADMIN_TYPE="$PG_ENTRA_ADMIN_TYPE" PG_ENTRA_ADMIN_NAME="$PG_ENTRA_ADMIN_NAME" \
  PG_ENTRA_ADMIN_OBJECT_ID="$PG_ENTRA_ADMIN_OBJECT_ID" APP_REGISTRATION_CLIENT_ID="$APP_REGISTRATION_CLIENT_ID" \
  PIPELINE_PRINCIPAL_ID="${PIPELINE_PRINCIPAL_ID:-}" USER_SYNC_CRON="$USER_SYNC_CRON" \
  PG_SKU_NAME="$PG_SKU_NAME" PG_SKU_TIER="$(pg_tier "$PG_SKU_NAME")" PG_STORAGE_GB="$PG_STORAGE_GB" \
  SHARED_ACR_ID="$SHARED_ACR_ID" MIGRATION_ROLE="$MIGRATION_ROLE" \
  MIGRATION_STORAGE_ACCOUNT_ID="$MIGRATION_STORAGE_ACCOUNT_ID" \
  NEXT_ENVIRONMENT="$NEXT_ENVIRONMENT" APP_ENVIRONMENT="$APP_ENVIRONMENT" \
  APP_SETTINGS_FILE="$APP_SETTINGS_FILE" \
  py "$PARAMS_FILE" <<'PY'
import json, os, sys
e = os.environ.get
settings = json.load(open(e("APP_SETTINGS_FILE"), encoding="utf-8"))
settings = {k: v for k, v in settings.items() if not k.startswith("_")}
p = {
  "clientName": e("CLIENT_NAME"),
  "environment": e("ENVIRONMENT"),
  "location": e("LOCATION"),
  "tags": {"app": "dq", "client": e("CLIENT_NAME"), "environment": e("ENVIRONMENT"), "managed-by": "dq-infra"},
  "vnetMode": e("VNET_MODE"),
  "vnetAddressPrefix": e("VNET_ADDRESS_PREFIX"),
  "existingVnetResourceGroup": e("EXISTING_VNET_RG"),
  "existingVnetName": e("EXISTING_VNET_NAME"),
  "appsSubnetPrefix": e("APPS_SUBNET_PREFIX"),
  "peSubnetPrefix": e("PE_SUBNET_PREFIX"),
  "createPrivateDnsZones": e("CREATE_PRIVATE_DNS_ZONES") == "yes",
  "extraDnsLinkVnetIds": [x.strip() for x in e("EXTRA_DNS_LINK_VNET_IDS", "").split(",") if x.strip()],
  "existingLogAnalyticsId": e("EXISTING_LOG_ANALYTICS_ID"),
  "pgAdminPassword": e("PG_PASSWORD"),
  "pgEntraAdminObjectId": e("PG_ENTRA_ADMIN_OBJECT_ID"),
  "pgEntraAdminName": e("PG_ENTRA_ADMIN_NAME"),
  "pgEntraAdminType": e("PG_ENTRA_ADMIN_TYPE"),
  "pgSkuName": e("PG_SKU_NAME"),
  "pgSkuTier": e("PG_SKU_TIER"),
  "pgStorageSizeGB": int(e("PG_STORAGE_GB")),
  "appRegistrationClientId": e("APP_REGISTRATION_CLIENT_ID"),
  "appSettings": settings,
  "writeAppSecrets": e("WRITE_APP_SECRETS") == "true",
  "appSecrets": {
    "azureClientSecret": e("SECRET_AZURE_CLIENT") or "not-set",
    "servicenowPassword": e("SECRET_SERVICENOW") or "not-set",
    "dqAppCertificate": e("SECRET_CERT") or "not-set",
  },
  "userSyncCron": e("USER_SYNC_CRON"),
  "pipelinePrincipalId": e("PIPELINE_PRINCIPAL_ID"),
  "appIdentityDeploys": e("APP_IDENTITY_DEPLOYS") == "yes",
  "foundryAccountId": e("FOUNDRY_ACCOUNT_ID"),
  "foundryDeploymentName": e("FOUNDRY_DEPLOYMENT_NAME") or "claude-sonnet-4-6",
  "llmProvider": e("LLM_PROVIDER") or "azure",
  "databricksModel": e("DATABRICKS_MODEL") or "system.ai.claude-sonnet-5-6",
  "databricksOauthScopes": e("DATABRICKS_OAUTH_SCOPES") or ("ai-gateway sql" if e("LLM_PROVIDER") == "databricks" else "sql"),
  "sharedAcrId": e("SHARED_ACR_ID"),
  "migrationRole": e("MIGRATION_ROLE"),
  "migrationStorageAccountId": e("MIGRATION_STORAGE_ACCOUNT_ID") if e("MIGRATION_ROLE") != "none" else "",
  "nextEnvironment": e("NEXT_ENVIRONMENT") or "",
  "appEnvironment": e("APP_ENVIRONMENT") or "",
}
if e("EXISTING_VNET_SUBSCRIPTION_ID"):
    p["existingVnetSubscriptionId"] = e("EXISTING_VNET_SUBSCRIPTION_ID")
if e("APP_IMAGE"):
    p["appImage"] = e("APP_IMAGE")
doc = {"$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
       "contentVersion": "1.0.0.0",
       "parameters": {k: {"value": v} for k, v in p.items()}}
json.dump(doc, open(sys.argv[1], "w", encoding="utf-8"), indent=2)
PY
  [[ -n "$image" ]] && info "Keeping current app image: $image" || true
}

write_params_shared() {
  PARAMS_FILE=$(mktemp)
  trap 'rm -f "$PARAMS_FILE"' EXIT
  CLIENT_NAME="$CLIENT_NAME" LOCATION="$LOCATION" PIPELINE_PRINCIPAL_ID="${PIPELINE_PRINCIPAL_ID:-}" \
  DEPLOY_FOUNDRY="$DEPLOY_FOUNDRY" AI_LOCATION="$AI_LOCATION" ENVIRONMENTS="$ENVIRONMENTS" \
  py "$PARAMS_FILE" <<'PY'
import json, os, sys
e = os.environ.get
p = {
  "clientName": e("CLIENT_NAME"),
  "environment": "shared",
  "location": e("LOCATION"),
  "tags": {"app": "dq", "client": e("CLIENT_NAME"), "environment": "shared", "managed-by": "dq-infra"},
  "pipelinePrincipalId": e("PIPELINE_PRINCIPAL_ID"),
  "deployFoundry": e("DEPLOY_FOUNDRY") != "no",
  "aiLocation": e("AI_LOCATION") or "eastus2",
  "environments": [x for x in e("ENVIRONMENTS", "").split(",") if x],
}
doc = {"$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
       "contentVersion": "1.0.0.0",
       "parameters": {k: {"value": v} for k, v in p.items()}}
json.dump(doc, open(sys.argv[1], "w", encoding="utf-8"), indent=2)
PY
}

ensure_resource_group() {
  if az group show -n "$RESOURCE_GROUP" >/dev/null 2>&1; then
    ok "Resource group exists: $RESOURCE_GROUP"
  else
    az group create -n "$RESOURCE_GROUP" -l "$LOCATION" \
      --tags app=dq client="$CLIENT_NAME" environment="$ENVIRONMENT" managed-by=dq-infra --output none
    ok "Resource group created: $RESOURCE_GROUP"
  fi
}

run_what_if() {
  step "Preview (what-if): what will be created or changed"
  az deployment group what-if -g "$RESOURCE_GROUP" -f "$TEMPLATE" -p "@$PARAMS_FILE"
}

run_deploy() {
  if [[ "$ENVIRONMENT" == "shared" ]]; then step "Deploying (1-3 minutes)"
  else step "Deploying (15-30 minutes on the first run, mostly PostgreSQL)"; fi
  local name="dq-infra-$(date +%Y%m%d%H%M%S)"
  if ! az deployment group create -g "$RESOURCE_GROUP" -n "$name" -f "$TEMPLATE" -p "@$PARAMS_FILE" \
        --query properties.outputs -o json > "$OUTPUTS_FILE.tmp"; then
    warn "Deployment failed. Role assignments can take a few minutes to take effect;"
    warn "retrying once in 90 seconds..."
    sleep 90
    name="${name}-retry"
    az deployment group create -g "$RESOURCE_GROUP" -n "$name" -f "$TEMPLATE" -p "@$PARAMS_FILE" \
      --query properties.outputs -o json > "$OUTPUTS_FILE.tmp" \
      || die "Deployment failed. See: az deployment group show -g $RESOURCE_GROUP -n $name"
  fi
  py "$OUTPUTS_FILE.tmp" "$OUTPUTS_FILE" <<'PY'
import json, sys
raw = json.load(open(sys.argv[1]))
json.dump({k: v["value"] for k, v in raw.items()}, open(sys.argv[2], "w"), indent=2)
PY
  rm -f "$OUTPUTS_FILE.tmp"
  ok "Deployment complete"
}

out() { py "$OUTPUTS_FILE" "$1" <<'PY'
import json, sys
print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))
PY
}

restart_pg_if_needed() {
  local pg; pg=$(out postgresServerName)
  local pending
  pending=$(az postgres flexible-server parameter show -g "$RESOURCE_GROUP" -s "$pg" \
    -n shared_preload_libraries --query isConfigPendingRestart -o tsv 2>/dev/null || echo false)
  if [[ "$pending" == "true" ]]; then
    info "Restarting PostgreSQL to load pg_cron..."
    az postgres flexible-server restart -g "$RESOURCE_GROUP" -n "$pg" --output none
    ok "PostgreSQL restarted"
  fi
}

print_summary() {
  step "Install details"
  py "$OUTPUTS_FILE" <<'PY'
import json, sys
o = json.load(open(sys.argv[1]))
rows = [("App URL", "appUrl"), ("Private IP", "environmentStaticIp"), ("Env domain", "environmentDomain"),
        ("Container App", "containerAppName"), ("Registry", "acrLoginServer"), ("Key Vault", "keyVaultName"),
        ("PostgreSQL", "postgresFqdn"), ("PG role (PG_USER)", "pgRole"),
        ("Identity", "identityName"), ("Identity client ID", "identityClientId"),
        ("Identity object ID", "identityPrincipalId"), ("Runs image pipeline", "appIdentityDeploys"),
        ("Migration role", "migrationRole"), ("Queue storage", "migrationStorageAccountName"),
        ("Storage account", "storageAccountName"), ("Queues", "migrationQueues"),
        ("AI Foundry", "foundryName"), ("Foundry endpoint", "foundryEndpoint"),
        ("Model deployment", "foundryDeploymentName"), ("LLM provider", "llmProvider"),
        ("Databricks model", "databricksModel")]
for label, key in rows:
    if o.get(key):
        print(f"  {label:<19}: {o[key]}")
PY
}

print_next_steps_shared() {
  step "Next steps"
  cat <<EOF
  1. Point the DQ image pipeline at this registry:
       ACR name        : $(out acrName)
       Login server    : $(out acrLoginServer)
  2. Install each environment (${ENVIRONMENTS//,/, }): $0 deploy
     and give resource group $RESOURCE_GROUP when asked for the shared install.
EOF
  if [[ -n "$(out foundryName)" ]]; then
    cat <<EOF
  3. AI Foundry $(out foundryName): deploy the Claude model by hand
     (README, "Deploy the Claude model"). Name the deployment claude-sonnet-4-6
     (or the name you give the DEV install).
EOF
  fi
}

print_next_steps() {
  step "Next steps"
  cat <<EOF
  1. Network access: users must reach $(out environmentStaticIp) on the VNet.
     - new VNet: ask your network team to peer it with your hub VNet.
     - DNS: forward *.$(out environmentDomain) to Azure DNS (or link the
       private DNS zone to your hub/DNS VNet).
  2. Entra app registration $APP_REGISTRATION_CLIENT_ID:
     add redirect URI  $(out appUrl)/callback   (platform: Single-page application)
  3. PostgreSQL role (as the Entra admin; README, "After the install"):
       role $(out pgRole) → identity object ID $(out identityPrincipalId)
EOF
  if [[ "$APP_IDENTITY_DEPLOYS" == "yes" ]]; then
    cat <<EOF
  4. DevOps service connection for the image pipeline (README, "Service connection"):
       Azure Resource Manager → Workload identity federation (manual), managed identity
       $(out identityName) (client ID $(out identityClientId)); add the issuer and
       subject it shows as a federated credential on that identity.
EOF
  else
    cat <<EOF
  4. Image pipeline access (APP_IDENTITY_DEPLOYS=no; POST-INSTALL, "5a. Service connection", part 1):
       give the identity that runs the pipeline (e.g. $(out identityName),
       object ID $(out identityPrincipalId)) AcrPush on $(out acrName), Contributor on
       $(out containerAppName) and $(out migrationJobName), Reader on $RESOURCE_GROUP;
       then create the DevOps service connection to it.
EOF
  fi
  cat <<EOF
  5. Run the DQ image pipeline with:
       ACR name        : $(out acrName)
       Container App   : $(out containerAppName)
       Resource group  : $RESOURCE_GROUP
  6. Create / update the database objects (after each new app image):
       ./dq-infra.sh migrate $CONFIG
EOF
  [[ -n "$(out foundryName)" ]] && \
    echo "  7. AI Foundry $(out foundryName): the model deployment must be named $(out foundryDeploymentName)."
  if [[ "$(out llmProvider)" == "databricks" ]]; then
    cat <<EOF
  7. Databricks LLM ($(out databricksModel)): grant each domain's Databricks identity
     (PAT owner or service principal) EXECUTE on the model, plus USE CATALOG on
     system and USE SCHEMA on system.ai (POST-INSTALL, "Databricks LLM").
EOF
  fi
  return 0
}

# ── Commands ─────────────────────────────────────────────────────────────────
cmd_deploy() {
  local mode="$1"   # deploy | what-if
  require_tools
  if [[ -z "$CONFIG" ]]; then
    questionnaire
  fi
  load_config
  az account set --subscription "$SUBSCRIPTION_ID"
  if [[ "$ENVIRONMENT" == "shared" ]]; then cmd_deploy_shared "$mode"; return; fi
  [[ "$VNET_MODE" == "existing" ]] && { step "Checking subnet ranges"; validate_existing_ranges; }
  if [[ -z "$SHARED_ACR_ID" ]]; then
    warn "This install has no shared registry yet (answer file from an older version)."
    ask_shared; save_config
  fi
  step "Checking shared resources"
  az resource show --ids "$SHARED_ACR_ID" >/dev/null 2>&1 || die "Shared registry not found: $SHARED_ACR_ID"
  ok "Registry: ${SHARED_ACR_ID##*/}"
  if [[ -z "$MIGRATION_STORAGE_ACCOUNT_ID" ]]; then find_shared || die "Shared install not found in $SHARED_RESOURCE_GROUP"; fi
  resolve_migration
  save_config
  check_migration_queue || die "Re-run the shared install so it has a queue for every environment after the first (${ENVIRONMENTS//,/, })."
  step "Checking PostgreSQL"
  check_postgres

  echo ""
  echo "============================================"
  echo "  DQ App infrastructure — $mode"
  echo "============================================"
  info "Client          : $CLIENT_NAME"
  info "Environment     : $ENVIRONMENT"
  info "Subscription    : $(az account show --query name -o tsv) ($SUBSCRIPTION_ID)"
  info "Resource group  : $RESOURCE_GROUP ($LOCATION)"
  if [[ "$VNET_MODE" == "new" ]]; then info "VNet            : new, $VNET_ADDRESS_PREFIX"
  else info "VNet            : existing $EXISTING_VNET_RG/$EXISTING_VNET_NAME (apps $APPS_SUBNET_PREFIX, pe $PE_SUBNET_PREFIX)"; fi
  info "Private DNS     : $CREATE_PRIVATE_DNS_ZONES"
  info "PostgreSQL      : $PG_SKU_NAME ($(pg_tier "$PG_SKU_NAME")), ${PG_STORAGE_GB} GB, storage auto-grow"
  info "Shared install  : ${SHARED_RESOURCE_GROUP:-?} (registry ${SHARED_ACR_ID##*/})"
  print_environment_list "$ENVIRONMENTS"
  print_migration
  if [[ "$LLM_PROVIDER" == "databricks" ]]; then info "LLM             : Databricks Unity Gateway (model $DATABRICKS_MODEL)"
  elif [[ -n "$FOUNDRY_ACCOUNT_ID" ]]; then info "LLM             : AI Foundry ${FOUNDRY_ACCOUNT_ID##*/} (model $FOUNDRY_DEPLOYMENT_NAME)"
  else info "LLM             : none (AI Foundry not used)"; fi
  if [[ "$APP_IDENTITY_DEPLOYS" == "yes" ]]; then info "Pipeline access : app identity (AcrPush, Contributor on the app and job)"
  else info "Pipeline access : not granted (APP_IDENTITY_DEPLOYS=no; POST-INSTALL 5a)"; fi
  confirm "Continue?" || die "Aborted."

  register_providers
  step "Resource group"
  ensure_resource_group
  collect_secrets "$mode"
  write_params
  run_what_if

  [[ "$mode" == "what-if" ]] && { ok "Preview only — nothing was changed."; return; }
  confirm "Apply these changes?" || die "Aborted — nothing was deployed."

  run_deploy
  [[ "$WRITE_APP_SECRETS" == "true" ]] && { APP_SECRETS_WRITTEN="yes"; save_config; }
  restart_pg_if_needed
  print_summary
  print_next_steps
}

cmd_deploy_shared() {
  local mode="$1"
  echo ""
  echo "============================================"
  echo "  DQ App shared resources — $mode"
  echo "============================================"
  info "Client          : $CLIENT_NAME"
  info "Subscription    : $(az account show --query name -o tsv) ($SUBSCRIPTION_ID)"
  info "Resource group  : $RESOURCE_GROUP ($LOCATION)"
  info "Creates         : container registry, storage account with one migration queue per environment after the first"
  print_environment_list "$ENVIRONMENTS"
  if [[ "$DEPLOY_FOUNDRY" != "no" ]]; then info "LLM provider    : azure — AI Foundry account in $AI_LOCATION (model deployed by hand)"
  else info "LLM provider    : databricks — no AI Foundry account"; fi
  confirm "Continue?" || die "Aborted."

  PROVIDERS=(Microsoft.ContainerRegistry Microsoft.Storage Microsoft.CognitiveServices)
  register_providers
  step "Resource group"
  ensure_resource_group
  write_params_shared
  run_what_if
  [[ "$mode" == "what-if" ]] && { ok "Preview only — nothing was changed."; return; }
  confirm "Apply these changes?" || die "Aborted — nothing was deployed."
  run_deploy
  print_summary
  print_next_steps_shared
}

cmd_outputs() {
  load_config
  [[ -f "$OUTPUTS_FILE" ]] || die "No outputs yet — deploy first."
  print_summary
}

cmd_migrate() {
  require_tools
  load_config
  az account set --subscription "$SUBSCRIPTION_ID"
  local job="$MIGRATION_JOB" image exec status i
  [[ "$ENVIRONMENT" != "shared" ]] || die "The shared install has no database. Use an environment's answer file."
  az containerapp job show -g "$RESOURCE_GROUP" -n "$job" >/dev/null 2>&1 \
    || die "Job $job not found in $RESOURCE_GROUP. Re-run: $0 deploy $CONFIG"

  image=$(current_image)
  [[ -n "$image" && "$image" != mcr.microsoft.com/k8se/quickstart* ]] \
    || die "The DQ app image is not deployed yet. Run the DQ image pipeline first."

  step "Database migration"
  info "Image: $image"
  az containerapp job update -g "$RESOURCE_GROUP" -n "$job" --image "$image" --output none
  exec=$(az containerapp job start -g "$RESOURCE_GROUP" -n "$job" --query name -o tsv)
  info "Started execution $exec, waiting for it to finish..."

  for i in $(seq 1 120); do
    status=$(az containerapp job execution show -g "$RESOURCE_GROUP" -n "$job" \
      --job-execution-name "$exec" --query properties.status -o tsv 2>/dev/null || true)
    case "$status" in
      Succeeded) ok "Migration succeeded ($exec)"; return ;;
      Failed|Stopped|Degraded) break ;;
    esac
    sleep 15
  done
  warn "Migration status: ${status:-unknown} ($exec)"
  info "Logs (may take a few minutes to appear):"
  info "  az containerapp job logs show -g $RESOURCE_GROUP -n $job --execution $exec --container db-migration"
  info "  or Portal → $RESOURCE_GROUP → $job → Execution history"
  exit 1
}

# Rebuilds clients/<client>-<env>.env, .appsettings.json and .outputs.json from
# the last successful deployment, e.g. after Cloud Shell lost its files.
cmd_recover() {
  local rg="$1" dep pfile ofile sub
  require_tools
  az group show -n "$rg" >/dev/null 2>&1 || die "Resource group not found in this subscription: $rg"
  dep=$(az deployment group list -g "$rg" \
    --query "sort_by([?starts_with(name,'dq-infra-') && properties.provisioningState=='Succeeded'], &properties.timestamp)[-1].name" -o tsv)
  [[ -n "$dep" ]] || die "No successful dq-infra deployment found in $rg"
  info "Using deployment: $dep"
  mkdir -p "$STATE_DIR"
  pfile=$(mktemp); ofile=$(mktemp)
  az deployment group show -g "$rg" -n "$dep" --query properties.parameters -o json > "$pfile"
  az deployment group show -g "$rg" -n "$dep" --query properties.outputs -o json > "$ofile"
  sub=$(az account show --query id -o tsv)
  CONFIG=$(py "$pfile" "$ofile" "$sub" "$rg" "$STATE_DIR" <<'PY'
import json, shlex, sys
params, outputs, sub, rg, state = sys.argv[1:6]
p = {k: v.get("value") for k, v in json.load(open(params)).items()}
o = {k: v["value"] for k, v in json.load(open(outputs)).items()}
g = lambda k: p.get(k) or ""
c, env_name = p["clientName"], g("environment")
install = f"{c}-{env_name}" if env_name else c
settings = f"{state}/{install}.appsettings.json"
env = {"CLIENT_NAME": c, "ENVIRONMENT": env_name, "SUBSCRIPTION_ID": sub, "LOCATION": g("location"),
  "RESOURCE_GROUP": rg, "VNET_MODE": g("vnetMode"), "VNET_ADDRESS_PREFIX": g("vnetAddressPrefix"),
  "EXISTING_VNET_SUBSCRIPTION_ID": g("existingVnetSubscriptionId"),
  "EXISTING_VNET_RG": g("existingVnetResourceGroup"), "EXISTING_VNET_NAME": g("existingVnetName"),
  "APPS_SUBNET_PREFIX": g("appsSubnetPrefix"), "PE_SUBNET_PREFIX": g("peSubnetPrefix"),
  "CREATE_PRIVATE_DNS_ZONES": "yes" if p.get("createPrivateDnsZones", True) else "no",
  "EXTRA_DNS_LINK_VNET_IDS": ",".join(p.get("extraDnsLinkVnetIds") or []),
  "EXISTING_LOG_ANALYTICS_ID": g("existingLogAnalyticsId"),
  "PG_ENTRA_ADMIN_TYPE": g("pgEntraAdminType"), "PG_ENTRA_ADMIN_NAME": g("pgEntraAdminName"),
  "PG_ENTRA_ADMIN_OBJECT_ID": g("pgEntraAdminObjectId"),
  "APP_REGISTRATION_CLIENT_ID": g("appRegistrationClientId"),
  "PIPELINE_PRINCIPAL_ID": g("pipelinePrincipalId"), "USER_SYNC_CRON": g("userSyncCron"),
  "PG_SKU_NAME": g("pgSkuName") or "Standard_B1ms", "PG_STORAGE_GB": p.get("pgStorageSizeGB") or 32,
  "SHARED_ACR_ID": g("sharedAcrId"),
  "SHARED_SUBSCRIPTION_ID": g("sharedAcrId").split("/")[2] if g("sharedAcrId") else "",
  "SHARED_RESOURCE_GROUP": g("sharedAcrId").split("/")[4] if g("sharedAcrId") else "",
  "MIGRATION_ROLE": g("migrationRole") or "none",
  "MIGRATION_STORAGE_ACCOUNT_ID": g("migrationStorageAccountId"),
  "ENVIRONMENTS": ",".join(p.get("environments") or []),
  "NEXT_ENVIRONMENT": g("nextEnvironment"), "APP_ENVIRONMENT": g("appEnvironment"),
  "APP_IDENTITY_DEPLOYS": "yes" if p.get("appIdentityDeploys") else "no",
  "FOUNDRY_ACCOUNT_ID": g("foundryAccountId"),
  "FOUNDRY_DEPLOYMENT_NAME": g("foundryDeploymentName") or "claude-sonnet-4-6",
  "DEPLOY_FOUNDRY": "no" if p.get("deployFoundry") is False else "yes",
  "LLM_PROVIDER": g("llmProvider") or ("databricks" if p.get("deployFoundry") is False else "azure"),
  "DATABRICKS_MODEL": g("databricksModel") or "system.ai.claude-sonnet-5-6",
  "DATABRICKS_OAUTH_SCOPES": g("databricksOauthScopes") or ("ai-gateway sql" if g("llmProvider") == "databricks" else "sql"),
  "AI_LOCATION": g("aiLocation") or "eastus2",
  "APP_SETTINGS_FILE": settings, "APP_SECRETS_WRITTEN": "yes"}
cfg = f"{state}/{install}.env"
with open(cfg, "w") as f:
    f.write(f"# DQ infra answers for '{install}' - no secrets in this file (recovered from Azure)\n")
    for k, v in env.items():
        f.write(f"{k}={shlex.quote(str(v))}\n")
json.dump(p.get("appSettings") or {}, open(settings, "w"), indent=2)
json.dump(o, open(f"{state}/{install}.outputs.json", "w"), indent=2)
print(cfg)
PY
)
  rm -f "$pfile" "$ofile"
  grep -q "^ENVIRONMENT=''$" "$CONFIG" && warn "This install predates environments: set ENVIRONMENT in $CONFIG before using it."
  ok "Answers recovered: $CONFIG"
  info "App settings and install details were recovered too. Secrets stay in Key Vault."
  info "Next: $0 deploy $CONFIG   (or outputs / migrate / destroy)"
}

cmd_destroy() {
  require_tools
  load_config
  az account set --subscription "$SUBSCRIPTION_ID"
  local kv="" aif=""
  [[ -f "$OUTPUTS_FILE" ]] && { kv=$(out keyVaultName); aif=$(out foundryName); }

  echo ""
  warn "This permanently deletes resource group '$RESOURCE_GROUP' and everything in it"
  if [[ "$ENVIRONMENT" == "shared" ]]; then
    warn "(container registry with all images, migration queues, AI Foundry with its model deployments)."
    warn "Every environment of $CLIENT_NAME pulls its image from here and moves rules"
    warn "through these queues: destroy the environments first."
  else
    warn "(app, database and all data, Key Vault, logs). The shared install is not touched."
  fi
  [[ "$VNET_MODE" == "existing" ]] && warn "It also removes the DQ subnets from $EXISTING_VNET_RG/$EXISTING_VNET_NAME."
  local typed; read -r -p "  Type the resource group name to confirm: " typed
  [[ "$typed" == "$RESOURCE_GROUP" ]] || die "Name did not match — nothing deleted."

  step "Deleting resource group (10-20 minutes)"
  az group delete -n "$RESOURCE_GROUP" --yes
  ok "Resource group deleted"

  if [[ -n "$kv" ]] && az keyvault show-deleted --name "$kv" >/dev/null 2>&1; then
    az keyvault purge --name "$kv" --output none && ok "Key Vault purged: $kv"
  fi
  # A deleted Foundry account keeps its name reserved for 48 hours; purge it so
  # the shared install can be re-created right away.
  if [[ -n "$aif" ]]; then
    az cognitiveservices account purge -l "$AI_LOCATION" -g "$RESOURCE_GROUP" -n "$aif" --output none 2>/dev/null \
      && ok "AI Foundry purged: $aif" \
      || warn "Could not purge AI Foundry $aif: az cognitiveservices account purge -l $AI_LOCATION -g $RESOURCE_GROUP -n $aif"
  fi

  if [[ "$VNET_MODE" == "existing" ]]; then
    step "Removing DQ subnets from the client VNet"
    for s in "snet-dq-$INSTALL-pe" "snet-dq-$INSTALL-apps"; do
      for i in $(seq 1 20); do
        if ! az network vnet subnet show --subscription "$EXISTING_VNET_SUBSCRIPTION_ID" \
             -g "$EXISTING_VNET_RG" --vnet-name "$EXISTING_VNET_NAME" -n "$s" >/dev/null 2>&1; then
          ok "Subnet removed: $s"; break
        fi
        az network vnet subnet delete --subscription "$EXISTING_VNET_SUBSCRIPTION_ID" \
          -g "$EXISTING_VNET_RG" --vnet-name "$EXISTING_VNET_NAME" -n "$s" >/dev/null 2>&1 && { ok "Subnet removed: $s"; break; }
        info "Subnet $s still in use, retrying in 30s ($i/20)..."; sleep 30
      done
    done
  fi
  ok "DQ install removed. Answers kept in $CONFIG"
}

# ── Main ─────────────────────────────────────────────────────────────────────
CMD="${1:-}"; CONFIG="${2:-}"
case "$CMD" in
  deploy)  cmd_deploy deploy ;;
  what-if) cmd_deploy what-if ;;
  outputs) [[ -n "$CONFIG" ]] || die "Usage: $0 outputs clients/<client>-<env>.env"; cmd_outputs ;;
  migrate) [[ -n "$CONFIG" ]] || die "Usage: $0 migrate clients/<client>-<env>.env"; cmd_migrate ;;
  recover) [[ -n "$CONFIG" ]] || die "Usage: $0 recover <resource-group>"; cmd_recover "$CONFIG" ;;
  destroy) [[ -n "$CONFIG" ]] || die "Usage: $0 destroy clients/<client>-<env>.env"; cmd_destroy ;;
  *) sed -n '3,16p' "$0"; exit 1 ;;
esac
