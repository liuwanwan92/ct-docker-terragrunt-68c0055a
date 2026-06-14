#!/usr/bin/env bash
#
# diagnose.sh — diagnostic regression check, run INSIDE a built image.
#
# Unlike the container-structure-test configs (tests/*.yml) which only assert
# "binary present / version matches" and bundle many tools into one opaque
# block, this script probes each concern independently and — on failure —
# prints a per-dimension report that points straight at the broken spot
# (entrypoint script / tool version / a missing cloud command), then exits 1.
#
# It is flavor-aware: from FLAVOR + TOOL it derives which capabilities the
# image is supposed to have, checks both presence AND that the tool actually
# runs, exercises the real entrypoint.sh, and asserts the inverse too (clouds
# that must be absent). It complements, and does not replace, tests/*.yml.
#
# Inputs (environment):
#   FLAVOR   one of: slim plain aws azure gcp aws-azure aws-gcp azure-gcp aws-azure-gcp
#   TOOL     tf | ot                  (which engine this image was built with)
#   EXPECTED_TF_VERSION  EXPECTED_OT_VERSION  EXPECTED_TG_VERSION
#   EXPECTED_AWS_VERSION EXPECTED_GCP_VERSION EXPECTED_AZ_VERSION
#   EXPECTED_TFLINT_VERSION EXPECTED_HCLEDIT_VERSION EXPECTED_SOPS_VERSION
#
# Exit: 0 all checks passed · 1 one or more checks failed · 2 bad invocation.

# No `set -e`: we want every check to run so the report is complete.
set -uo pipefail

FLAVOR="${FLAVOR:-}"
TOOL="${TOOL:-}"

if [[ -z "$FLAVOR" || -z "$TOOL" ]]; then
  echo "diagnose.sh: FLAVOR and TOOL must be set (got FLAVOR='$FLAVOR' TOOL='$TOOL')" >&2
  exit 2
fi
if [[ "$TOOL" != "tf" && "$TOOL" != "ot" ]]; then
  echo "diagnose.sh: TOOL must be 'tf' or 'ot' (got '$TOOL')" >&2
  exit 2
fi

# Expected versions (empty string => skip the exact-version assertion).
ETF="${EXPECTED_TF_VERSION:-}"
EOT="${EXPECTED_OT_VERSION:-}"
ETG="${EXPECTED_TG_VERSION:-}"
EAWS="${EXPECTED_AWS_VERSION:-}"
EGCP="${EXPECTED_GCP_VERSION:-}"
EAZ="${EXPECTED_AZ_VERSION:-}"
ETFLINT="${EXPECTED_TFLINT_VERSION:-}"
EHCLEDIT="${EXPECTED_HCLEDIT_VERSION:-}"
ESOPS="${EXPECTED_SOPS_VERSION:-}"

# Capabilities derived from the flavor name.
case "$FLAVOR" in
  slim|plain|aws|azure|gcp|aws-azure|aws-gcp|azure-gcp|aws-azure-gcp) ;;
  *) echo "diagnose.sh: unknown FLAVOR '$FLAVOR'" >&2; exit 2 ;;
esac

IS_SLIM="no"
[[ "$FLAVOR" == "slim" ]] && IS_SLIM="yes"
HAS_HELPERS="yes"
[[ "$IS_SLIM" == "yes" ]] && HAS_HELPERS="no"

WANT_AWS="no"; [[ "$FLAVOR" == *aws* ]] && WANT_AWS="yes"
WANT_AZURE="no"; [[ "$FLAVOR" == *azure* ]] && WANT_AZURE="yes"
WANT_GCP="no"; [[ "$FLAVOR" == *gcp* ]] && WANT_GCP="yes"

# ---------------------------------------------------------------------------
# Result accumulation
# ---------------------------------------------------------------------------
PASS_COUNT=0
FAIL_COUNT=0
ROWS=()           # "STATUS\tDIM\tCHECK\tDETAIL"
FAILED_DIMS=()    # dimension names that had >=1 failure (may repeat)
MISSING_BINS=()   # binaries reported missing (for root-cause correlation)

have() { command -v "$1" >/dev/null 2>&1; }

record() { # dim check status detail
  local dim="$1" check="$2" status="$3" detail="$4"
  ROWS+=("${status}"$'\t'"${dim}"$'\t'"${check}"$'\t'"${detail}")
  if [[ "$status" == "FAIL" ]]; then
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAILED_DIMS+=("$dim")
  else
    PASS_COUNT=$((PASS_COUNT + 1))
  fi
}

first_line() { printf '%s' "$1" | head -n 1; }

