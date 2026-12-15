//
//  BrowserSupport.swift
//  OsaurusCore — Native Browser Use
//
//  Behavior-free helpers for the native browser: the effect classification
//  the shared autonomy gate reads, and sign-in page detection.
//

import Foundation

// MARK: - Effect classification

/// Classify a browser action into the shared Computer Use `EffectClass` so the
/// same autonomy gate governs both features. Looking and waiting are `.read`;
/// navigation, scrolling and ordinary clicks are `.navigate`; typing and
/// choosing options are `.edit`; submits, consequential-looking clicks and
/// page `confirm()` dialogs are `.consequential`.
public enum BrowserEffectClassifier {
    /// Keyword needles in a click target that imply a hard-to-undo commit.
    static let consequentialNeedles: [String] = [
        "submit", "send", "delete", "remove", "buy", "purchase", "pay", "checkout",
        "order", "confirm", "place order", "sign in", "log in", "login", "sign up",
        "register", "transfer", "withdraw", "publish", "post", "delete account",
    ]

    /// Effect for one tool verb (the `browser_` suffix) and its target's
    /// accessible name. `submit` folds an explicit submit (type with submit,
    /// Enter) into the decision.
    public static func classify(action: String, target: String?, submit: Bool) -> EffectClass {
        switch action {
        case "look", "wait":
            return .read
        case "navigate", "back", "scroll":
            return .navigate
        case "type", "select":
            return submit ? .consequential : .edit
        case "press_key":
            return submit ? .consequential : .navigate
        case "click":
            return targetLooksConsequential(target) ? .consequential : .navigate
        case "dialog_confirm":
            return .consequential
        default:
            return .edit
        }
    }

    /// Whether a click target's name reads like a consequential commit.
    public static func targetLooksConsequential(_ target: String?) -> Bool {
        guard let target = target?.lowercased(), !target.isEmpty else { return false }
        return consequentialNeedles.contains { target.contains($0) }
    }
}

// MARK: - Login redirect detection

/// Conservative "did this navigation land on a login page?" heuristic. False
/// negatives are fine (the agent proceeds); false positives are worse (they
/// nag the user), so the needles stay narrow.
public enum BrowserLoginDetector {
    static let pathHints = [
        "/login", "/signin", "/sign-in", "/sign_in", "/auth", "/account/login", "/users/sign_in",
    ]
    static let titlePattern = #"^(sign in|log in|login|authentication)"#

    /// Returns the host when the final URL / title look like a login page,
    /// else `nil`.
    public static func loginHost(finalURL: String, title: String) -> String? {
        let path = URL(string: finalURL)?.path.lowercased() ?? ""
        let host = URL(string: finalURL)?.host ?? ""
        let pathMatch = pathHints.contains { path.contains($0) }
        let titleMatch =
            title.range(of: titlePattern, options: [.regularExpression, .caseInsensitive]) != nil
        guard pathMatch || titleMatch else { return nil }
        return host
    }
}

// MARK: - Human check detection

/// "Is this page a human check (a CAPTCHA or bot challenge)?" Same trade-off
/// as `BrowserLoginDetector`: narrow needles, false negatives are fine.
public enum BrowserHumanCheckDetector {
    static let frameHints = [
        "/recaptcha/", "hcaptcha.com", "challenges.cloudflare.com", "arkoselabs.com", "funcaptcha.com",
    ]
    static let headingPattern =
        #"^(just a moment|attention required|checking your browser|verify you are (a )?human|security check)\b"#
    static let controlPattern = #"^(i['’]?m not a robot|i am not a robot|verify you are (a )?human|i am human)\b"#

    /// The page's host when it looks like a human check, else `nil`.
    public static func host(of state: BrowserPageState) -> String? {
        let matches = { (text: String, pattern: String) in
            text.trimmingCharacters(in: .whitespaces)
                .range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        var found = matches(state.title, headingPattern)
        for item in state.items where !found {
            switch item {
            case .heading(let text): found = matches(text, headingPattern)
            case .control(let control): found = matches(control.name, controlPattern)
            case .frame(let src): found = frameHints.contains { src.lowercased().contains($0) }
            case .text: break
            }
        }
        guard found else { return nil }
        return URL(string: state.url)?.host ?? state.url
    }
}
