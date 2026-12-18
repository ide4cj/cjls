package loupe

import std.collection.{ArrayList, HashSet}
import std.deriving.Derive
import calca.{TrackedBody, TrackedFunction}
import calca.macros.CalcaTracked
import cjsyntax.{CjSyntaxNode, SyntaxKind}
import cjsyntax.ast.{Name, NamedType, ParamList, PathType, Type, TypeAliasDecl, TypeMode}
import loupe.db.AnalysisDatabase
import loupe.hir.{
    ALL_ACTIVE,
    ActiveFilter,
    DefId,
    ItemFile,
    ItemKind,
    PathResolution,
    TypeTarget,
    resolveTypePath,
    signatureTypes,
    typeScopeOf
}

/**
 * Positions in a parameter type carry their modes independently. A parameter that is itself
 * a function can overload by the mode of its parameters or result. The enclosing function's
 * result is excluded, as in cjc's PreCheckFuncRedefinitionWithSameSignature.
 */
@Derive[Equatable]
struct OverloadTypeMode {
    OverloadTypeMode(children!: Array<OverloadTypeMode> = [], let qualifier!: ?SyntaxKind = None) {
        // Parentheses, aliases and generic substitutions agree on a single all-nonlocal shape.
        this.children =
            if (children.all { it => it.qualifier.isNone() && it.children.isEmpty() }) {
                []
            } else {
                children
            }
    }

    let children: Array<OverloadTypeMode>
}

/**
 * Explicit nonlocal and omitted modes identify the same overload.
 */
private func modeMarker(mode: ?TypeMode): ?SyntaxKind {
    if (mode.flatMap { it => it.bangToken() }.isSome()) {
        return SyntaxKind.Bang
    }
    if (mode.flatMap { it => it.questionToken() }.isSome()) {
        return SyntaxKind.Question
    }
    None
}

/**
 * The receiver and active parameter modes that distinguish overloads of a declaration.
 */
@CalcaTracked
func overloadModes(db: AnalysisDatabase, def: DefId): Array<OverloadTypeMode> {
    let node = itemNodeOf(db, def) ?? return []
    overloadModesOf(db, def, node)
}

/**
 * Local functions share the enclosing declaration's scope but have their own parameters.
 */
func overloadModesOf(
    db: AnalysisDatabase,
    def: DefId,
    node: CjSyntaxNode
): Array<OverloadTypeMode> {
    let active =
        match (def.file(db)) {
            case ItemFile.Source(file) => ActiveFilter.of(db, file)
            case _ => ALL_ACTIVE
        }
    let modes = ArrayList<OverloadTypeMode>()
    for (child in node.children()) {
        let list = ParamList.cast(child) ?? continue
        modes.add(
            OverloadTypeMode(qualifier: modeMarker(list.receiver().flatMap { it => it.mode() }))
        )
        for (
            param in list.writtenParams() where active.isActive(param.syntax) &&
                param.dotDotDotToken().isNone()
        ) {
            modes.add(
                param.ty().map { ty => typeModes(db, def, ty, [], HashSet()) } ?? OverloadTypeMode()
            )
        }
    }
    modes.toArray()
}

/**
 * Preserve nested callback positions while ignoring parentheses.
 */
private func typeModes(
    db: AnalysisDatabase,
    owner: DefId,
    ty: Type,
    args: Array<OverloadTypeMode>,
    seen: HashSet<DefId>
): OverloadTypeMode {
    match (ty) {
        case Type.AsModalType(it) =>
            let base =
                it.ty().map { one => typeModes(db, owner, one, args, seen) } ?? OverloadTypeMode()
            OverloadTypeMode(qualifier: modeMarker(it.mode()), children: base.children)
        case Type.AsParenType(it) =>
            it.ty().map { one => typeModes(db, owner, one, args, seen) } ?? OverloadTypeMode()
        case Type.AsPathType(it) => pathModes(db, owner, it, args, seen)
        case _ =>
            let children = ArrayList<OverloadTypeMode>()
            for (child in ty.syntax.children()) {
                let one =
                    Type.cast(child) ?? NamedType.cast(child).flatMap { it => it.ty() } ?? continue
                children.add(typeModes(db, owner, one, args, seen))
            }
            OverloadTypeMode(children: children.toArray())
    }
}

/**
 * Substitute argument modes through source aliases, stopping at an alias cycle.
 */
private func pathModes(
    db: AnalysisDatabase,
    owner: DefId,
    path: PathType,
    args: Array<OverloadTypeMode>,
    seen: HashSet<DefId>
): OverloadTypeMode {
    let params = ArrayList<OverloadTypeMode>()
    let names = ArrayList<String>()
    for (segment in path.pathSegments()) {
        names.add(segment.nameRef()?.text() ?? "")
        if (let Some(list) <- segment.typeArgList()) {
            for (ty in list.types()) {
                params.add(typeModes(db, owner, ty, args, seen))
            }
        }
    }
    let plain = OverloadTypeMode(children: params.toArray())
    let scope = typeScopeOf(db, owner) ?? return plain
    let resolved = resolveTypePath(db, scope, names.toArray())
    match (resolved.get(resolved.size - 1)) {
        case Some(PathResolution.Resolved(TypeTarget.GenericOf(def, i))) where def == owner =>
            args.get(i) ?? plain
        case Some(PathResolution.Resolved(TypeTarget.TypeOf(id))) where id.item(db).kind ==
                ItemKind.TypeAlias =>
            let alias =
                itemNodeOf(db, id)
                    .flatMap { node => TypeAliasDecl.cast(node) }
                    .flatMap { it => it.ty() } ??
                    return plain
            if (!seen.add(id)) {
                return plain
            }
            let expanded = typeModes(db, id, alias, params.toArray(), seen)
            seen.remove(id)
            expanded
        case _ => plain
    }
}

struct PropertyOverload {
    PropertyOverload(let id: DefId, let name: Name, let ty: Type, let isStatic!: Bool) {}
}

/**
 * A property group shares one data type and keeps the first property of each mode.
 */
func checkPropertyOverloads(
    db: AnalysisDatabase,
    group: Array<PropertyOverload>,
    found: ArrayList<Diagnostic>
): Unit {
    let baseline = signatureTypes(db, group[0].id).ty
    let firstMode = typeModes(db, group[0].id, group[0].ty, [], HashSet())
    let seen = ArrayList<?SyntaxKind>()
    for (property in group) {
        let data = signatureTypes(db, property.id).ty
        let mode = typeModes(db, property.id, property.ty, [], HashSet())
        let range = property.name.syntax.textRange
        if (
            let Some(a) <- baseline && let Some(b) <- data &&
                (a != b || firstMode.children != mode.children) &&
                declarationTypeKnown(db, a) &&
                declarationTypeKnown(db, b)
        ) {
            found.add(
                Diagnostic(
                    range,
                    Severity.Error,
                    "overloaded instance property must be of the same data type"
                )
            )
        } else if (seen.contains(mode.qualifier)) {
            found.add(
                Diagnostic(
                    range,
                    Severity.Error,
                    "redefinition of declaration '${property.name.text()}'"
                )
            )
        } else {
            seen.add(mode.qualifier)
            if (property.isStatic) {
                found.add(Diagnostic(range, Severity.Error, "static property cannot be overloaded"))
            }
        }
    }
}
