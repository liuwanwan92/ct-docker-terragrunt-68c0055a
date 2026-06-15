#!/usr/bin/env bash
# resolve-versions.sh -- Single source of truth for all version extraction.
#
# Extracts tool versions from Dockerfile ARGs and alpine-packages-aws.txt,
# computes derived version strings, and outputs them in a consistent format.
#
# Usage:
#   scripts/resolve-versions.sh                 # KEY=VALUE to stdout (default)
#   scripts/resolve-versions.sh --json           # JSON output
#   scripts/resolve-versions.sh --version-string # tf-X.Y.Z-ot-X.Y.Z-tg-X.Y.Z only
#   scripts/resolve-versions.sh --github-env     # append to $GITHUB_ENV
#
# Environment:
#   VERSION_OVERRIDE  If set, overrides TF/OT/TG versions (format: tf-X-ot-Y-tg-Z)

set -euo pipefail

# ---------------------------------------------------------------------------
# Locate project root (directory containing Dockerfile)
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${PROJECT_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"

DOCKERFILE="${PROJECT_ROOT}/Dockerfile"
AWS_PKG_FILE="${PROJECT_ROOT}/alpine-packages-aws.txt"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

extract_dockerfile_arg() {
  local key="$1"
  local value
  value="$(sed -nE "s/^ARG ${key}=([0-9.]+)$/\1/p" "${DOCKERFILE}" | head -1)"
  [ -n "${value}" ] || die "Could not extract ARG ${key} from ${DOCKERFILE}"
  printf '%s' "${value}"
}

extract_aws_version() {
  local value
  value="$(sed -nE 's/^aws-cli~=([0-9]+\.[0-9]+)$/\1/p' "${AWS_PKG_FILE}" | head -1)"
  [ -n "${value}" ] || die "Could not extract aws-cli version from ${AWS_PKG_FILE}"
  printf '%s' "${value}"
}

# ---------------------------------------------------------------------------
# Validate prerequisites
# ---------------------------------------------------------------------------
[ -f "${DOCKERFILE}" ]   || die "Dockerfile not found at ${DOCKERFILE}"
[ -f "${AWS_PKG_FILE}" ] || die "alpine-packages-aws.txt not found at ${AWS_PKG_FILE}"

# ---------------------------------------------------------------------------
# Extract versions
# ---------------------------------------------------------------------------
TF_VERSION="$(extract_dockerfile_arg TF_VERSION)"
OT_VERSION="$(extract_dockerfile_arg OT_VERSION)"
TG_VERSION="$(extract_dockerfile_arg TG_VERSION)"
GCP_VERSION="$(extract_dockerfile_arg GCP_VERSION)"
AZ_VERSION="$(extract_dockerfile_arg AZ_VERSION)"
TFLINT_VERSION="$(extract_dockerfile_arg TFLINT_VERSION)"
HCLEDIT_VERSION="$(extract_dockerfile_arg HCLEDIT_VERSION)"
SOPS_VERSION="$(extract_dockerfile_arg SOPS_VERSION)"
AWS_VERSION="$(extract_aws_version)"

# ---------------------------------------------------------------------------
# Handle VERSION_OVERRIDE (release builds)
# ---------------------------------------------------------------------------
if [ -n "${VERSION_OVERRIDE:-}" ]; then
  if [[ "${VERSION_OVERRIDE}" =~ ^tf-([0-9]+\.[0-9]+\.[0-9]+)-ot-([0-9]+\.[0-9]+\.[0-9]+)-tg-([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    TF_VERSION="${BASH_REMATCH[1]}"
    OT_VERSION="${BASH_REMATCH[2]}"
    TG_VERSION="${BASH_REMATCH[3]}"
  else
    die "Invalid VERSION_OVERRIDE format: ${VERSION_OVERRIDE} (expected tf-X.Y.Z-ot-X.Y.Z-tg-X.Y.Z)"
  fi
fi

# ---------------------------------------------------------------------------
# Compute derived values
# ---------------------------------------------------------------------------
TF_TG_VERSION="tf-${TF_VERSION}-tg-${TG_VERSION}"
OT_TG_VERSION="ot-${OT_VERSION}-tg-${TG_VERSION}"
VERSION_STRING="tf-${TF_VERSION}-ot-${OT_VERSION}-tg-${TG_VERSION}"

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
output_env() {
  cat <<EOF
TF_VERSION=${TF_VERSION}
OT_VERSION=${OT_VERSION}
TG_VERSION=${TG_VERSION}
GCP_VERSION=${GCP_VERSION}
AZ_VERSION=${AZ_VERSION}
TFLINT_VERSION=${TFLINT_VERSION}
HCLEDIT_VERSION=${HCLEDIT_VERSION}
SOPS_VERSION=${SOPS_VERSION}
AWS_VERSION=${AWS_VERSION}
TF_TG_VERSION=${TF_TG_VERSION}
OT_TG_VERSION=${OT_TG_VERSION}
VERSION_STRING=${VERSION_STRING}
EOF
}

output_json() {
  cat <<EOF
{
  "TF_VERSION": "${TF_VERSION}",
  "OT_VERSION": "${OT_VERSION}",
  "TG_VERSION": "${TG_VERSION}",
  "GCP_VERSION": "${GCP_VERSION}",
  "AZ_VERSION": "${AZ_VERSION}",
  "TFLINT_VERSION": "${TFLINT_VERSION}",
  "HCLEDIT_VERSION": "${HCLEDIT_VERSION}",
  "SOPS_VERSION": "${SOPS_VERSION}",
  "AWS_VERSION": "${AWS_VERSION}",
  "TF_TG_VERSION": "${TF_TG_VERSION}",
  "OT_TG_VERSION": "${OT_TG_VERSION}",
  "VERSION_STRING": "${VERSION_STRING}"
}
EOF
}

output_github_env() {
  if [ -z "${GITHUB_ENV:-}" ]; then
    die "GITHUB_ENV is not set. This mode is only for GitHub Actions."
  fi
  output_env >> "${GITHUB_ENV}"
  printf 'Wrote 12 variables to %s\n' "${GITHUB_ENV}" >&2
}

case "${1:-}" in
  --json)
    output_json
    ;;
  --version-string)
    printf '%s\n' "${VERSION_STRING}"
    ;;
  --github-env)
    output_github_env
    ;;
  "")
    output_env
    ;;
  *)
    printf 'Usage: %s [--json|--version-string|--github-env]\n' "$0" >&2
    exit 1
    ;;
esac
