import Darwin
import Foundation

/// What the transmit panel shows.
public struct KeyerSnapshot: Equatable {
    public var sent: String = ""        // already transmitted (most recent ~2000 characters)
    public var current: String = ""     // token being sent right now
    public var pending: String = ""     // editable, not yet sent
    public var isSending = false
    public var keyDown = false

    public init(sent: String = "", current: String = "", pending: String = "", isSending: Bool = false, keyDown: Bool = false) {
        self.sent = sent; self.current = current; self.pending = pending; self.isSending = isSending; self.keyDown = keyDown
    }
}

/// Text-to-CW keyer that drives a `KeyLine` with precise timing on a dedicated thread.
///
/// Safety model:
/// * `stop()` drops the key line *on the calling thread* before anything else, so it does not wait
///   for the keyer thread to wake up. A generation counter, checked under the same lock as every
///   key-down, guarantees the keyer thread can't re-key after a stop.
/// * A watchdog on a separate queue forces key-up if the line has been down longer than
///   `maxKeyDown` — longer than any legitimate element — whatever the keyer thread is doing.
/// * The keyer only keys while text is queued; it never holds the key between characters.
public final class CWKeyer {
    public var onUpdate: ((KeyerSnapshot) -> Void)?
    /// Called if the watchdog had to intervene.
    public var onWatchdog: (() -> Void)?

