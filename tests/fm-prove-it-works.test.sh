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
for s in go-pikachu knock-off pr principle-prove-it-works; do
  mkdir -p "$SKILLS_DIR/$s"
  printf '%s\n' '---' "name: $s" '---' "# $s" > "$SKILLS_DIR/$s/SKILL.md"
done
mkdir -p "$SKILLS_DIR/go-pikachu/references" "$SKILLS_DIR/go-pikachu/scripts" "$SKILLS_DIR/knock-off/scripts"
printf '// fixture\n' > "$SKILLS_DIR/go-pikachu/scripts/init-result.mjs"
printf '// fixture\n' > "$SKILLS_DIR/knock-off/scripts/check-evidence.mjs"
cat > "$SKILLS_DIR/go-pikachu/references/contract.md" <<'EOF'
Start with `/go-pikachu <absolute result.md path>`.

## Why

## How

## Evidences

## Reviewer verdict
EOF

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
git -C "$PROJ_DIR" remote set-url origin "ssh://git@ssh.bitbucket.org/acme/widget.git"
DEST_SHA=$(git -C "$PROJ_DIR" rev-parse HEAD)

# Feature branch and commit in a disposable clone of the fixture origin.
WT="$TMP/wt"
git clone "$ORIGIN_DIR" "$WT" >/dev/null 2>&1
git -C "$WT" config user.email test@example.com
git -C "$WT" config user.name Tester
git -C "$WT" checkout -b feat/piw-1 >/dev/null 2>&1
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
printf '{"values":[]}\n' > "$BB_MOCK_STATE/pipelines"
printf '{"values":[]}\n' > "$BB_MOCK_STATE/statuses"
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
          --rawfile body "\$MOCK_STATE/pr_body" \
          --argjson short "\$([ ! -e "\$MOCK_STATE/short_commits" ] && echo false || echo true)" \
          'def hash: if \$short then .[:12] else . end;
          {state:\$st,source:{branch:{name:"feat/piw-1"},commit:{hash:(\$src | hash)}},destination:{branch:{name:\$db},commit:{hash:(\$ds | hash)}},description:\$body,rendered:{description:{html:\$body}}}'
        exit 0 ;;
      /repositories/acme/widget/commit/*)
        prefix=\${path##*/}
        for side in src dest; do
          sha=\$(cat "\$MOCK_STATE/pr_\$side")
          case "\$sha" in "\$prefix"*) jq -cn --arg sha "\$sha" '{hash:\$sha}'; exit 0 ;; esac
        done
        exit 1 ;;
      /repositories/acme/widget/pipelines)
        cat "\$MOCK_STATE/pipelines"
        exit 0 ;;
      /repositories/acme/widget/pullrequests/42/statuses)
        [ ! -e "\$MOCK_STATE/status_read_failure" ] || exit 1
        cat "\$MOCK_STATE/statuses"
        if [ -e "\$MOCK_STATE/destination_after_status" ]; then
          cp "\$MOCK_STATE/destination_after_status" "\$MOCK_STATE/pr_dest"
        fi
        exit 0 ;;
      '/repositories/{repo-id}/pullrequests/42/statuses?page=2')
        cat "\$MOCK_STATE/statuses_page_2"
        exit 0 ;;
      /repositories/acme/widget/pullrequests/42/comments/*)
        cid=\${path##*/}
        [ ! -e "\$MOCK_STATE/resolution_read_failure" ] || exit 1
        res=null
        if [ -e "\$MOCK_STATE/comment_resolutions" ]; then
          res=\$(jq -c --arg id "\$cid" '.[\$id] // null' "\$MOCK_STATE/comment_resolutions")
        fi
        jq -cn --argjson id "\$cid" --argjson res "\$res" '{id:\$id,resolution:\$res}'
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
        echo "  --json (array of comments from all pages)"
        echo "  --parent <id>"
        echo "  --selector <default|branch:<pattern>|custom:<pattern>|pull-requests:<pattern>>"
      fi
      exit 0
    fi
    case "\$sub" in
      list) echo "42, Widget fix"; exit 0 ;;
      view) cat "\$MOCK_STATE/pr_body"; exit 0 ;;
      comments)
        [ ! -e "\$MOCK_STATE/comments_read_failure" ] || exit 1
        cat "\$MOCK_STATE/comments"
        exit 0 ;;
      watch)
        sel=
        shift 2
        while [ "\$#" -gt 0 ]; do
          case "\$1" in
            --selector) sel=\${2:-}; shift 2 ;;
            --json) exit 1 ;;
            *) shift ;;
          esac
        done
        if [ -f "\$MOCK_STATE/watch_override" ]; then
          cat "\$MOCK_STATE/watch_override"
        else
          sha=\$(cat "\$MOCK_STATE/pr_src")
          build=\$(jq -er --arg sel "\$sel" --arg sha "\$sha" '
            [.values[] | select(.target.type == "pipeline_pullrequest_target" and .target.pullrequest.id == 42
              and .target.commit.hash == \$sha and ((.target.selector.type + ":" + .target.selector.pattern) == \$sel))]
            | select(length > 0) | max_by(.build_number)
            | select(.state.name == "COMPLETED" and .state.result.name == "SUCCESSFUL") | .build_number
          ' "\$MOCK_STATE/pipelines")
          printf 'source:\n  branch: feat/piw-1\n  commit: %s\nresult: pass\npipelines[1]{selector,build,uuid,state,result}:\n  "%s",%s,"{pipeline-id}",completed,successful\n' "\$sha" "\$sel" "\$build"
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
grep -Fq '/go-pikachu "'"$DATA/piw-1/result.md"'"' "$DATA/piw-1/brief.md" || fail "implementer startup must use the task result path"
grep -Fq 'pre-submission self-check' "$DATA/piw-1/brief.md" || fail "brief must require the pre-submission self-check"
grep -Fq 'authoritative reference' "$DATA/piw-1/brief.md" || fail "brief must require the authoritative reference comparison"
grep -Fq 'at most one documented request per revision' "$DATA/piw-1/brief.md" || fail "brief must bound documented AI review requests"
grep -Fq 'an affected or uncertain row needs fresh evidence' "$DATA/piw-1/brief.md" || fail "brief must reject stale evidence reuse"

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
grep -Fq '/go-pikachu "'"$DATA/scout-piw/result.md"'"' "$DATA/scout-piw/ship-instructions.md" || fail "promoted startup must use its own result path"
grep -Fq 'trace to the originating revision' "$DATA/scout-piw/ship-instructions.md" || fail "promoted instructions must require an evidence-reuse trace"
pass "Scenario 1: registration, brief, and promotion enforce prove-it-works + bitbucket + manual landing"

# --- Scenario 2: Preflight (missing skill, old CLI, invalid policy) ---
cat > "$CONFIG/prove-it-works/widget.json" <<'EOF'
{
  "repository": "acme/widget",
  "destination": "main",
  "required_selectors": ["pull-requests:**"],
  "ai_review": {
    "mode": "bot",
    "bot_identity": {"uuid": "{67051a32-8804-4488-8504-e048a2adaaa1}"},
    "completion_signal": {"type": "commit_status", "name": "AI Code Review - Review"}
  }
}
EOF
ci=$(bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role implementer)
jq -e '.checklist_timing == "after_request"' <<< "$ci" >/dev/null || fail "default timing must be after_request"
ci=$(bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role reviewer --checklist-timing pre_request)
jq -e '.checklist_timing == "pre_request"' <<< "$ci" >/dev/null || fail "explicit pre_request timing must survive preflight"

for role in implementer reviewer; do
  printf 'old\n' > "$BB_MOCK_STATE/cli_mode"
  out=$(bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role "$role" 2>&1) && fail "old CLI passed $role preflight"
  [[ $out == *"lacks 'api --json'"* ]] || fail "wrong old CLI diagnosis: $out"
  printf 'full\n' > "$BB_MOCK_STATE/cli_mode"

  mv "$SKILLS_DIR/go-pikachu" "$SKILLS_DIR/go-pikachu.bak"
  out=$(bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role "$role" 2>&1) && fail "missing go-pikachu passed $role preflight"
  [[ $out == *"required skill 'go-pikachu'"* ]] || fail "wrong missing skill diagnosis: $out"
  mv "$SKILLS_DIR/go-pikachu.bak" "$SKILLS_DIR/go-pikachu"

  mv "$SKILLS_DIR/go-pikachu/references/contract.md" "$TMP/contract.md"
  out=$(bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role "$role" 2>&1) && fail "incompatible go-pikachu passed $role preflight"
  [[ $out == *"lacks the callable shared result.md contract"* ]] || fail "wrong incompatible skill diagnosis: $out"
  mv "$TMP/contract.md" "$SKILLS_DIR/go-pikachu/references/contract.md"
done

mv "$SKILLS_DIR/knock-off" "$SKILLS_DIR/knock-off.bak"
out=$(bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" --role reviewer 2>&1) && fail "missing knock-off passed reviewer preflight"
[[ $out == *"required skill 'knock-off'"* ]] || fail "wrong reviewer diagnosis: $out"
mv "$SKILLS_DIR/knock-off.bak" "$SKILLS_DIR/knock-off"

cp "$CONFIG/prove-it-works/widget.json" "$TMP/widget-policy.json"
printf '{"repository":"bad"}\n' > "$CONFIG/prove-it-works/widget.json"
out=$(bash "$ROOT/bin/fm-prove-it-works.sh" preflight widget --project-dir "$PROJ_DIR" 2>&1) && fail "invalid policy passed preflight"
[[ $out == *"invalid prove-it-works policy"* ]] || fail "wrong invalid policy diagnosis: $out"
cp "$TMP/widget-policy.json" "$CONFIG/prove-it-works/widget.json"
pass "Scenario 2: both preflights enforce the CLI, shared skill contract, supporting skills, timing, and policy"

# --- Scenario 3 & 4 & 5 & 6: Review lifecycle, pipelines, bot findings, rounds, and guards ---
bash "$ROOT/bin/fm-prove-it-works.sh" init piw-1 --project widget --project-dir "$PROJ_DIR" >/dev/null
RESULT="$DATA/piw-1/result.md"
cat > "$RESULT" <<'EOF'
# Widget

## Why

Widget should keep its value.

## How

Preserve input through refresh.

## Evidences

- Widget refresh artifact pending.

## Reviewer verdict

<!-- Reviewer appends one entry per submission. See the review round format in the workflow contract. -->
EOF
PR_URL="https://bitbucket.org/acme/widget/pull-requests/42"

append_verdict() {  # <result> <request-json> <outcome> <stages-or->
  printf '\n### Round %s\n\nFirstmate verdict: %s | rev-1 | %s | %s\n\nIndependent inspection of the submitted widget evidence.\n' \
    "$(jq -r '.generation' <<< "$2")" "$(jq -r '.fingerprint' <<< "$2")" "$3" "$4" >> "$1"
}

piw() { bash "$ROOT/bin/fm-prove-it-works.sh" "$@"; }

req1=$(bash "$ROOT/bin/fm-prove-it-works.sh" request piw-1 --pr-url "$PR_URL" --worktree "$WT" --submission-id sub-1)
[ "$(printf '%s' "$req1" | jq -r '.generation')" = 1 ] || fail "expected generation 1"
[ "$(printf '%s' "$req1" | jq -r '.needs_reviewer_assign')" = true ] || fail "expected needs_reviewer_assign=true"
reviewer_start=$(jq -r '.reviewer_invocation' <<< "$req1")
grep -Fq "$reviewer_start" "$DATA/piw-1/brief.md" || fail "implementer and reviewer starts must use the same path"
[ "$(jq -r '.result_file' <<< "$req1")" = "$RESULT" ] || fail "reviewer must open the shared result"
[ "$(jq -r '.reviewer_contract' <<< "$req1")" = "$ROOT/.agents/skills/prove-it-works/SKILL.md" ] || fail "request must name the authoritative reviewer contract"
[ -f "$(jq -r '.reviewer_contract' <<< "$req1")" ] || fail "reviewer contract must exist at the handed-off path"
snapshot1=$(jq -r '.evidence_snapshot' <<< "$req1")
grep -Fq 'Widget refresh artifact pending' "$snapshot1" || fail "first snapshot must preserve pending evidence"
! grep -q '^## Reviewer verdict' "$snapshot1" || fail "reviewer history leaked into implementation snapshot"
[ ! -w "$snapshot1" ] || fail "implementation snapshot must be read-only"
cmp -s "$BB_MOCK_STATE/pr_body" "$(jq -r '.pr_description_snapshot' <<< "$req1")" || fail "snapshot must preserve exact PR Markdown including final newline"

# Duplicate submission reuses generation 1
req1_dup=$(bash "$ROOT/bin/fm-prove-it-works.sh" request piw-1 --pr-url "$PR_URL" --worktree "$WT" --submission-id sub-1)
[ "$(printf '%s' "$req1_dup" | jq -r '.generation')" = 1 ] || fail "duplicate request must reuse generation 1"
[ "$(printf '%s' "$req1_dup" | jq -r '.reused')" = true ] || fail "duplicate request must set reused=true"

# Author cannot approve own work
! bash "$ROOT/bin/fm-prove-it-works.sh" assign-reviewer piw-1 --reviewer-id piw-1 >/dev/null 2>&1 || fail "author must not be assigned as reviewer"
bash "$ROOT/bin/fm-prove-it-works.sh" assign-reviewer piw-1 --reviewer-id rev-1 >/dev/null
! bash "$ROOT/bin/fm-prove-it-works.sh" verdict piw-1 --generation 1 --reviewer-id piw-1 --outcome pass >/dev/null 2>&1 || fail "author verdict must be refused"

! piw verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome pass >/dev/null 2>&1 || fail "pass must require an appended verdict"
cp "$RESULT" "$TMP/initial-result"
wrong_request=$(jq -c '.fingerprint = "wrong-candidate"' <<< "$req1")
append_verdict "$RESULT" "$wrong_request" pass -
! piw verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome pass >/dev/null 2>&1 || fail "wrong candidate verdict passed"
cp "$TMP/initial-result" "$RESULT"

append_verdict "$RESULT" "$req1" blocked -
v_blk=$(piw verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome blocked)
jq -e '.task_rounds_used == 0' <<< "$v_blk" >/dev/null || fail "blocked must consume 0 rounds"
append_verdict "$RESULT" "$req1" fail acceptance_evidence,pr_body
v_fail=$(piw verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome fail --failed-stages pr_body,acceptance_evidence)
jq -e '.task_rounds_used == 1 and .stage_rounds_used.acceptance_evidence == 1' <<< "$v_fail" >/dev/null || fail "failure must consume one task and failed-stage round"
v_fail_dup=$(piw verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome fail --failed-stages acceptance_evidence,pr_body)
jq -e '.duplicate' <<< "$v_fail_dup" >/dev/null || fail "duplicate verdict must be idempotent"
review_only=$(piw request piw-1 --pr-url "$PR_URL" --worktree "$WT")
jq -e --arg f "$(jq -r '.fingerprint' <<< "$req1")" '.reused and .generation == 1 and .fingerprint == $f' <<< "$review_only" >/dev/null || fail "reviewer append must preserve proof identity"

# A proof-only resubmission advances the generation on the same PR and commit.
awk '{ sub(/artifact pending/, "artifact captured at evidence/widget.png"); print }' "$RESULT" > "$TMP/updated-result"
cp "$TMP/updated-result" "$RESULT"
! piw request piw-1 --pr-url "$PR_URL" --worktree "$WT" --submission-id sub-1 >/dev/null 2>&1 || fail "changed proof reused a prior submission ID"
req2=$(piw request piw-1 --pr-url "$PR_URL" --worktree "$WT" --submission-id sub-2)
jq -e --arg sha "$SRC_SHA" '.generation == 2 and .source_commit == $sha and .reviewer_task_id == "rev-1"' <<< "$req2" >/dev/null || fail "resubmission must retain the candidate commit and reviewer"
[ "$(grep -c '^### Round 1$' "$RESULT")" -eq 2 ] || fail "resubmission discarded reviewer entries"
grep -Fq 'artifact pending' "$snapshot1" || fail "resubmission mutated the first snapshot"

append_verdict "$RESULT" "$req1" pass -
v_stale=$(piw verdict piw-1 --generation 1 --reviewer-id rev-1 --outcome pass)
jq -e '.stale_generation and (.ready | not) and .task_rounds_used == 1' <<< "$v_stale" >/dev/null || fail "stale pass must stay historical"
cp "$RESULT" "$TMP/before-pass"
append_verdict "$RESULT" "$req2" pass -
awk '{ sub(/artifact captured/, "artifact replaced"); print }' "$RESULT" > "$TMP/edited-result"
cp "$TMP/edited-result" "$RESULT"
! piw verdict piw-1 --generation 2 --reviewer-id rev-1 --outcome pass >/dev/null 2>&1 || fail "pass approved proof changed after submission"
cp "$TMP/before-pass" "$RESULT"
append_verdict "$RESULT" "$req2" pass -
piw verdict piw-1 --generation 2 --reviewer-id rev-1 --outcome pass >/dev/null

expect_unready() {  # <expected reason substring> [task-id]
  local result task=${2:-piw-1}
  if result=$(piw check-ready "$task" --worktree "$WT"); then
    fail "unexpected readiness for $task, expected $1"
  fi
  jq -e --arg reason "$1" '.ready == false and any(.unready_reasons[]; contains($reason))' <<< "$result" >/dev/null || fail "missing reason $1 in $result"
  piw status "$task" | jq -e '.ready == false' >/dev/null || fail "read failure left stored readiness true"
}

write_pipeline() {  # <name> <latest outcome>
  jq -cn --arg sha "$SRC_SHA" --arg pattern "$1" --arg result "$2" '
    {values: ([1, 2] | map({build_number: ., target: {type:"pipeline_pullrequest_target", pullrequest:{id:42},
       selector:{type:"pull-requests",pattern:$pattern}, commit:{hash:$sha}},
       state:{name:"COMPLETED",result:{name:(if . == 1 then "SUCCESSFUL" else $result end)}}}))}
  ' > "$BB_MOCK_STATE/pipelines"
}

write_status() {  # <head> <latest state> [description]
  jq -cn --arg sha "$1" --arg state "$2" --arg desc "${3:-}" '
    def link: {commit:{href:("https://api.bitbucket.org/2.0/repositories/acme/widget/commit/" + $sha)}};
    {values:[
      {name:"AI Code Review - Review",key:"cr-42-old",state:"SUCCESSFUL",created_on:"2026-11-01T12:00:00Z",updated_on:"2026-11-01T12:00:01Z",links:link},
      {name:"AI Code Review - Review",key:"cr-42-new",state:$state,description:$desc,created_on:"2026-11-01T12:01:00.123+00:00",updated_on:"2026-11-01T12:02:00.123+00:00",links:link},
      {name:"Pipeline - pullrequests: **",key:"prs:**:main",state:"SUCCESSFUL",links:link}
    ]}
  ' > "$BB_MOCK_STATE/statuses"
}

write_status "$SRC_SHA" SUCCESSFUL
expect_unready 'native PR pipeline pull-requests:** did not pass'
write_pipeline '**' FAILED
expect_unready 'native PR pipeline pull-requests:** did not pass'
write_pipeline '**' SUCCESSFUL
piw watch-pipelines piw-1 --worktree "$WT" >/dev/null

printf 'source:\n  commit: %s\nresult: pass\npipelines[1]{selector,build,uuid,state,result}:\n  "pull-requests:**",2,"{id}",completed,successful\n' "$DEST_SHA" > "$BB_MOCK_STATE/watch_override"
expect_unready 'pr watch returned head'
rm -f "$BB_MOCK_STATE/watch_override"

write_status "$DEST_SHA" SUCCESSFUL
expect_unready 'has not run on'
printf '{"values":[]}\n' > "$BB_MOCK_STATE/statuses"
expect_unready 'has not run on'
write_status "$SRC_SHA" FAILED
expect_unready 'is FAILED'
# A newer update of the same status key is on page two.
jq '.values[1] | .state = "SUCCESSFUL" | .updated_on = "2026-11-01T12:03:00Z" | {values:[.]}' "$BB_MOCK_STATE/statuses" > "$BB_MOCK_STATE/statuses_page_2"
jq '.next = "https://api.bitbucket.org/2.0/repositories/{repo-id}/pullrequests/42/statuses?page=2"' "$BB_MOCK_STATE/statuses" > "$TMP/statuses-page-1"
cp "$TMP/statuses-page-1" "$BB_MOCK_STATE/statuses"
piw check-ready piw-1 --worktree "$WT" >/dev/null
# A failing later status attempt invalidates a previously ready candidate.
write_status "$SRC_SHA" FAILED
expect_unready 'is FAILED'
write_status "$SRC_SHA" SUCCESSFUL
piw check-ready piw-1 --worktree "$WT" >/dev/null
touch "$BB_MOCK_STATE/status_read_failure"
expect_unready 'cannot read AI review status'
rm -f "$BB_MOCK_STATE/status_read_failure"

touch "$BB_MOCK_STATE/comments_read_failure"
expect_unready 'cannot read PR comments'
rm -f "$BB_MOCK_STATE/comments_read_failure"
printf '[{"id":101,"content":{"raw":true}}]\n' > "$BB_MOCK_STATE/comments"
expect_unready 'cannot read PR comments'
cat > "$BB_MOCK_STATE/comments" <<'EOF'
[
  {"id":101,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"Null check missing"},"resolved":false},
  {"id":103,"parent":{"id":100},"user":{"username":"dev"},"content":{"raw":"Wrong thread"}},
  {"id":104,"parent":{"id":101},"user":{"username":"dev"},"deleted":true,"content":{"raw":"Deleted reply"}}
]
EOF
expect_unready 'unresolved AI bot findings: 101'
jq '. + [{id:102,parent:{id:101},user:{username:"dev"},content:{raw:"Guarded by upstream validator"}}]' "$BB_MOCK_STATE/comments" > "$TMP/replied-comments"
cp "$TMP/replied-comments" "$BB_MOCK_STATE/comments"
piw check-ready piw-1 --worktree "$WT" >/dev/null

# A finding fixed silently is disposed by resolving its own thread, with no public reply.
printf '[]\n' > "$BB_MOCK_STATE/comments"
cat > "$BB_MOCK_STATE/comments" <<'EOF'
[
  {"id":110,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"Null check missing"}},
  {"id":111,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"Unused import"}},
  {"id":112,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"Wrong log level"}}
]
EOF
printf '{"110":{"type":"comment_resolution"}}\n' > "$BB_MOCK_STATE/comment_resolutions"
expect_unready 'unresolved AI bot findings: 111,112'
touch "$BB_MOCK_STATE/resolution_read_failure"
expect_unready 'cannot read AI bot finding 111 resolution'
rm -f "$BB_MOCK_STATE/resolution_read_failure"
printf '{"110":{"type":"comment_resolution"},"111":{"type":"comment_resolution"},"112":{"type":"comment_resolution"}}\n' > "$BB_MOCK_STATE/comment_resolutions"
piw check-ready piw-1 --worktree "$WT" >/dev/null || fail 'a natively resolved bot thread must dispose its finding without a reply'
rm -f "$BB_MOCK_STATE/comment_resolutions"
printf '[]\n' > "$BB_MOCK_STATE/comments"

