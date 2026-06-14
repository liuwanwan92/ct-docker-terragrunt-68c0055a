#!/bin/sh
# entrypoint.sh - Docker container entrypoint for docker-terragrunt
#
# Default mode: print versions of installed IaaS tools.
# Diagnose mode (--diagnose): print comprehensive diagnostic report showing
#   build chain results, present/absent components, and skip reasons.

# ---- diagnose mode ----

diagnose() {
  sep="=========================================="

  printf '%s\n' "$sep"
  printf '  docker-terragrunt DIAGNOSTIC REPORT\n'
  printf '%s\n' "$sep"

  # ---- OS / arch ----
  printf '\n--- Base image ---\n'
  if [ -f /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    printf '  OS:           %s %s\n' "${NAME:-unknown}" "${VERSION_ID:-}"
  fi
  printf '  Architecture: %s\n' "$(uname -m)"

  # ---- Build-time trace ----
  # Report what was actually installed based on probing.
  printf '\n--- Build chain trace ---\n'

  if command -v terraform > /dev/null 2>&1; then
    _tf_status="INSTALLED"
    _tf_ver=$(terraform version 2>/dev/null | head -1)
  else
    _tf_status="NOT INSTALLED"
    _tf_ver="(TF=no or not requested)"
  fi
  printf '  Terraform:    %s  %s\n' "$_tf_status" "$_tf_ver"

  if command -v tofu > /dev/null 2>&1; then
    _ot_status="INSTALLED"
    _ot_ver=$(tofu --version 2>/dev/null | head -1)
  else
    _ot_status="NOT INSTALLED"
    _ot_ver="(OT=no or not requested)"
  fi
  printf '  OpenTofu:     %s  %s\n' "$_ot_status" "$_ot_ver"

  _tg_ver=$(terragrunt --version 2>/dev/null | head -1)
  printf '  Terragrunt:   INSTALLED  %s\n' "$_tg_ver"

  # ---- Helper binaries ----
  printf '\n--- Helper binaries ---\n'
  _check_optional_tool() {
    _name="$1"
    _cmd="$2"
    _reason="$3"
    if command -v "$_cmd" > /dev/null 2>&1; then
      _ver=$("$_cmd" --version 2>/dev/null | head -1)
      printf '  %-14s PRESENT   %s\n' "${_name}:" "$_ver"
    else
      printf '  %-14s ABSENT    (%s)\n' "${_name}:" "$_reason"
    fi
  }

  _check_optional_tool "TFLint" "tflint" "slim or not installed"
  _check_optional_tool "hcledit" "hcledit" "slim or not installed"
  _check_optional_tool "sops" "sops" "slim or not installed"
  _check_optional_tool "Python3" "python3" "slim excludes Python"
  _check_optional_tool "pip3" "pip3" "slim excludes pip"

  # ---- Non-slim tools ----
  printf '\n--- Non-slim tools ---\n'
  for bin in bc docker go gpg gh make task openssl; do
    if command -v "$bin" > /dev/null 2>&1; then
      printf '  %-14s PRESENT\n' "${bin}:"
    else
      printf '  %-14s ABSENT    (slim flavor)\n' "${bin}:"
    fi
  done

  # ---- Python modules ----
  if command -v pip3 > /dev/null 2>&1; then
    printf '\n--- Python modules ---\n'
    _pip_list=$(pip3 list 2>/dev/null)
    for mod in cloudflare PyGithub python-hcl2 requests slack_sdk boto3 anyio zipp; do
      if printf '%s\n' "$_pip_list" | grep -qi "$mod"; then
        printf '  %-18s INSTALLED\n' "${mod}:"
      else
        printf '  %-18s NOT INSTALLED\n' "${mod}:"
      fi
    done
  fi

  # ---- Cloud CLIs ----
  printf '\n--- Cloud CLIs ---\n'
  if command -v aws > /dev/null 2>&1; then
    _aws_ver=$(aws --version 2>/dev/null | head -1)
    printf '  AWS CLI:      PRESENT   %s\n' "$_aws_ver"
  else
    printf '  AWS CLI:      ABSENT    (AWS=no or flavor does not include it)\n'
  fi

  if command -v az > /dev/null 2>&1; then
    _az_ver=$(az version --output table 2>/dev/null | head -3)
    printf '  Azure CLI:    PRESENT\n%s\n' "$_az_ver"
  else
    printf '  Azure CLI:    ABSENT    (AZURE=no or flavor does not include it)\n'
  fi

  if command -v gcloud > /dev/null 2>&1; then
    _gcp_ver=$(gcloud --version 2>/dev/null | head -1)
    printf '  GCloud SDK:   PRESENT   %s\n' "$_gcp_ver"
  else
    printf '  GCloud SDK:   ABSENT    (GCP=no or flavor does not include it)\n'
  fi

  # ---- Docker labels ----
  printf '\n--- Docker image labels ---\n'
  if command -v cat > /dev/null 2>&1 && [ -f /proc/1/environ ]; then
    printf '  (labels available via docker inspect on host)\n'
  else
    printf '  (unable to read labels from inside container)\n'
  fi

  # ---- File system ----
  printf '\n--- Key files ---\n'
  for f in /usr/bin/entrypoint.sh /usr/bin/format-hcl /usr/bin/fmt.sh /usr/bin/terragrunt-fmt.sh; do
    if [ -f "$f" ]; then
      _perms=$(ls -l "$f" 2>/dev/null | awk '{print $1}')
      printf '  %-40s %s\n' "$f" "$_perms"
    else
      printf '  %-40s MISSING!\n' "$f"
    fi
  done

  # ---- Cleanup verification ----
  printf '\n--- Cleanup verification ---\n'
  _clean=true
  for f in /tmp/alpine-packages.txt /tmp/alpine-packages-nonslim.txt /tmp/alpine-packages-aws.txt \
           /tmp/pip_common_requirements.txt /tmp/pip_aws_requirements.txt; do
    if [ -f "$f" ]; then
      printf '  WARNING: %s still exists (should have been cleaned)\n' "$f"
      _clean=false
    fi
  done
  if [ "$_clean" = true ]; then
    printf '  Temporary files: cleaned\n'
  fi
  if [ -d /var/cache/apk ] && [ -n "$(find /var/cache/apk -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
    printf '  APK cache: NOT clean\n'
  else
    printf '  APK cache: clean\n'
  fi

  printf '\n%s\n' "$sep"
  printf '  END OF DIAGNOSTIC REPORT\n'
  printf '%s\n' "$sep"
}

# ---- main ----

case "${1:-}" in
  --diagnose|-d)
    diagnose
    exit 0
    ;;
esac

# Default behavior: print versions of installed tools
if command -v aws > /dev/null; then
  aws --version ; echo
fi

if command -v az > /dev/null; then
  az version --output table ; echo
fi

if command -v gcloud > /dev/null; then
  gcloud --version ; echo
fi

if command -v terraform > /dev/null; then
  terraform --version ; echo
fi

if command -v tofu > /dev/null; then
  tofu --version ; echo
fi

terragrunt --version ; echo
