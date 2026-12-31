#!/bin/bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR"

# shellcheck source=scripts/postgres_extensions.sh
source "${SCRIPT_DIR}/scripts/postgres_extensions.sh"
# shellcheck source=scripts/args.sh
source "${SCRIPT_DIR}/scripts/args.sh"
# shellcheck source=scripts/catalog.sh
source "${SCRIPT_DIR}/scripts/catalog.sh"
# shellcheck source=scripts/source_images.sh
source "${SCRIPT_DIR}/scripts/source_images.sh"

INCLUDE_OS=()
EXCLUDE_OS=()
INCLUDE_NDB=()
MAX_PARALLEL=1
ALLOW_RHEL=false
INCLUDE_DB_TYPES=("pgsql")
FILTER_DB_TYPES=true
VALIDATE_BUILDS=false
VALIDATE_ARTIFACTS=false
WRITE_MANIFEST=false
EXTENSIONS_ONLY=false
CONTINUE_ON_ERROR=false
PREFLIGHT_ONLY=false
DRY_RUN=false
CUSTOMIZATION_PROFILE=""
POSTGRES_INSTALLABLE_EXTENSIONS_JSON=$(postgres_installable_extensions_json)
SOURCE_IMAGE_UUID_MAP_KEYS=()
SOURCE_IMAGE_UUID_MAP_VALUES=()

function usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  --include-os LIST     Comma-separated list of OS types to include (default: all)
  --exclude-os LIST     Comma-separated list of OS types to exclude
  --include-ndb LIST    Comma-separated list of NDB versions to include (default: all)
  --include-db-type LIST  Comma-separated list of db_type values (default: pgsql)
  --all-db-types        Disable db_type filtering
  --max-parallel N      Number of concurrent builds to run (default: 1). A freed
                        slot goes to whichever build finishes first. Prism image
                        import/placement load rises with concurrency, so raise this
                        against a measured ceiling, not by assumption. Prefer one
                        outer 'op run --env-file=.env -- $0 ...' when secrets come
                        from 1Password; do not wrap each child build.
  --allow-rhel          Include RHEL builds (skipped by default)
  --validate            Run in-guest validation after provisioning for each build
  --validate-artifact   Boot and validate each saved artifact after Packer succeeds
  --manifest            Write build manifests for each live build
  --preflight           Check live Prism/source-image readiness for each selected row without invoking Packer
  --dry-run             Forward --dry-run to each build.sh invocation (no Prism credentials needed)
  --extensions-only     Only run PostgreSQL rows with installable qualified extensions and select --extensions all-qualified
  --continue-on-error   Run all selected rows even if one build fails
  --customization-profile PROFILE
                       Pass a build.sh customization profile to every selected row
  --source-image-uuid-map MAP
                       Comma-separated source image key to Prism UUID map, for example
                       rocky-linux-9.7=UUID,ubuntu-linux-22.04=UUID
  -h, --help            Show this help and exit
EOF
}

function split_csv() {
  local input=$1
  IFS=',' read -r -a result <<< "$input"
  printf '%s\0' "${result[@]}"
}

