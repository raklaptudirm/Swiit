import Foundation

// Functions and types declared in a block: bound by name in a scope the block opens, or a function in
// its slot, as a `let` is.

extension CodeCompiler {
    /// A block that declares begins: its scope is opened, and what it declares is bound there before
    /// its first statement, as the tree evaluator hoists it. A function is declared again where it
    /// is written, with the locals declared before it.
    mutating func openDeclarations(of program: Program) throws {
        emit(.declarations(.openScope))
        scopes[scopes.count - 1].declaresByName = true
        for statement in program.statements {
            switch statement {
            case .function(let decl): try declare(decl)
            case .structDecl, .classDecl, .enumDecl: treeStatement(statement, roots: [])
            default: break
            }
        }
    }

    /// The functions a block binds in slots that a statement before them names: made as the block
    /// begins, as the tree evaluator hoists them, and made again where they are written.
    mutating func hoistLocalFunctions(of program: Program) throws {
        for (index, statement) in program.statements.enumerated() {
            guard case .declareLocalFunction(let local, let decl) = statement,
                mentions(local, in: program.statements[..<index])
            else { continue }
            try declareLocal(decl, in: local)
            hoisted.insert(local.slot)
        }
    }

    /// A function bound in its slot, as a `let` holding the closure it is.
    mutating func declareLocal(_ decl: FunctionDecl, in local: Program.Local) throws {
        let slot = Register(local.slot)
        let site = try closureSite(.declaration(decl), names: decl.names.names, captures: [])
        guard hoisted.contains(local.slot) else {
            emit(.captures(.makeClosure(dst: slot, site: site)))
            bindBox(slot)
            scopes[scopes.count - 1].locals[local.name] = self.local(slot, mutable: false)
            return
        }
        // Made again where it is written, into the slot its block began with.
        let mark = nextTemporary
        let made = try allocate()
        emit(.captures(.makeClosure(dst: made, site: site)))
        if capturedSlots.contains(local.slot) {
            emit(.assignCell(box: slot, op: nil, value: made))
        } else {
            emit(.assign(local: slot, op: nil, value: made))
        }
        nextTemporary = mark
    }

    /// A function declared in a block: a closure with its name, bound in the block's scope.
    mutating func declare(_ decl: FunctionDecl) throws {
        let site = try closureSite(.declaration(decl), names: decl.names.names, captures: [])
        emit(.declarations(.declareFunction(site: site)))
    }
}
