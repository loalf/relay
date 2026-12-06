#!/bin/bash
# Modified by loalf for relay (derived from spotify/portal-ai-plugins plugins/shunt, Apache-2.0); see NOTICE.
# Transport evals for scripts/lib/worker.sh and the scripts built on it.
#
# Runs against stub `claude` and `curl` executables put first on PATH, so
# these need no network, no auth and no tokens — the benchmark suite covers
# the real round trip. The stubs record their argv, stdin and environment,
# and reply with canned output chosen per check.
#
# Prints one PASS/FAIL line per check plus a machine-readable "## <pass> <fail>"
# trailer for run.sh. Runs as its own process so the stubs cannot leak into
# the benchmark suite.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

WORKDIR="$(mktemp -d)"
STUB_BIN="$WORKDIR/bin"
CAPTURE="$WORKDIR/capture"
mkdir -p "$STUB_BIN" "$CAPTURE"
export PATH="$STUB_BIN:$PATH"
export RELAY_TEST_CAPTURE="$CAPTURE"

# Start from a clean configuration whatever the caller's environment holds.
unset RELAY_BACKEND RELAY_MODEL RELAY_TIMEOUT_SECONDS RELAY_MAX_INPUT_BYTES \
  RELAY_MAX_TOKENS RELAY_WORKER ANTHROPIC_API_KEY ANTHROPIC_BASE_URL

PASSED=0
FAILED=0

check() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    printf "  \033[32mPASS\033[0m  %-32s %s\n" "$name" "$4"
    PASSED=$((PASSED + 1))
  else
    printf "  \033[31mFAIL\033[0m  %-32s expected=[%s] got=[%s]\n" "$name" "$expected" "$actual"
    FAILED=$((FAILED + 1))
  fi
}

# check_match <name> <glob> <actual> <reason>
check_match() {
  local name="$1" pattern="$2" actual="$3"
  # shellcheck disable=SC2053
  if [[ "$actual" == $pattern ]]; then
    check "$name" y y "$4"
  else
    check "$name" "$pattern" "$actual" "$4"
  fi
}

# The value following a flag in the recorded argv (one arg per line).
arg_after() { grep -x -A1 -- "$1" "$CAPTURE/argv" | sed -n 2p; }
has_arg()   { grep -qx -- "$1" "$CAPTURE/argv" && echo yes || echo no; }

# ── Stubs ──

# stub_claude <shell snippet that produces the reply>
# The stub always records argv, stdin, cwd and RELAY_WORKER first.
stub_claude() {
  cat > "$STUB_BIN/claude" <<STUB
#!/bin/bash
printf '%s\n' "\$@" > "\$RELAY_TEST_CAPTURE/argv"
cat > "\$RELAY_TEST_CAPTURE/stdin"
printf '%s' "\${RELAY_WORKER:-}" > "\$RELAY_TEST_CAPTURE/worker-env"
pwd > "\$RELAY_TEST_CAPTURE/cwd"
$1
STUB
  chmod +x "$STUB_BIN/claude"
}

# stub_curl <http status> <response body>
# Understands the flags relay uses: -o, -w '%{http_code}', -H @file,
# --data-binary @file, and a trailing URL after -X POST.
stub_curl() {
  printf '%s' "$2" > "$WORKDIR/curl-body"
  cat > "$STUB_BIN/curl" <<STUB
#!/bin/bash
printf '%s\n' "\$@" > "\$RELAY_TEST_CAPTURE/argv"
out=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    -H) case "\$2" in @*) cp "\${2#@}" "\$RELAY_TEST_CAPTURE/headers" ;; esac; shift 2 ;;
    --data-binary) cp "\${2#@}" "\$RELAY_TEST_CAPTURE/payload"; shift 2 ;;
    -X) printf '%s' "\$3" > "\$RELAY_TEST_CAPTURE/url"; shift 2 ;;
    *) shift ;;
  esac
done
cp "$WORKDIR/curl-body" "\$out"
printf '%s' "$1"
STUB
  chmod +x "$STUB_BIN/curl"
}

claude_ok() {
  stub_claude "printf '%s\n' '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"- first line\\n- second line\"}'"
}

# shellcheck source=../scripts/lib/worker.sh
. "$PLUGIN_DIR/scripts/lib/worker.sh"

message_file="$WORKDIR/message.txt"
printf 'line one\nline two\n' > "$message_file"
SYSTEM="You are a precise code analyst."

# ── claude -p backend ──

claude_ok
answer=$(relay_invoke "$SYSTEM" "$message_file")
check "claude-answer-extracted" "- first line
- second line" "$answer" "reads .result from the JSON envelope"
check "claude-message-on-stdin" "line one
line two" "$(cat "$CAPTURE/stdin")" "message goes in on stdin, byte for byte"
check "claude-message-not-in-argv" "no" "$(grep -q 'line one' "$CAPTURE/argv" && echo yes || echo no)" \
  "no ARG_MAX exposure"
check "claude-worker-env-set" "1" "$(cat "$CAPTURE/worker-env")" "child runs with RELAY_WORKER=1"
check "claude-no-tools" "yes" "$(grep -qx -- '--tools' "$CAPTURE/argv" && [ -z "$(arg_after --tools)" ] && echo yes || echo no)" \
  "child gets --tools \"\""
