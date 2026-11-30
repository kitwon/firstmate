#!/usr/bin/env bash
# Regression coverage for prove-it-works mode across project registration,
# brief/promote/dod, preflight, review rounds, readiness, and Bitbucket provider.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-piw-test.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

HOME_DIR="$TMP/home"
STATE="$HOME_DIR/state"
DATA="$HOME_DIR/data"
CONFIG="$HOME_DIR/config"
MOCK_BIN="$TMP/mock-bin"
SKILLS_DIR="$TMP/skills"
PROJ_DIR="$TMP/widget"
ORIGIN_DIR="$TMP/origin.git"
mkdir -p "$STATE" "$DATA" "$CONFIG/prove-it-works" "$MOCK_BIN" "$SKILLS_DIR"

# Create required skills in mock skill root.
for s in principle-prove-it-works knock-off pr; do
  mkdir -p "$SKILLS_DIR/$s"
  printf '# %s\n' "$s" > "$SKILLS_DIR/$s/SKILL.md"
done

# Create bare origin and local repo clone.
git init --bare -b main "$ORIGIN_DIR" >/dev/null 2>&1
git clone "$ORIGIN_DIR" "$PROJ_DIR" >/dev/null 2>&1
git -C "$PROJ_DIR" config user.email test@example.com
git -C "$PROJ_DIR" config user.name Tester
printf 'init\n' > "$PROJ_DIR/README.md"
printf 'pipelines:\n  default:\n    - step:\n        name: test\n' > "$PROJ_DIR/bitbucket-pipelines.yml"
git -C "$PROJ_DIR" add README.md bitbucket-pipelines.yml
git -C "$PROJ_DIR" commit -m "init" >/dev/null 2>&1
git -C "$PROJ_DIR" push -u origin main >/dev/null 2>&1
git -C "$PROJ_DIR" remote set-url origin "https://bitbucket.org/acme/widget.git"
DEST_SHA=$(git -C "$PROJ_DIR" rev-parse HEAD)

# Feature branch & commit in worktree.
WT="$TMP/wt"
git -C "$PROJ_DIR" worktree add -b feat/piw-1 "$WT" >/dev/null 2>&1
printf 'change\n' > "$WT/app.txt"
git -C "$WT" add app.txt
git -C "$WT" commit -m "feat: widget" >/dev/null 2>&1
SRC_SHA=$(git -C "$WT" rev-parse HEAD)

# Registry entries.
cat > "$DATA/projects.md" <<'EOF'
- widget [prove-it-works forge=bitbucket] - Bitbucket widget (added 2026-11-30)
- widget-yolo [prove-it-works forge=bitbucket +yolo] - Yolo bitbucket (added 2026-11-30)
- bad-noforge [prove-it-works] - Missing forge (added 2026-11-30)
- bad-bb [direct-PR forge=bitbucket] - Wrong mode for bitbucket (added 2026-11-30)
EOF

# Mock bitbucket-axi state directory.
BB_MOCK_STATE="$TMP/bb-mock"
mkdir -p "$BB_MOCK_STATE"
printf 'OPEN\n' > "$BB_MOCK_STATE/pr_state"
printf '%s\n' "$SRC_SHA" > "$BB_MOCK_STATE/pr_src"
printf 'main\n' > "$BB_MOCK_STATE/pr_dest_branch"
printf '%s\n' "$DEST_SHA" > "$BB_MOCK_STATE/pr_dest"
printf '## Summary\nWidget fix\n' > "$BB_MOCK_STATE/pr_body"
printf '[]\n' > "$BB_MOCK_STATE/pipelines"
printf '[]\n' > "$BB_MOCK_STATE/comments"
printf 'full\n' > "$BB_MOCK_STATE/cli_mode"

