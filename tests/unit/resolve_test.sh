#!/bin/sh

# Regression guards for the failure modes that made local / scheduled /
# pre-release validation disagree:
#   (a) tag & version resolution        — T1, T2, T3, T4
#   (c) cache bleed / wrong image tested — T5 (identity compare)
#
# Pure POSIX sh, no Docker and no go-task required. Where possible each test
# is tied back to the real source files so a future change to the tag scheme,
# the version-validation regex, or the identity guard is detected here.

set -u

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
DOCKERFILE="$ROOT/Dockerfile"
RUNNER="$ROOT/tests/run-structure-test.sh"
SCRIPTS="$ROOT/Taskfile.scripts.yml"

_fail=0
pass() { echo "  PASS: $1"; }
fail() { echo "  FAIL: $1"; _fail=1; }
assert_eq() { # desc expected actual
	if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected='$2' actual='$3')"; fi
}
assert_true() { # desc cmd...
	_d="$1"
	shift
	if "$@"; then pass "$_d"; else fail "$_d"; fi
}
assert_false() { # desc cmd...
	_d="$1"
	shift
	if "$@"; then fail "$_d (command unexpectedly succeeded)"; else pass "$_d"; fi
}

arg_version() { sed -nE "s/^ARG $1=([0-9.]+)\$/\1/p" "$DOCKERFILE" | head -1; }

# Production rules, mirrored so their contract is locked:
# version tag validation (same regex used by Taskfile.scripts.yml version:set)
VALID_RE='^tf-[0-9]+\.[0-9]+\.[0-9]+-ot-[0-9]+\.[0-9]+\.[0-9]+-tg-[0-9]+\.[0-9]+\.[0-9]+$'
is_valid_version() { printf '%s' "$1" | grep -Eq "$VALID_RE"; }
# capturing form of the same pattern, used only to extract the three components
CAPTURE_RE='^tf-([0-9]+\.[0-9]+\.[0-9]+)-ot-([0-9]+\.[0-9]+\.[0-9]+)-tg-([0-9]+\.[0-9]+\.[0-9]+)$'
# EFFECTIVE_*_VERSION rule: tag-derived when an override is present, else the Dockerfile value
effective() { # override from_tag from_dockerfile
	if [ -n "$1" ]; then printf '%s' "$2"; else printf '%s' "$3"; fi
}
tag_part() { printf '%s' "$1" | sed -E "s/$CAPTURE_RE/$2/"; }
# identity guard rule: image label must equal the expected FULL_VERSION
identity_ok() { [ "$1" = "$2" ]; }

echo "resolve_test.sh (ROOT=$ROOT)"

###
### T1 — versions resolve from the real Dockerfile and compose a valid FULL_VERSION
###
echo "T1 resolve from Dockerfile"
_tf="$(arg_version TF_VERSION)"
_ot="$(arg_version OT_VERSION)"
_tg="$(arg_version TG_VERSION)"
assert_true "TF_VERSION non-empty" test -n "$_tf"
assert_true "OT_VERSION non-empty" test -n "$_ot"
assert_true "TG_VERSION non-empty" test -n "$_tg"
_full="tf-${_tf}-ot-${_ot}-tg-${_tg}"
assert_true "composed FULL_VERSION is well-formed" is_valid_version "$_full"
assert_eq "FULL_VERSION recomposition" "tf-${_tf}-ot-${_ot}-tg-${_tg}" "$_full"

###
### T2 — combo tag scheme matches the runner, both by formula and by source
###
echo "T2 combo tag scheme"
IMAGE_NAME="devopsinfra/docker-terragrunt"
IMAGE_PREFIX="test-"
FLAVOR="aws"
_tf_tag="${IMAGE_NAME}:${IMAGE_PREFIX}${FLAVOR}-tf-${_tf}-tg-${_tg}"
_ot_tag="${IMAGE_NAME}:${IMAGE_PREFIX}${FLAVOR}-ot-${_ot}-tg-${_tg}"
assert_eq "tf combo tag" "devopsinfra/docker-terragrunt:test-aws-tf-${_tf}-tg-${_tg}" "$_tf_tag"
assert_eq "ot combo tag" "devopsinfra/docker-terragrunt:test-aws-ot-${_ot}-tg-${_tg}" "$_ot_tag"
assert_true "runner uses the tf tag scheme" \
	grep -Fq 'TF_TAG="${IMAGE_NAME}:${IMAGE_PREFIX}${FLAVOR}-tf-${TF_VERSION}-tg-${TG_VERSION}"' "$RUNNER"
assert_true "runner uses the ot tag scheme" \
	grep -Fq 'OT_TAG="${IMAGE_NAME}:${IMAGE_PREFIX}${FLAVOR}-ot-${OT_VERSION}-tg-${TG_VERSION}"' "$RUNNER"

###
### T3 — VERSION_OVERRIDE wins over Dockerfile (effective version follows the tag)
###
echo "T3 VERSION_OVERRIDE precedence"
_override="tf-9.9.9-ot-8.8.8-tg-7.7.7"
assert_eq "override extracts TF" "9.9.9" "$(tag_part "$_override" '\1')"
assert_eq "override extracts OT" "8.8.8" "$(tag_part "$_override" '\2')"
assert_eq "override extracts TG" "7.7.7" "$(tag_part "$_override" '\3')"
assert_eq "with override, effective TF follows the tag" \
	"9.9.9" "$(effective "$_override" "$(tag_part "$_override" '\1')" "$_tf")"
assert_eq "without override, effective TF follows Dockerfile" \
	"$_tf" "$(effective "" "9.9.9" "$_tf")"
assert_true "override differs from Dockerfile (precedence is observable)" \
	test "9.9.9" != "$_tf"

###
### T4 — malformed version tags are rejected, not silently accepted
###
echo "T4 malformed tag rejection"
assert_true  "valid tag accepted"             is_valid_version "tf-1.15.6-ot-1.12.1-tg-1.0.8"
assert_false "missing patch component rejected" is_valid_version "tf-1.2-ot-3-tg-x"
assert_false "non-version garbage rejected"     is_valid_version "not-a-version"
assert_false "wrong field order rejected"       is_valid_version "ot-1.0.0-tf-1.0.0-tg-1.0.0"
assert_false "empty string rejected"            is_valid_version ""
assert_true "production validation uses the same regex" \
	grep -Fq 'tf-[0-9]+\.[0-9]+\.[0-9]+-ot-[0-9]+\.[0-9]+\.[0-9]+-tg-[0-9]+\.[0-9]+\.[0-9]+' "$SCRIPTS"

###
### T5 — identity guard rejects a label that differs from FULL_VERSION
###
echo "T5 identity compare"
assert_true  "matching identity accepted"   identity_ok "tf-1.15.6-ot-1.12.1-tg-1.0.8" "tf-1.15.6-ot-1.12.1-tg-1.0.8"
assert_false "mismatched identity rejected"  identity_ok "tf-1.15.6-ot-1.12.1-tg-1.0.8" "tf-2.0.0-ot-1.12.1-tg-1.0.8"
assert_false "empty label rejected"          identity_ok "" "tf-1.15.6-ot-1.12.1-tg-1.0.8"
assert_true "runner guards identity against FULL_VERSION" \
	grep -Fq '[ "$_lbl" != "$FULL_VERSION" ]' "$RUNNER"

echo "────────────────────────────────────────"
if [ "$_fail" = "0" ]; then
	echo "resolve_test.sh: all assertions passed"
else
	echo "resolve_test.sh: FAILURES detected"
fi
exit "$_fail"
