//
//  SettleTests.swift
//  ScoreboardTests
//
//  Created by Cam Graham on 15/11/2026.
//

import Testing
import Foundation
@testable import Scoreboard

/// A flag another task flips, like the frame loop letting go of its frame.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@Test("Settling with no limit waits for a condition that comes true later")
func settleWaitsForLaterCondition() async {
    let flag = Flag()
    Task.detached {
        try? await Task.sleep(for: .milliseconds(50))
        flag.set()
    }

    let held = await settle(until: { flag.isSet })

    #expect(held)
    #expect(flag.isSet)
}

@Test("Settling gives up once its limit runs out")
func settleGivesUpAtLimit() async {
    let start = ContinuousClock.now
    let held = await settle(within: .milliseconds(30), until: { false })

    #expect(!held)
    #expect(ContinuousClock.now - start >= .milliseconds(30))
}

@Test("Settling returns at once when the condition already holds")
func settleReturnsAtOnce() async {
    let held = await settle(within: .zero, until: { true })
    #expect(held)
}
