import AppKit
import Carbon.HIToolbox
import CoreGraphics

private enum Timing {
    static let characterDelay: TimeInterval = 0.09
    static let restInterval: TimeInterval = 5
    static let restDelay: TimeInterval = 1

    static func nextDelay(now: TimeInterval, lastRest: inout TimeInterval) -> TimeInterval {
        if now + characterDelay - lastRest >= restInterval {
            lastRest = now + characterDelay + restDelay
            return characterDelay + restDelay
        }
        return characterDelay
    }
}

private func keyboardEvents(for scalar: Unicode.Scalar) -> (CGEvent, CGEvent)? {
    let isReturn = scalar == "\n"
    let key = isReturn ? CGKeyCode(kVK_Return) : CGKeyCode(0)
    guard
        let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
        let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
    else { return nil }

    down.flags = []
    up.flags = []
    if !isReturn {
        let units = Array(String(scalar).utf16)
        units.withUnsafeBufferPointer { buffer in
            down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
            up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
        }
    }
    return (down, up)
}

private func normalizedScalars(_ input: String) -> [Unicode.Scalar] {
    Array(input.replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n").unicodeScalars)
}

private struct TypingSession {
    let target: pid_t
    let scalars: [Unicode.Scalar]
    var position = 0
    var lastRest = ProcessInfo.processInfo.systemUptime
}

@MainActor
private final class HTKApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private let editor = NSTextView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let accessStatus = NSTextField(labelWithString: "")
    private let startButton = NSButton(title: "Начать через 3 сек.", target: nil, action: nil)
    private var testPanel: NSPanel?
    private var testField: NSTextView?
    private let testSample = "Ab_09\nПривет"
    private var pending: DispatchWorkItem?
    private var session: TypingSession?
    private var handler: EventHandlerRef?
    private var hotkeys: [EventHotKeyRef] = []
    private let signature: OSType = 0x48544B4D

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
        buildMenu()
        let haveHotkeys = registerHotkeys()
        status.stringValue = haveHotkeys
            ? "F3 открывает это окно. F4 запускает или останавливает набор."
            : "Горячие клавиши заняты. Используйте меню «Ввод» или кнопку запуска."
        showEditor()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showEditor()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshAccessStatus()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pending?.cancel()
        for key in hotkeys { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    private func buildWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 610, height: 380),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "HTK"
        window.minSize = NSSize(width: 460, height: 270)
        window.delegate = self
        window.center()

        let label = NSTextField(labelWithString: "Текст для посимвольного ввода")
        label.font = .systemFont(ofSize: 15, weight: .semibold)

        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = editor
        editor.frame = scroll.contentView.bounds
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.setAccessibilityLabel("Текст для ввода")

        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2
        accessStatus.textColor = .secondaryLabelColor

        let permission = NSButton(title: "Разрешить ввод", target: self, action: #selector(requestAccess))
        let test = NSButton(title: "Проверить ввод", target: self, action: #selector(testTyping))
        let stop = NSButton(title: "Стоп", target: self, action: #selector(stopTyping))
        startButton.target = self
        startButton.action = #selector(startDelayed)
        startButton.bezelStyle = .rounded
        let spacer = NSView()
        let controls = NSStackView(views: [permission, test, spacer, stop, startButton])
        controls.orientation = .horizontal
        controls.spacing = 8

        let layout = NSStackView(views: [label, scroll, accessStatus, status, controls])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 12
        layout.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(layout)
        window.contentView = content
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            layout.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            layout.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            layout.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            scroll.widthAnchor.constraint(equalTo: layout.widthAnchor),
            status.widthAnchor.constraint(equalTo: layout.widthAnchor),
            controls.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 105)
        ])
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Завершить HTK", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let edit = NSMenu(title: "Правка")
        for (title, selector, shortcut) in [
            ("Отменить", "undo:", "z"), ("Вырезать", "cut:", "x"),
            ("Скопировать", "copy:", "c"), ("Вставить", "paste:", "v"),
            ("Выбрать всё", "selectAll:", "a")
        ] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: shortcut)
        }
        let editItem = NSMenuItem()
        editItem.submenu = edit
        main.addItem(editItem)

        let typing = NSMenu(title: "Ввод")
        for (title, selector) in [
            ("Открыть окно HTK", #selector(showEditor)),
            ("Начать через 3 секунды", #selector(startDelayed)),
            ("Остановить ввод", #selector(stopTyping))
        ] {
            typing.addItem(withTitle: title, action: selector, keyEquivalent: "").target = self
        }
        let typingItem = NSMenuItem()
        typingItem.submenu = typing
        main.addItem(typingItem)
        NSApp.mainMenu = main
    }

    private func registerHotkeys() -> Bool {
        var type = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)
        )
        let result = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier
                )
                guard status == noErr, identifier.signature == 0x48544B4D else {
                    return OSStatus(eventNotHandledErr)
                }
                let app = Unmanaged<HTKApp>.fromOpaque(context).takeUnretainedValue()
                let id = identifier.id
                DispatchQueue.main.async { app.handleHotkey(id) }
                return noErr
            },
            1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard result == noErr else { return false }

        for (key, id) in [(kVK_F3, UInt32(3)), (kVK_F4, UInt32(4))] {
            var reference: EventHotKeyRef?
            let result = RegisterEventHotKey(
                UInt32(key), 0, EventHotKeyID(signature: signature, id: id),
                GetApplicationEventTarget(), 0, &reference
            )
            if result == noErr, let reference { hotkeys.append(reference) }
        }
        return hotkeys.count == 2
    }

    private func handleHotkey(_ id: UInt32) {
        if id == 3 {
            showEditor()
        } else if session != nil || pending != nil {
            stopTyping()
        } else if NSApp.isActive {
            startDelayed()
        } else {
            beginTyping()
        }
    }

    @objc private func showEditor() {
        if session != nil || pending != nil { stopTyping() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        refreshAccessStatus()
    }

    private func refreshAccessStatus() {
        accessStatus.stringValue = CGPreflightPostEventAccess()
            ? "Разрешение на ввод есть"
            : "Разрешение на ввод отсутствует"
    }

    @objc private func requestAccess() {
        if CGPreflightPostEventAccess() || CGRequestPostEventAccess() {
            status.stringValue = "Отправка клавиатурных событий разрешена."
        } else {
            status.stringValue = "Разрешите HTK в «Конфиденциальность и безопасность → Универсальный доступ»."
            if let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(settings)
            }
        }
        refreshAccessStatus()
    }

    @objc private func startDelayed() {
        guard session == nil, pending == nil else { return }
        guard canStart(text: editor.string) else { return }
        status.stringValue = "Переключитесь в целевое поле. Ввод начнётся через 3 секунды."
        NSApp.hide(nil)
        schedule(after: 3) { self.beginTyping() }
    }

    @objc private func testTyping() {
        guard session == nil, pending == nil, canStart(text: testSample) else { return }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 155),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        panel.title = "Проверка ввода HTK"
        panel.isReleasedWhenClosed = false
        let instructions = NSTextField(labelWithString: "Ожидается две строки: Ab_09 и Привет")
        instructions.frame = NSRect(x: 14, y: 116, width: 370, height: 22)
        let receipt = NSTextView(frame: NSRect(x: 14, y: 13, width: 372, height: 94))
        receipt.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
        receipt.isRichText = false
        receipt.isAutomaticTextReplacementEnabled = false
        receipt.setAccessibilityLabel("Результат проверки ввода")
        panel.contentView?.addSubview(instructions)
        panel.contentView?.addSubview(receipt)
        panel.center()
        testPanel?.close()
        testPanel = panel
        testField = receipt
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(receipt)
        schedule(after: 0.25) {
            self.session = TypingSession(
                target: ProcessInfo.processInfo.processIdentifier, scalars: normalizedScalars(self.testSample)
            )
            self.typeNext()
        }
    }

    private func canStart(text: String) -> Bool {
        guard !text.isEmpty else {
            showEditor()
            status.stringValue = "Введите текст в окно HTK."
            return false
        }
        guard CGPreflightPostEventAccess() else {
            showEditor()
            status.stringValue = "Нажмите «Разрешить ввод» и дайте HTK доступ в настройках macOS."
            return false
        }
        return true
    }

    private func beginTyping() {
        let text = editor.string
        guard canStart(text: text) else { return }
        guard let target = NSWorkspace.shared.frontmostApplication,
              target.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            showEditor()
            status.stringValue = "Сначала выберите поле в другом приложении."
            return
        }
        session = TypingSession(target: target.processIdentifier, scalars: normalizedScalars(text))
        status.stringValue = "Идёт ввод в \(target.localizedName ?? "активное приложение"). F4 останавливает набор."
        typeNext()
    }

    private func typeNext() {
        guard var current = session else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == current.target else {
            finish("Ввод остановлен: активное приложение изменилось.")
            return
        }
        let isTest = current.target == ProcessInfo.processInfo.processIdentifier
        if isTest && (NSApp.keyWindow !== testPanel || testPanel?.firstResponder !== testField) {
            finish("Проверка остановлена: тестовое поле потеряло фокус.")
            return
        }
        guard current.position < current.scalars.count else {
            if isTest {
                let success = testField?.string == testSample
                let result = success ? "Проверка пройдена" : "Проверка не пройдена"
                testPanel?.title = result
                finish(result)
            } else {
                finish("Отправлено символов: \(current.position).")
            }
            return
        }
        guard let (down, up) = keyboardEvents(for: current.scalars[current.position]) else {
            finish("Ввод остановлен: не удалось создать клавиатурное событие.")
            return
        }

        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        current.position += 1
        let delay = Timing.nextDelay(now: ProcessInfo.processInfo.systemUptime, lastRest: &current.lastRest)
        session = current
        schedule(after: delay) { self.typeNext() }
    }

    private func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            action()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    @objc private func stopTyping() {
        finish("Ввод остановлен.")
    }

    private func finish(_ message: String) {
        pending?.cancel()
        pending = nil
        session = nil
        status.stringValue = message
    }
}

private func selfTest() {
    precondition(normalizedScalars("a\r\nб\rc\n").map(\.value) == [97, 10, 1073, 10, 99, 10])
    for scalar in "aЖ😀\n".unicodeScalars {
        let (down, up) = keyboardEvents(for: scalar)!
        precondition(down.type == .keyDown && up.type == .keyUp)
        if scalar == "\n" {
            precondition(down.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Return))
        } else {
            var units = [UniChar](repeating: 0, count: 4)
            var count = 0
            units.withUnsafeMutableBufferPointer { buffer in
                down.keyboardGetUnicodeString(
                    maxStringLength: buffer.count, actualStringLength: &count, unicodeString: buffer.baseAddress
                )
            }
            precondition(Array(units.prefix(count)) == Array(String(scalar).utf16))
        }
    }
    var previousRest: TimeInterval = 0
    precondition(Timing.nextDelay(now: 0, lastRest: &previousRest) == 0.09)
    precondition(Timing.nextDelay(now: 4.98, lastRest: &previousRest) == 1.09)
    precondition(abs(previousRest - 6.07) < 0.001)
    print("PASS: Unicode, Return, CRLF and timing")
}

if CommandLine.arguments.contains("--self-test") {
    selfTest()
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = HTKApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
