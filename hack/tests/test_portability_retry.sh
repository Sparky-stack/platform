#!/usr/bin/env bash
# Contract: .github/workflows/portability-retry.yaml reruns `portability` once ONLY when every non-successful job was
# cancelled with 0 steps and GitHub's hosted-runner acquisition annotation; never checks out code, uses minimal
# permissions, and never reruns genuine test failures or manual cancellations.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

WF="$ROOT/.github/workflows/portability-retry.yaml"

# --- security and trigger invariants ---
assert_eq "$(yq -r '.on.workflow_run.workflows | join(",")' "$WF")" "portability" "triggers only on portability workflow_run"
assert_eq "$(yq -r '.on.workflow_run.types | join(",")' "$WF")" "completed" "triggers only on completed runs"
assert_eq "$(yq -r '.permissions | keys | sort | join(",")' "$WF")" "actions,checks" "minimal permissions (actions + checks only)"
assert_eq "$(yq -r '.permissions.actions + " " + .permissions.checks' "$WF")" "write read" "actions: write, checks: read"
assert_eq "$(yq -r '[.jobs[].steps[].uses // "" | select(. != "")] | length' "$WF")" "0" "no checkout or third-party actions"
cond="$(yq -r '.jobs["retry-runner-shortage"].if' "$WF")"
assert_match "$cond" "conclusion == 'failure'" "only runs on failed workflow_run"
assert_match "$cond" "event != 'pull_request'" "ignores pull_request events"
assert_match "$cond" "run_attempt < 2" "bounded to a single automatic retry"

# --- behavioural tests of the check step against a fake gh CLI ---
step_script="$TMP/check.sh"
yq -r '.jobs["retry-runner-shortage"].steps[0].run' "$WF" > "$step_script"

BIN="$TMP/bin"
mkdir -p "$BIN"
REAL_JQ=$(mise which jq 2>/dev/null || command -v jq)
printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$REAL_JQ" > "$BIN/jq"
chmod +x "$BIN/jq"

cat > "$BIN/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
# Supports: gh api [--paginate] <path> --jq <expr>
path="" expr=""
shift   # api
while [[ $# -gt 0 ]]; do
  case "$1" in
    --paginate) ;;
    --jq) expr="$2"; shift ;;
    *) path="$1" ;;
  esac
  shift
done
case "$path" in
  */jobs) jq -r "$expr" "$FAKE_JOBS" ;;
  */annotations)
    id="${path%/annotations}"; id="${id##*/}"
    jq -r "$expr" "$FAKE_ANN_DIR/$id.json"
    ;;
  *) echo "unexpected gh api path: $path" >&2; exit 1 ;;
esac
GH
chmod +x "$BIN/gh"

run_case() {
  local name="$1" jobs_json="$2"
  shift 2
  local ann_dir="$TMP/ann-$name" out_file="$TMP/out-$name"
  mkdir -p "$ann_dir"
  printf '%s\n' "$jobs_json" > "$TMP/jobs-$name.json"
  while [[ $# -gt 0 ]]; do
    local id="${1%%=*}" body="${1#*=}"
    printf '%s\n' "$body" > "$ann_dir/$id.json"
    shift
  done
  : > "$out_file"
  run_isolated "$name" "$step_script" \
    REPO=Sparky-stack/platform RUN_ID=123 ATTEMPT=1 \
    GITHUB_OUTPUT="$out_file" FAKE_JOBS="$TMP/jobs-$name.json" FAKE_ANN_DIR="$ann_dir"
  assert_eq "$RC" "0" "$name: check step exits 0"
  RERUN="$(sed -n 's/^rerun=//p' "$out_file" | tr -d '\r')"
}

# Positive: 5 passing jobs + 1 macOS zero-step hosted-runner acquisition cancellation -> rerun=true
run_case "runner-shortage" \
  '{"jobs":[
    {"id":1,"name":"ubuntu-latest","conclusion":"success","steps":[{"name":"test"}]},
    {"id":2,"name":"macos-latest","conclusion":"cancelled","steps":[]}
  ]}' \
  '2=[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]'
assert_eq "$RERUN" "true" "positive: zero-step hosted-runner cancellation triggers rerun"

# Negative: genuine test failure (conclusion=failure, steps non-empty) -> rerun=false
run_case "real-test-failure" \
  '{"jobs":[
    {"id":1,"name":"ubuntu-latest","conclusion":"success","steps":[{"name":"test"}]},
    {"id":2,"name":"macos-latest","conclusion":"failure","steps":[{"name":"task test"}]}
  ]}'
assert_eq "$RERUN" "false" "negative: real test failure never reruns"

# Negative: mixed (one runner shortage + one real test failure) -> rerun=false
run_case "mixed-failure" \
  '{"jobs":[
    {"id":1,"name":"ubuntu-latest","conclusion":"failure","steps":[{"name":"task test"}]},
    {"id":2,"name":"macos-latest","conclusion":"cancelled","steps":[]}
  ]}' \
  '2=[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]'
assert_eq "$RERUN" "false" "negative: mixed shortage + real test failure never reruns"

# Negative: manual cancellation with 0 steps but without runner-acquisition annotation -> rerun=false
run_case "manual-cancel" \
  '{"jobs":[
    {"id":1,"name":"macos-latest","conclusion":"cancelled","steps":[]}
  ]}' \
  '1=[{"message":"The operation was canceled."}]'
assert_eq "$RERUN" "false" "negative: cancellation without runner-acquisition annotation never reruns"

# Negative: cancelled AFTER running steps -> rerun=false
run_case "mid-run-cancel" \
  '{"jobs":[
    {"id":1,"name":"macos-latest","conclusion":"cancelled","steps":[{"name":"task test"}]}
  ]}' \
  '1=[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]'
assert_eq "$RERUN" "false" "negative: cancellation after steps ran never reruns"

finish
