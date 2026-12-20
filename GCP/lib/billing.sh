#!/usr/bin/env bash

DEFAULT_BUCKET_NAME="corestack-billing-bucket"
BUCKET_ROLE_ID="corestackBillingBucketRead"
BUDGETS_ROLE="${BUDGETS_ROLE:-roles/billing.viewer}"

bucket_exists() {
  gcloud storage buckets describe "gs://$1" >/dev/null 2>&1
}

dataset_location() {
  local table_id="$1" dataset_ref
  dataset_ref=$(printf '%s' "$table_id" | awk -F. '{print $1 ":" $2}')
  bq show --format=prettyjson "$dataset_ref" 2>/dev/null | awk -F'"' '/"location"/ {print $4; exit}'
}

table_has_resource_column() {
  local table_id="$1" ref schema
  ref=$(printf '%s' "$table_id" | awk -F. '{print $1 ":" $2 "." $3}')
  schema=$(bq show --schema --format=json "$ref" 2>/dev/null) || return 2
  printf '%s' "$schema" | grep -q '"name": *"resource"'
}

bucket_owner_project() {
  local bucket="$1" number
  number=$(gcloud storage buckets describe "gs://$bucket" --raw --format=json 2>/dev/null \
    | python3 -c 'import json,sys
d=json.load(sys.stdin)
print(d.get("projectNumber") or d.get("project_number") or "")' 2>/dev/null)
  [ -n "$number" ] && gcloud projects describe "$number" --format="value(projectId)" 2>/dev/null
}

prepare_bucket() {
  local project="$1" requested="$2" location="$3"
  if [ -n "$requested" ]; then
    if [ "$DRY_RUN" != "true" ] && ! bucket_exists "$requested"; then
      record_error "$project" "bucket-check" "bucket $requested does not exist or is not visible"
      return 1
    fi
    BUCKET_NAME="$requested"
    return 0
  fi
  BUCKET_NAME="$DEFAULT_BUCKET_NAME"
  if [ "$DRY_RUN" != "true" ] && bucket_exists "$BUCKET_NAME"; then
    log "Bucket $BUCKET_NAME already exists, reusing it."
    return 0
  fi
  if ! run_gcloud storage buckets create "gs://$BUCKET_NAME" --project "$project" --location "$location" \
      --uniform-bucket-level-access; then
    record_error "$project" "bucket-create" "$LAST_ERROR (bucket names are global; pass an explicit bucket name if $BUCKET_NAME is taken)"
    return 1
  fi
}

grant_bucket_read() {
  local project="$1" owner_project="$2"
  if ! ensure_custom_role "--project" "$owner_project" "$BUCKET_ROLE_ID" "CoreStack billing bucket read" \
      "$SCRIPT_DIR/billing/bucket-role.txt"; then
    record_error "$project" "bucket-role" "$LAST_ERROR"
    return 1
  fi
  if ! run_gcloud storage buckets add-iam-policy-binding "gs://$BUCKET_NAME" --member "serviceAccount:$SA_EMAIL" \
      --role "projects/$owner_project/roles/$BUCKET_ROLE_ID"; then
    record_error "$project" "bucket-binding" "$LAST_ERROR"
    return 1
  fi
}

grant_budgets_read() {
  local project="$1" billing_account="$2"
  if ! run_gcloud billing accounts add-iam-policy-binding "$billing_account" --member "serviceAccount:$SA_EMAIL" \
      --role "$BUDGETS_ROLE"; then
    record_error "$project" "budgets-binding" "$LAST_ERROR"
    return 1
  fi
}

export_type_for_table() {
  local name
  name=$(printf '%s' "$1" | awk -F. '{print $3}')
  case "$name" in
    gcp_billing_export_resource_v1_*) printf 'detailed' ;;
    gcp_billing_export_v1_*) printf 'standard' ;;
    *) printf '' ;;
  esac
}

render_query() {
  local resource_key resource_col subscription_key subscription_col
  if [ "$EXPORT_TYPE" = "detailed" ]; then
    resource_key="resource,"
    resource_col="ANY_VALUE(resource) AS resource"
    subscription_key="subscription"
    subscription_col="ANY_VALUE(subscription) AS subscription"
  else
    resource_key=""
    resource_col="CAST(NULL AS STRUCT<name STRING, global_name STRING>) AS resource"
    subscription_key="CAST(NULL AS STRING) AS subscription"
    subscription_col="CAST(NULL AS STRUCT<instance_id STRING>) AS subscription"
  fi
  sed -e "s|__BUCKET__|$BUCKET_NAME|g" -e "s|__TABLE_ID__|$TABLE_ID|g" \
      -e "s|__RESOURCE_KEY__|$resource_key|g" -e "s|__RESOURCE_COL__|$resource_col|g" \
      -e "s|__SUBSCRIPTION_KEY__|$subscription_key|g" -e "s|__SUBSCRIPTION_COL__|$subscription_col|g" "$1"
}

clean_bq_error() {
  grep -v -e 'RequestsDependencyWarning' -e 'warnings\.warn' -e '^[[:space:]]*$' "$1" | tr '\n' ' '
}

