# macro_server

Protocol adapter for the SDK's `LSPMacroServer`, independent of loupe and LSP.
[D87](../../docs/adr/0087-workspace-macros-run-in-the-sdks-macro-server.md)
explains process isolation; the [macro host](../macro_host/README.md) owns build
and expansion orchestration.

## Updating the SDK protocol

[format.cj](src/format.cj) is generated from
[MacroMsgFormat.fbs](MacroMsgFormat.fbs) through
[macro_msg_format.toml](macro_msg_format.toml) (`write = true` generates views
and writers). On a nightly update, copy `schema/MacroMsgFormat.fbs` from the
compiler commit named in its release notes, record that commit in the config,
and inspect that commit's `src/Macro/MacroEvaluationSrv.cpp` and
`MacroEvalMsgSerializer.cpp` for how fields are consumed. Build the generator
before changing generated output, then run from the repository root:

```bash
cjpm build
target/release/bin/fbs_codegen modules/macro_server/macro_msg_format.toml
```

Follow [generator verification](../fbs_codegen/README.md#regeneration-and-verification).
If SDK token kinds change, update `KINDS` in [token_numbers.cj](src/token_numbers.cj)
from `include/cangjie/Lex/Tokens.inc`; `TokenNumbersTest` checks this fallback
against the selected SDK. Prefer the SDK's own file when available. The built-in
table supports archives without it; 1.0 uses its first 156 kinds plus `ILLEGAL`,
with newer contextual keywords sent as identifiers (D95, D104). For SDKs
without headers, the fallback uses the two additional `EXCLAVE` and `DEMODE`
kinds starting at nightly `1.3.0-alpha.20261110001016`.

## Wire and process constraints

Frames carry a native `size_t` length, 8 bytes little-endian on supported targets,
then a `MacroMsg`. Calls are serial: one `MacroCall` in `multiCalls`, one
`MacroResult`, then `exitTask(false)` without an answer to clear call diagnostics.
cjc reads `id`, `begin`, `end`, `methodName`, `packageName`, `libPath` and vectors
without null checks, so calls populate all of them. Symbols are named
`macroCall_{a|c}_<Macro>_<package with dots replaced by underscores>`; `a` denotes
attribute calls. See [connection.cj](src/connection.cj).

[process.cj](src/process.cj) supplies SDK-specific arguments and library paths
to `platform.startPiped`. The arguments identify read/write pipe ends, serial
mode (`0`), cjc and, when needed, the parent process to watch. These are separate
pipes from stdin/stdout: POSIX uses `/bin/sh` to move them to fds 3/4; Windows
inherits only their handles and stderr through `CreateProcessW`, suspended until
assigned to a kill-on-close job (D91, D101). See [platform](../platform/README.md).

Search the selected SDK's runtime directory, then its `tools/lib`, before
inherited library paths, matching `envsetup`. Another SDK's inherited library
path can override `RUNPATH` and load the wrong `libcangjie-lsp`; this was observed
with 1.0.5 in [#310](https://github.com/ide4cj/cjls/issues/310).
The former notes record the same arguments, descriptors and protocol schema
working with 1.0.5, 1.2.0 and the then-pinned nightly; this is historical
compatibility evidence, not verification of future SDKs.

## Tokens and verification

Tokens must match cjc's lexer, including whole strings, `>=>` and `!in`.
[MacroTokenWriter](src/macro_tokens.cj) records the differences from cjsyntax;
`std.ast.cangjieLex` is the test oracle when compiler source and behavior differ.
Printing an expansion preserves its parser meaning, with ranges in printed text
alongside server positions. For generated identifiers, cjc re-lexes
their values in `ProcessCombinedToken`, so `Token(IDENTIFIER, "Int8")` becomes the
primitive type keyword. Re-lex before choosing spaces: a generated `"."` next to a
`DOT` must not become `..`, and a generated number needs separation from a dot.
Only backquotes already in the value keep a keyword an identifier. An identifier
that becomes several tokens gets one printed span per token, positioned within
its original value. Literal quoting is checked by re-lexing; spaces are omitted
only for pairs known not to glue. Keep numbers adjacent to range operators: the
SDK accepts `1.5x..` but rejects `1.5x ..`, so inserting a space can itself
introduce a lexer error. The minimized generated input is retained in the corpus.

[MacroRelexTest](src/macro_relex_test.cj) independently processes input tokens
using the SDK lexer for identifier values and the four composite-operator splits
from cjc's `ProcessCombinedToken`, then compares them with the SDK's tokens of
the printed text. It covers every lexable default spelling in the selected SDK,
synthetic literal and multi-token values, neighbouring tokens, and randomized
values and mixed token streams with shrinking. Coverage-guided streams contain
at most 32 source pieces: cjc's comparison instrumentation retains pinned memory
on enum matches (D24), so unbounded repeated lexing can exhaust the test heap.
SDK token numbering is read once per test process. It preserves composite-operator
adjacency in the comparison and treats `UNIT_LITERAL` and `()` as the same unit
constant. Forced experimental kinds that the active SDK dialect only lexes as
identifiers have no source representation and are excluded from the ordinary
kind round-trip, while their spellings still exercise identifier re-lexing.
This is not a differential test of the compiler's whole macro pipeline or of
source positions. The oracle re-lexes adjacent `GE`/`GT` and `RSHIFT_ASSIGN`/`GT`
pairs in isolation: the SDK wrapper can skip arrow recombination immediately
after another pair ([K27](../../docs/sdk-issues.md#k27)). Other token kinds and
values still come directly from the SDK; the production lexer is not the oracle.
The real SDK `Id`/hover regression in macro_host separately
checks the result reaches analysis.

Run the generated cases normally or with comparison coverage in a separate cache:

```bash
cjpm test --no-progress --target-dir target/test '--filter=MacroRelex*.*'
cjpm test --no-progress --fuzz --target-dir target/fuzz -m modules/macro_server '--filter=MacroRelexCoverageGuidedTest.*'
```

Tests need `CANGJIE_HOME`: they run the SDK server on its shipped `@Derive`
library without building a workspace macro. Test support selects a runtime with
the host architecture and shared-library suffix, so foreign runtimes bundled in
the SDK cannot affect selection. Lexer comparisons also need the std
corpus in `.corpora/cangjie_runtime`; fetch it as described in
[Development](../../docs/development.md#focused-and-full-cangjie-tests).
Only tests import `std.ast`; runtime packages must keep it out of their dependency
graph ([toolchain constraints](../../docs/development.md#toolchain-constraints)).
