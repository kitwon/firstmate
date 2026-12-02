#!/usr/bin/env bash
# bin/backends/hc.sh - the herdr-core (`hc`) session-provider adapter (EXPERIMENTAL).
#
# herdr-core is the terminal core under Herdr.app: a per-user daemon that keeps
# terminals alive and answers a JSON CLI (`hc run|get|ls|read|send|keys|kill|rm`).
# It is not Herdr 1 (`herdr`, bin/backends/herdr.sh); the two share no socket,
# no id space, and no CLI. Like tmux, hc is a session provider ONLY: the
# worktree provider stays treehouse, driven by fm-spawn.sh through the same
# send/current-path primitives it uses for tmux. docs/hc-backend.md owns the
# user-facing mechanics and limits; this header owns the adapter's design.
# Sourced only through bin/fm-backend.sh's fm_backend_source in normal
# operation; the unit tests source it directly.
#
# docs/hc-backend.md "Runtime auto-detection" owns selection; an open app
# window alone never selects hc. fm_backend_detect owns the check order.
#
# Target string shape: "<session>:<address>". <session> is the hc session the
# terminal lives in (HC_SESSION at spawn time, `default` when unset) and
# <address> is hc's own terminal address (`t7`). Every call re-exports exactly
# that HC_SESSION, so a target keeps naming the core it was created on even when
# the caller's ambient HC_SESSION differs. Measured on hc 0.1.13: HC_SESSION
# wins over an inherited HC_TERMINAL_SOCKET, so a firstmate running inside an hc
# terminal still reaches the recorded core.
#
# Identity: each task terminal carries the labels firstmate.task=<window-label>
# and firstmate.home=<hometag> (bin/fm-backend-hometag-lib.sh). Operations that
# receive an expected label refuse a terminal whose labels do not match, so a
# recorded address can never steer input into another home's terminal. hc
# names are presentation only (the app's sub-agent row label), never identity:
# they allow only 1-32 of [a-z0-9_-], narrower than task ids.
#
# Visibility in Herdr.app: by default a task terminal is a native sub-agent
# of the app-projected Firstmate terminal that spawned it. It carries no
# herdr.space/herdr.tab projection labels, so the app lists it under that
# parent without a pane, using the core --name (a task-title slug). A spawn
# with no verified app-projected parent (a headless core or a plain shell)
# keeps --no-parent and no projection labels. FM_HC_SPACE is the explicit
# shared-space override: it keeps the legacy herdr.space/herdr.tab labels and
# --no-parent, so existing grouped setups are unchanged. Naming a space or tab
# needs the app window and is not done.
#
# Measured limits on hc 0.1.13 and 0.1.14 (docs/hc-backend.md "Limits"):
#   - `hc send` always presses Enter after pasting. There is no paste without
#     submit, so hc cannot type without submitting. `hc send --wait` reports
#     the turn the send started natively, which is what send_text_submit reads.
#   - hc reports one foreground process per terminal (`foreground` in
#     `hc get`), not a process group; when that process is a launcher,
#     agent_state also reads the rest of its process group from local `ps`.
#   - hc has no event push this adapter consumes; supervision polls like tmux.
#
# Binary gate: FM_HC_BIN wins, else `herdr-core`, else `hc` (the release
# asset's name and its CLI alias). `<bin> --version` must report `hc x.y.z`
# at or above FM_BACKEND_HC_MIN_VERSION, and container_ensure additionally
# proves the session speaks protocol generation 1 through `hello`.

# shellcheck source=bin/fm-backend-hometag-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-backend-hometag-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-composer-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-agent-process-lib.sh"

# The verified floor: the oldest herdr-core release every adapter surface
# (including `send --wait` and the `hello` handshake) was exercised against.
FM_BACKEND_HC_MIN_VERSION=0.1.14

# The one protocol generation this adapter speaks.
FM_BACKEND_HC_GENERATION=1

# The hc session a new task is created on: the caller's HC_SESSION, else hc's
# own default session name.
fm_backend_hc_session() {
  printf '%s' "${HC_SESSION:-default}"
}

