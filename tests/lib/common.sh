#!/usr/bin/env bash
# tests/lib/common.sh — shared engine for the image acceptance / triage harness.
#
# Sourced by tests/verify.sh and tests/selftest.sh. This file is a LIBRARY: it
# must NOT 'set -e' (callers control that) and must be safe to source.
#
# It triangulates a single contract (tests/contract.env) against:
#   (A) declaration   — Dockerfile ARGs / alpine-packages-aws.txt / README tag token
#   (B) container      — each binary's real --version (fixture rootfs or live docker)
#   (C) image tag      — <flavor>-(tf|ot)-<toolver>-tg-<tgver>
#   (D) entrypoint     — entrypoint.sh's reported toolset == actually-installed set
#
# Every assertion is classified and printed as one of:
#   OK | DRIFT | VARIANT | ENTRYPOINT          (XFAIL = a known, registered issue)
#
# MODE=fixture (default) builds a throwaway rootfs of stub binaries that print the
# contract versions, so the *classification logic* runs anywhere with no Docker.
# MODE=live runs the real image via docker. The same checks run in both modes.

# --- guard against double-sourcing -----------------------------------------
if [[ -n "${_HARNESS_COMMON_SOURCED:-}" ]]; then
  return 0
fi
_HARNESS_COMMON_SOURCED=1

# --- locations -------------------------------------------------------------
_common_src="${BASH_SOURCE[0]}"
HARNESS_DIR="$(cd "$(dirname "$_common_src")" && pwd)"
TESTS_DIR="$(cd "$HARNESS_DIR/.." && pwd)"
REPO_DIR="$(cd "$TESTS_DIR/.." && pwd)"
unset _common_src

# Single source of truth for all expected versions.
# shellcheck source=../contract.env
. "$TESTS_DIR/contract.env"

# Mode: fixture (no Docker) by default, or live (real container).
MODE="${MODE:-fixture}"

# Absolute path to a POSIX sh, resolved with the *current* PATH. Used to run the
# fixture entrypoint with an isolated PATH (so the shell is still found while the
# entrypoint's own `command -v` sees only the fixture stubs).
HARNESS_SH="$(command -v sh 2>/dev/null || printf '%s' /bin/sh)"

# --- colors (only when writing to a TTY) -----------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'
  C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_RED=''; C_GRN=''; C_YEL=''; C_DIM=''; C_RST=''
fi

# --- result accounting -----------------------------------------------------
RESULT_OK=0
RESULT_FAIL=0
RESULT_XFAIL=0
# Path to the per-variant triage artifact; when set, every record() line is
# also appended here verbatim (no color). Empty => console only.
ART_FILE=""

# record <OK|FAIL|XFAIL> <CLASS> <scope> <message...>
record() {
  local status="$1" class="$2" scope="$3"
  shift 3
  local msg="$*" color="" line
  case "$status" in
    OK)    color="$C_GRN"; RESULT_OK=$((RESULT_OK + 1)) ;;
    FAIL)  color="$C_RED"; RESULT_FAIL=$((RESULT_FAIL + 1)) ;;
    XFAIL) color="$C_YEL"; RESULT_XFAIL=$((RESULT_XFAIL + 1)) ;;
    *)     color="" ;;
  esac
  line="[${status}][${class}] ${scope}: ${msg}"
  printf '%s%s%s\n' "$color" "$line" "$C_RST"
  if [[ -n "$ART_FILE" ]]; then
    printf '%s\n' "$line" >>"$ART_FILE"
  fi
  return 0
}

# Dump arbitrary diagnostic text into the artifact (and dimmed to console).
artifact() {
  local text="$*"
  printf '%s%s%s\n' "$C_DIM" "$text" "$C_RST"
  if [[ -n "$ART_FILE" ]]; then
    printf '%s\n' "$text" >>"$ART_FILE"
  fi
  return 0
}

