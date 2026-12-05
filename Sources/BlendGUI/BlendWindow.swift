// SPDX-License-Identifier: GPL-3.0-only
import Adwaita
import BlendCore
import Foundation

@MainActor
final class BlendWindow {
    let window: ApplicationWindow
    private let pages = ViewStack()
    private let device = ComboRow()
    private let presetRow = ComboRow()
    private let detail = Label("")
    private let feedback = Label("")
    private let applyButton = Button(label: "Apply preset")
    private let installButton = Button(label: "Install only")
    private let libraryTools = Box(orientation: .horizontal, spacing: 8)
    private var presets: [BlendPreset] = []
    private var devices: [String] = []
    private var choices: [BlendPreset] = []

    init(app: Application) {
        window = ApplicationWindow(application: app, title: "Blend", width: 620, height: 480)
        pages.addTitledWithIcon(libraryPage(), name: "library", title: "Presets", iconName: "audio-headphones-symbolic")
        pages.addTitledWithIcon(designerPage(), name: "designer", title: "Designer", iconName: "preferences-system-symbolic")
        let switcher = ViewSwitcher()
        switcher.stack = pages
        let bar = HeaderBar()
        bar.titleWidget = switcher
        let content = Box(orientation: .vertical, spacing: 0)
        pages.vexpand = true
        content.append(pages)
        feedback.wrap = true
        feedback.selectable = true
        feedback.xalign = 0
        feedback.setMargins(16)
        feedback.visible = false
        content.append(feedback)
        window.setContent(ToolbarView(content: content, topBar: bar))
        do {
            presets = try BlendLibrary.catalog()
            // Keep installed edits distinct from the bundled versions.
            let folder = BlendLibrary.defaultDirectory.appendingPathComponent("output")
            if FileManager.default.fileExists(atPath: folder.path) {
                let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                                       options: .skipsHiddenFiles)
                for url in files where url.pathExtension.lowercased() == "json" {
                    if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                        presets.append(BlendPreset(name: url.deletingPathExtension().lastPathComponent, url: url))
                    }
                }
            }
        } catch {
            report(error.localizedDescription, isError: true)
        }
        reloadLibrary(prefer: nil)
    }

    private func libraryPage() -> Widget {
        let group = PreferencesGroup(title: "Preset library")
        device.title = "Collection"
        presetRow.title = "Preset"
        presetRow.useSubtitle = true
        presetRow.enableSearch = true
        group.add(device)
        group.add(presetRow)
        device.onNotify(.selected) { [weak self] in self?.reloadPresets() }
        presetRow.onNotify(.selected) { [weak self] in self?.updateSelection() }
        detail.wrap = true
        detail.xalign = 0
        detail.addCSSClass(.dimLabel)
        let open = Button(label: "Open file…")
        open.onClicked { [weak self] in self?.openFile() }
        installButton.onClicked { [weak self] in self?.useSelection(apply: false) }
        applyButton.onClicked { [weak self] in self?.useSelection(apply: true) }
        applyButton.addCSSClass(.suggestedAction)
        libraryTools.append(open)
        libraryTools.append(installButton)
        libraryTools.append(applyButton)
        return page([group, detail, libraryTools])
    }

    private func page(_ widgets: [Widget]) -> Widget {
        let box = Box(orientation: .vertical, spacing: 18)
        box.setMargins(20)
        for widget in widgets { box.append(widget) }
        let clamp = Clamp()
        clamp.maximumSize = 700
        clamp.child = box
        return ScrolledWindow(child: clamp)
    }

    private func collection(_ preset: BlendPreset) -> String {
        if preset.url.deletingLastPathComponent().standardizedFileURL ==
            BlendLibrary.defaultDirectory.appendingPathComponent("output").standardizedFileURL {
            return "Installed"
        }
        let name = preset.name
        for target in ["AirPods Max 2", "Galaxy Buds4 Pro", "Arctis Nova Pro Wireless", "Universal"] where name.contains("(\(target)") {
            return target
        }
        return name.contains("(no correction)") ? "Spatial" : "Other"
    }

    private func reloadLibrary(prefer selected: BlendPreset?) {
        devices = Array(Set(presets.map(collection))).sorted()
        device.setModel(StringList(devices))
        let preferred = selected.map(collection) ?? "Universal"
        if !devices.isEmpty { device.selected = devices.firstIndex(of: preferred) ?? 0 }
        reloadPresets()
        if let selected, let index = choices.firstIndex(of: selected) { presetRow.selected = index }
        updateSelection()
    }

    private func reloadPresets() {
        choices = devices.indices.contains(device.selected)
            ? presets.filter { collection($0) == devices[device.selected] }.sorted { $0.name < $1.name }
            : []
        let names = choices.map { preset -> String in
            var name = preset.name
            if name.hasPrefix("Blend ") { name.removeFirst(6) }
            let group = collection(preset)
            let suffix = " (\(group))"
            if name.hasSuffix(suffix) { name.removeLast(suffix.count) }
            return name.replacingOccurrences(of: " (\(group), ", with: " (")
        }
        presetRow.setModel(StringList(names))
        if !choices.isEmpty { presetRow.selected = 0 }
        updateSelection()
    }

    private func updateSelection() {
        let selected = choices.indices.contains(presetRow.selected) ? choices[presetRow.selected] : nil
        installButton.sensitive = selected != nil
        applyButton.sensitive = selected != nil
        guard let selected else {
            detail.text = "Open an EasyEffects output preset or create one in Designer."
            return
        }
        if selected.name.contains("Combined Bass Tactile") {
            detail.text = "Tight Kick with layered bass, extra attack around 105 Hz and a small lift around 3.3 kHz."
        } else if selected.name.contains("Combined Bass") {
            detail.text = "Tight Kick with extra weight around 72 Hz, body around 125 Hz and a low-mid cut."
        } else {
            detail.text = effectSummary(selected.url)
        }
    }

    private func effectSummary(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url),
              let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = document["output"] as? [String: Any],
              let order = output["plugins_order"] as? [String] else {
            return "Unable to read the effects in this preset."
        }
        let names = ["midside_equalizer": "Mid/side EQ", "equalizer": "Stereo EQ", "level_meter": "Level meter"]
        return order.map { plugin in
            let key = String(plugin.prefix { $0 != "#" })
            return names[key] ?? key.replacingOccurrences(of: "_", with: " ").capitalized
        }.joined(separator: " → ")
    }

    private func useSelection(apply: Bool) {
        guard choices.indices.contains(presetRow.selected) else { return }
        let preset = choices[presetRow.selected]
        perform(message: apply ? "Applying preset…" : "Installing preset…") {
            if apply {
                try BlendLibrary.apply(preset)
                return ("Applied \(preset.name).", nil)
            }
            let url = try BlendLibrary.install(preset)
            return ("Installed \(preset.name) in EasyEffects.", BlendPreset(name: preset.name, url: url))
        }
    }

    private func openFile() {
        let picker = FileDialog()
        picker.title = "Open an EasyEffects output preset"
        picker.setFilters([FileFilter(name: "EasyEffects presets", suffixes: ["json"])])
        picker.open(parent: window) { [weak self] result in
            guard let self else { return }
            do {
                guard let path = try result.get() else { return }
                let url = URL(fileURLWithPath: path)
                try BlendLibrary.validPreset(Data(contentsOf: url))
                let preset = BlendPreset(name: url.deletingPathExtension().lastPathComponent, url: url)
                self.select(preset)
                self.report("Opened \(preset.name).")
            } catch {
                self.report(error.localizedDescription, isError: true)
            }
        }
    }

    private func designerPage() -> Widget {
        let group = PreferencesGroup(title: "Preset designer")
        let target = ComboRow()
        target.title = "Output"
        let targets = DesignOutput.allCases
        target.setModel(StringList(targets.map(\.rawValue)))
        group.add(target)
        let tuning = ComboRow()
        tuning.title = "Tuning"
        tuning.setModel(StringList(targets[0].tunings.map(\.rawValue)))
        group.add(tuning)
        target.onNotify(.selected) { [weak target, weak tuning] in
            guard let target, let tuning, targets.indices.contains(target.selected) else { return }
            let profiles = targets[target.selected].tunings
            tuning.setModel(StringList(profiles.map(\.rawValue)))
            tuning.selected = 0
            tuning.sensitive = profiles.count > 1
        }
        let level = SpinRow(title: "Level trim (dB)", min: -12, max: 6, step: 0.5)
        level.digits = 1
        level.value = 0
        group.add(level)
        let label = EntryRow(title: "Custom label (optional)")
        group.add(label)
        let generate = Button(label: "Generate and install")
        generate.addCSSClass(.suggestedAction)
        generate.halign = .start
        generate.onClicked { [weak self] in
            guard targets.indices.contains(target.selected) else { return }
            let output = targets[target.selected]
            guard output.tunings.indices.contains(tuning.selected) else { return }
            var args = output.arguments(for: output.tunings[tuning.selected])
            if level.value != 0 { args += ["--level", String(level.value)] }
            let name = label.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { args += ["--name", name] }
            let tokens = args
            self?.perform(message: "Generating preset…") {
                let options = try BlendArguments.parse(tokens)
                let results = try BlendGenerator.generate(options, resources: BlendLibrary.resourceRoot())
                guard let preset = results.first, results.count == 1 else {
                    throw BlendError("The designer expected one output preset.")
                }
                let url = try BlendLibrary.write(preset.data, named: preset.name)
                return ("Installed \(preset.name). Select Apply preset to listen.", BlendPreset(name: preset.name, url: url))
            }
        }
        return page([group, generate])
    }

    private func select(_ preset: BlendPreset) {
        if !presets.contains(preset) { presets.append(preset) }
        reloadLibrary(prefer: preset)
        pages.visibleChildName = "library"
    }

    private func perform(message: String, operation: @escaping @Sendable () throws -> (String, BlendPreset?)) {
        pages.sensitive = false
        report(message)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try operation() }
            MainContext.idle { [weak self] in
                guard let self else { return }
                self.pages.sensitive = true
                switch result {
                case let .success((message, preset)):
                    if let preset { self.select(preset) }
                    self.report(message)
                case let .failure(error):
                    self.report(error.localizedDescription, isError: true)
                }
            }
        }
    }

    private func report(_ message: String, isError: Bool = false) {
        if isError { feedback.addCSSClass(.error) } else { feedback.removeCSSClass(.error) }
        feedback.text = message
        feedback.visible = true
    }
}
