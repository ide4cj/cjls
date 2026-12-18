package loupe.hir

import std.collection.*
import std.deriving.*
import calca.*
import calca.macros.*
import cjo.{
    AccessLevel,
    AccessModifier,
    Attribute,
    Attributes,
    Decl as CjoDecl,
    DeclInfo,
    DeclKind,
    FbVector,
    FullId,
    LocalMode,
    Mode,
    Package as CjoPackage,
    PackageKind,
    Position,
    SemaTyInfo,
    TypeKind,
    openCjo
}
import loupe.db.{AnalysisDatabase, BinaryPackageFile, Package, SourceFile}

/**
 * Where an item is declared: a source file, a file of a package compiled already, by its index
 * among the package's files, or the expansion of a macro call on an item of a source file (#175).
 * CompilerBuiltIns supplies std.core's compiler-owned declarations without inventing source text.
 * Name resolution takes each alike.
 */
@Derive[Equatable, Hashable]
public enum ItemFile {
    | Source(SourceFile)
    | Binary(BinaryPackageFile, Int64)
    | Expansion(MacroCallId)
    | CompilerBuiltIns(Package)
}

/**
 * The item tree of `file`, what a false `@When` is on left out of a source file's (`activeItemTree`);
 * an empty one for a file a package compiled already does not have.
 */
public func itemTreeOf(db: AnalysisDatabase, file: ItemFile): ItemTree {
    match (file) {
        case Source(source) => activeItemTree(db, source)
        case CompilerBuiltIns(_) => compilerItems()
        case Expansion(call) => expansionItemTree(db, call)
        case Binary(pkg, index) =>
            let trees = binaryItemTrees(db, pkg)
            if (index >= 0 && index < trees.size) { trees[index] } else { ItemTree() }
    }
}

/**
 * The item trees of a package compiled already, one per file of its `.cjo` (`allFiles`), in their
 * order: each declaration in the file it began in, with ids made as a source file's are (D34). None
 * for a package that cannot be read: its names do not resolve, and nothing fails.
 */
@CalcaTracked
public func binaryItemTrees(db: AnalysisDatabase, pkg: BinaryPackageFile): Array<ItemTree> {
    binaryLowering(db, pkg).trees
}

/**
 * Where each item of a package compiled already is, and how to find it from another package.
 */
@CalcaTracked
public func binaryExports(db: AnalysisDatabase, pkg: BinaryPackageFile): BinaryExports {
    binaryLowering(db, pkg).exports
}

/**
 * The package `pkg` holds in the item model, lowered once for both halves: each is a query of its
 * own, so that what reads one is not run again when only the other changed. It holds what they
 * hold, nothing more.
 */
@CalcaTracked
func binaryLowering(db: AnalysisDatabase, pkg: BinaryPackageFile): BinaryLowering {
    lowerBinary(pkg.bytes(db))
}

/**
 * The declaration of `item` in the `.cjo` of `pkg`, read when it is asked for; `None` if the package
 * has no such item, or cannot be read.
 */
public func binaryDecl(db: AnalysisDatabase, pkg: BinaryPackageFile, item: BinaryItem): ?CjoDecl {
    let index = binaryExports(db, pkg).declIndex(item) ?? return None
    let bytes = pkg.bytes(db)
    try {
        openCjo(bytes).allDecls[index]
    } catch (_: Exception) {
        None
    }
}

/**
 * The types the declaration of `item` in `pkg` inherits from, as its `.cjo` resolved them: a class's,
 * an interface's, a struct's, an enum's, an `extend`'s; none that cannot be found among the packages
 * of the project.
 */
