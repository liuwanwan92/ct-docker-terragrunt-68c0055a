#!/usr/bin/env bash
# validate-image.sh -- Post-build image validation.
#
# Validates tool presence/absence and versions for a given image, flavor, and tool variant.
# Uses `docker run` to inspect the image.
#
# Usage:
#   scripts/validate-image.sh <image> <flavor> <tool>
#
# Example:
#   scripts/validate-image.sh devopsinfra/docker-terragrunt:aws-tf-1.15.6-tg-1.0.8 aws tf

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${PROJECT_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"

if [ $# -lt 3 ]; then
  printf 'Usage: %s <image> <flavor> <tool>\n' "$0" >&2
  printf '  flavor: slim|plain|aws|azure|gcp|aws-azure|aws-gcp|azure-gcp|aws-azure-gcp\n' >&2
  printf '  tool:   tf|ot\n' >&2
  exit 1
fi

IMAGE="$1"
FLAVOR="$2"
TOOL="$3"

PASS=0
FAIL=0

check_pass() { printf '  PASS %s\n' "$1"; PASS=$((PASS + 1)); }
check_fail() { printf '  FAIL %s: %s\n' "$1" "$2" >&2; FAIL=$((FAIL + 1)); }

run_in_image() {
  docker run --rm --entrypoint="" "${IMAGE}" /bin/sh -c "$1" 2>&1
}

echo "=== Image validation: ${IMAGE} ==="
echo "  Flavor: ${FLAVOR}  Tool: ${TOOL}"

# --- Resolve expected versions ---
VERSIONS_OUTPUT="$(bash "${SCRIPT_DIR}/resolve-versions.sh")"
get_var() { printf '%s\n' "${VERSIONS_OUTPUT}" | sed -n "s/^${1}=//p"; }

TF_VERSION="$(get_var TF_VERSION)"
OT_VERSION="$(get_var OT_VERSION)"
TG_VERSION="$(get_var TG_VERSION)"
TFLINT_VERSION="$(get_var TFLINT_VERSION)"
HCLEDIT_VERSION="$(get_var HCLEDIT_VERSION)"
SOPS_VERSION="$(get_var SOPS_VERSION)"
AWS_VERSION="$(get_var AWS_VERSION)"
GCP_VERSION="$(get_var GCP_VERSION)"
AZ_VERSION="$(get_var AZ_VERSION)"

# --- Determine expected tool set based on flavor ---
SLIM="no"; TF="no"; OT="no"; AWS="no"; AZURE="no"; GCP="no"
case "${FLAVOR}" in
  slim)           SLIM="yes"; ;;
  plain)          ;;
  aws)            AWS="yes"; ;;
  azure)          AZURE="yes"; ;;
  gcp)            GCP="yes"; ;;
  aws-azure)      AWS="yes"; AZURE="yes"; ;;
  aws-gcp)        AWS="yes"; GCP="yes"; ;;
  azure-gcp)      AZURE="yes"; GCP="yes"; ;;
  aws-azure-gcp)  AWS="yes"; AZURE="yes"; GCP="yes"; ;;
  *) printf 'Unknown flavor: %s\n' "${FLAVOR}" >&2; exit 1 ;;
esac

case "${TOOL}" in
  tf) TF="yes" ;;
  ot) OT="yes" ;;
  *) printf 'Unknown tool: %s (expected tf or ot)\n' "${TOOL}" >&2; exit 1 ;;
esac

# --- Tool presence/absence checks ---
echo "[Tool presence/absence]"

check_present() {
  local name="$1"
  if run_in_image "command -v ${name}" | grep -q "${name}"; then
    check_pass "${name} is present"
  else
    check_fail "${name}" "expected present but not found"
  fi
}

check_absent() {
  local name="$1"
  local result
  result="$(run_in_image "command -v ${name} || true")"
  if [ -z "${result}" ]; then
    check_pass "${name} is absent"
  else
    check_fail "${name}" "expected absent but found at ${result}"
  fi
}

# Terraform / OpenTofu
if [ "${TF}" = "yes" ]; then check_present terraform; else check_absent terraform; fi
if [ "${OT}" = "yes" ]; then check_present tofu; else check_absent tofu; fi
check_present terragrunt

# Non-slim tools
if [ "${SLIM}" = "no" ]; then
  for t in tflint hcledit sops docker go python3 pip3; do
    check_present "${t}"
  done
else
  for t in tflint hcledit sops docker go python3 pip3; do
    check_absent "${t}"
  done
fi

