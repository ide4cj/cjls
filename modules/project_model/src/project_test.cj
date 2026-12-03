package project_model

import std.collection.*
import std.env.getTempDirectory
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import fjson.*
import loupe.db.*
import loupe.hir.{PackageRef, defMap}
import loupe.vfs.{Vfs, VfsPath, readFiles}

/**
 * A directory of its own under the temporary one, holding `files` (paths relative to it, with `/`
 * between names, and their text).
 */
func tree(files: Array<(String, String)>): VfsPath {
    let dir = Directory.createTemp(getTempDirectory())
    for ((relative, text) in files) {
        let path = relative.split("/").fold(dir) { parent, name => parent.join(name) }
        if (!exists(path.parent)) {
            Directory.create(path.parent, recursive: true)
        }
        File.writeTo(path, text.toArray())
    }
    VfsPath.file(dir)
}

func removeTree(dir: VfsPath): Unit {
    remove(dir.filePath.getOrThrow(), recursive: true)
}

/**
 * An environment with `CANGJIE_HOME` at `/sdk` and nothing else.
 */
func sdkEnv(name: String): ?String {
    if (name == "CANGJIE_HOME") { getTempDirectory().join("sdk").toString() } else { None }
}

func noEnv(_: String): ?String {
    None
}

let LINUX = Cfg(
    [("os", "Linux"), ("arch", "x86_64"), ("env", "gnu"), ("backend", "cjnative"), ("test", "true")]
)

/**
 * Every package of `model` as `module: package=file,file`, its files relative to `dir`.
 */
func packagesOf(model: ProjectModel, dir: VfsPath): Array<String> {
    let out = ArrayList<String>()
    for (module in model.modules) {
        for (pkg in module.packages) {
            out.add(
                "${module.name}: ${pkg.name}=${String.join(pkg.files.map {file => relative(file, dir)}, delimiter: ",")}"
            )
        }
    }
    out.toArray()
}

@Test
class DeclaresMainTest {
    @TestCase[sample in [
        ("main(): Int64 {\n    0\n}\n", true),
        ("/** doc */\n@When[os == \"Linux\"]\nmain() {}", true),
        ("func main() {}", true),
        ("class C {\n    func main() {}\n}\n", false),
        ("let domain = 1\nlet s = \"main\"\nlet t = \"\${ { => main }() }\"\n", false),
        ("let r = #\"main\"#\n// main()\n/* main() /* main */ */\n", false),
        ("func f(x!: Int64 = main) {}", false),
        ("", false)
    ]]
    func aMainIsTheKeywordOutsideEveryBracketAndString(sample: (String, Bool)) {
        // act
        let found = declaresMain(sample[0].toArray())

        // assert
        @Expect(found, sample[1])
    }

    @TestCase
    func aTextThatIsNoUtf8DeclaresNothing() {
        // act
        let found = declaresMain("main() {}".toArray().concat([0xFFu8]))

        // assert
        @Expect(found, false)
    }
}

@Test
class PackageHeaderTest {
    @TestCase[sample in [
        ("package a.b\n", Some("a.b")),
        ("// a comment\n/* a /* nested */ one */\nmacro package m.macros\nimport x", Some("m.macros")),
        ("protected package org::a . b", Some("org::a.b")),
        ("package `type`.ä", Some("type.ä")),
        ("import std.collection.*\n", None),
        ("", None),
        ("package", None)
    ]]
    func theNameIsWhatThePackageLineSays(sample: (String, ?String)) {
        // act
        let name = packageHeader(sample[0].toArray())

        // assert
        @Expect(name, sample[1])
    }
}

