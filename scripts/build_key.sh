#!/usr/bin/env bash
# Sourced library: identify an image by everything that determines its content,
# and find an earlier build that can be reused.
#
# The key covers inputs, not exact output: most packages are not pinned, so the
# same key can give newer packages next month. That is why reuse has a maximum
# age.

build_key_hash_stdin() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum) || return 1
  else
    digest=$(shasum -a 256) || return 1
  fi
  printf '%s\n' "${digest%% *}"
}

# build_key_hash_paths BASE PATH...
# One digest over the names and contents of every file under the given paths.
# Names are relative to BASE, so the digest does not depend on where the
# repository is checked out. Any missing or unreadable path is an error: a key
# that silently skipped an input could reuse the wrong image.
build_key_hash_paths() {
  local base=$1 listing
  shift
  listing=$(
    set -o pipefail
    cd "$base" || exit 1
    find -L "$@" -type f \
      ! -name '.DS_Store' ! -name '*.pyc' ! -name '*.retry' \
      -exec bash -c '
        if command -v sha256sum >/dev/null 2>&1; then exec sha256sum "$@"; fi
        exec shasum -a 256 "$@"
      ' _ {} + | LC_ALL=C sort
  ) || return 1
  [[ -n "$listing" ]] || return 1
  build_key_hash_stdin <<<"$listing"
}

# The value Packer will use: the PKR_VAR_ override, else the declared default.
build_key_packer_var() {
  local name=$1 file=$2 env_name="PKR_VAR_$1"
  if [[ -n "${!env_name:-}" ]]; then
    printf '%s\n' "${!env_name}"
    return
  fi
  sed -n "/^variable \"${name}\"/,/^}/s/^ *default *= *\"\{0,1\}\([^\"]*\)\"\{0,1\} *\$/\1/p" "$file"
}

# build_key_source_identity KIND VALUE
# A local file is identified by its content. Anything else is identified by its
# address, so a download URL whose content changes keeps the same identity.
build_key_source_identity() {
  local kind=$1 value=$2 path digest
  if [[ "$kind" == "uri" ]]; then
    path=${value#file://}
    if [[ -f "$path" ]]; then
      digest=$(build_key_hash_stdin <"$path") || return 1
      printf 'file-sha256:%s\n' "$digest"
      return
    fi
  fi
  printf '%s:%s\n' "$kind" "$value"
}

# build_key_from_inputs JSON: the key is independent of field order.
build_key_from_inputs() {
  local canonical
  canonical=$(jq -S -c . <<<"$1") || return 1
  build_key_hash_stdin <<<"$canonical"
}

# build_key_candidates MANIFEST_DIR KEY MAX_AGE_DAYS NEED_IN_GUEST NEED_ARTIFACT
# Print "image_uuid<TAB>image_name<TAB>finished_at" for each successful build
# with this key, newest first. The caller must still check Prism.
build_key_candidates() {
  local manifest_dir=$1 key=$2 max_age_days=$3 need_in_guest=$4 need_artifact=$5
  local manifest manifests=()
  for manifest in "$manifest_dir"/*.json; do
    [[ -f "$manifest" ]] && manifests+=("$manifest")
  done
  (( ${#manifests[@]} > 0 )) || return 0

  # Read each file on its own, so one damaged manifest cannot hide the others.
  for manifest in "${manifests[@]}"; do
    jq -r --arg key "$key" --argjson max_age "$max_age_days" \
      --argjson in_guest "$need_in_guest" --argjson artifact "$need_artifact" '
      select(.status == "success" and .build.key? == $key)
      | select((.artifact.image_uuid // "") != "" and (.finished_at // "") != "")
      | select((now - (.finished_at | fromdateiso8601)) < ($max_age * 86400))
      | select(($in_guest | not) or .validation.in_guest == "passed")
      | select(($artifact | not) or .validation.artifact == "passed")
      | [.artifact.image_uuid, .image_name, .finished_at] | @tsv
    ' "$manifest" 2>/dev/null || printf 'Warning: ignoring unreadable manifest: %s\n' "$manifest" >&2
  done | sort -t "$(printf '\t')" -k3,3r
}
