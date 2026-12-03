package project_model

import std.collection.*
import std.fs.*
import std.sort.*
import fjson.*
import loupe.db.*
import loupe.vfs.{VfsPath, isCangjieFile, isScanned}

/**
 * Where a project was found.
 */
public enum ProjectSource <: ToString {
    /**
     * A `cj-project.json`, at this path.
     */
    | ProjectFile(VfsPath)
    /**
     * A `cjpm.toml`, at this path.
     */
    | CjpmManifest(VfsPath)
    /**
     * Neither: the `*.cj` under this directory, a package per `package` line.
     */
    | LooseFiles(VfsPath)
    /**
     * None: the file at this path, of no package of the projects found, compiled alone (#293).
     */
    | LoneFile(VfsPath)

    public func toString(): String {
        match (this) {
            case ProjectFile(path) => "${PROJECT_JSON} at ${path}"
            case CjpmManifest(path) => "cjpm.toml at ${path}"
            case LooseFiles(path) => "loose files under ${path}"
            case LoneFile(path) => "a file alone at ${path}"
        }
    }
}

/**
 * A project found, where, and what was wrong on the way: a key that names nothing, a dependency
 * not there. None of it stops the load: what is missing is left out.
 */
public struct ProjectLoad {
    public ProjectLoad(
        public let model: ProjectModel,
        public let source: ProjectSource,
        public let problems: Array<String>,
        /**
         * Whether files of the source were left out of the model, past the budget: a document
         * opened among them is not in it (D80).
         */
        public let partial!: Bool = false
    ) {}
}

/**
 * Thrown for a manifest that cannot be read: not there, not JSON or TOML, or not of the shape.
 */
public class ProjectException <: Exception {
    public ProjectException(message: String) {
        super(message)
    }

    protected override func getClassName(): String {
        "ProjectException"
    }
}

/**
 * What a load reads its paths and defaults against, and what it found wrong.
 */
class Loading {
    let problems = ArrayList<String>()

    Loading(let env: (String) -> ?String, let cfg: Cfg) {}

    /**
     * The path `text` names, home and environment expanded, relative to `base` unless absolute.
     */
    func resolve(base: VfsPath, text: String): VfsPath {
        let expanded = expandPath(text, env, problems)
        if (Path(expanded).isAbsolute()) { VfsPath.file(expanded) } else { base.join(expanded) }
    }

    /**
     * `std` from the SDK, as cjc finds it: `$CANGJIE_HOME/modules/<target>/std`; with its sources,
     * `$CANGJIE_SRC/std`, if they are there.
     */
    func stdBinary(): ?BinaryModel {
        let home =
            match (env("CANGJIE_HOME")) {
                case Some(home) where Path(home).isAbsolute() => home
                case _ =>
                    problems.add("no Cangjie SDK is found: `std` is not")
                    return None
            }
        let target = sdkTarget(cfg) ?? return None
        let sources =
            match (env("CANGJIE_SRC")) {
                case Some(src) where isDirectory(Path(src).join("std").toString()) =>
                    sourcesOf("std", VfsPath.file(src).join("std"))
                case _ => Option<BinarySources>.None
            }
        BinaryModel("std", [VfsPath.file(home).join("modules/${target}/std")], sources: sources)
    }

    /**
     * Only the selected stdx distribution can use the fetched SDK source positions.
     */
    func stdxSources(
        name: String,
        paths: Array<VfsPath>,
        packages: Array<BinaryPackage>,
        discover!: Bool
    ): ?BinarySources {
        if (name != "stdx") {
            return None
        }
        let path = env("CANGJIE_STDX_PATH") ?? return None
        if (!Path(path).isAbsolute()) {
            return None
        }
        let root = VfsPath.file(path)
        // Mode-specific models also watch other modules' roots. Only selected artifacts supply packages there.
        let scanned: Array<VfsPath> = if (discover) { paths } else { [] }
        if (scanned.isEmpty() && packages.isEmpty()) {
            return None
        }
        if (
            !scanned.all { dir => dir == root } ||
                !packages.all { pkg => pkg.path.parent == Some(root) }
        ) {
            return None
        }
        let src = env("CANGJIE_SRC") ?? return None
        if (!Path(src).isAbsolute()) {
            return None
        }
        let dir = VfsPath.file(src).join("stdx")
        if (isDirectory(dir.toString())) { sourcesOf("stdx", dir) } else { None }
    }
}