# Cloud CLIs
if [ "${AWS}" = "yes" ]; then check_present aws; else check_absent aws; fi
if [ "${AZURE}" = "yes" ]; then check_present az; else check_absent az; fi
if [ "${GCP}" = "yes" ]; then check_present gcloud; else check_absent gcloud; fi

# --- Version checks ---
echo "[Version verification]"

if [ "${TF}" = "yes" ]; then
  actual="$(run_in_image 'terraform --version 2>&1 | head -1')"
  if printf '%s' "${actual}" | grep -q "Terraform v${TF_VERSION}"; then
    check_pass "Terraform v${TF_VERSION}"
  else
    check_fail "Terraform" "expected v${TF_VERSION}, got: ${actual}"
  fi
fi

if [ "${OT}" = "yes" ]; then
  actual="$(run_in_image 'tofu --version 2>&1 | head -1')"
  if printf '%s' "${actual}" | grep -q "OpenTofu v${OT_VERSION}"; then
    check_pass "OpenTofu v${OT_VERSION}"
  else
    check_fail "OpenTofu" "expected v${OT_VERSION}, got: ${actual}"
  fi
fi

actual="$(run_in_image 'terragrunt --version 2>&1 | head -1')"
if printf '%s' "${actual}" | grep -q "terragrunt version v${TG_VERSION}"; then
  check_pass "Terragrunt v${TG_VERSION}"
else
  check_fail "Terragrunt" "expected v${TG_VERSION}, got: ${actual}"
fi

if [ "${SLIM}" = "no" ]; then
  actual="$(run_in_image 'tflint --version 2>&1 | head -1')"
  if printf '%s' "${actual}" | grep -q "TFLint version ${TFLINT_VERSION}"; then
    check_pass "TFLint ${TFLINT_VERSION}"
  else
    check_fail "TFLint" "expected ${TFLINT_VERSION}, got: ${actual}"
  fi

  actual="$(run_in_image 'hcledit version 2>&1 | head -1')"
  if printf '%s' "${actual}" | grep -q "${HCLEDIT_VERSION}"; then
    check_pass "hcledit ${HCLEDIT_VERSION}"
  else
    check_fail "hcledit" "expected ${HCLEDIT_VERSION}, got: ${actual}"
  fi

  actual="$(run_in_image 'sops --version 2>&1 | head -1')"
  if printf '%s' "${actual}" | grep -q "sops ${SOPS_VERSION}"; then
    check_pass "sops ${SOPS_VERSION}"
  else
    check_fail "sops" "expected ${SOPS_VERSION}, got: ${actual}"
  fi
fi

if [ "${AWS}" = "yes" ]; then
  actual="$(run_in_image 'aws --version 2>&1 | head -1')"
  if printf '%s' "${actual}" | grep -q "aws-cli/${AWS_VERSION}"; then
    check_pass "AWS CLI ${AWS_VERSION}"
  else
    check_fail "AWS CLI" "expected ${AWS_VERSION}, got: ${actual}"
  fi
fi

if [ "${AZURE}" = "yes" ]; then
  actual="$(run_in_image 'az version --output tsv 2>/dev/null | head -1')"
  if printf '%s' "${actual}" | grep -q "${AZ_VERSION}"; then
    check_pass "Azure CLI ${AZ_VERSION}"
  else
    check_fail "Azure CLI" "expected ${AZ_VERSION}, got: ${actual}"
  fi
fi

if [ "${GCP}" = "yes" ]; then
  actual="$(run_in_image 'gcloud --version 2>&1 | head -1')"
  if printf '%s' "${actual}" | grep -q "Google Cloud SDK ${GCP_VERSION}"; then
    check_pass "GCP SDK ${GCP_VERSION}"
  else
    check_fail "GCP SDK" "expected ${GCP_VERSION}, got: ${actual}"
  fi
fi

# --- Metadata checks ---
echo "[Metadata]"
workdir="$(docker inspect --format='{{.Config.WorkingDir}}' "${IMAGE}" 2>/dev/null || true)"
if [ "${workdir}" = "/data" ]; then
  check_pass "WORKDIR=/data"
else
  check_fail "WORKDIR" "expected /data, got: ${workdir}"
fi

cmd="$(docker inspect --format='{{json .Config.Cmd}}' "${IMAGE}" 2>/dev/null || true)"
if printf '%s' "${cmd}" | grep -q 'entrypoint.sh'; then
  check_pass "CMD includes entrypoint.sh"
else
  check_fail "CMD" "expected entrypoint.sh, got: ${cmd}"
fi

# --- Summary ---
printf '\n=== SUMMARY: %d passed, %d failed ===\n' "${PASS}" "${FAIL}"
if [ "${FAIL}" -gt 0 ]; then
  exit 1
fi