@Test
class ProjectJsonTest {
    @TestCase
    func aModuleWithoutPackagesHasOnePerDirectoryNamedAsCjpmNamesThem() {
        // arrange
        let dir = tree(
            [
                ("libs/std/std.cj", ""),
                ("libs/std/collection/list.cj", ""),
                ("libs/std/collection/map.cj", ""),
                ("libs/std/empty/README.md", ""),
                ("libs/std/target/x.cj", "")
            ]
        )
        let json = ProjectJson(modules: [ModuleJson(name: "std", root: "libs/std")])

        // act
        let model = lowerProjectJson(json, dir, env: sdkEnv, cfg: LINUX)
        removeTree(dir)

        // assert - a module named `std` is std: none from the SDK
        @Expect(packagesOf(model, dir), [
            "std: std=libs/std/std.cj",
            "std: std.collection=libs/std/collection/list.cj,libs/std/collection/map.cj"
        ])
        @Expect(model.binaries.size, 0)
        @Expect(model.modules[0].member)
    }

    @TestCase
    func packagesListedAreAllThereIsWithTheirFilesAndHowTheyAreBuilt() {
        // arrange
        let dir = tree(
            [("std/core/a.cj", ""), ("std/core/b.cj", ""), ("std/collection/list.cj", "")]
        )
        let json = ProjectJson(
            cfg: HashMap<String, String>([("env", "ohos")]),
            modules: [
                ModuleJson(
                    name: "std",
                    root: "std",
                    packages: [
                        PackageJson(name: "std.core", files: ["a.cj"], noPrelude: true),
                        PackageJson(name: "std.extra", dir: "std/collection")
                    ],
                    cfg: HashMap<String, String>([("os", "Windows")])
                )
            ]
        )

        // act
        let model = lowerProjectJson(json, dir, env: noEnv, cfg: LINUX)
        removeTree(dir)

        // assert
        @Expect(packagesOf(model, dir), ["std: std.core=std/core/a.cj", "std: std.extra=std/collection/list.cj"])
        @Expect(model.modules[0].packages[0].noPrelude)
        @Expect(model.cfg.get("env"), Some("ohos"))
        @Expect(model.cfg.get("os"), Some("Linux"))
        @Expect(model.modules[0].cfg.flatMap {cfg => cfg.get("os")}, Some("Windows"))
        @Expect(model.modules[0].cfg.flatMap {cfg => cfg.get("env")}, Some("ohos"))
    }

    @TestCase
    func stdHasTheSourcesCangjieSrcNamesAPackagePerDirectory() {
        // arrange
        let src = tree(
            [
                ("std/std.cj", ""),
                ("std/collection/array_list.cj", ""),
                ("std/collection/CMakeLists.txt", "")
            ]
        )
        let env =
            { name: String => if (name == "CANGJIE_SRC") { src.toString() } else { sdkEnv(name) } }

        // act
        let model = lowerProjectJson(ProjectJson(), src, Loading(env, LINUX))
        let without = lowerProjectJson(ProjectJson(), src, Loading(sdkEnv, LINUX))
        removeTree(src)

        // assert
        let sources = model.binaries[0].sources.getOrThrow()
        @Expect(sources.dir, src.join("std"))
        @Expect(sources.packages.map {pkg => pkg.name}, ["std", "std.collection"])
        @Expect(sources.packages[1].files, [src.join("std/collection/array_list.cj")])
        @Expect(without.binaries[0].sources.isNone())
    }

    @TestCase
    func aBinaryOfTheProjectFileNamesItsSourcesRelativeToIt() {
        // arrange
        let dir = tree([("libs/stdx/stdx.cj", ""), ("libs/stdx/net/http.cj", "")])
        let json = ProjectJson(
            binaries: [BinaryJson(name: "stdx", paths: ["bin"], sources: "libs/stdx")]
        )

        // act
        let model = lowerProjectJson(json, dir, Loading(sdkEnv, LINUX))
        let written = toProjectJson(model, dir)
        removeTree(dir)

        // assert
        let stdx = model.binaries[1]
        @Expect(stdx.sources.map {sources => sources.packages.map {pkg => pkg.name}}, Some(["stdx", "stdx.net"]))
        @Expect(written.binaries.getOrThrow()[1].sources, Some("libs/stdx"))
    }

