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
ORG_LEVEL_ROLE=false

enable_one_batch() {
  local project="$1" api status=0
  shift
  if run_gcloud services enable "$@" --project "$project"; then
    return 0
  fi
  if [ "$#" -eq 1 ]; then
    ENABLE_FAILED+=("$1")
    [ -n "$ENABLE_FIRST_ERROR" ] || ENABLE_FIRST_ERROR="$LAST_ERROR"
    return 1
  fi
  [ -n "$ENABLE_FIRST_ERROR" ] || ENABLE_FIRST_ERROR="$LAST_ERROR"
  for api in "$@"; do
    enable_one_batch "$project" "$api" || status=1
  done
  return "$status"
}

enable_apis() {
  local project="$1" apis_file="$2" api
  local batch=() count=0 summary
  ENABLE_FAILED=()
  ENABLE_FIRST_ERROR=""
  while IFS= read -r api; do
    [ -z "$api" ] && continue
    batch+=("$api")
    count=$((count + 1))
    if [ "$count" -eq "$ENABLE_BATCH_SIZE" ]; then
      enable_one_batch "$project" "${batch[@]}"
      batch=()
      count=0
    fi
  done < "$apis_file"
  if [ "$count" -gt 0 ]; then
    enable_one_batch "$project" "${batch[@]}"
  fi
  if [ "${#ENABLE_FAILED[@]}" -gt 0 ]; then
    summary="could not enable ${#ENABLE_FAILED[@]} API(s): ${ENABLE_FAILED[*]}. First error: $ENABLE_FIRST_ERROR"
    LAST_ERROR="$summary"
    return 1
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
  if [ -s "$key_file" ] && grep -q '"private_key"' "$key_file"; then
    warn "Key file $key_file already exists, not creating a new key."
    return 0
  fi
  if [ -e "$key_file" ]; then
    warn "Key file $key_file exists but holds no key, replacing it."
    [ "$DRY_RUN" = "true" ] || rm -f "$key_file"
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
  if [ "$status" -ne 0 ]; then
    rm -f "$key_file"
    return 1
  fi
  if [ ! -s "$key_file" ] || ! grep -q '"private_key"' "$key_file"; then
    rm -f "$key_file"
    LAST_ERROR="gcloud reported success but the key file $key_file holds no key"
    return 1
  fi
  chmod 600 "$key_file"
}

bind_project_role() {
  local project="$1" email="$2" role_resource="$3"
  run_gcloud projects add-iam-policy-binding "$project" --member "serviceAccount:$email" --role "$role_resource" \
    --condition=None
}

project_billing_enabled() {
  local state
  state=$(gcloud billing projects describe "$1" --format="value(billingEnabled)" 2>/dev/null) || return 2
  case "$state" in
    True|true) return 0 ;;
    False|false) return 1 ;;
    *) return 2 ;;
  esac
}

onboard_project() {
  local project="$1" step role_resource failed=0
  log ""
  log "== Project: $project"
  step="enable-apis"
  if ! enable_apis "$project" "$PERMS_DIR/apis.txt"; then
    record_error "$project" "$step" "$LAST_ERROR"
    [ "$ORG_LEVEL_ROLE" = "true" ] || warn "continuing with the role for $project although some APIs could not be enabled"
    failed=1
  fi
  if [ "$ORG_LEVEL_ROLE" = "true" ]; then
    [ "$failed" -eq 0 ] && log "   APIs enabled on $project (access comes from the organization-level role)"
    return "$failed"
  fi
  step="create-role"
  if ! ensure_custom_role "--project" "$project" "$ROLE_ID" "CoreStack $ASSESSMENT $MODULE" "$PERMS_DIR/permissions.txt"; then
    record_error "$project" "$step" "$LAST_ERROR"
    return 1
  fi
  step="verify-role"
  report_role_gaps "$project" "--project" "$project" "$ROLE_ID" "$PERMS_DIR/permissions.txt" || failed=1
  role_resource="projects/$project/roles/$ROLE_ID"
  step="bind-role"
  if ! bind_project_role "$project" "$SA_EMAIL" "$role_resource"; then
    record_error "$project" "$step" "$LAST_ERROR"
    return 1
  fi
  if [ "$failed" -eq 0 ]; then
    log "   onboarded $project"
  else
    log "   role bound on $project, with errors (see the summary)"
  fi
  return "$failed"
}
