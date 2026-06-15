#!/usr/bin/env bash
#
# run_acceptance.sh — Image acceptance test orchestrator
#
# Validates Docker image variants: tag↔binary versions, variant correctness,
# entrypoint behavior. Designed for both local development and CI pipelines.
#
# Usage:
#   bash tests/run_acceptance.sh --flavors slim,plain,aws
#   bash tests/run_acceptance.sh --all
#   bash tests/run_acceptance.sh --image <ref> --flavor aws --tool tf --no-build
#   bash tests/run_acceptance.sh --flavors slim --parallel
#
set -euo pipefail

# ──────────────────────────────────────────────────────────────────────
# Globals
# ──────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

ALL_FLAVORS="slim plain aws azure gcp aws-azure aws-gcp azure-gcp aws-azure-gcp"

OPT_FLAVORS=""
OPT_TOOL="both"
OPT_IMAGE=""
OPT_NO_BUILD=0
OPT_PARALLEL=0
OPT_WITH_CST=0
OPT_HELP=0

# Test counters — persisted via temp files so subshells work with --parallel
TMPDIR_ACC=""
CTR_TOTAL=0
CTR_PASS=0
CTR_FAIL=0

# Per-category failure lists (space-separated image names)
FAIL_VERSION_DRIFT=""
FAIL_VARIANT_MISMATCH=""
FAIL_ENTRY_BEHAVIOR=""
FAIL_BUILD=""

# ──────────────────────────────────────────────────────────────────────
# Logging
# ──────────────────────────────────────────────────────────────────────
red()   { printf '\033[0;31m%s\033[0m\n' "$*"; }
green() { printf '\033[0;32m%s\033[0m\n' "$*"; }
yel()   { printf '\033[0;33m%s\033[0m\n' "$*"; }

# ──────────────────────────────────────────────────────────────────────
# Usage
# ──────────────────────────────────────────────────────────────────────
usage() {
  cat <<'USAGE'
Usage: run_acceptance.sh [OPTIONS]

Options:
  --flavors LIST   Comma-separated flavors to test
                   (slim,plain,aws,azure,gcp,aws-azure,aws-gcp,azure-gcp,aws-azure-gcp)
  --all            Test all 9 flavors
  --tool TOOL      tf, ot, or both (default: both)
  --image REF      Test an already-built/pulled image (use with --flavor)
  --flavor NAME    Single flavor for --image mode
  --no-build       Skip docker build (image must already exist locally)
  --parallel       Run flavor×tool combinations in parallel
  --with-cst       Also run container-structure-test YAMLs (binary must be on PATH)
  -h, --help       Show this help

Examples:
  bash tests/run_acceptance.sh --flavors slim,plain,aws
  bash tests/run_acceptance.sh --all --parallel
  bash tests/run_acceptance.sh --image devopsinfra/docker-terragrunt:aws-tf-1.15.6-tg-1.0.8 \
       --flavor aws --tool tf --no-build
USAGE
}

# ──────────────────────────────────────────────────────────────────────
# Argument parsing
# ──────────────────────────────────────────────────────────────────────
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --flavors)   OPT_FLAVORS="$2";   shift 2 ;;
      --flavor)    OPT_FLAVORS="$2";   shift 2 ;;
      --all)       OPT_FLAVORS="$ALL_FLAVORS"; shift ;;
      --tool)      OPT_TOOL="$2";      shift 2 ;;
      --image)     OPT_IMAGE="$2";     shift 2 ;;
      --no-build)  OPT_NO_BUILD=1;     shift ;;
      --parallel)  OPT_PARALLEL=1;     shift ;;
      --with-cst)  OPT_WITH_CST=1;     shift ;;
      -h|--help)   OPT_HELP=1;         shift ;;
      *)           echo "Unknown option: $1"; usage; exit 1 ;;
    esac
  done

  if [ "$OPT_HELP" -eq 1 ]; then
    usage
    exit 0
  fi

  if [ -z "$OPT_FLAVORS" ]; then
    echo "Error: specify --flavors or --all"
    usage
    exit 1
  fi

  case "$OPT_TOOL" in
    tf|ot|both) ;;
    *) echo "Error: --tool must be tf, ot, or both"; exit 1 ;;
  esac
}

