#!/bin/sh

# Be strict
set -e
set -u

###
### Shared image-validation runner.
###
### One executor used by local runs and every CI workflow so that the same
### image yields the same verdict everywhere. Differences between contexts are
### limited to HOW the image bytes arrive (SOURCE); the expected versions, the
### identity guard and the container-structure-test specs are identical.
###
### Inputs (environment):
###   FLAVOR            required: slim|plain|aws|azure|aws-azure|gcp|aws-gcp|
###                     azure-gcp|aws-azure-gcp
###   SOURCE            build|pull|local (default build)
###                       build = task build-<flavor> OUTPUT=load (host arch)
###                       pull  = docker pull the just-pushed tags (with retry)
###                       local = require tags already present locally
###   IMAGE_PREFIX      tag prefix, e.g. test- (default empty); = EFFECTIVE_PREFIX
###   IMAGE_NAME        image repository (default devopsinfra/docker-terragrunt)
###   FULL_VERSION      tf-X-ot-Y-tg-Z; identity guard target (derived if empty)
###   TF_VERSION OT_VERSION TG_VERSION        effective tool versions (tag + spec)
###   AWS_VERSION AZ_VERSION GCP_VERSION       expected cloud CLI versions
###   TFLINT_VERSION HCLEDIT_VERSION SOPS_VERSION   expected helper versions
###   TESTS_DIR         spec directory (default: this script's directory)
###   CST_IMAGE         container-structure-test image
###   PULL_RETRIES      pull attempts in SOURCE=pull (default 10)
###   PULL_DELAY        seconds between pull attempts (default 6)
###

###
### Inputs and defaults
###
FLAVOR="${FLAVOR:?FLAVOR is required}"
SOURCE="${SOURCE:-build}"
IMAGE_PREFIX="${IMAGE_PREFIX:-}"
IMAGE_NAME="${IMAGE_NAME:-${DOCKER_NAME:-devopsinfra/docker-terragrunt}}"
TESTS_DIR="${TESTS_DIR:-$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)}"
CST_IMAGE="${CST_IMAGE:-gcr.io/gcp-runtimes/container-structure-test:latest}"
PULL_RETRIES="${PULL_RETRIES:-10}"
PULL_DELAY="${PULL_DELAY:-6}"

# Expected version vars are referenced via -e pass-through; default to empty so
# `set -u` does not abort before the preflight can report which one is missing.
AWS_VERSION="${AWS_VERSION:-}"
AZ_VERSION="${AZ_VERSION:-}"
GCP_VERSION="${GCP_VERSION:-}"
TF_VERSION="${TF_VERSION:-}"
OT_VERSION="${OT_VERSION:-}"
TG_VERSION="${TG_VERSION:-}"
TFLINT_VERSION="${TFLINT_VERSION:-}"
HCLEDIT_VERSION="${HCLEDIT_VERSION:-}"
SOPS_VERSION="${SOPS_VERSION:-}"
export AWS_VERSION AZ_VERSION GCP_VERSION TF_VERSION OT_VERSION TG_VERSION
export TFLINT_VERSION HCLEDIT_VERSION SOPS_VERSION

case "$SOURCE" in
	build|pull|local) ;;
	*)
		echo "❌ Unknown SOURCE '$SOURCE' (expected build, pull or local)"
		exit 1
		;;
esac

###
### Derived values
###
# Identity guard target. Build the tool versions into the same scheme as
# terragrunt:build:_variant so a stale/wrong pull is caught.
if [ -z "${FULL_VERSION:-}" ]; then
	FULL_VERSION="tf-${TF_VERSION}-ot-${OT_VERSION}-tg-${TG_VERSION}"
fi

TF_TAG="${IMAGE_NAME}:${IMAGE_PREFIX}${FLAVOR}-tf-${TF_VERSION}-tg-${TG_VERSION}"
OT_TAG="${IMAGE_NAME}:${IMAGE_PREFIX}${FLAVOR}-ot-${OT_VERSION}-tg-${TG_VERSION}"

FLAVOR_SPEC="${TESTS_DIR}/${FLAVOR}.yml"
TF_SPEC="${TESTS_DIR}/tf.yml"
OT_SPEC="${TESTS_DIR}/ot.yml"

for _spec in "$FLAVOR_SPEC" "$TF_SPEC" "$OT_SPEC"; do
	if [ ! -f "$_spec" ]; then
		echo "❌ Missing spec file: $_spec"
		exit 1
	fi
done

echo "════════════════════════════════════════════════════════════════"
echo "▶️  validating flavor=$FLAVOR source=$SOURCE prefix='${IMAGE_PREFIX}'"
echo "    full_version=$FULL_VERSION"
echo "    tf_tag=$TF_TAG"
echo "    ot_tag=$OT_TAG"
echo "════════════════════════════════════════════════════════════════"

###
### Preflight: every ${VAR} a spec references (except its own EXPECTED_* keys)
### must be non-empty, otherwise grep -Eq "^${VAR}" matches anything and a wrong
### version silently passes. Derived from the specs so it cannot drift.
###
_required="$(
	grep -hoE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$FLAVOR_SPEC" "$TF_SPEC" "$OT_SPEC" 2>/dev/null \
		| sed -E 's/^\$\{//; s/\}$//' \
		| grep -E '^[A-Z][A-Z0-9_]*_VERSION$' \
		| grep -v '^EXPECTED_' \
		| sort -u
)"
_missing=0
for _v in $_required; do
	eval "_val=\${$_v:-}"
	if [ -z "$_val" ]; then
		echo "❌ $_v is empty — refusing to run no-op version checks (flavor=$FLAVOR)"
		_missing=1
	fi
