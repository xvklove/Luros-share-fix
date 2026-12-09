import Foundation
import LurosCore
import LurosProject
import LurosProtocol

/// Control-flow obfuscation at the LLVM IR level, the part of a build no
/// source edit can ask for and no pass plugin is needed for.
///
/// It runs on the `.ll` a project's own frontend wrote (Swift, Clang, all five
/// languages answer with the same IR) and hands back another module:
///
/// - an opaque branch before an unconditional one: a `volatile` load from a
///   private global cannot be folded, so the predicate stays a real branch
///   for the optimiser that follows and for whoever reads the binary later,
///   while both arms lead where the original block went;
/// - instruction substitution: an integer `add`, `sub`, `xor`, `or`, `and` or
///   a multiply by a constant is written as an equivalent mixed
///   boolean-arithmetic expression. The optimiser folds these identities back
///   into the plain operation, so a build that asks for them recompiles its
///   rewritten IR with the IR pipeline off (`-Xclang -disable-llvm-passes`),
///   which leaves code generation itself at the configuration's own level.
///
/// Nothing here changes what a program computes: the identities hold for
/// every bit pattern, the extra block is a second edge into the same
/// successor (its `phi` nodes gain that edge), and the module's declarations
/// are left alone. The one function shape refused outright is the one with
/// exception handling, coroutines or `musttail` calls, whose edges have rules
/// a rewrite cannot see.
extension ObfuscationSupport {
    struct IRControlFlowOptions: Equatable {
        var bogusControlFlow = false
        var instructionSubstitution = false

        var isActive: Bool { bogusControlFlow || instructionSubstitution }

        static let none = IRControlFlowOptions()

        init(bogusControlFlow: Bool = false, instructionSubstitution: Bool = false) {
            self.bogusControlFlow = bogusControlFlow
            self.instructionSubstitution = instructionSubstitution
        }
    }

    /// The global the opaque predicates read: writable, so a `volatile` load
    /// of it is never folded to a constant, and private, so every object file
    /// keeps its own.
    private static let opaqueGlobalName = "@__luros_obf_opaque"

    // MARK: - Entry

    /// The whole IR stage of a build: string encryption, then control flow.
    static func obfuscateIR(
        in text: String,
        options: IRControlFlowOptions,
        randomBytes: (Int) -> [UInt8] = defaultRandomBytes
    ) -> (text: String, opaqueBranches: Int, substitutions: Int) {
        guard options.isActive else { return (text, 0, 0) }
        var random = IRRandom(seed: randomBytes(8))
        var counter = 0
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" }).map(String.init)
        var output: [String] = []
        output.reserveCapacity(lines.count + 64)
        var opaqueBranches = 0
        var substitutions = 0
        var i = 0
        while i < lines.count {
            guard lines[i].hasPrefix("define ") else {
                output.append(lines[i])
                i += 1
                continue
            }
            var end = i + 1
            while end < lines.count, lines[end] != "}" {
                end += 1
            }
            guard end < lines.count else {
                output.append(contentsOf: lines[i...])
                break
            }
            let body = Array(lines[i ... end])
            let result = transformFunction(
                body,
                options: options,
                random: &random,
                counter: &counter
            )
            output.append(contentsOf: result.body)
            opaqueBranches += result.opaqueBranches
            substitutions += result.substitutions
            i = end + 1
        }
        var text = output.joined(separator: "\n")
        if opaqueBranches > 0 {
            let value = Int32(bitPattern: UInt32(truncatingIfNeeded: random.next()))
            if !text.hasSuffix("\n") { text.append("\n") }
            text += """

            ; Luros opaque predicate state, read only within this file.
            \(opaqueGlobalName) = private global i32 \(value), align 4

            """
        }
        return (text, opaqueBranches, substitutions)
    }

    // MARK: - One function

    private struct IRBlock {
        /// The label line as written, such as `entry:` or `12:`.
        var labelLine: String?
        /// The label without its colon or a trailing comment.
        var label: String?
        var instructions: [String]
    }

