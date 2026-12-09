//
//  SyncWorkflowDraftMedia.swift
//  osaurus
//
//  A media step's Edit Step fields for the iPhone, as the Mac's media
//  editor (`MediaStepEditor`) shows them: what it makes, the model, and
//  each parameter the resolved model takes, in its order and words, its
//  notes and warnings from the same helpers. What it makes and the model
//  decide which fields there are, so those fields `reloads`: the phone
//  asks for the form again with its unsaved values.
//

import Foundation

extension SyncWorkflowDrafts {

    // MARK: Fields

    @MainActor
    static func mediaFields(_ spec: MediaSpec, inputKeys: Set<String>?) -> [StepField] {
        var fields: [StepField] = []
        func add(
            _ key: String, _ label: String, _ style: String, _ value: String?, placeholder: String? = nil,
            options: [SyncDeviceFeedContract.DraftStepOption]? = nil, note: String? = nil, reloads: Bool = false
        ) {
            fields.append(
                StepField(
                    key: key, label: label, style: style, value: value, placeholder: placeholder, options: options,
                    note: note, reloads: reloads ? true : nil))
        }
        func note(_ text: String) { add("", text, "note", nil) }
        func warning(_ text: String) { add("", text, "warning", nil) }
        func number<T>(_ key: String, _ label: String, _ value: MediaValue<T>?, placeholder: String) {
            add(key, label, "number", text(value), placeholder: placeholder, note: missingInput(value, inputKeys))
        }
        func choice(_ key: String, _ label: String, _ value: String?, options: [String], placeholder: String) {
            // `MediaStepEditor.choiceField`: a menu over the model's list, else typed.
            guard !options.isEmpty else { return add(key, label, "code", value, placeholder: placeholder) }
            var all: [SyncDeviceFeedContract.DraftStepOption] = [.init(id: "", title: L("Default"))]
            if let value, !value.isEmpty, !options.contains(value) { all.append(.init(id: value, title: value)) }
            all += options.map { .init(id: $0, title: $0) }
            add(key, label, "menu", value ?? "", options: all)
        }

        let cache = ModelPickerItemCache.shared
        if !cache.isLoaded { cache.prewarm() }
        let candidates = MediaModelResolver.candidates(from: cache.items)
        let resolved = MediaModelResolver.resolve(
            spec.model, action: spec.action, candidates: candidates,
            preferred: MediaModelResolver.configuredDefault(for: spec.action))
        let model = try? resolved.get()

        add(
            "mediaAction", L("Makes"), "menu", spec.action.rawValue,
            options: [
                .init(id: MediaAction.generate.rawValue, title: L("Image")),
                .init(id: MediaAction.edit.rawValue, title: L("Edit")),
                .init(id: MediaAction.upscale.rawValue, title: L("Upscale")),
                .init(id: MediaAction.video.rawValue, title: L("Video")),
            ], reloads: true)

        // The model, and where it runs (`MediaStepEditor.modelField`).
        var models: [SyncDeviceFeedContract.DraftStepOption] = [.init(id: "", title: L("Default"))]
        if let family = spec.model.family {
            models.append(.init(id: "family:\(family)", title: L("Any \(family) model")))
        }
        let usable = candidates.filter { $0.supports(spec.action) }
        if let id = spec.model.id, !usable.contains(where: { $0.id == id }) {
            models.append(.init(id: "id:\(id)", title: id))
        }
        models += usable.map {
            .init(id: "id:\($0.id)", title: $0.isLocal ? $0.displayName : L("\($0.displayName) (billable)"))
        }
        let chosen = spec.model.id.map { "id:\($0)" } ?? spec.model.family.map { "family:\($0)" } ?? ""
        let about: String? =
            switch resolved {
            case _ where !cache.isLoaded: L("Looking for image and video models…")
            case .success(let model): MediaStepEditor.describe(model)
            case .failure: nil
            }
        add("mediaModel", L("Model"), "menu", chosen, options: models, note: about, reloads: true)
        if case .failure(let failure) = resolved, cache.isLoaded { warning(WorkflowErrorText.text(failure)) }
        if spec.action == .generate || spec.action == .video {
            add(
                "mediaLocality", L("Runs on"), "menu", spec.model.locality.rawValue,
                options: [
                    .init(id: MediaLocality.local.rawValue, title: L("This Mac")),
                    .init(id: MediaLocality.remote.rawValue, title: L("Provider")),
                    .init(id: MediaLocality.any.rawValue, title: L("Either")),
                ], reloads: true)
        }

        if spec.action.usesPrompt {
            add(
                "prompt", L("Prompt"), "longText", spec.prompt,
                placeholder: L("What to make. Use {{input.x}} for values from the run."))
            if spec.action != .video && MediaStepEditor.takesNegativePrompt(model, action: spec.action) {
                add(
                    "negativePrompt", L("Negative Prompt"), "longText", spec.negativePrompt,
                    placeholder: L("What to avoid"))
            }
        }
        if spec.action.usesSources || spec.action == .video {
            let sourcesNote: String =
                switch spec.action {
                case .upscale: L("One image. Bind an earlier media step's images, or a file from the run's input.")
                case .video:
                    L("Optional: one image to animate. Bind an earlier media step's images, or a file from the run's input.")
                default: L("One per line, up to \(MediaSpec.maximumSources). A media step's images bind as a list.")
                }
            add(
                "sources", spec.action == .video ? L("Starting Image") : L("Source Images"), "code",
                spec.sources.joined(separator: "\n"), placeholder: "{{nodes.<id>.output.images}}", note: sourcesNote)
        }

        switch spec.action {
        case .generate, .edit:
            number("width", L("Width"), spec.width, placeholder: L("Width"))
            number("height", L("Height"), spec.height, placeholder: L("Height"))
            if let size = MediaStepEditor.sizeWarning(
                width: spec.width?.staticValue, height: spec.height?.staticValue, model: model,
                selectsQwen21: spec.model.selectsQwen21)
            {
                warning(size)
            }
            number(
                "steps", L("Steps"), spec.steps,
                placeholder: model?.defaultSteps.map(String.init) ?? L("Model default"))
            number(
                "guidance", L("Guidance"), spec.guidance,
                placeholder: model?.defaultGuidance.map { String(format: "%.1f", $0) } ?? L("Model default"))
            if let model, let fixed = model.limits?.fixedSteps {
                let name = model.displayName
                note(L("\(name) runs a fixed \(fixed)-step schedule from its bundle; Steps is not used."))
            }
            if let model, let limits = model.limits {
                // `MediaStepEditor.samplingFields`: a list of one is the model's own and shows only when set.
                if limits.samplers.count > 1 || spec.sampler != nil {
                    named("sampler", L("Sampler"), spec.sampler, limits.samplers, limits.defaultSampler, into: &fields)
                }
                if limits.schedulers.count > 1 || spec.scheduler != nil {
                    named(
                        "scheduler", L("Scheduler"), spec.scheduler, limits.schedulers, limits.defaultScheduler,
                        into: &fields)
                }
                if limits.supportsShift || spec.shift != nil {
                    number("shift", L("Shift"), spec.shift, placeholder: L("Model default"))
                }
                if let refused = MediaStepEditor.samplingWarning(spec, model: model) { warning(refused) }
            }
            if spec.action == .edit && (model?.limits?.supportsStrength ?? model?.capabilities?.editStrength) != false {
                number("strength", L("Strength"), spec.strength, placeholder: "0.75")
                note(L("0 keeps the source, 1 ignores it."))
            }
            seed(spec, inputKeys: inputKeys, into: &fields)
            if spec.action == .generate {
                number("count", L("Images"), spec.count, placeholder: "1")
                if let parallel = model?.limits?.maximumParallelImages, parallel > 1 {
                    number("batchSize", L("Batch Size"), spec.batchSize, placeholder: "1")
                }
            }
            let formats = MediaStepEditor.formats(model)
            if formats.count > 1 {
                add(
                    "format", L("Format"), "menu", (spec.format ?? .png).rawValue,
                    options: formats.map { .init(id: $0.rawValue, title: MediaStepEditor.formatName($0)) })
            }
            if spec.action == .generate { note(L("Up to \(MediaSpec.maximumCount) images, each with its own seed.")) }
            if model?.isLocal != false {
                number("previewInterval", L("Preview Every"), spec.previewInterval, placeholder: L("Off"))
                note(L("Draws a small preview every N steps while the run is open. Leave empty for none."))
            }
        case .upscale:
            number("scale", L("Scale"), spec.scale, placeholder: "4")
            note(L("2× or 4×."))
            seed(spec, inputKeys: inputKeys, into: &fields)
        case .video:
            let constraints = model?.media?.constraints
            choice("duration", L("Duration"), spec.duration, options: constraints?.durations ?? [], placeholder: "5")
            choice(
                "resolution", L("Resolution"), spec.resolution, options: constraints?.resolutions ?? [],
                placeholder: "720p")
            choice(
                "aspectRatio", L("Aspect Ratio"), spec.aspectRatio, options: constraints?.aspectRatios ?? [],
                placeholder: "16:9")
            if constraints?.audioConfigurable == true {
                add("audio", L("With Audio"), "toggle", (spec.audio?.staticValue ?? false) ? "true" : "false")
            }
            if model?.isLocal == true {
                number("frameCount", L("Frames"), spec.frameCount, placeholder: "49")
                number("fps", L("Frame Rate"), spec.fps, placeholder: "\(LocalVideoRequestPolicy.defaultFPS)")
                number(
                    "steps", L("Steps"), spec.steps,
                    placeholder: constraints?.defaultSteps.map(String.init) ?? L("Model default"))
                number("guidance", L("Guidance"), spec.guidance, placeholder: "5")
                number("width", L("Width"), spec.width, placeholder: L("Width"))
                number("height", L("Height"), spec.height, placeholder: L("Height"))
                note(L("Frames are 4n+1 and must equal duration × frame rate: 49 frames at 16 fps is 3.0625 s. Leave Duration empty to take it from Frames. Size defaults to the resolution and aspect ratio, in steps of 16."))
            }
            seed(spec, inputKeys: inputKeys, into: &fields)
            note(
                model?.isLocal == true
                    ? L("Runs on this Mac at no cost. Stop ends it at the next step.")
                    : L("Videos are made by a connected provider and are billed per run. You approve the price before it starts."))
        }
        return fields
    }

