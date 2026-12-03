package cjls

import std.fs.{Directory, FSException, File, FileInfo, Path, exists, removeIfExists, rename}
import std.io.OutputStream
import std.process.{ProcessException, executeWithOutput}
import fjson.{FjException, JsonValue, fromJsonBytes}
import platform.executableFile
import project_model.compilerVersionOf

/**
 * Where a nightly's release notes are read, by its tag (the version `cjc --version` prints): the
 * GitHub mirror's API first, then gitcode's, the origin (D62).
 */
let RELEASE_NOTES =
    [
        "https://api.github.com/repos/cangjie-bot/nightly_build/releases/tags/",
        "https://api.gitcode.com/api/v5/repos/Cangjie/nightly_build/releases/tags/"
    ]

const SRC_STAMP = "cangjie_runtime.commit"
const STDX_STAMP = "cangjie_stdx.commit"

/**
 * What fetching the sources takes from outside the process: the network, `tar`, the SDK's `cjc`.
 * A test's is a fake.
 */
interface SrcHost {
    /**
     * What `cjc --version` prints, `None` if it does not run.
     */
    func compilerVersion(cjc: Path): ?String

    /**
     * The body `url` answers, `None` on a failure.
     */
    func get(url: String): ?String

    /**
     * Fetches the repository at the given revision into an empty staging directory.
     */
    func checkout(repo: String, revision: String, into: Path): Bool
}

/**
 * The host's own `curl` and `tar`, which Windows 10, macOS and Linux all ship.
 */
class SystemSrcHost <: SrcHost {
    public func compilerVersion(cjc: Path): ?String {
        run(cjc.toString(), ["--version"], None)
    }

    public func get(url: String): ?String {
        run("curl", ["-fsSL", "--retry", "2", url], None)
    }

    public func checkout(repo: String, revision: String, into: Path): Bool {
        const ARCHIVE = "sources.tar.gz"
        let url = "https://github.com/cangjie-bot/${repo}/archive/${revision}.tar.gz"
        if (run("curl", ["-fsSL", "--retry", "2", "-o", ARCHIVE, url], into).isSome()) {
            // GNU tar treats a Windows drive letter in an absolute archive path as a host.
            if (run("tar", ["-xzf", ARCHIVE], into).isSome()) {
                return true
            }
            // A partial extraction cannot share the layout used by the fallback checkout.
            removeIfExists(into, recursive: true)
            Directory.create(into)
        }
        // GitCode's archives require login. Its git endpoint accepts a tag or a full commit.
        let ref =
            if (revision.startsWith("v")) {
                revision
            } else {
                fullCommit(repo, revision) ?? return false
            }
        let clone = into.join("origin")
        Directory.create(clone)
        let origin = "https://gitcode.com/Cangjie/${repo}.git"
        let trees =
            if (repo == "cangjie_runtime") {
                ["stdlib/libs/std", "std/libs/std"]
            } else {
                ["src/stdx"]
            }
        run("git", ["init", "-q"], clone).isSome() &&
            run("git", ["remote", "add", "origin", origin], clone).isSome() &&
            run("git", ["sparse-checkout", "set", "--cone"].concat(trees), clone).isSome() &&
            run("git", ["fetch", "--depth=1", "--filter=blob:none", "origin", ref], clone)
                .isSome() &&
            run("git", ["checkout", "-q", "--detach", "FETCH_HEAD"], clone).isSome()
    }

    private func fullCommit(repo: String, prefix: String): ?String {
        let endpoint = "https://api.gitcode.com/api/v5/repos/Cangjie/${repo}/commits/${prefix}"
        let response = get(endpoint) ?? return None
        try {
            let value = fromJsonBytes<JsonValue>(response.toArray()).get("sha") ?? return None
            let sha =
                match (value) {
                    case JsonValue.JsonString(sha) => sha
                    case _ => return None
                }
            if (sha.size == 40 && sha.startsWith(prefix) && sha.toArray().all { b => isHex(b) }) {
                return sha
            }
        } catch (_: FjException) {}
        None
    }