function contains() {
  local needle=$1
  shift
  for item in "$@"; do
    if [[ "$item" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

function db_type_allowed() {
  local db_type=$1
  if [[ "$FILTER_DB_TYPES" == true ]]; then
    contains "$db_type" "${INCLUDE_DB_TYPES[@]}"
    return
  fi
  return 0
}

function parse_source_image_uuid_map() {
  local spec=$1
  local entry key value index

  while IFS= read -r -d '' entry; do
    if [[ "$entry" != *=* ]]; then
      echo "Error: --source-image-uuid-map entries must use key=uuid." >&2
      exit 1
    fi
    key=${entry%%=*}
    value=${entry#*=}
    if [[ -z "$key" || -z "$value" ]]; then
      echo "Error: --source-image-uuid-map entries require non-empty key and UUID values." >&2
      exit 1
    fi
    for (( index = 0; index < ${#SOURCE_IMAGE_UUID_MAP_KEYS[@]}; index++ )); do
      if [[ "${SOURCE_IMAGE_UUID_MAP_KEYS[$index]}" == "$key" ]]; then
        echo "Error: duplicate --source-image-uuid-map key: $key" >&2
        exit 1
      fi
    done
    SOURCE_IMAGE_UUID_MAP_KEYS+=("$key")
    SOURCE_IMAGE_UUID_MAP_VALUES+=("$value")
  done < <(split_csv "$spec")
}

function source_image_uuid_for_os() {
  local os_type=$1
  local os_version=$2
  local key index

  key=$(source_image_key_for_os "$os_type" "$os_version")
  for (( index = 0; index < ${#SOURCE_IMAGE_UUID_MAP_KEYS[@]}; index++ )); do
    if [[ "${SOURCE_IMAGE_UUID_MAP_KEYS[$index]}" == "$key" ]]; then
      printf '%s\n' "${SOURCE_IMAGE_UUID_MAP_VALUES[$index]}"
      return 0
    fi
  done
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --include-os)
      require_option_value "$1" "$#"
      while IFS= read -r -d '' value; do
        INCLUDE_OS+=("$value")
      done < <(split_csv "$2")
      shift
      ;;
    --exclude-os)
      require_option_value "$1" "$#"
      while IFS= read -r -d '' value; do
        EXCLUDE_OS+=("$value")
      done < <(split_csv "$2")
      shift
      ;;
    --include-ndb)
      require_option_value "$1" "$#"
      while IFS= read -r -d '' value; do
        INCLUDE_NDB+=("$value")
      done < <(split_csv "$2")
      shift
      ;;
    --include-db-type)
      require_option_value "$1" "$#"
      INCLUDE_DB_TYPES=()
      while IFS= read -r -d '' value; do
        INCLUDE_DB_TYPES+=("$value")
      done < <(split_csv "$2")
      FILTER_DB_TYPES=true
      shift
      ;;
    --all-db-types)
      FILTER_DB_TYPES=false
      INCLUDE_DB_TYPES=()
      ;;
    --max-parallel)
      require_option_value "$1" "$#"
      MAX_PARALLEL="$2"
      shift
      ;;
    --allow-rhel)
      ALLOW_RHEL=true
      ;;
    --validate)
      VALIDATE_BUILDS=true
      ;;
    --validate-artifact)
      VALIDATE_ARTIFACTS=true
      ;;
    --manifest)
      WRITE_MANIFEST=true
      ;;
    --preflight)
      PREFLIGHT_ONLY=true
      ;;
    --dry-run)
      DRY_RUN=true
      ;;
    --extensions-only)
      EXTENSIONS_ONLY=true
      ;;
    --continue-on-error)
      CONTINUE_ON_ERROR=true
      ;;
    --customization-profile)
      require_option_value "$1" "$#"
      CUSTOMIZATION_PROFILE="$2"
      shift
      ;;
    --source-image-uuid-map)
      require_option_value "$1" "$#"
      parse_source_image_uuid_map "$2"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      exit 1
      ;;
  esac
  shift
done

if ! [[ "$MAX_PARALLEL" =~ ^[0-9]+$ ]] || (( MAX_PARALLEL < 1 )); then
  echo "Error: --max-parallel must be a positive integer." >&2
  exit 1
fi

if (( MAX_PARALLEL > 1 )); then
  if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) )); then
    echo "Warning: --max-parallel ${MAX_PARALLEL} raises Prism image import/placement load. Wrap the suite once with 'op run --env-file=.env --', not per child." >&2
  else
    echo "Warning: --max-parallel ${MAX_PARALLEL} falls back to FIFO throttling because bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]} predates 'wait -n' (bash 4.3+); the suite will block behind the oldest in-flight build. Prism image import/placement load rises with concurrency. Wrap the suite once with 'op run --env-file=.env --', not per child." >&2
  fi
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq is required to run the tests." >&2
  exit 1
fi

CATALOG_FILE="${SCRIPT_DIR}/ndb/catalog.json"
if [[ ! -f "$CATALOG_FILE" ]]; then
  echo "Error: Support catalog not found: ${CATALOG_FILE}" >&2
  exit 1
fi

if [[ "${SKIP_MATRIX_VALIDATION:-false}" != "true" ]]; then
  "${SCRIPT_DIR}/scripts/matrix_validate.sh" "$CATALOG_FILE"
fi

CATALOG_VERSIONS=()
while IFS= read -r ndb_version; do
  CATALOG_VERSIONS+=("$ndb_version")
