//
//  WorkflowFailure.swift
//  osaurus
//
//  What a failed step tells the person and the Architect. `message` is the
//  error's own words: a Swift error without `LocalizedError` bridges to
//  "The operation couldn't be completed (X error N)", which says nothing,
//  so its description is used instead. `classify` says what kind of
//  failure it was, whether another attempt could help, and where the fix
//  belongs: the step, Set Up, an app setting, a retry, or the person.
//

import Foundation

/// A step stopped by an app setting rather than by anything in the step.
struct WorkflowSettingBlock: Error, LocalizedError, Equatable {
    var message: String
    /// The setting's on-screen title, as in `SettingsSearchIndex`.
    var setting: String
    var kind: String

    var errorDescription: String? { message }
}

/// A failure classified where it happened and carried here intact, e.g. a
/// delegated agent's model error that came back as a tool envelope.
struct ClassifiedNodeFailure: Error, LocalizedError, Equatable {
    var message: String
    var failure: NodeRunFailure
    /// The model the step ran on, when it failed after choosing one.
    var model: String? = nil

    var errorDescription: String? { message }
}

/// A person stopped a delegated step: from its card, the Tasks tab, or the
/// agent's own chat. The run ends cancelled, not failed, whatever the step's
/// `on_error`; a declined approval is still a failure.
struct WorkflowStepStopped: Error, LocalizedError, Equatable {
    var message: String

    var errorDescription: String? { message }
}

enum WorkflowFailure {

    static func message(_ error: Error) -> String {
        if let recorded = error as? RecordedNodeFailure { return message(recorded.underlying) }
        if let localized = error as? LocalizedError, let text = localized.errorDescription, !text.isEmpty {
            return text
        }
        if isBridgedWithoutDescription(error) {
            if let described = error as? CustomStringConvertible { return described.description }
            return typeName(error) + "." + String(describing: error)
        }
        return error.localizedDescription
    }

    /// A Swift error bridged to `NSError` with nothing but its type and case
    /// number to show.
    static func isBridgedWithoutDescription(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == String(reflecting: type(of: error))
            && ns.userInfo[NSLocalizedDescriptionKey] == nil
    }

    static func typeName(_ error: Error) -> String {
        String(describing: type(of: error))
    }

    /// The model a failed step ran on, when its error names one.
    static func model(_ error: Error) -> String? {
        if let recorded = error as? RecordedNodeFailure { return model(recorded.underlying) }
        return (error as? ClassifiedNodeFailure)?.model
    }