create_scheduled_queries() {
  local project="$1" location="$2" index=0 name schedule display sql params existing bq_err
  bq_err=$(mktemp)
  if [ "$DRY_RUN" != "true" ]; then
    existing=$(bq ls --transfer_config --transfer_location="$location" --project_id="$project" --format=json 2>/dev/null || printf '[]')
  else
    existing="[]"
  fi
  while IFS='|' read -r -u 3 name schedule; do
    [ -z "$name" ] && continue
    index=$((index + 1))
    display="$name-$project"
    if printf '%s' "$existing" | grep -q "\"displayName\": *\"$display\""; then
      log "   scheduled query $display already exists, skipping."
      continue
    fi
    sql=$(render_query "$SCRIPT_DIR/billing/queries/query_$index.sql")
    params=$(QUERY="$sql" python3 -c 'import json,os;print(json.dumps({"query":os.environ["QUERY"]}))')
    if [ "$DRY_RUN" = "true" ]; then
      log "[dry-run] bq mk --transfer_config $display (schedule: $schedule) in $location"
      continue
    fi
    log "   creating scheduled query $display (if bq shows a Google URL, open it, authorize, and paste the code it gives you)"
    if [ "$schedule" = "none" ]; then
      bq mk --transfer_config --project_id="$project" --location="$location" --data_source=scheduled_query \
        --display_name="$display" --no_auto_scheduling --params="$params" 2> >(tee "$bq_err" >&2) \
        || { sleep 1; record_error "$project" "scheduled-query" "$display: $(clean_bq_error "$bq_err")"; rm -f "$bq_err"; return 1; }
    else
      bq mk --transfer_config --project_id="$project" --location="$location" --data_source=scheduled_query \
        --display_name="$display" --schedule="$schedule" --params="$params" 2> >(tee "$bq_err" >&2) \
        || { sleep 1; record_error "$project" "scheduled-query" "$display: $(clean_bq_error "$bq_err")"; rm -f "$bq_err"; return 1; }
    fi
    : > "$bq_err"
  done 3< "$SCRIPT_DIR/billing/queries/schedules.txt"
  rm -f "$bq_err"
}

resolve_bucket_owner() {
  local project="$1"
  BUCKET_OWNER=$(bucket_owner_project "$BUCKET_NAME")
  if [ -z "$BUCKET_OWNER" ]; then
    if [ "$DRY_RUN" = "true" ]; then
      BUCKET_OWNER="$project"
    else
      record_error "$project" "bucket-owner" "cannot find the project that owns bucket $BUCKET_NAME (need storage.buckets.get on it and resourcemanager.projects.get on its project)"
      return 1
    fi
  fi
}

onboard_billing_existing() {
  local project="$1" billing_account="$2" requested_bucket="$3"
  if [ -z "$requested_bucket" ]; then
    record_error "$project" "bucket-check" "a bucket name is required when the scheduled queries and bucket already exist"
    return 1
  fi
  if ! enable_apis "$project" "$SCRIPT_DIR/billing/apis.txt"; then
    record_error "$project" "billing-apis" "$LAST_ERROR"
    return 1
  fi
  log "Skipping the scheduled queries and bucket creation, they already exist."
  prepare_bucket "$project" "$requested_bucket" "" || return 1
  resolve_bucket_owner "$project" || return 1
  grant_bucket_read "$project" "$BUCKET_OWNER" || return 1
  grant_budgets_read "$project" "$billing_account" || return 1
}

onboard_billing() {
  local project="$1" billing_account="$2" requested_bucket="$3" location EXPORT_TYPE
  if [ "$SKIP_QUERIES" = "true" ]; then
    onboard_billing_existing "$project" "$billing_account" "$requested_bucket"
    return $?
  fi
  if [ -z "$TABLE_ID" ]; then
    record_error "$project" "billing-input" "billing export table id is required"
    return 1
  fi
  if ! enable_apis "$project" "$SCRIPT_DIR/billing/apis.txt"; then
    record_error "$project" "billing-apis" "$LAST_ERROR"
    return 1
  fi
  if [ "$(printf '%s' "$TABLE_ID" | awk -F. '{print NF}')" != "3" ]; then
    record_error "$project" "table-check" "table id must look like project.dataset.table, got: $TABLE_ID"
    return 1
  fi
  EXPORT_TYPE=$(export_type_for_table "$TABLE_ID")
  if [ -z "$EXPORT_TYPE" ]; then
    record_error "$project" "table-check" "cannot tell the export type from $TABLE_ID. Expected gcp_billing_export_v1_<ID> (Standard) or gcp_billing_export_resource_v1_<ID> (Detailed)"
    return 1
  fi
  if [ "$ACCOUNT_TYPE" = "parent-billing" ] && [ "$EXPORT_TYPE" != "standard" ]; then
    record_error "$project" "table-check" "Parent Billing uses the Standard usage cost export (gcp_billing_export_v1_<ID>), got $TABLE_ID"
    return 1
  fi
  log "Billing export : $EXPORT_TYPE ($TABLE_ID)"
  if [ "$DRY_RUN" != "true" ] && [ "$EXPORT_TYPE" = "detailed" ]; then
    table_has_resource_column "$TABLE_ID"
    case $? in
      0) ;;
      1) record_error "$project" "table-check" "$TABLE_ID is named like the Detailed export but has no resource column"
         return 1 ;;
      *) warn "could not read the schema of $TABLE_ID, skipping the check that it has a resource column" ;;
    esac
  fi
  location=$(dataset_location "$TABLE_ID")
  if [ -z "$location" ]; then
    if [ "$DRY_RUN" = "true" ]; then
      location="US"
    else
      record_error "$project" "dataset-location" "cannot read the location of the dataset in $TABLE_ID"
      return 1
    fi
  fi
  prepare_bucket "$project" "$requested_bucket" "$location" || return 1
  resolve_bucket_owner "$project" || return 1
  grant_bucket_read "$project" "$BUCKET_OWNER" || return 1
  grant_budgets_read "$project" "$billing_account" || return 1
  create_scheduled_queries "$project" "$location" || return 1
}
