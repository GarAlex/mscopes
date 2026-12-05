//
//  MScopesApp.swift
//  SwiftUI entry point: the main visualizer window plus the Preset Browser
//  window, both over the one shared EngineModel.
//
import SwiftUI

@main
struct MScopesApp: App {
    @StateObject private var model = EngineModel()

    var body: some Scene {
        Window("MScopes", id: "main") {
            ContentView()
                .environmentObject(model)
                // Files opened from Finder (Open With, double-click, a drop on
                // the Dock icon) go to this window instead of opening another.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onOpenURL { url in model.open(url) }
        }
        .handlesExternalEvents(matching: ["*"])
        .windowStyle(.hiddenTitleBar)   // our HeaderBar replaces it; see WindowChrome.swift
        .defaultSize(width: 940, height: 560)
        .commands { PresetCommands(model: model) }

        Window("Preset Browser", id: PresetBrowserView.windowID) {
            PresetBrowserView()
                .environmentObject(model)
        }
        .defaultSize(width: 720, height: 520)

        Window("Picture", id: PictureWindow.windowID) {
            PictureWindow()
                .environmentObject(model)
        }
        .windowResizability(.contentSize)
    }
}

/// "Presets" menu: the browser window and a random-next shortcut; View menu
/// items for the sidebar and widget mode.
struct PresetCommands: Commands {
    @ObservedObject var model: EngineModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(model.showSidebar ? "Hide Sidebar" : "Show Sidebar") { model.showSidebar.toggle() }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(model.widgetMode || model.isFullscreen)
            Button(model.widgetMode ? "Leave Widget Mode" : "Widget Mode") { model.widgetMode.toggle() }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(model.isFullscreen)
            Divider()
            Button("Picture…") { openWindow(id: PictureWindow.windowID) }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button("Next Look") { model.picture.nextLook() }
                .keyboardShortcut("l", modifiers: [.command, .option])
        }
        CommandMenu("Presets") {
            Button("Preset Browser…") { openWindow(id: PresetBrowserView.windowID) }
                .keyboardShortcut("b", modifiers: .command)
            Divider()
            Button("Previous Preset") { model.stepPreset(-1) }
                .keyboardShortcut("[", modifiers: .command)
            Button("Next Preset") { model.stepPreset(1) }
                .keyboardShortcut("]", modifiers: .command)
            Button("Next Random Preset") { model.shuffleNext() }
                .keyboardShortcut("r", modifiers: .command)
        }
        CommandGroup(replacing: .help) {
            Link("MScopes Website", destination: URL(string: "https://mscopes.com")!)
            Link("Getting Presets", destination: URL(string: "https://mscopes.com/presets")!)
        }
    }
}

