#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/source_images.sh
source "$ROOT_DIR/scripts/source_images.sh"
# shellcheck source=scripts/args.sh
source "$ROOT_DIR/scripts/args.sh"
# shellcheck source=scripts/catalog.sh
source "$ROOT_DIR/scripts/catalog.sh"
MANIFEST_DIR="$ROOT_DIR/manifests"
CATALOG_FILE="$ROOT_DIR/ndb/catalog.json"
INCLUDE_NDB=()
SUGGEST_RUNS=false
SOURCE_IMAGE_UUID_MAP_RAW=""
CUSTOMIZATION_PROFILE=""
SOURCE_IMAGE_UUID_KEYS=()
SOURCE_IMAGE_UUID_VALUES=()

usage() {
  cat <<'EOF'
Usage: scripts/live_coverage_audit.sh [--suggest-runs] [--customization-profile PROFILE] [--source-image-uuid-map MAP] [--manifest-dir DIR] [--include-ndb LIST] [--catalog FILE]

Audits buildable matrix rows against successful live build manifests.

A row is counted as covered only when a manifest records:
  status == success
  validation.in_guest == passed
  validation.artifact == passed
  cleanup.artifact_validation_vm == deleted

Options:
  --suggest-runs                 Print one validated build.sh command for each missing row.
  --customization-profile PROFILE
                                  Add --customization-profile to suggested commands.
  --include-ndb LIST             Comma-separated NDB versions to audit (default: all).
  --catalog FILE                 Support catalog to read (default: ndb/catalog.json).
  --source-image-uuid-map MAP    Add --source-image-uuid to suggested commands for matching image keys.
EOF
}

parse_source_image_uuid_map() {
  local map=$1 entry key uuid

  [[ -n "$map" ]] || return 0
  IFS=',' read -r -a entries <<< "$map"
  for entry in "${entries[@]}"; do
    if [[ "$entry" != *=* ]]; then
      echo "Error: --source-image-uuid-map entries must use key=uuid." >&2
      exit 1
    fi
    key=${entry%%=*}
    uuid=${entry#*=}
    if [[ -z "$key" || -z "$uuid" ]]; then
      echo "Error: --source-image-uuid-map entries require non-empty key and UUID values." >&2
      exit 1
    fi
    if source_image_uuid_for_key "$key" >/dev/null; then
      echo "Error: duplicate --source-image-uuid-map key: $key" >&2
      exit 1
    fi
    SOURCE_IMAGE_UUID_KEYS+=("$key")
    SOURCE_IMAGE_UUID_VALUES+=("$uuid")
  done
}

source_image_uuid_for_key() {
  local requested_key=$1 index

  for index in "${!SOURCE_IMAGE_UUID_KEYS[@]}"; do
    if [[ "${SOURCE_IMAGE_UUID_KEYS[$index]}" == "$requested_key" ]]; then
      printf '%s\n' "${SOURCE_IMAGE_UUID_VALUES[$index]}"
      return 0
    fi
  done

  return 1
}

print_build_command() {
  local ndb_version=$1 db_type=$2 os_type=$3 os_version=$4 db_version=$5
  local key uuid

  key=$(source_image_key_for_os "$os_type" "$os_version")
  uuid=$(source_image_uuid_for_key "$key" || true)

  printf './build.sh --ci --validate --validate-artifact --manifest'
  printf ' --ndb-version %q' "$ndb_version"
  printf ' --db-type %q' "$db_type"
  printf ' --os %q' "$os_type"
  printf ' --os-version %q' "$os_version"
  printf ' --db-version %q' "$db_version"
  if [[ -n "$CUSTOMIZATION_PROFILE" ]]; then
    printf ' --customization-profile %q' "$CUSTOMIZATION_PROFILE"
  fi
  if [[ -n "$uuid" ]]; then
    printf ' --source-image-uuid %q' "$uuid"
  fi
  printf '\n'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --suggest-runs)
      SUGGEST_RUNS=true
      ;;
    --source-image-uuid-map)
      require_option_value "$1" "$#"
      SOURCE_IMAGE_UUID_MAP_RAW=$2
      shift
      ;;
    --customization-profile)
      require_option_value "$1" "$#"
      CUSTOMIZATION_PROFILE=$2
      shift
      ;;
    --catalog)
      require_option_value "$1" "$#"
      CATALOG_FILE=$2
      shift
      ;;
    --include-ndb)
      require_option_value "$1" "$#"
      IFS=',' read -r -a INCLUDE_NDB <<<"$2"
      shift
      ;;
    --manifest-dir)
      require_option_value "$1" "$#"
      MANIFEST_DIR=$2
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown argument $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

