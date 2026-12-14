//
//  FocusWidget.swift
//  Focus — a Pomodoro timer widget for Pock.
//
//  Dock:   [ ◔ 18:42 ]   a progress ring and the time left. Tap it to open the Focus screen.
//
//  Focus screen (its own Touch Bar, on top of Pock's):
//    [✕] [◔ FOCUS · #3   18:42   ends 3:42] [❚❚] [+5] [▶|] [■]  FOCUS [15][25][45][60] [BREAK 5m] [TODAY 3/8 · 1h15] [🔈] [AUTO]
//
//  The robot in AI Dock reads the same state (io.github.crew-12-to-moon.focus) and reacts to it.
//

import AppKit

// MARK: - PockKit protocol (same Objective-C name as PockKit's)

@objc(PKWidget) public protocol PKWidget: AnyObject {
    static var identifier: String { get }
    var customizationLabel: String { get set }
    var view: NSView! { get set }
    init()
    @objc optional var imageForCustomization: NSImage { get }
    @objc optional func prepareForCustomization()
    @objc optional func viewWillAppear()
    @objc optional func viewDidAppear()
    @objc optional func viewWillDisappear()
    @objc optional func viewDidDisappear()
}

// MARK: - Full-width Touch Bar on top of Pock's

private enum Presenter {
    private static var helper: NSObjectProtocol? {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Pock"
        let target = name.replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "(", with: "_").replacingOccurrences(of: ")", with: "_")
        return objc_getClass("\(target).TouchBarHelper") as? NSObjectProtocol
    }

    static func present(_ tb: NSTouchBar) {
        if let h = helper, h.responds(to: Selector(("presentOnTop:"))) {
            h.perform(Selector(("presentOnTop:")), with: tb)
            if h.responds(to: Selector(("hideCloseButtonIfNeeded"))) { h.perform(Selector(("hideCloseButtonIfNeeded"))) }
            return
        }
        typealias Fn = @convention(c) (AnyClass, Selector, NSTouchBar, Int64, NSString?) -> Void
        let sel = Selector(("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:"))
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(NSTouchBar.self, sel, tb, 1, nil)
    }

    static func dismiss(_ tb: NSTouchBar) {
        if let h = helper, h.responds(to: Selector(("dismissFromTop:"))) {
            h.perform(Selector(("dismissFromTop:")), with: tb); return
        }
        typealias Fn = @convention(c) (AnyClass, Selector, NSTouchBar) -> Void
        let sel = Selector(("dismissSystemModalTouchBar:"))
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(NSTouchBar.self, sel, tb)
    }
}

// MARK: - Look: dark rounded keys, SF Rounded, soft accents (matches the robot)

private enum Look {
    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
    static let key      = rgb(0.14, 0.14, 0.16)
    static let keyDown  = rgb(0.26, 0.26, 0.30)
    static let text     = rgb(0.96, 0.96, 0.97)
    static let sub      = rgb(0.58, 0.59, 0.64)
    static let faint    = rgb(0.32, 0.33, 0.37)
    static let focus    = rgb(1.00, 0.60, 0.28)    // ember
    static let rest     = rgb(0.72, 0.60, 1.00)    // lilac
    static let paused   = rgb(1.00, 0.80, 0.36)
    static let good     = rgb(0.40, 0.92, 0.62)