check "claude-no-mcp-no-skills" "yes yes" "$(has_arg --strict-mcp-config) $(has_arg --disable-slash-commands)" \
  "child loads no MCP servers or skills"
check "claude-print-json" "yes json" "$(has_arg -p) $(arg_after --output-format)" "one-shot print with JSON output"
check "claude-no-persistence" "yes" "$(has_arg --no-session-persistence)" "worker sessions are not saved"
check "claude-system-prompt" "$SYSTEM" "$(arg_after --system-prompt)" "role instructions sent as the system prompt"
check "claude-default-model" "haiku" "$(arg_after --model)" "defaults to the haiku alias"
check "claude-isolated-cwd" "no" "$([ "$(cat "$CAPTURE/cwd")" = "$PWD" ] && echo yes || echo no)" \
  "child runs outside the project dir (no CLAUDE.md, settings, hooks)"

RELAY_MODEL=sonnet relay_invoke "$SYSTEM" "$message_file" >/dev/null
check "claude-model-override" "sonnet" "$(arg_after --model)" "RELAY_MODEL picks the model"

stub_claude "echo 'npm warn something' >&2; printf '%s\n' '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"answer\"}'"
check "claude-stderr-noise-ignored" "answer" "$(relay_invoke "$SYSTEM" "$message_file" 2>/dev/null)" \
  "stderr noise must not corrupt the response"

stub_claude "printf '%s\n' '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"Not logged in · Please run /login\"}'; exit 1"
err=$(relay_invoke "$SYSTEM" "$message_file" 2>&1 >/dev/null) && rc=0 || rc=$?
check "claude-error-fails" "1" "$rc" "is_error is a failure"
check_match "claude-error-surfaced" "*Not logged in*" "$err" "the CLI's own message reaches the caller"

stub_claude "echo 'boom: segfault' >&2; exit 2"
err=$(relay_invoke "$SYSTEM" "$message_file" 2>&1 >/dev/null) && rc=0 || rc=$?
check_match "claude-crash-surfaced" "*exit 2*boom: segfault*" "$err" "non-JSON failure shows exit code and stderr"

stub_claude "echo 'not json at all'"
err=$(relay_invoke "$SYSTEM" "$message_file" 2>&1 >/dev/null) && rc=0 || rc=$?
check_match "claude-garbled-fails" "*unparseable*" "$err" "rc 0 with garbled stdout is an error"

stub_claude "printf '%s\n' '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"\"}'"
relay_invoke "$SYSTEM" "$message_file" >/dev/null 2>&1 && rc=0 || rc=$?
check "claude-empty-answer-fails" "1" "$rc" "an answer with no text is an error"

stub_claude "sleep 10; echo '{}'"
start=$SECONDS
err=$(RELAY_TIMEOUT_SECONDS=1 relay_invoke "$SYSTEM" "$message_file" 2>&1 >/dev/null) && rc=0 || rc=$?
elapsed=$((SECONDS - start))
check "claude-timeout-fails" "1" "$rc" "a hung worker is killed"
check_match "claude-timeout-explained" "*timed out*RELAY_TIMEOUT_SECONDS*" "$err" "error names the knob"
check "claude-timeout-prompt" "yes" "$([ "$elapsed" -lt 5 ] && echo yes || echo no)" "killed near the deadline, not after 10s"

# ── Messages API backend ──

API_OK='{"type":"message","stop_reason":"end_turn","content":[{"type":"thinking","thinking":""},{"type":"text","text":"- first line"},{"type":"text","text":"\n- second line"}]}'

export RELAY_BACKEND=api
check "api-needs-key" "1" "$(relay_preflight >/dev/null 2>&1 && echo 0 || echo 1)" \
  "RELAY_BACKEND=api without ANTHROPIC_API_KEY is an error"

export ANTHROPIC_API_KEY="sk-test-secret"
check "api-preflight-ok" "0" "$(relay_preflight >/dev/null 2>&1 && echo 0 || echo 1)" "key + curl + jq is enough"

stub_curl 200 "$API_OK"
answer=$(relay_invoke "$SYSTEM" "$message_file")
check "api-text-blocks-joined" "- first line
- second line" "$answer" "text blocks joined, thinking blocks dropped"
check "api-default-model" "claude-haiku-5-5" "$(jq -r .model "$CAPTURE/payload")" "defaults to the current Haiku"
check "api-system-field" "$SYSTEM" "$(jq -r .system "$CAPTURE/payload")" "role instructions in the system field"
check "api-message-verbatim" "line one
line two" "$(jq -j '.messages[0].content' "$CAPTURE/payload")" "message survives JSON encoding"
check "api-single-user-turn" "user 1" "$(jq -r '"\(.messages[0].role) \(.messages | length)"' "$CAPTURE/payload")" \
  "every delegation is one shot"
check "api-no-sampling-params" "false" "$(jq 'has("temperature") or has("top_p") or has("top_k")' "$CAPTURE/payload")" \
  "the 2026-10-21 API version rejects sampling params"
