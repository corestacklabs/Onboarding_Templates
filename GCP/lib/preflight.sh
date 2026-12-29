#!/usr/bin/env bash

SERVICE_ACCOUNT_PERMISSIONS="iam.serviceAccounts.create iam.serviceAccounts.get iam.serviceAccountKeys.create"
PROJECT_PERMISSIONS="serviceusage.services.enable iam.roles.create iam.roles.update iam.roles.get \
resourcemanager.projects.getIamPolicy resourcemanager.projects.setIamPolicy"
ORG_PERMISSIONS="iam.roles.create iam.roles.update iam.roles.get resourcemanager.organizations.getIamPolicy \
resourcemanager.organizations.setIamPolicy resourcemanager.projects.list resourcemanager.folders.list"
FOLDER_PERMISSIONS="resourcemanager.folders.getIamPolicy resourcemanager.folders.setIamPolicy resourcemanager.projects.list"

MISSING_ACCESS=()

role_for_permission() {
  local scope="$1" permission="$2"
  case "$permission" in
    iam.serviceAccountKeys.*) printf 'roles/iam.serviceAccountKeyAdmin' ;;
    iam.serviceAccounts.*) printf 'roles/iam.serviceAccountAdmin' ;;
    iam.roles.*)
      if [ "$scope" = "organization" ]; then
        printf 'roles/iam.organizationRoleAdmin'
      else
        printf 'roles/iam.roleAdmin'
      fi ;;
    serviceusage.*) printf 'roles/serviceusage.serviceUsageAdmin' ;;
    resourcemanager.organizations.*) printf 'roles/resourcemanager.organizationAdmin' ;;
    resourcemanager.folders.list|resourcemanager.projects.list) printf 'roles/browser' ;;
    resourcemanager.folders.*) printf 'roles/resourcemanager.folderIamAdmin' ;;
    resourcemanager.projects.*) printf 'roles/resourcemanager.projectIamAdmin' ;;
    bigquery.*) printf 'roles/bigquery.admin' ;;
    storage.*) printf 'roles/storage.admin' ;;
  esac
}

permissions_url() {
  case "$1" in
    project) printf 'https://cloudresourcemanager.googleapis.com/v1/projects/%s:testIamPermissions' "$2" ;;
    organization) printf 'https://cloudresourcemanager.googleapis.com/v1/organizations/%s:testIamPermissions' "$2" ;;
    folder) printf 'https://cloudresourcemanager.googleapis.com/v3/folders/%s:testIamPermissions' "$2" ;;
  esac
}

call_permissions_api() {
  local scope="$1" resource="$2" permission query="" body=""
  shift 2
  if [ "$scope" = "bucket" ]; then
    for permission in "$@"; do
      query="$query&permissions=$permission"
    done
    printf 'Authorization: Bearer %s\n' "$ACCESS_TOKEN" | curl -sS --max-time 30 -H @- \
      "https://storage.googleapis.com/storage/v1/b/$resource/iam/testPermissions?${query#&}"
    return
  fi
  for permission in "$@"; do
    body="$body,\"$permission\""
  done
  printf 'Authorization: Bearer %s\n' "$ACCESS_TOKEN" | curl -sS --max-time 30 -H @- -H "Content-Type: application/json" \
    -d "{\"permissions\":[${body#,}]}" "$(permissions_url "$scope" "$resource")"
}

check_access() {
  local scope="$1" resource="$2" response granted permission
  shift 2
  if ! response=$(call_permissions_api "$scope" "$resource" "$@" 2>&1); then
    die "could not check your permissions on $scope $resource: $response (use --skip-permission-check to run without the check)"
  fi
  granted=$(printf '%s' "$response" | python3 -c 'import json,sys
data=json.load(sys.stdin)
if "error" in data:
    print(data["error"].get("message","unknown error"))
    sys.exit(1)
print("\n".join(data.get("permissions",[])))' 2>&1) \
    || die "could not check your permissions on $scope $resource: $granted (use --skip-permission-check to run without the check)"
  for permission in "$@"; do
    printf '%s\n' "$granted" | grep -qx "$permission" \
      || MISSING_ACCESS+=("$scope $resource|$permission|$(role_for_permission "$scope" "$permission")")
  done
}

check_billing_access() {
  local bucket dataset_project owner
  if [ "$SKIP_QUERIES" != "true" ]; then
    check_access project "$PROJECT_ID" bigquery.jobs.create bigquery.transfers.update
    dataset_project=$(printf '%s' "$TABLE_ID" | awk -F. 'NF==3 {print $1}')
    [ -n "$dataset_project" ] && check_access project "$dataset_project" bigquery.datasets.get bigquery.tables.get
  fi
  bucket="${BUCKET_INPUT:-$DEFAULT_BUCKET_NAME}"
  if bucket_exists "$bucket"; then
    check_access bucket "$bucket" storage.buckets.getIamPolicy storage.buckets.setIamPolicy
    owner=$(bucket_owner_project "$bucket")
    if [ -n "$owner" ] && [ "$owner" != "$PROJECT_ID" ]; then
      check_access project "$owner" iam.roles.create iam.roles.update
    fi
  elif [ -z "$BUCKET_INPUT" ]; then
    check_access project "$PROJECT_ID" storage.buckets.create storage.buckets.setIamPolicy
  fi
}

report_missing_access() {
  local entry resource permission role
  [ "${#MISSING_ACCESS[@]}" -eq 0 ] && return 0
  log ""
  log "You do not have the permissions needed for this run. Nothing has been created or changed."
  log ""
  printf '%-45s %-46s %s\n' "WHERE" "MISSING PERMISSION" "ROLE THAT GRANTS IT"
  for entry in "${MISSING_ACCESS[@]}"; do
    IFS='|' read -r resource permission role <<< "$entry"
    printf '%-45s %-46s %s\n' "$resource" "$permission" "$role"
  done
  log ""
  die "ask an administrator to grant the roles above, wait a few minutes, and run the script again"
}

check_permissions() {
  local account
  log "Checking your permissions..."
  ACCESS_TOKEN=$(gcloud auth print-access-token 2>/dev/null)
  [ -n "$ACCESS_TOKEN" ] || die "cannot get an access token, run: gcloud auth login"
  MISSING_ACCESS=()
  check_access project "$HOME_PROJECT" $SERVICE_ACCOUNT_PERMISSIONS
  case "$ACCOUNT_TYPE" in
    individual)
      check_access project "$PROJECT_ID" $PROJECT_PERMISSIONS
      ;;
    billing|parent-billing)
      check_access project "$PROJECT_ID" $PROJECT_PERMISSIONS
      check_billing_access
      ;;
    organization)
      check_access organization "$ORG_ID" $ORG_PERMISSIONS
      ;;
    folder)
      check_access folder "$FOLDER_ID" $FOLDER_PERMISSIONS
      ;;
  esac
  ACCESS_TOKEN=""
  report_missing_access
  log "Permission check passed."
}
