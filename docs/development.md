# Development

This guide is the shared entry point for humans and agents building and checking
cjls. Run commands from the repository/worktree root. POSIX examples use **Bash**;
start `bash` first if your interactive shell is fish. Keep wildcard test filters
quoted. Windows examples use PowerShell unless specified otherwise.

## Find a path through a change

Start with one concrete behavior and follow the relevant row. Commands below
remain the maintained verification recipes; module notes add local constraints.

| Scenario | Read and inspect | Verification / review evidence |
|---|---|---|
| Set up a checkout | [Prerequisites](#prerequisites), [SDK selection](#select-the-pinned-sdk) | Run a focused test, then fetch corpora and run the full suite; record OS and SDK |
| Reproduce a bug | [Check selection](#choose-checks-for-a-change), affected [module notes](README.md#module-notes), nearest existing test | Demonstrate the failure with a regression case before fixing it; retain its result after the fix |
| Change analysis | [Architecture](architecture.md), [analysis rules and fixtures](design/02-analysis.md), [calca notes](../modules/calca/README.md) | Use an analysis fixture; check snapshots, cancellation and dependencies; run the full suite |
| Change grammar or generated code | [Generation](#generated-code), affected generator and consumer notes | Regenerate from inputs, inspect the diff, build a consumer and run generation/conformance tests |
| Propose an architectural choice | [Design index](README.md#design), [ADRs](adr/README.md), [prior art](prior-art.md) | Find the current rule and its rationale; explain alternatives and evidence in an ADR when a real choice is made |
| Review a change | [Review preparation](#prepare-a-review), affected rules and tests | Explain the algorithm, observable behavior, verification and remaining uncertainty |

A useful first contribution or agent task is a bounded regression: trace one
input through the relevant layer, identify its invariant, and propose one test
and the smallest fix. Review that reasoning and any missing context with the
maintainer before expanding scope. New architectural constraints and retiring
SDK workarounds need explicit review of the decision and its evidence. These are
review points, not a requirement to seek permission for each local edit or check.

## Set up a checkout

A separate clone or Git worktree provides independent build directories and a
corpus checkout for parallel work. Do not concurrently run commands that write
the same build cache or share a mutable `target/` between checkouts. The SDK
installation may be shared.

When using worktrees, check for uncommitted/untracked work and active
users/processes before removing one. Git index timestamps alone do not
establish that it is idle. Follow the explicit [worktree lifecycle](procedures.md#worktree-lifecycle)
for creation and cleanup.

### Prerequisites

- Git and Python 3 (the repository scripts and POSIX compiler shim use Python).
- The SDK nightly in [`.cangjie-version`](../.cangjie-version), with matching
  static stdx, verified against [`.cangjie-sha256`](../.cangjie-sha256).
- [uv](https://docs.astral.sh/uv/) for e2e/performance Python dependencies;
  [cocogitto](https://docs.cocogitto.io/) (`cog`) for commit/PR-title checks.
- GitHub CLI (`gh`) for GitHub tasks and allocating ADR numbers across open PRs.

CI supports Linux x64, macOS arm64 and Windows x64; its installer and job matrix
are in [setup-cangjie](../.github/actions/setup-cangjie/setup.py) and
[ci.yml](../.github/workflows/ci.yml). A different platform needs toolchain and
manifest support before the examples can be assumed to work.

### Select the pinned SDK

An SDK manager is optional. If using one, select the repository's exact nightly,
ensure matching stdx is installed, and expose `CANGJIE_HOME` and
`CANGJIE_STDX_PATH` as well as executables.
Finding `cjpm` on PATH alone does not establish that the manifest can find stdx.

The repository installer offers the same SDK/stdx layout as CI. In Bash:

```bash
sdk_tag=$(cat .cangjie-version)
sdk_dir="$HOME/.cache/cjls-sdk/$sdk_tag"
python3 .github/actions/setup-cangjie/setup.py "$sdk_tag" "$sdk_dir"
source "$sdk_dir/cangjie/envsetup.sh"
# Linux x64; use darwin_aarch64_cjnative on macOS arm64.
export CANGJIE_STDX_PATH="$CANGJIE_HOME/third_party/stdx/linux_x86_64_cjnative/static/stdx"
export PATH="$PWD/.github/actions/setup-cangjie/shim:$PATH"
cjc --version
cjpm --version
```

Release SDKs in [`.cangjie-window`](../.cangjie-window) use the same installer:
replace `$sdk_tag` with `1.0.5` (LTS) or `1.2.0` (STS), and use a separate destination
for each version. The JSON file names each channel's `version` and maps archive
filenames to official URLs: SDKs from cangjie-lang.cn, stdx from cangjie_stdx's
`v<version>.1` release. All three CI platforms are pinned in
[`.cangjie-sha256`](../.cangjie-sha256); an unpinned archive is never downloaded.

To update a release, change its version, URLs and runtime source commit/path in
`.cangjie-window`, then run
`python3 .github/actions/setup-cangjie/setup.py pin <version>`. This hashes the
origin archives and retains the other SDK pins. The official SDK download page
currently also publishes SHA256 values; compare them with the downloaded hashes.
For a nightly bump, update `.cangjie-version` and run `pin <tag>`; this replaces
the old nightly hashes while keeping the release window. Moving the supported
window also needs the token tables and CI checks described by D94. Regenerate the
runtime version window with `python3 scripts/sdk_window_codegen.py`; CI checks
that it matches both pin files.

The installer prints environment exports; sourcing the installed SDK's
`envsetup.sh` loads the SDK environment into this shell; set `CANGJIE_STDX_PATH`
separately as above. CI receives both from the installer. The extra PATH entry
uses CI's compiler shim to close inherited descriptors before launching cjc (#342). It is for POSIX
hosts. In PowerShell:

```powershell
$sdkTag = (Get-Content .cangjie-version).Trim()
$sdkDir = Join-Path $env:LOCALAPPDATA "cjls-sdk/$sdkTag"
python .github/actions/setup-cangjie/setup.py $sdkTag $sdkDir
. (Join-Path $sdkDir 'cangjie/envsetup.ps1')
$env:CANGJIE_STDX_PATH = Join-Path $env:CANGJIE_HOME 'third_party/stdx/windows_x86_64_cjnative/static/stdx'
cjc --version
cjpm --version
```

Confirm the compiler version matches the pin. `CANGJIE_HOME` must identify this
SDK. `CANGJIE_STDX_PATH` must point directly to its matching **static** stdx
directory containing `.cjo` and library files, as the module manifests specify
(for example, [loupe](../modules/loupe/cjpm.toml)). The installer retains its
`third_party/stdx/<os>_<arch>_cjnative/static/stdx` layout, but other installations
can use any directory through this variable. Each module that directly imports stdx declares its own binary dependencies, including
modules that use stdx only in tests. This lets external projects depend on these
modules without inheriting the cjls workspace configuration. Exported variables
belong to the current shell: a new terminal or agent command process must load
the environment again, or inherit it from its launcher.

To enable repository Git hooks once per clone:

```bash
git config core.hooksPath .githooks
```

`commit-msg` requires `cog`; `pre-push` checks formatting, fetches corpora and
runs the full Cangjie suite, which builds the tested packages. They are [plain scripts](../.githooks).

## Build and run

```bash
cjpm build
target/release/bin/cjls --config-schema
```

The server is `target/release/bin/cjls` (`cjls.exe` on Windows). `cjpm run` starts
it over stdio; it waits for LSP traffic. The standalone commands are useful for
inspection:

| Command after building | Purpose |
|---|---|
| `target/release/bin/cjls project --dir <dir>` | Print the detected project as `cj-project.json` |
| `target/release/bin/cjls fmt --check build.cj modules` | Report source files that need formatting; exit nonzero if any |
| `target/release/bin/cjls fmt <path>...` | Format selected files in place |
| `target/release/bin/cjls fetch-src --dir <dir>` | Download the detected SDK's matching std and stdx sources for navigation |
| `target/release/bin/cjls --config-schema` | Print the settings JSON Schema |

`cjls fetch-src` installs both source trees in `$CANGJIE_HOME/src` by default.
It stages both packages with their licenses (`LICENSE` and `LICENSE.stdx`)
before replacing an existing installation. Nightlies use the two commits in
their release notes. Supported releases use
`cangjie_runtime` at `v<version>` and `cangjie_stdx` at `v<version>.1`.
For a custom destination, set `cangjieSrc` or `CANGJIE_SRC` to that directory.
A project declaring the matching stdx binaries via `CANGJIE_STDX_PATH` or
`cangjieStdxPath` can then navigate into stdx source declarations.

The server and generator CLIs use [jian](https://github.com/FilaCo/jian) as a Git dependency;
`cjpm.lock` records the resolved commit. The first build needs GitHub access to
fetch it. Commands and options are declared with `@JianCommand` and
`@JianCallback`; generators register their sole action declaratively, for example
`@JianCommand[SYNTAX_CODEGEN_APP, root: true]`.
The server declarations are in `modules/cjls/src/command.cj`.
Run each executable with `--help` for its generated usage and options;
`cjls <command> --help` and `cjls help <command>` describe a server subcommand.
With no arguments, cjls serves LSP over stdio; `--config-schema` remains a
standalone invocation. Usage errors return 2 and write to stderr.

CLI entrypoints use `main(args) → runCommand(args, …) → *_APP.run(…)` with
module-local wrappers and prefixed application names. Commands stay registered
through Jian annotations; command tests call `runCommand` to exercise the same
application and failure boundary as the executable. Commands and callbacks receive
the effective per-run streams through
`output!: JianOutput = JianCurrentOutput()`; `runCommand` selects stdout/stderr
once for help, usage errors and action output. Generators use `JianApp` without
custom context; the server retains `JianContextApp<CommandContext>` for its logger.
Direct calls to annotated functions supply `output: JianOutput(...)` explicitly.
Generator actions let exceptions propagate to `runCommand`, which writes
`error: <message>` to stderr, flushes it and returns 1; usage errors return 2.
Generators let `Error` propagate. `cjls` retains its logger, catches both
`Exception` and `Error`, and uses its callback to serve LSP by default, with
stdout reserved for the protocol. Generator path validation rejects blank inputs:
`lsp_codegen` trims surrounding ASCII whitespace, while `syntax_codegen` and
`fbs_codegen` preserve nonblank path spelling.

The Cangjie runtime is linked statically: the server and generators run without
an SDK environment. Generators link the same `cjformat` library as the server. Linux
executables still use system glibc and libstdc++. Release builds use Ubuntu 22.04
and check the executable in a clean Ubuntu 22.04 container with `libstdc++6`
installed; a local build on a newer system may require newer system libraries.
To run the same compatibility check locally (requires Docker):

```bash
bash .github/scripts/check-linux-compat.sh target/release/bin/cjls
```

Project formatting policy is documented in [Formatter configuration](formatting.md).

### Nix package

On `x86_64-linux` (`aarch64-darwin` later), build the flake's default package:

```bash
nix build
./result/bin/cjls --config-schema
```

For the build and test commands in this guide, enter the default (`nightly`)
development shell:

```bash
nix develop
```

The shell sets `CANGJIE_HOME` and `CANGJIE_STDX_PATH` (the matching static stdx
directory); no separate SDK installation or environment setup is required.

Nix fetches the Git revisions in `cjpm.lock` and generates `cangjie-repo.toml` for
an offline, build-local dependency cache. When locked sources change, update the
package-name entry in `gitHashes` in [`nix/package.nix`](../nix/package.nix). These
hashes include the Git metadata required by cjpm (`leaveDotGit = true`).

CI builds Linux package on native runners as non-blocking checks.

## Choose checks for a change

| Change | Start with | Broader verification |
|---|---|---|
| Documentation only | Local links, command/source consistency, `python3 scripts/docs.py check` | Docs-script tests when changing that tooling |
| Library or analysis behavior | A focused unit/fixture regression test | Full Cangjie suite and formatting |
| Routing, lifecycle, threading or wire behavior | Unit tests of the responsible layer | Relevant e2e tests with the built binary |
| Grammar or generated code | Affected module's generation/conformance tests | Full suite and formatting; corpus/oracle checks where applicable |
| Performance-sensitive behavior | Correctness test, then `@Bench` | Relevant server perf scenarios and query-count thresholds |

Test selection here describes existing behavior. Test tiers/default corpus
selection are being reconsidered in [#66](https://github.com/ide4cj/cjls/issues/66).
Do not treat a focused run as the full suite or silently exclude gates from it.

### Focused and full Cangjie tests

For a small change, start with the relevant test class. Example:

```bash
cjpm test --no-progress --target-dir target/test '--filter=ConnectionCloseTest.*'
```

The filter is `<TestClass>.<testCase>` with `*` wildcards. Cases needing corpora
require the fetch below first. Before a full suite on a fresh worktree, fetch the
pinned external suites:

```bash
python3 tests/corpora/fetch.py
cjpm test --no-progress --timeout-each=2m --target-dir target/test
```

The fetch populates `.corpora/` with the external sources pinned in the script.
It is needed once per worktree and when a pin changes; missing corpora fail the
tests that need them. Fetching needs network access. Full test dependencies are
recorded by [fetch.py](../tests/corpora/fetch.py).

Keep build output in `target/release`, tests in `target/test`: build and test in
the same target directory invalidate each other's cache (D27). `--no-progress`
avoids the [reported progress-reporter stall](sdk-issues.md#k10); CI's timeout bounds a hung test, not a
timing assertion in test code. Tests use the manifest's 2 GB heap setting.

Unit tests sit beside code as `*_test.cj`. Analysis tests use
[`loupe.fixture`](../modules/loupe/src/fixture) (D43). To update expected output
intentionally, in Bash:

```bash
UPDATE_EXPECT=1 cjpm test --no-progress --target-dir target/test '--filter=<Class>.<case>'
```

Read the resulting diff. Diagnostics and error-root baselines are checks, not
values to bless automatically: new roots require attribution to a known gap and
idiomatic code stays idiomatic (D108, D121). See
[analysis rules](design/02-analysis.md) and
[testing conventions](design/03-conventions.md) for the contract. The full suite
also checks analysis after SDK macro expansion; see the
[macro host notes](../modules/macro_host/README.md) for that gate.

### Formatting and documentation

```bash
cjpm build
target/release/bin/cjls fmt --check build.cj modules
python3 scripts/docs.py check
```

Use `git blame --ignore-revs-file .git-blame-ignore-revs <file>` to look through
the repository-wide formatting migration. Keep its recorded hash aligned with
the final commit if the migration is squash-merged or rebased.

For changes to `scripts/docs.py`, also run:

```bash
python3 -m unittest discover -s scripts -p '*_test.py'
```

The docs check validates ADR headers/IDs and duplicate rule IDs; it is not a
Markdown link checker or proof that prose matches code. Inspect links and affected
examples separately. Documentation-only edits need no Cangjie rebuild unless
validating a command or code example requires it.

### Coverage

Use a separate instrumented cache (D49, D51, D120):

```bash
python3 tests/corpora/fetch.py
cjpm test --coverage -g --no-progress --timeout-each=2m --exclude-tags gate --target-dir target/cov
cjcov -r . -s modules -x -j --html-details -o coverage
python3 .github/scripts/coverage.py coverage/coverage.json
```

`-g` disables release optimization; never benchmark that build. Coverage excludes
the `gate`-tagged corpus checks; ordinary full tests retain them. The formatter's
repository/corpus preservation checks and the parser's repository-wide reparse
check are gates too: instrumented whole-repository checks can exceed the per-case
coverage timeout; focused formatter and reparse tests still run under coverage.
The [coverage reporter](../.github/scripts/coverage.py) defines exclusions for
generated, macro and test-support code. Its percentage is the project's measure.
Read uncovered changed lines in `coverage/index.html`. Do not infer correctness
from a percentage. `coverage/`, `cov_output/` and `*.gcda` are untracked outputs.

For a provenance-checked report of added/modified files, use the repository
procedure instead of generating raw coverage above:

```bash
python3 scripts/change_coverage.py run
python3 scripts/change_coverage.py report --base origin/master
```

Fetch corpora first. The runner uses the same test/generation options shown above
and records inputs only after successful generation; the report rejects missing
or stale artifacts and shares CI's file-selection policy. `--base` chooses changed
files relative to the merge-base, not baseline coverage. See the
[coverage skill](../.agents/skills/change-coverage/SKILL.md) for interpretation and
limits of the input fingerprint.

### End-to-end tests

```bash
cjpm build
python3 tests/corpora/fetch.py
uv run --project tests/e2e --locked pytest tests/e2e
```

These drive the real binary over stdio with editor capabilities. `CJLS_BIN`
overrides the executable; `CJLS_E2E_SDK` overrides the SDK used by SDK-dependent
cases (otherwise `CANGJIE_HOME`). CI also runs the pin-built `cjo`, `loupe.vfs`,
`loupe.hir` and `loupe` test binaries and e2e on Linux against each release in `.cangjie-window`; each job names its
channel and version. Run a built unit-test set locally with
`python3 .github/scripts/sdk_window.py test <installed-sdk>/cangjie`.
Fetch its matching source corpus with
`python3 tests/corpora/fetch.py --sdk-version <version>` and set
`CJLS_TEST_STD_SOURCES` to the printed std directory for both unit tests and e2e.
Retain the pin's runtime environment for the unit binaries; the runner changes only
`CANGJIE_HOME` to select the std being read. The e2e driver retains the pin's
runtime for tools such as `cjpm`; its server child has SDK/runtime variables
removed by the shared fixture, as an editor started without them would.
Keep the SDK and std corpus available: those
cases can skip when missing; review skips before claiming full coverage.
Editor-client tests live in their own repositories; paired branch conventions
are in D32 and [the org guide](https://github.com/ide4cj/.github/blob/main/CONTRIBUTING.md).

### Negative semantic compiler oracle

The [negative semantic matrix](../tests/semantic/README.md) checks native `.cj`
runner headers and separate `.info` workspace scenarios against the pinned
compiler and the built server. Scenarios declare whole packages, exact diagnostics
and editing steps; source ranges are
marked in the code rather than maintained as numeric offsets:

```bash
cjpm build
python3 -m unittest discover -s tests/semantic -p '*_test.py'
python3 tests/semantic/oracle.py --sdk "$CANGJIE_HOME" --output target/semantic-oracle
```

Use a new output directory for each run. Known missing/extra diagnostics are an
issue-attributed KNOWN directives beside their expectations: new discrepancies and unexpected fixes
fail. The separate Semantic oracle CI job retains compiler/server logs and a
machine-readable report, including in the CI invoked before release publication.
It supplements the existing accepted-source gates; it does not change default
`cjpm test` selection while #66's tier decision is pending. See the matrix's
README for focused selection, cross-file edits, timeouts and SDK applicability.

### Fuzzing and performance

In Bash, with the corpora already fetched:

```bash
cjHeapSize=2GB cjpm test --no-progress --fuzz --target-dir target/fuzz '--filter=*CoverageGuided*.*'
cjpm bench '--filter=VfsPathBench.*'
```

Use `std.unittest`'s `Arbitrary`/`Shrink` for random inputs, and `@Bench` in
`*_bench_test.cj` for measurements (C7, C10). One benchmark filter per invocation;
only the last is used if repeated. Benchmark candidates separately, record SDK,
platform and load, and quote timings only from a quiet machine. No benchmark
is run merely to verify a documentation edit.

Server performance uses [tests/perf](../tests/perf):

```bash
uv run --project tests/perf --locked cjls-perf run --server cjls -o perf.json
uv run --project tests/perf --locked cjls-perf check perf.json
uv run --project tests/perf --locked cjls-perf compare before.json perf.json
```

Create `before.json` from the baseline revision before comparison. Scenario/server
definitions are in that project; some require std's corpus sources. Query counts
are gated by `thresholds.toml`; noisy CI timings are reports, not thresholds (D81).
Follow [benchmark isolation](procedures.md#benchmark-isolation) for coordinated
measurement windows, required evidence and machine/load limitations. A portable
automatic locking/monitoring runner is explicitly deferred.

## Generated code

Edit inputs and regenerate; never patch generated output to fix a behavior.
Build generators before changing/removing output so a broken generated package
does not prevent running the generator. Read the relevant module notes first.

| Output | Inputs and procedure |
|---|---|
| `modules/cjsyntax/src/syntax_kind.cj`, `src/ast/nodes.cj` | `syntax_kinds.toml`, `cangjie.ungram`; [cjsyntax notes](../modules/cjsyntax/README.md) |
| `modules/cjls/src/lsp_types/` | `metaModel.json`, `lsp_codegen.toml`; [lsp_codegen notes](../modules/lsp_codegen/README.md) |
| `.cjo` and macro protocol flatbuffer views | schemas/configs; [cjo](../modules/cjo/README.md), [macro_server](../modules/macro_server/README.md), [fbs_codegen](../modules/fbs_codegen/README.md) |

Generator tests compare checked-in output; syntax conformance checks trees
against the ungrammar. The compiler corpus/oracle harness is not fully checked
in yet (#114); do not claim it ran from the normal suite. Generator CLI/check
mode changes remain tracked in #112. Formatting uses the shared library (D150).

## Toolchain constraints

Preserve these existing constraints until evidence on the pinned SDK justifies
a change. [SDK issues](sdk-issues.md) is the canonical record of defect evidence,
observed versions/platforms and uncertainty; independent probes remain in #332.
The table below identifies the constraints to preserve in this checkout.

| Constraint | Reason / reference |
|---|---|
| `cjls` links `--static` | The server must run without SDK env |
| Preserve the Linux release baseline and runtime-container check | System glibc/libstdc++ remain dynamic; C32, D142 |
| Per-target release `-O2`, except `platform`'s `-O1` | `-g` builds must stay unoptimized (D51); [K14](sdk-issues.md#k14), D102 |
| Keep module/root `-Woff unused`; other warnings remain enabled | Existing generated/macro warnings; `-m` reads module settings (D97) |
| No LTO or `-dead_strip` | [K5](sdk-issues.md#k5), [K6](sdk-issues.md#k6), D20 |
| No `std.ast` reachable from runtime packages | Avoid linking the compiler parser into the server |
| Read `list[i]` before removing a tuple/struct element | [K7](sdk-issues.md#k7) |
| Blocking foreign functions are neither `@FastNative` nor named as known libc functions | [K2](sdk-issues.md#k2), C5, D13 |

Macros generate unqualified names: their consumers must import the names used
by expansions. Enum constructors leak into package scope; avoid collisions
(e.g. `As<Member>` union variants). Macro-generated statics must not initialize
through user code; package initialization order is undefined. Check changes by
building a consumer, not only the macro package. See
[stdxx notes](../modules/stdxx/README.md) and affected module notes.

### Troubleshooting

| Symptom | Check first |
|---|---|
| `cjpm` found but stdx or runtime library missing | SDK selection, `CANGJIE_HOME`, `CANGJIE_STDX_PATH` and SDK environment in this process |
| Compiler processes hang | POSIX shim is ahead of the real cjc on PATH ([K17](sdk-issues.md#k17)); distinguish the separate pipe-draining risk [K18](sdk-issues.md#k18) |
| Tests fail naming a missing corpus | Run `tests/corpora/fetch.py` in this worktree |
| macro_server tests report no runtime for the host | Verify `CANGJIE_HOME` names an SDK containing `std.ast` for the host architecture and shared-library suffix; bundled foreign runtimes are ignored |
| Source changes appear ignored | cjpm tracks mtimes, not content; `cjpm clean` is needed after restoring old mtimes |
| SDK change uses stale objects | Root `build.cj` detects compiler version changes (D27); check selected compiler |

`*.cj.macrocall` and `lib-macro_*.dylib` beside sources are build output: do not edit
or commit them. Clean only the current worktree's outputs when needed.

## Prepare a review

Use Conventional Commits (`type(scope): subject`). `cog` checks commits and PR
titles because PRs are squash-merged. Keep the change, its regression tests and
invalidated docs together. Explain the problem, resulting behavior, key design
choice, verification and remaining limitations. Explain non-obvious algorithms
and tradeoffs so a reviewer can assess the change.

Update docs for a new constraint or real decision; do not repeat API inventories.
See [when to write docs](README.md#when-a-change-writes-here). Allocate an ADR with
`python3 scripts/docs.py new-adr <slug> "<decision>"`; do not edit the generated
ADR index. Open questions live in issues labeled `question`.

CI runs builds/tests on its supported platforms, format/docs/commit checks,
fuzzing, e2e and performance; [coverage](../.github/workflows/coverage.yml) is a
separate workflow (D49). macOS build, test and e2e jobs still run but temporarily
do not fail the workflow while the SDK GC-root crash in [#466](https://github.com/ide4cj/cjls/issues/466)
is unresolved; their test and e2e checks are also optional in the master ruleset.
Restore both requirements after the SDK fix is revalidated. Release packaging
still requires all platform binaries. Weekly and nightly releases are maintained by the
[release workflows](../.github/workflows); `nightly-build` is updated in place,
never deleted (D39). A toolchain bump updates both pins, the corpus source commit
and schema inputs as required; see D62/D65 and the affected generator notes.

The [documentation migration](https://github.com/ide4cj/cjls/issues/455) records
acceptance evidence and limitations. SDK probes remain in
[#332](https://github.com/ide4cj/cjls/issues/332); automation and editor integration
limits are in [Procedures](procedures.md). Module notes are linked from the
[documentation index](README.md#module-notes). Historical ADRs remain the record
of why choices were made; current rules are in `docs/design/`.