public func binarySupertypes(
    db: AnalysisDatabase,
    pkg: BinaryPackageFile,
    item: BinaryItem
): Array<DefId> {
    let index = binaryExports(db, pkg).declIndex(item) ?? return []
    let refs =
        try {
            let cjo = openCjo(pkg.bytes(db))
            let inherited =
                match (cjo.allDecls[index].info) {
                    case Some(DeclInfo.AsClassInfo(it)) => it.inheritedTypes.toArray()
                    case Some(DeclInfo.AsInterfaceInfo(it)) => it.inheritedTypes.toArray()
                    case Some(DeclInfo.AsStructInfo(it)) => it.inheritedTypes.toArray()
                    case Some(DeclInfo.AsEnumInfo(it)) => it.inheritedTypes.toArray()
                    case Some(DeclInfo.AsExtendInfo(it)) => it.inheritedTypes.toArray()
                    case _ => Array<UInt32>()
                }
            let imports = cjo.imports.toArray()
            inherited |> filterMap { ty: UInt32 => binaryTypeRef(cjo, imports, ty) } |> collectArray
        } catch (_: Exception) {
            return []
        }
    refs |>
        filterMap {
            ref: BinaryTypeRef =>
            match (resolveBinaryType(db, pkg, ref)) {
                case Some(DeclType(id)) => id
                case _ => None
            }
        } |>
        collectArray
}

/**
 * The type the `extend` `item` of `pkg` extends, as its `.cjo` resolved it; `None` for one that
 * cannot be found among the packages of the project.
 */
public func binaryExtendedType(
    db: AnalysisDatabase,
    pkg: BinaryPackageFile,
    item: BinaryItem
): ?ExtendedType {
    let index = binaryExports(db, pkg).declIndex(item) ?? return None
    let ref =
        try {
            let cjo = openCjo(pkg.bytes(db))
            binaryTypeRef(cjo, cjo.imports.toArray(), cjo.allDecls[index].`type`)
        } catch (_: Exception) {
            None<BinaryTypeRef>
        }
    resolveBinaryType(db, pkg, ref ?? return None)
}

/**
 * A type of a `.cjo`, as far as its bytes tell.
 */
enum BinaryTypeRef {
    /**
     * A type of the language, by its keyword.
     */
    | PrimTypeRef(String)
    /**
     * A type of the compiler's own (`CPointer`, `CString`), by its name in `std.core`.
     */
    | BuiltInRef(String)
    /**
     * A declaration of this package by its index among `allDecls`, or of a package it imports, by
     * its name and the declaration's `exportId`.
     */
    | OwnDeclRef(Int64)
    | ImportedDeclRef(String, String)
}

/**
 * The type `ty` of `cjo`, whose imports are `imports`: by its place among `allTypes` from 1, 0 for
 * none.
 */
func binaryTypeRef(cjo: CjoPackage, imports: Array<String>, ty: UInt32): ?BinaryTypeRef {
    let types = cjo.allTypes
    if (ty == 0 || Int64(ty) > types.size) {
        return None
    }
    let semaTy = types[Int64(ty) - 1]
    match (semaTy.kind) {
        case TypeKind.CPointer | TypeKind.CString =>
            return BinaryTypeRef.BuiltInRef(semaTy.kind.toString())
        case TypeKind.`Unit` |
            TypeKind.`Int8` |
            TypeKind.`Int16` |
            TypeKind.`Int32` |
            TypeKind.`Int64` |
            TypeKind.`IntNative` |
            TypeKind.`UInt8` |
            TypeKind.`UInt16` |
            TypeKind.`UInt32` |
            TypeKind.`UInt64` |
            TypeKind.`UIntNative` |
            TypeKind.`Float16` |
            TypeKind.`Float32` |
            TypeKind.`Float64` |
            TypeKind.`Rune` |
            TypeKind.`Nothing` |
            TypeKind.`Bool` => return BinaryTypeRef.PrimTypeRef(semaTy.kind.toString())
        case _ => ()
    }
    let id =
        match (semaTy.info) {
            case Some(SemaTyInfo.AsCompositeTyInfo(info)) => info.declPtr
            case _ => None<FullId>
        } ??
            return None
    // -2 this package, by the place of the declaration among `allDecls` from 1; 0 and up a package
    // it imports, by the declaration's `exportId`
    match (id.pkgId) {
        case -2 => BinaryTypeRef.OwnDeclRef(Int64(id.index) - 1)
        case n where n >= 0 && Int64(n) < imports.size =>
            BinaryTypeRef.ImportedDeclRef(imports[Int64(n)], id.decl ?? "")
        case _ => None
    }
}

