import CoreLocation
import Foundation

/// Drives Race mode: decides when a pass is running, feeds samples to the store and publishes
/// what the HUD shows. Everything here is per GPS fix — the HUD only reads the published values.
@MainActor
final class RaceSession: ObservableObject {

    static let shared = RaceSession()

    /// History at the point being passed right now.
    @Published private(set) var readout = RaceReadout.empty
    /// True while a pass is being recorded.
    @Published private(set) var isRecording = false
    /// Fastest speed reached during the pass in progress, m/s.
    @Published private(set) var passMaxSpeed: Float = 0
    /// Distance covered during the pass in progress, metres.
    @Published private(set) var passDistance: CLLocationDistance = 0
    /// Points recorded in total, as far as the resident blocks know.
    @Published private(set) var knownPoints = 0

    /// A pass begins above this speed and ends after `stopGrace` below `stopSpeed`.
    private let startSpeed: Float = 3.0
    private let stopSpeed: Float = 1.0
    private let stopGrace: TimeInterval = 6

    /// Wall clock, not fix timestamps: a pass must also close when the fixes stop arriving
    /// altogether (phone parked, signal lost), not only when a slow fix comes in.
    private var lastMovingAt: Date?
    private var watchdog: Timer?
    private var passStartedAt: Date?
    private var lastSampleLocation: CLLocation?
    private var isEnabled = false

    private init() {}

    // MARK: - Mode

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if !enabled { endPass() }
        readout = .empty
    }

    /// Current speed against the previous pass at this point, m/s. Positive means faster now.
    var delta: Float? {
        guard let previous = readout.previous, let speed = currentSpeed else { return nil }
        return speed - previous
    }

    private(set) var currentSpeed: Float?

    // MARK: - Per fix

    func ingest(location: CLLocation, headingDegrees: Double?) {
        guard isEnabled else { return }

        let speed = Float(max(location.speed, 0))
        currentSpeed = location.speed >= 0 ? speed : nil

        // Pass boundaries.
        if speed > stopSpeed { lastMovingAt = Date() }
        if speed >= startSpeed, passStartedAt == nil { beginPass(at: location) }

        // Without a heading there is no way to tell this pass from one in the other direction.
        guard let headingDegrees else { return }

        // One sample every few metres is enough; points merge within 12 m anyway.
        if let previous = lastSampleLocation,
           location.distance(from: previous) < Double(RaceStore.mergeRadius) / 2,
           passStartedAt != nil {
            return
        }
        if let previous = lastSampleLocation, passStartedAt != nil {
            passDistance += location.distance(from: previous)
        }
        lastSampleLocation = location

        readout = RaceStore.shared.visit(coordinate: location.coordinate,
                                         headingDegrees: headingDegrees,
                                         speed: speed,
                                         recording: passStartedAt != nil)
        knownPoints = RaceStore.shared.pointCount
        if passStartedAt != nil { passMaxSpeed = max(passMaxSpeed, speed) }
    }

    // MARK: - Pass lifecycle

    private func beginPass(at location: CLLocation) {
        passStartedAt = location.timestamp
        lastMovingAt = Date()
        passMaxSpeed = 0
        passDistance = 0
        lastSampleLocation = nil
        isRecording = true

        watchdog?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkForStop() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    /// Ends the pass once nothing has moved for `stopGrace`, however the fixes behave.
    private func checkForStop() {
        guard passStartedAt != nil else { return }
        let since = lastMovingAt ?? Date.distantPast
        if Date().timeIntervalSince(since) >= stopGrace { endPass() }
    }

    private func endPass() {
        guard passStartedAt != nil else { return }
        watchdog?.invalidate()
        watchdog = nil
        passStartedAt = nil
        lastMovingAt = nil
        lastSampleLocation = nil
        isRecording = false
        RaceStore.shared.commitPass()
    }

    /// Called when the app goes to the background or shuts down.
    func suspend() {
        endPass()
        RaceStore.shared.flush()
    }

    func reset() {
        endPass()
        RaceStore.shared.reset()
        readout = .empty
        knownPoints = 0
        passMaxSpeed = 0
        passDistance = 0
    }
}
