//
//  OsaurusWebLinks.swift
//  osaurus
//
//  Canonical osaurus.ai web links and the legal/disclosure copy that embeds
//  them. Single source of truth so the same URLs and wording are reused across
//  every in-product surface (onboarding, Settings, the credit top-up sheet) and
//  never drift. The pages themselves are hosted on the osaurus.ai website, not
//  in this app.
//

import Foundation

public enum OsaurusWebLinks {
    /// Terms of Service. Linked from first-run acceptance, the credit top-up
    /// sheet, and the Settings → Legal section.
    public static let terms = URL(string: "https://osaurus.ai/terms")!

    /// Privacy Policy. Also the destination for the diagnostics disclosures
    /// (anonymous usage data and crash reports); by product decision these link
    /// to the page root rather than a section anchor.
    public static let privacy = URL(string: "https://osaurus.ai/privacy")!

    // MARK: - Help

    /// The user guide, from Help's "Other Ways to Get Help".
    public static let docs = URL(string: "https://docs.osaurus.ai/")!

    /// How end-to-end encrypted Osaurus Cloud chats work, from the encryption
    /// explainer card, the Cloud model browser and Privacy settings.
    public static let cloudEncryption = URL(string: "https://docs.osaurus.ai/cloud-encryption")!

    /// The community Discord server.
    public static let discord = URL(string: "https://discord.gg/osaurus")!

    /// Public bug tracker, for reports the user wants others to see.
    public static let githubIssues = URL(string: "https://github.com/osaurus-ai/osaurus/issues")!

    // MARK: - Help menu

    public static let website = URL(string: "https://osaurus.ai")!
    public static let community = URL(string: "https://osaurus.ai/community")!
    public static let changelog = URL(string: "https://osaurus.ai/changelog")!
    public static let models = URL(string: "https://osaurus.ai/models")!
    /// Which models suit this Mac.
    public static let modelHelper = URL(string: "https://osaurus.ai/which-model")!
    public static let iOS = URL(string: "https://osaurus.ai/ios")!
    /// Community forum categories for ideas and general feedback.
    public static let featureRequests = URL(string: "https://community.osaurus.ai/c/feature-requests/8")!
    public static let supportForum = URL(string: "https://community.osaurus.ai/c/support/7")!

    /// Every destination the Help menu links to on the web.
    public static let helpMenuLinks: [URL] = [
        website, docs, community, changelog, models, modelHelper, iOS, featureRequests, supportForum,
    ]

    // MARK: - Localized link copy

    /// "By continuing, you agree to the Terms and Privacy Policy." with both
    /// documents linked. Shared by first-run acceptance and the credit top-up
    /// sheet so the affirmative-acceptance wording stays identical. Rendered
    /// with `MarkdownLinkText`.
    static var acceptanceMarkdown: String {
        String(
            format: L("By continuing, you agree to the [Terms](%1$@) and [Privacy Policy](%2$@)."),
            terms.absoluteString,
            privacy.absoluteString
        )
    }

    /// Diagnostics disclosure for the anonymous-usage opt-in (welcome info
    /// popover), linking to the Privacy Policy.
    static var usageDiagnosticsMarkdown: String {
        String(
            format: L("Learn more in our [Privacy Policy](%1$@)."),
            privacy.absoluteString
        )
    }

    /// Link to the encryption doc, appended to encryption descriptions that
    /// render markdown.
    static var cloudEncryptionMarkdown: String {
        String(format: L("[How encryption works](%1$@)"), cloudEncryption.absoluteString)
    }

    /// Diagnostics disclosure for the crash-report consent (final onboarding
    /// step), linking to the Privacy Policy.
    static var crashDiagnosticsMarkdown: String {
        String(
            format: L("Learn how in our [Privacy Policy](%1$@)."),
            privacy.absoluteString
        )
    }
}