# --- tiny list helpers (space-delimited strings) ---------------------------
in_list() { # in_list <item> <list...>
  local needle="$1"; shift
  local x
  # Intentional word-splitting: the list may arrive as one space-string.
  # shellcheck disable=SC2048,SC2086
  for x in $*; do
    [[ "$x" == "$needle" ]] && return 0
  done
  return 1
}

# --- version extraction ----------------------------------------------------
# First dotted triple found in the input, e.g. "Terraform v1.15.6" -> 1.15.6.
extract_3() {
  grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}
# First dotted pair, e.g. "aws-cli/2.32.7 Python/.." -> 2.32 (aws minor).
extract_minor() {
  grep -oE '[0-9]+\.[0-9]+' | head -1
}

# --- flavor -> capability flags --------------------------------------------
# Sets F_SLIM/F_AWS/F_AZ/F_GCP from a flavor string like "aws-azure-gcp".
flavor_flags() {
  local flavor="$1" tok
  F_SLIM=0; F_AWS=0; F_AZ=0; F_GCP=0
  local IFS='-'
  for tok in $flavor; do
    case "$tok" in
      slim)  F_SLIM=1 ;;
      aws)   F_AWS=1 ;;
      azure) F_AZ=1 ;;
      gcp)   F_GCP=1 ;;
      plain) : ;;
      *)     : ;;
    esac
  done
}

# --- capability lists (grounded in the alpine-packages-*.txt manifests) ----
# Present in EVERY flavor (slim base + fmt scripts + terragrunt is separate).
SLIM_PRESENCE="curl git jq unzip vim wget format-hcl"
# Added only when SLIM=no (binary names, not package names).
NONSLIM_PRESENCE="bc docker gh gpg go task dot make tput ssh openssl pip3 python3 zip"
# Non-slim helper binaries that are pinned to an exact version.
NONSLIM_PINNED="tflint hcledit sops"
# Every cloud CLI the image scheme knows about.
CLOUDS_ALL="aws az gcloud"

# Compute MUST_PINNED / MUST_PRESENCE / MUST_NOT for a flavor+tool.
# MUST_PINNED   : binaries whose version is asserted against the contract.
# MUST_PRESENCE : binaries that must merely exist (no version contract).
# MUST_NOT      : binaries that must be ABSENT (wrong-variant detector;
#                 also enforces tf<->ot mutual exclusion and slim slimness).
derive_matrix() {
  local flavor="$1" tool="$2"
  flavor_flags "$flavor"

  local iac other_iac
  if [[ "$tool" == "tf" ]]; then iac="terraform"; other_iac="tofu"
  else                          iac="tofu";      other_iac="terraform"; fi

  local selected="" unselected=""
  [[ $F_AWS -eq 1 ]] && selected+=" aws"
  [[ $F_AZ  -eq 1 ]] && selected+=" az"
  [[ $F_GCP -eq 1 ]] && selected+=" gcloud"
  local c
  for c in $CLOUDS_ALL; do
    in_list "$c" "$selected" || unselected+=" $c"
  done

  MUST_PINNED="terragrunt $iac$selected"
  MUST_PRESENCE="$SLIM_PRESENCE"
  MUST_NOT="$other_iac$unselected"

  if [[ $F_SLIM -eq 0 ]]; then
    MUST_PINNED+=" $NONSLIM_PINNED"
    MUST_PRESENCE+=" $NONSLIM_PRESENCE"
  else
    # slim must stay slim: no non-slim helpers at all.
    MUST_NOT+=" $NONSLIM_PRESENCE $NONSLIM_PINNED"
  fi
}