# fm_backend_hc_bin: the resolved herdr-core binary path, or failure. The
# release asset's own name is `herdr-core`; `hc` is its CLI alias. FM_HC_BIN
# wins so tests and the lab can pin a build; version_check still proves the
# resolved file is herdr-core and no other tool.
fm_backend_hc_bin() {
  if [ -n "${FM_HC_BIN:-}" ]; then
    [ -x "$FM_HC_BIN" ] || return 1
    printf '%s' "$FM_HC_BIN"
    return 0
  fi
  command -v herdr-core 2>/dev/null || command -v hc 2>/dev/null
}

# fm_backend_hc_version_check: refuse loudly on a missing, misnamed, or
# older-than-verified binary. `<bin> --version` must print `hc x.y.z`.
fm_backend_hc_version_check() {
  local bin raw ver major rest minor patch cur min fmaj fmin fpat
  bin=$(fm_backend_hc_bin) || {
    echo "error: backend=hc selected but no 'herdr-core' or 'hc' binary was found on PATH (install Herdr Core per docs/hc-backend.md or set FM_HC_BIN)" >&2
    return 1
  }
  raw=$("$bin" --version 2>/dev/null) \
    || { echo "error: '$bin --version' failed; is herdr-core installed correctly?" >&2; return 1; }
  case "$raw" in
    'hc '[0-9]*.[0-9]*.[0-9]*)
      ver=${raw#hc }
      ver=${ver%%[[:space:]]*}
      ;;
    *)
      echo "error: expected 'hc x.y.z' from '$bin --version' but got '$raw'; refusing to use a binary that is not Herdr Core" >&2
      return 1
      ;;
  esac
  major=${ver%%.*}
  rest=${ver#*.}
  minor=${rest%%.*}
  case "$rest" in
    *.*) patch=${rest#*.} ;;
    *) patch=0 ;;
  esac
  patch=${patch%%[^0-9]*}
  case "$major" in ''|*[!0-9]*) major=0 ;; esac
  case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
  case "$patch" in ''|*[!0-9]*) patch=0 ;; esac
  IFS=. read -r fmaj fmin fpat <<EOF
$FM_BACKEND_HC_MIN_VERSION
EOF
  cur=$((major * 1000000 + minor * 1000 + patch))
  min=$((fmaj * 1000000 + fmin * 1000 + fpat))
  if [ "$cur" -lt "$min" ]; then
    echo "error: herdr-core $ver is older than the verified minimum $FM_BACKEND_HC_MIN_VERSION; update herdr-core before using backend=hc" >&2
    return 1
  fi
  return 0
}

# fm_backend_hc_env_run: run the resolved binary with exactly <session>'s env
# pins. Ambient HC_TERMINAL_* routing markers are always stripped. An
# inherited HC_SOCKET is stripped because hc lets it win over HC_SESSION;
# FM_HC_SOCKET is the deliberate pin used by tests and the lab instead.
fm_backend_hc_env_run() {  # <session> <args...>
  local session=$1 bin
  shift
  bin=$(fm_backend_hc_bin) || {
    echo "error: backend=hc selected but no 'herdr-core' or 'hc' binary was found on PATH (install Herdr Core per docs/hc-backend.md or set FM_HC_BIN)" >&2
    return 1
  }
  if [ -n "${FM_HC_SOCKET:-}" ]; then
    env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u HC_SCOPE \
      HC_SESSION="$session" HC_SOCKET="$FM_HC_SOCKET" "$bin" "$@"
  else
    env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u HC_SCOPE -u HC_SOCKET \
      HC_SESSION="$session" "$bin" "$@"
  fi
}

# fm_backend_hc_cli: run hc against exactly <session>.
# An invalid or empty session is refused: an empty HC_SESSION would let hc
# fall back to whatever core the caller's environment names. stdin is
# detached so hc never consumes a caller's loop input.
fm_backend_hc_cli() {  # <session> <args...>
  local session=$1
  shift
  fm_backend_hc_atom_valid "$session" || { echo "error: refusing hc session '$session'" >&2; return 1; }
  fm_backend_hc_env_run "$session" "$@" </dev/null
}