parse_source_image_uuid_map "$SOURCE_IMAGE_UUID_MAP_RAW"

if [[ ! -f "$CATALOG_FILE" ]]; then
  echo "Error: support catalog not found: $CATALOG_FILE" >&2
  exit 1
fi
for ndb_version in ${INCLUDE_NDB[@]+"${INCLUDE_NDB[@]}"}; do
  catalog_require_version "$CATALOG_FILE" "$ndb_version" || exit 1
done

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

EXPECTED_ROWS="$TMPDIR/expected.tsv"
SUCCESS_ROWS="$TMPDIR/success.tsv"
COVERED_ROWS="$TMPDIR/covered.tsv"
MISSING_ROWS="$TMPDIR/missing.tsv"

# Coverage keys include MongoDB edition and deployment so a community
# manifest cannot cover a row later requalified as enterprise (or with a
# different deployment set). Manifests carry these in .matrix_row.
catalog_rows "$CATALOG_FILE" ${INCLUDE_NDB[@]+"${INCLUDE_NDB[@]}"} | jq -r '
  .[]
  | select((.provisioning_role // "") == "postgresql" or (.provisioning_role // "") == "mongodb")
  | [.ndb_version, .db_type, .os_type, .os_version, .db_version,
     (.mongodb_edition // ""),
     ((.deployment // []) | map(tostring) | sort | join("+"))]
  | @tsv
' | sort -u > "$EXPECTED_ROWS"

MANIFEST_FILES=()
if [[ -d "$MANIFEST_DIR" ]]; then
  while IFS= read -r -d '' manifest_file; do
    MANIFEST_FILES+=("$manifest_file")
  done < <(find "$MANIFEST_DIR" -maxdepth 1 -type f -name '*.json' -print0)
fi

if [[ ${#MANIFEST_FILES[@]} -gt 0 ]]; then
  jq -s -r '
    .[]
    | select(.status == "success")
    | select(.validation.in_guest == "passed")
    | select(.validation.artifact == "passed")
    | select(.cleanup.artifact_validation_vm == "deleted")
    | [.selection.ndb_version, .selection.db_type, .selection.os_type, .selection.os_version, .selection.db_version,
       (.matrix_row.mongodb_edition // ""),
       ((.matrix_row.deployment // []) | map(tostring) | sort | join("+"))]
    | @tsv
  ' "${MANIFEST_FILES[@]}" | sort -u > "$SUCCESS_ROWS"
else
  : > "$SUCCESS_ROWS"
fi

comm -12 "$EXPECTED_ROWS" "$SUCCESS_ROWS" > "$COVERED_ROWS"
comm -23 "$EXPECTED_ROWS" "$SUCCESS_ROWS" > "$MISSING_ROWS"

buildable_count=$(wc -l < "$EXPECTED_ROWS" | tr -d ' ')
covered_count=$(wc -l < "$COVERED_ROWS" | tr -d ' ')
missing_count=$(wc -l < "$MISSING_ROWS" | tr -d ' ')

printf 'Buildable rows: %s\n' "$buildable_count"
printf 'Successful live rows: %s\n' "$covered_count"
printf 'Missing live rows: %s\n' "$missing_count"

if [[ "$missing_count" != "0" ]]; then
  printf '\nMissing rows:\n'
  printf 'ndb_version\tdb_type\tos_type\tos_version\tdb_version\tmongodb_edition\tdeployment\n'
  cat "$MISSING_ROWS"

  if [[ "$SUGGEST_RUNS" == "true" ]]; then
    printf '\nSuggested commands for missing rows:\n'
    while IFS=$'\t' read -r ndb_version db_type os_type os_version db_version _mongodb_edition _deployment; do
      print_build_command "$ndb_version" "$db_type" "$os_type" "$os_version" "$db_version"
    done < "$MISSING_ROWS"
  fi

  exit 1
fi
