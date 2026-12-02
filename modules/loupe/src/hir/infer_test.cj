package loupe.hir

import std.collection.*
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*
import calca.*
import calca.macros.*
import cjsyntax.CjSyntaxNode
import cjsyntax.ast.AnyHasName
import rope.Rope
import loupe.db.{AnalysisDatabase, SourceFile}
import loupe.fixture.*
import loupe.syntax.parse

/**
 * Checks the types inference gives the bodies of `fixture` are its annotations: `//^ Int64` under
 * the name of each local, and of each function or variable whose type its signature does not
 * write. `binaries` are the packages of std's of the project.
 */
func checkInference(
    fixture: String,
    binaries!: Array<String> = ["std.core", "std.collection"]
): Unit {
    expectAnnotations(fixture, inferredAnnotations(fixture, binaries))
}

/**
 * The inferred types at declaration ranges in `fixture`, for comparison with its annotations.
 */
private func inferredAnnotations(fixture: String, binaries: Array<String>): Array<Annotation> {
    let parsed = Fixture.parse(fixture)
    let db = parsed.database(binaries: binaries.map { name => stdCjoRead(name, stdCjo(name)) })
    let actual = ArrayList<Annotation>()
    for (file in parsed.files) {
        let source = db.sourceFile(file.fileId).getOrThrow()
        let root = parse(db, source).syntaxNode()
        for (item in itemTree(db, source).items) {
            annotateTypes(db, source, root, item, actual)
        }
    }
    actual.toArray()
}

/**
 * Adds the annotations of the body of `item`, and of its members', to `actual`.
 */
func annotateTypes(
    db: AnalysisDatabase,
    source: SourceFile,
    root: CjSyntaxNode,
    item: Item,
    actual: ArrayList<Annotation>
): Unit {
    let fileId = source.fileId(db)
    let def = DefId(db, ItemFile.Source(source), item.id)
    match (item.kind) {
        case Func | Main | Var | Prop | Init | PrimaryInit | Finalizer =>
            let isUnwritten =
                signatureTypes(db, def).ty.isNone() && item.kind != ItemKind.Init &&
                    item.kind != ItemKind.PrimaryInit &&
                    item.kind != ItemKind.Finalizer
            if (
                isUnwritten && let Some(node) <- itemIdMap(db, source).node(item.id, root) &&
                    let Some(name) <- AnyHasName.cast(node).flatMap { it => it.name() }
            ) {
                actual.add(
                    Annotation(fileId, name.syntax.textRange, declaredTyOf(db, def).text(db))
                )
            }
            let lowered = bodyWithSourceMap(db, def)
            let result = inferBody(db, def)
            @Expect(result.exprs.iterator().all { ty => ty.map { one => !hasInferVars(db, one) } ?? true })
            @Expect(result.locals.iterator().all { ty => !hasInferVars(db, ty) })
            @Expect(result.pats.iterator().all { ty => !hasInferVars(db, ty) })
            @Expect(result.calls.concat(result.setterCalls).iterator().all {
                call =>
                (call.signature.map { ty => !hasInferVars(db, ty) } ?? true) &&
                    call.bindings.iterator().all { binding => !hasInferVars(db, binding.ty) }
            })
            let pkg = packageOfFile(db, source).getOrThrow()
            for (i in 0..lowered.body.locals.size) {
                let local = lowered.body.locals[i]
                // a pattern's lone name of a constructor is none (N72)
                if (local.lone && !ctorsNamed(db, pkg, source, local.name).isEmpty()) {
                    continue
                }
                if (
                    let Some(WrittenSource(source)) <- lowered.sourceMap.locals.get(i) &&
                        source.expansion.isNone() &&
                        let Some(node) <- source.ptr.tryToNode(root)
                ) {
                    actual.add(Annotation(fileId, node.textRange, result.locals[i].text(db)))
                }
            }
            // `src` of a macro's `x in src` on it (#191)
            for (attr in lowered.body.attrs) {
                for (arg in attr.args) {
                    if (
                        let DataArg(_, src) <- arg &&
                            let Some(WrittenSource(source)) <- lowered
                                .sourceMap
                                .exprs
                                .get(src.index) &&
                            source.expansion.isNone() &&
                            let Some(node) <- source.ptr.tryToNode(root)
                    ) {
                        let ty = result.exprs[src.index].map { one => one.text(db) } ?? "none"
                        actual.add(Annotation(fileId, node.textRange, ty))
                    }
                }
            }
        case _ => ()
    }
    for (member in item.members) {
        annotateTypes(db, source, root, member, actual)
    }
}

let inferenceReaderRuns = AtomicInt64(0)

/**
 * A query reading the inference of a body, as a hover will; it counts its runs.
 */
@CalcaTracked
func exprTyCount(db: AnalysisDatabase, def: DefId): Int64 {
    inferenceReaderRuns.fetchAdd(1)
    inferBody(db, def).exprs.size
}

/**
 * The types of the bodies (step 8b of #48, D55): each expression's synthesized, or checked against
 * the type expected of it; what cjc reports as an error, an error type. Each case compiled with cjc
 * 1.3.0-alpha.20260918 first: one of no `cjc:` comment compiles.
 */