    static func classify(_ error: Error) -> NodeRunFailure {
        if let recorded = error as? RecordedNodeFailure { return classify(recorded.underlying) }
        if let classified = error as? ClassifiedNodeFailure { return classified.failure }
        if error is WorkflowStepStopped {
            return NodeRunFailure(
                kind: "user_stopped", retryable: false, errorType: "WorkflowStepStopped", fixIn: .person,
                reason: SubagentFailureReason.userStopped.rawValue)
        }
        if let route = routeFailure(error) { return route }
        let retryable = WorkflowNodeError.isRetryable(error)
        func make(_ kind: String, _ fixIn: NodeRunFailure.FixIn, _ hint: String? = nil, type: String? = nil)
            -> NodeRunFailure
        {
            NodeRunFailure(
                kind: kind, retryable: retryable, errorType: type ?? typeName(error), fixIn: fixIn, hint: hint,
                reason: (error as? SubagentError)?.reason?.rawValue)
        }

        switch error {
        case let node as WorkflowNodeError:
            let type = "WorkflowNodeError." + node.caseName
            switch node {
            case .placeholder:
                return make("placeholder", .workflow, L("Build this step: give it a kind and its settings."), type: type)
            case .noModel(let slot):
                return make(
                    "no_model", .setup, L("Bind a model to the slot \"\(slot)\" in Set Up, or give the step another slot."),
                    type: type)
            case .outputMismatch:
                return make(
                    "output_mismatch", .workflow,
                    L("Change the step's instructions or its output schema so what it returns matches."), type: type)
            case .timedOut:
                return make(
                    "timed_out", .workflow,
                    L("The step ran out of time. Raise its timeout or give it less to do; a first run may also be loading a model."),
                    type: type)
            case .dialogDismissed:
                return make("dialog_dismissed", .person, L("The form was closed without an answer. Run again and fill it in."), type: type)
            case .formExpired:
                return make(
                    "form_expired", .person,
                    L("Nobody answered the form in time. Run again and fill it in, or remove the form's `expires_after` so it waits for an answer."),
                    type: type)
            case .unsupported:
                return make("unsupported", .workflow, type: type)
            case .toolFailed(let tool, let kind, _, let toolRetryable):
                return toolFailure(tool: tool, kind: kind, retryable: toolRetryable, type: type)
            case .missingSecret(let key, let forAgent):
                return make(
                    "missing_key", .setup,
                    forAgent
                        ? L("Add \(key) in Settings → Vault, shared by all agents or as this agent's own value.")
                        : L("Add \(key) in Settings → Vault as a value shared by all agents; runs without an agent use only those."),
                    type: type)
            }
        case let connection as WorkflowConnectionResolver.Failure:
            switch connection {
            case .signInNeeded, .refreshFailed:
                return make("sign_in_needed", .setup, L("Open Set Up and sign in to the connection again."))
            case .missing, .noValue:
                return make("connection_missing", .setup, L("Open Set Up and choose or enter the connection again."))
            }
        case let block as WorkflowSettingBlock:
            return make(block.kind, .settings, L("Change \(block.setting), or change the step so it stays within it."))
        case let subagent as SubagentError:
            let type = "SubagentError." + subagent.kindName
            switch subagent {
            case .denied:
                return make(
                    "denied", .settings,
                    L("A permission or policy refuses this; the message names it. Workflow steps do not use agent settings: change the step, or the app setting the message names."),
                    type: type)
            case .userDenied:
                return make("user_denied", .person, L("The person declined. Run again and allow it, or change the step."), type: type)
            case .unavailable:
                return make(
                    "unavailable", .settings,
                    L("Something this step needs is not available on this Mac right now; the message names it. When another loaded model is in the way, see Agents → Delegation → Local Models & Memory → Swap Local Models for Subagents; when no model is set, see Model Defaults → Images & Video → Image Generation Model."),
                    type: type)
            case .invalidArgs:
                return make("invalid_args", .workflow, L("Fix the arguments the step passes."), type: type)
            case .timedOut:
                return make("timed_out", .retry, L("Retry from the failed step. If it times out again, raise the step's timeout."), type: type)
            case .iterationCap, .overBudget, .emptyExhausted, .toolRejected:
                return make(subagent.kindName, .workflow, L("Narrow the step's task or its tools so it can finish."), type: type)
            case .executionFailed(_, let canRetry, _, _):
                return canRetry
                    ? make("execution_failed", .retry, L("Retry from the failed step."), type: type)
                    : make("execution_failed", .workflow, type: type)
            }
        case let structured as StructuredOutputError:
            if case .unsupportedModel = structured {
                return make(
                    "unsupported_model", .setup,
                    L("Bind the step's model slot to a model that can follow a JSON schema."))
            }
            return make("output_mismatch", .workflow, L("Change the step's instructions or its output schema so what it returns matches."))
        case let core as CoreModelError:
            switch core {
            case .timedOut, .unresponsive, .circuitBreakerOpen:
                return make("model_timed_out", .retry, L("Retry from the failed step. If it repeats, raise the step's timeout."))
            case .modelUnavailable, .backgroundWouldEvictUserModel:
                return make("model_unavailable", .setup, L("Bind the step's model slot to a model that is installed or connected."))
            }
        case let code as CodeNodeError:
            switch code {
            case .runtimeMissing:
                return make("code_runtime_missing", .settings, L("This build is missing its JavaScript helper. Reinstall Osaurus."))
            case .launchFailed:
                return make("code_launch_failed", .retry, L("Retry from the failed step."))
            case .timedOut, .memoryLimit:
                return make("code_limit", .workflow, L("Make the code do less, or raise the step's timeout or memory limit."))
            case .scriptError, .crashed:
                return make("code_error", .workflow, L("Fix the step's code; the message and stack say where."))
            }
        case is DeadlineExceededError:
            return make("timed_out", .workflow, L("The step ran out of time. Raise its timeout or give it less to do."))
        case is MediaModelResolver.Failure:
            return make(
                "no_media_model", .setup,
                L("Install or connect a model that can do this, or change the step's model to one that is here."))
        case is ModelRuntime.MemorySafetyLoadRefusal:
            return make(
                "memory_load_refused", .settings,
                L("The model needs more memory than Memory Safety allows. Use a smaller model, or change Server → Memory & Power → Memory Safety."))
        case let handoff as ChatResidencyHandoff.HandoffError:
            switch handoff {
            case .chatBusy:
                return make("model_busy", .retry, L("Another model was still working. Retry from the failed step."))
            case .insufficientMemory:
                return make("insufficient_memory", .settings, L("Not enough memory. Close other models or apps, or change Server → Memory & Power → Memory Safety."))
            default:
                return make(
                    "model_residency", .settings,
                    L("Another loaded model is in the way. Finish that work, or turn on Agents → Delegation → Local Models & Memory → Swap Local Models for Subagents."))
            }
        case let image as ImageGenerationError:
            switch image {
            case .modelNotFound, .modelIncomplete, .unknownModel, .wrongModelKind:
                return make("image_model_unavailable", .setup, L("Install the image model again, or pick another one in Model Defaults."))
            case .invalidRequest:
                return make("invalid_args", .workflow, L("Change the step's image settings; the message names the one refused."))
            case .engine:
                return make("image_engine", .retry, L("Retry from the failed step."))
            case .memoryAdmission:
                return make("memory_admission", .settings, L("Make fewer or smaller images, or change Server → Memory & Power → Memory Safety."))
            }
        case let coordinator as NativeImageJobCoordinatorError:
            switch coordinator {
            case .noReadyModel, .selectedModelUnavailable, .selectedModelIncomplete, .selectedModelWrongKind:
                return make("image_model_unavailable", .setup, L("Install an image model, or pick another one in Model Defaults."))
            case .requestFailed:
                return make("image_job_failed", .retry, L("Retry from the failed step."))
            case .cancelled:
                return make("cancelled", .person)
            }
        case let media as MediaGenerationError:
            switch media {
            case .authenticationRequired:
                return make("provider_auth", .setup, L("Sign in to the provider again."))
            case .insufficientFunds:
                return make("insufficient_funds", .person, L("Add credits with the provider."))
            case .contentPolicy, .invalidRequest, .unsupported:
                return make("provider_refused", .workflow, L("Change the step's prompt or settings; the provider names what it refused."))
            case .modelUnavailable, .invalidTarget, .regionRestricted:
                return make("provider_model_unavailable", .setup, L("Pick a provider model that is available to you."))
            case .providerUnavailable, .transport, .invalidResponse, .queuedJobContinues, .server:
                return make("provider_error", .retry, L("Retry from the failed step."))
            }
        case let privacy as PrivacyFilterPipelineError:
            switch privacy {
            case .reviewRequiresInteractive:
                return make(
                    "privacy_review_required", .settings,
                    L("The Privacy Filter holds background requests for review. Turn off Settings → Privacy & Security → Privacy Filter → Require Review for Background Requests, or pick a local model for the step."))
            case .engineUnavailable:
                return make(
                    "privacy_engine_unavailable", .settings,
                    L("The Privacy Filter's detection model is not available. Download it again in Local Models → Privacy Detection, or turn off AI detection in Settings → Privacy & Security → Privacy Filter."))
            case .reviewCanceled:
                return make("privacy_review_canceled", .person, L("The privacy review was closed. Run again and approve it."))
            case .scrubNoOp, .scrubLeaked, .signedReasoningRedactionUnsupported:
                return make(
                    "privacy_scrub_failed", .settings,
                    L("The Privacy Filter could not redact this request, so it was not sent. Pick a local model for the step, or change Settings → Privacy & Security → Privacy Filter."))
            }
        default:
            return make("error", retryable ? .retry : .workflow)
        }
    }