/**
 * The project of the directory `root`, the first that is there: its `cj-project.json`, its
 * `cjpm.toml`, or its loose files, of which at most `budget` bytes, the documents `open` among
 * them in any case. A manifest that cannot be read is told in the problems, and the next way is
 * taken.
 *
 * `env` gives the value of an environment variable, for `${VAR}` and `CANGJIE_HOME`.
 * CJMP feature inputs follow `loadCjpmProject`, including the selected build/test feature graph.
 */
public func findProject(
    root: VfsPath,
    env!: (String) -> ?String,
    cfg!: Cfg = hostCfg(),
    buildMode!: BuildMode = Release,
    enabledFeatures!: Array<String> = [],
    deduceFeatures!: Bool = true,
    includeTestFeatures!: Bool = false,
    budget!: Int64 = Int64.Max,
    open!: Array<VfsPath> = []
): ProjectLoad {
    let problems = ArrayList<String>()
    if (
        let Some(found) <- manifestProject(
            root,
            env,
            cfg,
            buildMode,
            enabledFeatures,
            deduceFeatures,
            includeTestFeatures,
            problems
        )
    ) {
        return found
    }
    let loose = looseProject(root, env: env, cfg: cfg, budget: budget, open: open)
    problems.add(all: loose.problems)
    ProjectLoad(loose.model, loose.source, problems.toArray(), partial: loose.partial)
}

/**
 * The project of the manifest in `dir`, its `cj-project.json` or else its `cjpm.toml`, the
 * problems of those that cannot be read added to `problems`; `None` if neither is there or can be
 * read.
 */
func manifestProject(
    dir: VfsPath,
    env: (String) -> ?String,
    cfg: Cfg,
    buildMode: BuildMode,
    enabledFeatures: Array<String>,
    deduceFeatures: Bool,
    includeTestFeatures: Bool,
    problems: ArrayList<String>
): ?ProjectLoad {
    for (
        load in [
            { => loadProjectJson(dir.join(PROJECT_JSON), env: env, cfg: cfg) },
            {
                =>
                loadCjpmProject(
                    dir.join("cjpm.toml"),
                    env: env,
                    cfg: cfg,
                    buildMode: buildMode,
                    enabledFeatures: enabledFeatures,
                    deduceFeatures: deduceFeatures,
                    includeTestFeatures: includeTestFeatures
                )
            }
        ]
    ) {
        try {
            if (let Some(found) <- load()) {
                problems.add(all: found.problems)
                return ProjectLoad(found.model, found.source, problems.toArray())
            }
        } catch (e: ProjectException) {
            problems.add(e.message)
        }
    }
    None
}

/**
 * The directory of the project the file at `path` is of, as found from the file itself (#265):
 * the nearest above it, up to `root`, holding a `cj-project.json` or a `cjpm.toml`; for a
 * `cjpm.toml` that a `cjpm.toml` above it, up to `root`, lists among its workspace's `members`,
 * that workspace's. `None` if `path` is not under `root`, or there is no manifest up to it.
 *
 * Hidden directories and `target` are gone through: a checkout of its own may be in one.
 */
public func projectDirOf(path: VfsPath, root: VfsPath, env!: (String) -> ?String): ?VfsPath {
    if (!path.isUnder(root)) {
        return None
    }
    var dir = path.parent
    while (let Some(at) <- dir) {
        if (hasManifest(at)) {
            return workspaceOf(at, root, env)
        }
        if (at == root) {
            return None
        }
        dir = at.parent
    }
    None
}

private func hasManifest(dir: VfsPath): Bool {
    [PROJECT_JSON, "cjpm.toml"]
        .iterator()
        .any { name => dir.join(name).filePath.map { file => isFile(file) } ?? false }
}

/**
 * The directory of the workspace whose `members` list `dir`, the nearest up to `root`; `dir`
 * itself if none does.
 */
