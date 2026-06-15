#!/usr/bin/env bash
# preflight-check.sh -- Pre-build consistency check.
#
# Validates that all version sources agree, source files are intact,
# and (optionally) the target git tag doesn't already exist.
#
# Usage:
#   scripts/preflight-check.sh                    # basic check
#   PREFLIGHT_CHECK_TAG=yes scripts/preflight-check.sh  # also verify tag doesn't exist
#
# Exit 0 on success, 1 on first failure.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${PROJECT_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"

PASS=0
FAIL=0

check_pass() { printf '  PASS %s\n' "$1"; PASS=$((PASS + 1)); }
check_fail() { printf '  FAIL %s: %s\n' "$1" "$2" >&2; FAIL=$((FAIL + 1)); }

echo "=== Pre-flight check ==="

# --- 1. Source files exist ---
echo "[Source files]"
for f in Dockerfile alpine-packages.txt alpine-packages-nonslim.txt alpine-packages-aws.txt entrypoint.sh; do
  if [ -f "${PROJECT_ROOT}/${f}" ]; then
    check_pass "${f} exists"
  else
    check_fail "${f} exists" "file not found"
  fi
done

# --- 2. Version resolution ---
echo "[Version resolution]"
VERSIONS_OUTPUT=""
if VERSIONS_OUTPUT="$(bash "${SCRIPT_DIR}/resolve-versions.sh" 2>&1)"; then
  check_pass "resolve-versions.sh succeeded"
else
  check_fail "resolve-versions.sh" "script failed: ${VERSIONS_OUTPUT}"
  printf '\n=== SUMMARY: %d passed, %d failed ===\n' "${PASS}" "${FAIL}"
  exit 1
fi

# Parse versions
get_var() { printf '%s\n' "${VERSIONS_OUTPUT}" | sed -n "s/^${1}=//p"; }

# --- 3. All version keys non-empty ---
echo "[Version completeness]"
for key in TF_VERSION OT_VERSION TG_VERSION GCP_VERSION AZ_VERSION \
           TFLINT_VERSION HCLEDIT_VERSION SOPS_VERSION AWS_VERSION \
           VERSION_STRING TF_TG_VERSION OT_TG_VERSION; do
  val="$(get_var "${key}")"
  if [ -n "${val}" ]; then
    check_pass "${key}=${val}"
  else
    check_fail "${key}" "empty or missing"
  fi
done

# --- 4. Version format validation ---
echo "[Version format]"
VERSION_RE='^[0-9]+\.[0-9]+(\.[0-9]+)?$'
for key in TF_VERSION OT_VERSION TG_VERSION GCP_VERSION AZ_VERSION \
           TFLINT_VERSION HCLEDIT_VERSION SOPS_VERSION AWS_VERSION; do
  val="$(get_var "${key}")"
  if [[ "${val}" =~ ${VERSION_RE} ]]; then
    check_pass "${key} format (${val})"
  else
    check_fail "${key} format" "'${val}' does not match ${VERSION_RE}"
  fi
done

VERSION_STRING="$(get_var VERSION_STRING)"
if [[ "${VERSION_STRING}" =~ ^tf-[0-9]+\.[0-9]+\.[0-9]+-ot-[0-9]+\.[0-9]+\.[0-9]+-tg-[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  check_pass "VERSION_STRING format (${VERSION_STRING})"
else
  check_fail "VERSION_STRING format" "'${VERSION_STRING}' invalid"
fi

# --- 5. Dockerfile ARG format ---
echo "[Dockerfile ARG format]"
for key in TF_VERSION OT_VERSION TG_VERSION GCP_VERSION AZ_VERSION \
           TFLINT_VERSION HCLEDIT_VERSION SOPS_VERSION; do
  if grep -qE "^ARG ${key}=[0-9.]+$" "${PROJECT_ROOT}/Dockerfile"; then
    check_pass "ARG ${key} format"
  else
    check_fail "ARG ${key}" "not found or malformed in Dockerfile"
  fi
done

# --- 6. Alpine package pin format ---
echo "[Alpine package pins]"
for f in alpine-packages.txt alpine-packages-nonslim.txt alpine-packages-aws.txt; do
  filepath="${PROJECT_ROOT}/${f}"
  if [ -f "${filepath}" ]; then
    bad_lines="$(grep -cvE '^(#.*|[a-z].*~=.*|[a-z].*)$' "${filepath}" 2>/dev/null || true)"
    if [ "${bad_lines:-0}" -eq 0 ]; then
      check_pass "${f} format valid"
    else
      check_fail "${f} format" "${bad_lines} malformed line(s)"
    fi
  fi
done

# --- 7. Git tag check (optional) ---
if [ "${PREFLIGHT_CHECK_TAG:-no}" = "yes" ]; then
  echo "[Git tag check]"
  if [ -n "${VERSION_OVERRIDE:-}" ]; then
    TAG="${VERSION_OVERRIDE}"
  else
    TAG="${VERSION_STRING}"
  fi
  if git -C "${PROJECT_ROOT}" rev-parse -q --verify "refs/tags/${TAG}" >/dev/null 2>&1; then
    check_fail "Tag ${TAG}" "already exists locally"
  else
    check_pass "Tag ${TAG} does not exist locally"
  fi
  if git -C "${PROJECT_ROOT}" ls-remote --exit-code --tags origin "${TAG}" >/dev/null 2>&1; then
    check_fail "Tag ${TAG}" "already exists on remote"
  else
    check_pass "Tag ${TAG} does not exist on remote"
  fi
fi

# --- Summary ---
printf '\n=== SUMMARY: %d passed, %d failed ===\n' "${PASS}" "${FAIL}"
if [ "${FAIL}" -gt 0 ]; then
  exit 1
fi
