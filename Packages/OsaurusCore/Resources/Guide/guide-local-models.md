---
title: Local Models
summary: Download and run MLX models on-device; Apple Foundation Models on macOS 26+.
order: 20
---

# Local Models

Osaurus runs open-weight models locally on Apple Silicon using MLX — no internet needed after download, and nothing you type leaves your Mac.

## Downloading models

- Settings… (⌘,) → Local Models lists the curated catalog in one table: name, **Fits This Mac**, estimated memory, download size and release date, with installed models first. **On This Mac**, **Available** and **All** narrow the list (the page opens on **On This Mac**, or **Available** when nothing of that kind is installed yet, and remembers the chip you pick), the search field matches names and families, column headers sort, and **Filter** (Language) narrows by type, size, parameters and family. Click a row to open its details on the right; download, pause, and delete from the row or the details. **Model kind** switches the page between Chat, Image, Speech, Search & Memory and Privacy Detection models; which installed model is used for each job is Models → Model Defaults. Dedicated AppleScript models installed by earlier versions show a **Retired** badge: Osaurus no longer uses them, they never appear in the chat model picker, and you can delete them to free disk space.
- Or just ask the default Osaurus assistant in chat to download a model — it can list recommended models and start the download for you.
- Models are stored in `~/MLXModels` (override with the `OSU_MODELS_DIR` environment variable). Model weights live outside `~/.osaurus/`.
- The full download of Osaurus (the ~4 GB `Osaurus-<version>-full.dmg`) ships Raptor 0.7 inside the app. On first launch it is installed into `~/MLXModels/OsaurusAI/Raptor-0.7-4B-JANG_6M` (an instant APFS clone when the app and your models folder share a volume, so it costs no extra disk), onboarding skips the model download, and later updates stay small because the installed copy lives in `~/MLXModels`, not in the app. Deleting it from **Local Models → On This Mac** is permanent for that install; download it again from the catalog if you want it back.
- An install updated from Osaurus Classic gets the smaller app, without the bundled Raptor 0.7. Its one-time upgrade screen offers **Get Raptor 0.7** (shown only when the model fits this Mac; progress appears in Local Models). Nothing switches while it downloads, so chats stay on their current model. Once the download finishes, the Orchestrator, custom agents, and the model new agents start with move to Raptor 0.7 only if they were on Raptor v0.5 or 0.6; agents on any other model, or with Lock Model on, stay as they are. If that download fails, a later download of Raptor 0.7 from Local Models makes the same switch.

## Choosing a model

If an installed model has missing or damaged files, open its details in
**Local Models → On This Mac** and choose **Repair**. Osaurus checks file contents
against Hugging Face, restores changed or missing files, and displays progress
or a specific failure. Pause, Resume, and Cancel use the same controls as a
normal download. Intact files are kept. Repair can restore files you deliberately
edited or removed; ordinary model loading does not do this. External models stay
managed by their original application.

Choose **Check for Model Updates** in a model's details to compare published
revision metadata. Older bundles may not have an installed revision. When the
publisher now provides one, **Verification needed** and **Verify Model** lead
to the existing file-verification flow; an unknown revision is never treated
as revision zero or as verified current. If the repository has no version
metadata, Osaurus reports that no versioned updates are published. **Repair**
can still verify its actual files. A matching revision only compares metadata;
it does not certify that local files have not been modified. Failed checks
remain errors. Metadata checks never download or replace model weights.

- Bigger models are smarter but slower and need more RAM; quantized variants (4-bit/8-bit) trade a little quality for much lower memory.
- The Models catalog is curated for Osaurus (tool calling, reasoning, and template support are validated), and the OsaurusAI page on Hugging Face hosts optimized bundles.
- Temperature, top-k, and the other sampling values come from each model bundle's own configuration unless you explicitly override them in Server → Server Settings → Sampling Defaults.

## Download size and estimated memory