    /**
     * What `command` prints, `None` if it does not run or fails; what it says on stderr goes to ours.
     */
    private func run(command: String, arguments: Array<String>, dir: ?Path): ?String {
        try {
            let (exitCode, out, _) = executeWithOutput(command, arguments, workingDirectory: dir)
            if (exitCode == 0) { String.fromUtf8(out) } else { None }
        } catch (_: ProcessException) {
            None
        }
    }
}

/**
 * Installs std and stdx sources for the selected SDK. Writes the destination on success.
 */
func fetchSrc(
    home: Path,
    dir: Path,
    host: SrcHost,
    out: OutputStream,
    err: OutputStream,
    version!: ?String = None
): Int64 {
    let code = fetchSrcTo(home, dir, host, err, knownVersion: version)
    if (code == 0) {
        out.write("${dir}\n".toArray())
    }
    out.flush()
    err.flush()
    code
}

/**
 * Fetches the selected SDK's sources, reusing a known version before invoking its compiler.
 */
func fetchSrcTo(
    home: Path,
    dir: Path,
    host: SrcHost,
    err: OutputStream,
    knownVersion!: ?String = None
): Int64 {
    let say = { line: String => err.write("${line}\n".toArray()) }
    let cjc = home.join("bin").join(executableFile("cjc"))
    let version =
        match (
            if (knownVersion.isSome()) {
                knownVersion
            } else {
                host.compilerVersion(cjc).flatMap { it => compilerVersionOf(it) }
            }
        ) {
            case Some(version) => version
            case None =>
                say("${cjc}: no version: is ${home} an SDK?")
                return 1
        }
    let (runtime, stdx) =
        match (sourceRevisions(version, host)) {
            case Some(revisions) => revisions
            case None =>
                say("no release notes of ${version} name both cangjie_runtime and cangjie_stdx")
                return 1
        }
    if (
        stampOf(dir) == Some(runtime) && stampOf(dir, name: STDX_STAMP) == Some(stdx) &&
            exists(dir.join("std")) &&
            exists(dir.join("stdx")) &&
            hasLicense(dir.join("LICENSE")) &&
            hasLicense(dir.join("LICENSE.stdx"))
    ) {
        say("${dir}: std and stdx sources of ${version} already installed")
        return 0
    }
    installSources(dir, version, runtime, stdx, host, say)
}

/**
 * Owns the staging directory until installation completes or a failed rollback needs its backup.
 */
private func installSources(
    dir: Path,
    version: String,
    runtime: String,
    stdx: String,
    host: SrcHost,
    say: (String) -> Unit
): Int64 {
    let part = Path("${dir}.part")
    try {
        if (!exists(part.parent)) {
            Directory.create(part.parent, recursive: true)
        }
        Directory.create(part)
    } catch (e: FSException) {
        say("${part}: cannot stage sources: ${e.message}")
        return 1
    }
    let previous = part.join("previous")
    try {
        if (holdsOther(dir)) {
            say("${dir}: not replaced: it holds no sources fetched by cjls (no ${SRC_STAMP})")
            return 1
        }
        let src = part.join("src")
        Directory.create(src)
        if (!stageSources(part, src, runtime, stdx, host, say)) {
            return 1
        }
        replaceSources(src, dir, previous)
        say("${dir}: std and stdx sources of ${version} installed")
        0
    } catch (e: FSException) {
        say("${dir}: not written: ${e.message}")
        1
    } finally {
        // Preserve the backup if a filesystem error also prevented rollback.
        if (!exists(previous)) {
            try {
                removeIfExists(part, recursive: true)
            } catch (_: FSException) {}
        }
    }
}

/**
 * Stages both package trees and their licenses before the installed sources can be displaced.
 */
