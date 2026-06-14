#!/bin/bash
# Diagnostic smoke-test runner for docker-terragrunt images.
# Runs every check independently (never exits early), groups results
# by category, and prints a single summary line at the end.
#
# Exit 0 = all checks passed, 1 = at least one failure.

set -u

# ---------------------------------------------------------------------------
# Counters
# ---------------------------------------------------------------------------
TOTAL=0
PASSED=0
declare -a FAILED_CATS=()

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Record a pass/fail result.
#   $1 = category   (e.g. TOOLS)
#   $2 = description
#   $3 = "ok" | "fail"
#   $4 = optional detail (shown only on failure)
record() {
  local cat="$1" desc="$2" status="$3" detail="${4:-}"
  TOTAL=$((TOTAL + 1))
  if [[ "${status}" == "ok" ]]; then
    PASSED=$((PASSED + 1))
    printf '[%-10s] ✅ %s\n' "${cat}" "${desc}"
  else
    printf '[%-10s] ❌ %s' "${cat}" "${desc}"
    if [[ -n "${detail}" ]]; then
      printf ' (%s)' "${detail}"
    fi
    printf '\n'
    # Track unique failed categories
    local found=0
    for c in "${FAILED_CATS[@]+"${FAILED_CATS[@]}"}"; do
      if [[ "${c}" == "${cat}" ]]; then found=1; break; fi
    done
    if [[ "${found}" -eq 0 ]]; then
      FAILED_CATS+=("${cat}")
    fi
  fi
}

# Run a command; record pass if exit-0, fail otherwise.
#   check CATEGORY description command [args...]
check() {
  local cat="$1" desc="$2"
  shift 2
  local output
  if output=$("$@" 2>&1); then
    record "${cat}" "${desc}" "ok"
  else
    local short
    short="$(printf '%s' "${output}" | head -1 | cut -c1-120)"
    record "${cat}" "${desc}" "fail" "${short}"
  fi
}

# Run a command and verify its stdout matches a regex.
#   check_output CATEGORY description regex command [args...]
check_output() {
  local cat="$1" desc="$2" regex="$3"
  shift 3
  local output rc=0
  output=$("$@" 2>&1) || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    local short
    short="$(printf '%s' "${output}" | head -1 | cut -c1-120)"
    record "${cat}" "${desc}" "fail" "exit=${rc} ${short}"
  elif printf '%s' "${output}" | grep -Eq "${regex}"; then
    record "${cat}" "${desc}" "ok"
  else
    local short
    short="$(printf '%s' "${output}" | head -1 | cut -c1-120)"
    record "${cat}" "${desc}" "fail" "output mismatch: ${short}"
  fi
}

# ---------------------------------------------------------------------------
# [META] Basic environment
# ---------------------------------------------------------------------------
echo "========================================"
echo " docker-terragrunt diagnostic"
echo "========================================"
echo ""

if [[ "$(pwd)" == "/data" ]]; then
  record "META" "WORKDIR is /data" "ok"
else
  record "META" "WORKDIR is /data" "fail" "pwd=$(pwd)"
fi
check "META" "bash is available" bash --version

# ---------------------------------------------------------------------------
# [ENTRYPOINT] entrypoint.sh
# ---------------------------------------------------------------------------
if [[ -x /usr/bin/entrypoint.sh ]]; then
  record "ENTRYPOINT" "entrypoint.sh is executable" "ok"
  check_output "ENTRYPOINT" "entrypoint.sh runs and prints terragrunt version" \
    "terragrunt version v[0-9]" /usr/bin/entrypoint.sh
else
  record "ENTRYPOINT" "entrypoint.sh is executable" "fail" "not found or not executable"
  record "ENTRYPOINT" "entrypoint.sh runs" "fail" "skipped"
fi

# ---------------------------------------------------------------------------
# [SCRIPTS] format-hcl, fmt.sh, terragrunt-fmt.sh
# ---------------------------------------------------------------------------
for script in format-hcl fmt.sh terragrunt-fmt.sh; do
  if [[ -x "/usr/bin/${script}" ]]; then
    record "SCRIPTS" "${script} is executable" "ok"
  else
    record "SCRIPTS" "${script} is executable" "fail" "not found or not executable"
  fi
done
check_output "SCRIPTS" "format-hcl -help prints usage" "Usage: format-hcl" format-hcl -help
check_output "SCRIPTS" "terragrunt-fmt.sh --help prints usage" "Usage: terragrunt-fmt.sh" terragrunt-fmt.sh --help

# ---------------------------------------------------------------------------
# [TOOLS] terraform / tofu + terragrunt
# ---------------------------------------------------------------------------
has_tf=0
has_ot=0

if command -v terraform >/dev/null 2>&1; then
  has_tf=1
  check_output "TOOLS" "terraform --version" "^Terraform v[0-9]" terraform --version
fi
if command -v tofu >/dev/null 2>&1; then
  has_ot=1
  check_output "TOOLS" "tofu --version" "^OpenTofu v[0-9]" tofu --version