    @TestCase
    func stdComesFromTheSdkAndVariablesFromTheEnvironment() {
        // arrange
        let dir = tree([("app/main.cj", "")])
        let json = ProjectJson(
            modules: [ModuleJson(name: "app", root: "app", deps: ["stdx"], member: false)],
            binaries: [BinaryJson(name: "stdx", paths: ["\${CANGJIE_HOME}/stdx", "\${NOWHERE}/x"])]
        )

        // act
        let loading = Loading(sdkEnv, LINUX)
        let model = lowerProjectJson(json, dir, loading)
        removeTree(dir)

        // assert
        let sdk = VfsPath.file(getTempDirectory().join("sdk"))
        @Expect(model.binaries.map {binary => binary.name}, ["std", "stdx"])
        @Expect(model.binaries[0].paths, [sdk.join("modules/linux_x86_64_cjnative/std")])
        @Expect(model.binaries[1].paths, [sdk.join("stdx"), dir.join("\${NOWHERE}/x")])
        @Expect(loading.problems.size, 1)
        @Expect(model.modules[0].deps, ["stdx"])
        @Expect(!model.modules[0].member)
    }

    @TestCase
    func aModelWrittenOutReadsBackTheSame() {
        // arrange
        let dir = tree([("src/a.cj", ""), ("src/sub/b.cj", "")])
        let model = lowerProjectJson(
            ProjectJson(
                modules: [ModuleJson(name: "app", root: "src", deps: ["stdx"])],
                binaries: [
                    BinaryJson(
                        name: "stdx",
                        paths: ["/opt/stdx"],
                        packages: HashMap<String, String>([("stdx.a", "a.cjo")])
                    )
                ]
            ),
            dir,
            env: sdkEnv,
            cfg: LINUX
        )

        // act
        let text = prettyProjectJson(toProjectJson(model, dir))
        let again = lowerProjectJson(
            fromJsonBytes<ProjectJson>(text.toArray()),
            dir,
            env: sdkEnv,
            cfg: hostCfg()
        )
        removeTree(dir)

        // assert - the cfg written out wins over the host's
        @Expect(again, model)
        @Expect(text.contains("\n  \"modules\": [\n"))
        @Expect(text.contains("\"root\": \"src\""))
    }
}

@Test
class CjpmProjectTest {
    @TestCase
    func stdxPathsExpandForDeclaredDependenciesOnlyAndMissingVariablesAreReported() {
        // arrange
        let manifest =
            """
[package]
name = "app"
[target.x86_64-unknown-linux-gnu.bin-dependencies]
path-option = ["\${CANGJIE_STDX_PATH}"]
"""
        let dir = tree(
            [
                ("declared/cjpm.toml", manifest),
                ("plain/cjpm.toml", "[package]\nname = \"plain\"\n"),
                ("libs/stdx/README", "")
            ]
        )
        let stdx = dir.join("libs/stdx")
        let inherited = withCangjieStdxPath(sdkEnv, stdx.toString())
        let selected = withCangjieStdxPath(inherited, dir.join("selected/stdx").toString())

        // act
        let declared = loadCjpmProject(dir.join("declared/cjpm.toml"), env: inherited, cfg: LINUX)
            .getOrThrow()
        let overridden = loadCjpmProject(dir.join("declared/cjpm.toml"), env: selected, cfg: LINUX)
            .getOrThrow()
        let plain = loadCjpmProject(dir.join("plain/cjpm.toml"), env: inherited, cfg: LINUX)
            .getOrThrow()
        let missing = loadCjpmProject(dir.join("declared/cjpm.toml"), env: sdkEnv, cfg: LINUX)
            .getOrThrow()
        removeTree(dir)

        // assert
        @Expect(declared.model.binaries[1].paths, [stdx])
        @Expect(declared.model.modules[0].deps, ["stdx"])
        @Expect(declared.problems.isEmpty())
        @Expect(overridden.model.binaries[1].paths, [dir.join("selected/stdx")])
        @Expect(plain.model.binaries.map {binary => binary.name}, ["std"])
        @Expect(plain.model.modules[0].deps.isEmpty())
        @Expect(missing.problems.iterator().any {problem => problem.contains("`CANGJIE_STDX_PATH` is not set")})
    }