fm_backend_hc_atom_valid() {  # <value>
  case "$1" in
    ''|-*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

fm_backend_hc_address_valid() {  # <value>
  case "$1" in
    t*) ;;
    *) return 1 ;;
  esac
  case "${1#t}" in
    ''|*[!0123456789abcdefghijklmnopqrstuvwxyz]*) return 1 ;;
  esac
}

# fm_backend_hc_parse_target: split "<session>:<address>" into
# FM_BACKEND_HC_SESSION and FM_BACKEND_HC_ADDRESS, or return 1.
fm_backend_hc_parse_target() {  # <target>
  local target=${1:-}
  FM_BACKEND_HC_SESSION=
  FM_BACKEND_HC_ADDRESS=
  case "$target" in
    *:*:*|:*|*:) return 1 ;;
    *:*) ;;
    *) return 1 ;;
  esac
  fm_backend_hc_atom_valid "${target%%:*}" || return 1
  fm_backend_hc_address_valid "${target#*:}" || return 1
  FM_BACKEND_HC_SESSION=${target%%:*}
  FM_BACKEND_HC_ADDRESS=${target#*:}
}

fm_backend_hc_scoped_label() {  # <window-label>
  printf '%s-%s' "$(fm_backend_hometag)" "$1"
}

# fm_backend_hc_core_sock: the socket the adapter reaches for <session>,
# resolved without contacting hc. Mirrors fm_backend_detect_hc_core_sock,
# which resolves the spawn-time session from the ambient HC_SESSION.
fm_backend_hc_core_sock() {  # <session>
  local session=$1
  if [ -n "${FM_HC_SOCKET:-}" ]; then
    printf '%s' "$FM_HC_SOCKET"
  elif [ -n "${XDG_RUNTIME_DIR:-}" ]; then
    printf '%s/herdr-core/%s.sock' "$XDG_RUNTIME_DIR" "$session"
  else
    printf '%s/herdr-core/%s/%s.sock' "${XDG_STATE_HOME:-$HOME/.local/state}" "$session" "$session"
  fi
}

# fm_backend_hc_parent_terminal: the app-projected Firstmate terminal this
# process runs inside, when it is a verified own-home supervisor on the same
# core. Prints its address, or nothing for any miss: a task terminal of this
# home (a sibling worker), another home's terminal, a finished or unprojected
# terminal, or a socket that is not the spawn core. Never guesses.
fm_backend_hc_parent_terminal() {  # <session>
  local session=$1 id=${HC_TERMINAL_ID:-} sock=${HC_TERMINAL_SOCKET:-} core bin json fields
  local state space task home
  [ -n "$id" ] && [ -n "$sock" ] || return 0
  fm_backend_hc_address_valid "$id" || return 0
  [ -S "$sock" ] || return 0
  core=$(fm_backend_hc_core_sock "$session") || return 0
  [ -n "$core" ] && [ "$sock" -ef "$core" ] || return 0
  bin=$(fm_backend_hc_bin) || return 0
  json=$(env -u HC_SESSION HC_SOCKET="$sock" "$bin" get "$id" --json 2>/dev/null) || return 0
  fields=$(printf '%s' "$json" \
    | jq -r '[.state // "", .labels["herdr.space"] // "", .labels["firstmate.task"] // "", .labels["firstmate.home"] // ""] | @tsv' 2>/dev/null) \
    || return 0
  IFS=$'\t' read -r state space task home <<EOF
$fields
EOF
  [ "$state" = live ] || return 0
  [ -n "$space" ] || return 0
  [ -z "$task" ] || return 0
  if [ -n "$home" ] && [ "$home" != "$(fm_backend_hometag)" ]; then
    return 0
  fi
  printf '%s' "$id"
}

# fm_backend_hc_name_slug: a valid hc terminal name from free text. hc allows
# 1-32 of a-z 0-9 - _ (its CLI gate is stricter than the schema) and refuses a
# name shaped like a terminal id. An empty or unusable text falls back.
fm_backend_hc_name_slug() {  # <text> [fallback]
  local text=${1:-} fallback=${2-worker} slug
  slug=$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/[^a-z0-9_-][^a-z0-9_-]*/-/g' -e 's/^[^a-z0-9]*//' -e 's/[^a-z0-9]*$//')
  [ -n "$slug" ] || slug=$fallback
  if [[ $slug =~ ^t[0-9] ]]; then
    slug="task-$slug"
  fi
  if [ "${#slug}" -gt 32 ]; then
    slug=${slug:0:32}
    slug=${slug%-}
    slug=${slug%_}
  fi
  printf '%s' "$slug"
}

