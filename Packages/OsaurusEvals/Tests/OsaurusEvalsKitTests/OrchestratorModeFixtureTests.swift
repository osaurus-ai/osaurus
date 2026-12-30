//
//  OrchestratorModeFixtureTests.swift
//  OsaurusEvalsKitTests
//
//  `orchestratorMode` pins the Orchestrator's mode for a case; a case
//  without it leaves the stored mode alone.
//

import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

struct OrchestratorModeFixtureTests {
    private func fixtures(_ json: String) throws -> EvalCase.Fixtures {
        try JSONDecoder().decode(EvalCase.Fixtures.self, from: Data(json.utf8))
    }

    @Test
    func absentKeyPinsNothing() throws {
        #expect(try fixtures("{}").orchestratorMode == nil)
    }

    @Test
    func bothModesDecode() throws {
        #expect(try fixtures(#"{"orchestratorMode":"agent"}"#).orchestratorMode == .agent)
        #expect(try fixtures(#"{"orchestratorMode":"router"}"#).orchestratorMode == .router)
    }

    @Test
    func anUnknownModeIsAnAuthoringError() {
        #expect(throws: DecodingError.self) { try fixtures(#"{"orchestratorMode":"hybrid"}"#) }
    }
}
