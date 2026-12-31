#!/usr/bin/env bash
# Sourced library: read the support catalog (ndb/catalog.json).
#
# Each catalog entry describes one image and lists the NDB releases that
# support it in ndb_versions. Consumers work on rows, one per entry and NDB
# version, with a single ndb_version field.

# Print every NDB version in the catalog, oldest first.
catalog_versions() {
  jq -r '[.[].ndb_versions[]] | unique | sort_by(split(".") | map(tonumber)) | .[]' "$1"
}

# catalog_rows FILE [VERSION...]
# Print a JSON array of rows, grouped by version, oldest first. With versions
# given, only those are included.
catalog_rows() {
  local catalog=$1
  shift
  jq '
    . as $entries
    | ($ARGS.positional) as $wanted
    | [
        ([.[].ndb_versions[]] | unique | sort_by(split(".") | map(tonumber)) | .[]) as $version
        | select(($wanted | length) == 0 or ($wanted | index($version)))
        | $entries[]
        | select(.ndb_versions | index($version))
        | {ndb_version: $version} + del(.ndb_versions)
      ]
  ' "$catalog" --args ${@+"$@"}
}

# Fail with a useful message when a version is not in the catalog.
catalog_require_version() {
  local catalog=$1 wanted=$2 version known=""
  while IFS= read -r version; do
    if [[ "$version" == "$wanted" ]]; then
      return 0
    fi
    known+="${known:+, }${version}"
  done < <(catalog_versions "$catalog")
  printf 'Error: NDB version %s is not in %s (known versions: %s).\n' "$wanted" "$catalog" "${known:-none}" >&2
  return 1
}

# catalog_images FILE [VERSION...]
# Print a JSON array with one item per image: ndb_versions holds the selected
# releases that share it, and ndb_version one of them to build it with.
catalog_images() {
  local catalog=$1
  shift
  jq '
    ($ARGS.positional) as $wanted
    | [
        .[]
        | .ndb_versions |= (map(select(. as $v | ($wanted | length) == 0 or ($wanted | index($v))))
            | sort_by(split(".") | map(tonumber)))
        | select(.ndb_versions | length > 0)
        | {ndb_version: .ndb_versions[0]} + .
      ]
  ' "$catalog" --args ${@+"$@"}
}

# jq function: the part of a row, entry or recorded matrix_row that decides
# what the image contains. Rows with equal specs share an image.
# shellcheck disable=SC2034  # used by the scripts that source this library
CATALOG_IMAGE_SPEC_JQ='
  def image_spec:
    del(.ndb_version, .ndb_versions, .engine, .notes, .qualified_extensions_empty_reason);
'
