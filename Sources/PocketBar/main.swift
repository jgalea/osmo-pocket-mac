import AppKit
import PocketBarCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var controller: CameraController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = CameraController { [weak self] state in self?.render(state) }
        item.menu = NSMenu()
        item.menu?.delegate = self
        render(controller.state)
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    func menuWillOpen(_ menu: NSMenu) {
        controller.refresh()
    }

    private func render(_ state: BarState) {
        let model = BarModel.make(state)
        renderIcon(model.icon)
        let menu = item.menu ?? NSMenu()
        menu.removeAllItems()
        menu.autoenablesItems = false
        for line in model.statusLines { menu.addItem(label(line)) }
        if let error = model.errorLine { menu.addItem(label(error)) }
        for group in model.groups {
            menu.addItem(.separator())
            for entry in group {
                let mi = NSMenuItem(title: entry.title, action: #selector(choose(_:)), keyEquivalent: "")
                mi.target = self
                mi.isEnabled = entry.enabled
                mi.state = entry.checked ? .on : .off
                mi.representedObject = ActionBox(entry.action)
                menu.addItem(mi)
            }
        }
    }

    private func label(_ text: String) -> NSMenuItem {
        let mi = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    private func renderIcon(_ icon: IconSpec) {
        guard let button = item.button else { return }
        var image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: icon.tooltip)
        let recording = icon.kind == .recording
        if recording {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            image = image?.withSymbolConfiguration(config)
        }
        image?.isTemplate = !recording
        button.image = image
        button.imagePosition = .imageLeft
        button.toolTip = icon.tooltip
        if let title = icon.title {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: recording ? .bold : .regular)
            ]
            if recording { attributes[.foregroundColor] = NSColor.systemRed }
            button.attributedTitle = NSAttributedString(string: " " + title, attributes: attributes)
        } else {
            button.attributedTitle = NSAttributedString(string: "")
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let action = (sender.representedObject as? ActionBox)?.action else { return }
        if action == .quit {
            NSApp.terminate(nil)
        } else if action == .refresh {
            controller.refresh()
        } else {
            controller.perform(action)
        }
    }
}

final class ActionBox: NSObject {
    let action: BarAction
    init(_ action: BarAction) { self.action = action }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