    /// Failures on the way to a model: no route, a provider that is down or
    /// refused the request, the Osaurus Router's account state. Each says
    /// for itself whether another attempt could help. Nil for anything else.
    static func routeFailure(_ error: Error) -> NodeRunFailure? {
        func make(
            _ kind: String, _ fixIn: NodeRunFailure.FixIn, retryable: Bool, type: String, _ hint: String? = nil
        ) -> NodeRunFailure {
            NodeRunFailure(kind: kind, retryable: retryable, errorType: type, fixIn: fixIn, hint: hint)
        }
        let retryHint = L("Retry from the failed step.")
        switch error {
        case let unavailable as RemoteProviderUnavailable:
            return make(
                "provider_disconnected", unavailable.retryable ? .retry : .setup, retryable: unavailable.retryable,
                type: "RemoteProviderUnavailable." + unavailable.reason.rawValue, unavailable.hint)
        case let engine as ChatEngine.EngineError:
            switch engine.kind {
            case .providerUnavailable(let unavailable):
                return routeFailure(unavailable).map { failure in
                    var failure = failure
                    failure.errorType = "ChatEngine.EngineError.providerUnavailable"
                    return failure
                }
            case .modelNotFound, .noServiceAvailable, .agentModelUnavailable:
                return make(
                    "model_unavailable", .setup, retryable: false, type: "ChatEngine.EngineError." + engine.caseName,
                    L("Pick a model that is installed or connected, for the step or the agent it asks."))
            case .remoteAgentUnavailable:
                return make(
                    "remote_agent_unavailable", .setup, retryable: false, type: "ChatEngine.EngineError.remoteAgentUnavailable",
                    L("Reconnect to the remote agent, then retry."))
            case .routerSpendNotAuthorized:
                return make(
                    "router_spend_not_authorized", .settings, retryable: false,
                    type: "ChatEngine.EngineError.routerSpendNotAuthorized",
                    L("Allow this caller to spend Osaurus credits in Osaurus Credits settings, or pick a model that doesn't route through the Router."))
            case .invalidStructuredOutput:
                return make(
                    "output_mismatch", .workflow, retryable: false, type: "ChatEngine.EngineError.invalidStructuredOutput",
                    L("Change the step's instructions or its output schema so what it returns matches."))
            }
        case let provider as RemoteProviderServiceError:
            let type = "RemoteProviderServiceError." + provider.caseName
            switch provider {
            case .requestFailed(let message), .requestFailedWithDiagnostics(let message, _):
                return httpFailure(message: message, type: type)
            case .rateLimited:
                return make(
                    "provider_rate_limited", .retry, retryable: true, type: type,
                    L("The provider is busy. Retry in a moment, or add a retry policy to the step."))
            case .notConnected, .sessionReplaced:
                return make(
                    "provider_disconnected", .retry, retryable: true, type: type,
                    L("The provider dropped its connection. Retry once it shows as connected in Settings → Providers."))
            case .invalidResponse, .streamingError:
                return make("provider_error", .retry, retryable: true, type: type, retryHint)
            case .noModelsAvailable:
                return make(
                    "provider_model_unavailable", .setup, retryable: false, type: type,
                    L("The provider lists no models. Check it in Settings → Providers, or pick another model."))
            case .unsupportedParameter:
                return make(
                    "provider_refused", .workflow, retryable: false, type: type,
                    L("Change the step's input or settings; the provider names what it can't take."))
            case .outputTruncated:
                return make(
                    "output_truncated", .workflow, retryable: false, type: type,
                    L("The answer hit the output limit. Ask for less, or raise the step's output limit."))
            case .invalidURL, .mcpEndpointDetected:
                return make(
                    "provider_misconfigured", .setup, retryable: false, type: type,
                    L("Fix the provider's address in Settings → Providers."))
            }
        case let router as OsaurusRouterAPIError:
            let type = "OsaurusRouterAPIError." + router.caseName
            switch router {
            case .noIdentity:
                return make(
                    "router_no_identity", .setup, retryable: false, type: type,
                    L("Set up your Osaurus Identity, then retry."))
            case .firstActionPending:
                return make(
                    "router_first_credit_pending", .person, retryable: false, type: type,
                    L("Finish choosing your welcome credit, then retry."))
            case .insufficientFunds, .belowMinimumTopUp:
                return make(
                    "insufficient_funds", .person, retryable: false, type: type,
                    L("Add Osaurus credits, then retry."))
            case .accountFrozen:
                return make(
                    "router_account_frozen", .person, retryable: false, type: type,
                    L("Your Osaurus billing account is on hold; resolve it in Osaurus Credits."))
            case .unauthorized:
                return make(
                    "provider_auth", .setup, retryable: false, type: type,
                    L("The Router refused the request's signature. Check this Mac's clock and your Osaurus Identity."))
            case .rateLimited:
                return make("provider_rate_limited", .retry, retryable: true, type: type, retryHint)
            case .transport, .invalidResponse:
                return make("provider_error", .retry, retryable: true, type: type, retryHint)
            case .server(_, _, let status) where status >= 500:
                return make("provider_http_5xx", .retry, retryable: true, type: type, retryHint)
            case .server, .invalidURL, .paidWebDisabled, .idempotencyConflict:
                return make("provider_error", .workflow, retryable: false, type: type)
            }
        default:
            return nil
        }
    }