# --- per-binary contract version + probe argv ------------------------------
# Echoes the expected version string for a pinned binary (empty if none).
pinned_expected() {
  case "$1" in
    terraform)  printf '%s' "$EXPECTED_TF_VERSION" ;;
    tofu)       printf '%s' "$EXPECTED_OT_VERSION" ;;
    terragrunt) printf '%s' "$EXPECTED_TG_VERSION" ;;
    tflint)     printf '%s' "$EXPECTED_TFLINT_VERSION" ;;
    hcledit)    printf '%s' "$EXPECTED_HCLEDIT_VERSION" ;;
    sops)       printf '%s' "$EXPECTED_SOPS_VERSION" ;;
    aws)        printf '%s' "$EXPECTED_AWS_MINOR" ;;
    az)         printf '%s' "$EXPECTED_AZ_VERSION" ;;
    gcloud)     printf '%s' "$EXPECTED_GCP_VERSION" ;;
    *)          printf '' ;;
  esac
}
# Echoes the argv used to ask a binary its version.
probe_args() {
  case "$1" in
    hcledit) printf '%s' "version" ;;
    az)      printf '%s' "version" ;;
    *)       printf '%s' "--version" ;;
  esac
}
# Normalize a binary's raw version output to the comparable token.
# aws compares at MINOR granularity on purpose (apk aws-cli~=2.32, patch floats).
normalize_version() {
  local bin="$1"
  if [[ "$bin" == "aws" ]]; then extract_minor; else extract_3; fi
}

# ===========================================================================
#  Container access layer — the only place that differs fixture vs live.
#  Globals consumed:
#    IMG_PATH  (fixture) : a rootfs dir holding bin/<tool>
#    IMAGE     (live)    : docker image ref
# ===========================================================================

# True if <bin> exists in the image. Fixture is DIR-SCOPED (never the host PATH),
# so a real aws/az/gcloud on the developer's machine cannot fool a must-not check.
bin_present() {
  local bin="$1"
  if [[ "$MODE" == "live" ]]; then
    docker run --rm --entrypoint sh "$IMAGE" -lc "command -v $bin >/dev/null 2>&1"
  else
    [[ -x "$IMG_PATH/bin/$bin" ]]
  fi
}

# Echo the raw version output of <bin> (its configured probe argv).
probe_raw() {
  local bin="$1" args
  args="$(probe_args "$bin")"
  if [[ "$MODE" == "live" ]]; then
    docker run --rm --entrypoint sh "$IMAGE" -lc "$bin $args 2>&1"
  else
    "$IMG_PATH/bin/$bin" "$args" 2>&1
  fi
}

# Echo what the real entrypoint.sh prints for this image.
run_entrypoint() {
  if [[ "$MODE" == "live" ]]; then
    docker run --rm "$IMAGE" 2>&1
  else
    # Isolated PATH so the entrypoint's `command -v` sees only fixture stubs,
    # while sh itself is invoked by absolute path (not looked up on that PATH).
    PATH="$IMG_PATH/bin" "$HARNESS_SH" "$IMG_PATH/bin/entrypoint.sh" 2>&1
  fi
}

# ===========================================================================
#  Fixture builder (with fault injection for the self-test).
# ===========================================================================

# stub <dest-bin-dir> <name> <line-to-print>
# Writes an arg-agnostic shell stub that prints <line> (a fake --version output).
_stub() {
  local dir="$1" name="$2" line="$3"
  cat >"$dir/$name" <<EOF
#!/bin/sh
printf '%s\n' "$line"
EOF
  chmod +x "$dir/$name"
}