    private static func transformFunction(
        _ body: [String],
        options: IRControlFlowOptions,
        random: inout IRRandom,
        counter: inout Int
    ) -> (body: [String], opaqueBranches: Int, substitutions: Int) {
        guard obfuscatable(body) else { return (body, 0, 0) }
        var blocks = parseBlocks(body)
        // the closing brace belongs to the function, not to the last block
        if blocks[blocks.count - 1].instructions.last == "}" {
            blocks[blocks.count - 1].instructions.removeLast()
        }
        var substitutions = 0
        if options.instructionSubstitution {
            for index in blocks.indices {
                guard blocks[index].label != nil, !blocks[index].instructions.isEmpty else { continue }
                var rewritten: [String] = []
                rewritten.reserveCapacity(blocks[index].instructions.count + 4)
                for line in blocks[index].instructions {
                    if let replaced = substitute(line, random: &random, counter: &counter) {
                        rewritten.append(contentsOf: replaced)
                        substitutions += 1
                    } else {
                        rewritten.append(line)
                    }
                }
                blocks[index].instructions = rewritten
            }
        }
        var opaqueBranches = 0
        if options.bogusControlFlow {
            opaqueBranches = addOpaqueBranches(&blocks, random: &random, counter: &counter)
        }
        var rebuilt = [body[0]]
        for block in blocks {
            if let labelLine = block.labelLine {
                rebuilt.append(labelLine)
            }
            rebuilt.append(contentsOf: block.instructions)
        }
        rebuilt.append("}")
        return (rebuilt, opaqueBranches, substitutions)
    }

    /// A function whose edges a rewrite cannot reason about is left whole.
    private static func obfuscatable(_ body: [String]) -> Bool {
        let refusedOps = [
            "landingpad", "invoke", "catchswitch", "cleanuppad", "catchpad", "musttail",
        ]
        for line in body {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(";") else { continue }
            let code = stripComment(trimmed)
            if code.contains("naked") || code.contains("available_externally") { return false }
            if code.contains("llvm.coro.") || code.contains("presplitcoroutine") { return false }
            let rhs: Substring
            if let eq = code.range(of: " = ") {
                rhs = code[eq.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
            } else {
                rhs = code[...]
            }
            for op in refusedOps {
                if rhs == op || rhs.hasPrefix(op + " ") || rhs.hasPrefix("tail " + op + " ") {
                    return false
                }
            }
        }
        return true
    }

    private static func stripComment(_ line: String) -> String {
        var inString = false
        var escaped = false
        for idx in line.indices {
            let c = line[idx]
            if escaped {
                escaped = false
                continue
            }
            if inString {
                if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else {
                if c == "\"" { inString = true }
                else if c == ";" { return String(line[..<idx]).trimmingCharacters(in: .whitespaces) }
            }
        }
        return line
    }

    private static func parseBlocks(_ body: [String]) -> [IRBlock] {
        var blocks: [IRBlock] = [IRBlock(labelLine: nil, label: nil, instructions: [])]
        for line in body.dropFirst() {
            if let label = blockLabel(line) {
                blocks.append(IRBlock(labelLine: line, label: label, instructions: []))
            } else {
                blocks[blocks.count - 1].instructions.append(line)
            }
        }
        return blocks
    }

    /// `entry:`, `12:` or `"a label":`, at the left margin.
    private static func blockLabel(_ line: String) -> String? {
        guard let first = line.first, first != " ", first != "\t", first != "}" else { return nil }
        let scalars = Array(line)
        var i = 0
        if scalars[0] == "\"" {
            i = 1
            while i < scalars.count, scalars[i] != "\"" { i += 1 }
            guard i + 1 < scalars.count, scalars[i + 1] == ":" else { return nil }
            return String(scalars[0 ... i])
        }
        while i < scalars.count, scalars[i] != ":" {
            let c = scalars[i]
            let allowed = c.isLetter || c.isNumber || c == "_" || c == "." || c == "$" || c == "-"
            guard allowed else { return nil }
            i += 1
        }
        guard i < scalars.count, i > 0 else { return nil }
        return String(scalars[0 ..< i])
    }

    // MARK: - Opaque branches

    private static func addOpaqueBranches(
        _ blocks: inout [IRBlock],
        random: inout IRRandom,
        counter: inout Int
    ) -> Int {
        guard blocks.count > 2 else { return 0 }
        var indexOfLabel: [String: Int] = [:]
        for (index, block) in blocks.enumerated() {
            if let label = block.label {
                indexOfLabel[label] = index
            }
        }
        let budget = min(10, max(1, blocks.count / 4))
        var chosen: [(block: Int, successor: Int, target: String)] = []
        for index in blocks.indices where chosen.count < budget {
            guard blocks[index].label != nil,
                  let last = blocks[index].instructions.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
                  let target = branchTarget(blocks[index].instructions[last]),
                  let successor = indexOfLabel[target],
                  random.chance(45)
            else { continue }
            chosen.append((index, successor, target))
        }
        guard !chosen.isEmpty else { return 0 }
        var appended: [IRBlock] = []
        for item in chosen {
            counter += 1
            let k = counter
            let bogusLabel = "luros.obf.\(k)"
            let last = blocks[item.block].instructions.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })!
            let successor = item.target
            // Read-only volatile load with an always-false algebraic predicate
            // `(x * (x + 1)) & 1 != 0`: never folds, never mutates shared state
            // across threads, and never executes the bogus arm at run time.
            blocks[item.block].instructions[last] = """
              %luros.opaque.\(k) = load volatile i32, ptr \(opaqueGlobalName), align 4
              %luros.next.\(k) = add i32 %luros.opaque.\(k), 1
              %luros.prod.\(k) = mul i32 %luros.opaque.\(k), %luros.next.\(k)
              %luros.odd.\(k) = and i32 %luros.prod.\(k), 1
              %luros.take.\(k) = icmp ne i32 %luros.odd.\(k), 0
              br i1 %luros.take.\(k), label %\(bogusLabel), label %\(successor)
            """
            if let label = blocks[item.block].label {
                blocks[item.successor].instructions = duplicatingIncoming(
                    blocks[item.successor].instructions,
                    predecessor: label,
                    newPredecessor: bogusLabel
                )
            }
            appended.append(IRBlock(
                labelLine: "\(bogusLabel):",
                label: bogusLabel,
                instructions: [
                    "  %luros.junk.\(k) = load volatile i32, ptr \(opaqueGlobalName), align 4",
                    "  %luros.junk2.\(k) = xor i32 %luros.junk.\(k), \(random.int(1 ... 0xFFFF))",
                    "  br label %\(successor)",
                ]
            ))
        }
        blocks.append(contentsOf: appended)
        return chosen.count
    }

