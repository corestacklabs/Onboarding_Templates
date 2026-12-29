#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_SA_NAME="corestack-auth"
SA_NAME="${SA_NAME:-}"
ROLE_NAME="${ROLE_NAME:-}"

. "$SCRIPT_DIR/lib/common.sh"
. "$SCRIPT_DIR/lib/project.sh"
. "$SCRIPT_DIR/lib/billing.sh"
. "$SCRIPT_DIR/lib/hierarchy.sh"
. "$SCRIPT_DIR/lib/preflight.sh"

ACCOUNT_TYPE="${ACCOUNT_TYPE:-}"
INTERACTIVE=false
ASSESSMENT="${ASSESSMENT:-}"
MODULE="${MODULE:-}"
PROJECT_ID="${PROJECT_ID:-}"
ORG_ID="${ORG_ID:-}"
FOLDER_ID="${FOLDER_ID:-}"
BILLING_ACCOUNT="${BILLING_ACCOUNT:-}"
BILLING_PROJECT="${BILLING_PROJECT:-}"
BUCKET_INPUT="${BUCKET_INPUT:-}"
TABLE_ID="${TABLE_ID:-}"
SKIP_QUERIES="${SKIP_QUERIES:-false}"
SKIP_PERMISSION_CHECK="${SKIP_PERMISSION_CHECK:-false}"
HOME_PROJECT="${HOME_PROJECT:-}"
KEY_FILE="${KEY_FILE:-}"
BUCKET_NAME=""

usage() {
  cat <<USAGE
Usage: onboard.sh [options]
Run without options to be prompted. Options skip the matching prompt.
  --account-type  billing|individual|organization|folder|parent-billing
  --assessment    read|write          (write = read + write)
  --module        finops|cloudops|all
  --project-id ID | --org-id ID | --folder-id ID
  --billing-account ID  --billing-project ID  --bucket NAME  --table-id PROJECT.DATASET.TABLE
  --skip-queries        the CoreStack scheduled queries and the bucket already exist: do not create them (needs --bucket, no table id needed)
  --home-project ID     project that owns the CoreStack service account (organization and folder runs)
  --sa-name NAME        service account name (default corestack-auth)
  --role-name NAME      custom role id for the project role (default corestack<Read|Write><Module>)
  --key-file PATH       where to write the service account key
  --skip-permission-check  do not check your own permissions before starting
  --dry-run             print what would change, change nothing
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --account-type) ACCOUNT_TYPE="$2"; shift 2 ;;
    --assessment) ASSESSMENT="$2"; shift 2 ;;
    --module) MODULE="$2"; shift 2 ;;
    --project-id) PROJECT_ID="$2"; shift 2 ;;
    --org-id) ORG_ID="$2"; shift 2 ;;
    --folder-id) FOLDER_ID="$2"; shift 2 ;;
    --billing-account) BILLING_ACCOUNT="$2"; shift 2 ;;
    --billing-project) BILLING_PROJECT="$2"; shift 2 ;;
    --bucket) BUCKET_INPUT="$2"; shift 2 ;;
    --table-id) TABLE_ID="$2"; shift 2 ;;
    --skip-queries) SKIP_QUERIES=true; shift ;;
    --home-project) HOME_PROJECT="$2"; shift 2 ;;
    --sa-name) SA_NAME="$2"; shift 2 ;;
    --role-name) ROLE_NAME="$2"; shift 2 ;;
    --key-file) KEY_FILE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --skip-permission-check) SKIP_PERMISSION_CHECK=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option $1" ;;
  esac
done

normalize_account_type() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    "billing project"|billing) printf 'billing' ;;
    "individual project"|individual) printf 'individual' ;;
    organization|org) printf 'organization' ;;
    folder|folders) printf 'folder' ;;
    "parent billing project"|parent-billing|parent_billing) printf 'parent-billing' ;;
    *) printf '' ;;
  esac
}