    private let lock = NSLock()
    private let wake = NSCondition()
    private var _keyLine: KeyLine?
    private var _timing: SendTiming
    private var generation = 0
    private var sent = ""
    private var current = ""
    private var pending = ""
    private var keyIsDown = false
    private var keyDownSince: UInt64 = 0
    private var running = true
    private var thread: Thread?
    private var watchdog: DispatchSourceTimer?
    /// Test hook: simulates a stalled keyer thread by blocking (uninterruptibly) after a key-down.
    var testStallAfterKeyDown: TimeInterval = 0

    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return tb
    }()

    public init(keyLine: KeyLine? = nil, timing: SendTiming = SendTiming()) {
        _keyLine = keyLine
        _timing = timing
        let t = Thread { [weak self] in self?.run() }
        t.name = "CW keyer"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
        startWatchdog()
    }

    deinit { shutdown() }

    public func shutdown() {
        stop()
        lock.lock(); running = false; lock.unlock()
        wake.lock(); wake.broadcast(); wake.unlock()
        watchdog?.cancel(); watchdog = nil
    }

    // MARK: Configuration

    public var keyLine: KeyLine? {
        get { lock.lock(); defer { lock.unlock() }; return _keyLine }
        set {
            stop()   // never switch outputs mid-character
            lock.lock(); _keyLine = newValue; lock.unlock()
        }
    }

    public var timing: SendTiming {
        get { lock.lock(); defer { lock.unlock() }; return _timing }
        set { lock.lock(); _timing = newValue; lock.unlock() }
    }

    /// Longest the key may stay down before the watchdog intervenes. The longest real element is a dah
    /// (≈3 dits); this allows 12 dits, and never less than 0.5 s, so timing jitter can't trip it.
    public var maxKeyDown: TimeInterval {
        max(0.5, 12 * timing.ditSeconds)
    }

    // MARK: Queue

    public func enqueue(_ text: String) {
        guard !text.isEmpty else { return }
        lock.lock(); pending += text; lock.unlock()
        publish()
        wake.lock(); wake.signal(); wake.unlock()
    }

    /// Replace the unsent text (the operator edited it).
    public func setPending(_ text: String) {
        lock.lock(); pending = text; lock.unlock()
        publish()
        wake.lock(); wake.signal(); wake.unlock()
    }

    public func clearSentHistory() {
        lock.lock(); sent = ""; lock.unlock()
        publish()
    }

    /// Emergency stop: key up now, discard everything queued.
    public func stop() {
        lock.lock()
        generation += 1
        _keyLine?.setKey(false)
        keyIsDown = false
        pending = ""
        if !current.isEmpty { sent += " ✕ "; current = "" }   // marks where sending was cut off
        lock.unlock()
        publish()
        wake.lock(); wake.signal(); wake.unlock()
    }

    public var snapshot: KeyerSnapshot {
        lock.lock(); defer { lock.unlock() }
        return KeyerSnapshot(sent: sent, current: current, pending: pending,
                             isSending: !current.isEmpty || !pending.isEmpty, keyDown: keyIsDown)
    }

    private func publish() { onUpdate?(snapshot) }

    // MARK: Keyer thread

    /// Asks the scheduler for real-time treatment (as Core Audio threads do) so elements aren't
    /// stretched when the Mac is busy: up to 0.5 ms of work, guaranteed within any 2 ms window.
    private func makeRealtime() {
        var policy = thread_time_constraint_policy_data_t(
            period: 0,
            computation: UInt32(Self.ticks(0.0005)),
            constraint: UInt32(Self.ticks(0.002)),
            preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &policy) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(mach_thread_self(), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
        if result != KERN_SUCCESS { diag(.warning, "keyer", "Real-time scheduling unavailable (\(result)); timing may jitter under load") }
    }

    private func run() {
        makeRealtime()
        while true {
            wake.lock()
            while isIdle() { wake.wait() }
            wake.unlock()
            lock.lock()
            if !running { lock.unlock(); return }
            let gen = generation
            guard let token = takeToken() else { lock.unlock(); continue }
            current = token.display
            let t = _timing
            lock.unlock()
            publish()

            var ok = true
            var deadline = mach_absolute_time()
            if let pattern = token.pattern {
                for ev in MorseTiming.events(forPattern: pattern, timing: t) {
                    ok = ev.down ? keyDown(gen) : keyUp(gen)
                    if !ok { break }
                    if ev.down && testStallAfterKeyDown > 0 { Thread.sleep(forTimeInterval: testStallAfterKeyDown) }
                    deadline += Self.ticks(ev.seconds)
                    ok = sleep(until: deadline, gen: gen)
                    if !ok { break }
                }
                if ok { ok = keyUp(gen) }
                if ok {
                    deadline += Self.ticks(MorseTiming.characterGap(t))
                    ok = sleep(until: deadline, gen: gen)
                }
            } else {
                deadline += Self.ticks(MorseTiming.wordGapExtra(t))
                ok = sleep(until: deadline, gen: gen)
            }

            lock.lock()
            if ok && generation == gen {
                sent += token.display
                if sent.count > 2000 { sent = String(sent.suffix(1500)) }
                current = ""
            }
            lock.unlock()
            publish()
        }
    }

    private func isIdle() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && pending.isEmpty
    }

    /// Removes the next sendable token from `pending` (lock held). Unknown characters are skipped.
    private func takeToken() -> MorseCode.Token? {
        while !pending.isEmpty {
            if pending.first == "<", let close = pending.firstIndex(of: ">"),
               pending.distance(from: pending.startIndex, to: close) <= 4 {
                let candidate = String(pending[...close])
                if let tok = MorseCode.tokenize(candidate).tokens.first, tok.pattern != nil {
                    pending.removeSubrange(...close)
                    return tok
                }
            }
            let ch = pending.removeFirst()
            if ch == " " || ch == "\n" {
                // Collapse runs of spaces into one word gap.
                if sent.last == " " || sent.isEmpty { continue }
                return MorseCode.Token(display: " ", pattern: nil)
            }
            let up = String(ch).uppercased()
            if up.count == 1, let p = MorseCode.table[Character(up)] {
                return MorseCode.Token(display: up, pattern: p)
            }
            diag(.warning, "keyer", "Skipped character with no Morse equivalent: \(ch)")
        }
        return nil
    }

    private func keyDown(_ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard generation == gen, running, let line = _keyLine else { return generation == gen && _keyLine == nil }
        line.setKey(true)
        if !keyIsDown { keyDownSince = mach_absolute_time() }
        keyIsDown = true
        return true
    }

    private func keyUp(_ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        _keyLine?.setKey(false)
        keyIsDown = false
        return generation == gen
    }

    /// Sleeps in ≤ 2 ms slices so a stop is noticed quickly; returns false if stopped.
    private func sleep(until deadline: UInt64, gen: Int) -> Bool {
        let slice = Self.ticks(0.002)
        while true {
            lock.lock(); let alive = generation == gen && running; lock.unlock()
            if !alive { return false }
            let now = mach_absolute_time()
            if now >= deadline { return true }
            mach_wait_until(min(deadline, now + slice))
        }
    }

    // MARK: Watchdog

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "keyer.watchdog", qos: .userInteractive))
        timer.schedule(deadline: .now() + 0.05, repeating: 0.02)
        timer.setEventHandler { [weak self] in self?.checkWatchdog() }
        watchdog = timer
        timer.resume()
    }

    private func checkWatchdog() {
        let limit = Self.ticks(maxKeyDown)
        lock.lock()
        let tripped = keyIsDown && mach_absolute_time() - keyDownSince > limit
        lock.unlock()
        if tripped {
            diag(.error, "keyer", "Watchdog: key held down longer than \(String(format: "%.2f", maxKeyDown)) s; forced key-up and cleared the queue")
            stop()
            onWatchdog?()
        }
    }

    static func ticks(_ seconds: Double) -> UInt64 {
        UInt64(max(0, seconds) * 1e9 * Double(timebase.denom) / Double(timebase.numer))
    }
}
