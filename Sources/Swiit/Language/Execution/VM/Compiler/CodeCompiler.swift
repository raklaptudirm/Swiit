import Foundation

/// A body the compiler does not handle (yet): the function it is in keeps running on the tree
/// evaluator. `reason` says what stopped it, for the progress count.
struct Unsupported: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

/// Compiles a function body to `Code`. It takes what the tree evaluator runs, after the checker and
/// the frame resolver, and handles the part of the language the slices of `Docs/vm.md` have reached:
/// locals in registers, operators, calls by name, `if`, `guard`, `switch`, `while`, `for` over a
/// range, `break`, `continue`, `fallthrough`, `return`, `throw`, `try`, `do`/`catch` and `defer`.
/// Anything else throws `Unsupported`.
///
/// It is split over four files by what it compiles: this one is the state and the function,
/// `+Statements` the blocks and loops, `+ControlFlow` the choices and errors, `+Expressions`
/// the values.
struct CodeCompiler {
    struct Local {
        let slot: Register
        let mutable: Bool
        /// Kept in a cell a closure shares, not in the register itself.
        var boxed = false
    }

    struct Scope {
        var locals: [String: Local] = [:]
        /// The registers its block declares, cleared when the block ends.
        var cleared: (first: Register, count: Register)?
        /// The `defer`s of its block, and the register that says which of them it has reached.
        var defers: [Program] = []
        var deferMask: Register?
        var deferred = 0
        /// Its block declares a function or a type, which it binds by name in a scope of its own.
        var declaresByName = false
    }

    /// A loop or a switch: where `break` and `continue` go.
    struct Breakable {
        let label: String?
        let isSwitch: Bool
        /// How many scopes were open outside its body.
        let scopeDepth: Int
        /// Where `continue` goes, when that is known before the body is compiled.
        var continueTarget: Int?
        var continues: [Int] = []
        var breaks: [Int] = []
        /// A switch case's `fallthrough`s, which go to the next case's body.
        var fallthroughs: [Int] = []
    }

    var code = Code()
    /// The function is a method that changes its receiver, other than an initializer.
    var changesSelf = false
    /// `self` is a class's instance, a reference.
    var selfIsReference = false
    /// The function is a method, other than an initializer, whose `self` may be a class's.
    var isMethod = false
    /// The function is an initializer, whose `self` is being made.
    var isInitializer = false
    /// The body holds the struct `self` is in its register (`Code.SelfStorage.inPlace`).
    var isInPlace: Bool {
        if case .inPlace = code.selfStorage { true } else { false }
    }
    /// The Swift members a script's calls and reads can name, which tell what a `bridged` node is.
    var bridged: [String: ImplementedType] = [:]
    /// How many slots the function's locals have: what a frame for the tree evaluator needs.
    var localCount = 0
    /// The slots of the locals a closure names: those are boxed.
    var capturedSlots: Set<Int> = []
    /// The slots of the locals declared `weak` or `unowned`, which hold a reference that is read through.
    var weakSlots: Set<Int> = []
    /// The registers of the parameters that are `inout`, which the function hands back as it ends.
    var inoutParameters: [Register] = []
    var scopes: [Scope] = []
    /// For a nested function, its own name, which is the function running (`loadCallee`), as the
    /// tree evaluator binds it for each call.
    var ownName: String?
    /// The slots of the functions a block made as it began (`hoistLocalFunctions`).
    var hoisted: Set<Int> = []
    var breakables: [Breakable] = []
    var nextTemporary = 0
    var highest = 0

    /// The code for `function`, or why it is not one the VM runs.
    static func compile(
        _ function: Function,
        bridged: [String: ImplementedType]
    ) -> Result<Code, Unsupported> {
        guard case .swiit(let body) = function.body else {
            return .failure(Unsupported("not a function of the script"))
        }
        guard let frameSize = body.frameSize else {
            return .failure(
                Unsupported("a body the frame resolver gave no frame (the prelude's own)")
            )
        }
        var compiler = CodeCompiler()
        compiler.bridged = bridged
        do {
            try compiler.function(function, body, frameSize: frameSize)
        } catch let unsupported as Unsupported {
            return .failure(unsupported)
        } catch {
            return .failure(Unsupported("\(error)"))
        }
        compiler.returnEarly()
        compiler.code.seal()
        return .success(compiler.code)
    }