    /// A provider's HTTP failure, by the status its message carries
    /// (`HTTP 402: …`) and the Router's credit codes.
    private static func httpFailure(message: String, type: String) -> NodeRunFailure {
        func make(_ kind: String, _ fixIn: NodeRunFailure.FixIn, retryable: Bool, _ hint: String? = nil)
            -> NodeRunFailure
        {
            NodeRunFailure(kind: kind, retryable: retryable, errorType: type, fixIn: fixIn, hint: hint)
        }
        if OsaurusRouter.isWorkspaceInsufficientFundsError(message) {
            return make(
                "workspace_insufficient_funds", .person, retryable: false,
                L("The workspace is out of credits. Ask its owner to add more, then retry."))
        }
        let status = httpStatus(in: message)
        if status == 402 || OsaurusRouter.isInsufficientFundsError(message) {
            return make("insufficient_funds", .person, retryable: false, L("Add credits with the provider, then retry."))
        }
        switch status {
        case 401?, 403?:
            return make(
                "provider_auth", .setup, retryable: false,
                L("The provider refused the credentials. Check its key or sign-in in Settings → Providers."))
        case let code? where code >= 500:
            return make("provider_http_5xx", .retry, retryable: true, L("The provider is failing. Retry from the failed step."))
        case let code? where code >= 400:
            return make(
                "provider_http_4xx", .workflow, retryable: false,
                L("The provider refused the request; the message says why. Change the step or its model."))
        default:
            return make("provider_error", .retry, retryable: true, L("Retry from the failed step."))
        }
    }

