#!/bin/bash
# Modified by loalf for relay (derived from spotify/portal-ai-plugins plugins/shunt, Apache-2.0); see NOTICE.
# Shared transport for relay's delegation scripts.
#
# A delegation is one shot: a system prompt plus one user message (the files
# and the question) go to a cheaper worker model, and only its answer comes
# back. Nothing is kept between calls; ask again with the files instead.
#
# Two backends:
#
#   claude (default)  `claude -p` with the message on stdin. Uses whatever
#                     auth Claude Code already has; no API key needed.
#   api               A direct Anthropic Messages API call with curl + jq.
#                     Needs RELAY_BACKEND=api and ANTHROPIC_API_KEY.
#
# Recursion: the worker is itself a Claude Code process, so it is started
# with RELAY_WORKER=1 (relay's hooks exit early on it, and these scripts
# refuse to run under it) and with no tools, MCP servers or skills.

RELAY_BACKEND="${RELAY_BACKEND:-claude}"

RELAY_TIMEOUT_SECONDS="${RELAY_TIMEOUT_SECONDS:-180}"
case "$RELAY_TIMEOUT_SECONDS" in ''|*[!0-9]*|0) RELAY_TIMEOUT_SECONDS=180 ;; esac

# Sanity ceiling on what one delegation sends. Input goes over stdin or an
# HTTP body, so this is a cost guard rather than an OS limit: ~500K tokens.
RELAY_MAX_INPUT_BYTES="${RELAY_MAX_INPUT_BYTES:-2000000}"
case "$RELAY_MAX_INPUT_BYTES" in ''|*[!0-9]*) RELAY_MAX_INPUT_BYTES=2000000 ;; esac

RELAY_MAX_TOKENS="${RELAY_MAX_TOKENS:-16000}"
case "$RELAY_MAX_TOKENS" in ''|*[!0-9]*|0) RELAY_MAX_TOKENS=16000 ;; esac

RELAY_API_VERSION="2026-10-21"

# Model: an alias for `claude -p`, a full model ID for the Messages API.
relay_model() {
  if [ -n "${RELAY_MODEL:-}" ]; then
    printf '%s' "$RELAY_MODEL"
  elif [ "$RELAY_BACKEND" = "api" ]; then
    printf '%s' "claude-haiku-5-5"
  else
    printf '%s' "haiku"
  fi
}

# mktemp with cleanup on script exit. Usage: relay_tmpfile <varname>
RELAY_TMPFILES=()
relay_tmpfile() {
  local f
  f=$(mktemp "${TMPDIR:-/tmp}/relay.XXXXXX") || return 1
  RELAY_TMPFILES+=("$f")
  trap 'rm -rf "${RELAY_TMPFILES[@]}"' EXIT
  printf -v "$1" '%s' "$f"
}

relay_tmpdir() {
  local d
  d=$(mktemp -d "${TMPDIR:-/tmp}/relay.XXXXXX") || return 1
  RELAY_TMPFILES+=("$d")
  trap 'rm -rf "${RELAY_TMPFILES[@]}"' EXIT
  printf -v "$1" '%s' "$d"
}

relay_preflight() {
  if [ -n "${RELAY_WORKER:-}" ]; then
    echo "Error: relay scripts do not run inside a relay worker (RELAY_WORKER is set)." >&2
    return 1
  fi

  local missing=""
  command -v jq >/dev/null 2>&1 || missing=" jq"

  case "$RELAY_BACKEND" in
    claude)
      command -v claude >/dev/null 2>&1 || missing="$missing claude"
      ;;
    api)
      command -v curl >/dev/null 2>&1 || missing="$missing curl"
      if [ -z "${ANTHROPIC_API_KEY:-}" ]; then
        echo "Error: RELAY_BACKEND=api needs ANTHROPIC_API_KEY to be set." >&2
        echo "  Set it, or unset RELAY_BACKEND to use the claude -p backend." >&2
        return 1
      fi
      ;;
    *)
      echo "Error: unknown RELAY_BACKEND \"$RELAY_BACKEND\" (expected \"claude\" or \"api\")." >&2
      return 1
      ;;
  esac

  if [ -n "$missing" ]; then
    echo "Error: missing required command(s):$missing" >&2
    echo "  jq     — brew install jq" >&2
    echo "  claude — https://claude.com/claude-code" >&2
    echo "  curl   — needed only for RELAY_BACKEND=api" >&2
    return 1
  fi
  return 0
}

