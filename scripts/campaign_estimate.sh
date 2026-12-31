#!/usr/bin/env bash
# Turn recorded build manifests into a wall-clock estimate for a matrix run.
#
# Manifests already carry started_at, finished_at and packer.duration_seconds
# per build, but nothing aggregated them, so campaign planning was guesswork.
# This reads what has actually been built and projects the rest of the matrix
# from it. It is offline: no Prism, no NDB, no credentials.

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/args.sh
source "$ROOT_DIR/scripts/args.sh"
# shellcheck source=scripts/catalog.sh
source "$ROOT_DIR/scripts/catalog.sh"

MANIFEST_DIR="$ROOT_DIR/manifests"
MAX_PARALLEL=1
ALLOW_RHEL=false
OUTPUT_JSON=false
CATALOG_FILE="$ROOT_DIR/ndb/catalog.json"
INCLUDE_NDB=()

usage() {
  cat <<'EOF'
Usage: scripts/campaign_estimate.sh [options]

Aggregates recorded build durations from manifests and estimates the wall-clock
cost of building the selected matrix rows. Offline; no lab access needed.

Options:
  --manifests DIR    Directory of build manifests (default: manifests/)
  --include-ndb LIST Comma-separated NDB versions to include (default: all)
  --catalog FILE     Support catalog to read (default: ndb/catalog.json)
  --max-parallel N   Concurrency to model (default: 1)
  --allow-rhel       Include RHEL rows (excluded by default, as in test.sh)
  --json             Emit machine-readable JSON instead of a report
  -h, --help         Show this help and exit

Estimates assume builds are independent. They do not model Prism image
import contention, so treat a high --max-parallel figure as a lower bound.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --manifests)
      require_option_value "$1" "$#"
      MANIFEST_DIR=$2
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
    --max-parallel)
      require_option_value "$1" "$#"
      MAX_PARALLEL=$2
      shift
      ;;
    --allow-rhel)
      ALLOW_RHEL=true
      ;;
    --json)
      OUTPUT_JSON=true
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

if ! [[ "$MAX_PARALLEL" =~ ^[0-9]+$ ]] || (( MAX_PARALLEL < 1 )); then
  echo "Error: --max-parallel must be a positive integer." >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq is required." >&2
  exit 1
fi

if [[ ! -f "$CATALOG_FILE" ]]; then
  echo "Error: support catalog not found: $CATALOG_FILE" >&2
  exit 1
fi
for ndb_version in ${INCLUDE_NDB[@]+"${INCLUDE_NDB[@]}"}; do
  catalog_require_version "$CATALOG_FILE" "$ndb_version" || exit 1
done

MANIFEST_FILES=()
if [[ -d "$MANIFEST_DIR" ]]; then
  while IFS= read -r manifest; do
    MANIFEST_FILES+=("$manifest")
  done < <(find "$MANIFEST_DIR" -maxdepth 1 -type f -name '*.json' | sort)
fi

