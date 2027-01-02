#!/bin/bash

# Master build script for NDB Packer images

TEMP_FILES=()

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Resolve repo-relative paths from the script location so callers need not cd
# to the repository root first.
cd "$SCRIPT_DIR"

MANIFEST_HELPER="${SCRIPT_DIR}/scripts/manifest.sh"
# shellcheck source=scripts/source_images.sh
source "${SCRIPT_DIR}/scripts/source_images.sh"
# shellcheck source=scripts/args.sh
source "${SCRIPT_DIR}/scripts/args.sh"
# shellcheck source=scripts/catalog.sh
source "${SCRIPT_DIR}/scripts/catalog.sh"
# shellcheck source=scripts/build_key.sh
source "${SCRIPT_DIR}/scripts/build_key.sh"
# shellcheck source=scripts/postgres_extensions.sh
source "${SCRIPT_DIR}/scripts/postgres_extensions.sh"

REQUIRED_ENV_VARS=(
  "PKR_VAR_pc_username"
  "PKR_VAR_pc_password"
  "PKR_VAR_pc_ip"
  "PKR_VAR_cluster_name"
  "PKR_VAR_subnet_name"
)

COMMON_REQUIRED_COMMANDS=(
  "cksum"
  "jq"
)

LIVE_REQUIRED_COMMANDS=(
  "packer"
  "curl"
)

