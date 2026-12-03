# Codex registration adapter (step 5)

This adapter is opt-in and has no application startup callers. Claude registration
is unchanged. Call `FloatCodexRegistration.apply(helperPath:home:)`, `remove(home:)`,
or `rollback(home:)`. The default home is `~/.codex`; pass the selected profile's
own CODEX_HOME explicitly. A TOML `[profiles.*]` configuration is not an account.
No directory enumeration, credential reads, credential copying, CLI subprocesses,
or account migration are performed by the adapter.

## Offline evidence (2026-12-03)

Only installed CLI help/version and repository/installed package documentation
were inspected. The real `~/.codex/config.toml` and authentication files were not
read or changed. No network commands were run.

- `codex --version`: `codex-cli 0.173.0`.
- `codex mcp --help`: describes external MCP management with `add`, `get`,
  `remove`, `list`, `login`, and `logout`; configuration overrides refer to
  `~/.codex/config.toml` and TOML dotted paths.
- `codex mcp add --help`: usage is
  `codex mcp add [OPTIONS] <NAME> (--url <URL> | -- <COMMAND>...)`.
  `COMMAND` is the server launch command; `--env KEY=VALUE` is stdio-only.
- The table name `[mcp_servers.floatterm-browser]` is specified in
  [ALL-CLIENTS.md](ALL-CLIENTS.md), under MCP registration. The adapter emits this
  table with a TOML basic-string `command` and `args = []`; it does not invent
  environment or authentication values. The command is the caller's absolute
  helper path, escaped as TOML rather than interpolated into a shell.
- The installed package README contains no MCP TOML example. **UNVERIFIED:** the
  exact `command`/`args` field mapping is not demonstrated by the installed help
  or README. It still requires a disposable-home CLI parser smoke check before
  any integration or live installation. No CLI-generated config was inspected.
- The PATH-alias permission warning appeared during help/version and was ignored.

## Edit and recovery contract

The v1 marker is `# Floaterm MCP registration v1`, immediately before the root
server table. Existing entries without that marker are refused as unowned.
Root and descendant table headers/assignments are replaced or removed; all other
UTF-8 bytes, including comments, blank lines and CRLF line endings, are retained.
A missing final newline gets one separator before an appended table. The adapter
preserves that original prefix; rollback restores the exact original bytes.

The parser deliberately accepts a conservative subset: bare table/key names,
single-line basic/literal strings, decimal numbers, booleans and single-line
arrays of supported values. Quoted/dotted assignment keys, multiline strings or
arrays, inline tables, array tables, dates and other numeric forms are refused,
even in unrelated sections. Duplicate tables/keys, scalar/table collisions and
malformed or ambiguous input fail before any write. This is not a general TOML
parser or formatter. Unsupported valid configuration must be handled in a future
adapter version, never by rewriting the whole document.

Changed writes use a same-directory temporary file and POSIX rename, preserving
config permissions (new files use 0600). No-op calls do not rewrite either config
or backup. One owner-only `.floaterm-mcp-rollback.plist` stores the preceding
bytes, permissions and whether the file existed, plus the expected installed
snapshot. The next successful mutation replaces this one-level backup. Rollback
refuses if the current config bytes or permissions differ from that snapshot;
otherwise it restores the previous file or its absence and consumes the backup.
Symlinked home ancestors and symlink/hardlinked config or backup files are refused.

Calls are serialized within the process, with snapshot checks before publication.
Atomic replacement is not a cross-process compare-and-swap: concurrent external
writers or path replacement between checks and rename require coordination by a
future caller. Crash recovery across the config/backup pair is not transactional.

## Validation status

`swiftc -frontend -parse` passed for both new Swift files. The adapter passed
standalone `swiftc -typecheck`; the suite passed type checking against a temporary
module containing the adapter, with Xcode's XCTest module paths. `git diff --check`
passed. Independent static review found CRLF-boundary and scalar/table-collision
issues; both were corrected and refusal fixtures added.

**UNVERIFIED:** full app target compilation and XCTest execution. The maintainer
can run `float/xctest.sh -only-testing:GhosttyTests/FloatCodexRegistrationTests`.
No `xcodebuild` or test execution was performed here. Helper environment
inheritance, daemon/direct process topology, authentication, real MCP transport,
and real Codex configuration parsing remain unverified and are not enabled by
this step.
