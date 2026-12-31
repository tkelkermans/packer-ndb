#!/usr/bin/env bash
# Sourced by scripts/selftest.sh; defines run_*_tests suite functions.
# shellcheck shell=bash

run_test_harness_tests() {
  local tmpdir marker
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  marker="$tmpdir/second-build-finished"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "1",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "2",
    "provisioning_role": "postgresql"
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
  esac
  shift
done
if [[ "$db_version" == "1" ]]; then
  exit 17
fi
sleep 1
touch "${NDB_SELFTEST_SECOND_BUILD_MARKER:?}"
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  if (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_SECOND_BUILD_MARKER="$marker" ./test.sh --include-ndb 9.99 --max-parallel 2 >/dev/null 2>&1
  ); then
    fail "test harness failure unexpectedly passed"
  fi

  [[ -e "$marker" ]] || fail "test harness did not drain active parallel build"
  pass "test harness drains active builds"
}
run_test_harness_extensions_only_tests() {
  local tmpdir build_log harness_stderr
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  build_log="$tmpdir/builds.log"
  harness_stderr="$tmpdir/test-harness.err"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "1",
    "provisioning_role": "postgresql",
    "qualified_extensions": ["pg_stat_statements"]
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "2",
    "provisioning_role": "postgresql",
    "qualified_extensions": [],
    "qualified_extensions_empty_reason": "self-test row without extension coverage"
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
extension_selection=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
    --extensions)
      extension_selection=$2
      shift
      ;;
  esac
  shift
done
printf '%s|%s\n' "$db_version" "$extension_selection" >> "${NDB_SELFTEST_BUILD_LOG:?}"
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" ./test.sh --include-ndb 9.99 --extensions-only >/dev/null 2>"$harness_stderr"
  ) || fail "test harness extensions-only run failed"

  [[ "$(cat "$build_log")" == "1|all-qualified" ]] || fail "test harness extensions-only did not limit builds to extension rows with all-qualified"
  [[ ! -s "$harness_stderr" ]] || fail "test harness extensions-only wrote unexpected stderr: $(cat "$harness_stderr")"
  pass "test harness extensions-only filter"
}
run_test_harness_build_stdin_isolation_tests() {
  local tmpdir build_log
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  build_log="$tmpdir/builds.log"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "1",
    "provisioning_role": "postgresql",
    "qualified_extensions": ["pg_stat_statements"]
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "2",
    "provisioning_role": "postgresql",
    "qualified_extensions": ["pg_stat_statements"]
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
  esac
  shift
done
cat >/dev/null
printf '%s\n' "$db_version" >> "${NDB_SELFTEST_BUILD_LOG:?}"
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" ./test.sh --include-ndb 9.99 --extensions-only --max-parallel 1 >/dev/null 2>&1
  ) || fail "test harness stdin isolation run failed"

  [[ "$(tr '\n' ',' < "$build_log")" == "1,2," ]] || fail "test harness let a build consume remaining matrix rows"
  pass "test harness isolates build stdin"
}
run_test_harness_continue_on_error_tests() {
  local tmpdir build_log
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  build_log="$tmpdir/builds.log"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "1",
    "provisioning_role": "postgresql",
    "qualified_extensions": ["pg_stat_statements"]
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "2",
    "provisioning_role": "postgresql",
    "qualified_extensions": ["pg_stat_statements"]
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
  esac
  shift
done
printf '%s\n' "$db_version" >> "${NDB_SELFTEST_BUILD_LOG:?}"
if [[ "$db_version" == "1" ]]; then
  exit 17
fi
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  if (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" ./test.sh --include-ndb 9.99 --extensions-only --continue-on-error >/dev/null 2>&1
  ); then
    fail "test harness continue-on-error unexpectedly passed despite one failed build"
  fi

  [[ "$(tr '\n' ',' < "$build_log")" == "1,2," ]] || fail "test harness continue-on-error did not run all requested rows"
  pass "test harness continue-on-error coverage"
}
run_test_harness_source_image_uuid_map_tests() {
  local tmpdir build_log
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  build_log="$tmpdir/builds.log"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "MongoDB",
    "db_type": "mongodb",
    "os_type": "Rocky Linux",
    "os_version": "9.7",
    "db_version": "1",
    "provisioning_role": "mongodb",
    "mongodb_edition": "community",
    "deployment": ["single-instance"]
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "MongoDB",
    "db_type": "mongodb",
    "os_type": "Ubuntu Linux",
    "os_version": "22.04",
    "db_version": "2",
    "provisioning_role": "mongodb",
    "mongodb_edition": "community",
    "deployment": ["single-instance"]
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
source_image_uuid=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
    --source-image-uuid)
      source_image_uuid=$2
      shift
      ;;
  esac
  shift