# make_fixture <flavor> <tool> <dest-rootfs> [fault]
# fault in: drift-iac | variant-missing | variant-extra | entrypoint-tamper
make_fixture() {
  local flavor="$1" tool="$2" dest="$3" fault="${4:-}"
  local bindir="$dest/bin"
  mkdir -p "$bindir"
  derive_matrix "$flavor" "$tool"

  local iac iac_line
  if [[ "$tool" == "tf" ]]; then iac="terraform"; iac_line="Terraform v$EXPECTED_TF_VERSION"
  else                          iac="tofu";      iac_line="OpenTofu v$EXPECTED_OT_VERSION"; fi

  # iac (honor drift-iac fault by emitting a wrong version)
  if [[ "$fault" == "drift-iac" ]]; then
    if [[ "$tool" == "tf" ]]; then iac_line="Terraform v9.9.9"; else iac_line="OpenTofu v9.9.9"; fi
  fi
  _stub "$bindir" "$iac" "$iac_line"

  # terragrunt (always present)
  _stub "$bindir" terragrunt "terragrunt version v$EXPECTED_TG_VERSION"

  # generic presence stubs (existence only)
  local b
  for b in $MUST_PRESENCE; do
    [[ -e "$bindir/$b" ]] && continue
    _stub "$bindir" "$b" "$b 1.0.0"
  done

  # pinned helpers + selected clouds (version-bearing)
  if [[ $F_SLIM -eq 0 ]]; then
    _stub "$bindir" tflint  "TFLint version $EXPECTED_TFLINT_VERSION"
    _stub "$bindir" hcledit "v$EXPECTED_HCLEDIT_VERSION"
    _stub "$bindir" sops    "sops $EXPECTED_SOPS_VERSION (latest)"
  fi
  [[ $F_AWS -eq 1 ]] && _stub "$bindir" aws    "aws-cli/$EXPECTED_AWS_MINOR.0 Python/3.12.0 Linux"
  [[ $F_AZ  -eq 1 ]] && _stub "$bindir" az     "azure-cli $EXPECTED_AZ_VERSION"
  [[ $F_GCP -eq 1 ]] && _stub "$bindir" gcloud "Google Cloud SDK $EXPECTED_GCP_VERSION"

  # ---- fault: a required binary is missing ----
  if [[ "$fault" == "variant-missing" ]]; then
    local victim=""
    for b in $MUST_PINNED; do
      case "$b" in aws|az|gcloud) victim="$b"; break ;; esac
    done
    [[ -z "$victim" ]] && in_list tflint "$MUST_PINNED" && victim="tflint"
    [[ -z "$victim" ]] && victim="terragrunt"
    rm -f "$bindir/$victim"
    artifact "fixture-fault: removed required '$victim'"
  fi

  # ---- fault: an extra (forbidden) binary is present ----
  if [[ "$fault" == "variant-extra" ]]; then
    local extra=""
    for b in $CLOUDS_ALL; do
      in_list "$b" "$MUST_NOT" && extra="$b" && break
    done
    if [[ -n "$extra" ]]; then
      case "$extra" in
        aws)    _stub "$bindir" aws    "aws-cli/$EXPECTED_AWS_MINOR.0 Python/3.12.0 Linux" ;;
        az)     _stub "$bindir" az     "azure-cli $EXPECTED_AZ_VERSION" ;;
        gcloud) _stub "$bindir" gcloud "Google Cloud SDK $EXPECTED_GCP_VERSION" ;;
      esac
    else
      # all clouds already present: smuggle in the other IaC engine instead.
      if [[ "$tool" == "tf" ]]; then _stub "$bindir" tofu "OpenTofu v$EXPECTED_OT_VERSION"; extra="tofu"
      else _stub "$bindir" terraform "Terraform v$EXPECTED_TF_VERSION"; extra="terraform"; fi
    fi
    artifact "fixture-fault: added forbidden '$extra'"
  fi

  # ---- fault: a pinned helper has the wrong version (keyed, NOT in the tag,
  #      so it isolates the xfail path from tag fallout) ----
  if [[ "$fault" == "drift-helper" ]]; then
    if [[ $F_SLIM -eq 0 ]]; then
      _stub "$bindir" tflint "TFLint version 0.0.0"
      artifact "fixture-fault: tflint drifted to 0.0.0"
    else
      _stub "$bindir" terragrunt "terragrunt version v0.0.0"
      artifact "fixture-fault: terragrunt drifted to 0.0.0"
    fi
  fi

  # entrypoint.sh: real copy, optionally tampered so an installed IaC is
  # silently NOT reported (installed-but-not-reported => ENTRYPOINT class).
  if [[ "$fault" == "entrypoint-tamper" ]]; then
    # drop the terraform/tofu reporting blocks from the copy.
    sed -E '/command -v terraform/,/^fi$/d; /command -v tofu/,/^fi$/d' \
      "$REPO_DIR/entrypoint.sh" >"$bindir/entrypoint.sh"
    artifact "fixture-fault: entrypoint omits IaC reporting"
  else
    cp "$REPO_DIR/entrypoint.sh" "$bindir/entrypoint.sh"
  fi
  chmod +x "$bindir/entrypoint.sh"
}

