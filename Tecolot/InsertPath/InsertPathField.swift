import AppKit
import SwiftUI

/// AppKit-backed single-line path input field with pixel-aligned inline ghost completion
/// and exact caret-position tracking for Right Arrow folder navigation.
struct InsertPathField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let ghostSuffix: String?
    let focusCount: Int
    let caretToEndCount: Int

    let onTextChange: (String) -> Void
    let onCaretAtEndChanged: (Bool) -> Void
    let onMoveSelection: (Int) -> Void
    let onPageMove: (Int) -> Void
    let onTab: () -> Bool
    let onRightArrowAtEnd: () -> Bool
    let onCommit: () -> Void
    let onCancel: () -> Void
    let onRemoveRecent: () -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> InsertPathTextField {
        let field = InsertPathTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = .labelColor
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel("Path")
        field.stringValue = text
        field.placeholderAttributedString = Self.styledPlaceholder(placeholder)
        field.ghostSuffix = ghostSuffix
        field.onSelectionDidChange = { [weak coordinator = context.coordinator] isAtEnd in
            coordinator?.parent.onCaretAtEndChanged(isAtEnd)
        }
        context.coordinator.textField = field
        return field
    }

    func updateNSView(_ nsView: InsertPathTextField, context: Context) {
        context.coordinator.parent = self

        if nsView.stringValue != text {
            context.coordinator.isProgrammaticUpdate = true
            nsView.stringValue = text
            context.coordinator.isProgrammaticUpdate = false
        }

        if nsView.placeholderString != placeholder {
            nsView.placeholderAttributedString = Self.styledPlaceholder(placeholder)
        }

        nsView.ghostSuffix = ghostSuffix

        if context.coordinator.lastFocusCount != focusCount {
            context.coordinator.lastFocusCount = focusCount
            let shouldMoveToEnd = context.coordinator.lastCaretToEndCount != caretToEndCount
            if shouldMoveToEnd {
                context.coordinator.lastCaretToEndCount = caretToEndCount
            }
            nsView.focusField(moveCaretToEnd: shouldMoveToEnd || !text.isEmpty)
        } else if context.coordinator.lastCaretToEndCount != caretToEndCount {
            context.coordinator.lastCaretToEndCount = caretToEndCount
            nsView.placeCaretAtEnd()
        }

        nsView.updateGhostOverlay()
    }

    private static func styledPlaceholder(_ text: String) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InsertPathField
        weak var textField: InsertPathTextField?
        var isProgrammaticUpdate = false
        var lastFocusCount = -1
        var lastCaretToEndCount = -1

        init(parent: InsertPathField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let field = notification.object as? InsertPathTextField else {
                return
            }
            parent.onTextChange(field.stringValue)
            field.reportCaretPosition()
            field.updateGhostOverlay()
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? InsertPathTextField else {
                return
            }
            field.attachFieldEditorObservers()
            field.reportCaretPosition()
            field.updateGhostOverlay()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }

            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveSelection(1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveSelection(-1)
                return true
            case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)):
                parent.onPageMove(1)
                return true
            case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)):
                parent.onPageMove(-1)
                return true
            case #selector(NSResponder.insertTab(_:)):
                _ = parent.onTab()
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                return true
            case #selector(NSResponder.moveRight(_:)):
                if isCaretAtEnd(in: textView), parent.onRightArrowAtEnd() {
                    return true
                }
                return false
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)):
                parent.onCommit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            case #selector(NSResponder.deleteToBeginningOfLine(_:)):
                if parent.onRemoveRecent() {
                    return true
                }
                return false
            default:
                return false
            }
        }

        private func isCaretAtEnd(in textView: NSTextView) -> Bool {
            let selection = textView.selectedRange()
            return selection.length == 0 && selection.location == (textView.string as NSString).length
        }
    }
}

/// Custom `NSTextField` that renders non-interactive inline ghost completion text right after the
/// typed query and notifies when the field editor's caret moves to or away from the end.
@MainActor
final class InsertPathTextField: NSTextField {
    var ghostSuffix: String? {
        didSet {
            if ghostSuffix != oldValue {
                updateGhostOverlay()
            }
        }
    }

    var onSelectionDidChange: ((Bool) -> Void)?