done
printf '%s|%s\n' "$db_version" "$source_image_uuid" >> "${NDB_SELFTEST_BUILD_LOG:?}"
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" ./test.sh --include-ndb 9.99 --include-db-type mongodb --source-image-uuid-map rocky-linux-9.7=rocky-uuid,ubuntu-linux-22.04=ubuntu-uuid --max-parallel 1 >/dev/null 2>&1
  ) || fail "test harness source image UUID map run failed"

  [[ "$(cat "$build_log")" == $'1|rocky-uuid\n2|ubuntu-uuid' ]] || fail "test harness did not pass per-source image UUIDs"
  pass "test harness source image UUID map"
}
run_test_harness_preflight_tests() {
  local tmpdir build_log
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  build_log="$tmpdir/builds.log"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.7",
    "db_version": "1",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Ubuntu Linux",
    "os_version": "22.04",
    "db_version": "2",
    "provisioning_role": "postgresql"
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
preflight=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
    --preflight)
      preflight=true
      ;;
  esac
  shift
done
printf '%s|%s\n' "$db_version" "$preflight" >> "${NDB_SELFTEST_BUILD_LOG:?}"
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" ./test.sh --include-ndb 9.99 --preflight --max-parallel 1 >/dev/null 2>&1
  ) || fail "test harness preflight run failed"

  [[ "$(cat "$build_log")" == $'1|true\n2|true' ]] || fail "test harness did not pass --preflight to selected rows"
  pass "test harness preflight mode"
}
run_test_harness_customization_profile_tests() {
  local tmpdir build_log
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  build_log="$tmpdir/builds.log"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Red Hat Enterprise Linux (RHEL)",
    "os_version": "9.7",
    "db_version": "1",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Red Hat Enterprise Linux (RHEL)",
    "os_version": "9.7",
    "db_version": "2",
    "provisioning_role": "postgresql"
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
customization_profile=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
    --customization-profile)
      customization_profile=$2
      shift
      ;;
  esac
  shift
done
printf '%s|%s\n' "$db_version" "$customization_profile" >> "${NDB_SELFTEST_BUILD_LOG:?}"
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" ./test.sh --include-ndb 9.99 --allow-rhel --customization-profile customizations/local/rhel-repositories.yml --max-parallel 1 >/dev/null 2>&1
  ) || fail "test harness customization profile run failed"

  [[ "$(cat "$build_log")" == $'1|customizations/local/rhel-repositories.yml\n2|customizations/local/rhel-repositories.yml' ]] || fail "test harness did not pass customization profile to selected rows"
  pass "test harness customization profile"
}
run_test_harness_filter_tests() {
  local tmpdir build_log harness_out
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  build_log="$tmpdir/builds.log"
  harness_out="$tmpdir/harness.out"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "1",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Ubuntu Linux",
    "os_version": "24.04",
    "db_version": "2",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Red Hat Enterprise Linux (RHEL)",
    "os_version": "9.7",
    "db_version": "3",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "MongoDB",
    "db_type": "mongodb",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "6.0",
    "provisioning_role": "mongodb",
    "mongodb_edition": "community",
    "deployment": ["replica-set"]
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_type=""
os_type=""
db_version=""
dry_run="false"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-type)
      db_type=$2
      shift
      ;;
    --os)
      os_type=$2
      shift
      ;;
    --db-version)
      db_version=$2
      shift
      ;;
    --dry-run)
      dry_run="true"
      ;;
  esac
  shift
