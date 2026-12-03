"""Go to definition as an editor asks for it: the request over stdio, with a real client's capabilities, in a
workspace the server loaded. What each name resolves to is `loupe`'s tests; links and their ranges the handler's (C7)."""

import json
import os
import pathlib
import runpy
import subprocess

import pytest
from lsprotocol import types
from pygls.uris import to_fs_path
from pytest_lsp import LanguageClient

from conftest import CJLS, CLIENTS, REPO, capabilities, loaded

# an SDK for std's `.cjo`, passed as an editor passes it: the server's environment has none (CI's
# CJLS_E2E_SDK, else the one of the shell); std's sources, as tests/corpora/fetch.py fetches them
SDK = os.environ.get("CJLS_E2E_SDK") or os.environ.get("CANGJIE_HOME")
CANGJIE_STD = pathlib.Path(os.environ.get("CJLS_TEST_STD_SOURCES") or
                           REPO / ".corpora" / "cangjie_runtime" / "stdlib" / "libs" / "std")
CANGJIE_SRC = CANGJIE_STD.parent

SOURCE = """\
class K {
    func f(): Int64 { 1 }
}
func g(n: Int64): Int64 { n }
func g(b: Bool): Int64 { 0 }
func main(): Int64 {
    let k: K = K()
    k.f() + g(1)
}
"""


def targets(answer) -> list[tuple[pathlib.Path, int, int]]:
    """Where each target of a definition is: its file, and the line and column of its name."""
    if answer is None:
        return []
    found = answer if isinstance(answer, list) else [answer]
    return [
        (pathlib.Path(to_fs_path(t.target_uri)), t.target_selection_range.start.line,
         t.target_selection_range.start.character)
        if isinstance(t, types.LocationLink)
        else (pathlib.Path(to_fs_path(t.uri)), t.range.start.line, t.range.start.character)
        for t in found
    ]


@pytest.mark.parametrize("editor", CLIENTS)
async def test_a_name_goes_to_its_declarations(server: LanguageClient, tmp_path, editor):
    # arrange
    (tmp_path / "a.cj").write_text(SOURCE)
    file = tmp_path / "a.cj"

    @server.feature(types.CLIENT_REGISTER_CAPABILITY)
    def register(params: types.RegistrationParams):
        pass

    await server.initialize_session(
        types.InitializeParams(
            capabilities=capabilities(editor),
            workspace_folders=[types.WorkspaceFolder(uri=tmp_path.as_uri(), name="ws")],
        )
    )
    await loaded(server)

    async def definition(line: int, character: int):
        return await server.text_document_definition_async(
            types.DefinitionParams(
                text_document=types.TextDocumentIdentifier(uri=file.as_uri()),
                position=types.Position(line=line, character=character),
            )
        )

    # act
    type_definition = await definition(6, 11)
    local_definition = await definition(7, 4)
    member_definition = await definition(7, 6)
    overload_definition = await definition(7, 12)
    builtin_definition = await definition(3, 10)

    # assert: a type, a name in a body, a member after a `.`, an overload
    assert targets(type_definition) == [(file, 0, 6)]
    assert targets(local_definition) == [(file, 6, 8)]
    assert targets(member_definition) == [(file, 1, 9)]
    # its parameters of built-in types: one picked with std's `.cjo` or without (a server finds an SDK
    # where the shell has one, not in CI)
    assert targets(overload_definition) == [(file, 3, 5)]
    # `Int64` is built in: nothing to go to
    assert builtin_definition is None
    # a link where the client takes one
    definition_caps = capabilities(editor).text_document.definition
    if definition_caps and definition_caps.link_support:
        assert isinstance(type_definition[0], types.LocationLink)

    await server.shutdown_session()


@pytest.mark.skipif(SDK is None or not CANGJIE_STD.is_dir(),
                    reason="no SDK (CJLS_E2E_SDK), or no std's sources (tests/corpora/fetch.py)")