    static func accent(_ p: Pomodoro) -> NSColor {
        p.paused ? paused : p.phase == .rest ? rest : focus
    }

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .semibold, mono: Bool = false) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        var desc = base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor
        if mono {
            desc = desc.addingAttributes([.featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: 6,      // kNumberSpacingType
                NSFontDescriptor.FeatureKey.selectorIdentifier: 0   // kMonospacedNumbersSelector
            ]]])
        }
        return NSFont(descriptor: desc, size: size) ?? base
    }

    static func attrs(_ size: CGFloat, _ color: NSColor, _ weight: NSFont.Weight, mono: Bool) -> [NSAttributedString.Key: Any] {
        [.font: font(size, weight, mono: mono), .foregroundColor: color]
    }

    static func width(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight = .semibold, mono: Bool = false) -> CGFloat {
        (s as NSString).size(withAttributes: attrs(size, .white, weight, mono: mono)).width
    }

    /// Draws `s` with its vertical centre at `cy`.
    static func text(_ s: String, x: CGFloat, cy: CGFloat, size: CGFloat, color: NSColor = text,
                     weight: NSFont.Weight = .semibold, mono: Bool = false) {
        let a = attrs(size, color, weight, mono: mono)
        let h = (s as NSString).size(withAttributes: a).height
        (s as NSString).draw(at: NSPoint(x: x, y: cy - h / 2), withAttributes: a)
    }

    static func centered(_ s: String, in r: NSRect, cy: CGFloat? = nil, size: CGFloat, color: NSColor = text,
                         weight: NSFont.Weight = .semibold, mono: Bool = false) {
        text(s, x: r.midX - width(s, size, weight, mono: mono) / 2, cy: cy ?? r.midY, size: size,
             color: color, weight: weight, mono: mono)
    }

    static func glow(_ c: NSColor, radius: CGFloat = 3, _ draw: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        let s = NSShadow(); s.shadowColor = c.withAlphaComponent(0.7); s.shadowBlurRadius = radius; s.shadowOffset = .zero; s.set()
        draw()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Progress ring starting at 12 o'clock (flipped coordinates).
    static func ring(_ c: NSPoint, _ r: CGFloat, _ progress: Double, _ color: NSColor, width: CGFloat) {
        let track = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        track.lineWidth = width
        color.withAlphaComponent(0.2).setStroke(); track.stroke()
        guard progress > 0.001 else { return }
        let arc = NSBezierPath()
        arc.appendArc(withCenter: c, radius: r, startAngle: -90, endAngle: -90 + 360 * CGFloat(min(1, progress)), clockwise: false)
        arc.lineWidth = width; arc.lineCapStyle = .round
        glow(color, radius: 2.5) { color.setStroke(); arc.stroke() }
    }

    // icons, centred on c, sized by s
    static func play(_ c: NSPoint, _ s: CGFloat, _ color: NSColor) {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: c.x - s * 0.38, y: c.y - s * 0.5)); p.line(to: NSPoint(x: c.x + s * 0.5, y: c.y))
        p.line(to: NSPoint(x: c.x - s * 0.38, y: c.y + s * 0.5)); p.close()
        p.lineJoinStyle = .round; p.lineWidth = s * 0.12
        color.setFill(); color.setStroke(); p.fill(); p.stroke()
    }
    static func pause(_ c: NSPoint, _ s: CGFloat, _ color: NSColor) {
        color.setFill()
        for dx in [-0.3, 0.3] as [CGFloat] {
            NSBezierPath(roundedRect: NSRect(x: c.x + dx * s - s * 0.13, y: c.y - s * 0.5, width: s * 0.26, height: s),
                         xRadius: s * 0.1, yRadius: s * 0.1).fill()
        }
    }
    static func stop(_ c: NSPoint, _ s: CGFloat, _ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: c.x - s / 2, y: c.y - s / 2, width: s, height: s), xRadius: s * 0.2, yRadius: s * 0.2).fill()
    }
    static func skip(_ c: NSPoint, _ s: CGFloat, _ color: NSColor) {
        play(NSPoint(x: c.x - s * 0.15, y: c.y), s * 0.9, color)
        NSBezierPath(roundedRect: NSRect(x: c.x + s * 0.38, y: c.y - s * 0.45, width: s * 0.17, height: s * 0.9),
                     xRadius: s * 0.08, yRadius: s * 0.08).fill()
    }
    static func check(_ c: NSPoint, _ s: CGFloat, _ color: NSColor) {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: c.x - s * 0.45, y: c.y)); p.line(to: NSPoint(x: c.x - s * 0.12, y: c.y + s * 0.35))
        p.line(to: NSPoint(x: c.x + s * 0.5, y: c.y - s * 0.4))
        p.lineWidth = s * 0.2; p.lineCapStyle = .round; p.lineJoinStyle = .round
        color.setStroke(); p.stroke()
    }
    static func speaker(_ c: NSPoint, _ s: CGFloat, _ color: NSColor, on: Bool) {
        color.setFill(); color.setStroke()
        let body = NSBezierPath()
        body.move(to: NSPoint(x: c.x - s * 0.55, y: c.y - s * 0.18)); body.line(to: NSPoint(x: c.x - s * 0.3, y: c.y - s * 0.18))
        body.line(to: NSPoint(x: c.x, y: c.y - s * 0.45)); body.line(to: NSPoint(x: c.x, y: c.y + s * 0.45))
        body.line(to: NSPoint(x: c.x - s * 0.3, y: c.y + s * 0.18)); body.line(to: NSPoint(x: c.x - s * 0.55, y: c.y + s * 0.18))
        body.close(); body.fill()
        if on {
            for (i, r) in [s * 0.28, s * 0.52].enumerated() {
                let w = NSBezierPath()
                w.appendArc(withCenter: NSPoint(x: c.x + s * 0.02, y: c.y), radius: r, startAngle: -45, endAngle: 45)
                w.lineWidth = s * 0.11; w.lineCapStyle = .round; w.stroke()
                _ = i
            }
        } else {
            let x = NSBezierPath()
            x.move(to: NSPoint(x: c.x + s * 0.18, y: c.y - s * 0.22)); x.line(to: NSPoint(x: c.x + s * 0.55, y: c.y + s * 0.22))
            x.move(to: NSPoint(x: c.x + s * 0.18, y: c.y + s * 0.22)); x.line(to: NSPoint(x: c.x + s * 0.55, y: c.y - s * 0.22))
            x.lineWidth = s * 0.11; x.lineCapStyle = .round; x.stroke()
        }
    }
    static func cross(_ c: NSPoint, _ s: CGFloat, _ color: NSColor) {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: c.x - s / 2, y: c.y - s / 2)); p.line(to: NSPoint(x: c.x + s / 2, y: c.y + s / 2))
        p.move(to: NSPoint(x: c.x - s / 2, y: c.y + s / 2)); p.line(to: NSPoint(x: c.x + s / 2, y: c.y - s / 2))
        p.lineWidth = 1.8; p.lineCapStyle = .round
        color.setStroke(); p.stroke()
    }
}