# A presentation correction uses the same reviewer and immutable snapshot path.
correction_id=piw-reviewer-correction
correction_result="$DATA/$correction_id/result.md"
piw init "$correction_id" --project widget --project-dir "$PROJ_DIR" >/dev/null
mkdir -p "$DATA/$correction_id"
cp "$TMP/initial-result" "$correction_result"
cp "$BB_MOCK_STATE/pr_body" "$TMP/pr-body-before-correction"
initial=$(piw request "$correction_id" --pr-url "$PR_URL" --worktree "$WT")
piw assign-reviewer "$correction_id" --reviewer-id rev-1 >/dev/null
append_verdict "$correction_result" "$initial" blocked -
piw verdict "$correction_id" --generation 1 --reviewer-id rev-1 --outcome blocked >/dev/null
proof_note='Updated stale artifact row and Summary heading after inspecting evidence/widget.png on the submitted range.'
correct_evidence() {  # <reviewer> <original generation>
  piw request "$correction_id" --pr-url "$PR_URL" --worktree "$WT" \
    --reviewer-id "$1" --corrects-generation "$2" --correction-note "$proof_note"
}
! correct_evidence rev-1 1 >/dev/null 2>&1 || fail 'an unchanged candidate must not record a correction'
awk '{ sub(/artifact pending/, "artifact verified at evidence/widget.png"); print }' "$correction_result" > "$TMP/corrected-result"
cp "$TMP/corrected-result" "$correction_result"
printf '## Why\nWidget fix\n' > "$BB_MOCK_STATE/pr_body"
! correct_evidence other 1 >/dev/null 2>&1 || fail 'an unassigned reviewer corrected evidence'
printf '%s\n' "$SRC_SHA" > "$BB_MOCK_STATE/pr_dest"
! correct_evidence rev-1 1 >/dev/null 2>&1 || fail 'a reviewer correction accepted a different destination revision'
printf '%s\n' "$DEST_SHA" > "$BB_MOCK_STATE/pr_dest"
corrected=$(correct_evidence rev-1 1)
jq -e --arg src "$SRC_SHA" --arg dest "$DEST_SHA" --arg fp "$(jq -r .fingerprint <<< "$initial")" '
  .generation == 2 and .source_commit == $src and .destination_commit == $dest and
  .reviewer_task_id == "rev-1" and .fingerprint != $fp and (.reused | not)