    private let ghostLabel = GhostCompletionLabel(labelWithString: "")
    private var selectionObserver: NSObjectProtocol?
    private var boundsObserver: NSObjectProtocol?
    private var lastReportedCaretAtEnd: Bool?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureGhostLabel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        if let selectionObserver {
            NotificationCenter.default.removeObserver(selectionObserver)
        }
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
    }

    private func configureGhostLabel() {
        ghostLabel.isEditable = false
        ghostLabel.isSelectable = false
        ghostLabel.isBordered = false
        ghostLabel.drawsBackground = false
        ghostLabel.lineBreakMode = .byTruncatingTail
        ghostLabel.usesSingleLineMode = true
        ghostLabel.textColor = .secondaryLabelColor
        ghostLabel.font = .systemFont(ofSize: 13)
        ghostLabel.isHidden = true
        ghostLabel.setAccessibilityElement(false)
        addSubview(ghostLabel)
    }

    override func layout() {
        super.layout()
        updateGhostOverlay()
    }

    func focusField(moveCaretToEnd: Bool) {
        guard let window else {
            return
        }
        window.makeFirstResponder(self)
        attachFieldEditorObservers()
        if moveCaretToEnd {
            placeCaretAtEnd()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.firstResponder === self.currentEditor() else {
                    return
                }
                self.placeCaretAtEnd()
            }
        } else {
            reportCaretPosition()
            updateGhostOverlay()
        }
    }

    func placeCaretAtEnd() {
        guard let editor = currentEditor() as? NSTextView else {
            return
        }
        let end = (editor.string as NSString).length
        editor.selectedRange = NSRange(location: end, length: 0)
        editor.scrollRangeToVisible(NSRange(location: end, length: 0))
        reportCaretPosition()
        updateGhostOverlay()
    }

    var isCaretAtEnd: Bool {
        guard let editor = currentEditor() as? NSTextView else {
            return true
        }
        let selection = editor.selectedRange()
        return selection.length == 0 && selection.location == (editor.string as NSString).length
    }

    var hasMarkedText: Bool {
        (currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    func attachFieldEditorObservers() {
        if let selectionObserver {
            NotificationCenter.default.removeObserver(selectionObserver)
            self.selectionObserver = nil
        }
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        guard let editor = currentEditor() as? NSTextView else {
            return
        }
        selectionObserver = NotificationCenter.default.addObserver(
            forName: NSTextView.didChangeSelectionNotification,
            object: editor,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reportCaretPosition()
                self?.updateGhostOverlay()
            }
        }
        if let clipView = editor.superview as? NSClipView {
            clipView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateGhostOverlay()
                }
            }
        }
    }

    func reportCaretPosition() {
        let atEnd = isCaretAtEnd
        if lastReportedCaretAtEnd != atEnd {
            lastReportedCaretAtEnd = atEnd
            onSelectionDidChange?(atEnd)
        }
    }

    func updateGhostOverlay() {
        // Keep the ghost overlay above the field editor's clip view.
        if ghostLabel.superview !== self || subviews.last !== ghostLabel {
            ghostLabel.removeFromSuperview()
            addSubview(ghostLabel, positioned: .above, relativeTo: nil)
        }

        let typed = stringValue
        guard
            !typed.isEmpty,
            let suffix = ghostSuffix,
            !suffix.isEmpty,
            isCaretAtEnd,
            !hasMarkedText else {
            ghostLabel.isHidden = true
            return
        }

        let activeFont = font ?? .systemFont(ofSize: 13)
        ghostLabel.font = activeFont
        ghostLabel.stringValue = suffix

        let originX: CGFloat
        let textRect: NSRect
        if
            let editor = currentEditor() as? NSTextView,
            let layoutManager = editor.layoutManager,
            let textContainer = editor.textContainer {
            layoutManager.ensureLayout(for: textContainer)
            let glyphRange = layoutManager.glyphRange(for: textContainer)
            let bounding = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            let editorEndPoint = NSPoint(
                x: editor.textContainerOrigin.x + bounding.maxX,
                y: editor.textContainerOrigin.y + bounding.minY
            )
            let converted = convert(editorEndPoint, from: editor)
            // Account for the 2pt default horizontal padding inside NSTextField's label cell.
            originX = converted.x - 2
            textRect = NSRect(
                x: originX,
                y: converted.y,
                width: max(0, bounds.width - originX),
                height: max(bounding.height, activeFont.boundingRectForFont.height)
            )
        } else {
            let cellRect = cell?.titleRect(forBounds: bounds) ?? bounds
            let typedWidth = (typed as NSString).size(withAttributes: [.font: activeFont]).width
            originX = cellRect.minX + typedWidth
            textRect = NSRect(
                x: originX,
                y: cellRect.minY,
                width: max(0, bounds.width - originX),
                height: cellRect.height
            )
        }

        guard textRect.width >= 4 else {
            ghostLabel.isHidden = true
            return
        }
        ghostLabel.frame = textRect
        ghostLabel.isHidden = false
    }
}

private final class GhostCompletionLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
