//
//  Settle.swift
//  Scoreboard
//
//  Created by Cam Graham on 15/11/2026.
//

import Foundation

/// Wait until `condition` holds, checking every 10 ms.
///
/// For state another thread is about to finish changing — the frame loop letting go of
/// the frame in hand, shot events reaching the game state — where there is nothing to
/// await, only a flag to watch.
///
/// - Parameter limit: How long to wait before giving up. Nil waits for as long as it
///   takes: for when reading half-changed state would be worse than waiting.
/// - Returns: Whether the condition held; false only when `limit` ran out first.
@MainActor
func settle(within limit: Duration? = nil, until condition: () -> Bool) async -> Bool {
    let deadline = limit.map { ContinuousClock.now + $0 }
    while !condition() {
        if let deadline, ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}