# fm_backend_hc_name_with_suffix: <base> plus <suffix>, kept within hc's
# 32-character limit without cutting the suffix off.
fm_backend_hc_name_with_suffix() {  # <base> <suffix>
  local base=$1 suffix=$2 max
  max=$((32 - ${#suffix}))
  [ "$max" -ge 1 ] || max=1
  [ "${#base}" -le "$max" ] || base=${base:0:$max}
  base=${base%-}
  base=${base%_}
  [ -n "$base" ] || base=worker
  printf '%s%s' "$base" "$suffix"
}

# fm_backend_hc_task_name: a free hc name for <label>, preferring a readable
# <task-title> slug and suffixing a collision against live terminals. A title
# that slugifies to nothing falls back to the task label.
fm_backend_hc_task_name() {  # <session> <label> <task-title>
  local session=$1 label=$2 title=${3:-} base names candidate n
  base=$(fm_backend_hc_name_slug "$title" "")
  [ -n "$base" ] || base=$(fm_backend_hc_name_slug "$label" worker)
  names=$(fm_backend_hc_cli "$session" ls --json 2>/dev/null \
    | jq -r '.terminals[]?.name // empty' 2>/dev/null) || names=
  candidate=$base
  n=2
  while printf '%s\n' "$names" | grep -Fxq -- "$candidate"; do
    candidate=$(fm_backend_hc_name_with_suffix "$base" "-$n")
    n=$((n + 1))
    if [ "$n" -gt 20 ]; then
      candidate=$(fm_backend_hc_name_with_suffix "$base" \
        "-$(printf '%s' "$label" | cksum | cut -c1-4)")
      break
    fi
  done
  printf '%s' "$candidate"
}

# fm_backend_hc_run_task: one hc run invocation. <space> non-empty means the
# explicit shared-space override; otherwise <parent> non-empty makes a native
# sub-agent, and no parent keeps the terminal independent and unprojected.
fm_backend_hc_run_task() {  # <session> <cwd> <label> <home> <parent> <name> <space> <scoped> [program...]
  local args=(run --bg --json --cwd "$2" \
    --label "firstmate.task=$3" --label "firstmate.home=$4")
  if [ -n "$7" ]; then
    args+=(--no-parent --outlive-parent --no-notify \
      --label "herdr.space=$7" --label "herdr.tab=$8")
  elif [ -n "$5" ]; then
    args+=(--parent "$5" --outlive-parent --no-notify)
    [ -z "$6" ] || args+=(--name "$6")
  else
    args+=(--no-parent --outlive-parent --no-notify)
  fi
  [ "$#" -le 8 ] || args+=("${@:9}")
  fm_backend_hc_cli "$1" "${args[@]}"
}

# fm_backend_hc_get: `hc get --json` of the parsed target. Status 3 is hc's
# structured not_found; any other failure is an unreadable core.
fm_backend_hc_get() {  # <target>
  fm_backend_hc_parse_target "$1" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" get --json "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_endpoint_state: classify <target> against a fresh `hc get`.
# Prints exactly one of: ready, finished, absent, foreign, unreadable. A
# terminal is `foreign` when [expected-label] is given and its labels do not
# carry this home's labels for it; `*` accepts any task label of this home.
fm_backend_hc_endpoint_state() {  # <target> [expected-label]
  local target=$1 expected=${2:-} json rc fields state task home
  fm_backend_hc_parse_target "$target" || { printf 'unreadable'; return 0; }
  json=$(fm_backend_hc_get "$target")
  rc=$?
  if [ "$rc" -eq 3 ]; then printf 'absent'; return 0; fi
  [ "$rc" -eq 0 ] || { printf 'unreadable'; return 0; }
  fields=$(printf '%s' "$json" | jq -r '[.state // "", .labels["firstmate.task"] // "", .labels["firstmate.home"] // ""] | @tsv' 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  IFS=$'\t' read -r state task home <<EOF
$fields
EOF
  if [ -n "$expected" ] && { [ "$home" != "$(fm_backend_hometag)" ] \
    || { [ "$expected" = '*' ] && [ -z "$task" ]; } \
    || { [ "$expected" != '*' ] && [ "$task" != "$expected" ]; }; }; then
    printf 'foreign'
    return 0
  fi
  case "$state" in
    live) printf 'ready' ;;
    finished) printf 'finished' ;;
    *) printf 'unreadable' ;;
  esac
}

# Also leaves FM_BACKEND_HC_SESSION/ADDRESS set in the caller's shell, which
# the command-substituted state read above cannot do.
fm_backend_hc_target_ready() {  # <target> [expected-label]
  [ "$(fm_backend_hc_endpoint_state "$1" "${2:-}")" = ready ] && fm_backend_hc_parse_target "$1"
}

# fm_backend_hc_hello: the generation handshake for <session> over `hc
# connect`. Prints the negotiated generation, nothing on failure.
fm_backend_hc_hello() {  # <session>
  local session=$1 out gen
  out=$(printf '{"jsonrpc":"2.0","method":"hello","params":{"generation":%s},"id":1}\n' \
      "$FM_BACKEND_HC_GENERATION" \
    | fm_backend_hc_env_run "$session" connect --session "$session" 2>/dev/null) || return 1
  gen=$(printf '%s' "$out" | jq -r '.result.generation // empty' 2>/dev/null)
  [ -n "$gen" ] || return 1
  printf '%s' "$gen"
}

# fm_backend_hc_container_ensure: prove the binary is herdr-core at the
# verified floor, make sure the session's core answers (hc starts its own
# core on first use) and speaks protocol generation 1, then print the
# session name.
fm_backend_hc_container_ensure() {
  local session gen
  fm_backend_hc_version_check || return 1
  command -v jq >/dev/null 2>&1 \
    || { echo "error: backend=hc selected but 'jq' is not installed (required to parse hc's JSON output)" >&2; return 1; }
  session=$(fm_backend_hc_session)
  fm_backend_hc_atom_valid "$session" || { echo "error: refusing hc session name '$session'" >&2; return 1; }
  fm_backend_hc_cli "$session" server status --json >/dev/null 2>&1 \
    || { echo "error: 'hc server status' failed for session '$session'; is herdr-core installed and startable?" >&2; return 1; }
  gen=$(fm_backend_hc_hello "$session") || {
    echo "error: herdr-core session '$session' did not answer the hello handshake; is the core reachable?" >&2
    return 1
  }
  if [ "$gen" != "$FM_BACKEND_HC_GENERATION" ]; then
    echo "error: herdr-core session '$session' speaks protocol generation '$gen', but this adapter requires generation $FM_BACKEND_HC_GENERATION" >&2
    return 1
  fi
  printf '%s' "$session"
}

# fm_backend_hc_windows_host: true on a native-Windows bash (Git Bash, MSYS2,
# or Cygwin), where hc's own default shell is not bash.
fm_backend_hc_windows_host() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac
  return 1
}

# fm_backend_hc_create_task: start a login shell terminal in <cwd> for
# <window-label>, refusing a live duplicate in this home. Prints the address.
# With no FM_HC_SPACE and a verified app-projected Firstmate parent, the new
# terminal is a native sub-agent named from <task-title>, so Herdr.app lists
# it under Firstmate. With no such parent it stays independent and unprojected,
# so a headless core keeps working. A name collision never blocks the launch.
# --no-notify keeps hc from typing notes into any parent.
# fm-spawn types bash into the terminal, so on a Windows host the program is
# the host's /usr/bin/bash (Git Bash under Git for Windows) as a login shell;
# elsewhere hc's default shell runs.
fm_backend_hc_create_task() {  # <session> <window-label> <cwd> [task-title]
  local session=$1 label=$2 cwd=$3 title=${4:-} home scoped dup out address bash_path parent name name_try attempt
  local -a program=()
  if fm_backend_hc_windows_host; then
    bash_path=$(cygpath -w /usr/bin/bash 2>/dev/null) || bash_path=""
    [ -n "$bash_path" ] || {
      echo "error: cannot resolve Git Bash for $label: 'cygpath -w /usr/bin/bash' gave no path" >&2
      return 1
    }
    program=("$bash_path" -l)
  fi
  home=$(fm_backend_hometag)
  scoped=$(fm_backend_hc_scoped_label "$label")
  dup=$(fm_backend_hc_cli "$session" ls --json --label "firstmate.task=$label" --label "firstmate.home=$home" 2>/dev/null) \
    || { echo "error: 'hc ls' failed for session '$session'; cannot create $label" >&2; return 1; }
  if [ -n "$(printf '%s' "$dup" | jq -r '.terminals[]?.address' 2>/dev/null)" ]; then
    echo "error: hc terminal for $label already exists in session '$session'" >&2
    return 1
  fi
  parent=
  name=
  if [ -z "${FM_HC_SPACE:-}" ]; then
    parent=$(fm_backend_hc_parent_terminal "$session")
    [ -z "$parent" ] || name=$(fm_backend_hc_task_name "$session" "$label" "$title")
  fi
  name_try=$name
  attempt=0
  while :; do
    if out=$(fm_backend_hc_run_task "$session" "$cwd" "$label" "$home" "$parent" "$name_try" \
      "${FM_HC_SPACE:-}" "$scoped" ${program[@]+"${program[@]}"} 2>&1); then
      break
    fi
    if [ -n "$name_try" ] && printf '%s' "$out" | grep -q '"kind":"name_taken"'; then
      attempt=$((attempt + 1))
      case "$attempt" in
        1) name_try=$(fm_backend_hc_name_with_suffix "$name" "-2") ;;
        2) name_try= ;;
        *) echo "error: hc run failed for $label: $out" >&2; return 1 ;;
      esac
      continue
    fi
    echo "error: hc run failed for $label: $out" >&2
    return 1
  done
  address=$(printf '%s' "$out" | jq -r '.address // empty' 2>/dev/null)
  fm_backend_hc_address_valid "$address" || { echo "error: hc run did not return a terminal address for $label (got: $out)" >&2; return 1; }
  printf '%s\n' "$address"
}

