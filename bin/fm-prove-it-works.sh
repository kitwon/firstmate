#!/usr/bin/env bash
# Single owner of prove-it-works preflight, review-request binding,
# independent verdict recording, AI review evidence, round accounting, and readiness
# verification.
#
# Usage:
#   fm-prove-it-works.sh preflight <project> --project-dir <dir> [--role <implementer|reviewer>] [--checklist-timing <after_request|pre_request>]
#   fm-prove-it-works.sh init <task-id> --project <project> --project-dir <dir> [--checklist-timing <after_request|pre_request>]
#   fm-prove-it-works.sh request <task-id> --pr-url <url> --worktree <dir> [--submission-id <id>]
#     Reviewer correction: --reviewer-id <id> --corrects-generation <N> --correction-note <changes and evidence citations>
#     Use the current generation and retain its revisions, branches, intent and policy. Review the returned snapshot before recording a verdict.
#   fm-prove-it-works.sh assign-reviewer <task-id> --reviewer-id <reviewer-id>
#   fm-prove-it-works.sh deliver <task-id> --direction <to-reviewer|to-implementer> --generation <N> [--message <text> | --message-file <path>]
#   fm-prove-it-works.sh reconcile <task-id>
#   fm-prove-it-works.sh verdict <task-id> --generation <N> --reviewer-id <reviewer-id> --outcome <pass|fail|blocked|inconclusive> [--failed-stages <s1,s2,...>]
#   fm-prove-it-works.sh ai-review <task-id> [--generation <N>] [--requested-with <evidence>]
#   fm-prove-it-works.sh ai-review-substitute <task-id> --generation <N> --reviewer-id <reviewer-id> --authority <text> --range <base>..<head> --evidence <path> --worktree <dir>
#   fm-prove-it-works.sh watch-pipelines <task-id> [--generation <N>] [--worktree <dir>]
#   fm-prove-it-works.sh check-ready <task-id> [--worktree <dir>]
#   fm-prove-it-works.sh status <task-id>
#
# Start both roles with /go-pikachu "<absolute result_file>". The request returns
# the shared path, generation, fingerprint and read-only evidence_snapshot.
# Pass reviewer_contract to the reviewer, which must read it before judging.
# The implementer writes Why, How and Evidences; the assigned reviewer may
# correct verified presentation under the prove-it-works skill's correction rule.
# The reviewer appends one entry under Reviewer verdict before calling verdict.
# Start the entry with these two lines:
#   ### Round <N>
#   Firstmate verdict: <fingerprint> | <reviewer-id> | <outcome> | <sorted failed stages or ->
# Add findings citing the snapshot and reviewed revisions. Use commas without
# spaces between failed stages. Preserve the existing reviewer section unchanged.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-prove-it-works-lib.sh
. "$SCRIPT_DIR/fm-prove-it-works-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"

usage() {
  sed -n '2,/^set -eu$/{ /^set -eu$/d; p; }' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

PIW_LOCK=
PIW_LOCK_HELD=0
PIW_TMP=
PIW_RESULT_DIR=
piw_cleanup() {
  local rc=$?
  [ -z "$PIW_TMP" ] || rm -f -- "$PIW_TMP" 2>/dev/null || true
  [ -z "$PIW_RESULT_DIR" ] || rm -rf -- "$PIW_RESULT_DIR"
  if [ "$PIW_LOCK_HELD" = 1 ]; then
    PIW_LOCK_HELD=0
    fm_lock_release "$PIW_LOCK" || true
  fi
  return "$rc"
}
trap piw_cleanup EXIT

piw_acquire_lock() {  # <task-id>
  mkdir -p "$STATE"
  PIW_LOCK="$STATE/.piw-review-$1.lock"
  fm_lock_acquire_wait "$PIW_LOCK" || exit 1
  PIW_LOCK_HELD=1
}

piw_write_state() {  # <state-file> <json>
  local target=$1 json=$2
  PIW_TMP=$(mktemp "$STATE/.piw-state.XXXXXX") || return 1
  printf '%s\n' "$json" > "$PIW_TMP" || return 1
  mv -f -- "$PIW_TMP" "$target" || return 1
  PIW_TMP=
}

piw_resolve_pr_commit() {  # <PR JSON> <source|destination> [local checkout]
  local pr=$1 side=$2 wt=${3:-} h repo commit resolved
  h=$(jq -er --arg side "$side" '.[$side].commit.hash | strings' <<< "$pr") || return 1
  if fm_pr_head_valid "$h"; then
    printf '%s\n' "$h"
    return 0
  fi
  [[ "$h" =~ ^[0-9a-f]{7,39}$ ]] || return 1
  repo=$(jq -er --arg side "$side" --arg fallback "$FM_PR_PATH" '.[$side].repository.full_name // $fallback | strings' <<< "$pr") || return 1
  [[ "$repo" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || return 1
  if [ -z "$wt" ] || ! resolved=$(git -C "$wt" rev-parse --verify --quiet "${h}^{commit}" 2>/dev/null); then
    commit=$(bitbucket-axi api "/repositories/$repo/commit/$h" --json) || return 1
    resolved=$(jq -er '.hash | strings' <<< "$commit") || return 1
  fi
  fm_pr_head_valid "$resolved" && [[ "$resolved" == "$h"* ]] || return 1
  printf '%s\n' "$resolved"
}

# The native watch confirms the latest attempt on this PR and follows moved heads.
# Require its successful TOON result to name the exact frozen head and selector.
piw_watch_and_verify_selector() {  # <pr-num> <repo> <selector> <frozen-src> <timeout-secs>
  local pr_num=$1 repo=$2 sel=$3 frozen_src=$4 timeout_secs=$5 watch_out quoted ret_sha
  local native_sel=$sel
  case "$sel" in
    default|branch:*|custom:*|pull-requests:*) ;;
    *)
      if ! native_sel=$(fm_piw_resolve_pipeline_selector "$repo" "$pr_num" "$frozen_src" "$sel"); then
        printf 'cannot uniquely resolve native PR pipeline selector %s on %s\n' "$sel" "$frozen_src"
        return 1
      fi ;;
  esac
  if ! watch_out=$(fm_run_timed "$((timeout_secs + 5))" bitbucket-axi pr watch "$pr_num" \
      --selector "$native_sel" -R "$repo" --timeout "$timeout_secs" 2>/dev/null); then
    printf 'native PR pipeline %s did not pass on %s\n' "$native_sel" "$frozen_src"
    return 1
  fi
  ret_sha=$(awk '/^source:$/ { source = 1; next }
    /^[^[:blank:]]/ { source = 0 }
    source && $1 == "commit:" { print $2 }' <<< "$watch_out")
  if [ "$ret_sha" != "$frozen_src" ]; then
    printf 'pr watch returned head %s, expected %s for selector %s\n' "${ret_sha:-none}" "$frozen_src" "$native_sel"
    return 1
  fi
  quoted=$(jq -cn --arg sel "$native_sel" '$sel')
  if ! awk -v plain="$native_sel" -v quoted="$quoted" '
    /^result: pass$/ { pass++ }
    /^pipelines\[1\]\{selector,build,uuid,state,result\}:$/ {
      if (getline != 1) exit 1
      sub(/^[[:blank:]]+/, "")
      if ((index($0, plain ",") == 1 || index($0, quoted ",") == 1) && /,completed,successful$/) row++
    }
    END { if (pass != 1 || row != 1) exit 1 }
  ' <<< "$watch_out"; then
    printf 'pr watch did not confirm successful selector %s on %s\n' "$native_sel" "$frozen_src"
    return 1
  fi
}

piw_watch_pipelines() {  # <policy-json> <frozen-src> (PR URL already parsed)
  local selectors sel timeout result=0
  selectors=$(jq -r '[.required_selectors[], (.ai_review.completion_signal | select(.type == "pipeline_selector").selector)] | unique[]' <<< "$1") || return 1
  timeout=$(jq -r '.timeouts.pipeline_register_seconds' <<< "$1") || return 1
  while IFS= read -r sel; do
    [ -n "$sel" ] || continue
    piw_watch_and_verify_selector "$FM_PR_NUMBER" "$FM_PR_PATH" "$sel" "$2" "$timeout" || result=1
  done <<< "$selectors"
  return "$result"
}

# Split one read of the shared result into byte-exact implementation and history files.
piw_capture_result() {  # <result.md>
  local file=$1 proof_bytes
  [ -n "$PIW_RESULT_DIR" ] || PIW_RESULT_DIR=$(mktemp -d "$STATE/.piw-result.XXXXXX") || return 1
  cp -- "$file" "$PIW_RESULT_DIR/result" || return 1
  proof_bytes=$(LC_ALL=C awk '
    /^## Why$/ { if (section != 0 || verdicts) exit 1; section = 1 }
    /^## How$/ { if (section != 1 || verdicts) exit 1; section = 2 }
    /^## Evidences$/ { if (section != 2 || verdicts) exit 1; section = 3 }
    /^## Reviewer verdict$/ {
      if (section != 3 || verdicts++) exit 1
      print bytes + 0
    }
    !verdicts { bytes += length($0) + 1 }
    END { if (verdicts != 1) exit 1 }
  ' "$PIW_RESULT_DIR/result") || return 1
  head -c "$proof_bytes" "$PIW_RESULT_DIR/result" > "$PIW_RESULT_DIR/proof" &&
    tail -c "+$((proof_bytes + 1))" "$PIW_RESULT_DIR/result" > "$PIW_RESULT_DIR/history"
}

piw_recorded_history_intact() {  # <state-json>
  local state=$1 bytes sha live_sha
  bytes=$(jq -r '.verdict_history[-1].history_bytes // 0' <<< "$state") || return 1
  [ "$bytes" -gt 0 ] || return 0
  sha=$(jq -r '.verdict_history[-1].history_sha256' <<< "$state") || return 1
  head -c "$bytes" "$PIW_RESULT_DIR/history" > "$PIW_RESULT_DIR/recorded" || return 1
  live_sha=$(fm_piw_sha256_file "$PIW_RESULT_DIR/recorded") || return 1
  [ "$live_sha" = "$sha" ]
}

piw_pr_body() {  # <raw-pr-json>
  jq -ce '{description, rendered: (.rendered.description.html // null)} | select(.description | type == "string")' <<< "$1"
}

piw_request_receipt() {  # <state-json> <generation> <result.md> <reused>
  jq -c --arg gen "$2" --arg result "$3" --argjson reused "$4" \
    --arg contract "$FM_ROOT/.agents/skills/prove-it-works/SKILL.md" '
    .reviewer_task_id as $reviewer
    | .generations[$gen]
    | {generation, fingerprint, pr_url, source_commit, destination_commit,
       result_file: $result, evidence_snapshot,
       pr_description_snapshot: (.snapshot_dir + "/pr-body.md"),
       reviewer_invocation: ("/go-pikachu " + ($result | @json)),
       reviewer_contract: $contract,
       reviewer_task_id: $reviewer, needs_reviewer_assign: ($reviewer == ""), reused: $reused}
  ' <<< "$1"
}

piw_send_saved_delivery() {  # <target-id> <message>
  local target_id=$1 msg=$2
  [ "${FM_PIW_DELIVER_DRY_FAIL:-0}" != 1 ] || return 1
  FM_SEND_IDEMPOTENT=1 FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-send.sh" "fm-$target_id" "$msg" >/dev/null
}

cmd=${1:-}
case "$cmd" in '' ) usage; exit 1 ;; -h|--help|help) usage; exit 0 ;; esac
shift