# check_version DIM CHECK BIN REGEX -- cmd args...
# Distinguishes: binary missing / ran but errored / version mismatch.
check_version() {
  local dim="$1" check="$2" bin="$3" regex="$4"
  shift 4
  if ! have "$bin"; then
    MISSING_BINS+=("$bin")
    record "$dim" "$check" "FAIL" "binary '${bin}' not found (command -v failed)"
    return
  fi
  local out rc
  out="$("$@" 2>&1)"
  rc=$?
  if [[ $rc -ne 0 ]]; then
    record "$dim" "$check" "FAIL" "'${bin}' exited ${rc}: $(first_line "$out")"
    return
  fi
  if [[ -z "$regex" ]] || printf '%s\n' "$out" | grep -Eq "$regex"; then
    record "$dim" "$check" "PASS" "$(first_line "$out")"
  else
    record "$dim" "$check" "FAIL" "version mismatch (want /${regex}/): $(first_line "$out")"
  fi
}

check_absent() { # dim check bin
  local dim="$1" check="$2" bin="$3"
  if have "$bin"; then
    record "$dim" "$check" "FAIL" "'${bin}' is present but should be ABSENT in flavor '${FLAVOR}'"
  else
    record "$dim" "$check" "PASS" "absent as expected"
  fi
}

# ---------------------------------------------------------------------------
# ENGINE — terraform XOR tofu, pinned to the expected version
# ---------------------------------------------------------------------------
if [[ "$TOOL" == "tf" ]]; then
  check_version "ENGINE" "terraform" "terraform" "^Terraform v${ETF}" terraform --version
  check_absent  "ENGINE" "tofu-absent" "tofu"
else
  check_version "ENGINE" "tofu" "tofu" "^OpenTofu v${EOT}" tofu --version
  check_absent  "ENGINE" "terraform-absent" "terraform"
fi

# ---------------------------------------------------------------------------
# TG — terragrunt is in every flavor
# ---------------------------------------------------------------------------
check_version "TG" "terragrunt" "terragrunt" "^terragrunt version v${ETG}" terragrunt --version

# ---------------------------------------------------------------------------
# CLOUD — each cloud is its own named check (so a single missing CLI is
# reported precisely, e.g. "CLOUD/gcloud: not found"). Clouds that must NOT
# be in this flavor are asserted absent (catches leakage across variants).
# ---------------------------------------------------------------------------
if [[ "$WANT_AWS" == "yes" ]]; then
  AWS_MM="$(printf '%s' "$EAWS" | awk -F. '{ if (NF >= 2) print $1 "." $2; else print $0 }')"
  check_version "CLOUD" "aws" "aws" "^aws-cli/${AWS_MM}" aws --version
else
  check_absent "CLOUD" "aws-absent" "aws"
fi

if [[ "$WANT_AZURE" == "yes" ]]; then
  check_version "CLOUD" "az" "az" "^azure-cli[[:space:]]+${EAZ}([[:space:]]|\$)" az --version
else
  check_absent "CLOUD" "az-absent" "az"
fi

if [[ "$WANT_GCP" == "yes" ]]; then
  check_version "CLOUD" "gcloud" "gcloud" "^Google Cloud SDK[[:space:]]+${EGCP}" gcloud --version
else
  check_absent "CLOUD" "gcloud-absent" "gcloud"
fi

# ---------------------------------------------------------------------------
# HELPERS — tflint / hcledit / sops / format-hcl on non-slim; absent on slim
# ---------------------------------------------------------------------------
if [[ "$HAS_HELPERS" == "yes" ]]; then
  check_version "HELPERS" "tflint"  "tflint"  "^TFLint version ${ETFLINT}" tflint --version
  check_version "HELPERS" "hcledit" "hcledit" "^${EHCLEDIT}" hcledit version
  check_version "HELPERS" "sops"    "sops"    "^sops ${ESOPS}" sops --version
else
  for b in tflint hcledit sops; do
    check_absent "HELPERS" "${b}-absent" "$b"
  done
fi

# ---------------------------------------------------------------------------
# FILES — entrypoint + fmt helpers must exist and be executable
# ---------------------------------------------------------------------------
for f in entrypoint.sh format-hcl fmt.sh terragrunt-fmt.sh; do
  p="/usr/bin/${f}"
  if [[ -x "$p" ]]; then
    record "FILES" "$f" "PASS" "${p} executable"
  elif [[ -e "$p" ]]; then
    record "FILES" "$f" "FAIL" "${p} exists but is not executable"
  else
    record "FILES" "$f" "FAIL" "${p} missing"
  fi
