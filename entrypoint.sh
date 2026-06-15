#!/bin/sh

# --- Version output (unchanged for backward compatibility) ---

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

if command -v terragrunt > /dev/null; then
  terragrunt --version ; echo
fi

# --- Runtime Diagnostic Self-Validation ---
# Machine-parseable markers for acceptance tests and CI validation.
# These lines are APPENDED after the human-readable version output above.

diag_ok=1
tf_found=0
ot_found=0

# Terraform version report
if command -v terraform > /dev/null; then
  tf_found=1
  tf_ver="$(terraform version -json 2>/dev/null | grep -o '"terraform_version":"[^"]*"' | cut -d'"' -f4)"
  if [ -z "$tf_ver" ]; then
    tf_ver="$(terraform version 2>/dev/null | head -1 | sed 's/^Terraform v//')"
  fi
  echo "[VERSION-REPORT] terraform=${tf_ver}"
fi

# OpenTofu version report
if command -v tofu > /dev/null; then
  ot_found=1
  ot_ver="$(tofu version -json 2>/dev/null | grep -o '"terraform_version":"[^"]*"' | cut -d'"' -f4)"
  if [ -z "$ot_ver" ]; then
    ot_ver="$(tofu version 2>/dev/null | head -1 | sed 's/^OpenTofu v//')"
  fi
  echo "[VERSION-REPORT] tofu=${ot_ver}"
fi

# Terragrunt version report
if command -v terragrunt > /dev/null; then
  tg_ver="$(terragrunt --version 2>/dev/null | head -1 | sed 's/^terragrunt version v//')"
  echo "[VERSION-REPORT] terragrunt=${tg_ver}"
else
  echo "[MISSING-BINARY] CRITICAL: terragrunt not found"
  diag_ok=0
fi

# AWS CLI version report
if command -v aws > /dev/null; then
  aws_ver="$(aws --version 2>/dev/null | head -1 | sed 's|^aws-cli/||; s| .*||')"
  echo "[VERSION-REPORT] aws=${aws_ver}"
fi

# Azure CLI version report
if command -v az > /dev/null; then
  az_ver="$(az version --output json 2>/dev/null | grep -o '"azure-cli":"[^"]*"' | cut -d'"' -f4)"
  echo "[VERSION-REPORT] azure=${az_ver}"
fi

# GCP CLI version report
if command -v gcloud > /dev/null; then
  gcp_ver="$(gcloud version 2>/dev/null | head -1 | sed 's/^Google Cloud SDK *//')"
  echo "[VERSION-REPORT] gcp=${gcp_ver}"
fi

# --- Consistency checks ---

# IaC engine mutual exclusivity: terraform and tofu must NOT coexist
if [ "$tf_found" -eq 1 ] && [ "$ot_found" -eq 1 ]; then
  echo "[VARIANT-MISMATCH] CRITICAL: Both terraform and tofu found - they must be mutually exclusive"
  diag_ok=0
fi

# At least one IaC engine must be present
if [ "$tf_found" -eq 0 ] && [ "$ot_found" -eq 0 ]; then
  echo "[MISSING-BINARY] CRITICAL: Neither terraform nor tofu found"
  diag_ok=0
fi

# Final verdict
if [ "$diag_ok" -eq 1 ]; then
  echo "[IMAGE-OK]"
  exit 0
else
  echo "[IMAGE-FAIL]"
  exit 1
fi