case "$cmd" in
  -h|--help)
    usage
    exit 0
    ;;
  preflight)
    project=${1:-}
    [ -n "$project" ] || { usage; exit 1; }
    shift
    project_dir=
    role=implementer
    checklist=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --project-dir) project_dir=${2:-}; shift 2 ;;
        --role) role=${2:-}; shift 2 ;;
        --checklist-timing) checklist=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    [ -n "$project_dir" ] || { echo "error: --project-dir is required" >&2; exit 1; }
    fm_piw_preflight "$FM_ROOT" "$FM_HOME" "$CONFIG" "$project" "$project_dir" "$role" "$checklist"
    ;;
  init)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    project=
    project_dir=
    checklist=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --project) project=${2:-}; shift 2 ;;
        --project-dir) project_dir=${2:-}; shift 2 ;;
        --checklist-timing) checklist=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    [ -n "$project" ] || { echo "error: --project is required" >&2; exit 1; }
    policy_file=$(fm_piw_policy_path "$CONFIG" "$project")
    policy_json=$(fm_piw_policy_read_normalized "$policy_file" "$project_dir" "$checklist") || exit 1
    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    if [ -f "$state_file" ]; then
      jq -ce --arg project "$project" --argjson policy "$policy_json" 'select(.project == $project and .policy == $policy)' "$state_file" || {
        echo "error: '$id' already has a review record with a different project or policy" >&2
        exit 1
      }
      exit 0
    fi
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    init_json=$(jq -cn \
      --arg id "$id" \
      --arg project "$project" \
      --arg project_dir "$project_dir" \
      --arg now "$now" \
      --argjson policy "$policy_json" '
      {
        schema: "fm-piw-review.v1",
        task_id: $id,
        author_task_id: $id,
        project: $project,
        project_dir: $project_dir,
        policy: $policy,
        reviewer_task_id: "",
        pending_delivery: null,
        delivery_history: [],
        current_generation: 0,
        approved_generation: null,
        ready: false,
        escalated: false,
        escalation_reason: "",
        task_rounds_used: 0,
        stage_rounds_used: {
          intent_scope: 0,
          acceptance_evidence: 0,
          ci_bot_findings: 0,
          pr_body: 0
        },
        generations: {},
        ai_reviews: {},
        verdict_history: [],
        historical_verdicts: [],
        updated_at: $now
      }')
    piw_write_state "$state_file" "$init_json"
    printf '%s\n' "$init_json"
    ;;
  request)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    pr_url=
    wt=
    submission_id=
    reviewer_id=
    corrects_generation=
    correction_note=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --pr-url) pr_url=${2:-}; shift 2 ;;
        --worktree) wt=${2:-}; shift 2 ;;
        --submission-id) submission_id=${2:-}; shift 2 ;;
        --reviewer-id) reviewer_id=${2:-}; shift 2 ;;
        --corrects-generation) corrects_generation=${2:-}; shift 2 ;;
        --correction-note) correction_note=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    [ -n "$pr_url" ] || { echo "error: --pr-url is required" >&2; exit 1; }
    [ -n "$wt" ] && [ -d "$wt" ] || { echo "error: --worktree must be an existing directory" >&2; exit 1; }
    fm_pr_url_parse "$pr_url" || { echo "error: invalid PR URL '$pr_url'" >&2; exit 1; }
    [ "$FM_PR_PROVIDER" = bitbucket ] || { echo "error: prove-it-works supports Bitbucket Cloud PR URLs only (got '$FM_PR_PROVIDER')" >&2; exit 1; }

    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id' ($state_file)" >&2; exit 1; }
    state_json=$(cat "$state_file")
    policy_repo=$(printf '%s' "$state_json" | jq -r '.policy.repository')
    policy_dest=$(printf '%s' "$state_json" | jq -r '.policy.destination')
    [ "$FM_PR_PATH" = "$policy_repo" ] || {
      echo "error: PR repository '$FM_PR_PATH' does not match policy repository '$policy_repo'" >&2
      exit 1
    }
    if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
      echo "error: worktree $wt is not clean; commit or clean changes before requesting review" >&2
      exit 1
    fi
    local_head=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null) || {
      echo "error: cannot resolve HEAD in $wt" >&2
      exit 1
    }
    pr_raw=$(bitbucket-axi api "/repositories/$FM_PR_PATH/pullrequests/$FM_PR_NUMBER" --json 2>/dev/null) || {
      echo "error: failed to read PR $pr_url via bitbucket-axi api --json" >&2
      exit 1
    }
    pr_state=$(printf '%s' "$pr_raw" | jq -r '.state // ""')
    [ "$pr_state" = OPEN ] || {
      echo "error: PR $pr_url is not OPEN (state=$pr_state)" >&2
      exit 1
    }
    pr_src_branch=$(printf '%s' "$pr_raw" | jq -r '.source.branch.name // ""')
    pr_dest_branch=$(printf '%s' "$pr_raw" | jq -r '.destination.branch.name // ""')
    [ "$pr_dest_branch" = "$policy_dest" ] || {
      echo "error: PR destination '$pr_dest_branch' does not match policy destination '$policy_dest'" >&2
      exit 1
    }
    pr_src_full=$(piw_resolve_pr_commit "$pr_raw" source "$wt") || {
      echo "error: cannot resolve remote PR source commit on $pr_url" >&2
      exit 1
    }
    [ "$local_head" = "$pr_src_full" ] || {
      echo "error: clean local HEAD ($local_head) does not match remote PR source ($pr_src_full); push before requesting review" >&2
      exit 1
    }
    pr_dest_full=$(piw_resolve_pr_commit "$pr_raw" destination "$wt") || {
      echo "error: cannot resolve remote PR destination commit on $pr_url" >&2
      exit 1
    }
    pr_body=$(piw_pr_body "$pr_raw") || {
      echo "error: missing PR description in Bitbucket response" >&2
      exit 1
    }
    result_file="$DATA/$id/result.md"
    if ! piw_capture_result "$result_file" || ! piw_recorded_history_intact "$state_json"; then
      echo "error: $result_file must contain the shared Pikachu sections and preserve recorded reviewer history" >&2
      exit 1
    fi
    result_sha=$(fm_piw_sha256_file "$PIW_RESULT_DIR/proof")
    pr_body_sha=$(fm_piw_sha256_text "$pr_body")
    policy_sha=$(fm_piw_sha256_text "$(jq -c '.policy' <<< "$state_json")")
    brief_file="$DATA/$id/brief.md"
    intent_sha=
    [ ! -f "$brief_file" ] || intent_sha=$(fm_piw_sha256_file "$brief_file")
    fingerprint=$(fm_piw_sha256_text "$FM_PR_URL:$pr_src_branch:$pr_src_full:$pr_dest_branch:$pr_dest_full:$pr_body_sha:$result_sha:$intent_sha:$policy_sha")

    cur_gen=$(jq -r '.current_generation' <<< "$state_json")
    cur_fp=$(jq -r --arg g "$cur_gen" '.generations[$g].fingerprint // ""' <<< "$state_json")
    if [ "$cur_gen" -gt 0 ] && [ "$(jq -r --arg g "$cur_gen" '.generations[$g].pr_url' <<< "$state_json")" != "$FM_PR_URL" ]; then
      echo "error: resubmission must use the original pull request" >&2
      exit 1
    fi
    correction=null
    if [ -n "$reviewer_id$corrects_generation$correction_note" ]; then
      if ! [[ "$corrects_generation" =~ ^[1-9][0-9]*$ && "$correction_note" =~ [^[:space:]] ]] ||
         [ -z "$reviewer_id" ] || [ -n "$submission_id" ]; then
        echo "error: a reviewer correction requires --reviewer-id, --corrects-generation and --correction-note, without --submission-id" >&2
        exit 1
      fi
      if ! jq -e --arg reviewer "$reviewer_id" '
        .reviewer_task_id == $reviewer and .author_task_id != $reviewer
      ' <<< "$state_json" >/dev/null; then
        echo "error: only the assigned independent reviewer can record a correction" >&2
        exit 1
      fi
      correction=$(jq -cn --arg reviewer "$reviewer_id" --argjson generation "$corrects_generation" --arg note "$correction_note" '
        {reviewer_id: $reviewer, corrects_generation: $generation, note: $note}')
      if jq -e --arg g "$cur_gen" --arg fp "$fingerprint" --argjson correction "$correction" '
        .generations[$g] | .fingerprint == $fp and .reviewer_correction == $correction
      ' <<< "$state_json" >/dev/null; then
        piw_request_receipt "$state_json" "$cur_gen" "$result_file" true
        exit 0
      fi
      if [ "$corrects_generation" != "$cur_gen" ] || ! jq -e --arg g "$cur_gen" \
        --arg src "$pr_src_full" --arg src_branch "$pr_src_branch" --arg dest "$pr_dest_full" --arg dest_branch "$pr_dest_branch" \
        --arg intent "$intent_sha" --arg policy "$policy_sha" '
          .generations[$g] | .source_commit == $src and .source_branch == $src_branch and
            .destination_commit == $dest and .destination_branch == $dest_branch and
            .intent_sha256 == $intent and .policy_sha256 == $policy
        ' <<< "$state_json" >/dev/null; then
        echo "error: reviewer correction must retain the current submission's source, destination, intent and policy" >&2
        exit 1
      fi
      if [ "$fingerprint" = "$cur_fp" ]; then
        echo "error: reviewer correction must change the evidence or PR description" >&2
        exit 1
      fi
    fi
    if [ -n "$submission_id" ] && jq -e --arg sub "$submission_id" --arg g "$cur_gen" --arg fp "$fingerprint" '
        any(.generations | to_entries[]; .value.submission_id == $sub and (.key != $g or .value.fingerprint != $fp))
      ' <<< "$state_json" >/dev/null; then
      echo "error: submission id '$submission_id' already belongs to another candidate or round" >&2
      exit 1
    fi
    if [ "$fingerprint" = "$cur_fp" ]; then
      piw_request_receipt "$state_json" "$cur_gen" "$result_file" true
      exit 0
    fi

    new_gen=$((cur_gen + 1))
    mkdir -p "$DATA/$id/snapshots"
    snap_dir=$(mktemp -d "$DATA/$id/snapshots/gen-$new_gen.XXXXXX")
    # Keep proof beside the working result so its relative artifact links still resolve.
    snapshot_file="$DATA/$id/result.${snap_dir##*/}.md"
    (set -C; cat "$PIW_RESULT_DIR/proof" > "$snapshot_file")
    jq -j '.description' <<< "$pr_body" > "$snap_dir/pr-body.md"
    printf '%s\n' "$pr_raw" > "$snap_dir/pr.json"
    chmod a-w "$snapshot_file" "$snap_dir/pr-body.md" "$snap_dir/pr.json"
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    updated=$(printf '%s' "$state_json" | jq -c \
      --arg g "$new_gen" \
      --argjson gn "$new_gen" \
      --arg now "$now" \
      --arg pr_url "$FM_PR_URL" \
      --arg pr_num "$FM_PR_NUMBER" \
      --arg src_branch "$pr_src_branch" \
      --arg src_commit "$pr_src_full" \
      --arg dest_branch "$pr_dest_branch" \
      --arg dest_commit "$pr_dest_full" \
      --arg pr_body_sha "$pr_body_sha" \
      --arg result_sha "$result_sha" \
      --arg intent_sha "$intent_sha" \
      --arg policy_sha "$policy_sha" \
      --arg fp "$fingerprint" \
      --arg sub "$submission_id" \
      --arg snap "$snap_dir" \
      --arg proof "$snapshot_file" \
      --argjson correction "$correction" '
      .current_generation = $gn
      | .approved_generation = null
      | .ready = false
      | .unready_reasons = ["current generation \($gn) is pending review"]
      | .updated_at = $now
      | .generations[$g] = {
          generation: $gn,
          created_at: $now,
          submission_id: $sub,
          fingerprint: $fp,
          pr_url: $pr_url,
          pr_number: $pr_num,
          source_branch: $src_branch,
          source_commit: $src_commit,
          destination_branch: $dest_branch,
          destination_commit: $dest_commit,
          pr_body_sha256: $pr_body_sha,
          result_sha256: $result_sha,
          result_format: "shared-pikachu",
          intent_sha256: $intent_sha,
          policy_sha256: $policy_sha,
          snapshot_dir: $snap,
          evidence_snapshot: $proof,
          status: "pending_review",
          verdict: null
        }
      | if $correction == null then . else .generations[$g].reviewer_correction = $correction end')
    piw_write_state "$state_file" "$updated"
    piw_request_receipt "$updated" "$new_gen" "$result_file" false
    ;;
  assign-reviewer)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    reviewer_id=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --reviewer-id) reviewer_id=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    [ -n "$reviewer_id" ] || { echo "error: --reviewer-id is required" >&2; exit 1; }
    fm_pr_task_id_valid "$reviewer_id" || { echo "error: invalid reviewer id '$reviewer_id'" >&2; exit 1; }

    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id'" >&2; exit 1; }
    state_json=$(cat "$state_file")
    author_id=$(printf '%s' "$state_json" | jq -r '.author_task_id')
    if [ "$reviewer_id" = "$author_id" ]; then
      echo "error: author '$author_id' cannot be assigned as its own independent reviewer" >&2
      exit 1
    fi
    if [ -f "$STATE/$id.meta" ] && [ -f "$STATE/$reviewer_id.meta" ]; then
      author_wt=$(fm_dod_meta_value "$STATE/$id.meta" worktree)
      rev_wt=$(fm_dod_meta_value "$STATE/$reviewer_id.meta" worktree)
      if [ -n "$author_wt" ] && [ "$author_wt" = "$rev_wt" ]; then
        echo "error: reviewer '$reviewer_id' cannot share author worktree '$author_wt'" >&2
        exit 1
      fi
    fi
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    updated=$(printf '%s' "$state_json" | jq -c --arg r "$reviewer_id" --arg now "$now" '
      .reviewer_task_id = $r | .updated_at = $now')
    piw_write_state "$state_file" "$updated"
    printf '%s\n' "$updated"
    ;;
  deliver)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    direction=
    gen=
    message=
    message_file=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --direction) direction=${2:-}; shift 2 ;;
        --generation) gen=${2:-}; shift 2 ;;
        --message) message=${2:-}; shift 2 ;;
        --message-file) message_file=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    case "$direction" in
      to-reviewer|to-implementer) ;;
      *) echo "error: --direction must be to-reviewer or to-implementer" >&2; exit 1 ;;
    esac
    case "$gen" in ''|0*|*[!0-9]*) echo "error: --generation must be a positive integer without leading zeroes" >&2; exit 1 ;; esac
    if [ -n "$message_file" ]; then
      [ -r "$message_file" ] || { echo "error: unreadable --message-file '$message_file'" >&2; exit 1; }
      message=$(cat "$message_file")
    fi

    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id'" >&2; exit 1; }
    state_json=$(cat "$state_file")

    # If a matching undelivered record already exists, replay the exact saved message.
    pend_delivered=$(printf '%s' "$state_json" | jq -r 'if .pending_delivery == null then true else .pending_delivery.delivered end')
    pend_dir=$(printf '%s' "$state_json" | jq -r '.pending_delivery.direction // ""')
    pend_gen=$(printf '%s' "$state_json" | jq -r '.pending_delivery.generation // 0')
    if [ "$pend_delivered" = false ]; then
      if [ "$pend_dir" != "$direction" ] || [ "$pend_gen" != "$gen" ]; then
        echo "error: pending undelivered message exists ($pend_dir gen=$pend_gen); run reconcile first" >&2
        exit 1
      fi
      target_id=$(printf '%s' "$state_json" | jq -r '.pending_delivery.target_id')
      saved_msg=$(printf '%s' "$state_json" | jq -r '.pending_delivery.message')
      delivery_id=$(printf '%s' "$state_json" | jq -r '.pending_delivery.delivery_id')
      replayed=true
    else
      [ -n "$message" ] || { echo "error: --message or --message-file is required" >&2; exit 1; }
      if [ "$direction" = to-reviewer ]; then
        target_id=$(printf '%s' "$state_json" | jq -r '.reviewer_task_id')
      else
        target_id=$(printf '%s' "$state_json" | jq -r '.author_task_id')
      fi
      [ -n "$target_id" ] || { echo "error: no target worker assigned for direction $direction" >&2; exit 1; }
      if ! jq -e --arg gen "$gen" '.generations[$gen] != null' <<< "$state_json" >/dev/null; then
        echo "error: generation $gen has not been submitted" >&2
        exit 1
      fi
      delivery_id="$id:$direction:gen-$gen:$(fm_piw_sha256_text "$message")"
      if jq -e --arg did "$delivery_id" --arg target "$target_id" '
          any(.delivery_history[]; .delivery_id == $did and .target_id == $target)
        ' <<< "$state_json" >/dev/null; then
        jq -cn --arg did "$delivery_id" --arg tid "$target_id" '
          {delivery_id: $did, target_id: $tid, delivered: true, replayed: true}'
        exit 0
      fi
      saved_msg="Prove-it-works generation $gen"$'\n\n'"$message"
      replayed=false
      now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      state_json=$(printf '%s' "$state_json" | jq -c \
        --arg did "$delivery_id" \
        --arg dir "$direction" \
        --argjson gn "$gen" \
        --arg tid "$target_id" \
        --arg msg "$saved_msg" \
        --arg now "$now" '
        .pending_delivery = {
          delivery_id: $did,
          direction: $dir,
          generation: $gn,
          target_id: $tid,
          message: $msg,
          delivered: false,
          saved_at: $now
        }
        | .updated_at = $now')
      piw_write_state "$state_file" "$state_json"
    fi

    if ! piw_send_saved_delivery "$target_id" "$saved_msg"; then
      echo "error: delivery failed after saving record ($delivery_id); run reconcile to retry exact message" >&2
      exit 1
    fi
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    updated=$(printf '%s' "$state_json" | jq -c --arg now "$now" '
      .pending_delivery.delivered = true
      | .pending_delivery.delivered_at = $now
      | .delivery_history += [.pending_delivery]
      | .updated_at = $now')
    piw_write_state "$state_file" "$updated"
    jq -cn --arg did "$delivery_id" --arg tid "$target_id" --argjson rep "$replayed" '
      {delivery_id: $did, target_id: $tid, delivered: true, replayed: $rep}'
    ;;
  reconcile)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id'" >&2; exit 1; }
    state_json=$(cat "$state_file")
    pend_delivered=$(printf '%s' "$state_json" | jq -r 'if .pending_delivery == null then true else .pending_delivery.delivered end')
    if [ "$pend_delivered" != false ]; then
      jq -cn '{reconciled: false, delivered: true}'
      exit 0
    fi
    target_id=$(printf '%s' "$state_json" | jq -r '.pending_delivery.target_id')
    saved_msg=$(printf '%s' "$state_json" | jq -r '.pending_delivery.message')
    delivery_id=$(printf '%s' "$state_json" | jq -r '.pending_delivery.delivery_id')
    if ! piw_send_saved_delivery "$target_id" "$saved_msg"; then
      echo "error: reconcile delivery failed for $delivery_id" >&2
      exit 1
    fi
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    updated=$(printf '%s' "$state_json" | jq -c --arg now "$now" '
      .pending_delivery.delivered = true
      | .pending_delivery.delivered_at = $now
      | .delivery_history += [.pending_delivery]
      | .updated_at = $now')
    piw_write_state "$state_file" "$updated"
    jq -cn --arg did "$delivery_id" --arg tid "$target_id" '
      {reconciled: true, delivery_id: $did, target_id: $tid, delivered: true}'
    ;;
  watch-pipelines)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    gen=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --generation) gen=${2:-}; shift 2 ;;
        --worktree) shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id'" >&2; exit 1; }
    state_json=$(cat "$state_file")
    [ -n "$gen" ] || gen=$(printf '%s' "$state_json" | jq -r '.current_generation')
    [ "$gen" -ge 1 ] || { echo "error: no generation recorded for '$id'" >&2; exit 1; }
    gen_json=$(printf '%s' "$state_json" | jq -c --arg g "$gen" '.generations[$g]')
    pr_url=$(printf '%s' "$gen_json" | jq -r '.pr_url')
    fm_pr_url_parse "$pr_url" || { echo "error: invalid PR URL '$pr_url'" >&2; exit 1; }
    frozen_src=$(jq -r '.source_commit' <<< "$gen_json")
    if ! watch_err=$(piw_watch_pipelines "$(jq -c '.policy' <<< "$state_json")" "$frozen_src"); then
      echo "error: $watch_err" >&2
      exit 1
    fi
    jq -cn --argjson gn "$gen" --arg sha "$frozen_src" '{watched: true, generation: $gn, source_commit: $sha}'
    ;;
  verdict)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    gen=
    reviewer_id=
    outcome=
    failed_stages=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --generation) gen=${2:-}; shift 2 ;;
        --reviewer-id) reviewer_id=${2:-}; shift 2 ;;
        --outcome) outcome=${2:-}; shift 2 ;;
        --failed-stages) failed_stages=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    case "$gen" in ''|0*|*[!0-9]*) echo "error: --generation must be a positive integer without leading zeroes" >&2; exit 1 ;; esac
    [ -n "$reviewer_id" ] || { echo "error: --reviewer-id is required" >&2; exit 1; }
    case "$outcome" in
      pass|fail|blocked|inconclusive) ;;
      *) echo "error: --outcome must be pass, fail, blocked, or inconclusive" >&2; exit 1 ;;
    esac

    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id'" >&2; exit 1; }
    state_json=$(cat "$state_file")
    author_id=$(printf '%s' "$state_json" | jq -r '.author_task_id')
    pinned_rev=$(printf '%s' "$state_json" | jq -r '.reviewer_task_id')
    if [ "$reviewer_id" = "$author_id" ]; then
      echo "error: author '$author_id' cannot approve or record a verdict for its own work" >&2
      exit 1
    fi
    if [ -z "$pinned_rev" ] || [ "$reviewer_id" != "$pinned_rev" ]; then
      echo "error: verdict reviewer '$reviewer_id' does not match assigned reviewer '${pinned_rev:-none}'" >&2
      exit 1
    fi
    cur_gen=$(printf '%s' "$state_json" | jq -r '.current_generation')
    [ "$gen" -le "$cur_gen" ] || {
      echo "error: verdict generation $gen exceeds current generation $cur_gen" >&2
      exit 1
    }
    gen_json=$(jq -ce --arg g "$gen" '.generations[$g] | select(.result_format == "shared-pikachu")' <<< "$state_json") || {
      echo "error: generation $gen has no shared Pikachu submission" >&2
      exit 1
    }
    stages_json='[]'
    if [ "$outcome" = fail ] && [ -n "$failed_stages" ]; then
      IFS=, read -r -a stage_arr <<< "$failed_stages"
      for st in "${stage_arr[@]}"; do
        case "$st" in
          intent_scope|acceptance_evidence|ci_bot_findings|pr_body) ;;
          *) echo "error: invalid failed stage '$st'" >&2; exit 1 ;;
        esac
      done
      stages_json=$(printf '%s\n' "${stage_arr[@]}" | jq -R . | jq -cs unique)
    elif [ -n "$failed_stages" ]; then
      echo "error: --failed-stages requires a fail verdict" >&2
      exit 1
    fi

    result_file="$DATA/$id/result.md"
    frozen_proof=$(jq -r '.result_sha256' <<< "$gen_json")
    snapshot_file=$(jq -r '.evidence_snapshot' <<< "$gen_json")
    if ! piw_capture_result "$result_file" || ! piw_recorded_history_intact "$state_json" ||
       [ "$(fm_piw_sha256_file "$snapshot_file")" != "$frozen_proof" ]; then
      echo "error: shared result, recorded reviewer history, or frozen evidence is missing or changed" >&2
      exit 1
    fi
    if [ "$gen" = "$cur_gen" ] && [ "$outcome" = pass ] &&
       [ "$(fm_piw_sha256_file "$PIW_RESULT_DIR/proof")" != "$frozen_proof" ]; then
      echo "error: implementation evidence changed after submission; request a new generation before passing it" >&2
      exit 1
    fi
    history="$PIW_RESULT_DIR/history"
    previous_bytes=$(jq -r '.verdict_history[-1].history_bytes // 0' <<< "$state_json")
    history_bytes=$(wc -c < "$history" | tr -d '[:space:]')
    fingerprint=$(jq -r '.fingerprint' <<< "$gen_json")
    if [ "$history_bytes" = "$previous_bytes" ] && jq -e \
      --argjson gen "$gen" --arg reviewer "$reviewer_id" --arg out "$outcome" --argjson stages "$stages_json" '
      .verdict_history[-1] | .generation == $gen and .reviewer_id == $reviewer and .outcome == $out and .failed_stages == $stages
    ' <<< "$state_json" >/dev/null; then
      jq -c --argjson gen "$gen" --arg out "$outcome" '
        {generation: $gen, outcome: $out, duplicate: true, ready: (.ready and $gen == .current_generation),
         stale_generation: ($gen != .current_generation), escalated}' <<< "$state_json"
      exit 0
    fi
    stages_label=$(jq -r 'join(",") | if length > 0 then . else "-" end' <<< "$stages_json")
    verdict_header="### Round $gen"
    verdict_binding="Firstmate verdict: $fingerprint | $reviewer_id | $outcome | $stages_label"
    if [ "$previous_bytes" = 0 ]; then
      awk 'NR > 1' "$history" > "$PIW_RESULT_DIR/entry"
    else
      tail -c "+$((previous_bytes + 1))" "$history" > "$PIW_RESULT_DIR/entry"
    fi
    if ! awk -v header="$verdict_header" -v binding="$verdict_binding" -v initial="$previous_bytes" '
      !started && /^[[:space:]]*$/ { next }
      !started && initial == 0 && /^<!--[[:space:]]+Reviewer appends .*-->[[:space:]]*$/ { next }
      !started { if ($0 != header) exit 1; started = 1; next }
      !bound && /^[[:space:]]*$/ { next }
      !bound { if ($0 != binding) exit 1; bound = 1; next }
      /^### Round / { exit 1 }
      /[^[:space:]]/ { nonempty = 1 }
      END { if (!bound || !nonempty) exit 1 }
    ' "$PIW_RESULT_DIR/entry"; then
      echo "error: append one matching verdict with findings to ## Reviewer verdict in $result_file" >&2
      printf 'expected verdict lines:\n%s\n%s\n' "$verdict_header" "$verdict_binding" >&2
      exit 1
    fi
    history_sha=$(fm_piw_sha256_file "$history")
    existing_outcome=$(jq -r '.verdict.outcome // ""' <<< "$gen_json")
    if [ "$gen" = "$cur_gen" ] && { [ "$existing_outcome" = fail ] || [ "$existing_outcome" = pass ]; }; then
      echo "error: generation $gen already has a $existing_outcome verdict; submit changed evidence or candidate for another round" >&2
      exit 1
    fi
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    updated=$(jq -c \
      --arg g "$gen" \
      --argjson gn "$gen" \
      --arg rev "$reviewer_id" \
      --arg out "$outcome" \
      --arg fp "$fingerprint" \
      --arg history_sha "$history_sha" \
      --argjson history_bytes "$history_bytes" \
      --arg now "$now" \
      --argjson stages "$stages_json" '
      ($gn != .current_generation) as $stale
      | {
          generation: $gn,
          fingerprint: $fp,
          outcome: $out,
          reviewer_id: $rev,
          failed_stages: $stages,
          history_bytes: $history_bytes,
          history_sha256: $history_sha,
          recorded_at: $now
        } as $verdict
      | .verdict_history += [$verdict]
      | .updated_at = $now
      | if $stale then .historical_verdicts += [$verdict + {ignored_as_stale: true}]
        else
          .generations[$g].status = $out
          | .generations[$g].verdict = $verdict
          | .ready = false
          | .unready_reasons = (if $out == "pass" then ["current generation \($gn) awaits the readiness check"]
            elif $out == "fail" then ["current generation \($gn) failed review"]
            else ["current generation \($gn) has no passing verdict"] end)
          | if $out == "pass" then .approved_generation = $gn
            elif $out == "fail" then
              .approved_generation = null
              | .task_rounds_used += 1
              | reduce $stages[] as $s (.; .stage_rounds_used[$s] = ((.stage_rounds_used[$s] // 0) + 1))
              | .policy.limits.max_stage_rounds as $max_stage
              | if (.task_rounds_used >= .policy.limits.max_task_rounds)
                   or any(.stage_rounds_used[]; . >= $max_stage) then
                  .escalated = true
                  | .escalation_reason = "round_limit_reached"
                else . end
            else .approved_generation = null end
        end' <<< "$state_json")
    piw_write_state "$state_file" "$updated"
    jq -c --argjson gen "$gen" --arg out "$outcome" '{
      generation: $gen, current_generation, outcome: $out,
      stale_generation: ($gen != .current_generation),
      task_rounds_used, stage_rounds_used, escalated, escalation_reason, approved_generation,
      ready: (.ready and $gen == .current_generation)
    }' <<< "$updated"
    ;;
  check-ready)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    wt=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --worktree) wt=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done

    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id'" >&2; exit 1; }
    state_json=$(cat "$state_file")
    cur_gen=$(printf '%s' "$state_json" | jq -r '.current_generation')
    app_gen=$(printf '%s' "$state_json" | jq -r '.approved_generation // ""')
    reasons=()
    frozen_src=
    ai_record_json=null
    if [ "$cur_gen" -lt 1 ] || [ "$app_gen" != "$cur_gen" ]; then
      reasons+=("current generation $cur_gen has no passing verdict")
    else
      gen_json=$(jq -c --arg g "$cur_gen" '.generations[$g]' <<< "$state_json")
      if ! jq -e '.result_format == "shared-pikachu" and .verdict.outcome == "pass" and .verdict.fingerprint == .fingerprint' <<< "$gen_json" >/dev/null; then
        reasons+=("current generation needs a passing verdict on a shared Pikachu submission")
      fi
      pr_url=$(jq -r '.pr_url' <<< "$gen_json")
      fm_pr_url_parse "$pr_url" || reasons+=("invalid PR URL $pr_url")
    fi

    if [ "${#reasons[@]}" -eq 0 ]; then
      frozen_src=$(jq -r '.source_commit' <<< "$gen_json")
      policy=$(jq -c '.policy' <<< "$state_json")
      ai_mode=$(jq -r '.ai_review.mode' <<< "$policy")
      sig_type=$(jq -r '.ai_review.completion_signal.type // ""' <<< "$policy")
      if ! watch_err=$(piw_watch_pipelines "$policy" "$frozen_src"); then
        reasons+=("$watch_err")
      fi

      # Bot findings disposition across all comment pages.
      if [ "$ai_mode" = bot ]; then
        if ! comments_json=$(bitbucket-axi pr comments "$FM_PR_NUMBER" --json -R "$FM_PR_PATH" 2>/dev/null) ||
           ! jq -e 'type == "array" and all(.[];
             type == "object" and (.id | type) == "number"
             and ((.deleted // false) | type) == "boolean"
             and ((.user // {}) | type) == "object"
             and ((.parent // {}) | type) == "object"
             and ((.content // {}) | type) == "object"
             and ((.content.raw // "") | type) == "string")' <<< "$comments_json" >/dev/null; then
          reasons+=("cannot read PR comments via bitbucket-axi pr comments --json")
        else
          bot_uuid=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.bot_identity.uuid // ""')
          bot_user=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.bot_identity.username // ""')
          bot_disp=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.bot_identity.display_name // ""')
          sig_marker=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.completion_signal.marker // ""')
          # Policy-owned message conventions: informational events never become findings,
          # and a bot resolution notice is a disposition only when it names this exact revision.
          info_markers=$(printf '%s' "$state_json" | jq -c '[(.policy.ai_review.informational_markers // [])[], (.policy.ai_review.resolution_markers // [])[]]')
          reso_markers=$(printf '%s' "$state_json" | jq -c '.policy.ai_review.resolution_markers // []')
          if [ "$sig_type" = comment_marker ]; then
            has_marker=$(printf '%s' "$comments_json" | jq -r \
              --arg bu "$bot_uuid" --arg bn "$bot_user" --arg bd "$bot_disp" --arg mk "$sig_marker" '
              map(select(
                  ((.deleted // false) | not)
                  and (($bu != "" and (.user.uuid // "") == $bu)
                       or ($bn != "" and (.user.username // .user.nickname // "") == $bn)
                       or ($bd != "" and (.user.display_name // "") == $bd))
                  and ((.content.raw // "") | contains($mk))
                ))
              | length > 0')
            [ "$has_marker" = true ] || reasons+=("AI review completion marker '$sig_marker' not confirmed")
          fi
          unresolved=$(printf '%s' "$comments_json" | jq -r \
            --arg bu "$bot_uuid" --arg bn "$bot_user" --arg bd "$bot_disp" --arg mk "$sig_marker" \
            --argjson info "$info_markers" --argjson reso "$reso_markers" \
            --arg head "$frozen_src" '
            . as $all
            | [ $all[] | select(
                ((.deleted // false) | not)
                and (($bu != "" and (.user.uuid // "") == $bu)
                     or ($bn != "" and (.user.username // .user.nickname // "") == $bn)
                     or ($bd != "" and (.user.display_name // "") == $bd))
                and ($mk == "" or ((.content.raw // "") | contains($mk) | not))
                and ([($info)[] as $m | select((.content.raw // "") | contains($m))] | length == 0)
              ) ] as $findings
            | [ $findings[] | select(
                .id as $fid
                | ([ $all[] | select(
                    ((.deleted // false) | not)
                    and (.parent.id // null) == $fid
                    and ((.user.uuid // .user.username // .user.nickname // .user.display_name // "") != "")
                    and (((.content.raw // "") | length) > 0)
                    and (
                      (($bu == "" or (.user.uuid // "") != $bu)
                       and ($bn == "" or (.user.username // .user.nickname // "") != $bn)
                       and ($bd == "" or (.user.display_name // "") != $bd))
                      or (
                        (($bu != "" and (.user.uuid // "") == $bu)
                         or ($bn != "" and (.user.username // .user.nickname // "") == $bn)
                         or ($bd != "" and (.user.display_name // "") == $bd))
                        and ([($reso)[] as $m | select((.content.raw // "") | contains($m))] | length > 0)
                        and ([ (.content.raw // "") | scan("[0-9a-f]{7,40}") ] | any(.[]; . as $h | $head | startswith($h)))
                      )
                    )
                  ) ] | length) == 0
              ) | .id ]
            | map(tostring) | join(",")')
          if [ -n "$unresolved" ]; then
            # The comment list omits thread resolution, so a finding is cleared only by
            # reading that one comment and seeing Bitbucket's own resolution record.
            still=()
            for cid in ${unresolved//,/ }; do
              if ! cjson=$(bitbucket-axi api "/repositories/$FM_PR_PATH/pullrequests/$FM_PR_NUMBER/comments/$cid" --json 2>/dev/null); then
                reasons+=("cannot read AI bot finding $cid resolution")
              elif jq -e '(.resolution | type) == "object" and .resolution.type == "comment_resolution"' <<< "$cjson" >/dev/null 2>&1; then
                continue
              else
                still+=("$cid")
              fi
            done
            [ "${#still[@]}" -eq 0 ] || reasons+=("unresolved AI bot findings: $(IFS=,; printf '%s' "${still[*]}")")
          fi
        fi
      fi

      if [ "$sig_type" = commit_status ]; then
        ai_record=$(printf '%s' "$state_json" | jq -c --arg sha "$frozen_src" '.ai_reviews[$sha] // null')
        if ai_out=$(fm_piw_ai_review_refresh "$policy" "$ai_record" "$FM_PR_PATH" "$FM_PR_NUMBER" "$frozen_src" 2>/dev/null); then
          ai_record_json=$(jq -c '.record' <<< "$ai_out")
          [ "$(jq -r '.satisfied' <<< "$ai_out")" = true ] || reasons+=("$(jq -r '.reason' <<< "$ai_out")")
        else
          sig_name=$(jq -r '.ai_review.completion_signal.name' <<< "$policy")
          reasons+=("cannot read AI review status '$sig_name' for $pr_url")
        fi
      fi

      # The preceding watches can take time. Re-read the candidate and proof before reporting ready.
      if ! live_pr=$(bitbucket-axi api "/repositories/$FM_PR_PATH/pullrequests/$FM_PR_NUMBER" --json 2>/dev/null) ||
         ! live_body=$(piw_pr_body "$live_pr"); then
        reasons+=("cannot read live PR and description for $pr_url")
      else
        live_state=$(jq -r '.state // ""' <<< "$live_pr")
        live_src=$(piw_resolve_pr_commit "$live_pr" source "$wt" 2>/dev/null || true)
        live_dest=$(piw_resolve_pr_commit "$live_pr" destination "$wt" 2>/dev/null || true)
        [ "$live_state" = OPEN ] || reasons+=("PR state is $live_state, expected OPEN")
        [ "$live_src" = "$frozen_src" ] || reasons+=("PR source commit changed ($live_src != $frozen_src)")
        [ "$live_dest" = "$(jq -r '.destination_commit' <<< "$gen_json")" ] || reasons+=("PR destination commit moved")
        if ! jq -e --argjson live "$live_pr" '
            .source_branch == $live.source.branch.name and .destination_branch == $live.destination.branch.name
          ' <<< "$gen_json" >/dev/null; then
          reasons+=("PR source or destination branch changed")
        fi
        live_body_sha=$(fm_piw_sha256_text "$live_body")
        [ "$live_body_sha" = "$(jq -r '.pr_body_sha256' <<< "$gen_json")" ] || reasons+=("PR description changed after review")
      fi

      frozen_proof=$(jq -r '.result_sha256' <<< "$gen_json")
      snapshot_file=$(jq -r '.evidence_snapshot' <<< "$gen_json")
      if ! piw_capture_result "$DATA/$id/result.md" ||
         [ "$(fm_piw_sha256_file "$PIW_RESULT_DIR/proof")" != "$frozen_proof" ] ||
         [ "$(fm_piw_sha256_file "$snapshot_file")" != "$frozen_proof" ]; then
        reasons+=("submitted implementation evidence is missing or changed")
      elif ! piw_recorded_history_intact "$state_json" ||
           [ "$(fm_piw_sha256_file "$PIW_RESULT_DIR/history")" != "$(jq -r '.verdict_history[-1].history_sha256' <<< "$state_json")" ]; then
        reasons+=("reviewer history changed or has an unrecorded verdict")
      fi
      brief_file="$DATA/$id/brief.md"
      intent_sha=
      [ ! -f "$brief_file" ] || intent_sha=$(fm_piw_sha256_file "$brief_file")
      [ "$intent_sha" = "$(jq -r '.intent_sha256' <<< "$gen_json")" ] || reasons+=("task instructions changed after submission")
    fi

    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [ "${#reasons[@]}" -eq 0 ]; then
      updated=$(printf '%s' "$state_json" | jq -c --arg now "$now" --arg sha "$frozen_src" --argjson ai "$ai_record_json" '
        (if $ai == null or $sha == "" then . else .ai_reviews = ((.ai_reviews // {}) + {($sha): $ai}) end)
        | .ready = true | .ready_at = $now | .unready_reasons = [] | .updated_at = $now')
      piw_write_state "$state_file" "$updated"
      jq -cn --argjson gen "$cur_gen" '{ready: true, generation: $gen, unready_reasons: []}'
      exit 0
    else
      reasons_json=$(printf '%s\n' "${reasons[@]}" | jq -R . | jq -s .)
      updated=$(printf '%s' "$state_json" | jq -c --arg now "$now" --argjson r "$reasons_json" --arg sha "$frozen_src" --argjson ai "$ai_record_json" '
        (if $ai == null or $sha == "" then . else .ai_reviews = ((.ai_reviews // {}) + {($sha): $ai}) end)
        | .ready = false | .unready_reasons = $r | .updated_at = $now')
      piw_write_state "$state_file" "$updated"
      jq -cn --argjson gen "$cur_gen" --argjson r "$reasons_json" '{ready: false, generation: $gen, unready_reasons: $r}'
      exit 1
    fi
    ;;
  ai-review)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    gen=
    requested_with=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --generation) gen=${2:-}; shift 2 ;;
        --requested-with) requested_with=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id'" >&2; exit 1; }
    state_json=$(cat "$state_file")
    gen=${gen:-$(jq -r '.current_generation' <<< "$state_json")}
    gen_json=$(jq -c --arg g "$gen" '.generations[$g] // empty' <<< "$state_json")
    [ -n "$gen_json" ] || { echo "error: generation $gen does not exist for '$id'" >&2; exit 1; }
    sig_type=$(jq -r '.policy.ai_review.completion_signal.type // "none"' <<< "$state_json")
    [ "$sig_type" = commit_status ] || {
      echo "error: ai-review tracks a commit_status AI review signal; this policy uses '$sig_type'" >&2
      exit 1
    }
    pr_url=$(jq -r '.pr_url' <<< "$gen_json")
    fm_pr_url_parse "$pr_url" || { echo "error: invalid PR URL '$pr_url'" >&2; exit 1; }
    source_commit=$(jq -r '.source_commit' <<< "$gen_json")
    policy=$(jq -c '.policy' <<< "$state_json")
    record=$(jq -c --arg sha "$source_commit" '.ai_reviews[$sha] // null' <<< "$state_json")
    if [ -n "$requested_with" ]; then
      req_at=$(jq -r '.requested_at // ""' <<< "$record")
      req_ev=$(jq -r '.request_evidence // ""' <<< "$record")
      if [ -n "$req_at" ] && [ "$req_ev" != "$requested_with" ]; then
        echo "error: $source_commit already has one documented AI review request ($req_ev); do not request again" >&2
        exit 1
      fi
      if [ -z "$req_at" ]; then
        now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        record=$(jq -c --arg at "$now" --arg ev "$requested_with" \
          '(. // {}) + {requested_at: $at, request_evidence: $ev}' <<< "$record")
      fi
    fi
    ai_out=$(fm_piw_ai_review_refresh "$policy" "$record" "$FM_PR_PATH" "$FM_PR_NUMBER" "$source_commit") || {
      echo "error: cannot assess AI review evidence for $source_commit" >&2
      exit 1
    }
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    updated=$(printf '%s' "$state_json" | jq -c \
      --arg sha "$source_commit" --argjson rec "$(jq -c '.record' <<< "$ai_out")" --arg now "$now" '
      .ai_reviews = ((.ai_reviews // {}) + {($sha): $rec}) | .updated_at = $now')
    piw_write_state "$state_file" "$updated"
    jq -cn --argjson gen "$gen" --arg head "$source_commit" --argjson out "$ai_out" '
      {generation: $gen, source_commit: $head, status: $out.status, satisfied: $out.satisfied,
       deadline: $out.deadline, reason: $out.reason}'
    [ "$(jq -r '.satisfied' <<< "$ai_out")" = true ]
    ;;
  ai-review-substitute)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    shift
    gen=
    reviewer_id=
    authority=
    range=
    evidence=
    wt=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --generation) gen=${2:-}; shift 2 ;;
        --reviewer-id) reviewer_id=${2:-}; shift 2 ;;
        --authority) authority=${2:-}; shift 2 ;;
        --range) range=${2:-}; shift 2 ;;
        --evidence) evidence=${2:-}; shift 2 ;;
        --worktree) wt=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    [ -n "$gen" ] || { echo "error: --generation is required" >&2; exit 1; }
    fm_pr_task_id_valid "$reviewer_id" 2>/dev/null || { echo "error: --reviewer-id is required and must be a task id" >&2; exit 1; }
    [ -n "$authority" ] || { echo "error: --authority is required and must name who allowed the substitute review" >&2; exit 1; }
    [ -n "$wt" ] && [ -d "$wt" ] || { echo "error: --worktree must be an existing directory" >&2; exit 1; }
    [ -f "$evidence" ] && [ -s "$evidence" ] || { echo "error: --evidence must be a non-empty file" >&2; exit 1; }
    case "$evidence" in
      /*) ;;
      *) echo "error: --evidence must be an absolute path" >&2; exit 1 ;;
    esac
    [[ $range =~ ^([0-9a-f]{7,40})\.\.([0-9a-f]{40})$ ]] || {
      echo "error: --range must be <base>..<40-hex-head>" >&2
      exit 1
    }
    base=${BASH_REMATCH[1]}
    range_head=${BASH_REMATCH[2]}

    piw_acquire_lock "$id"
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not initialized for '$id'" >&2; exit 1; }
    state_json=$(cat "$state_file")
    [ "$gen" = "$(jq -r '.current_generation' <<< "$state_json")" ] || {
      echo "error: AI review substitution applies to the current generation only" >&2
      exit 1
    }
    gen_json=$(jq -c --arg g "$gen" '.generations[$g] // empty' <<< "$state_json")
    [ -n "$gen_json" ] || { echo "error: generation $gen does not exist for '$id'" >&2; exit 1; }
    source_commit=$(jq -r '.source_commit' <<< "$gen_json")
    [ "$range_head" = "$source_commit" ] || {
      echo "error: range head $range_head is not generation $gen's frozen source commit $source_commit" >&2
      exit 1
    }
    [ "$reviewer_id" != "$(jq -r '.author_task_id' <<< "$state_json")" ] || {
      echo "error: the author cannot substitute for its own independent review" >&2
      exit 1
    }
    [ "$reviewer_id" = "$(jq -r '.reviewer_task_id // ""' <<< "$state_json")" ] || {
      echo "error: '$reviewer_id' is not the assigned independent reviewer" >&2
      exit 1
    }
    git -C "$wt" cat-file -e "$base^{commit}" 2>/dev/null || {
      echo "error: range base $base is not a commit available in $wt" >&2
      exit 1
    }
    git -C "$wt" merge-base --is-ancestor "$base" "$range_head" 2>/dev/null || {
      echo "error: range base $base is not an ancestor of $range_head" >&2
      exit 1
    }
    evidence_sha=$(fm_piw_sha256_file "$evidence")
    record=$(jq -c --arg sha "$source_commit" '.ai_reviews[$sha] // null' <<< "$state_json")
    if [ "$(jq -r '.substitution // null' <<< "$record")" != null ]; then
      same=$(jq -r --arg rev "$reviewer_id" --arg auth "$authority" --arg r "$range" --arg ev "$evidence_sha" '
        .substitution | .reviewer_id == $rev and .authority == $auth and .range == $r and .evidence_sha256 == $ev' <<< "$record")
      [ "$same" = true ] || {
        echo "error: $source_commit already has a different recorded substitute review" >&2
        exit 1
      }
    else
      now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      record=$(jq -c --arg rev "$reviewer_id" --arg auth "$authority" --arg r "$range" \
        --arg ev "$evidence" --arg sha "$evidence_sha" --arg now "$now" '
        (. // {}) + {requested_at: ((. // {}).requested_at // $now),
          substitution: {reviewer_id: $rev, authority: $auth, range: $r,
                         evidence_path: $ev, evidence_sha256: $sha, recorded_at: $now}}' <<< "$record")
    fi
    policy=$(jq -c '.policy' <<< "$state_json")
    pr_url=$(jq -r '.pr_url' <<< "$gen_json")
    fm_pr_url_parse "$pr_url" || { echo "error: invalid PR URL '$pr_url'" >&2; exit 1; }
    ai_out=$(fm_piw_ai_review_refresh "$policy" "$record" "$FM_PR_PATH" "$FM_PR_NUMBER" "$source_commit") || {
      echo "error: cannot assess AI review evidence for $source_commit" >&2
      exit 1
    }
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    updated=$(printf '%s' "$state_json" | jq -c \
      --arg sha "$source_commit" --argjson rec "$(jq -c '.record' <<< "$ai_out")" --arg now "$now" '
      .ai_reviews = ((.ai_reviews // {}) + {($sha): $rec}) | .updated_at = $now')
    piw_write_state "$state_file" "$updated"
    jq -cn --argjson gen "$gen" --arg head "$source_commit" --argjson out "$ai_out" '
      {generation: $gen, source_commit: $head, status: $out.status, satisfied: $out.satisfied,
       deadline: $out.deadline, reason: $out.reason}'
    ;;
  status)
    id=${1:-}
    [ -n "$id" ] || { usage; exit 1; }
    fm_pr_task_id_valid "$id" || { echo "error: invalid task id '$id'" >&2; exit 1; }
    state_file=$(fm_piw_state_path "$STATE" "$id")
    [ -f "$state_file" ] || { echo "error: review state not found for '$id'" >&2; exit 1; }
    cat "$state_file"
    ;;
  *)
    echo "error: unknown subcommand '$cmd'" >&2
    usage
    exit 1
    ;;
esac
