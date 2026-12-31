#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/catalog.sh
source "$ROOT_DIR/scripts/catalog.sh"

usage() {
  cat <<'EOF'
Usage: scripts/release_scaffold.sh NEW_VERSION --from OLD_VERSION [--dry-run]

Adds NEW_VERSION to every catalog entry that supports OLD_VERSION, and creates
ndb/NEW_VERSION with a review checklist.

Examples:
  scripts/release_scaffold.sh 2.12 --from 2.11
  scripts/release_scaffold.sh 2.12 --from 2.11 --dry-run
EOF
}

require_option_value() {
  local option=$1
  local remaining_args=$2
  if (( remaining_args < 2 )); then
    printf 'Error: %s requires a value.\n' "$option" >&2
    usage >&2
    exit 1
  fi
}

require_command() {
  local missing=()
  local cmd
  for cmd in "$@"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    printf 'Error: required commands not found: %s\n' "${missing[*]}" >&2
    exit 1
  fi
}

validate_version() {
  local label=$1
  local version=$2
  if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    printf 'Error: %s must look like 2.10 or 2.11, got: %s\n' "$label" "$version" >&2
    exit 1
  fi
}

NEW_VERSION=""
FROM_VERSION=""
DRY_RUN=false
STAGING_DIR=""
SCAFFOLD_COMPLETE=false
PUBLISHED_TARGETS=()

cleanup_staging() {
  local target
  if [[ "$SCAFFOLD_COMPLETE" != "true" ]] && (( ${#PUBLISHED_TARGETS[@]} > 0 )); then
    for target in "${PUBLISHED_TARGETS[@]}"; do
      rm -rf "$target"
    done
  fi
  if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
    rm -rf "$STAGING_DIR"
  fi
}
trap cleanup_staging EXIT

if [[ $# -gt 0 && "$1" != -* ]]; then
  NEW_VERSION=$1
  shift
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from)
      require_option_value "$1" "$#"
      FROM_VERSION=$2
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown parameter: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

if [[ -z "$NEW_VERSION" || -z "$FROM_VERSION" ]]; then
  usage >&2
  exit 1
fi

validate_version "NEW_VERSION" "$NEW_VERSION"
validate_version "OLD_VERSION" "$FROM_VERSION"

cd "$ROOT_DIR"
CATALOG_FILE="ndb/catalog.json"
require_command jq

catalog_require_version "$CATALOG_FILE" "$FROM_VERSION" || exit 1
if catalog_require_version "$CATALOG_FILE" "$NEW_VERSION" 2>/dev/null; then
  printf 'Error: NDB %s is already in %s\n' "$NEW_VERSION" "$CATALOG_FILE" >&2
  exit 1
fi
if [[ -e "ndb/${NEW_VERSION}" ]]; then
  printf 'Error: target already exists: ndb/%s\n' "$NEW_VERSION" >&2
  exit 1
fi

entry_count=$(jq --arg from "$FROM_VERSION" '[.[] | select(.ndb_versions | index($from))] | length' "$CATALOG_FILE")

if [[ "$DRY_RUN" == "true" ]]; then
  printf 'Would add NDB %s to the %s catalog entries that support %s\n' "$NEW_VERSION" "$entry_count" "$FROM_VERSION"
  printf 'Would create ndb/%s with REVIEW.md and unreviewed copies of the %s notes\n' "$NEW_VERSION" "$FROM_VERSION"
  exit 0
fi

STAGING_DIR=$(mktemp -d ".release-scaffold-${NEW_VERSION}.XXXXXX")
mkdir -p "$STAGING_DIR/docs"

jq --arg from "$FROM_VERSION" --arg new "$NEW_VERSION" \
  'map(if (.ndb_versions | index($from)) then .ndb_versions += [$new] else . end)' \
  "$CATALOG_FILE" > "$STAGING_DIR/catalog.json"
scripts/matrix_validate.sh "$STAGING_DIR/catalog.json"

# Copied notes still describe the previous release, so mark them as such.
for doc in "ndb/${FROM_VERSION}/ndb-${FROM_VERSION}-"*.md; do
  [[ -e "$doc" ]] || continue
  renamed=$(basename "$doc")
  renamed=${renamed/ndb-${FROM_VERSION}-/ndb-${NEW_VERSION}-}
  {
    printf '> **Unreviewed copy from NDB %s.** Every statement below still describes\n> %s and must be rewritten against the NDB %s release notes.\n\n' \
      "$FROM_VERSION" "$FROM_VERSION" "$NEW_VERSION"
    cat "$doc"
  } > "$STAGING_DIR/docs/$renamed"
done

cat > "$STAGING_DIR/docs/REVIEW.md" <<EOF
# NDB ${NEW_VERSION} Release Review

\`scripts/release_scaffold.sh\` added ${NEW_VERSION} to every catalog entry that
supports ${FROM_VERSION}. Review these items before building this release:

- For each entry in ndb/catalog.json listing ${NEW_VERSION}, confirm it against
  the NDB ${NEW_VERSION} release notes. Remove ${NEW_VERSION} from entries that are
  no longer supported.
- Where ${NEW_VERSION} needs different values (HA components, version ranges,
  package pins), remove ${NEW_VERSION} from the existing entry and add a separate
  entry for it. Editing the shared entry would change the older releases too.
- Add entries for combinations that are new in ${NEW_VERSION}.
- Confirm OS versions and source image entries exist in images.json.
- Confirm PostgreSQL extensions are available for each OS and DB version.
- Run scripts/matrix_validate.sh.
EOF

# Publish the notes first: if replacing the catalog fails, cleanup removes them
# and the catalog is untouched.
PUBLISHED_TARGETS+=("ndb/${NEW_VERSION}")
mv "$STAGING_DIR/docs" "ndb/${NEW_VERSION}"
cat "$STAGING_DIR/catalog.json" > "$CATALOG_FILE"
SCAFFOLD_COMPLETE=true

printf 'Added NDB %s to %s catalog entries and created ndb/%s\n' "$NEW_VERSION" "$entry_count" "$NEW_VERSION"
