#!/usr/bin/env bash
set -euo pipefail

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq is required to validate matrix files." >&2
  exit 1
fi

MATRIX_VALIDATE_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MATRIX_VALIDATE_ROOT_DIR=$(cd "${MATRIX_VALIDATE_SCRIPT_DIR}/.." && pwd)
# shellcheck source=scripts/source_images.sh
source "${MATRIX_VALIDATE_SCRIPT_DIR}/source_images.sh"
IMAGES_JSON_FILE="${MATRIX_VALIDATE_ROOT_DIR}/images.json"
# Keys have no whitespace by construction (source_image_key_for_os slugs),
# so a space-separated scalar is bash-3.2-safe here.
IMAGES_JSON_KEYS=""
if [[ -f "$IMAGES_JSON_FILE" ]]; then
  IMAGES_JSON_KEYS=$(jq -r 'keys[]' "$IMAGES_JSON_FILE" 2>/dev/null | tr '\n' ' ')
fi

if (( $# > 0 )); then
  MATRIX_FILES=("$@")
else
  MATRIX_FILES=("${MATRIX_VALIDATE_ROOT_DIR}/ndb/catalog.json")
fi

validate_matrix_file() {
  local matrix_file=$1
  local errors

  if [[ ! -f "$matrix_file" ]]; then
    echo "Matrix validation failed (${matrix_file}):" >&2
    echo "  - Catalog file not found: ${matrix_file}" >&2
    return 1
  fi

  if ! errors=$(jq -r '
    def trim_string: gsub("^\\s+|\\s+$"; "");
    def nonempty_string: type == "string" and (trim_string | length > 0);
    def display($value): if $value == null then "None" else ($value | tostring) end;
    def deployment_key($entry):
      if ($entry.deployment | type) == "array" then
        ($entry.deployment | map(tostring) | sort | join("+"))
      else
        ""
      end;
    def ctx($idx; $entry):
      "[\($idx)] \(display($entry.db_type // null)) | \(display($entry.os_type // null)) \(display($entry.os_version // null)) | \(display($entry.db_version // null))";

    if type != "array" then
      "Matrix must be a JSON array (got \(type))"
    else
      (
        to_entries[]
        | .key as $idx
        | .value as $entry
        | if ($entry | type) != "object" then
            "[\($idx)] entry must be an object (got \($entry | type))"
          else
            (
              ["engine", "db_type", "os_type", "os_version", "db_version", "provisioning_role"][]
              as $field
              | select((($entry | has($field)) | not) or (($entry[$field] | type) != "string") or (($entry[$field] | trim_string) == ""))
              | "\(ctx($idx; $entry)): missing, non-string, or empty field '\''\($field)'\''"
            ),
            (
              select(($entry.ndb_versions | type) != "array" or ($entry.ndb_versions | length) == 0 or any($entry.ndb_versions[]; (type != "string") or (test("^[0-9]+(\\.[0-9]+)+$") | not)))
              | "\(ctx($idx; $entry)): '\''ndb_versions'\'' must be a non-empty list of NDB versions such as [\"2.10\", \"2.11\"]"
            ),
            (
              select(($entry.ndb_versions | type) == "array" and (($entry.ndb_versions | length) != ($entry.ndb_versions | unique | length)))
              | "\(ctx($idx; $entry)): '\''ndb_versions'\'' must not contain duplicates"
            ),
            (
              select(($entry.db_version | type == "string") and ($entry.db_version | contains("/")))
              | "\(ctx($idx; $entry)): db_version contains '\''/'\'', split versions into distinct entries (\($entry.db_version | tojson))"
            ),
            (
              select(($entry.provisioning_role // null) == "postgresql" and ($entry.db_type // null) != "pgsql")
              | "\(ctx($idx; $entry)): provisioning_role '\''postgresql'\'' requires db_type '\''pgsql'\''"
            ),
            (
              select(($entry.provisioning_role // null) == "mongodb" and ($entry.db_type // null) != "mongodb")
              | "\(ctx($idx; $entry)): provisioning_role '\''mongodb'\'' requires db_type '\''mongodb'\''"
            ),
            (
              select(($entry.provisioning_role // null) == "mongodb" and ($entry.os_version | type) == "string" and ($entry.os_version | test("\\(")))
              | "\(ctx($idx; $entry)): os_version must not encode MongoDB topology; use deployment metadata instead"
            ),
            (
              select(($entry.provisioning_role // null) == "mongodb" and (($entry.mongodb_edition // "") | IN("community", "enterprise") | not))
              | "\(ctx($idx; $entry)): buildable MongoDB rows require mongodb_edition community or enterprise"
            ),
            (
              select(($entry.db_type // null) == "mongodb" and (($entry.deployment | type) != "array" or ($entry.deployment | length) == 0))
              | "\(ctx($idx; $entry)): MongoDB rows require deployment as a non-empty list"
            ),
            (
              select(($entry.db_type // null) == "mongodb" and ($entry.deployment | type) == "array")
              | select(any($entry.deployment[]; (. | IN("single-instance", "replica-set", "sharded-cluster") | not)))
              | "\(ctx($idx; $entry)): MongoDB deployment values must be single-instance, replica-set, or sharded-cluster"
            ),
            (
              select(($entry.db_type // null) == "mongodb" and ($entry.deployment | type) == "array" and (($entry.deployment | length) != ($entry.deployment | unique | length)))
              | "\(ctx($idx; $entry)): MongoDB deployment values must not contain duplicates"
            ),
            (
              select(($entry | has("extensions")))
              | "\(ctx($idx; $entry)): legacy '\''extensions'\'' is ambiguous; use '\''qualified_extensions'\'' for release-note metadata and --extensions for build-time selection"
            ),
            (
              select(($entry | has("extensions_empty_reason")))
              | "\(ctx($idx; $entry)): legacy '\''extensions_empty_reason'\'' is ambiguous; use '\''qualified_extensions_empty_reason'\''"
            ),
            (
              select(($entry | has("qualified_extensions")) and ($entry.qualified_extensions != null) and (($entry.qualified_extensions | type) != "array"))
              | "\(ctx($idx; $entry)): '\''qualified_extensions'\'' must be a list or omitted"
            ),
            (
              select(($entry.qualified_extensions | type) == "array" and any($entry.qualified_extensions[]; (nonempty_string | not)))
              | "\(ctx($idx; $entry)): '\''qualified_extensions'\'' must only contain non-empty strings"
            ),
            (
              select(
                ($entry.db_type // null) == "pgsql"
                and ($entry.provisioning_role // null) == "postgresql"
                and (
                  (($entry | has("qualified_extensions")) | not)
                  or ($entry.qualified_extensions == null)
                  or (($entry.qualified_extensions | type) == "array" and ($entry.qualified_extensions | length) == 0)
                )
                and (($entry.qualified_extensions_empty_reason // "") | nonempty_string | not)
              )
              | "\(ctx($idx; $entry)): buildable PostgreSQL rows with no qualified extensions must include non-empty '\''qualified_extensions_empty_reason'\''"
            ),
            (
              select(($entry | has("qualified_extensions_empty_reason")) and (($entry.qualified_extensions_empty_reason | nonempty_string) | not))
              | "\(ctx($idx; $entry)): '\''qualified_extensions_empty_reason'\'' must be a non-empty string when present"
            ),
            (
              select(($entry.qualified_extensions | type) == "array" and ($entry.qualified_extensions | length) > 0 and ($entry | has("qualified_extensions_empty_reason")))
              | "\(ctx($idx; $entry)): omit '\''qualified_extensions_empty_reason'\'' when '\''qualified_extensions'\'' contains values"
            ),
            (
              select(($entry | has("ha_components")) and ($entry.ha_components != null) and (($entry.ha_components | type) != "object"))
              | "\(ctx($idx; $entry)): '\''ha_components'\'' must be an object when present"
            ),
            (
              select(($entry.ha_components | type) == "object")
              | $entry.ha_components
              | to_entries[]
              | select((.key | nonempty_string | not) or ((.value | type) != "array") or any(.value[]; (nonempty_string | not)))
              | "\(ctx($idx; $entry)): ha_components['\''\(.key)'\''] must be a list of non-empty strings"
            ),
            (
              select(($entry | has("postgres_qualified_version_range")) and (($entry.postgres_qualified_version_range | nonempty_string) | not))
              | "\(ctx($idx; $entry)): '\''postgres_qualified_version_range'\'' must be a non-empty string when present"
            ),
            (
              select(($entry | has("postgres_package_version_prefix")) and (($entry.postgres_package_version_prefix | nonempty_string) | not))
              | "\(ctx($idx; $entry)): '\''postgres_package_version_prefix'\'' must be a non-empty string when present"
            ),
            (
              select(($entry.postgres_package_version_prefix | type) == "string" and (($entry.postgres_package_version_prefix | test("^[0-9]+(\\.[0-9]+)*$")) | not))
              | "\(ctx($idx; $entry)): '\''postgres_package_version_prefix'\'' must be a numeric version prefix such as 16.12"
            ),
            (
              select(($entry.db_type // null) == "pgsql" and ($entry.db_version | type) == "string" and ($entry.postgres_package_version_prefix | type) == "string")
              | select((($entry.postgres_package_version_prefix == $entry.db_version) or ($entry.postgres_package_version_prefix | startswith($entry.db_version + "."))) | not)
              | "\(ctx($idx; $entry)): '\''postgres_package_version_prefix'\'' must match db_version major \($entry.db_version | tojson)"
            ),
            (
              select(($entry.postgres_package_version_prefix | type) == "string" and (($entry.postgres_qualified_version_range // "") | nonempty_string | not))
              | "\(ctx($idx; $entry)): PostgreSQL package pins must include '\''postgres_qualified_version_range'\'' for release-note traceability"
            ),
            (
              select(($entry | has("postgres_package_use_archive")) and (($entry.postgres_package_use_archive | type) != "boolean"))
              | "\(ctx($idx; $entry)): '\''postgres_package_use_archive'\'' must be true or false when present"
            ),
            (
              select(($entry.postgres_package_use_archive // false) == true and (($entry.postgres_package_version_prefix // "") | nonempty_string | not))
              | "\(ctx($idx; $entry)): '\''postgres_package_use_archive'\'' requires '\''postgres_package_version_prefix'\''"
            ),
            (
              $entry
              | keys[]
              | select(IN("ndb_versions", "engine", "db_type", "os_type", "os_version", "db_version", "provisioning_role", "qualified_extensions", "qualified_extensions_empty_reason", "ha_components", "postgres_qualified_version_range", "postgres_package_version_prefix", "postgres_package_use_archive", "mongodb_edition", "deployment", "notes") | not)
              | "\(ctx($idx; $entry)): unknown key '\''\(.)'\''; extend the allowlist in scripts/matrix_validate.sh when adding schema fields"
            ),
            (
              select((($entry.provisioning_role // "") | nonempty_string) and (($entry.provisioning_role | IN("postgresql", "mongodb", "metadata")) | not))
              | "\(ctx($idx; $entry)): provisioning_role must be one of postgresql, mongodb, metadata (got \($entry.provisioning_role | tojson))"
            ),
            (
              select(($entry.postgres_package_version_prefix | type) == "string" and ((($entry.os_type // "") | IN("Debian", "Ubuntu Linux")) | not))
              | "\(ctx($idx; $entry)): '\''postgres_package_version_prefix'\'' is supported on Debian and Ubuntu Linux rows only; RHEL-family packages are never patch-pinned"
            ),
            (
              select(($entry.provisioning_role // null) == "postgresql" and ((($entry.ha_components | type) != "object") or (($entry.ha_components | length) == 0)))
              | "\(ctx($idx; $entry)): buildable PostgreSQL rows require non-empty '\''ha_components'\'' (NDB software profile creation checks HA binaries)"
            ),
            (
              select(($entry | has("notes")) and (($entry.notes | nonempty_string) | not))
              | "\(ctx($idx; $entry)): '\''notes'\'' must be a non-empty string when present"
            )
          end
      ),
      (
        # Checked per NDB version: two entries may describe the same database and
        # OS only when they belong to different releases.
        [.[] | select(type == "object") | . as $e
          | (if ($e.ndb_versions | type) == "array" then $e.ndb_versions[] else null end) as $v
          | $e + {ndb_version: $v}]
        | group_by([
            .ndb_version,
            .db_type,
            .os_type,
            .os_version,
            .db_version,
            (.mongodb_edition // ""),
            deployment_key(.),
            (.provisioning_role // "")
          ])[]
        | select(length > 1)
        | .[0] as $entry
        | "\(ctx("duplicate"; $entry)): duplicate combination [ndb_version=\($entry.ndb_version | tojson), db_type=\($entry.db_type | tojson), os_type=\($entry.os_type | tojson), os_version=\($entry.os_version | tojson), db_version=\($entry.db_version | tojson), mongodb_edition=\(($entry.mongodb_edition // "") | tojson), deployment=\(deployment_key($entry) | tojson), provisioning_role=\(($entry.provisioning_role // "") | tojson)]"
      ),
      (
        # Entries that differ only in ndb_versions describe one image.
        [.[] | select(type == "object")]
        | group_by(del(.ndb_versions))[]
        | select(length > 1)
        | "\(ctx("split"; .[0])): \(length) entries differ only in '\''ndb_versions'\''; merge them into one"
      )
    end
  ' "$matrix_file" 2>&1); then
    echo "Matrix validation failed (${matrix_file}):" >&2
    printf '%s\n' "$errors" | sed 's/^/  - /' >&2
    return 1
  fi

  # Coverage runs in bash (not jq) because it needs the shared
  # source_image_key_for_os mapping. images.json keys are loaded once per
  # run (IMAGES_JSON_KEYS below) instead of one jq spawn per row pair.
  local os_type os_version image_key known_key covered
  if [[ -z "$IMAGES_JSON_KEYS" ]]; then
    errors+=${errors:+$'\n'}"[coverage] images.json missing or empty at ${IMAGES_JSON_FILE}"
  else
    while IFS=$'\t' read -r os_type os_version; do
      [[ -n "$os_type" && -n "$os_version" ]] || continue
      image_key=$(source_image_key_for_os "$os_type" "$os_version")
      covered=false
      for known_key in $IMAGES_JSON_KEYS; do
        if [[ "$known_key" == "$image_key" ]]; then
          covered=true
          break
        fi
      done
      if [[ "$covered" != "true" ]]; then
        errors+=${errors:+$'\n'}"[coverage] ${os_type} ${os_version}: no images.json entry for derived source-image key '${image_key}'"
      fi
    done < <(jq -r '
      if type == "array" then
        ([.[] | select(type == "object")
          | select((.provisioning_role // "postgresql") != "metadata")
          | [(.os_type // ""), (.os_version // "")]]
         | unique[] | @tsv)
      else empty end
    ' "$matrix_file" 2>/dev/null || true)
  fi

  if [[ -n "$errors" ]]; then
    echo "Matrix validation failed (${matrix_file}):" >&2
    printf '%s\n' "$errors" | sed 's/^/  - /' >&2
    return 1
  fi

  echo "Matrix validation succeeded (${matrix_file})"
}

has_errors=false
for matrix_file in "${MATRIX_FILES[@]}"; do
  if ! validate_matrix_file "$matrix_file"; then
    has_errors=true
  fi
done

if [[ "$has_errors" == "true" ]]; then
  exit 1
fi
