//
//  ShotTracker.swift
//  Scoreboard
//
//  Created by Cam Graham on 19/09/2026.
//

import Foundation

/// Everything the UI needs to draw a frame, captured as a value.
///
/// The detector runs on whichever thread is pulling frames; SwiftUI reads on the main
/// actor. Handing across an immutable snapshot rather than sharing the live detector
/// keeps the two apart — the previous design mutated `@Observable` state directly from
/// the Vision completion handler while the view read it.
struct GameSnapshot {
    var sequence: Int = 0
    var frameID: Int = 0

    var ballHistory: [BallObservation] = []
    var rim: HoopGeometry?
    var ballState: BallState = .idle

    /// Fitted arc in normalized image space, for the overlay.
    var arcPoints: [CGPoint] = []

    var predictedCrossingFrame: Double?
    var currentAttempt: ShotAttempt?
}

/// Owns shot detection for one video or camera session.
///
/// Call `ingest*` from the frame-processing thread. Results are handed back through
/// `onSnapshot` / `onEvent`, which the caller is responsible for routing to the UI.
final class ShotTracker {

    private var detector: ShotDetector
    private var rimTracker = RimTracker()

    private var sequence = 0

    /// The frame currently being assembled, and the best ball candidate seen for it.
    ///
    /// A frame can produce a ball sighting from the detector *and* from the object
    /// tracker. Buffering until the frame closes lets the better of the two win, and
    /// guarantees the detector sees exactly one sample per frame — feeding it twice
    /// double-weights that frame in the trajectory fit.
    private var currentFrameID: Int = 0
    private var currentFrameTime: Double?
    private var pendingBall: BallObservation?

    var onSnapshot: ((GameSnapshot) -> Void)?
    var onEvent: ((ShotEvent) -> Void)?

    init(config: ShotDetectorConfig = ShotDetectorConfig()) {
        self.detector = ShotDetector(config: config)
    }

    /// Recent ball sightings, for the crop predictor.
    var ballHistory: [BallObservation] { detector.history }

    /// Live arc fit, for the crop predictor.
    var currentFit: MotionFit? { detector.currentFit }

    var rim: HoopGeometry? { rimTracker.geometry }
    var isRimLocked: Bool { rimTracker.isLocked }
    var isRimUserPlaced: Bool { rimTracker.isUserPlaced }

    /// Pin the rim to a hand-placed geometry. Detections stop overriding it.
    func setUserRim(_ geometry: HoopGeometry) {
        rimTracker.setUserPlaced(geometry)
    }

    /// Seed the rim from a pre-flight scan, without locking out further detections.
    func seedRim(_ geometry: HoopGeometry) {
        guard !rimTracker.isUserPlaced else { return }
        rimTracker.observe(boundingBox: geometry.boundingBox, frameID: currentFrameID)
    }

    func reset() {
        detector.reset()
        rimTracker.reset()
        pendingBall = nil
        currentFrameID = 0
        currentFrameTime = nil
    }

    /// Open a new frame. Commits whatever the previous frame gathered.
    ///
    /// The driver must call this exactly once per video frame, before running any
    /// detection or tracking for it.
    /// - Parameter timeSeconds: the frame's presentation time. Carried alongside the
    ///   frame index so shots can be seeked to later; see `BallObservation.timeSeconds`.
    func beginFrame(_ frameID: Int, timeSeconds: Double? = nil) {
        commitPendingBall()
        currentFrameID = frameID
        currentFrameTime = timeSeconds
        pendingBall = nil
    }

    /// Feed a rim detection. Cheap to call on every detection — the tracker smooths.
    func ingestRim(boundingBox: CGRect, frameID: Int) {
        rimTracker.observe(boundingBox: boundingBox, frameID: frameID)
    }

    /// Parts of the frame whose sightings are thrown away. See `ExclusionZone`.
    var exclusionZones: [ExclusionZone] = []

    /// Offer a ball sighting for the frame currently open. The highest-confidence
    /// candidate for a frame is the one the detector sees.
    func ingestBall(boundingBox: CGRect, confidence: CGFloat, frameID: Int) {
        // Every path into the detector passes through here, so this is where a blocked
        // area is enforced rather than merely preferred.
        guard !exclusionZones.exclude(boundingBox: boundingBox) else { return }

        let observation = BallObservation(
            frameID: frameID,
            boundingBox: boundingBox,
            confidence: confidence,
            timeSeconds: currentFrameTime
        )

        if let existing = pendingBall, existing.confidence >= observation.confidence {
            return
        }

        pendingBall = observation
    }