# ──────────────────────────────────────────────────────────────────────
# Version extraction from Dockerfile (same pattern as CI workflows)
# ──────────────────────────────────────────────────────────────────────
EXPECTED_TF_VERSION=""
EXPECTED_OT_VERSION=""
EXPECTED_TG_VERSION=""
EXPECTED_AWS_VERSION=""
EXPECTED_GCP_VERSION=""
EXPECTED_AZ_VERSION=""
EXPECTED_TFLINT_VERSION=""
EXPECTED_HCLEDIT_VERSION=""
EXPECTED_SOPS_VERSION=""

extract_versions() {
  local dockerfile="$PROJECT_DIR/Dockerfile"
  local aws_pkg="$PROJECT_DIR/alpine-packages-aws.txt"

  EXPECTED_TF_VERSION="$(sed -nE 's/^ARG TF_VERSION=([0-9.]+)$/\1/p' "$dockerfile" | head -1)"
  EXPECTED_OT_VERSION="$(sed -nE 's/^ARG OT_VERSION=([0-9.]+)$/\1/p' "$dockerfile" | head -1)"
  EXPECTED_TG_VERSION="$(sed -nE 's/^ARG TG_VERSION=([0-9.]+)$/\1/p' "$dockerfile" | head -1)"
  EXPECTED_GCP_VERSION="$(sed -nE 's/^ARG GCP_VERSION=([0-9.]+)$/\1/p' "$dockerfile" | head -1)"
  EXPECTED_AZ_VERSION="$(sed -nE 's/^ARG AZ_VERSION=([0-9.]+)$/\1/p' "$dockerfile" | head -1)"
  EXPECTED_TFLINT_VERSION="$(sed -nE 's/^ARG TFLINT_VERSION=([0-9.]+)$/\1/p' "$dockerfile" | head -1)"
  EXPECTED_HCLEDIT_VERSION="$(sed -nE 's/^ARG HCLEDIT_VERSION=([0-9.]+)$/\1/p' "$dockerfile" | head -1)"
  EXPECTED_SOPS_VERSION="$(sed -nE 's/^ARG SOPS_VERSION=([0-9.]+)$/\1/p' "$dockerfile" | head -1)"
  EXPECTED_AWS_VERSION="$(sed -nE 's/^aws-cli~=([0-9]+\.[0-9]+)$/\1/p' "$aws_pkg" | head -1)"

  echo "Expected versions from Dockerfile:"
  echo "  TF=$EXPECTED_TF_VERSION  OT=$EXPECTED_OT_VERSION  TG=$EXPECTED_TG_VERSION"
  echo "  AWS=$EXPECTED_AWS_VERSION  GCP=$EXPECTED_GCP_VERSION  AZ=$EXPECTED_AZ_VERSION"
  echo "  TFLint=$EXPECTED_TFLINT_VERSION  hcledit=$EXPECTED_HCLEDIT_VERSION  sops=$EXPECTED_SOPS_VERSION"
  echo ""
}

# ──────────────────────────────────────────────────────────────────────
# Build-arg mapping (mirrors Taskfile.terragrunt.yml _variant logic)
# ──────────────────────────────────────────────────────────────────────
build_args_for_flavor() {
  local flavor="$1"
  local args=""
  case "$flavor" in
    slim)          args="--build-arg SLIM=yes" ;;
    plain)         args="" ;;
    aws)           args="--build-arg AWS=yes" ;;
    azure)         args="--build-arg AZURE=yes" ;;
    gcp)           args="--build-arg GCP=yes" ;;
    aws-azure)     args="--build-arg AWS=yes --build-arg AZURE=yes" ;;
    aws-gcp)       args="--build-arg AWS=yes --build-arg GCP=yes" ;;
    azure-gcp)     args="--build-arg AZURE=yes --build-arg GCP=yes" ;;
    aws-azure-gcp) args="--build-arg AWS=yes --build-arg AZURE=yes --build-arg GCP=yes" ;;
    *) echo "Unknown flavor: $flavor"; return 1 ;;
  esac
  echo "$args"
}