# fm_backend_hc_capture: the screen plus <lines> of history, the same window
# tmux's `capture-pane -S -<lines>` returns.
fm_backend_hc_capture() {  # <target> <lines> [expected-label]
  local lines=${2:-200}
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  case "$lines" in ''|*[!0-9]*) lines=200 ;; esac
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" read --lines "$lines" "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_visible_capture: the screen only (`--lines 0`).
fm_backend_hc_visible_capture() {  # <target> [expected-label]
  fm_backend_hc_target_ready "$1" "${2:-}" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" read --lines 0 "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_normalize_key: firstmate's key vocabulary onto hc key names.
fm_backend_hc_normalize_key() {  # <key>
  case "$1" in
    Enter|enter|C-m) printf 'enter' ;;
    Escape|escape|Esc|esc) printf 'esc' ;;
    C-c|c-c|ctrl+c|Ctrl+c|Ctrl+C|ctrl-c) printf 'ctrl+c' ;;
    C-u|c-u|ctrl+u|Ctrl+u|Ctrl+U|ctrl-u) printf 'ctrl+u' ;;
    Up) printf 'up' ;;
    Down) printf 'down' ;;
    Tab) printf 'tab' ;;
    *) printf '%s' "$1" ;;
  esac
}

fm_backend_hc_send_key() {  # <target> <key> [expected-label]
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" keys --json "$FM_BACKEND_HC_ADDRESS" \
    -- "$(fm_backend_hc_normalize_key "$2")" >/dev/null 2>&1
}

