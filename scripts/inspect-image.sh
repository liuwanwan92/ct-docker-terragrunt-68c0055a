#!/bin/bash
# inspect-image.sh - Inspect a docker-terragrunt image and verify its contents
# match the expected flavor/tool profile.
#
# Usage:
#   inspect-image.sh [OPTIONS] <image> <flavor> <tool>
#
# Exit codes:
#   0 - all checks passed
#   1 - one or more checks FAILED (component mismatch)
#   2 - usage error or image not found
#
# Components are reported as:
#   [PASS] component is in the expected state
#   [FAIL] component is NOT in the expected state (mismatch)
#   [SKIP] check intentionally skipped (with reason)
#   [WARN] non-critical observation

set -euo pipefail

readonly SCRIPT_NAME="inspect-image.sh"

# ---- color helpers ----
_color() {
  if [ "${NO_COLOR:-}" = "" ] && [ -t 1 ]; then
    printf '\033[%sm' "$1"
  fi
}

_pass() { printf '%s[PASS]%s %s\n' "$(_color "32")" "$(_color "")" "$1"; }
_fail() { printf '%s[FAIL]%s %s\n' "$(_color "31")" "$(_color "")" "$1"; }
_skip() { printf '%s[SKIP]%s %s\n' "$(_color "33")" "$(_color "")" "$1"; }
_warn() { printf '%s[WARN]%s %s\n' "$(_color "33")" "$(_color "")" "$1"; }
_header() { printf '\n%s=== %s ===%s\n' "$(_color "1")" "$1" "$(_color "")"; }
_info() { printf '       %s\n' "$1"; }

# ---- counters ----
_passes=0
_failures=0
_skips=0

record_pass() { _pass "$1"; _passes=$((_passes + 1)); }
record_fail() { _fail "$1"; _failures=$((_failures + 1)); }
record_skip() { _skip "$1"; _skips=$((_skips + 1)); }

# ---- usage ----
usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS] <image> <flavor> <tool>

Inspect a docker-terragrunt image and verify its contents match the expected
flavor/tool profile. Reports present/absent components with skip reasons.

Arguments:
  image     Full image reference (e.g. devopsinfra/docker-terragrunt:plain-tf-1.15.6-tg-1.0.8)
  flavor    Expected flavor: slim, plain, aws, azure, gcp, aws-azure, aws-gcp, azure-gcp, aws-azure-gcp
  tool      Expected tool variant: tf or ot

Options:
  --tf-version VER       Expected Terraform version (e.g. 1.15.6)
  --ot-version VER       Expected OpenTofu version (e.g. 1.12.1)
  --tg-version VER       Expected Terragrunt version (e.g. 1.0.8)
  --aws-version VER      Expected AWS CLI minor version (e.g. 2.27)
  --az-version VER       Expected Azure CLI version (e.g. 2.87.0)
  --gcp-version VER      Expected GCP SDK version (e.g. 572.0.0)
  --skip-versions        Skip all version matching; only check presence/absence
  --skip-labels          Skip Docker label checks
  --no-color             Disable colored output
  -h, --help             Show this help

Exit codes:
  0  All checks passed
  1  One or more checks FAILED
  2  Usage error or image not found

Examples:
  ${SCRIPT_NAME} devopsinfra/docker-terragrunt:aws-tf-1.15.6-tg-1.0.8 aws tf \\
    --tf-version 1.15.6 --tg-version 1.0.8

  ${SCRIPT_NAME} ghcr.io/devops-infra/docker-terragrunt:test-slim-ot-latest slim ot --skip-versions
EOF
}

# ---- docker helpers ----

# Run a command inside the image, capture combined output and exit code.
# Usage: _container_output=$(run_in_container "command string")
# The exit code of the command is available via $CONTAINER_RC
run_in_container() {
  local cmd="$1"
  local out
  local rc=0
  out=$(docker run --rm --entrypoint="" "$IMAGE" sh -c "$cmd" 2>&1) || rc=$?
  CONTAINER_RC=$rc
  printf '%s' "$out"
}

# ---- check functions ----

