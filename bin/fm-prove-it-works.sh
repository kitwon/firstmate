#!/usr/bin/env bash
# Single owner of prove-it-works preflight, review-request binding,
# independent verdict recording, round accounting, and readiness verification.
#
# Usage:
#   fm-prove-it-works.sh preflight <project> --project-dir <dir> [--role <implementer|reviewer>] [--checklist-timing <after_request|pre_request>]
#   fm-prove-it-works.sh init <task-id> --project <project> --project-dir <dir> [--checklist-timing <after_request|pre_request>]
#   fm-prove-it-works.sh request <task-id> --pr-url <url> --worktree <dir> [--submission-id <id>]
#   fm-prove-it-works.sh assign-reviewer <task-id> --reviewer-id <reviewer-id>
#   fm-prove-it-works.sh deliver <task-id> --direction <to-reviewer|to-implementer> --generation <N> [--message <text> | --message-file <path>]
#   fm-prove-it-works.sh reconcile <task-id>
#   fm-prove-it-works.sh verdict <task-id> --generation <N> --reviewer-id <reviewer-id> --outcome <pass|fail|blocked|inconclusive> [--failed-stages <s1,s2,...>] [--verification-file <path>]
#   fm-prove-it-works.sh watch-pipelines <task-id> [--generation <N>] [--worktree <dir>]
#   fm-prove-it-works.sh check-ready <task-id> [--worktree <dir>]
#   fm-prove-it-works.sh status <task-id>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-prove-it-works-lib.sh
. "$SCRIPT_DIR/fm-prove-it-works-lib.sh"

