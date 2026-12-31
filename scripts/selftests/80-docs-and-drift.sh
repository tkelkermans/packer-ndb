#!/usr/bin/env bash
# Sourced by scripts/selftest.sh; defines run_*_tests suite functions.
# shellcheck shell=bash

run_ndb_linux_precheck_guard_tests() {
  local vars_file sudoers_file pkg
  local common_precheck_packages=(
    logrotate
    lsscsi
  )
  local common_ndb_driver_packages=(
    parted
  )
  local redhat_precheck_packages=(
    cronie
    python3-libselinux
  )
  local debian_precheck_packages=(
    cron
    ifupdown
    nftables
    python3-selinux
    systemd
    xfsprogs
  )

  vars_file="$ROOT_DIR/ansible/roles/common/vars/main.yml"
  sudoers_file="$ROOT_DIR/ansible/roles/common/templates/ndb_sudoers.j2"

  for pkg in "${common_precheck_packages[@]}"; do
    grep -qE "^[[:space:]]*-[[:space:]]+$pkg$" "$vars_file" || fail "common role does not install Nutanix precheck package $pkg"
  done

  for pkg in "${common_ndb_driver_packages[@]}"; do
    grep -qE "^[[:space:]]*-[[:space:]]+$pkg$" "$vars_file" || fail "common role does not install NDB driver package $pkg"
  done

  for pkg in "${redhat_precheck_packages[@]}"; do
    grep -qE "^[[:space:]]*-[[:space:]]+$pkg$" "$vars_file" || fail "Red Hat common role does not install Nutanix precheck package $pkg"
  done

  for pkg in "${debian_precheck_packages[@]}"; do
    grep -qE "^[[:space:]]*-[[:space:]]+$pkg$" "$vars_file" || fail "Debian common role does not install Nutanix precheck package $pkg"
  done

  grep -q 'name: "{{ ndb_drive_user }}"' "$ROOT_DIR/ansible/roles/common/tasks/services.yml" || fail "common role does not create the NDB drive user"
  grep -q "use_devicesfile = 0" "$ROOT_DIR/ansible/roles/common/tasks/storage.yml" || fail "common role does not disable LVM devices file usage"
  grep -q "ndb-era-dm-compat" "$ROOT_DIR/ansible/roles/common/tasks/storage.yml" || fail "common role does not install the NDB Era device-mapper helper"
  grep -q "ndb-era-dm-compat.timer" "$ROOT_DIR/ansible/roles/common/tasks/storage.yml" || fail "common role does not install the NDB Era device-mapper timer"
  grep -q "OnUnitActiveSec=10s" "$ROOT_DIR/ansible/roles/common/tasks/storage.yml" || fail "NDB Era device-mapper timer does not rerun during target disk attach"
  grep -Fq '[[ "$kernel" =~ ^dm-[0-9]+$ ]]' "$ROOT_DIR/ansible/roles/common/files/ndb-era-dm-compat.sh" || fail "NDB Era device-mapper helper can recursively process generated DM aliases"
  grep -q '/dev/${kernel}..' "$ROOT_DIR/ansible/roles/common/files/ndb-era-dm-compat.sh" || fail "NDB Era device-mapper helper does not create malformed DM aliases"
  grep -Fq 'ln -s "$dm_dev" "$alias"' "$ROOT_DIR/ansible/roles/common/files/ndb-era-dm-compat.sh" || fail "NDB Era device-mapper helper must create symlink aliases"
  ! grep -rq "mknod -m" "$ROOT_DIR/ansible/roles/common/" || fail "NDB Era device-mapper helper must not create block-device aliases"
  grep -q "99-ndb-era-dm-serial.rules" "$ROOT_DIR/ansible/roles/common/files/ndb-era-dm-compat.sh" || fail "NDB Era device-mapper helper does not write udev serial metadata"
  grep -q "Expose Debian-family chrony config at NDB expected path" "$ROOT_DIR/ansible/roles/common/tasks/services.yml" || fail "common role does not expose Debian-family /etc/chrony.conf for NDB"
  grep -q "Ensure Debian-family D-Bus service is pulled in during first boot" "$ROOT_DIR/ansible/roles/common/tasks/services.yml" || fail "common role does not guarantee Debian-family D-Bus first-boot startup"
  grep -q "basic.target.wants/dbus.service" "$ROOT_DIR/ansible/roles/common/tasks/services.yml" || fail "common role does not anchor dbus.service to basic.target"
  grep -q "sockets.target.wants/dbus.socket" "$ROOT_DIR/ansible/roles/common/tasks/services.yml" || fail "common role does not anchor dbus.socket to sockets.target"
  grep -q '{{ ndb_drive_user }} ALL=(ALL) NOPASSWD:ALL' "$sudoers_file" || fail "sudoers policy does not allow Nutanix precheck sudo -n true"
  # Shared checks moved to validate_common; both engine roles include it
  # (asserted by the validate_common wiring guards).
  grep -q "Validate Debian-family D-Bus first-boot readiness" "$ROOT_DIR/ansible/roles/validate_common/tasks/main.yml" || fail "shared validation does not check Debian-family D-Bus first-boot readiness"
  grep -q "command -v parted" "$ROOT_DIR/ansible/roles/validate_common/tasks/main.yml" || fail "shared validation does not check parted for NDB storage mapping"

  grep -q "Nutanix Linux Precheck" "$ROOT_DIR/README.md" || fail "README missing Nutanix Linux precheck guidance"
  grep -q "/etc/chrony.conf" "$ROOT_DIR/README.md" || fail "README missing Debian-family chrony path guidance"
  grep -q "/run/dbus/system_bus_socket" "$ROOT_DIR/README.md" || fail "README missing Debian-family D-Bus first-boot guidance"
  grep -q "ndb-era-dm-compat" "$ROOT_DIR/README.md" || fail "README missing Debian-family NDB Era device-mapper helper guidance"
  grep -q "ndb_linux_prechecks.sh -t postgres_database -n era" "$ROOT_DIR/README.md" || fail "README missing PostgreSQL Linux precheck command"
  grep -q "ndb_linux_prechecks.sh -t mongodb_database -n era" "$ROOT_DIR/README.md" || fail "README missing MongoDB Linux precheck command"

  pass "NDB Linux precheck guard"
}
run_readme_customization_tests() {
  grep -q "Customize The Image" "$ROOT_DIR/README.md" || fail "README missing Customize The Image"
  grep -q "Install an internal CA certificate" "$ROOT_DIR/README.md" || fail "README missing internal CA recipe"
  grep -q "OpenTelemetry Collector" "$ROOT_DIR/README.md" || fail "README missing OpenTelemetry explanation"
  grep -q "customizations/local" "$ROOT_DIR/README.md" || fail "README missing private overlay explanation"
  grep -q "validate_custom_enterprise" "$ROOT_DIR/README.md" || fail "README missing custom validation role guidance"
  pass "README customization guidance"
}