check_labels() {
  _header "Docker image labels"

  local labels
  if ! labels=$(docker inspect --format='{{range $k, $v := .Config.Labels}}{{$k}}={{$v}}
{{end}}' "$IMAGE" 2>/dev/null); then
    record_fail "Cannot read image labels (is the image available locally?)"
    return
  fi

  if [ -z "$labels" ]; then
    record_warn "No labels found on image"
    return
  fi

  local -a important_labels=(
    "org.opencontainers.image.version"
    "org.opencontainers.image.title"
    "org.label-schema.version"
    "org.label-schema.name"
    "org.label-schema.vcs-ref"
    "org.label-schema.build-date"
  )

  for key in "${important_labels[@]}"; do
    local val
    val=$(printf '%s\n' "$labels" | sed -n "s|^${key}=||p" | head -1)
    if [ -n "$val" ]; then
      record_pass "label ${key}=${val}"
    else
      record_warn "label ${key} not found"
    fi
  done

  # ---- Build-arg labels (embedded by Dockerfile) ----
  _header "Build-arg labels (from Dockerfile)"

  # Helper: read a specific label value
  _get_label() {
    printf '%s\n' "$labels" | sed -n "s|^$1=||p" | head -1
  }

  local ba_slim ba_tf ba_ot ba_tg ba_aws ba_gcp ba_azure
  ba_slim=$(_get_label "devops-infra.build-args.slim")
  ba_tf=$(_get_label "devops-infra.build-args.tf")
  ba_ot=$(_get_label "devops-infra.build-args.ot")
  ba_tg=$(_get_label "devops-infra.build-args.tg")
  ba_aws=$(_get_label "devops-infra.build-args.aws")
  ba_gcp=$(_get_label "devops-infra.build-args.gcp")
  ba_azure=$(_get_label "devops-infra.build-args.azure")

  if [ -z "$ba_slim" ] && [ -z "$ba_tf" ]; then
    record_warn "No devops-infra.build-args.* labels found (image may be from an older build)"
  else
    # Verify SLIM
    local expected_slim="no"
    [ "$FLAVOR" = "slim" ] && expected_slim="yes"
    if [ "$ba_slim" = "$expected_slim" ]; then
      record_pass "build-arg SLIM=${ba_slim} (matches flavor=${FLAVOR})"
    elif [ -n "$ba_slim" ]; then
      record_fail "build-arg SLIM=${ba_slim} but expected ${expected_slim} for flavor=${FLAVOR}"
    fi

    # Verify TF
    local expected_tf="no"
    [ "$TOOL" = "tf" ] && expected_tf="yes"
    if [ "$ba_tf" = "$expected_tf" ]; then
      record_pass "build-arg TF=${ba_tf} (matches tool=${TOOL})"
    elif [ -n "$ba_tf" ]; then
      record_fail "build-arg TF=${ba_tf} but expected ${expected_tf} for tool=${TOOL}"
    fi

    # Verify OT
    local expected_ot="no"
    [ "$TOOL" = "ot" ] && expected_ot="yes"
    if [ "$ba_ot" = "$expected_ot" ]; then
      record_pass "build-arg OT=${ba_ot} (matches tool=${TOOL})"
    elif [ -n "$ba_ot" ]; then
      record_fail "build-arg OT=${ba_ot} but expected ${expected_ot} for tool=${TOOL}"
    fi

    # Verify TG (always yes)
    if [ "$ba_tg" = "yes" ]; then
      record_pass "build-arg TG=${ba_tg} (always yes)"
    elif [ -n "$ba_tg" ]; then
      record_fail "build-arg TG=${ba_tg} but expected yes"
    fi

    # Verify AWS
    local expected_aws="no"
    case "$FLAVOR" in aws|aws-azure|aws-gcp|aws-azure-gcp) expected_aws="yes" ;; esac
    if [ "$ba_aws" = "$expected_aws" ]; then
      record_pass "build-arg AWS=${ba_aws} (matches flavor=${FLAVOR})"
    elif [ -n "$ba_aws" ]; then
      record_fail "build-arg AWS=${ba_aws} but expected ${expected_aws} for flavor=${FLAVOR}"
    fi

    # Verify GCP
    local expected_gcp="no"
    case "$FLAVOR" in gcp|aws-gcp|azure-gcp|aws-azure-gcp) expected_gcp="yes" ;; esac
    if [ "$ba_gcp" = "$expected_gcp" ]; then
      record_pass "build-arg GCP=${ba_gcp} (matches flavor=${FLAVOR})"
    elif [ -n "$ba_gcp" ]; then
      record_fail "build-arg GCP=${ba_gcp} but expected ${expected_gcp} for flavor=${FLAVOR}"
    fi

    # Verify AZURE
    local expected_azure="no"
    case "$FLAVOR" in azure|aws-azure|azure-gcp|aws-azure-gcp) expected_azure="yes" ;; esac
    if [ "$ba_azure" = "$expected_azure" ]; then
      record_pass "build-arg AZURE=${ba_azure} (matches flavor=${FLAVOR})"
    elif [ -n "$ba_azure" ]; then
      record_fail "build-arg AZURE=${ba_azure} but expected ${expected_azure} for flavor=${FLAVOR}"
    fi

    # Verify version labels match expected
    local ba_tf_ver ba_ot_ver ba_tg_ver
    ba_tf_ver=$(_get_label "devops-infra.build-args.tf-version")
    ba_ot_ver=$(_get_label "devops-infra.build-args.ot-version")
    ba_tg_ver=$(_get_label "devops-infra.build-args.tg-version")

    if [ -n "$TF_VER" ] && [ -n "$ba_tf_ver" ] && [ "$ba_tf_ver" != "$TF_VER" ]; then
      record_fail "build-arg TF_VERSION=${ba_tf_ver} but expected ${TF_VER}"
    elif [ -n "$ba_tf_ver" ]; then
      record_pass "build-arg TF_VERSION=${ba_tf_ver}"
    fi
    if [ -n "$OT_VER" ] && [ -n "$ba_ot_ver" ] && [ "$ba_ot_ver" != "$OT_VER" ]; then
      record_fail "build-arg OT_VERSION=${ba_ot_ver} but expected ${OT_VER}"
    elif [ -n "$ba_ot_ver" ]; then
      record_pass "build-arg OT_VERSION=${ba_ot_ver}"
    fi
    if [ -n "$TG_VER" ] && [ -n "$ba_tg_ver" ] && [ "$ba_tg_ver" != "$TG_VER" ]; then
      record_fail "build-arg TG_VERSION=${ba_tg_ver} but expected ${TG_VER}"
    elif [ -n "$ba_tg_ver" ]; then
      record_pass "build-arg TG_VERSION=${ba_tg_ver}"
    fi
  fi
}