    /// `envelope` with `error`'s classification added as `cause_*` keys, so
    /// a step that gets the failure back as a tool envelope (a built-in
    /// worker) records what actually failed. Unchanged when the error has
    /// no classification beyond the generic `error`.
    static func attachingCause(of error: Error, to envelope: String) -> String {
        attachingCause(classify(error), to: envelope)
    }

    /// `envelope` with an already classified `failure` added as `cause_*` keys.
    static func attachingCause(_ failure: NodeRunFailure, to envelope: String) -> String {
        guard failure.kind != "error",
            var object = (try? JSONSerialization.jsonObject(with: Data(envelope.utf8))) as? [String: Any]
        else { return envelope }
        object["cause_kind"] = failure.kind
        object["cause_type"] = failure.errorType
        object["cause_fix_in"] = failure.fixIn.rawValue
        object["cause_retryable"] = failure.retryable
        if let hint = failure.hint { object["cause_hint"] = hint }
        if let tool = failure.tool { object["cause_tool"] = tool }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            let text = String(data: data, encoding: .utf8)
        else { return envelope }
        return text
    }

    /// The failure `attachingCause` carried in a failure envelope, or nil.
    static func carriedCause(in object: [String: JSONValue], message: String) -> ClassifiedNodeFailure? {
        guard let kind = object["cause_kind"]?.stringValue, !kind.isEmpty else { return nil }
        return ClassifiedNodeFailure(
            message: message,
            failure: NodeRunFailure(
                kind: kind, retryable: object["cause_retryable"]?.boolValue ?? false,
                errorType: object["cause_type"]?.stringValue ?? "",
                fixIn: object["cause_fix_in"]?.stringValue.flatMap(NodeRunFailure.FixIn.init(rawValue:)) ?? .workflow,
                hint: object["cause_hint"]?.stringValue, tool: object["cause_tool"]?.stringValue))
    }