# fm_backend_hc_send_text_line: paste one line and submit it (`hc send`). The
# `--` delimiter keeps flag-looking text from being parsed as options.
fm_backend_hc_send_text_line() {  # <target> <text> [expected-label]
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" send --json "$FM_BACKEND_HC_ADDRESS" -- "$2" >/dev/null 2>&1
}

fm_backend_hc_current_path() {  # <target> [expected-label]
  local json
  fm_backend_hc_target_ready "$1" "${2:-}" || return 0
  json=$(fm_backend_hc_get "$1") || return 0
  printf '%s' "$json" | jq -r '.foreground.cwd // .cwd // empty' 2>/dev/null
}

fm_backend_hc_composer_caps() {
  printf 'styled=0\ncursor=0\nidentity=0\nrows=%s\n' "$FM_COMPOSER_CAPTURE_LINES"
}

fm_backend_hc_composer_state() {  # <target> [expected-label] -> empty|pending|pending-unproven|unknown
  local cap verdict
  cap=$(fm_backend_hc_visible_capture "$1" "${2:-}") || { printf 'unknown'; return 0; }
  verdict=$(fm_composer_classify_screen "$(fm_backend_hc_composer_caps)" "$cap")
  [ "$verdict" != need-identity ] || verdict=unknown
  printf '%s' "$verdict"
}