private func stageSources(
    part: Path,
    src: Path,
    runtime: String,
    stdx: String,
    host: SrcHost,
    say: (String) -> Unit
): Bool {
    for (
        (repo, revision, name) in [
            ("cangjie_runtime", runtime, "std"),
            ("cangjie_stdx", stdx, "stdx")
        ]
    ) {
        let checkout = part.join(repo)
        Directory.create(checkout)
        say("fetching ${repo} at ${revision}")
        if (!host.checkout(repo, revision, checkout)) {
            say("${repo} at ${revision}: download failed; the GitCode fallback requires git")
            return false
        }
        if (!layOut(checkout, src, name)) {
            say("${repo} at ${revision}: no source directory for ${name}")
            return false
        }
        File.writeTo(src.join("${repo}.commit"), "${revision}\n".toArray())
    }
    true
}

/**
 * Restores the previous installation if moving the staged sources into place fails.
 */
private func replaceSources(src: Path, dir: Path, previous: Path): Unit {
    if (exists(dir)) {
        rename(dir, to: previous)
    }
    try {
        rename(src, to: dir)
    } catch (e: FSException) {
        if (exists(previous)) {
            rename(previous, to: dir)
        }
        throw e
    }
    removeIfExists(previous, recursive: true)
}

/**
 * Both staged and cached source trees need a regular license file.
 */
private func hasLicense(path: Path): Bool {
    exists(path) && FileInfo(path).isRegular()
}

/**
 * Release archives follow the SDK and stdx distribution tags (D94); a nightly pins both commits.
 */
func sourceRevisions(version: String, host: SrcHost): ?(String, String) {
    if (!version.contains("-")) {
        return ("v${version}", "v${version}.1")
    }
    for (base in RELEASE_NOTES) {
        let notes = host.get("${base}${version}") ?? continue
        let runtime = sourceCommitOf(notes, "cangjie_runtime") ?? continue
        let stdx = sourceCommitOf(notes, "cangjie_stdx") ?? continue
        return (runtime, stdx)
    }
    None
}

/**
 * Reads the hexadecimal commit listed for the repository in a nightly's release notes.
 */
func sourceCommitOf(notes: String, repo: String): ?String {
    let key = "**${repo}**:"
    let at = notes.indexOf(key) ?? return None
    let rest = notes[at + key.size..].trimAsciiStart()
    if (!rest.startsWith("`")) {
        return None
    }
    let end = rest[1..].indexOf("`") ?? return None
    let commit = rest[1..1 + end]
    if (commit.size >= 7 && commit.size <= 40 && commit.toArray().all { b => isHex(b) }) {
        commit
    } else {
        None
    }
}

func isHex(b: Byte): Bool {
    (b >= b'0' && b <= b'9') || (b >= b'a' && b <= b'f')
}

/**
 * The commit `dir`'s stamp names, `None` without one.
 */
func stampOf(dir: Path, name!: String = SRC_STAMP): ?String {
    let stamp = dir.join(name)
    try {
        if (exists(stamp)) { String.fromUtf8(File.readFrom(stamp)).trimAscii() } else { None }
    } catch (_: FSException) {
        None
    }
}

/**
 * Whether `dir` is there, not empty and not stamped: the user's, not to be replaced.
 */
func holdsOther(dir: Path): Bool {
    exists(dir) && stampOf(dir).isNone() && !(FileInfo(dir).isDirectory() && Directory.isEmpty(dir))
}

/**
 * Keeps the package tree and its license, including the layout used before SDK 1.2.
 * @throws FSException - if the license is missing or the files cannot be moved.
 */
func layOut(unpacked: Path, src: Path, name: String): Bool {
    let tops = Directory.readFrom(unpacked).filter { info => info.isDirectory() }
    if (tops.size != 1) {
        return false
    }
    let top = tops[0].path
    let locations =
        if (name == "stdx") { ["src/stdx"] } else { ["stdlib/libs/std", "std/libs/std"] }
    for (location in locations) {
        let pkg = top.join(location)
        if (exists(pkg) && FileInfo(pkg).isDirectory()) {
            let license = top.join("LICENSE")
            if (!hasLicense(license)) {
                throw FSException("missing LICENSE file for ${name} in ${top}")
            }
            rename(pkg, to: src.join(name))
            rename(license, to: src.join(if (name == "std") { "LICENSE" } else { "LICENSE.stdx" }))
            return true
        }
    }
    false
}
