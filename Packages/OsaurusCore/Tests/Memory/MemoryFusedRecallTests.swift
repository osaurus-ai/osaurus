//
//  MemoryFusedRecallTests.swift
//  OsaurusCoreTests
//
//  Fused recall over pinned facts, episodes and transcript: relevance
//  floors, lane boosts from the gate's heuristics, one budget, dated facts.
//  The vector index is not opened here, so these pin the text path — the
//  one chat uses while a local model is loaded.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Memory lexical relevance")
struct MemoryLexicalRelevanceTests {
    @Test func queryTermsDropFunctionAndConversationalWords() {
        #expect(
            MemoryLexicalRelevance.queryTerms("What's my car's license plate? If you don't know, say you don't know.")
                == ["car", "license", "plate"]
        )
        #expect(
            MemoryLexicalRelevance.queryTerms("¿En qué ciudad vive Margarethe?") == [
                "que", "ciudad", "vive", "margarethe",
            ]
        )
    }

    @Test func scoreSaturatesForLongQueries() {
        let terms = MemoryLexicalRelevance.weightedQueryTerms(
            "Draft an invitation to dinner at my favorite restaurant on the day my book club meets"
        )
        let fact = "The user's favorite restaurant is Saffron Lantern on 5th Street."
        #expect(MemoryLexicalRelevance.score(queryTerms: terms, text: fact) == 0.5)
    }

    @Test func prefixMatchesInflectionsButNotFragments() {
        #expect(MemoryLexicalRelevance.matches("name", "named"))
        #expect(MemoryLexicalRelevance.matches("meetings", "meeting"))
        #expect(!MemoryLexicalRelevance.matches("boat", "sailboat"))
        #expect(!MemoryLexicalRelevance.matches("car", "cardigan"))
    }
}

@Suite("Memory lane policy")
struct MemoryLanePolicyTests {
    @Test func boostLowersTheLexicalFloorButNotTheVectorFloor() {
        var signals = MemoryRelevanceGate.Signals()
        signals.possessive = true
        let plain = MemoryPlanner.policy(for: .pinned, signals: .init(), mode: .heuristic)
        let boosted = MemoryPlanner.policy(for: .pinned, signals: signals, mode: .heuristic)
        #expect(boosted.weight == plain.weight * 2)
        #expect(boosted.lexicalFloor < plain.lexicalFloor)
        #expect(boosted.vectorFloor == plain.vectorFloor)
    }

    @Test func transcriptIsStricterThanDistilledLanes() {
        let pinned = MemoryPlanner.policy(for: .pinned, signals: .init(), mode: .heuristic)
        let transcript = MemoryPlanner.policy(for: .transcript, signals: .init(), mode: .heuristic)
        #expect(transcript.weight < pinned.weight)
        #expect(transcript.lexicalFloor > pinned.lexicalFloor)
        #expect(transcript.vectorFloor > pinned.vectorFloor)
    }

    @Test func gateOffHasNoFloors() {
        let policy = MemoryPlanner.policy(for: .episode, signals: .init(), mode: .off)
        #expect(policy.lexicalFloor == 0 && policy.vectorFloor == 0)
    }
}