/**
 * The type `ref`, of `pkg`, names among the packages of the project; `None` for one not found.
 */
func resolveBinaryType(
    db: AnalysisDatabase,
    pkg: BinaryPackageFile,
    ref: BinaryTypeRef
): ?ExtendedType {
    match (ref) {
        case PrimTypeRef(name) => ExtendedType.PrimType(name)
        case BuiltInRef(name) =>
            COMPILER_TYPES
                .iterator()
                .filter { one => one.toString() == name }
                .next()
                .map { kind => ExtendedType.BuiltInHead(kind) }
        case OwnDeclRef(index) =>
            binaryExports(db, pkg)
                .itemAt(index)
                .map {
                    one =>
                    ExtendedType.DeclType(DefId(db, ItemFile.Binary(pkg, one.file), one.id))
                }
        case ImportedDeclRef(full, exportId) =>
            match (packageIndex(db).find(full, from: PackageRef.Binary(pkg))) {
                case Some(PackageRef.Binary(other)) =>
                    binaryExports(db, other)
                        .itemOf(exportId)
                        .map {
                            one =>
                            ExtendedType.DeclType(
                                DefId(db, ItemFile.Binary(other, one.file), one.id)
                            )
                        }
                case _ => None
            }
    }
}

/**
 * An item of a package compiled already: the index of its file, and its id there.
 */
@Derive[Equatable, Hashable]
public struct BinaryItem <: ToString {
    public BinaryItem(public let file: Int64, public let id: ItemId) {}

    public func toString(): String {
        "${file}:${id}"
    }
}

/**
 * The items of a package compiled already: an `exportId` (`_CNat6StringE`), which names a
 * declaration in the types of another package, to its item; an item to the index of its
 * declaration in `allDecls`, so that it leads back to it. An `exportId` is unique in its package:
 * it is the symbol the declaration is linked by (a test holds std to it).
 */
public class BinaryExports <: Equatable<BinaryExports> {
    private let byExport = HashMap<String, BinaryItem>()
    private let byItem = HashMap<BinaryItem, Int64>()
    private let byDecl = HashMap<Int64, BinaryItem>()

    /**
     * Each item, the index of its declaration and its `exportId` (empty for none), in the order
     * they were lowered in.
     */
    BinaryExports(
        private let items!: Array<BinaryItem> = [],
        private let decls!: Array<Int64> = [],
        private let exportIds!: Array<String> = []
    ) {
        for (i in 0..items.size) {
            byItem.add(items[i], decls[i])
            byDecl.add(decls[i], items[i])
            if (!exportIds[i].isEmpty()) {
                byExport.add(exportIds[i], items[i])
            }
        }
    }

    /**
     * The item `exportId` names, `None` if the package has none so named.
     */
    public func itemOf(exportId: String): ?BinaryItem {
        byExport.get(exportId)
    }

    /**
     * The index of the declaration of `item` in `allDecls`, `None` if the package has no such item.
     */
    public func declIndex(item: BinaryItem): ?Int64 {
        byItem.get(item)
    }

    /**
     * The item of the declaration at `index` in `allDecls`, `None` if it is none's.
     */
    public func itemAt(index: Int64): ?BinaryItem {
        byDecl.get(index)
    }

    public operator func ==(other: BinaryExports): Bool {
        items == other.items && decls == other.decls && exportIds == other.exportIds
    }

    public operator func !=(other: BinaryExports): Bool {
        !(this == other)
    }
}

/**
 * A package compiled already in the item model.
 */
