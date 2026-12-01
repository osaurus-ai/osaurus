//
//  BrowserSupportTests.swift
//  OsaurusCore — Native Browser Use
//
//  Deterministic (non-WebKit) browser helpers: the URL scheme policy, the
//  sign-in page heuristic and the user agent.
//

import Foundation
import Testing

@testable import OsaurusCore

// MARK: - URL scheme policy

@Suite struct BrowserSchemePolicyTests {

    @Test @MainActor func httpAndHttpsAreNavigable() {
        #expect(BrowserSession.navigationRefusalReason(for: URL(string: "http://example.com")) == nil)
        #expect(BrowserSession.navigationRefusalReason(for: URL(string: "https://example.com/x?y=1")) == nil)
        #expect(BrowserSession.navigationRefusalReason(for: URL(string: "HTTPS://EXAMPLE.COM")) == nil)
    }

    @Test @MainActor func aboutBlankIsAllowed() {
        // The initial document and window.open targets load about:blank.
        #expect(BrowserSession.navigationRefusalReason(for: URL(string: "about:blank")) == nil)
    }

    @Test @MainActor func fileURLsAreBlockedByDefault() {
        let reason = BrowserSession.navigationRefusalReason(
            for: URL(string: "file:///Users/me/.ssh/id_rsa")
        )
        #expect(reason?.contains("Local file URLs are blocked") == true)
    }

    @Test @MainActor func fileURLsAreAllowedOnlyUnderTheTestSeam() {
        BrowserSession.allowFileURLsForTesting = true
        defer { BrowserSession.allowFileURLsForTesting = false }
        #expect(BrowserSession.navigationRefusalReason(for: URL(string: "file:///tmp/fixture.html")) == nil)
    }

    @Test @MainActor func dataBlobAndCustomSchemesAreBlocked() {
        for raw in [
            "data:text/html,<script>alert(1)</script>",
            "blob:https://example.com/uuid",
            "javascript:alert(1)",
            "ftp://example.com/file",
            "x-custom-app://launch",
        ] {
            let reason = BrowserSession.navigationRefusalReason(for: URL(string: raw))
            #expect(reason?.contains("blocked") == true, "\(raw) must be refused")
        }
    }

    @Test @MainActor func nilURLIsNotRefused() {
        // A missing URL is not a policy matter (WebKit no-ops it).
        #expect(BrowserSession.navigationRefusalReason(for: nil) == nil)
    }
}

// MARK: - Login redirect detection

@Suite struct BrowserLoginDetectorTests {

    @Test func detectsLoginPaths() {
        #expect(
            BrowserLoginDetector.loginHost(
                finalURL: "https://github.com/login?return_to=/",
                title: "GitHub"
            )
                == "github.com"
        )
        #expect(
            BrowserLoginDetector.loginHost(
                finalURL: "https://example.com/users/sign_in",
                title: "Example"
            )
                == "example.com"
        )
    }

    @Test func detectsLoginTitles() {
        #expect(
            BrowserLoginDetector.loginHost(
                finalURL: "https://example.com/dashboard",
                title: "Sign in to Example"
            )
                == "example.com"
        )
        #expect(
            BrowserLoginDetector.loginHost(
                finalURL: "https://example.com/x",
                title: "Log in | Example"
            )
                == "example.com"
        )
    }

    @Test func ordinaryPagesAreNotLoginWalls() {
        // Conservative: false negatives fine, false positives nag the user.
        #expect(
            BrowserLoginDetector.loginHost(
                finalURL: "https://example.com/products",
                title: "Products — Example"
            )
                == nil
        )
        #expect(
            BrowserLoginDetector.loginHost(
                finalURL: "https://example.com/blog/how-to-login-faster",
                title: "Blog"
            )
                == nil
        )
    }
}

@Suite struct BrowserHumanCheckDetectorTests {
    private func page(title: String = "Example", _ items: [BrowserPageState.Item]) -> BrowserPageState {
        BrowserPageState(url: "https://shop.example.com/cart", title: title, items: items)
    }

    private func checkbox(_ name: String) -> BrowserPageState.Item {
        .control(.init(id: 1, role: "checkbox", name: name, states: []))
    }

    @Test func detectsChallengePagesByTitleHeadingControlOrFrame() {
        #expect(BrowserHumanCheckDetector.host(of: page(title: "Just a moment...", [])) == "shop.example.com")
        #expect(BrowserHumanCheckDetector.host(of: page([.heading("Verify you are human")])) == "shop.example.com")
        #expect(BrowserHumanCheckDetector.host(of: page([checkbox("I’m not a robot")])) == "shop.example.com")
        #expect(
            BrowserHumanCheckDetector.host(
                of: page([.frame("https://www.google.com/recaptcha/api2/anchor?k=abc")])
            ) == "shop.example.com"
        )
        #expect(
            BrowserHumanCheckDetector.host(
                of: page([.frame("https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/b")])
            ) == "shop.example.com"
        )
    }

    @Test func ordinaryPagesAreNotHumanChecks() {
        #expect(BrowserHumanCheckDetector.host(of: page([.heading("Your cart"), checkbox("Gift wrap")])) == nil)
        #expect(BrowserHumanCheckDetector.host(of: page([.text("We check every order by hand.")])) == nil)
        #expect(BrowserHumanCheckDetector.host(of: page([.frame("https://www.youtube.com/embed/xyz")])) == nil)
        #expect(BrowserHumanCheckDetector.host(of: page([.heading("Security checklist for 2026")])) == nil)
    }
}

struct BrowserUserAgentTests {
    @Test @MainActor func userAgentTracksTheInstalledSafariVersion() {
        #expect(BrowserSession.userAgentSuffix(safariVersion: "26.1") == "Version/26.1 Safari/605.1.15")
        #expect(BrowserSession.userAgentSuffix(safariVersion: nil) == "Version/18.0 Safari/605.1.15")
    }
}
