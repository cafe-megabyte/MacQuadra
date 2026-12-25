//
//  B2MacSettings.swift
//  MacQuadra Mac
//
//  Settings window. All values live in the user defaults that the emulator reads at startup.
//

import Combine
import SwiftUI
import UniformTypeIdentifiers

private func localized(_ key: String, _ arguments: CVarArg...) -> String {
    let format = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
    return arguments.isEmpty ? format : String(format: format, arguments: arguments)
}

@objc(B2MacSettingsWindowController)
final class SettingsWindowController: NSWindowController {
    @objc init() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
        window.title = localized("mac.settings.title")
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

private struct SettingsView: View {
    var body: some View {
        VStack(spacing: 0) {
            TabView {
                VolumesSettings()
                    .tabItem { Text(localized("settings.root.volumes")) }
                GraphicsAndSoundSettings()
                    .tabItem { Text(localized("settings.root.graphicsAndSound")) }
                NetworkSettings()
                    .tabItem { Text(localized("settings.root.networking")) }
                MachineSettings()
                    .tabItem { Text(localized("settings.root.memoryAndMisc")) }
            }
            .formStyle(.grouped)
            .padding([.horizontal, .top])

            HStack {
                Text(localized("mac.settings.pending"))
                    .foregroundStyle(.secondary)
                Spacer()
                StartButton()
            }
            .padding()
        }
        .frame(width: 560, height: 560)
    }
}

private struct StartButton: View {
    @State private var running = B2AppDelegate.shared.emulatorRunning
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        Button(localized(running ? "mac.settings.restart" : "mac.settings.start")) {
            B2AppDelegate.shared.restartEmulator(nil)
        }
        .onReceive(timer) { _ in
            running = B2AppDelegate.shared.emulatorRunning
        }
    }
}

// MARK: - Files

private enum Files {
    static var dataFolder: String { B2AppDelegate.shared.documentsPath }

    static func absolutePath(_ path: String) -> String {
        path.hasPrefix("/") ? path : (dataFolder as NSString).appendingPathComponent(path)
    }

    /// Paths inside the data folder are stored relative to it, as in the iOS app.
    static func storedPath(_ url: URL) -> String {
        let prefix = dataFolder + "/"
        return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.path
    }

    @MainActor
    static func choose(folder: Bool = false, startingAt path: String? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        panel.canCreateDirectories = folder
        panel.directoryURL = URL(fileURLWithPath: path ?? dataFolder, isDirectory: true)
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Packages such as sparse bundles are files for the user, too.
    static func isFolder(_ path: String) -> Bool {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        return values?.isDirectory == true && values?.isPackage != true
    }

    static func isROM(_ url: URL, forPPC ppc: Bool) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url),
              let header = try? file.read(upToCount: 10), header.count == 10 else {
            return false
        }
        let version = UInt16(header[8]) << 8 | UInt16(header[9])
        if ppc {
            return header[8] == 0x07
        }
        return version == 0x0276 || version == 0x067c
    }
}

// MARK: - Volumes

private struct Volume: Identifiable, Equatable, Codable {
    var path: String
    var readOnly: Bool
    var id: String { path }

    init(path: String, readOnly: Bool = false) {
        self.path = path
        self.readOnly = readOnly
    }

    /// The emulator marks write-protected images with a leading asterisk.
    init(storedValue: String) {
        readOnly = storedValue.hasPrefix("*")
        path = readOnly ? String(storedValue.dropFirst()) : storedValue
    }

    var storedValue: String { readOnly ? "*" + path : path }
}

extension Volume: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        // For moving volumes within the lists. Other apps must not see it: the Finder would move the file.
        CodableRepresentation(contentType: UTType(exportedAs: "de.cafe-megabyte.macquadra.volume"))
            .visibility(.ownProcess)
        ProxyRepresentation(importing: { (url: URL) in Volume(path: url.path) })
    }
}