    @TestCase
    func stdxSourceAttachmentFollowsTheSelectedArtifactsInAMode(): Unit {
        // arrange
        let manifest =
            """
[package]
name = "app"
[target.x86_64-unknown-linux-gnu.release.bin-dependencies]
path-option = ["\${CANGJIE_STDX_PATH}", "other"]
"""
        let dir = tree(
            [
                ("cjpm.toml", manifest),
                ("other/helper.cjo", ""),
                ("sdk-bin/stdx/stdx.encoding.json.cjo", ""),
                ("sdk-src/stdx/encoding/json/json_value.cj", "")
            ]
        )
        let bin = dir.join("sdk-bin/stdx")
        let src = dir.join("sdk-src")
        let env = withCangjieStdxPath(
            { name: String => if (name == "CANGJIE_SRC") { src.toString() } else { sdkEnv(name) } },
            bin.toString()
        )

        try {
            // act
            let model =
                loadCjpmProject(dir.join("cjpm.toml"), env: env, cfg: LINUX).getOrThrow().model

            // assert
            let stdx = model
                .binaries
                .iterator()
                .filter { binary => binary.name == "stdx" }
                .next()
                .getOrThrow()
            let other = model
                .binaries
                .iterator()
                .filter { binary => binary.name == "helper" }
                .next()
                .getOrThrow()

            @Expect(stdx.sources.map { sources => sources.dir }, Some(src.join("stdx")))
            @Expect(other.sources.isNone())
        } finally {
            removeTree(dir)
        }
    }

    @TestCase
    func aWorkspaceIsItsMembersAndThePathDependenciesTheyReach() {
        // arrange
        let dir = tree(
            [
                (
                    "ws/cjpm.toml",
                    "[workspace]\nmembers = [\"a\", \"b\"]\n" +
                        "[target.x86_64-unknown-linux-gnu.bin-dependencies]\npath-option = [\"\${CANGJIE_HOME}/stdx\"]\n" +
                        "[target.aarch64-apple-darwin.bin-dependencies]\npath-option = [\"/mac/stdx\"]\n"
                ),
                (
                    "ws/a/cjpm.toml",
                    "[package]\nname = \"a\"\n[dependencies]\n\"org::b\" = { path = \"../b\" }\ndep = { path = \"../../dep\" }\nremote = { git = \"https://example.com/r.git\" }\n"
                ),
                ("ws/a/src/main.cj", ""),
                ("ws/a/build.cj", ""),
                (
                    "ws/b/cjpm.toml",
                    "[package]\nname = \"b\"\norganization = \"org\"\nsrc-dir = \"lib\"\n"
                ),
                ("ws/b/lib/b.cj", ""),
                ("ws/b/lib/x/y/c.cj", ""),
                ("dep/cjpm.toml", "[package]\nname = \"dep\"\n"),
                ("dep/src/d.cj", ""),
                ("ws/build.cj", "main(): Int64 { 0 }")
            ]
        )

        // act
        let load = loadCjpmProject(dir.join("ws/cjpm.toml"), env: sdkEnv, cfg: LINUX).getOrThrow()
        removeTree(dir)

        // assert
        let model = load.model
        @Expect(packagesOf(model, dir), [
            "dep: dep=dep/src/d.cj",
            "org::b: org::b=ws/b/lib/b.cj",
            "org::b: org::b.x.y=ws/b/lib/x/y/c.cj",
            "a: a=ws/a/src/main.cj",
            "default: default=ws/a/build.cj",
            "default: default=ws/build.cj"
        ])
        @Expect(model.modules.map {module => module.member}, [false, true, true, true, true])
        @Expect(model.modules[4].root, dir.join("ws"))
        @Expect(model.modules[2].deps, ["dep", "org::b", "stdx"])
        @Expect(model.modules[0].deps, Array<String>())
        @Expect(model.binaries.map {binary => binary.name}, ["std", "stdx"])
        @Expect(load.problems.size, 1)
        @Expect(load.problems[0].contains("`remote`"))
    }

    @TestCase
    func noManifestIsNoProjectAndABrokenOneThrows() {
        // arrange
        let dir = tree([("cjpm.toml", "[package\n")])

        // act, assert
        @Expect(loadCjpmProject(dir.join("none/cjpm.toml"), env: noEnv).isNone())
        @AssertThrows[ProjectException](loadCjpmProject(dir.join("cjpm.toml"), env: noEnv))
        removeTree(dir)
    }
}