# ──────────────────────────────────────────────────────────────────────
# Failure recorder — writes to temp files for parallel-safe aggregation
# ──────────────────────────────────────────────────────────────────────
record_failure() {
  local category="$1"  # VERSION_DRIFT | VARIANT_MISMATCH | ENTRY_BEHAVIOR | BUILD
  local image="$2"
  local detail="$3"
  printf '%s\n' "$category|$image|$detail" >> "$TMPDIR_ACC/failures.log"
}

record_pass() {
  local image="$1"
  printf '%s\n' "$image" >> "$TMPDIR_ACC/passes.log"
}

# ──────────────────────────────────────────────────────────────────────
# Build image locally (single-arch via --load for speed)
# ──────────────────────────────────────────────────────────────────────
build_image() {
  local flavor="$1"
  local tool="$2"
  local image_name="$3"

  local flavor_args
  flavor_args="$(build_args_for_flavor "$flavor")"

  local tf_install="no"
  local ot_install="no"
  if [ "$tool" = "tf" ]; then
    tf_install="yes"
  else
    ot_install="yes"
  fi

  yel "  Building ${image_name} ..."

  # shellcheck disable=SC2086
  docker buildx build --load \
    --platform "linux/$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')" \
    --file "$PROJECT_DIR/Dockerfile" \
    $flavor_args \
    --build-arg TF="$tf_install" \
    --build-arg OT="$ot_install" \
    --build-arg TG=yes \
    --build-arg TF_VERSION="$EXPECTED_TF_VERSION" \
    --build-arg OT_VERSION="$EXPECTED_OT_VERSION" \
    --build-arg TG_VERSION="$EXPECTED_TG_VERSION" \
    --tag "$image_name" \
    "$PROJECT_DIR" >/dev/null 2>&1
}

# ──────────────────────────────────────────────────────────────────────
# Run entrypoint and capture output + exit code
# ──────────────────────────────────────────────────────────────────────
run_entrypoint() {
  local image_name="$1"
  local output_file="$2"

  set +e
  docker run --rm --entrypoint "" "$image_name" /usr/bin/entrypoint.sh > "$output_file" 2>&1
  local rc=$?
  set -e
  echo "$rc"
}

# ──────────────────────────────────────────────────────────────────────
# Check binary presence in image (returns 0=present, 1=absent)
# ──────────────────────────────────────────────────────────────────────
check_binary_in_image() {
  local image_name="$1"
  local binary="$2"
  set +e
  docker run --rm --entrypoint "" "$image_name" command -v "$binary" >/dev/null 2>&1
  local rc=$?
  set -e
  return $rc
}

# ──────────────────────────────────────────────────────────────────────
# Get binary version from image
# ──────────────────────────────────────────────────────────────────────
get_binary_version() {
  local image_name="$1"
  local binary="$2"
  set +e
  local ver
  ver="$(docker run --rm --entrypoint "" "$image_name" "$binary" --version 2>/dev/null | head -1)"
  local rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    echo ""
    return 1
  fi
  echo "$ver"
}