    private mutating func function(_ function: Function, _ body: Program, frameSize: Int) throws {
        nextTemporary = frameSize
        highest = max(frameSize, function.parameters.count) - 1
        code.takesArgumentsAsWritten =
            !function.isFailable
            && !function.isConvenience && function.typeParameters.isEmpty
            && function.parameters.allSatisfy {
                !$0.variadic && !$0.isAutoclosure && $0.resultBuilder == nil
            }
        code.isPlain =
            code.takesArgumentsAsWritten && function.owner == nil && !function.isMutating
        // A body that names `self` has the cell of it in a register of its own, after the locals.
        if !function.parameters.contains(where: { $0.name == "self" }), mentionsSelf(body) {
            let register = Register(frameSize)
            nextTemporary = frameSize + 1
            highest = max(highest, frameSize)
            changesSelf = function.isMutating && !function.isInitializer
            isMethod = !function.isInitializer
            isInitializer = function.isInitializer
            // A class's method holds the reference to the instance, which it changes where it is: `self`
            // is held as a value unless `super` needs the cell. A struct's must not be assigned through.
            code.usesSuper = mentionsSuper(body)
            selfIsReference = function.owner != nil
            // A closure or a nested function holds the cell of `self` it captured, as the call
            // gives it; a method is given `self` itself.
            let readsSelfOnly =
                function.name != nil && !function.isNested && !function.isMutating
                && (selfIsReference ? !code.usesSuper : !assignsToSelf(body))
            // A struct's method that changes it, or its initializer, changes the struct where it is in
            // the register, unless a closure could keep the scope that binds `self` by name.
            let inPlace =
                function.owner == nil && function.name != nil
                && (function.isMutating || function.isInitializer) && !makesClosures(body)
            if inPlace {
                code.selfStorage = .inPlace(register, initializes: function.isInitializer)
            } else if function.isInitializer {
                code.selfStorage = .initializing(register)
            } else {
                code.selfStorage = readsSelfOnly ? .value(register) : .cell(register)
            }
        }
        code.isFailable = function.isFailable
        code.hasOwner = function.owner != nil
        code.capturedCount = function.captured.count
        code.parameterCount = function.parameters.count
        code.parameterKinds = function.parameters.map { ParameterKind($0.type) }
        code.returnKind = function.returnType.map(ParameterKind.init) ?? .any
        capturedSlots = body.capturedSlots
        localCount = frameSize
        var parameters = Scope()
        for (slot, parameter) in function.parameters.enumerated() {
            if parameter.isInout { inoutParameters.append(Register(slot)) }
            if parameter.name != "_" {
                parameters.locals[parameter.name] = local(
                    Register(slot),
                    mutable: parameter.isInout
                )
            }
        }
        scopes = [parameters]
        for slot in function.parameters.indices { bindBox(Register(slot)) }
        if function.isNested { ownName = function.name }
        if body.hasDeclaringBlocks {
            let mark = try allocate()
            code.scopeMark = mark
            emit(.declarations(.markScopes(dst: mark)))
        }
        if let expression = function.implicitReturn {
            code.isImplicitReturn = true
            let result = try operand(expression)
            try emitReturn(result)
        } else {
            try contents(of: body)
            try emitReturn(nil)
        }
        code.frameSize = highest + 1
    }

    // MARK: Emitting

    @discardableResult
    mutating func emit(_ instruction: Instruction) -> Int {
        code.instructions.append(instruction)
        return code.instructions.count - 1
    }

    var here: Int { code.instructions.count }

    /// The instructions from here on are part of the statement at `range` (`Code.statement(at:)`).
    mutating func starting(_ range: Int32) {
        code.positions.append((pc: here, range: range))
    }

    mutating func allocate() throws -> Register {
        guard nextTemporary < Int(Register.max) - 1 else { throw Unsupported("too many registers") }
        defer { nextTemporary += 1 }
        highest = max(highest, nextTemporary)
        return Register(nextTemporary)
    }

