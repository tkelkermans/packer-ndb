# Architecture Proposal: Build Once, Certify Per Release

Status: **proposal.** Stages 1 to 3 are implemented; stage 4 is not
started. The evidence below describes the project before stage 2, at commit
`0f17177`; run its commands there.

## Summary

The project builds one image per matrix row, and each row belongs to one NDB
version. But the NDB version does not affect what goes into an image. The 99
buildable rows need only 65 distinct images.

This proposal separates two things the matrix currently merges:

- **Build:** produce each distinct image once.
- **Certify:** record which NDB versions that image has been proven on.

Packer, Ansible, the validation roles and most of the Bash stay as they are.

## Evidence

### The NDB version does not affect image content

No Ansible role reads `ndb_version`. It selects the matrix file and the
Ansible tree, and it appears in image names, VM names, the image description
and manifests:

```bash
grep -rn ndb_version ansible/*/roles ansible/*/playbooks   # no output
```

Removing that field from the buildable rows leaves 65 distinct entries:

```bash
jq -s '[.[][] | select(.provisioning_role != "metadata") | del(.ndb_version)]
  | {rows: length, distinct: (unique | length)}' ndb/*/matrix.json
```

| | Rows | Distinct images |
|---|---|---|
| All buildable | 99 | 65 |
| Without RHEL | 61 | 41 |
| RHEL | 38 | 24 |

Of the 65, 20 are shared by NDB 2.10 and 2.11, and 7 by all three versions.
The other 38 belong to a single version, sometimes only because a release pins
different HA component versions.

### The Ansible trees are copies

`ansible/2.10` and `ansible/2.11` are byte-identical. `ansible/2.9` lacks 20
lines: an AppArmor workaround that applies only to Ubuntu 24.04, and the
PostgreSQL 18 version mapping. NDB 2.9 has no buildable row for either, so all
its rows would behave the same on the 2.10 tree.

```bash
diff -r ansible/2.10 ansible/2.11
diff -r ansible/2.9 ansible/2.10
```

A selftest, `run_ansible_tree_drift_tests`, keeps the copies in step. The cost
is therefore repeated work, not hidden drift.

### One catalog can replace the matrices without losing anything

Across all three matrices, 238 rows (including metadata-only rows) reduce to
148 catalog entries. Expanding those entries again reproduces every original
row, with none added or missing. Stage 2 confirmed this when it replaced
the matrices.

## Target design

### One support catalog

Each entry describes one combination and lists the NDB versions that support it:

```json
{
  "ndb_versions": ["2.10", "2.11"],
  "db_type": "pgsql",
  "db_version": "18",
  "os_type": "Rocky Linux",
  "os_version": "9.7",
  "provisioning_role": "postgresql",
  "ha_components": { "patroni": ["4.0.5"] }
}
```

If a release needs different HA components, that is a separate entry, because
it is a different image. Adding an NDB release means adding its version to the
entries it supports, plus any new entries. That is a change a reviewer can
check against the release notes.

### One Ansible tree

`ansible/roles/` and `ansible/playbooks/` replace the per-version trees.
Differences are expressed as conditions on the operating system or engine, as
they already are today. If a release ever needs different image content, that
becomes an explicit catalog field, so it also changes the image's identity.

Old releases do not need a frozen copy of the code: a git tag provides one.

### Images identified by their inputs

Each image gets a build key: a hash of everything that determines its content.

- the catalog entry, without `ndb_versions`
- the source image identity
- the selected extensions and customization profile, including its roles
- the Ansible roles and playbook, and the build cloud-init

A build is skipped when a successful manifest with the same key exists **and**
its image is still in Prism.

The key identifies inputs, not exact output. Most packages are not pinned to a
patch version, so building the same key next month can give newer packages. The
manifest should therefore record the build date and installed versions, and a
maximum image age or a `--rebuild` flag should trigger refreshes.

