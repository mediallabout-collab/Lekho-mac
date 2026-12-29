import Cocoa
import Carbon.HIToolbox

// Avro-style Bangla/English switching.
//
// English here is a pass-through mode inside Lekho, not a different input
// source: switching is instant, and Lekho can stay selected all the time.

// MARK: - Settings

enum LanguageShortcuts {
    /// UserDefaults bools. Absent means on.
    static let f12Key = "LekhoToggleF12"
    static let rightOptionKey = "LekhoToggleRightOption"

    static var f12Enabled: Bool {
        return UserDefaults.standard.object(forKey: f12Key) as? Bool ?? true
    }
    static var rightOptionEnabled: Bool {
        return UserDefaults.standard.object(forKey: rightOptionKey) as? Bool ?? true
    }
}

// MARK: - Mode

/// Whether Lekho transliterates (Bangla) or lets every key through (English).
/// Shared by all apps, like Avro. Always starts in Bangla.
final class LanguageMode {
    static let shared = LanguageMode()

    private(set) var isBangla = true

    func toggle() { set(bangla: !isBangla) }

    func set(bangla: Bool) {
        guard bangla != isBangla else { return }
        // Keep the word being composed: commit it before switching.
        LekhoEngine.shared.owner?.sessionTakenOver()
        isBangla = bangla
        NotificationCenter.default.post(name: .lekhoLanguageChanged, object: nil)
    }
}

/// Recognizes the right Option key pressed and released on its own. Holding it,
/// or using it with another key (⌥-shortcuts, special characters), doesn't count.
struct RightOptionTap {
    private static let maxDuration: TimeInterval = 0.4
    private var pressedAt: TimeInterval?

    /// Feed a flagsChanged event; true when it completes a tap.
    mutating func flagsChanged(_ event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.option, .command, .control, .shift])
        let start = pressedAt
        pressedAt = nil
        guard event.keyCode == UInt16(kVK_RightOption) else { return false }
        if held == .option {
            pressedAt = event.timestamp
            return false
        }
        guard held.isEmpty, let start = start else { return false }
        return event.timestamp - start < Self.maxDuration
    }

    mutating func cancel() { pressedAt = nil }
}

// MARK: - System input sources

enum InputSources {
    private static let bundleID = "com.lekho.inputmethod.Lekho"

    private static func lekho() -> TISInputSource? {
        let filter = [kTISPropertyBundleID as String: bundleID] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return list.first
    }

    static var isLekhoSelected: Bool {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(current, kTISPropertyBundleID) else { return false }
        return (Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String) == bundleID
    }

    /// Make Lekho the current input source, enabling it first when needed.
    @discardableResult
    static func selectLekho() -> Bool {
        guard let source = lekho() else { return false }
        TISEnableInputSource(source)
        return TISSelectInputSource(source) == noErr
    }

    /// Installer helper (`Lekho --enable-input-source`): tell macOS about the
    /// freshly copied app and add it to the user's input sources, so there is no
    /// trip to System Settings. macOS needs a moment to notice the new bundle.
    static func registerAndEnable() -> Bool {
        TISRegisterInputSource(Bundle.main.bundleURL as CFURL)
        for _ in 0..<20 {
            if let source = lekho(), TISEnableInputSource(source) == noErr { return true }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        }
        return false
    }
}

// MARK: - Switcher (F12 hot key, menu bar indicator, on-screen badge)

final class LanguageSwitcher: NSObject {
    static let shared = LanguageSwitcher()

    /// True while F12 is registered system-wide; the key then never reaches the
    /// input controller, which otherwise handles it itself.
    private(set) static var hotKeyActive = false

    private var hotKey: EventHotKeyRef?
    private var statusItem: NSStatusItem?
    private let badge = LanguageBadge()

    func start() {
        // A Carbon hot key needs no Accessibility permission and also works while
        // another input source is selected.
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { LanguageSwitcher.shared.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        updateHotKey()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = "Lekho: click to switch Bangla / English"
        statusItem = item
        refreshStatusItem()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(languageChanged),
                           name: .lekhoLanguageChanged, object: nil)
        center.addObserver(self, selector: #selector(updateHotKey),
                           name: .lekhoShortcutsChanged, object: nil)
        center.addObserver(self, selector: #selector(openSettings),
                           name: .lekhoOpenSettings, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(refreshStatusItem),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc func toggle() {
        if InputSources.isLekhoSelected {
            LanguageMode.shared.toggle()
            return
        }
        // Another keyboard is active: the user wants Bangla.
        guard InputSources.selectLekho() else { return }
        if LanguageMode.shared.isBangla {
            badge.show(bangla: true)
        } else {
            LanguageMode.shared.set(bangla: true)
        }
    }

    @objc private func updateHotKey() {
        if let ref = hotKey { UnregisterEventHotKey(ref) }
        hotKey = nil
        if LanguageShortcuts.f12Enabled {
            let id = EventHotKeyID(signature: OSType(0x4C4B_484F), id: 1)   // 'LKHO'
            RegisterEventHotKey(UInt32(kVK_F12), 0, id, GetApplicationEventTarget(), 0, &hotKey)
        }
        Self.hotKeyActive = hotKey != nil
    }

    @objc private func languageChanged() {
        refreshStatusItem()
        badge.show(bangla: LanguageMode.shared.isBangla)
    }

    @objc private func refreshStatusItem() {
        let bangla = LanguageMode.shared.isBangla && InputSources.isLekhoSelected
        statusItem?.button?.title = bangla ? "অ" : "EN"
    }

    @objc private func openSettings() {
        WelcomeWindowPresenter.show?()
    }

    @objc private func statusItemClicked() {
        guard NSApp.currentEvent?.type == .rightMouseUp, let button = statusItem?.button else {
            toggle()
            return
        }
        let menu = NSMenu()
        let switchItem = NSMenuItem(title: "Switch Bangla / English",
                                    action: #selector(toggle), keyEquivalent: "")
        let settingsItem = NSMenuItem(title: "Open Lekho…",
                                      action: #selector(openSettings), keyEquivalent: "")
        for item in [switchItem, settingsItem] {
            item.target = self
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }
}

/// Set by the app; the headless test doesn't compile the welcome window.
enum WelcomeWindowPresenter {
    static var show: (() -> Void)?
}

/// A small badge near the bottom of the screen naming the new language.
/// Never takes focus or mouse clicks.
private final class LanguageBadge {
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private var generation = 0

    func show(bangla: Bool) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        label.stringValue = bangla ? "অ  বাংলা" : "A  English"

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.minY + 90))
        }
        panel.orderFrontRegardless()

        generation += 1
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self, self.generation == current else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let size = NSSize(width: 170, height: 52)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true

        label.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: background.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: background.centerYAnchor),
        ])
        panel.contentView = background
        return panel
    }
}

extension Notification.Name {
    static let lekhoLanguageChanged = Notification.Name("LekhoLanguageChanged")
    static let lekhoShortcutsChanged = Notification.Name("LekhoShortcutsChanged")
    static let lekhoOpenSettings = Notification.Name("LekhoOpenSettings")
}