    /// The target of a `br label %x`, with the `%` removed.
    private static func branchTarget(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("br label %") else { return nil }
        var rest = trimmed.dropFirst("br label %".count)
        if rest.first == "\"" {
            rest = rest.dropFirst()
            guard let close = rest.firstIndex(of: "\"") else { return nil }
            return "\"" + String(rest[..<close]) + "\""
        }
        let end = rest.firstIndex { $0 == " " || $0 == "," } ?? rest.endIndex
        let target = String(rest[..<end])
        return target.isEmpty ? nil : target
    }

    /// Every `phi` in the successor gains the opaque block as a second edge
    /// carrying the value the original block carried.
    private static func duplicatingIncoming(
        _ instructions: [String],
        predecessor: String,
        newPredecessor: String
    ) -> [String] {
        var out = instructions
        for (index, line) in instructions.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix(";") { continue }
            guard trimmed.contains("= phi ") else { break }
            guard let updated = duplicatingPhi(line, predecessor: predecessor, newPredecessor: newPredecessor) else {
                continue
            }
            out[index] = updated
        }
        return out
    }

    /// `%p = phi i32 [ %a, %entry ], [ %b, %other ]` gains
    /// `, [ %a, %new ]` beside every entry whose predecessor is `predecessor`.
    private static func duplicatingPhi(_ line: String, predecessor: String, newPredecessor: String) -> String? {
        guard let phiRange = line.range(of: "= phi ") else { return nil }
        let chars = Array(line)
        let phiStart = line.distance(from: line.startIndex, to: phiRange.upperBound)
        var i = phiStart
        // skip the type's `<...>` payload to the first '['
        var depth = 0
        while i < chars.count {
            if chars[i] == "<" { depth += 1 } else if chars[i] == ">" { depth -= 1 }
            if chars[i] == "[", depth <= 0 { break }
            i += 1
        }
        guard i < chars.count else { return nil }
        let wanted = "%" + predecessor
        var entries: [(value: String, end: Int)] = []
        while i < chars.count {
            while i < chars.count, chars[i] != "[" { i += 1 }
            guard i < chars.count else { break }
            let open = i
            var inner = 0
            i += 1
            while i < chars.count {
                if chars[i] == "<" || chars[i] == "(" || chars[i] == "{" || chars[i] == "[" { inner += 1 }
                if chars[i] == ">" || chars[i] == ")" || chars[i] == "}" || chars[i] == "]" { inner -= 1 }
                if chars[i] == "]", inner < 0 { break }
                i += 1
            }
            guard i < chars.count else { break }
            let text = String(chars[(open + 1) ..< i])
            let parts = splitTopLevel(text, separator: ",")
            if let label = parts.last?.trimmingCharacters(in: .whitespaces), label == wanted {
                let value = parts.count > 1
                    ? parts[0 ..< (parts.count - 1)].joined(separator: ",").trimmingCharacters(in: .whitespaces)
                    : text
                entries.append((value, i + 1))
            }
            i += 1
        }
        guard !entries.isEmpty else { return nil }
        var out: [Character] = []
        var cursor = 0
        for entry in entries {
            out.append(contentsOf: chars[cursor ..< entry.end])
            out.append(contentsOf: ", [ \(entry.value), %\(newPredecessor) ]")
            cursor = entry.end
        }
        out.append(contentsOf: chars[cursor...])
        return String(out)
    }

    private static func splitTopLevel(_ text: String, separator: Character) -> [String] {
        var parts: [String] = []
        var current: [Character] = []
        var depth = 0
        for c in text {
            if c == "<" || c == "(" || c == "{" || c == "[" { depth += 1 }
            if c == ">" || c == ")" || c == "}" || c == "]" { depth -= 1 }
            if c == separator, depth == 0 {
                parts.append(String(current))
                current = []
                continue
            }
            current.append(c)
        }
        parts.append(String(current))
        return parts
    }

    // MARK: - Instruction substitution

    /// The equivalent mixed boolean-arithmetic form of one integer
    /// instruction, or nil when the instruction is something else.
    private static func substitute(
        _ line: String,
        random: inout IRRandom,
        counter: inout Int
    ) -> [String]? {
        let trimmed = stripComment(line.trimmingCharacters(in: .whitespaces))
        guard !trimmed.isEmpty, !trimmed.hasPrefix("!"), !trimmed.hasPrefix("%luros."),
              let eq = trimmed.range(of: " = ")
        else { return nil }
        let resultName = String(trimmed[..<eq.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard resultName.hasPrefix("%") else { return nil }
        let rest = trimmed[eq.upperBound...]
        guard let space = rest.firstIndex(of: " ") else { return nil }
        let op = String(rest[..<space])
        guard ["add", "sub", "xor", "or", "and", "mul"].contains(op) else { return nil }
        let pieces = splitTopLevel(String(rest[space...]), separator: ",")
        guard pieces.count >= 2 else { return nil }
        var headParts = pieces[0].split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        // the operation's own flags come before the type
        while headParts.count > 2, !["i8", "i16", "i32", "i64"].contains(headParts[0]) {
            headParts.removeFirst()
        }
        guard headParts.count == 2, ["i8", "i16", "i32", "i64"].contains(headParts[0]) else { return nil }
        let type = headParts[0]
        let lhs = headParts[1]
        let rhs = pieces[1].trimmingCharacters(in: .whitespaces)
        guard !lhs.isEmpty, !rhs.isEmpty else { return nil }
        let metadata = pieces.count > 2
            ? ", " + pieces[2...].map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ")
            : ""
        let lhsConstant = isConstant(lhs)
        let rhsConstant = isConstant(rhs)
        guard !(lhsConstant && rhsConstant) else { return nil }
        guard random.chance(35) else { return nil }

        func name(_ tag: String) -> String {
            counter += 1
            return "%luros.\(tag).\(counter)"
        }

        switch op {
        case "add":
            let x = name("xor")
            let a = name("and")
            let s = name("shl")
            return [
                "  \(x) = xor \(type) \(lhs), \(rhs)",
                "  \(a) = and \(type) \(lhs), \(rhs)",
                "  \(s) = shl \(type) \(a), 1",
                "  \(resultName) = add \(type) \(x), \(s)\(metadata)",
            ]
        case "sub":
            var out: [String] = []
            let negated: String
            if rhsConstant {
                guard rhs != "0", let flipped = negateConstant(rhs), flipped != rhs else { return nil }
                negated = flipped
            } else {
                negated = name("neg")
                out.append("  \(negated) = sub \(type) 0, \(rhs)")
            }
            let x = name("xor")
            let a = name("and")
            let s = name("shl")
            out.append("  \(x) = xor \(type) \(lhs), \(negated)")
            out.append("  \(a) = and \(type) \(lhs), \(negated)")
            out.append("  \(s) = shl \(type) \(a), 1")
            out.append("  \(resultName) = add \(type) \(x), \(s)\(metadata)")
            return out
        case "xor":
            let o = name("or")
            let a = name("and")
            return [
                "  \(o) = or \(type) \(lhs), \(rhs)",
                "  \(a) = and \(type) \(lhs), \(rhs)",
                "  \(resultName) = sub \(type) \(o), \(a)\(metadata)",
            ]
        case "or":
            let x = name("xor")
            let a = name("and")
            return [
                "  \(x) = xor \(type) \(lhs), \(rhs)",
                "  \(a) = and \(type) \(lhs), \(rhs)",
                "  \(resultName) = add \(type) \(x), \(a)\(metadata)",
            ]
        case "and":
            let o = name("or")
            let x = name("xor")
            return [
                "  \(o) = or \(type) \(lhs), \(rhs)",
                "  \(x) = xor \(type) \(lhs), \(rhs)",
                "  \(resultName) = sub \(type) \(o), \(x)\(metadata)",
            ]
        case "mul":
            let constantText = lhsConstant ? lhs : (rhsConstant ? rhs : "")
            let other = lhsConstant ? rhs : lhs
            guard let value = Int64(constantText), value > 1, value <= 0xFFFF else { return nil }
            let bitWidth: Int = switch type {
            case "i8": 8
            case "i16": 16
            case "i32": 32
            case "i64": 64
            default: 0
            }
            if value & (value - 1) == 0 {
                // a power of two is one shift, which obfuscates nothing
                return nil
            }
            var out: [String] = []
            // a * (2^k - 1) = (a << k) - a
            if (value + 1) & value == 0 {
                let k = Int64.bitWidth - (value + 1).leadingZeroBitCount - 1
                guard k < bitWidth else { return nil }
                let s = name("shl")
                out.append("  \(s) = shl \(type) \(other), \(k)")
                out.append("  \(resultName) = sub \(type) \(s), \(other)\(metadata)")
                return out
            }
            let bits = (0 ..< 16).filter { value & (1 << Int64($0)) != 0 }
            guard (2 ... 3).contains(bits.count), bits.allSatisfy({ $0 < bitWidth }) else { return nil }
            var accumulated: String?
            for (index, bit) in bits.enumerated() {
                let shifted: String
                if bit == 0 {
                    shifted = other
                } else {
                    let s = name("shl")
                    out.append("  \(s) = shl \(type) \(other), \(bit)")
                    shifted = s
                }
                if let previous = accumulated {
                    if index == bits.count - 1 {
                        out.append("  \(resultName) = add \(type) \(previous), \(shifted)\(metadata)")
                    } else {
                        let sum = name("add")
                        out.append("  \(sum) = add \(type) \(previous), \(shifted)")
                        accumulated = sum
                    }
                } else {
                    accumulated = shifted
                }
            }
            return out.isEmpty ? nil : out
        default:
            return nil
        }
    }

    private static func isConstant(_ text: String) -> Bool {
        var t = text
        if t.hasPrefix("-") { t.removeFirst() }
        return !t.isEmpty && t.allSatisfy { $0.isNumber }
    }

    private static func negateConstant(_ text: String) -> String? {
        if text.hasPrefix("-") { return String(text.dropFirst()) }
        return "-" + text
    }
}

/// A tiny xorshift, seeded from the build's own random bytes, so a build's
/// obfuscation differs from the last one but is reproducible inside it.
struct IRRandom {
    private var state: UInt64

    init(seed: [UInt8]) {
        var value: UInt64 = 0x9E37_79B9_7F4A_7C15
        for byte in seed {
            value = (value ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        state = value == 0 ? 0x2545_F491_4F6C_DD1D : value
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(next() % span)
    }

    mutating func chance(_ percent: Int) -> Bool {
        Int(next() % 100) < percent
    }
}