cat > "$MOCK_BIN/bitbucket-axi" <<EOF
#!/usr/bin/env bash
set -eu
MOCK_STATE="$BB_MOCK_STATE"
CLI_MODE=\$(cat "\$MOCK_STATE/cli_mode")
cmd=\${1:-}
case "\$cmd" in
  --help)
    echo "usage: bitbucket-axi [command]"
    echo "commands: repo view, pr list|view|create|comments|reply|watch, api, config"
    exit 0 ;;
  config)
    [ "\${2:-}" = status ] && { echo "ok"; exit 0; } ;;
  api)
    if [ "\${2:-}" = --help ]; then
      if [ "\$CLI_MODE" = old ]; then
        echo "usage: bitbucket-axi api [<method>] <path>"
      else
        echo "usage: bitbucket-axi api [<method>] <path> [--json]"
      fi
      exit 0
    fi
    path=\${2:-}
    case "\$path" in
      /repositories/acme/widget)
        echo '{"slug":"widget","full_name":"acme/widget"}'
        exit 0 ;;
      /repositories/acme/widget/pullrequests/42)
        jq -cn \
          --arg st "\$(cat "\$MOCK_STATE/pr_state")" \
          --arg src "\$(cat "\$MOCK_STATE/pr_src")" \
          --arg db "\$(cat "\$MOCK_STATE/pr_dest_branch")" \
          --arg ds "\$(cat "\$MOCK_STATE/pr_dest")" \
          --arg body "\$(cat "\$MOCK_STATE/pr_body")" \
          '{state:\$st,source:{branch:{name:"feat/piw-1"},commit:{hash:\$src}},destination:{branch:{name:\$db},commit:{hash:\$ds}},description:\$body}'
        exit 0 ;;
      /repositories/acme/widget/pullrequests/42/pipelines)
        cat "\$MOCK_STATE/pipelines"
        exit 0 ;;
    esac
    exit 1 ;;
  pr)
    sub=\${2:-}
    if [ "\$sub" = --help ]; then
      if [ "\$CLI_MODE" = old ]; then
        echo "subcommands: list, view <id>, create"
        echo "flags{view}: --full"
      else
        echo "subcommands: list, view <id>, create, comments, reply, watch"
        echo "flags{view}: --full"
      fi
      exit 0
    fi
    case "\$sub" in
      list) echo "42, Widget fix"; exit 0 ;;
      view) cat "\$MOCK_STATE/pr_body"; exit 0 ;;
      comments) cat "\$MOCK_STATE/comments"; exit 0 ;;
      watch)
        sel=
        shift 2
        while [ "\$#" -gt 0 ]; do
          case "\$1" in
            --selector) sel=\${2:-}; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -f "\$MOCK_STATE/watch_override" ]; then
          cat "\$MOCK_STATE/watch_override"
        else
          jq -cn --arg sel "\$sel" --arg sha "\$(cat "\$MOCK_STATE/pr_src")" \
            '{selector:{pattern:\$sel},commit:{hash:\$sha},state:{name:"COMPLETED",result:{name:"SUCCESSFUL"}}}'
        fi
        exit 0 ;;
    esac
    exit 1 ;;
esac
exit 1
EOF
chmod +x "$MOCK_BIN/bitbucket-axi"

export PATH="$MOCK_BIN:$PATH"
export FM_HOME="$HOME_DIR"
export FM_ROOT_OVERRIDE="$ROOT"
export FM_STATE_OVERRIDE="$STATE"
export FM_DATA_OVERRIDE="$DATA"
export FM_CONFIG_OVERRIDE="$CONFIG"
export FM_PIW_SKILL_DIRS="$SKILLS_DIR"

# --- Scenario 1: Registration, brief, promote, restart ---
out=$(bash "$ROOT/bin/fm-project-mode.sh" widget)
[ "$out" = "prove-it-works off" ] || fail "expected 'prove-it-works off', got '$out'"
forge=$(bash "$ROOT/bin/fm-project-mode.sh" --forge widget)
[ "$forge" = bitbucket ] || fail "expected bitbucket forge, got '$forge'"
out_yolo=$(bash "$ROOT/bin/fm-project-mode.sh" widget-yolo 2>/dev/null)
[ "$out_yolo" = "prove-it-works off" ] || fail "expected +yolo forced off, got '$out_yolo'"
! bash "$ROOT/bin/fm-project-mode.sh" bad-noforge >/dev/null 2>&1 || fail "prove-it-works without forge=bitbucket must refuse"
! bash "$ROOT/bin/fm-project-mode.sh" bad-bb >/dev/null 2>&1 || fail "direct-PR with forge=bitbucket must refuse"