@Test
class FindProjectTest {
    @TestCase
    func aProjectFileComesBeforeTheManifest() {
        // arrange
        let dir = tree(
            [
                (PROJECT_JSON, "{\"modules\": [{\"name\": \"p\", \"root\": \"src\"}]}"),
                ("cjpm.toml", "[package]\nname = \"m\"\n"),
                ("src/a.cj", "")
            ]
        )

        // act
        let load = findProject(dir, env: noEnv)
        removeTree(dir)

        // assert
        @Expect(load.source.toString(), "${PROJECT_JSON} at ${dir.join(PROJECT_JSON)}")
        @Expect(load.model.modules.map {module => module.name}, ["p"])
    }

    @TestCase
    func aBrokenProjectFileIsToldAndTheManifestTaken() {
        // arrange
        let dir = tree(
            [
                (PROJECT_JSON, "{\"modules\": 1}"),
                ("cjpm.toml", "[package]\nname = \"m\"\n"),
                ("src/a.cj", "")
            ]
        )

        // act
        let load = findProject(dir, env: sdkEnv)
        removeTree(dir)

        // assert
        @Expect(load.model.modules.map {module => module.name}, ["m"])
        @Expect(load.problems.size, 1)
        @Expect(load.problems[0].contains(PROJECT_JSON))
    }

    @TestCase
    func looseFilesMakeAPackagePerPackageLineAndAModulePerRootPackage() {
        // arrange
        let dir = tree(
            [
                ("a.cj", "package app\n"),
                ("x/b.cj", "// b\npackage app.util"),
                ("x/c.cj", "package app.util\n"),
                ("y/d.cj", "main() {}"),
                ("z/e.cj", "macro package other.m")
            ]
        )

        // act
        let load = findProject(dir, env: noEnv)
        removeTree(dir)

        // assert
        @Expect(load.source.toString(), "loose files under ${dir}")
        @Expect(packagesOf(load.model, dir), [
            "app: app=a.cj", "app: app.util=x/b.cj,x/c.cj", "default: default=y/d.cj", "other: other.m=z/e.cj"
        ])
        @Expect(load.model.modules.iterator().all {module => module.root == dir})
        @Expect(load.problems.size, 1) // no CANGJIE_HOME
        // modules of one root are as many after a merge
        @Expect(packagesOf(ProjectModel.merge([load.model], LINUX), dir), packagesOf(load.model, dir))
    }