# fm_backend_hc_send_text_submit: one `hc send --wait`, which pastes, presses
# Enter, and reports the turn it started. Echoes
# empty|pending|pending-unproven|unknown|send-failed, a subset of the
# proof-carrying submit vocabulary.
#
# A started turn or a still-working wait confirms the submit natively, which
# no composer text can fake. A program that never reports status answers
# started:null once the bounded wait times out; the send still typed and
# entered, so the verdict falls back to the composer screen, and only a
# proven pending composer gets Enter retries through the shared loop. A
# blocked terminal refuses with exit 9 before typing - unknown, with a
# diagnostic and no retries, never forced. The other structured refusals
# (3 not_found, 11 finished) and any other failure are send-failed.
fm_backend_hc_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle> [expected-label]
  local target=$1 text=$2 retries=$3 sleep_s=$4 settle=$5 expected=${6:-}
  local wait_secs out rc started wait_status verdict
  case "$retries" in ''|*[!0-9]*) retries=1 ;; esac
  case "$sleep_s" in ''|*[!0-9.]*) sleep_s=0.4 ;; esac
  case "$settle" in ''|*[!0-9.]*) settle=0 ;; esac
  fm_backend_hc_target_ready "$target" "$expected" || { printf 'send-failed'; return 0; }
  wait_secs=$(awk -v r="$retries" -v s="$sleep_s" 'BEGIN { v = r * s; if (v < 1) v = 1; printf "%d", (v == int(v) ? v : int(v) + 1) }' 2>/dev/null)
  case "$wait_secs" in ''|*[!0-9]*|0) wait_secs=1 ;; esac
  out=$(fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" send --json "$FM_BACKEND_HC_ADDRESS" \
    --wait --timeout "$wait_secs" -- "$text" 2>&1)
  rc=$?
  case "$rc" in
    0) ;;
    9)
      echo "error: hc send refused $target - the terminal is blocked waiting on input (never forced): $out" >&2
      printf 'unknown'
      return 0
      ;;
    *) printf 'send-failed'; return 0 ;;
  esac
  started=$(printf '%s' "$out" | jq -r '.started // empty' 2>/dev/null)
  wait_status=$(printf '%s' "$out" | jq -r '.wait.status // empty' 2>/dev/null)
  if [ "$started" = true ] || [ "$wait_status" = working ]; then
    printf 'empty'
    return 0
  fi
  [ "$settle" = 0 ] || sleep "$settle"
  verdict=$(fm_backend_hc_composer_state "$target" "$expected")
  case "$verdict" in
    pending|pending-unproven)
      fm_composer_submit_retry_core fm_backend_hc_send_key fm_backend_hc_composer_state \
        "$target" "$retries" "$sleep_s" "$expected"
      ;;
    *) printf '%s' "$verdict" ;;
  esac
}

# fm_backend_hc_busy_state: hc's native agent status. `working` is busy; the
# settled words are idle; a terminal with no reported status is unknown.
fm_backend_hc_busy_state() {  # <target>
  local json
  json=$(fm_backend_hc_get "$1") || { printf 'unknown'; return 0; }
  case "$(printf '%s' "$json" | jq -r '.status.state // empty' 2>/dev/null)" in
    working) printf 'busy' ;;
    idle|done) printf 'idle' ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_hc_kill: end the program and remove the terminal, then prove it is
