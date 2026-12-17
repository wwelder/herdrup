import UniformTypeIdentifiers

/// WHICH OF A PASTED OR DROPPED ITEM'S TYPES IS THE FILE, from the item's type identifiers
/// in the order its source offered them (highest fidelity first). Read from metadata only.
///
/// The rule comes from what real copies put on the pasteboard (`PastedTypesTests`, recorded
/// from Safari, Photos and Files):
/// - A **file url** names the file, whatever else is offered beside it.
/// - **Files** (iPad) marks a copied file with `com.apple.DocumentManager.FINode.File` before
///   the file's own type, which can be text (a .txt, a .json): that type is the file.
/// - Otherwise a **file format**: data with a filename extension that is not text, a link, a
///   contact card or a rich-text form of a selection. A document outranks the images offered
///   beside it (previews, a Finder icon).
/// - **Auxiliary data**, a data type no file can have (no filename extension: a link's title
///   `public.url-name`, its LinkPresentation metadata, a text selection's ranges, bare
///   `public.data`), describes what else is offered. It is the file only when the item offers
///   nothing else: no text, no link, no file format.
public enum PastedTypes {
    /// Files' mark on a copied file (undeclared: `UTType` does not know it).
    public static let filesItem = "com.apple.DocumentManager.FINode.File"

    /// The type to stage of one item, nil when the item is not a file.
    public static func fileType(_ identifiers: [String]) -> UTType? {
        let types = identifiers.compactMap { UTType($0) }
        if let url = types.first(where: { $0.conforms(to: .fileURL) }) { return url }
        if identifiers.contains(filesItem), let named = types.first(where: isData) { return named }
        let formats = types.filter(isFileFormat)
        if let format = formats.first(where: { !$0.conforms(to: .image) })
            ?? formats.first(where: { $0 != .icns }) ?? formats.first {
            return format
        }
        if types.contains(where: { $0.conforms(to: .text) || $0.conforms(to: .url) || isData($0) && !isAuxiliary($0) }) {
            return nil
        }
        return types.first(where: isAuxiliary)
    }

    /// Whether one type, on its own, is a file a reader would attach: a file url or a format.
    public static func isAttachment(_ type: UTType) -> Bool {
        type.conforms(to: .fileURL) || isFileFormat(type)
    }

    private static func isData(_ type: UTType) -> Bool {
        type.conforms(to: .data) || type.conforms(to: .package)
    }

    private static func isAuxiliary(_ type: UTType) -> Bool {
        isData(type) && type.preferredFilenameExtension == nil
            && !type.conforms(to: .text) && !type.conforms(to: .url) && type != .flatRTFD
    }

    /// A Safari bookmark is a saved link (macOS declares it, with `.webbookmark`).
    private static let bookmark = UTType("com.apple.safari.bookmark")

    private static func isFileFormat(_ type: UTType) -> Bool {
        guard isData(type), type.preferredFilenameExtension != nil else { return false }
        return !type.conforms(to: .text) && !type.conforms(to: .url) && !type.conforms(to: .vCard)
            && type != .rtf && type != .flatRTFD && type != .webArchive
            && !(bookmark.map(type.conforms(to:)) ?? false)
    }
}