private func workspaceOf(dir: VfsPath, root: VfsPath, env: (String) -> ?String): VfsPath {
    if (dir == root) {
        return dir
    }
    var above = dir.parent
    while (let Some(at) <- above) {
        let manifest = at.join("cjpm.toml")
        if (manifest.filePath.map { file => isFile(file) } ?? false) {
            let members =
                try {
                    readManifest(manifest).workspace.flatMap { workspace => workspace.members } ??
                        []
                } catch (_: ProjectException) {
                    Array<String>()
                }
            let loading = Loading(env, hostCfg())
            if (members.iterator().any { member => loading.resolve(at, member) == dir }) {
                return at
            }
        }
        if (at == root) {
            break
        }
        above = at.parent
    }
    dir
}

/**
 * The project the `cj-project.json` at `file` describes, `None` if there is no such file.
 *
 * @throws ProjectException - if it cannot be read
 */
public func loadProjectJson(
    file: VfsPath,
    env!: (String) -> ?String,
    cfg!: Cfg = hostCfg()
): ?ProjectLoad {
    let path = file.filePath ?? return None
    if (!isFile(path)) {
        return None
    }
    let json =
        try {
            fromJsonBytes<ProjectJson>(File.readFrom(path))
        } catch (e: FSException) {
            throw ProjectException("${file}: ${e.message}")
        } catch (e: Exception) {
            throw ProjectException("${file}: not a project: ${e.message}")
        }
    let base = file.parent.getOrThrow()
    let loading = Loading(env, cfg)
    let model = lowerProjectJson(json, base, loading)
    ProjectLoad(model, ProjectFile(file), loading.problems.toArray())
}

/**
 * The project `json` describes, its paths relative to `base`.
 */
public func lowerProjectJson(
    json: ProjectJson,
    base: VfsPath,
    env!: (String) -> ?String,
    cfg!: Cfg = hostCfg()
): ProjectModel {
    lowerProjectJson(json, base, Loading(env, cfg))
}

func lowerProjectJson(json: ProjectJson, base: VfsPath, loading: Loading): ProjectModel {
    let cfg = loading.cfg.overriddenBy(cfgOf(json.cfg))
    let modules =
        (json.modules ?? [])
            .map {
                module =>
                let root = loading.resolve(base, module.root)
                let packages =
                    match (module.packages) {
                        case Some(packages) =>
                            packages
                                .map {
                                    pkg =>
                                    let dir =
                                        match (pkg.dir) {
                                            case Some(dir) => loading.resolve(base, dir)
                                            case None =>
                                                packageDir(module.name, root, pkg.name, loading)
                                        }
                                    let files =
                                        match (pkg.files) {
                                            case Some(files) =>
                                                files.map { file => loading.resolve(dir, file) }
                                            case None => cangjieFilesIn(dir)
                                        }
                                    PackageModel(
                                        pkg.name,
                                        dir,
                                        files,
                                        noPrelude: pkg.noPrelude ?? false,
                                        isMacro: pkg.`macro`
                                    )
                                }
                        case None => packagesUnder(module.name, root)
                    }
                ModuleModel(
                    module.name,
                    root,
                    packages,
                    deps: module.deps ?? [],
                    testDeps: module.testDeps ?? [],
                    member: module.member ?? true,
                    resolutionScope: module.resolutionScope ?? "",
                    nativeLibraries: nativeLibrariesOf(module, base, loading),
                    cfg: module.cfg.map { own => cfg.overriddenBy(cfgOf(own)) },
                    inactive: (module.inactive ?? [])
                        .map { file => InactiveFile(loading.resolve(base, file.file), file.reason) }
                )
            }
    let binaries = ArrayList<BinaryModel>()
    // `std` is a module of the project, or a binary it names, or else the SDK's
    let named = (json.binaries ?? []).iterator().any { binary => binary.name == "std" }
    if (!named && !modules.iterator().any { module => module.name == "std" }) {
        if (let Some(std) <- loading.stdBinary()) {
            binaries.add(std)
        }
    }
    for (binary in json.binaries ?? []) {
        let packages =
            (binary.packages ?? HashMap<String, String>())
                .toArray()
                .map { pkg => BinaryPackage(pkg[0], loading.resolve(base, pkg[1])) }
        sort(packages, by: { a, b => a.name.compare(b.name) })
        let paths = (binary.paths ?? []).map { path => loading.resolve(base, path) }
        let discover = binary.discoverPackages ?? true
        binaries.add(
            BinaryModel(
                binary.name,
                paths,
                packages: packages,
                discoverPackages: discover,
                sources: binary
                    .sources
                    .map { dir => sourcesOf(binary.name, loading.resolve(base, dir)) } ??
                    loading.stdxSources(binary.name, paths, packages, discover: discover)
            )
        )
    }
    ProjectModel(cfg, modules, binaries: binaries.toArray())
}

