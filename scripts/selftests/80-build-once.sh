#!/usr/bin/env bash
# Sourced by scripts/selftest.sh; defines run_*_tests suite functions.
# shellcheck shell=bash

# A copy of the build inputs, so tests can change them.
build_once_repo() {
  local repo=$1
  mkdir -p "$repo/packer/http" "$repo/customizations/local" "$repo/ndb" "$repo/manifests"
  cp "$ROOT_DIR/build.sh" "$ROOT_DIR/images.json" "$repo/"
  cp -R "$ROOT_DIR/scripts" "$ROOT_DIR/ansible" "$repo/"
  cp "$ROOT_DIR"/packer/*.hcl "$repo/packer/"
  cp "$ROOT_DIR"/packer/http/* "$repo/packer/http/"
  cp "$ROOT_DIR/ndb/catalog.json" "$repo/ndb/"
  cp -R "$ROOT_DIR/customizations/profiles" "$ROOT_DIR/customizations/examples" "$repo/customizations/"
  printf 'local\n' > "$repo/customizations/local/README.md"
}

BUILD_ONCE_ROW=(--ci --db-type pgsql --os "Rocky Linux" --os-version 9.7 --db-version 18)

# build_once_key REPO [build.sh option...]: an option given twice takes its last value.
build_once_key() {
  local repo=$1 key
  shift
  key=$(SKIP_MATRIX_VALIDATION=true "$repo/build.sh" --dry-run --ndb-version 2.10 "${BUILD_ONCE_ROW[@]}" "$@" 2>&1 \
    | sed -n 's/^  Build key: //p')
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || fail "no build key for: $*"
  printf '%s\n' "$key"
}

run_build_key_tests() {
  local tmpdir repo base file source
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  repo="$tmpdir/repo"
  build_once_repo "$repo"
  base=$(build_once_key "$repo")

  same() { [[ "$2" == "$base" ]] || fail "build key changed with $1"; }
  differs() { [[ "$2" != "$base" ]] || fail "build key did not change with $1"; }

  # What does not reach the image.
  same "the NDB version" "$(build_once_key "$repo" --ndb-version 2.11)"
  same "validation options" "$(build_once_key "$repo" --validate --validate-artifact --manifest)"
  same "RHEL credentials" "$(NDB_RHEL_ORGID=org NDB_RHEL_ACTIVATIONKEY=secret build_once_key "$repo")"
  same "the default disk size set explicitly" "$(PKR_VAR_vm_disk_size_gb=40 build_once_key "$repo")"
  mv "$repo" "$tmpdir/moved"
  same "the checkout directory" "$(build_once_key "$tmpdir/moved")"
  mv "$tmpdir/moved" "$repo"

  # What does.
  differs "the disk size" "$(PKR_VAR_vm_disk_size_gb=50 build_once_key "$repo")"
  differs "the boot type" "$(PKR_VAR_boot_type=legacy build_once_key "$repo")"
  differs "the extensions" "$(build_once_key "$repo" --extensions pgvector)"
  differs "the database version" "$(build_once_key "$repo" --db-version 17)"
  differs "the source image UUID" "$(build_once_key "$repo" --source-image-uuid other)"
  differs "the source image name" "$(build_once_key "$repo" --source-image-name other)"

  source="$tmpdir/source.qcow2"
  printf 'one' > "$source"
  file=$(build_once_key "$repo" --source-image-uri "$source")
  differs "a local source image" "$file"
  printf 'two' > "$source"
  [[ "$(build_once_key "$repo" --source-image-uri "$source")" != "$file" ]] \
    || fail "build key did not change with the content of a local source image"

  for file in ansible/roles/common/tasks/main.yml ansible/playbooks/site.yml packer/http/user-data \
    packer/database.pkr.hcl; do
    cp "$repo/$file" "$tmpdir/original"
    printf '\n# changed\n' >> "$repo/$file"
    differs "$file" "$(build_once_key "$repo")"
    cp "$tmpdir/original" "$repo/$file"
  done
  printf 'x\n' > "$repo/ansible/roles/common/new-file"
  differs "a new role file" "$(build_once_key "$repo")"
  rm "$repo/ansible/roles/common/new-file"

  jq 'map(if .ha_components.patroni then .ha_components.patroni = ["0.0.1"] else . end)' \
    "$ROOT_DIR/ndb/catalog.json" > "$repo/ndb/catalog.json"
  differs "the HA component versions" "$(build_once_key "$repo")"
  jq 'map(.notes = "reworded")' "$ROOT_DIR/ndb/catalog.json" > "$repo/ndb/catalog.json"
  same "catalog notes, or after restoring every input" "$(build_once_key "$repo")"

  pass "build key follows everything that determines the image"
}

run_build_key_customization_tests() {
  local tmpdir variant repo base
  command -v ansible-playbook >/dev/null 2>&1 || fail "ansible-playbook is required for this suite"
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN

  # Reading a profile takes seconds, so the variants run at the same time, each
  # in its own copy. The profile is outside the customizations directory.
  for variant in unchanged none profile.yml vars.yml roles/corp/tasks/main.yml; do
    repo="$tmpdir/${variant//\//-}"
    build_once_repo "$repo"
    mkdir -p "$repo/corp/roles/corp/tasks"
    printf -- '---\n' > "$repo/corp/roles/corp/tasks/main.yml"
    printf 'setting: one\n' > "$repo/corp/vars.yml"
    cat > "$repo/corp/profile.yml" <<'YAML'
name: build-key-test
description: Profile with its own roles and variables
vars_files: [corp/vars.yml]
extra_role_paths: [corp/roles]
phases:
  post_common:
    roles: [corp]
YAML
    if [[ "$variant" == "none" ]]; then
      build_once_key "$repo" > "$repo/key" &
      continue
    fi
    [[ "$variant" == "unchanged" ]] || printf '# changed\n' >> "$repo/corp/$variant"
    build_once_key "$repo" --customization-profile corp/profile.yml > "$repo/key" &
  done
  wait

  base=$(cat "$tmpdir/unchanged/key")
  [[ -n "$base" ]] || fail "no build key for a customized build"
  for variant in none profile.yml vars.yml roles/corp/tasks/main.yml; do
    [[ -s "$tmpdir/${variant//\//-}/key" ]] || fail "no build key for variant: $variant"
    [[ "$(cat "$tmpdir/${variant//\//-}/key")" != "$base" ]] || fail "build key did not change with customization: $variant"
  done

  pass "build key follows customization profiles, variables and roles"
}

run_build_reuse_tests() {
  local tmpdir repo key output manifest
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  repo="$tmpdir/repo"
  output="$tmpdir/out"
  build_once_repo "$repo"
  printf 'ssh-rsa test\n' > "$repo/packer/id_rsa.pub"
  printf 'test\n' > "$repo/packer/id_rsa"
  mkdir "$tmpdir/bin"
  # Prism answers for an image only while the in-prism file exists.
  cat > "$tmpdir/bin/curl" <<SH
#!/usr/bin/env bash
while [[ \$# -gt 0 ]]; do
  [[ "\$1" == "-o" ]] && response=\$2
  shift
done
printf '{}' > "\$response"
if [[ -e "$tmpdir/in-prism" ]]; then printf 200; else printf 404; fi
SH
  cat > "$tmpdir/bin/packer" <<SH
#!/usr/bin/env bash
touch "$tmpdir/packer-ran"
exit 1
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$tmpdir/bin/ssh"
  chmod +x "$tmpdir"/bin/*

  key=$(build_once_key "$repo" --source-image-uuid source)
  manifest="$repo/manifests/earlier.json"
  # write_manifest AGE_DAYS IN_GUEST [KEY] [STATUS]
  write_manifest() {
    jq -n --argjson age "$1" --arg in_guest "$2" --arg key "${3:-$key}" --arg status "${4:-success}" '
      {status: $status, image_name: "earlier", build: {key: $key},
       finished_at: (now - $age * 86400 | floor | todateiso8601),
       artifact: {image_uuid: "image-uuid"}, validation: {in_guest: $in_guest, artifact: "not-requested"}}' > "$manifest"
  }
  # live EXPECTED(reuse|build) DESCRIPTION [option...]
  live() {
    local expected=$1 description=$2 status=0 actual=build
    shift 2
    rm -f "$tmpdir/packer-ran"
    PATH="$tmpdir/bin:$PATH" SKIP_MATRIX_VALIDATION=true PKR_VAR_pc_username=u PKR_VAR_pc_password=p \
      PKR_VAR_pc_ip=prism.invalid PKR_VAR_cluster_name=c PKR_VAR_subnet_name=s \
      "$repo/build.sh" --ndb-version 2.11 "${BUILD_ONCE_ROW[@]}" --source-image-uuid source "$@" >"$output" 2>&1 || status=$?
    if [[ "$status" == 0 && ! -e "$tmpdir/packer-ran" ]] && grep -q "Reusing image: earlier" "$output"; then
      actual=reuse
    fi
    [[ "$actual" == "$expected" ]] || fail "$description: expected $expected, got: $(cat "$output")"
    [[ "$expected" == reuse || -e "$tmpdir/packer-ran" ]] || fail "$description: stopped before Packer: $(cat "$output")"
  }

  touch "$tmpdir/in-prism"
  write_manifest 1 passed
  live reuse "identical image, for another NDB version"
  live reuse "validated image" --validate
  live build "artifact validation not done" --validate-artifact
  live build "--rebuild" --rebuild
  NDB_IMAGE_MAX_AGE_DAYS=0 live build "reuse switched off by age"
  printf '{' > "$repo/manifests/damaged.json"
  live reuse "another manifest is damaged"
  write_manifest 31 passed
  live build "image older than 30 days"
  NDB_IMAGE_MAX_AGE_DAYS=60 live reuse "longer maximum age"
  write_manifest 1 not-requested
  live build "in-guest validation not done" --validate
  write_manifest 1 passed "" failed
  live build "failed earlier build"
  write_manifest 1 passed other-key
  live build "different inputs"
  write_manifest 1 passed
  rm "$tmpdir/in-prism"
  live build "image deleted from Prism"

  SKIP_MATRIX_VALIDATION=true "$repo/build.sh" --dry-run --ndb-version 2.10 "${BUILD_ONCE_ROW[@]}" --source-image-uuid source >"$output" 2>&1
  grep -q "Plan: reuse earlier (built .*) if it is still in Prism" "$output" || fail "dry run did not show the reusable image"

  # A new build records what a later run needs to reuse it.
  rm "$repo"/manifests/*.json
  live build "manifest of a new build" --manifest
  jq -e --arg key "$key" '.build.key == $key and .build.ndb_versions == ["2.10","2.11"]
    and (.build.inputs | tostring | test("activation") | not)' "$repo"/manifests/*.json >/dev/null \
    || fail "manifest does not record the build key and NDB versions"

  pass "build.sh reuses an identical image only when it is safe"
}

run_test_suite_builds_images_once_tests() {
  local output images
  images=$(jq '[.[] | select(.provisioning_role != "metadata")] | length' "$ROOT_DIR/ndb/catalog.json")
  output=$("$ROOT_DIR/test.sh" --dry-run --all-db-types --allow-rhel --max-parallel 8 2>&1) || fail "full matrix dry run failed"
  grep -q "^Images selected: ${images}$" <<<"$output" || fail "full matrix dry run did not plan ${images} builds"
  [[ "$(sed -n 's/^  Build key: //p' <<<"$output" | sort -u | wc -l | tr -d ' ')" == "$images" ]] \
    || fail "catalog entries do not have distinct build keys"
  pass "test.sh plans one build per distinct image"
}