@Derive[Equatable]
struct BinaryLowering {
    BinaryLowering(let trees: Array<ItemTree>, let exports: BinaryExports) {}
}

/**
 * The package `bytes` hold in the item model; nothing for bytes that are no `.cjo` this reader
 * knows, or that break where they are read (D37).
 */
func lowerBinary(bytes: Array<Byte>): BinaryLowering {
    try {
        BinaryLowerer(openCjo(bytes)).lower()
    } catch (_: Exception) {
        BinaryLowering([], BinaryExports())
    }
}

/**
 * One package being lowered: its items so far, per file, and an id counter per file.
 */
class BinaryLowerer {
    private let localFunctionTypes = HashMap<UInt32, Bool>()
    private let decls: FbVector<CjoDecl>
    private let fileCount: Int64
    /**
     * The `pkgId` of a position that names this package through its imports, `None` if none does.
     */
    private let selfId: ?UInt32
    private let counters: Array<ItemIdCounter>
    private let items: Array<ArrayList<Item>>
    /**
     * Whether the declaration at each index was lowered already: a `body` names each once, and
     * never a parent of its own, but in a broken file.
     */
    private let seen: Array<Bool>
    private let lowered = ArrayList<BinaryItem>()
    private let declIndices = ArrayList<Int64>()
    private let exportIds = ArrayList<String>()

    BinaryLowerer(private let pkg: CjoPackage) {
        decls = pkg.allDecls
        seen = Array(decls.size, repeat: false)
        // a package of no file still has its declarations somewhere
        fileCount = max(pkg.allFiles.size, 1)
        let name = pkg.fullPkgName ?? ""
        let imports = pkg.imports.toArray()
        selfId =
            imports
                .iterator()
                .enumerate()
                .filter { it => it[1] == name }
                .next()
                .map { it => UInt32(it[0] + 1) }
        counters = Array(fileCount) { _ => ItemIdCounter() }
        items = Array(fileCount) { _ => ArrayList<Item>() }
    }

    func lower(): BinaryLowering {
        let header = PackageItem(
            pkg.fullPkgName ?? "",
            pkg.kind == PackageKind.Macro,
            [accessOf(pkg.access)]
        )
        // imports first, as a source file's are
        let imports = Array(fileCount) { file => importsOf(file) }
        for (i in 0..decls.size) {
            let decl = decls[i]
            if (decl.isTopLevel) {
                let file = fileOf(decl.begin)
                if (let Some(item) <- lowerDecl(i, file)) {
                    items[file].add(item)
                }
            }
        }
        let trees =
            Array(fileCount) {
                file =>
                ItemTree(
                    packageHeader: header,
                    imports: imports[file],
                    items: items[file].toArray()
                )
            }
        BinaryLowering(
            trees,
            BinaryExports(
                items: lowered.toArray(),
                decls: declIndices.toArray(),
                exportIds: exportIds.toArray()
            )
        )
    }

