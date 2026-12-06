import Foundation

// Assignments to one field: of a local's struct or instance, of a global's, and of `self`'s.

extension CodeCompiler {
    /// `p.x = v` and `p.x += v` of a local `p`: set where it is when `p` holds a struct whose field `x`
    /// may be, and by the tree evaluator, which follows it, where not. Any other path is the tree's.
    mutating func member(
        of known: Local?,
        _ assignment: Assignment,
        _ statement: Statement
    ) throws {
        // A global, whose struct or instance is set in its cell.
        if known == nil, assignment.root != "self", assignment.path.count == 1,
            let (name, declared) = memberStep(assignment.path[0]), isPure(assignment.value)
        {
            let mark = nextTemporary
            let value = try operand(assignment.value)
            code.globals.append(GlobalSite(name: assignment.root))
            code.members.append(MemberSite(name: name, mutatesStruct: true, declared: declared))
            let fast = emit(
                .members(
                    .assignGlobalMember(
                        global: UInt32(code.globals.count - 1),
                        site: UInt32(code.members.count - 1),
                        op: assignment.op,
                        value: value,
                        offset: 0
                    )
                )
            )
            nextTemporary = mark
            treeStatement(statement, roots: [assignment.root])
            patch(fast, to: here)
            return
        }
        guard let known, known.mutable, !known.boxed, !weakSlots.contains(Int(known.slot)),
            assignment.path.count == 1, let (name, declared) = memberStep(assignment.path[0]),
            isPure(assignment.value)
        else {
            treeStatement(statement, roots: [assignment.root])
            return
        }
        let mark = nextTemporary
        let value = try operand(assignment.value)
        code.members.append(MemberSite(name: name, mutatesStruct: true, declared: declared))
        let fast = emit(
            .members(
                .assignMember(
                    local: known.slot,
                    site: UInt32(code.members.count - 1),
                    op: assignment.op,
                    value: value,
                    offset: 0
                )
            )
        )
        nextTemporary = mark
        treeStatement(statement, roots: [assignment.root])
        patch(fast, to: here)
    }

    /// The field a step sets, and what the checker found it to be; nil for a step that is not a
    /// member's.
    func memberStep(_ step: Assignment.Step) -> (String, MemberSite.Declared)? {
        switch step {
        case .member(let name): (name, .byValue)
        case .stored(.member(let name), let position): (name, .stored(position: position))
        default: nil
        }
    }

    /// `self.x = v` and `self.x += v` in a method that changes its receiver: set in the cell of `self`
    /// where the field may be, and by the tree evaluator, which follows it, where not.
    mutating func selfMember(
        _ name: String,
        _ declared: MemberSite.Declared,
        _ cell: Register,
        _ assignment: Assignment,
        _ statement: Statement
    ) throws {
        let mark = nextTemporary
        let value = try operand(assignment.value)
        code.members.append(
            MemberSite(
                name: name,
                mutatesStruct: changesSelf,
                initializing: isInitializer,
                declared: declared
            )
        )
        let site = UInt32(code.members.count - 1)
        // A struct held in its register is set there, as a local's field is.
        let fast = emit(
            .members(
                isInPlace
                    ? .assignMember(
                        local: cell,
                        site: site,
                        op: assignment.op,
                        value: value,
                        offset: 0
                    )
                    : .assignSelfMember(
                        cell: cell,
                        site: site,
                        op: assignment.op,
                        value: value,
                        offset: 0
                    )
            )
        )
        nextTemporary = mark
        treeStatement(statement, roots: [assignment.root])
        patch(fast, to: here)
    }
}