# ──────────────────────────────────────────────────────────────────────
# Core test runner for one flavor × tool variant
# ──────────────────────────────────────────────────────────────────────
run_single_test() {
  local flavor="$1"
  local tool="$2"
  local image_name="$3"

  local label="${flavor}-${tool}"
  local test_pass=1
  local check_count=0
  local pass_count=0

  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "Testing: ${label}  |  Image: ${image_name}"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  # ── Step 0: Ensure image exists ──
  if ! docker image inspect "$image_name" >/dev/null 2>&1; then
    if [ "$OPT_NO_BUILD" -eq 1 ]; then
      red "  [FAIL] Image ${image_name} not found locally (and --no-build is set)"
      record_failure "BUILD" "$label" "Image not found: $image_name"
      CTR_TOTAL=$((CTR_TOTAL + 1))
      CTR_FAIL=$((CTR_FAIL + 1))
      return
    fi
  fi

  # ── Step 1: Build if needed ──
  if [ "$OPT_NO_BUILD" -eq 0 ]; then
    if ! build_image "$flavor" "$tool" "$image_name"; then
      red "  [FAIL] Docker build failed for ${label}"
      record_failure "BUILD" "$label" "docker build failed"
      CTR_TOTAL=$((CTR_TOTAL + 1))
      CTR_FAIL=$((CTR_FAIL + 1))
      return
    fi
    green "  Build OK"
  fi

  # ── Step 2: Run entrypoint ──
  local ep_output_file="$TMPDIR_ACC/entrypoint-${label}.txt"
  local ep_rc
  ep_rc="$(run_entrypoint "$image_name" "$ep_output_file")"

  local ep_output=""
  if [ -f "$ep_output_file" ]; then
    ep_output="$(cat "$ep_output_file")"
  fi

  # ── Check: Entrypoint exit code ──
  check_count=$((check_count + 1))
  if [ "$ep_rc" -eq 0 ]; then
    green "  [PASS] Entrypoint exit code: ${ep_rc}"
    pass_count=$((pass_count + 1))
  else
    red "  [FAIL] Entrypoint exit code: ${ep_rc} (expected 0)"
    record_failure "ENTRY_BEHAVIOR" "$label" "entrypoint exit code ${ep_rc}"
    test_pass=0
  fi

  # ── Check: IMAGE-OK marker present ──
  check_count=$((check_count + 1))
  if echo "$ep_output" | grep -qF '[IMAGE-OK]'; then
    green "  [PASS] [IMAGE-OK] present"
    pass_count=$((pass_count + 1))
  else
    red "  [FAIL] [IMAGE-OK] not found in entrypoint output"
    record_failure "ENTRY_BEHAVIOR" "$label" "[IMAGE-OK] not found"
    test_pass=0
  fi

  # ── Check: No IMAGE-FAIL marker ──
  check_count=$((check_count + 1))
  if ! echo "$ep_output" | grep -qF '[IMAGE-FAIL]'; then
    green "  [PASS] No [IMAGE-FAIL]"
    pass_count=$((pass_count + 1))
  else
    red "  [FAIL] [IMAGE-FAIL] found in entrypoint output"
    record_failure "ENTRY_BEHAVIOR" "$label" "[IMAGE-FAIL] found"
    test_pass=0
  fi

  # ── Check: No VARIANT-MISMATCH ──
  check_count=$((check_count + 1))
  if ! echo "$ep_output" | grep -qF '[VARIANT-MISMATCH]'; then
    green "  [PASS] No [VARIANT-MISMATCH]"
    pass_count=$((pass_count + 1))
  else
    red "  [FAIL] [VARIANT-MISMATCH] found"
    record_failure "VARIANT_MISMATCH" "$label" "tf/ot coexist or variant error"
    test_pass=0
  fi

  # ── Check: No MISSING-BINARY ──
  check_count=$((check_count + 1))
  if ! echo "$ep_output" | grep -qF '[MISSING-BINARY]'; then
    green "  [PASS] No [MISSING-BINARY]"
    pass_count=$((pass_count + 1))
  else
    red "  [FAIL] [MISSING-BINARY] found"
    record_failure "VARIANT_MISMATCH" "$label" "critical binary missing"
    test_pass=0
  fi

  # ── Check: IaC engine version matches expected ──
  if [ "$tool" = "tf" ]; then
    check_count=$((check_count + 1))
    local reported_tf
    reported_tf="$(echo "$ep_output" | grep '^\[VERSION-REPORT\] terraform=' | sed 's/^\[VERSION-REPORT\] terraform=//')"
    if [ -n "$reported_tf" ] && [ "$reported_tf" = "$EXPECTED_TF_VERSION" ]; then
      green "  [PASS] Terraform version: ${reported_tf} = expected ${EXPECTED_TF_VERSION}"
      pass_count=$((pass_count + 1))
    elif [ -n "$reported_tf" ]; then
      red "  [FAIL] [VERSION-DRIFT] Terraform: tag expects ${EXPECTED_TF_VERSION}, binary reports ${reported_tf}"
      record_failure "VERSION_DRIFT" "$label" "terraform expected=${EXPECTED_TF_VERSION} actual=${reported_tf}"
      test_pass=0
    else
      red "  [FAIL] Terraform [VERSION-REPORT] not found (expected for tf variant)"
      record_failure "VARIANT_MISMATCH" "$label" "terraform not reported in tf variant"
      test_pass=0
    fi
  else
    check_count=$((check_count + 1))
    local reported_ot
    reported_ot="$(echo "$ep_output" | grep '^\[VERSION-REPORT\] tofu=' | sed 's/^\[VERSION-REPORT\] tofu=//')"
    if [ -n "$reported_ot" ] && [ "$reported_ot" = "$EXPECTED_OT_VERSION" ]; then
      green "  [PASS] OpenTofu version: ${reported_ot} = expected ${EXPECTED_OT_VERSION}"
      pass_count=$((pass_count + 1))
    elif [ -n "$reported_ot" ]; then
      red "  [FAIL] [VERSION-DRIFT] OpenTofu: tag expects ${EXPECTED_OT_VERSION}, binary reports ${reported_ot}"
      record_failure "VERSION_DRIFT" "$label" "tofu expected=${EXPECTED_OT_VERSION} actual=${reported_ot}"
      test_pass=0
    else
      red "  [FAIL] OpenTofu [VERSION-REPORT] not found (expected for ot variant)"
      record_failure "VARIANT_MISMATCH" "$label" "tofu not reported in ot variant"
      test_pass=0
    fi
  fi

  # ── Check: Terragrunt version matches expected ──
  check_count=$((check_count + 1))
  local reported_tg
  reported_tg="$(echo "$ep_output" | grep '^\[VERSION-REPORT\] terragrunt=' | sed 's/^\[VERSION-REPORT\] terragrunt=//')"
  if [ -n "$reported_tg" ] && [ "$reported_tg" = "$EXPECTED_TG_VERSION" ]; then
    green "  [PASS] Terragrunt version: ${reported_tg} = expected ${EXPECTED_TG_VERSION}"
    pass_count=$((pass_count + 1))
  elif [ -n "$reported_tg" ]; then
    red "  [FAIL] [VERSION-DRIFT] Terragrunt: tag expects ${EXPECTED_TG_VERSION}, binary reports ${reported_tg}"
    record_failure "VERSION_DRIFT" "$label" "terragrunt expected=${EXPECTED_TG_VERSION} actual=${reported_tg}"
    test_pass=0
  else
    red "  [FAIL] Terragrunt [VERSION-REPORT] not found"
    record_failure "VARIANT_MISMATCH" "$label" "terragrunt not reported"
    test_pass=0
  fi

  # ── Check: Cloud CLI presence/absence per flavor ──
  local want_aws=0 want_azure=0 want_gcp=0
  case "$flavor" in
    *aws*)       want_aws=1 ;;
  esac
  case "$flavor" in
    *azure*)     want_azure=1 ;;
  esac
  case "$flavor" in
    *gcp*)       want_gcp=1 ;;
  esac

  # AWS
  check_count=$((check_count + 1))
  if [ "$want_aws" -eq 1 ]; then
    if echo "$ep_output" | grep -qF '[VERSION-REPORT] aws='; then
      local reported_aws
      reported_aws="$(echo "$ep_output" | grep '^\[VERSION-REPORT\] aws=' | sed 's/^\[VERSION-REPORT\] aws=//')"
      if echo "$reported_aws" | grep -qF "$EXPECTED_AWS_VERSION"; then
        green "  [PASS] AWS CLI present: ${reported_aws} (matches expected ${EXPECTED_AWS_VERSION})"
        pass_count=$((pass_count + 1))
      else
        red "  [FAIL] [VERSION-DRIFT] AWS CLI: ${reported_aws} does not contain expected ${EXPECTED_AWS_VERSION}"
        record_failure "VERSION_DRIFT" "$label" "aws expected~=${EXPECTED_AWS_VERSION} actual=${reported_aws}"
        test_pass=0
      fi
    else
      red "  [FAIL] AWS CLI not found but expected for flavor '${flavor}'"
      record_failure "VARIANT_MISMATCH" "$label" "aws missing for flavor ${flavor}"
      test_pass=0
    fi
  else
    if ! echo "$ep_output" | grep -qF '[VERSION-REPORT] aws='; then
      green "  [PASS] AWS CLI correctly absent"
      pass_count=$((pass_count + 1))
    else
      red "  [FAIL] AWS CLI present but not expected for flavor '${flavor}'"
      record_failure "VARIANT_MISMATCH" "$label" "aws unexpectedly present for flavor ${flavor}"
      test_pass=0
    fi
  fi

  # Azure
  check_count=$((check_count + 1))
  if [ "$want_azure" -eq 1 ]; then
    if echo "$ep_output" | grep -qF '[VERSION-REPORT] azure='; then
      local reported_az
      reported_az="$(echo "$ep_output" | grep '^\[VERSION-REPORT\] azure=' | sed 's/^\[VERSION-REPORT\] azure=//')"
      if [ "$reported_az" = "$EXPECTED_AZ_VERSION" ]; then
        green "  [PASS] Azure CLI present: ${reported_az} = expected ${EXPECTED_AZ_VERSION}"
        pass_count=$((pass_count + 1))
      else
        red "  [FAIL] [VERSION-DRIFT] Azure CLI: ${reported_az} != expected ${EXPECTED_AZ_VERSION}"
        record_failure "VERSION_DRIFT" "$label" "azure expected=${EXPECTED_AZ_VERSION} actual=${reported_az}"
        test_pass=0
      fi
    else
      red "  [FAIL] Azure CLI not found but expected for flavor '${flavor}'"
      record_failure "VARIANT_MISMATCH" "$label" "azure missing for flavor ${flavor}"
      test_pass=0
    fi
  else
    if ! echo "$ep_output" | grep -qF '[VERSION-REPORT] azure='; then
      green "  [PASS] Azure CLI correctly absent"
      pass_count=$((pass_count + 1))
    else
      red "  [FAIL] Azure CLI present but not expected for flavor '${flavor}'"
      record_failure "VARIANT_MISMATCH" "$label" "azure unexpectedly present for flavor ${flavor}"
      test_pass=0
    fi
  fi

  # GCP
  check_count=$((check_count + 1))
  if [ "$want_gcp" -eq 1 ]; then
    if echo "$ep_output" | grep -qF '[VERSION-REPORT] gcp='; then
      local reported_gcp
      reported_gcp="$(echo "$ep_output" | grep '^\[VERSION-REPORT\] gcp=' | sed 's/^\[VERSION-REPORT\] gcp=//')"
      if [ "$reported_gcp" = "$EXPECTED_GCP_VERSION" ]; then
        green "  [PASS] GCP SDK present: ${reported_gcp} = expected ${EXPECTED_GCP_VERSION}"
        pass_count=$((pass_count + 1))
      else
        red "  [FAIL] [VERSION-DRIFT] GCP SDK: ${reported_gcp} != expected ${EXPECTED_GCP_VERSION}"
        record_failure "VERSION_DRIFT" "$label" "gcp expected=${EXPECTED_GCP_VERSION} actual=${reported_gcp}"
        test_pass=0
      fi
    else
      red "  [FAIL] GCP SDK not found but expected for flavor '${flavor}'"
      record_failure "VARIANT_MISMATCH" "$label" "gcp missing for flavor ${flavor}"
      test_pass=0
    fi
  else
    if ! echo "$ep_output" | grep -qF '[VERSION-REPORT] gcp='; then
      green "  [PASS] GCP SDK correctly absent"
      pass_count=$((pass_count + 1))
    else
      red "  [FAIL] GCP SDK present but not expected for flavor '${flavor}'"
      record_failure "VARIANT_MISMATCH" "$label" "gcp unexpectedly present for flavor ${flavor}"
      test_pass=0
    fi
  fi

  # ── Check: Slim-specific — non-slim tools must be absent ──
  if [ "$flavor" = "slim" ]; then
    check_count=$((check_count + 1))
    local nonslim_found=""
    for bin in python3 go docker make tflint sops hcledit pip3; do
      if check_binary_in_image "$image_name" "$bin"; then
        nonslim_found="${nonslim_found} ${bin}"
      fi
    done
    if [ -z "$nonslim_found" ]; then
      green "  [PASS] Slim image: no non-slim tools found"
      pass_count=$((pass_count + 1))
    else
      red "  [FAIL] Slim image: non-slim tools found:${nonslim_found}"
      record_failure "VARIANT_MISMATCH" "$label" "slim has non-slim tools:${nonslim_found}"
      test_pass=0
    fi
  fi

  # ── Optional: container-structure-test YAMLs ──
  if [ "$OPT_WITH_CST" -eq 1 ] && command -v container-structure-test >/dev/null 2>&1; then
    local cst_config="$PROJECT_DIR/tests/${flavor}.yml"
    if [ -f "$cst_config" ]; then
      check_count=$((check_count + 1))
      yel "  Running container-structure-test: ${flavor}.yml ..."
      if container-structure-test test --image "$image_name" --config "$cst_config" >/dev/null 2>&1; then
        green "  [PASS] container-structure-test: ${flavor}.yml"
        pass_count=$((pass_count + 1))
      else
        red "  [FAIL] container-structure-test: ${flavor}.yml"
        record_failure "ENTRY_BEHAVIOR" "$label" "CST ${flavor}.yml failed"
        test_pass=0
      fi
    fi

    local tool_config="$PROJECT_DIR/tests/${tool}.yml"
    if [ -f "$tool_config" ]; then
      check_count=$((check_count + 1))
      yel "  Running container-structure-test: ${tool}.yml ..."
      if container-structure-test test --image "$image_name" --config "$tool_config" >/dev/null 2>&1; then
        green "  [PASS] container-structure-test: ${tool}.yml"
        pass_count=$((pass_count + 1))
      else
        red "  [FAIL] container-structure-test: ${tool}.yml"
        record_failure "ENTRY_BEHAVIOR" "$label" "CST ${tool}.yml failed"
        test_pass=0
      fi
    fi

    # Entrypoint behavior test
    local ep_cst="$PROJECT_DIR/tests/entrypoint-behavior.yml"
    if [ -f "$ep_cst" ]; then
      check_count=$((check_count + 1))
      yel "  Running container-structure-test: entrypoint-behavior.yml ..."
      if container-structure-test test --image "$image_name" --config "$ep_cst" >/dev/null 2>&1; then
        green "  [PASS] container-structure-test: entrypoint-behavior.yml"
        pass_count=$((pass_count + 1))
      else
        red "  [FAIL] container-structure-test: entrypoint-behavior.yml"
        record_failure "ENTRY_BEHAVIOR" "$label" "CST entrypoint-behavior.yml failed"
        test_pass=0
      fi
    fi
  fi

  # ── Result ──
  CTR_TOTAL=$((CTR_TOTAL + 1))
  if [ "$test_pass" -eq 1 ]; then
    CTR_PASS=$((CTR_PASS + 1))
    record_pass "$label"
    green ""
    green "  [PASS] ${label}: all ${check_count} checks passed"
  else
    CTR_FAIL=$((CTR_FAIL + 1))
    red ""
    red "  [FAIL] ${label}: ${pass_count}/${check_count} checks passed"
  fi
  echo ""
}