fi

if [[ "${has_tf}" -eq 1 && "${has_ot}" -eq 1 ]]; then
  record "TOOLS" "terraform/tofu mutual exclusion" "fail" "both installed"
elif [[ "${has_tf}" -eq 0 && "${has_ot}" -eq 0 ]]; then
  record "TOOLS" "terraform or tofu present" "fail" "neither installed"
else
  record "TOOLS" "terraform/tofu mutual exclusion" "ok"
fi

check_output "TOOLS" "terragrunt --version" "^terragrunt version v[0-9]" terragrunt --version

# ---------------------------------------------------------------------------
# [HELPERS] tflint, hcledit, sops (only if present)
# ---------------------------------------------------------------------------
if command -v tflint >/dev/null 2>&1; then
  check_output "HELPERS" "tflint --version" "^TFLint version [0-9]" tflint --version
fi
if command -v hcledit >/dev/null 2>&1; then
  check_output "HELPERS" "hcledit version" "^[0-9]+\.[0-9]+" hcledit version
fi
if command -v sops >/dev/null 2>&1; then
  check_output "HELPERS" "sops --version" "^sops [0-9]+" sops --version
fi

# ---------------------------------------------------------------------------
# [PYTHON] python3, pip3, pip modules (only if present)
# ---------------------------------------------------------------------------
if command -v python3 >/dev/null 2>&1; then
  check "PYTHON" "python3 --version" python3 --version
  if command -v pip3 >/dev/null 2>&1; then
    check "PYTHON" "pip3 --version" pip3 --version
  fi
  # Core pip modules
  for mod in hcl2 requests github cloudflare slack_sdk anyio zipp; do
    if python3 -c "import ${mod}" >/dev/null 2>&1; then
      record "PYTHON" "import ${mod}" "ok"
    else
      record "PYTHON" "import ${mod}" "fail" "ModuleNotFoundError"
    fi
  done
  # boto3 (only relevant for AWS flavors)
  if command -v aws >/dev/null 2>&1; then
    if python3 -c "import boto3" >/dev/null 2>&1; then
      record "PYTHON" "import boto3" "ok"
    else
      record "PYTHON" "import boto3" "fail" "ModuleNotFoundError"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# [GO] go (only if present)
# ---------------------------------------------------------------------------
if command -v go >/dev/null 2>&1; then
  check_output "GO" "go version" "^go version go[0-9]" go version
fi

# ---------------------------------------------------------------------------
# [DOCKER] docker (only if present)
# ---------------------------------------------------------------------------
if command -v docker >/dev/null 2>&1; then
  check "DOCKER" "docker --version" docker --version
fi

# ---------------------------------------------------------------------------
# [CLOUD-CLI] aws, az, gcloud (only if present)
# ---------------------------------------------------------------------------
if command -v aws >/dev/null 2>&1; then
  check_output "CLOUD-CLI" "aws --version" "^aws-cli/[0-9]" aws --version
fi
if command -v az >/dev/null 2>&1; then
  check_output "CLOUD-CLI" "az --version" "azure-cli" az --version
fi
if command -v gcloud >/dev/null 2>&1; then
  check_output "CLOUD-CLI" "gcloud --version" "Google Cloud SDK" gcloud --version
fi

# ---------------------------------------------------------------------------
# [CLEANUP] Build artifacts should have been removed
# ---------------------------------------------------------------------------
cleanup_ok=1
for f in /tmp/alpine-packages.txt /tmp/alpine-packages-nonslim.txt \
         /tmp/alpine-packages-aws.txt /tmp/pip_common_requirements.txt \
         /tmp/pip_aws_requirements.txt; do
  if [[ -f "${f}" ]]; then
    record "CLEANUP" "${f} removed" "fail" "still exists"
    cleanup_ok=0
  fi
done
if [[ "${cleanup_ok}" -eq 1 ]]; then
  record "CLEANUP" "build artifacts removed" "ok"
fi

if [[ -d /var/cache/apk ]]; then
  count="$(find /var/cache/apk -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)"
  if [[ "${count}" -eq 0 ]]; then
    record "CLEANUP" "apk cache cleaned" "ok"
  else
    record "CLEANUP" "apk cache cleaned" "fail" "${count} entries remain"
  fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "========================================"
if [[ "${TOTAL}" -eq "${PASSED}" ]]; then
  printf 'ALL CHECKS PASSED (%d/%d)\n' "${PASSED}" "${TOTAL}"
  exit 0
else
  failed=$((TOTAL - PASSED))
  cat_list=""
  for c in "${FAILED_CATS[@]}"; do
    if [[ -n "${cat_list}" ]]; then cat_list="${cat_list}, ${c}"; else cat_list="${c}"; fi
  done
  printf '%d FAILED (%d/%d passed): [%s]\n' "${failed}" "${PASSED}" "${TOTAL}" "${cat_list}"
  exit 1
fi
