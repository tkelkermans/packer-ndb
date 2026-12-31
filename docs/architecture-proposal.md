# Architecture Proposal

Status: **proposal, not adopted.** Raised 2026-12-31 against commit `57c9efb`.

This document argues for three structural changes to the image factory, and
for doing them in a specific order. It is not a rewrite plan. The pipeline
shape — matrix as single source of truth, Packer for capture, Ansible for
configuration, Bash for orchestration — is the right shape for this problem
and none of it is proposed for replacement.

Every measurement below names the command that produces it, so the numbers can
be re-checked rather than trusted.

## Summary

| | Change | Why | Stage |
|---|---|---|---|
| 1 | Shared Ansible role library with per-version overlays | ~8,000 duplicate lines, kept in lockstep by hand under a byte-identity guard | 3 |
| 2 | Matrix as base catalog plus per-version deltas | 62 of 80 rows repeat verbatim across two releases | 3 |
| 3 | Replace the FIFO build throttle with a worker pool | Head-of-line blocking; 3 of 99 rows proven on hardware | 1 (done) |

The ordering is the argument. See [Sequencing](#sequencing).

## What stays

Three things are already right and should survive any restructuring.

**Validation invariants are defined once.** `scripts/artifact_validate.sh`
boots a disposable VM from the saved image and runs the same `validate_postgres`
/ `validate_mongodb` roles the build used in-guest. The assertions are not
reimplemented in Bash. This is the part that is hardest to get right, and it is
right; keep it that way when roles move.

**The common role is decomposed.** `ansible/<ver>/roles/common/tasks/` splits
into `packages.yml`, `services.yml`, `storage.yml`, `grub.yml` and
`debian_ndb_clone.yml`, largest 315 lines. No monolith remains.

**The matrix is data with a schema validator.** For a support matrix that
tracks someone else's release notes, data plus `scripts/matrix_validate.sh`
beats code. Keep both.

## Evidence

### The Ansible trees are near-duplicates

```bash
diff -rq ansible/2.10 ansible/2.11      # no output: byte-identical
diff -r  ansible/2.9  ansible/2.10      # 2 files, 20 changed lines
for v in 2.9 2.10 2.11; do
  echo "$v: $(find ansible/$v -type f | wc -l) files, $(find ansible/$v -type f -exec cat {} + | wc -l) lines"
done
```

`ansible/2.10` and `ansible/2.11` are byte-identical: 33 files, 3,962 lines
each. `ansible/2.9` differs by 20 lines in two files — a Ubuntu 24.04 AppArmor
workaround in `common/tasks/services.yml`, and one PostgreSQL 18 entry in
`postgres/vars/main.yml`.

Both deltas are correctly scoped today: NDB 2.9 has no Ubuntu 24.04 rows and no
PostgreSQL 18 rows, so neither omission is a live defect. Confirm with:

```bash
jq -r '.. | objects
  | select(.provisioning_role? and .provisioning_role != "metadata")
  | "\(.os_type) \(.os_version) \(.db_type) \(.db_version)"' ndb/2.9/matrix.json
```

The cost is not a present bug, and it is not an unguarded risk either — see
the next section. It is that roughly 8,000 lines exist so that three trees can
differ by twenty, and that every change to any of them must be applied three
times by hand.

### The drift guard enforces duplication rather than removing it

```bash
grep -c 'fail \"' scripts/selftests/80-docs-and-drift.sh     # 39 assertions
```

`scripts/selftests/80-docs-and-drift.sh` contains two different kinds of
control, and they deserve different verdicts.

**The structural guard is good.** `run_ansible_tree_drift_tests` asserts that
every version tree holds the same file set, that every file is byte-identical
across trees, and that the exemption allowlist is not stale — an allowlisted
file that has stopped differing must be removed. The allowlist is two entries:

```bash
roles/common/tasks/services.yml   # version-specific guest workarounds
roles/postgres/vars/main.yml      # per-version qualified PostgreSQL versions
```

This does catch the obvious failure mode. A fix applied to one tree and
forgotten in the others fails the suite — everywhere except in those two
files. So the correctness risk from triplication is genuinely low today, and
the case for change 1 rests on maintenance cost, not on exposure.

**The narrow gap is real but specific.** `common/tasks/services.yml` is
allowlisted and is the 269-line file carrying the most OS-specific churn: the
firewalld ordering-cycle fix, D-Bus anchoring, the chrony path, the AppArmor
workaround. Changes there are exempt from the byte-identity check by
construction. That is exactly where the 2.9/2.10 divergence sits.

**The 33 text assertions are the weaker half.** The remaining checks are
`grep` against source text, looped over the trees — task titles
(`grep -q "Expose Debian-family chrony config at NDB expected path"`) and code
fragments (`grep -q "use_devicesfile = 0"`). Eleven more target `README.md`.
They work, but:

- they couple the suite to task *names*, so renaming a task is a test change;
- they pass vacuously if an implementation changes while the matched string stays;
- they grow linearly with every invariant worth protecting, in every tree.

Together these are compensating controls for duplication. The structural guard
keeps the copies honest; it does not make the copies unnecessary. Remove the
duplication and the guard has nothing left to compare, while most of the text
assertions collapse to one copy each.

### The matrix files repeat themselves

```bash
wc -l ndb/*/matrix.json                                     # 4,058 total
comm -12 \
  <(jq -cS 'map(del(.ndb_version))|.[]' ndb/2.10/matrix.json | sort -u) \
  <(jq -cS 'map(del(.ndb_version))|.[]' ndb/2.11/matrix.json | sort -u) | wc -l
```

Dropping `ndb_version` — which is redundant with the file path — **62 of
2.10's 80 distinct rows are byte-identical to rows in 2.11**. The 2.9/2.10
overlap is 28. Across 4,058 lines of JSON there are on the order of 110
distinct OS/engine/version tuples.

`release_scaffold.sh` therefore onboards a release by copying 1,384 lines and
editing. The reviewable unit should be the delta against the new release
notes, not the whole file.

### Builds are throttled head-of-line

`test.sh` defaults to `--max-parallel 1`. Above 1, `throttle()` does:

```bash
wait_for_one "${ACTIVE_PIDS[0]}"        # test.sh, throttle()
```

It waits on the *oldest* in-flight PID, so a finished slot is not reclaimed
until the longest-running build at the head of the queue completes. `wait -n`
reclaims whichever finishes first.

The serialization constraints the code is defending against are real but
narrower than the throttle assumes: the `.env` 1Password FIFO must be entered
once per campaign, and NDB E2E must be one-at-a-time per NDB server. Packer
builds against Prism are not inherently serial; Prism import and placement load
is a tuning concern, not a correctness one.

Against 99 buildable rows, this is the difference between a campaign that can
be run and one that cannot.

```bash
for f in ndb/*/matrix.json; do
  echo "$f buildable=$(jq '[.. | objects
    | select(.provisioning_role? and .provisioning_role != "metadata")] | length' "$f")"
done                                    # 21 + 33 + 45 = 99
```

By OS: RHEL 38, Rocky 34, Ubuntu 19, Debian 8. By engine: pgsql 67, mongodb 32.
`VALIDATION.md` records **3 paths proven on hardware**, two of them through
NDB E2E.

## Proposed changes

### 1. Shared role library with per-version overlays

Not a collapse to one tree. The parallel-tree layout buys something real:
onboarding 2.12 cannot break 2.9. That freeze property is worth keeping.

```text
ansible/
  roles/              shared implementation, one copy
  2.9/
    overlay/roles/    only what genuinely differs for 2.9
    playbooks/site.yml
    ansible.cfg
  2.10/ ...
  2.11/ ...
```

`ANSIBLE_ROLES_PATH` already carries a search path — `build.sh` composes one
today for customization profiles — so a version resolves its overlay first and
falls back to the shared library. The freeze is preserved by pinning an
overlay; what disappears is the copy-paste.

Consequences:

- The Ubuntu 24.04 AppArmor workaround becomes one OS-conditional task, not a
  decision about which trees get it.
- `run_ansible_tree_drift_tests` can be deleted outright: with one
  implementation there are no copies to compare and no allowlist to keep
  honest. The 33 text assertions collapse to one copy each rather than being
  looped over three trees.
- `release_scaffold.sh` scaffolds an overlay, not a tree.

### 2. Matrix as base catalog plus deltas

```text
ndb/
  catalog.json        distinct OS/engine/version tuples, defined once
  2.11/matrix.json    adds / removes / re-pins against the catalog
```

`matrix_validate.sh` gains a resolution step and keeps every current rule.
Downstream consumers — `build.sh`, `test.sh`, `live_coverage_audit.sh` — should
read a resolved matrix and not know the difference.

The point is reviewability. "2.11 adds these four rows and re-pins Patroni"
can be checked against release notes. A 1,668-line file cannot.

### 3. Worker pool, correctly scoped serialization

- ~~Replace `wait_for_one "${ACTIVE_PIDS[0]}"` with `wait -n`, reclaiming the
  first slot to finish.~~ Done. `wait -n` needs bash 4.3+ and `wait -n -p`
  needs 5.1+; rather than declare a floor the repo had never declared, both
  are feature-detected and the old FIFO path remains as a fallback.
- Keep E2E serialized per NDB server. Keep the single `op run` wrapper per
  campaign. Stop treating ordinary Packer builds as mutually exclusive.
- Raise the default above 1 only with a measured Prism concurrency ceiling.

~~Mine the real durations before planning anything.~~ Done:
`scripts/campaign_estimate.sh` aggregates the `started_at`, `finished_at` and
`packer.duration_seconds` that `scripts/manifest.sh` already records, and
projects the selected rows at a given concurrency. It counts only completed
successful builds, separates measured rows from extrapolated ones, and refuses
to print an estimate when no manifest records a completed build.

## Non-goals

- **Do not rewrite the Bash in Python or Go.** 12,104 lines across `build.sh`,
  `test.sh` and `scripts/` is a lot, but it is orchestration around `packer`,
  `ansible-playbook`, `jq` and `curl`. A rewrite trades hard-won operational
  knowledge for type safety and buys no capability.
- **Do not replace Packer, or add Terraform.** Nothing hurts here.
- **Do not unify the `postgres` and `mongodb` roles.** They are genuinely
  different. A shared interface would be abstraction for its own sake.
- **Do not restructure `customizations/`.** The four hook phases are doing
  their job, including as the proposed escape hatch for the RHEL blocker.

## Sequencing

The ordering matters more than any individual change.

Three of 99 buildable rows are proven on hardware. The live campaign has never
executed — `live-campaign.yml` shows zero runs. Restructuring now means every
change is validated by static gates and text assertions, with the first real
signal arriving whenever someone next builds against the lab. That is
refactoring what cannot be tested.

The byte-identity guard makes this worse rather than better for Stage 3, not
by being weak but by being strong: it will keep passing right up until the
moment the trees stop existing, and then it has nothing to say. The safety net
that matters during the collapse is a real build, not a `cmp`.

The duplication is stable, guarded, and currently harmless. It is not the fire.

**Stage 1 — make verification cheap. Done.** `test.sh` now gives a freed slot
to whichever build finishes first (`wait -n`, with the historical FIFO path
kept as a fallback for bash below 4.3 and exercised by a selftest), and
`scripts/campaign_estimate.sh` turns recorded manifest durations into a
wall-clock projection. The default concurrency stays 1 until there is a
measured Prism ceiling, which is question 2 below.
*Exit met:* the scheduler no longer blocks on the slowest build, and a
full-matrix run has a known cost as soon as there are manifests to measure.

**Stage 2 — earn a safety net.** Run the five `live_campaign.sh` phases.
Re-enable the auto-disabled `url-health.yml`. Make a real dent in the 38 RHEL
rows behind issue #2.
*Exit:* enough proven rows that a structural regression would be caught by a
build rather than by a `grep`.

**Stage 3 — remove the duplication.** Role library and overlays; matrix
catalog and deltas; delete the drift assertions that become redundant.
*Exit:* `diff -rq` between version trees is meaningless because there is one
implementation.

Doing Stage 3 first is the version of this that goes wrong.

## Risks

- **Role resolution order is subtle.** Overlay-shadows-library must not
  silently half-apply. Needs a contract test asserting which role file won, in
  the spirit of the OS-facts test added after the earlier common-role split.
- **Stage 3 touches every build path at once.** It should land behind a full
  campaign re-run, which is exactly why it is Stage 3.
- **Higher concurrency pushes Prism harder.** Raise the default only against a
  measured ceiling, not by assumption.
- **Retiring the byte-identity guard removes the control that has been holding
  the trees together.** It stops being meaningful the moment there is one
  implementation, but it must not be switched off before that point. Delete it
  in the same change that removes the copies, never ahead of it.
- **Deleting text assertions loses real coverage** if the structural change
  does not actually make them redundant. Delete each one only with the
  duplication it guarded.

## Open questions

1. Is the per-version freeze a hard requirement, or is "2.9 is frozen because
   nobody edits it" sufficient? If the latter, the overlay layer can be thinner.
2. What is the real Prism concurrent-import ceiling in this lab?
3. Should the RHEL blocker (issue #2) gate Stage 2, or proceed in parallel? It
   is 38 of 99 rows and the single largest coverage lever.