' <<< "$corrected" >/dev/null || fail 'correction must bind new evidence to the same range and reviewer'
correct_evidence rev-1 1 | jq -e '.generation == 2 and .reused' >/dev/null || fail 'correction replay must reuse the snapshot'
grep -Fq 'artifact pending' "$(jq -r .evidence_snapshot <<< "$initial")" || fail 'correction mutated the original evidence snapshot'
cmp -s "$TMP/pr-body-before-correction" "$(jq -r .pr_description_snapshot <<< "$initial")" || fail 'correction mutated the original description snapshot'
grep -Fq 'artifact verified at evidence/widget.png' "$(jq -r .evidence_snapshot <<< "$corrected")" || fail 'corrected evidence was not captured'
cmp -s "$BB_MOCK_STATE/pr_body" "$(jq -r .pr_description_snapshot <<< "$corrected")" || fail 'corrected description was not captured'
expect_unready 'current generation 2 has no passing verdict' "$correction_id"
append_verdict "$correction_result" "$initial" pass -
! piw verdict "$correction_id" --generation 2 --reviewer-id rev-1 --outcome pass >/dev/null 2>&1 || fail 'old fingerprint approved a corrected candidate'
cp "$TMP/corrected-result" "$correction_result"
append_verdict "$correction_result" "$corrected" pass -
piw verdict "$correction_id" --generation 2 --reviewer-id rev-1 --outcome pass >/dev/null
write_pipeline '**' FAILED
expect_unready 'native PR pipeline pull-requests:** did not pass' "$correction_id"
write_pipeline '**' SUCCESSFUL
write_status "$SRC_SHA" FAILED
expect_unready 'is FAILED' "$correction_id"
write_status "$SRC_SHA" SUCCESSFUL
piw check-ready "$correction_id" --worktree "$WT" >/dev/null
piw status "$correction_id" | jq -e --arg note "$proof_note" '
  .ready and .approved_generation == 2 and .task_rounds_used == 0 and
  [.verdict_history[] | .outcome] == ["blocked", "pass"] and
  .generations["2"].reviewer_correction == {reviewer_id:"rev-1",corrects_generation:1,note:$note}