usage() {
  sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

PIW_LOCK=
PIW_LOCK_HELD=0
PIW_TMP=
piw_cleanup() {
  local rc=$?
  [ -z "$PIW_TMP" ] || rm -f -- "$PIW_TMP" 2>/dev/null || true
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

piw_resolve_commit_in_wt() {  # <wt> <hash>
  local wt=$1 h=$2
  [ -n "$h" ] || return 1
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    git -C "$wt" rev-parse --verify --quiet "${h}^{commit}" 2>/dev/null && return 0
  fi
  fm_pr_head_valid "$h" && { printf '%s\n' "$h"; return 0; }
  return 1
}

# Watch one native PR pipeline selector via `bitbucket-axi pr watch`, then
# recheck the returned selector and full commit hash against the frozen candidate.
piw_watch_and_verify_selector() {  # <pr-num> <repo> <selector> <frozen-src> <timeout-secs> [<wt>]
  local pr_num=$1 repo=$2 sel=$3 frozen_src=$4 timeout_secs=$5 wt=${6:-}
  local watch_json ret_sel ret_sha ret_full ret_state ret_result
  if ! watch_json=$(fm_run_timed "$timeout_secs" bitbucket-axi pr watch "$pr_num" --selector "$sel" -R "$repo" --json 2>/dev/null) || [ -z "$watch_json" ]; then
    printf 'pr watch failed or timed out for selector %s\n' "$sel"
    return 1
  fi
  ret_sel=$(printf '%s' "$watch_json" | jq -r '.selector.pattern // .selector.name // .target.selector.pattern // .target.selector.name // ""' 2>/dev/null || true)
  ret_sha=$(printf '%s' "$watch_json" | jq -r '.commit.hash // .target.commit.hash // .head // ""' 2>/dev/null || true)
  ret_state=$(printf '%s' "$watch_json" | jq -r '.state.name // .state // ""' 2>/dev/null || true)
  ret_result=$(printf '%s' "$watch_json" | jq -r '.state.result.name // .result // ""' 2>/dev/null || true)
  if [ "$ret_sel" != "$sel" ]; then
    printf 'pr watch returned selector %s, expected %s\n' "${ret_sel:-none}" "$sel"
    return 1
  fi
  ret_full=$(piw_resolve_commit_in_wt "$wt" "$ret_sha" 2>/dev/null || printf '%s' "$ret_sha")
  if [ -z "$ret_full" ] || { [ "$ret_full" != "$frozen_src" ] && [[ "$frozen_src" != "$ret_full"* || "${#ret_full}" -lt 12 ]]; }; then
    printf 'pr watch followed moved head %s != frozen %s for selector %s\n' "${ret_full:-none}" "$frozen_src" "$sel"
    return 1
  fi
  if [ "$ret_state" != COMPLETED ] || [ "$ret_result" != SUCCESSFUL ]; then
    printf 'pr watch selector %s on %s is %s/%s\n' "$sel" "$frozen_src" "${ret_state:-UNKNOWN}" "${ret_result:-UNKNOWN}"
    return 1
  fi
  return 0
}

piw_send_saved_delivery() {  # <target-id> <message>
  local target_id=$1 msg=$2
  [ "${FM_PIW_DELIVER_DRY_FAIL:-0}" != 1 ] || return 1
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-send.sh" "fm-$target_id" "$msg" >/dev/null
}

cmd=${1:-}
[ -n "$cmd" ] || { usage; exit 1; }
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
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --pr-url) pr_url=${2:-}; shift 2 ;;
        --worktree) wt=${2:-}; shift 2 ;;
        --submission-id) submission_id=${2:-}; shift 2 ;;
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
    pr_src_raw=$(printf '%s' "$pr_raw" | jq -r '.source.commit.hash // ""')
    pr_dest_branch=$(printf '%s' "$pr_raw" | jq -r '.destination.branch.name // ""')
    pr_dest_raw=$(printf '%s' "$pr_raw" | jq -r '.destination.commit.hash // ""')
    [ "$pr_dest_branch" = "$policy_dest" ] || {
      echo "error: PR destination '$pr_dest_branch' does not match policy destination '$policy_dest'" >&2
      exit 1
    }
    pr_src_full=$(piw_resolve_commit_in_wt "$wt" "$pr_src_raw") || {
      echo "error: cannot resolve remote PR source commit '$pr_src_raw' in $wt" >&2
      exit 1
    }
    [ "$local_head" = "$pr_src_full" ] || {
      echo "error: clean local HEAD ($local_head) does not match remote PR source ($pr_src_full); push before requesting review" >&2
      exit 1
    }
    pr_dest_full=$(piw_resolve_commit_in_wt "$wt" "$pr_dest_raw") || pr_dest_full=$pr_dest_raw
    [ -n "$pr_dest_full" ] || {
      echo "error: PR destination commit missing from remote payload" >&2
      exit 1
    }
    pr_body=$(bitbucket-axi pr view "$FM_PR_NUMBER" --full -R "$FM_PR_PATH" 2>/dev/null) || {
      echo "error: failed to read full PR description via bitbucket-axi pr view --full" >&2
      exit 1
    }
    result_file="$DATA/$id/result.md"
    [ -s "$result_file" ] || {
      echo "error: $result_file is missing or empty; worker must submit initial evidence before requesting review" >&2
      exit 1
    }
    result_sha=$(fm_piw_sha256_file "$result_file")
    pr_body_sha=$(fm_piw_sha256_text "$pr_body")
    policy_sha=$(printf '%s' "$state_json" | jq -c '.policy' | { if command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print $1}'; else sha256sum | awk '{print $1}'; fi; })
    brief_file="$DATA/$id/brief.md"
    intent_sha=
    [ ! -f "$brief_file" ] || intent_sha=$(fm_piw_sha256_file "$brief_file")
    fingerprint=$(fm_piw_sha256_text "$pr_src_full:$pr_dest_full:$pr_body_sha:$result_sha:$intent_sha:$policy_sha")

    cur_gen=$(printf '%s' "$state_json" | jq -r '.current_generation')
    cur_fp=
    cur_sub=
    if [ "$cur_gen" -gt 0 ]; then
      cur_fp=$(printf '%s' "$state_json" | jq -r --arg g "$cur_gen" '.generations[$g].fingerprint // ""')
      cur_sub=$(printf '%s' "$state_json" | jq -r --arg g "$cur_gen" '.generations[$g].submission_id // ""')
    fi
    if [ "$cur_gen" -gt 0 ] && { [ "$fingerprint" = "$cur_fp" ] || { [ -n "$submission_id" ] && [ "$submission_id" = "$cur_sub" ]; }; }; then
      reviewer_id=$(printf '%s' "$state_json" | jq -r '.reviewer_task_id')
      jq -cn --argjson gen "$cur_gen" --arg reviewer "$reviewer_id" --arg fp "$fingerprint" '
        {generation: $gen, reused: true, reviewer_task_id: $reviewer, needs_reviewer_assign: ($reviewer == ""), fingerprint: $fp}'
      exit 0
    fi

    new_gen=$((cur_gen + 1))
    snap_dir="$DATA/$id/snapshots/gen-$new_gen"
    mkdir -p "$snap_dir"
    cp -- "$result_file" "$snap_dir/result.md"
    printf '%s' "$pr_body" > "$snap_dir/pr-body.md"
    printf '%s\n' "$pr_raw" > "$snap_dir/pr.json"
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
      --arg snap "$snap_dir" '
      .current_generation = $gn
      | .ready = false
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
          intent_sha256: $intent_sha,
          policy_sha256: $policy_sha,
          snapshot_dir: $snap,
          status: "pending_review",
          verdict: null
        }')
    piw_write_state "$state_file" "$updated"
    reviewer_id=$(printf '%s' "$updated" | jq -r '.reviewer_task_id')
    jq -cn --argjson gen "$new_gen" --arg reviewer "$reviewer_id" --arg fp "$fingerprint" '
      {generation: $gen, reused: false, reviewer_task_id: $reviewer, needs_reviewer_assign: ($reviewer == ""), fingerprint: $fp}'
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
    case "$gen" in ''|*[!0-9]*) echo "error: --generation must be a positive integer" >&2; exit 1 ;; esac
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
      delivery_id="$id:$direction:gen-$gen:$(fm_piw_sha256_text "$message")"
      saved_msg=$message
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
    wt=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --generation) gen=${2:-}; shift 2 ;;
        --worktree) wt=${2:-}; shift 2 ;;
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
    frozen_src=$(printf '%s' "$gen_json" | jq -r '.source_commit')
    watch_timeout=$(printf '%s' "$state_json" | jq -r '.policy.timeouts.pipeline_register_seconds // 60')
    req_selectors=$(printf '%s' "$state_json" | jq -r '.policy.required_selectors[]')
    ai_mode=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.mode')
    sig_type=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.completion_signal.type // ""')
    sig_selector=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.completion_signal.selector // ""')
    while IFS= read -r sel; do
      [ -n "$sel" ] || continue
      if ! err=$(piw_watch_and_verify_selector "$FM_PR_NUMBER" "$FM_PR_PATH" "$sel" "$frozen_src" "$watch_timeout" "$wt"); then
        echo "error: $err" >&2
        exit 1
      fi
    done <<EOF