# Check a tool that should be PRESENT in the image.
# If an expected version is provided, verifies the actual version matches.
check_tool_present() {
  local tool_name="$1"
  local probe_cmd="$2"
  local version_cmd="$3"
  local expected_version="${4:-}"
  local reason="${5:-required by flavor/tool profile}"

  local output
  output=$(run_in_container "command -v ${tool_name} >/dev/null 2>&1")
  local rc=$CONTAINER_RC

  if [ "$rc" -ne 0 ]; then
    record_fail "${tool_name}: NOT found (${reason})"
    _info "expected: PRESENT in image"
    _info "actual:   ABSENT -- command -v ${tool_name} failed"
    return
  fi

  # Tool is present. Now check version if requested.
  if [ -n "$expected_version" ] && [ "$SKIP_VERSIONS" -eq 0 ]; then
    local ver_output
    ver_output=$(run_in_container "$version_cmd" 2>&1) || true
    if printf '%s' "$ver_output" | grep -qF "$expected_version"; then
      record_pass "${tool_name}: present, version contains ${expected_version}"
    else
      record_fail "${tool_name}: present but version mismatch"
      _info "expected version to contain: ${expected_version}"
      _info "actual output: $(printf '%s' "$ver_output" | head -3)"
    fi
  else
    local ver_output
    ver_output=$(run_in_container "$version_cmd" 2>&1) || true
    local ver_line
    ver_line=$(printf '%s' "$ver_output" | head -1)
    if [ "$SKIP_VERSIONS" -eq 1 ]; then
      record_pass "${tool_name}: present"
      _info "version check skipped (--skip-versions)"
      [ -n "$ver_line" ] && _info "detected: ${ver_line}"
    else
      record_pass "${tool_name}: present"
      [ -n "$ver_line" ] && _info "detected: ${ver_line}"
    fi
  fi
}