done
if [ "$_missing" != "0" ]; then
	echo "❌ FAIL flavor=$FLAVOR reason=empty-version-var"
	exit 1
fi

###
### Helpers
###
pull_with_retry() {
	_tag="$1"
	_n=1
	while [ "$_n" -le "$PULL_RETRIES" ]; do
		if docker pull "$_tag" >/dev/null 2>&1; then
			echo "✅ pulled $_tag (attempt $_n)"
			return 0
		fi
		echo "… pull attempt $_n/$PULL_RETRIES failed for $_tag; retrying in ${PULL_DELAY}s"
		_n=$((_n + 1))
		sleep "$PULL_DELAY"
	done
	echo "❌ could not pull $_tag after $PULL_RETRIES attempts"
	return 1
}

# Print everything needed to pinpoint the failing image/variant/tool.
diagnostics() {
	_tag="$1"
	_tool="$2"
	echo "──────────────────────── diagnostics ────────────────────────"
	echo "flavor=$FLAVOR tool=$_tool source=$SOURCE"
	echo "image=$_tag"
	echo "expected org.opencontainers.image.version=$FULL_VERSION"
	_lbl="$(docker image inspect "$_tag" --format '{{ index .Config.Labels "org.opencontainers.image.version" }}' 2>/dev/null || true)"
	echo "actual   org.opencontainers.image.version=${_lbl:-<none>}"
	_dig="$(docker image inspect "$_tag" --format '{{ if .RepoDigests }}{{ index .RepoDigests 0 }}{{ end }}' 2>/dev/null || true)"
	echo "digest=${_dig:-<local image, no repo digest>}"
	echo "expected versions:"
	echo "  TF=$TF_VERSION OT=$OT_VERSION TG=$TG_VERSION"
	echo "  AWS=$AWS_VERSION AZ=$AZ_VERSION GCP=$GCP_VERSION"
	echo "  TFLINT=$TFLINT_VERSION HCLEDIT=$HCLEDIT_VERSION SOPS=$SOPS_VERSION"
	echo "installed in image:"
	docker run --rm "$_tag" sh -lc '
		for t in terraform tofu terragrunt aws az gcloud tflint sops; do
			printf "  %s: " "$t"
			if command -v "$t" >/dev/null 2>&1; then
				"$t" --version 2>&1 | head -1
			else
				echo MISSING
			fi
		done
		printf "  hcledit: "
		if command -v hcledit >/dev/null 2>&1; then hcledit version 2>&1 | head -1; else echo MISSING; fi
		printf "  pip: "
		pip list 2>/dev/null | grep -Ei "boto3|azure-cli|cloudflare|pygithub" | tr "\n" " "
		echo
	' 2>&1 || echo "  (could not exec image)"
	echo "──────────────────────────────────────────────────────────────"
}

# Identity guard: the image must self-report the version we expect to test.
assert_identity() {
	_tag="$1"
	_tool="$2"
	if ! docker image inspect "$_tag" >/dev/null 2>&1; then
		echo "❌ image not present locally: $_tag"
		diagnostics "$_tag" "$_tool"
		echo "❌ FAIL flavor=$FLAVOR tool=$_tool image=$_tag reason=image-absent"
		exit 1
	fi
	_lbl="$(docker image inspect "$_tag" --format '{{ index .Config.Labels "org.opencontainers.image.version" }}' 2>/dev/null || true)"
	if [ "$_lbl" != "$FULL_VERSION" ]; then
		echo "❌ identity mismatch: image reports '${_lbl:-<none>}', expected '$FULL_VERSION'"
		diagnostics "$_tag" "$_tool"
		echo "❌ FAIL flavor=$FLAVOR tool=$_tool image=$_tag reason=stale-or-wrong-image"
		exit 1
	fi
	echo "✅ identity ok: $_tag == $FULL_VERSION"
}

# Run dockerized container-structure-test composing the flavor spec with the
# per-tool spec, injecting the expected versions so spec ${VAR} expand to them.
run_cst() {
	_tag="$1"
	_tool="$2"
	_tool_spec="$3"
	echo "▶️  container-structure-test flavor=$FLAVOR tool=$_tool image=$_tag"
	if ! docker run --rm \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-v "${TESTS_DIR}:/tests" \
		-e AWS_VERSION -e AZ_VERSION -e GCP_VERSION \
		-e TF_VERSION -e OT_VERSION -e TG_VERSION \
		-e TFLINT_VERSION -e HCLEDIT_VERSION -e SOPS_VERSION \
		"$CST_IMAGE" test \
		--image "$_tag" \
		--config "/tests/${FLAVOR}.yml" \
		--config "/tests/${_tool_spec}"; then
		diagnostics "$_tag" "$_tool"
		echo "❌ FAIL flavor=$FLAVOR tool=$_tool image=$_tag reason=structure-test"
		exit 1
	fi
	echo "✅ PASS flavor=$FLAVOR tool=$_tool image=$_tag"
}

###
### Acquire image bytes per SOURCE
###
case "$SOURCE" in
	build)
		echo "▶️  building (OUTPUT=load) flavor=$FLAVOR"
		task "build-${FLAVOR}" OUTPUT=load
		;;
	pull)
		pull_with_retry "$TF_TAG"
		pull_with_retry "$OT_TAG"
		;;
	local)
		echo "▶️  using locally present images"
		;;
esac

###
### Identity guard + structure tests for both tool variants
###
assert_identity "$TF_TAG" tf
assert_identity "$OT_TAG" ot
run_cst "$TF_TAG" tf tf.yml
run_cst "$OT_TAG" ot ot.yml

echo "════════════════════════════════════════════════════════════════"
echo "✅ OK flavor=$FLAVOR — tf and ot variants validated against $FULL_VERSION"
echo "════════════════════════════════════════════════════════════════"
