#!/usr/bin/env bash
# tests/verify.sh — acceptance & triage runner for one image variant.
#
# Cross-checks a single <flavor>-<tool> image across four axes (declaration,
# container, tag, entrypoint) and classifies every failure as DRIFT / VARIANT /
# ENTRYPOINT. Used both locally (MODE=fixture, default) and in CI (MODE=live).
#
# Usage:
#   tests/verify.sh --contract-only
#       Run only the declaration cross-check (contract <-> Dockerfile / packages
#       / README). No Docker, no flavor needed.
#
#   tests/verify.sh --flavor <f> --tool <tf|ot> [--image <ref>] [--fault <type>]
#       Run container + tag + entrypoint checks for one variant.
#       MODE=fixture (default): build a throwaway stub rootfs — no Docker.
#       MODE=live: probe the real image given by --image.
#
# Faults (fixture only, for the self-test): drift-iac | variant-missing |
#       variant-extra | entrypoint-tamper.
#
# Exit code: 0 if no FAIL (XFAIL is allowed), 1 otherwise.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

die() { printf 'verify.sh: %s\n' "$*" >&2; exit 2; }

usage() {
  sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

VALID_FLAVORS="slim plain aws azure gcp aws-azure aws-gcp azure-gcp aws-azure-gcp"

flavor=""
tool=""
image=""
fault=""
contract_only=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --flavor)        flavor="${2:-}"; shift 2 ;;
    --tool)          tool="${2:-}"; shift 2 ;;
    --image)         image="${2:-}"; shift 2 ;;
    --fault)         fault="${2:-}"; shift 2 ;;
    --contract-only) contract_only=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               die "unknown argument: $1 (try --help)" ;;
  esac
done

# --- contract-only: just check the declaration axis (axis A) ---------------
if [[ $contract_only -eq 1 ]]; then
  printf '%s== declaration cross-check (contract <-> Dockerfile / packages / README) ==%s\n' \
    "${C_DIM}" "${C_RST}"
  check_declaration
  print_summary "declaration"
  [[ $RESULT_FAIL -eq 0 ]] || exit 1
  exit 0
fi

# --- per-variant: validate inputs ------------------------------------------
[[ -n "$flavor" ]] || die "missing --flavor (or use --contract-only)"
[[ -n "$tool" ]]   || die "missing --tool <tf|ot>"
in_list "$flavor" "$VALID_FLAVORS" || die "invalid flavor '$flavor' (one of: $VALID_FLAVORS)"
[[ "$tool" == "tf" || "$tool" == "ot" ]] || die "invalid tool '$tool' (tf|ot)"

# expected IaC version for this tool (drives the synthesized fixture tag).
if [[ "$tool" == "tf" ]]; then toolver="$EXPECTED_TF_VERSION"; else toolver="$EXPECTED_OT_VERSION"; fi

# --- artifact directory (one per variant => parallel-safe, no shared writes) -
art_dir="$TESTS_DIR/.artifacts/${flavor}-${tool}"
mkdir -p "$art_dir" || die "cannot create artifact dir $art_dir"
ART_FILE="$art_dir/triage.txt"
: >"$ART_FILE" || die "cannot write $ART_FILE"

printf '%s== verify %s-%s  [MODE=%s]%s ==%s\n' \
  "${C_DIM}" "$flavor" "$tool" "$MODE" "${fault:+  fault=$fault}" "${C_RST}"
artifact "variant=${flavor}-${tool} mode=${MODE} fault=${fault:-none} $(date -u '+%Y-%m-%dT%H:%M:%SZ')"

# --- prepare the 'image' (fixture rootfs or live ref) ----------------------
ref=""
if [[ "$MODE" == "live" ]]; then
  [[ -n "$image" ]] || die "MODE=live requires --image <ref>"
  command -v docker >/dev/null 2>&1 || die "MODE=live needs docker on PATH"
  [[ -n "$fault" ]] && printf '%swarning: --fault is ignored in live mode%s\n' "${C_YEL}" "${C_RST}" >&2
  IMAGE="$image"
  ref="$image"
else
  tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/tg-verify-${flavor}-${tool}-XXXXXX")" \
    || die "mktemp failed"
  trap 'rm -rf "$tmp_root"' EXIT
  make_fixture "$flavor" "$tool" "$tmp_root" "$fault"
  IMG_PATH="$tmp_root"
  if [[ -n "$image" ]]; then
    ref="$image"   # allow forcing a (possibly wrong) tag for tag-drift tests
  else
    ref="local/docker-terragrunt:${flavor}-${tool}-${toolver}-tg-${EXPECTED_TG_VERSION}"
  fi
fi

# --- run the per-variant axes (B/C/D) + live-only CST spec parity gate ------
check_container  "$flavor" "$tool"
check_tag        "$flavor" "$tool" "$ref"
check_entrypoint "$flavor" "$tool"
check_cst        "$flavor" "$tool" "$ref"

print_summary "${flavor}-${tool}"
printf '%striage artifact: %s%s\n' "${C_DIM}" "$ART_FILE" "${C_RST}"

[[ $RESULT_FAIL -eq 0 ]] || exit 1
exit 0
