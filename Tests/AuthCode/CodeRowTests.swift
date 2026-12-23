import AppKit

@main
struct CodeRowTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 466, height: 71),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let row = CodeRow()
        let fields = row.subviews.compactMap { $0 as? NSTextField }
        var value = ""
        var submissions = 0
        row.onChange = { value = $0 }
        row.submit = { submissions += 1 }
        func refresh(enabled: Bool = true) {
            row.configure(code: value, label: "Code", enabled: enabled)
        }
        func editor() -> NSTextView { window.firstResponder as! NSTextView }
        func enter(_ text: String) {
            editor().insertText(text, replacementRange: editor().selectedRange())
            refresh()
            precondition(fields.map(\.stringValue).joined() == value)
        }
        func command(_ selector: Selector) {
            editor().doCommand(by: selector)
            refresh()
        }
        refresh()
        window.contentView = row
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        precondition(fields.count == 6 && fields[0].currentEditor() != nil)
        precondition(CodeRow.side(for: 466) == 71)
        enter("0")
        enter("1")
        enter("x")
        precondition(value == "01" && fields[2].currentEditor() != nil)
        command(#selector(NSResponder.insertNewline(_:)))
        precondition(submissions == 0)
        command(#selector(NSResponder.deleteBackward(_:)))
        precondition(value == "0" && fields[1].currentEditor() != nil)
        enter("1 2-345")
        precondition(value == "012345" && fields[5].currentEditor() != nil)
        command(#selector(NSResponder.moveLeft(_:)))
        enter("8")
        precondition(value == "012385")
        command(#selector(NSResponder.moveLeft(_:)))
        command(#selector(NSResponder.moveRight(_:)))
        command(#selector(NSResponder.deleteBackward(_:)))
        precondition(value == "01238")
        enter("123 456")
        precondition(value == "123456")
        command(#selector(NSResponder.insertNewline(_:)))
        precondition(submissions == 1)
        refresh(enabled: false)
        precondition(fields.allSatisfy { !$0.isEnabled })
        value = ""
        refresh()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        precondition(fields[0].currentEditor() != nil && fields.allSatisfy { $0.stringValue.isEmpty })
        enter("000000")
        precondition(value == "000000")
        print("PASS six code fields, autofocus, keyboard, deletion, paste, submit, leading zeros and reset")
    }
}