# ===========================================================================
#  CHECK A — declaration consistency (no Docker needed).
# ===========================================================================
_dockerfile_arg() { # _dockerfile_arg <ARG_NAME>
  grep -E "^ARG $1=" "$REPO_DIR/Dockerfile" | head -1 | sed -E 's/^ARG [^=]+=//'
}

_assert_decl() { # _assert_decl <scope> <what> <expected> <actual>
  local scope="$1" what="$2" expected="$3" actual="$4"
  if [[ "$expected" == "$actual" ]]; then
    record OK declaration "$scope" "$what matches ($expected)"
  else
    record FAIL DRIFT "$scope" "$what: contract=$expected but source=$actual"
  fi
}

check_declaration() {
  local scope="declaration"
  # contract <-> Dockerfile ARGs
  _assert_decl "$scope" "TF_VERSION"     "$EXPECTED_TF_VERSION"     "$(_dockerfile_arg TF_VERSION)"
  _assert_decl "$scope" "OT_VERSION"     "$EXPECTED_OT_VERSION"     "$(_dockerfile_arg OT_VERSION)"
  _assert_decl "$scope" "TG_VERSION"     "$EXPECTED_TG_VERSION"     "$(_dockerfile_arg TG_VERSION)"
  _assert_decl "$scope" "TFLINT_VERSION" "$EXPECTED_TFLINT_VERSION" "$(_dockerfile_arg TFLINT_VERSION)"
  _assert_decl "$scope" "HCLEDIT_VERSION" "$EXPECTED_HCLEDIT_VERSION" "$(_dockerfile_arg HCLEDIT_VERSION)"
  _assert_decl "$scope" "SOPS_VERSION"   "$EXPECTED_SOPS_VERSION"   "$(_dockerfile_arg SOPS_VERSION)"
  _assert_decl "$scope" "AZ_VERSION"     "$EXPECTED_AZ_VERSION"     "$(_dockerfile_arg AZ_VERSION)"
  _assert_decl "$scope" "GCP_VERSION"    "$EXPECTED_GCP_VERSION"    "$(_dockerfile_arg GCP_VERSION)"

  # contract <-> alpine base (FROM alpine:M.m.p -> M.m)
  local from_mm
  from_mm="$(grep -E '^FROM alpine:' "$REPO_DIR/Dockerfile" | head -1 | sed -E 's/.*alpine:([0-9]+\.[0-9]+).*/\1/')"
  _assert_decl "$scope" "alpine M.m" "$EXPECTED_ALPINE_MAJOR_MINOR" "$from_mm"

  # contract <-> aws apk minor (aws-cli~=2.32 -> 2.32)
  local aws_mm
  aws_mm="$(grep -oE '[0-9]+\.[0-9]+' "$REPO_DIR/alpine-packages-aws.txt" | head -1)"
  _assert_decl "$scope" "aws apk minor" "$EXPECTED_AWS_MINOR" "$aws_mm"

  # contract <-> README full-tag token
  local token="tf-${EXPECTED_TF_VERSION}-ot-${EXPECTED_OT_VERSION}-tg-${EXPECTED_TG_VERSION}"
  if grep -qF "$token" "$REPO_DIR/README.md"; then
    record OK declaration "$scope" "README carries token $token"
  else
    record FAIL DRIFT "$scope" "README missing expected tag token $token"
  fi
}

