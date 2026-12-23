//
//  PlayerDetection.swift
//  Scoreboard
//
//  Created by Cam Graham on 02/10/2026.
//

import Foundation
import Vision

/// One player box the model returned, in full-frame Vision normalized space.
struct PlayerDetection: Equatable {
    let boundingBox: CGRect
    let confidence: Float

    /// The players in a set of model results, down to `minimumConfidence` — the lowest
    /// the tracker will use, since what is dropped here never reaches it.
    static func players(
        in results: [VNRecognizedObjectObservation],
        minimumConfidence: Float
    ) -> [PlayerDetection] {
        results
            .filter { $0.labels.first?.identifier == ObjectType.player.rawValue }
            .filter { $0.confidence >= minimumConfidence }
            .map { PlayerDetection(boundingBox: $0.boundingBox, confidence: $0.confidence) }
    }
}

/// The accepted player boxes from one sampled frame, kept so the next sample can be
/// checked against it.
struct PlayerSample: Codable, Equatable {
    let frameID: Int
    let boxes: [CGRect]
}

/// How well detection finds players, and how well the tracker holds on to them.
///
/// First recorded to decide whether detection should replace `VNTrackObjectRequest` for
/// players; kept since as a health check on `PlayerTracker`. None of it needs ground
/// truth:
///
/// - **Count** — how many players a frame yields, and how often it yields none.
/// - **Persistence** — the share of players that were also there in the previous
///   sample. Low persistence means boxes flicker, which the tracker has to coast through.
/// - **Confidence** — how many boxes fall below `acceptedConfidence`, which a track
///   needs to start.
/// - **Tracker comparison** — how many players the tracker showed on the same frames.
/// - **Track lifetimes** (`tracking`) — whether identities hold or keep restarting.
///
/// Runs saved before the switch have no `tracking`; their tracked numbers are Apple's
/// tracker's.
struct PlayerDetectionStats: Codable, Equatable {

    /// The floor the tracker seeds new tracks from. Count and persistence are judged at
    /// this level so they compare like with like.
    ///
    /// The run's own `PlayerTracker.Config.highConfidence`, saved because the counts mean
    /// nothing without it.
    let acceptedConfidence: Float

    /// Below this a box isn't counted at all; between this and `acceptedConfidence` it
    /// only feeds the confidence buckets. The run's own `lowConfidence`.
    let floorConfidence: Float

    /// Upper edges of the confidence buckets below `acceptedConfidence`. The lower one
    /// never passes it, so an accepted box can't land in a bucket below.
    private var bucketEdges: [Float] { [min(0.4, acceptedConfidence), acceptedConfidence] }

    /// Overlap with a box in the previous sample needed to count a player as persisting.
    /// Generous on purpose — a player moves a little between samples, and a strict
    /// threshold would read ordinary motion as flicker.
    static let persistenceOverlap: CGFloat = 0.3

    /// Samples further apart than this aren't compared. Over a longer gap players really
    /// do move, and a missing match would be motion, not a missed detection.
    static let maxPairGap = 3

    /// Frames counted per number of players found, with the last bin holding that many
    /// or more.
    static let countBins = 11

    enum Source {
        /// Came free with the ball detector's full-frame sweep.
        case sweep
        /// A scheduled player detection pass.
        case pass
    }

    /// Every how many frames a scheduled pass ran. Recorded because it changes how
    /// representative the sample is: sweeps only happen while the ball is lost.
    var passInterval: Int?

    var sampledFrames = 0
    var sweepSamples = 0
    var passSamples = 0

    /// Accepted players summed over every sampled frame.
    var acceptedDetections = 0

    /// Frames by how many accepted players they produced.
    var countHistogram = [Int](repeating: 0, count: PlayerDetectionStats.countBins)

    /// Every counted box by confidence: [floor, 0.4), [0.4, accepted), [accepted, 1].
    var confidenceBuckets = [0, 0, 0]

    /// Sampled frames with a previous sample close enough to compare against.
    var pairedFrames = 0
    /// Accepted players on those frames.
    var pairedDetections = 0
    /// Of those, the ones that overlapped a player in the previous sample.
    var persistedDetections = 0
    /// Change in player count between paired samples, summed.
    var countChangeSum = 0

    /// Players the tracker showed on the sampled frames, summed.
    var trackedPlayerSum = 0

    /// How long the tracker's identities lasted. Nil for runs from before `PlayerTracker`.
    var tracking: TrackingSummary?

    struct TrackingSummary: Codable, Equatable {
        var config: PlayerTracker.Config

        /// Tracks that became confirmed. Ideally the number of people who were in shot;
        /// more means identities broke and restarted.
        var tracksConfirmed = 0

        /// Frames spanned by those tracks between them, from first sighting to last —
        /// those still running counted up to the moment the stats were taken.
        var confirmedTrackFrames = 0

        /// How well tracks were put onto the people on court. Nil when no format was
        /// picked, and for runs from before identities.
        var identity: IdentityTracker.Summary?