$req_selectors
EOF
    if [ "$ai_mode" = bot ] && [ "$sig_type" = pipeline_selector ] && [ -n "$sig_selector" ]; then
      if ! err=$(piw_watch_and_verify_selector "$FM_PR_NUMBER" "$FM_PR_PATH" "$sig_selector" "$frozen_src" "$watch_timeout" "$wt"); then
        echo "error: $err" >&2
        exit 1
      fi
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
    verification_file="$DATA/$id/verification.md"
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --generation) gen=${2:-}; shift 2 ;;
        --reviewer-id) reviewer_id=${2:-}; shift 2 ;;
        --outcome) outcome=${2:-}; shift 2 ;;
        --failed-stages) failed_stages=${2:-}; shift 2 ;;
        --verification-file) verification_file=${2:-}; shift 2 ;;
        *) echo "error: unknown flag '$1'" >&2; exit 1 ;;
      esac
    done
    case "$gen" in ''|*[!0-9]*) echo "error: --generation must be a positive integer" >&2; exit 1 ;; esac
    [ "$gen" -ge 1 ] || { echo "error: --generation must be >= 1" >&2; exit 1; }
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
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [ "$gen" -lt "$cur_gen" ]; then
      updated=$(printf '%s' "$state_json" | jq -c \
        --argjson gn "$gen" \
        --arg rev "$reviewer_id" \
        --arg out "$outcome" \
        --arg now "$now" '
        .historical_verdicts += [{generation: $gn, reviewer_id: $rev, outcome: $out, recorded_at: $now, ignored_as_stale: true}]
        | .updated_at = $now')
      piw_write_state "$state_file" "$updated"
      jq -cn --argjson gn "$gen" --argjson cur "$cur_gen" '{generation: $gn, current_generation: $cur, stale_generation: true, ready: false}'
      exit 0
    fi

    existing_outcome=$(printf '%s' "$state_json" | jq -r --arg g "$gen" '.generations[$g].verdict.outcome // ""')
    if [ "$existing_outcome" = "$outcome" ]; then
      ready_now=$(printf '%s' "$state_json" | jq -r '.ready')
      escalated_now=$(printf '%s' "$state_json" | jq -r '.escalated')
      jq -cn --argjson gn "$gen" --arg out "$outcome" --argjson ready "$ready_now" --argjson esc "$escalated_now" '
        {generation: $gn, outcome: $out, duplicate: true, ready: $ready, escalated: $esc}'
      exit 0
    fi

    verif_sha=
    if [ "$outcome" = pass ]; then
      [ -s "$verification_file" ] || {
        echo "error: pass verdict requires non-empty verification report at $verification_file" >&2
        exit 1
      }
      verif_sha=$(fm_piw_sha256_file "$verification_file")
    fi

    stages_json='[]'
    if [ "$outcome" = fail ] && [ -n "$failed_stages" ]; then
      IFS=, read -r -a stage_arr <<< "$failed_stages"
      for st in "${stage_arr[@]}"; do
        case "$st" in
          intent_scope|acceptance_evidence|ci_bot_findings|pr_body) ;;
          *) echo "error: invalid failed stage '$st'" >&2; exit 1 ;;
        esac
      done
      stages_json=$(printf '%s\n' "${stage_arr[@]}" | jq -R . | jq -s .)
    fi

    updated=$(printf '%s' "$state_json" | jq -c \
      --arg g "$gen" \
      --argjson gn "$gen" \
      --arg rev "$reviewer_id" \
      --arg out "$outcome" \
      --arg verif_sha "$verif_sha" \
      --arg verif_file "$verification_file" \
      --arg now "$now" \
      --argjson stages "$stages_json" '
      .generations[$g].status = $out
      | .generations[$g].verdict = {
          outcome: $out,
          reviewer_id: $rev,
          failed_stages: $stages,
          verification_file: $verif_file,
          verification_sha256: $verif_sha,
          recorded_at: $now
        }
      | .updated_at = $now
      | if $out == "pass" then
          .approved_generation = $gn
        elif $out == "fail" then
          .ready = false
          | .approved_generation = null
          | .task_rounds_used += 1
          | reduce $stages[] as $s (.; .stage_rounds_used[$s] = ((.stage_rounds_used[$s] // 0) + 1))
          | .policy.limits.max_stage_rounds as $max_stage
          | if (.task_rounds_used >= .policy.limits.max_task_rounds)
               or any(.stage_rounds_used[]; . >= $max_stage) then
              .escalated = true
              | .escalation_reason = "round_limit_reached"
            else . end
        else
          .ready = false
          | .approved_generation = null
        end')
    piw_write_state "$state_file" "$updated"
    printf '%s\n' "$updated" | jq -c '{
      generation: .current_generation,
      outcome: .generations[(.current_generation | tostring)].verdict.outcome,
      task_rounds_used: .task_rounds_used,
      stage_rounds_used: .stage_rounds_used,
      escalated: .escalated,
      escalation_reason: .escalation_reason,
      approved_generation: .approved_generation,
      ready: .ready
    }'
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
    if [ "$cur_gen" -lt 1 ] || [ "$app_gen" != "$cur_gen" ]; then
      reasons+=("current generation $cur_gen has no passing verdict")
    fi

    if [ "${#reasons[@]}" -eq 0 ]; then
      gen_json=$(printf '%s' "$state_json" | jq -c --arg g "$cur_gen" '.generations[$g]')
      pr_url=$(printf '%s' "$gen_json" | jq -r '.pr_url')
      fm_pr_url_parse "$pr_url" || reasons+=("invalid PR URL $pr_url")
    fi

    if [ "${#reasons[@]}" -eq 0 ]; then
      frozen_src=$(printf '%s' "$gen_json" | jq -r '.source_commit')
      frozen_dest_branch=$(printf '%s' "$gen_json" | jq -r '.destination_branch')
      frozen_dest_commit=$(printf '%s' "$gen_json" | jq -r '.destination_commit')
      frozen_body_sha=$(printf '%s' "$gen_json" | jq -r '.pr_body_sha256')
      frozen_result_sha=$(printf '%s' "$gen_json" | jq -r '.result_sha256')
      frozen_verif_file=$(printf '%s' "$gen_json" | jq -r '.verdict.verification_file')
      frozen_verif_sha=$(printf '%s' "$gen_json" | jq -r '.verdict.verification_sha256')

      live_result_sha=$(fm_piw_sha256_file "$DATA/$id/result.md" 2>/dev/null || true)
      [ "$live_result_sha" = "$frozen_result_sha" ] || reasons+=("result.md changed after review")
      live_verif_sha=$(fm_piw_sha256_file "$frozen_verif_file" 2>/dev/null || true)
      [ "$live_verif_sha" = "$frozen_verif_sha" ] || reasons+=("verification.md changed after review")

      if ! live_pr=$(bitbucket-axi api "/repositories/$FM_PR_PATH/pullrequests/$FM_PR_NUMBER" --json 2>/dev/null) || [ -z "$live_pr" ]; then
        reasons+=("cannot read live PR $pr_url")
      else
        live_state=$(printf '%s' "$live_pr" | jq -r '.state // ""')
        live_src_raw=$(printf '%s' "$live_pr" | jq -r '.source.commit.hash // ""')
        live_dest_branch=$(printf '%s' "$live_pr" | jq -r '.destination.branch.name // ""')
        live_dest_raw=$(printf '%s' "$live_pr" | jq -r '.destination.commit.hash // ""')
        [ "$live_state" = OPEN ] || reasons+=("PR state is $live_state, expected OPEN")
        live_src=$(piw_resolve_commit_in_wt "$wt" "$live_src_raw" 2>/dev/null || printf '%s' "$live_src_raw")
        [ "$live_src" = "$frozen_src" ] || reasons+=("PR source commit changed ($live_src != $frozen_src)")
        [ "$live_dest_branch" = "$frozen_dest_branch" ] || reasons+=("PR destination branch changed ($live_dest_branch != $frozen_dest_branch)")
        live_dest=$(piw_resolve_commit_in_wt "$wt" "$live_dest_raw" 2>/dev/null || printf '%s' "$live_dest_raw")
        [ "$live_dest" = "$frozen_dest_commit" ] || reasons+=("PR destination commit moved ($live_dest != $frozen_dest_commit)")
      fi

      if live_body=$(bitbucket-axi pr view "$FM_PR_NUMBER" --full -R "$FM_PR_PATH" 2>/dev/null); then
        live_body_sha=$(fm_piw_sha256_text "$live_body")
        [ "$live_body_sha" = "$frozen_body_sha" ] || reasons+=("PR description changed after review")
      else
        reasons+=("cannot read live PR description")
      fi

      # Required Bitbucket pipelines for exact PR and source commit.
      req_selectors=$(printf '%s' "$state_json" | jq -r '.policy.required_selectors[]')
      ai_mode=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.mode')
      sig_type=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.completion_signal.type // ""')
      sig_selector=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.completion_signal.selector // ""')
      watch_timeout=$(printf '%s' "$state_json" | jq -r '.policy.timeouts.pipeline_register_seconds // 60')
      pr_help_watch=$(bitbucket-axi pr --help 2>&1 || true)

      if [ -n "$req_selectors" ] || { [ "$ai_mode" = bot ] && [ "$sig_type" = pipeline_selector ]; }; then
        if printf '%s' "$pr_help_watch" | grep -q 'watch'; then
          while IFS= read -r sel; do
            [ -n "$sel" ] || continue
            if ! watch_err=$(piw_watch_and_verify_selector "$FM_PR_NUMBER" "$FM_PR_PATH" "$sel" "$frozen_src" "$watch_timeout" "$wt"); then
              reasons+=("$watch_err")
            fi
          done <<EOF
$req_selectors
EOF
          if [ "$ai_mode" = bot ] && [ "$sig_type" = pipeline_selector ] && [ -n "$sig_selector" ]; then
            if ! watch_err=$(piw_watch_and_verify_selector "$FM_PR_NUMBER" "$FM_PR_PATH" "$sig_selector" "$frozen_src" "$watch_timeout" "$wt"); then
              reasons+=("$watch_err")
            fi
          fi
        fi
        if ! pipes_json=$(bitbucket-axi api "/repositories/$FM_PR_PATH/pullrequests/$FM_PR_NUMBER/pipelines" --json 2>/dev/null) || [ -z "$pipes_json" ]; then
          reasons+=("cannot read PR pipelines for $pr_url")
        else
          while IFS= read -r sel; do
            [ -n "$sel" ] || continue
            sel_status=$(printf '%s' "$pipes_json" | jq -r --arg sel "$sel" --arg sha "$frozen_src" '
              (if type == "object" and (.values | type) == "array" then .values elif type == "array" then . else [] end)
              | map(select(
                  (.target.selector.pattern // .target.selector.name // "") == $sel
                  and ((.target.commit.hash // "") == $sha or ($sha | startswith(.target.commit.hash // "__never__")))
                ))
              | sort_by(.build_number // 0, .created_on // "")
              | last
              | if . == null then "MISSING"
                elif (.state.name // "") != "COMPLETED" then "PENDING:" + (.state.name // "UNKNOWN")
                elif (.state.result.name // "") != "SUCCESSFUL" then "FAILED:" + (.state.result.name // "UNKNOWN")
                else "SUCCESSFUL" end')
            [ "$sel_status" = SUCCESSFUL ] || reasons+=("required pipeline '$sel' on $frozen_src is $sel_status")
          done <<EOF
$req_selectors
EOF
          if [ "$ai_mode" = bot ] && [ "$sig_type" = pipeline_selector ]; then
            bot_pipe_status=$(printf '%s' "$pipes_json" | jq -r --arg sel "$sig_selector" --arg sha "$frozen_src" '
              (if type == "object" and (.values | type) == "array" then .values elif type == "array" then . else [] end)
              | map(select(
                  (.target.selector.pattern // .target.selector.name // "") == $sel
                  and ((.target.commit.hash // "") == $sha or ($sha | startswith(.target.commit.hash // "__never__")))
                ))
              | sort_by(.build_number // 0, .created_on // "")
              | last
              | if . == null then "MISSING"
                elif (.state.name // "") != "COMPLETED" then "PENDING:" + (.state.name // "UNKNOWN")
                elif (.state.result.name // "") != "SUCCESSFUL" then "FAILED:" + (.state.result.name // "UNKNOWN")
                else "SUCCESSFUL" end')
            [ "$bot_pipe_status" = SUCCESSFUL ] || reasons+=("AI review pipeline '$sig_selector' on $frozen_src is $bot_pipe_status")
          fi
        fi
      fi

      # Bot findings disposition across all comment pages.
      if [ "$ai_mode" = bot ]; then
        if ! comments_json=$(bitbucket-axi pr comments "$FM_PR_NUMBER" --json -R "$FM_PR_PATH" 2>/dev/null) || [ -z "$comments_json" ]; then
          reasons+=("cannot read PR comments via bitbucket-axi pr comments --json")
        else
          bot_uuid=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.bot_identity.uuid // ""')
          bot_user=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.bot_identity.username // ""')
          bot_disp=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.bot_identity.display_name // ""')
          sig_marker=$(printf '%s' "$state_json" | jq -r '.policy.ai_review.completion_signal.marker // ""')
          if [ "$sig_type" = comment_marker ]; then
            has_marker=$(printf '%s' "$comments_json" | jq -r \
              --arg bu "$bot_uuid" --arg bn "$bot_user" --arg bd "$bot_disp" --arg mk "$sig_marker" '
              (if type == "object" and (.values | type) == "array" then .values elif type == "array" then . else [] end)
              | map(select(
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
            --arg bu "$bot_uuid" --arg bn "$bot_user" --arg bd "$bot_disp" --arg mk "$sig_marker" '
            (if type == "object" and (.values | type) == "array" then .values elif type == "array" then . else [] end) as $all
            | [ $all[] | select(
                ((.deleted // false) | not)
                and (($bu != "" and (.user.uuid // "") == $bu)
                     or ($bn != "" and (.user.username // .user.nickname // "") == $bn)
                     or ($bd != "" and (.user.display_name // "") == $bd))
                and ($mk == "" or ((.content.raw // "") | contains($mk) | not))
                and ((.resolved // false) | not)
              ) ] as $findings
            | [ $findings[] | select(
                .id as $fid
                | ([ $all[] | select(
                    ((.deleted // false) | not)
                    and (.parent.id // null) == $fid
                    and (($bu == "" or (.user.uuid // "") != $bu)
                         and ($bn == "" or (.user.username // .user.nickname // "") != $bn)
                         and ($bd == "" or (.user.display_name // "") != $bd))
                    and (((.content.raw // "") | length) > 0)
                  ) ] | length) == 0
              ) | .id ]
            | map(tostring) | join(",")')
          if [ -n "$unresolved" ]; then
            reasons+=("unresolved AI bot findings: $unresolved")
          fi
        fi
      fi
    fi

    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [ "${#reasons[@]}" -eq 0 ]; then
      updated=$(printf '%s' "$state_json" | jq -c --arg now "$now" '
        .ready = true | .ready_at = $now | .unready_reasons = [] | .updated_at = $now')
      piw_write_state "$state_file" "$updated"
      jq -cn --argjson gen "$cur_gen" '{ready: true, generation: $gen, unready_reasons: []}'
      exit 0
    else
      reasons_json=$(printf '%s\n' "${reasons[@]}" | jq -R . | jq -s .)
      updated=$(printf '%s' "$state_json" | jq -c --arg now "$now" --argjson r "$reasons_json" '
        .ready = false | .unready_reasons = $r | .updated_at = $now')
      piw_write_state "$state_file" "$updated"
      jq -cn --argjson gen "$cur_gen" --argjson r "$reasons_json" '{ready: false, generation: $gen, unready_reasons: $r}'
      exit 1
    fi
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