    /**
     * The item of the declaration at `index`, under `parent` (named `parentName`) in `file`;
     * `None` for one that is no item (a parameter, a generic parameter, one of a kind this reader
     * does not know) and for one cjc added, but those a primary init desugars to: cjc keeps no
     * `PrimaryCtorDecl`, only the `init` it makes of it (`PrimaryConstructor`) and a field per member
     * parameter (`isMemberParam`), both `CompilerAdd` (`DesugarPrimaryCtor`).
     */
    private func lowerDecl(
        index: Int64,
        file: Int64,
        parent!: ?ItemId = None,
        parentName!: String = ""
    ): ?Item {
        // a member out of `allDecls`, or one lowered already, is a broken file's: that one alone is left out
        if (index < 0 || index >= decls.size || seen[index]) {
            return None
        }
        seen[index] = true
        let decl = decls[index]
        let attributes = decl.attributes
        let info = decl.info
        let memberParam =
            match (info) {
                case Some(DeclInfo.AsVarInfo(var_)) => var_.isMemberParam
                case _ => false
            }
        // The December 2026 SDK marks its compiler-owned types CompilerAdd too.
        if (
            decl.kind != DeclKind.BuiltInDecl && attributes.has(Attribute.CompilerAdd) &&
                !attributes.has(Attribute.PrimaryConstructor) &&
                !memberParam
        ) {
            return None
        }
        let kind = kindOf(decl.kind, attributes) ?? return None
        let identifier = decl.identifier ?? ""
        let names: Array<String> =
            match (kind) {
                case ItemKind.Extend => []
                case ItemKind.Main => ["main"]
                case ItemKind.Init => ["init"]
                case ItemKind.Finalizer => ["~init"]
                // cjc names it `init`, its `identifierForLsp` as its type, as a source names it
                case ItemKind.PrimaryInit => [parentName]
                case _ where identifier.isEmpty() => []
                case _ => [identifier]
            }
        let exportId = decl.exportId ?? ""
        // an extend, or a `let` of a pattern, keeps no name as text: its exportId tells it apart
        let id = counters[file].next(parent, kind, names.get(0) ?? exportId)
        lowered.add(BinaryItem(file, id))
        declIndices.add(index)
        exportIds.add(exportId)
        let members = ArrayList<Item>()
        for (member in bodyOf(info)) {
            if (
                let Some(item) <- lowerDecl(
                    Int64(member) - 1,
                    file,
                    parent: id,
                    parentName: identifier
                )
            ) {
                members.add(item)
            }
        }
        Item(
            id,
            names,
            modifiersOf(attributes, info),
            [],
            members.toArray(),
            isC: attributes.has(Attribute.C),
            baseLocalApi: localApi(decl, info)
        )
    }

    /**
     * A maybe-local receiver is a fallback. Local callback parameters or results
     * require local mode even on an ordinary receiver.
     */
    private func localApi(decl: CjoDecl, info: ?DeclInfo): LocalApi {
        let mode: ?Mode =
            match (info) {
                case Some(DeclInfo.AsFuncInfo(fn)) =>
                    let list = fn.funcBody.flatMap { body => body.paramLists.iterator().next() }
                    let index = list?.thisParam ?? 0
                    if (index > 0 && Int64(index) <= decls.size) {
                        decls[Int64(index) - 1].tyMode
                    } else {
                        None
                    }
                case Some(DeclInfo.AsAliasInfo(alias)) =>
                    return if (hasLocalFunctionType(alias.aliasedTy)) {
                        RequiresLocalMode
                    } else {
                        OrdinaryApi
                    }
                case Some(DeclInfo.AsPropInfo(_)) | Some(DeclInfo.AsVarInfo(_)) => decl.tyMode
                case _ => return OrdinaryApi
            }
        if (mode?.local == Some(LocalMode.FULL) || hasLocalFunctionType(decl.`type`)) {
            return RequiresLocalMode
        }
        if (mode?.local == Some(LocalMode.HALF)) { MaybeLocalReceiver } else { OrdinaryApi }
    }

    private func hasLocalFunctionType(index: UInt32): Bool {
        if (let Some(value) <- localFunctionTypes.get(index)) {
            return value
        }
        let types = pkg.allTypes
        let todo = ArrayList<UInt32>([index])
        let seen = HashSet<UInt32>()
        while (!todo.isEmpty()) {
            let at = todo.remove(at: todo.size - 1)
            if (at == 0 || Int64(at) > types.size || !seen.add(at)) {
                continue
            }
            if (let Some(local) <- localFunctionTypes.get(at)) {
                if (local) {
                    localFunctionTypes[index] = true
                    return true
                }
                continue
            }
            let ty = types[Int64(at) - 1]
            if (let Some(SemaTyInfo.AsFuncTyInfo(fn)) <- ty.info) {
                if (
                    (fn.retTyMode?.local ?? LocalMode.NOT) != LocalMode.NOT ||
                        fn.typeArgsMode.iterator().any { mode => mode.local != LocalMode.NOT }
                ) {
                    localFunctionTypes[index] = true
                    return true
                }
                todo.add(fn.retType)
            }
            todo.add(all: ty.typeArgs)
        }
        // Every reachable type is non-modal; a shared nested signature is scanned only once.
        for (at in seen) {
            localFunctionTypes[at] = false
        }
        false
    }