collect_inputs() {
  [ -z "$ACCOUNT_TYPE" ] && INTERACTIVE=true
  if [ -z "$ACCOUNT_TYPE" ]; then
    ACCOUNT_TYPE=$(prompt_menu "Account type" 1 "Billing Project" "Individual Project" "Organization" "Folder" "Parent Billing Project")
  fi
  ACCOUNT_TYPE=$(normalize_account_type "$ACCOUNT_TYPE")
  [ -n "$ACCOUNT_TYPE" ] || die "unknown account type"

  if [ -z "$ASSESSMENT" ]; then
    ASSESSMENT=$(prompt_menu "Assessment type" 1 "Read" "Read + Write")
  fi
  case "$(printf '%s' "$ASSESSMENT" | tr '[:upper:]' '[:lower:]')" in
    read) ASSESSMENT="Read" ;;
    write|"read + write") ASSESSMENT="Write" ;;
    *) die "assessment must be read or write" ;;
  esac

  local billing_type=false
  case "$ACCOUNT_TYPE" in billing|parent-billing) billing_type=true ;; esac

  if [ -z "$MODULE" ]; then
    if [ "$billing_type" = "true" ]; then
      MODULE=$(prompt_menu "Module (Billing needs Finops or All)" 1 "Finops" "All")
    else
      MODULE=$(prompt_menu "Module" 1 "Finops" "Cloudops" "All")
    fi
  fi
  MODULE=$(printf '%s' "$MODULE" | tr '[:upper:]' '[:lower:]')
  case "$MODULE" in
    finops|cloudops|all) ;;
    *) die "module must be finops, cloudops or all" ;;
  esac
  if [ "$billing_type" = "true" ] && [ "$MODULE" = "cloudops" ]; then
    die "Billing and Parent Billing projects need module Finops or All"
  fi

  case "$ACCOUNT_TYPE" in
    billing|parent-billing)
      [ -n "$BILLING_ACCOUNT" ] || BILLING_ACCOUNT=$(prompt_value "Billing account id")
      [ -n "$BILLING_PROJECT" ] || BILLING_PROJECT=$(prompt_value "Project in which the BigQuery transfer will be created")
      if [ "$INTERACTIVE" = "true" ] && [ "$SKIP_QUERIES" != "true" ]; then
        case "$(prompt_menu "Scheduled queries and bucket" 1 "Create them" "They already exist, skip creating them")" in
          "They already exist"*) SKIP_QUERIES=true ;;
        esac
      fi
      if [ "$SKIP_QUERIES" = "true" ]; then
        [ -n "$BUCKET_INPUT" ] || BUCKET_INPUT=$(prompt_value "Existing bucket name")
        [ -n "$BUCKET_INPUT" ] || die "an existing bucket name is required when skipping the scheduled queries"
      else
        if [ -z "$BUCKET_INPUT" ] && [ "$INTERACTIVE" = "true" ]; then
          log "Note: if the bucket name is left empty, a bucket named $DEFAULT_BUCKET_NAME is created."
          BUCKET_INPUT=$(prompt_value "Existing bucket name (optional)")
        fi
        [ -n "$TABLE_ID" ] || TABLE_ID=$(prompt_value "Billing export table id (project.dataset.gcp_billing_export_v1_<ID> for Standard, gcp_billing_export_resource_v1_<ID> for Detailed)")
        [ -n "$TABLE_ID" ] || die "billing export table id is required"
      fi
      [ -n "$BILLING_ACCOUNT" ] && [ -n "$BILLING_PROJECT" ] || die "billing account and project are required"
      PROJECT_ID="$BILLING_PROJECT"
      HOME_PROJECT="$BILLING_PROJECT"
      ;;
    individual)
      [ -n "$PROJECT_ID" ] || PROJECT_ID=$(prompt_value "Project id")
      [ -n "$PROJECT_ID" ] || die "project id is required"
      HOME_PROJECT="$PROJECT_ID"
      ;;
    organization)
      [ -n "$ORG_ID" ] || ORG_ID=$(prompt_value "Organization id")
      [ -n "$ORG_ID" ] || die "organization id is required"
      [ -n "$HOME_PROJECT" ] || HOME_PROJECT=$(prompt_value "Home project id (holds the CoreStack service account)")
      [ -n "$HOME_PROJECT" ] || die "home project id is required"
      ;;
    folder)
      [ -n "$FOLDER_ID" ] || FOLDER_ID=$(prompt_value "Folder id")
      [ -n "$FOLDER_ID" ] || die "folder id is required"
      [ -n "$HOME_PROJECT" ] || HOME_PROJECT=$(prompt_value "Home project id (holds the CoreStack service account)")
      [ -n "$HOME_PROJECT" ] || die "home project id is required"
      ;;
  esac

  if [ -z "$SA_NAME" ] && [ "$INTERACTIVE" = "true" ]; then
    SA_NAME=$(prompt_value "Service account name (optional, press Enter for $DEFAULT_SA_NAME)")
  fi
  if [ -z "$ROLE_NAME" ] && [ "$INTERACTIVE" = "true" ]; then
    ROLE_NAME=$(prompt_value "Custom role name (optional, press Enter for the default)")
  fi
  SA_NAME="${SA_NAME:-$DEFAULT_SA_NAME}"
  printf '%s' "$SA_NAME" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' \
    || die "service account name must be 6-30 characters: lowercase letters, digits and hyphens, starting with a letter"
  if [ -n "$ROLE_NAME" ]; then
    printf '%s' "$ROLE_NAME" | grep -Eq '^[a-zA-Z0-9_.]{3,64}$' \
      || die "role name must be 3-64 characters: letters, digits, underscores and dots"
  fi
}

