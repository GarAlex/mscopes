//
//  DockTile.swift
//  A live Dock icon: while audio is captured, the Dock tile shows a small
//  spectrum in the app's colours, flashes on detected beats and prints the
//  BPM once the detector has locked. Drawn through NSDockTile's content
//  view (the sanctioned way — Activity Monitor's CPU graph works like this)
//  at a modest rate; the bundle's static icon comes back when capture stops
//  or the option is off.
//
import AppKit

final class DockTileController {
    private let engine: VizEngine
    private let view = DockTileView()
    private var timer: Timer?
    private static let rate: TimeInterval = 1.0 / 15.0

    init(engine: VizEngine) { self.engine = engine }

    var running: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        NSApp.dockTile.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 128, height: 128)
        let t = Timer(timeInterval: Self.rate, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = Self.rate / 2
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        NSApp.dockTile.contentView = nil
        NSApp.dockTile.display()
    }

    private func tick() {
        var bands = [Float](repeating: 0, count: DockTileView.bandCount)
        engine.copyBands(&bands, count: bands.count)
        view.update(bands: bands, beat: engine.beatLevel, bpm: engine.bpm)
        NSApp.dockTile.display()
    }
}

final class DockTileView: NSView {
    static let bandCount = 20
    private var bands = [Float](repeating: 0, count: DockTileView.bandCount)
    private var smoothed = [Float](repeating: 0, count: DockTileView.bandCount)
    private var beat: Float = 0
    private var bpm: Float = 0

    func update(bands: [Float], beat: Float, bpm: Float) {
        self.bands = bands
        // Fast attack, slower release, like a meter. The engine already
        // hands over display-ready heights (copyBands), balanced across the
        // spectrum.
        for i in smoothed.indices {
            let v = min(1, max(0, bands[i]))
            smoothed[i] = v > smoothed[i] ? v : smoothed[i] * 0.72 + v * 0.28
        }
        self.beat = beat
        self.bpm = bpm
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        let radius = b.width * 0.2237   // the macOS icon squircle, near enough

        // Tile: near-black, a faint glass edge, brighter on a beat.
        let tile = NSBezierPath(roundedRect: b.insetBy(dx: 1, dy: 1), xRadius: radius, yRadius: radius)
        NSColor(calibratedWhite: 0.06 + 0.06 * CGFloat(beat), alpha: 1).setFill()
        tile.fill()
        NSColor(calibratedWhite: 1, alpha: 0.10 + 0.25 * CGFloat(beat)).setStroke()
        tile.lineWidth = 1.5
        tile.stroke()

        // Bars, cyan → violet → pink across the width, clipped to the tile.
        ctx.saveGState()
        tile.addClip()
        let n = smoothed.count
        let inset = b.width * 0.14
        let bottom = b.height * 0.24
        let top = b.height * 0.80
        let slot = (b.width - 2 * inset) / CGFloat(n)
        let barW = slot * 0.62
        let stops: [(CGFloat, NSColor)] = [
            (0.0, NSColor(calibratedRed: 0.45, green: 0.95, blue: 1.00, alpha: 1)),
            (0.5, NSColor(calibratedRed: 0.75, green: 0.55, blue: 1.00, alpha: 1)),
            (1.0, NSColor(calibratedRed: 1.00, green: 0.45, blue: 0.75, alpha: 1)),
        ]
        for i in 0..<n {
            let t = CGFloat(i) / CGFloat(max(n - 1, 1))
            let color = Self.lerp(stops, t)
            let h = max(2, CGFloat(smoothed[i]) * (top - bottom))
            let x = inset + CGFloat(i) * slot + (slot - barW) / 2
            let r = NSRect(x: x, y: bottom, width: barW, height: h)
            color.withAlphaComponent(0.55 + 0.45 * CGFloat(smoothed[i])).setFill()
            NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2).fill()
            // Glow on beats.
            if beat > 0.05 {
                color.withAlphaComponent(0.35 * CGFloat(beat)).setFill()
                NSBezierPath(roundedRect: r.insetBy(dx: -barW * 0.6, dy: -barW * 0.6),
                             xRadius: barW, yRadius: barW).fill()
            }
        }
        ctx.restoreGState()

