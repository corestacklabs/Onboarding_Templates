#!/usr/bin/env bash

DRY_RUN="${DRY_RUN:-false}"
ERR_PROJECTS=()
ERR_STEPS=()
ERR_MESSAGES=()
LAST_ERROR=""
LAST_OUTPUT=""

log() {
  printf '%s\n' "$*"
}

warn() {
  printf 'WARNING: %s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

record_error() {
  local message
  message=$(printf '%s' "$3" | tr '\n' ' ' | sed -e 's/  */ /g' -e 's/ Help Token:.*//' -e 's/^ //')
  ERR_PROJECTS+=("$1")
  ERR_STEPS+=("$2")
  ERR_MESSAGES+=("${message:0:300}")
}

RETRY_ATTEMPTS="${RETRY_ATTEMPTS:-8}"
RETRY_SLEEP="${RETRY_SLEEP:-10}"

is_propagation_error() {
  case "$1" in
    *"does not exist in the resource's hierarchy"*|*"ervice account"*"does not exist"*|*"NOT_FOUND"*"ervice account"*|*"role"*"does not exist"*|*"Role"*"does not exist"*) return 0 ;;
  esac
  return 1
}

run_gcloud() {
  LAST_ERROR=""
  if [ "$DRY_RUN" = "true" ]; then
    log "[dry-run] gcloud $*"
    return 0
  fi
  local out attempt=1
  LAST_OUTPUT=""
  while true; do
    if out=$(gcloud "$@" 2>&1); then
      LAST_OUTPUT="$out"
      return 0
    fi
    if [ "$attempt" -ge "$RETRY_ATTEMPTS" ] || ! is_propagation_error "$out"; then
      break
    fi
    log "   waiting for the new role to propagate (attempt $attempt of $RETRY_ATTEMPTS)"
    sleep "$RETRY_SLEEP"
    attempt=$((attempt + 1))
  done
  LAST_ERROR="$out"
  return 1
}

query_gcloud() {
  gcloud "$@" 2>/dev/null
}

prompt_value() {
  local label="$1" default="${2:-}" answer
  if [ -n "$default" ]; then
    read -r -p "$label [$default]: " answer
    printf '%s' "${answer:-$default}"
  else
    read -r -p "$label: " answer
    printf '%s' "$answer"
  fi
}

prompt_menu() {
  local label="$1" default_index="$2" answer index
  shift 2
  local options=("$@")
  while true; do
    printf '%s\n' "$label" >&2
    index=1
    for option in "${options[@]}"; do
      if [ "$index" -eq "$default_index" ]; then
        printf '  %s) %s (default)\n' "$index" "$option" >&2
      else
        printf '  %s) %s\n' "$index" "$option" >&2
      fi
      index=$((index + 1))
    done
    read -r -p "Choose [${default_index}]: " answer
    answer="${answer:-$default_index}"
    if [ "$answer" -ge 1 ] 2>/dev/null && [ "$answer" -le "${#options[@]}" ]; then
      printf '%s' "${options[$((answer - 1))]}"
      return 0
    fi
    printf 'Enter a number between 1 and %s\n' "${#options[@]}" >&2
  done
}

print_error_summary() {
  local count="${#ERR_PROJECTS[@]}" i
  if [ "$count" -eq 0 ]; then
    return 0
  fi
  log ""
  log "Errors ($count):"
  printf '%-40s %-28s %s\n' "PROJECT" "STEP" "MESSAGE"
  for ((i = 0; i < count; i++)); do
    printf '%-40s %-28s %s\n' "${ERR_PROJECTS[$i]}" "${ERR_STEPS[$i]}" "${ERR_MESSAGES[$i]}"
  done
}

list_to_csv() {
  paste -sd, "$1"
}

sorted_lines() {
  sort -u
}