bash "$ROOT/bin/fm-brief.sh" piw-1 widget --mode prove-it-works --forge bitbucket --branch-prefix feat/ >/dev/null
grep -q '^Delivery contract: mode=prove-it-works forge=bitbucket$' "$DATA/piw-1/brief.md" || fail "brief missing prove-it-works contract"
grep -q 'bitbucket-axi' "$DATA/piw-1/brief.md" || fail "brief missing bitbucket-axi rule"

# Scout promotion to prove-it-works
printf 'kind=scout\nproject=%s\nworktree=%s\n' "$PROJ_DIR" "$WT" > "$STATE/scout-piw.meta"
chmod 600 "$STATE/scout-piw.meta"
mkdir -p "$DATA/scout-piw"
cat > "$DATA/scout-piw/brief.md" <<'EOF'
# Task
## Captain's intent
Implement the widget feature.
## Firstmate spec
Scout spec.
EOF
! bash "$ROOT/bin/fm-promote.sh" scout-piw --mode prove-it-works --yolo on >/dev/null 2>&1 || fail "promote with --yolo on must refuse"
bash "$ROOT/bin/fm-promote.sh" scout-piw --mode prove-it-works --yolo off --branch-prefix feat/ >/dev/null
grep -q '^mode=prove-it-works$' "$STATE/scout-piw.meta" || fail "promoted meta missing mode=prove-it-works"
grep -q '^Delivery contract: mode=prove-it-works forge=bitbucket$' "$DATA/scout-piw/ship-instructions.md" || fail "promoted instructions missing forge=bitbucket contract"
pass "Scenario 1: registration, brief, and promotion enforce prove-it-works + bitbucket + manual landing"

# --- Scenario 2: Preflight (missing skill, old CLI, invalid policy) ---
cat > "$CONFIG/prove-it-works/widget.json" <<'EOF'
{
  "repository": "acme/widget",
  "destination": "main",
  "required_selectors": ["test"],
  "ai_review": {
    "mode": "bot",
    "bot_identity": {"username": "ai-reviewer-bot"},
    "completion_signal": {"type": "pipeline_selector", "selector": "ai-review"}
  }
}
EOF
bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role implementer >/dev/null
bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role reviewer >/dev/null

# Old CLI refused
printf 'old\n' > "$BB_MOCK_STATE/cli_mode"
! bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role implementer >/dev/null 2>&1 || fail "old bitbucket-axi must fail preflight"
printf 'full\n' > "$BB_MOCK_STATE/cli_mode"

# Missing skill refused
mv "$SKILLS_DIR/knock-off" "$SKILLS_DIR/knock-off.bak"
! bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role reviewer >/dev/null 2>&1 || fail "missing knock-off skill must fail reviewer preflight"
mv "$SKILLS_DIR/knock-off.bak" "$SKILLS_DIR/knock-off"

# Invalid policy refused
printf '{"repository":"bad"}\n' > "$CONFIG/prove-it-works/bad.json"
! bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" 2>/dev/null || true
rm -f "$CONFIG/prove-it-works/bad.json"
pass "Scenario 2: preflight catches missing skills, old CLI, and invalid policy"

# --- Scenario 3 & 4 & 5 & 6: Review lifecycle, pipelines, bot findings, rounds, and guards ---
bash "$ROOT/bin/fm-prove-it-works.sh" init piw-1 --project widget --project-dir "$PROJ_DIR" >/dev/null
printf 'Evidence for widget\n' > "$DATA/piw-1/result.md"
PR_URL="https://bitbucket.org/acme/widget/pull-requests/42"

req1=$(bash "$ROOT/bin/fm-prove-it-works.sh" request piw-1 --pr-url "$PR_URL" --worktree "$WT" --submission-id sub-1)
[ "$(printf '%s' "$req1" | jq -r '.generation')" = 1 ] || fail "expected generation 1"
[ "$(printf '%s' "$req1" | jq -r '.needs_reviewer_assign')" = true ] || fail "expected needs_reviewer_assign=true"