# ===========================================================================
#  known-issues (xfail) registry.  Key format: <flavor>-<tool>:<bin>
# ===========================================================================
KNOWN_ISSUES_FILE="${KNOWN_ISSUES_FILE:-$TESTS_DIR/known-issues.txt}"
is_known_issue() { # is_known_issue <key>
  [[ -f "$KNOWN_ISSUES_FILE" ]] || return 1
  grep -vE '^[[:space:]]*(#|$)' "$KNOWN_ISSUES_FILE" | grep -qxF "$1"
}

# ===========================================================================
#  CHECK B — container reality (versions, presence, absence).
# ===========================================================================
# Compare one pinned binary's actual version to the contract, honoring xfail.
_cmp_pinned() { # _cmp_pinned <flavor> <tool> <bin>
  local flavor="$1" tool="$2" bin="$3"
  local scope="${flavor}-${tool}" key="${flavor}-${tool}:${bin}"
  local expected actual raw
  expected="$(pinned_expected "$bin")"
  raw="$(probe_raw "$bin")"
  actual="$(printf '%s' "$raw" | normalize_version "$bin")"

  if [[ "$expected" == "$actual" ]]; then
    if is_known_issue "$key"; then
      record FAIL DRIFT "$scope" "$bin now matches ($actual) but is still listed in known-issues — remove '$key' (XPASS)"
    else
      record OK container "$scope" "$bin == $actual"
    fi
    return
  fi
  artifact "  $bin raw: $(printf '%s' "$raw" | head -1)"
  if is_known_issue "$key"; then
    record XFAIL DRIFT "$scope" "$bin expected=$expected actual=$actual (known issue '$key')"
  else
    record FAIL DRIFT "$scope" "$bin expected=$expected actual=$actual"
  fi
}

check_container() {
  local flavor="$1" tool="$2"
  local scope="${flavor}-${tool}"
  derive_matrix "$flavor" "$tool"
  local b

  # must-have pinned: exist AND correct version
  for b in $MUST_PINNED; do
    if ! bin_present "$b"; then
      record FAIL VARIANT "$scope" "required '$b' is MISSING"
      continue
    fi
    _cmp_pinned "$flavor" "$tool" "$b"
  done

  # must-have presence: exist (no version contract)
  for b in $MUST_PRESENCE; do
    if bin_present "$b"; then
      record OK container "$scope" "present: $b"
    else
      record FAIL VARIANT "$scope" "required '$b' is MISSING"
    fi
  done

  # must-NOT: forbidden binaries (wrong variant / tf<->ot leak / slim bloat)
  for b in $MUST_NOT; do
    if bin_present "$b"; then
      record FAIL VARIANT "$scope" "forbidden '$b' is PRESENT (wrong variant)"
    else
      record OK container "$scope" "absent: $b"
    fi
  done
}

# ===========================================================================
#  CHECK C — image tag <-> contract (and <-> container actual).
# ===========================================================================
# Parse a ref's tag into TAG_FLAVOR/TAG_TOOL/TAG_TOOLVER/TAG_TGVER. ret 1 if it
# does not encode the versioned scheme (e.g. plain bare tags / *-latest).
parse_tag() {
  local ref="$1" tag head f
  tag="${ref##*:}"   # strip registry/repo; harmless if no colon
  local re='^(.*-)?(slim|plain|aws-azure-gcp|aws-azure|aws-gcp|azure-gcp|aws|azure|gcp)-(tf|ot)-([0-9][0-9.]*)-tg-([0-9][0-9.]*)$'
  if [[ ! "$tag" =~ $re ]]; then
    return 1
  fi
  TAG_TOOL="${BASH_REMATCH[3]}"
  TAG_TOOLVER="${BASH_REMATCH[4]}"
  TAG_TGVER="${BASH_REMATCH[5]}"
  # Flavor must be the *longest* valid flavor token directly before -(tf|ot)-.
  # The regex's greedy ".*-" prefix otherwise mis-splits "aws-azure-gcp" into
  # prefix="aws-azure-" + flavor="gcp" (bash ERE has no lazy quantifier), so
  # re-derive it deterministically by longest-suffix match.
  head="${tag%-"${TAG_TOOL}"-"${TAG_TOOLVER}"-tg-"${TAG_TGVER}"}"
  for f in aws-azure-gcp aws-azure azure-gcp aws-gcp plain azure slim aws gcp; do
    if [[ "$head" == "$f" || "$head" == *-"$f" ]]; then
      TAG_FLAVOR="$f"
      return 0
    fi
  done
  return 1
}