    mutating func constant(_ value: Value) -> UInt32 {
        code.constants.append(value)
        return UInt32(code.constants.count - 1)
    }

    mutating func range(of program: Program, _ index: Int) -> Int32 {
        code.ranges.append(index < program.ranges.count ? program.ranges[index] : nil)
        return Int32(code.ranges.count - 1)
    }

    /// Where the errors of what is compiled next go, until `closeHandler`. It is made now and filled in
    /// later, so that an inner one is after the outer ones that contain it.
    mutating func openHandler(
        catches: Handler.Catches,
        register: Register? = nil,
        keepsError: Bool,
        isExpression: Bool = false
    ) -> Int {
        code.handlers.append(
            Handler(
                start: here,
                end: here,
                target: here,
                catches: catches,
                register: register,
                keepsError: keepsError,
                isExpression: isExpression,
                scopeDepth: scopes.count { $0.declaresByName }
            )
        )
        return code.handlers.count - 1
    }

    /// The code the handler guards ends here.
    mutating func closeHandler(_ index: Int) { code.handlers[index].end = here }

    /// The handler's code begins here.
    mutating func aimHandler(_ index: Int) { code.handlers[index].target = here }

    /// A local in `slot`: kept in a cell when a closure names it.
    func local(_ slot: Register, mutable: Bool) -> Local {
        Local(slot: slot, mutable: mutable, boxed: capturedSlots.contains(Int(slot)))
    }

    /// A local was just bound in `slot`: a cell is made of it if a closure shares it.
    mutating func bindBox(_ slot: Register) {
        if capturedSlots.contains(Int(slot)) { emit(.captures(.box(register: slot))) }
    }

    /// The function ends with `result`. What its `inout` parameters hold is handed back first.
    mutating func emitReturn(_ result: Register?) throws {
        if !inoutParameters.isEmpty {
            let mark = nextTemporary
            let first = Register(nextTemporary)
            for slot in inoutParameters {
                let held = try allocate()
                if capturedSlots.contains(Int(slot)) {
                    emit(.loadCell(dst: held, box: slot))
                } else {
                    emit(.move(dst: held, src: slot))
                }
            }
            emit(.calls(.inoutOutputs(first: first, count: UInt16(inoutParameters.count))))
            nextTemporary = mark
        }
        emit(result.map(Instruction.returnValue) ?? .returnNothing)
    }

    func lookup(_ name: String) -> Local? {
        for scope in scopes.reversed() {
            if let local = scope.locals[name] { return local }
        }
        return nil
    }
}

extension CodeCompiler {
    /// Makes the jump at `index` land on `target`.
    mutating func patch(_ index: Int, to target: Int) {
        let offset = Int32(target - (index + 1))
        switch code.instructions[index] {
        case .jump: code.instructions[index] = .jump(offset: offset)
        case .jumpIfFalse(let condition, _):
            code.instructions[index] = .jumpIfFalse(condition: condition, offset: offset)
        case .jumpUnlessCompare(let op, let lhs, let value, _):
            code.instructions[index] = .jumpUnlessCompare(
                op: op,
                lhs: lhs,
                value: value,
                offset: offset
            )
        default: patchMember(index, to: offset)
        }
    }

    mutating func jump(to target: Int) {
        let index = emit(.jump(offset: 0))
        patch(index, to: target)
    }
}