@pytest.mark.parametrize("editor", CLIENTS)
async def test_a_name_of_std_goes_to_its_source(server: LanguageClient, tmp_path, editor):
    # arrange
    file = tmp_path / "a.cj"
    file.write_text("func f(s: String): Unit {}\n")

    @server.feature(types.CLIENT_REGISTER_CAPABILITY)
    def register(params: types.RegistrationParams):
        pass

    await server.initialize_session(
        types.InitializeParams(
            capabilities=capabilities(editor),
            workspace_folders=[types.WorkspaceFolder(uri=tmp_path.as_uri(), name="ws")],
            initialization_options={
                "cangjieHome": pathlib.Path(SDK).resolve().as_uri(),
                "cangjieSrc": CANGJIE_SRC.resolve().as_uri(),
            },
        )
    )
    await loaded(server)

    # act
    answer = await server.text_document_definition_async(
        types.DefinitionParams(
            text_document=types.TextDocumentIdentifier(uri=file.as_uri()),
            position=types.Position(line=0, character=11),
        )
    )

    # assert: std's `String`, at its name
    [(path, line, character)] = targets(answer)
    assert path == CANGJIE_SRC.resolve() / "std" / "core" / "string.cj"
    written = path.read_text(encoding="utf-8").splitlines()[line]
    assert written.startswith("public struct String ")
    assert written[character:].startswith("String")

    # arrange: opening the SDK file outside all workspace roots must preserve its context
    # without triggering discovery of an unrelated loose-file project.
    source = path.read_text(encoding="utf-8")
    server.text_document_did_open(types.DidOpenTextDocumentParams(
        text_document=types.TextDocumentItem(
            uri=path.as_uri(), language_id="cangjie", version=1, text=source,
        ),
    ))
    collection_character = written.index("Collection<")

    # act
    second = await server.text_document_definition_async(types.DefinitionParams(
        text_document=types.TextDocumentIdentifier(uri=path.as_uri()),
        position=types.Position(line=line, character=collection_character),
    ))

    # assert
    [(sibling, sibling_line, sibling_character)] = targets(second)
    assert sibling == CANGJIE_SRC.resolve() / "std" / "core" / "collection.cj"
    assert sibling.read_text(encoding="utf-8").splitlines()[sibling_line][sibling_character:].startswith("Collection")

    # act: browsing std must leave the project's binary type resolution intact.
    again = await server.text_document_definition_async(types.DefinitionParams(
        text_document=types.TextDocumentIdentifier(uri=file.as_uri()),
        position=types.Position(line=0, character=11),
    ))
    symbols = await server.workspace_symbol_async(types.WorkspaceSymbolParams(query="String"))

    # assert
    assert targets(again) == [(path, line, character)]
    assert not symbols

    await server.shutdown_session()


@pytest.mark.skipif(not os.environ.get("CJLS_E2E_FETCH_SRC"), reason="requires network source archives")
@pytest.mark.parametrize("mirror", [True, False] if os.environ.get("CJLS_E2E_FETCH_SRC") == "with-fallback" else [True])
async def test_fetched_std_and_stdx_go_to_source(server: LanguageClient, tmp_path, mirror):
    # arrange
    sdk = pathlib.Path(SDK).resolve(strict=True)
    configured = os.environ.get("CANGJIE_STDX_PATH")
    if configured:
        stdx = pathlib.Path(configured)
    else:
        [stdx] = sdk.glob("third_party/stdx/*/static/stdx")
    sources = tmp_path / "source archives"
    # The child compiler needs this SDK's DLL search paths on Windows and its runtime on POSIX.
    setup = runpy.run_path(str(REPO / ".github/actions/setup-cangjie/setup.py"))
    changes, entries = setup["environment"](str(sdk))
    cli_env = dict(os.environ, **changes)
    cli_env["PATH"] = os.pathsep.join([*entries, os.environ["PATH"]])
    if not mirror:
        # Force the archive mirror offline. Nightly commit lookup has its own independent mirror.
        (tmp_path / ".curlrc").write_text(
            'noproxy = "github.com,api.github.com"\n'
            'connect-to = "github.com:443:127.0.0.1:1"\n'
        )
        cli_env["CURL_HOME"] = str(tmp_path)

    # act
    subprocess.run([CJLS, "fetch-src", "--dir", str(sources)], env=cli_env, check=True)

    # assert
    assert (sources / "std/core/string.cj").is_file()

    # arrange
    root = tmp_path / "workspace"
    root.mkdir()
    file = root / "example.cj"
    file.write_text("package app\nimport stdx.encoding.json.JsonValue\nfunc inspect(value: JsonValue, name: String): Unit {}\n")
    model = {"modules": [{"name": "app", "root": ".", "deps": ["stdx"]}],
             "binaries": [{"name": "stdx", "paths": ["${CANGJIE_STDX_PATH}"]}]}
    (root / "cj-project.json").write_text(json.dumps(model))
    caps = capabilities("neovim")
    caps.workspace.configuration = False

    @server.feature(types.CLIENT_REGISTER_CAPABILITY)
    def register(_params):
        pass

    await server.initialize_session(types.InitializeParams(
        capabilities=caps,
        workspace_folders=[types.WorkspaceFolder(uri=root.as_uri(), name="ws")],
        initialization_options={"cangjieHome": str(sdk), "cangjieSrc": str(sources),
                                "cangjieStdxPath": str(stdx), "macroExpansion": False},
    ))
    await loaded(server)

    # act
    answer = await server.text_document_definition_async(types.DefinitionParams(
        text_document=types.TextDocumentIdentifier(uri=file.as_uri()),
        position=types.Position(line=2, character=22),
    ))

    # assert
    [(path, line, column)] = targets(answer)
    assert path == sources / "stdx/encoding/json/json_value.cj"
    assert path.read_text(encoding="utf-8").splitlines()[line][column:].startswith("JsonValue")

    # act
    std_answer = await server.text_document_definition_async(types.DefinitionParams(
        text_document=types.TextDocumentIdentifier(uri=file.as_uri()),
        position=types.Position(line=2, character=39),
    ))

    # assert
    [(std_path, line, column)] = targets(std_answer)
    assert std_path == sources / "std/core/string.cj"
    assert std_path.read_text(encoding="utf-8").splitlines()[line][column:].startswith("String")
    await server.shutdown_session()
