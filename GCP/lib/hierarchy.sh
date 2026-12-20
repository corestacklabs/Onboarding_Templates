#!/usr/bin/env bash

FOLDER_DISCOVERY_ROLE="${FOLDER_DISCOVERY_ROLE:-roles/resourcemanager.folderViewer}"
ORG_DISCOVERY_ROLE_ID="corestackOrgDiscovery"

list_child_projects() {
  local parent_type="$1" parent_id="$2"
  gcloud projects list --filter="parent.type=$parent_type AND parent.id=$parent_id AND lifecycleState=ACTIVE" \
    --format="value(projectId)" 2>/dev/null
}

list_child_folders() {
  local parent_type="$1" parent_id="$2"
  if [ "$parent_type" = "organization" ]; then
    gcloud resource-manager folders list --organization="$parent_id" --format="value(ID)" 2>/dev/null
  else
    gcloud resource-manager folders list --folder="$parent_id" --format="value(ID)" 2>/dev/null
  fi
}

collect_projects() {
  local parent_type="$1" parent_id="$2" folder
  list_child_projects "$parent_type" "$parent_id"
  for folder in $(list_child_folders "$parent_type" "$parent_id"); do
    collect_projects "folder" "$folder"
  done
}

grant_org_discovery() {
  local org_id="$1"
  if ! ensure_custom_role "--organization" "$org_id" "$ORG_DISCOVERY_ROLE_ID" "CoreStack org discovery" \
      "$SCRIPT_DIR/org-folder/read.txt"; then
    record_error "organization/$org_id" "org-role" "$LAST_ERROR"
    return 1
  fi
  if ! run_gcloud organizations add-iam-policy-binding "$org_id" --member "serviceAccount:$SA_EMAIL" \
      --role "organizations/$org_id/roles/$ORG_DISCOVERY_ROLE_ID" --condition=None; then
    record_error "organization/$org_id" "org-binding" "$LAST_ERROR"
    return 1
  fi
}

grant_org_permissions() {
  local org_id="$1"
  if ! ensure_custom_role "--organization" "$org_id" "$ROLE_ID" "CoreStack $ASSESSMENT $MODULE" "$PERMS_DIR/permissions.txt"; then
    record_error "organization/$org_id" "org-permissions-role" "$LAST_ERROR"
    return 1
  fi
  report_role_gaps "organization/$org_id" "--organization" "$org_id" "$ROLE_ID" "$PERMS_DIR/permissions.txt" || true
  if ! run_gcloud organizations add-iam-policy-binding "$org_id" --member "serviceAccount:$SA_EMAIL" \
      --role "organizations/$org_id/roles/$ROLE_ID" --condition=None; then
    record_error "organization/$org_id" "org-permissions-binding" "$LAST_ERROR"
    return 1
  fi
}

grant_folder_discovery() {
  local folder_id="$1"
  if ! run_gcloud resource-manager folders add-iam-policy-binding "$folder_id" --member "serviceAccount:$SA_EMAIL" \
      --role "$FOLDER_DISCOVERY_ROLE" --condition=None; then
    record_error "folder/$folder_id" "folder-binding" "$LAST_ERROR"
    return 1
  fi
}

onboard_hierarchy() {
  local parent_type="$1" parent_id="$2" project count=0 failed=0
  if [ "$parent_type" = "organization" ]; then
    grant_org_discovery "$parent_id" || failed=$((failed + 1))
    grant_org_permissions "$parent_id" || failed=$((failed + 1))
    ORG_LEVEL_ROLE=true
  else
    grant_folder_discovery "$parent_id" || failed=$((failed + 1))
  fi
  local projects
  projects=$(collect_projects "$parent_type" "$parent_id" | sort -u)
  if [ -z "$projects" ]; then
    record_error "$parent_type/$parent_id" "list-projects" "no active projects found, or the caller cannot list them"
    return 1
  fi
  local skipped=() billing_state
  for project in $projects; do
    project_billing_enabled "$project"
    billing_state=$?
    if [ "$billing_state" -eq 1 ] && [ "$DRY_RUN" != "true" ]; then
      warn "skipping $project: billing is disabled on this project"
      skipped+=("$project")
      continue
    fi
    count=$((count + 1))
    onboard_project "$project" || failed=$((failed + 1))
  done
  log ""
  log "Projects processed: $count, with errors: $failed, skipped (billing disabled): ${#skipped[@]}"
  [ "${#skipped[@]}" -gt 0 ] && log "Skipped projects: ${skipped[*]}"
  [ "$failed" -eq 0 ]
}