/**
 * `model` as `cj-project.json` writes it, with everything a default would give written out: paths
 * relative to `base` where they are under it, absolute elsewhere.
 */
public func toProjectJson(model: ProjectModel, base: VfsPath): ProjectJson {
    let modules =
        model
            .modules
            .map {
                module =>
                ModuleJson(
                    name: module.name,
                    root: relative(module.root, base),
                    packages: module
                        .packages
                        .map {
                            pkg =>
                            PackageJson(
                                name: pkg.name,
                                dir: relative(pkg.dir, base),
                                files: pkg.files.map { file => relativeUp(file, pkg.dir, base) },
                                noPrelude: pkg.noPrelude,
                                `macro`: pkg.isMacro
                            )
                        },
                    deps: module.deps,
                    testDeps: if (module.testDeps.isEmpty()) {
                        None
                    } else {
                        Some(module.testDeps)
                    },
                    member: module.member,
                    nativeLibraries: if (module.nativeLibraries.isEmpty()) {
                        None
                    } else {
                        Some(
                            HashMap<String, String>(
                                module
                                    .nativeLibraries
                                    .map { lib => (lib.name, relative(lib.dir, base)) }
                            )
                        )
                    },
                    resolutionScope: if (module.resolutionScope.isEmpty()) {
                        None
                    } else {
                        Some(module.resolutionScope)
                    },
                    cfg: module.cfg.map { cfg => jsonOf(cfg) },
                    inactive: if (module.inactive.isEmpty()) {
                        None
                    } else {
                        module
                            .inactive
                            .map {
                                file =>
                                InactiveFileJson(
                                    file: relative(file.path, base),
                                    reason: file.reason
                                )
                            }
                    }
                )
            }
    let binaries =
        model
            .binaries
            .map {
                binary =>
                let packages = HashMap<String, String>()
                for (pkg in binary.packages) {
                    packages.add(pkg.name, relative(pkg.path, base))
                }
                BinaryJson(
                    name: binary.name,
                    paths: binary.paths.map { path => relative(path, base) },
                    packages: packages,
                    discoverPackages: if (binary.discoverPackages) { None } else { Some(false) },
                    sources: binary.sources.map { sources => relative(sources.dir, base) }
                )
            }
    ProjectJson(cfg: jsonOf(model.cfg), modules: modules, binaries: binaries)
}

/**
 * `path` as a path relative to `base`, `/`-separated, if it is under it; as it is otherwise.
 */
func relative(path: VfsPath, base: VfsPath): String {
    match (path.segmentsUnder(base)) {
        case Some(segments) where segments.isEmpty() => "."
        case Some(segments) => String.join(segments, delimiter: "/")
        case None => path.toString()
    }
}

/**
 * `path` as a path relative to `dir`, `/`-separated, going up with `..` to a directory above both
 * that is `base` or under it (the files of a package of source sets, in the directories of several,
 * #318); as `relative` has it otherwise.
 */
func relativeUp(path: VfsPath, dir: VfsPath, base: VfsPath): String {
    var above = dir
    var ups = 0
    while (!path.isUnder(above) && above != base && above.isUnder(base)) {
        above = above.parent ?? break
        ups++
    }
    match (path.segmentsUnder(above)) {
        case Some(segments) where above.isUnder(base) || above == base =>
            String.join(Array(ups) { _ => ".." }.concat(segments), delimiter: "/")
        case _ => relative(path, dir)
    }
}

