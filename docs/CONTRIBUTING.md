# Contributing to Osaurus

Thanks for your interest in contributing! We welcome bug reports, feature ideas, documentation improvements, and code contributions.

Please take a moment to read this guide to help streamline the process for everyone.

## Ways to contribute

- Report bugs and regressions
- Suggest enhancements and new features
- Improve documentation and examples
- Triage issues and review pull requests
- Implement fixes and features

## Getting started (development)

Requirements:

- macOS 15.5+
- Apple Silicon (M1 or newer)
- Xcode 26+ (the packages use Swift tools 6.2; CI builds with Xcode 26.4.1)
- [Git LFS](https://git-lfs.com) (`brew install git-lfs && git lfs install`) — the OsaurusSync FFI libraries and the sandbox init image are stored in LFS
- The Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`) — Xcode 26+ doesn't ship it, and the MLX Metal kernels won't compile without it (CI installs it the same way)

Build and run:

1. Clone with LFS objects (`git clone https://github.com/osaurus-ai/osaurus.git`, or `git lfs pull` in an existing checkout)
2. Open `osaurus.xcworkspace` in Xcode
3. Select the `osaurus` scheme and press Run
4. Pick a model in the welcome window (or Settings… (⌘,) → Local Models) to generate text locally

The fast unit loop is `make test`; see the `Makefile` for the CI-equivalent and eval lanes. For a complete feature inventory, see [FEATURES.md](FEATURES.md).

### Project structure

```
osaurus/
├── App/                          # macOS app target (SwiftUI entry point, assets, entitlements)
├── Packages/
│   ├── OsaurusCore/              # Core library — all app logic
│   │   ├── Models/               # Data types, DTOs, configuration stores
│   │   ├── Services/             # Business logic (actors and stateless types)
│   │   ├── Managers/             # UI-facing state holders (@MainActor, observable)
│   │   ├── Views/                # SwiftUI views, organized by feature
│   │   ├── Networking/           # HTTP server, routing, relay
│   │   ├── Storage/              # SQLite databases
│   │   ├── Identity/             # Cryptographic identity and access keys
│   │   ├── Tools/                # MCP tools, plugin ABI, tool registry
│   │   ├── Folder/               # Working-folder context, file ops, batch tool
│   │   ├── Resources/Guide/      # In-app guides the Orchestrator reads
│   │   ├── Utils/                # Cross-cutting utilities
│   │   └── Tests/                # Unit and integration tests
│   ├── OsaurusCLI/               # CLI (osaurus command)
│   ├── OsaurusEvals/             # Eval suites (make evals)
│   ├── OsaurusRepository/        # Plugin registry and installation
│   └── Vendor/                   # Vendored binary dependencies (LFS)
├── docs/                         # Feature guides and documentation
├── scripts/                      # Build, release, and benchmark scripts
├── sandbox/                      # Sandbox VM Dockerfile
└── assets/                       # DMG packaging assets
```

### Git hooks (lefthook)

Install [lefthook](https://github.com/evilmartians/lefthook) to set up the hooks that verify code quality:

```bash
brew install lefthook
lefthook install
```

This installs a `pre-push` hook that runs `swift-format` over the `Packages/` directory before each push.

### Telemetry in local builds

Usage analytics ([Aptabase](https://aptabase.com)) and crash reporting ([Sentry](https://sentry.io)) are **off by default in source builds**: with no key, the SDK is never initialized and every event is a silent no-op, so you can build and contribute without any of this. See [TELEMETRY.md](TELEMETRY.md) for what is collected. To enable it locally:

1. Create `App/osaurus/Secrets.xcconfig` (gitignored — never commit it) with the keys you want:
   - `APTABASE_APP_KEY = A-XX-...` — your Aptabase app key (analytics).
   - `SENTRY_DSN` — your Sentry project DSN (crash reporting). Optional; omit it to leave crash reporting off. **Escape the scheme slashes**: an `.xcconfig` treats `//` as a comment, so a raw `https://…` DSN gets silently truncated to `https:`. Add a slash variable and reference it:

     ```
     SENTRY_SLASH = /
     SENTRY_DSN = https:$(SENTRY_SLASH)$(SENTRY_SLASH)yourPublicKey@o123.ingest.sentry.io/456
     ```

2. In Xcode, add `Secrets.xcconfig` to the project (**no** target membership), then under **Project → Info → Configurations → Debug → osaurus** set "Based on Configuration File" to **Secrets**.
3. Clean build (⇧⌘K) and relaunch.

The keys flow `Secrets.xcconfig` → `$(APTABASE_APP_KEY)` / `$(SENTRY_DSN)` build settings → `AptabaseAppKey` / `SentryDSN` in `Info.plist`. Debug builds report to Aptabase's **Debug** bucket (enable the Debug view on the dashboard to see them) and to Sentry's `debug` environment, so local testing never pollutes production data.

## Architecture guide

### Layer definitions

The core library (`Packages/OsaurusCore/`) follows a layered architecture. Each layer has a specific role and set of rules.

**Models** — Pure data. No logic, no side effects, no singletons.

- Structs, enums, Codable types, API DTOs, configuration types
- Organized into domain subfolders, for example: `API/`, `Agent/`, `AgentDelegation/`, `Channels/`, `Chat/`, `Configuration/`, `Memory/`, `Method/`, `Plugin/`, `Project/`, `Task/`, `Theme/` (System/Light/Dark design tokens), `Tool/`, `Voice/`, `Workflow/`
- Rule: if it has `@Published` or `static let shared`, it does not belong here

**Services** — Business logic. Not observable. Not UI-aware.

- Swift `actor` for concurrent work (ChatEngine, MemoryService)
- Stateless `struct` for pure functions (Router, PromptBuilder)
- Organized into domain subfolders, for example: `Chat/`, `Context/`, `Guide/`, `Inference/`, `Keychain/`, `MCP/`, `Memory/`, `ModelRuntime/`, `Plugin/`, `Provider/`, `Sandbox/`, `Skill/`, `Sync/`, `Tool/`, `Voice/`, `Workflow/`
- Rule: services do NOT conform to `ObservableObject` or `@Observable`
- Rule: if it drives UI directly, it is a Manager, not a Service
- Naming: suffix with `Service` or `Engine`

**Managers** — UI state. Observable. Main actor.

- `@MainActor` classes with `@Observable` (preferred) or `ObservableObject`
- Own published properties that SwiftUI views bind to
- Coordinate Services, Stores, and other Managers
- Grouped into `Chat/`, `Documents/`, `Model/`, `Plugin/` subfolders; remaining at root
- Rule: managers always run on `@MainActor`
- Naming: suffix with `Manager`

**Views** — SwiftUI. Organized by feature, not by type.

- Each feature has its own subfolder, for example: `Agent/`, `Chat/`, `Event/`, `Identity/`, `Insights/`, `Management/`, `Memory/`, `Model/`, `Onboarding/`, `Plugin/`, `Project/`, `Sandbox/`, `Settings/`, `Skill/`, `Task/`, `Toast/`, `Voice/`, `Workflow/`, `Workspaces/`
- `DesignSystem/` holds the shared styled controls built on the bundled design library
- `Common/` holds only generic, reusable primitives (buttons, layouts, glass effects)
- A view that only makes sense in one feature goes in that feature's folder

**Networking** — HTTP server, NIO, routing, relay tunnels, server controller.

**Storage** — SQLite databases and file persistence.

**Tools** — MCP tool definitions, registry, and plugin ABI.

**Identity** — Cryptographic keys and access control.

**Utils** — Cross-cutting helpers with no domain knowledge.

### Where to put new code

| You're adding...            | Put it in...                                 |
| --------------------------- | -------------------------------------------- |
| A new data type or DTO      | `Models/{domain}/`                           |
| Backend logic (no UI)       | `Services/{domain}/` as an actor             |
| UI state that views observe | `Managers/` as `@MainActor` observable class |
| A new screen or panel       | `Views/{feature}/`                           |
| A reusable UI widget        | `Views/Common/`                              |
| A new MCP tool              | `Tools/`                                     |
| A new test                  | `Tests/{matching-source-directory}/`         |

### Naming conventions

| Pattern                    | Name suffix           | Example                            |
| -------------------------- | --------------------- | ---------------------------------- |
| Observable UI state holder | `Manager`             | `AgentManager`, `ToastManager`     |
| Actor-based business logic | `Service` or `Engine` | `MemoryService`, `ChatEngine`      |
| Stateless logic            | `Service` or none     | `PromptBuilder`, `SearchService`   |
| JSON file persistence      | `Store`               | `AgentStore`, `ScheduleStore`      |
| SQLite persistence         | `Database`            | `MemoryDatabase`, `MethodDatabase` |
| SwiftUI view               | `View`                | `ChatView`, `AgentsView`           |
| Test file                  | `Tests` suffix        | `ChatEngineTests`, `MemoryTests`   |

### Tool calling (developer notes)

- OpenAI‑compatible DTOs live in `Models/API/OpenAIAPI.swift` (`Tool`, `ToolFunction`, `ToolCall`, `DeltaToolCall`, etc.).
- Prompt templating is handled internally by `vmlx-swift`. Osaurus does not assemble prompts manually.
- Tool-call detection lives entirely in `vmlx-swift`'s `BatchEngine.generate`, which emits authoritative `Generation.toolCall(ToolCall)` events. Osaurus's `GenerationEventMapper` simply translates each one into a `ModelRuntimeEvent.toolInvocation`.
- Streaming tool calls reach the wire as OpenAI-style deltas inside `Networking/HTTPHandler.swift` (and the equivalent Anthropic / Open Responses writers in `Models/Chat/ResponseWriters.swift`).

## Development workflow

- Create a feature branch from `main` (e.g., `feat/...`, `fix/...`, `docs/...`)
- Write clear, focused commits; prefer Conventional Commits where practical
- Open a pull request early for feedback if helpful
- Keep PRs small and focused; describe user-facing changes and test steps

### Code style

- Follow standard Swift naming and clarity guidelines
- Prefer clear, multi-line code over terse one-liners
- Add doc comments for non-obvious logic; avoid redundant comments
- Handle errors explicitly and avoid swallowing exceptions

### Dependencies

The workspace lockfile at `osaurus.xcworkspace/xcshareddata/swiftpm/Package.resolved`
is the single source of truth for pinned dependency versions. Xcode updates
this file automatically when you add, remove, or update a package. Commit
the changed `Package.resolved` alongside your other changes.

OsaurusCore uses a single consolidated `vmlx-swift` pin for local inference:
MLX, MLXLMCommon, MLXLLM, MLXVLM, Tokenizers, Jinja, chat templates, reasoning
parsers, cache layers, media plumbing, and runtime MTP policy all come from
that package. Do not add separate root dependencies on `mlx-swift`,
`vmlx-swift-lm`, `swift-transformers`, or `Jinja` for inference work.

SwiftPM mirrors still live in both `osaurus.xcworkspace/xcshareddata/swiftpm/configuration/`
and `App/osaurus.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/configuration/`.
They only protect transitive non-inference packages that still reference the
Hugging Face package identities. The vendored tokenizer/template/runtime helper
modules are prefixed inside `vmlx-swift` itself (`VMLXTokenizers`, `VMLXJinja`,
`VMLXEventSource`, `VMLXHuggingFace`, `VMLXHub`, `VMLXGeneration`,
`VMLXModels`), so Osaurus must not add package-level `moduleAliases` for the
inference graph. `yyjson` remains the single shared C package dependency because
linking both a vendored copy and the transitive upstream copy exports duplicate
`yyjson_*` symbols. Keep the two mirror files in sync until upstream transitive
packages no longer refer to the Hugging Face package identities.

`swift-sdk` also pulls `EventSource` transitively. OsaurusCore declares the same
package at the root with the `AsyncHTTPClient` trait enabled so EventSource's
conditional AsyncHTTPClient transport compiles with declared NIO and shim
dependencies when the consolidated MLX/Numerics graph is present. This is a
non-inference graph fix; do not replace it with tokenizer/runtime roots.

CI resolves dependencies from this committed lockfile and builds with
`-disableAutomaticPackageResolution`, so it uses the exact same versions
you tested locally. If the resolved file is stale relative to
`Package.swift`, CI will fail rather than silently pulling different
versions.

Package-level resolved files (e.g. `Packages/*/Package.resolved`) are
gitignored and not used by CI.

### Testing

- Add or update tests in `Packages/OsaurusCore/Tests/` where reasonable
- Ensure the project builds and tests pass in Xcode before submitting

### Commit and PR guidelines

- Link related issues (e.g., `Closes #123`)
- Include screenshots or screen recordings for UI changes
- Update `README.md`/docs when behavior or configuration changes
- Ensure new public types/functions have clear names and documentation

---

## Documentation contributions

Good documentation is just as important as good code. Here's how to contribute to docs.

### Documentation structure

| Document                                                       | Purpose                                                           |
| -------------------------------------------------------------- | ----------------------------------------------------------------- |
| [README.md](../README.md)                                      | What Osaurus is and why, install, links to everything else        |
| [FEATURES.md](FEATURES.md)                                     | **Source of truth** — feature inventory and architecture          |
| [REMOTE_PROVIDERS.md](REMOTE_PROVIDERS.md)                     | Remote provider setup and configuration                           |
| [REMOTE_MCP_PROVIDERS.md](REMOTE_MCP_PROVIDERS.md)             | Remote MCP provider setup                                         |
| [DEVELOPER_TOOLS.md](DEVELOPER_TOOLS.md)                       | Insights and Server / API Reference guide                         |
| [OpenAI_API_GUIDE.md](OpenAI_API_GUIDE.md)                     | API usage, tool calling, streaming                                |
| [SHARED_CONFIGURATION_GUIDE.md](SHARED_CONFIGURATION_GUIDE.md) | Shared configuration for teams                                    |

### When adding a new feature

1. **Update FEATURES.md first** — Add a row to the Feature Matrix with:
   - Feature name and status
   - README section (if applicable)
   - Documentation file (if applicable)
   - Code location

2. **Update the README** — Only if the feature belongs in the pitch:
   - Add one line to "What you get", linking to its doc
   - Keep detail out of the README; it belongs in the feature's own doc

3. **Update the in-app guides** — If users or the Orchestrator need to know about it, edit the matching topic in `Packages/OsaurusCore/Resources/Guide/`. A user-facing setting also needs its `SettingsSearchIndex` row (see `AGENTS.md`).

4. **Create dedicated documentation** — For significant features:
   - Create a new doc in `/docs/` (e.g., `FEATURE_NAME.md`)
   - Add to the Documentation Index in FEATURES.md
   - Link from the README

5. **Update the Architecture Overview** — If the feature adds new components, update the diagram in FEATURES.md

### When modifying an existing feature

1. Update the relevant row in FEATURES.md
2. Update any affected documentation files
3. Note breaking changes in the feature's documentation

### Documentation style

- Use clear, concise language
- Include practical examples
- Add tables for options and configuration
- Use code blocks for commands and payloads
- Link to related documentation

### Documentation PRs

- Use the `docs/...` branch prefix
- No code changes required for review
- Update FEATURES.md for any feature-related changes

---

## Reporting a bug

Please use the "Bug report" issue template and include:

- Steps to reproduce
- Expected vs actual behavior
- Logs or screenshots if relevant
- Environment: macOS version, Apple Silicon chip, Xcode version

## Suggesting a feature

Use the "Feature request" issue template and describe:

- The problem you're trying to solve
- Proposed solution or alternatives
- Any additional context or prior art (links welcome)

## Localization

Osaurus ships English (source), German, Simplified Chinese, Korean, Russian, and community-maintained Traditional Chinese. Every one of them has untranslated screens and a backlog of machine-assisted strings awaiting native review, **Japanese** has just started, and **Spanish** is enabled in Xcode but not started. All UI strings live in the OsaurusCore string catalog; see **[LOCALIZATION.md](LOCALIZATION.md)** for how to add strings, add languages, and run validation. For live per-language status, ways to help (reviewing counts), and the contributor leaderboard, see **[TRANSLATORS.md](TRANSLATORS.md)**.

## Security

Please do not create public issues for security vulnerabilities. See `SECURITY.md` for our security policy and private reporting process.

## Code of Conduct

This project follows the Contributor Covenant. By participating, you agree to uphold our `CODE_OF_CONDUCT.md`.

---

## Join the community

- **[Discord](https://discord.gg/osaurus)** — Chat with contributors and maintainers
- **[Good First Issues](https://github.com/osaurus-ai/osaurus/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22)** — Great starting points

Thank you for helping make Osaurus better!