run_common_role_fact_contract_tests() {
  local fact
  # Facts consumed inside the split include files must be normalized by
  # main.yml: syntax-check does not evaluate when: conditionals, so a
  # dropped set_fact only surfaces on a live build otherwise.
  for fact in ndb_os_family ndb_distribution ndb_distribution_version; do
    grep -q "    ${fact}:" "$ROOT_DIR/ansible/roles/common/tasks/main.yml" || fail "common role main.yml does not normalize $fact for its include files"
  done
  pass "common role fact normalization contract"
}

run_single_ansible_tree_tests() {
  # There is one Ansible tree. A per-version copy would bring back the problem
  # it replaced: every fix applied by hand in several places.
  local dir name
  for dir in "$ROOT_DIR"/ansible/*/; do
    name=$(basename "$dir")
    if [[ "$name" =~ ^[0-9] ]]; then
      fail "ansible/$name looks like a per-version tree; express the difference as a condition in ansible/roles instead"
    fi
  done
  if grep -rqE 'ansible/\$\{?NDB_VERSION' "$ROOT_DIR/build.sh" "$ROOT_DIR/test.sh" "$ROOT_DIR"/scripts/*.sh; then
    fail "a script selects an Ansible tree by NDB version"
  fi
  # The NDB version must not influence image content, or images could not be
  # shared between releases.
  if grep -rqw 'ndb_version' "$ROOT_DIR/ansible"; then
    fail "an Ansible file reads ndb_version; add an explicit catalog field instead"
  fi
  pass "single Ansible tree independent of NDB version"
}
run_matrix_ha_components_source_of_truth_tests() {
  # ha_components is the single source of truth for HA install versions. The old
  # top-level patroni_version/etcd_version fields duplicated ha_components[0],
  # were passed to Packer as variables it never referenced, and must not return.
  local matrix="$ROOT_DIR/ndb/catalog.json"
  if jq -e 'any(.[]; has("patroni_version") or has("etcd_version"))' "$matrix" >/dev/null; then
    fail "$matrix reintroduced dead patroni_version/etcd_version fields; use ha_components instead"
  fi
  ! grep -q "patroni_version=" "$ROOT_DIR/build.sh" \
    || fail "build.sh passes the dead patroni_version Packer variable"
  ! grep -q 'variable "patroni_version"' "$ROOT_DIR/packer/variables.pkr.hcl" \
    || fail "packer still declares the unused patroni_version variable"
  pass "matrix HA versions sourced only from ha_components"
}