@Test
class InferTest {
    @TestCase
    func standaloneLambdaParametersComeFromTheirBody() {
        checkInference(
            #"
            package m
            func test(): Unit {
                let l1 = {x => x + 1}
            //      ^^ (Int64) -> Int64
            //            ^ Int64
                let l2 = {x => x + 1}(1)
            //      ^^ Int64
            //            ^ Int64
                let l3 = 1 |> {x => x + 1}
            //      ^^ Int64
            //                 ^ Int64
                // cjc: parameters of this lambda expression must have type annotations
                let l4 = {x => x}(1)
            //      ^^ {unknown}
            //            ^ {unknown}
                // cjc: parameters of this lambda expression must have type annotations
                let l5 = {x => 5}(1)
            //      ^^ {unknown}
            //            ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func standaloneLambdaConstraintsAreSolvedTogether() {
        checkInference(
            #"
            package m
            func take(x: Int8): Int8 { x }
            //        ^ Int8
            func test(): Unit {
                let integers = {x => x + 1i8}
            //      ^^^^^^^^ (Int8) -> Int8
            //                  ^ Int8
                let reversed = {x => 1i8 + x}
            //      ^^^^^^^^ (Int8) -> Int8
            //                  ^ Int8
                let floats = {x => x * 1.5}
            //      ^^^^^^ (Float64) -> Float64
            //                ^ Float64
                let boolean = {x => x && true}
            //      ^^^^^^^ (Bool) -> Bool
            //                 ^ Bool
                let comparison = {x => x == 1}
            //      ^^^^^^^^^^ (Int64) -> Bool
            //                    ^ Int64
                let multiple = {x, y => x + y + 1}
            //      ^^^^^^^^ (Int64, Int64) -> Int64
            //                  ^ Int64
            //                     ^ Int64
                let called = {x => take(x)}
            //      ^^^^^^ (Int8) -> Int8
            //                ^ Int8
                let condition = {x => if (x) { 1 } else { 2 }}
            //      ^^^^^^^^^ (Bool) -> Int64
            //                   ^ Bool
                let declared = {x => let y: Int8 = x; y}
            //      ^^^^^^^^ (Int8) -> Int8
            //                  ^ Int8
            //                           ^ Int8
            }
            "#
        )
    }

    @TestCase
    func standaloneLambdaPowerConstrainsEachOperandSeparately(): Unit {
        checkInference(
            #"
            package m
            func test(): Unit {
                let floating = {x => x ** 2}
            //      ^^^^^^^^ (Float64) -> Float64
            //                  ^ Float64
                let integer = {x => x ** 2u64}
            //      ^^^^^^^ (Int64) -> Int64
            //                 ^ Int64
                let decimal = {x => x ** 2.0}
            //      ^^^^^^^ (Float64) -> Float64
            //                 ^ Float64
                let exponent = {x => 2 ** x}
            //      ^^^^^^^^ (UInt64) -> Int64
            //                  ^ UInt64
                let floatExponent = {x => 2.0 ** x}
            //      ^^^^^^^^^^^^^ (Int64) -> Float64
            //                       ^ Int64
                // cjc: parameters of this lambda expression must have type annotations
                let ambiguous = {x, y => x ** y}
            //      ^^^^^^^^^ {unknown}
            //                   ^ {unknown}
            //                      ^ {unknown}
                // cjc: parameters of this lambda expression must have type annotations
                let invalid = {x => x ** 2i8}
            //      ^^^^^^^ {unknown}
            //                 ^ {unknown}
                // cjc rejects an ambiguous power before solving later operand constraints.
                let late = {x, y => x ** y; x + 1; y + 1u64}
            //      ^^^^ {unknown}
            //              ^ {unknown}
            //                 ^ {unknown}
                // cjc defaults a floating base's unknown exponent to Int64.
                let conflict = {x => 2.0 ** x; x + 1.0}
            //      ^^^^^^^^ {unknown}
            //                  ^ {unknown}
                // cjc: parameters of this lambda expression must have type annotations
                let narrow = {x => 1i8 ** x; x + 1u64}
            //      ^^^^^^ {unknown}
            //                ^ UInt64
            }
            "#
        )
    }

    @TestCase
    func standaloneLambdaPowerFallsBackToDeclaredOperators(): Unit {
        checkInference(
            #"
            package m
            extend Int8 {
                public operator func **(rhs: UInt64): Int8 { this }
            //                          ^^^ UInt64
            }
            func test(): Unit {
                let power = {x => 1i8 ** x}
            //      ^^^^^ (UInt64) -> Int8
            //               ^ UInt64
            }
            "#
        )
    }

    @TestCase
    func standaloneLambdaMembersDetermineTheirReceiver(): Unit {
        checkInference(
            #"
            package m
            class First {
                public let lambdaOnly: Int64 = 1
                public let lambdaShared: Int64 = 1
                public func lambdaMethod(x: Int8): Int8 { x }
            //                           ^ Int8
            }
            class Second {
                public let lambdaShared: String = "other"
            }
            class Box<T> {
                public Box(public let lambdaGeneric: T) {}
            //                        ^^^^^^^^^^^^^ T
                public func lambdaPut(value: T): T { value }
            //                        ^^^^^ T
            }
            func test(): Unit {
                let field = {x => x.lambdaOnly}
            //      ^^^^^ (First) -> Int64
            //               ^ First
                let called = {x => x.lambdaMethod(1i8)}
            //      ^^^^^^ (First) -> Int8
            //                ^ First
                let selected = {x => x.lambdaShared + 1}
            //      ^^^^^^^^ (First) -> Int64
            //                  ^ First
                let generic = {x => x.lambdaGeneric + 1}
            //      ^^^^^^^ (Box<Int64>) -> Int64
            //                 ^ Box<Int64>
                let argument = {x => x.lambdaPut(1i8)}
            //      ^^^^^^^^ (Box<Int8>) -> Int8
            //                  ^ Box<Int8>
                let both = {x, y => x.lambdaOnly + y}
            //      ^^^^ (First, Int64) -> Int64
            //              ^ First
            //                 ^ Int64
                let joint = {x, y => x.lambdaPut(y) + 1}
            //      ^^^^^ (Box<Int64>, Int64) -> Int64
            //               ^ Box<Int64>
            //                  ^ Int64
                let nested = {x => {=> x.lambdaOnly}}
            //      ^^^^^^ (First) -> () -> Int64
            //                ^ First
                let nestedSelected = {x => {=> x.lambdaShared + 1}}
            //      ^^^^^^^^^^^^^^ (First) -> () -> Int64
            //                        ^ First
                // cjc: parameters of this lambda expression must have type annotations
                let ambiguous = {x => x.lambdaShared}
            //      ^^^^^^^^^ {unknown}
            //                   ^ {unknown}
                // cjc: parameters of this lambda expression must have type annotations
                let unsolved = {x => x.lambdaGeneric}
            //      ^^^^^^^^ {unknown}
            //                  ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func anIndirectMethodReceiverRetainsItsArgumentsMemberConstraints(): Unit {
        checkInference(
            #"
            package m
            class Receiver { public func uniqueMethod(): Int64 { 1 } }
            class Provider { public let uniqueField: Int64 = 1 }
            func first<T>(value: T, ignored: Int64): T { value }
            //            ^^^^^ T
            //                      ^^^^^^^ Int64
            func test(): Unit {
                let pick = {x, y => first(x, y.uniqueField).uniqueMethod()}
            //      ^^^^ (Receiver, Provider) -> Int64
            //              ^ Receiver
            //                 ^ Provider
            }
            "#
        )
    }

    @TestCase
    func standaloneLambdaCandidateBudgetIsUnavailableAnalysis(): Unit {
        // arrange
        let declarations = String.join(
            Array(129) {
                i =>
                "class Candidate${i} { public func lambdaBudget(value: String): Int64 { 1 } }"
            },
            delimiter: "\n"
        )
        let fixture = Fixture.parse(
            """
            package m
            ${declarations}
            func test(): Unit {
                let limited = {x => x.lambdaBudget(1)}
            }
            """
        )
        let db = fixture.database(binaries: [stdCjoRead("std.core", stdCjo("std.core"))])
        let source =
            db
                .sourceFile(fixture.files[0].fileId)
                .getOrThrow { IllegalStateException("fixture source is missing") }
        let item =
            itemTree(db, source)
                .items
                .iterator()
                .filter { one => one.kind == ItemKind.Func && one.names == ["test"] }
                .next()
                .getOrThrow { IllegalStateException("fixture test function is missing") }
        let def = DefId(db, ItemFile.Source(source), item.id)
        let lowered = body(db, def)
        let local =
            (0..lowered.locals.size)
                .iterator()
                .filter { i => lowered.locals[i].name == "limited" }
                .next()
                .getOrThrow { IllegalStateException("fixture limited binding is missing") }

        // act
        let result = inferBody(db, def)
        let actual = result.locals[local].kind(db)
        let noDiagnostics = result.diagnostics.isEmpty()
        let hasNoInferVars = result.locals.iterator().all { one => !hasInferVars(db, one) }

        // assert
        @Expect(actual, UnknownTy(UnknownReason.LambdaCandidatesLimit))
        @Expect(noDiagnostics)
        @Expect(hasNoInferVars)
    }

    @TestCase
    func standaloneLambdaRejectedMemberBodiesSuppressInnerDiagnostics(): Unit {
        // arrange
        let fixture = Fixture.parse(
            #"
            package m
            class Receiver { public let lambdaMarker: Int64 = 1 }
            func test(): Unit {
                let invalid = {p => p.lambdaMarker; "text" - 1}
            }
            "#
        )
        let db = fixture.database(binaries: [stdCjoRead("std.core", stdCjo("std.core"))])
        let source =
            db
                .sourceFile(fixture.files[0].fileId)
                .getOrThrow { IllegalStateException("fixture source is missing") }
        let item =
            itemTree(db, source)
                .items
                .iterator()
                .filter { one => one.kind == ItemKind.Func && one.names == ["test"] }
                .next()
                .getOrThrow { IllegalStateException("fixture test function is missing") }
        let def = DefId(db, ItemFile.Source(source), item.id)

        let lowered = body(db, def)
        let local =
            (0..lowered.locals.size)
                .iterator()
                .filter { i => lowered.locals[i].name == "invalid" }
                .next()
                .getOrThrow { IllegalStateException("fixture invalid binding is missing") }

        // act
        let result = inferBody(db, def)
        let actual = result.locals[local].kind(db)
        let noDiagnostics = result.diagnostics.isEmpty()

        // assert
        @Expect(actual, ErrorTy)
        @Expect(noDiagnostics)
    }

    @TestCase
    func standaloneLambdaAmbiguityPrecedesUnavailableCandidates(): Unit {
        // arrange: without std, the first receiver's inferred String field is unavailable.
        let fixture = Fixture.parse(
            #"
            package m
            class Uncertain { public let lambdaMixed = "text" }
            class First { public let lambdaMixed: Int64 = 1 }
            class Second { public let lambdaMixed: Int64 = 1 }
            func test(): Unit { let ambiguous = {p => p.lambdaMixed} }
            "#
        )
        let db = fixture.database()
        let source =
            db
                .sourceFile(fixture.files[0].fileId)
                .getOrThrow { IllegalStateException("fixture source is missing") }
        let items = itemTree(db, source).items
        let field = DefId(db, ItemFile.Source(source), items[0].members[0].id)
        let def = DefId(db, ItemFile.Source(source), items[3].id)

        let lowered = body(db, def)
        let local =
            (0..lowered.locals.size)
                .iterator()
                .filter { i => lowered.locals[i].name == "ambiguous" }
                .next()
                .getOrThrow { IllegalStateException("fixture ambiguous binding is missing") }

        // act
        let unavailable = declaredTyOf(db, field).kind(db)
        let result = inferBody(db, def)
        let actual = result.locals[local].kind(db)
        let noDiagnostics = result.diagnostics.isEmpty()

        // assert: two concrete receiver solutions prove ambiguity despite the third candidate.
        @Expect(unavailable, UnknownTy(UnknownReason.NoStd))
        @Expect(actual, ErrorTy)
        @Expect(noDiagnostics)
    }

    @TestCase
    func standaloneLambdaTrialsDoNotKeepRejectedOverloadConstraints() {
        checkInference(
            #"
            package m
            func choose(x: Int8, y: String): Int8 { x }
            //          ^ Int8
            //                   ^ String
            func choose(x: Int64, y: Bool): Int64 { x }
            //          ^ Int64
            //                    ^ Bool
            func test(): Unit {
                let selected = {x => choose(x, true)}
            //      ^^^^^^^^ (Int64) -> Int64
            //                  ^ Int64
                let option = {x => x ?? 1}
            //      ^^^^^^ (Option<Int64>) -> Int64
            //                ^ Option<Int64>
                let text = {x => "a" + x}
            //      ^^^^ (String) -> String
            //              ^ String
                let nested = {x => {y => x + y + 1}}
            //      ^^^^^^ (Int64) -> (Int64) -> Int64
            //                ^ Int64
            //                      ^ Int64
                let composed = {x => x + 1} ~> {x => x * 2}
            //      ^^^^^^^^ (Int64) -> Int64
            //                  ^ Int64
            //                                  ^ Int64
            }
            "#
        )
    }

    @TestCase
    func standaloneLambdaVariablesRemainLocalAcrossGenericCalls() {
        checkInference(
            #"
            package m
            func identity<T>(x: T): T { x }
            //               ^ T
            func keep<T>(x: T): () -> T { {=> x} }
            //           ^ T
            func test(): Unit {
                let direct = {x => identity(x) + 1}
            //      ^^^^^^ (Int64) -> Int64
            //                ^ Int64
                let returned = {x => keep(x)() + 1}
            //      ^^^^^^^^ (Int64) -> Int64
            //                  ^ Int64
                // cjc: parameters of this lambda expression must have type annotations
                let unsolved = {x => identity(x)}(1)
            //      ^^^^^^^^ {unknown}
            //                  ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func standaloneLambdaBodyReusesConstantOperatorOperands() {
        checkInference(
            #"
            package m
            func test(): Unit {
                let lambda = {x =>
            //      ^^^^^^ (Int64) -> Int64
            //                ^ Int64
                    let constant = 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8 + 9 + 10 +
            //          ^^^^^^^^ Int64
                        11 + 12 + 13 + 14 + 15 + 16 + 17 + 18 + 19 + 20 +
                        21 + 22 + 23 + 24 + 25 + 26 + 27 + 28 + 29 + 30
                    x + constant
                }
                let context = {x => let y: Int8 = x + 1; y}
            //      ^^^^^^^ (Int8) -> Int8
            //                 ^ Int8
            //                          ^ Int8
                let reversed = {x => let y: Int8 = 1 + x; y}
            //      ^^^^^^^^ (Int8) -> Int8
            //                  ^ Int8
            //                           ^ Int8
            }
            "#
        )
    }

    @TestCase
    func standaloneInvalidLambdaOperatorsWaitForSolvedReceivers() {
        let prefix = String.join(Array(24, repeat: "x + ("), delimiter: "")
        let suffix = String.join(Array(24, repeat: ")"), delimiter: "")
        let expression = "${prefix}\"a\"${suffix}"
        checkInference(
            """
            package m
            func test(): Unit {
                // cjc: parameters of this lambda expression must have type annotations
                let invalid = {x => ${expression}}
            //      ^^^^^^^ {unknown}
            //                 ^ {unknown}
            }
            """
        )
    }

    @TestCase
    func standaloneLambdaNeedsEnoughConsistentBodyConstraints() {
        checkInference(
            #"
            package m
            func test(): Unit {
                // cjc: parameters of this lambda expression must have type annotations
                let member = {x => x.size}
            //      ^^^^^^ {unknown}
            //                ^ {unknown}
                // cjc: parameters of this lambda expression must have type annotations
                let unary = {x => -x}
            //      ^^^^^ {unknown}
            //               ^ {unknown}
                // cjc: parameters of this lambda expression must have type annotations
                let cast = {x => x as Int64}
            //      ^^^^ {unknown}
            //              ^ {unknown}
                // cjc: parameters of this lambda expression must have type annotations
                let conflicting = {x => x + 1; x + 1.0}
            //      ^^^^^^^^^^^ {unknown}
            //                     ^ {unknown}
                // cjc: parameters of this lambda expression must have type annotations
                let partial = {x, y => x + 1}
            //      ^^^^^^^ {unknown}
            //                 ^ Int64
            //                    ^ {unknown}
                let next = {x => x + 1i8}
            //      ^^^^ (Int8) -> Int8
            //              ^ Int8
            }
            "#
        )
    }

    @TestCase
    func localGenericUpperBoundsAreUsedByTheCallSolver() {
        checkInference(
            #"
            package m
            interface I {}
            func f(): Unit {
                func make<T>(): ?T where T <: I { None }
            //       ^^^^ () -> Option<T>
                let fallback = make()
            //      ^^^^^^^^ Option<I>
                func same<T>(x: T): T where T <: ToString { x }
            //       ^^^^ (T) -> T
            //               ^ T
                let byte = same(1u8)
            //      ^^^^ UInt8
            }
            "#
        )
    }

    @TestCase
    func localGenericRecursionAndInferredReturns() {
        checkInference(
            #"
            package m
            func f(): Unit {
                func recurse<T>(x: T): T { recurse(x) }
            //       ^^^^^^^ (T) -> T
            //                  ^ T
                func id<T>(x: T) { x }
            //       ^^ (T) -> T
            //             ^ T
                let byte = id(1u8)
            //      ^^^^ UInt8
                let flag = recurse(true)
            //      ^^^^ Bool
            }
            "#
        )
    }

    @TestCase
    func localGenericFunction() {
        checkInference(
            #"
            package m
            func f(): Unit {
                func id<T>(x: T): T {
            //       ^^ (T) -> T
            //             ^ T
                    let y = x
            //          ^ T
                    y
                }
                let a = id(1u8)
            //      ^ UInt8
                let b = id<String>("s")
            //      ^ String
                let c = id(1i16)
            //      ^ Int16
                let callable = id<Bool>
            //      ^^^^^^^^ (Bool) -> Bool
            }
            "#
        )
    }

    @TestCase
    func localGenericBoundsAndCapturedOuterParameters() {
        checkInference(
            #"
            package m
            interface Value<T> where T <: ToString { func get(): T }
            class ByteValue <: Value<UInt8> { public func get(): UInt8 { 1u8 } }
            func f<A>(outer: A): Unit {
            //        ^^^^^ A
                func extract<T, U>(x: T): U where T <: Value<U> {
            //       ^^^^^^^ (T) -> U
            //                     ^ T
                    let got = x.get()
            //          ^^^ U
                    let rendered = got.toString()
            //          ^^^^^^^^ String
                    got
                }
                let byte = extract<ByteValue, UInt8>(ByteValue())
            //      ^^^^ UInt8
                func keep<T>(x: T): (A, T) {
            //       ^^^^ (T) -> (A, T)
            //               ^ T
                    (outer, x)
                }
                let both = keep(1u8)
            //      ^^^^ (A, UInt8)
            }
            "#
        )
    }

    @TestCase
    func nestedLocalGenericFunctionsKeepTheirOwnParameters() {
        checkInference(
            #"
            package m
            func f(): Unit {
                func outer<T>(x: T): (T, UInt8) {
            //       ^^^^^ (T) -> (T, UInt8)
            //                ^ T
                    func inner<T>(y: T) {
            //           ^^^^^ (T) -> (T, T)
            //                    ^ T
                        (x, y)
                    }
                    let pair = inner(1u8)
            //          ^^^^ (T, UInt8)
                    pair
                }
                let pair = outer(true)
            //      ^^^^ (Bool, UInt8)
            }
            "#
        )
    }

    @TestCase
    func aLiteralIsOfItsSuffixElseOfTheTypeExpectedElseInt64OrFloat64() {
        checkInference(
            #"
            package m
            func f(): Unit {
                let a = 1
            //      ^ Int64
                let b = 1.0
            //      ^ Float64
                let c: Int8 = 1
            //      ^ Int8
                let d = 1u8
            //      ^ UInt8
                let e = 0x10i16
            //      ^ Int16
                let g = 1.5f32
            //      ^ Float32
                let h = b'a'
            //      ^ UInt8
                let i = r'a'
            //      ^ Rune
                let j = true
            //      ^ Bool
                let k = "s${a}"
            //      ^ String
                let l = ()
            //      ^ Unit
                let m: ?UInt8 = 1
            //      ^ Option<UInt8>
                let n: Float32 = 1.0
            //      ^ Float32
            }
            "#
        )
    }

    @TestCase
    func anIntegerLiteralIsNoFloat() {
        checkInference(
            #"
            package m
            func f(): Unit {
                // cjc: cannot convert an integer literal to type 'Float64'
                let a: Float64 = 1
            //      ^ Float64
            }
            "#
        )
    }

    @TestCase
    func anOperatorOfTheLanguageTakesALiteralToTheTypeOfItsOtherSide() {
        checkInference(
            #"
            package m
            func f(a: Int64, c: Int8, g: Bool): Unit {
            //     ^ Int64
            //               ^ Int8
            //                        ^ Bool
                let q = 1 + 2
            //      ^ Int64
                let r = c + 1
            //      ^ Int8
                let s = 1 + c
            //      ^ Int8
                let t = a < 2
            //      ^ Bool
                let u = !g
            //      ^ Bool
                let v = -c
            //      ^ Int8
                let w = a is Int64
            //      ^ Bool
                let x = a as Int8
            //      ^ Option<Int8>
                let y = Int8(a)
            //      ^ Int8
                let z = g && a > 0
            //      ^ Bool
                let p = 2 ** 3
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func tuplesArraysAndRanges() {
        checkInference(
            #"
            package m
            func f(n: UInt8): Unit {
            //     ^ UInt8
                let a = (1, "a")
            //      ^ (Int64, String)
                let b = [1, 2]
            //      ^ Array<Int64>
                let c: Array<UInt8> = [1, 2]
            //      ^ Array<UInt8>
                let d = 0..10
            //      ^ Range<Int64>
                let e = 0..n
            //      ^ Range<UInt8>
                let g = (1, "s")[1]
            //      ^ String
                let h: (Int8, Float32) = (1, 2.0)
            //      ^ (Int8, Float32)
            }
            "#
        )
    }

    @TestCase
    func aVArrayLiteralSelectsTheOverloadWithTheMatchingLength() {
        // A failed candidate's size diagnostic must be rolled back with its inferred types.
        checkInference(
            #"
            package m
            func choose(a: VArray<Int8, $1>): Int8 { 1 }
            //          ^ VArray<Int8, $1>
            func choose(a: VArray<Int8, $2>): Int64 { 2 }
            //          ^ VArray<Int8, $2>
            func test(): Unit {
                let result = choose([1, 2])
            //      ^^^^^^ Int64
            }
            "#
        )
    }

    @TestCase
    func theBranchesOfAnIfOrAMatchAreJoined() {
        checkInference(
            #"
            package m
            open class Base {}
            class A <: Base {}
            class B <: Base {}
            func f(c: Bool, o: ?Int64): Unit {
            //     ^ Bool
            //              ^ Option<Int64>
                let a = if (c) { 1 } else { 2 }
            //      ^ Int64
                let b = if (c) { 1 }
            //      ^ Unit
                let d = if (c) { A() } else { B() }
            //      ^ Base
                let e = if (c) { 1 } else { return }
            //      ^ Int64
                let g = match (o) {
            //      ^ Int64
                    case Some(v) => v
            //                ^ Int64
                    case None => 0
                }
                let h = match {
            //      ^ Int64
                    case c => 1
                    case _ => 2
                }
                let i = try { 1 } catch (_: Exception) { 2 }
            //      ^ Int64
                let j: ?Int64 = if (c) { 1 } else { None }
            //      ^ Option<Int64>
                let k: Base = if (c) { A() } else { B() }
            //      ^ Base
            }
            "#
        )
    }

    @TestCase
    func branchesOfNoOneLeastCommonSupertypeAreAnError() {
        checkInference(
            #"
            package m
            interface I {}
            class C <: I {}
            class D <: I {}
            func f(c: Bool): Unit {
            //     ^ Bool
                // cjc: types Class-C and Class-D of the two branches of this 'if' expression mismatch
                let a = if (c) { C() } else { D() }
            //      ^ {unknown}
                // cjc: types Int64 and UInt8 of the two branches of this 'if' expression mismatch
                let b = if (c) { 1 } else { 2u8 }
            //      ^ {unknown}
                // cjc: inconsistent element type for array literal
                let d = [1, 2u8]
            //      ^ Array<{unknown}>
            }
            "#
        )
    }

    @TestCase
    func aCycleOfSupertypesGrowingTheirArgumentsEnds() {
        checkInference(
            #"
            package m
            // cjc: inheritance cycle detected: 'A->B->A'
            open class A<T> <: B<A<T>> {}
            open class B<T> <: A<B<T>> {}
            func f(c: Bool, a: A<Int64>, b: B<Int64>): Unit {
            //     ^ Bool
            //              ^ A<Int64>
            //                           ^ B<Int64>
                let x = if (c) { a } else { b }
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func whatJumpsIsNothingAndALoopOrAnAssignmentUnit() {
        checkInference(
            #"
            package m
            func f(c: Bool): Unit {
            //     ^ Bool
                var n = 0
            //      ^ Int64
                let a = while (c) {}
            //      ^ Unit
                let b = (n = 2)
            //      ^ Unit
                let d = throw Exception()
            //      ^ Nothing
                let e = do { n++ } while (c)
            //      ^ Unit
            }
            "#
        )
    }

    @TestCase
    func aTypeNotWrittenIsInferredFromTheBody() {
        checkInference(
            #"
            package m
            func noRet() { 1 }
            //   ^^^^^ Int64
            func noRetUnit() { let x = 1 }
            //   ^^^^^^^^^ Unit
            //                     ^ Int64
            func returns(c: Bool) {
            //   ^^^^^^^ Int64
            //           ^ Bool
                if (c) {
                    return 1
                }
                2
            }
            func onlyReturns() { return "s" }
            //   ^^^^^^^^^^^ String
            let global = noRet()
            //  ^^^^^^ Int64
            var later = returns(true)
            //  ^^^^^ Int64
            func f(): Unit {
                let a = noRet()
            //      ^ Int64
                let b = global
            //      ^ Int64
                let c = noRetUnit()
            //      ^ Unit
                func inner() { 1.0 }
            //       ^^^^^ () -> Float64
                let d = inner()
            //      ^ Float64
            }
            "#
        )
    }

    @TestCase
    func aFunctionCallingItselfOfNoReturnTypeIsAnError() {
        checkInference(
            #"
            package m
            // cjc: unable to infer return type, please add type annotation (twice: here and at the call)
            func rec(n: Int64) { if (n == 0) { 0 } else { rec(n - 1) } }
            //   ^^^ {unknown}
            //       ^ Int64
            // cjc: the same, at `ping` and at its call in `pong`
            func ping() { pong() }
            //   ^^^^ {unknown}
            func pong() { ping() }
            //   ^^^^ {unknown}
            func f(): Unit {
                let a = rec(1)
            //      ^ {unknown}
                let b = ping()
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func aMemberOfAValueIsLookedUpFromItsType() {
        checkInference(
            #"
            package m
            import std.collection.*
            open class Base {
                public func me(): This { this }
                public var count = 0
            //             ^^^^^ Int64
            }
            class A <: Base {
                func sup() { super.count }
            //       ^^^ Int64
                func self() { this }
            //       ^^^^ A
            }
            struct P {
                let x = 1
            //      ^ Int64
                func me() { this }
            //       ^^ P
            }
            class K {
                prop p: Int64 {
                    get() { 1 }
                }
            }
            func f(list: ArrayList<Int64>): Unit {
            //     ^^^^ ArrayList<Int64>
                let a = A().me()
            //      ^ A
                let b = A().sup()
            //      ^ Int64
                let c = A().self()
            //      ^ A
                let d = P().x
            //      ^ Int64
                let e = P().me()
            //      ^ P
                let g = K().p
            //      ^ Int64
                let h = list.size
            //      ^ Int64
                let i = list.get(0)
            //      ^ Option<Int64>
                let j = A().count
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func aMemberOfAGenericTypeIsSeenWithItsArguments() {
        checkInference(
            #"
            package m
            open class Box<T> {
                public Box(public let value: T) {}
            //                        ^^^^^ T
                public func get(): T { value }
            }
            class IntBoxes <: Box<Array<Int64>> {
                init() { super([]) }
                func first() { value }
            //       ^^^^^ Array<Int64>
            }
            extend<T> Box<T> {
                public func pair(): (T, T) { (value, value) }
            }
            extend Box<Int64> {
                public func plusOne(): Int64 { value + 1 }
            }
            func f(ib: IntBoxes, bi: Box<Int64>): Unit {
            //     ^^ IntBoxes
            //                   ^^ Box<Int64>
                let a = ib.get()
            //      ^ Array<Int64>
                let b = ib.pair()
            //      ^ (Array<Int64>, Array<Int64>)
                let c = bi.plusOne()
            //      ^ Int64
                let d = ib.value
            //      ^ Array<Int64>
                let e = Box<String>("s").get()
            //      ^ String
                let g = bi.pair()
            //      ^ (Int64, Int64)
            }
            "#
        )
    }

    @TestCase
    func anExtendOfAnotherInstanceIsNotTheValuesMember() {
        checkInference(
            #"
            package m
            class Box<T> {}
            extend Box<Int64> {
                func only(): Int64 { 1 }
            }
            func f(b: Box<String>): Unit {
            //     ^ Box<String>
                // cjc: 'only' is not a member of class 'Box<String>'
                let a = b.only()
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func anInterfaceAnExtendOfAnotherInstanceAddsIsNotTheValues() {
        checkInference(
            #"
            package m
            interface I {
                func hello(): Int64 { 1 }
                operator func -(): Int64 { 2 }
            }
            class Box<T> {}
            extend Box<Int64> <: I {}
            func f(i: Box<Int64>, s: Box<String>): Unit {
            //     ^ Box<Int64>
            //                    ^ Box<String>
                let a = i.hello()
            //      ^ Int64
                let b = -i
            //      ^ Int64
                // cjc: 'hello' is not a member of class 'Box<Struct-String>'
                let c = s.hello()
            //      ^ {unknown}
                // cjc: invalid unary operator '-' on type 'Class-Box<Struct-String>'
                let d = -s
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func aMemberOfATypeOfTheLanguageIsItsExtends() {
        checkInference(
            #"
            package m
            extend Int64 {
                func twice() { this * 2 }
            //       ^^^^^ Int64
            }
            func f(): Unit {
                let a = 3.twice()
            //      ^ Int64
                let b = Int64.Max
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func anExtendOfAnAliasExtendsTheTypeItExpandsTo() {
        // compiled with cjc 1.3.0-alpha.20261002
        checkInference(
            #"
            package m
            type Small = Int16
            extend Small {
                func twice(): Int16 { this * 2 }
            }
            class Box<T> {
                let v: T
                init(v: T) { this.v = v }
            //       ^ T
            }
            type IntBox = Box<Int64>
            extend IntBox {
                func get(): Int64 { v }
            }
            type Same<T> = Box<T>
            extend<T> Same<T> {
                func back(): T { v }
            }
            func f(b: UInt8, n: Int16, i: Box<Int64>, s: Box<String>): Unit {
            //     ^ UInt8
            //               ^ Int16
            //                         ^ Box<Int64>
            //                                        ^ Box<String>
                let up = b.isAsciiUpperCase()
            //      ^^ Bool
                let t = n.twice()
            //      ^ Int16
                let x = i.get()
            //      ^ Int64
                let y = s.back()
            //      ^ String
                // cjc: 'get' is not a member of class 'Box<Struct-String>'
                let z = s.get()
            //      ^ {unknown}
                let m = Byte.Max
            //      ^ UInt8
            }
            "#
        )
    }

    @TestCase
    func aLambdaTakesItsParametersFromTheFunctionTypeExpected() {
        checkInference(
            #"
            package m
            func takes(f: (Int64, String) -> Bool): Unit {}
            //         ^ (Int64, String) -> Bool
            func f(): Unit {
                let a = {x: Int64 => x + 1}
            //      ^ (Int64) -> Int64
            //           ^ Int64
                let b: (Int64) -> Int64 = {x => x}
            //      ^ (Int64) -> Int64
            //                             ^ Int64
                let c = { => 1 }
            //      ^ () -> Int64
                let d = {x: Int64 => if (x > 0) { return 1 }; 2}
            //      ^ (Int64) -> Int64
            //           ^ Int64
                takes({p, q => p > 0 && q.size > 0})
            //         ^ Int64
            //            ^ String
                let e = spawn { 1 }
            //      ^ Future<Int64>
            }
            "#
        )
    }

    @TestCase
    func aLambdaTakesItsParametersFromAnOptionalFunctionType() {
        checkInference(
            #"
            package m
            class S {
                public var f: ?(Int64) -> Int64 = None
                public var g: (Int64) -> Int64 = {x: Int64 => x}
            //                                    ^ Int64
            }
            func takes(f: ?(Int64, String) -> Bool): Unit {}
            //         ^ Option<(Int64, String) -> Bool>
            func returns(): ?(Int64) -> Int64 { {r => r} }
            //                                   ^ Int64
            func t(s: S): Unit {
            //     ^ S
                let a: ?(Int64) -> Int64 = {x => x}
            //      ^ Option<(Int64) -> Int64>
            //                              ^ Int64
                var b: ?(Int64) -> Int64 = None
            //      ^ Option<(Int64) -> Int64>
                b = {y => y}
            //       ^ Int64
                s.f = {z => z}
            //         ^ Int64
                s.g = {w => w}
            //         ^ Int64
                takes({p, q => p > 0 && q.size > 0})
            //         ^ Int64
            //            ^ String
                let nested: ??(Int64) -> Int64 = {n => n}
            //      ^^^^^^ Option<Option<(Int64) -> Int64>>
            //                                    ^ Int64
                let cfunc: ?CFunc<(Int32) -> Int32> = {c => c}
            //      ^^^^^ Option<CFunc<(Int32) -> Int32>>
            //                                         ^ Int32
                let unit: ?(Int64) -> Unit = {u => u + 1}
            //      ^^^^ Option<(Int64) -> Unit>
            //                                ^ Int64
            }
            "#
        )
    }

    @TestCase
    func aPatternBindsThePartsOfTheTypeItMatches() {
        checkInference(
            #"
            package m
            enum E { | A(Int64) | B }
            func f(arr: Array<String>, o: ?Int64, e: E): Unit {
            //     ^^^ Array<String>
            //                         ^ Option<Int64>
            //                                    ^ E
                for (s in arr) {}
            //       ^ String
                for (i in 0..10) {}
            //       ^ Int64
                for ((y, z) in [(1, true)]) {}
            //        ^ Int64
            //           ^ Bool
                if (let Some(v) <- o) {}
            //               ^ Int64
                let (y1, y2) = (1, "a")
            //       ^^ Int64
            //           ^^ String
                match (e) {
                    case A(n) => ()
            //             ^ Int64
                    case B => ()
                }
                match (o) {
                    case Some(w) => ()
            //                ^ Int64
                    case None => ()
                }
                try {
                    ()
                } catch (x: Exception) {
            //           ^ Exception
                    ()
                }
            }
            "#
        )
    }

    @TestCase
    func aConstructorIsOfItsTypeItsArgumentsWrittenOrExpected() {
        checkInference(
            #"
            package m
            enum E { | A(Int64) | B }
            class G<T> {}
            func f(): Unit {
                let a = E.A(1)
            //      ^ E
                let b = E.B
            //      ^ E
                let c: ?Int64 = None
            //      ^ Option<Int64>
                let d: Option<Int64> = Some(1)
            //      ^ Option<Int64>
                let e = G<Int64>()
            //      ^ G<Int64>
                let g: G<String> = G()
            //      ^ G<String>
            }
            "#
        )
    }

    @TestCase
    func aSetterTakesItsPropertysType() {
        checkInference(
            #"
            package m
            class K {
                mut prop q: String {
                    get() { "" }
                    set(v) {}
            //          ^ String
                }
            }
            "#
        )
    }

    @TestCase
    func aTypeArgumentNotWrittenIsTheJoinOfWhatIsPassed() {
        checkInference(
            #"
            package m
            open class Base {}
            class D1 <: Base {}
            class D2 <: Base {}
            class Box<T> {
                public Box(public let value: T) {}
            //                        ^^^^^ T
            }
            func gen<T>(a: T): T { a }
            //          ^ T
            func pair<T>(a: T, b: T): T { a }
            //           ^ T
            //                 ^ T
            func f(): Unit {
                let a = Box(1)
            //      ^ Box<Int64>
                let b = gen("s")
            //      ^ String
                let c = gen<Int8>(1)
            //      ^ Int8
                let d = Some(D1())
            //      ^ Option<D1>
                let e = pair(D1(), D2())
            //      ^ Base
                let g = pair(Box(D1()), Box(D2()))
            //      ^ Object
                let h = pair(D1(), Box(1))
            //      ^ Object
                let i = Box(Box(1))
            //      ^ Box<Box<Int64>>
                let k = Box(1).value
            //      ^ Int64
                let j = gen({x: Int64 => x})
            //      ^ (Int64) -> Int64
            //               ^ Int64
            }
            "#
        )
    }

    @TestCase
    func aLiteralPassedTakesTheTypeOfAnotherArgumentOrOfTheTypeExpected() {
        checkInference(
            #"
            package m
            class Box<T> {
                public Box(public let value: T) {}
            //                        ^^^^^ T
            }
            func gen<T>(a: T): T { a }
            //          ^ T
            func pair<T>(a: T, b: T): T { a }
            //           ^ T
            //                 ^ T
            func f(): Unit {
                let a = pair(1, 2u8)
            //      ^ UInt8
                let b = pair(-1, 2i16)
            //      ^ Int16
                let c = pair(1.0, 2.0f32)
            //      ^ Float32
                let d: Int8 = gen(1)
            //      ^ Int8
                let e: ?Int64 = gen(1)
            //      ^ Option<Int64>
                let g: Box<Int16> = Box(1)
            //      ^ Box<Int16>
                let h = gen(1)
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func aTypeArgumentIsTheTypeExpectedOrABoundWhenNothingIsPassed() {
        checkInference(
            #"
            package m
            open class Base {}
            class D1 <: Base {}
            class Box<T> {
                public Box(public let value: T) {}
            //                        ^^^^^ T
            }
            func none<T>(): Option<T> { None }
            func mk<T>(): Array<T> { [] }
            func mkb<T>(): Option<T> where T <: Base { None }
            func idb<T>(x: T): T where T <: Base { x }
            //          ^ T
            func gen<T>(a: T): T { a }
            //          ^ T
            func f(): Unit {
                let a: Array<Int64> = mk()
            //      ^ Array<Int64>
                let b: Option<String> = none()
            //      ^ Option<String>
                let c = mkb()
            //      ^ Option<Base>
                let d = idb(D1())
            //      ^ D1
                let e: Box<Base> = Box(D1())
            //      ^ Box<Base>
                let g: Base = gen(D1())
            //      ^ Base
            }
            "#
        )
    }

    @TestCase
    func aValueIsBoxedIntoTheOptionOfAParameter() {
        checkInference(
            #"
            package m
            open class Base {}
            class D1 <: Base {}
            func takeOpt<T>(o: ?T): T { o.getOrThrow() }
            //              ^ Option<T>
            func pair<T>(a: T, b: T): T { a }
            //           ^ T
            //                 ^ T
            func f(): Unit {
                let a = takeOpt(1)
            //      ^ Int64
                let b = takeOpt(Some(D1()))
            //      ^ D1
                let c = takeOpt(D1())
            //      ^ D1
                let d = pair(Some(1), None)
            //      ^ Option<Int64>
            }
            "#
        )
    }

    @TestCase
    func aLambdaWaitsForTheTypesOfItsParameters() {
        checkInference(
            #"
            package m
            class Box<T> {
                public Box(public let value: T) {}
            //                        ^^^^^ T
                public func map<R>(g: (T) -> R): Box<R> { Box(g(value)) }
            //                     ^ (T) -> R
            }
            func apply<T, R>(x: T, g: (T) -> R): R { g(x) }
            //               ^ T
            //                     ^ (T) -> R
            func first<T>(g: (T) -> Int64, x: T): Int64 { g(x) }
            //            ^ (T) -> Int64
            //                             ^ T
            func f(): Unit {
                let a = apply(1, {x => x.toString()})
            //      ^ String
            //                    ^ Int64
                let b = first({y => y + 1}, 2)
            //      ^ Int64
            //                 ^ Int64
                let c = Box(1).map({z => z > 0})
            //      ^ Box<Bool>
            //                      ^ Int64
                let d = apply("s", {w: String => w.size})
            //      ^ Int64
            //                      ^ String
            }
            "#
        )
    }

    @TestCase
    func anArgumentOfNoTypeAloneIsCheckedAgainstWhatTheOthersSolved() {
        checkInference(
            #"
            package m
            func none<T>(): Option<T> { None }
            func pair<T>(a: T, b: T): T { a }
            //           ^ T
            //                 ^ T
            func f(): Unit {
                let a = pair(none(), Some(1))
            //      ^ Option<Int64>
                let b = pair(None, Some("s"))
            //      ^ Option<String>
            }
            "#
        )
    }

    @TestCase
    func aTypeArgumentIsSolvedThroughTuplesSelfBoundsAndOtherParameters() {
        checkInference(
            #"
            package m
            open class Base {}
            class D1 <: Base {}
            func gen<T>(a: T): T { a }
            //          ^ T
            func fstOf<A, B>(p: (A, B)): A { p[0] }
            //               ^ (A, B)
            func maxOf<T>(a: T, b: T): T where T <: Comparable<T> { if (a > b) { a } else { b } }
            //            ^ T
            //                  ^ T
            func tag<T>(x: T, name: String): T { x }
            //          ^ T
            //                ^^^^ String
            func named<T>(x: T, n!: Int64): T { x }
            //            ^ T
            //                  ^ Int64
            func f(): Unit {
                let a = fstOf((1, "s"))
            //      ^ Int64
                let b = maxOf(1, 2)
            //      ^ Int64
                let c = maxOf("a", "b")
            //      ^ String
                let d = tag(1, "a")
            //      ^ Int64
                let e = named(1, n: 2)
            //      ^ Int64
                let g = gen(0x1p3)
            //      ^ Float64
                let h: ?Base = gen(D1())
            //      ^ Option<Base>
                // `Nothing`: cjc compiles `let _: Int64 = i`
                let i = gen(throw Exception())
            //      ^ Nothing
            }
            "#
        )
    }

    @TestCase
    func whatWaitsIsCheckedOnlyOnceItsParameterIsKnown() {
        checkInference(
            #"
            package m
            func none<T>(): Option<T> { None }
            func pair<T>(a: T, b: T): T { a }
            //           ^ T
            //                 ^ T
            func lam<T>(g: (T) -> Unit): Unit {}
            //          ^ (T) -> Unit
            func pick<T, R>(a: Option<T>, b: T, g: (T) -> R): R { g(b) }
            //              ^ Option<T>
            //                            ^ T
            //                                  ^ (T) -> R
            func f(): Unit {
                let a = pick(None, 1, {x => x.toString()})
            //      ^ String
            //                         ^ Int64
                // cjc: unable to infer generic argument of this function
                lam(
                    // cjc: parameters of this lambda expression must have type annotations
                    {y => ()})
            //       ^ {unknown}
                // cjc: unable to infer generic argument of this function
                let b = pair(none(), none())
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func aRecursiveCallSolvesItsTypeParameterAsItself() {
        checkInference(
            #"
            package m
            func rec<T>(x: T): T {
            //          ^ T
                let y = rec(x)
            //      ^ T
                y
            }
            "#
        )
    }

    @TestCase
    func whatNothingTellsOrNoTypeMeetsIsAnError() {
        checkInference(
            #"
            package m
            import std.collection.ArrayList
            func none<T>(): Option<T> { None }
            func pair<T>(a: T, b: T): T { a }
            //           ^ T
            //                 ^ T
            func f(): Unit {
                // cjc: unable to infer generic argument of this function
                let a = none()
            //      ^ Option<{unknown}>
                // cjc: unable to infer generic argument of this function
                let b = ArrayList()
            //      ^ ArrayList<{unknown}>
                b.add(1)
                // cjc: unable to infer generic argument of this function
                let c = pair(1, "s")
            //      ^ {unknown}
                // cjc: unable to infer generic argument of this function
                let d = pair(1, 2.0)
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func aCallTakesTheOverloadItsArgumentsFit() {
        // N115
        checkInference(
            #"
            package m
            func f(x: Int64): Int64 { x }
            //     ^ Int64
            func f(x: String): String { x }
            //     ^ String
            func f(x: Int64, y: Int64): Bool { true }
            //     ^ Int64
            //               ^ Int64
            func o(x: ?Int64): Int64 { 1 }
            //     ^ Option<Int64>
            func o(x: String): String { "" }
            //     ^ String
            func z<T>(a: T, b: T): T { a }
            //        ^ T
            //              ^ T
            func z(a: Int64, b: String): Bool { true }
            //     ^ Int64
            //               ^ String
            func test(): Unit {
                let a = f(1)
            //      ^ Int64
                let b = f("s")
            //      ^ String
                let c = f(1, 2)
            //      ^ Bool
                let d = o(1)
            //      ^ Int64
                // the generic one's `T` is no type both are
                let e = z(1, "s")
            //      ^ Bool
            }
            "#
        )
    }

    @TestCase
    func ofSeveralThatFitTheMostSpecificIsTaken() {
        // N119
        checkInference(
            #"
            package m
            open class Base {}
            class D <: Base {}
            func g(x: Base): Int64 { 1 }
            //     ^ Base
            func g(x: D): String { "" }
            //     ^ D
            func n(x: Int8): Int8 { x }
            //     ^ Int8
            func n(x: Int64): Int64 { x }
            //     ^ Int64
            func r(x: Float32): Float32 { x }
            //     ^ Float32
            func r(x: Float64): Float64 { x }
            //     ^ Float64
            func q<T>(x: T): String { "" }
            //        ^ T
            func q(x: Int64): Int64 { x }
            //     ^ Int64
            func test(): Unit {
                let a = g(D())
            //      ^ String
                let b = g(Base())
            //      ^ Int64
                let c = n(1)
            //      ^ Int64
                let d = n(1i8)
            //      ^ Int8
                let e = r(1.0)
            //      ^ Float64
                let f = q(1)
            //      ^ Int64
                let h = q("s")
            //      ^ String
            }
            "#
        )
    }

    @TestCase
    func theNearestLevelWhereAnOverloadFitsDecides() {
        // N117: a local, the members, the package, the imported
        checkInference(
            #"
            package m
            func f(x: Int64): Int64 { x }
            //     ^ Int64
            func g(x: Int64): Int64 { x }
            //     ^ Int64
            func println(x: Int8): Int8 { x }
            //           ^ Int8
            open class A { public func m(x: Int64): Int64 { x } }
            //                           ^ Int64
            class B <: A {
                public func m(x: Int8): Int8 { x }
            //                ^ Int8
                func f(x: Int8): Int8 { x }
            //         ^ Int8
                func g(x: String): String { x }
            //         ^ String
                func test(): Unit {
                    let a = f(1)
            //          ^ Int8
                    let b = g(1)
            //          ^ Int64
                    // the members of a type and of its supertypes are one level
                    let c = this.m(1)
            //          ^ Int64
                    let d = println(1)
            //          ^ Int8
                    let p = println("s")
            //          ^ Unit
                    func f(x: Int16): Int16 { x }
            //           ^ (Int16) -> Int16
            //             ^ Int16
                    let e = f(1)
            //          ^ Int16
                }
            }
            "#
        )
    }

    @TestCase
    func overloadsNoneOfWhichIsMostSpecificAreAmbiguous() {
        // N120
        checkInference(
            #"
            package m
            open class Base {}
            interface I {}
            class D <: Base & I {}
            func f(x: Base): Int64 { 1 }
            //     ^ Base
            func f(x: I): String { "" }
            //     ^ I
            func g(x: Int8): Int8 { x }
            //     ^ Int8
            func g(x: Int16): Int16 { x }
            //     ^ Int16
            func h(a: (Int64) -> Int64): Int64 { 1 }
            //     ^ (Int64) -> Int64
            func h(a: (String) -> String): String { "" }
            //     ^ (String) -> String
            func test(): Unit {
                // cjc: ambiguous match for function call 'f'
                let a = f(D())
            //      ^ {unknown}
                // cjc: ambiguous match for function call 'g'
                let b = g(1)
            //      ^ {unknown}
                // cjc: ambiguous match for function call 'h'
                let c = h({x => x})
            //      ^ {unknown}
            //             ^ {unknown}
                let d = h({x: Int64 => x})
            //      ^ Int64
            //             ^ Int64
                // cjc: cannot convert an integer literal to type 'Class-Base'
                let e = f(1)
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func anOverloadedFunctionPassedToOverloadsFitsOnlyThoseOfAParameterOneOfItTakes() {
        checkInference(
            #"
            package m
            func h(a: Int64): Int64 { a }
            //     ^ Int64
            func h(a: String): String { a }
            //     ^ String
            func app2(f: (Rune) -> Rune): Rune { f(r'a') }
            //        ^ (Rune) -> Rune
            func app2(f: (String) -> String): String { f("") }
            //        ^ (String) -> String
            func app3(f: (Int64) -> Int64): Int64 { 1 }
            //        ^ (Int64) -> Int64
            func app3(f: (String) -> String): String { "" }
            //        ^ (String) -> String
            func app3(f: (Rune) -> Rune): Rune { r'a' }
            //        ^ (Rune) -> Rune
            func pair(f: (Int64) -> Int64, g: (String) -> String): Int64 { 1 }
            //        ^ (Int64) -> Int64
            //                             ^ (String) -> String
            func pair(f: (String) -> String, g: (String) -> String): String { "" }
            //        ^ (String) -> String
            //                               ^ (String) -> String
            func one(f: (Rune) -> Rune): Rune { r'a' }
            //       ^ (Rune) -> Rune
            func mix(f: (Int64) -> Int64, x: String): Int64 { 1 }
            //       ^ (Int64) -> Int64
            //                            ^ String
            func mix(f: (String) -> String, x: Int64): String { "" }
            //       ^ (String) -> String
            //                              ^ Int64
            func test(): Unit {
                let a = app2(h)
            //      ^ String
                // cjc: ambiguous match for function call 'app3'
                let b = app3(h)
            //      ^ {unknown}
                // cjc: ambiguous match for function call 'pair'
                let p = pair(h, h)
            //      ^ {unknown}
                // cjc: no matching function declaration for function reference 'h'
                let o = one(h)
            //      ^ Rune
                let m = mix(h, 1)
            //      ^ String
            }
            "#
        )
    }

    @TestCase
    func aGenericCandidateIsSolvedOnceForEachOverloadOfAnArgument() {
        checkInference(
            #"
            package m
            func h(a: Int64): Int64 { a }
            //     ^ Int64
            func h(a: String): String { a }
            //     ^ String
            func s(a: String): String { a }
            //     ^ String
            func j(a: String): String { a }
            //     ^ String
            func j(a: Rune): Rune { a }
            //     ^ Rune
            func k(a: Int64): Int64 { a }
            //     ^ Int64
            func k(a: Any): Any { a }
            //     ^ Any
            func gen1<T>(f: (T) -> T): Int64 { 1 }
            //           ^ (T) -> T
            func gen<T>(f: (T) -> T, x: T): T { x }
            //          ^ (T) -> T
            //                       ^ T
            func ret<T>(f: (T) -> T): T { throw Exception() }
            //          ^ (T) -> T
            func two<T>(f: (T) -> T, g: (T) -> T): T { throw Exception() }
            //          ^ (T) -> T
            //                       ^ (T) -> T
            func mixed(f: (String) -> String): String { "" }
            //         ^ (String) -> String
            func mixed<T>(f: (T) -> T, n: Int64): T { throw Exception() }
            //            ^ (T) -> T
            //                         ^ Int64
            func test(): Unit {
                let a = gen(h, 1)
            //      ^ Int64
                let b = gen(h, "s")
            //      ^ String
                let c = two(h, s)
            //      ^ String
                // of each combination of the two arguments' overloads, one solves
                let cj = two(h, j)
            //      ^^ String
                // cjc: ambiguous arguments type in call expression
                let ch = two(h, h)
            //      ^^ {unknown}
                let d = ret<String>(h)
            //      ^ String
                let e = mixed(h)
            //      ^ String
                // cjc: ambiguous arguments type in call expression
                let f = mixed(h, 1)
            //      ^ {unknown}
                // cjc: ambiguous arguments type in call expression, the more specific not taken
                let g = ret(k)
            //      ^ {unknown}
                // cjc: ambiguous arguments type in call expression
                let i = gen1(h)
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func anOverloadedCallInAnArgumentIsTakenForEachCandidateTried() {
        // N115 nested: the inner call's overload by the type the outer candidate expects
        checkInference(
            #"
            package m
            func p(x: Int64, y: String): Int64 { 1 }
            //     ^ Int64
            //               ^ String
            func p(x: String, y: String): String { "" }
            //     ^ String
            //                ^ String
            func k(x: String): Int64 { 1 }
            //     ^ String
            func k(x: Int64): String { "" }
            //     ^ Int64
            func h(x: Int64): Int64 { x }
            //     ^ Int64
            func h(x: Int32): String { "" }
            //     ^ Int32
            func test(): Unit {
                let s = "a"
            //      ^ String
                let n = 1
            //      ^ Int64
                let a = p(k(s), s)
            //      ^ Int64
                let b = p(k(n), s)
            //      ^ String
                let c: String = p(h(1), s)
            //      ^ String
                // cjc: ambiguous match for function call 'p'
                let d = p(h(1), s)
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func aLambdaFitsAFunctionReturningUnitWhateverItsBlockIs() {
        // N118
        checkInference(
            #"
            package m
            func k(h: () -> Unit): Int64 { 1 }
            //     ^ () -> Unit
            func k(h: () -> Bool): String { "" }
            //     ^ () -> Bool
            func test(): Unit {
                // `**=` of an integer takes a `UInt64`
                let a = k({ => var y = 2; y **= 2u64 })
            //      ^ Int64
            //                     ^ Int64
                let b = k({ => 1 })
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func tuplesAreCovariantAndFunctionsContravariantInTheirParameters() {
        // N116
        checkInference(
            #"
            package m
            open class Base {}
            class D <: Base {}
            func t(x: (Base, Int64)): Int64 { 1 }
            //     ^ (Base, Int64)
            func t(x: String): String { "" }
            //     ^ String
            func w(h: (D) -> Base): Int64 { 1 }
            //     ^ (D) -> Base
            func w(h: String): String { "" }
            //     ^ String
            func test(): Unit {
                let p = (D(), 1)
            //      ^ (D, Int64)
                let a = t(p)
            //      ^ Int64
                let hb = { x: Base => D() }
            //      ^^ (Base) -> D
            //             ^ Base
                let b = w(hb)
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func whatACandidateTriedWritesIsUndoneAndInferredAgainForTheOneTaken() {
        // A27: a member, a call of overloads and an argument of one type in the candidates tried
        checkInference(
            #"
            package m
            class Box {
                let n = 1
            //      ^ Int64
                func get(): Int64 { 1 }
            }
            class P {
                P(let p: Int64) {}
            //        ^ Int64
                let q = 2
            //      ^ Int64
                func f(x: Int64): Int64 { x }
            //         ^ Int64
                func f(x: String): String { x }
            //         ^ String
                func run(): Unit {
                    let a = f(p)
            //          ^ Int64
                    let b = f(q)
            //          ^ Int64
                }
            }
            let gv = 1
            //  ^^ Int64
            func f(x: Int64): Int64 { x }
            //     ^ Int64
            func f(x: String): String { x }
            //     ^ String
            func n2(x: Bool, y: Int8): Int8 { y }
            //      ^ Bool
            //               ^ Int8
            func n2(x: Bool, y: Int64): Int64 { y }
            //      ^ Bool
            //               ^ Int64
            func test(b: Box): Unit {
            //        ^ Box
                let a = f(b.get())
            //      ^ Int64
                let d = f(f(1))
            //      ^ Int64
                let e = f(gv)
            //      ^ Int64
                let g = f(b.n)
            //      ^ Int64
                let y = n2(true, 1)
            //      ^ Int64
                let s: String = "x" * 3
            //      ^ String
            }
            "#
        )
    }

    @TestCase
    func theBranchesOfALambdaReturningUnitAreOfAnyType() {
        // N118
        checkInference(
            #"
            package m
            func k(h: () -> Unit): Int64 { 1 }
            //     ^ () -> Unit
            func k(h: () -> Bool): String { "" }
            //     ^ () -> Bool
            func test(c: Bool): Unit {
            //        ^ Bool
                let u = k({ => if (c) { 1 } else { "s" } })
            //      ^ Int64
                let w = k({ => match (c) { case true => 1 case false => 2 } })
            //      ^ Int64
                let x = k({ => unsafe { 1 } })
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func aTypeArgumentUnknownIsAlikeToAny() {
        // a tuple's or a function's part unknown in an argument of a type hides nothing
        checkInference(
            #"
            package m
            func h(x: Array<(Int64, String)>): Int64 { 1 }
            //     ^ Array<(Int64, String)>
            func h(x: String): String { "" }
            //     ^ String
            func h2(x: Array<(Int64) -> String>): Int64 { 1 }
            //      ^ Array<(Int64) -> String>
            func h2(x: String): String { "" }
            //      ^ String
            func f(x: Int64): Int64 { x }
            //     ^ Int64
            func f(x: String): String { x }
            //     ^ String
            func test(): Unit {
                // cjc: undeclared identifier 'nope'
                let t = [(1, nope)]
            //      ^ Array<(Int64, {unknown})>
                let z = h(t)
            //      ^ Int64
                // cjc: undeclared identifier 'nope'
                let fs = [{x: Int64 => nope}]
            //      ^^ Array<(Int64) -> {unknown}>
            //             ^ Int64
                let z2 = h2(fs)
            //      ^^ Int64
                // cjc: ambiguous use of 'f'
                let v = f
            //      ^ {unknown}
                // cjc: no matching function declaration for function reference 'f'
                let fv: (Bool) -> Bool = f
            //      ^^ (Bool) -> Bool
            }
            "#
        )
    }

    @TestCase
    func anIndexIsACallOfTheOperatorItsTypeDeclares() {
        // N122: but a tuple's by a literal and a `VArray`'s, `a[i]` is `a.[](i)`, chosen as a call's
        checkInference(
            #"
            package m
            import std.collection.*
            class Grid {
                operator func [](i: Int64): String { "" }
            //                   ^ Int64
                operator func [](s: String): Int64 { 1 }
            //                   ^ String
                operator func [](i: Int64, j: Int64): Bool { true }
            //                   ^ Int64
            //                             ^ Int64
                operator func [](i: Int64, value!: String): Unit {}
            //                   ^ Int64
            //                             ^^^^^ String
            }
            struct Narrow {
                operator func [](i: Int8): String { "" }
            //                   ^ Int8
            }
            func test(): Unit {
                let a = [1, 2, 3]
            //      ^ Array<Int64>
                let e = a[0]
            //      ^ Int64
                let r = a[0..2]
            //      ^ Array<Int64>
                let v: VArray<Int64, $2> = [1, 2]
            //      ^ VArray<Int64, $2>
                let ve = v[1]
            //      ^^ Int64
                let l = ArrayList<String>()
            //      ^ ArrayList<String>
                let le = l[0]
            //      ^^ String
                let m = HashMap<String, Bool>()
            //      ^ HashMap<String, Bool>
                let me = m["k"]
            //      ^^ Bool
                let s = "abc"
            //      ^ String
                let b = s[0]
            //      ^ UInt8
                let sub = s[0..1]
            //      ^^^ String
                let g = Grid()
            //      ^ Grid
                let g1 = g[1]
            //      ^^ String
                let g2 = g["x"]
            //      ^^ Int64
                let g3 = g[1, 2]
            //      ^^ Bool
                let n = Narrow()[1]
            //      ^ String
                let t = (1, "s")
            //      ^ (Int64, String)
                let t1 = t[1]
            //      ^^ String
                let i = 1
            //      ^ Int64
                // cjc: tuple index must be an integer literal
                let ti = t[i]
            //      ^^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func anAssignmentToAnIndexCallsTheOperatorTakingAValue() {
        // N124: `a[i] = v` is `a.[](i, value: v)`, of a `[]` taking `value!` last
        checkInference(
            #"
            package m
            import std.collection.*
            class Grid {
                operator func [](i: Int64): String { "" }
            //                   ^ Int64
                operator func [](i: Int64, j: Int64): Bool { true }
            //                   ^ Int64
            //                             ^ Int64
                operator func [](i: Int64, value!: String): Unit {}
            //                   ^ Int64
            //                             ^^^^^ String
            }
            struct Ro {
                operator func [](i: Int64): Int8 { 1 }
            //                   ^ Int64
            }
            func test(): Unit {
                let g = Grid()
            //      ^ Grid
                let u = (g[1] = "v")
            //      ^ Unit
                // cjc: cannot assign to this subscript expression
                let w = (g[1] = 2)
            //      ^ Unit
                // cjc: cannot assign to this subscript expression
                Ro()[0] = match (g[0]) { case s => s }
            //                                ^ String
                let a = [1, 2, 3]
            //      ^ Array<Int64>
                let au = (a[0] = 5)
            //      ^^ Unit
                let cu = (a[0] += 1)
            //      ^^ Unit
                let l = ArrayList<String>()
            //      ^ ArrayList<String>
                l[0] += "x"
                g[1] += "x"
            }
            "#
        )
    }

    @TestCase
    func aCompoundAssignmentToAnIndexCallsBothItsOperators() {
        // #245: `a[i] op= v` is `a.[](i, value: a.[](i) op v)`, `a[i]++` `a[i] += 1` of an integer,
        // `x++` of an integer alone
        checkInference(
            #"
            package m
            class G {
                operator func [](i: Int64): Int64 { i }
            //                   ^ Int64
            }
            class S {
                operator func [](i: Int64): Int64 { i }
            //                   ^ Int64
                operator func [](i: Int64, value!: Int64): Unit {}
            //                   ^ Int64
            //                             ^^^^^ Int64
            }
            func run(f: (String) -> Unit): Bool { true }
            //       ^ (String) -> Unit
            func run(f: (Int64) -> Unit): Int64 { 1 }
            //       ^ (Int64) -> Unit
            func idx(f: (G) -> Unit): Bool { true }
            //       ^ (G) -> Unit
            func idx(f: (S) -> Unit): Int64 { 1 }
            //       ^ (S) -> Unit
            func test(): Unit {
                let e = run {x => x++}
            //      ^ Int64
            //               ^ Int64
                let f = idx {a => a[0] += 1}
            //      ^ Int64
            //               ^ S
                let g = idx {a => a[0]++}
            //      ^ Int64
            //               ^ S
            }
            "#
        )
    }

    @TestCase
    func aValueAssignedToAnIndexIsCheckedAgainstTheOperatorTakingIt() {
        // #245: what `a[i] op= v` gives `[](i, value!: T)` fits its `T`, of a generic `[]` too; `a[i]++`
        // needs an integer read; a tuple's or a `VArray`'s element is the language's
        checkInference(
            #"
            package m
            import std.collection.*
            class S {
                operator func [](i: Int64): Int64 { i }
            //                   ^ Int64
                operator func [](i: Int64, value!: Int64): Unit {}
            //                   ^ Int64
            //                             ^^^^^ Int64
            }
            class T {
                operator func [](i: Int64): String { "" }
            //                   ^ Int64
                operator func [](i: Int64, value!: String): Unit {}
            //                   ^ Int64
            //                             ^^^^^ String
            }
            class W {
                operator func [](i: Int64): Int64 { i }
            //                   ^ Int64
                operator func [](i: Int64, value!: Int8): Unit {}
            //                   ^ Int64
            //                             ^^^^^ Int8
            }
            func inc(f: (T) -> Unit): Bool { true }
            //       ^ (T) -> Unit
            func inc(f: (S) -> Unit): Int64 { 1 }
            //       ^ (S) -> Unit
            func wi(f: (W) -> Unit): Bool { true }
            //      ^ (W) -> Unit
            func wi(f: (S) -> Unit): Int64 { 1 }
            //      ^ (S) -> Unit
            func al(f: (ArrayList<String>) -> Unit): Bool { true }
            //      ^ (ArrayList<String>) -> Unit
            func al(f: (ArrayList<Int64>) -> Unit): Int64 { 1 }
            //      ^ (ArrayList<Int64>) -> Unit
            func run(f: (String) -> Unit): Bool { true }
            //       ^ (String) -> Unit
            func run(f: (Int64) -> Unit): Int64 { 1 }
            //       ^ (Int64) -> Unit
            func test(): Unit {
                let h = inc {a => a[0]++}
            //      ^ Int64
            //               ^ S
                // `S`'s `Int64 + "x"`: the language's `+` takes no `String`, and `Int64` declares none
                let k = inc {a => a[0] += "x"}
            //      ^ Bool
            //               ^ T
                let b = run {x => x + "s"; ()}
            //      ^ Bool
            //               ^ String
                let c = run {x => var y = x; y += "s"}
            //      ^ Bool
            //               ^ String
            //                        ^ String
                // cjc: cannot assign to this subscript expression, of `W`
                let z = wi {a => a[0] += 1}
            //      ^ Int64
            //              ^ S
                let m = al {l => l[0] += 1}
            //      ^ Int64
            //              ^ ArrayList<Int64>
                let n = al {l => l[0]++}
            //      ^ Int64
            //              ^ ArrayList<Int64>
                var v: VArray<Int64, $2> = [1, 2]
            //      ^ VArray<Int64, $2>
                v[0] += 1
                v[1]++
                let r = (v[0] *= 2)
            //      ^ Unit
            }
            "#
        )
    }

    @TestCase
    func anOperatorOfATypeIsACallOfItsMember() {
        // N122, N123: `a + b` is `a.+(b)`, `-a` `a.-()`, of its type's or an `extend`'s, chosen as a
        // call's: by the right, by the type expected; one not declared is none
        checkInference(
            #"
            package m
            struct V {
                V(let x: Int64) {}
            //        ^ Int64
                operator func +(o: V): V { V(x + o.x) }
            //                  ^ V
                operator func +(n: Int8): String { "" }
            //                  ^ Int8
                operator func -(): V { this }
                operator func -(o: V): Bool { true }
            //                  ^ V
                operator func !(): Int64 { 1 }
                operator func ==(o: V): Bool { true }
            //                   ^ V
                operator func <(o: V): String { "" }
            //                  ^ V
                operator func *(n: Int32): Int64 { 1 }
            //                  ^ Int32
                operator func *(n: Int64): V { this }
            //                  ^ Int64
            }
            extend V {
                operator func /(o: V): Float64 { 1.0 }
            //                  ^ V
            }
            open class B {
                operator func +(o: B): Int64 { 1 }
            //                  ^ B
            }
            class C <: B {}
            extend Int64 {
                operator func +(s: String): String { s }
            //                  ^ String
            }
            func test(): Unit {
                let v = V(1)
            //      ^ V
                let add = v + v
            //      ^^^ V
                let lit = v + 1
            //      ^^^ String
                let neg = -v
            //      ^^^ V
                let sub = v - v
            //      ^^^ Bool
                let not = !v
            //      ^^^ Int64
                let eq = v == v
            //      ^^ Bool
                // cjc: invalid binary operator '!=' on type 'Struct-V' and 'Struct-V'
                let ne = v != v
            //      ^^ {unknown}
                let lt = v < v
            //      ^^ String
                let mul = v * 1
            //      ^^^ V
                let mi: Int64 = v * 1
            //      ^^ Int64
                let div = v / v
            //      ^^^ Float64
                let inherited = C() + C()
            //      ^^^^^^^^^ Int64
                let ext = 1 + "s"
            //      ^^^ String
                let str = "a" + "b"
            //      ^^^ String
                let rep = "a" * 3
            //      ^^^ String
                let tup = (1, 2) == (1, 2)
            //      ^^^ Bool
                let opt = Some(1) == None
            //      ^^^ Bool
                // cjc: invalid binary operator '+' on type 'Struct-V' and 'Struct-String'
                let bad = v + "s"
            //      ^^^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func anOperatorOfOneCandidateIsACallOfOneButBetweenTheLanguagesTypes() {
        // N168: one `+` an operand fits not is taken still, as a call of one is; an `Int64`'s `*` is
        // the language's too, and of two none fits
        checkInference(
            #"
            package m
            class T {
                operator func +(r: Int64): Bool { true }
            //                  ^ Int64
                operator func [](i: Int64): Int64 { i }
            //                   ^ Int64
            }
            func one(a: Int64): Bool { true }
            //       ^ Int64
            func test(v: Duration, t: T): Unit {
            //        ^ Duration
            //                     ^ T
                let a = 3 * v
            //      ^ Duration
                // cjc: invalid binary operator '*' on type 'Int64' and 'Struct-String'
                let b = 3 * "s"
            //      ^ {unknown}
                // cjc: invalid binary operator '+' on type 'Class-T' and 'Struct-String'
                let c = t + "s"
            //      ^ Bool
                // cjc: mismatched types, expected 'Int64', found 'Struct-String'
                let d = one("s")
            //      ^ Bool
                let e = t["x"]
            //      ^ Int64
                // cjc: mismatched types, expected 'Struct-String', found 'Bool'
                let f: String = t + 1
            //      ^ String
            }
            "#
        )
    }

    @TestCase
    func anOperatorOfATypeParameterIsItsBoundsAndOfAGenericTypeItsArguments() {
        // N122
        checkInference(
            #"
            package m
            interface Addable<T> {
                operator func +(o: T): T
            //                  ^ T
            }
            func sum<T>(a: T, b: T) where T <: Addable<T> {
            //   ^^^ Unit
            //          ^ T
            //                ^ T
                let s = a + b
            //      ^ T
            }
            struct Box<T> {
                Box(let t: T) {}
            //          ^ T
                operator func [](i: Int64): T { t }
            //                   ^ Int64
                operator func +(o: Box<T>): Box<T> { this }
            //                  ^ Box<T>
            }
            func test(): Unit {
                let b = Box(1)
            //      ^ Box<Int64>
                let e = b[0]
            //      ^ Int64
                let bb = b + b
            //      ^^ Box<Int64>
                let s = Box("s")[0]
            //      ^ String
            }
            "#
        )
    }

    @TestCase
    func aLiteralLeftOfAnOperatorOfAnotherTypeIsOfItsDefaultType() {
        // N125: the language's tried first, then the left synthesized alone; the right a call's
        // argument, the type expected its return type's
        checkInference(
            #"
            package m
            struct V {
                V(let x: Int64) {}
            //        ^ Int64
                operator func +(n: Int8): Int8 { n }
            //                  ^ Int8
                operator func +(n: Int16): V { this }
            //                  ^ Int16
                operator func [](i: Int8): String { "" }
            //                   ^ Int8
                operator func <<(n: Int64): V { this }
            //                   ^ Int64
            }
            extend Int8 {
                operator func *(o: V): String { "" }
            //                  ^ V
            }
            extend Int64 {
                operator func -(o: V): Bool { true }
            //                  ^ V
            }
            func test(): Unit {
                let v = V(1)
            //      ^ V
                // cjc: invalid binary operator '*' on type 'Int64' and 'Struct-V': `*(Duration)` and the
                // language's fit it not (N168)
                let l8 = 3 * v
            //      ^^ {unknown}
                let l64 = 3 - v
            //      ^^^ Bool
                let a: Int8 = v + 1
            //      ^ Int8
                let b: V = v + 1
            //      ^ V
                // cjc: invalid binary operator '+' on type 'Struct-V' and 'Int16'
                let c = v + 1
            //      ^ {unknown}
                let i = v[1]
            //      ^ String
                let sh = v << 2
            //      ^^ V
            }
            "#
        )
    }

    @TestCase
    func aCompoundAssignmentOfATypesOperatorAssignsWhatItGives() {
        // N126: `x op= v` is `x = x.op(v)`
        checkInference(
            #"
            package m
            struct V {
                V(let x: Int64) {}
            //        ^ Int64
                operator func +(o: V): V { V(x + o.x) }
            //                  ^ V
                operator func -(n: Int64): Int64 { 1 }
            //                  ^ Int64
                operator func *(n: UInt8): V { this }
            //                  ^ UInt8
            }
            class Cell {
                var v = V(1)
            //      ^ V
            }
            func f(x: Unit): Int64 { 1 }
            //     ^ Unit
            func f(x: String): String { "" }
            //     ^ String
            func test(): Unit {
                var v = V(1)
            //      ^ V
                v += v
                let u = (v += v)
            //      ^ Unit
                // cjc: type incompatible in this compound assignment expression
                v -= 1
                v *= 2
                Cell().v += V(2)
                var arr = [V(1)]
            //      ^^^ Array<V>
                arr[0] += V(2)
                let o: ?V = v + v
            //      ^ Option<V>
                let fu = f(v += v)
            //      ^^ Int64
            }
            "#
        )
    }

    @TestCase
    func theLanguagesOperatorsAreBetweenItsTypesAndTheRestTheTypesOwn() {
        // N125, N126: arithmetic of numbers, an index of a tuple by a literal of any base, of a
        // `VArray` assigned as the language's
        checkInference(
            #"
            package m
            extend Int64 {
                operator func +(s: String): String { s }
            //                  ^ String
            }
            func test(): Unit {
                let n = 1
            //      ^ Int64
                // cjc: invalid binary operator '*' on type 'Float64' and 'Int64'
                let fl = 1.5 * n
            //      ^^ {unknown}
                let ext = n + "s"
            //      ^^^ String
                // cjc: invalid binary operator '&' on type 'Bool' and 'Bool'
                let bits = true & false
            //      ^^^^ {unknown}
                var b = true
            //      ^ Bool
                b &&= false
                let bu = (b ||= true)
            //      ^^ Unit
                var m = 1
            //      ^ Int64
                // cjc: cannot convert a floating-point literal to type 'Int64'
                m += 1.5
                var va: VArray<Int64, $2> = [1, 2]
            //      ^^ VArray<Int64, $2>
                let vu = (va[1] = 4)
            //      ^^ Unit
                let t = (1, "s")
            //      ^ (Int64, String)
                let hex = t[0x1]
            //      ^^^ String
                let t3 = (1, "s", true)
            //      ^^ (Int64, String, Bool)
                let bin = t3[0b1]
            //      ^^^ String
                let oct = t3[0o2]
            //      ^^^ Bool
                let suffixed = t3[1i64]
            //      ^^^^^^^^ String
                // cjc: cannot convert a floating-point literal to type 'Int64'
                let float = t3[1.5]
            //      ^^^^^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func numbersBetweenThemselvesAreOfTheTypeOfTheOtherSide() {
        // N169: through arithmetic but a power, and the left of a shift
        checkInference(
            #"
            package m
            func test(m: UInt64, k: Int64, f: Float32): Unit {
            //        ^ UInt64
            //                   ^ Int64
            //                             ^ Float32
                let shifted = (1 << UInt64(k)) | m
            //      ^^^^^^^ UInt64
                let added = (1 + 2) | m
            //      ^^^^^ UInt64
                let bits = (1 & 2) + m
            //      ^^^^ UInt64
                let float = (1.5 * 2.0) + f
            //      ^^^^^ Float32
                let nested = ((1 + 2) << k) | m
            //      ^^^^^^ UInt64
                // cjc: invalid binary operator '|' on type 'Int64' and 'UInt64'
                let power = (2 ** 3u64) | m
            //      ^^^^^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func anIntegerLiteralIsReadInItsBase() {
        @Expect(integerOf("0xAf"), Some(175))
        @Expect(integerOf("0o17"), Some(15))
        @Expect(integerOf("0b1_01"), Some(5))
        @Expect(integerOf("2u8"), Some(2))
        @Expect(integerOf("0o9"), None)
        @Expect(integerOf("0x"), None)
        @Expect(integerOf("99999999999999999999"), None)
    }

    @TestCase
    func anOperatorOfTheLanguageIsKeptWhateverFailsInsideItsOperands() {
        // its operands fitting it, a check failing deeper is no reason to try a type's operator
        checkInference(
            #"
            package m
            func g(x: Int64): Int64 { x }
            //     ^ Int64
            func test(b: UInt8, c: Bool): Unit {
            //        ^ UInt8
            //                  ^ Bool
                // cjc: mismatched types
                let sum = b + (if (c) { g("s"); 1 } else { 2 })
            //      ^^^ UInt8
            }
            "#
        )
    }

    @TestCase
    func coalescingIsTheValueOfItsLeftOrItsRightCheckedAgainstIt() {
        // N127: the left synthesized alone, an `Option<T>`; the right checked against `T`, or against
        // the type expected, of which `T` is a subtype; no join; right-associative, looser than `||`
        checkInference(
            #"
            package m
            open class Base {}
            class Derived <: Base {}
            func test(a: ?Int64, a8: ?Int8, aa: ??Int64, d: ?Derived, b: Base, flag: ?Bool): Unit {
            //        ^ Option<Int64>
            //                   ^^ Option<Int8>
            //                              ^^ Option<Option<Int64>>
            //                                           ^ Option<Derived>
            //                                                        ^ Base
            //                                                                 ^^^^ Option<Bool>
                let i = a ?? 1
            //      ^ Int64
                let i8 = a8 ?? 1
            //      ^^ Int8
                let o = aa ?? None
            //      ^ Option<Int64>
                let s = Some(1) ?? 2
            //      ^ Int64
                let base: Base = d ?? b
            //      ^^^^ Base
                let boxed: ?Int64 = a ?? None
            //      ^^^^^ Option<Int64>
                let early = a ?? return
            //      ^^^^^ Int64
                let chained = a ?? a ?? 1
            //      ^^^^^^^ Int64
                let loose = flag ?? false || true
            //      ^^^^^ Bool
                // cjc: mismatched types: the right checked against `Derived`, the left's `T` all the same
                let x = d ?? b
            //      ^ Derived
                // cjc: mismatched types: `a ?? a` an `Int64`, no `Option`
                let grouped = (a ?? a) ?? 1
            //      ^^^^^^^ {unknown}
                // cjc: type of left operand does not support coalescing operation
                let n = 1 ?? 2
            //      ^ {unknown}
                // cjc: mismatched types: `Int64` no `Int8`
                let narrow: Int8 = a ?? 1
            //      ^^^^^^ Int8
            }
            "#
        )
    }

    @TestCase
    func aPipelineCallsItsRightWithItsLeft() {
        // N128: `x |> f` is `f(x)`, a call's overloads and type arguments; left-associative
        checkInference(
            #"
            package m
            class C {
                func n(x: Int64): String { "" }
            //         ^ Int64
            }
            func f(x: Int64): String { "" }
            //     ^ Int64
            func s(x: String): Bool { true }
            //     ^ String
            func id<T>(x: T): T { x }
            //         ^ T
            func g(x: Int64): String { "" }
            //     ^ Int64
            func g(x: String): Bool { true }
            //     ^ String
            func h8(x: Int8): Int8 { x }
            //      ^ Int8
            func test(o: C, fn: (Int64) -> String): Unit {
            //        ^ C
            //              ^^ (Int64) -> String
                let a = 1 |> f
            //      ^ String
                let b = 1 |> g
            //      ^ String
                let c = "s" |> g
            //      ^ Bool
                let d = 1 |> id
            //      ^ Int64
                let e: Int8 = 1 |> id
            //      ^ Int8
                let lit = 1 |> h8
            //      ^^^ Int8
                let m = 1 |> o.n
            //      ^ String
                let v = 1 |> fn
            //      ^ String
                let chain = 1 |> f |> s
            //      ^^^^^ Bool
                let lambda = 1 |> {x: Int8 => x}
            //      ^^^^^^ Int8
            //                     ^ Int8
                let composed = 1 |> (f ~> s)
            //      ^^^^^^^^ Bool
                let generic = [1, 2] |> first("x")
            //      ^^^^^^^ Int64
                let called = first("x")([1, 2])
            //      ^^^^^^ Int64
                let alone = first("x")
            //      ^^^^^ (Iterable<ToString>) -> ToString
            }
            func first<T>(d: String): (Iterable<T>) -> T where T <: ToString {
            //            ^ String
                {it => it.iterator().next().getOrThrow()}
            //   ^^ Iterable<T>
            }
            "#
        )
    }

    @TestCase
    func genericCalleesShareArgumentsAcrossApplications() {
        checkInference(
            #"
            package m
            func identity<T>(): (T) -> T { {x => x} }
            //                              ^ T
            func curried<T>(): (T) -> (T) -> T { {x => {y => y}} }
            //                                    ^ T
            //                                          ^ T
            func mapTo<T>(f: (Int64) -> T): (Array<Int64>) -> Array<T> { {xs => []} }
            //            ^ (Int64) -> T
            //                                                            ^^ Array<Int64>
            func test(): Unit {
                let direct = identity()(1)
            //      ^^^^^^ Int64
                let nested = identity()(identity()(1))
            //      ^^^^^^ Int64
                let chain = curried()(1)(2)
            //      ^^^^^ Int64
                let callback = [1, 2] |> mapTo {x => "${x}"}
            //      ^^^^^^^^ Array<String>
            //                                  ^ Int64
                let first = identity()("s")
            //      ^^^^^ String
                let second = identity()(true)
            //      ^^^^^^ Bool
            }
            "#
        )
    }

    @TestCase
    func aDiscardedGenericCalleeDoesNotKeepItsCallbackTypes() {
        checkInference(
            #"
            package m
            func select<T>(seed: String): ((Bool) -> String) -> T where T <: ToString {
            //             ^^^^ String
                {f => throw Exception()}
            //   ^ (Bool) -> String
            }
            func select<T>(seed: T): ((T) -> String) -> T where T <: ToString {
            //             ^^^^ T
                {f => seed}
            //   ^ (T) -> String
            }
            func test(): Unit {
                let chosen = select(1)({x => x.toString()})
            //      ^^^^^^ Int64
            //                          ^ Int64
            }
            "#
        )
    }

    @TestCase
    func aReturnedFunctionsOverloadsKeepTheInnerApplicationsSpecificity() {
        checkInference(
            #"
            package m
            func pick<T>(seed: ToString): (T) -> T { {x => x} }
            //           ^^^^ ToString
            //                                        ^ T
            func pick<T>(seed: String): (T) -> T { {x => x} }
            //           ^^^^ String
            //                                      ^ T
            func test(): Unit {
                let chosen = pick("s")(1)
            //      ^^^^^^ Int64
            }
            "#
        )
    }

    @TestCase
    func anUnknownInnerArgumentDoesNotSelectAReturnedFunctionsOverload() {
        checkInference(
            #"
            package m
            func pick<T>(seed: ToString): (T) -> Bool { {value => true} }
            //           ^^^^ ToString
            //                                           ^^^^^ T
            func pick<T>(seed: String): (T) -> String { {value => ""} }
            //           ^^^^ String
            //                                           ^^^^^ T
            func test(): Unit {
                let unknown = pick(missing)(1)
            //      ^^^^^^^ {unknown}
                let known = pick("s")(1)
            //      ^^^^^ String
            }
            "#
        )
    }

    @TestCase
    func aGenericReturnedCalleeRetriesAnImplicitArrayArgument() {
        checkInference(
            #"
            package m
            func keep<T>(xs: Array<T>): () -> Array<T> { {=> xs} }
            //           ^^ Array<T>
            func test(): Unit {
                let single = keep(1)()
            //      ^^^^^^ Array<Int64>
                let multiple = keep(1, 2)()
            //      ^^^^^^^^ Array<Int64>
                let direct = keep([1])()
            //      ^^^^^^ Array<Int64>
            }
            "#
        )
    }

    @TestCase[byMacro in [false, true]]
    func anUnknownInnerArgumentRetainsItsCauseAndNoChosenCallee(byMacro: Bool) {
        // arrange
        let imports = if (byMacro) { "import m.ms.*" } else { "" }
        let declaration = if (byMacro) { "@M class C {}" } else { "" }
        let parameter = if (byMacro) { "c: C" } else { "" }
        let argument = if (byMacro) { "c.nope" } else { "missing" }
        let macroFile =
            if (byMacro) {
                """
                //- /ms/ms.cj module=m package=m.ms
                macro package m.ms
                import std.ast.*
                public macro M(input: Tokens): Tokens { input }
                """
            } else {
                ""
            }
        let parsed = Fixture.parse(
            """
            //- /main.cj module=m package=m
            package m
            ${imports}
            ${declaration}
            func pick<T>(seed: ToString): (T) -> Bool { {value => true} }
            func pick<T>(seed: String): (T) -> String { {value => ""} }
            func test(${parameter}): Unit {
                let result = pick(${argument})(1)
            }
            ${macroFile}
            """
        )
        let db = parsed.database(binaries: [stdCjoRead("std.core", stdCjo("std.core"))])
        let source = db.sourceFile(parsed.files[0].fileId).getOrThrow()
        let item = itemTree(db, source).items.filter { one => one.names.contains("test") }[0]
        let expected = if (byMacro) { TodoTy(Todo.MacroMember) } else { ErrorTy }

        // act
        let result = inferBody(db, DefId(db, ItemFile.Source(source), item.id))

        // assert
        let local = result.locals[result.locals.size - 1]
        @Expect(local.kind(db), expected)
        @Expect(result.callees.isEmpty())
        @Expect(result.exprs.iterator().all { ty => ty.isSome() })
    }

    @TestCase
    func aLambdaReturningWhatHoldsATypeArgumentNotSolvedIsSynthesized() {
        // N132: its body tells the argument (`R` of `Option<R>`), as cjc's `filterMap {d => d as T}`
        checkInference(
            #"
            package m
            open class Base {}
            class Derived <: Base {}
            class Box<T> {
                func fm<R>(g: (T) -> Option<R>): Array<R> { [] }
            //             ^ (T) -> Option<R>
            }
            func test(b: Box<Base>): Unit {
            //        ^ Box<Base>
                let k = b.fm {x => x as Derived}
            //      ^ Array<Derived>
            //                ^ Base
            }
            "#
        )
    }

    @TestCase
    func aCompositionIsStdCoresCompositionOfItsOperandsSynthesizedAlone() {
        // N129: `f ~> g` is `std.core`'s `composition(f, g)`, `(T1) -> T3` of `(T1) -> T2` and
        // `(T2) -> T3`; an operand a lambda of a parameter not written is an error
        checkInference(
            #"
            package m
            open class Base {}
            class Derived <: Base {}
            func f(x: Int64): String { "" }
            //     ^ Int64
            func s(x: String): Bool { true }
            //     ^ String
            func g(x: Int64): String { "" }
            //     ^ Int64
            func g(x: String): Bool { true }
            //     ^ String
            func d(x: Int64): Derived { Derived() }
            //     ^ Int64
            func b(x: Base): Bool { true }
            //     ^ Base
            func id<T>(x: T): T { x }
            //         ^ T
            func test(): Unit {
                let a = f ~> s
            //      ^ (Int64) -> Bool
                let sub = d ~> b
            //      ^^^ (Int64) -> Bool
                let overloaded = f ~> g
            //      ^^^^^^^^^^ (Int64) -> Bool
                let three = f ~> s ~> {x: Bool => 1}
            //      ^^^^^ (Int64) -> Int64
            //                         ^ Bool
                let explicit = id<Int64> ~> f
            //      ^^^^^^^^ (Int64) -> String
                let called = (f ~> s)(1)
            //      ^^^^^^ Bool
                let expected: (Int64) -> Base = f ~> {x: String => Derived()}
            //      ^^^^^^^^ (Int64) -> Base
            //                                        ^ String
                // cjc: parameters of this lambda expression must have type annotations
                let untyped = f ~> {x => x.size}
            //      ^^^^^^^ {unknown}
            //                      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func aValueOfATypeOfACallOperatorIsCalledThroughIt(): Unit {
        // arrange
        // N130: `k(x)` of a value of no function type is `k.()(x)`, in a pipeline and a composition
        // too
        let fixture =
            #"
            package m
            class K {
                operator func ()(x: Int64): Bool { true }
            //                   ^ Int64
                operator func ()(x: String): String { x }
            //                   ^ String
            }
            func f(x: Int64): String { "" }
            //     ^ Int64
            func test(k: K): Unit {
            //        ^ K
                let a = k(1)
            //      ^ Bool
                let b = k("s")
            //      ^ String
                let c = 1 |> k
            //      ^ Bool
                // cjc: type of left operand does not support coalescing operation
                let unknown = (1 ?? 2)(3)
            //      ^^^^^^^ {unknown}
                let d = f ~> k
            //      ^ (Int64) -> String
            }
            "#

        // act
        let actual = inferredAnnotations(fixture, ["std.core", "std.collection"])

        // assert
        expectAnnotations(fixture, actual)
    }

    @TestCase
    func compositionsSelectCallOperatorsOnEitherOperand(): Unit {
        // arrange
        let fixture =
            #"
            package m
            class K {
                operator func ()(x: Int64): Bool { true }
            //                   ^ Int64
                operator func ()(x: String): String { x }
            //                   ^ String
            }
            class L<T> {
                L(let value: T) {}
            //        ^^^^^ T
                operator func ()(x: Int64): T { value }
            //                   ^ Int64
            }
            class Holder {
                Holder(public let k: K) {}
            //                    ^ K
            }
            func s(x: String): Bool { true }
            //     ^ String
            func test(k: K, l: L<String>, h: Holder): Unit {
            //        ^ K
            //              ^ L<String>
            //                            ^ Holder
                let left = l ~> s
            //      ^^^^ (Int64) -> Bool
                let both = l ~> k
            //      ^^^^ (Int64) -> String
                let overloadedLeft = k ~> s
            //      ^^^^^^^^^^^^^^ (String) -> Bool
                let overloadedBoth = k ~> k
            //      ^^^^^^^^^^^^^^ (String) -> String
                let field = l ~> h.k
            //      ^^^^^ (Int64) -> String
                let constructed = L<String>("") ~> K()
            //      ^^^^^^^^^^^ (Int64) -> String
                let grouped = (l) ~> (k)
            //      ^^^^^^^ (Int64) -> String
                let chained = l ~> k ~> s
            //      ^^^^^^^ (Int64) -> Bool
                let applied = (l ~> k)(1)
            //      ^^^^^^^ String
                let original = k
            //      ^^^^^^^^ K
            }
            "#

        // act
        let actual = inferredAnnotations(fixture, ["std.core", "std.collection"])

        // assert
        expectAnnotations(fixture, actual)
    }

    @TestCase
    func compositionsRejectAmbiguousCallOperators(): Unit {
        // arrange
        let fixture =
            #"
            package m
            class K {
                operator func ()(x: Int64): Int64 { x }
            //                   ^ Int64
                operator func ()(x: String): String { x }
            //                   ^ String
            }
            func test(k: K): Unit {
            //        ^ K
                // cjc: invalid binary operator '~>' on two possible intermediate types
                let ambiguous = k ~> k
            //      ^^^^^^^^^ {unknown}
            }
            "#

        // act
        let actual = inferredAnnotations(fixture, ["std.core", "std.collection"])

        // assert
        expectAnnotations(fixture, actual)
    }

    @TestCase
    func anOptionalChainIsAnOptionOfItsLastLink() {
        // N133: `a?.b.c` is `match (a) { case Some(v) => Some(v.b.c) case None => None }`, each `?`
        // a `match` inside the one of the `?` before it; the chain is all of the links after the
        // first `?`, an assignment to it included; a parenthesis ends it
        checkInference(
            #"
            package m
            class C {
                var b = 1
            //      ^ Int64
                var o: ?Int64 = None
                var d = D()
            //      ^ D
                var od: ?D = None
                func f(): Int64 { 1 }
                func g(x: Int64): Int64 { x }
            //         ^ Int64
                func g(x: String): String { x }
            //         ^ String
                func id<T>(x: T): T { x }
            //             ^ T
                func h(fn: (Int64) -> Int64): Int64 { fn(1) }
            //         ^^ (Int64) -> Int64
                operator func [](i: Int64): String { "" }
            //                   ^ Int64
            }
            class D {
                var e = true
            //      ^ Bool
                var od: ?D = None
            }
            func get(): ?C { None }
            func test(a: ?C, arr: ?Array<Int64>, fn: ?((Int64) -> Bool), aa: ??C): Unit {
            //        ^ Option<C>
            //               ^^^ Option<Array<Int64>>
            //                                   ^^ Option<(Int64) -> Bool>
            //                                                           ^^ Option<Option<C>>
                let field = a?.b
            //      ^^^^^ Option<Int64>
                let call = a?.f()
            //      ^^^^ Option<Int64>
                let overload = a?.g("s")
            //      ^^^^^^^^ Option<String>
                let generic = a?.id(1)
            //      ^^^^^^^ Option<Int64>
                let index = a?[0]
            //      ^^^^^ Option<String>
                let arrayIndex = arr?[0]
            //      ^^^^^^^^^^ Option<Int64>
                let lambda = a?.h {x => x + 1}
            //      ^^^^^^ Option<Int64>
            //                     ^ Int64
                let value = fn?(1)
            //      ^^^^^ Option<Bool>
                let plain = a?.d.e
            //      ^^^^^ Option<Bool>
                let nested = a?.od?.e
            //      ^^^^^^ Option<Bool>
                let nested3 = a?.od?.od?.e
            //      ^^^^^^^ Option<Bool>
                let mixed = a?.d.od?.e
            //      ^^^^^ Option<Bool>
                let optional = a?.o
            //      ^^^^^^^^ Option<Option<Int64>>
                let method = a?.f
            //      ^^^^^^ Option<() -> Int64>
                let ofCall = get()?.b
            //      ^^^^^^ Option<Int64>
                let parenthesized = (a?.d)?.e
            //      ^^^^^^^^^^^^^ Option<Bool>
                let coalesced = a?.b ?? 0
            //      ^^^^^^^^^ Int64
                let cast = a?.b as Int64
            //      ^^^^ Option<Int64>
                let v = "s"
            //      ^ String
                let notCaptured = a?.g(v)
            //      ^^^^^^^^^^^ Option<String>
                let lambdaOfChain = {=> a?.b}
            //      ^^^^^^^^^^^^^ () -> Option<Int64>
                // an `Option<Int64>`, the `Int64` boxed, as of `if (c) { o } else { 1 }` (#249)
                let joined = if (true) { a?.b } else { 1 }
            //      ^^^^^^ Option<Int64>
            }
            "#
        )
    }

    @TestCase
    func anOptionalChainIsSynthesizedWhateverIsExpectedOfIt() {
        // N134: synthesized alone, then checked against what is expected of it, boxed if need be; its
        // left an `Option`; an assignment to it `Unit`
        checkInference(
            #"
            package m
            class C {
                var b = 1
            //      ^ Int64
                var d = D()
            //      ^ D
                var od: ?D = None
                func id<T>(x: T): T { x }
            //             ^ T
                operator func [](i: Int64): String { "" }
            //                   ^ Int64
                operator func [](i: Int64, value!: String): Unit {}
            //                   ^ Int64
            //                             ^^^^^ String
            }
            class D {
                var e = true
            //      ^ Bool
            }
            func dropped(a: ?C): Unit { a?.id(1) }
            //           ^ Option<C>
            func test(a: ?C, c: C, aa: ??C): Unit {
            //        ^ Option<C>
            //               ^ C
            //                     ^^ Option<Option<C>>
                let boxed: ??Int64 = a?.b
            //      ^^^^^ Option<Option<Int64>>
                let nested: ?Bool = a?.od?.e
            //      ^^^^^^ Option<Bool>
                let assigned = (a?.b = 1)
            //      ^^^^^^^^ Unit
                a?.b += 1
                a?.b++
                a?[0] = "s"
                a?.od?.e = false
                // cjc: mismatched types: `?Int64`, the literal not of the type expected
                let narrow: ?Int8 = a?.id(1)
            //      ^^^^^^ Option<Int8>
                // cjc: mismatched types: no `Option` is a subtype of another
                let base: ?Object = a?.d
            //      ^^^^ Option<Object>
                // cjc: cannot use optional chaining on non-optional value of type 'Class-C'
                let nonOption = c?.b
            //      ^^^^^^^^^ {unknown}
                // cjc: 'b' is not a member of enum 'Option<Class-C>'
                let optionOfOption = aa?.b
            //      ^^^^^^^^^^^^^^ Option<{unknown}>
                // cjc: 'e' is not a member of enum 'Option<Class-D>'
                let parenthesized = (a?.d).e
            //      ^^^^^^^^^^^^^ {unknown}
                // cjc: invalid binary operator '+' on type 'Enum-Option<Int64>' and 'Int64'
                let sum = a?.b + 1
            //      ^^^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func anOptionalChainIsOfStdCoresOptionWhateverTheScopeNames() {
        // N135: a `Some` and a `None` of the package do not change it
        checkInference(
            #"
            package m
            enum E {
                | Some(Int64)
                | None
            }
            class C {
                var b = 1
            //      ^ Int64
            }
            func test(a: ?C): Unit {
            //        ^ Option<C>
                let field = a?.b
            //      ^^^^^ Option<Int64>
            }
            "#
        )
    }

    @TestCase
    func aQuoteAndStdsTestMacrosAreOfTheTypesTheirExpansionsAre() {
        // cjc 1.3.0-alpha.20261002 (N136): each the type its expansion gives, whatever the arguments
        checkInference(
            #"
            package m
            import std.ast.*
            import std.unittest.*
            import std.unittest.testmacro.*
            open class Base <: Exception {}
            class A <: Base {}
            class B <: Base {}
            func test(): Unit {
                let q = quote(1 + 2)
            //      ^ Tokens
                let e = @Expect(1, 1)
            //      ^ Unit
                let a = @Assert(1, 1)
            //      ^ Unit
                let pa = @PowerAssert(1 == 1)
            //      ^^ Unit
                let fe = @FailExpect("x")
            //      ^^ Unit
                let at = @AssertThrows[A](throw A())
            //      ^^ A
                let ab = @AssertThrows[A | B](throw A())
            //      ^^ Base
                let ae = @AssertThrows(throw A())
            //      ^^ Exception
                let et = @ExpectThrows[A](throw A())
            //      ^^ Option<A>
                let eb = @ExpectThrows[A | B](throw A())
            //      ^^ Option<Exception>
                let ee = @ExpectThrows(throw A())
            //      ^^ Option<Exception>
            }
            func fails(): Int64 {
                let fl = @Fail("x")
            //      ^^ Nothing
                fl
            }
            "#,
            binaries: ["std.core", "std.ast", "std.unittest", "std.unittest.testmacro"]
        )
    }

    @TestCase
    func theSourceOfADataArgIsInferredOutsideTheDeclaration() {
        // cjc 1.3.0-alpha.20260918 (#191): `src` is evaluated in a lambda of the test class, a `DataStrategy<T>`
        checkInference(
            #"
            package m
            import std.unittest.*
            import std.unittest.testmacro.*
            @Test
            class C {
                @TestCase[x in [1, 2], y in data()]
            //                 ^^^^^^ Array<Int64>
            //                              ^^^^^^ Array<String>
                func f(x: Int64, y: String): Unit {}
            //         ^ Int64
            //                   ^ String
                func data(): Array<String> { ["a"] }
            }
            @Test[x in ["a"]]
            //         ^^^^^ Array<String>
            func g(x: String): Unit {}
            //     ^ String
            "#,
            binaries: ["std.core", "std.ast", "std.unittest", "std.unittest.testmacro"]
        )
    }

    @TestCase
    func theSourceOfADataArgIsADataStrategyOfTheParametersType() {
        // cjc 1.3.0-alpha.20260918 (#191): `None` in the literal is told by `DataStrategy<(Int64, ?Int64)>`
        checkInference(
            #"
            package m
            import std.unittest.*
            import std.unittest.testmacro.*
            @Test[row in [(1, Some(2)), (3, None)]]
            //           ^^^^^^^^^^^^^^^^^^^^^^^^^ Array<(Int64, Option<Int64>)>
            func g(row: (Int64, ?Int64)): Unit {}
            //     ^^^ (Int64, Option<Int64>)
            "#,
            binaries: [
                "std.core",
                "std.ast",
                "std.unittest",
                "std.unittest.common",
                "std.unittest.testmacro"
            ]
        )
    }

    @TestCase
    func theSourceOfADataArgOfAMacroNotFoundIsNotInferred() {
        checkInference(
            #"
            package m
            @Test[x in [1]]
            //         ^^^ {unknown}
            func g(x: Int64): Unit {}
            //     ^ Int64
            "#
        )
    }

    @TestCase
    func aQuotesInterpolationIsInferred() {
        // #195: code run where the macro is, of the types it has there
        checkInference(
            #"
            package m
            import std.ast.*
            func f(x: Tokens, n: Int64): Tokens {
            //     ^ Tokens
            //                ^ Int64
                quote(a + $(match (x) { case y => y }) + $(match (n) { case k => quote($k) }))
            //                               ^ Tokens
            //                                                              ^ Int64
            }
            "#,
            binaries: ["std.core", "std.ast"]
        )
    }

    @TestCase
    func aStaticMemberOfATypeParameterIsSeenOnItsBound() {
        // cjc 1.3.0-alpha.20261002 (N139): `T.make()` of `T <: Make<T>` is a `T`
        checkInference(
            #"
            package m
            interface Make<T> {
                static func make(): T
            }
            func build<T>(): T where T <: Make<T> {
                let x = T.make()
            //      ^ T
                x
            }
            func f(): Unit {
                func local<T>(): T where T <: Make<T> {
            //       ^^^^^ () -> T
                    let x = T.make()
            //          ^ T
                    x
                }
            }
            "#
        )
    }

    @TestCase
    func anEditElsewhereRunsNothingThatReadTheInference() {
        // arrange
        let parsed = Fixture.parse(
            #"
            package m
            func f(): Unit { let a = 1 }
            func g(): Unit {}
            "#
        )
        let db = parsed.database(binaries: [stdCjoRead("std.core", stdCjo("std.core"))])
        let source = db.sourceFile(parsed.files[0].fileId).getOrThrow()
        let item = itemTree(db, source)
            .items
            .iterator()
            .filter { one => one.names.contains("f") }
            .next()
            .getOrThrow()
        let def = DefId(db, ItemFile.Source(source), item.id)
        exprTyCount(db, def)
        let before = inferenceReaderRuns.load()

        // act
        let text = source.text(db).toString()
        source
            .setText(db)
            .to(Rope(text.replace("func g(): Unit {}", "func g(): Unit { let b = 2 }")))
        exprTyCount(db, def)

        // assert
        @Expect(inferenceReaderRuns.load(), before)
    }

    @TestCase
    func aDeclarationAppendedRunsNoBodyQueryOfAnotherAgain() {
        // arrange: `f` binds a name, which may be a constructor of the package, and calls `g`
        let parsed = Fixture.parse(
            #"
            package m
            enum E { | A | B }
            func f(e: E): Int64 {
                let a = g()
                match (e) {
                    case A => a
                    case B => 0
                }
            }
            func g(): Int64 { 1 }
            "#
        )
        let db = parsed.database(binaries: [stdCjoRead("std.core", stdCjo("std.core"))])
        let source = db.sourceFile(parsed.files[0].fileId).getOrThrow()
        let item = itemTree(db, source)
            .items
            .iterator()
            .filter { one => one.names.contains("f") }
            .next()
            .getOrThrow()
        let def = DefId(db, ItemFile.Source(source), item.id)
        exprTyCount(db, def)
        let queries =
            ["body", "exprScopes", "signature", "signatureTypes", "inferBody", "declaredTyOf"]
        let before = queries.map { name => db.storage.executionsOf(name) }
        let readers = inferenceReaderRuns.load()

        // act
        source
            .setText(db)
            .to(Rope(source.text(db).toString() + "func appended(x: Int64): Int64 { x }\n"))
        exprTyCount(db, def)

        // assert
        @Expect(queries.map {name => db.storage.executionsOf(name)}, before)
        @Expect(inferenceReaderRuns.load(), readers)
    }

    // The cases below are the branches the diagnostics gate alone reached before it left the coverage
    // run (D120): each a construct no fixture had.

    @TestCase
    func synchronizedSpawnVArrayAndAConversionAreOfTheirBodiesAndTypes() {
        checkInference(
            #"
            package m
            class L {}
            func f(l: L): Int64 {
            //     ^ L
                // a value dropped: its block's is too
                synchronized (l) { 1 }
                let a = synchronized (l) { 1 }
            //      ^ Int64
                let fut = spawn { a }
            //      ^^^ Future<Int64>
                let v = VArray<Int64, $2>(repeat: a)
            //      ^ VArray<Int64, $2>
                let b = UInt8(a)
            //      ^ UInt8
                // the function ends in a `synchronized`: its block is a tail
                synchronized (l) { a }
            }
            "#
        )
    }

    @TestCase
    func aLoopsBreakAndContinueAreOfNothingAndARangeTakesAStep() {
        checkInference(
            #"
            package m
            func f(): Unit {
                for (i in 0..6 : 2) {
            //       ^ Int64
                    if (i == 2) { continue }
                    let x = if (i == 4) { break } else { i }
            //          ^ Int64
                }
                let y: Int8 = 1
            //      ^ Int8
                // a negative literal is a literal: of the other operand's type
                let z = -1 + y
            //      ^ Int8
                // one character, escaped, is a `Rune` where one is expected
                let r: Rune = '\n'
            //      ^ Rune
                let u: Rune = '\u{4e2d}'
            //      ^ Rune
                let s = r'\n'
            //      ^ Rune
                try { let t = 1 } finally { let c = 2 }
            //            ^ Int64
            //                                  ^ Int64
                // a tuple pattern of a value not known types nothing
                let (p, q) = nope
            //       ^ {unknown}
            //          ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func aConstructorsNameOfTwoEnumsIsChosenByWhatIsExpectedAlone() {
        checkInference(
            #"
            package m
            enum E1 { Red | Blue(Int64) }
            enum E2 { Red | Blue(Int64) }
            func p(x: E1): Int64 { 0 }
            //     ^ E1
            func p(x: String): String { "" }
            //     ^ String
            func f(): Unit {
                let a = Red
            //      ^ {unknown}
                let b = Blue(1)
            //      ^ {unknown}
                let c: E1 = Red
            //      ^ E1
                // a member of a type as an argument is not of one type whatever is expected
                let d = p(E1.Red)
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func aConstructorWrittenWithTypeArgumentsIsOfAnEnumTakingAsMany() {
        // N172 (#278)
        checkInference(
            #"
            //- /kinds/kinds.cj module=m package=m.kinds
            package m.kinds
            public enum Kind { None | Full }
            public enum Pair<A, B> { None | Both(A, B) }
            //- /mine/mine.cj module=m package=m.mine
            package m.mine
            public enum Mine<T> { None | One(T) }
            //- /main.cj module=m package=m
            package m
            import m.kinds.*
            enum Own { None | Some }
            func f(): Unit {
                var x = None<String>
            //      ^ Option<String>
                x = Some("a")
                // the package's own constructor takes no type argument: not before the prelude's
                let y = None<Int64>
            //      ^ Option<Int64>
                let z = None<Int64, String>
            //      ^ Pair<Int64, String>
                // none written: the package's own (N46)
                let w = None
            //      ^ Own
            }
            //- /o/o.cj module=m package=m.o
            package m.o
            import m.mine.*
            func g(): Unit {
                // cjc: find multiple constructor 'None' of enum declaration
                let a = None<String>
            //      ^ {unknown}
                let b: Mine<String> = None<String>
            //      ^ Mine<String>
            }
            "#
        )
    }

    @TestCase
    func anEnumsConstructorsOfOneNameAreOverloadsTheArgumentsChooseAmong() {
        // N172 (#279)
        checkInference(
            #"
            //- /other/other.cj module=m package=m.other
            package m.other
            public enum Other { Full(String, Int64, Bool) | Part(String, Int64, Bool) }
            //- /main.cj module=m package=m
            package m
            import m.other.*
            enum Spec {
                | Full(String)
                | Full(String, Int64)
                | Part(String, Int64, Int64)
            }
            enum A { | V(String) }
            enum B { | V(Int64) }
            func f(): Unit {
                let a = Full("a")
            //      ^ Spec
                let b = Full("b", 2)
            //      ^ Spec
                // the package's own take no 3 arguments: the imported one does
                let c = Full("c", 3, true)
            //      ^ Other
                // cjc: cannot convert a boolean literal to type 'Int64': the package's own of as
                // many parameters is before the imported one, though it fits not
                let d = Part("d", 4, true)
            //      ^ Spec
                let e = V(1)
            //      ^ B
                let g = V("g")
            //      ^ A
                let h = match (b) {
            //      ^ Int64
                    case Full(_, n) => n
            //                   ^ Int64
                    case _ => 0
                }
            }
            "#
        )
    }

    @TestCase
    func aConstructorAVariableAndANameNotFoundAsAReceiver() {
        checkInference(
            #"
            package m
            enum E {
                | Red | Blue(Int64)
                func n(): Int64 { 1 }
            }
            class C {
                let m = 1
            //      ^ Int64
                ~init() {
                    let z = m
            //          ^ Int64
                }
            }
            let g = C()
            //  ^ C
            func p(x: E): Int64 { 0 }
            //     ^ E
            func p(x: String): String { "" }
            //     ^ String
            func f(e: E): Unit {
            //     ^ E
                let h = g.m
            //      ^ Int64
                let i = Red.n()
            //      ^ Int64
                let j = Nope.bar()
            //      ^ {unknown}
                // a constructor's name as an argument is not of one type whatever is expected
                let k = p(Red)
            //      ^ Int64
                // a constructor's name as a pattern binds nothing: the one in the arm is the constructor
                let l = match (e) {
            //      ^ E
                    case Red => Red
                    case _ => Blue(1)
                }
            }
            "#
        )
    }

    @TestCase
    func anAliasIsCalledAsItsClassAnInterfaceAndATypeAreNoValues() {
        checkInference(
            #"
            package m
            class C { C(x: Int64) {} }
            //          ^ Int64
            type A = C
            interface I {}
            func use(): Unit {
                let c = A(1)
            //      ^ C
                let i = I()
            //      ^ {unknown}
                let t = C
            //      ^ {unknown}
            }
            "#
        )
    }

    @TestCase
    func aGenericCandidateIsMoreSpecificThanOneItsParametersDoNotSolve() {
        checkInference(
            #"
            package m
            func q<T>(x: Array<T>): Int64 { 0 }
            //        ^ Array<T>
            func q(x: Any): String { "" }
            //     ^ Any
            func f(): Unit {
                let a = q([1])
            //      ^ Int64
            }
            "#
        )
    }

    @TestCase
    func aLambdaReturningACallIsTriedAndUndonePerCandidate() {
        checkInference(
            #"
            package m
            func t(f: (Int64) -> Int64): Int64 { f(1) }
            //     ^ (Int64) -> Int64
            func t(f: (String) -> Int64): String { "" }
            //     ^ (String) -> Int64
            func h(x: Int64): Int64 { x }
            //     ^ Int64
            func f(): Unit {
                let a = t({ x => return h(x) })
            //      ^ Int64
            //              ^ Int64
            }
            func s(x: Int64): Int64 { x }
            //     ^ Int64
            func s(x: String): String { x }
            //     ^ String
            // an argument with a `return` in it is inferred per candidate, the return undone
            func g(c: Bool): Int64 {
            //     ^ Bool
                let b = s(if (c) { return 0 } else { 1 })
            //      ^ Int64
                b
            }
            "#
        )
    }
}