preflight() {
  command -v gcloud >/dev/null 2>&1 || die "gcloud is not installed or not on PATH"
  case "$ACCOUNT_TYPE" in
    billing|parent-billing) command -v bq >/dev/null 2>&1 || die "bq is not installed or not on PATH"
      command -v python3 >/dev/null 2>&1 || die "python3 is required" ;;
  esac
  if [ "$DRY_RUN" != "true" ]; then
    gcloud projects describe "$HOME_PROJECT" >/dev/null 2>&1 || die "cannot read project $HOME_PROJECT (does it exist, and do you have access?)"
  fi
  if [ "$DRY_RUN" != "true" ]; then
    case "$ACCOUNT_TYPE" in
      organization)
        printf '%s' "$ORG_ID" | grep -Eq '^[0-9]+$' || die "organization id must be numeric, got: $ORG_ID"
        gcloud organizations describe "$ORG_ID" >/dev/null 2>&1 \
          || die "cannot read organization $ORG_ID (check the id, and that you can see the organization)"
        ;;
      folder)
        printf '%s' "$FOLDER_ID" | grep -Eq '^[0-9]+$' || die "folder id must be numeric, got: $FOLDER_ID"
        gcloud resource-manager folders describe "$FOLDER_ID" >/dev/null 2>&1 \
          || die "cannot read folder $FOLDER_ID (check the id, and that you can see the folder)"
        ;;
    esac
  fi
  log "Running as: $(gcloud config get-value account 2>/dev/null)"
  if [ "$DRY_RUN" != "true" ] && [ "$SKIP_PERMISSION_CHECK" != "true" ]; then
    command -v curl >/dev/null 2>&1 || die "curl is required"
    command -v python3 >/dev/null 2>&1 || die "python3 is required"
    check_permissions
  fi
}

main() {
  collect_inputs
  preflight

  PERMS_DIR=$(permissions_dir_for "$ASSESSMENT" "$MODULE")
  ROLE_ID="${ROLE_NAME:-$(role_id_for "$ASSESSMENT" "$MODULE")}"
  SA_EMAIL="$SA_NAME@$HOME_PROJECT.iam.gserviceaccount.com"
  if [ "$SA_NAME" = "$DEFAULT_SA_NAME" ]; then
    KEY_FILE="${KEY_FILE:-$PWD/corestack-$HOME_PROJECT-key.json}"
  else
    KEY_FILE="${KEY_FILE:-$PWD/corestack-$HOME_PROJECT-$SA_NAME-key.json}"
  fi

  log ""
  log "Account type : $ACCOUNT_TYPE"
  log "Assessment   : $ASSESSMENT"
  log "Module       : $MODULE"
  log "Service acct : $SA_EMAIL"
  log "Role id      : $ROLE_ID"
  log "Permissions  : $(wc -l < "$PERMS_DIR/permissions.txt" | tr -d ' ') from $PERMS_DIR"

  if ! ensure_service_account "$HOME_PROJECT" "$SA_EMAIL"; then
    record_error "$HOME_PROJECT" "service-account" "$LAST_ERROR"
    print_error_summary
    exit 1
  fi
  if ! create_service_account_key "$SA_EMAIL" "$KEY_FILE"; then
    record_error "$HOME_PROJECT" "service-account-key" "$LAST_ERROR"
    print_error_summary
    exit 1
  fi

  case "$ACCOUNT_TYPE" in
    individual)
      onboard_project "$PROJECT_ID"
      ;;
    billing|parent-billing)
      onboard_project "$PROJECT_ID"
      onboard_billing "$PROJECT_ID" "$BILLING_ACCOUNT" "$BUCKET_INPUT"
      ;;
    organization)
      onboard_hierarchy organization "$ORG_ID"
      ;;
    folder)
      onboard_hierarchy folder "$FOLDER_ID"
      ;;
  esac

  log ""
  log "Service account : $SA_EMAIL"
  log "Key file        : $KEY_FILE (keep it private, share it with CoreStack over a secure channel)"
  case "$ACCOUNT_TYPE" in
    billing|parent-billing)
      log ""
      log "Billing Account Id : $BILLING_ACCOUNT"
      log "Project Id         : $PROJECT_ID"
      log "Bucket Name        : ${BUCKET_NAME:-not created}"
      ;;
  esac
  print_error_summary
  [ "${#ERR_PROJECTS[@]}" -eq 0 ]
}

main
