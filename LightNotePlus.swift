//
//  LightNotePlus.swift
//  App entry point, menu commands, and shared find/zoom state.
//
//  LightNotePlus/
//  ├── LightNote+/                              # Source files
//  │   ├── LightNotePlus.swift                     # App entry point, commands, FindState, ZoomState
//  │   ├── TextEditor.swift                        # ContentView: text editor with toolbar, tabs, and editor
//  │   ├── SyntaxTextEditor.swift                  # Text view: line numbers, highlighting, undo, find bar
//  │   ├── TabManager.swift                        # Tab system for multiple files
//  │   ├── SyntaxHighlighter.swift                 # Syntax highlighting (framework)
//  │   ├── MarkdownBold.swift                      # Bold (**text**) in the text editor
//  │   ├── ThemeManager.swift                      # Dark/light theme management
//  │   ├── AppSettings.swift                       # App settings (theme, notes font size, notes folder)
//  │   ├── NoteView/                               # Notes side of the app
//  │   │   ├── NoteView.swift                         # Main Notes view: layout, toolbar, sheets
//  │   │   ├── NoteTabBar.swift                       # Open note tabs
//  │   │   ├── NoteSidebar.swift                      # Sidebar: headings, note tree, search
//  │   │   ├── NoteEditorPane.swift                   # Formatting toolbar, editor/preview layout, status bar
//  │   │   ├── NoteMarkdownEditor.swift               # Markdown text editor
//  │   │   ├── NoteMarkdownPreview.swift              # Rendered Markdown preview
//  │   │   ├── NoteMarkdownPreviewCoordinator.swift   # Preview interaction and Markdown write-back
//  │   │   ├── NoteMarkdownRendering.swift            # Markdown <-> attributed text conversion
//  │   │   ├── NotePreviewTextView.swift              # Preview text view and Markdown blocks
//  │   │   ├── NoteFormatting.swift                   # Formatting requests and shared helpers
//  │   │   ├── NoteDocument.swift                     # Open note text, word counts, search index
//  │   │   ├── NotesWorkspaceModel.swift              # Notes folder, organization, saving
//  │   │   └── NoteSearch.swift                       # Find in note (⌘F)
//  │   ├── Assets.xcassets/                        # App icon and colors
//  │   └── info.plist                              # App configuration
//  └── light-note-plus.xcodeproj/               # Xcode project files
//
// Created by mnrds
//

import SwiftUI
import Combine

final class FindState: ObservableObject {
    /// Find in note. The text editor uses the text view's own find bar.
    @Published var isPresented = false
    @Published var isGoToLinePresented = false
}

final class ZoomState: ObservableObject {
    @Published private(set) var fontSize: CGFloat = 12

    func zoomIn() {
        fontSize = min(fontSize + 2, 48)
    }

    func zoomOut() {
        fontSize = max(fontSize - 2, 8)
    }

    func reset() {
        fontSize = 12
    }
}

@main
struct SimpleNotepadApp: App {
    @StateObject private var themeManager = ThemeManager()
    @StateObject private var tabManager = TabManager()
    @StateObject private var findState = FindState()
    @StateObject private var zoomState = ZoomState()
    @StateObject private var notesWorkspace = NotesWorkspaceModel()
    @AppStorage("showsNotesView") private var showsNotesView = AppOpeningView.startsInNotes

    init() {
        // The app has its own tabs; system window tabs would also use ⌃⇥.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(themeManager)
                .environmentObject(tabManager)
                .environmentObject(findState)
                .environmentObject(zoomState)
                .environmentObject(notesWorkspace)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open…") {
                    if showsNotesView {
                        Task { await notesWorkspace.openNoteWithPanel() }
                    } else {
                        Task { await tabManager.openFile() }
                    }
                }
                .keyboardShortcut("o", modifiers: .command)

                Menu("Open Recent") {
                    ForEach(tabManager.recentFiles, id: \.self) { url in
                        Button(url.lastPathComponent) {
                            showsNotesView = false
                            Task { await tabManager.openFile(at: url) }
                        }
                        .help(url.path)
                    }
                    Divider()
                    Button("Clear Menu", action: tabManager.clearRecentFiles)
                        .disabled(tabManager.recentFiles.isEmpty)
                }

