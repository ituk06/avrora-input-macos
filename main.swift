import AppKit
import Carbon.HIToolbox
import CoreGraphics
import QuartzCore
import UniformTypeIdentifiers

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

private func canSend(to target: pid_t, foreground: pid_t?) -> Bool {
    target > 0 && target == foreground
}

private struct BackgroundChoice {
    let id: String
    let title: String
    let url: URL
}

@MainActor
private final class WallpaperView: NSView {
    private let imageView = NSImageView()
    private let scrim = NSView()
    private let shade = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(srgbRed: 0.055, green: 0.065, blue: 0.13, alpha: 1).cgColor
        imageView.imageScaling = .scaleAxesIndependently
        imageView.setAccessibilityElement(false)
        addSubview(imageView)
        scrim.wantsLayer = true
        addSubview(scrim)
        shade.colors = [0.82, 0.15, 0.14, 0.73].map {
            NSColor(srgbRed: 0.03, green: 0.035, blue: 0.075, alpha: $0).cgColor
        }
        shade.locations = [0, 0.30, 0.72, 1]
        scrim.layer?.addSublayer(shade)
    }

    required init?(coder: NSCoder) { nil }

    func load(from url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url), image.isValid else { return false }
        imageView.animates = false
        imageView.image = image
        needsLayout = true
        return true
    }

    func setPlaying(_ playing: Bool) {
        imageView.animates = playing
    }

    override func layout() {
        super.layout()
        scrim.frame = bounds
        shade.frame = scrim.bounds
        guard let size = imageView.image?.size, size.width > 0, size.height > 0 else { return }
        imageView.frame = backgroundFrame(image: size, in: bounds)
    }
}

private func backgroundFrame(image: NSSize, in bounds: NSRect) -> NSRect {
    let scale = max(bounds.width / image.width, bounds.height / image.height)
    let size = NSSize(width: image.width * scale, height: image.height * scale)
    return NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                  width: size.width, height: size.height)
}

