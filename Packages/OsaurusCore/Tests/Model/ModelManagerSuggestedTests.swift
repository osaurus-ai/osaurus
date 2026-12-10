//
//  ModelManagerSuggestedTests.swift
//  osaurusTests
//
//  Covers the curated suggested-models catalog and the OsaurusAI HF org
//  auto-discovery merge that powers the Recommended tab.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct ModelManagerSuggestedTests {

    /// Suppress the background OsaurusAI HF org fetch that `ModelManager.init()`
    /// kicks off — without this knob, the async network response can land
    /// between a test's `applyOsaurusOrgFetch(...)` call and its assertion,
    /// replacing the injected entries with whatever HF currently lists and
    /// flaking the suite (CI > local because CI consistently has network).
    init() {
        ModelManager.skipBackgroundOrgFetchForTests = true
    }

    /// `ModelManager.loadAvailableModels()` intentionally overlays cached
    /// download sizes onto curated entries. Keep this suite on a throwaway
    /// root so catalog metadata assertions do not depend on a developer or CI
    /// machine's persisted `ModelSizeCache`.
    @MainActor
    private func withIsolatedModelSizeCache(_ body: @MainActor @Sendable () -> Void) async {
        await StoragePathsTestLock.shared.run {
            await MainActor.run {
                let previous = OsaurusPaths.overrideRoot
                let root = FileManager.default.temporaryDirectory
                    .appendingPathComponent("osaurus-suggested-models-\(UUID().uuidString)", isDirectory: true)
                OsaurusPaths.overrideRoot = root
                ModelSizeCache.invalidateInMemory()
                defer {
                    OsaurusPaths.overrideRoot = previous
                    ModelSizeCache.invalidateInMemory()
                    try? FileManager.default.removeItem(at: root)
                }
                body()
            }
        }
    }

    // MARK: - Curated catalog

    @Test func curatedSuggestedIds_includesNewMiniMaxEntries() {
        let ids = ModelManager.curatedSuggestedIds
        #expect(ids.contains("osaurusai/minimax-m2.7-jangtq4"))
        #expect(ids.contains("osaurusai/minimax-m2.7-jangtq"))
    }

    @Test func curatedSuggestedIds_includesLingEntries() {
        let ids = ModelManager.curatedSuggestedIds
        #expect(!ids.contains("osaurusai/ling-2.6-flash-mxfp4"))  // Ling 2.6 runtime no longer shipped
        #expect(!ids.contains("osaurusai/ling-2.6-flash-jangtq"))
    }

    @Test @MainActor func curatedSuggestedIds_matchInitialSuggestedModels() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let curatedIds = ModelManager.curatedSuggestedIds
            let suggestedIds = Set(suggested.map { $0.id.lowercased() })
            // On a fresh manager (before any HF fetch resolves), `suggestedModels`
            // is exactly the curated catalog.
            #expect(suggestedIds == curatedIds)
        }
    }

    @Test @MainActor func curatedOsaurusEntries_haveValidReleaseDates() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let osaurusEntries = suggested.filter { $0.id.hasPrefix("OsaurusAI/") }

            // All curated OsaurusAI entries should carry a release date and it
            // should be after the project's epoch (2025-01-01) — guards against
            // the date helper silently falling back to `Date(timeIntervalSince1970: 0)`.
            let projectEpoch = Date(timeIntervalSince1970: 1_735_689_600)  // 2025-01-01
            for model in osaurusEntries {
                #expect(model.releasedAt != nil, "Missing releasedAt for \(model.id)")
                if let d = model.releasedAt {
                    #expect(d > projectEpoch, "Suspicious releasedAt for \(model.id): \(d)")
                }
            }
        }
    }

    @Test @MainActor func miniMaxEntries_haveExpectedMetadata() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let jangtq4 = suggested.first { $0.id == "OsaurusAI/MiniMax-M2.7-JANGTQ4" }
            let jangtq = suggested.first { $0.id == "OsaurusAI/MiniMax-M2.7-JANGTQ" }

            #expect(jangtq4 != nil)
            #expect(jangtq != nil)

            // Download sizes are no longer hand-coded; they're sourced from the
            // revision-gated `ModelSizeCache` (empty in a fresh test run), so the
            // curated entry carries no size until the org refresh fills it in.
            #expect(jangtq4?.downloadSizeBytes == nil)
            #expect(jangtq?.downloadSizeBytes == nil)

            // model_type drives pre-download routing through the JANGTQ loader.
            #expect(jangtq4?.modelType == "minimax_m2")
            #expect(jangtq?.modelType == "minimax_m2")

            #expect(jangtq4?.releasedAt != nil)
            #expect(jangtq?.releasedAt != nil)
        }
    }

    @Test @MainActor func ling26Entries_areNotCurated() async {
        // The Ling 2.6 (BailingHybrid / GLA) runtime is no longer shipped by
        // the vmlx pin; `bailing_hybrid` is Ling 3.0 only. Raptor is the
        // curated Bailing entry.
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            #expect(!suggested.contains { $0.id.lowercased().contains("ling-2.6") })
            #expect(ModelManager.curatedSuggestedIds.contains("osaurusai/raptor-0.7-4b-jang_6m"))
        }
    }

    @Test @MainActor func raptor07Entry_isOnboardingModelAndTopPick() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let raptor = suggested.first {
                $0.id == "OsaurusAI/Raptor-0.7-4B-JANG_6M"
            }

            #expect(raptor != nil)
            #expect(raptor?.id == ConfigureAIState.preferredOnboardingModelId)
            #expect(raptor?.modelType == "spark2_5")
            #expect(raptor?.isTopSuggestion == true)
            #expect(raptor?.useCase == .general)
            #expect(raptor?.downloadSizeBytes == 3_677_782_859)
            #expect(raptor?.releasedAt != nil)
        }
    }

    /// Onboarding offers exactly one local model on every Mac. Its measured
    /// size must keep it comfortable on the smallest supported Mac (8 GB).
    @Test @MainActor func onboardingModel_isRaptor07AndFitsComfortablyAt8GB() async {
        await withIsolatedModelSizeCache {
            let pick = ConfigureAIState.onboardingLocalModel(from: ModelManager().suggestedModels)
            #expect(pick?.id == "OsaurusAI/Raptor-0.7-4B-JANG_6M")
            #expect(pick?.compatibility(totalMemoryGB: 8) == .compatible)
        }
    }

    /// Superseded Raptor builds are retired: neither curated nor allowed back
    /// in through the OsaurusAI org auto-fetch.
    @Test @MainActor func supersededRaptorEntries_areRetired() async {
        let retired = [
            "OsaurusAI/Raptor-v0.5-8B-A1B-JANG_6M",
            "OsaurusAI/Raptor-0.6-4B-JANG_6M",
            "OsaurusAI/Raptor-0.6-4B-JANG_4M",
        ]
        for id in retired {
            #expect(!ModelManager.curatedSuggestedIds.contains(id.lowercased()))
            #expect(ModelManager.retiredOsaurusOrgIds.contains(id.lowercased()))
        }

        await withIsolatedModelSizeCache {
            let manager = ModelManager()
            let resurfaced = retired.map {
                MLXModel(
                    id: $0,
                    name: "Raptor",
                    description: "From OsaurusAI on Hugging Face.",
                    downloadURL: "https://huggingface.co/\($0)"
                )
            }
            manager.applyOsaurusOrgFetch(autoFetched: resurfaced)
            for id in retired {
                #expect(!manager.suggestedModels.contains { $0.id == id })
            }
        }
    }

    @Test @MainActor func raptorEntries_doNotShareFamilyKey() async {
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Raptor-0.7-4B-JANG_6M")
                == "osaurusai/raptor-0.7-4b"
        )
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Raptor-0.6-4B-JANG_6M")
                == "osaurusai/raptor-0.6-4b"
        )
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Raptor-0.7-4B-JANG_6M")
                != ModelMetadataParser.familyKey(from: "OsaurusAI/Raptor-0.6-4B-JANG_6M")
        )
    }

    @Test @MainActor func nanbeige43Entries_carryBootstrapSizesAndNanbeigeType() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let jang6 = suggested.first { $0.id == "OsaurusAI/Nanbeige4.3-3B-JANG_6M" }
            let jang8 = suggested.first { $0.id == "OsaurusAI/Nanbeige4.3-3B-JANG_8M" }

            #expect(jang6 != nil)
            #expect(jang6?.modelType == "nanbeige")
            #expect(jang6?.downloadSizeBytes == 4_118_000_000)
            #expect(jang6?.useCase == .coding)

            #expect(jang8 != nil)
            #expect(jang8?.modelType == "nanbeige")
            #expect(jang8?.downloadSizeBytes == 4_692_000_000)
            #expect(jang8?.useCase == .coding)
        }
    }

    @Test @MainActor func nanbeige42Entry_isCatalogOnlyJang6m() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let jang6 = suggested.first { $0.id == "OsaurusAI/Nanbeige4.2-3B-JANG_6M" }
            let mxfp8 = suggested.first { $0.id == "OsaurusAI/Nanbeige4.2-3B-MXFP8" }

            #expect(jang6 != nil)
            #expect(jang6?.modelType == "nanbeige")
            #expect(jang6?.isTopSuggestion == false)
            #expect(jang6?.useCase == .general)
            // Bootstrap Hub size so 8 GB machines don't see a 1.5 GB
            // name-heuristic fit label.
            #expect(jang6?.downloadSizeBytes == 3_921_000_000)
            #expect(jang6?.releasedAt != nil)
            // MXFP8 is format coverage, not the recommendation.
            #expect(mxfp8?.isTopSuggestion != true)
        }
    }

    @Test @MainActor func bonsaiEntries_areCatalogOnlyNormalizedVariants() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let ternary = suggested.first { $0.id == "OsaurusAI/Bonsai-27b-Ternary-JANG" }
            let oneBit = suggested.first { $0.id == "OsaurusAI/Bonsai-27b-1bit-JANG" }

            // Demoted from Top Picks: dense 27B decode is too slow to be a
            // recommended default (user feedback); both stay installable.
            #expect(ternary?.isTopSuggestion == false)
            #expect(oneBit?.isTopSuggestion == false)
            #expect(ternary?.downloadSizeBytes == 8_040_700_199)
            #expect(oneBit?.downloadSizeBytes == 4_679_030_015)
            #expect(
                ModelMetadataParser.familyKey(from: ternary?.id ?? "")
                    == ModelMetadataParser.familyKey(from: oneBit?.id ?? "")
            )
        }
    }

    // MARK: - OsaurusAI org auto-discovery merge

    @Test @MainActor func applyOsaurusOrgFetch_addsNewEntriesAfterCurated() async {
        await withIsolatedModelSizeCache {
            let manager = ModelManager()
            let curatedCount = ModelManager.curatedSuggestedIds.count

            let fresh = MLXModel(
                id: "OsaurusAI/Brand-New-Repo-XYZ",
                name: "Brand New Repo XYZ",
                description: "From OsaurusAI on Hugging Face.",
                downloadURL: "https://huggingface.co/OsaurusAI/Brand-New-Repo-XYZ",
                releasedAt: Date()
            )

            manager.applyOsaurusOrgFetch(autoFetched: [fresh])

            let after = manager.suggestedModels
            #expect(after.count == curatedCount + 1)
            #expect(after.contains { $0.id == fresh.id })
        }
    }

    /// The reported Mac: six installed OsaurusAI bundles, a sidebar count of
    /// 1 and spawn setup checks that "cannot find" the model. The org fetch
    /// landed before the local scan, so the scan's exact-id hit refreshed the
    /// suggestion and skipped the installed inventory.
    @Test @MainActor func installedOrgModelKnownOnlyAsSuggestionJoinsTheInstalledInventory() async {
        await withIsolatedModelSizeCache {
            let manager = ModelManager()
            let id = "OsaurusAI/Inventory-Probe-125B-A6B-JANGH2"
            let fetched = MLXModel(
                id: id,
                name: "Inventory Probe",
                description: "From OsaurusAI on Hugging Face.",
                downloadURL: "https://huggingface.co/\(id)"
            )
            manager.applyOsaurusOrgFetch(autoFetched: [fetched])
            #expect(!manager.availableModels.contains { $0.id == id })

            let local = MLXModel(id: id, name: "Inventory-Probe", description: "", downloadURL: "")
            manager.mergeAvailable(with: [local], refreshLocalInstallationMetadata: true)
            #expect(manager.availableModels.filter { $0.id == id }.count == 1)
            #expect(manager.availableModels.first { $0.id == id }?.description == fetched.description)

            // A rescan neither duplicates it nor changes what the page lists.
            manager.mergeAvailable(with: [local], refreshLocalInstallationMetadata: true)
            #expect(manager.availableModels.filter { $0.id == id }.count == 1)
            #expect(manager.deduplicatedModels().filter { $0.id == id }.count == 1)
        }
    }

    /// Registry and Hub merges carry no installation evidence and must not
    /// move a suggestion into the installed inventory.
    @Test @MainActor func nonLocalMergeLeavesASuggestionOutOfTheInstalledInventory() async {
        await withIsolatedModelSizeCache {
            let manager = ModelManager()
            let id = "OsaurusAI/Inventory-Probe-Remote-Only"
            let fetched = MLXModel(
                id: id,
                name: "Remote Only",
                description: "From OsaurusAI on Hugging Face.",
                downloadURL: "https://huggingface.co/\(id)"
            )
            manager.applyOsaurusOrgFetch(autoFetched: [fetched])
            manager.mergeAvailable(with: [fetched])
            #expect(!manager.availableModels.contains { $0.id == id })
        }
    }

    @Test @MainActor func applyOsaurusOrgFetch_curatedEntryWinsOnDuplicateId() async {
        await withIsolatedModelSizeCache {
            let manager = ModelManager()

            // Try to clobber a curated entry with auto-fetched metadata.
            let imposter = MLXModel(
                id: "OsaurusAI/MiniMax-M2.7-JANGTQ4",
                name: "Should Not Replace",
                description: "from auto-fetch",
                downloadURL: "https://huggingface.co/OsaurusAI/MiniMax-M2.7-JANGTQ4"
            )

            manager.applyOsaurusOrgFetch(autoFetched: [imposter])

            let curated = manager.suggestedModels.first { $0.id == "OsaurusAI/MiniMax-M2.7-JANGTQ4" }
            #expect(curated != nil)
            // Curated metadata should be intact.
            #expect(curated?.modelType == "minimax_m2")
            #expect(curated?.description.contains("MiniMax M2.7") == true)
        }
    }

    @Test @MainActor func applyOsaurusOrgFetch_dropsStaleAutoFetchedOnReapply() async {
        await withIsolatedModelSizeCache {
            let stale = MLXModel(
                id: "OsaurusAI/Stale-Repo",
                name: "Stale Repo",
                description: "From OsaurusAI on Hugging Face.",
                downloadURL: "https://huggingface.co/OsaurusAI/Stale-Repo"
            )
            let kept = MLXModel(
                id: "OsaurusAI/Kept-Repo",
                name: "Kept Repo",
                description: "From OsaurusAI on Hugging Face.",
                downloadURL: "https://huggingface.co/OsaurusAI/Kept-Repo"
            )
            let manager = ModelManager()
            manager.applyOsaurusOrgFetch(autoFetched: [stale])
            manager.applyOsaurusOrgFetch(autoFetched: [kept])
            let after = manager.suggestedModels
            #expect(after.contains { $0.id == kept.id })
            #expect(!after.contains { $0.id == stale.id })
        }
    }

    @Test @MainActor func applyOsaurusOrgFetch_preservesNonOsaurusInjectedEntries() async {
        await withIsolatedModelSizeCache {
            let manager = ModelManager()

            let foreign = MLXModel(
                id: "some-org/unrelated-model",
                name: "Unrelated",
                description: "manual",
                downloadURL: "https://huggingface.co/some-org/unrelated-model"
            )

            manager.suggestedModels.append(foreign)
            manager.applyOsaurusOrgFetch(autoFetched: [])

            let after = manager.suggestedModels
            #expect(after.contains { $0.id == foreign.id })
        }
    }

    // MARK: - Models tab Top Picks

    @Test @MainActor func topPicks_areRaptorAndTheNewestOsaurusFamilies() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let topIds = Set(suggested.filter(\.isTopSuggestion).map { $0.id })
            let expectedTopPicks: Set<String> = [
                "OsaurusAI/Raptor-0.7-4B-JANG_6M",
                "OsaurusAI/LFM3-VL-2B-JANG_6M",
                "OsaurusAI/Diplodocus-preview-JANG_6M",
                "OsaurusAI/Qwen3.8-27B-JANG_4D",
                "OsaurusAI/MiniCPM-V-4.7-35B-A3B-JANG_4M",
                "OsaurusAI/Flint-40B-A2.5B-JANG_4M",
                "OsaurusAI/Flint-40B-A2.5B-JANG_6M",
            ]
            #expect(topIds == expectedTopPicks, "unexpected Top Picks: \(topIds.sorted())")
            for id in [
                "OsaurusAI/gemma-4-12B-it-MXFP8",
                "OsaurusAI/gemma-4-E4B-it-8bit",
                "OsaurusAI/gemma-4-E2B-it-8bit",
                "OsaurusAI/Ornith-1.5-35B-A3B-MXFP8",
                "OsaurusAI/Nanbeige4.2-3B-JANG_6M",
                "OsaurusAI/gemma-4-E2B-it-qat-MXFP4",
                "OsaurusAI/gemma-4-12B-it-qat-MXFP4",
                "OsaurusAI/gemma-4-31B-it-qat-MXFP4",
                "OsaurusAI/gemma-4-26B-A4B-it-qat-MXFP4",
                "OsaurusAI/Qwen3.6-35B-A3B-MXFP8-MTP",
                "OsaurusAI/Nemotron-3-Nano-Omni-30B-A3B-MXFP4",
                "OsaurusAI/Bonsai-27b-Ternary-JANG",
                "OsaurusAI/Bonsai-27b-1bit-JANG",
                "OsaurusAI/LFM2.5-8B-A1B-MXFP8",
                "OsaurusAI/Ornith-1.5-9B-MXFP8",
            ] {
                #expect(!topIds.contains(id), "expected \(id) to NOT be a Top Pick (catalog-only)")
                #expect(
                    suggested.contains { $0.id == id },
                    "expected \(id) to remain in the catalog")
            }
        }
    }

    /// JANG ids have no name-derived size, so a Top Pick without a bootstrap
    /// size shows a blank fit label until the Hub size fetch returns.
    @Test @MainActor func topPicks_carryBootstrapDownloadSizes() async {
        await withIsolatedModelSizeCache {
            let topPicks = ModelManager().suggestedModels.filter(\.isTopSuggestion)
            #expect(!topPicks.isEmpty)
            for model in topPicks {
                #expect((model.downloadSizeBytes ?? 0) > 0, "missing bootstrap size for \(model.id)")
                #expect(model.modelType != nil, "missing modelType hint for \(model.id)")
                #expect(model.useCase != nil, "missing useCase for \(model.id)")
            }
        }
    }

    @Test func flintTopPicks_shareOneFamilyRow() {
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Flint-40B-A2.5B-JANG_4M")
                == ModelMetadataParser.familyKey(from: "OsaurusAI/Flint-40B-A2.5B-JANG_6M")
        )
    }

    @Test @MainActor func lowerPrecisionSiblings_demotedFromTopPicks() async {
        await withIsolatedModelSizeCache {
            let suggested = ModelManager().suggestedModels
            let e4b4 = suggested.first { $0.id == "OsaurusAI/gemma-4-E4B-it-4bit" }
            #expect(e4b4 != nil)
            #expect(e4b4?.isTopSuggestion == false)
            // The MXFP4 35B MoE is kept in the catalog but demoted in favour of
            // its MXFP8-MTP sibling.
            let qwen35mxfp4 = suggested.first { $0.id == "OsaurusAI/Qwen3.6-35B-A3B-mxfp4" }
            #expect(qwen35mxfp4 != nil)
            #expect(qwen35mxfp4?.isTopSuggestion == false)
        }
    }

    @Test func retiredModels_absentFromCuratedCatalog() {
        let ids = ModelManager.curatedSuggestedIds
        for retired in [
            "liquidai/lfm2-24b-a2b-mlx-8bit",
            "lmstudio-community/gpt-oss-20b-mlx-8bit",
            "lmstudio-community/gpt-oss-120b-mlx-8bit",
            "osaurusai/diffusiongemma-26b-a4b-it-mxfp8",
            "osaurusai/gemma-4-26b-a4b-it-mxfp4",
            "osaurusai/gemma-4-26b-a4b-it-4bit",
            "osaurusai/gemma-4-31b-it-jang_4m",
            "osaurusai/qwen3.5-122b-a10b-jang_4k",
            "osaurusai/qwen3.5-35b-a3b-jang_2s",
            "osaurusai/ornith-1.0-9b-mxfp8",
            "osaurusai/ornith-1.0-35b-mxfp8",
            "osaurusai/raptor-v0.5-8b-a1b-jang_6m",
        ] {
            #expect(!ids.contains(retired), "expected \(retired) to be removed")
        }
    }

    @Test func staleCuratedIds_fixedToJANGTQ() {
        let ids = ModelManager.curatedSuggestedIds
        #expect(ids.contains("osaurusai/laguna-xs.2-jangtq"))
        #expect(!ids.contains("osaurusai/laguna-xs.2-jangtq2"))
    }

    /// These Hub repos return 404 or went private, so their Download buttons
    /// were dead.
    @Test func unreachableHubRepos_absentFromCuratedCatalog() {
        let ids = ModelManager.curatedSuggestedIds
        for gone in [
            "osaurusai/qwen3.6-27b-mxfp4",
            "osaurusai/qwen3.6-27b-mxfp8-mtp",
            "osaurusai/zaya1-8b-jangtq4",
            "osaurusai/mistral-medium-3.5-128b-mxfp4",
            "osaurusai/mistral-medium-3.5-128b-jangtq",
            "osaurusai/deepseek-v4-flash-jangtq2",
            "osaurusai/deepseek-v4-flash-jangtq-k",
            "osaurusai/kimi-k2.6-jangtq_k",
            "osaurusai/hy3-preview-jangtq_k",
            "osaurusai/nvidia-nemotron-3-ultra-550b-a55b-jangtq_1l",
            "osaurusai/nemotron-3-nano-omni-30b-a3b-jangtq4",
            "osaurusai/nemotron-3-nano-omni-30b-a3b-jangtq2",
        ] {
            #expect(!ids.contains(gone), "expected \(gone) to be removed")
        }
    }

    @Test @MainActor func retiredOrgRepos_droppedFromAutoFetchMerge() async {
        await withIsolatedModelSizeCache {
            let manager = ModelManager()
            // A retired repo reappearing via the org listing must not surface.
            let retired = MLXModel(
                id: "OsaurusAI/gemma-4-26B-A4B-it-4bit",
                name: "x",
                description: "from auto-fetch",
                downloadURL: "https://huggingface.co/OsaurusAI/gemma-4-26B-A4B-it-4bit"
            )
            // DiffusionGemma was retired from suggestions; the org auto-fetch
            // must not re-surface it as a plain non-curated row either.
            let diffusionGemma = MLXModel(
                id: "OsaurusAI/diffusiongemma-26B-A4B-it-MXFP8",
                name: "x",
                description: "from auto-fetch",
                downloadURL: "https://huggingface.co/OsaurusAI/diffusiongemma-26B-A4B-it-MXFP8"
            )
            manager.applyOsaurusOrgFetch(autoFetched: [retired, diffusionGemma])
            #expect(!manager.suggestedModels.contains { $0.id == retired.id })
            #expect(!manager.suggestedModels.contains { $0.id == diffusionGemma.id })
        }
    }

    // MARK: - Non-chat repo gate (rampart, embeddings, image/speech pipelines)

    @Test func chatCatalogEligibility_rejectsNonChatPipelinesAndPanelOwnedRepos() {
        // Rampart is owned by Settings → Privacy; excluded even without a tag.
        #expect(
            !ModelManager.isChatCatalogEligible(id: "OsaurusAI/rampart-mlx", pipelineTag: nil)
        )
        // Non-chat pipeline tags never surface as chat cards.
        for tag in [
            "token-classification", "feature-extraction", "sentence-similarity",
            "text-to-image", "image-to-image", "automatic-speech-recognition",
            "text-to-speech",
        ] {
            #expect(
                !ModelManager.isChatCatalogEligible(id: "OsaurusAI/some-utility", pipelineTag: tag),
                "expected pipeline tag \(tag) to be rejected"
            )
        }
        // Chat-capable pipelines pass.
        for tag in ["text-generation", "image-text-to-text", "any-to-any"] {
            #expect(
                ModelManager.isChatCatalogEligible(id: "OsaurusAI/some-chat-model", pipelineTag: tag),
                "expected pipeline tag \(tag) to be accepted"
            )
        }
        // Untagged MLX conversions stay eligible (nil is not evidence of non-chat).
        #expect(
            ModelManager.isChatCatalogEligible(id: "OsaurusAI/Untagged-Chat-Model", pipelineTag: nil)
        )
    }

    @Test func chatCatalogEligibility_rejectsGGUFRepos() {
        // GGUF builds ship for Windows; the Mac app cannot run them.
        #expect(ModelManager.isGGUFRepo(id: "OsaurusAI/Qwen3-8B-GGUF"))
        #expect(ModelManager.isGGUFRepo(id: "someone/model-gguf-q4"))
        #expect(ModelManager.isGGUFRepo(id: "OsaurusAI/model", tags: ["GGUF", "llama"]))
        #expect(!ModelManager.isGGUFRepo(id: "mlx-community/Qwen3-8B-4bit", tags: ["mlx"]))
        #expect(
            !ModelManager.isChatCatalogEligible(
                id: "OsaurusAI/Qwen3-8B-GGUF", pipelineTag: "text-generation")
        )
        #expect(
            !ModelManager.isChatCatalogEligible(
                id: "OsaurusAI/Qwen3-8B", pipelineTag: "text-generation", tags: ["gguf"])
        )
    }

    @Test @MainActor func panelOwnedRepos_droppedFromAutoFetchMerge() async {
        await withIsolatedModelSizeCache {
            let manager = ModelManager()
            let rampart = MLXModel(
                id: "OsaurusAI/rampart-mlx",
                name: "rampart mlx",
                description: "From OsaurusAI on Hugging Face.",
                downloadURL: "https://huggingface.co/OsaurusAI/rampart-mlx"
            )
            manager.applyOsaurusOrgFetch(autoFetched: [rampart])
            #expect(!manager.suggestedModels.contains { $0.id == rampart.id })
        }
    }

    // MARK: - HF timestamp parsing

    @Test func parseHFTimestamp_parsesFractionalSeconds() {
        let date = ModelManager.parseHFTimestamp("2024-05-01T12:34:56.789Z")
        #expect(date != nil)
        if let date {
            #expect(abs(date.timeIntervalSince1970 - 1_714_566_896.789) < 0.01)
        }
    }

    @Test func parseHFTimestamp_parsesWithoutFractionalSeconds() {
        let date = ModelManager.parseHFTimestamp("2024-05-01T12:34:56Z")
        #expect(date?.timeIntervalSince1970 == 1_714_566_896)
    }

    @Test func parseHFTimestamp_returnsNilForMissingOrInvalidInput() {
        #expect(ModelManager.parseHFTimestamp(nil) == nil)
        #expect(ModelManager.parseHFTimestamp("") == nil)
        #expect(ModelManager.parseHFTimestamp("not-a-date") == nil)
    }

    @Test func parseHFTimestamp_isSafeOffMainActor() async {
        let results = await withTaskGroup(of: Date?.self) { group in
            for _ in 0..<32 {
                group.addTask { ModelManager.parseHFTimestamp("2024-05-01T12:34:56.000Z") }
            }
            var collected: [Date?] = []
            for await value in group { collected.append(value) }
            return collected
        }
        #expect(results.count == 32)
        #expect(results.allSatisfy { $0?.timeIntervalSince1970 == 1_714_566_896 })
    }
}
