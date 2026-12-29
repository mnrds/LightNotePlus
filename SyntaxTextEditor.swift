//
//  SyntaxTextEditor.swift
//  LightNote+
//
//  AppKit text view of the text editor: line numbers, highlighting,
//  per-tab undo, find bar and keyboard editing.
//
//  Created by mnrds
//

import SwiftUI
import AppKit

nonisolated enum TextLines {
    /// UTF-16 offset of every line start. Always has at least one element.
    static func starts(in text: NSString) -> [Int] {
        var starts = [0]
        var location = 0
        while location < text.length {
            var lineEnd = 0
            var contentsEnd = 0
            text.getLineStart(
                nil,
                end: &lineEnd,
                contentsEnd: &contentsEnd,
                for: NSRange(location: location, length: 0)
            )
            // The last line has no line break, so no line starts after it.
            guard lineEnd > contentsEnd else { break }
            starts.append(lineEnd)
            location = lineEnd
        }
        return starts
    }

    /// Index of the line that contains `location`.
    static func index(of location: Int, in starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= location {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return low
    }
}

// Line number gutter attached to an NSTextView's scroll view. It scrolls with
// the text, follows wrapped lines and widens automatically for 4+ digit numbers.
final class LineNumberRulerView: NSRulerView {
    var numberFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    var numberColor = NSColor.secondaryLabelColor
    var gutterColor = NSColor.clear
    /// Recounted only after the text changes, not while scrolling.
    private var cachedLineStarts: [Int]?

    init(scrollView: NSScrollView, textView: NSTextView) {
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 44
        // Views do not clip by default, so NSRulerView's edge line would
        // otherwise extend over the tab bar and toolbar above the editor.
        clipsToBounds = true

        scrollView.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(boundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        center.addObserver(
            self,
            selector: #selector(textChanged),
            name: NSText.didChangeNotification,
            object: textView
        )
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func boundsChanged() {
        needsDisplay = true
    }

    /// Also called directly when the text is replaced from code.
    @objc func textChanged() {
        cachedLineStarts = nil
        updateThickness()
        needsDisplay = true
    }

    private func lineStarts() -> [Int] {
        if let cachedLineStarts { return cachedLineStarts }
        let starts = TextLines.starts(in: (clientView as? NSTextView)?.textStorage?.mutableString ?? "")
        cachedLineStarts = starts
        return starts
    }

    func updateThickness() {
        let digits = max(3, String(lineStarts().count).count)
        let sample = String(repeating: "8", count: digits) as NSString
        let width = ceil(sample.size(withAttributes: [.font: numberFont]).width) + 20
        if abs(ruleThickness - width) > 0.5 {
            ruleThickness = width
        }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        gutterColor.setFill()
        bounds.fill()

        guard let textView = clientView as? NSTextView,
              let layoutManager = textView.layoutManager,
              let container = textView.textContainer,
              let length = textView.textStorage?.length,
              let scrollView else { return }

        let origin = textView.textContainerOrigin
        let visibleRect = scrollView.contentView.bounds
        let containerVisible = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: numberFont,
            .foregroundColor: numberColor
        ]

        func drawNumber(_ number: Int, lineRect: NSRect) {
            let y = convert(NSPoint(x: 0, y: lineRect.minY + origin.y), from: textView).y
            let label = "\(number)" as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(
                at: NSPoint(
                    x: bounds.width - size.width - 8,
                    y: y + (lineRect.height - size.height) / 2
                ),
                withAttributes: attributes
            )
        }

        let glyphRange = layoutManager.glyphRange(forBoundingRect: containerVisible, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let starts = lineStarts()

        for index in TextLines.index(of: charRange.location, in: starts)..<starts.count {
            guard starts[index] < length else { break }
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: starts[index])
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            if lineRect.minY > containerVisible.maxY { return }
            drawNumber(index + 1, lineRect: lineRect)
        }

        // Empty document, or a document that ends with a line break.
        let extraRect = layoutManager.extraLineFragmentRect
        if !extraRect.isEmpty {
            drawNumber(starts.count, lineRect: extraRect)
        }
    }
}

// Text view with ⌘B, automatic indentation and commands used by the menus.
final class SyntaxTextView: NSTextView {
    var onBold: (() -> Void)?

    /// The text editor in the frontmost window, also while the find bar has
    /// focus or the notes side is showing. Nil for windows such as Settings.
    static var current: SyntaxTextView? {
        find(in: NSApp.keyWindow?.contentView)
    }

    private static func find(in view: NSView?) -> SyntaxTextView? {
        guard let view else { return nil }
        if let textView = view as? SyntaxTextView { return textView }
        for subview in view.subviews {
            if let textView = find(in: subview) { return textView }
        }
        return nil
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard window?.firstResponder === self,
              modifiers == .command,
              event.charactersIgnoringModifiers?.lowercased() == "b" else {
            return super.performKeyEquivalent(with: event)
        }
        onBold?()
        return true
    }

    /// A new line starts with the same indentation as the current one.
    override func insertNewline(_ sender: Any?) {
        let source = string as NSString
        let selection = selectedRange()
        guard selection.location != NSNotFound, NSMaxRange(selection) <= source.length else {
            super.insertNewline(sender)
            return
        }
        let lineStart = source.lineRange(for: NSRange(location: selection.location, length: 0)).location
        var indentEnd = lineStart
        while indentEnd < selection.location,
              [0x20, 0x09].contains(source.character(at: indentEnd)) {
            indentEnd += 1
        }
        guard indentEnd > lineStart else {
            super.insertNewline(sender)
            return
        }
        let indent = source.substring(with: NSRange(location: lineStart, length: indentEnd - lineStart))
        insertText("\n" + indent, replacementRange: selection)
    }

    func performFind(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
    }

    /// Selects the start of a 1-based line; numbers past the end go to the last line.
    func goToLine(_ number: Int) {
        let source = string as NSString
        let starts = TextLines.starts(in: source)
        let location = starts[min(max(number, 1), starts.count) - 1]
        window?.makeFirstResponder(self)
        setSelectedRange(NSRange(location: location, length: 0))
        scrollRangeToVisible(NSRange(location: location, length: 0))
        let lineRange = source.lineRange(for: NSRange(location: location, length: 0))
        if lineRange.length > 0 {
            showFindIndicator(for: lineRange)
        }
    }
}

struct SyntaxTextEditor: NSViewRepresentable {
    let tabID: UUID
    let openTabIDs: Set<UUID>
    let text: String
    let theme: ThemeManager.Theme
    let themeColors: ThemeColors
    let fontSize: CGFloat
    let language: String?
    let supportsBold: Bool
    let onTextChange: (UUID, String) -> Void
    let onBoldAdded: () -> Void
    @Environment(\.isPaneActive) private var isPaneActive

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = SyntaxTextView()
        textView.delegate = context.coordinator
        textView.onBold = { [weak textView, weak coordinator = context.coordinator] in
            guard let textView else { return }
            coordinator?.toggleBold(in: textView)
        }
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        // Curly quotes, long dashes and autocorrection would break source code.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.layoutManager?.allowsNonContiguousLayout = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainerInset = NSSize(width: 5, height: 8)
        textView.textContainer?.widthTracksTextView = true

        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        // Always-visible scroll bar that can be dragged, even when the system
        // setting shows scroll bars only while scrolling.
        scrollView.autohidesScrollers = false
        scrollView.scrollerStyle = .legacy
        scrollView.drawsBackground = false
        scrollView.documentView = textView
        scrollView.isHidden = !isPaneActive

        let ruler = LineNumberRulerView(scrollView: scrollView, textView: textView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        context.coordinator.ruler = ruler
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? SyntaxTextView else { return }
        if scrollView.isHidden == isPaneActive {
            scrollView.isHidden = !isPaneActive
        }
        // NSScrollView switches back to overlay scrollers when the system
        // preference changes; keep the legacy (always visible) style.
        if scrollView.scrollerStyle != .legacy {
            scrollView.scrollerStyle = .legacy
        }
        // Draw the scroll bar for the app theme, not the system appearance;
        // otherwise a light knob is invisible on the light theme in Dark Mode.
        let appearanceName: NSAppearance.Name = theme == .light ? .aqua : .darkAqua
        if scrollView.appearance?.name != appearanceName {
            scrollView.appearance = NSAppearance(named: appearanceName)
        }

        let coordinator = context.coordinator
        coordinator.supportsBold = supportsBold
        coordinator.onTextChange = onTextChange
        coordinator.onBoldAdded = onBoldAdded

        // Typing updates this view on every keystroke, so each step below runs
        // only when its input has changed.
        let styleChanged = coordinator.updateStyle(
            theme: theme,
            themeColors: themeColors,
            fontSize: fontSize,
            in: textView
        )
        let languageChanged = coordinator.language != language
        coordinator.language = language
        let textReplaced = coordinator.show(
            text,
            tabID: tabID,
            openTabIDs: openTabIDs,
            in: textView,
            scrollView: scrollView
        )
        if styleChanged || languageChanged || textReplaced {
            coordinator.highlight(textView, afterTyping: false)
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelHighlighting()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        /// The text view is shared by all tabs; this is what each tab keeps.
        private final class TabState {
            let undoManager = UndoManager()
            var text = ""
            var selection = NSRange(location: 0, length: 0)
            var scrollOrigin = NSPoint.zero
        }

        var ruler: LineNumberRulerView?
        var language: String?
        var supportsBold = false
        var onTextChange: (UUID, String) -> Void = { _, _ in }
        var onBoldAdded: () -> Void = {}

        /// Above this many UTF-16 units, highlighting waits for a pause in
        /// typing and runs in the background.
        private static let synchronousHighlightLimit = 20_000
        private var tabStates: [UUID: TabState] = [:]
        private var tabID: UUID?
        /// Text currently in the text view.
        private var shownText = ""
        private var isApplyingChanges = false
        private var style: SyntaxHighlighter.Style?
        private var styleTheme: ThemeManager.Theme?
        private var highlightTask: Task<Void, Never>?

        private func state(for tabID: UUID) -> TabState {
            if let state = tabStates[tabID] { return state }
            let state = TabState()
            tabStates[tabID] = state
            return state
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            tabID.map { state(for: $0).undoManager }
        }

        /// Returns true when the theme or font size changed.
        func updateStyle(
            theme: ThemeManager.Theme,
            themeColors: ThemeColors,
            fontSize: CGFloat,
            in textView: NSTextView
        ) -> Bool {
            let themeChanged = styleTheme != theme
            let fontChanged = style?.font.pointSize != fontSize
            guard themeChanged || fontChanged else { return false }

            let style = SyntaxHighlighter.Style(theme: theme, fontSize: fontSize)
            self.style = style
            styleTheme = theme
            if fontChanged {
                textView.font = style.font
            }
            if themeChanged {
                textView.textColor = style.palette.text
                textView.insertionPointColor = style.palette.text
                textView.backgroundColor = NSColor(themeColors.editorBackground)
                textView.selectedTextAttributes = [
                    .backgroundColor: NSColor(themeColors.selection),
                    .foregroundColor: style.palette.text
                ]
            }
            textView.typingAttributes = style.baseAttributes
            if let ruler {
                ruler.numberFont = style.font
                ruler.numberColor = NSColor(themeColors.lineNumbers)
                ruler.gutterColor = textView.backgroundColor
                ruler.updateThickness()
                ruler.needsDisplay = true
            }
            return true
        }

        /// Shows a tab's text. Returns true when the text view was changed.
        func show(
            _ text: String,
            tabID newTabID: UUID,
            openTabIDs: Set<UUID>,
            in textView: NSTextView,
            scrollView: NSScrollView
        ) -> Bool {
            let tabChanged = tabID != newTabID
            guard tabChanged || shownText != text else { return false }

            isApplyingChanges = true
            defer { isApplyingChanges = false }
            if textView.hasMarkedText() {
                textView.inputContext?.discardMarkedText()
                textView.unmarkText()
            }
            textView.breakUndoCoalescing()

            if tabChanged {
                if scrollView.isFindBarVisible {
                    (textView as? SyntaxTextView)?.performFind(.hideFindInterface)
                }
                if let tabID {
                    let oldState = state(for: tabID)
                    oldState.text = shownText
                    oldState.selection = textView.selectedRange()
                    oldState.scrollOrigin = scrollView.contentView.bounds.origin
                }
                tabID = newTabID
                tabStates = tabStates.filter { openTabIDs.contains($0.key) }
            }

            let newState = state(for: newTabID)
            // Undo steps are only valid for the exact text they were made in.
            if !tabChanged || newState.text != text {
                newState.undoManager.removeAllActions()
            }
            let selection = tabChanged ? newState.selection : textView.selectedRange()
            let scrollOrigin = tabChanged
                ? newState.scrollOrigin
                : scrollView.contentView.bounds.origin

            textView.textStorage?.setAttributedString(
                NSAttributedString(string: text, attributes: style?.baseAttributes)
            )
            shownText = text
            let length = textView.textStorage?.length ?? 0
            let location = min(selection.location, length)
            textView.setSelectedRange(
                NSRange(location: location, length: min(selection.length, length - location))
            )
            ruler?.textChanged()

            if let container = textView.textContainer {
                textView.layoutManager?.ensureLayout(for: container)
                textView.sizeToFit()
            }
            let clipView = scrollView.contentView
            let constrained = clipView.constrainBoundsRect(
                NSRect(origin: scrollOrigin, size: clipView.bounds.size)
            )
            clipView.scroll(to: constrained.origin)
            scrollView.reflectScrolledClipView(clipView)
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingChanges,
                  let tabID,
                  let textView = notification.object as? NSTextView else { return }
            var text = textView.string
            text.makeContiguousUTF8()
            shownText = text
            onTextChange(tabID, text)
            highlight(textView, afterTyping: true)
        }

        func cancelHighlighting() {
            highlightTask?.cancel()
        }

        func highlight(_ textView: NSTextView, afterTyping: Bool) {
            highlightTask?.cancel()
            guard let style else { return }
            let text = shownText
            let language = language

            if (textView.textStorage?.length ?? 0) <= Self.synchronousHighlightLimit {
                apply(
                    SyntaxHighlighter.highlight(text: text, language: language, style: style),
                    to: textView
                )
                return
            }
            highlightTask = Task { [weak self, weak textView] in
                if afterTyping {
                    do {
                        try await Task.sleep(for: .milliseconds(150))
                    } catch {
                        return
                    }
                }
                let result = await Task.detached(priority: .userInitiated) {
                    SyntaxHighlighter.highlight(text: text, language: language, style: style)
                }.value
                guard !Task.isCancelled, let self, let textView else { return }
                self.apply(result, to: textView)
            }
        }

        /// Writes only the attributes that differ, so layout is redone just for
        /// the parts whose highlighting changed.
        private func apply(_ result: SyntaxHighlighter.Result, to textView: NSTextView) {
            let formattedText = result.attributedText
            // Text being composed (IME, dead keys) is highlighted once committed.
            guard let textStorage = textView.textStorage,
                  !textView.hasMarkedText(),
                  formattedText.length > 0,
                  formattedText.length == textStorage.length else { return }

            textStorage.beginEditing()
            formattedText.enumerateAttributes(
                in: NSRange(location: 0, length: formattedText.length)
            ) { attributes, range, _ in
                var location = range.location
                let rangeEnd = NSMaxRange(range)

                while location < rangeEnd {
                    var currentRange = NSRange()
                    let currentAttributes = textStorage.attributes(
                        at: location,
                        effectiveRange: &currentRange
                    )
                    let updateEnd = min(rangeEnd, NSMaxRange(currentRange))
                    var changedAttributes: [NSAttributedString.Key: Any] = [:]

                    for key in [NSAttributedString.Key.font, .foregroundColor] {
                        guard let newValue = attributes[key] as? NSObject,
                              (currentAttributes[key] as? NSObject)?.isEqual(newValue) != true else {
                            continue
                        }
                        changedAttributes[key] = newValue
                    }
                    if !changedAttributes.isEmpty {
                        textStorage.addAttributes(
                            changedAttributes,
                            range: NSRange(location: location, length: updateEnd - location)
                        )
                    }
                    location = updateEnd
                }
            }
            textStorage.endEditing()
        }

        func toggleBold(in textView: NSTextView) {
            guard supportsBold, !textView.hasMarkedText() else {
                NSSound.beep()
                return
            }
            guard let edit = MarkdownBold.toggle(
                in: textView.string,
                selection: textView.selectedRange()
            ) else { return }
            if edit.range.length > 0 || !edit.replacement.isEmpty {
                textView.insertText(edit.replacement, replacementRange: edit.range)
            }
            textView.setSelectedRange(edit.selection)
            if edit.addsBold {
                onBoldAdded()
            }
        }
    }
}
