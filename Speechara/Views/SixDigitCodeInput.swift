import AppKit
import SwiftUI

struct SixDigitCodeInput: NSViewRepresentable {
    static let length = 6
    static let gap: CGFloat = 8
    @Binding var code: String
    let label: String
    let submit: () -> Void

    func makeNSView(context: Context) -> CodeRow { CodeRow() }

    func updateNSView(_ row: CodeRow, context: Context) {
        row.onChange = { code = $0 }
        row.submit = submit
        row.configure(code: code, label: label, enabled: context.environment.isEnabled)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CodeRow, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: CodeRow.side(for: width))
    }
}

private final class DigitField: NSTextField {
    var focusChanged: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            currentEditor()?.selectAll(nil)
            focusChanged?()
        }
        return accepted
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        currentEditor()?.selectAll(nil)
    }
}

final class CodeRow: NSView, NSTextFieldDelegate {
    private static let length = SixDigitCodeInput.length
    private static let gap = SixDigitCodeInput.gap
    private let fields = (0..<length).map { _ in DigitField() }
    private(set) var code = ""
    var onChange: ((String) -> Void)?
    var submit: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for (index, field) in fields.enumerated() {
            field.tag = index
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = .monospacedDigitSystemFont(ofSize: 28, weight: .bold)
            field.alignment = .center
            field.usesSingleLineMode = true
            field.baseWritingDirection = .leftToRight
            field.contentType = .oneTimeCode
            field.delegate = self
            field.focusChanged = { [weak self] in self?.needsDisplay = true }
            addSubview(field)
        }
    }

    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    static func side(for width: CGFloat) -> CGFloat {
        max(0, (width - CGFloat(length - 1) * gap) / CGFloat(length))
    }

    private func box(_ index: Int) -> NSRect {
        let size = Self.side(for: bounds.width)
        return NSRect(x: CGFloat(index) * (size + Self.gap), y: (bounds.height - size) / 2,
                      width: size, height: size)
    }

    override func layout() {
        super.layout()
        for field in fields {
            let rect = box(field.tag)
            let height = field.intrinsicContentSize.height
            field.frame = NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = dark ? NSColor(red: 0.23, green: 0.83, blue: 1, alpha: 1) : NSColor.systemBlue
        for field in fields {
            let focused = field.currentEditor() != nil
            let rect = box(field.tag).insetBy(dx: 1.5, dy: 1.5)
            let path = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
            if focused {
                accent.withAlphaComponent(0.14).setStroke()
                path.lineWidth = 4
                path.stroke()
            }
            let fill = dark ? NSColor.white.withAlphaComponent(0.045) : NSColor.white
            (focused ? accent.withAlphaComponent(0.09) : fill).setFill()
            path.fill()
            (focused ? accent : NSColor.labelColor.withAlphaComponent(0.18)).setStroke()
            path.lineWidth = focused ? 1.6 : 1
            path.stroke()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { requestFocus() }
    }

    func configure(code: String, label: String, enabled: Bool) {
        let refocus = enabled && fields.first?.isEnabled == false
        self.code = code
        for field in fields {
            field.isEnabled = enabled
            field.setAccessibilityLabel("\(label) \(field.tag + 1)")
        }
        alphaValue = enabled ? 1 : 0.58
        render()
        if refocus { requestFocus() }
    }

    private func requestFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.focus(self.code.count == Self.length ? 0 : self.code.count)
        }
    }

    private func focus(_ index: Int) {
        let field = fields[min(max(index, 0), code.count, Self.length - 1)]
        guard field.isEnabled else { return }
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil else { return nil }
        let local = convert(point, from: superview)
        guard let index = fields.indices.first(where: { box($0).contains(local) }) else { return self }
        return fields[min(index, code.count)]
    }

    private func render() {
        let digits = Array(code)
        for field in fields {
            let text = field.tag < digits.count ? String(digits[field.tag]) : ""
            if field.stringValue != text { field.stringValue = text }
        }
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ notification: Notification) { needsDisplay = true }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        replace(at: field.tag, with: field.stringValue)
    }

    private func replace(at index: Int, with input: String) {
        let digits = input.filter { $0.isASCII && $0.isNumber }.prefix(Self.length)
        guard !digits.isEmpty else {
            if input.isEmpty { remove(at: index) }
            else {
                render()
                focus(index)
            }
            return
        }
        let start = digits.count == Self.length ? 0 : min(index, code.count)
        let end = start + digits.count
        code = String((code.prefix(start) + digits + code.dropFirst(end)).prefix(Self.length))
        onChange?(code)
        render()
        focus(end)
    }

    private func remove(at index: Int) {
        guard !code.isEmpty else { return }
        let position = min(index, code.count - 1)
        code.remove(at: code.index(code.startIndex, offsetBy: position))
        onChange?(code)
        render()
        focus(position)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.moveLeft(_:)): focus(control.tag - 1)
        case #selector(NSResponder.moveRight(_:)): focus(control.tag + 1)
        case #selector(NSResponder.deleteBackward(_:)): remove(at: control.tag)
        case #selector(NSResponder.deleteForward(_:)):
            if control.tag < code.count { remove(at: control.tag) }
        case #selector(NSResponder.insertNewline(_:)):
            if code.count == Self.length { submit?() }
        default: return false
        }
        return true
    }
}
