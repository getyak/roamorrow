import SwiftUI
import UIKit
#if DEBUG
import OSLog
#endif

enum CompanionDesktopReturnAction: Equatable {
    case system, send, newline

    static func resolve(_ key: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags, hasMarkedText: Bool) -> Self {
        guard key == .keyboardReturnOrEnter || key == .keypadEnter, !hasMarkedText else { return .system }
        switch modifiers.intersection([.shift, .command, .control, .alternate]) {
        case [], .command: return .send
        case .shift: return .newline
        default: return .system
        }
    }
}

/// Keeps native focus and IME ownership in one editor while SwiftUI lays out the composer.
struct CompanionTextEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var isComposing: Bool
    let isActive: Bool
    let maximumLines: Int
    let label: String
    var keyboardHint: String? = nil
    var onKeyboardSend: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> EditorView {
        let view = EditorView()
        view.backgroundColor = .clear
        view.textColor = UIColor(CompanionHomeStyle.ink)
        view.tintColor = UIColor(CompanionHomeStyle.accent)
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = onKeyboardSend == nil
            ? UIEdgeInsets(top: 9, left: 0, bottom: 9, right: 0)
            : UIEdgeInsets(top: 11, left: 15, bottom: 7, right: 15)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = true
        view.alwaysBounceVertical = false
        view.accessibilityIdentifier = "companion.composer"
        context.coordinator.connect(to: view)
        return view
    }

    func updateUIView(_ view: EditorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.editor = self
        view.accessibilityLabel = label
        view.accessibilityHint = keyboardHint
        view.isUserInteractionEnabled = isActive
        coordinator.applyText(to: view)
        coordinator.applyFocus(to: view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: EditorView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let font = uiView.font else { return nil }
        let inset = uiView.textContainerInset.top + uiView.textContainerInset.bottom
        let minimumHeight = max(40, ceil(font.lineHeight + inset))
        let maximumHeight = ceil(font.lineHeight * CGFloat(maximumLines) + inset)
        let contentHeight = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: max(minimumHeight, min(maximumHeight, ceil(contentHeight))))
    }

    static func dismantleUIView(_ view: EditorView, coordinator: Coordinator) {
        view.delegate = nil
        view.onAttach = nil
        view.onTextStateChange = nil
        view.onWillEdit = nil
        view.onSend = nil
        view.resignFirstResponder()
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var editor: CompanionTextEditor
        private var synchronizedText: String
        private var isApplyingText = false

        init(_ editor: CompanionTextEditor) {
            self.editor = editor
            synchronizedText = editor.text
        }

        func connect(to view: EditorView) {
            view.delegate = self
            view.onAttach = { [weak self] in self?.applyFocus(to: $0) }
            view.onTextStateChange = { [weak self] in self?.publishText(from: $0) }
            view.onWillEdit = { [weak self] view in
                guard let self, !view.isUpdatingMarkedText, editor.text != synchronizedText else { return }
                applyText(to: view)
            }
            if editor.onKeyboardSend != nil {
                view.onSend = { [weak self] view in
                    guard let self, editor.isActive else { return }
                    publishText(from: view)
                    editor.onKeyboardSend?()
                }
            }
        }

        func applyText(to view: EditorView) {
            guard view.markedTextRange == nil else { return }
            let updatedText = editor.text
            synchronizedText = updatedText
            guard view.text != updatedText else { return }
            isApplyingText = true
            defer { isApplyingText = false }
            let selection = view.selectedRange
            let previousLength = (view.text ?? "").utf16.count
            let newLength = updatedText.utf16.count
            view.text = updatedText
            let location = selection.location == previousLength && selection.length == 0
                ? newLength : min(selection.location, newLength)
            view.selectedRange = NSRange(location: location, length: min(selection.length, newLength - location))
        }

        func applyFocus(to view: EditorView) {
            guard view.window != nil, view.isFirstResponder != (editor.isActive && editor.isFocused) else { return }
            Task { @MainActor [weak self, weak view] in
                guard let self, let view, view.window != nil, view.delegate === self else { return }
                let shouldFocus = editor.isActive && editor.isFocused
                if shouldFocus && !view.isFirstResponder { view.becomeFirstResponder() }
                else if !shouldFocus && view.isFirstResponder { view.resignFirstResponder() }
            }
        }

        func publishText(from view: EditorView) {
            guard !isApplyingText, !view.isUpdatingMarkedText else { return }
            let hasMarkedText = view.markedTextRange != nil
            if editor.isComposing != hasMarkedText { editor.isComposing = hasMarkedText }
            view.invalidateIntrinsicContentSize()
            guard !hasMarkedText else { return }
            // A restored or cleared draft takes precedence over provisional editor text.
            guard editor.text == synchronizedText else { applyText(to: view); return }
            let value = view.text ?? ""
            synchronizedText = value
            if editor.text != value { editor.text = value }
        }

        func textViewDidChange(_ textView: UITextView) {
            if let view = textView as? EditorView { publishText(from: view) }
        }

        func textViewDidBeginEditing(_ textView: UITextView) { editor.isFocused = true }

        #if DEBUG
        func textViewShouldEndEditing(_ textView: UITextView) -> Bool {
            (textView as? EditorView)?.traceFocusEnd("delegate-end")
            return true
        }
        #endif

        func textViewDidEndEditing(_ textView: UITextView) {
            if let view = textView as? EditorView { publishText(from: view) }
            editor.isFocused = false
        }
    }

    @MainActor
    final class EditorView: UITextView {
        var onAttach: ((EditorView) -> Void)?
        var onTextStateChange: ((EditorView) -> Void)?
        var onWillEdit: ((EditorView) -> Void)?
        var onSend: ((EditorView) -> Void)?
        private(set) var isUpdatingMarkedText = false
        private var handledPresses: Set<UIPress> = []
        private lazy var returnCommands: [UIKeyCommand] = {
            let modifiers: [UIKeyModifierFlags] = [[], .shift, .command]
            return modifiers.map { flags in
                let command = UIKeyCommand(input: "\r", modifierFlags: flags, action: #selector(handleReturnCommand(_:)))
                command.wantsPriorityOverSystemBehavior = true
                return command
            }
        }()

        override var keyCommands: [UIKeyCommand]? {
            guard canHandleReturn else { return super.keyCommands }
            return returnCommands + (super.keyCommands ?? [])
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(handleReturnCommand(_:)) { return canHandleReturn }
            return super.canPerformAction(action, withSender: sender)
        }

        private var canHandleReturn: Bool {
            onSend != nil && isFirstResponder && isUserInteractionEnabled && markedTextRange == nil && !isUpdatingMarkedText
        }

        // Catalyst may deliver Enter as a command instead of a hardware press.
        @objc private func handleReturnCommand(_ command: UIKeyCommand) {
            guard canHandleReturn else { return }
            onWillEdit?(self)
            let action = CompanionDesktopReturnAction.resolve(.keyboardReturnOrEnter, modifiers: command.modifierFlags,
                                                               hasMarkedText: false)
            performReturnAction(action)
        }

        private func performReturnAction(_ action: CompanionDesktopReturnAction) {
            switch action {
            case .send: onSend?(self)
            case .newline: insertText("\n")
            case .system: break
            }
        }

        #if DEBUG
        private static let traceFocusEndEnabled = ProcessInfo.processInfo.environment["ROAMORROW_CI_CHAT_FOCUS_STACKS"] == "1"
        private static let focusLog = Logger(subsystem: "com.solocompass.voice-composer", category: "focus")

        func traceFocusEnd(_ event: String) {
            guard Self.traceFocusEndEnabled else { return }
            let caller = Thread.callStackSymbols.prefix(24).joined(separator: " | ")
            Self.focusLog.notice("event=\(event, privacy: .public) caller=\(caller, privacy: .public)")
        }

        @discardableResult
        override func resignFirstResponder() -> Bool {
            if isFirstResponder { traceFocusEnd("responder-resign") }
            return super.resignFirstResponder()
        }
        #endif

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onAttach?(self) }
        }

        // The store can clear an accepted draft before SwiftUI updates the view.
        // Reconcile before UIKit applies the next native edit.
        override func insertText(_ text: String) {
            onWillEdit?(self)
            super.insertText(text)
        }

        override func deleteBackward() {
            onWillEdit?(self)
            super.deleteBackward()
        }

        override func paste(_ sender: Any?) {
            onWillEdit?(self)
            super.paste(sender)
        }

        override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
            onWillEdit?(self)
            updateMarkedText { super.setMarkedText(markedText, selectedRange: selectedRange) }
        }

        override func unmarkText() {
            updateMarkedText { super.unmarkText() }
        }

        private func updateMarkedText(_ update: () -> Void) {
            let wasUpdating = isUpdatingMarkedText
            isUpdatingMarkedText = true
            update()
            isUpdatingMarkedText = wasUpdating
            if !wasUpdating { onTextStateChange?(self) }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard canHandleReturn else {
                super.pressesBegan(presses, with: event)
                return
            }
            onWillEdit?(self)
            for press in presses where !handledPresses.contains(press) {
                guard let key = press.key else { continue }
                let action = CompanionDesktopReturnAction.resolve(key.keyCode, modifiers: key.modifierFlags,
                                                                   hasMarkedText: markedTextRange != nil)
                guard action != .system else { continue }
                handledPresses.insert(press)
                performReturnAction(action)
            }
            let unhandled = presses.subtracting(handledPresses)
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }

        override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let unhandled = presses.subtracting(handledPresses)
            if !unhandled.isEmpty { super.pressesChanged(unhandled, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let unhandled = presses.subtracting(handledPresses)
            handledPresses.subtract(presses)
            if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let unhandled = presses.subtracting(handledPresses)
            handledPresses.subtract(presses)
            if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
        }
    }
}
