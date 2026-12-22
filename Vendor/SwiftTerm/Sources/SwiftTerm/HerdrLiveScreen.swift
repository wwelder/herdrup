//
//  HerdrLiveScreen.swift
//  SwiftTerm
//
//  herdr: the text of the live screen, which the app keeps so the next cold start can
//  draw the pane's last screen before the stream answers.
//

extension Terminal {
    /// herdr: the live screen's rows as text, top first, each trimmed on the right: the
    /// rows the program draws on (`lines [yBase..<yBase+rows]`), not the viewport, so a
    /// reader scrolled into history does not change them. Blank rows are kept, an erased
    /// screen included: it is all blank rows.
    ///
    /// Read through `getCharacter (for:)`: a cell holding a character outside the Basic
    /// Multilingual Plane, or a grapheme cluster (an emoji, a letter with a combining
    /// mark), stores a terminal-local index that only this terminal can turn back into its
    /// text. The empty cell after a wide character is skipped, not read as a NUL.
    public func liveScreenRows () -> [String] {
        let lines = buffer.lines
        let start = min (buffer.yBase, lines.count)
        let end = min (buffer.yBase + buffer.rows, lines.count)
        return (start..<end).map {
            lines [$0].translateToString (trimRight: true, skipNullCellsFollowingWide: true,
                                          characterProvider: { self.getCharacter (for: $0) })
        }
    }

    /// The rows of the live screen a program uses: down to the last one with text, or the
    /// cursor's. Read from the bottom, so a full screen ends at the first look.
    public func usedScreenRows () -> Int {
        let floor = min (buffer.y + 1, rows)
        for row in stride (from: rows - 1, through: floor, by: -1) where buffer.yBase + row < buffer.lines.count {
            // The screen's own columns: a row laid out wider keeps cells to the right of them,
            // which the program cannot erase.
            let text = buffer.lines [buffer.yBase + row].translateToString (
                trimRight: true, startCol: 0, endCol: cols, characterProvider: { self.getCharacter (for: $0) })
            if !text.allSatisfy ({ $0.isWhitespace || $0 == "\0" }) { return row + 1 }
        }
        return floor
    }

    /// The newest `count` rows, history included, ending at the last used one.
    public func newestRows (_ count: Int) -> [String] {
        let end = min (buffer.yBase + usedScreenRows (), buffer.lines.count)
        return (max (0, end - count)..<end).map {
            buffer.lines [$0].translateToString (trimRight: true, skipNullCellsFollowingWide: true,
                                                 characterProvider: { self.getCharacter (for: $0) })
        }
    }

    /// The rows that have scrolled off above the live screen.
    public var historyRows: Int { buffer.yBase }

    /// The rows from the oldest one kept to the last one in use, where the newest output ends.
    /// A full-screen program owns its whole grid, blank rows included.
    public var tailRows: Int {
        isCurrentBufferAlternate ? buffer.lines.count : min (buffer.yBase + usedScreenRows (), buffer.lines.count)
    }
}