func cfgOf(json: ?HashMap<String, String>): Cfg {
    Cfg((json ?? HashMap<String, String>()).toArray())
}

func jsonOf(cfg: Cfg): HashMap<String, String> {
    let json = HashMap<String, String>()
    for (option in cfg.options) {
        json.add(option.key, option.value)
    }
    json
}

/**
 * The directory of the package `name` of the module `module`, as cjpm lays them out: the module's
 * root, and a directory down per segment after the module's name.
 */
func packageDir(module: String, root: VfsPath, name: String, loading: Loading): VfsPath {
    if (name == module) {
        return root
    }
    if (!name.startsWith(module + ".")) {
        loading
            .problems
            .add("package `${name}` is not of module `${module}`: it is taken to be in ${root}")
        return root
    }
    root.join(name[module.size + 1..].replace(".", "/"))
}

/**
 * The sources of the binary `name` in `dir`: a package per directory holding a `*.cj`, named as a
 * module's are.
 */
func sourcesOf(name: String, dir: VfsPath): BinarySources {
    BinarySources(dir, packagesUnder(name, dir))
}

/**
 * A package per directory under `root` holding a `*.cj`, `root` itself included, named as cjpm
 * names them: `<module>.<path>`. Directories are taken as `readRoots` takes them.
 */
public func packagesUnder(module: String, root: VfsPath): Array<PackageModel> {
    let packages = ArrayList<PackageModel>()
    collectPackages(module, root, packages)
    packages.toArray()
}

private func collectPackages(name: String, dir: VfsPath, packages: ArrayList<PackageModel>): Unit {
    let files = cangjieFilesIn(dir)
    if (!files.isEmpty()) {
        packages.add(PackageModel(name, dir, files))
    }
    for (sub in subdirectories(dir)) {
        collectPackages("${name}.${sub.name}", sub, packages)
    }
}

/**
 * The `*.cj` right in `dir`, in the order of their names; none if it cannot be listed.
 */
func cangjieFilesIn(dir: VfsPath): Array<VfsPath> {
    let files =
        entriesOf(dir)
            .filter { entry => entry.isRegular() && isCangjieFile(entry.name) }
            .map { entry => VfsPath.file(entry.path) }
    sort(files, by: { a, b => a.toString().compare(b.toString()) })
    files
}

/**
 * The directories right in `dir` a walk goes into, in the order of their names; links are not
 * followed.
 */
func subdirectories(dir: VfsPath): Array<VfsPath> {
    let dirs =
        entriesOf(dir)
            .filter {
                entry =>
                !entry.isSymbolicLink() && entry.isDirectory() && isScanned(entry.name)
            }
            .map { entry => VfsPath.file(entry.path) }
    sort(dirs, by: { a, b => a.toString().compare(b.toString()) })
    dirs
}

/**
 * Whether a regular file is at `path`, following links to manifests, scripts and configuration.
 */
func isFile(path: Path): Bool {
    try {
        exists(path) && FileInfo(canonicalize(path)).isRegular()
    } catch (_: FSException) {
        false
    }
}

func entriesOf(dir: VfsPath): Array<FileInfo> {
    let path = dir.filePath ?? return []
    try {
        Directory
            .readFrom(canonicalize(path))
            .filterMap {
                entry =>
                try {
                    Some(FileInfo(path.join(entry.name)))
                } catch (_: FSException) {
                    None
                }
            }
    } catch (_: FSException) {
        []
    }
}

/**
 * The projects of `roots`, each the first there is: the `cj-project.json` in it, the projects of
 * `linked` under it, its `cjpm.toml`, its loose files. A project of `linked` (a `cj-project.json`,
 * or a directory to find one in) under no root is there too. Loose files take the documents `open`
 * first, and those whatever the budget. Then the projects of the directories `found`, each the
 * manifest in it, found from a document opened (`projectDirOf`, #265); one whose manifest is gone
 * is no project.
 * All roots, linked directories and subsequently found projects use the supplied CJMP feature inputs.
 */