private enum VolumeKind: String, CaseIterable, Identifiable {
    case disk, cdrom, floppy
    var id: String { rawValue }
}

@MainActor
private final class VolumeList: ObservableObject {
    @Published private(set) var volumes: [VolumeKind: [Volume]] = [:]

    init() {
        reload()
    }

    func reload() {
        for kind in VolumeKind.allCases {
            let value = UserDefaults.standard.object(forKey: kind.rawValue)
            let paths = value as? [String] ?? (value as? String).map { [$0] } ?? []
            volumes[kind] = paths.map(Volume.init(storedValue:))
        }
    }

    func update(_ kind: VolumeKind, _ change: (inout [Volume]) -> Void) {
        var list = volumes[kind] ?? []
        change(&list)
        volumes[kind] = list
        UserDefaults.standard.set(list.map(\.storedValue), forKey: kind.rawValue)
    }

    func add(_ path: String, to kind: VolumeKind) {
        // An image must not be attached twice
        guard !volumes.values.joined().contains(where: { $0.path == path }) else { return }
        update(kind) { $0.append(Volume(storedValue: path)) }
    }

    /// Moves images within the list or to another kind of drive, before the given image or to the end.
    /// Paths that are not in the list yet are added.
    func place(_ paths: [String], in kind: VolumeKind, before target: Volume.ID? = nil) {
        let known = Dictionary(volumes.values.joined().map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let placed = paths.map { path in
            var volume = known[path] ?? Volume(path: path)
            if kind == .cdrom {
                volume.readOnly = false     // always is, and has no mark for it
            }
            return volume
        }
        // The target may be one of the moved images itself
        let list = volumes[kind] ?? []
        let targetIndex = target.flatMap { id in list.firstIndex { $0.id == id } } ?? list.endIndex
        let next = list[targetIndex...].first { !paths.contains($0.path) }

        for other in VolumeKind.allCases where volumes[other]?.contains(where: { paths.contains($0.path) }) == true {
            update(other) { $0.removeAll { paths.contains($0.path) } }
        }
        update(kind) { list in
            list.insert(contentsOf: placed, at: next.flatMap(list.firstIndex(of:)) ?? list.endIndex)
        }
    }

    /// Places volumes dragged from the lists or files from the Finder.
    func drop(_ items: [Volume], place: ([String]) -> Void) {
        var paths: [String] = []
        for item in items where !Files.isFolder(Files.absolutePath(item.path)) {
            let path = Files.storedPath(URL(fileURLWithPath: Files.absolutePath(item.path)))
            if !paths.contains(path) {
                paths.append(path)
            }
        }
        // The Finder provides several files in no particular order
        paths.sort { ($0 as NSString).lastPathComponent.localizedStandardCompare(($1 as NSString).lastPathComponent) == .orderedAscending }
        if !paths.isEmpty {
            place(paths)
        }
    }

    func place(_ paths: [String], at destination: ReorderDifference<Volume.ID, VolumeKind>.Destination) {
        switch destination.position {
        case .before(let id): place(paths, in: destination.collectionID, before: id)
        case .end: place(paths, in: destination.collectionID)
        }
    }
}

private struct VolumesSettings: View {
    @StateObject private var list = VolumeList()
    @State private var creatingImage = false
    @State private var fileSharingPath = B2AppDelegate.shared.fileSharingPath
    @State private var usesDefaultFileSharingPath = B2AppDelegate.shared.usingDefaultFileSharingPath

