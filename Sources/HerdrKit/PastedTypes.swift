#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers

/// WHICH OF A PASTED OR DROPPED ITEM'S TYPES IS THE FILE, from the item's type identifiers
/// in the order its source offered them (highest fidelity first). Read from metadata only.
///
/// The rule comes from what real copies put on the pasteboard (`PastedTypesTests`, recorded
/// from Safari, Photos and Files):
/// - A **file url** names the file, whatever else is offered beside it.
/// - **Files** (iPad) marks a copied file with `com.apple.DocumentManager.FINode.File` before
///   the file's own type, which can be text (a .txt, a .json): the first type after the mark
///   is the file.
/// - Otherwise **data or a package** that is not text, a link, a contact card, a rich-text
///   form of a selection or **auxiliary**. A document outranks the images offered beside it
///   (previews, a Finder icon).
/// - **Auxiliary** types are named, never inferred: each describes something else offered in
///   the same item (`auxiliary`). One is the file only when the item offers nothing else: no
///   text, no link, no other data. A type not named here is a file, as before: an unknown
///   companion errs toward attaching, never toward losing a file.
public enum PastedTypes {
    /// Files' mark on a copied file (undeclared: `UTType` does not know it).
    public static let filesItem = "com.apple.DocumentManager.FINode.File"

    /// Companions recorded beside links and text selections (#53's review rounds; macOS
    /// declares them all as plain data), and bare `public.data`, the type of anything.
    private static let auxiliary: [UTType] = [
        "public.url-name",                                   // a link's title
        "com.apple.linkpresentation.metadata",               // a link's preview
        "com.apple.safari.bookmark",                         // a link saved by Safari (macOS)
        "com.apple.cocoa.pasteboard.multiple-text-selection", // a selection's ranges
    ].compactMap { UTType($0) }

    /// The type to stage of one item, nil when the item is not a file.
    public static func fileType(_ identifiers: [String]) -> UTType? {
        let types = identifiers.compactMap { UTType($0) }
        if let url = types.first(where: { $0.conforms(to: .fileURL) }) { return url }
        if let mark = identifiers.firstIndex(of: filesItem),
           let named = identifiers[(mark + 1)...].lazy.compactMap({ UTType($0) }).first(where: isData) {
            return named
        }
        let files = types.filter(isFile)
        if let file = files.first(where: { !$0.conforms(to: .image) })
            ?? files.first(where: { $0 != .icns }) ?? files.first {
            return file
        }
        if types.contains(where: { $0.conforms(to: .text) || $0.conforms(to: .url) || isData($0) && !isAuxiliary($0) }) {
            return nil
        }
        return types.first(where: isAuxiliary)
    }

    /// Whether one type, on its own, is a file a reader would attach: a file url or a file.
    public static func isAttachment(_ type: UTType) -> Bool {
        type.conforms(to: .fileURL) || isFile(type)
    }

    private static func isData(_ type: UTType) -> Bool {
        type.conforms(to: .data) || type.conforms(to: .package)
    }

    private static func isAuxiliary(_ type: UTType) -> Bool {
        type == .data || auxiliary.contains { type.conforms(to: $0) }
    }

    private static func isFile(_ type: UTType) -> Bool {
        guard isData(type), !isAuxiliary(type) else { return false }
        return !type.conforms(to: .text) && !type.conforms(to: .url) && !type.conforms(to: .vCard)
            && type != .rtf && type != .flatRTFD && type != .webArchive
    }
}
#endif
