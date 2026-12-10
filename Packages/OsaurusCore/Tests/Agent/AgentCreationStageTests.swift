//
//  AgentCreationStageTests.swift
//  OsaurusCoreTests
//
//  The New Agent header's Describe → Shape → Create stepper: it stays on
//  Shape while Osaurus is working or Create Agent is blocked.
//

import Testing

@testable import OsaurusCore

struct AgentCreationStageTests {
    @Test func startsOnDescribe() {
        #expect(AgentCreationStage.current(isDrafted: false, hasStarted: false, isBusy: false, canCreate: false) == .describe)
    }

    @Test func shapesOnceThePersonHasSaidSomething() {
        #expect(AgentCreationStage.current(isDrafted: false, hasStarted: true, isBusy: true, canCreate: false) == .shape)
        #expect(AgentCreationStage.current(isDrafted: true, hasStarted: false, isBusy: false, canCreate: false) == .shape)
    }

    @Test func staysOnShapeWhileOsaurusIsWorking() {
        #expect(AgentCreationStage.current(isDrafted: true, hasStarted: true, isBusy: true, canCreate: true) == .shape)
    }

    @Test func createsOnceIdleAndReady() {
        #expect(AgentCreationStage.current(isDrafted: true, hasStarted: true, isBusy: false, canCreate: true) == .create)
        #expect(AgentCreationStage.current(isDrafted: true, hasStarted: false, isBusy: false, canCreate: true) == .create)
    }
}