// MARK: - Key: a fixed-size button that paints itself from live state

private final class Key: NSButton {
    private let w: CGFloat
    private let paint: (NSRect, Bool) -> Void
    var onTap: (() -> Void)?
    var plain = false
    var fillColor: () -> NSColor? = { nil }

    init(_ width: CGFloat, plain: Bool = false, paint: @escaping (NSRect, Bool) -> Void) {
        self.w = width; self.paint = paint
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        self.plain = plain
        title = ""; isBordered = false
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        target = self; action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: w, height: 30) }
    override var isFlipped: Bool { true }

    @objc private func fire() { onTap?() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill(); bounds.fill()
        if !plain {
            (fillColor() ?? (isHighlighted ? Look.keyDown : Look.key)).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7).fill()
            if isHighlighted, fillColor() != nil {
                NSColor.white.withAlphaComponent(0.15).setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7).fill()
            }
        }
        paint(bounds, isHighlighted)
    }
}

// MARK: - Widget

@objc(FocusWidget)
public final class FocusWidget: NSObject, PKWidget, NSTouchBarDelegate {

    public static var identifier: String = "io.github.crew-12-to-moon.focus"
    public var customizationLabel: String = "Focus"
    public var view: NSView!

    private var p = Pomodoro.load()
    private var button: Key!
    private let panel = NSStackView()
    private var overlay: NSTouchBar?
    private var ticker: Timer?
    private var flashUntil = Date.distantPast
    private static let panelItem = NSTouchBarItem.Identifier("io.github.crew-12-to-moon.focus.panel")

    public var imageForCustomization: NSImage {
        NSImage(size: NSSize(width: 76, height: 30), flipped: true) { r in
            NSColor.black.setFill(); r.fill()
            Look.key.setFill(); NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
            Look.ring(NSPoint(x: 16, y: 15), 8, 0.66, Look.focus, width: 2.2)
            Look.text("Focus", x: 30, cy: 15, size: 12)
            return true
        }
    }