public func findProjects(
    roots: Array<VfsPath>,
    linked: Array<VfsPath>,
    env!: (String) -> ?String,
    cfg!: Cfg = hostCfg(),
    buildMode!: BuildMode = Release,
    enabledFeatures!: Array<String> = [],
    deduceFeatures!: Bool = true,
    includeTestFeatures!: Bool = false,
    budget!: Int64 = Int64.Max,
    open!: Array<VfsPath> = [],
    found!: Array<VfsPath> = []
): Array<ProjectLoad> {
    let loads = ArrayList<ProjectLoad>()
    for (root in roots) {
        let under = linked.filter { path => path.isUnder(root) }
        if (under.isEmpty() ||
            (root.join(PROJECT_JSON).filePath.map { path => isFile(path) } ?? false)) {
            loads.add(
                findProject(
                    root,
                    env: env,
                    cfg: cfg,
                    buildMode: buildMode,
                    enabledFeatures: enabledFeatures,
                    deduceFeatures: deduceFeatures,
                    includeTestFeatures: includeTestFeatures,
                    budget: budget,
                    open: open
                )
            )
        } else {
            loads.add(
                all: under
                    .map {
                        path =>
                        linkedProject(
                            path,
                            env,
                            cfg,
                            buildMode,
                            enabledFeatures,
                            deduceFeatures,
                            includeTestFeatures,
                            budget,
                            open
                        )
                    }
            )
        }
    }
    for (path in linked where !roots.iterator().any { root => path.isUnder(root) }) {
        loads.add(
            linkedProject(
                path,
                env,
                cfg,
                buildMode,
                enabledFeatures,
                deduceFeatures,
                includeTestFeatures,
                budget,
                open
            )
        )
    }
    for (dir in found) {
        let problems = ArrayList<String>()
        match (
            manifestProject(
                dir,
                env,
                cfg,
                buildMode,
                enabledFeatures,
                deduceFeatures,
                includeTestFeatures,
                problems
            )
        ) {
            case Some(load) => loads.add(load)
            case None where !problems.isEmpty() =>
                loads.add(
                    ProjectLoad(
                        ProjectModel(cfg, []),
                        CjpmManifest(dir.join("cjpm.toml")),
                        problems.toArray()
                    )
                )
            case None => ()
        }
    }
    loads.toArray()
}

/**
 * The project `path` names: a `cj-project.json`, or a directory to find one in. One that cannot be
 * read is no project, and says why.
 */
func linkedProject(
    path: VfsPath,
    env: (String) -> ?String,
    cfg: Cfg,
    buildMode: BuildMode,
    enabledFeatures: Array<String>,
    deduceFeatures: Bool,
    includeTestFeatures: Bool,
    budget: Int64,
    open: Array<VfsPath>
): ProjectLoad {
    let isProjectFile = path.filePath.map { file => isFile(file) } ?? false
    if (!isProjectFile) {
        return findProject(
            path,
            env: env,
            cfg: cfg,
            buildMode: buildMode,
            enabledFeatures: enabledFeatures,
            deduceFeatures: deduceFeatures,
            includeTestFeatures: includeTestFeatures,
            budget: budget,
            open: open
        )
    }
    try {
        if (let Some(load) <- loadProjectJson(path, env: env, cfg: cfg)) {
            return load
        }
    } catch (e: ProjectException) {
        return ProjectLoad(ProjectModel(cfg, []), ProjectFile(path), [e.message])
    }
    ProjectLoad(ProjectModel(cfg, []), ProjectFile(path), ["${path} is not there"])
}

/**
 * Resolves native linker directories relative to the project file, ordered by library name.
 */
private func nativeLibrariesOf(
    module: ModuleJson,
    base: VfsPath,
    loading: Loading
): Array<NativeLibrary> {
    let libraries =
        (module.nativeLibraries ?? HashMap<String, String>())
            .toArray()
            .map { lib => NativeLibrary(lib[0], loading.resolve(base, lib[1])) }
    sort(libraries, by: { a, b => a.name.compare(b.name) })
    libraries
}
