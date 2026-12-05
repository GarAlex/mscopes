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
    @Environment(\.openWindow) private var openWindow
    @State private var hoveringVisual = false
    @State private var hoveringHeader = false
    @State private var headerVisible = true
    @State private var headerHideTask: Task<Void, Never>?
    @State private var eventMonitor: Any?

    private var isFullscreen: Bool { model.isFullscreen }
    private var widget: Bool { model.widgetMode }
    private var showHeader: Bool {
        !isFullscreen && !widget && (model.showSidebar || headerVisible || hoveringHeader)
    }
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
        .onAppear {
            if model.audioIntroSeen { model.start() }
            installEventMonitor()
            if !model.showSidebar { scheduleHeaderHide() }
        }
        .onDisappear {
            removeEventMonitor()
            headerHideTask?.cancel()
            model.stop()
        }
        .onChange(of: model.showSidebar) { _, shown in
            if shown {
                headerHideTask?.cancel()
                headerVisible = true
            } else {
                scheduleHeaderHide()
            }
        }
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
                    .onHover { hovering in
                        hoveringHeader = hovering
                        if hovering {
                            headerHideTask?.cancel()
                            headerVisible = true
                        } else if !model.showSidebar {
                            scheduleHeaderHide()
                        }
                    }
                    .opacity(showHeader ? 1 : 0)
                    .allowsHitTesting(showHeader)
                    .animation(.easeInOut(duration: 0.25), value: showHeader)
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
        .overlay(alignment: .bottomLeading) {
            if let osd = model.osdText {
                Text(osd)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(.black.opacity(0.6)))
                    .padding(14)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.osdText)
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
            if model.currentFavoriteKey != nil {
                Button(model.isCurrentFavorite ? "Remove from Favorites" : "Add to Favorites") {
                    model.toggleCurrentFavorite()
                }
            }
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

    private func toggleFullscreen() {
        guard !widget, let window = model.engine.renderView.window else { return }
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        } else {
            enterFullscreen()
        }
    }

    private func scheduleHeaderHide() {
        headerHideTask?.cancel()
        guard !model.showSidebar && !isFullscreen && !widget && !hoveringHeader else { return }
        headerHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, !model.showSidebar, !hoveringHeader else { return }
            headerVisible = false
        }
    }

    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved]) { event in
            guard let mainWin = model.engine.renderView.window else { return event }
            if event.type == .mouseMoved {
                if event.window === mainWin && !model.showSidebar && !isFullscreen && !widget {
                    if !headerVisible { headerVisible = true }
                    scheduleHeaderHide()
                }
                return event
            }
            // Direct keyboard shortcuts on the main visualizer window (ignored
            // while editing text in a field/editor or when modifiers are held).
            guard event.window === mainWin,
                  !(mainWin.firstResponder is NSText),
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                return event
            }
            switch event.keyCode {
            case 124: // Right arrow: next preset / album track
                model.stepPreset(1)
                return nil
            case 123: // Left arrow: previous preset / album track
                model.stepPreset(-1)
                return nil
            case 49:  // Space: next random preset
                model.shuffleNext()
                return nil
            default:
                break
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f":
                if !widget { toggleFullscreen() }
                return nil
            case "h":
                model.showHUD.toggle()
                model.flashOSD(model.showHUD ? "HUD On" : "HUD Off")
                return nil
            case "l":
                model.picture.nextLook()
                model.flashOSD("Look: \(model.picture.activeLookName)")
                return nil
            case "p":
                openWindow(id: PictureWindow.windowID)
                return nil
            default:
                return event
            }
        }
    }

    private func removeEventMonitor() {
        if let m = eventMonitor {
            NSEvent.removeMonitor(m)
            eventMonitor = nil
        }
    }
}