@MainActor
private final class HTKApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var glass: NSVisualEffectView!
    private var wallpaper: WallpaperView!
    private var appearanceMenu: NSMenu!
    private let appearancePicker = NSPopUpButton(frame: .zero, pullsDown: true)
    private var backgrounds: [BackgroundChoice] = []
    private var selectedBackgroundID: String?
    private let editor = NSTextView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let accessStatus = NSTextField(labelWithString: "")
    private let targets = NSPopUpButton(frame: .zero, pullsDown: false)
    private var testPanel: NSPanel?
    private var testField: NSTextView?
    private let testSample = "Ab_09\nПривет"
    private var pending: DispatchWorkItem?
    private var session: TypingSession?
    private var handler: EventHandlerRef?
    private var hotkeys: [EventHotKeyRef] = []
    private var startShortcut: String?
    private let signature: OSType = 0x48544B4D

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
        buildMenu()
        restoreBackgrounds()
        registerHotkeys()
        status.stringValue = startShortcut.map {
            "Поставьте курсор в нужное поле. Используйте «Начать ввод» или \($0) в выбранном приложении."
        } ?? "Клавиша запуска занята. Используйте кнопку «Начать ввод»."
        showEditor()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showEditor()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshAccessStatus()
        refreshTargets()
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
            contentRect: NSRect(x: 0, y: 0, width: 850, height: 515),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "Avrora Input"
        window.minSize = NSSize(width: 700, height: 365)
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        window.delegate = self
        window.center()

        let label = NSTextField(labelWithString: "Посимвольный ввод")
        label.font = .systemFont(ofSize: 30, weight: .semibold)
        label.textColor = NSColor(srgbRed: 0.96, green: 0.95, blue: 1, alpha: 1)

        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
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
        editor.drawsBackground = false
        editor.textColor = NSColor(srgbRed: 0.95, green: 0.94, blue: 0.99, alpha: 1)
        editor.insertionPointColor = NSColor(srgbRed: 0.76, green: 0.69, blue: 1, alpha: 1)
        editor.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        editor.textContainerInset = NSSize(width: 12, height: 12)
        editor.setAccessibilityLabel("Текст для ввода")

        let editorPanel = NSBox()
        editorPanel.boxType = .custom
        editorPanel.titlePosition = .noTitle
        editorPanel.borderWidth = 1
        editorPanel.cornerRadius = 12
        editorPanel.borderColor = NSColor(srgbRed: 0.62, green: 0.60, blue: 0.84, alpha: 0.55)
        editorPanel.fillColor = NSColor(srgbRed: 0.055, green: 0.063, blue: 0.12, alpha: 0.67)
        editorPanel.contentViewMargins = NSSize(width: 2, height: 2)
        editorPanel.contentView = scroll

        status.textColor = NSColor(srgbRed: 0.76, green: 0.76, blue: 0.87, alpha: 1)
        status.maximumNumberOfLines = 2
        accessStatus.textColor = NSColor(srgbRed: 0.84, green: 0.81, blue: 0.96, alpha: 1)

        let permission = NSButton(title: "Разрешить ввод", target: self, action: #selector(requestAccess))
        let test = NSButton(title: "Проверить ввод", target: self, action: #selector(testTyping))
        let stop = NSButton(title: "Стоп", target: self, action: #selector(stopTyping))
        let start = NSButton(title: "Начать ввод", target: self, action: #selector(startInSelectedApplication))
        start.bezelStyle = .rounded
        start.bezelColor = NSColor(srgbRed: 0.43, green: 0.32, blue: 0.76, alpha: 1)
        start.font = .systemFont(ofSize: 13, weight: .semibold)
        targets.setAccessibilityLabel("Целевое приложение")
        let targetRow = NSStackView(views: [NSTextField(labelWithString: "Целевое приложение"), targets])
        targetRow.orientation = .horizontal
        targetRow.spacing = 8
        let spacer = NSView()
        let controls = NSStackView(views: [permission, test, spacer, stop, start])
        controls.orientation = .horizontal
        controls.spacing = 8

        appearancePicker.setAccessibilityLabel("Оформление")
        appearancePicker.bezelStyle = .rounded
        let header = NSStackView(views: [label, NSView(), appearancePicker])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 12

        let layout = NSStackView(views: [header, editorPanel, targetRow, accessStatus, status, controls])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 14
        layout.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        glass = NSVisualEffectView()
        glass.blendingMode = .behindWindow
        glass.material = .hudWindow
        glass.state = .active
        let tint = NSView()
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(srgbRed: 0.065, green: 0.065, blue: 0.14, alpha: 0.35).cgColor
        tint.frame = glass.bounds
        tint.autoresizingMask = [.width, .height]
        glass.addSubview(tint)
        wallpaper = WallpaperView()
        for background in [glass as NSView, wallpaper as NSView] {
            background.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(background)
            NSLayoutConstraint.activate([
                background.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                background.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                background.topAnchor.constraint(equalTo: content.topAnchor),
                background.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        content.addSubview(layout)
        window.contentView = content
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            layout.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            header.widthAnchor.constraint(equalTo: layout.widthAnchor),
            layout.topAnchor.constraint(equalTo: content.topAnchor, constant: 51),
            layout.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            editorPanel.widthAnchor.constraint(equalTo: layout.widthAnchor),
            status.widthAnchor.constraint(equalTo: layout.widthAnchor),
            controls.widthAnchor.constraint(equalTo: layout.widthAnchor),
            editorPanel.heightAnchor.constraint(greaterThanOrEqualToConstant: 105)
        ])
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Завершить Avrora Input", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
            ("Открыть окно Avrora Input", #selector(showEditor)),
            ("Начать ввод", #selector(startInSelectedApplication)),
            ("Остановить ввод", #selector(stopTyping))
        ] {
            typing.addItem(withTitle: title, action: selector, keyEquivalent: "").target = self
        }
        let typingItem = NSMenuItem()
        typingItem.submenu = typing
        main.addItem(typingItem)

        appearanceMenu = NSMenu(title: "Оформление")
        let appearanceItem = NSMenuItem()
        appearanceItem.submenu = appearanceMenu
        main.addItem(appearanceItem)
        NSApp.mainMenu = main
    }

    private func restoreBackgrounds() {
        let defaults = UserDefaults.standard
        let presetNames = [
            "litvin.jpeg": "Литвин цундере", "apothecary.jpeg": "Монолог фармацевта",
            "valorant.jpg": "Valorant", "marin.gif": "Марин Китагава",
            "genshin.jpeg": "Genshin", "animation.gif": "Анимация"
        ]
        if let directory = Bundle.main.resourceURL?.appendingPathComponent("Themes") {
            let keys: Set<URLResourceKey> = [.isRegularFileKey]
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
            )) ?? []
            let supported = Set(["gif", "jpg", "jpeg", "png"])
            backgrounds = files.compactMap { url in
                guard supported.contains(url.pathExtension.lowercased()),
                      (try? url.resourceValues(forKeys: keys).isRegularFile) == true else { return nil }
                let filename = url.lastPathComponent
                let title = presetNames[filename] ?? url.deletingPathExtension().lastPathComponent
                return BackgroundChoice(id: "preset:" + filename, title: title, url: url)
            }.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }

        let imports = defaults.stringArray(forKey: "importedBackgrounds") ?? []
        addBackgrounds(imports.map { URL(fileURLWithPath: $0) })
        let oldGIF = defaults.url(forKey: "wallpaperGIF")
        if let oldGIF { addBackgrounds([oldGIF]) }
        let savedSelection = defaults.string(forKey: "selectedBackground")
        let previous = (savedSelection == "" ? nil : savedSelection)
            ?? ((defaults.bool(forKey: "showWallpaper") && oldGIF != nil) ? oldGIF?.standardizedFileURL.path : nil)
        applyBackground(previous)
    }

    private func addBackgrounds(_ urls: [URL]) {
        for url in urls.map(\.standardizedFileURL) where !backgrounds.contains(where: { $0.id == url.path }) {
            backgrounds.append(BackgroundChoice(id: url.path, title: url.deletingPathExtension().lastPathComponent, url: url))
        }
    }

    private func refreshAppearanceMenus() {
        for menu in [appearanceMenu, appearancePicker.menu].compactMap({ $0 }) {
            menu.removeAllItems()
            if menu === appearancePicker.menu {
                menu.addItem(withTitle: "Оформление", action: nil, keyEquivalent: "")
            }
            let transparent = menu.addItem(withTitle: "Прозрачное", action: #selector(showGlass), keyEquivalent: "")
            transparent.target = self
            transparent.state = selectedBackgroundID == nil ? .on : .off
            if !backgrounds.isEmpty { menu.addItem(.separator()) }
            for background in backgrounds {
                let item = menu.addItem(withTitle: background.title, action: #selector(selectBackground(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = background.id
                item.state = selectedBackgroundID == background.id ? .on : .off
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "Добавить фоны…", action: #selector(chooseBackgrounds), keyEquivalent: "").target = self
        }
        appearancePicker.selectItem(at: 0)
    }

    @objc private func showGlass() { applyBackground(nil) }

    @objc private func selectBackground(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        applyBackground(id)
    }

    @objc private func chooseBackgrounds() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.gif, .jpeg, .png]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Добавить"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let first = panel.urls.first else { return }
            self.addBackgrounds(panel.urls)
            let imported = self.backgrounds.filter { !$0.id.hasPrefix("preset:") }.map { $0.url.path }
            UserDefaults.standard.set(imported, forKey: "importedBackgrounds")
            self.applyBackground(first.standardizedFileURL.path)
        }
    }

    private func applyBackground(_ id: String?) {
        let choice = backgrounds.first { $0.id == id }
        let isVisible = choice.map { wallpaper.load(from: $0.url) } ?? false
        if id != nil && !isVisible {
            status.stringValue = "Фон не открылся. Добавьте файл повторно через «Оформление»."
        }
        selectedBackgroundID = isVisible ? id : nil
        let defaults = UserDefaults.standard
        defaults.set(selectedBackgroundID ?? "", forKey: "selectedBackground")
        defaults.set(isVisible, forKey: "showWallpaper")
        glass.isHidden = isVisible
        wallpaper.isHidden = !isVisible
        wallpaper.setPlaying(isVisible)
        refreshAppearanceMenus()
    }

    private func registerHotkeys() {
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
        guard result == noErr else { return }
        func register(_ key: Int, id: UInt32, modifiers: UInt32 = 0) -> Bool {
            var reference: EventHotKeyRef?
            let result = RegisterEventHotKey(
                UInt32(key), modifiers, EventHotKeyID(signature: signature, id: id),
                GetApplicationEventTarget(), 0, &reference
            )
            guard result == noErr, let reference else { return false }
            hotkeys.append(reference)
            return true
        }
        _ = register(kVK_F3, id: 3)
        if register(kVK_F4, id: 4) {
            startShortcut = "F4"
        } else if register(kVK_F4, id: 4, modifiers: UInt32(controlKey | optionKey)) {
            startShortcut = "Control–Option–F4"
        }
    }

    private func handleHotkey(_ id: UInt32) {
        if id == 3 {
            showEditor()
        } else if session != nil || pending != nil {
            stopTyping()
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
        refreshTargets()
    }

    private var selectedApplication: NSRunningApplication? {
        targets.selectedItem?.representedObject as? NSRunningApplication
    }

    private func refreshTargets() {
        let selectedPID = selectedApplication?.processIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let applications = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ownPID && $0.localizedName != nil
        }.sorted {
            ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending
        }
        targets.removeAllItems()
        targets.addItem(withTitle: "Выберите приложение")
        let duplicateNames = Dictionary(grouping: applications, by: { $0.localizedName ?? "" })
        for application in applications {
            guard let name = application.localizedName else { continue }
            let label = duplicateNames[name, default: []].count > 1
                ? "\(name) (\(application.processIdentifier))" : name
            let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
            item.representedObject = application
            targets.menu?.addItem(item)
            if selectedPID == application.processIdentifier { targets.select(item) }
        }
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
            status.stringValue = "Разрешите Avrora Input в «Конфиденциальность и безопасность → Универсальный доступ»."
            if let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(settings)
            }
        }
        refreshAccessStatus()
    }

    @objc private func testTyping() {
        guard session == nil, pending == nil, canStart(text: testSample) else { return }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 155),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        panel.title = "Проверка ввода Avrora Input"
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
            status.stringValue = "Введите текст в окно Avrora Input."
            return false
        }
        guard CGPreflightPostEventAccess() else {
            showEditor()
            status.stringValue = "Нажмите «Разрешить ввод» и дайте Avrora Input доступ в настройках macOS."
            return false
        }
        return true
    }

    private func targetForTyping() -> NSRunningApplication? {
        guard let target = selectedApplication, !target.isTerminated else {
            showEditor()
            status.stringValue = "Выберите запущенное целевое приложение в Avrora Input."
            return nil
        }
        return target
    }

    @objc private func startInSelectedApplication() {
        guard session == nil, pending == nil, let target = targetForTyping() else { return }
        let text = editor.string
        guard canStart(text: text) else { return }
        let name = target.localizedName ?? "выбранное приложение"
        guard target.activate(options: [.activateIgnoringOtherApps]) else {
            status.stringValue = "Не удалось переключиться в \(name)."
            return
        }
        status.stringValue = "Переключение в \(name)."
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        schedule(after: 0.25) {
            self.waitForApplication(target, text: text, deadline: deadline)
        }
    }

    private func waitForApplication(_ target: NSRunningApplication, text: String, deadline: TimeInterval) {
        guard !target.isTerminated else {
            finish("Ввод отменён: выбранное приложение закрыто.")
            return
        }
        if canSend(to: target.processIdentifier,
                   foreground: NSWorkspace.shared.frontmostApplication?.processIdentifier) {
            startSession(target: target, text: text)
        } else if ProcessInfo.processInfo.systemUptime < deadline {
            schedule(after: 0.1) { self.waitForApplication(target, text: text, deadline: deadline) }
        } else {
            finish("Ввод отменён: выбранное приложение не стало активным.")
        }
    }

    private func beginTyping() {
        guard let target = targetForTyping() else { return }
        let targetName = target.localizedName ?? "выбранное приложение"
        guard canSend(to: target.processIdentifier,
                      foreground: NSWorkspace.shared.frontmostApplication?.processIdentifier) else {
            status.stringValue = "Ввод не начат. Поставьте курсор в \(targetName) и нажмите \(startShortcut ?? "F4")."
            return
        }
        let text = editor.string
        guard canStart(text: text) else { return }
        startSession(target: target, text: text)
    }

    private func startSession(target: NSRunningApplication, text: String) {
        let targetName = target.localizedName ?? "выбранное приложение"
        session = TypingSession(target: target.processIdentifier, scalars: normalizedScalars(text))
        status.stringValue = "Идёт ввод в \(targetName). \(startShortcut ?? "F4") останавливает набор."
        typeNext()
    }

    private func typeNext() {
        guard var current = session else { return }
        guard canSend(to: current.target,
                      foreground: NSWorkspace.shared.frontmostApplication?.processIdentifier) else {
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

        down.postToPid(current.target)
        up.postToPid(current.target)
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
    let viewport = NSRect(x: 0, y: 0, width: 850, height: 515)
    for size in [NSSize(width: 1920, height: 1080), NSSize(width: 720, height: 720), NSSize(width: 720, height: 960)] {
        let frame = backgroundFrame(image: size, in: viewport)
        precondition(frame.insetBy(dx: -0.001, dy: -0.001).contains(viewport))
        precondition(abs(frame.width / frame.height - size.width / size.height) < 0.001)
    }
    precondition(canSend(to: 123, foreground: 123))
    precondition(!canSend(to: 123, foreground: 456))
    precondition(!canSend(to: 123, foreground: nil))
    precondition(!canSend(to: 0, foreground: 0))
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
    print("PASS: selected target, Unicode, Return, CRLF and timing")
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
