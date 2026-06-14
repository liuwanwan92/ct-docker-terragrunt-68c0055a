#!/usr/bin/env bash
# Pre-release gate for one docker-terragrunt variant.
#
# Given a pushed image ref plus its claimed (flavor, tool), this script derives
# the expected component contract purely from (flavor, tool) — the single source
# of truth — then:
#   1. runs tests/lib/checks-in-container.sh inside the image to see what the
#      artifact actually contains (tools + versions),
#   2. cross-checks the OCI version label (host-side docker inspect) against the
#      release version the workflow is publishing,
#   3. cross-checks that the image tag's flavor/tool prefix matches the contract,
#   4. renders a single diagnostic table and fails (exit 1) on any FAIL row.
#
# SKIP rows (components legitimately absent for this flavor/tool) never fail the
# build; they exist so a *missing-by-mistake* component (FAIL) is distinguishable
# from a *missing-by-design* one (SKIP).
#
# Usage: verify-variant.sh <image-ref> <flavor> <tool>
# Versions are read from the environment (TF_VERSION, OT_VERSION, TG_VERSION,
# TFLINT_VERSION, HCLEDIT_VERSION, SOPS_VERSION, AWS_VERSION, GCP_VERSION,
# AZ_VERSION) — the release workflow writes these to $GITHUB_ENV.
set -euo pipefail

usage() {
  printf 'Usage: %s <image-ref> <flavor> <tool>\n' "${0##*/}" >&2
}

if [[ $# -ne 3 ]]; then
  usage
  exit 2
fi

image_ref="$1"
flavor="$2"
tool="$3"

case "$tool" in
  tf | ot) ;;
  *)
    printf 'Invalid tool %q (expected tf or ot)\n' "$tool" >&2
    exit 2
    ;;
esac

# --- derive the contract from (flavor, tool): single source of truth --------
is_slim="no"
[[ "$flavor" == "slim" ]] && is_slim="yes"

want_tf="no"
want_ot="no"
if [[ "$tool" == "tf" ]]; then
  want_tf="yes"
else
  want_ot="yes"
fi

want_aws="no"
case "$flavor" in *aws*) want_aws="yes" ;; esac
want_azure="no"
case "$flavor" in *azure*) want_azure="yes" ;; esac
want_gcp="no"
case "$flavor" in *gcp*) want_gcp="yes" ;; esac

# --- require the versions the contract actually needs -----------------------
require_env() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    printf 'Missing required environment variable: %s\n' "$name" >&2
    exit 2
  fi
}

require_env TF_VERSION
require_env OT_VERSION
require_env TG_VERSION
if [[ "$is_slim" == "no" ]]; then
  require_env TFLINT_VERSION
  require_env HCLEDIT_VERSION
  require_env SOPS_VERSION
fi
[[ "$want_aws" == "yes" ]] && require_env AWS_VERSION
[[ "$want_azure" == "yes" ]] && require_env AZ_VERSION
[[ "$want_gcp" == "yes" ]] && require_env GCP_VERSION

lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- 1. probe the artifact from the inside ----------------------------------
set +e
container_out="$(docker run --rm \
  -e WANT_TF="$want_tf" \
  -e WANT_OT="$want_ot" \
  -e IS_SLIM="$is_slim" \
  -e WANT_AWS="$want_aws" \
  -e WANT_AZURE="$want_azure" \
  -e WANT_GCP="$want_gcp" \
  -e TF_VERSION \
  -e OT_VERSION \
  -e TG_VERSION \
  -e TFLINT_VERSION \
  -e HCLEDIT_VERSION \
  -e SOPS_VERSION \
  -e AWS_VERSION \
  -e GCP_VERSION \
  -e AZ_VERSION \
  -v "${lib_dir}:/cst-lib:ro" \
  "$image_ref" bash /cst-lib/checks-in-container.sh 2>/dev/null)"
docker_rc=$?
set -e

rows=()
while IFS= read -r line; do
  [[ "$line" == ROW\|* ]] || continue
  rows+=("${line#ROW|}")
done <<<"$container_out"

if [[ "$docker_rc" -ne 0 ]]; then
  rows+=("container|run|missing|-|FAIL|docker run failed (rc=${docker_rc})")
fi

# --- 2. host-side label cross-check -----------------------------------------
expected_label="tf-${TF_VERSION}-ot-${OT_VERSION}-tg-${TG_VERSION}"
actual_label="$(docker inspect \
  --format '{{ index .Config.Labels "org.opencontainers.image.version" }}' \
  "$image_ref" 2>/dev/null || true)"
if [[ "$actual_label" == "$expected_label" ]]; then
  rows+=("label|oci.version|present|${actual_label}|PASS|matches release version")
else
  rows+=("label|oci.version|present|${actual_label:--}|FAIL|expected ${expected_label}")
fi

# --- 3. host-side tag-prefix cross-check ------------------------------------
tag="${image_ref##*:}"
if [[ "$tag" == "${flavor}-${tool}-"* ]]; then
  rows+=("tag|prefix|present|${tag}|PASS|matches ${flavor}-${tool}")
else
  rows+=("tag|prefix|present|${tag}|FAIL|expected prefix ${flavor}-${tool}-")
fi

# --- 4. render diagnostic table + summary -----------------------------------
printf '\n=== Variant verification: %s (flavor=%s tool=%s) ===\n' \
  "$image_ref" "$flavor" "$tool"
printf '%-9s %-13s %-8s %-24s %-7s %s\n' \
  "LAYER" "COMPONENT" "STATUS" "FOUND" "VERDICT" "NOTE"

ok=0
skipped=0
failed=0
for row in "${rows[@]}"; do
  IFS='|' read -r layer component status found verdict note <<<"$row"
  printf '%-9s %-13s %-8s %-24s %-7s %s\n' \
    "$layer" "$component" "$status" "$found" "$verdict" "$note"
  case "$verdict" in
    PASS) ok=$((ok + 1)) ;;
    SKIP) skipped=$((skipped + 1)) ;;
    FAIL) failed=$((failed + 1)) ;;
  esac
done

summary="PASS"
[[ "$failed" -gt 0 ]] && summary="FAIL"
printf '\n=> %s (%d ok, %d skipped, %d failed)\n' \
  "$summary" "$ok" "$skipped" "$failed"

if [[ "$failed" -gt 0 ]]; then
  exit 1
fi
exit 0