Image names would drop the NDB version and gain a short form of the key.

### Certification as its own record

A certification links a build key and Prism image UUID to an NDB version, with
the end-to-end test result and date. Sharing an image does not remove any
provisioning test: each NDB version must still pass its own.

`live_coverage_audit.sh` would then report two numbers: images built out of 65,
and NDB version pairings certified out of 99.

## Stages

### Stage 1: scheduling and estimates (done)

- `test.sh --max-parallel` gives a free slot to the next row as soon as any
  build finishes. The default is still 1.
- `scripts/campaign_estimate.sh` projects run time from recorded manifests.

### Stage 2: one tree and one catalog

No lab is needed, because the result can be compared with today's.

1. Save the build inputs for all 99 rows as a baseline: the resolved row, the
   generated Ansible variables and the Packer variables.
2. Merge the Ansible trees, using the 2.10 content.
3. Introduce the catalog, and generate the current per-version view from it so
   that existing scripts keep working.
4. Move the scripts to the catalog and remove the generated view.
5. Replace `release_scaffold.sh` and the tree drift test.

*Done when:* the inputs for all 99 rows match the baseline, apart from file
paths, and CI passes.

*Result:* implemented. The dry-run output of `build.sh` for all 99 rows matched
the baseline, apart from file paths. All 238 rows are unchanged, although NDB
2.9 and 2.10 rows are now listed in a different order. The generated view in
steps 3 and 4 was not needed, because the scripts moved to the catalog in the
same change.

### Stage 3: build once

Add the build key to manifests, skip builds that already exist, rename images
and split certification from build records.

*Done when:* a dry run of the full matrix plans 65 builds rather than 99, and a
changed role, source image or profile changes the key.

*Result:* implemented. A dry run of the full matrix plans 65 builds, and
`scripts/selftests/80-build-once.sh` checks each input of the key. Reuse is on by
default with a maximum image age of 30 days. End-to-end runs must state the NDB
version of the server. Recording installed package versions in the manifest is
not done. Nothing in this stage has run against a real Prism Central or NDB
server.

### Stage 4: prove it in the lab

Run the campaign on the smaller set of builds, certifying each image on every
NDB version it supports. `VALIDATION.md` currently lists three proven paths.

The live campaign workflow uses GitHub-hosted runners, which cannot reach a
Prism Central on a private network. That setup needs a self-hosted runner
inside the lab. On a public repository, such a runner must never run code from
untrusted pull requests.

*Done when:* the non-RHEL images are built and certified. RHEL remains blocked
by [issue #2](https://github.com/tkelkermans/packer-ndb/issues/2).

## What does not change

- **Packer and Ansible.** Neither is a bottleneck.
- **The validation roles.** The build and `artifact_validate.sh` already share
  them.
- **The PostgreSQL and MongoDB roles.** They are different enough to stay
  separate.
- **Most of the Bash.** The exception to consider is `ndb_e2e_validate.sh`. At
  about 1,600 lines it is mainly an API client, and Python would suit it better
  if it needs major work. That is not part of these stages.

## Risks

| Risk | Mitigation |
|---|---|
| The build key misses an input, so an outdated image is reused | Test that changing each input changes the key; keep `--rebuild` |
| Reused images miss security updates | Set a maximum image age |
| One faulty image affects several NDB versions | Certify each version separately, and use the manifest to find affected images |
| Renaming images breaks external automation | Announce the change, and keep the NDB versions in the image description |
| Existing manifests have no build key | Treat them as history; do not reuse those images |

## Decisions needed

1. Does anything outside this repository depend on the NDB version in image
   names?
2. How old may an image be before it must be rebuilt? The default is 30 days.
3. Is there an NDB server available for each of 2.9, 2.10 and 2.11? Without
   one, that version's rows cannot be certified.
4. Is NDB 2.9 still needed? It accounts for 14 of the 65 distinct images on
   its own.