function cleanup() {
  if (( ${#TEMP_FILES[@]} > 0 )); then
    for file in "${TEMP_FILES[@]}"; do
      [[ -f "$file" ]] && rm -f "$file"
    done
  fi
}

function manifest_set_if_present() {
  local key=$1
  local value=$2

  if [[ -n "${MANIFEST_FILE:-}" && -f "${MANIFEST_FILE:-}" ]]; then
    if ! "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key "$key" --value "$value" >/dev/null 2>&1 \
      && [[ "${DEBUG:-false}" == "true" ]]; then
      echo "Warning: failed to update manifest key ${key}" >&2
    fi
  fi
}

# Only the FINAL response of a redirect chain counts: values reset at each
# HTTP status line so an interstitial 302's headers (e.g. a CDN ETag for the
# redirect body) cannot masquerade as the image's provenance.
function source_image_response_header() {
  local headers=$1
  local name=$2

  printf '%s\n' "$headers" | tr -d '\r' | awk -v wanted="$name" '
    /^HTTP\// { value = "" ; next }
    {
      line = $0
      header = line
      sub(/:.*/, "", header)
      if (tolower(header) == wanted) {
        sub(/^[^:]*:[ \t]*/, "", line)
        value = line
      }
    }
    END { if (value != "") print value }
  '
}

# Best-effort provenance for direct-URI sources: record what the mirror
# served at build time (Ubuntu/Debian "current" URLs mutate in place) so
# silent content drift between builds is detectable from manifests.
# HEAD failure only warns: a truly dead URL fails the build later with
# clearer Prism-side evidence (ImageCreate 404 = URL rot).
function record_source_image_provenance() {
  local uri=$1
  local headers etag content_length last_modified head_json

  [[ -n "$uri" ]] || return 0
  command -v curl >/dev/null 2>&1 || return 0

  if ! headers=$(curl -sIL --max-time 30 "$uri" 2>/dev/null); then
    echo "Warning: source image HEAD request failed; manifest records no source provenance" >&2
    return 0
  fi

  etag=$(source_image_response_header "$headers" "etag")
  content_length=$(source_image_response_header "$headers" "content-length")
  last_modified=$(source_image_response_header "$headers" "last-modified")

  head_json=$(jq -nc \
    --arg etag "$etag" \
    --arg content_length "$content_length" \
    --arg last_modified "$last_modified" \
    '{
      etag: (if $etag == "" then null else $etag end),
      content_length: (if $content_length == "" then null else ($content_length | tonumber? // $content_length) end),
      last_modified: (if $last_modified == "" then null else $last_modified end)
    }')
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".source_image.head" --json-value "$head_json" >/dev/null 2>&1 \
    || echo "Warning: failed to record source image provenance in manifest" >&2
}

function cleanup_failed_builder_vm() {
  local vm_uuid response task_uuid

  if ! vm_uuid=$(prism_vm_uuid_by_name "$VM_NAME"); then
    echo "Warning: could not query Prism for builder VM ${VM_NAME}; skipping cleanup." >&2
    manifest_set_if_present ".cleanup.packer_builder_vm" "lookup-failed"
    return 0
  fi
  if [[ -z "$vm_uuid" ]]; then
    manifest_set_if_present ".cleanup.packer_builder_vm" "not-found"
    return 0
  fi

  manifest_set_if_present ".cleanup.packer_builder_vm_uuid" "$vm_uuid"

  if [[ "${DEBUG:-false}" == "true" ]]; then
    echo "Debug mode enabled; retaining failed Packer builder VM: ${VM_NAME} (${vm_uuid})" >&2
    manifest_set_if_present ".cleanup.packer_builder_vm" "kept-debug"
    return 0
  fi

  if [[ "${RETAIN_FAILED_BUILDER:-false}" == "true" ]]; then
    echo "Retaining failed Packer builder VM for troubleshooting: ${VM_NAME} (${vm_uuid})" >&2
    manifest_set_if_present ".cleanup.packer_builder_vm" "kept-on-failure"
    return 0
  fi

  echo "Cleaning up failed Packer builder VM: ${VM_NAME}" >&2
  if ! response=$(prism_delete_vm "$vm_uuid" 2>/dev/null); then
    echo "Warning: failed to delete Packer builder VM ${VM_NAME}" >&2
    manifest_set_if_present ".cleanup.packer_builder_vm" "delete-request-failed"
    return 0
  fi

  task_uuid=$(prism_extract_task_uuid <<<"$response" 2>/dev/null || true)
  if [[ -n "$task_uuid" && "$task_uuid" != "null" ]]; then
    local wait_rc=0
    prism_wait_task "$task_uuid" 600 5 >/dev/null || wait_rc=$?
    if (( wait_rc == 0 )); then
      manifest_set_if_present ".cleanup.packer_builder_vm" "deleted"
    elif (( wait_rc == 124 )); then
      echo "Warning: timed out deleting Packer builder VM ${VM_NAME}" >&2
      manifest_set_if_present ".cleanup.packer_builder_vm" "delete-timeout"
    else
      echo "Warning: Prism delete task failed for Packer builder VM ${VM_NAME}" >&2
      manifest_set_if_present ".cleanup.packer_builder_vm" "delete-task-failed"
    fi
  else
    manifest_set_if_present ".cleanup.packer_builder_vm" "delete-requested"
  fi
}

function on_exit() {
  local status=$?
  if [[ "$status" -ne 0 && "${MANIFEST_FINALIZED:-false}" != "true" && -n "${MANIFEST_FILE:-}" && -f "${MANIFEST_FILE:-}" ]]; then
    if [[ "${VALIDATE_BUILD:-false}" == "true" ]]; then
      local in_guest_status
      in_guest_status=$(jq -r '.validation.in_guest // ""' "$MANIFEST_FILE" 2>/dev/null || printf '')
      if [[ "$in_guest_status" == "running" ]]; then
        "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".validation.in_guest" --value "failed" >/dev/null 2>&1 || true
      fi
      local customization_validation_status
      customization_validation_status=$(jq -r '.customization.validation // ""' "$MANIFEST_FILE" 2>/dev/null || printf '')
      if [[ "$customization_validation_status" == "running" ]]; then
        "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".customization.validation" --value "failed" >/dev/null 2>&1 || true
      fi
    fi
    if [[ -n "${PACKER_STARTED_EPOCH:-}" ]]; then
      local failed_at failed_epoch
      failed_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
      failed_epoch=$(date +%s)
      if [[ -z "${PACKER_FINISHED_EPOCH:-}" ]]; then
        "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".packer.finished_at" --value "$failed_at" >/dev/null 2>&1 || true
        "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".packer.duration_seconds" --json-value "$((failed_epoch - PACKER_STARTED_EPOCH))" >/dev/null 2>&1 || true
      fi
    fi
    "$MANIFEST_HELPER" finalize --file "$MANIFEST_FILE" --status failed >/dev/null 2>&1 || true
  fi
  cleanup
  exit "$status"
}
trap on_exit EXIT

function usage() {
  cat <<'EOF'
Usage: ./build.sh [options]

Options:
  --ci                      Run non-interactively
  --dry-run                 Resolve inputs and show the planned build without invoking Packer
  --preflight               Check live Prism/source-image readiness without invoking Packer
  --stage-source            Import a remote source image into Prism before invoking Packer
  --validate                Run in-guest validation checks after provisioning and fail the build on validation errors
  --validate-artifact       Boot the saved image in a disposable VM and validate it after Packer succeeds
  --manifest                Write a build manifest under manifests/ for live builds
  --rebuild                 Build even when an identical image already exists
  --debug                   Enable PACKER_LOG and interactive Packer debug mode
  --retain-failed-builder   Keep a failed Packer builder VM for troubleshooting without enabling PACKER_LOG
  --ndb-version VERSION     NDB version to build
  --db-type TYPE            Database type to build
  --os NAME                 Operating system name from the support catalog
  --os-version VERSION      Operating system version from the support catalog
  --db-version VERSION      Database version from the support catalog
  --extensions LIST         PostgreSQL extensions to install: none, all-qualified, or comma-separated names
  --source-image-uri URI    Override images.json with an explicit source image URI or local file path
  --source-image-name NAME  Override images.json with the name of an image that already exists in Prism
  --source-image-uuid UUID  Override images.json with the UUID of an image that already exists in Prism
  --customization-profile NAME_OR_PATH
                            Apply an enterprise customization profile
  --no-customizations        Disable NDB_CUSTOMIZATION_PROFILE for this build
  -h, --help                Show this help and exit

Environment:
  NDB_IMAGE_MAX_AGE_DAYS=N     Reuse an identical image only if it is less than N days old (default: 30)
  SKIP_MATRIX_VALIDATION=true  Skip matrix validation (not recommended)
EOF
}

function command_is_available() {
  command -v "$1" >/dev/null 2>&1
}

function require_env_vars() {
  local missing=()
  for var_name in "${REQUIRED_ENV_VARS[@]}"; do
    if [[ -z "${!var_name:-}" ]]; then
      missing+=("$var_name")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    echo "Error: Required environment variables are not set: ${missing[*]}" >&2
    exit 1
  fi
}

function require_commands() {
  local missing=()
  for cmd in "$@"; do
    if ! command_is_available "$cmd"; then
      missing+=("$cmd")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    echo "Error: The following commands are required but not installed: ${missing[*]}" >&2
    exit 1
  fi
}

function ensure_file_exists() {
  local path=$1
  if [[ ! -f "$path" ]]; then
    echo "Error: Required file '${path}' not found." >&2
    exit 1
  fi
}

function validate_catalog() {
  local catalog=$1
  if [[ "${SKIP_MATRIX_VALIDATION:-false}" == "true" ]]; then
    return
  fi
  "${SCRIPT_DIR}/scripts/matrix_validate.sh" "$catalog"
}

function normalize_image_key_part() {
  source_image_normalize_key_part "$1"
}

function image_key_for_os() {
  local os_type=$1
  local os_version=$2

  source_image_key_for_os "$os_type" "$os_version"
}

function resolve_image_source() {
  local image_key=$1
  local images_file=$2

  ensure_file_exists "$images_file"
  source_image_resolve_from_images_json "$images_file" "$image_key"
}

function image_entry_prefetch() {
  local image_key=$1
  local images_file=$2
  jq -r --arg key "$image_key" \
    'if has($key) and (.[$key] | type) == "object" then ((.[$key].prefetch // false) | if . then "true" else "false" end) else "false" end' \
    "$images_file"
}

function image_entry_type() {
  local image_key=$1
  local images_file=$2
  jq -r --arg key "$image_key" 'if has($key) then (.[$key] | type) else "missing" end' "$images_file"
}

function image_entry_field() {
  local image_key=$1
  local images_file=$2
  local field_name=$3
  jq -r --arg key "$image_key" --arg field_name "$field_name" '.[$key][$field_name] // ""' "$images_file"
}

# Everything that determines the content of the image. The Ansible variables
# left out do not reach it: the NDB version and validation flag, paths on this
# machine, and the RHEL registration, which is removed before capture.
function build_inputs_json() {
  local source_kind source_value source_identity ansible_digest packer_digest disk_size_gb boot_type
  local customization_digest="" customization_paths=() path i

  if [[ -n "$SOURCE_IMAGE_UUID_OVERRIDE" ]]; then
    source_kind=prism-uuid source_value=$SOURCE_IMAGE_UUID_OVERRIDE
  elif [[ -n "$SOURCE_IMAGE_NAME_OVERRIDE" ]]; then
    source_kind=prism-name source_value=$SOURCE_IMAGE_NAME_OVERRIDE
  elif [[ "$SOURCE_IMAGE_RESOLUTION_STATUS" != "resolved" ]]; then
    source_kind=unresolved source_value=$SOURCE_IMAGE_REQUIRED_ENV_VAR
  else
    source_kind=uri source_value=$SOURCE_IMAGE_URI
  fi
  source_identity=$(build_key_source_identity "$source_kind" "$source_value") || return 1

  ansible_digest=$(build_key_hash_paths "$SCRIPT_DIR" ansible/ansible.cfg ansible/playbooks ansible/roles) || return 1
  packer_digest=$(build_key_hash_paths "$SCRIPT_DIR" packer/*.hcl packer/http/user-data) || return 1

  if [[ "$CUSTOMIZATION_ENABLED" == "true" ]]; then
    # Without ansible-playbook the profile cannot be read, so its roles and
    # variable files are unknown.
    [[ -s "$CUSTOMIZATION_PATHS_FILE" ]] || return 1
    customization_paths=("$(customization_profile_abs_path)")
    while IFS= read -r path; do
      customization_paths+=("$path")
    done < <(customization_profile_paths '.vars_files + .extra_role_paths')
    for path in customizations/examples/*/roles customizations/local; do
      customization_paths+=("${SCRIPT_DIR}/${path}")
    done
    for path in "${customization_paths[@]}"; do
      [[ -e "$path" ]] || return 1
    done
    for i in "${!customization_paths[@]}"; do
      customization_paths[i]=${customization_paths[i]#"$SCRIPT_DIR"/}
    done
    customization_digest=$(build_key_hash_paths "$SCRIPT_DIR" "${customization_paths[@]}") || return 1
  fi

  disk_size_gb=$(build_key_packer_var vm_disk_size_gb packer/variables.pkr.hcl)
  boot_type=$(build_key_packer_var boot_type packer/variables.pkr.hcl)
  [[ -n "$disk_size_gb" && -n "$boot_type" ]] || return 1

  jq -nc \
    --argjson vars "$ANSIBLE_VARS_JSON" \
    --arg os_type "$OS_TYPE" --arg os_version "$OS_VERSION" \
    --arg source_image "$source_identity" \
    --arg disk_size_gb "$disk_size_gb" \
    --arg boot_type "$boot_type" \
    --arg ansible "$ansible_digest" --arg packer "$packer_digest" \
    --arg customization "$customization_digest" \
    '{
      schema: 1,
      os: {type: $os_type, version: $os_version},
      source_image: $source_image,
      vm: {disk_size_gb: $disk_size_gb, boot_type: $boot_type},
      ansible_vars: ($vars | del(.ndb_version, .validate_build, .customization_repo_root,
        .customization_profile_file, .rhel_subscription_enabled,
        .rhel_subscription_org_id, .rhel_subscription_activation_key)),
      files: {ansible: $ansible, packer: $packer, customization: $customization}
    }'
}

function materialize_source_image() {
  local source_image=$1
  local prefetch=${2:-false}
  local temp_image

  if [[ "$source_image" =~ ^file:// ]]; then
    echo "$source_image"
    return
  fi

  if [[ -f "$source_image" ]]; then
    echo "file://${source_image}"
    return
  fi

  if [[ "$prefetch" == "true" ]]; then
    temp_image=$(mktemp -t ndb-source-image.XXXXXX)
    TEMP_FILES+=("$temp_image")
    echo "--- Downloading source image locally ---" >&2
    # Abort stalled downloads (under 1 KiB/s for 5 minutes) instead of hanging forever;
    # no total time cap so large images on slow lab links still complete.
    curl -fL --connect-timeout 30 --speed-limit 1024 --speed-time 300 -o "$temp_image" "$source_image"
    echo "file://${temp_image}"
    return
  fi

  echo "$source_image"
}

# Single setter for the five packer source-image fields plus the mode/action
# summary pair; dry-run/preflight passes "<not used>"-style display placeholders
# while live builds pass empty strings.
function set_packer_source_fields() {
  PACKER_SOURCE_IMAGE_NAME=$1
  PACKER_SOURCE_IMAGE_UUID=$2
  PACKER_SOURCE_IMAGE_URI=$3
  PACKER_SOURCE_IMAGE_PATH=$4
  SOURCE_IMAGE_MODE=$5
  SOURCE_IMAGE_RUNTIME_ACTION=$6
}

function is_rhel_os_type() {
  case "${1:-}" in
    RHEL|"Red Hat Enterprise Linux (RHEL)") return 0 ;;
    *) return 1 ;;
  esac
}

function slugify() {
  normalize_image_key_part "$1"
}

function resolve_customization_profile() {
  local selection=""
  local candidate=""

  if [[ "$CUSTOMIZATION_NO_CUSTOMIZATIONS" == "true" ]]; then
    CUSTOMIZATION_ENABLED=false
    CUSTOMIZATION_PROFILE_FILE=""
    CUSTOMIZATION_PROFILE_NAME=""
    return 0
  fi

  if [[ -n "$CUSTOMIZATION_PROFILE_ARG" ]]; then
    selection="$CUSTOMIZATION_PROFILE_ARG"
  elif [[ -n "${NDB_CUSTOMIZATION_PROFILE:-}" ]]; then
    selection="$NDB_CUSTOMIZATION_PROFILE"
  else
    CUSTOMIZATION_ENABLED=false
    CUSTOMIZATION_PROFILE_FILE=""
    CUSTOMIZATION_PROFILE_NAME=""
    return 0
  fi

  if [[ -f "$selection" ]]; then
    candidate="$selection"
  elif [[ -f "customizations/profiles/${selection}.yml" ]]; then
    candidate="customizations/profiles/${selection}.yml"
  elif [[ -f "customizations/local/${selection}.yml" ]]; then
    candidate="customizations/local/${selection}.yml"
  elif [[ -f "customizations/local/${selection}" ]]; then
    candidate="customizations/local/${selection}"
  else
    echo "Error: customization profile not found: ${selection}" >&2
    echo "Looked for a direct path, customizations/profiles/${selection}.yml, and customizations/local/${selection}.yml." >&2
    exit 1
  fi

  CUSTOMIZATION_ENABLED=true
  CUSTOMIZATION_PROFILE_FILE="$candidate"
  CUSTOMIZATION_PROFILE_NAME="${selection%.yml}"
}

function customization_profile_abs_path() {
  if [[ "$CUSTOMIZATION_PROFILE_FILE" = /* ]]; then
    printf '%s\n' "$CUSTOMIZATION_PROFILE_FILE"
  else
    printf '%s\n' "${SCRIPT_DIR}/${CUSTOMIZATION_PROFILE_FILE}"
  fi
}

# Read the paths a profile refers to into CUSTOMIZATION_PATHS_FILE. Leaves it
# empty when there is no profile or no ansible-playbook to read it with.
function load_customization_profile_paths() {
  local extract_playbook

  if [[ "$CUSTOMIZATION_ENABLED" != "true" ]] || ! command_is_available ansible-playbook; then
    return 0
  fi

  CUSTOMIZATION_PATHS_FILE=$(mktemp -t ndb-customization-paths.XXXXXX.json)
  extract_playbook=$(mktemp -t ndb-customization-paths.XXXXXX.yml)
  TEMP_FILES+=("$CUSTOMIZATION_PATHS_FILE" "$extract_playbook")

  cat > "$extract_playbook" <<'YAML'
- name: Extract customization profile paths
  hosts: localhost
  gather_facts: false
  tasks:
    - name: Load customization profile
      ansible.builtin.include_vars:
        file: "{{ customization_profile_file }}"
        name: customization_profile

    - name: Write the paths the profile refers to
      ansible.builtin.copy:
        dest: "{{ customization_paths_file }}"
        mode: "0600"
        content: >-
          {{ {'extra_role_paths': customization_profile.extra_role_paths | default([]),
              'vars_files': customization_profile.vars_files | default([])} | to_json }}
      delegate_to: localhost
YAML

  ANSIBLE_CONFIG="${SCRIPT_DIR}/ansible/ansible.cfg" \
  ansible-playbook \
    -i localhost, \
    -c local \
    -e "customization_profile_file=$(customization_profile_abs_path)" \
    -e "customization_paths_file=${CUSTOMIZATION_PATHS_FILE}" \
    "$extract_playbook" >/dev/null
}

# customization_profile_paths JQ_EXPRESSION: print absolute paths, one per line.
function customization_profile_paths() {
  [[ -s "$CUSTOMIZATION_PATHS_FILE" ]] || return 0
  jq -r --arg root "$SCRIPT_DIR" \
    "($1)"' | .[] | tostring | if startswith("/") then . else $root + "/" + . end' \
    "$CUSTOMIZATION_PATHS_FILE"
}

function customization_roles_path_env() {
  local role_paths=()
  local extra_role_path
  local IFS

  if [[ "$CUSTOMIZATION_ENABLED" != "true" ]]; then
    printf ''
    return
  fi

  role_paths=(
    "${SCRIPT_DIR}/ansible/roles"
    "${SCRIPT_DIR}/customizations/examples/internal-ca/roles"
    "${SCRIPT_DIR}/customizations/examples/monitoring-agent/roles"
    "${SCRIPT_DIR}/customizations/examples/os-hardening/roles"
    "${SCRIPT_DIR}/customizations/examples/enterprise-validation/roles"
    "${SCRIPT_DIR}/customizations/local"
  )

  while IFS= read -r extra_role_path; do
    [[ -n "$extra_role_path" ]] && role_paths+=("$extra_role_path")
  done < <(customization_profile_paths .extra_role_paths)

  IFS=:
  printf 'ANSIBLE_ROLES_PATH=%s' "${role_paths[*]}"
}

function generate_ansible_vars_json() {
  local ndb_version=$1
  local db_version=$2
  local extensions_json=$3
  local db_type=$4
  local validate_build=$5
  local provisioning_role=$6
  local mongodb_edition=$7
  local mongodb_deployments_json=$8
  local customization_enabled=$9
  local customization_profile_name=${10}
  local customization_profile_file=${11}
  local customization_repo_root=${12}
  local qualified_extensions_json="${13:-}"
  local postgres_ha_components_json="${14:-}"
  local postgres_qualified_version_range="${15:-}"
  local postgres_package_version_prefix="${16:-}"
  local postgres_package_use_archive="${17:-false}"
  local rhel_subscription_enabled=false
  local rhel_subscription_org_id=""
  local rhel_subscription_activation_key=""

  if [[ -z "$qualified_extensions_json" ]]; then
    qualified_extensions_json="[]"
  fi

  if [[ -z "$postgres_ha_components_json" ]]; then
    postgres_ha_components_json="{}"
  fi

  if is_rhel_os_type "${OS_TYPE:-}" && [[ -n "${NDB_RHEL_ORGID:-}" && -n "${NDB_RHEL_ACTIVATIONKEY:-}" ]]; then
    rhel_subscription_enabled=true
    rhel_subscription_org_id="${NDB_RHEL_ORGID:-}"
    rhel_subscription_activation_key="${NDB_RHEL_ACTIVATIONKEY:-}"
  fi

  jq -nc \
    --arg db_version "$db_version" \
    --arg db_type "$db_type" \
    --arg ndb_version "$ndb_version" \
    --arg provisioning_role "$provisioning_role" \
    --arg mongodb_edition "$mongodb_edition" \
    --arg customization_profile_name "$customization_profile_name" \
    --arg customization_profile_file "$customization_profile_file" \
    --arg customization_repo_root "$customization_repo_root" \
    --arg postgres_qualified_version_range "$postgres_qualified_version_range" \
    --arg postgres_package_version_prefix "$postgres_package_version_prefix" \
    --arg rhel_subscription_org_id "$rhel_subscription_org_id" \
    --arg rhel_subscription_activation_key "$rhel_subscription_activation_key" \
    --argjson validate_build "$validate_build" \
    --argjson postgres_extensions "${extensions_json:-[]}" \
    --argjson qualified_extensions "$qualified_extensions_json" \
    --argjson postgres_ha_components "$postgres_ha_components_json" \
    --argjson postgres_package_use_archive "$postgres_package_use_archive" \
    --argjson mongodb_deployments "${mongodb_deployments_json:-[]}" \
    --argjson customization_enabled "$customization_enabled" \
    --argjson rhel_subscription_enabled "$rhel_subscription_enabled" \
    '{
      db_version: $db_version,
      db_type: $db_type,
      ndb_version: $ndb_version,
      provisioning_role: $provisioning_role,
      validate_build: $validate_build,
      postgres_extensions: $postgres_extensions,
      selected_extensions: $postgres_extensions,
      qualified_extensions: $qualified_extensions,
      postgres_ha_components: $postgres_ha_components,
      postgres_qualified_version_range: $postgres_qualified_version_range,
      postgres_package_version_prefix: $postgres_package_version_prefix,
      postgres_package_use_archive: $postgres_package_use_archive,
      mongodb_edition: $mongodb_edition,
      mongodb_deployments: $mongodb_deployments,
      customization_enabled: $customization_enabled,
      customization_profile_name: $customization_profile_name,
      customization_profile_file: $customization_profile_file,
      customization_repo_root: $customization_repo_root,
      rhel_subscription_enabled: $rhel_subscription_enabled,
      rhel_subscription_org_id: $rhel_subscription_org_id,
      rhel_subscription_activation_key: $rhel_subscription_activation_key
    }'
}

function write_ansible_vars_file() {
  local ansible_vars_json=$1
  local vars_file
  vars_file=$(mktemp -t ndb-ansible-vars.XXXXXX.json)
  printf '%s\n' "$ansible_vars_json" > "$vars_file"
  TEMP_FILES+=("$vars_file")
  echo "$vars_file"
}

function run_customization_preflight() {
  local preflight_playbook
  local profile_file_path
  local roles_path

  if [[ "$CUSTOMIZATION_ENABLED" != "true" ]]; then
    return 0
  fi

  preflight_playbook="${SCRIPT_DIR}/ansible/playbooks/customization_preflight.yml"
  profile_file_path=$(customization_profile_abs_path)
  roles_path="${ANSIBLE_ROLES_PATH_ENV#ANSIBLE_ROLES_PATH=}"
  CUSTOMIZATION_SUMMARY_FILE=$(mktemp -t ndb-customization-summary.XXXXXX.json)
  TEMP_FILES+=("$CUSTOMIZATION_SUMMARY_FILE")

  ANSIBLE_ROLES_PATH="$roles_path" \
  ANSIBLE_CONFIG="${SCRIPT_DIR}/ansible/ansible.cfg" \
  ansible-playbook \
    -i localhost, \
    -c local \
    -e "customization_enabled=true" \
    -e "customization_profile_file=${profile_file_path}" \
    -e "customization_profile_name=${CUSTOMIZATION_PROFILE_NAME}" \
    -e "customization_repo_root=${SCRIPT_DIR}" \
    -e "customization_summary_file=${CUSTOMIZATION_SUMMARY_FILE}" \
    "$preflight_playbook"
}

function customization_manifest_json() {
  if [[ "$CUSTOMIZATION_ENABLED" != "true" ]]; then
    jq -nc '{enabled:false, profile:null, profile_file:null, phases:{}, validation:"not-requested"}'
    return
  fi

  if [[ -z "${CUSTOMIZATION_SUMMARY_FILE:-}" || ! -s "$CUSTOMIZATION_SUMMARY_FILE" ]]; then
    jq -nc \
      --arg profile "$CUSTOMIZATION_PROFILE_NAME" \
      --arg profile_file "$(customization_profile_abs_path)" \
      '{enabled:true, profile:$profile, profile_file:$profile_file, phases:{}, validation:"not-requested"}'
    return
  fi

  jq -c '.' "$CUSTOMIZATION_SUMMARY_FILE"
}

function print_dry_run_summary() {
  local live_ready=true
  local missing_items=()
  local config_pretty
  local ansible_vars_pretty
  local rhel_activation_ready=false

  if [[ -n "${NDB_RHEL_ORGID:-}" && -n "${NDB_RHEL_ACTIVATIONKEY:-}" ]]; then
    rhel_activation_ready=true
  fi

  for cmd in "${LIVE_REQUIRED_COMMANDS[@]}"; do
    if ! command_is_available "$cmd"; then
      live_ready=false
      missing_items+=("command: ${cmd}")
    fi
  done
  if [[ "$VALIDATE_ARTIFACT" == "true" ]]; then
    for cmd in ssh ansible-playbook base64; do
      if ! command_is_available "$cmd"; then
        live_ready=false
        missing_items+=("command: ${cmd}")
      fi
    done
  fi
  if [[ "$CUSTOMIZATION_ENABLED" == "true" && "$VALIDATE_ARTIFACT" != "true" ]]; then
    if ! command_is_available ansible-playbook; then
      live_ready=false
      missing_items+=("command: ansible-playbook")
    fi
  fi

  for var_name in "${REQUIRED_ENV_VARS[@]}"; do
    if [[ -z "${!var_name:-}" ]]; then
      live_ready=false
      missing_items+=("env var: ${var_name}")
    fi
  done

  if [[ ! -f "$PUBLIC_KEY_PATH" ]]; then
    live_ready=false
    missing_items+=("file: ${PUBLIC_KEY_PATH}")
  fi

  if [[ "$SOURCE_IMAGE_RESOLUTION_STATUS" == "missing-env" ]]; then
    live_ready=false
    missing_items+=("env var: ${SOURCE_IMAGE_REQUIRED_ENV_VAR} (source image for ${IMAGE_KEY})")
  fi

  config_pretty=$(printf '%s\n' "$CONFIG" | jq '.')
  ansible_vars_pretty=$(printf '%s\n' "$ANSIBLE_VARS_JSON" | jq '
    if (.rhel_subscription_org_id // "") != "" then
      .rhel_subscription_org_id = "<set>"
    else
      .
    end
    | if (.rhel_subscription_activation_key // "") != "" then
      .rhel_subscription_activation_key = "<redacted>"
    else
      .
    end
  ')

  cat <<EOF
=== NDB Build Dry Run ===
Mode: ${MODE}
Debug: ${DEBUG}
Validate after provisioning: ${VALIDATE_BUILD}
Validate saved artifact: ${VALIDATE_ARTIFACT}
Ready for live build: $( [[ "$live_ready" == "true" ]] && echo "yes" || echo "no" )

Selection:
  NDB version: ${NDB_VERSION}
  Engine: ${ENGINE_NAME:-$DB_TYPE}
  DB type: ${DB_TYPE}
  DB version: ${DB_VERSION}
  OS: ${OS_TYPE} ${OS_VERSION}
  Provisioning role: ${PROVISIONING_ROLE}
  Qualified PostgreSQL extensions: $(jq -r 'if length > 0 then join(", ") else "none" end' <<<"$POSTGRES_QUALIFIED_EXTENSIONS_JSON")
  Selected PostgreSQL extensions: $(jq -r 'if length > 0 then join(", ") else "none" end' <<<"$POSTGRES_SELECTED_EXTENSIONS_JSON")
  Qualified PostgreSQL version range: ${POSTGRES_QUALIFIED_VERSION_RANGE:-not specified}
  PostgreSQL package pin: ${POSTGRES_PACKAGE_VERSION_PREFIX:-latest available}
  PostgreSQL archive repo for pin: $( [[ "$POSTGRES_PACKAGE_USE_ARCHIVE" == "true" ]] && echo "yes" || echo "no" )

Resolved files:
  Support catalog: ${CATALOG_FILE}
  Ansible playbook: ${ANSIBLE_SITE_PLAYBOOK}
  Ansible config: ${ANSIBLE_CFG_PATH}
  SSH public key: ${PUBLIC_KEY_PATH} ($( [[ -f "$PUBLIC_KEY_PATH" ]] && echo "present" || echo "missing" ))

Source image:
  Images file: ${IMAGES_FILE}
  Image key: ${IMAGE_KEY:-<override>}
  Override provided: $( [[ -n "$SOURCE_IMAGE_URI_OVERRIDE" || -n "$SOURCE_IMAGE_NAME_OVERRIDE" || -n "$SOURCE_IMAGE_UUID_OVERRIDE" ]] && echo "yes" || echo "no" )
  Resolution status: ${SOURCE_IMAGE_RESOLUTION_STATUS}
  Raw source image input: ${SOURCE_IMAGE_RAW_DISPLAY}
  Prefetch before packer: ${PREFETCH_SOURCE_IMAGE}
  Source image mode: ${SOURCE_IMAGE_MODE}
  Effective packer source_image_name: ${PACKER_SOURCE_IMAGE_NAME}
  Effective packer source_image_uuid: ${PACKER_SOURCE_IMAGE_UUID}
  Effective packer source_image_uri: ${PACKER_SOURCE_IMAGE_URI}
  Effective packer source_image_path: ${PACKER_SOURCE_IMAGE_PATH}
  Runtime action: ${SOURCE_IMAGE_RUNTIME_ACTION}

Customization profile:
  Enabled: ${CUSTOMIZATION_ENABLED}
  Profile name: ${CUSTOMIZATION_PROFILE_NAME:-none}
  Profile file: ${CUSTOMIZATION_PROFILE_FILE:-none}
  Default from NDB_CUSTOMIZATION_PROFILE: $( [[ -n "${NDB_CUSTOMIZATION_PROFILE:-}" ]] && echo "yes" || echo "no" )
  Explicitly disabled: ${CUSTOMIZATION_NO_CUSTOMIZATIONS}

RHEL subscription activation:
  Activation key pair: $( [[ "$rhel_activation_ready" == "true" ]] && echo "present" || echo "missing" )
  NDB_RHEL_ORGID=$( [[ -n "${NDB_RHEL_ORGID:-}" ]] && echo "present" || echo "missing" )
  NDB_RHEL_ACTIVATIONKEY=$( [[ -n "${NDB_RHEL_ACTIVATIONKEY:-}" ]] && echo "present" || echo "missing" )
EOF

  if [[ -n "${SOURCE_IMAGE_REQUIRED_ENV_VAR:-}" ]]; then
    printf '  Source image env var: %s (%s)\n' \
      "$SOURCE_IMAGE_REQUIRED_ENV_VAR" \
      "$( [[ -n "${!SOURCE_IMAGE_REQUIRED_ENV_VAR:-}" ]] && echo "present" || echo "missing" )"
  fi

  if [[ -n "${SOURCE_IMAGE_DESCRIPTION:-}" ]]; then
    printf '  Source image note: %s\n' "$SOURCE_IMAGE_DESCRIPTION"
  fi

  cat <<EOF

Image reuse:
  Build key: ${BUILD_KEY:-unavailable}
  NDB versions sharing this image: $(jq -r 'join(", ")' <<<"$IMAGE_NDB_VERSIONS_JSON")
  Plan: ${REUSE_PLAN}

Generated identifiers:
  Image name: ${IMAGE_NAME}
  Image variant suffix: ${POSTGRES_IMAGE_NAME_SUFFIX:-none}
  VM name: ${VM_NAME}

Generated Ansible vars:
${ansible_vars_pretty}

Selected matrix entry:
${config_pretty}

Packer variable preview:
  ansible_site_playbook=${ANSIBLE_SITE_PLAYBOOK}
  ansible_config_path=${ANSIBLE_CONFIG_PATH}
  ansible_roles_path_env=${ANSIBLE_ROLES_PATH_ENV:-default ansible.cfg roles_path}
  ansible_extra_vars_file=<temporary file created at runtime>
  ndb_versions=$(jq -r 'join(", ")' <<<"$IMAGE_NDB_VERSIONS_JSON")
  os_type=${OS_TYPE}
  os_version=${OS_VERSION}
  db_type=${DB_TYPE}
  db_version=${DB_VERSION}
  source_image_name=${PACKER_SOURCE_IMAGE_NAME}
  source_image_uuid=${PACKER_SOURCE_IMAGE_UUID}
  source_image_uri=${PACKER_SOURCE_IMAGE_URI}
  source_image_path=${PACKER_SOURCE_IMAGE_PATH}
  image_name=${IMAGE_NAME}
  vm_name=${VM_NAME}
  ssh_public_key=<contents of ${PUBLIC_KEY_PATH}>

Environment prerequisite status:
EOF

  for var_name in "${REQUIRED_ENV_VARS[@]}"; do
    printf '  %s=%s\n' "$var_name" "$( [[ -n "${!var_name:-}" ]] && echo "present" || echo "missing" )"
  done
  printf '  %s=%s\n' "NDB_RHEL_ORGID" "$( [[ -n "${NDB_RHEL_ORGID:-}" ]] && echo "present" || echo "missing" )"
  printf '  %s=%s\n' "NDB_RHEL_ACTIVATIONKEY" "$( [[ -n "${NDB_RHEL_ACTIVATIONKEY:-}" ]] && echo "present" || echo "missing" )"

  printf '\nCommand prerequisite status:\n'
  for cmd in "${COMMON_REQUIRED_COMMANDS[@]}" "${LIVE_REQUIRED_COMMANDS[@]}"; do
    printf '  %s=%s\n' "$cmd" "$( command_is_available "$cmd" && echo "present" || echo "missing" )"
  done
  if [[ "$VALIDATE_ARTIFACT" == "true" ]]; then
    for cmd in ssh ansible-playbook base64; do
      printf '  %s=%s\n' "$cmd" "$( command_is_available "$cmd" && echo "present" || echo "missing" )"
    done
  fi
  if [[ "$CUSTOMIZATION_ENABLED" == "true" && "$VALIDATE_ARTIFACT" != "true" ]]; then
    printf '  %s=%s\n' "ansible-playbook" "$( command_is_available ansible-playbook && echo "present" || echo "missing" )"
  fi

  if (( ${#missing_items[@]} > 0 )); then
    printf '\nMissing live-build prerequisites:\n'
    for item in "${missing_items[@]}"; do
      printf '  - %s\n' "$item"
    done
  fi
}

function select_from_list() {
  local item_type=$1
  shift
  local items=("$@")

  if (( ${#items[@]} == 0 )); then
    echo "Error: No ${item_type}s available for selection." >&2
    exit 1
  fi

  echo "Available ${item_type}s:" >&2
  select item in "${items[@]}"; do
    if [[ -n "$item" ]]; then
      echo "$item"
      break
    else
      echo "Invalid selection. Please try again." >&2
    fi
  done
}

MODE="interactive"
DEBUG=false
RETAIN_FAILED_BUILDER=false
DRY_RUN=false
PREFLIGHT_ONLY=false
STAGE_SOURCE=false
VALIDATE_BUILD=false
VALIDATE_ARTIFACT=false
WRITE_MANIFEST=false
REBUILD=false
IMAGE_MAX_AGE_DAYS="${NDB_IMAGE_MAX_AGE_DAYS:-30}"
MANIFEST_FILE=""
MANIFEST_FINALIZED=false
CUSTOMIZATION_PROFILE_ARG=""
CUSTOMIZATION_PROFILE_FILE=""
CUSTOMIZATION_PROFILE_NAME=""
CUSTOMIZATION_ENABLED=false
CUSTOMIZATION_NO_CUSTOMIZATIONS=false
CUSTOMIZATION_SUMMARY_FILE=""
CUSTOMIZATION_PATHS_FILE=""
POSTGRES_EXTENSIONS_SELECTION="none"
POSTGRES_SELECTED_EXTENSIONS_JSON="[]"
POSTGRES_QUALIFIED_EXTENSIONS_JSON="[]"
POSTGRES_EXTENSION_WARNINGS_JSON="[]"
POSTGRES_ALL_QUALIFIED_SKIPPED_JSON="[]"

declare NDB_VERSION=""
declare OS_TYPE=""
declare OS_VERSION=""
declare DB_VERSION=""
declare DB_TYPE=""
declare SOURCE_IMAGE_URI_OVERRIDE=""
declare SOURCE_IMAGE_NAME_OVERRIDE=""
declare SOURCE_IMAGE_UUID_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --validate)
      VALIDATE_BUILD=true
      ;;
    --validate-artifact)
      VALIDATE_ARTIFACT=true
      ;;
    --manifest)
      WRITE_MANIFEST=true
      ;;
    --rebuild)
      REBUILD=true
      ;;
    --dry-run)
      DRY_RUN=true
      ;;
    --preflight)
      PREFLIGHT_ONLY=true
      ;;
    --stage-source)
      STAGE_SOURCE=true
      ;;
    --debug)
      export PACKER_LOG=1
      DEBUG=true
      ;;
    --retain-failed-builder)
      RETAIN_FAILED_BUILDER=true
      ;;
    --ci)
      MODE="ci"
      ;;
    --ndb-version)
      require_option_value "$1" "$#"
      NDB_VERSION="$2"
      shift
      ;;
    --os)
      require_option_value "$1" "$#"
      OS_TYPE="$2"
      shift
      ;;
    --os-version)
      require_option_value "$1" "$#"
      OS_VERSION="$2"
      shift
      ;;
    --db-version)
      require_option_value "$1" "$#"
      DB_VERSION="$2"
      shift
      ;;
    --db-type)
      require_option_value "$1" "$#"
      DB_TYPE="$2"
      shift
      ;;
    --extensions)
      require_option_value "$1" "$#"
      POSTGRES_EXTENSIONS_SELECTION="$2"
      shift
      ;;
    --source-image-uri)
      require_option_value "$1" "$#"
      SOURCE_IMAGE_URI_OVERRIDE="$2"
      shift
      ;;
    --source-image-name)
      require_option_value "$1" "$#"
      SOURCE_IMAGE_NAME_OVERRIDE="$2"
      shift
      ;;
    --source-image-uuid)
      require_option_value "$1" "$#"
      SOURCE_IMAGE_UUID_OVERRIDE="$2"
      shift
      ;;
    --customization-profile)
      require_option_value "$1" "$#"
      CUSTOMIZATION_PROFILE_ARG="$2"
      shift
      ;;
    --no-customizations)
      CUSTOMIZATION_NO_CUSTOMIZATIONS=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown parameter: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

resolve_customization_profile

require_commands "${COMMON_REQUIRED_COMMANDS[@]}"

if [[ "$DRY_RUN" != "true" ]]; then
  require_env_vars
  if [[ "$CUSTOMIZATION_ENABLED" == "true" ]]; then
    require_commands "ansible-playbook"
  fi
  if [[ "$PREFLIGHT_ONLY" == "true" ]]; then
    require_commands "curl"
  else
    require_commands "${LIVE_REQUIRED_COMMANDS[@]}"
    if [[ "$VALIDATE_ARTIFACT" == "true" ]]; then
      require_commands "ssh" "ansible-playbook" "base64"
    fi
  fi
fi

PUBLIC_KEY_PATH="packer/id_rsa.pub"
if [[ "$DRY_RUN" != "true" && "$PREFLIGHT_ONLY" != "true" ]]; then
  ensure_file_exists "$PUBLIC_KEY_PATH"
fi

if ! [[ "$IMAGE_MAX_AGE_DAYS" =~ ^[0-9]+$ ]]; then
  echo "Error: NDB_IMAGE_MAX_AGE_DAYS must be a whole number of days, got: ${IMAGE_MAX_AGE_DAYS}" >&2
  exit 1
fi

CATALOG_FILE="ndb/catalog.json"
ensure_file_exists "$CATALOG_FILE"
validate_catalog "$CATALOG_FILE"

if [[ "$MODE" == "ci" ]]; then
  if [[ -z "$NDB_VERSION" || -z "$OS_TYPE" || -z "$OS_VERSION" || -z "$DB_VERSION" || -z "$DB_TYPE" ]]; then
    echo "Error: --ci mode requires --ndb-version, --db-type, --os, --os-version, and --db-version." >&2
    exit 1
  fi
else
  NDB_VERSIONS=()
  while IFS= read -r line; do
    NDB_VERSIONS+=("$line")
  done < <(catalog_versions "$CATALOG_FILE")

  if [[ -z "$NDB_VERSION" ]]; then
    NDB_VERSION=$(select_from_list "NDB Version" "${NDB_VERSIONS[@]}")
  fi
fi

ANSIBLE_SITE_PLAYBOOK="ansible/playbooks/site.yml"
ensure_file_exists "$ANSIBLE_SITE_PLAYBOOK"
ANSIBLE_CFG_PATH="ansible/ansible.cfg"
ensure_file_exists "$ANSIBLE_CFG_PATH"
ANSIBLE_CONFIG_PATH="ANSIBLE_CONFIG=${ANSIBLE_CFG_PATH}"
load_customization_profile_paths
ANSIBLE_ROLES_PATH_ENV=$(customization_roles_path_env)

catalog_require_version "$CATALOG_FILE" "$NDB_VERSION" || exit 1
MATRIX_ROWS=$(catalog_rows "$CATALOG_FILE" "$NDB_VERSION")

if [[ "$MODE" != "ci" ]]; then
  if [[ -z "$DB_TYPE" ]]; then
    DB_TYPES=()
    while IFS= read -r line; do
      DB_TYPES+=("$line")
    done < <(jq -r '.[] | select((.provisioning_role // "postgresql") != "metadata") | .db_type' <<<"$MATRIX_ROWS" | sort -u)
    DB_TYPE=$(select_from_list "Database Type" "${DB_TYPES[@]}")
  fi

  if [[ -z "$OS_TYPE" ]]; then
    OS_TYPES=()
    while IFS= read -r line; do
      OS_TYPES+=("$line")
    done < <(jq -r --arg type "$DB_TYPE" '.[] | select(.db_type == $type and (.provisioning_role // "postgresql") != "metadata") | .os_type' <<<"$MATRIX_ROWS" | sort -u)
    OS_TYPE=$(select_from_list "OS" "${OS_TYPES[@]}")
  fi

  if [[ -z "$OS_VERSION" ]]; then
    OS_VERSIONS=()
    while IFS= read -r line; do
      OS_VERSIONS+=("$line")
    done < <(jq -r --arg type "$DB_TYPE" --arg os "$OS_TYPE" '.[] | select(.db_type == $type and .os_type == $os and (.provisioning_role // "postgresql") != "metadata") | .os_version' <<<"$MATRIX_ROWS" | sort -u)
    OS_VERSION=$(select_from_list "OS Version" "${OS_VERSIONS[@]}")
  fi

  if [[ -z "$DB_VERSION" ]]; then
    DB_VERSIONS=()
    while IFS= read -r line; do
      DB_VERSIONS+=("$line")
    done < <(jq -r --arg type "$DB_TYPE" --arg os "$OS_TYPE" --arg os_ver "$OS_VERSION" '.[] | select(.db_type == $type and .os_type == $os and .os_version == $os_ver and (.provisioning_role // "postgresql") != "metadata") | .db_version' <<<"$MATRIX_ROWS" | sort -u)
    DB_VERSION=$(select_from_list "DB Version" "${DB_VERSIONS[@]}")
  fi
fi

CONFIG=$(jq -ce --arg db_type "$DB_TYPE" --arg os "$OS_TYPE" --arg os_ver "$OS_VERSION" --arg db_ver "$DB_VERSION" \
  'first(.[] | select(.db_type == $db_type and .os_type == $os and .os_version == $os_ver and .db_version == $db_ver))' \
  <<<"$MATRIX_ROWS") || CONFIG=""

if [[ -z "$CONFIG" ]]; then
  echo "Error: No matching configuration found in ${CATALOG_FILE} for the specified parameters." >&2
  exit 1
fi

ENGINE_NAME=$(echo "$CONFIG" | jq -r '.engine // ""')
PROVISIONING_ROLE=$(echo "$CONFIG" | jq -r '.provisioning_role // "postgresql"')
POSTGRES_QUALIFIED_EXTENSIONS_JSON=$(echo "$CONFIG" | jq -c '.qualified_extensions // []')
POSTGRES_HA_COMPONENTS_JSON=$(echo "$CONFIG" | jq -c '.ha_components // {}')
POSTGRES_QUALIFIED_VERSION_RANGE=$(echo "$CONFIG" | jq -r '.postgres_qualified_version_range // ""')
POSTGRES_PACKAGE_VERSION_PREFIX=$(echo "$CONFIG" | jq -r '.postgres_package_version_prefix // ""')
POSTGRES_PACKAGE_USE_ARCHIVE=$(echo "$CONFIG" | jq -r '.postgres_package_use_archive // false')

if [[ "$PROVISIONING_ROLE" != "postgresql" && "$POSTGRES_EXTENSIONS_SELECTION" != "none" ]]; then
  echo "Error: --extensions is only valid for PostgreSQL builds." >&2
  exit 1
fi

POSTGRES_SELECTED_EXTENSIONS_JSON=$(postgres_extensions_resolve_selection_json "$POSTGRES_EXTENSIONS_SELECTION" "$POSTGRES_QUALIFIED_EXTENSIONS_JSON")
POSTGRES_UNKNOWN_EXTENSIONS_JSON=$(postgres_extensions_unknown_json "$POSTGRES_SELECTED_EXTENSIONS_JSON")
if [[ "$(jq 'length' <<<"$POSTGRES_UNKNOWN_EXTENSIONS_JSON")" -gt 0 ]]; then
  echo "Error: Unknown or not installable PostgreSQL extensions: $(jq -r 'join(", ")' <<<"$POSTGRES_UNKNOWN_EXTENSIONS_JSON")" >&2
  exit 1
fi

POSTGRES_EXTENSION_WARNINGS_JSON=$(postgres_extensions_not_qualified_json "$POSTGRES_SELECTED_EXTENSIONS_JSON" "$POSTGRES_QUALIFIED_EXTENSIONS_JSON")
if [[ "$(jq 'length' <<<"$POSTGRES_EXTENSION_WARNINGS_JSON")" -gt 0 ]]; then
  while IFS= read -r extension_name; do
    echo "Warning: Extension ${extension_name} is installable by this tool, but is not release-note-qualified for this matrix row." >&2
  done < <(jq -r '.[]' <<<"$POSTGRES_EXTENSION_WARNINGS_JSON")
fi

if [[ "$POSTGRES_EXTENSIONS_SELECTION" == "all-qualified" ]]; then
  POSTGRES_ALL_QUALIFIED_SKIPPED_JSON=$(postgres_extensions_all_qualified_skipped_json "$POSTGRES_QUALIFIED_EXTENSIONS_JSON")
  if [[ "$(jq 'length' <<<"$POSTGRES_ALL_QUALIFIED_SKIPPED_JSON")" -gt 0 ]]; then
    echo "Warning: Some release-note-qualified extensions are not installable by this tool yet and were skipped: $(jq -r 'join(", ")' <<<"$POSTGRES_ALL_QUALIFIED_SKIPPED_JSON")" >&2
  fi
fi

MONGODB_EDITION=$(echo "$CONFIG" | jq -r '.mongodb_edition // "community"')
MONGODB_DEPLOYMENTS_JSON=$(echo "$CONFIG" | jq -c '.deployment // []')
ANSIBLE_VARS_JSON=$(generate_ansible_vars_json "$NDB_VERSION" "$DB_VERSION" "$POSTGRES_SELECTED_EXTENSIONS_JSON" "$DB_TYPE" "$VALIDATE_BUILD" "$PROVISIONING_ROLE" "$MONGODB_EDITION" "$MONGODB_DEPLOYMENTS_JSON" "$CUSTOMIZATION_ENABLED" "$CUSTOMIZATION_PROFILE_NAME" "$CUSTOMIZATION_PROFILE_FILE" "$SCRIPT_DIR" "$POSTGRES_QUALIFIED_EXTENSIONS_JSON" "$POSTGRES_HA_COMPONENTS_JSON" "$POSTGRES_QUALIFIED_VERSION_RANGE" "$POSTGRES_PACKAGE_VERSION_PREFIX" "$POSTGRES_PACKAGE_USE_ARCHIVE")
case "$PROVISIONING_ROLE" in
  postgresql|mongodb)
    ;;
  metadata)
    echo "Selected configuration (${ENGINE_NAME:-$DB_TYPE} on ${OS_TYPE} ${OS_VERSION}) is metadata-only." >&2
    exit 1
    ;;
  *)
    echo "Selected configuration (${ENGINE_NAME:-$DB_TYPE} on ${OS_TYPE} ${OS_VERSION}) uses unsupported provisioning role: ${PROVISIONING_ROLE}" >&2
    exit 1
    ;;
esac
# --- Get Source Image URI ---
IMAGES_FILE="images.json"
SOURCE_IMAGE_RESOLUTION_STATUS="resolved"
SOURCE_IMAGE_REQUIRED_ENV_VAR=""
SOURCE_IMAGE_DESCRIPTION=""
SOURCE_IMAGE_RAW_DISPLAY=""
PACKER_SOURCE_IMAGE_NAME=""
PACKER_SOURCE_IMAGE_UUID=""
PACKER_SOURCE_IMAGE_URI=""
PACKER_SOURCE_IMAGE_PATH=""
SOURCE_IMAGE_MODE=""
if [[ -n "$SOURCE_IMAGE_UUID_OVERRIDE" ]]; then
  PREFETCH_SOURCE_IMAGE=false
  SOURCE_IMAGE_RAW_DISPLAY="$SOURCE_IMAGE_UUID_OVERRIDE"
elif [[ -n "$SOURCE_IMAGE_NAME_OVERRIDE" ]]; then
  PREFETCH_SOURCE_IMAGE=false
  SOURCE_IMAGE_RAW_DISPLAY="$SOURCE_IMAGE_NAME_OVERRIDE"
elif [[ -n "$SOURCE_IMAGE_URI_OVERRIDE" ]]; then
  SOURCE_IMAGE_URI="$SOURCE_IMAGE_URI_OVERRIDE"
  PREFETCH_SOURCE_IMAGE=false
  SOURCE_IMAGE_RAW_DISPLAY="$SOURCE_IMAGE_URI_OVERRIDE"
else
  IMAGE_KEY=$(image_key_for_os "$OS_TYPE" "$OS_VERSION")
  PREFETCH_SOURCE_IMAGE=$(image_entry_prefetch "$IMAGE_KEY" "$IMAGES_FILE")
  IMAGE_ENTRY_TYPE=$(image_entry_type "$IMAGE_KEY" "$IMAGES_FILE")

  if [[ ( "$DRY_RUN" == "true" || "$PREFLIGHT_ONLY" == "true" ) && "$IMAGE_ENTRY_TYPE" == "object" ]]; then
    SOURCE_IMAGE_REQUIRED_ENV_VAR=$(image_entry_field "$IMAGE_KEY" "$IMAGES_FILE" "env_var")
    SOURCE_IMAGE_DESCRIPTION=$(image_entry_field "$IMAGE_KEY" "$IMAGES_FILE" "description")
    SOURCE_IMAGE_URI="${!SOURCE_IMAGE_REQUIRED_ENV_VAR:-}"

    if [[ -z "$SOURCE_IMAGE_URI" ]]; then
      SOURCE_IMAGE_RESOLUTION_STATUS="missing-env"
      SOURCE_IMAGE_RAW_DISPLAY="<set ${SOURCE_IMAGE_REQUIRED_ENV_VAR}>"
    else
      SOURCE_IMAGE_RAW_DISPLAY="$SOURCE_IMAGE_URI"
    fi
  else
    SOURCE_IMAGE_URI=$(resolve_image_source "$IMAGE_KEY" "$IMAGES_FILE")
    SOURCE_IMAGE_RAW_DISPLAY="$SOURCE_IMAGE_URI"
  fi
fi

if is_rhel_os_type "$OS_TYPE"; then
  PREFETCH_SOURCE_IMAGE=true
fi

# --- Reuse an identical image when there is one ---
IMAGE_NDB_VERSIONS_JSON=$(catalog_rows "$CATALOG_FILE" | jq -c --argjson row "$CONFIG" "$CATALOG_IMAGE_SPEC_JQ"'
  [.[] | select(image_spec == ($row | image_spec)) | .ndb_version]')
BUILD_KEY=""
BUILD_KEY_SHORT="nokey"
if BUILD_INPUTS_JSON=$(build_inputs_json) && BUILD_KEY=$(build_key_from_inputs "$BUILD_INPUTS_JSON"); then
  BUILD_KEY_SHORT=${BUILD_KEY:0:8}
elif [[ "$DRY_RUN" != "true" && "$PREFLIGHT_ONLY" != "true" ]]; then
  echo "Error: could not compute the build key. Every Ansible, Packer and customization file must be readable, and sha256sum or shasum must be installed." >&2
  exit 1
fi

REUSE_PLAN="build a new image"
if [[ "$REBUILD" == "true" ]]; then
  REUSE_PLAN="build a new image (--rebuild)"
elif [[ -n "$BUILD_KEY" ]]; then
  while IFS=$'\t' read -r reuse_uuid reuse_name reuse_finished_at; do
    if [[ "$DRY_RUN" == "true" || "$PREFLIGHT_ONLY" == "true" ]]; then
      REUSE_PLAN="reuse ${reuse_name} (built ${reuse_finished_at}) if it is still in Prism"
      break
    fi
    if prism_image_uuid_exists "$reuse_uuid"; then
      echo "Reusing image: ${reuse_name} (${reuse_uuid}), built ${reuse_finished_at} from identical inputs."
      echo "No build is needed. Use --rebuild to build it again."
      exit 0
    fi
    echo "Image ${reuse_name} (${reuse_uuid}) was not found in Prism; not reusing it." >&2
  done < <(build_key_candidates "${SCRIPT_DIR}/manifests" "$BUILD_KEY" "$IMAGE_MAX_AGE_DAYS" "$VALIDATE_BUILD" "$VALIDATE_ARTIFACT")
fi

if [[ "$DRY_RUN" == "true" || "$PREFLIGHT_ONLY" == "true" ]]; then
  if [[ -n "$SOURCE_IMAGE_UUID_OVERRIDE" ]]; then
    set_packer_source_fields "<not used>" "$SOURCE_IMAGE_UUID_OVERRIDE" "<not used>" "<not used>" \
      "existing-prism-image-uuid" "reuse the existing Prism image by UUID"
  elif [[ -n "$SOURCE_IMAGE_NAME_OVERRIDE" ]]; then
    set_packer_source_fields "$SOURCE_IMAGE_NAME_OVERRIDE" "<not used>" "<not used>" "<not used>" \
      "existing-prism-image" "reuse the existing Prism image by name"
  elif [[ "$SOURCE_IMAGE_RESOLUTION_STATUS" == "missing-env" ]]; then
    set_packer_source_fields "<not used>" "<not used>" "<unresolved until ${SOURCE_IMAGE_REQUIRED_ENV_VAR} is set>" "<not used>" \
      "unresolved" "source image env var required before live build"
  elif [[ "$SOURCE_IMAGE_URI" =~ ^file:// ]]; then
    set_packer_source_fields "<not used>" "<not used>" "<not used>" "${SOURCE_IMAGE_URI#file://}" \
      "local-path" "use the provided local file path via source_image_path"
  elif [[ -n "$SOURCE_IMAGE_URI" && -f "$SOURCE_IMAGE_URI" ]]; then
    set_packer_source_fields "<not used>" "<not used>" "<not used>" "${SOURCE_IMAGE_URI}" \
      "local-path" "use the provided local file path via source_image_path"
  elif [[ "$PREFETCH_SOURCE_IMAGE" == "true" ]]; then
    set_packer_source_fields "<not used>" "<not used>" "<not used>" "<temporary local file created at runtime>" \
      "prefetched-local-path" "download the remote source image to a local temp file and pass it via source_image_path"
  else
    set_packer_source_fields "<not used>" "<not used>" "$SOURCE_IMAGE_URI" "<not used>" \
      "remote-uri" "pass the resolved remote URI directly to Packer"
  fi
else
  if [[ -n "$SOURCE_IMAGE_UUID_OVERRIDE" ]]; then
    set_packer_source_fields "" "$SOURCE_IMAGE_UUID_OVERRIDE" "" "" \
      "existing-prism-image-uuid" "reuse the existing Prism image by UUID"
  elif [[ -n "$SOURCE_IMAGE_NAME_OVERRIDE" ]]; then
    set_packer_source_fields "$SOURCE_IMAGE_NAME_OVERRIDE" "" "" "" \
      "existing-prism-image" "reuse the existing Prism image by name"
  elif [[ "$STAGE_SOURCE" == "true" && "$SOURCE_IMAGE_URI" =~ ^https?:// ]]; then
    set_packer_source_fields "" "" "$SOURCE_IMAGE_URI" "" \
      "remote-uri" "stage the remote source image in Prism before Packer"
  else
    SOURCE_IMAGE_URI=$(materialize_source_image "$SOURCE_IMAGE_URI" "$PREFETCH_SOURCE_IMAGE")
    if [[ "$SOURCE_IMAGE_URI" =~ ^file:// ]]; then
      if [[ "$PREFETCH_SOURCE_IMAGE" == "true" ]]; then
        set_packer_source_fields "" "" "" "${SOURCE_IMAGE_URI#file://}" \
          "prefetched-local-path" "downloaded the remote source image to a local temp file for Packer"
      else
        set_packer_source_fields "" "" "" "${SOURCE_IMAGE_URI#file://}" \
          "local-path" "use the local source image path via source_image_path"
      fi
    else
      set_packer_source_fields "" "" "$SOURCE_IMAGE_URI" "" \
        "remote-uri" "pass the resolved remote URI directly to Packer"
    fi
  fi
  ANSIBLE_VARS_FILE=$(write_ansible_vars_file "$ANSIBLE_VARS_JSON")
fi

# --- Generate Image Name ---
TIMESTAMP=$(date +%Y%m%d%H%M%S)
IMAGE_VARIANT_SUFFIX=""
POSTGRES_HA_IMAGE_NAME_SUFFIX=""
POSTGRES_PACKAGE_IMAGE_NAME_SUFFIX=""
POSTGRES_EXTENSIONS_IMAGE_NAME_SUFFIX=$(postgres_extensions_image_name_suffix_json "$POSTGRES_SELECTED_EXTENSIONS_JSON")
if [[ "$PROVISIONING_ROLE" == "postgresql" ]]; then
  POSTGRES_HA_IMAGE_NAME_SUFFIX=$(postgres_ha_image_name_suffix "$POSTGRES_HA_COMPONENTS_JSON")
  POSTGRES_PACKAGE_IMAGE_NAME_SUFFIX=$(postgres_package_image_name_suffix "$POSTGRES_PACKAGE_VERSION_PREFIX")
fi
POSTGRES_IMAGE_NAME_SUFFIX=$(postgres_join_image_name_suffixes \
  "$POSTGRES_HA_IMAGE_NAME_SUFFIX" \
  "$POSTGRES_PACKAGE_IMAGE_NAME_SUFFIX" \
  "$POSTGRES_EXTENSIONS_IMAGE_NAME_SUFFIX")
if [[ -n "$POSTGRES_IMAGE_NAME_SUFFIX" ]]; then
  IMAGE_VARIANT_SUFFIX="-${POSTGRES_IMAGE_NAME_SUFFIX}"
fi
IMAGE_NAME="ndb-${DB_TYPE}-${DB_VERSION}-${OS_TYPE}-${OS_VERSION}${IMAGE_VARIANT_SUFFIX}-${BUILD_KEY_SHORT}-${TIMESTAMP}"
VM_NAME_BASE=$(slugify "${DB_TYPE}-${DB_VERSION}-${OS_TYPE}-${OS_VERSION}${IMAGE_VARIANT_SUFFIX}")
VM_NAME="ndb-${VM_NAME_BASE:0:40}-${TIMESTAMP}"

if [[ "$WRITE_MANIFEST" == "true" && "$DRY_RUN" != "true" && "$PREFLIGHT_ONLY" != "true" ]]; then
  MANIFEST_FILE="${SCRIPT_DIR}/manifests/${IMAGE_NAME}.json"
  "$MANIFEST_HELPER" init \
    --file "$MANIFEST_FILE" \
    --image-name "$IMAGE_NAME" \
    --ndb-version "$NDB_VERSION" \
    --db-type "$DB_TYPE" \
    --db-version "$DB_VERSION" \
    --os-type "$OS_TYPE" \
    --os-version "$OS_VERSION" \
    --provisioning-role "$PROVISIONING_ROLE" \
    --matrix-row-json "$CONFIG"
  CUSTOMIZATION_MANIFEST_JSON=$(customization_manifest_json)
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".customization" --json-value "$CUSTOMIZATION_MANIFEST_JSON"
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".build.key" --value "$BUILD_KEY"
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".build.inputs" --json-value "$BUILD_INPUTS_JSON"
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".build.ndb_versions" --json-value "$IMAGE_NDB_VERSIONS_JSON"
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".extensions.qualified" --json-value "$POSTGRES_QUALIFIED_EXTENSIONS_JSON"
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".extensions.selected" --json-value "$POSTGRES_SELECTED_EXTENSIONS_JSON"
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".extensions.not_release_note_qualified" --json-value "$POSTGRES_EXTENSION_WARNINGS_JSON"
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".postgres_ha_components" --json-value "$POSTGRES_HA_COMPONENTS_JSON"
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".postgres_version" --json-value "$(jq -nc --arg qualified_range "$POSTGRES_QUALIFIED_VERSION_RANGE" --arg package_version_prefix "$POSTGRES_PACKAGE_VERSION_PREFIX" --argjson package_use_archive "$POSTGRES_PACKAGE_USE_ARCHIVE" '{qualified_range:$qualified_range, package_version_prefix:$package_version_prefix, package_use_archive:$package_use_archive}')"
fi

if [[ "$PREFLIGHT_ONLY" == "true" ]]; then
  run_customization_preflight

  if [[ "$SOURCE_IMAGE_RESOLUTION_STATUS" == "missing-env" ]]; then
    echo "Error: source image environment variable is missing: ${SOURCE_IMAGE_REQUIRED_ENV_VAR}" >&2
    print_dry_run_summary
    exit 1
  fi

  PREFLIGHT_STATUS=0
  # shellcheck disable=SC2154  # PKR_VAR_* are provided via the environment (.env / op run)
  source_image_preflight \
    --source-image-name "$PACKER_SOURCE_IMAGE_NAME" \
    --source-image-uuid "$PACKER_SOURCE_IMAGE_UUID" \
    --source-image-uri "$PACKER_SOURCE_IMAGE_URI" \
    --source-image-path "$PACKER_SOURCE_IMAGE_PATH" \
    --cluster-name "$PKR_VAR_cluster_name" \
    --subnet-name "$PKR_VAR_subnet_name" || PREFLIGHT_STATUS=$?
  print_dry_run_summary
  exit "$PREFLIGHT_STATUS"
fi

if [[ "$STAGE_SOURCE" == "true" && -z "$PACKER_SOURCE_IMAGE_NAME" && "$PACKER_SOURCE_IMAGE_URI" =~ ^https?:// ]]; then
  CLUSTER_UUID=$(prism_cluster_uuid_by_name "$PKR_VAR_cluster_name")
  if [[ -z "$CLUSTER_UUID" ]]; then
    echo "Error: could not find Prism cluster ${PKR_VAR_cluster_name}" >&2
    exit 1
  fi

  PACKER_SOURCE_IMAGE_NAME=$(source_image_stage_remote_uri "$PACKER_SOURCE_IMAGE_URI" "$CLUSTER_UUID")
  PACKER_SOURCE_IMAGE_URI=""
  PACKER_SOURCE_IMAGE_PATH=""
  SOURCE_IMAGE_MODE="staged-prism-image"
  SOURCE_IMAGE_RUNTIME_ACTION="staged remote source image in Prism before live build"
fi

if [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
  SOURCE_IMAGE_UUID=""
  if [[ -n "$PACKER_SOURCE_IMAGE_UUID" ]]; then
    SOURCE_IMAGE_UUID="$PACKER_SOURCE_IMAGE_UUID"
  elif [[ -n "$PACKER_SOURCE_IMAGE_NAME" ]]; then
    SOURCE_IMAGE_UUID=$(prism_image_uuid_by_name "$PACKER_SOURCE_IMAGE_NAME" || true)
  fi
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".source_image.mode" --value "$SOURCE_IMAGE_MODE"
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".source_image.name" --value "$PACKER_SOURCE_IMAGE_NAME"
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".source_image.uri" --value "$PACKER_SOURCE_IMAGE_URI"
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".source_image.path" --value "$PACKER_SOURCE_IMAGE_PATH"
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".source_image.uuid" --value "$SOURCE_IMAGE_UUID"
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".source_image.runtime_action" --value "$SOURCE_IMAGE_RUNTIME_ACTION"
  record_source_image_provenance "$PACKER_SOURCE_IMAGE_URI"
fi

if [[ "$DRY_RUN" == "true" && "$CUSTOMIZATION_ENABLED" == "true" ]] && ! command_is_available ansible-playbook; then
  print_dry_run_summary
  exit 0
fi

run_customization_preflight

if [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
  CUSTOMIZATION_MANIFEST_JSON=$(customization_manifest_json)
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".customization" --json-value "$CUSTOMIZATION_MANIFEST_JSON"
fi

if [[ "$DRY_RUN" == "true" ]]; then
  print_dry_run_summary
  exit 0
fi

# --- Run Packer ---
echo "Starting Packer build for image: ${IMAGE_NAME}"

PACKER_CMD=(packer build)
if [[ "$DEBUG" == "true" ]]; then
  PACKER_CMD+=( -debug )
fi

PACKER_STARTED_EPOCH=$(date +%s)
if [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".packer.started_at" --value "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  if [[ "$VALIDATE_BUILD" == "true" ]]; then
    "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".validation.in_guest" --value "running"
    if [[ "$CUSTOMIZATION_ENABLED" == "true" ]]; then
      "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".customization.validation" --value "running"
    fi
  fi
fi

PACKER_STATUS=0
"${PACKER_CMD[@]}" \
  -var "ansible_site_playbook=${ANSIBLE_SITE_PLAYBOOK}" \
  -var "ansible_config_path=${ANSIBLE_CONFIG_PATH}" \
  -var "ansible_roles_path_env=${ANSIBLE_ROLES_PATH_ENV}" \
  -var "ansible_extra_vars_file=${ANSIBLE_VARS_FILE}" \
  -var "ndb_versions=$(jq -r 'join(", ")' <<<"$IMAGE_NDB_VERSIONS_JSON")" \
  -var "os_type=${OS_TYPE}" \
  -var "os_version=${OS_VERSION}" \
  -var "db_type=${DB_TYPE}" \
  -var "db_version=${DB_VERSION}" \
  -var "source_image_name=${PACKER_SOURCE_IMAGE_NAME}" \
  -var "source_image_uuid=${PACKER_SOURCE_IMAGE_UUID}" \
  -var "source_image_uri=${PACKER_SOURCE_IMAGE_URI}" \
  -var "source_image_path=${PACKER_SOURCE_IMAGE_PATH}" \
  -var "image_name=${IMAGE_NAME}" \
  -var "vm_name=${VM_NAME}" \
  -var "ssh_public_key=$(cat "$PUBLIC_KEY_PATH")" \
  packer/ || PACKER_STATUS=$?

if [[ "$PACKER_STATUS" -ne 0 ]]; then
  cleanup_failed_builder_vm
  exit "$PACKER_STATUS"
fi

PACKER_FINISHED_EPOCH=$(date +%s)
if [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".packer.finished_at" --value "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  "$MANIFEST_HELPER" set-json --file "$MANIFEST_FILE" --key ".packer.duration_seconds" --json-value "$((PACKER_FINISHED_EPOCH - PACKER_STARTED_EPOCH))"
fi
ARTIFACT_IMAGE_UUID=$(prism_image_uuid_by_name "$IMAGE_NAME" || true)
if [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".artifact.image_name" --value "$IMAGE_NAME"
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".artifact.image_uuid" --value "$ARTIFACT_IMAGE_UUID"
  if [[ "$VALIDATE_BUILD" == "true" ]]; then
    "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".validation.in_guest" --value "passed"
    if [[ "$CUSTOMIZATION_ENABLED" == "true" ]]; then
      "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".customization.validation" --value "passed"
    fi
  fi
fi

if [[ "$VALIDATE_ARTIFACT" == "true" ]]; then
  ARTIFACT_RESULT_FILE=$(mktemp -t ndb-artifact-validation.XXXXXX.json)
  TEMP_FILES+=("$ARTIFACT_RESULT_FILE")
  ARTIFACT_VALIDATE_CMD=(
    "$SCRIPT_DIR/scripts/artifact_validate.sh"
    --image-name "$IMAGE_NAME"
    --ndb-version "$NDB_VERSION"
    --db-version "$DB_VERSION"
    --db-type "$DB_TYPE"
    --extensions "$POSTGRES_SELECTED_EXTENSIONS_JSON"
    --postgres-ha-components "$POSTGRES_HA_COMPONENTS_JSON"
    --postgres-qualified-version-range "$POSTGRES_QUALIFIED_VERSION_RANGE"
    --postgres-package-version-prefix "$POSTGRES_PACKAGE_VERSION_PREFIX"
    --postgres-package-use-archive "$POSTGRES_PACKAGE_USE_ARCHIVE"
    --provisioning-role "$PROVISIONING_ROLE"
    --mongodb-edition "$MONGODB_EDITION"
    --mongodb-deployments "$MONGODB_DEPLOYMENTS_JSON"
    --result-file "$ARTIFACT_RESULT_FILE"
  )
  if [[ "$DEBUG" == "true" ]]; then
    ARTIFACT_VALIDATE_CMD+=(--keep-on-failure)
  fi
  if [[ "$CUSTOMIZATION_ENABLED" == "true" ]]; then
    ARTIFACT_VALIDATE_CMD+=(--customization-enabled)
    ARTIFACT_VALIDATE_CMD+=(--customization-profile-name "$CUSTOMIZATION_PROFILE_NAME")
    ARTIFACT_VALIDATE_CMD+=(--customization-profile-file "$(customization_profile_abs_path)")
    ARTIFACT_VALIDATE_CMD+=(--customization-roles-path "$ANSIBLE_ROLES_PATH_ENV")
  fi

  if [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
    "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".validation.artifact" --value "running"
  fi

  ARTIFACT_VALIDATION_STATUS=0
  "${ARTIFACT_VALIDATE_CMD[@]}" || ARTIFACT_VALIDATION_STATUS=$?

  if [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
    if ! "$MANIFEST_HELPER" record-artifact-validation \
      --file "$MANIFEST_FILE" \
      --result-file "$ARTIFACT_RESULT_FILE" \
      --exit-status "$ARTIFACT_VALIDATION_STATUS"; then
      ARTIFACT_VALIDATION_STATUS=1
    fi
  fi
  if [[ "$ARTIFACT_VALIDATION_STATUS" -ne 0 ]]; then
    exit "$ARTIFACT_VALIDATION_STATUS"
  fi
elif [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
  "$MANIFEST_HELPER" set --file "$MANIFEST_FILE" --key ".validation.artifact" --value "not-requested"
fi

if [[ -n "$MANIFEST_FILE" && -f "$MANIFEST_FILE" ]]; then
  "$MANIFEST_HELPER" finalize --file "$MANIFEST_FILE" --status success --artifact-image-uuid "$ARTIFACT_IMAGE_UUID"
  MANIFEST_FINALIZED=true
fi
