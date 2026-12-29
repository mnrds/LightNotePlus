//
//  MarkdownBold.swift
//  LightNote+
//
//  Finds and toggles Markdown bold (**text**) for the text editor.
//
//  Created by mnrds
//

import Foundation

nonisolated enum MarkdownBold {
    static let marker = "**"
    private static let markerLength = 2

    struct Match {
        /// The whole run, including both markers.
        let range: NSRange
        let contentRange: NSRange
    }

    struct Edit {
        let range: NSRange
        let replacement: String
        /// Selection after the replacement.
        let selection: NSRange
        /// False when bold was removed or the caret only moved.
        let addsBold: Bool
    }

    // A single-line **run** whose content does not start or end with whitespace.
    private static let expression = try! NSRegularExpression(
        pattern: #"(?<![\\*])\*\*(?=\S)(.+?)(?<=\S)\*\*(?!\*)"#
    )

    static func matches(in text: String, range: NSRange? = nil) -> [Match] {
        let searchRange = range ?? NSRange(location: 0, length: (text as NSString).length)
        return expression.matches(in: text, range: searchRange).map {
            Match(range: $0.range, contentRange: $0.range(at: 1))
        }
    }

    /// Bolds the selection, or removes bold when all of it is already bold.
    /// Markdown bold cannot span paragraphs, so each selected line is handled
    /// separately. Without a selection, inserts an empty pair around the caret.
    static func toggle(in text: String, selection: NSRange) -> Edit? {
        let source = text as NSString
        guard selection.location != NSNotFound,
              NSMaxRange(selection) <= source.length else { return nil }
        return selection.length == 0
            ? toggleAtCaret(selection.location, in: text)
            : toggleSelection(selection, in: text)
    }

    private static func toggleAtCaret(_ caret: Int, in text: String) -> Edit? {
        let source = text as NSString
        let emptyPair = NSRange(location: caret - markerLength, length: markerLength * 2)
        if emptyPair.location >= 0,
           NSMaxRange(emptyPair) <= source.length,
           source.substring(with: emptyPair) == marker + marker {
            return Edit(
                range: emptyPair,
                replacement: "",
                selection: NSRange(location: emptyPair.location, length: 0),
                addsBold: false
            )
        }

        let lineRange = source.lineRange(for: NSRange(location: caret, length: 0))
        if let match = matches(in: text, range: lineRange).first(where: {
            $0.contentRange.location <= caret && caret <= NSMaxRange($0.contentRange)
        }) {
            // At the end of the run, ⌘B ends bold typing: step past the marker.
            if caret == NSMaxRange(match.contentRange) {
                let end = NSRange(location: NSMaxRange(match.range), length: 0)
                return Edit(range: end, replacement: "", selection: end, addsBold: false)
            }
            return Edit(
                range: match.range,
                replacement: source.substring(with: match.contentRange),
                selection: NSRange(location: caret - markerLength, length: 0),
                addsBold: false
            )
        }

        return Edit(
            range: NSRange(location: caret, length: 0),
            replacement: marker + marker,
            selection: NSRange(location: caret + markerLength, length: 0),
            addsBold: true
        )
    }

    private static func toggleSelection(_ selection: NSRange, in text: String) -> Edit? {
        let source = text as NSString
        let selectionEnd = NSMaxRange(selection)
        var pieces: [(range: NSRange, matches: [Match])] = []
        var location = selection.location
        while location < selectionEnd {
            let lineRange = source.lineRange(for: NSRange(location: location, length: 0))
            let end = min(NSMaxRange(lineRange), selectionEnd)
            let range = trimmed(NSRange(location: location, length: end - location), in: source)
            if range.length > 0 {
                pieces.append((range, matches(in: text, range: lineRange)))
            }
            location = end
        }
        guard let first = pieces.first, let last = pieces.last else { return nil }

        func enclosingMatch(_ piece: (range: NSRange, matches: [Match])) -> Match? {
            piece.matches.first { NSIntersectionRange($0.range, piece.range) == piece.range }
        }
        let removesBold = pieces.allSatisfy { enclosingMatch($0) != nil }

        var insertions: [Int] = []
        var deletions: [Int] = []
        for piece in pieces {
            if let match = enclosingMatch(piece) {
                if removesBold {
                    deletions += [match.range.location, NSMaxRange(match.contentRange)]
                }
                continue
            }
            // Merge runs touched by the selection into one, so markers never nest.
            var start = piece.range.location
            var end = NSMaxRange(piece.range)
            for match in piece.matches where NSIntersectionRange(match.range, piece.range).length > 0 {
                start = min(start, match.range.location)
                end = max(end, NSMaxRange(match.range))
                deletions += [match.range.location, NSMaxRange(match.contentRange)]
            }
            insertions += [start, end]
        }

        let affected = insertions + deletions.flatMap { [$0, $0 + markerLength] }
        guard let editStart = affected.min(), let editEnd = affected.max() else { return nil }
        let editRange = NSRange(location: editStart, length: editEnd - editStart)

        // Copy the edited range, skipping deleted markers and adding new ones.
        let deletedStarts = Set(deletions)
        let insertedPositions = Set(insertions)
        let result = NSMutableString()
        var newStart = 0
        var newEnd = 0
        var position = editStart
        var copyStart = editStart
        let selectedStart = first.range.location
        let selectedEnd = NSMaxRange(last.range)
        func flush(upTo end: Int) {
            guard end > copyStart else { return }
            result.append(source.substring(with: NSRange(location: copyStart, length: end - copyStart)))
            copyStart = end
        }
        while position <= editEnd {
            let opens = insertedPositions.contains(position)
            if opens || deletedStarts.contains(position)
                || position == selectedStart || position == selectedEnd {
                flush(upTo: position)
            }
            // The selection covers the text between the new markers.
            if position == selectedEnd { newEnd = editStart + result.length }
            if opens { result.append(marker) }
            if position == selectedStart { newStart = editStart + result.length }
            if deletedStarts.contains(position) {
                // A selection edge inside a removed marker moves to its position.
                for skipped in position..<(position + markerLength) {
                    if skipped == selectedStart { newStart = editStart + result.length }
                    if skipped == selectedEnd { newEnd = editStart + result.length }
                }
                position += markerLength
                copyStart = position
            } else {
                position += 1
            }
        }
        // Selection edges outside the edited range (already-bold outer lines).
        let delta = result.length - editRange.length
        if selectedStart < editStart { newStart = selectedStart }
        if selectedEnd > editEnd { newEnd = selectedEnd + delta }

        return Edit(
            range: editRange,
            replacement: result as String,
            selection: NSRange(location: newStart, length: max(0, newEnd - newStart)),
            addsBold: !removesBold
        )
    }

    private static func trimmed(_ range: NSRange, in source: NSString) -> NSRange {
        let visible = CharacterSet.whitespacesAndNewlines.inverted
        let first = source.rangeOfCharacter(from: visible, range: range)
        guard first.location != NSNotFound else { return NSRange(location: range.location, length: 0) }
        let last = source.rangeOfCharacter(from: visible, options: .backwards, range: range)
        return NSRange(location: first.location, length: NSMaxRange(last) - first.location)
    }
}