check_tag() {
  local flavor="$1" tool="$2" ref="$3"
  local scope="${flavor}-${tool}"
  if ! parse_tag "$ref"; then
    record OK tag "$scope" "ref '$ref' is not a versioned tag — nothing to cross-check"
    return
  fi

  # tag's flavor must match the variant we believe we're testing.
  if [[ "$TAG_FLAVOR" == "$flavor" ]]; then
    record OK tag "$scope" "tag flavor '$TAG_FLAVOR' matches"
  else
    record FAIL VARIANT "$scope" "tag flavor '$TAG_FLAVOR' != requested '$flavor'"
  fi

  # tag's tool version must equal the contract for that engine.
  local tool_expected
  if [[ "$TAG_TOOL" == "tf" ]]; then tool_expected="$EXPECTED_TF_VERSION"
  else tool_expected="$EXPECTED_OT_VERSION"; fi

  if [[ "$TAG_TOOLVER" == "$tool_expected" ]]; then
    record OK tag "$scope" "tag $TAG_TOOL version $TAG_TOOLVER matches contract"
  else
    record FAIL DRIFT "$scope" "tag says $TAG_TOOL $TAG_TOOLVER but contract=$tool_expected"
  fi

  if [[ "$TAG_TGVER" == "$EXPECTED_TG_VERSION" ]]; then
    record OK tag "$scope" "tag tg version $TAG_TGVER matches contract"
  else
    record FAIL DRIFT "$scope" "tag says tg $TAG_TGVER but contract=$EXPECTED_TG_VERSION"
  fi

  # tag <-> container actual (the direct "tag one version, container another").
  local iac actual
  if [[ "$TAG_TOOL" == "tf" ]]; then iac="terraform"; else iac="tofu"; fi
  if bin_present "$iac"; then
    actual="$(probe_raw "$iac" | normalize_version "$iac")"
    if [[ "$TAG_TOOLVER" == "$actual" ]]; then
      record OK tag "$scope" "tag $TAG_TOOLVER == container $iac $actual"
    else
      record FAIL DRIFT "$scope" "tag $TAG_TOOL $TAG_TOOLVER != container $iac $actual"
    fi
  fi
}

# ===========================================================================
#  CHECK D — entrypoint behavior == installed toolset.
# ===========================================================================
# Marker substring that the entrypoint prints for each tool when present.
_entry_marker() {
  case "$1" in
    aws)        printf '%s' 'aws-cli/' ;;
    az)         printf '%s' 'azure-cli' ;;
    gcloud)     printf '%s' 'Google Cloud SDK' ;;
    terraform)  printf '%s' 'Terraform v' ;;
    tofu)       printf '%s' 'OpenTofu v' ;;
    terragrunt) printf '%s' 'terragrunt' ;;
  esac
}

