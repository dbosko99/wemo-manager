import AppKit
import SwiftUI
import WemoKit

@main
struct WemoManagerApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window(Brand.appName, id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 880, minHeight: 580)
        }
        .defaultSize(width: 1120, height: 740)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About \(Brand.appName)") {
                    let credits = NSAttributedString(
                        string: "Find, control and set up your Wemo devices, and keep their HomeKit codes safe.\n\nLocal only: talks just to devices on your network. No cloud, no accounts, no analytics.\n\nOpen source (MIT). Includes code ported from pywemo (MIT) and ouimeaux (BSD); see Help › Acknowledgements.",
                        attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
                    NSApp.activate()
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Set Up a New Wemo…") { model.showAddDevice = true }
                    .keyboardShortcut("n")
            }
            CommandMenu("Devices") {
                Button("Scan Network") { Task { await model.scan() } }
                    .keyboardShortcut("r")
                    .disabled(model.isScanning)
                Divider()
                Button("Backup & Export") { model.selection = .backup }
                Button("Activity") { model.selection = .activity }
            }
            CommandGroup(replacing: .help) {
                Button("\(Brand.appName) Help") { model.selection = .help }
                    .keyboardShortcut("?")
                Divider()
                Button("Acknowledgements") {
                    for name in ["Acknowledgements", "LICENSE"] {
                        if let url = Bundle.main.url(forResource: name, withExtension: "txt") { NSWorkspace.shared.open(url) }
                    }
                }
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let error = model.startupError {
            StartupErrorView(message: error)
        } else {
            ContentView()
                .task { await model.start() }
        }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var columns = NavigationSplitViewVisibility.all

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 270, max: 340)
        } detail: {
            ZStack(alignment: .top) {
                DetailRouter()
                if let banner = model.banner {
                    BannerView(banner: banner)
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .zIndex(1)
                }
            }
            .animation(.spring(duration: 0.35), value: model.banner)
        }
        .searchable(text: $model.searchText, placement: .sidebar, prompt: "Search devices")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.isScanning {
                    ProgressView().controlSize(.small).help("Scanning your network…")
                }
                Button { Task { await model.scan() } } label: {
                    Label("Scan Network", systemImage: "arrow.clockwise")
                }
                .help("Look for Wemo devices on your network (⌘R)")
                .disabled(model.isScanning)
                Button { model.showAddDevice = true } label: {
                    Label("Set Up a New Wemo", systemImage: "plus")
                }
                .help("Set up a factory-reset Wemo (⌘N)")
            }
        }
        .sheet(isPresented: $model.showAddDevice) { AddDeviceSheet() }
        .sheet(item: Binding(get: { model.addToHomeDeviceID.map(IDBox.init) },
                             set: { model.addToHomeDeviceID = $0?.id })) { box in
            AddToHomeSheet(deviceID: box.id)
        }
    }
}

struct IDBox: Identifiable { let id: String }

struct DetailRouter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.selection {
        case .device(let id):
            if model.record(id) != nil { DeviceDetailView(deviceID: id).id(id) } else { EmptyDetail() }
        case .backup: BackupView()
        case .activity: ActivityView()
        case .help: HelpView()
        case nil:
            if model.records.isEmpty { WelcomeView() } else { EmptyDetail() }
        }
    }
}

struct EmptyDetail: View {
    var body: some View {
        ContentUnavailableView("Select a device", systemImage: "lightswitch.on",
                               description: Text("Choose a device in the sidebar to see its details and HomeKit code."))
    }
}

struct BannerView: View {
    var banner: Banner
    var body: some View {
        let (icon, color): (String, Color) = switch banner.style {
        case .success: ("checkmark.circle.fill", .green)
        case .info: ("info.circle.fill", Theme.brand)
        case .warning: ("exclamationmark.triangle.fill", .orange)
        case .error: ("xmark.octagon.fill", .red)
        }
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).imageScale(.large)
            Text(banner.text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
        .frame(maxWidth: 560)
    }
}

struct StartupErrorView: View {
    var message: String
    var body: some View {
        ContentUnavailableView {
            Label("Your saved device list couldn't be opened", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message).textSelection(.enabled)
        } actions: {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Paths.registry]) }
                .buttonStyle(.borderedProminent)
        }
        .padding(40)
    }
}