if (( ${#MANIFEST_FILES[@]} == 0 )); then
  cat >&2 <<EOF
Error: no build manifests found in ${MANIFEST_DIR}.

An estimate with no observed builds would be invented, not measured. Record
some first:

  ./build.sh --ci --manifest --validate --validate-artifact ...

Manifests are git-ignored, so a fresh clone has none.
EOF
  exit 1
fi

# Observed durations, keyed by "os_type|db_type". A manifest counts only if it
# finished successfully and carries both timestamps; a failed or still-running
# build says nothing about how long a good one takes.
OBSERVED_JSON=$(jq -s '
  [ .[]
    | select(.status == "success")
    | select(.started_at != null and .finished_at != null)
    | {
        key: ((.selection.os_type // "unknown") + "|" + (.selection.db_type // "unknown")),
        os_type: (.selection.os_type // "unknown"),
        total_seconds: ((.finished_at | fromdateiso8601) - (.started_at | fromdateiso8601)),
        packer_seconds: (.packer.duration_seconds // null)
      }
    | select(.total_seconds > 0)
  ]' "${MANIFEST_FILES[@]}")

OBSERVED_COUNT=$(jq 'length' <<<"$OBSERVED_JSON")
if (( OBSERVED_COUNT == 0 )); then
  cat >&2 <<EOF
Error: ${#MANIFEST_FILES[@]} manifest(s) in ${MANIFEST_DIR}, but none record a
completed successful build with both timestamps. Nothing to estimate from.
EOF
  exit 1
fi

SELECTED_JSON=$(catalog_rows "$CATALOG_FILE" ${INCLUDE_NDB[@]+"${INCLUDE_NDB[@]}"} | jq --argjson allow_rhel "$([[ "$ALLOW_RHEL" == "true" ]] && echo true || echo false)" '
  [ .[]
    | select((.provisioning_role // "postgresql") != "metadata")
    | select($allow_rhel or ((.os_type // "") | test("RHEL|Red Hat") | not))
    | {
        ndb_version: (.ndb_version // "unknown"),
        os_type: (.os_type // "unknown"),
        db_type: (.db_type // "unknown"),
        key: ((.os_type // "unknown") + "|" + (.db_type // "unknown"))
      }
  ]')

REPORT_JSON=$(jq -n \
  --argjson observed "$OBSERVED_JSON" \
  --argjson selected "$SELECTED_JSON" \
  --argjson max_parallel "$MAX_PARALLEL" '
  def median:
    (sort) as $s
    | ($s | length) as $n
    | if $n == 0 then null
      elif $n % 2 == 1 then $s[($n - 1) / 2]
      else (($s[$n / 2 - 1] + $s[$n / 2]) / 2)
      end;

  # Estimate each selected row from the closest evidence available: the same
  # OS and engine, failing that the same OS, failing that everything observed.
  ($observed | map(.total_seconds) | median) as $overall
  | ($observed | group_by(.key)
     | map({(.[0].key): (map(.total_seconds) | median)}) | add // {}) as $by_key
  | ($observed | group_by(.os_type)
     | map({(.[0].os_type): (map(.total_seconds) | median)}) | add // {}) as $by_os
  | ($selected
     | map(
         . as $row
         | (if $by_key[$row.key] != null then {seconds: $by_key[$row.key], basis: "exact"}
            elif $by_os[$row.os_type] != null then {seconds: $by_os[$row.os_type], basis: "os"}
            else {seconds: $overall, basis: "overall"}
            end) as $est
         | $row + {estimate_seconds: $est.seconds, basis: $est.basis}
       )) as $rows
  | ($rows | map(.estimate_seconds) | add // 0) as $serial
  | ($rows | map(.estimate_seconds) | max // 0) as $slowest
  | {
      observed: {
        builds: ($observed | length),
        median_seconds: $overall,
        min_seconds: ($observed | map(.total_seconds) | min),
        max_seconds: ($observed | map(.total_seconds) | max),
        by_bucket: ($observed | group_by(.key)
          | map({bucket: .[0].key, samples: length, median_seconds: (map(.total_seconds) | median)})
          | sort_by(.bucket))
      },
      selected: {
        rows: ($rows | length),
        basis: {
          exact: ($rows | map(select(.basis == "exact")) | length),
          os: ($rows | map(select(.basis == "os")) | length),
          overall: ($rows | map(select(.basis == "overall")) | length)
        }
      },
      estimate: {
        max_parallel: $max_parallel,
        serial_seconds: $serial,
        wall_clock_seconds: ([($serial / $max_parallel | ceil), $slowest] | max),
        slowest_row_seconds: $slowest
      }
    }')

if [[ "$OUTPUT_JSON" == "true" ]]; then
  printf '%s\n' "$REPORT_JSON"
  exit 0
fi

humanize() {
  local seconds=$1
  if [[ -z "$seconds" || "$seconds" == "null" ]]; then
    printf 'n/a'
    return
  fi
  seconds=${seconds%.*}
  printf '%dh %02dm' $((seconds / 3600)) $(((seconds % 3600) / 60))
}

printf '=== Campaign Estimate ===\n\n'
printf 'Observed builds:   %s\n' "$(jq -r '.observed.builds' <<<"$REPORT_JSON")"
printf '  median           %s\n' "$(humanize "$(jq -r '.observed.median_seconds' <<<"$REPORT_JSON")")"
printf '  fastest          %s\n' "$(humanize "$(jq -r '.observed.min_seconds' <<<"$REPORT_JSON")")"
printf '  slowest          %s\n' "$(humanize "$(jq -r '.observed.max_seconds' <<<"$REPORT_JSON")")"
printf '\nPer bucket (os_type|db_type):\n'
while IFS=$'\t' read -r bucket samples secs; do
  printf '  %-40s %2s sample(s)  %s\n' "$bucket" "$samples" "$(humanize "$secs")"
done < <(jq -r '.observed.by_bucket[] | [.bucket, .samples, .median_seconds] | @tsv' <<<"$REPORT_JSON")

printf '\nSelected rows:     %s\n' "$(jq -r '.selected.rows' <<<"$REPORT_JSON")"
printf '  from an exact os/db match   %s\n' "$(jq -r '.selected.basis.exact' <<<"$REPORT_JSON")"
printf '  from the same OS            %s\n' "$(jq -r '.selected.basis.os' <<<"$REPORT_JSON")"
printf '  from the overall median     %s\n' "$(jq -r '.selected.basis.overall' <<<"$REPORT_JSON")"

printf '\nEstimate at --max-parallel %s:\n' "$(jq -r '.estimate.max_parallel' <<<"$REPORT_JSON")"
printf '  serial total     %s\n' "$(humanize "$(jq -r '.estimate.serial_seconds' <<<"$REPORT_JSON")")"
printf '  wall clock       %s\n' "$(humanize "$(jq -r '.estimate.wall_clock_seconds' <<<"$REPORT_JSON")")"
printf '  slowest row      %s (a run cannot finish faster than this)\n' "$(humanize "$(jq -r '.estimate.slowest_row_seconds' <<<"$REPORT_JSON")")"

overall_rows=$(jq -r '.selected.basis.overall' <<<"$REPORT_JSON")
if (( overall_rows > 0 )); then
  printf '\nNote: %s row(s) have no comparable build on record and fall back to the\n' "$overall_rows"
  printf 'overall median. Treat the total as indicative until those rows are built.\n'
fi
printf '\nPrism image import contention is not modelled; a high --max-parallel figure\nis a lower bound.\n'