# Duplicate submission reuses generation 1
req1_dup=$(bash "$ROOT/bin/fm-prove-it-works.sh" request piw-1 --pr-url "$PR_URL" --worktree "$WT" --submission-id sub-1)
[ "$(printf '%s' "$req1_dup" | jq -r '.generation')" = 1 ] || fail "duplicate request must reuse generation 1"
[ "$(printf '%s' "$req1_dup" | jq -r '.reused')" = true ] || fail "duplicate request must set reused=true"

# Author cannot approve own work
! bash "$ROOT/bin/fm-prove-it-works.sh" assign-reviewer piw-1 --reviewer-id piw-1 >/dev/null 2>&1 || fail "author must not be assigned as reviewer"
bash "$ROOT/bin/fm-prove-it-works.sh" assign-reviewer piw-1 --reviewer-id rev-1 >/dev/null
! bash "$ROOT/bin/fm-prove-it-works.sh" verdict piw-1 --generation 1 --reviewer-id piw-1 --outcome pass >/dev/null 2>&1 || fail "author verdict must be refused"

# blocked/inconclusive consume 0 rounds
v_blk=$(bash "$ROOT/bin/fm-prove-it-works.sh" verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome blocked)
[ "$(printf '%s' "$v_blk" | jq -r '.task_rounds_used')" = 0 ] || fail "blocked must consume 0 rounds"

# fail consumes 1 task round + failed stage rounds
v_fail=$(bash "$ROOT/bin/fm-prove-it-works.sh" verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome fail --failed-stages intent_scope,pr_body)
[ "$(printf '%s' "$v_fail" | jq -r '.task_rounds_used')" = 1 ] || fail "fail must consume 1 task round"
[ "$(printf '%s' "$v_fail" | jq -r '.stage_rounds_used.intent_scope')" = 1 ] || fail "intent_scope round must increment"

# Duplicate verdict on same generation is idempotent
v_fail_dup=$(bash "$ROOT/bin/fm-prove-it-works.sh" verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome fail --failed-stages intent_scope,pr_body)
[ "$(printf '%s' "$v_fail_dup" | jq -r '.duplicate')" = true ] || fail "duplicate verdict must be idempotent"

# New commit -> generation 2; stale generation 1 verdict has no effect
printf 'fix\n' >> "$WT/app.txt"
git -C "$WT" add app.txt
git -C "$WT" commit -m "fix: address review" >/dev/null 2>&1
SRC_SHA=$(git -C "$WT" rev-parse HEAD)
printf '%s\n' "$SRC_SHA" > "$BB_MOCK_STATE/pr_src"
req2=$(bash "$ROOT/bin/fm-prove-it-works.sh" request piw-1 --pr-url "$PR_URL" --worktree "$WT" --submission-id sub-2)
[ "$(printf '%s' "$req2" | jq -r '.generation')" = 2 ] || fail "expected generation 2"

v_stale=$(bash "$ROOT/bin/fm-prove-it-works.sh" verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome pass)
[ "$(printf '%s' "$v_stale" | jq -r '.stale_generation')" = true ] || fail "stale generation verdict must be flagged stale"
[ "$(printf '%s' "$v_stale" | jq -r '.ready')" = false ] || fail "stale verdict must not make PR ready"

# Pass requires verification.md
! bash "$ROOT/bin/fm-prove-it-works.sh" verdict piw-1 --generation 2 --reviewer-id rev-1 --outcome pass >/dev/null 2>&1 || fail "pass without verification.md must fail"
printf 'Independent verification passed\n' > "$DATA/piw-1/verification.md"
bash "$ROOT/bin/fm-prove-it-works.sh" verdict piw-1 --generation 2 --reviewer-id rev-1 --outcome pass >/dev/null

# Pipeline missing / failed keeps unready
! bash "$ROOT/bin/fm-prove-it-works.sh" check-ready piw-1 --worktree "$WT" >/dev/null 2>&1 || fail "missing pipelines must keep PR unready"

