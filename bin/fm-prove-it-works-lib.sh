#!/usr/bin/env bash
# Shared policy, preflight, and review-lifecycle helpers for prove-it-works mode.
# Sourced by bin/fm-prove-it-works.sh. All mutable state lives under
# $STATE/<task-id>.piw-review.json (locked via .piw-review-<id>.lock) and
# generation snapshots live beside the working result and under its snapshots/.

_FM_PIW_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"

# shellcheck source=bin/fm-pr-lib.sh
. "$_FM_PIW_LIB_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$_FM_PIW_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$_FM_PIW_LIB_DIR/fm-timeout-lib.sh"

fm_piw_sha256_file() {  # <path>
  [ -f "$1" ] || { printf '\n'; return 1; }
  fm_pr_sha256 "$1"
}

fm_piw_sha256_text() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    return 1
  fi
}

fm_piw_policy_path() {  # <config-dir> <project-name>
  local config=$1 project=$2 dir
  dir=${FM_PIW_POLICY_DIR:-$config/prove-it-works}
  printf '%s/%s.json\n' "$dir" "$project"
}

fm_piw_state_path() {  # <state-dir> <task-id>
  printf '%s/%s.piw-review.json\n' "$1" "$2"
}

# Extract workspace/repo from a Bitbucket origin remote URL (https or ssh).
fm_piw_bitbucket_slug_from_remote() {  # <url>
  local url=$1 slug
  case "$url" in
    https://bitbucket.org/*|http://bitbucket.org/*)
      slug=${url#*bitbucket.org/} ;;
    git@bitbucket.org:*)
      slug=${url#git@bitbucket.org:} ;;
    ssh://git@bitbucket.org/*|ssh://git@ssh.bitbucket.org/*)
      slug=${url#*bitbucket.org/} ;;
    *)
      return 1 ;;
  esac
  slug=${slug%.git}
  slug=${slug%/}
  case "$slug" in
    */*/*|/*|*/|'') return 1 ;;
    */*) printf '%s\n' "$slug" ;;
    *) return 1 ;;
  esac
}

# Validate and normalize a project policy JSON file, printing normalized JSON to stdout.
fm_piw_policy_read_normalized() {  # <policy-file> [<project-dir>] [<checklist-override>]
  local policy_file=$1 project_dir=${2:-} checklist_override=${3:-}
  local norm repo destination ai_mode no_review_ev origin_url origin_slug
  command -v jq >/dev/null 2>&1 || {
    echo "error: jq is required to parse prove-it-works policy" >&2
    return 1
  }
  [ -f "$policy_file" ] && [ ! -L "$policy_file" ] && [ -r "$policy_file" ] || {
    echo "error: prove-it-works policy file missing or unreadable: $policy_file" >&2
    return 1
  }
  if ! norm=$(jq -c --arg cl_override "$checklist_override" '
    if type != "object" then error("policy must be a JSON object") else . end
    | if (.repository | type) != "string" or (.repository | test("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$") | not) then
        error("policy.repository must be <workspace>/<repo>")
      else . end
    | if (.destination | type) != "string" or (.destination | length) == 0 then
        error("policy.destination must be a non-empty branch name")
      else . end
    | if (.required_selectors | type) != "array"
        or any(.required_selectors[]; (type != "string") or (length == 0) or test("[\\r\\n]")) then
        error("policy.required_selectors must be an array of non-empty strings")
      else . end
    | if (.ai_review | type) != "object" then
        error("policy.ai_review must be an object")
      else . end
    | if .ai_review.mode == "bot" then
        if ((.ai_review.bot_identity.uuid // "") == ""
            and (.ai_review.bot_identity.username // "") == ""
            and (.ai_review.bot_identity.display_name // "") == "") then
          error("policy.ai_review.bot_identity requires uuid, username, or display_name")
        elif (.ai_review.completion_signal.type == "pipeline_selector"
              and (.ai_review.completion_signal.selector | type == "string" and length > 0 and (test("[\\r\\n]") | not))) then .
        elif (.ai_review.completion_signal.type == "comment_marker"
              and (.ai_review.completion_signal.marker | type == "string" and length > 0)) then .
        elif (.ai_review.completion_signal.type == "commit_status"
              and (.ai_review.completion_signal.name | type == "string" and length > 0)) then .
        else
          error("policy.ai_review.completion_signal must specify pipeline_selector+selector, comment_marker+marker, or commit_status+name")
        end
      elif .ai_review.mode == "none" then
        if ((.ai_review.no_review_evidence // "") | type) != "string"
           or ((.ai_review.no_review_evidence // "") | length) == 0 then
          error("policy.ai_review.no_review_evidence is required when ai_review.mode is none")
        else . end
      else
        error("policy.ai_review.mode must be bot or none")
      end
    | if ((.ai_review.informational_markers // []) | type) != "array"
        or any((.ai_review.informational_markers // [])[]; (type != "string") or (length == 0)) then
        error("policy.ai_review.informational_markers must be an array of non-empty strings")
      else . end
    | if ((.ai_review.resolution_markers // []) | type) != "array"
        or any((.ai_review.resolution_markers // [])[]; (type != "string") or (length == 0)) then
        error("policy.ai_review.resolution_markers must be an array of non-empty strings")
      else . end
    | if ((.ai_review.reconcile_markers // []) | type) != "array"
        or any((.ai_review.reconcile_markers // [])[]; (type != "string") or (length == 0)) then
        error("policy.ai_review.reconcile_markers must be an array of non-empty strings")
      else . end
    | (.ai_review.wait_seconds // 1800) as $wait
    | if ($wait | type) != "number" or $wait < 1 or $wait > 86400 or ($wait | floor) != $wait then
        error("policy.ai_review.wait_seconds must be a whole number of seconds between 1 and 86400")
      else . end
    | (if $cl_override != "" then $cl_override else (.checklist_timing // "after_request") end) as $cl
    | if ($cl != "after_request" and $cl != "pre_request") then
        error("checklist_timing must be after_request or pre_request")
      else . end
    | {
        repository: .repository,
        destination: .destination,
        required_selectors: (.required_selectors | unique),
        ai_review: .ai_review,
        checklist_timing: $cl,
        limits: {
          max_task_rounds: (.limits.max_task_rounds // 10),
          max_stage_rounds: (.limits.max_stage_rounds // 10)
        },
        timeouts: {
          pipeline_register_seconds: (.timeouts.pipeline_register_seconds // 60),
          bot_publish_seconds: (.timeouts.bot_publish_seconds // 120)
        }
      }
    | if (.limits.max_task_rounds | type) != "number" or .limits.max_task_rounds < 1
         or (.limits.max_stage_rounds | type) != "number" or .limits.max_stage_rounds < 1 then
        error("policy.limits must be positive integers")
      else . end
    | if (.timeouts.pipeline_register_seconds | type) != "number" or .timeouts.pipeline_register_seconds < 1
         or .timeouts.pipeline_register_seconds > 86400
         or (.timeouts.pipeline_register_seconds | floor) != .timeouts.pipeline_register_seconds
         or (.timeouts.bot_publish_seconds | type) != "number" or .timeouts.bot_publish_seconds < 1 then
        error("policy.timeouts must be positive; pipeline_register_seconds must be an integer up to 86400")
      else . end
  ' "$policy_file" 2>&1); then
    echo "error: invalid prove-it-works policy ($policy_file): $norm" >&2
    return 1
  fi
  repo=$(printf '%s' "$norm" | jq -r '.repository')
  destination=$(printf '%s' "$norm" | jq -r '.destination')
  if ! git check-ref-format --branch "$destination" >/dev/null 2>&1; then
    echo "error: invalid policy.destination branch '$destination'" >&2
    return 1
  fi
  if [ -n "$project_dir" ] && [ -d "$project_dir" ]; then
    origin_url=$(git -C "$project_dir" remote get-url origin 2>/dev/null || true)
    if [ -n "$origin_url" ]; then
      if ! origin_slug=$(fm_piw_bitbucket_slug_from_remote "$origin_url"); then
        echo "error: origin remote '$origin_url' in $project_dir is not a Bitbucket Cloud URL" >&2
        return 1
      fi
      if [ "$origin_slug" != "$repo" ]; then
        echo "error: policy.repository '$repo' does not match origin '$origin_slug' in $project_dir" >&2
        return 1
      fi
    fi
    ai_mode=$(printf '%s' "$norm" | jq -r '.ai_review.mode')
    if [ "$ai_mode" = none ]; then
      no_review_ev=$(printf '%s' "$norm" | jq -r '.ai_review.no_review_evidence')
      if [ ! -e "$project_dir/$no_review_ev" ] && [ ! -f "$project_dir/bitbucket-pipelines.yml" ]; then
        echo "error: ai_review.mode=none requires repository evidence ($no_review_ev or bitbucket-pipelines.yml) in $project_dir" >&2
        return 1
      fi
    fi
  fi
  printf '%s\n' "$norm"
}

# Return the first installed definition so a shadowed skill cannot satisfy preflight.
fm_piw_skill_path() {  # <skill-name> <project-dir>
  local skill=$1 project_dir=${2:-} dir dirs=()
  if [ -n "${FM_PIW_SKILL_DIRS:-}" ]; then
    IFS=: read -r -a dirs <<< "$FM_PIW_SKILL_DIRS"
  else
    [ -z "$project_dir" ] || dirs+=("$project_dir/.agents/skills" "$project_dir/.claude/skills" "$project_dir/.pi/skills")
    dirs+=("${HOME:-}/.agents/skills" "${HOME:-}/.claude/skills" "${PI_CODING_AGENT_DIR:-${HOME:-}/.pi/agent}/skills" "${FM_ROOT:-}/skills" "${FM_ROOT:-}/.agents/skills")
  fi
  for dir in "${dirs[@]}"; do
    [ -n "$dir" ] || continue
    if [ -e "$dir/$skill/SKILL.md" ]; then
      [ -s "$dir/$skill/SKILL.md" ] && [ -r "$dir/$skill/SKILL.md" ] || return 1
      printf '%s\n' "$dir/$skill/SKILL.md"
      return 0
    fi
  done
  return 1
}

fm_piw_skill_callable() {  # <skill-name> <SKILL.md path>
  awk -v skill="$1" '
    NR == 1 { if ($0 != "---") exit 1; next }
    /^---$/ { closed = 1; exit }
    $1 == "name:" && $2 == skill { named = 1 }
    $1 == "user-invocable:" && $2 == "false" { disabled = 1 }
    END { if (!closed || !named || disabled) exit 1 }
  ' "$2"
}

fm_piw_go_pikachu_compatible() {  # <SKILL.md path>
  local skill=$1 contract=${1%/*}/references/contract.md
  # Check the published interface rather than a package version or its install path.
  [ -r "$contract" ] &&
    node --check "${skill%/*}/scripts/init-result.mjs" >/dev/null 2>&1 &&
    grep -Eq '/go-pikachu[[:blank:]]+<[^>]*result\.md[^>]*>' "$skill" "$contract" &&
    awk '
      /^## Why[[:space:]]*$/ { why = 1 }
      /^## How[[:space:]]*$/ { how = 1 }
      /^## Evidences[[:space:]]*$/ { evidence = 1 }
      /^## Reviewer verdict[[:space:]]*$/ { review = 1 }
      END { if (!(why && how && evidence && review)) exit 1 }
    ' "$contract"
}

# Check bitbucket-axi binary, required subcommands/flags, auth, and repo access.
fm_piw_check_bitbucket_cli() {  # <repository>
  local repo=$1 help_api help_pr repo_json
  if ! command -v bitbucket-axi >/dev/null 2>&1; then
    echo "blocked: bitbucket-axi is not on PATH (resolve with 'mise which bitbucket-axi' or install bitbucket-axi)" >&2
    return 1
  fi
  help_api=$(bitbucket-axi api --help 2>&1 || true)
  help_pr=$(bitbucket-axi pr --help 2>&1 || true)
  if ! printf '%s' "$help_api" | grep -q -- '--json'; then
    echo "blocked: installed bitbucket-axi lacks 'api --json' machine output; upgrade bitbucket-axi on this host" >&2
    return 1
  fi
  case "$help_pr" in
    *comments*) ;;
    *)
      echo "blocked: installed bitbucket-axi lacks 'pr comments' command; upgrade bitbucket-axi on this host" >&2
      return 1 ;;
  esac
  case "$help_pr" in
    *--full*) ;;
    *)
      echo "blocked: installed bitbucket-axi lacks 'pr view --full'; upgrade bitbucket-axi on this host" >&2
      return 1 ;;
  esac
  case "$help_pr" in
    *watch*) ;;
    *)
      echo "blocked: installed bitbucket-axi lacks 'pr watch'; upgrade bitbucket-axi on this host" >&2
      return 1 ;;
  esac
  if ! printf '%s\n' "$help_pr" | grep -E '^[[:space:]]*--json.*(all pages|all comment pages)' >/dev/null ||
     ! printf '%s\n' "$help_pr" | grep -q -- '--parent' ||
     ! printf '%s\n' "$help_pr" | grep -q -- 'pull-requests:<pattern>'; then
    echo "blocked: installed bitbucket-axi lacks paginated comment JSON, threaded replies, or native PR watch selectors; upgrade bitbucket-axi on this host" >&2
    return 1
  fi
  if ! bitbucket-axi config status >/dev/null 2>&1; then
    echo "blocked: bitbucket-axi credentials are not configured (run 'bitbucket-axi config set')" >&2
    return 1
  fi
  if ! repo_json=$(bitbucket-axi api "/repositories/$repo" --json 2>/dev/null) || [ -z "$repo_json" ]; then
    echo "blocked: bitbucket-axi cannot read repository '$repo' (check token scope and repository access)" >&2
    return 1
  fi
  if ! printf '%s' "$repo_json" | jq -e 'type == "object" and (.slug | type) == "string"' >/dev/null 2>&1; then
    echo "blocked: bitbucket-axi repository read for '$repo' returned unexpected payload" >&2
    return 1
  fi
  if ! bitbucket-axi pr list --limit 1 -R "$repo" >/dev/null 2>&1; then
    echo "blocked: bitbucket-axi cannot list pull requests on '$repo'" >&2
    return 1
  fi
  return 0
}

# Read all pages of a Bitbucket collection. Only follow native Bitbucket v2 repository links.
fm_piw_bitbucket_values() {  # <repo-api-path> [api arguments for first page]
  local path=$1 page next seen=$'\n'
  shift
  while [ -n "$path" ]; do
    case "$seen" in *$'\n'"$path"$'\n'*) return 1 ;; esac
    seen+="$path"$'\n'
    page=$(bitbucket-axi api "$path" --json "$@") || return 1
    set --
    jq -ce 'select((.values | type) == "array") | .values' <<< "$page" || return 1
    next=$(jq -er '.next // "" | strings' <<< "$page") || return 1
    case "$next" in
      '') return 0 ;;
      https://api.bitbucket.org/2.0/repositories/*) path=${next#https://api.bitbucket.org/2.0} ;;
      *) return 1 ;;
    esac
  done
}

# Existing policies may use a bare selector pattern. Qualify it against this PR's own builds.
fm_piw_resolve_pipeline_selector() {  # <repo> <pr-num> <full-head> <bare-selector>
  local pages
  pages=$(fm_piw_bitbucket_values "/repositories/$1/pipelines" --field "target.commit.hash=$3") || return 1
  jq -ser --argjson pr "$2" --arg sha "$3" --arg pattern "$4" '
    [ .[][] | .target | select(.type == "pipeline_pullrequest_target" and .pullrequest.id == $pr and .commit.hash == $sha)
      | .selector | select(.pattern == $pattern)
      | if .type == "pull-requests" then "pull-requests:" + .pattern
        elif .type == "branches" then "branch:" + .pattern
        elif .type == "custom" then "custom:" + .pattern
        else empty end ]
    | unique | select(length == 1) | .[0]' <<< "$pages"
}

fm_piw_commit_status_json() {  # <repo> <pr-num> <full-head> <exact-status-name>
  local pages
  pages=$(fm_piw_bitbucket_values "/repositories/$1/pullrequests/$2/statuses") || return 1
  jq -ser --arg sha "$3" --arg name "$4" '
    # Bitbucket emits UTC with optional fractional seconds and either UTC suffix.
    def timekey:
      capture("^(?<seconds>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:[.](?<fraction>[0-9]{1,9}))?(?:Z|[+]00:00)$") as $t
      | $t.seconds + ((($t.fraction // "") + "000000000")[:9]);
    def commit:
      (.links.commit.href // "") | capture("^https://api[.]bitbucket[.]org/2[.]0/repositories/[^/]+/[^/]+/commit/(?<hash>[0-9a-f]{40})/?$").hash;
    [ .[][] | select(.name == $name) | . + {head: ([commit][0] // null)} ]
    | if any(.[]; .head == null) then "UNATTRIBUTED"
      else map(select(.head == $sha))
        | if length == 0 then "MISSING"
          else map(. + {created: ([.created_on | strings | timekey][0] // null), updated: ([.updated_on | strings | timekey][0] // null)})
            | if any(.[]; .created == null or .updated == null or (.key | type != "string" or length == 0)) then "INVALID"
              else group_by(.key)
                | map((map(.updated) | max) as $updated | map(select(.updated == $updated)))
                | add
                | (map(.created) | max) as $created
                | map(select(.created == $created))
                | if (map(.state // "UNKNOWN") | unique | length) == 1 then
                    .[0] | {state, description, key, created_on, updated_on}
                  else "CONFLICTING" end
              end
          end
      end' <<< "$pages"
}

fm_piw_commit_status() {  # <repo> <pr-num> <full-head> <exact-status-name>
  local status
  status=$(fm_piw_commit_status_json "$@") || return 1
  case "$status" in
    '{'*) jq -er '.state' <<< "$status" ;;
    *) printf '%s\n' "$status" ;;
  esac
}

fm_piw_iso_epoch() {  # <bitbucket-iso-timestamp>
  jq -nr --arg t "$1" '
    $t | sub("[.][0-9]+"; "") | sub("[+]00:00$"; "Z")
    | try fromdateiso8601 catch empty'
}

# Assess documented AI review evidence for one frozen revision against the policy.
# Prints one JSON object and never fails on a read error: the verdict reports it instead.
# status: not_requested | waiting | externally_blocked | observed | substituted
fm_piw_ai_review_refresh() {  # <policy-json> <ai-review-record-or-null> <repo> <pr-num> <full-head>
  local policy=$1 record=$2 repo=$3 pr=$4 head=$5 name wait status_json fetched=false
  name=$(jq -r '.ai_review.completion_signal.name // ""' <<< "$policy") || return 1
  wait=$(jq -r '.ai_review.wait_seconds // 1800' <<< "$policy") || return 1
  status_json=$(fm_piw_commit_status_json "$repo" "$pr" "$head" "$name") && fetched=true
  jq -nc --argjson policy "$policy" --argjson record "${record:-null}" \
    --arg raw "${status_json:-}" --argjson fetched "$fetched" \
    --argjson now "$(date +%s)" --arg name "$name" --argjson wait "$wait" --arg head "$head" '
    def iso_epoch: sub("[.][0-9]+"; "") | sub("[+]00:00$"; "Z") | try fromdateiso8601 catch null;
    def epoch_iso: strftime("%Y-%m-%dT%H:%M:%SZ");
    def hit($markers; $text): any($markers[]; . as $m | ($text // "") | contains($m));
    def reviewed($name; $description):
      "AI review status \($name | tojson) on \($head) recorded a real review"
      + (if ($description // "") == "" then "" else " (\($description))" end);
    ($record // {}) as $r
    | (if $fetched then ($raw | if startswith("{") or startswith("[") then fromjson else . end) else "UNREADABLE" end) as $status
    | (($status | type) == "object") as $is_obj
    | ($policy.ai_review.reconcile_markers // []) as $reconcile
    | (if ($r.substitution // null) != null then "substituted"
       elif ($is_obj and $status.state == "SUCCESSFUL" and (hit($reconcile; $status.description) | not)) then "observed"
       else null end) as $kind
    | (if ($r.requested_at // null) != null then $r.requested_at
       elif ($is_obj and (($status.created_on // "") | type) == "string" and $status.created_on != "") then $status.created_on
       else null end) as $requested_at
    | (if $requested_at == null then null else (($requested_at | iso_epoch) as $at | if $at == null then null else $at + $wait end) end) as $deadline
    | (if $kind == "substituted" then
         "AI review substituted for \($head) by \($r.substitution.reviewer_id) over \($r.substitution.range) under \($r.substitution.authority)"
       elif $kind == "observed" then reviewed($name; $status.description)
       elif $status == "UNREADABLE" then "cannot read AI review status \($name | tojson) for \($head)"
       elif ($is_obj | not) then
         (if $status == "MISSING" then "AI review status \($name | tojson) has not run on \($head)"
          else "AI review status \($name | tojson) on \($head) is \($status)" end)
       elif $status.state == "SUCCESSFUL" then
         "AI review status \($name | tojson) on \($head) is reconcile-only (\(if ($status.description // "") == "" then "no description" else $status.description end)); this revision has no real review"
       else "AI review status \($name | tojson) on \($head) is \($status.state)" end) as $evidence
    | (if $kind == null and $status == "UNREADABLE" then $evidence
       elif $kind == null and $deadline == null then "\($evidence); no review request recorded for this revision"
       elif $kind == null and $now >= $deadline then "\($evidence); externally blocked since \($deadline | epoch_iso) after \($wait)s"
       elif $kind == null then "\($evidence); waiting until \($deadline | epoch_iso)"
       else $evidence end) as $reason
    | (if $kind != null then $kind
       elif $status == "UNREADABLE" then "waiting"
       elif $deadline == null then "not_requested"
       elif $now >= $deadline then "externally_blocked"
       else "waiting" end) as $state
    | ($r + {source_commit: $head, wait_seconds: $wait, deadline_epoch: $deadline, updated_at: ($now | epoch_iso)}
        + (if $requested_at != null then {requested_at: $requested_at} else {} end)) as $base
    | (if $kind == "observed" then
         $base + {status: "observed", reason: $reason, observed_at: ($status.created_on // ($now | epoch_iso)),
                  observation: {name: $name, state: $status.state, key: $status.key,
                                description: $status.description, created_on: $status.created_on,
                                updated_on: $status.updated_on}}
       elif $kind != null then $base + {status: $kind, reason: $reason}
       else $base + {status: $state, reason: $reason} end) as $next
    | {status: $next.status, satisfied: ($next.status == "observed" or $next.status == "substituted"),
       reason: ($next.reason // ""),
       deadline: (if $next.deadline_epoch == null then null else ($next.deadline_epoch | epoch_iso) end),
       record: $next}'
}

# Verify full preflight for prove-it-works mode. Prints normalized policy JSON on success.
fm_piw_preflight() {  # <fm-root> <fm-home> <config-dir> <project-name> <project-dir> [<role>] [<checklist-timing>]
  local fm_root=$1 fm_home=$2 config=$3 project=$4 project_dir=$5 role=${6:-implementer} checklist=${7:-}
  local posture_line mode yolo forge policy_file policy_json repo skill skill_path required_skills=()
  if ! posture_line=$(FM_HOME="$fm_home" FM_CONFIG_OVERRIDE="$config" "$fm_root/bin/fm-project-mode.sh" "$project" 2>&1); then
    echo "blocked: project '$project' posture invalid: $posture_line" >&2
    return 1
  fi
  read -r mode yolo _ <<EOF
$posture_line
EOF
  if [ "$mode" != prove-it-works ]; then
    echo "blocked: project '$project' is registered as mode=$mode, not prove-it-works" >&2
    return 1
  fi
  if [ "$yolo" != off ]; then
    echo "blocked: prove-it-works requires manual landing (yolo=off)" >&2
    return 1
  fi
  if ! forge=$(FM_HOME="$fm_home" FM_CONFIG_OVERRIDE="$config" "$fm_root/bin/fm-project-mode.sh" --forge "$project" 2>&1); then
    echo "blocked: project '$project' forge invalid: $forge" >&2
    return 1
  fi
  if [ "$forge" != bitbucket ]; then
    echo "blocked: prove-it-works requires forge=bitbucket (got '$forge')" >&2
    return 1
  fi
  policy_file=$(fm_piw_policy_path "$config" "$project")
  policy_json=$(fm_piw_policy_read_normalized "$policy_file" "$project_dir" "$checklist") || return 1
  repo=$(printf '%s' "$policy_json" | jq -r '.repository')
  fm_piw_check_bitbucket_cli "$repo" || return 1
  if ! command -v node >/dev/null 2>&1; then
    echo "blocked: Node.js is required to run the Bounce House evidence tools" >&2
    return 1
  fi
  case "$role" in
    implementer) required_skills=(go-pikachu principle-prove-it-works pr) ;;
    reviewer)    required_skills=(go-pikachu knock-off pr) ;;
    *)
      echo "error: unknown preflight role '$role' (expected implementer or reviewer)" >&2
      return 1 ;;
  esac
  for skill in "${required_skills[@]}"; do
    if ! skill_path=$(fm_piw_skill_path "$skill" "$project_dir"); then
      echo "blocked: required skill '$skill' is not available in the $role worker environment" >&2
      return 1
    fi
    if ! fm_piw_skill_callable "$skill" "$skill_path"; then
      echo "blocked: $role skill '$skill' at $skill_path is not callable" >&2
      return 1
    fi
    if [ "$skill" = go-pikachu ] && ! fm_piw_go_pikachu_compatible "$skill_path"; then
      echo "blocked: $role go-pikachu at $skill_path lacks the callable shared result.md contract; upgrade Bounce House" >&2
      return 1
    fi
    if [ "$skill" = knock-off ] && ! node --check "${skill_path%/*}/scripts/check-evidence.mjs" >/dev/null 2>&1; then
      echo "blocked: reviewer knock-off at $skill_path lacks a runnable evidence checker; upgrade Bounce House" >&2
      return 1
    fi
  done
  printf '%s\n' "$policy_json"
}