                Button("New Tab", action: tabManager.newTab)
                    .keyboardShortcut("t", modifiers: .command)
                    .disabled(showsNotesView)
            }

            CommandGroup(after: .pasteboard) {
                Button("Indent Selection") {
                    IndentSelectionCommand.indent()
                }
                .keyboardShortcut("]", modifiers: .command)

                Button("Outdent Selection") {
                    IndentSelectionCommand.outdent()
                }
                .keyboardShortcut("[", modifiers: .command)
            }

            CommandGroup(after: .textEditing) {
                Button("Find…") {
                    if showsNotesView {
                        findState.isPresented = true
                    } else {
                        SyntaxTextView.current?.performFind(.showFindInterface)
                    }
                }
                .keyboardShortcut("f", modifiers: .command)

                Group {
                    Button("Find and Replace…") {
                        SyntaxTextView.current?.performFind(.showReplaceInterface)
                    }
                    .keyboardShortcut("f", modifiers: [.command, .option])

                    Button("Find Next") {
                        SyntaxTextView.current?.performFind(.nextMatch)
                    }
                    .keyboardShortcut("g", modifiers: .command)

                    Button("Find Previous") {
                        SyntaxTextView.current?.performFind(.previousMatch)
                    }
                    .keyboardShortcut("g", modifiers: [.command, .shift])

                    Button("Go to Line…") {
                        findState.isGoToLinePresented = true
                    }
                    .keyboardShortcut("l", modifiers: .command)
                }
                .disabled(showsNotesView)
            }

            CommandGroup(after: .toolbar) {
                Button("Zoom In") {
                    zoomState.zoomIn()
                }
                .keyboardShortcut("+", modifiers: .command)

                Button("Zoom Out") {
                    zoomState.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Actual Size") {
                    zoomState.reset()
                }
                .keyboardShortcut("0", modifiers: .command)

                Divider()

                Group {
                    Button("Next Tab") {
                        tabManager.selectAdjacentTab(offset: 1)
                    }
                    .keyboardShortcut(.tab, modifiers: .control)

                    Button("Previous Tab") {
                        tabManager.selectAdjacentTab(offset: -1)
                    }
                    .keyboardShortcut(.tab, modifiers: [.control, .shift])
                }
                .disabled(showsNotesView)
            }

            CommandGroup(replacing: .saveItem) {
                Button("Save") {
                    if showsNotesView {
                        notesWorkspace.saveCurrentNote()
                    } else {
                        Task { await tabManager.saveCurrentTab() }
                    }
                }
                .keyboardShortcut("s", modifiers: .command)

                Button("Save As…") {
                    Task { await tabManager.saveCurrentTabAs() }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(showsNotesView)

                Divider()

                Button("Close Tab", action: closeTab)
                    .keyboardShortcut("w", modifiers: .command)

                Button("Close Window") {
                    NSApp.keyWindow?.performClose(nil)
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            }
        }

        Settings {
            AppSettings()
                .environmentObject(themeManager)
                .environmentObject(notesWorkspace)
        }
    }

    /// ⌘W closes a tab, or the window when there is no tab left to close.
    private func closeTab() {
        let isEditorWindow = SyntaxTextView.current != nil
        if isEditorWindow, showsNotesView, notesWorkspace.selectedNoteURL != nil {
            notesWorkspace.closeNoteTabRequests.send()
        } else if isEditorWindow, !showsNotesView, !tabManager.hasOnlyEmptyTab {
            tabManager.closeCurrentTab()
        } else {
            NSApp.keyWindow?.performClose(nil)
        }
    }

    private enum IndentSelectionCommand {
        private static let indentWidth = 4

        /// Removes one tab or up to four spaces from each selected line.
        static func outdent() {
            guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
            let content = textView.string as NSString
            let selection = textView.selectedRange()
            guard selection.location != NSNotFound,
                  NSMaxRange(selection) <= content.length else { return }

            let linesRange = content.lineRange(for: selection)
            let replacement = NSMutableString()
            var newStart = selection.location
            var newEnd = NSMaxRange(selection)
            var location = linesRange.location
            while location < NSMaxRange(linesRange) {
                let lineRange = content.lineRange(for: NSRange(location: location, length: 0))
                var removed = 0
                if content.character(at: location) == 0x09 {
                    removed = 1
                } else {
                    while removed < min(indentWidth, lineRange.length),
                          content.character(at: location + removed) == 0x20 {
                        removed += 1
                    }
                }
                newStart -= min(removed, max(0, selection.location - location))
                newEnd -= min(removed, max(0, NSMaxRange(selection) - location))
                replacement.append(content.substring(with: NSRange(
                    location: location + removed,
                    length: lineRange.length - removed
                )))
                location = NSMaxRange(lineRange)
            }
            guard replacement.length < linesRange.length else { return }
            textView.insertText(replacement, replacementRange: linesRange)
            textView.setSelectedRange(NSRange(location: newStart, length: newEnd - newStart))
        }

        static func indent() {
            guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return }

            let content = textView.string as NSString
            let selection = textView.selectedRange()
            guard selection.location != NSNotFound,
                  selection.location <= content.length else { return }

            let selectionEnd = min(NSMaxRange(selection), content.length)
            var lastSelectedCharacter = selectionEnd
            if selection.length > 0,
               lastSelectedCharacter > selection.location,
               content.character(at: lastSelectedCharacter - 1) == 10 {
                lastSelectedCharacter -= 1
            }

            let firstLineRange = content.lineRange(
                for: NSRange(location: selection.location, length: 0)
            )
            let lastLineRange = content.lineRange(
                for: NSRange(location: lastSelectedCharacter, length: 0)
            )
            let linesRange = NSRange(
                location: firstLineRange.location,
                length: NSMaxRange(lastLineRange) - firstLineRange.location
            )
            let replacement = NSMutableString(
                string: content.substring(with: linesRange)
            )

            var lineStarts = [firstLineRange.location]
            var lineRange = firstLineRange
            while NSMaxRange(lineRange) < NSMaxRange(linesRange) {
                lineRange = content.lineRange(
                    for: NSRange(location: NSMaxRange(lineRange), length: 0)
                )
                lineStarts.append(lineRange.location)
            }

            for lineStart in lineStarts.reversed() {
                replacement.insert("    ", at: lineStart - linesRange.location)
            }

            textView.insertText(replacement, replacementRange: linesRange)
            textView.setSelectedRange(
                NSRange(location: linesRange.location, length: replacement.length)
            )
        }
    }
}
