#!/usr/bin/env bash
# Shared policy, preflight, and review-lifecycle helpers for prove-it-works mode.
# Sourced by bin/fm-prove-it-works.sh. All mutable state lives under
# $STATE/<task-id>.piw-review.json (locked via .piw-review-<id>.lock) and
# immutable generation snapshots live under $DATA/<task-id>/snapshots/.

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
    ssh://git@bitbucket.org/*)
      slug=${url#ssh://git@bitbucket.org/} ;;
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
        or any(.required_selectors[]; (type != "string") or (length == 0)) then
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
              and ((.ai_review.completion_signal.selector // "") != "")) then .
        elif (.ai_review.completion_signal.type == "comment_marker"
              and ((.ai_review.completion_signal.marker // "") != "")) then .
        else
          error("policy.ai_review.completion_signal must specify pipeline_selector+selector or comment_marker+marker")
        end
      elif .ai_review.mode == "none" then
        if ((.ai_review.no_review_evidence // "") | type) != "string"
           or ((.ai_review.no_review_evidence // "") | length) == 0 then
          error("policy.ai_review.no_review_evidence is required when ai_review.mode is none")
        else . end
      else
        error("policy.ai_review.mode must be bot or none")
      end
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
         or (.timeouts.bot_publish_seconds | type) != "number" or .timeouts.bot_publish_seconds < 1 then
        error("policy.timeouts must be positive integers")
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

# Check whether a skill directory contains <skill>/SKILL.md in any search root.
fm_piw_skill_present() {  # <skill-name> <project-dir>
  local skill=$1 project_dir=${2:-} dir dirs=()
  if [ -n "${FM_PIW_SKILL_DIRS:-}" ]; then
    IFS=: read -r -a dirs <<< "$FM_PIW_SKILL_DIRS"
  else
    [ -z "$project_dir" ] || dirs+=("$project_dir/.agents/skills")
    dirs+=("${HOME:-}/.agents/skills" "${HOME:-}/.claude/skills" "${FM_ROOT:-}/skills" "${FM_ROOT:-}/.agents/skills")
  fi
  for dir in "${dirs[@]}"; do
    [ -n "$dir" ] || continue
    if [ -f "$dir/$skill/SKILL.md" ]; then
      return 0
    fi
  done
  return 1
}

# Check bitbucket-axi binary, required subcommands/flags, auth, and repo access.
fm_piw_check_bitbucket_cli() {  # <repository> [<role>]
  local repo=$1 role=${2:-implementer} help_root help_pr help_api repo_json
  if ! command -v bitbucket-axi >/dev/null 2>&1; then
    echo "blocked: bitbucket-axi is not on PATH (resolve with 'mise which bitbucket-axi' or install bitbucket-axi)" >&2
    return 1
  fi
  help_root=$(bitbucket-axi --help 2>&1 || true)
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
  if [ "$role" = implementer ]; then
    case "$help_pr" in
      *reply*) ;;
      *)
        echo "blocked: installed bitbucket-axi lacks 'pr reply' command; upgrade bitbucket-axi on this host" >&2
        return 1 ;;
    esac
  fi
  if [ -z "$help_root" ]; then
    echo "blocked: bitbucket-axi --help returned empty output" >&2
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

# Verify full preflight for prove-it-works mode. Prints normalized policy JSON on success.
fm_piw_preflight() {  # <fm-root> <fm-home> <config-dir> <project-name> <project-dir> [<role>] [<checklist-timing>]
  local fm_root=$1 fm_home=$2 config=$3 project=$4 project_dir=$5 role=${6:-implementer} checklist=${7:-}
  local posture_line mode yolo forge policy_file policy_json repo skill required_skills=()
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
  fm_piw_check_bitbucket_cli "$repo" "$role" || return 1
  case "$role" in
    implementer) required_skills=(principle-prove-it-works pr) ;;
    reviewer)    required_skills=(knock-off pr) ;;
    *)
      echo "error: unknown preflight role '$role' (expected implementer or reviewer)" >&2
      return 1 ;;
  esac
  for skill in "${required_skills[@]}"; do
    if ! fm_piw_skill_present "$skill" "$project_dir"; then
      echo "blocked: required skill '$skill' is not available in the $role worker environment" >&2
      return 1
    fi
  done
  printf '%s\n' "$policy_json"
}
