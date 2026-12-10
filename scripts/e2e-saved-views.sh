#!/usr/bin/env bash
# Acceptance run for the Saved Views end-to-end evidence.
#
# Builds both products first, then runs only the end-to-end tests so that a missing binary fails
# instead of skipping. A plain `xcodebuild test` run still skips these tests and needs neither Node
# nor a CLI build.
#
# The script's own verdict comes from this run's result bundle and nothing else: xcodebuild can
# exit 0 while reporting `result: unknown` and zero tests (it does exactly that when it fails
# before running anything), so the bundle is the evidence, not the exit status.
set -euo pipefail

cd "$(dirname "$0")/.."

DERIVED_DATA="build/ghpr-tests"
LOG=/tmp/ghpr-e2e.log
TEST_CLASS="PRDashboardTests/SavedViewsEndToEndTests"
EXPECTED_CASES=2

# Both products are removed before they are built, so what this run compares is certainly this
# run's output: an incremental build can otherwise keep a binary from an earlier commit.
STAMP=$(mktemp /tmp/ghpr-e2e-stamp.XXXXXX)
rm -f "build/DerivedData/Build/Products/Debug/ghpr"
rm -rf "mcp-ghpr/dist"

echo "==> building the ghpr CLI"
make build-cli

echo "==> building the mcp-ghpr server"
make build-mcp

for artifact in "build/DerivedData/Build/Products/Debug/ghpr" "mcp-ghpr/dist/index.js"; do
  if [ ! -e "$artifact" ]; then
    echo "missing $artifact — the end-to-end comparison has no evidence without it" >&2
    exit 1
  fi
  if [ ! "$artifact" -nt "$STAMP" ]; then
    echo "$artifact was not rebuilt by this run — it may be from another commit" >&2
    exit 1
  fi
done
rm -f "$STAMP"

echo "==> running the end-to-end tests"

# One bundle, named for this run: an earlier run's bundle or a parallel one can never be read as
# this run's evidence, so no old file has to be moved first.
mkdir -p "$DERIVED_DATA/Logs/Test"
RESULT_BUNDLE="$PWD/$DERIVED_DATA/Logs/Test/E2E-$(date +%Y%m%d-%H%M%S)-$$.xcresult"
rm -rf "$RESULT_BUNDLE"
: > "$LOG"

set +e
# The `TEST_RUNNER_` prefix is how xcodebuild forwards a variable into an app-hosted test process.
TEST_RUNNER_GHPR_E2E=1 xcodebuild \
  -project PRDashboard.xcodeproj \
  -scheme PRDashboard \
  -configuration UITesting \
  -sdk macosx -arch arm64 \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES \
  -only-testing:"$TEST_CLASS" \
  -resultBundlePath "$RESULT_BUNDLE" \
  test >"$LOG" 2>&1
STATUS=$?
set -e

grep -E "Test case|TEST (SUCCEEDED|FAILED)|failed on" "$LOG" || true

if [ "$STATUS" -ne 0 ]; then
  echo "xcodebuild failed (exit $STATUS) — no end-to-end evidence" >&2
  tail -40 "$LOG" >&2
  exit 1
fi

if [ ! -d "$RESULT_BUNDLE" ]; then
  echo "this run produced no result bundle at $RESULT_BUNDLE — no evidence" >&2
  exit 1
fi

SUMMARY=$(xcrun xcresulttool get test-results summary --path "$RESULT_BUNDLE")
echo "$SUMMARY" | grep -E '"result"|"passedTests"|"failedTests"|"skippedTests"|"totalTestCount"'

values_for() {
  echo "$SUMMARY" | grep -o "\"$1\" : [0-9]*" | grep -o '[0-9]*$' | sort -u
}

# The bundle repeats some counters. Every occurrence must agree: if the shape ever changes,
# taking the first one could quietly read a subset count as this run's count.
count() {
  local name=$1 values n
  values=$(values_for "$name")
  n=$(printf '%s\n' "$values" | grep -c .)
  if [ "$n" -ne 1 ]; then
    echo "the result bundle reports $name inconsistently: $(printf '%s ' $values)" >&2
    exit 1
  fi
  echo "$values"
}

# `|| exit 1` on purpose: `count` fails inside a command substitution, so its exit status only
# reaches the script through the assignment. Saying it here keeps the intent independent of
# `set -e`, which a later `|| true` around this block would otherwise silently defeat.
TOTAL=$(count totalTestCount) || exit 1
PASSED=$(count passedTests) || exit 1
FAILED=$(count failedTests) || exit 1
SKIPPED=$(count skippedTests) || exit 1
VERDICT=$(echo "$SUMMARY" | grep -o '"result" : "[A-Za-z]*"' | head -1 | sed 's/.*: "//; s/"$//')

if [ "${TOTAL:-0}" -lt "$EXPECTED_CASES" ]; then
  echo "this run recorded ${TOTAL:-0} tests, but both end-to-end cases must run" >&2
  exit 1
fi
if [ "${SKIPPED:-1}" != "0" ]; then
  echo "expected every end-to-end test to execute, but $SKIPPED skipped" >&2
  exit 1
fi
if [ "${FAILED:-1}" != "0" ]; then
  echo "$FAILED end-to-end test(s) failed" >&2
  exit 1
fi
if [ "${PASSED:-0}" -lt "$EXPECTED_CASES" ]; then
  echo "expected both end-to-end cases to pass, but $PASSED passed" >&2
  exit 1
fi
if [ "$VERDICT" != "Passed" ]; then
  echo "the run's own verdict is '$VERDICT', not 'Passed'" >&2
  exit 1
fi

echo "==> end-to-end evidence complete"