done
printf '%s|%s|%s|%s\n' "$db_type" "$os_type" "$db_version" "$dry_run" >> "${NDB_SELFTEST_BUILD_LOG:?}"
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" \
      ./test.sh --include-ndb 9.99 --max-parallel 1 >"$harness_out" 2>&1
  ) || fail "test harness default filter run failed: $(cat "$harness_out")"

  grep -Fq -- '--> Skipping Red Hat Enterprise Linux (RHEL) build per filters.' "$harness_out" \
    || fail "test harness did not skip RHEL without --allow-rhel"
  grep -Fq -- '--> Skipping db_type mongodb build per filters.' "$harness_out" \
    || fail "test harness did not log skipped mongodb under default pgsql filter"
  [[ "$(cat "$build_log")" == $'pgsql|Rocky Linux|1|false\npgsql|Ubuntu Linux|2|false' ]] \
    || fail "test harness default filters selected unexpected rows: $(cat "$build_log")"

  : > "$build_log"
  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" \
      ./test.sh --include-ndb 9.99 --include-os "Rocky Linux" --exclude-os "Ubuntu Linux" --max-parallel 1 >"$harness_out" 2>&1
  ) || fail "test harness include/exclude-os run failed: $(cat "$harness_out")"
  [[ "$(cat "$build_log")" == $'pgsql|Rocky Linux|1|false' ]] \
    || fail "test harness include/exclude-os selected unexpected rows: $(cat "$build_log")"

  : > "$build_log"
  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" \
      ./test.sh --include-ndb 9.99 --all-db-types --include-os "Rocky Linux" --max-parallel 1 >"$harness_out" 2>&1
  ) || fail "test harness --all-db-types run failed: $(cat "$harness_out")"
  [[ "$(cat "$build_log")" == $'pgsql|Rocky Linux|1|false\nmongodb|Rocky Linux|6.0|false' ]] \
    || fail "test harness --all-db-types selected unexpected rows: $(cat "$build_log")"

  : > "$build_log"
  (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true NDB_SELFTEST_BUILD_LOG="$build_log" \
      ./test.sh --include-ndb 9.99 --include-os "Rocky Linux" --dry-run --max-parallel 1 >"$harness_out" 2>&1
  ) || fail "test harness --dry-run run failed: $(cat "$harness_out")"
  [[ "$(cat "$build_log")" == $'pgsql|Rocky Linux|1|true' ]] \
    || fail "test harness did not forward --dry-run: $(cat "$build_log")"

  pass "test harness filter and dry-run behavior"
}
run_test_harness_parallel_scheduling_tests() {
  # --max-parallel must reclaim the first slot to FINISH, not the slot that was
  # dispatched first. A FIFO throttle that waits on the oldest in-flight PID
  # blocks the whole suite behind its slowest build (head-of-line blocking),
  # which is why a full-matrix run was impractical. Rows are dispatched in
  # matrix order: a slow row first, then a fast one, then a probe row. With a
  # working pool the probe starts as soon as the fast row finishes; under FIFO
  # it cannot start until the slow row does.
  local tmpdir probe_marker slow_marker

  if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
    pass "test harness parallel scheduling (bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]} predates wait -n; FIFO fallback is expected)"
    return
  fi

  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  slow_marker="$tmpdir/slow-build-finished"
  probe_marker="$tmpdir/probe-started-before-slow-finished"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "slow",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "fast",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "probe",
    "provisioning_role": "postgresql"
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
  esac
  shift
done
case "$db_version" in
  slow)
    sleep 5
    touch "${NDB_SELFTEST_SLOW_MARKER:?}"
    ;;
  fast)
    :
    ;;
  probe)
    # The probe is dispatched only once the scheduler frees a slot. If it gets
    # one while the slow build is still running, the pool reclaimed the fast
    # build's slot rather than queueing behind the oldest PID.
    if [[ ! -e "${NDB_SELFTEST_SLOW_MARKER:?}" ]]; then
      touch "${NDB_SELFTEST_PROBE_MARKER:?}"
    fi
    ;;