# ──────────────────────────────────────────────────────────────────────
# Summary
# ──────────────────────────────────────────────────────────────────────
print_summary() {
  echo ""
  echo "══════════════════════════════════════════════════════"
  echo "  Acceptance Test Summary"
  echo "══════════════════════════════════════════════════════"
  echo "  Total variants tested: ${CTR_TOTAL}"
  green "  Passed: ${CTR_PASS}"
  if [ "$CTR_FAIL" -gt 0 ]; then
    red "  Failed: ${CTR_FAIL}"
  else
    echo "  Failed: 0"
  fi

  # Read aggregated failures from temp file
  if [ -f "$TMPDIR_ACC/failures.log" ] && [ -s "$TMPDIR_ACC/failures.log" ]; then
    echo ""
    echo "  Failure breakdown:"

    local vd_list="" vm_list="" eb_list="" bf_list=""
    while IFS='|' read -r cat img detail; do
      case "$cat" in
        VERSION_DRIFT)    vd_list="${vd_list:+$vd_list, }${img} (${detail})" ;;
        VARIANT_MISMATCH) vm_list="${vm_list:+$vm_list, }${img} (${detail})" ;;
        ENTRY_BEHAVIOR)   eb_list="${eb_list:+$eb_list, }${img} (${detail})" ;;
        BUILD)            bf_list="${bf_list:+$bf_list, }${img} (${detail})" ;;
      esac
    done < "$TMPDIR_ACC/failures.log"

    if [ -n "$vd_list" ]; then
      red "    Version drift:      $vd_list"
    else
      echo "    Version drift:      (none)"
    fi
    if [ -n "$vm_list" ]; then
      red "    Variant mismatch:   $vm_list"
    else
      echo "    Variant mismatch:   (none)"
    fi
    if [ -n "$eb_list" ]; then
      red "    Entry behavior:     $eb_list"
    else
      echo "    Entry behavior:     (none)"
    fi
    if [ -n "$bf_list" ]; then
      red "    Build failure:      $bf_list"
    fi
  fi
  echo "══════════════════════════════════════════════════════"
}