    @TestCase
    func looseFilesStopAtTheBudget() {
        // arrange
        let dir = tree(
            [
                ("a.cj", "package a"),
                ("b.cj", "package bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            ]
        )

        // act
        let load = looseProject(dir, env: sdkEnv, budget: 20)
        removeTree(dir)

        // assert
        @Expect(packagesOf(load.model, dir), ["a: a=a.cj"])
        @Expect(load.problems.size, 1)
        @Expect(load.partial)
    }

    @TestCase
    func theDirectoryOfAnOpenDocumentComesFirstAndTheDocumentWhateverTheBudget() {
        // arrange - the filler and the document are each past the budget, the helper within it
        let dir = tree(
            [
                ("x/filler.cj", "// ${"x" * 100}\n"),
                ("y/main.cj", "main() {\n    helper()\n}\n"),
                ("y/util.cj", "func helper() {}"),
                ("z/other.cj", "func other() {}")
            ]
        )
        let elsewhere = VfsPath.file(getTempDirectory().join("elsewhere.cj"))

        // act
        let alone = findProject(dir, env: noEnv, budget: 20)
        let opened = findProject(
            dir,
            env: noEnv,
            budget: 20,
            open: [dir.join("y/main.cj"), elsewhere]
        )
        removeTree(dir)

        // assert
        @Expect(alone.partial)
        @Expect(!packagesOf(alone.model, dir).iterator().any {pkg => pkg.contains("y/main.cj")})
        @Expect(packagesOf(opened.model, dir), ["default: default=y/main.cj,y/util.cj"])
        @Expect(opened.partial)
    }

    @TestCase
    func looseFilesWithinTheBudgetAreWholeWithOrWithoutDocumentsOpen() {
        // arrange
        let dir = tree([("a.cj", "package a"), ("b/b.cj", "package a.b")])

        // act
        let alone = findProject(dir, env: noEnv)
        let opened = findProject(dir, env: noEnv, open: [dir.join("b/b.cj")])
        removeTree(dir)

        // assert
        @Expect(!alone.partial)
        @Expect(!opened.partial)
        @Expect(packagesOf(opened.model, dir), ["a: a=a.cj", "a: a.b=b/b.cj"])
    }

    @TestCase
    func looseFilesWithAMainEachAreAProgramEachWithTheFilesWithoutMainOfTheirDirectory() {
        // arrange
        let dir = tree(
            [
                ("a.cj", "let my_const = 1\nmain() {}\n"),
                ("b.cj", "let my_const = 2\nmain() {}\n"),
                ("util.cj", "func helper() {}\n"),
                ("sub/c.cj", "main() {}\n"),
                ("lib/d.cj", "func d() {}\n"),
                ("e.cj", "package app\nmain() {}\n")
            ]
        )

        // act
        let load = findProject(dir, env: noEnv)
        removeTree(dir)

        // assert
        @Expect(packagesOf(load.model, dir), [
            "app: app=e.cj", "default: default=lib/d.cj", "default: default=a.cj,util.cj",
            "default: default=b.cj,util.cj", "default: default=sub/c.cj"
        ])
        @Expect(load.model.modules.map {module => relative(module.root, dir)}, [".", ".", "a.cj", "b.cj", "sub/c.cj"])
        // the files of the project are read once
        @Expect(load.model.files().size, 6)
    }

    @TestCase
    func looseFilesWithOneMainAmongThemAreOneProgram() {
        // arrange
        let dir = tree(
            [
                ("a.cj", "main() {\n    helper()\n}\n"),
                ("b.cj", "func helper() {}\n"),
                ("x/c.cj", "let c = \"main()\"\n")
            ]
        )

        // act
        let load = findProject(dir, env: noEnv)
        removeTree(dir)

        // assert
        @Expect(packagesOf(load.model, dir), ["default: default=a.cj,b.cj,x/c.cj"])
        @Expect(load.model.modules.iterator().all {module => module.root == dir})
    }

    @TestCase
    func aMainPastTheHeaderMakesAProgram() {
        // arrange
        let comment = "// ${"x" * HEADER_BYTES}\n"
        let dir = tree([("a.cj", "${comment}main() {}\n"), ("b.cj", "main() {}\n")])

        // act
        let load = findProject(dir, env: noEnv)
        removeTree(dir)

        // assert
        @Expect(packagesOf(load.model, dir), ["default: default=a.cj", "default: default=b.cj"])
    }

    @TestCase
    func programsOfOneDirectoryRedefineNothingOfEachOther() {
        // arrange
        let dir = tree(
            [
                ("a.cj", "let my_const = 1\nmain() {}\n"),
                ("b.cj", "let my_const = 2\nmain() {}\n"),
                ("util.cj", "func helper() {}\n")
            ]
        )
        let load = findProject(dir, env: noEnv)
        let db = AnalysisDatabase()
        let vfs = Vfs()
        db.setProject(load.model, vfs.paths)
        for ((path, text) in readFiles(load.model.files()).files) {
            vfs.setFileContents(path, text)
        }
        db.applyChanges(vfs, vfs.takeChanges())
        removeTree(dir)

        // act
        let packages =
            db.project().getOrThrow().modules(db).map { module => module.packages(db)[0] }
        let maps = packages.map { pkg => defMap(db, PackageRef.Source(pkg)) }

        // assert
        @Expect(maps.size, 2)
        @Expect(maps.map {map => map.errors.size}, [0, 0])
        @Expect(maps.map {map => map.names.contains("helper")}, [true, true])
    }

    @TestCase
    func aBuildScriptIsAModuleOfItsOwnWithItsScriptDependencies() {
        // arrange
        let dir = tree(
            [
                (
                    "cjpm.toml",
                    "[package]\nname = \"app\"\n[script-dependencies]\ntool = { path = \"tool\" }\n" +
                        "remote = \"1.0.0\"\n"
                ),
                ("build.cj", "main(): Int64 { 0 }"),
                ("src/main.cj", ""),
                ("tool/cjpm.toml", "[package]\nname = \"tool\"\n"),
                ("tool/src/t.cj", "")
            ]
        )

        // act
        let load = loadCjpmProject(dir.join("cjpm.toml"), env: sdkEnv, cfg: LINUX).getOrThrow()
        removeTree(dir)

        // assert - the script sees `tool`, the module it builds does not
        let model = load.model
        @Expect(packagesOf(model, dir), ["app: app=src/main.cj", "tool: tool=tool/src/t.cj", "default: default=build.cj"])
        @Expect(model.modules[0].deps, Array<String>())
        @Expect(model.modules[2].deps, ["tool"])
        @Expect(model.modules[2].root, dir)
        @Expect(!model.modules[1].member)
        @Expect(load.problems.size, 1)
        @Expect(load.problems[0].contains("`remote`"))
    }

    @TestCase
    func aBuildScriptAmongTheSourcesIsNoneOfThem() {
        // arrange
        let dir = tree(
            [
                ("cjpm.toml", "[package]\nname = \"app\"\nsrc-dir = \".\"\n"),
                ("build.cj", "main(): Int64 { 0 }"),
                ("main.cj", "package app"),
                ("util/build.cj", "package app.util")
            ]
        )

        // act
        let load = loadCjpmProject(dir.join("cjpm.toml"), env: sdkEnv, cfg: LINUX).getOrThrow()
        removeTree(dir)

        // assert - only the script beside the manifest is left out, into a module of its own
        @Expect(packagesOf(load.model, dir), ["app: app=main.cj", "app: app.util=util/build.cj", "default: default=build.cj"])
        @Expect(load.model.modules.map {module => module.root}, [dir, dir])
    }
}

@Test
class ProjectDirOfTest {
    @TestCase
    func aFileIsOfTheNearestManifestAboveIt() {
        // arrange - the root lists neither; a checkout of its own in a hidden directory
        let dir = tree(
            [
                ("cjpm.toml", "[package]\nname = \"root\"\n"),
                ("tools/demo/cjpm.toml", "[package]\nname = \"demo\"\n"),
                ("tools/demo/src/a/b.cj", ""),
                (".claude/w/${PROJECT_JSON}", "{}"),
                (".claude/w/src/c.cj", ""),
                ("src/d.cj", "")
            ]
        )

        // act
        let demo = projectDirOf(dir.join("tools/demo/src/a/b.cj"), dir, env: noEnv)
        let hidden = projectDirOf(dir.join(".claude/w/src/c.cj"), dir, env: noEnv)
        let own = projectDirOf(dir.join("src/d.cj"), dir, env: noEnv)
        removeTree(dir)

        // assert
        @Expect(demo, Some(dir.join("tools/demo")))
        @Expect(hidden, Some(dir.join(".claude/w")))
        @Expect(own, Some(dir))
    }

    @TestCase
    func aMemberIsOfTheWorkspaceListingIt() {
        // arrange - the workspace below the root, which lists neither it nor its member
        let dir = tree(
            [
                ("cjpm.toml", "[package]\nname = \"root\"\n"),
                ("sub/cjpm.toml", "[workspace]\nmembers = [\"./m\"]\n"),
                ("sub/m/cjpm.toml", "[package]\nname = \"m\"\n"),
                ("sub/m/src/a.cj", ""),
                ("sub/other/cjpm.toml", "[package]\nname = \"o\"\n"),
                ("sub/other/src/b.cj", "")
            ]
        )

        // act
        let member = projectDirOf(dir.join("sub/m/src/a.cj"), dir, env: noEnv)
        let notListed = projectDirOf(dir.join("sub/other/src/b.cj"), dir, env: noEnv)
        removeTree(dir)

        // assert
        @Expect(member, Some(dir.join("sub")))
        @Expect(notListed, Some(dir.join("sub/other")))
    }

    @TestCase
    func aFileWithNoManifestUpToTheRootOrOutsideItIsOfNone() {
        // arrange - a manifest above the root is not looked at
        let dir = tree([("a/b.cj", ""), ("cjpm.toml", "[package]\nname = \"above\"\n")])
        let root = dir.join("a")

        // act
        let loose = projectDirOf(root.join("b.cj"), root, env: noEnv)
        let outside = projectDirOf(dir.join("c.cj"), root, env: noEnv)
        removeTree(dir)

        // assert
        @Expect(loose, None<VfsPath>)
        @Expect(outside, None<VfsPath>)
    }
}

@Test
class FoundProjectsTest {
    @TestCase
    func aDirectoryFoundIsTheProjectOfItsManifestAndOneWithoutNone() {
        // arrange
        let dir = tree(
            [
                ("demo/cjpm.toml", "[package]\nname = \"demo\"\n"),
                ("demo/src/a.cj", ""),
                ("gone/src/b.cj", "")
            ]
        )

        // act
        let loads = findProjects(
            [],
            [],
            env: noEnv,
            cfg: LINUX,
            found: [dir.join("demo"), dir.join("gone")]
        )
        removeTree(dir)

        // assert
        @Expect(loads.map {load => load.source.toString()}, ["cjpm.toml at ${dir.join("demo/cjpm.toml")}"])
        @Expect(packagesOf(loads[0].model, dir), ["demo: demo=demo/src/a.cj"])
    }
}

@When[os != "Windows"]
@Test
class ProjectLinksOnPosixTest {
    @TestCase
    func linkedManifestsAndPackageConfigurationAreLoaded() {
        // arrange
        let dir = tree(
            [
                ("store/manifest", "[package]\nname = \"app\"\n"),
                ("store/config", "feature = \"fast\"\n"),
                ("store/sources/a.cj", "package app\n")
            ]
        )
        SymbolicLink.create(
            dir.join("cjpm.toml").filePath.getOrThrow(),
            to: dir.join("store/manifest").filePath.getOrThrow()
        )
        SymbolicLink.create(
            dir.join("src").filePath.getOrThrow(),
            to: dir.join("store/sources").filePath.getOrThrow()
        )
        SymbolicLink.create(
            dir.join("src/cfg.toml").filePath.getOrThrow(),
            to: dir.join("store/config").filePath.getOrThrow()
        )
        let link = dir.join("linked")
        SymbolicLink.create(link.filePath.getOrThrow(), to: dir.filePath.getOrThrow())
        let problems = ArrayList<String>()

        // act
        let load = findProject(link, env: sdkEnv)
        let model = withPackageCfgs(load.model, problems)
        let found = projectDirOf(link.join("src/a.cj"), link, env: sdkEnv)
        removeTree(dir)

        // assert
        @Expect(load.source.toString(), "cjpm.toml at ${link.join("cjpm.toml")}")
        @Expect(model.modules.map { module => module.name }, ["app"])
        @Expect(model.modules[0].packages[0].cfg, Some(Cfg([("feature", "fast")])))
        @Expect(found, Some(link))
        @Expect(model.modules[0].packages[0].files, [link.join("src/a.cj")])
        @Expect(problems.isEmpty())
    }

    @TestCase
    func brokenLinksAndLinksToDirectoriesAreNotFiles() {
        // arrange
        let dir = tree([])
        SymbolicLink.create(
            dir.join("broken").filePath.getOrThrow(),
            to: dir.join("missing").filePath.getOrThrow()
        )
        SymbolicLink.create(
            dir.join("directory").filePath.getOrThrow(),
            to: dir.filePath.getOrThrow()
        )

        // act
        let broken = isFile(dir.join("broken").filePath.getOrThrow())
        let directory = isFile(dir.join("directory").filePath.getOrThrow())
        removeTree(dir)

        // assert
        @Expect(!broken)
        @Expect(!directory)
    }
}
