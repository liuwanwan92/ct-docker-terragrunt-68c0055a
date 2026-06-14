#!/usr/bin/env bash
# Probe a docker-terragrunt image from the inside and emit machine-readable
# rows describing whether each expected component is present at the expected
# version. The host (verify-variant.sh) injects the contract + versions, then
# aggregates these rows, renders the diagnostic table and decides the exit
# code. This script only reports; it never sets the build's pass/fail by itself.
#
# Row format (one per line, pipe-delimited, prefixed with the ROW sentinel):
#   ROW|layer|component|status|found|verdict|note
#     status  : present | missing
#     verdict : PASS  (expected & found at right version)
#               SKIP  (legitimately absent for this flavor/tool — note says why)
#               FAIL  (expected but missing/wrong version, OR present but should
#                      not be — contamination)
set -uo pipefail

# Expected contract (yes/no), injected by the host.
WANT_TF="${WANT_TF:-no}"
WANT_OT="${WANT_OT:-no}"
IS_SLIM="${IS_SLIM:-no}"
WANT_AWS="${WANT_AWS:-no}"
WANT_AZURE="${WANT_AZURE:-no}"
WANT_GCP="${WANT_GCP:-no}"

# Expected versions, injected by the host.
TF_VERSION="${TF_VERSION:-}"
OT_VERSION="${OT_VERSION:-}"
TG_VERSION="${TG_VERSION:-}"
TFLINT_VERSION="${TFLINT_VERSION:-}"
HCLEDIT_VERSION="${HCLEDIT_VERSION:-}"
SOPS_VERSION="${SOPS_VERSION:-}"
AWS_VERSION="${AWS_VERSION:-}"
GCP_VERSION="${GCP_VERSION:-}"
AZ_VERSION="${AZ_VERSION:-}"

# non-slim components are expected on every flavor except slim.
if [[ "$IS_SLIM" == "yes" ]]; then
  EXPECT_NONSLIM="no"
else
  EXPECT_NONSLIM="yes"
fi

emit() {
  # layer component status found verdict note
  printf 'ROW|%s|%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" "$6"
}

has() {
  command -v "$1" >/dev/null 2>&1
}

# assess LAYER COMPONENT EXPECTED_PRESENT PRESENT FOUND VERSION_OK SKIP_NOTE
# Turns an observation into a verdict and emits the row.
assess() {
  local layer="$1"
  local component="$2"
  local expected="$3"
  local present="$4"
  local found="$5"
  local vok="$6"
  local skip_note="$7"
  local status
  local verdict
  local note

  if [[ "$present" == "yes" ]]; then
    status="present"
  else
    status="missing"
  fi

  if [[ "$expected" == "yes" ]]; then
    if [[ "$present" != "yes" ]]; then
      verdict="FAIL"
      note="expected present but missing"
    elif [[ "$vok" != "yes" ]]; then
      verdict="FAIL"
      note="version mismatch"
    else
      verdict="PASS"
      note="ok"
    fi
  else
    if [[ "$present" == "yes" ]]; then
      verdict="FAIL"
      note="contamination: should be absent"
    else
      verdict="SKIP"
      note="$skip_note"
    fi
  fi

  [[ -z "$found" ]] && found="-"
  emit "$layer" "$component" "$status" "$found" "$verdict" "$note"
}

# --- terragrunt: always expected -------------------------------------------
present="no"
found=""
vok="no"
if has terragrunt; then
  present="yes"
  found="$(terragrunt --version 2>/dev/null | sed -nE 's/^terragrunt version v?([0-9][0-9.]*).*/\1/p' | head -1)"
  [[ -n "$TG_VERSION" && "$found" == "$TG_VERSION" ]] && vok="yes"
fi
assess "tg" "terragrunt" "yes" "$present" "$found" "$vok" "-"

# --- terraform: expected only for the tf tool ------------------------------
present="no"
found=""
vok="no"
if has terraform; then
  present="yes"
  found="$(terraform --version 2>/dev/null | head -1 | sed -nE 's/^Terraform v([0-9][0-9.]*).*/\1/p')"
  [[ -n "$TF_VERSION" && "$found" == "$TF_VERSION" ]] && vok="yes"
fi
assess "tf" "terraform" "$WANT_TF" "$present" "$found" "$vok" "ot-only build"

# --- tofu: expected only for the ot tool -----------------------------------
present="no"
found=""
vok="no"
if has tofu; then
  present="yes"
  found="$(tofu --version 2>/dev/null | head -1 | sed -nE 's/^OpenTofu v([0-9][0-9.]*).*/\1/p')"
  [[ -n "$OT_VERSION" && "$found" == "$OT_VERSION" ]] && vok="yes"