    /**
     * The index of the file `begin` is in: one of this package's, counted from 1 when it says
     * none (`pkgId` 0), from 0 when it names this package through its imports; 0 for any other.
     */
    private func fileOf(begin: ?Position): Int64 {
        let position = begin ?? return 0
        let file = Int64(position.file)
        let index =
            if (position.pkgId == 0) {
                file - 1
            } else if (Some(position.pkgId) == selfId) {
                file
            } else {
                0
            }
        if (index >= 0 && index < fileCount) { index } else { 0 }
    }

    /**
     * What `file` re-exports (`public import`), each name an import of its own: what a package
     * compiled already only imports is resolved in its types already.
     */
    private func importsOf(file: Int64): Array<ImportItem> {
        let all = pkg.allFileImports
        if (file >= all.size) {
            return []
        }
        let imports = ArrayList<ImportItem>()
        for (spec in all[file].importSpecs) {
            let modifier =
                match (spec.reExport) {
                    case AccessModifier.Public => Modifier.Public
                    case AccessModifier.Protected => Modifier.Protected
                    case AccessModifier.Internal => Modifier.Internal
                    case AccessModifier.Private => continue
                }
            let identifier = spec.identifier ?? ""
            // cjc writes one for every import it keeps
            if (identifier.isEmpty()) {
                continue
            }
            let isGlob = identifier == "*"
            let segments = importSegments(
                spec.prefixPaths.toArray(),
                identifier,
                spec.hasDoubleColon
            )
            let alias =
                spec.asIdentifier.flatMap { it => if (it.isEmpty()) { None<String> } else { it } }
            let text =
                String.join(segments, delimiter: ".") + (if (isGlob) { ".*" } else { "" }) +
                    (alias.map { it => " as ${it}" } ?? "")
            let id = counters[file].next(None, ItemKind.Import, text)
            imports.add(
                ImportItem(id, [modifier], [ImportPath(segments, alias: alias, isGlob: isGlob)])
            )
        }
        imports.toArray()
    }
}

/**
 * The segments of an import as a source's `ImportPath` has them, from what cjc keeps of it: the
 * names before the last (`prefixPaths`), the last (`identifier`, `*` for a glob, no segment), and
 * whether the first is an organization (`hasDoubleColon`), one segment with the name after it:
 * `org::a`, `org::a.B` and `org::a.*` all begin with `org::a`.
 */
func importSegments(
    prefix: Array<String>,
    identifier: String,
    hasDoubleColon: Bool
): Array<String> {
    let written = if (identifier == "*") { prefix } else { prefix.concat([identifier]) }
    if (hasDoubleColon && written.size >= 2) {
        ["${written[0]}::${written[1]}"].concat(written[2..])
    } else {
        written
    }
}

/**
 * What a declaration of `kind` with `attributes` is as an item, `None` if it is none.
 */