esac
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  if ! (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true \
      NDB_SELFTEST_SLOW_MARKER="$slow_marker" \
      NDB_SELFTEST_PROBE_MARKER="$probe_marker" \
      ./test.sh --include-ndb 9.99 --max-parallel 2 >/dev/null 2>&1
  ); then
    fail "test harness parallel scheduling run failed"
  fi

  [[ -e "$slow_marker" ]] || fail "test harness did not wait for the slow build to finish"
  [[ -e "$probe_marker" ]] || fail "test harness blocked head-of-line: the probe build waited for the oldest in-flight PID instead of the first slot to free"
  pass "test harness reclaims the first finished slot"
}
run_test_harness_fifo_fallback_tests() {
  # bash below 4.3 has no `wait -n`, so the scheduler falls back to waiting on
  # the oldest in-flight PID. That path is unreachable on a modern bash, so it
  # is forced here: it must still run every row and still report failures.
  local tmpdir build_log

  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' RETURN
  build_log="$tmpdir/builds.log"

  mkdir -p "$tmpdir/ndb" "$tmpdir/scripts"
  cp "$ROOT_DIR/test.sh" "$tmpdir/test.sh"
  cp "$ROOT_DIR/scripts/postgres_extensions.sh" "$tmpdir/scripts/postgres_extensions.sh"
  cp "$ROOT_DIR/scripts/source_images.sh" "$tmpdir/scripts/source_images.sh"
  cp "$ROOT_DIR/scripts/catalog.sh" "$tmpdir/scripts/catalog.sh"
  cp "$ROOT_DIR/scripts/args.sh" "$tmpdir/scripts/args.sh"
  cp "$ROOT_DIR/scripts/prism.sh" "$tmpdir/scripts/prism.sh"

  cat > "$tmpdir/ndb/catalog.json" <<'JSON'
[
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "ok-1",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "boom",
    "provisioning_role": "postgresql"
  },
  {
    "ndb_versions": ["9.99"],
    "engine": "PostgreSQL Community Edition",
    "db_type": "pgsql",
    "os_type": "Rocky Linux",
    "os_version": "9.99",
    "db_version": "ok-2",
    "provisioning_role": "postgresql"
  }
]
JSON

  cat > "$tmpdir/build.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
db_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db-version)
      db_version=$2
      shift
      ;;
  esac
  shift
done
printf '%s\n' "$db_version" >> "${NDB_SELFTEST_BUILD_LOG:?}"
if [[ "$db_version" == "boom" ]]; then
  exit 23
fi
SH
  chmod +x "$tmpdir/test.sh" "$tmpdir/build.sh"

  if (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true \
      NDB_TEST_FORCE_FIFO=true \
      NDB_SELFTEST_BUILD_LOG="$build_log" \
      ./test.sh --include-ndb 9.99 --max-parallel 2 --continue-on-error >/dev/null 2>"$tmpdir/fifo.err"
  ); then
    fail "FIFO fallback did not report the failing build"
  fi
  grep -q "exit status 23: NDB 9.99 pgsql boom on Rocky Linux 9.99" "$tmpdir/fifo.err" || fail "FIFO fallback did not name the failing build"

  if (
    cd "$tmpdir"
    SKIP_MATRIX_VALIDATION=true \
      NDB_SELFTEST_BUILD_LOG="$tmpdir/pool.log" \
      ./test.sh --include-ndb 9.99 --max-parallel 2 --continue-on-error >/dev/null 2>"$tmpdir/pool.err"
  ); then
    fail "worker pool did not report the failing build"
  fi
  if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
    grep -q "exit status 23: NDB 9.99 pgsql boom on Rocky Linux 9.99" "$tmpdir/pool.err" || fail "worker pool did not name the failing build"
  fi

  grep -qx "ok-1" "$build_log" || fail "FIFO fallback skipped the first build"
  grep -qx "boom" "$build_log" || fail "FIFO fallback skipped the failing build"
  grep -qx "ok-2" "$build_log" || fail "FIFO fallback skipped the build queued behind the failure"
  pass "test harness FIFO fallback still runs every row"
}