# Runs a command with stdin/stdout/stderr bound to files, killing it after
# a number of seconds. Portable: macOS ships no `timeout`.
#   $1 seconds  $2 stdin file  $3 stdout file  $4 stderr file  $5 marker
#   file, created if the command was killed  $6... the command
relay_run_with_timeout() {
  local secs="$1" in="$2" out="$3" err="$4" marker="$5"
  shift 5
  local pid watchdog rc

  "$@" < "$in" > "$out" 2> "$err" &
  pid=$!

  (
    trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM
    sleep "$secs" & sleeper=$!
    wait "$sleeper"
    : > "$marker"
    kill -TERM "$pid" 2>/dev/null
  ) > /dev/null 2>&1 &
  watchdog=$!

  wait "$pid"
  rc=$?
  kill -TERM "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null
  return "$rc"
}

relay_timeout_hint() {
  echo "The worker exceeded ${RELAY_TIMEOUT_SECONDS}s. Raise RELAY_TIMEOUT_SECONDS or split the work into smaller calls." >&2
}

# Backend: claude -p. The message goes in on stdin; the child gets no tools,
# no MCP servers, no skills, and runs from an empty directory so it picks up
# no project CLAUDE.md, settings or hooks.
relay_invoke_claude() {
  local system="$1" message_file="$2" model="$3"
  local workdir out err marker rc response is_error text

  relay_tmpdir workdir || return 1
  out="$workdir/stdout"; err="$workdir/stderr"; marker="$workdir/timed-out"

  (
    cd "$workdir" || exit 1
    export RELAY_WORKER=1
    relay_run_with_timeout "$RELAY_TIMEOUT_SECONDS" "$message_file" "$out" "$err" "$marker" \
      claude -p \
        --model "$model" \
        --tools "" \
        --strict-mcp-config \
        --disable-slash-commands \
        --no-session-persistence \
        --output-format json \
        --system-prompt "$system"
  )
  rc=$?

  if [ -e "$marker" ]; then
    echo "Error: claude -p timed out." >&2
    relay_timeout_hint
    return 1
  fi

  response=$(cat "$out")

  # On failure claude -p --output-format json still prints a result object
  # whose .result carries the message (e.g. "Not logged in"). Prefer that,
  # then stderr, so the caller sees why.
  if ! printf '%s' "$response" | jq -e 'type == "object"' >/dev/null 2>&1; then
    if [ "$rc" -ne 0 ]; then
      echo "Error: claude -p failed (exit $rc)." >&2
      [ -s "$err" ] && cat "$err" >&2
      [ -n "$response" ] && printf '%s\n' "$response" >&2
    else
      echo "Error: claude -p returned unparseable output." >&2
      printf '%s\n' "$response" >&2
    fi
    return 1
  fi

  is_error=$(printf '%s' "$response" | jq -r '.is_error // false')
  text=$(printf '%s' "$response" | jq -r '.result // empty')

  if [ "$rc" -ne 0 ] || [ "$is_error" = "true" ]; then
    echo "Error: claude -p failed: ${text:-$(printf '%s' "$response" | jq -r '.subtype // "unknown error"')}" >&2
    [ -s "$err" ] && cat "$err" >&2
    return 1
  fi

  if [ -z "$text" ]; then
    echo "Error: claude -p returned no text." >&2
    return 1
  fi

  printf '%s\n' "$text"
}