        // BPM, once the detector has locked.
        if bpm > 0 {
            let text = String(format: "%.0f", bpm)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: b.height * 0.13, weight: .heavy),
                .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.55 + 0.45 * CGFloat(beat)),
            ]
            let size = text.size(withAttributes: attrs)
            text.draw(at: NSPoint(x: (b.width - size.width) / 2, y: b.height * 0.07), withAttributes: attrs)
        }
    }

    private static func lerp(_ stops: [(CGFloat, NSColor)], _ t: CGFloat) -> NSColor {
        var lo = stops[0], hi = stops[stops.count - 1]
        for s in stops { if s.0 <= t { lo = s }; if s.0 >= t { hi = s; break } }
        let span = max(hi.0 - lo.0, 0.0001)
        return lo.1.blended(withFraction: (t - lo.0) / span, of: hi.1) ?? lo.1
    }
}

/// Optional Menu Bar status item for controlling presets and widget mode while
/// MScopes runs in the background or as an ambient floating widget.
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private weak var model: EngineModel?
    private var item: NSStatusItem?

    init(model: EngineModel) {
        self.model = model
        super.init()
    }

    func install() {
        guard item == nil else { return }
        let s = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = s.button {
            let img = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "MScopes")
            img?.isTemplate = true
            btn.image = img
        }
        let menu = NSMenu()
        menu.delegate = self
        s.menu = menu
        item = s
    }

    func remove() {
        if let s = item {
            NSStatusBar.system.removeStatusItem(s)
            item = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let m = model else { return }

        let title = m.currentPresetTitle.isEmpty ? "MScopes" : m.currentPresetTitle
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if m.capturing && !m.activeSourceName.isEmpty {
            let src = NSMenuItem(title: "Audio: \(m.activeSourceName)", action: nil, keyEquivalent: "")
            src.isEnabled = false
            menu.addItem(src)
        }
        menu.addItem(.separator())

        addItem(to: menu, title: "Next Random Preset", action: #selector(nextRandom))
        addItem(to: menu, title: "Next Preset", action: #selector(nextPreset))
        addItem(to: menu, title: "Previous Preset", action: #selector(prevPreset))
        addItem(to: menu, title: "Next Look (\(m.picture.activeLookName))", action: #selector(nextLook))
        menu.addItem(.separator())

        let widget = addItem(to: menu, title: "Widget Mode", action: #selector(toggleWidget))
        widget.state = m.widgetMode ? .on : .off
        widget.isEnabled = !m.isFullscreen
        addItem(to: menu, title: "Show MScopes", action: #selector(showWindow))
        menu.addItem(.separator())

        addItem(to: menu, title: m.capturing ? "Stop Capture" : "Start Capture", action: #selector(toggleCapture))
        addItem(to: menu, title: "Quit MScopes", action: #selector(quitApp))
    }

    @discardableResult
    private func addItem(to menu: NSMenu, title: String, action: Selector) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
        mi.target = self
        menu.addItem(mi)
        return mi
    }

    @objc private func nextRandom() { model?.shuffleNext() }
    @objc private func nextPreset() { model?.stepPreset(1) }
    @objc private func prevPreset() { model?.stepPreset(-1) }
    @objc private func nextLook() {
        guard let m = model else { return }
        m.picture.nextLook()
        m.flashOSD("Look: \(m.picture.activeLookName)")
    }
    @objc private func toggleWidget() { model?.widgetMode.toggle() }
    @objc private func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        model?.engine.renderView.window?.makeKeyAndOrderFront(nil)
    }
    @objc private func toggleCapture() {
        guard let m = model else { return }
        if m.capturing { m.stop() } else { m.start() }
    }
    @objc private func quitApp() { NSApp.terminate(nil) }
}
