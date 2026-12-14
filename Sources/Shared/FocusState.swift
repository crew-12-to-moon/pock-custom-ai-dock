//
//  FocusState.swift
//  Pomodoro state shared by the Focus widget (which runs the timer) and AI Dock
//  (whose robot reacts to it). Both compile this file; the state lives in the
//  io.github.crew-12-to-moon.focus defaults, so it also survives Pock restarts.
//
//  Settings:  defaults write io.github.crew-12-to-moon.focus <key> <value>
//    FocusMinutes (25)  BreakMinutes (5)  LongBreakMinutes (15)  LongBreakEvery (4)
//    DailyGoal (8)  Sound (YES)  AutoStart (NO)
//

import Foundation

enum FocusStore {
    static let test = ProcessInfo.processInfo.environment["AIDOCK_TEST_FOCUS_SUITE"]
    static let suite = test ?? "io.github.crew-12-to-moon.focus"
    static let d = UserDefaults(suiteName: suite) ?? .standard
}


struct Pomodoro {
    enum Phase: String { case idle, focus, rest }
    enum Event { case focusDone, breakDone }

    var phase: Phase = .idle
    var ends: Date?                       // running
    var pausedLeft: TimeInterval?         // paused: seconds left
    var length: TimeInterval = 0
    var done = 0                          // focus sessions finished today
    var minutes: Double = 0               // focus minutes finished today
    var day = ""

    // MARK: settings

    /// Test hook: AIDOCK_POMO_SCALE=1 makes a "minute" last one second.
    static var minute: TimeInterval {
        ProcessInfo.processInfo.environment["AIDOCK_POMO_SCALE"].flatMap(Double.init) ?? 60
    }
    private static func num(_ key: String, _ def: Double) -> Double {
        let v = FocusStore.d.double(forKey: key); return v > 0 ? v : def
    }
    private static func flag(_ key: String, _ def: Bool) -> Bool { FocusStore.d.object(forKey: key) as? Bool ?? def }

    static var focusMinutes: Double {
        get { num("FocusMinutes", 25) } set { FocusStore.d.set(newValue, forKey: "FocusMinutes") }
    }
    static var breakMinutes: Double {
        get { num("BreakMinutes", 5) } set { FocusStore.d.set(newValue, forKey: "BreakMinutes") }
    }
    static var longBreakMinutes: Double { num("LongBreakMinutes", 15) }
    static var longBreakEvery: Int { Int(num("LongBreakEvery", 4)) }
    static var dailyGoal: Int {
        get { Int(num("DailyGoal", 8)) } set { FocusStore.d.set(newValue, forKey: "DailyGoal") }
    }
    static var sound: Bool {
        get { flag("Sound", true) } set { FocusStore.d.set(newValue, forKey: "Sound") }
    }
    static var autoStart: Bool {
        get { flag("AutoStart", false) } set { FocusStore.d.set(newValue, forKey: "AutoStart") }
    }

    // MARK: derived

    var paused: Bool { pausedLeft != nil }
    var running: Bool { phase != .idle && !paused }
    var remaining: TimeInterval {
        if let p = pausedLeft { return p }
        if let e = ends { return max(0, e.timeIntervalSinceNow) }
        return Pomodoro.focusMinutes * Pomodoro.minute
    }
    var progress: Double { phase == .idle || length <= 0 ? 0 : max(0, min(1, 1 - remaining / length)) }
    var isLongBreak: Bool { phase == .rest && length > Pomodoro.breakMinutes * Pomodoro.minute + 1 }

    static func today() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }

    // MARK: storage

    static func load() -> Pomodoro {
        let d = FocusStore.d
        var p = Pomodoro()
        p.phase = Phase(rawValue: d.string(forKey: "Pomo.Phase") ?? "") ?? .idle
        p.ends = d.object(forKey: "Pomo.Ends") as? Date
        p.pausedLeft = d.object(forKey: "Pomo.Paused") as? Double
        p.length = d.double(forKey: "Pomo.Length")
        p.day = d.string(forKey: "Pomo.Day") ?? ""
        p.done = d.integer(forKey: "Pomo.Done")
        p.minutes = d.double(forKey: "Pomo.Minutes")
        p.rollDay()
        return p
    }

    func save() {
        let d = FocusStore.d
        d.set(phase.rawValue, forKey: "Pomo.Phase")
        if let e = ends { d.set(e, forKey: "Pomo.Ends") } else { d.removeObject(forKey: "Pomo.Ends") }
        if let p = pausedLeft { d.set(p, forKey: "Pomo.Paused") } else { d.removeObject(forKey: "Pomo.Paused") }
        d.set(length, forKey: "Pomo.Length")
        d.set(done, forKey: "Pomo.Done")
        d.set(minutes, forKey: "Pomo.Minutes")
        d.set(day, forKey: "Pomo.Day")
    }

    // MARK: actions

    mutating func rollDay() {
        let t = Pomodoro.today()
        if day != t { day = t; done = 0; minutes = 0 }
    }

    mutating func start(_ ph: Phase, minutes m: Double) {
        phase = ph; length = m * Pomodoro.minute; ends = Date().addingTimeInterval(length); pausedLeft = nil
    }
    mutating func startFocus() { start(.focus, minutes: Pomodoro.focusMinutes) }
    mutating func startBreak() {
        let long = done > 0 && done % max(1, Pomodoro.longBreakEvery) == 0
        start(.rest, minutes: long ? Pomodoro.longBreakMinutes : Pomodoro.breakMinutes)
    }

    /// Start → pause → resume.
    mutating func toggle() {
        rollDay()
        if phase == .idle { startFocus() }
        else if let left = pausedLeft { ends = Date().addingTimeInterval(left); pausedLeft = nil }
        else { pausedLeft = remaining; ends = nil }
    }

    mutating func stop() { phase = .idle; ends = nil; pausedLeft = nil; length = 0 }

    /// Add time to whatever is running.
    mutating func extend(minutes m: Double) {
        guard phase != .idle else { return }
        let add = m * Pomodoro.minute
        length += add
        if pausedLeft != nil { pausedLeft! += add } else if let e = ends { ends = e.addingTimeInterval(add) }
    }

    /// Jump to the next phase without counting the current one.
    mutating func skip() {
        switch phase {
        case .idle:  break
        case .focus: startBreak()
        case .rest:  if Pomodoro.autoStart { startFocus() } else { stop() }
        }
    }

    /// Call every second. Moves on when a phase runs out and says what just finished.
    mutating func tick() -> Event? {
        guard running, let e = ends, e <= Date() else { return nil }
        if phase == .focus {
            rollDay()
            done += 1
            minutes += length / Pomodoro.minute
            startBreak()
            return .focusDone
        }
        if Pomodoro.autoStart { startFocus() } else { stop() }
        return .breakDone
    }
}