# Check a tool that should be ABSENT from the image.
check_tool_absent() {
  local tool_name="$1"
  local reason="${2:-not part of this flavor/tool profile}"

  local output
  output=$(run_in_container "command -v ${tool_name} >/dev/null 2>&1 && echo FOUND || echo NOT_FOUND")

  if printf '%s' "$output" | grep -q "FOUND"; then
    record_fail "${tool_name}: unexpectedly FOUND in image"
    _info "expected: ABSENT"
    _info "reason:   ${reason}"
    _info "this usually means the wrong build args were passed or the wrong template was inherited"
  else
    record_pass "${tool_name}: correctly absent (${reason})"
  fi
}

# ---- main logic ----

do_inspect() {
  _header "Image inspection: ${IMAGE}"
  _info "Expected flavor: ${FLAVOR}"
  _info "Expected tool:   ${TOOL}"
  [ -n "$TF_VER" ] && _info "Expected TF version: ${TF_VER}"
  [ -n "$OT_VER" ] && _info "Expected OT version: ${OT_VER}"
  [ -n "$TG_VER" ] && _info "Expected TG version: ${TG_VER}"

  # Verify image is available
  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    printf '\n%s[FAIL]%s Image "%s" not found locally.\n' \
      "$(_color "31")" "$(_color "")" "$IMAGE"
    _info "Pull it first: docker pull ${IMAGE}"
    exit 2
  fi

  # ---- Labels ----
  if [ "$SKIP_LABELS" -eq 0 ]; then
    check_labels
  else
    _header "Docker image labels"
    record_skip "label checks disabled (--skip-labels)"
  fi

  # ---- Core tools ----
  _header "Core IaaS tools"

  if [ "$TOOL" = "tf" ]; then
    check_tool_present "terraform" "" \
      "terraform version" "$TF_VER" \
      "required by tool=tf"
    check_tool_absent "tofu" \
      "tool=tf should not include OpenTofu"
  else
    check_tool_present "tofu" "" \
      "tofu --version" "$OT_VER" \
      "required by tool=ot"
    check_tool_absent "terraform" \
      "tool=ot should not include Terraform"
  fi

  check_tool_present "terragrunt" "" \
    "terragrunt --version" "$TG_VER" \
    "always required (TG=yes)"

  # ---- Helper binaries (non-slim only) ----
  _header "Helper binaries"

  if [ "$FLAVOR" = "slim" ]; then
    local -a slim_absent=(python3 pip3 bc docker go gpg gh make task tflint hcledit sops)
    for bin in "${slim_absent[@]}"; do
      check_tool_absent "$bin" "slim flavor excludes non-slim packages"
    done
  else
    check_tool_present "tflint" "" "tflint --version" "" \
      "non-slim flavor includes helper binaries"
    check_tool_present "hcledit" "" "hcledit version" "" \
      "non-slim flavor includes helper binaries"
    check_tool_present "sops" "" "sops --version" "" \
      "non-slim flavor includes helper binaries"
    check_tool_present "python3" "" "python3 --version" "" \
      "non-slim flavor includes Python runtime"
    check_tool_present "pip3" "" "pip3 --version" "" \
      "non-slim flavor includes pip"
  fi

  # ---- Cloud CLIs ----
  _header "Cloud CLIs"

  # AWS
  case "$FLAVOR" in
    aws|aws-azure|aws-gcp|aws-azure-gcp)
      check_tool_present "aws" "" \
        "aws --version" "$AWS_VER" \
        "flavor ${FLAVOR} includes AWS CLI"
      ;;
    *)
      check_tool_absent "aws" \
        "flavor ${FLAVOR} does not include AWS CLI"
      ;;
  esac

  # Azure
  case "$FLAVOR" in
    azure|aws-azure|azure-gcp|aws-azure-gcp)
      check_tool_present "az" "" \
        "az version" "$AZ_VER" \
        "flavor ${FLAVOR} includes Azure CLI"
      ;;
    *)
      check_tool_absent "az" \
        "flavor ${FLAVOR} does not include Azure CLI"
      ;;
  esac

  # GCP
  case "$FLAVOR" in
    gcp|aws-gcp|azure-gcp|aws-azure-gcp)
      check_tool_present "gcloud" "" \
        "gcloud --version" "$GCP_VER" \
        "flavor ${FLAVOR} includes Google Cloud SDK"
      ;;
    *)
      check_tool_absent "gcloud" \
        "flavor ${FLAVOR} does not include Google Cloud SDK"
      ;;
  esac

  # ---- Summary ----
  _header "Summary"
  local total=$((_passes + _failures + _skips))
  printf '  Total:   %d\n' "$total"
  printf '  %sPassed:  %d%s\n' "$(_color "32")" "$_passes" "$(_color "")"
  if [ "$_failures" -gt 0 ]; then
    printf '  %sFailed:  %d%s\n' "$(_color "31")" "$_failures" "$(_color "")"
  else
    printf '  Failed:  %d\n' "$_failures"
  fi
  printf '  Skipped: %d\n' "$_skips"

  if [ "$_failures" -gt 0 ]; then
    printf '\n%sRESULT: FAIL%s -- image contents do not match expected flavor/tool profile\n' \
      "$(_color "31;1")" "$(_color "")"
    _info "This typically means:"
    _info "  - Wrong build args were passed to docker buildx"
    _info "  - A sub-workflow inherited the wrong template/matrix"
    _info "  - The flavor-to-build-arg mapping in Taskfile.terragrunt.yml is incorrect"
    exit 1
  fi

  printf '\n%sRESULT: PASS%s -- all checks passed\n' \
    "$(_color "32;1")" "$(_color "")"
}