@Suite(.serialized)
struct MemoryFusedRecallTests {
    private static func withIsolatedMemory(
        configure: @escaping @Sendable (inout MemoryConfiguration) -> Void = { _ in },
        _ body: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-memory-fused-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            MemoryConfigurationStore.invalidateCache()
            MemoryDatabase.shared.close()
            try MemoryDatabase.shared.openInMemory()
            await MemoryContextAssembler.shared.invalidateCache()
            defer {
                MemoryDatabase.shared.close()
                MemoryConfigurationStore.invalidateCache()
                OsaurusPaths.overrideRoot = previousRoot
                try? FileManager.default.removeItem(at: root)
            }
            var config = MemoryConfiguration.default
            configure(&config)
            MemoryConfigurationStore.save(config)
            try await body()
        }
    }

    private static func fact(_ agentId: String, _ content: String, createdAt: String = "2026-03-04T10:00:00Z")
        throws
    {
        try MemoryDatabase.shared.insertPinnedFact(
            PinnedFact(agentId: agentId, content: content, salience: 0.9, lastUsed: createdAt, createdAt: createdAt)
        )
    }

    private static func recall(_ agentId: String, _ query: String) async -> (String, [MemoryRecallCandidate]) {
        await MemoryContextAssembler.shared.invalidateCache()
        let text = await MemoryContextAssembler.assembleContext(
            agentId: agentId,
            config: MemoryConfigurationStore.load(),
            query: query
        )
        return (text, await MemoryContextAssembler.shared.lastRecallCandidates(agentId: agentId))
    }

    @Test func relevantFactIsInjectedAndDistractorIsNot() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            try Self.fact(agent, "The user's sailboat is named Peregrine Dusk.")
            try Self.fact(agent, "The user has a dermatology appointment on the 14th with Dr. Quillfeather.")
            let (text, _) = await Self.recall(agent, "What is the name of my boat?")
            #expect(text.contains("Peregrine Dusk"))
            #expect(!text.contains("Quillfeather"))
        }
    }

    @Test func factAndEpisodeAreRecalledTogetherWithoutARecallPhrase() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            try Self.fact(agent, "The user's home lab runs on a ZimaBoard named Tidewater.")
            _ = try MemoryDatabase.shared.insertEpisode(
                Episode(
                    agentId: agent,
                    conversationId: UUID().uuidString,
                    summary: "Planned moving the home lab to a three-node Proxmox cluster.",
                    topicsCSV: "home lab,proxmox",
                    entitiesCSV: "Proxmox",
                    salience: 0.9,
                    conversationAt: "2026-04-01T09:00:00Z"
                )
            )
            let query = "Suggest the next upgrade for the home lab"
            // No possessive, recall verb, pronoun or temporal marker.
            #expect(
                MemoryRelevanceGate.decide(query: query, identity: nil, knownEntities: ["proxmox"], mode: .heuristic)
                    == .none
            )
            let (text, _) = await Self.recall(agent, query)
            #expect(text.contains("## Things I remember"))
            #expect(text.contains("Tidewater"))
            #expect(text.contains("## What we discussed before"))
            #expect(text.contains("Proxmox cluster"))
        }
    }

    @Test func namesInTheQueryCarryExtraWeight() {
        let terms = MemoryLexicalRelevance.weightedQueryTerms("¿En qué ciudad vive mi hermana Margarethe?")
        let fact = "The user's sister Margarethe lives in Tromsø and works as a marine biologist."
        #expect(terms.first { $0.text == "margarethe" }?.weight == 2)
        #expect(MemoryLexicalRelevance.score(queryTerms: terms, text: fact) == 0.5)
    }

    @Test func singleIncidentalWordInALongQueryStaysOut() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            try Self.fact(agent, "The user prefers meetings later in the afternoon, never before lunch time.")
            let (text, candidates) = await Self.recall(
                agent,
                "Write a Swift function that parses ISO time strings into dates"
            )
            #expect(!text.contains("meetings"))
            #expect(candidates.allSatisfy { $0.outcome != .injected })
        }
    }

    @Test func pinnedFactsRenderWithTheirDate() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            _ = await MemoryService.shared.storePinnedFact(
                content: "The user's gym is Basalt Athletic Club.",
                agentId: agent,
                salience: 0.9,
                statedAt: "2026-06-02",
                key: "user.gym"
            )
            try Self.fact(agent, "The user's sailboat is named Peregrine Dusk.", createdAt: "2025-11-20T08:00:00Z")
            let (gym, _) = await Self.recall(agent, "Which gym do I go to?")
            #expect(gym.contains("- [2026-06-02] The user's gym is Basalt Athletic Club."))
            let (boat, _) = await Self.recall(agent, "What is my sailboat called?")
            #expect(boat.contains("- [2025-11-20] The user's sailboat is named Peregrine Dusk."))
        }
    }

    @Test func transcriptJoinsOnlyWhenTheQueryPointsBack() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            try MemoryDatabase.shared.insertTranscriptTurn(
                agentId: agent,
                conversationId: "c1",
                chunkIndex: 0,
                role: "user",
                content: "Let's call the greenhouse controller Marigold and run it on an ESP32.",
                tokenCount: 16
            )
            let (plain, plainCandidates) = await Self.recall(agent, "Greenhouse controller Marigold ESP32 wiring")
            #expect(!plain.contains("Earlier in our chats"))
            #expect(!plainCandidates.contains { $0.lane == .transcript })
            let (literal, _) = await Self.recall(agent, "What exactly did I say about the greenhouse controller?")
            #expect(literal.contains("## Earlier in our chats"))
            #expect(literal.contains("Marigold"))
        }
    }

    @Test func gateOffInjectsEveryRetrievedHit() async throws {
        try await Self.withIsolatedMemory(configure: { $0.relevanceGateMode = .off }) {
            let agent = UUID().uuidString
            try Self.fact(agent, "The user prefers meetings later in the afternoon, never before lunch time.")
            let (text, _) = await Self.recall(
                agent,
                "Write a Swift function that parses ISO time strings into dates"
            )
            #expect(text.contains("meetings"))
        }
    }

    @Test func lanesShareOneBudget() async throws {
        try await Self.withIsolatedMemory(configure: { $0.memoryBudgetTokens = 100 }) {
            let agent = UUID().uuidString
            for i in 0 ..< 12 {
                try Self.fact(
                    agent,
                    "The user's sailboat crew member number \(i) is called Deckhand-\(i); they handle the jib sheets, "
                        + "the night watch rotation and the galley inventory whenever the boat leaves Greywater Marina."
                )
            }
            let (text, candidates) = await Self.recall(agent, "Who is on my sailboat crew?")
            let dynamic = MemoryContextAssembler.removingCurrentDateLine(text)
            #expect(dynamic.count <= 100 * MemoryConfiguration.charsPerToken)
            #expect(candidates.contains { $0.outcome == .overBudget })
        }
    }
}