    /// `MediaStepEditor.namedChoice`: the model's names, a value it doesn't list kept visible.
    private static func named(
        _ key: String, _ label: String, _ value: String?, _ names: [String], _ defaultName: String?,
        into fields: inout [StepField]
    ) {
        var options: [SyncDeviceFeedContract.DraftStepOption] = [
            .init(id: "", title: defaultName.map { L("Default (\($0))") } ?? L("Default"))
        ]
        if let value, !value.isEmpty, !names.contains(value) { options.append(.init(id: value, title: value)) }
        options += names.map { .init(id: $0, title: $0) }
        fields.append(StepField(key: key, label: label, style: "menu", value: value ?? "", options: options))
    }

    /// `MediaStepEditor.seedFields`: Random, Fixed or Step Through, the seed for the last two, and what each does.
    private static func seed(_ spec: MediaSpec, inputKeys: Set<String>?, into fields: inout [StepField]) {
        let mode = spec.effectiveSeedMode
        fields.append(
            StepField(
                key: "seedMode", label: L("Seed"), style: "menu", value: mode.rawValue,
                options: [
                    .init(id: MediaSeedMode.random.rawValue, title: L("Random")),
                    .init(id: MediaSeedMode.fixed.rawValue, title: L("Fixed")),
                    .init(id: MediaSeedMode.increment.rawValue, title: L("Step Through")),
                ], reloads: true))
        if mode != .random {
            fields.append(
                StepField(
                    key: "seed", label: mode == .increment ? L("Starting Seed") : L("Seed Value"), style: "number",
                    value: text(spec.seed), placeholder: "42", note: missingInput(spec.seed, inputKeys)))
        }
        let what: String =
            switch mode {
            case .random: L("A new seed each run. The seed used is saved with each image.")
            case .fixed: L("The same seed every run, so changes to the prompt are easy to compare.")
            case .increment: L("Adds the item number in a For Each step, so each item gets the next seed.")
            }
        fields.append(StepField(key: "", label: what, style: "note"))
    }