# ---- argument parsing ----

main() {
  SKIP_VERSIONS=0
  SKIP_LABELS=0
  TF_VER=""
  OT_VER=""
  TG_VER=""
  AWS_VER=""
  AZ_VER=""
  GCP_VER=""
  IMAGE=""
  FLAVOR=""
  TOOL=""

  local -a positional=()

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --skip-versions)
        SKIP_VERSIONS=1
        shift
        ;;
      --skip-labels)
        SKIP_LABELS=1
        shift
        ;;
      --no-color)
        NO_COLOR=1
        export NO_COLOR
        shift
        ;;
      --tf-version)
        TF_VER="$2"; shift 2
        ;;
      --ot-version)
        OT_VER="$2"; shift 2
        ;;
      --tg-version)
        TG_VER="$2"; shift 2
        ;;
      --aws-version)
        AWS_VER="$2"; shift 2
        ;;
      --az-version)
        AZ_VER="$2"; shift 2
        ;;
      --gcp-version)
        GCP_VER="$2"; shift 2
        ;;
      --tf-version=*|--ot-version=*|--tg-version=*|--aws-version=*|--az-version=*|--gcp-version=*)
        # Handle --flag=value syntax
        local key="${1%%=*}"
        local val="${1#*=}"
        case "$key" in
          --tf-version)  TF_VER="$val" ;;
          --ot-version)  OT_VER="$val" ;;
          --tg-version)  TG_VER="$val" ;;
          --aws-version) AWS_VER="$val" ;;
          --az-version)  AZ_VER="$val" ;;
          --gcp-version) GCP_VER="$val" ;;
        esac
        shift
        ;;
      -*)
        printf 'Unknown option: %s\n' "$1" >&2
        usage >&2
        exit 2
        ;;
      *)
        positional+=("$1")
        shift
        ;;
    esac
  done

  if [ "${#positional[@]}" -lt 3 ]; then
    printf 'Error: missing required arguments (need image, flavor, tool)\n\n' >&2
    usage >&2
    exit 2
  fi

  IMAGE="${positional[0]}"
  FLAVOR="${positional[1]}"
  TOOL="${positional[2]}"

  # Validate flavor
  case "$FLAVOR" in
    slim|plain|aws|azure|gcp|aws-azure|aws-gcp|azure-gcp|aws-azure-gcp) ;;
    *)
      printf 'Error: unknown flavor "%s"\n' "$FLAVOR" >&2
      printf 'Valid flavors: slim plain aws azure gcp aws-azure aws-gcp azure-gcp aws-azure-gcp\n' >&2
      exit 2
      ;;
  esac

  # Validate tool
  case "$TOOL" in
    tf|ot) ;;
    *)
      printf 'Error: tool must be "tf" or "ot", got "%s"\n' "$TOOL" >&2
      exit 2
      ;;
  esac

  do_inspect
}

main "$@"