done

# ---------------------------------------------------------------------------
# ENTRYPOINT — run the REAL entrypoint.sh and assert it exits 0 and actually
# printed a signature line for every tool that should be present. This is the
# behavioral check the structure tests cannot do: it catches a broken
# entrypoint (non-zero exit, or a miswired cloud branch that errors instead
# of printing its version).
# ---------------------------------------------------------------------------
EP_OUT=""
EP_RC=0
if have entrypoint.sh; then
  EP_OUT="$(entrypoint.sh 2>&1)"
  EP_RC=$?
elif [[ -x /usr/bin/entrypoint.sh ]]; then
  EP_OUT="$(/usr/bin/entrypoint.sh 2>&1)"
  EP_RC=$?
else
  EP_RC=127
  EP_OUT="entrypoint.sh not found on PATH"
fi

# Expected signature tokens the entrypoint must have emitted.
EP_TOKENS=("TG|terragrunt version v")
if [[ "$TOOL" == "tf" ]]; then
  EP_TOKENS+=("ENGINE|Terraform v")
else
  EP_TOKENS+=("ENGINE|OpenTofu v")
fi
[[ "$WANT_AWS"   == "yes" ]] && EP_TOKENS+=("aws|aws-cli/")
[[ "$WANT_AZURE" == "yes" ]] && EP_TOKENS+=("az|azure-cli")
[[ "$WANT_GCP"   == "yes" ]] && EP_TOKENS+=("gcloud|Google Cloud SDK")

if [[ $EP_RC -ne 0 ]]; then
  record "ENTRYPOINT" "exit-code" "FAIL" "entrypoint.sh exited ${EP_RC}; last line: $(printf '%s' "$EP_OUT" | tail -n 1)"
else
  record "ENTRYPOINT" "exit-code" "PASS" "entrypoint.sh exited 0"
fi

for tok in "${EP_TOKENS[@]}"; do
  label="${tok%%|*}"
  pat="${tok#*|}"
  if printf '%s\n' "$EP_OUT" | grep -Fiq "$pat"; then
    record "ENTRYPOINT" "emits:${label}" "PASS" "found '${pat}'"
  else
    record "ENTRYPOINT" "emits:${label}" "FAIL" "entrypoint output is missing expected '${pat}'"
  fi
done

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
IMG_DESC="${FLAVOR} / ${TOOL}"
echo "==================================================================="
echo "  DIAGNOSIS: ${IMG_DESC}"
echo "==================================================================="
printf '%-6s %-11s %-20s %s\n' "STATUS" "DIMENSION" "CHECK" "DETAIL"
printf '%-6s %-11s %-20s %s\n' "------" "---------" "-----" "------"
for row in "${ROWS[@]}"; do
  IFS=$'\t' read -r r_status r_dim r_check r_detail <<<"$row"
  printf '%-6s %-11s %-20s %s\n' "$r_status" "$r_dim" "$r_check" "$r_detail"
done
echo "-------------------------------------------------------------------"
echo "  ${PASS_COUNT} passed, ${FAIL_COUNT} failed"

if [[ $FAIL_COUNT -eq 0 ]]; then
  echo "  ALL CHECKS PASSED — ${IMG_DESC}"
  echo "==================================================================="
  exit 0
fi

# Failure summary: name the broken dimension(s) and list each failing check.
uniq_dims="$(printf '%s\n' "${FAILED_DIMS[@]}" | sort -u | paste -sd ',' -)"
echo
echo "── BROKEN: ${IMG_DESC} → dimension(s): ${uniq_dims} ──"
for row in "${ROWS[@]}"; do
  IFS=$'\t' read -r r_status r_dim r_check r_detail <<<"$row"
  if [[ "$r_status" == "FAIL" ]]; then
    printf '  [%s] %s — %s\n' "$r_dim" "$r_check" "$r_detail"
  fi
done

# Root-cause correlation: if the entrypoint failed and a binary it invokes is
# missing/broken, point at that as the likely root rather than the symptom.
if printf '%s\n' "${FAILED_DIMS[@]}" | grep -qx "ENTRYPOINT" && [[ ${#MISSING_BINS[@]} -gt 0 ]]; then
  while IFS= read -r mb; do
    case "$mb" in
      terraform|tofu|terragrunt|aws|az|gcloud)
        echo "  ↳ root-cause hint: ENTRYPOINT failure is downstream of missing/broken '${mb}'"
        ;;
    esac
  done < <(printf '%s\n' "${MISSING_BINS[@]}" | sort -u)
fi
echo "==================================================================="
exit 1