The download size counts the files Osaurus downloads, including any bundled
draft model. For installed bundles, weight sizes are measured from the actual
files, including linked shards. Index payload totals can differ from file sizes.

Running memory is an estimate, not a measured physical footprint or a guarantee
that a particular context will fit. Osaurus checks tensor metadata for the
runtime's SSD-backed n-gram tables and excludes those tables from resident
weights. The full table remains in the download size. This discovery does not
rely on a model's name, quantization label or Hub tags. Ordinary weights, native
MTP heads and vision weights are retained in the estimate.

JANG, JANGH and JANGHT can use mixed precisions; their labels do not specify an
exact byte size. Until a Hub or local measurement is available, Osaurus leaves
those sizes unknown instead of assuming four bits per parameter. Unavailable or
invalid table metadata keeps the conservative full-size estimate. Context, file
caching and other runtime allocations can use additional RAM.

## Native MTP

Speculative Decoding defaults to **Default**, resolved from the selected bundle.
Qwen Flash-Next with a usable native MTP head starts **On (Adaptive)**, including
supported affine and JANGH variants. Qwen 27B automatically uses a compatible
bundled DFlash2 drafter when present. A bundle without compatible draft support
runs ordinary autoregressive decoding.

The picker shows **Off (AR)** or **On (Adaptive)**. The runtime chooses depth;
there are no manual depth buttons. Explicit Off disables speculation, including
bundled and selected external drafters, and survives reload. **Reset to default**
restores bundle-aware policy, so a capable bundle can show Adaptive again.
Legacy manual depths migrate to Adaptive and are re-evaluated by runtime admission.

On is a request, not proof of active speculation. Unsupported media and
schema-constrained requests run AR. Server → Server Settings → **Speculative Decoding**
shows the loaded model's actual resolution and reason. Sampling stays bundle-driven
unless explicitly overridden. Remote models do not expose this local control.

## Apple Foundation Models

On macOS 26+ with Apple Intelligence, the on-device Apple Foundation model is available as `foundation` — used out of the box as the "core model" for background jobs like memory distillation and chat titles (configurable in Settings → Models → Model Defaults → Core Model). It requires Apple Intelligence to be enabled in System Settings → Apple Intelligence & Siri. When it is turned off, the model is still downloading, or a request stalls, background jobs automatically run on your active chat model instead; the Core Model picker and Memory diagnostics show the reason.

## Model memory and loading

- Models load when you start typing or on first use, and stay loaded while you use them. When they unload (Unload Model, Idle Limit) and Load Model While Typing are configured in Server → Server Settings → Model Memory.
- RAM-safety settings (Server → Server Settings → Memory Safety) govern load admission and cache caps so a large model can't take down the system.
- If a model is too large for available RAM, Osaurus refuses the load instead of letting the system swap or crash. The reply ends with a notice: **Try Again**, **Free Up Memory** (unloads other loaded models and releases cached memory first), and **Open Setting** for Server → Memory Safety → **Mode**.
- With no output limit set (the agent's **Max Output Tokens**, the request's `max_tokens`, or Server → Server Settings → Sampling Defaults → max tokens) and none shipped by the model, a local model's reply step may use the rest of the chat's context window: the model's window, lowered by the agent's or Server → Server Settings → Cache → **Context Window Cap**, and kept inside the KV cap from Memory Safety. A step that runs long can always be stopped with **Stop**.
- Built-in helpers (Configurator, the Architect, and built-in workers) cap each reply step's output at **Max output tokens per subagent** (Agents → Delegation → Limits) so their memory check prices a bounded run. If Osaurus quits unexpectedly while a local model loads or replies, the next launch shows a one-time notice on that chat.

Automatic checks of installed official OsaurusAI repositories run periodically without downloading model files. Use **Automatically Check Model Updates** in Models → Model Defaults → Downloads & Updates to opt out. Manual detail checks and explicit Verify/Repair/Update actions remain available. Metadata matching does not replace file verification.