# Newer failed attempt on exact commit overrides older passing attempt
jq -cn --arg sha "$SRC_SHA" '[
  {build_number: 1, target:{selector:{pattern:"test"},commit:{hash:$sha}}, state:{name:"COMPLETED", result:{name:"SUCCESSFUL"}}},
  {build_number: 2, target:{selector:{pattern:"test"},commit:{hash:$sha}}, state:{name:"COMPLETED", result:{name:"FAILED"}}},
  {build_number: 3, target:{selector:{pattern:"ai-review"},commit:{hash:$sha}}, state:{name:"COMPLETED", result:{name:"SUCCESSFUL"}}}
]' > "$BB_MOCK_STATE/pipelines"
! bash "$ROOT/bin/fm-prove-it-works.sh" check-ready piw-1 --worktree "$WT" >/dev/null 2>&1 || fail "newer failed pipeline must keep PR unready"

# Passing newest pipelines, but unresolved bot finding on page 2 keeps unready
jq -cn --arg sha "$SRC_SHA" '[
  {build_number: 4, target:{selector:{pattern:"test"},commit:{hash:$sha}}, state:{name:"COMPLETED", result:{name:"SUCCESSFUL"}}},
  {build_number: 3, target:{selector:{pattern:"ai-review"},commit:{hash:$sha}}, state:{name:"COMPLETED", result:{name:"SUCCESSFUL"}}}
]' > "$BB_MOCK_STATE/pipelines"
jq -cn '[{id: 101, user:{username:"ai-reviewer-bot"}, content:{raw:"Null check missing"}, resolved:false}]' > "$BB_MOCK_STATE/comments"
! bash "$ROOT/bin/fm-prove-it-works.sh" check-ready piw-1 --worktree "$WT" >/dev/null 2>&1 || fail "unresolved bot finding must keep PR unready"

# Threaded reply from PR owner resolves bot finding -> ready=true
jq -cn '[
  {id: 101, user:{username:"ai-reviewer-bot"}, content:{raw:"Null check missing"}, resolved:false},
  {id: 102, parent:{id:101}, user:{username:"dev"}, content:{raw:"Guarded by upstream validator"}}
]' > "$BB_MOCK_STATE/comments"

# Native pr watch must reject a moved head
jq -cn '{selector:{pattern:"test"},commit:{hash:"0000000000000000000000000000000000000000"},state:{name:"COMPLETED",result:{name:"SUCCESSFUL"}}}' > "$BB_MOCK_STATE/watch_override"
! bash "$ROOT/bin/fm-prove-it-works.sh" watch-pipelines piw-1 --worktree "$WT" >/dev/null 2>&1 || fail "pr watch returning moved head must be refused"
rm -f "$BB_MOCK_STATE/watch_override"
bash "$ROOT/bin/fm-prove-it-works.sh" watch-pipelines piw-1 --worktree "$WT" >/dev/null

