import Testing

@testable import OsaurusCore

struct AgentAdvancedSettingsLandingTests {
    @Test func advancedSettingsOpenTheAgentEditor() {
        for anchor in [
            "agents.showResponseMetrics", "agents.generation.temperature", "agents.generation.templateKwargs",
            "agents.deleteData", "agents.delete",
        ] {
            #expect(AgentAdvancedSettingsLanding.matches(anchor))
        }
        for anchor: String? in [
            nil, "", "agents.configure", "agents.templates", "settings.chat.topP", "agents.appleApps",
            "agents.autoSpeak", "agents.emptyState",
        ] {
            #expect(!AgentAdvancedSettingsLanding.matches(anchor))
        }
    }
}