    public required override init() {
        super.init()
        panel.orientation = .horizontal
        panel.alignment = .centerY
        panel.spacing = 5
        panel.wantsLayer = true
        panel.layer?.backgroundColor = NSColor.black.cgColor

        button = dockKey()
        let dock = NSStackView(views: [button])
        dock.orientation = .horizontal
        view = dock

        // A phase that ran out while Pock wasn't running: count it, don't start a stale break.
        if p.running, let e = p.ends, e < Date().addingTimeInterval(-60) {
            if p.phase == .focus { p.done += 1; p.minutes += p.length / Pomodoro.minute }
            p.stop(); p.save()
        }
        startTicker()
    }

    deinit {
        ticker?.invalidate()
        if let o = overlay { Presenter.dismiss(o) }
    }

    public func viewWillAppear() { startTicker(); refresh() }
    public func viewDidDisappear() { }                       // keep ticking: sessions must end on time

    // MARK: clock

    private func startTicker() {
        guard ticker == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func tick() {
        // Pick up changes made elsewhere (e.g. `defaults write`), then advance the clock.
        if !p.running { p = Pomodoro.load() }
        if let ev = p.tick() {
            p.save()
            finished(ev)
        }
        if p.running || Date() < flashUntil.addingTimeInterval(1) { refresh() }
    }

    private func finished(_ ev: Pomodoro.Event) {
        flashUntil = Date().addingTimeInterval(4)
        if Pomodoro.sound { NSSound(named: ev == .focusDone ? "Glass" : "Hero")?.play() }
        // Let the AI Dock robot celebrate.
        let name = ev == .focusDone ? "aidock.happy" : "aidock.focus.break-over"
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(name as CFString), nil, nil, true)
    }

    private func refresh() {
        button.needsDisplay = true
        panel.arrangedSubviews.forEach { $0.needsDisplay = true }
    }

    /// Change state, save, repaint.
    private func change(_ f: (inout Pomodoro) -> Void) {
        f(&p)
        p.save()
        refresh()
    }

    // MARK: dock button

    private func dockKey() -> Key {
        let k = Key(76) { [weak self] r, _ in
            guard let self = self else { return }
            let p = self.p
            let accent = Look.accent(p)
            let c = NSPoint(x: 16, y: r.midY)
            Look.ring(c, 8.2, p.progress, accent, width: 2.2)
            switch (p.phase, p.paused) {
            case (.idle, _):   Look.play(NSPoint(x: c.x + 0.6, y: c.y), 6, accent)
            case (_, true):    Look.pause(c, 5.5, accent)
            default: break
            }
            if p.phase == .idle {
                Look.text("Focus", x: 30, cy: r.midY, size: 12.5)
            } else {
                Look.text(Self.clock(p.remaining), x: 29.5, cy: r.midY, size: 13, color: p.paused ? Look.paused : Look.text, mono: true)
            }
        }
        k.fillColor = { [weak self] in
            guard let self = self, Date() < self.flashUntil else { return nil }
            // pulse after a session ends
            let on = Int(Date().timeIntervalSince1970 * 2) % 2 == 0
            return Look.accent(self.p).withAlphaComponent(on ? 0.45 : 0.2)
        }
        k.onTap = { [weak self] in self?.openPanel() }
        return k
    }

    // MARK: Focus screen