    /// A parameter as the sheet shows it: its number, or its `{{…}}` binding; empty for the model's default.
    private static func text<T>(_ value: MediaValue<T>?) -> String? {
        switch value {
        case .bound(let template): template
        case .value(let v): "\(v)"
        case nil: nil
        }
    }

    /// `MediaParameterField.missingInput`'s line, for a binding to an input the workflow lacks.
    private static func missingInput<T>(_ value: MediaValue<T>?, _ inputKeys: Set<String>?) -> String? {
        guard case .bound(let template) = value, let inputKeys,
            let missing = MediaParameterField<Int>.inputNames(in: template).first(where: { !inputKeys.contains($0) })
        else { return nil }
        return L("The workflow has no input “\(missing)”. Add it to the inputs, or link something else.")
    }

    // MARK: Values

    /// One media field's text into `spec`, by its key: nil when the key isn't a media field, false when the text
    /// isn't a number or a `{{…}}` binding where one is wanted.
    static func setMedia(_ key: String, to text: String, in spec: inout MediaSpec) -> Bool? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func parse<T: MediaScalar & LosslessStringConvertible>(_ value: inout MediaValue<T>?) -> Bool {
            // `MediaParameterField.parsed`.
            if trimmed.isEmpty {
                value = nil
            } else if trimmed.contains("{{") {
                value = .bound(trimmed)
            } else if let number = T(trimmed) {
                value = .value(number)
            } else {
                return false
            }
            return true
        }
        let optional = trimmed.isEmpty ? nil : trimmed
        switch key {
        case "mediaAction":
            guard let action = MediaAction(rawValue: trimmed) else { return false }
            spec.action = action
        case "mediaModel":
            // `MediaStepEditor.modelChoice`.
            if trimmed.hasPrefix("id:") {
                spec.model.id = String(trimmed.dropFirst(3))
            } else if trimmed.hasPrefix("family:") {
                spec.model.id = nil
                spec.model.family = String(trimmed.dropFirst(7))
            } else {
                spec.model.id = nil
                spec.model.family = nil
            }
        case "mediaLocality":
            guard let locality = MediaLocality(rawValue: trimmed) else { return false }
            spec.model.locality = locality
        case "prompt": spec.prompt = text
        case "negativePrompt": spec.negativePrompt = text.isEmpty ? nil : text
        case "sources":
            spec.sources = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        case "width": return parse(&spec.width)
        case "height": return parse(&spec.height)
        case "steps": return parse(&spec.steps)
        case "guidance": return parse(&spec.guidance)
        case "strength": return parse(&spec.strength)
        case "shift": return parse(&spec.shift)
        case "count": return parse(&spec.count)
        case "batchSize": return parse(&spec.batchSize)
        case "previewInterval": return parse(&spec.previewInterval)
        case "scale": return parse(&spec.scale)
        case "frameCount": return parse(&spec.frameCount)
        case "fps": return parse(&spec.fps)
        case "seed": return parse(&spec.seed)
        case "seedMode":
            // `MediaStepEditor.seedMode`: a seed to start from when it stops being random.
            guard let mode = MediaSeedMode(rawValue: trimmed) else { return false }
            spec.seedMode = mode
            if mode != .random && spec.seed == nil { spec.seed = .value(42) }
        case "sampler": spec.sampler = optional
        case "scheduler": spec.scheduler = optional
        case "format":
            // `MediaStepEditor.formatChoice`: PNG is the default, so not written.
            guard let format = ImageOutputFormat(rawValue: trimmed) else { return false }
            spec.format = format == .png ? nil : format
        case "duration": spec.duration = optional
        case "resolution": spec.resolution = optional
        case "aspectRatio": spec.aspectRatio = optional
        case "audio": spec.audio = trimmed == "true" ? .value(true) : nil
        default: return nil
        }
        return true
    }
}
