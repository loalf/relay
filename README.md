# relay

A Claude Code plugin that relays I/O-heavy work to a cheaper model. When Claude tries to read a large file whole, a hook stops it and points it at a script that hands the files and the question to Haiku, so only the answer comes back into Claude's context. A second script does the same for boilerplate generation: a spec and a reference file go in, and the generated file is written straight to disk.

relay is a standalone fork of [shunt](https://github.com/spotify/portal-ai-plugins/tree/main/plugins/shunt) from `spotify/portal-ai-plugins`, with the Spotify Portal / AiKA dependency removed. It runs on what Claude Code already has: `claude -p` by default, or the Anthropic Messages API if you prefer.

## How it works

Three layers, from hard gate to soft suggestion:

1. **Hooks** block full reads of files over 350 lines, through `Read` and through `cat`/`head`/`tail`/`less`/`more` in Bash, and redirect Claude to the bulk-reader skill.
2. **Scripts** (`bulk-read`, `code-write`) package the files, call the worker model and clean up its output.
3. **Skills** tell Claude when and how to call the scripts.

Claude never assembles pipelines from prose: it calls a script with named arguments, and the script does the rest.

## Install

```bash
claude plugin marketplace add loalf/relay
claude plugin install relay@relay
```

On Claude Code 2.1.275 or later, `/plugin install relay --marketplace loalf/relay` does both in one step.

Requirements:

- [`jq`](https://jqlang.org) (`brew install jq`)
- The `claude` CLI on `PATH`, logged in. This is the default backend.
- `curl` and an `ANTHROPIC_API_KEY`, only for the `api` backend.

No other setup is needed.

## Backends

### `claude` (default)

Each delegation runs one `claude -p --model haiku` process:

- The message (files plus question) goes in on **stdin**, so there is no argv / `ARG_MAX` limit on request size.
- The role instructions are passed with `--system-prompt`, which replaces Claude Code's default system prompt.
- The answer is read from `--output-format json`; a failure (for example "Not logged in") is reported with the CLI's own message.
- It uses whatever auth your Claude Code install already has, and usage counts against that account.

### `api`

Set `RELAY_BACKEND=api` and `ANTHROPIC_API_KEY` to call the Anthropic Messages API directly with `curl` and `jq`:

- Model `claude-haiku-5-5` unless `RELAY_MODEL` says otherwise, `anthropic-version: 2026-10-21`, one user turn with the instructions in `system`.
- Only `text` blocks are returned. A `refusal` stop reason is an error, and a `max_tokens` stop returns the partial text with a warning.
- The API key is passed to `curl` in a header file (mode 600), never on the command line.
- `ANTHROPIC_BASE_URL` is respected, for proxies and gateways.

`RELAY_BACKEND=api` without `ANTHROPIC_API_KEY` is an error. relay does not silently fall back to `claude`.

### No recursion

The worker is itself a Claude process, so relay makes sure it cannot loop back into relay:

- The child runs with `RELAY_WORKER=1`. Both hooks exit early with no output (no opinion) when it is set, and `bulk-read` / `code-write` refuse to run under it.
- The child gets no tools (`--tools ""`), no MCP servers (`--strict-mcp-config`), no skills (`--disable-slash-commands`) and no saved session (`--no-session-persistence`).
- It runs from an empty temporary directory, so no project `CLAUDE.md`, `.claude/settings.json` or project hooks are loaded.

## Configuration

All settings are environment variables. Put them in the `env` block of `.claude/settings.json` (project) or `~/.claude/settings.json` (user).

| Variable | Default | Purpose |
|----------|---------|---------|
| `RELAY_MIN_LINES` | `350` | Line count above which the hooks block a full read and redirect |
| `RELAY_BACKEND` | `claude` | `claude` for `claude -p`, `api` for a direct Messages API call |
| `RELAY_MODEL` | `haiku` (claude) / `claude-haiku-5-5` (api) | Worker model: a `claude --model` alias or name, or an API model ID |
| `ANTHROPIC_API_KEY` | — | Required by the `api` backend |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | Endpoint base for the `api` backend |
| `RELAY_TIMEOUT_SECONDS` | `180` | Wall-clock limit for one delegation (both backends) |
| `RELAY_MAX_INPUT_BYTES` | `2000000` | Refuse to send a request larger than this. A cost guard, roughly 500K tokens |
| `RELAY_MAX_TOKENS` | `16000` | `max_tokens` for the `api` backend |
| `RELAY_WORKER` | — | Set by relay on the worker process. Don't set it yourself: it disables the hooks and scripts |

## Scripts

### bulk-read

Sends files to the worker, each wrapped in `<file path="...">` tags, and prints its answer.

```bash
bulk-read --question "What does this service do?" --paths src/Service.java src/Handler.java

# Follow-up: ask again with the same paths
bulk-read --question "Which methods call the database?" --paths src/Service.java src/Handler.java
```

A short usage line (`[relay: ~N input tokens | bulk-reader via claude/haiku]`) goes to stderr.

### code-write

Generates code from a spec and a reference file, strips any markdown fences, and writes the result to `--target` (or to stdout). `--reference` is required: without a file to match patterns against, the worker would write context-free code that fits nothing in the project.

```bash
# Generate and write to file
code-write --spec "Write tests for UserService" --reference tests/OrderTest.java --target tests/UserTest.java

# Build on what was just generated by referencing it
code-write --spec "Now add edge case tests" --reference tests/UserTest.java --target tests/UserEdgeCases.java

# Output to stdout
code-write --spec "Generate a config stub" --reference config/existing.yaml
```

### One shot per call

Every delegation stands alone: one system prompt, one user message, one answer, and no conversation history. To follow up, call again with the same files. Re-sending them is cheap where it matters, because the corpus goes to the worker model and never enters Claude's context.

## Hooks

### check-file-size (Read hook)

Fires on every `Read` call. Blocks any read that would load more than `RELAY_MIN_LINES` lines. The window counted runs from `offset` to the end of the file, capped by `limit`. Allows:

- Sections at or under the threshold (`limit: 200` around the spot to edit)
- Files at or under the threshold
- Images, PDFs, notebooks and other binary files, which Read renders itself
- Nonexistent files (Read reports the error)

An offset with no limit, or a `limit` past the end, still counts as the whole rest of the file. Paging through a large file in sections under the threshold is not blocked, since the same reads are what an Edit needs, but the block message tells Claude not to.

### check-bash-read (Bash hook)

Fires on every `Bash` call. Catches `cat`, `head`, `tail`, `less` and `more` on large files. Allows:

- Piped commands (`cat file | grep`), which are targeted reads
- Redirections (`cat file > out`), which don't read into context
- Binary files
- Every other command (`git status`, `grep`, …)

## What doesn't get delegated

- **Debugging** needs Claude's reasoning, not a summary.
- **Editing** needs exact content in context, so Grep for the spot and read a section of it (offset/limit, under the threshold).
- **Small files** aren't worth it: under 350 lines the delegation overhead exceeds the savings.
- **Architectural decisions** are judgment calls that stay with Claude.

## Plugin structure

```
relay/
├── .claude-plugin/
│   ├── plugin.json           # Plugin manifest
│   └── marketplace.json      # Single-plugin marketplace (relay@relay)
├── hooks/
│   ├── hooks.json            # PreToolUse registrations
│   ├── check-file-size       # Blocks Read on files > 350 lines
│   └── check-bash-read       # Blocks cat/head/tail/less/more on large files
├── scripts/
│   ├── lib/
│   │   └── worker.sh         # Backends: claude -p and the Messages API
│   ├── bulk-read             # bulk-reader system prompt + file packaging
│   └── code-write            # code-writer system prompt + fence stripping
├── skills/
│   ├── bulk-reader/SKILL.md  # When/how to call bulk-read
│   └── code-writer/SKILL.md  # When/how to call code-write
├── evals/
│   ├── run.sh                # Runs every offline suite (85 checks)
│   ├── hook-evals.json       # Read hook cases (24)
│   ├── bash-hook-evals.json  # Bash hook cases (19)
│   ├── transport-evals.sh    # worker.sh and scripts against stub claude/curl (49)
│   ├── evals.json            # End-to-end skill scenarios (3)
│   ├── benchmarks.json       # Token savings scenarios (4)
│   └── fixtures/             # Fixture source files
├── LICENSE                   # Apache 2.0, unchanged from upstream
└── NOTICE                    # Attribution and list of modifications
```

## Evals

```bash
# Hooks + transport. Needs no network, no auth and no tokens:
# the transport suite runs against stub claude and curl executables.
bash evals/run.sh

# Also measure token savings against the real worker (uses your claude
# login, or ANTHROPIC_API_KEY with RELAY_BACKEND=api)
bash evals/run.sh --benchmark
```

## Benchmarks

**Upstream figures.** shunt's authors measured these with the original Portal/AiKA backend on a 162K-line Java monorepo. They are reproduced here for reference; relay has not re-measured them.

| Scenario | Lines | Without | With | Savings |
|----------|-------|---------|------|---------|
| Single large file | 4,014 | 33,684 tokens | 5,737 tokens | 82% |
| Source + test pair | 7,408 | 75,990 tokens | 4,148 tokens | 94% |
| Multi-file cross-service | 1,281 | 16,221 tokens | 821 tokens | 94% |
| Code-write | 3,667 | 40,614 tokens + generation | 833 lines to disk | - |

To measure relay on the bundled fixtures with your own backend, run `bash evals/run.sh --benchmark`. Token counts there are a chars/4 estimate of what enters Claude's context, not billed tokens.

## Known limitations

- **No enforcement for code-writer.** Only bulk reading has a hook. Code-writer depends on Claude picking the skill from its description.
- **The Bash hook is a heuristic.** It only checks commands that *start* with `cat`/`head`/`tail`/`less`/`more`, and only the first file argument. It skips anything with a pipe or `>`, and it misses `cd dir && cat file`, `sed -n`, `awk` and similar. `head -n 5 file` is allowed because the parser takes `5` for the path; that behaviour is kept from upstream and covered by an eval.
- **The worker is not fully isolated.** Running from an empty directory keeps project settings out, but user-level `~/.claude/CLAUDE.md`, user settings and other plugins' non-tool hooks (for example `SessionStart`) can still load in the `claude -p` child and add some tokens. With no tools, no `PreToolUse` hook ever fires there.
- **Cost still exists.** The `claude` backend bills to the same Claude Code account (subscription usage or API). Haiku is much cheaper than the main model, but delegations are not free.
- **Answers can be wrong.** The worker summarises; verify line numbers and exact values before using them in edits.
- **Request size.** Requests over `RELAY_MAX_INPUT_BYTES` (2 MB by default) are refused, and the worker model's context window still applies.
- **Timeouts and retries.** One delegation is capped at `RELAY_TIMEOUT_SECONDS`. The `api` backend makes a single non-streaming request with no retry on `429`/`529`.

## License and credits

Apache License 2.0; see [LICENSE](LICENSE).

relay is derived from **shunt** in [spotify/portal-ai-plugins](https://github.com/spotify/portal-ai-plugins) (`plugins/shunt`), originally by Spotify and licensed under Apache 2.0. The hooks, skills, scripts and eval structure come from that project. loalf removed the Portal/AiKA transport, added the `claude -p` and Messages API backends, and renamed the plugin. [NOTICE](NOTICE) lists the changes.