# ──────────────────────────────────────────────────────────────────────
# Cleanup
# ──────────────────────────────────────────────────────────────────────
cleanup() {
  if [ -n "$TMPDIR_ACC" ] && [ -d "$TMPDIR_ACC" ]; then
    rm -rf "$TMPDIR_ACC"
  fi
}

# ──────────────────────────────────────────────────────────────────────
# Main
# ──────────────────────────────────────────────────────────────────────
main() {
  parse_args "$@"

  TMPDIR_ACC="$(mktemp -d)"
  trap cleanup EXIT

  extract_versions

  local flavors
  flavors="$(echo "$OPT_FLAVORS" | tr ',' ' ')"

  echo "╔══════════════════════════════════════════════════════╗"
  echo "║  Docker-Terragrunt Acceptance Tests                 ║"
  echo "║  Flavors: ${OPT_FLAVORS}"
  echo "║  Tool:    ${OPT_TOOL}"
  echo "║  Build:   $([ "$OPT_NO_BUILD" -eq 1 ] && echo 'skip (--no-build)' || echo 'yes')"
  echo "║  CST:     $([ "$OPT_WITH_CST" -eq 1 ] && echo 'yes' || echo 'no')"
  echo "╚══════════════════════════════════════════════════════╝"
  echo ""

  for flavor in $flavors; do
    local tools=""
    case "$OPT_TOOL" in
      both) tools="tf ot" ;;
      *)    tools="$OPT_TOOL" ;;
    esac

    for tool in $tools; do
      local image_name=""
      if [ -n "$OPT_IMAGE" ]; then
        image_name="$OPT_IMAGE"
      elif [ "$OPT_NO_BUILD" -eq 1 ]; then
        # Construct the canonical tag for this variant
        local prefix=""
        if [ "$tool" = "tf" ]; then
          prefix="${flavor}-tf-${EXPECTED_TF_VERSION}-tg-${EXPECTED_TG_VERSION}"
        else
          prefix="${flavor}-ot-${EXPECTED_OT_VERSION}-tg-${EXPECTED_TG_VERSION}"
        fi
        image_name="devopsinfra/docker-terragrunt:${prefix}"
      else
        image_name="docker-terragrunt-acceptance:${flavor}-${tool}-local"
      fi

      run_single_test "$flavor" "$tool" "$image_name"
    done
  done

  print_summary

  if [ "$CTR_FAIL" -gt 0 ]; then
    exit 1
  fi
  exit 0
}

main "$@"