private func kindOf(kind: DeclKind, attributes: Attributes): ?ItemKind {
    match (kind) {
        case DeclKind.ClassDecl => ItemKind.Class
        case DeclKind.InterfaceDecl => ItemKind.Interface
        case DeclKind.StructDecl => ItemKind.Struct
        case DeclKind.EnumDecl => ItemKind.Enum
        case DeclKind.ExtendDecl => ItemKind.Extend
        case DeclKind.TypeAliasDecl => ItemKind.TypeAlias
        case DeclKind.BuiltInDecl => ItemKind.BuiltIn
        case DeclKind.PropDecl => ItemKind.Prop
        case DeclKind.VarWithPatternDecl => ItemKind.Var
        case DeclKind.VarDecl where attributes.has(Attribute.EnumConstructor) => ItemKind.EnumCtor
        case DeclKind.VarDecl => ItemKind.Var
        case DeclKind.FuncDecl where attributes.has(Attribute.EnumConstructor) => ItemKind.EnumCtor
        case DeclKind.FuncDecl where attributes.has(Attribute.PrimaryConstructor) =>
            ItemKind.PrimaryInit
        case DeclKind.FuncDecl where attributes.has(Attribute.Finalizer) => ItemKind.Finalizer
        case DeclKind.FuncDecl where attributes.has(Attribute.Constructor) => ItemKind.Init
        case DeclKind.FuncDecl where attributes.has(Attribute.MacroFunc) => ItemKind.Macro
        case DeclKind.FuncDecl where attributes.has(Attribute.MainEntry) => ItemKind.Main
        case DeclKind.FuncDecl => ItemKind.Func
        // a parameter, a generic parameter, an invalid one, one a newer format added
        case _ => None
    }
}

/**
 * The members of a type: its body's declarations, by their index in `allDecls` counted from 1.
 */
private func bodyOf(info: ?DeclInfo): Array<UInt32> {
    match (info) {
        case Some(DeclInfo.AsClassInfo(it)) => it.body.toArray()
        case Some(DeclInfo.AsInterfaceInfo(it)) => it.body.toArray()
        case Some(DeclInfo.AsStructInfo(it)) => it.body.toArray()
        case Some(DeclInfo.AsEnumInfo(it)) => it.body.toArray()
        case Some(DeclInfo.AsExtendInfo(it)) => it.body.toArray()
        case _ => []
    }
}

/**
 * The modifiers of a declaration, as cjc stored them, defaults included (a member of an
 * interface is `public`), in the order of `MODIFIERS`.
 */
private func modifiersOf(attributes: Attributes, info: ?DeclInfo): Array<Modifier> {
    let isConst =
        match (info) {
            case Some(DeclInfo.AsVarInfo(it)) => it.isConst
            case Some(DeclInfo.AsVarWithPatternInfo(it)) => it.isConst
            case Some(DeclInfo.AsFuncInfo(it)) => it.isConst
            case Some(DeclInfo.AsPropInfo(it)) => it.isConst
            case _ => false
        }
    MODIFIERS
        .map { it => it[1] }
        .filter {
            modifier =>
            match (modifier) {
                case Modifier.Static => attributes.has(Attribute.Static)
                case Modifier.Public => attributes.has(Attribute.Public)
                case Modifier.Private => attributes.has(Attribute.Private)
                case Modifier.Internal => attributes.has(Attribute.Internal)
                case Modifier.Protected => attributes.has(Attribute.Protected)
                case Modifier.Override => attributes.has(Attribute.Override)
                case Modifier.Redef => attributes.has(Attribute.Redef)
                case Modifier.Abstract => attributes.has(Attribute.Abstract)
                case Modifier.Sealed => attributes.has(Attribute.Sealed)
                case Modifier.Open => attributes.has(Attribute.Open)
                case Modifier.Foreign => attributes.has(Attribute.Foreign)
                case Modifier.Mut => attributes.has(Attribute.Mut)
                case Modifier.Unsafe => attributes.has(Attribute.Unsafe)
                case Modifier.Operator => attributes.has(Attribute.Operator)
                case Modifier.Const => isConst
                case Modifier.Common => attributes.has(Attribute.Common)
                case Modifier.Specific => attributes.has(Attribute.Specific)
            }
        }
}

/**
 * The modifier of a package's access level.
 */
private func accessOf(access: AccessLevel): Modifier {
    match (access) {
        case AccessLevel.Public => Modifier.Public
        case AccessLevel.Protected => Modifier.Protected
        case AccessLevel.Internal => Modifier.Internal
    }
}