' >/dev/null || fail 'corrected pass, prior verdict and correction citations must persist without consuming a failure round'
cp "$TMP/pr-body-before-correction" "$BB_MOCK_STATE/pr_body"
expect_unready 'PR description changed after review' "$correction_id"
pass 'Assigned reviewer corrects evidence on the same revisions and passes only the final verified snapshot'

# Direct worker-to-worker delivery + same-message replay after interruption
# The lab is opt-in because the guard requires a known running fleet session.
if [ "${FM_PIW_LIVE_HERDR:-0}" = 1 ]; then
  HERDR_LAB_HELPER=${FM_PIW_HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
  HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name prove-it-works-pikachu)
  export HERDR_LAB_HELPER HERDR_LAB_SESSION
  export FM_HERDR_LAB_STATE_DIR="$TMP/herdr-lab"
  herdr_cleanup() {
    local rc=$?
    if [ -f "$FM_HERDR_LAB_STATE_DIR/$HERDR_LAB_SESSION.fleet-state.json" ] || [ "${LAB_PROVISIONED:-0}" = 1 ]; then
      "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || rc=1
    fi
    rm -rf -- "$TMP"
    exit "$rc"
  }
  trap herdr_cleanup EXIT
  "$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" >/dev/null
  LAB_PROVISIONED=1
  LAB_WORKSPACE=$("$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" workspace create --cwd "$TMP" --label 'Proof review fixture' --no-focus | jq -er '.result.workspace.workspace_id')
  LAB_AUTHOR_PANE=$("$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" tab create --workspace "$LAB_WORKSPACE" --cwd "$TMP" --label Implementer --no-focus | jq -er '.result.root_pane.pane_id')
  LAB_REVIEWER_PANE=$("$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" tab create --workspace "$LAB_WORKSPACE" --cwd "$TMP" --label Reviewer --no-focus | jq -er '.result.root_pane.pane_id')
  [ "$LAB_AUTHOR_PANE" != "$LAB_REVIEWER_PANE" ] || fail "guarded lab must give workers distinct endpoints"
  cat > "$MOCK_BIN/guarded-herdr" <<'EOF'