check_entrypoint() {
  local flavor="$1" tool="$2"
  local scope="${flavor}-${tool}"
  derive_matrix "$flavor" "$tool"

  local out
  out="$(run_entrypoint)"
  artifact "entrypoint output:"
  artifact "$out"

  # The set the entrypoint is *supposed* to report: terragrunt + iac + clouds.
  local iac
  if [[ "$tool" == "tf" ]]; then iac="terraform"; else iac="tofu"; fi
  local should="terragrunt $iac"
  [[ $F_AWS -eq 1 ]] && should+=" aws"
  [[ $F_AZ  -eq 1 ]] && should+=" az"
  [[ $F_GCP -eq 1 ]] && should+=" gcloud"

  local tool_name marker
  # installed-but-not-reported: only for tools that ARE present. A required tool
  # that is missing is a VARIANT problem owned by check_container, not an
  # entrypoint inconsistency — so we don't double-classify it here.
  for tool_name in $should; do
    bin_present "$tool_name" || continue
    marker="$(_entry_marker "$tool_name")"
    if printf '%s' "$out" | grep -qF "$marker"; then
      record OK entrypoint "$scope" "reports $tool_name"
    else
      record FAIL ENTRYPOINT "$scope" "$tool_name is installed but entrypoint did NOT report it"
    fi
  done

  # reported-but-not-installed: a genuine entrypoint lie (a forbidden tool
  # printed while absent). A forbidden tool that is actually present is a
  # wrong-variant issue, owned by check_container — not flagged here.
  for tool_name in $MUST_NOT; do
    case "$tool_name" in
      aws|az|gcloud|terraform|tofu) ;;
      *) continue ;;
    esac
    marker="$(_entry_marker "$tool_name")"
    [[ -z "$marker" ]] && continue
    if printf '%s' "$out" | grep -qF "$marker" && ! bin_present "$tool_name"; then
      record FAIL ENTRYPOINT "$scope" "entrypoint reported '$tool_name' but it is NOT installed"
    fi
  done
  return 0
}

# ===========================================================================
#  CHECK E — committed container-structure-test specs (live parity gate).
#
#  Runs ONLY in MODE=live, and only when the CST CLI is on PATH (CI installs it;
#  a local live run without it is skipped, not failed). It re-runs the repo's
#  committed tests/<flavor>.yml + tests/<tool>.yml against the real image so the
#  spec-level assertions (exact az/gcp versions, tf<->ot exclusion, entrypoint
#  smoke) keep executing in CI — exactly the coverage the four removed
#  action-container-structure-test steps gave.
#
#  The authoritative DRIFT / VARIANT / ENTRYPOINT triage already came from
#  checks B/C/D above on this same image; a CST failure here is a spec-parity
#  failure, reported with the full CST output in the artifact so the precise
#  failing assertion is visible.
# ===========================================================================
check_cst() { # check_cst <flavor> <tool> <ref>
  local flavor="$1" tool="$2" ref="$3"
  local scope="${flavor}-${tool}" spec cfg out
  [[ "$MODE" == "live" ]] || return 0
  if ! command -v container-structure-test >/dev/null 2>&1; then
    artifact "container-structure-test not on PATH — skipping spec-parity gate"
    return 0
  fi
  for spec in "$flavor" "$tool"; do
    cfg="$TESTS_DIR/${spec}.yml"
    if [[ ! -f "$cfg" ]]; then
      record FAIL DRIFT "$scope" "spec $cfg not found"
      continue
    fi
    if out="$(container-structure-test test --image "$ref" --config "$cfg" 2>&1)"; then
      record OK container "$scope" "CST spec ${spec}.yml passed"
    else
      record FAIL DRIFT "$scope" "CST spec ${spec}.yml FAILED — see artifact"
    fi
    artifact "--- container-structure-test ${spec}.yml ---"
    artifact "$out"
  done
  return 0
}

# ===========================================================================
#  Summary helper.
# ===========================================================================
print_summary() {
  local label="${1:-summary}"
  local total=$((RESULT_OK + RESULT_FAIL + RESULT_XFAIL))
  printf '%s%s%s\n' "$C_DIM" "──────────────────────────────────────────────" "$C_RST"
  printf '%s: %d checks — %s%d OK%s, %s%d XFAIL%s, %s%d FAIL%s\n' \
    "$label" "$total" \
    "$C_GRN" "$RESULT_OK" "$C_RST" \
    "$C_YEL" "$RESULT_XFAIL" "$C_RST" \
    "$C_RED" "$RESULT_FAIL" "$C_RST"
}