    var body: some View {
        Form {
            ForEach(VolumeKind.allCases) { kind in
                Section {
                    let volumes = list.volumes[kind] ?? []
                    if volumes.isEmpty {
                        Text(localized("mac.settings.volumes.none"))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .modifier(ImageDrop(list: list, kind: kind))
                    }
                    ForEach(volumes) { volume in
                        VolumeRow(volume: volume, kind: kind, list: list)
                    }
                    .reorderable(collectionID: kind)
                } header: {
                    Text(localized("settings.volumes.type.\(kind.rawValue)"))
                } footer: {
                    // Not a row of the section, which would get in the way of the reordering
                    HStack(alignment: .top) {
                        if kind == VolumeKind.allCases.last {
                            Text(localized("mac.settings.volumes.footer"))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if kind == .disk {
                            Button(localized("settings.volumes.create")) { creatingImage = true }
                        }
                        Button(localized("mac.settings.volumes.add")) {
                            if let url = Files.choose() {
                                list.add(Files.storedPath(url), to: kind)
                            }
                        }
                        .fixedSize()
                    }
                }
            }
            Section(localized("settings.volumes.fileSharing.header")) {
                LabeledContent(localized("settings.volumes.fileSharing.folder")) {
                    Text((fileSharingPath as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack {
                    Spacer()
                    if !usesDefaultFileSharingPath {
                        Button(localized("settings.volumes.fileSharing.reset")) {
                            changeFileSharingFolder { $0.resetFileSharingDirectory() }
                        }
                    }
                    Button(localized("settings.volumes.fileSharing.choose")) {
                        guard let url = Files.choose(folder: true, startingAt: fileSharingPath) else { return }
                        changeFileSharingFolder { delegate in
                            do {
                                try delegate.setFileSharingDirectoryURL(url)
                            } catch {
                                delegate.showAlert(withTitle: localized("settings.volumes.fileSharing.error.title"), message: error.localizedDescription)
                            }
                        }
                    }
                }
            }
        }
        .reorderContainer(for: Volume.self, in: VolumeKind.self) { difference in
            list.place(difference.sources, at: difference.destination)
        }
        .dragContainer(for: Volume.self) { id in
            list.volumes.values.joined().filter { $0.id == id }
        }
        .dropDestination(for: Volume.self) { items, session in
            if let destination = session.reorderDestination(for: Volume.self, in: VolumeKind.self) {
                list.drop(items) { list.place($0, at: destination) }
            }
        }
        .sheet(isPresented: $creatingImage) {
            NewDiskImageView { list.add($0, to: .disk) }
        }
    }

    private func changeFileSharingFolder(_ change: (B2AppDelegate) -> Void) {
        let delegate = B2AppDelegate.shared
        change(delegate)
        fileSharingPath = delegate.fileSharingPath
        usesDefaultFileSharingPath = delegate.usingDefaultFileSharingPath
    }
}

/// Adds volumes dropped onto an empty section
private struct ImageDrop: ViewModifier {
    let list: VolumeList
    let kind: VolumeKind

    func body(content: Content) -> some View {
        content.dropDestination(for: Volume.self) { items, _ in
            list.drop(items) { list.place($0, in: kind) }
        }
    }
}

private struct VolumeRow: View {
    let volume: Volume
    let kind: VolumeKind
    let list: VolumeList
    @State private var confirmingReset = false

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text((volume.path as NSString).lastPathComponent)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .help((Files.absolutePath(volume.path) as NSString).abbreviatingWithTildeInPath)
            Spacer(minLength: 8)
            if B2DiskImageSnapshots.snapshotExists(forVolumePath: volume.path, documentsPath: Files.dataFolder) {
                Button(localized("settings.volumes.reset")) { confirmingReset = true }
            }
            if kind != .cdrom {
                Toggle(isOn: readOnly) {
                    Image(systemName: volume.readOnly ? "lock.fill" : "lock.open")
                }
                .toggleStyle(.button)
                .help(localized("mac.settings.volumes.readOnly"))
                .accessibilityLabel(localized("mac.settings.volumes.readOnly"))
            }
            Button {
                list.update(kind) { $0.removeAll { $0 == volume } }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help(localized("mac.settings.volumes.remove"))
            .accessibilityLabel(localized("mac.settings.volumes.remove"))
        }
        .contentShape(Rectangle())  // for dragging
        .alert(localized("settings.volumes.reset.confirmation.title"), isPresented: $confirmingReset) {
            Button(localized("settings.volumes.reset.confirmation.reset"), role: .destructive) {
                B2AppDelegate.shared.restoreSnapshot(forVolumePath: volume.path) {}
            }
            Button(localized("misc.cancel"), role: .cancel) {}
        } message: {
            Text(localized("settings.volumes.reset.confirmation.message", (volume.path as NSString).lastPathComponent))
        }
    }

    private var readOnly: Binding<Bool> {
        Binding {
            volume.readOnly
        } set: { newValue in
            list.update(kind) { volumes in
                if let index = volumes.firstIndex(of: volume) {
                    volumes[index].readOnly = newValue
                }
            }
        }
    }

    private var detail: String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: Files.absolutePath(volume.path))
        guard let size = attributes?[.size] as? Int64 else {
            return localized("mac.settings.volumes.missing")
        }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

private struct NewDiskImageView: View {
    let created: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var megabytes = 500
    @State private var errorMessage: String?

    private var isValid: Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("*") && (1...2048).contains(megabytes)
    }

    var body: some View {
        Form {
            Section(localized("settings.volumes.new.title")) {
                TextField(localized("settings.volumes.new.name"), text: $name)
                TextField(localized("mac.settings.volumes.new.size"), value: $megabytes, format: .number.grouping(.never))
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(localized("misc.cancel")) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(localized("settings.volumes.new.size.create"), action: create)
                    .disabled(!isValid)
            }
        }
        .frame(width: 400)
    }

    private func create() {
        let fileName = name.lowercased().hasSuffix(".img") ? name : name + ".img"
        let url = URL(fileURLWithPath: Files.absolutePath(fileName))
        do {
            guard !FileManager.default.fileExists(atPath: url.path) else {
                errorMessage = localized("mac.settings.volumes.new.exists")
                return
            }
            try Data().write(to: url, options: .withoutOverwriting)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: UInt64(megabytes) * 1024 * 1024)
            try file.close()
            created(fileName)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Graphics and sound

private struct GraphicsAndSoundSettings: View {
    private enum Resolution: Hashable {
        case screen
        case fixed(Int, Int)
        case custom
    }

    private static let monitors = [(640, 480), (832, 624), (1024, 768), (1280, 1024)]

    @AppStorage(B2VideoSizePresetDefaultsKey) private var preset: String?
    @AppStorage("videoSize") private var videoSize = ""
    @AppStorage(B2PixelScaleDefaultsKey) private var pixelScale = 0
    @AppStorage("videoDepth") private var videoDepth = 32
    @AppStorage("screenFilter") private var screenFilter = CALayerContentsFilter.nearest.rawValue
    @AppStorage("frameskip") private var frameSkip = 1
    @AppStorage("nosound") private var noSound = false
    @State private var customSelected = false
    @State private var customWidth = 1024
    @State private var customHeight = 768

    var body: some View {
        Form {
            Section {
                Picker(localized("settings.gfx.size"), selection: resolution) {
                    ForEach(Self.monitors, id: \.0) { width, height in
                        Text(Self.sizeText(width, height)).tag(Resolution.fixed(width, height))
                    }
                    Divider()
                    Text(localized("mac.settings.gfx.size.screen")).tag(Resolution.screen)
                    Text(localized("mac.settings.gfx.size.custom")).tag(Resolution.custom)
                }
                if resolution.wrappedValue == .custom {
                    TextField(localized("settings.gfx.size.customize.width"), value: $customWidth, format: .number.grouping(.never))
                        .onSubmit(storeCustomSize)
                    TextField(localized("settings.gfx.size.customize.height"), value: $customHeight, format: .number.grouping(.never))
                        .onSubmit(storeCustomSize)
                }
                Picker(localized("mac.settings.gfx.pixelScale"), selection: effectivePixelScale) {
                    ForEach([1, 2, 4], id: \.self) { Text(verbatim: "\($0)×").tag($0) }
                }
                .disabled(resolution.wrappedValue != .screen)
            } footer: {
                Text(localized("mac.settings.gfx.size.footer")).foregroundStyle(.secondary)
            }
            Section {
                Picker(localized("settings.gfx.depth"), selection: $videoDepth) {
                    ForEach([1, 2, 4, 8, 16, 32], id: \.self) { Text(localized("settings.gfx.depth.\($0)")).tag($0) }
                }
                Picker(localized("settings.gfx.frameskip"), selection: $frameSkip) {
                    ForEach([1, 2, 4, 6, 8, 12], id: \.self) { Text(localized("settings.gfx.frameskip.\($0)")).tag($0) }
                }
                Picker(localized("settings.gfx.scaling"), selection: $screenFilter) {
                    Text(localized("settings.gfx.scaling.1")).tag(CALayerContentsFilter.nearest.rawValue)
                    Text(localized("settings.gfx.scaling.2")).tag(CALayerContentsFilter.linear.rawValue)
                    Text(localized("settings.gfx.scaling.3")).tag(CALayerContentsFilter.trilinear.rawValue)
                }
            }
            Section {
                Toggle(localized("settings.sound.enable"), isOn: Binding(get: { !noSound }, set: { noSound = !$0 }))
            }
        }
        .onAppear {
            let size = storedSize
            customWidth = size.0
            customHeight = size.1
        }
        .onDisappear {
            if resolution.wrappedValue == .custom {
                storeCustomSize()
            }
        }
    }

    private var effectivePixelScale: Binding<Int> {
        Binding {
            // Without a setting, an emulated pixel is one point wide
            pixelScale > 0 ? pixelScale : Int(B2AppDelegate.shared.window.backingScaleFactor)
        } set: { newValue in
            pixelScale = newValue
        }
    }

    private var storedSize: (Int, Int) {
        let size = NSSizeFromString(videoSize)
        return size.width > 0 && size.height > 0 ? (Int(size.width), Int(size.height)) : (1024, 768)
    }

    private var resolution: Binding<Resolution> {
        Binding {
            if customSelected {
                return .custom
            }
            if preset == B2VideoSizePresetScreen {
                return .screen
            }
            let size = storedSize
            return Self.monitors.contains { $0 == size } ? .fixed(size.0, size.1) : .custom
        } set: { newValue in
            customSelected = newValue == .custom
            switch newValue {
            case .screen:
                preset = B2VideoSizePresetScreen
            case .fixed(let width, let height):
                // Without a preset or size, the resolution would follow the window again
                videoSize = NSStringFromSize(NSSize(width: width, height: height))
                preset = nil
            case .custom:
                storeCustomSize()
                preset = nil
            }
        }
    }

    private func storeCustomSize() {
        // The row bytes must be whole numbers even with 1 bit per pixel
        customWidth = min(max(customWidth, 512), 3840) & ~7
        customHeight = min(max(customHeight, 342), 2400)
        videoSize = NSStringFromSize(NSSize(width: customWidth, height: customHeight))
    }

    private static func sizeText(_ width: Int, _ height: Int) -> String {
        let size = localized("settings.gfx.size.item", "\(width)", "\(height)")
        return "\(size) – \(localized("settings.gfx.size.monitor.\(width).\(height)"))"
    }
}

// MARK: - Network

private struct NetworkSettings: View {
    private enum Interface: Hashable {
        case slirp, tunnel, none
    }

    @AppStorage("ether") private var ether = "slirp"
    @AppStorage("udptunnel") private var udpTunnel = false
    @AppStorage("udpport") private var udpPort = 6066
    @AppStorage(B2EmulatorCoreDefaultsKey) private var core = B2EmulatorCore68k

    var body: some View {
        Form {
            Section {
                Picker(localized("settings.net.interface"), selection: interface) {
                    Text(localized("settings.net.interface.slirp")).tag(Interface.slirp)
                    Text(localized("settings.net.interface.udptunnel")).tag(Interface.tunnel)
                    Text(localized("settings.net.interface.none")).tag(Interface.none)
                }
                if udpTunnel {
                    TextField(localized("settings.net.udpport.title"), value: port, format: .number.grouping(.never))
                }
            } footer: {
                Text(localized(core == B2EmulatorCorePPC ? "settings.net.interface.help.ppc" : "settings.net.interface.help")).foregroundStyle(.secondary)
            }
        }
    }

    private var interface: Binding<Interface> {
        Binding {
            udpTunnel ? .tunnel : ether == "slirp" ? .slirp : .none
        } set: { newValue in
            udpTunnel = newValue == .tunnel
            ether = newValue == .slirp ? "slirp" : "none"
        }
    }

    private var port: Binding<Int> {
        Binding { udpPort } set: { udpPort = min(max($0, 1025), 65535) }
    }
}

// MARK: - Memory and machine

private struct MachineSettings: View {
    @AppStorage(B2EmulatorCoreDefaultsKey) private var core = B2EmulatorCore68k
    @AppStorage("modelid") private var modelID = 14
    @AppStorage("cpu") private var cpu = 4
    @AppStorage("fpu") private var fpu = true
    @AppStorage("ramsize") private var ramSize = 512 * 1024 * 1024
    @AppStorage("rom") private var rom68k = "ROM"
    @AppStorage("romppc") private var romPPC = ""

    var body: some View {
        Form {
            Section {
                Picker(localized("settings.misc.core"), selection: $core) {
                    Text(localized("settings.misc.core.68k")).tag(B2EmulatorCore68k)
                    Text(localized("settings.misc.core.ppc")).tag(B2EmulatorCorePPC)
                }
            } footer: {
                Text(localized("settings.misc.core.help")).foregroundStyle(.secondary)
            }
            if !usesPPC {
                model
            }
            Section(localized("settings.misc.memory")) {
                TextField(localized("settings.misc.ramsize.customize.placeholder"), value: ramMegabytes, format: .number.grouping(.never))
                LabeledContent(localized("settings.misc.rom")) {
                    HStack {
                        Text(((usesPPC ? romPPC : rom68k) as NSString).lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button(localized("mac.settings.choose"), action: chooseROM)
                    }
                }
            }
        }
    }

    private var usesPPC: Bool { core == B2EmulatorCorePPC }

    /// Model, CPU and FPU only apply to the 68k core.
    private var model: some View {
        Section {
            Picker(localized("settings.misc.modelid"), selection: $modelID) {
                Text(localized("settings.misc.modelid.5")).tag(5)
                Text(localized("settings.misc.modelid.14")).tag(14)
                if modelID != 5 && modelID != 14 {
                    Text("\(modelID)").tag(modelID)
                }
            }
            Picker(localized("settings.misc.cpu"), selection: $cpu) {
                ForEach([2, 3, 4], id: \.self) { Text(localized("settings.misc.cpu.\($0)")).tag($0) }
            }
            // The 68040 has a built-in FPU
            Toggle(localized("settings.misc.fpu"), isOn: Binding(get: { fpu || cpu == 4 }, set: { fpu = $0 }))
                .disabled(cpu == 4)
        }
    }

    private var ramMegabytes: Binding<Int> {
        Binding { ramSize / (1024 * 1024) } set: { ramSize = min(max($0, 1), 512) * 1024 * 1024 }
    }

    private func chooseROM() {
        guard let url = Files.choose() else { return }
        if Files.isROM(url, forPPC: usesPPC) {
            if usesPPC {
                romPPC = Files.storedPath(url)
            } else {
                rom68k = Files.storedPath(url)
            }
        } else {
            B2AppDelegate.shared.showAlert(withTitle: url.lastPathComponent, message: localized("mac.settings.rom.invalid"))
        }
    }
}