fi
assess "ot" "tofu" "$WANT_OT" "$present" "$found" "$vok" "tf-only build"

# --- tflint / hcledit / sops: expected on every non-slim flavor ------------
present="no"
found=""
vok="no"
if has tflint; then
  present="yes"
  found="$(tflint --version 2>/dev/null | sed -nE 's/^TFLint version ([0-9][0-9.]*).*/\1/p' | head -1)"
  [[ -n "$TFLINT_VERSION" && "$found" == "$TFLINT_VERSION" ]] && vok="yes"
fi
assess "nonslim" "tflint" "$EXPECT_NONSLIM" "$present" "$found" "$vok" "slim variant"

present="no"
found=""
vok="no"
if has hcledit; then
  present="yes"
  found="$(hcledit version 2>/dev/null | sed -nE 's/^v?([0-9][0-9.]*).*/\1/p' | head -1)"
  [[ -n "$HCLEDIT_VERSION" && "$found" == "$HCLEDIT_VERSION" ]] && vok="yes"
fi
assess "nonslim" "hcledit" "$EXPECT_NONSLIM" "$present" "$found" "$vok" "slim variant"

present="no"
found=""
vok="no"
if has sops; then
  present="yes"
  found="$(sops --version 2>/dev/null | sed -nE 's/^sops ([0-9][0-9.]*).*/\1/p' | head -1)"
  [[ -n "$SOPS_VERSION" && "$found" == "$SOPS_VERSION" ]] && vok="yes"
fi
assess "nonslim" "sops" "$EXPECT_NONSLIM" "$present" "$found" "$vok" "slim variant"

# --- non-slim toolchain (presence-only sentinel set) -----------------------
present="no"
found="-"
vok="yes"
missing=""
for bin in go gh make docker gpg openssl python3; do
  has "$bin" || missing="${missing} ${bin}"
done
if [[ -z "$missing" ]]; then
  present="yes"
  found="all"
else
  present="no"
  found="missing:${missing# }"
fi
assess "nonslim" "toolchain" "$EXPECT_NONSLIM" "$present" "$found" "$vok" "slim variant"

# --- pip common modules (presence-only) ------------------------------------
present="no"
found="-"
vok="yes"
if has pip3 && pip3 list 2>/dev/null | grep -Eiq '^PyGithub[[:space:]]'; then
  present="yes"
  found="installed"
fi
assess "nonslim" "pip-common" "$EXPECT_NONSLIM" "$present" "$found" "$vok" "slim variant"

# --- AWS CLI: expected when the flavor name contains aws -------------------
present="no"
found=""
vok="no"
if has aws; then
  present="yes"
  found="$(aws --version 2>/dev/null | sed -nE 's@^aws-cli/([0-9][0-9.]*).*@\1@p')"
  want_minor="$(printf '%s' "$AWS_VERSION" | awk -F. '{print $1 "." $2}')"
  found_minor="$(printf '%s' "$found" | awk -F. '{print $1 "." $2}')"
  [[ -n "$want_minor" && "$found_minor" == "$want_minor" ]] && vok="yes"
fi
assess "aws" "aws-cli" "$WANT_AWS" "$present" "$found" "$vok" "not in flavor"

# --- boto3 python module: tracks the AWS layer (presence-only) -------------
present="no"
found="-"
vok="yes"
if has pip3 && pip3 list 2>/dev/null | grep -Eiq '^boto3[[:space:]]'; then
  present="yes"
  found="installed"
fi
assess "aws" "boto3" "$WANT_AWS" "$present" "$found" "$vok" "not in flavor"

# --- Azure CLI: expected when the flavor name contains azure ---------------
present="no"
found=""
vok="no"
if has az; then
  present="yes"
  found="$(az version --output json 2>/dev/null | jq -r '."azure-cli" // empty' 2>/dev/null)"
  [[ -n "$AZ_VERSION" && "$found" == "$AZ_VERSION" ]] && vok="yes"
fi
assess "azure" "az" "$WANT_AZURE" "$present" "$found" "$vok" "not in flavor"

# --- Google Cloud SDK: expected when the flavor name contains gcp ----------
present="no"
found=""
vok="no"
if has gcloud; then
  present="yes"
  found="$(gcloud --version 2>/dev/null | sed -nE 's/^Google Cloud SDK ([0-9][0-9.]*).*/\1/p' | head -1)"
  [[ -n "$GCP_VERSION" && "$found" == "$GCP_VERSION" ]] && vok="yes"
fi
assess "gcp" "gcloud" "$WANT_GCP" "$present" "$found" "$vok" "not in flavor"
