#!/usr/bin/env bash

ROLE_SUFFIX_FINOPS="Finops"
ROLE_SUFFIX_CLOUDOPS="Cloudops"
ROLE_SUFFIX_ALL="All"

role_id_for() {
  local assessment="$1" module="$2" suffix
  case "$module" in
    finops) suffix="$ROLE_SUFFIX_FINOPS" ;;
    cloudops) suffix="$ROLE_SUFFIX_CLOUDOPS" ;;
    all) suffix="$ROLE_SUFFIX_ALL" ;;
  esac
  printf 'corestack%s%s' "$assessment" "$suffix"
}

permissions_dir_for() {
  local assessment="$1" module="$2"
  printf '%s/%s-Permissions/%s' "$SCRIPT_DIR" "$assessment" "$module"
}

ENABLE_BATCH_SIZE=20

enable_apis() {
  local project="$1" apis_file="$2" api
  local batch=() count=0
  while IFS= read -r api; do
    [ -z "$api" ] && continue
    batch+=("$api")
    count=$((count + 1))
    if [ "$count" -eq "$ENABLE_BATCH_SIZE" ]; then
      run_gcloud services enable "${batch[@]}" --project "$project" || return 1
      batch=()
      count=0
    fi
  done < "$apis_file"
  if [ "$count" -gt 0 ]; then
    run_gcloud services enable "${batch[@]}" --project "$project" || return 1
  fi
  return 0
}

role_exists() {
  local scope_flag="$1" scope_value="$2" role_id="$3"
  gcloud iam roles describe "$role_id" "$scope_flag=$scope_value" >/dev/null 2>&1
}

warn_testing_permissions() {
  local flat listed
  flat=$(printf '%s' "$LAST_OUTPUT" | tr '\n' ' ')
  case "$flat" in
    *TESTING*)
      listed=$(printf '%s' "$flat" | sed -n 's/.*permissions \[\([^]]*\)\].*/\1/p' | head -1 | tr -d ' ')
      warn "Google marks these permissions as TESTING and may remove them: ${listed:-see gcloud output}. The role was created with them; re-running will fail if Google removes one."
      ;;
  esac
}

ensure_custom_role() {
  local scope_flag="$1" scope_value="$2" role_id="$3" title="$4" perms_file="$5" csv
  csv=$(list_to_csv "$perms_file")
  if [ "$DRY_RUN" = "true" ]; then
    log "[dry-run] ensure custom role $role_id in $scope_flag=$scope_value with $(wc -l < "$perms_file" | tr -d ' ') permissions"
    return 0
  fi
  if role_exists "$scope_flag" "$scope_value" "$role_id"; then
    run_gcloud iam roles update "$role_id" "$scope_flag=$scope_value" --permissions="$csv" --stage=GA --quiet || return 1
  else
    run_gcloud iam roles create "$role_id" "$scope_flag=$scope_value" --title="$title" \
      --description="CoreStack onboarding role" --permissions="$csv" --stage=GA --quiet || return 1
  fi
  warn_testing_permissions
}

role_permissions() {
  local scope_flag="$1" scope_value="$2" role_id="$3"
  gcloud iam roles describe "$role_id" "$scope_flag=$scope_value" --format="value(includedPermissions)" 2>/dev/null \
    | tr ';' '\n' | grep -v '^$' | sort -u
}

report_role_gaps() {
  local project="$1" scope_flag="$2" scope_value="$3" role_id="$4" perms_file="$5" missing
  if [ "$DRY_RUN" = "true" ]; then
    return 0
  fi
  missing=$(comm -23 <(sort -u "$perms_file") <(role_permissions "$scope_flag" "$scope_value" "$role_id"))
  if [ -n "$missing" ]; then
    record_error "$project" "verify-role" "role $role_id lacks: $(printf '%s' "$missing" | tr '\n' ' ')"
    return 1
  fi
}

ensure_service_account() {
  local home_project="$1" email="$2"
  if [ "$DRY_RUN" = "true" ]; then
    log "[dry-run] ensure service account $email"
    return 0
  fi
  if gcloud iam service-accounts describe "$email" --project "$home_project" >/dev/null 2>&1; then
    return 0
  fi
  run_gcloud iam service-accounts create "$SA_NAME" --project "$home_project" --display-name "CoreStack Auth"
}

create_service_account_key() {
  local email="$1" key_file="$2" previous_umask status
  if [ -e "$key_file" ]; then
    warn "Key file $key_file already exists, not creating a new key."
    return 0
  fi
  if [ "$DRY_RUN" = "true" ]; then
    log "[dry-run] create key file $key_file for $email"
    return 0
  fi
  previous_umask=$(umask)
  umask 077
  run_gcloud iam service-accounts keys create "$key_file" --iam-account "$email"
  status=$?
  umask "$previous_umask"
  [ "$status" -eq 0 ] || return 1
  chmod 600 "$key_file"
}

bind_project_role() {
  local project="$1" email="$2" role_resource="$3"
  run_gcloud projects add-iam-policy-binding "$project" --member "serviceAccount:$email" --role "$role_resource" \
    --condition=None
}

onboard_project() {
  local project="$1" step role_resource
  log ""
  log "== Project: $project"
  step="enable-apis"
  if ! enable_apis "$project" "$PERMS_DIR/apis.txt"; then
    record_error "$project" "$step" "$LAST_ERROR"
    return 1
  fi
  if [ -n "$CUSTOM_ROLE" ]; then
    role_resource="$CUSTOM_ROLE"
    case "$role_resource" in
      projects/*|organizations/*|roles/*) ;;
      *) role_resource="projects/$project/roles/$role_resource" ;;
    esac
    warn_custom_role_gaps "$project" "$role_resource"
  else
    step="create-role"
    if ! ensure_custom_role "--project" "$project" "$ROLE_ID" "CoreStack $ASSESSMENT $MODULE" "$PERMS_DIR/permissions.txt"; then
      record_error "$project" "$step" "$LAST_ERROR"
      return 1
    fi
    step="verify-role"
    report_role_gaps "$project" "--project" "$project" "$ROLE_ID" "$PERMS_DIR/permissions.txt" || return 1
    role_resource="projects/$project/roles/$ROLE_ID"
  fi
  step="bind-role"
  if ! bind_project_role "$project" "$SA_EMAIL" "$role_resource"; then
    record_error "$project" "$step" "$LAST_ERROR"
    return 1
  fi
  log "   onboarded $project"
}

warn_custom_role_gaps() {
  local project="$1" role_resource="$2" scope_flag scope_value role_id missing
  [ "$DRY_RUN" = "true" ] && return 0
  case "$role_resource" in
    projects/*/roles/*) scope_flag="--project"; scope_value=$(printf '%s' "$role_resource" | cut -d/ -f2); role_id="${role_resource##*/}" ;;
    organizations/*/roles/*) scope_flag="--organization"; scope_value=$(printf '%s' "$role_resource" | cut -d/ -f2); role_id="${role_resource##*/}" ;;
    *) return 0 ;;
  esac
  missing=$(comm -23 <(sort -u "$PERMS_DIR/permissions.txt") <(role_permissions "$scope_flag" "$scope_value" "$role_id"))
  if [ -n "$missing" ]; then
    warn "Custom role $role_resource is missing $(printf '%s\n' "$missing" | wc -l | tr -d ' ') CoreStack permission(s) for $MODULE ($ASSESSMENT): $(printf '%s' "$missing" | tr '\n' ' ')"
  fi
}