done < <(catalog_versions "$CATALOG_FILE")
if (( ${#CATALOG_VERSIONS[@]} == 0 )); then
  echo "Error: ${CATALOG_FILE} lists no NDB versions." >&2
  exit 1
fi

declare -a ACTIVE_PIDS=()
# Sparse array indexed by PID, so a failure can name the matrix row it came from.
declare -a BUILD_LABELS=()
TEST_FAILURES=0

function terminate_active_builds() {
  local pid
  if (( ${#ACTIVE_PIDS[@]} == 0 )); then
    return 0
  fi
  for pid in "${ACTIVE_PIDS[@]}"; do
    if kill -0 "$pid" >/dev/null 2>&1; then
      kill "$pid" >/dev/null 2>&1 || true
    fi
  done
  for pid in "${ACTIVE_PIDS[@]}"; do
    wait "$pid" >/dev/null 2>&1 || true
  done
  ACTIVE_PIDS=()
}

function cleanup_on_exit() {
  local status=$?
  if [[ "$status" -ne 0 && ${#ACTIVE_PIDS[@]} -gt 0 ]]; then
    terminate_active_builds
  fi
}
trap cleanup_on_exit EXIT
trap 'terminate_active_builds; exit 130' INT TERM

# bash 4.3 added `wait -n`, which returns as soon as ANY background job ends.
# Without it the pool degrades to the historical FIFO behaviour: still correct,
# but every free slot is blocked behind the oldest in-flight build.
# NDB_TEST_FORCE_FIFO exists so the fallback stays exercised on modern bash;
# it is a selftest hook, not a supported option.
function scheduler_reclaims_first_finished() {
  if [[ "${NDB_TEST_FORCE_FIFO:-false}" == "true" ]]; then
    return 1
  fi
  (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) ))
}

# bash 5.1 added `wait -n -p VAR`, which reports WHICH job ended. Below that the
# finished PID has to be inferred, because bare `wait -n` does not say.
function scheduler_reports_finished_pid() {
  (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) ))
}

function record_build_status() {
  local status=$1 pid=${2:-}
  local label="unidentified build"
  if [[ -n "$pid" ]]; then
    label="${BUILD_LABELS[$pid]:-process ${pid}}"
  fi
  if (( status != 0 )); then
    TEST_FAILURES=$((TEST_FAILURES + 1))
    echo "Error: build failed with exit status ${status}: ${label}." >&2
  fi
  return 0
}

function drop_pid() {
  local target=$1 pid
  local -a remaining=()
  for pid in ${ACTIVE_PIDS[@]+"${ACTIVE_PIDS[@]}"}; do
    if [[ "$pid" == "$target" ]]; then
      continue
    fi
    remaining+=("$pid")
  done
  ACTIVE_PIDS=(${remaining[@]+"${remaining[@]}"})
}

# Only reachable on bash 4.3 to 5.0, where `wait -n` reaped a child but will
# not name it. A reaped PID no longer answers kill -0; a child that exited but
# has not been reaped is a zombie and still does, so exactly the reaped one
# drops out.
function drop_reaped_pids() {
  local pid
  local -a remaining=()
  for pid in ${ACTIVE_PIDS[@]+"${ACTIVE_PIDS[@]}"}; do
    if kill -0 "$pid" 2>/dev/null; then
      remaining+=("$pid")
    fi
  done
  ACTIVE_PIDS=(${remaining[@]+"${remaining[@]}"})
}

function wait_for_one() {
  local pid=$1
  local status=0
  if wait "$pid"; then
    status=0
  else
    status=$?
  fi
  record_build_status "$status" "$pid"
}

# Free exactly one slot, preferring whichever build finished first. ACTIVE_PIDS
# tracks only unreaped children, so a non-empty array guarantees `wait -n` has
# something real to return and cannot report "no children" as a build failure.
function reap_slot() {
  local before=${#ACTIVE_PIDS[@]}
  local status=0 finished=""

  if (( before == 0 )); then
    return 0
  fi

  if scheduler_reclaims_first_finished; then
    if scheduler_reports_finished_pid; then
      if wait -n -p finished; then status=0; else status=$?; fi
    else
      if wait -n; then status=0; else status=$?; fi
    fi
    record_build_status "$status" "$finished"
    if [[ -n "$finished" ]]; then
      drop_pid "$finished"
    else
      drop_reaped_pids
    fi
  else
    wait_for_one "${ACTIVE_PIDS[0]}"
    drop_pid "${ACTIVE_PIDS[0]}"
  fi

  # The pool must always advance. If bookkeeping and the kernel disagree about
  # which child just ended, give up the oldest slot rather than spin forever.
  if (( ${#ACTIVE_PIDS[@]} >= before )); then
    if (( ${#ACTIVE_PIDS[@]} > 1 )); then
      ACTIVE_PIDS=("${ACTIVE_PIDS[@]:1}")
    else
      ACTIVE_PIDS=()
    fi
  fi
  return 0
}

function wait_for_all() {
  while (( ${#ACTIVE_PIDS[@]} > 0 )); do
    reap_slot
  done
  ACTIVE_PIDS=()
}

function throttle() {
  while (( ${#ACTIVE_PIDS[@]} >= MAX_PARALLEL )); do
    reap_slot
  done
}

function os_allowed() {
  local os=$1
  if (( ${#INCLUDE_OS[@]} > 0 )) && ! contains "$os" "${INCLUDE_OS[@]}"; then
    return 1
  fi
  if (( ${#EXCLUDE_OS[@]} > 0 )) && contains "$os" "${EXCLUDE_OS[@]}"; then
    return 1
  fi
  if [[ "$ALLOW_RHEL" != "true" ]]; then
    case "$os" in
      RHEL|"Red Hat Enterprise Linux (RHEL)")
        return 1
        ;;
    esac
  fi
  return 0
}

function ndb_allowed() {
  local version=$1
  if (( ${#INCLUDE_NDB[@]} > 0 )) && ! contains "$version" "${INCLUDE_NDB[@]}"; then
    return 1
  fi
  return 0
}

for ndb_version in "${CATALOG_VERSIONS[@]}"; do
  if ! ndb_allowed "$ndb_version"; then
    echo "--- Skipping NDB version ${ndb_version} (not selected) ---"
    continue
  fi

  echo "--- Testing NDB version ${ndb_version} ---"

  while IFS= read -r build; do
    if (( TEST_FAILURES > 0 )) && [[ "$CONTINUE_ON_ERROR" != "true" ]]; then
      break
    fi
    db_type=$(echo "$build" | jq -r '.db_type // ""')
    if ! db_type_allowed "$db_type"; then
      echo "--> Skipping db_type ${db_type} build per filters."
      continue
    fi
    provisioning_role=$(echo "$build" | jq -r '.provisioning_role // "postgresql"')
    if [[ "$provisioning_role" == "metadata" ]]; then
      continue
    fi
    os_type=$(echo "$build" | jq -r '.os_type')
    if ! os_allowed "$os_type"; then
      echo "--> Skipping ${os_type} build per filters."
      continue
    fi

    qualified_installable_extensions_count=$(echo "$build" | jq -r \
      --argjson installable "$POSTGRES_INSTALLABLE_EXTENSIONS_JSON" \
      '(.qualified_extensions // []) | map(select(. as $name | $installable | index($name))) | length')
    if [[ "$EXTENSIONS_ONLY" == "true" && "$qualified_installable_extensions_count" -eq 0 ]]; then
      continue
    fi

    os_version=$(echo "$build" | jq -r '.os_version')
    db_version=$(echo "$build" | jq -r '.db_version')
    source_image_uuid=$(source_image_uuid_for_os "$os_type" "$os_version")

    echo "--> Testing build: ${db_type} on ${os_type} ${os_version} (DB ${db_version})"

    (
      set -euo pipefail
      BUILD_ARGS=("${SCRIPT_DIR}/build.sh" --ci --ndb-version "$ndb_version" --db-type "$db_type" --os "$os_type" --os-version "$os_version" --db-version "$db_version")
      if [[ "$PREFLIGHT_ONLY" == "true" ]]; then
        BUILD_ARGS+=(--preflight)
      fi
      if [[ "$DRY_RUN" == "true" ]]; then
        BUILD_ARGS+=(--dry-run)
      fi
      if [[ "$VALIDATE_BUILDS" == "true" ]]; then
        BUILD_ARGS+=(--validate)
      fi
      if [[ "$VALIDATE_ARTIFACTS" == "true" ]]; then
        BUILD_ARGS+=(--validate-artifact)
      fi
      if [[ "$WRITE_MANIFEST" == "true" ]]; then
        BUILD_ARGS+=(--manifest)
      fi
      if [[ "$EXTENSIONS_ONLY" == "true" && "$provisioning_role" == "postgresql" ]]; then
        BUILD_ARGS+=(--extensions all-qualified)
      fi
      if [[ -n "$CUSTOMIZATION_PROFILE" ]]; then
        BUILD_ARGS+=(--customization-profile "$CUSTOMIZATION_PROFILE")
      fi
      if [[ -n "$source_image_uuid" ]]; then
        BUILD_ARGS+=(--source-image-uuid "$source_image_uuid")
      fi
      "${BUILD_ARGS[@]}"
    ) </dev/null &

    ACTIVE_PIDS+=($!)
    BUILD_LABELS[$!]="NDB ${ndb_version} ${db_type} ${db_version} on ${os_type} ${os_version}"
    throttle
  done < <(catalog_rows "$CATALOG_FILE" "$ndb_version" | jq -c '.[]')

  if (( TEST_FAILURES > 0 )) && [[ "$CONTINUE_ON_ERROR" != "true" ]]; then
    break
  fi
done

wait_for_all

if (( TEST_FAILURES > 0 )); then
  echo "--- ${TEST_FAILURES} requested test build(s) failed ---" >&2
  exit 1
fi

echo "--- All requested tests completed successfully ---"