    /// The status in a provider message of the form `HTTP 429: …`.
    static func httpStatus(in message: String) -> Int? {
        guard let range = message.range(of: #"HTTP (\d{3})"#, options: .regularExpression) else { return nil }
        return Int(message[range].dropFirst(5))
    }

    /// A tool's failure envelope, by its kind.
    private static func toolFailure(tool: String, kind: String, retryable: Bool, type: String) -> NodeRunFailure {
        func make(_ fixIn: NodeRunFailure.FixIn, _ hint: String? = nil) -> NodeRunFailure {
            NodeRunFailure(kind: kind, retryable: retryable, errorType: type, fixIn: fixIn, hint: hint, tool: tool)
        }
        switch kind {
        case "user_denied", "folder_denied":
            return make(.person, L("The person declined. Run again and allow it, or change the step."))
        case "replace_denied":
            return make(
                .person,
                L("The person didn't allow replacing existing files. Run again and allow it, or save results to a new folder."))
        case "permission_denied":
            return make(.settings, L("Allow the macOS access \(tool) needs, then try again, or remove the step."))
        case "unavailable":
            return make(.settings, L("\(tool) cannot run on this Mac right now; the message says why."))
        case "command_not_found":
            return make(.setup, L("Declare the program as a dependency so Set Up installs it."))
        case "timeout", "network_error":
            return make(.retry, L("Retry from the failed step. If it repeats, add a retry policy or raise the timeout."))
        case "http_401", "http_403":
            return make(.setup, L("The service refused the credentials. Check the step's secret or connection in Set Up."))
        default:
            if kind.hasPrefix("http_5") || kind == "http_429" {
                return make(.retry, L("The service is failing or busy. Retry, or add a retry policy."))
            }
            return make(retryable ? .retry : .workflow)
        }
    }
}

extension WorkflowNodeError {
    var caseName: String {
        switch self {
        case .placeholder: return "placeholder"
        case .noModel: return "noModel"
        case .outputMismatch: return "outputMismatch"
        case .timedOut: return "timedOut"
        case .dialogDismissed: return "dialogDismissed"
        case .formExpired: return "formExpired"
        case .unsupported: return "unsupported"
        case .toolFailed: return "toolFailed"
        case .missingSecret: return "missingSecret"
        }
    }
}

extension ChatEngine.EngineError {
    var caseName: String {
        switch kind {
        case .modelNotFound: return "modelNotFound"
        case .noServiceAvailable: return "noServiceAvailable"
        case .remoteAgentUnavailable: return "remoteAgentUnavailable"
        case .routerSpendNotAuthorized: return "routerSpendNotAuthorized"
        case .invalidStructuredOutput: return "invalidStructuredOutput"
        case .agentModelUnavailable: return "agentModelUnavailable"
        case .providerUnavailable: return "providerUnavailable"
        }
    }
}

extension RemoteProviderServiceError {
    var caseName: String {
        switch self {
        case .invalidURL: return "invalidURL"
        case .notConnected: return "notConnected"
        case .requestFailed: return "requestFailed"
        case .requestFailedWithDiagnostics: return "requestFailedWithDiagnostics"
        case .invalidResponse: return "invalidResponse"
        case .streamingError: return "streamingError"
        case .noModelsAvailable: return "noModelsAvailable"
        case .rateLimited: return "rateLimited"
        case .unsupportedParameter: return "unsupportedParameter"
        case .mcpEndpointDetected: return "mcpEndpointDetected"
        case .sessionReplaced: return "sessionReplaced"
        case .outputTruncated: return "outputTruncated"
        }
    }
}

extension OsaurusRouterAPIError {
    var caseName: String {
        switch self {
        case .noIdentity: return "noIdentity"
        case .firstActionPending: return "firstActionPending"
        case .invalidURL: return "invalidURL"
        case .invalidResponse: return "invalidResponse"
        case .transport: return "transport"
        case .server: return "server"
        case .belowMinimumTopUp: return "belowMinimumTopUp"
        case .insufficientFunds: return "insufficientFunds"
        case .accountFrozen: return "accountFrozen"
        case .unauthorized: return "unauthorized"
        case .rateLimited: return "rateLimited"
        case .paidWebDisabled: return "paidWebDisabled"
        case .idempotencyConflict: return "idempotencyConflict"
        }
    }
}