# gone. Already absent is a silent success; a terminal still present, a core
# that cannot be read, or a terminal without this home's labels is a refusal.
fm_backend_hc_kill() {  # <target> [unused] [expected-label]
  local target=$1 expected=${3:-'*'} state
  fm_backend_hc_parse_target "$target" || return 1
  state=$(fm_backend_hc_endpoint_state "$target" "$expected")
  case "$state" in
    absent) return 0 ;;
    foreign) echo "error: hc terminal $target does not carry this task's labels; refusing to close it" >&2; return 1 ;;
    unreadable) echo "error: hc terminal $target could not be read, so it was not closed" >&2; return 1 ;;
  esac
  [ "$state" != ready ] || fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" kill --json "$FM_BACKEND_HC_ADDRESS" >/dev/null 2>&1 || true
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" rm --json "$FM_BACKEND_HC_ADDRESS" >/dev/null 2>&1 || true
  state=$(fm_backend_hc_endpoint_state "$target")
  case "$state" in
    absent) return 0 ;;
    unreadable) echo "error: hc terminal $target could not be read after its close, so whether it survived is unknown" >&2 ;;
    *) echo "error: hc terminal $target is still present after its close" >&2 ;;
  esac
  return 1
}

# fm_backend_hc_agent_state: recovery-grade state (vocabulary owned by
# bin/fm-backend.sh's fm_backend_agent_state). A structured not_found or a
# finished terminal is `missing`: an hc terminal whose program ended can never
# host the agent again, exactly like a closed tmux window. A live terminal is
# classified from hc's foreground process through the shared classifier.
fm_backend_hc_agent_state() {  # <target>
  local json rc fields state name argv0 args pid class
  fm_backend_hc_parse_target "${1:-}" || { printf 'unreadable'; return 0; }
  json=$(fm_backend_hc_get "$1")
  rc=$?
  if [ "$rc" -eq 3 ]; then printf 'missing'; return 0; fi
  [ "$rc" -eq 0 ] || { printf 'unreadable'; return 0; }
  fields=$(printf '%s' "$json" | jq -r '[.state // "", .foreground.name // "", .foreground.argv[0] // "",
    ((.foreground.argv // []) | join(" ")), (.foreground.pid // "" | tostring)] | @tsv' 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  IFS=$'\t' read -r state name argv0 args pid <<EOF
$fields
EOF
  case "$state" in
    finished) printf 'missing'; return 0 ;;
    live) ;;
    *) printf 'unreadable'; return 0 ;;
  esac
  [ -n "$name$argv0" ] || { printf 'unreadable'; return 0; }
  class=$(fm_agent_process_classify "$name" "$argv0" "$args" "$pid")
  [ "$class" != agent ] || { printf 'alive'; return 0; }
  # A launcher (a wrapper script, or a tool that runs the harness as a child)
  # is what hc names as the foreground; the harness itself is another member
  # of the same foreground process group, which is what tmux reads too. A shell
  # wrapper waiting on the harness is such a launcher, so a shell is only dead
  # once its group holds no harness.
  fm_backend_hc_group_has_agent "$pid" && { printf 'alive'; return 0; }
  [ "$class" != shell ] || { printf 'dead'; return 0; }
  printf 'ambiguous'
}

# fm_backend_hc_group_has_agent: whether any other process in <pid>'s process
# group classifies as a harness. Positive evidence only.
fm_backend_hc_group_has_agent() {  # <pid>
  local pid=$1 pgid member mpgid comm args
  case "$pid" in ''|*[!0123456789]*) return 1 ;; esac
  pgid=$(LC_ALL=C ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ') || return 1
  [ -n "$pgid" ] || return 1
  while read -r member mpgid comm; do
    [ "$mpgid" = "$pgid" ] && [ "$member" != "$pid" ] || continue
    args=$(LC_ALL=C ps -o args= -p "$member" 2>/dev/null) || continue
    [ "$(fm_agent_process_classify "$comm" "${args%% *}" "$args" "$member")" = agent ] && return 0
  done <<EOF
$(LC_ALL=C ps -A -o pid=,pgid=,comm= 2>/dev/null)
EOF
  return 1
}