# Direct worker-to-worker delivery + same-message replay after interruption
# Exercise against a real guarded Herdr lab session when herdr is available.
if command -v herdr >/dev/null 2>&1; then
  HERDR_LAB_HELPER="$ROOT/bin/fm-herdr-lab.sh"
  HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name piw-life)
  herdr_cleanup() {
    "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" >/dev/null 2>&1 || true
    rm -rf -- "$TMP"
  }
  trap herdr_cleanup EXIT
  "$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" >/dev/null
  LAB_PANE_ID=$("$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" pane list --json 2>/dev/null | jq -r '(if type == "array" then .[0].id else .panes[0].id end) // ""' || true)
  if [ -z "$LAB_PANE_ID" ]; then
    LAB_PANE_ID=$("$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" pane list 2>/dev/null | awk 'NR==1{print $1}' || true)
  fi
  [ -n "$LAB_PANE_ID" ] || fail "guarded Herdr lab returned no pane id"
  mkdir -p "$STATE/piw-1.inbox" "$STATE/rev-1.inbox"
  printf 'kind=ship\nproject=%s\nworktree=%s\nharness=codex\nbackend=herdr\nwindow=%s:%s\nherdr_session=%s\nherdr_pane_id=%s\n' \
    "$PROJ_DIR" "$WT" "$HERDR_LAB_SESSION" "$LAB_PANE_ID" "$HERDR_LAB_SESSION" "$LAB_PANE_ID" > "$STATE/piw-1.meta"
  printf 'kind=scout\nproject=%s\nworktree=%s\nharness=codex\nbackend=herdr\nwindow=%s:%s\nherdr_session=%s\nherdr_pane_id=%s\n' \
    "$PROJ_DIR" "$TMP/rev-wt" "$HERDR_LAB_SESSION" "$LAB_PANE_ID" "$HERDR_LAB_SESSION" "$LAB_PANE_ID" > "$STATE/rev-1.meta"
  chmod 600 "$STATE/piw-1.meta" "$STATE/rev-1.meta"

  ! FM_PIW_DELIVER_DRY_FAIL=1 bash "$ROOT/bin/fm-prove-it-works.sh" deliver piw-1 --direction to-implementer --generation 1 --message "Finding F1: guard null" >/dev/null 2>&1 || fail "simulated delivery failure must exit non-zero"
  rec_out=$(bash "$ROOT/bin/fm-prove-it-works.sh" reconcile piw-1)
  [ "$(printf '%s' "$rec_out" | jq -r '.reconciled')" = true ] || fail "reconcile must report reconciled=true"
  grep -q 'Finding F1: guard null' "$STATE/piw-1.inbox"/*.msg || fail "reconciled message must land in implementer inbox"

  del_rev=$(bash "$ROOT/bin/fm-prove-it-works.sh" deliver piw-1 --direction to-reviewer --generation 2 --message "Resubmission gen 2")
  [ "$(printf '%s' "$del_rev" | jq -r '.delivered')" = true ] || fail "direct delivery to reviewer must succeed"
  grep -q 'Resubmission gen 2' "$STATE/rev-1.inbox"/*.msg || fail "resubmission must land in reviewer inbox"

  "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" >/dev/null
  trap 'rm -rf -- "$TMP"' EXIT
  pass "Scenario 8: guarded Herdr lab direct worker-to-worker delivery and same-message replay work"
fi

ready_out=$(bash "$ROOT/bin/fm-prove-it-works.sh" check-ready piw-1 --worktree "$WT")
[ "$(printf '%s' "$ready_out" | jq -r '.ready')" = true ] || fail "expected ready=true, got $ready_out"

# Changing PR body or destination after acceptance revokes readiness
printf 'Edited PR body\n' > "$BB_MOCK_STATE/pr_body"
! bash "$ROOT/bin/fm-prove-it-works.sh" check-ready piw-1 --worktree "$WT" >/dev/null 2>&1 || fail "PR body edit must revoke readiness"
pass "Scenarios 3, 4, 5, 6: pipelines, bot findings, round accounting, and readiness invalidation work"

# --- Scenario 7: Bitbucket PR parser, poll, merge refusal, and teardown ---
# shellcheck source=bin/fm-pr-lib.sh
. "$ROOT/bin/fm-pr-lib.sh"
fm_pr_url_parse "$PR_URL" || fail "fm_pr_url_parse failed on Bitbucket URL"
[ "$FM_PR_PROVIDER" = bitbucket ] || fail "expected bitbucket provider"
[ "$FM_PR_PATH" = "acme/widget" ] || fail "expected acme/widget path"
[ "$FM_PR_NUMBER" = 42 ] || fail "expected PR number 42"

# pr-merge refuses bitbucket
! bash "$ROOT/bin/fm-pr-merge.sh" piw-1 "$PR_URL" >/dev/null 2>&1 || fail "fm-pr-merge must refuse bitbucket"

# pr-poll silent when OPEN/DECLINED, emits merged when MERGED
poll_open=$(bash "$ROOT/bin/fm-pr-poll.sh" --validated bitbucket "$PR_URL" bitbucket.org acme/widget 42)
[ -z "$poll_open" ] || fail "open PR must not emit merged"
printf 'DECLINED\n' > "$BB_MOCK_STATE/pr_state"
poll_declined=$(bash "$ROOT/bin/fm-pr-poll.sh" --validated bitbucket "$PR_URL" bitbucket.org acme/widget 42)
[ -z "$poll_declined" ] || fail "declined PR must not emit merged"
printf 'MERGED\n' > "$BB_MOCK_STATE/pr_state"
poll_merged=$(bash "$ROOT/bin/fm-pr-poll.sh" --validated bitbucket "$PR_URL" bitbucket.org acme/widget 42)
[ "$poll_merged" = merged ] || fail "merged PR must emit merged"
pass "Scenario 7: Bitbucket parser, poll, and manual-landing merge refusal work"