    /// Call when the stream ends, so the last frame is committed and an open attempt is
    /// closed out rather than left hanging.
    func endOfStream(atFrame frame: Int) {
        commitPendingBall()

        for event in detector.flush(atFrame: frame) {
            onEvent?(event)
        }
        publishSnapshot(frameID: frame)
    }

    /// Push a snapshot without a new ball sighting — used when only the rim changed.
    func refreshSnapshot(frameID: Int) {
        publishSnapshot(frameID: frameID)
    }

    private func commitPendingBall() {
        guard let observation = pendingBall else { return }
        pendingBall = nil

        let events = detector.process(observation: observation, rim: rimTracker.geometry)

        // An attempt opened late, over the rim, can be resolved on the frame it opened,
        // so both events arrive here together. By then the detector has no attempt in
        // flight to keep the shooter on, so the resolved copy gets it from here.
        var shooters: [UUID: ShooterSighting] = [:]
        for event in events {
            let event = attachingShooter(to: event)

            switch event {
            case .attemptStarted(let attempt):
                shooters[attempt.id] = attempt.shooter
                onEvent?(event)
            case .attemptResolved(var attempt) where attempt.shooter == nil:
                attempt.shooter = shooters[attempt.id]
                onEvent?(.attemptResolved(attempt))
            default:
                onEvent?(event)
            }
        }

        publishSnapshot(frameID: observation.frameID)
    }

    /// Asked who took an attempt as it opens. Set by the owner of the possession record;
    /// nil leaves attempts without a shooter.
    var locateShooter: ((ShotAttempt) -> ShooterSighting?)?

    /// Look up the shooter of an attempt that has just opened, and keep it on the
    /// detector's in-flight copy so it is still there when the attempt resolves.
    private func attachingShooter(to event: ShotEvent) -> ShotEvent {
        guard case .attemptStarted(var attempt) = event,
              let shooter = locateShooter?(attempt) else { return event }

        detector.attachShooter(shooter)
        attempt.shooter = shooter
        return .attemptStarted(attempt)
    }

    private func publishSnapshot(frameID: Int) {
        sequence += 1

        let snapshot = GameSnapshot(
            sequence: sequence,
            frameID: frameID,
            ballHistory: detector.history,
            rim: rimTracker.geometry,
            ballState: detector.state,
            arcPoints: detector.currentAttempt != nil
                ? detector.projectedArc(fromFrame: frameID)
                : [],
            predictedCrossingFrame: detector.predictedCrossingFrame,
            currentAttempt: detector.currentAttempt
        )

        onSnapshot?(snapshot)
    }
}

// MARK: - Snapshot

extension ShotTracker {
    /// Everything that changes while a pass runs. Blocked areas and the callbacks aren't
    /// here: they are set on the tracker it is restored into, as on any pass.
    struct State: Codable, Equatable {
        var detector: ShotDetector.State
        var rim: RimTracker.State

        /// Overlay pictures published so far. Carried on so the next one isn't numbered
        /// as if it came first.
        var sequence: Int

        var currentFrameID: Int
        var currentFrameTime: Double?

        /// The last frame's ball, not yet handed to the detector — that only happens when
        /// the next frame opens. Leaving it out would lose one sighting.
        var pendingBall: BallObservation?
    }

    /// Read only between frames, while nothing is processing one.
    var snapshotState: State {
        State(
            detector: detector.snapshotState,
            rim: rimTracker.snapshotState,
            sequence: sequence,
            currentFrameID: currentFrameID,
            currentFrameTime: currentFrameTime,
            pendingBall: pendingBall
        )
    }

    /// Pick up exactly where `snapshot` left off. Call before the first frame.
    func restore(from snapshot: State) {
        detector.restore(from: snapshot.detector)
        rimTracker.restore(from: snapshot.rim)
        sequence = snapshot.sequence
        currentFrameID = snapshot.currentFrameID
        currentFrameTime = snapshot.currentFrameTime
        pendingBall = snapshot.pendingBall
    }
}