        /// How well each appearance cue told the players apart. Measured alongside
        /// identities, so nil when no format was picked.
        var appearance: AppearanceSeparation.Summary?

        var meanTrackLifetimeFrames: Double {
            tracksConfirmed > 0 ? Double(confirmedTrackFrames) / Double(tracksConfirmed) : 0
        }
    }

    // The first runs called scheduled passes "probe" passes. Keep reading them.
    private enum CodingKeys: String, CodingKey {
        case passInterval = "probeInterval"
        case passSamples = "probeSamples"
        case sampledFrames, sweepSamples, acceptedDetections, countHistogram
        case confidenceBuckets, pairedFrames, pairedDetections, persistedDetections
        case countChangeSum, trackedPlayerSum, tracking
        case acceptedConfidence, floorConfidence
    }

    /// - Parameter config: the settings of the tracker these stats are about.
    init(passInterval: Int? = nil, config: PlayerTracker.Config = PlayerTracker.Config()) {
        self.passInterval = passInterval
        self.acceptedConfidence = config.highConfidence
        self.floorConfidence = config.lowConfidence
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Runs from before these were saved all used these values. Written out, not read
        // from the config's defaults, which are free to change.
        acceptedConfidence = try container.decode(.acceptedConfidence, or: 0.6)
        floorConfidence = try container.decode(.floorConfidence, or: 0.25)

        passInterval = try container.decodeIfPresent(Int.self, forKey: .passInterval)
        sampledFrames = try container.decode(Int.self, forKey: .sampledFrames)
        sweepSamples = try container.decode(Int.self, forKey: .sweepSamples)
        passSamples = try container.decode(Int.self, forKey: .passSamples)
        acceptedDetections = try container.decode(Int.self, forKey: .acceptedDetections)
        countHistogram = try container.decode([Int].self, forKey: .countHistogram)
        confidenceBuckets = try container.decode([Int].self, forKey: .confidenceBuckets)
        pairedFrames = try container.decode(Int.self, forKey: .pairedFrames)
        pairedDetections = try container.decode(Int.self, forKey: .pairedDetections)
        persistedDetections = try container.decode(Int.self, forKey: .persistedDetections)
        countChangeSum = try container.decode(Int.self, forKey: .countChangeSum)
        trackedPlayerSum = try container.decode(Int.self, forKey: .trackedPlayerSum)
        tracking = try container.decodeIfPresent(TrackingSummary.self, forKey: .tracking)
    }

    // MARK: Derived

    var meanPlayersDetected: Double {
        sampledFrames > 0 ? Double(acceptedDetections) / Double(sampledFrames) : 0
    }

    var meanPlayersTracked: Double {
        sampledFrames > 0 ? Double(trackedPlayerSum) / Double(sampledFrames) : 0
    }

    var emptyFrameRate: Double {
        sampledFrames > 0 ? Double(countHistogram[0]) / Double(sampledFrames) : 0
    }

    var persistenceRate: Double {
        pairedDetections > 0 ? Double(persistedDetections) / Double(pairedDetections) : 0
    }

    var meanCountChange: Double {
        pairedFrames > 0 ? Double(countChangeSum) / Double(pairedFrames) : 0
    }

    /// Share of counted boxes that a lower floor would add.
    var belowAcceptedShare: Double {
        let total = confidenceBuckets.reduce(0, +)
        guard total > 0 else { return 0 }
        return Double(confidenceBuckets[0] + confidenceBuckets[1]) / Double(total)
    }

    // MARK: Recording

    /// Record one sampled frame.
    ///
    /// - Returns: this frame's accepted players, to pass back in as `previous` with the
    ///   next sample.
    @discardableResult
    mutating func record(
        frameID: Int,
        detections: [PlayerDetection],
        previous: PlayerSample?,
        trackedPlayers: Int,
        source: Source
    ) -> PlayerSample {

        sampledFrames += 1
        switch source {
        case .sweep: sweepSamples += 1
        case .pass: passSamples += 1
        }

        for detection in detections where detection.confidence >= floorConfidence {
            let bucket = bucketEdges.firstIndex { detection.confidence < $0 }
                ?? bucketEdges.count
            confidenceBuckets[bucket] += 1
        }

        let accepted = detections
            .filter { $0.confidence >= acceptedConfidence }
            .map(\.boundingBox)

        acceptedDetections += accepted.count
        countHistogram[min(accepted.count, Self.countBins - 1)] += 1
        trackedPlayerSum += trackedPlayers

        if let previous, frameID > previous.frameID, frameID - previous.frameID <= Self.maxPairGap {
            pairedFrames += 1
            pairedDetections += accepted.count
            countChangeSum += abs(accepted.count - previous.boxes.count)

            persistedDetections += accepted.filter { box in
                previous.boxes.contains {
                    $0.intersectionOverUnion(with: box) >= Self.persistenceOverlap
                }
            }.count
        }

        return PlayerSample(frameID: frameID, boxes: accepted)
    }
}