#!/usr/bin/env bash
set -eu
args=("$@")
count=${#args[@]}
[ "$count" -ge 3 ] && [ "${args[count-2]}" = --session ] && [ "${args[count-1]}" = "$HERDR_LAB_SESSION" ] || exit 1
exec "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]:0:count-2}"
EOF
  chmod +x "$MOCK_BIN/guarded-herdr"
  export FM_BACKEND_HERDR_BIN="$MOCK_BIN/guarded-herdr"
  export FM_BACKEND_HERDR_CLIENT_SESSION="$HERDR_LAB_SESSION"
  mkdir -p "$STATE/piw-1.inbox" "$STATE/rev-1.inbox"
  printf 'kind=ship\nproject=%s\nworktree=%s\nharness=codex\nbackend=herdr\nwindow=%s:%s\nherdr_session=%s\nherdr_pane_id=%s\n' \
    "$PROJ_DIR" "$WT" "$HERDR_LAB_SESSION" "$LAB_AUTHOR_PANE" "$HERDR_LAB_SESSION" "$LAB_AUTHOR_PANE" > "$STATE/piw-1.meta"
  printf 'kind=scout\nproject=%s\nworktree=%s\nharness=codex\nbackend=herdr\nwindow=%s:%s\nherdr_session=%s\nherdr_pane_id=%s\n' \
    "$PROJ_DIR" "$TMP/rev-wt" "$HERDR_LAB_SESSION" "$LAB_REVIEWER_PANE" "$HERDR_LAB_SESSION" "$LAB_REVIEWER_PANE" > "$STATE/rev-1.meta"
  chmod 600 "$STATE/piw-1.meta" "$STATE/rev-1.meta"

  ! FM_PIW_DELIVER_DRY_FAIL=1 bash "$ROOT/bin/fm-prove-it-works.sh" deliver piw-1 --direction to-implementer --generation 1 --message "Finding F1: guard null" >/dev/null 2>&1 || fail "simulated delivery failure must exit non-zero"
  rec_out=$(bash "$ROOT/bin/fm-prove-it-works.sh" reconcile piw-1)
  [ "$(printf '%s' "$rec_out" | jq -r '.reconciled')" = true ] || fail "reconcile must report reconciled=true"
  grep -q 'Finding F1: guard null' "$STATE/piw-1.inbox"/*.msg || fail "reconciled message must land in implementer inbox"

  del_rev=$(bash "$ROOT/bin/fm-prove-it-works.sh" deliver piw-1 --direction to-reviewer --generation 2 --message "Resubmission gen 2")
  [ "$(printf '%s' "$del_rev" | jq -r '.delivered')" = true ] || fail "direct delivery to reviewer must succeed"
  grep -q 'Resubmission gen 2' "$STATE/rev-1.inbox"/*.msg || fail "resubmission must land in reviewer inbox"

  replayed=$(piw deliver piw-1 --direction to-reviewer --generation 2 --message 'Resubmission gen 2')
  jq -e '.delivered and .replayed' <<< "$replayed" >/dev/null || fail "request replay must return existing delivery"
  [ "$(find "$STATE/rev-1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')" -eq 1 ] || fail "replay duplicated the reviewer message"
  piw status piw-1 | jq -e '.task_rounds_used == 1 and (.delivery_history | length) == 2' >/dev/null || fail "delivery replay altered round or delivery history"
  pass "Scenario 8: guarded Herdr lab direct worker-to-worker delivery and same-message replay work"
fi

printf '%s\n' "$SRC_SHA" > "$BB_MOCK_STATE/destination_after_status"
expect_unready 'PR destination commit moved'
rm -f "$BB_MOCK_STATE/destination_after_status"
printf '%s\n' "$DEST_SHA" > "$BB_MOCK_STATE/pr_dest"
piw check-ready piw-1 --worktree "$WT" >/dev/null
printf 'Edited description\n' > "$BB_MOCK_STATE/pr_body"
expect_unready 'PR description changed after review'
printf '## Summary\nWidget fix\n' > "$BB_MOCK_STATE/pr_body"
cp "$RESULT" "$TMP/accepted-result"
awk '{ sub(/artifact captured/, "artifact replaced"); print }' "$TMP/accepted-result" > "$RESULT"
expect_unready 'submitted implementation evidence is missing or changed'
awk '{ sub(/Independent inspection/, "Changed reviewer history"); print }' "$TMP/accepted-result" > "$RESULT"
expect_unready 'reviewer history changed'
! piw request piw-1 --pr-url "$PR_URL" --worktree "$WT" >/dev/null 2>&1 || fail "resubmission changed reviewer history"
cp "$TMP/accepted-result" "$RESULT"
touch "$BB_MOCK_STATE/short_commits"
piw check-ready piw-1 >/dev/null
rm -f "$BB_MOCK_STATE/short_commits"
pass "Scenarios 3–6: exact generation, review history, latest pipeline and AI status, bot threads, and final recheck"

# --- Scenario 9: AI review evidence, one durable request per revision, and the reuse boundary ---
jq '.ai_review.informational_markers = ["Starting a code review", "## Walkthrough", "## Review Update"]
  | .ai_review.resolution_markers = ["Resolved as of commit"]
  | .ai_review.reconcile_markers = ["Reconcile only:", "· 0m"]' "$TMP/widget-policy.json" > "$CONFIG/prove-it-works/widget-ai.json"
mkdir -p "$DATA/piw-ai" "$DATA/piw-ai-wait"
cp "$TMP/initial-result" "$DATA/piw-ai/result.md"
cp "$TMP/initial-result" "$DATA/piw-ai-wait/result.md"
piw init piw-ai --project widget-ai --project-dir "$PROJ_DIR" >/dev/null
ai_req=$(piw request piw-ai --pr-url "$PR_URL" --worktree "$WT")
piw assign-reviewer piw-ai --reviewer-id rev-1 >/dev/null
append_verdict "$DATA/piw-ai/result.md" "$ai_req" pass -
piw verdict piw-ai --generation 1 --reviewer-id rev-1 --outcome pass >/dev/null
printf '[]\n' > "$BB_MOCK_STATE/comments"
write_status "$SRC_SHA" SUCCESSFUL
piw check-ready piw-ai --worktree "$WT" >/dev/null || fail "a real AI review status must satisfy readiness"
write_status "$SRC_SHA" SUCCESSFUL 'Code review completed · 0m'
expect_unready 'is reconcile-only' piw-ai
write_status "$SRC_SHA" SUCCESSFUL 'Code review completed · 3 findings · 21m'
piw check-ready piw-ai --worktree "$WT" >/dev/null || fail "a real AI review status must satisfy readiness"

# The project policy declares which bot events are informational, so only real findings block.
cat > "$BB_MOCK_STATE/comments" <<'EOF'
[
  {"id":201,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"🔍 Starting a code review of this PR (job 553)"},"resolved":false},
  {"id":202,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"## Walkthrough\n\nLayout rebuilt."},"resolved":false},
  {"id":203,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"## Review Update\n\nReconcile only: last review finished 4 min ago"},"resolved":false}
]
EOF
piw check-ready piw-ai --worktree "$WT" >/dev/null || fail "informational bot events must not block readiness"
jq '. + [{"id":204,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"🟡 **Should fix**: guard the null"},"resolved":false}]' "$BB_MOCK_STATE/comments" > "$TMP/ai-comments"
cp "$TMP/ai-comments" "$BB_MOCK_STATE/comments"
expect_unready 'unresolved AI bot findings: 204' piw-ai
jq --arg sha "$(printf '%s' "$SRC_SHA" | cut -c1-12)" '. + [{"id":205,"parent":{"id":204},"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":("Resolved as of commit " + $sha)}}]' "$BB_MOCK_STATE/comments" > "$TMP/ai-comments"
cp "$TMP/ai-comments" "$BB_MOCK_STATE/comments"
piw check-ready piw-ai --worktree "$WT" >/dev/null || fail "a resolution notice naming the frozen head must dispose its finding"
jq '. + [{"id":206,"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"🟡 **Should fix**: another guard"},"resolved":false}, {"id":207,"parent":{"id":206},"user":{"uuid":"{67051a32-8804-4488-8504-e048a2adaaa1}"},"content":{"raw":"Resolved as of commit deadbeefcafe"}}]' "$BB_MOCK_STATE/comments" > "$TMP/ai-comments"
cp "$TMP/ai-comments" "$BB_MOCK_STATE/comments"
expect_unready 'unresolved AI bot findings: 206' piw-ai
printf '[]\n' > "$BB_MOCK_STATE/comments"

# One documented request per revision, kept durably with a bounded wait and no worker polling.
piw init piw-ai-wait --project widget-ai --project-dir "$PROJ_DIR" >/dev/null
wait_req=$(piw request piw-ai-wait --pr-url "$PR_URL" --worktree "$WT")
piw assign-reviewer piw-ai-wait --reviewer-id rev-1 >/dev/null
append_verdict "$DATA/piw-ai-wait/result.md" "$wait_req" pass -
piw verdict piw-ai-wait --generation 1 --reviewer-id rev-1 --outcome pass >/dev/null
printf '{"values":[]}\n' > "$BB_MOCK_STATE/statuses"
no_status=$(piw ai-review piw-ai-wait || true)
jq -e '.status == "not_requested" and (.satisfied | not)' <<< "$no_status" >/dev/null || fail "a missing AI status must report not_requested: $no_status"
! piw check-ready piw-ai-wait --worktree "$WT" >/dev/null 2>&1 || fail "readiness must not pass without review evidence"
asked=$(piw ai-review piw-ai-wait --requested-with comment-777 || true)
jq -e '.status == "waiting" and .deadline != null' <<< "$asked" >/dev/null || fail "one documented request must start a bounded wait: $asked"
wait_deadline=$(jq -r '.deadline' <<< "$asked")
again=$(piw ai-review piw-ai-wait || true)
jq -e --arg d "$wait_deadline" '.status == "waiting" and .deadline == $d' <<< "$again" >/dev/null || fail "rechecking must not duplicate or restart the wait: $again"
piw status piw-ai-wait | jq -e --arg sha "$SRC_SHA" '.ai_reviews[$sha] | .deadline_epoch != null and .request_evidence == "comment-777"' >/dev/null || fail "the request and its deadline must survive the process"
! piw ai-review piw-ai-wait --requested-with comment-888 >/dev/null 2>&1 || fail "a second documented request for one revision must be refused"
# Age the durable request rather than sleeping out the wait.
jq --arg sha "$SRC_SHA" '.ai_reviews[$sha].requested_at = "2026-11-01T00:00:00Z"' "$STATE/piw-ai-wait.piw-review.json" > "$TMP/aged-wait"
mv "$TMP/aged-wait" "$STATE/piw-ai-wait.piw-review.json"
stuck=$(piw ai-review piw-ai-wait || true)
jq -e '.status == "externally_blocked" and (.reason | contains("externally blocked since"))' <<< "$stuck" >/dev/null || fail "an expired wait must report externally blocked: $stuck"
expect_unready 'externally blocked since' piw-ai-wait
write_status "$SRC_SHA" SUCCESSFUL 'Code review completed · 0 findings · 2m'
obs=$(piw ai-review piw-ai-wait)
jq -e '.status == "observed" and .satisfied' <<< "$obs" >/dev/null || fail "an exact-revision review must satisfy the gate: $obs"
piw status piw-ai-wait | jq -e --arg sha "$SRC_SHA" '.ai_reviews[$sha].status == "observed"' >/dev/null || fail "observed review evidence must persist"

# A reconcile-only success is never an exact-revision review, and a substitute needs recorded authority.
printf '{"values":[]}\n' > "$BB_MOCK_STATE/statuses"
printf 'Independent reviewer trace for the frozen artifact\n' > "$TMP/ai-evidence.md"
! piw ai-review-substitute piw-ai --generation 1 --reviewer-id other --authority 'captain-approved' --range "$DEST_SHA..$SRC_SHA" --evidence "$TMP/ai-evidence.md" --worktree "$WT" >/dev/null 2>&1 || fail "an unassigned reviewer cannot substitute"
! piw ai-review-substitute piw-ai --generation 1 --reviewer-id rev-1 --authority 'captain-approved' --range "$DEST_SHA..$SRC_SHA" --evidence "$TMP/absent-evidence.md" --worktree "$WT" >/dev/null 2>&1 || fail "a substitution needs recorded evidence"
! piw ai-review-substitute piw-ai --generation 1 --reviewer-id rev-1 --authority 'captain-approved' --range "$DEST_SHA..$DEST_SHA" --evidence "$TMP/ai-evidence.md" --worktree "$WT" >/dev/null 2>&1 || fail "a substitution must name the exact reviewed revision"
sub=$(piw ai-review-substitute piw-ai --generation 1 --reviewer-id rev-1 --authority 'captain-approved' --range "$DEST_SHA..$SRC_SHA" --evidence "$TMP/ai-evidence.md" --worktree "$WT")
jq -e '.status == "substituted" and .satisfied' <<< "$sub" >/dev/null || fail "a recorded substitution must satisfy the review gate: $sub"
piw check-ready piw-ai --worktree "$WT" >/dev/null || fail "readiness must accept a recorded substitution"
piw status piw-ai | jq -e --arg sha "$SRC_SHA" '.ai_reviews[$sha].substitution.evidence_sha256 != null' >/dev/null || fail "a substitution must keep an immutable evidence trace"

# Readiness reasons follow the current generation instead of the one that produced them.
awk '{ sub(/artifact pending/, "artifact captured at evidence/ai-2.png"); print }' "$DATA/piw-ai/result.md" > "$TMP/ai-result2"
cp "$TMP/ai-result2" "$DATA/piw-ai/result.md"
ai_req2=$(piw request piw-ai --pr-url "$PR_URL" --worktree "$WT")
piw status piw-ai | jq -e '.unready_reasons == ["current generation 2 is pending review"]' >/dev/null || fail "a new generation must refresh the stored readiness reason"
piw status piw-ai | jq -e --arg sha "$SRC_SHA" '.ai_reviews | has($sha)' >/dev/null || fail "an unchanged revision must keep its one review record"
append_verdict "$DATA/piw-ai/result.md" "$ai_req2" fail ci_bot_findings
piw verdict piw-ai --generation 2 --reviewer-id rev-1 --outcome fail --failed-stages ci_bot_findings >/dev/null
piw status piw-ai | jq -e '.unready_reasons == ["current generation 2 failed review"]' >/dev/null || fail "a failed generation must refresh the stored readiness reason"
printf '[]\n' > "$BB_MOCK_STATE/comments"
write_status "$SRC_SHA" SUCCESSFUL
pass "Scenario 9: exact-revision AI review evidence, durable per-revision wait, and recorded substitution boundaries"

# Existing AI completion variants still use their own signals and require bot dispositions.
for signal in pipeline_selector comment_marker; do
  legacy_id="piw-$signal"
  mkdir -p "$DATA/$legacy_id"
  cp "$TMP/initial-result" "$DATA/$legacy_id/result.md"
  jq --arg kind "$signal" '.required_selectors = ["**"]
    | .ai_review.completion_signal = (if $kind == "pipeline_selector"
      then {type: $kind, selector: "ai-review"}
      else {type: $kind, marker: "Review complete"} end)' "$TMP/widget-policy.json" > "$CONFIG/prove-it-works/widget.json"
  piw init "$legacy_id" --project widget --project-dir "$PROJ_DIR" >/dev/null
  legacy_req=$(piw request "$legacy_id" --pr-url "$PR_URL" --worktree "$WT")
  piw assign-reviewer "$legacy_id" --reviewer-id rev-1 >/dev/null
  append_verdict "$DATA/$legacy_id/result.md" "$legacy_req" pass -
  piw verdict "$legacy_id" --generation 1 --reviewer-id rev-1 --outcome pass >/dev/null
  if out=$(piw check-ready "$legacy_id" --worktree "$WT"); then fail "$signal completion passed without its signal"; fi
  case "$signal" in
    pipeline_selector)
      jq -e 'any(.unready_reasons[]; contains("ai-review"))' <<< "$out" >/dev/null || fail "missing legacy pipeline reason"
      jq '.values += [(.values[0] | .target.selector.pattern = "ai-review")]' "$BB_MOCK_STATE/pipelines" > "$TMP/legacy-pipelines"
      cp "$TMP/legacy-pipelines" "$BB_MOCK_STATE/pipelines" ;;
    comment_marker)
      jq -e 'any(.unready_reasons[]; contains("completion marker"))' <<< "$out" >/dev/null || fail "missing legacy marker reason"
      jq '. + [{id:105,user:{uuid:"{67051a32-8804-4488-8504-e048a2adaaa1}"},content:{raw:"Review complete"}}]' "$BB_MOCK_STATE/comments" > "$TMP/legacy-comments"
      cp "$TMP/legacy-comments" "$BB_MOCK_STATE/comments" ;;
  esac
  piw check-ready "$legacy_id" --worktree "$WT" >/dev/null
done
pass "Legacy pipeline and comment-marker completion policies still gate readiness"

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