    private func openPanel() {
        guard overlay == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self, self.overlay == nil else { return }
            self.buildPanel()
            let tb = NSTouchBar()
            tb.delegate = self
            tb.defaultItemIdentifiers = [Self.panelItem]
            self.overlay = tb
            Presenter.present(tb)
        }
    }

    private func closePanel() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self, let tb = self.overlay else { return }
            Presenter.dismiss(tb)
            self.overlay = nil
        }
    }

    public func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard identifier == Self.panelItem else { return nil }
        let item = NSCustomTouchBarItem(identifier: identifier)
        item.view = panel
        return item
    }

    /// Built once per opening. Keys never get swapped while you tap them: they repaint from live state.
    private func buildPanel() {
        panel.arrangedSubviews.forEach { panel.removeArrangedSubview($0); $0.removeFromSuperview() }
        let views: [NSView] = [
            closeKey(), statusKey(),
            playKey(), plusKey(), skipKey(), stopKey(),
            gap(6), label("FOCUS"),
        ] + [15, 25, 45, 60].map { chip($0) } + [
            breakKey(), gap(6), todayKey(), soundKey(), autoKey(),
        ]
        views.forEach { panel.addArrangedSubview($0) }
    }

    private func closeKey() -> Key {
        let k = Key(34) { r, _ in Look.cross(NSPoint(x: r.midX, y: r.midY), 8, Look.sub) }
        k.onTap = { [weak self] in self?.closePanel() }
        return k
    }

    ///  ◔  FOCUS · #3          ends 3:42
    ///     18:42
    private func statusKey() -> Key {
        let k = Key(204) { [weak self] r, _ in
            guard let self = self else { return }
            let p = self.p
            let accent = Look.accent(p)
            let c = NSPoint(x: 18, y: r.midY)
            Look.ring(c, 10.5, p.progress, accent, width: 2.6)
            if p.phase == .idle { Look.play(NSPoint(x: c.x + 0.8, y: c.y), 7, accent) }
            else if p.paused { Look.pause(c, 7, accent) }
            else if p.phase == .rest { Look.check(c, 8, accent) }

            var caption: String
            switch p.phase {
            case .idle:  caption = "READY"
            case .focus: caption = "FOCUS · #\(p.done + 1)"
            case .rest:  caption = p.isLongBreak ? "LONG BREAK" : "SHORT BREAK"
            }
            if p.paused { caption += " · PAUSED" }
            Look.text(caption, x: 36, cy: 8.5, size: 8, color: p.paused ? Look.paused : Look.sub, weight: .bold)
            Look.text(Self.clock(p.remaining), x: 35.5, cy: 19.5, size: 16, color: Look.text, weight: .semibold, mono: true)

            let right: String
            if p.running { right = "ends " + Self.timeOfDay(Date().addingTimeInterval(p.remaining)) }
            else if p.phase == .idle { right = "\(Int(Pomodoro.focusMinutes)) min" }
            else { right = "paused" }
            let rw = Look.width(right, 9.5, .medium)
            Look.text(right, x: r.maxX - 10 - rw, cy: 19.5, size: 9.5, color: Look.sub, weight: .medium)
        }
        k.onTap = { [weak self] in self?.change { $0.toggle() } }
        return k
    }

    private func playKey() -> Key {
        let k = Key(42) { [weak self] r, _ in
            guard let self = self else { return }
            let c = NSPoint(x: r.midX, y: r.midY)
            if self.p.running { Look.pause(c, 10, Look.text) } else { Look.play(NSPoint(x: c.x + 1, y: c.y), 10, Look.text) }
        }
        k.onTap = { [weak self] in self?.change { $0.toggle() } }
        return k
    }

    private func plusKey() -> Key {
        let k = Key(42) { [weak self] r, _ in
            Look.centered("+5", in: r, size: 13, color: self?.p.phase == .idle ? Look.faint : Look.text)
        }
        k.onTap = { [weak self] in self?.change { $0.extend(minutes: 5) } }
        return k
    }

    private func skipKey() -> Key {
        let k = Key(42) { [weak self] r, _ in
            Look.skip(NSPoint(x: r.midX, y: r.midY), 10, self?.p.phase == .idle ? Look.faint : Look.text)
        }
        k.onTap = { [weak self] in self?.change { $0.skip() } }
        return k
    }

    private func stopKey() -> Key {
        let k = Key(42) { [weak self] r, _ in
            Look.stop(NSPoint(x: r.midX, y: r.midY), 9, self?.p.phase == .idle ? Look.faint : Look.text)
        }
        k.onTap = { [weak self] in self?.change { $0.stop() } }
        return k
    }

    /// Focus length preset. Applies to the next session (or the idle timer right away).
    private func chip(_ minutes: Int) -> Key {
        let k = Key(36) { r, _ in
            let on = Int(Pomodoro.focusMinutes) == minutes
            Look.centered("\(minutes)", in: r, size: 12.5, color: on ? .black : Look.text, weight: on ? .bold : .semibold)
        }
        k.fillColor = { Int(Pomodoro.focusMinutes) == minutes ? Look.focus : nil }
        k.onTap = { [weak self] in
            Pomodoro.focusMinutes = Double(minutes)
            self?.refresh()
        }
        return k
    }

    /// Short-break length: tap to cycle 5 → 10 → 15.
    private func breakKey() -> Key {
        let k = Key(62) { r, _ in
            Look.centered("BREAK", in: r, cy: 9, size: 7.5, color: Look.sub, weight: .bold)
            Look.centered("\(Int(Pomodoro.breakMinutes)) min", in: r, cy: 20, size: 11.5, color: Look.rest)
        }
        k.onTap = { [weak self] in
            let order: [Double] = [5, 10, 15]
            let i = order.firstIndex(of: Pomodoro.breakMinutes) ?? -1
            Pomodoro.breakMinutes = order[(i + 1) % order.count]
            self?.refresh()
        }
        return k
    }

    ///  3 of 8          1h 15m
    ///  ▬▬▬▭▭▭▭▭
    private func todayKey() -> Key {
        let k = Key(124) { [weak self] r, _ in
            guard let self = self else { return }
            let goal = Pomodoro.dailyGoal, done = self.p.done
            let reached = done >= goal
            Look.text("\(done) of \(goal)", x: 10, cy: 11, size: 11.5, color: reached ? Look.good : Look.text)
            let mins = Self.duration(self.p.minutes)
            let mw = Look.width(mins, 9.5, .medium)
            Look.text(mins, x: r.maxX - 10 - mw, cy: 11, size: 9.5, color: Look.sub, weight: .medium)
            // one segment per session in today's goal
            let x0: CGFloat = 10, total = r.width - 20, gapW: CGFloat = 2
            let seg = (total - gapW * CGFloat(goal - 1)) / CGFloat(goal)
            for i in 0..<goal {
                let s = NSRect(x: x0 + CGFloat(i) * (seg + gapW), y: 20.5, width: seg, height: 3)
                (i < done ? (reached ? Look.good : Look.focus) : Look.faint).setFill()
                NSBezierPath(roundedRect: s, xRadius: 1.5, yRadius: 1.5).fill()
            }
        }
        // tap to change today's goal: 4 → 6 → 8 → 10 → 12
        k.onTap = { [weak self] in
            let order = [4, 6, 8, 10, 12]
            let i = order.firstIndex(of: Pomodoro.dailyGoal) ?? -1
            Pomodoro.dailyGoal = order[(i + 1) % order.count]
            self?.refresh()
        }
        return k
    }

    private func soundKey() -> Key {
        let k = Key(40) { r, _ in
            Look.speaker(NSPoint(x: r.midX - 1, y: r.midY), 12, Pomodoro.sound ? Look.text : Look.sub, on: Pomodoro.sound)
        }
        k.onTap = { [weak self] in Pomodoro.sound.toggle(); self?.refresh() }
        return k
    }

    /// AUTO: after a break, start the next focus session by itself.
    private func autoKey() -> Key {
        let k = Key(50) { r, _ in
            let on = Pomodoro.autoStart
            Look.centered("AUTO", in: r, size: 10.5, color: on ? .black : Look.sub, weight: .bold)
        }
        k.fillColor = { Pomodoro.autoStart ? Look.good : nil }
        k.onTap = { [weak self] in Pomodoro.autoStart.toggle(); self?.refresh() }
        return k
    }

    private func label(_ s: String) -> Key {
        let k = Key(Look.width(s, 8, .bold) + 8, plain: true) { r, _ in
            Look.centered(s, in: r, size: 8, color: Look.sub, weight: .bold)
        }
        k.isEnabled = false
        return k
    }

    private func gap(_ w: CGFloat) -> Key {
        let k = Key(w, plain: true) { _, _ in }
        k.isEnabled = false
        return k
    }

    // MARK: formatting

    static func clock(_ s: TimeInterval) -> String {
        let t = Int(s.rounded(.up))
        return String(format: "%02d:%02d", t / 60, t % 60)
    }

    static func timeOfDay(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "h:mm"; return f.string(from: d)
    }

    static func duration(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }
}
