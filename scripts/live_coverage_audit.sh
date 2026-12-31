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
CERTIFICATION_DIR="$ROOT_DIR/certifications"
SUGGEST_RUNS=false
SOURCE_IMAGE_UUID_MAP_RAW=""
CUSTOMIZATION_PROFILE=""
SOURCE_IMAGE_UUID_KEYS=()
SOURCE_IMAGE_UUID_VALUES=()

usage() {
  cat <<'EOF'
Usage: scripts/live_coverage_audit.sh [--suggest-runs] [--customization-profile PROFILE] [--source-image-uuid-map MAP] [--manifest-dir DIR] [--certification-dir DIR] [--include-ndb LIST] [--catalog FILE]

Reports how many of the images in the support catalog are built, and how many
NDB version pairings are certified. Exits non-zero until both are complete.

A pairing is certified when scripts/ndb_e2e_validate.sh passed for the newest
validated build of the image on that NDB version.

An image is counted as built only when a manifest records:
  status == success
  validation.in_guest == passed
  validation.artifact == passed
  cleanup.artifact_validation_vm == deleted

Options:
  --suggest-runs                 Print one validated build.sh command for each missing image.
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
    --certification-dir)
      require_option_value "$1" "$#"
      CERTIFICATION_DIR=$2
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

# read_records DIR FILTER: one JSON array of the records that pass FILTER. Files
# are read separately, so a damaged one is reported instead of hiding the rest.
read_records() {
  local dir=$1 filter=$2 file
  if [[ -d "$dir" ]]; then
    while IFS= read -r file; do
      jq -c "$filter" "$file" 2>/dev/null || printf 'Warning: ignoring unreadable record: %s\n' "$file" >&2
    done < <(find "$dir" -maxdepth 1 -type f -name '*.json' | sort)
  fi | jq -s .
}

read_records "$MANIFEST_DIR" '
  select(.status == "success")
  | select(.validation.in_guest == "passed")
  | select(.validation.artifact == "passed")
  | select(.cleanup.artifact_validation_vm == "deleted")
  | {image_name, finished_at, matrix_row}' > "$TMPDIR/manifests.json"
read_records "$CERTIFICATION_DIR" '
  select(.status == "certified") | {image_name, ndb_version}' > "$TMPDIR/certifications.json"

# An image is the newest validated build with the content an entry asks for.
# A pairing is certified only if that same image passed on that NDB version.
REPORT=$(catalog_images "$CATALOG_FILE" ${INCLUDE_NDB[@]+"${INCLUDE_NDB[@]}"} | jq \
  --slurpfile manifests "$TMPDIR/manifests.json" \
  --slurpfile certifications "$TMPDIR/certifications.json" "$CATALOG_IMAGE_SPEC_JQ"'
  [ .[]
    | select(.provisioning_role == "postgresql" or .provisioning_role == "mongodb")
    | . as $entry
    | ([$manifests[0][] | select((.matrix_row // {} | image_spec) == ($entry | image_spec))]
        | max_by(.finished_at // "") | .image_name // null) as $image
    | $entry + {
        image: $image,
        certified: [.ndb_versions[] as $v
          | select($image != null and any($certifications[0][]; .image_name == $image and .ndb_version == $v)) | $v]
      }
  ]')

count() {
  jq "$1" <<<"$REPORT"
}

image_count=$(count 'length')
built_count=$(count 'map(select(.image)) | length')
pairing_count=$(count 'map(.ndb_versions | length) | add // 0')
certified_count=$(count 'map(.certified | length) | add // 0')

printf 'Images built and validated: %s of %s\n' "$built_count" "$image_count"
printf 'NDB version pairings certified: %s of %s\n' "$certified_count" "$pairing_count"

if (( built_count < image_count )); then
  printf '\nMissing images:\n'
  printf 'ndb_versions\tdb_type\tos_type\tos_version\tdb_version\tmongodb_edition\tdeployment\n'
  jq -r '.[] | select(.image | not)
    | [(.ndb_versions | join(",")), .db_type, .os_type, .os_version, .db_version,
       (.mongodb_edition // ""), ((.deployment // []) | join("+"))] | @tsv' <<<"$REPORT"

  if [[ "$SUGGEST_RUNS" == "true" ]]; then
    printf '\nSuggested commands for missing images:\n'
    while IFS=$'\t' read -r ndb_version db_type os_type os_version db_version; do
      print_build_command "$ndb_version" "$db_type" "$os_type" "$os_version" "$db_version"
    done < <(jq -r '.[] | select(.image | not)
      | [.ndb_version, .db_type, .os_type, .os_version, .db_version] | @tsv' <<<"$REPORT")
  fi
fi

READY=$(jq -r '.[] | select(.image) | . as $entry | (.ndb_versions - .certified)[]
  | [., $entry.image] | @tsv' <<<"$REPORT")
if [[ -n "$READY" ]]; then
  printf '\nBuilt but not certified:\n'
  printf 'ndb_version\timage\n%s\n' "$READY"

  if [[ "$SUGGEST_RUNS" == "true" ]]; then
    printf '\nSuggested commands for certification, each against an NDB server of that version:\n'
    while IFS= read -r ndb_version; do
      printf 'scripts/ndb_e2e_validate.sh --ndb-version %q\n' "$ndb_version"
    done < <(cut -f1 <<<"$READY" | sort -u)
  fi
fi

if (( built_count < image_count || certified_count < pairing_count )); then
  exit 1
fi
