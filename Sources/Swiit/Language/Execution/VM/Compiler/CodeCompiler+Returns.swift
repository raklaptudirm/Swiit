import Foundation

// Returning where the code would only go on to return.

extension CodeCompiler {
    /// A jump to a return becomes that return, and a move into the register a return reads next
    /// becomes a return of what it moved. Each rewrites an instruction in place, so no offset
    /// changes, and an instruction another jump lands on still does what it did.
    mutating func returnEarly() {
        let instructions = code.instructions
        for (index, instruction) in instructions.enumerated() {
            guard case .jump(let offset) = instruction else { continue }
            let target = index + 1 + Int(offset)
            guard instructions.indices.contains(target) else { continue }
            switch instructions[target] {
            case .returnValue, .returnNothing: code.instructions[index] = instructions[target]
            default: break
            }
        }
        for index in code.instructions.indices.dropLast() {
            guard case .move(let dst, let src) = code.instructions[index],
                case .returnValue(dst) = code.instructions[index + 1]
            else { continue }
            code.instructions[index] = .returnValue(src)
        }
    }
}
