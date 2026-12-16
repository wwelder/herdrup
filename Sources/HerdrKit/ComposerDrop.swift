import Foundation

/// How a composer splits what is dropped (or pasted) on it, decided per item BEFORE
/// anything loads: files and images go to staging, text is typed into the field, and
/// whatever cannot be taken now is named in one note instead of disappearing.
///
/// Here rather than beside the composer because the app target cannot run on CI.
public enum ComposerDrop {
    public enum Kind: Equatable { case file, text, other }

    public struct Plan: Equatable {
        /// Item indices to stage, in drop order, at most the free slots.
        public var files: [Int] = []
        /// Item indices to type into the field, in drop order.
        public var texts: [Int] = []
        /// Why no file could be taken, when a file was refused for that reason.
        public var refusal: String?
        /// Note fragments for items skipped before loading.
        public var skipped: [String] = []

        public var takesAnything: Bool { !files.isEmpty || !texts.isEmpty }
    }

    /// `fileRefusal`: why the composer takes no file right now (nil: it does).
    /// `room`: free attachment slots. `takesText`: the field is editable (not dictating).
    public static func plan(_ kinds: [Kind], room: Int, limit: Int,
                            fileRefusal: String?, takesText: Bool) -> Plan {
        var plan = Plan()
        var refused = 0, overLimit = 0, textOff = 0, other = 0
        for (index, kind) in kinds.enumerated() {
            switch kind {
            case .file:
                if fileRefusal != nil { refused += 1 }
                else if plan.files.count < room { plan.files.append(index) }
                else { overLimit += 1 }
            case .text:
                if takesText { plan.texts.append(index) } else { textOff += 1 }
            case .other:
                other += 1
            }
        }
        if refused > 0 { plan.refusal = fileRefusal }
        if overLimit > 0 { plan.skipped.append("\(overLimit) over the \(limit)-file limit") }
        if textOff > 0 { plan.skipped.append(count(textOff, "text item") + " during dictation") }
        if other > 0 { plan.skipped.append(count(other, "item") + " that can't be attached") }
        return plan
    }

    /// The one note a whole drop leaves: the refusal, then every skip. nil when all landed.
    public static func note(refusal: String?, skipped: [String]) -> String? {
        var parts: [String] = []
        if let refusal { parts.append(refusal) }
        if !skipped.isEmpty { parts.append("Skipped: " + skipped.joined(separator: "; ") + ".") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
}