# Backend: Anthropic Messages API via curl. The API key goes in a header
# file (mode 600 via mktemp), never on the command line.
relay_invoke_api() {
  local system="$1" message_file="$2" model="$3"
  local workdir payload headers body status rc stop_reason text message

  relay_tmpdir workdir || return 1
  payload="$workdir/payload.json"; headers="$workdir/headers"; body="$workdir/body.json"

  jq -n \
    --arg model "$model" \
    --argjson max_tokens "$RELAY_MAX_TOKENS" \
    --arg system "$system" \
    --rawfile message "$message_file" \
    '{model: $model, max_tokens: $max_tokens, system: $system,
      messages: [{role: "user", content: $message}]}' > "$payload" || return 1

  {
    printf 'content-type: application/json\n'
    printf 'anthropic-version: %s\n' "$RELAY_API_VERSION"
    printf 'x-api-key: %s\n' "$ANTHROPIC_API_KEY"
  } > "$headers"

  status=$(curl -sS \
    --max-time "$RELAY_TIMEOUT_SECONDS" \
    -X POST "${ANTHROPIC_BASE_URL:-https://api.anthropic.com}/v1/messages" \
    -H @"$headers" \
    --data-binary @"$payload" \
    -o "$body" \
    -w '%{http_code}' 2>"$workdir/stderr")
  rc=$?

  if [ "$rc" -eq 28 ]; then
    echo "Error: Messages API request timed out." >&2
    relay_timeout_hint
    return 1
  fi
  if [ "$rc" -ne 0 ]; then
    echo "Error: Messages API request failed (curl exit $rc)." >&2
    cat "$workdir/stderr" >&2
    return 1
  fi

  if [ "$status" != "200" ]; then
    message=$(jq -r '.error | "\(.type): \(.message)"' "$body" 2>/dev/null)
    echo "Error: Messages API returned HTTP $status${message:+: $message}" >&2
    [ -z "$message" ] && [ -s "$body" ] && cat "$body" >&2
    return 1
  fi

  if ! jq -e 'type == "object"' "$body" >/dev/null 2>&1; then
    echo "Error: Messages API returned unparseable output." >&2
    cat "$body" >&2
    return 1
  fi

  stop_reason=$(jq -r '.stop_reason // empty' "$body")
  if [ "$stop_reason" = "refusal" ]; then
    echo "Error: the worker model declined the request (stop_reason: refusal)." >&2
    return 1
  fi

  # Only text blocks: thinking blocks are not part of the answer.
  text=$(jq -r '[.content[]? | select(.type == "text") | .text] | join("")' "$body")
  if [ -z "$text" ]; then
    echo "Error: Messages API returned no text (stop_reason: ${stop_reason:-none})." >&2
    return 1
  fi

  if [ "$stop_reason" = "max_tokens" ]; then
    echo "Warning: the answer hit RELAY_MAX_TOKENS ($RELAY_MAX_TOKENS) and is truncated." >&2
  fi

  printf '%s\n' "$text"
}

# Runs one delegation and prints the answer.
#   $1 system prompt
#   $2 file holding the user message
relay_invoke() {
  local system="$1" message_file="$2"
  local bytes model

  bytes=$(( $(wc -c < "$message_file") + ${#system} ))
  if [ "$bytes" -gt "$RELAY_MAX_INPUT_BYTES" ]; then
    echo "Error: request is $bytes bytes, over the $RELAY_MAX_INPUT_BYTES byte limit." >&2
    echo "Send fewer or smaller files, or raise RELAY_MAX_INPUT_BYTES." >&2
    return 1
  fi

  model=$(relay_model)
  RELAY_LAST_MODEL="$model"

  case "$RELAY_BACKEND" in
    claude) relay_invoke_claude "$system" "$message_file" "$model" ;;
    api)    relay_invoke_api "$system" "$message_file" "$model" ;;
    *)      echo "Error: unknown RELAY_BACKEND \"$RELAY_BACKEND\"." >&2; return 1 ;;
  esac
}