check "api-version-header" "yes" "$(grep -qx 'anthropic-version: 2026-10-21' "$CAPTURE/headers" && echo yes || echo no)" \
  "pins the API version"
check "api-key-header" "yes" "$(grep -qx 'x-api-key: sk-test-secret' "$CAPTURE/headers" && echo yes || echo no)" \
  "key sent as x-api-key"
check "api-key-not-in-argv" "no" "$(grep -q 'sk-test-secret' "$CAPTURE/argv" && echo yes || echo no)" \
  "key never appears in the process list"
check "api-default-url" "https://api.anthropic.com/v1/messages" "$(cat "$CAPTURE/url")" "first-party endpoint"
check "api-timeout-flag" "180" "$(arg_after --max-time)" "the request carries an explicit timeout"

RELAY_MODEL=claude-sonnet-5-5 ANTHROPIC_BASE_URL=https://proxy.example relay_invoke "$SYSTEM" "$message_file" >/dev/null
check "api-model-override" "claude-sonnet-5-5" "$(jq -r .model "$CAPTURE/payload")" "RELAY_MODEL picks the model"
check "api-base-url-override" "https://proxy.example/v1/messages" "$(cat "$CAPTURE/url")" "ANTHROPIC_BASE_URL is respected"

stub_curl 401 '{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}'
err=$(relay_invoke "$SYSTEM" "$message_file" 2>&1 >/dev/null) && rc=0 || rc=$?
check "api-http-error-fails" "1" "$rc" "non-200 is an error"
check_match "api-http-error-surfaced" "*HTTP 401*authentication_error*invalid x-api-key*" "$err" \
  "the API's error type and message reach the caller"

stub_curl 200 '{"type":"message","stop_reason":"refusal","content":[]}'
relay_invoke "$SYSTEM" "$message_file" >/dev/null 2>&1 && rc=0 || rc=$?
check "api-refusal-fails" "1" "$rc" "a refusal is not passed off as an answer"

stub_curl 200 '{"type":"message","stop_reason":"max_tokens","content":[{"type":"text","text":"partial"}]}'
out=$(relay_invoke "$SYSTEM" "$message_file" 2>"$WORKDIR/err")
check_match "api-truncation-warned" "partial|*truncated*" "$out|$(cat "$WORKDIR/err")" \
  "truncated output is returned with a warning"

stub_curl 200 'not json'
err=$(relay_invoke "$SYSTEM" "$message_file" 2>&1 >/dev/null) && rc=0 || rc=$?
check_match "api-garbled-fails" "*unparseable*" "$err" "garbled 200 body is an error"

unset RELAY_BACKEND ANTHROPIC_API_KEY

# ── Guards ──

err=$(RELAY_MAX_INPUT_BYTES=10 relay_invoke "$SYSTEM" "$message_file" 2>&1 >/dev/null) && rc=0 || rc=$?
check_match "oversized-input-fails" "*over the 10 byte limit*" "$err" "input ceiling enforced before any call"

check "worker-refuses-to-delegate" "1" "$(RELAY_WORKER=1 relay_preflight >/dev/null 2>&1 && echo 0 || echo 1)" \
  "scripts cannot recurse from inside a worker"
check "unknown-backend-fails" "1" "$(RELAY_BACKEND=bogus relay_preflight >/dev/null 2>&1 && echo 0 || echo 1)" \
  "a typo'd backend is an error, not a silent default"

# ── Scripts end to end (stubbed claude) ──

claude_ok
out=$("$PLUGIN_DIR/scripts/bulk-read" --question "What is here?" --paths "$SCRIPT_DIR/fixtures/user-service.ts" 2>"$WORKDIR/err")
check "bulk-read-answer" "- first line
- second line" "$out" "bulk-read prints only the answer on stdout"
check_match "bulk-read-wraps-files" "<file path=\"*user-service.ts\">*Question: What is here?" "$(cat "$CAPTURE/stdin")" \
  "files are wrapped in <file> tags, question last"
check_match "bulk-read-usage-line" "*[relay: ~*input tokens | bulk-reader via claude/haiku]*" "$(cat "$WORKDIR/err")" \
  "usage summary on stderr"

"$PLUGIN_DIR/scripts/bulk-read" --question "q" --paths "$WORKDIR/missing.ts" >/dev/null 2>&1 && rc=0 || rc=$?
check "bulk-read-missing-file-fails" "1" "$rc" "a typo'd path fails before any call"

stub_claude "printf '%s\n' '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"\`\`\`ts\\nexport const x = 1;\\n\`\`\`\"}'"
"$PLUGIN_DIR/scripts/code-write" --spec "a constant" --reference "$SCRIPT_DIR/fixtures/user-service.ts" \
  --target "$WORKDIR/out.ts" 2>/dev/null
check "code-write-strips-fences" "export const x = 1;" "$(cat "$WORKDIR/out.ts" 2>/dev/null)" \
  "fences removed, code written to --target"

rm -rf "$WORKDIR"

echo "## $PASSED $FAILED"
[ "$FAILED" -gt 0 ] && exit 1
exit 0
