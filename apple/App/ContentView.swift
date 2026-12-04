//
//  ContentView.swift
//  Layout: the visualization fills the window under our own header bar; a
//  sidebar controls it. Widget mode drops both and leaves just the visuals in
//  a small floating window (see WindowChrome.swift for the AppKit side).
//  The sidebar's sections live in their own views (SidebarView.swift and
//  the *Section.swift files); the preset browser is a separate window.
//
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: EngineModel
    @State private var hoveringVisual = false

    private var isFullscreen: Bool { model.isFullscreen }
    private var widget: Bool { model.widgetMode }
    private var minSize: CGSize { widget ? CGSize(width: 160, height: 90) : CGSize(width: 480, height: 320) }

    var body: some View {
        HSplitView {
            visual
            if model.showSidebar && !isFullscreen && !widget {
                SidebarView()
                    .frame(width: 260)
                    // The window itself is black (for the visuals); the
                    // sidebar keeps the system window colour so its controls
                    // read in light and dark appearance alike.
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .frame(minWidth: minSize.width, minHeight: minSize.height)
        .background(WindowChrome(widgetMode: widget))
        // First launch waits for the explanation's button (AudioIntroView),
        // so the system's permission prompt doesn't arrive unexplained.
        .onAppear { if model.audioIntroSeen { model.start() } }
        .onDisappear { model.stop() }
        // Track macOS fullscreen transitions for the main visualizer window
        // (whether entered via our button, the green traffic light, or ⌃⌘F).
        .onReceive(NotificationCenter.default.publisher(
            for: NSWindow.willEnterFullScreenNotification)) { note in
            guard let win = note.object as? NSWindow, win === model.engine.renderView.window else { return }
            model.isFullscreen = true
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSWindow.willExitFullScreenNotification)) { note in
            guard let win = note.object as? NSWindow, win === model.engine.renderView.window else { return }
            model.isFullscreen = false
        }
    }

    private var visual: some View {
        ZStack(alignment: .top) {
            VisualizerView(engine: model.engine)
            if !isFullscreen && !widget {
                HeaderBar(onFullscreen: enterFullscreen)
            }
        }
        .frame(minWidth: minSize.width, minHeight: minSize.height)
        .background(Color.black)
        // Run under the (hidden) title bar too: the header replaces it and
        // must line up with the traffic lights, which live in that strip.
        .ignoresSafeArea()
        .overlay { audioStatus }
        .overlay(alignment: .bottom) {
            if model.audioIntroSeen && model.capturing && model.showListenHint {
                ListenHintView(compact: widget)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: model.showListenHint)
        .overlay(alignment: .topTrailing) {
            if widget {
                WidgetControls()
                    .opacity(hoveringVisual ? 1 : 0)
                    .animation(.easeInOut(duration: 0.15), value: hoveringVisual)
            }
        }
        .onHover { hoveringVisual = $0 }
        // Drop an .avs or .json preset, or a .cube look, on the visuals.
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            return model.open(url)
        }
        .contextMenu {
            Button("Next Random Preset") { model.shuffleNext() }
            LookMenu(picture: model.picture)
            Divider()
            if widget {
                Button("Leave Widget Mode") { model.widgetMode = false }
            } else if isFullscreen {
                Button("Exit Fullscreen") { model.engine.renderView.window?.toggleFullScreen(nil) }
            } else {
                Button("Widget Mode") { model.widgetMode = true }
                Button(model.showSidebar ? "Hide Sidebar" : "Show Sidebar") { model.showSidebar.toggle() }
                Button("Fullscreen") { enterFullscreen() }
            }
        }
    }

    @ViewBuilder private var audioStatus: some View {
        if !model.audioIntroSeen {
            AudioIntroView(compact: widget)
        } else if !model.capturing, let message = model.lastError {
            AudioProblemView(message: message, compact: widget)
        }
    }

    private func enterFullscreen() {
        guard !widget, let window = model.engine.renderView.window else { return }
        if !window.styleMask.contains(.fullScreen) {
            model.isFullscreen = true
            NSCursor.setHiddenUntilMouseMoves(true)
            window.toggleFullScreen(nil)
        }
    }
}