extension CodeCompiler {
    /// `patch` for the jumps that are not the commonest.
    mutating func patchMember(_ index: Int, to offset: Int32) {
        switch code.instructions[index] {
        case .collections(.assignPath(let local, let site, let keys, let value, _)):
            code.instructions[index] = .collections(
                .assignPath(
                    local: local,
                    site: site,
                    keys: keys,
                    value: value,
                    offset: offset
                )
            )
        case .patterns(.destructure(let site, let value, _)):
            code.instructions[index] = .patterns(
                .destructure(site: site, value: value, offset: offset)
            )
        case .collections(.dictionaryValue(let dst, let base, let key, _)):
            code.instructions[index] = .collections(
                .dictionaryValue(
                    dst: dst,
                    base: base,
                    key: key,
                    offset: offset
                )
            )
        case .members(.fastMember(let kind, let dst, let receiver, let argument, _)):
            code.instructions[index] = .members(
                .fastMember(
                    kind: kind,
                    dst: dst,
                    receiver: receiver,
                    argument: argument,
                    offset: offset
                )
            )
        case .members(.assignMember(let local, let site, let op, let value, _)):
            code.instructions[index] = .members(
                .assignMember(
                    local: local,
                    site: site,
                    op: op,
                    value: value,
                    offset: offset
                )
            )
        case .callMethod(let dst, let site, let receiver, let arguments, _):
            code.instructions[index] = .callMethod(
                dst: dst,
                site: site,
                receiver: receiver,
                arguments: arguments,
                offset: offset
            )
        case .members(.assignSelfMember(let cell, let site, let op, let value, _)):
            code.instructions[index] = .members(
                .assignSelfMember(
                    cell: cell,
                    site: site,
                    op: op,
                    value: value,
                    offset: offset
                )
            )
        default: patchRest(index, to: offset)
        }
    }

    /// `patchMember` for the rest.
    mutating func patchRest(_ index: Int, to offset: Int32) {
        switch code.instructions[index] {
        case .members(.fastGlobalMember(let kind, let dst, let global, let argument, _)):
            code.instructions[index] = .members(
                .fastGlobalMember(
                    kind: kind,
                    dst: dst,
                    global: global,
                    argument: argument,
                    offset: offset
                )
            )
        case .members(.assignGlobalMember(let global, let site, let op, let value, _)):
            code.instructions[index] = .members(
                .assignGlobalMember(
                    global: global,
                    site: site,
                    op: op,
                    value: value,
                    offset: offset
                )
            )
        case .collections(.assignElement(let local, let keys, let hasDefault, let op, let value, _)):
            code.instructions[index] = .collections(
                .assignElement(
                    local: local,
                    keys: keys,
                    hasDefault: hasDefault,
                    op: op,
                    value: value,
                    offset: offset
                )
            )
        case .collections(
            .assignGlobalElement(let global, let keys, let hasDefault, let op, let value, _)
        ):
            code.instructions[index] = .collections(
                .assignGlobalElement(
                    global: global,
                    keys: keys,
                    hasDefault: hasDefault,
                    op: op,
                    value: value,
                    offset: offset
                )
            )
        case .jumpIfTrue(let condition, _):
            code.instructions[index] = .jumpIfTrue(condition: condition, offset: offset)
        case .patterns(.jumpIfWhereFalse(let condition, _)):
            code.instructions[index] = .patterns(
                .jumpIfWhereFalse(condition: condition, offset: offset)
            )
        case .shortCircuit(let op, let register, _):
            code.instructions[index] = .shortCircuit(op: op, register: register, offset: offset)
        case .jumpIfNotNil(let register, _):
            code.instructions[index] = .jumpIfNotNil(register: register, offset: offset)
        case .jumpIfNil(let register, _):
            code.instructions[index] = .jumpIfNil(register: register, offset: offset)
        case .errors(.jumpIfNotDeferred(let register, let bit, _)):
            code.instructions[index] = .errors(
                .jumpIfNotDeferred(
                    register: register,
                    bit: bit,
                    offset: offset
                )
            )
        case .patterns(.match(let pattern, let value, _)):
            code.instructions[index] = .patterns(
                .match(pattern: pattern, value: value, fail: offset)
            )
        case .rangeNext(let counter, let variable, _):
            code.instructions[index] = .rangeNext(
                counter: counter,
                variable: variable,
                exit: offset
            )
        case .iteration(.iterateNextPair(let iterator, let variable, let site, _, let skip)):
            code.instructions[index] = .iteration(
                .iterateNextPair(
                    iterator: iterator,
                    variable: variable,
                    site: site,
                    exit: offset,
                    skip: skip
                )
            )
        case .iterateNext(let iterator, let variable, _):
            code.instructions[index] = .iterateNext(
                iterator: iterator,
                variable: variable,
                exit: offset
            )
        default: preconditionFailure("not a jump")
        }
    }
}
