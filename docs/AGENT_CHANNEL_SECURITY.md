# Agent Channel Security Foundation

This document covers the shared inbound policy layer (identity, allowlists,
replay and trust checks) that every Agent Channel receive path runs through:
the native Discord, Slack, Telegram, iMessage, WhatsApp and Email adapters and
the n8n / custom JSON receivers. Routing a message to an agent is covered in
`docs/AGENT_CHANNELS.md` ("Inbound routing is automations"); this document is
only the policy that runs before it.

## Identity Model

Every inbound channel event must be normalized into a `ChannelIdentity` before
policy evaluation:

- `kind`: provider family, such as Discord, Slack, Telegram, or JSON Agent.
- `installationId`: workspace, guild, bot installation, or equivalent provider
  boundary.
- `groupId` and `threadId`: the room, group, channel, topic, thread, or message
  context where the event originated.
- `sender`: stable sender id plus display metadata for diagnostics.
- `trustLevel`: provider-derived trust signal; policy can require a minimum.

Tokens bind to `ChannelIdentityBinding`, which includes kind, installation,
group, thread, and sender id. A reply token issued for one sender or group is
not valid for another.

## Policy Evaluation

`ChannelSecurityPolicyEvaluator` enforces strictest-wins allowlists:

- Sender allowlists gate which users may receive a response.
- Group and thread allowlists gate which shared spaces may dispatch to the
  agent.
- Write actions require explicit `ChannelWritePermission`.
- Write allowlists are additional restrictions, not replacements for the read
  policy.
- If the global channel write kill switch is supplied and disabled, write
  actions are denied even when channel policy allows them.

Empty allowlists mean that dimension is unrestricted. If multiple dimensions are
configured, all of them must pass.

A default enabled policy with no allowlists permits any sender that satisfies
the minimum trust level. Channel setup should configure sender, group, or thread
allowlists before enabling receive flows in shared spaces.

## Approve by First Message

Native channel listeners may start before their allowlists are filled so that
a person can message the bot and the user can approve them from Osaurus:

- Telegram and Slack start with only a token. Unknown chats and people are
  refused.
- Discord, iMessage, and WhatsApp still require picked rooms or chats; only
  people inside them can wait for approval.
- Email starts once Receive is on; senders not on the account's allowlist are
  refused.

A refused message never reaches an agent, is not stored as a message, and is
not dispatched. `AgentChannelConnectionService.authorizeInboundMessage` (and
Slack's conversation check, which runs before it) records one pending request
per connection, room, and sender in `AgentChannelPendingContactCenter`. The
request holds ids, the sender's display name when the provider supplies one,
the last event id, and a count. It never holds message text. Bot and own
messages are not recorded. The center is in memory only, capped per
connection, and Deny suppresses the same identity for the rest of the
session.

**Allow** (`AgentChannelPendingContactApproval`) writes the real room and
sender ids into that channel's own allowlists, the same fields its Receiving
step edits, then refreshes the listener. The refused message is not replayed;
the person writes again. A pending request can only add ids that the provider
actually reported, so a sender cannot pick their own identity.

## Reply Tokens

`ChannelReplyTokenService` issues scoped HMAC-signed reply tokens with:

- purpose and action binding;
- channel identity binding;
- nonce;
- issue and expiry timestamps;
- clock-skew enforcement;
- persisted write-gate generation.

Validation verifies signature, purpose, action, identity, kill-switch state,
clock skew, expiry, and then consumes the nonce. A valid token can be used once.
Manual revocation records the nonce as revoked. If the replay store errors,
validation fails closed.

The service requires a caller-provided signing key of at least 32 bytes. This PR
does not generate, store, or rotate that key; adapter wiring should provision it
through a channel-scoped secret before receive flows are enabled.

Reply tokens are scoped capability grants. Validation does not re-evaluate a
mutable `ChannelSecurityPolicy`; callers should evaluate policy before issuing
or accepting a channel response, and use short TTLs, explicit nonce revocation,
or the global kill switch when policy changes must invalidate outstanding write
tokens immediately.

## Proactive Publishing

Proactive publishing (`agent_channel_publish`) is a separate capability from
reactive replies and deliberately does NOT reuse reply tokens: reply tokens are
sender-bound, one-shot reactive grants issued against a specific inbound
message, while proactive publishing is authorized by an operator-configured
`AgentChannelBinding` and enforced by the serialized
`AgentChannelPublishService` at send time.

Bindings come in two forms with identical enforcement:

- **Stored bindings** — explicit operator configuration in
  `agent-channels.json`.
- **Automatic (derived) bindings** — synthesized by
  `AgentChannelAutoDestinationResolver` from configuration the operator
  already completed on a native connection: a saved credential, write access
  enabled, a room on the write allowlist, and an agent assigned by inbound
  dispatch to answer that room. Derivation grants no new write capability —
  it only names routes every send-time gate would already permit — and a
  derived binding is structurally `confirm`-only: it can never be
  autonomous, so a human approves every send (interactive card on attended
  runs, outbox queue on unattended runs). A stored binding for the same
  (agent, connection, room) suppresses the derived one, so customization —
  including "off" — always wins; escalating a route to autonomous requires
  materializing a stored binding through the same acknowledged opt-in as any
  other autonomous destination. All read points (tool exposure, prompt
  section, contextual permission resolution, publish authorization, and
  approval-time re-checks) evaluate the same effective configuration, so
  removing the room from the allowlist, disabling write access, removing the
  credential, or unassigning the agent makes the derived binding vanish
  everywhere at once — a queued approval for it refuses with
  `binding_removed`.

The authorization matrix, re-evaluated in full on every attempt (including
approval of a queued item):

1. **Surface gate** — external surfaces (HTTP, MCP bridge) and runs triggered
   by an inbound channel message are always denied. Provenance comes from the
   typed `SessionSource` task local, not from surface flags alone; a missing
   source is treated as "not authorized".
2. **Run source** — only `chat`, `schedule`, `watcher`, and `self_schedule`
   runs can publish, and only when the binding's `allowedSources` includes the
   current source. `plugin`, `http`, and `channel` sources have no binding
   vocabulary at all.
3. **Binding ownership and state** — the binding must exist, belong to the
   running agent, be enabled, and have an outbound mode other than `off`.
4. **Outbound mode** — `draft` records a local draft (no provider I/O);
   `confirm` resolves the tool's permission to `ask` on attended runs
   (interactive approval card) and queues a pending outbox item on unattended
   runs; `autonomous` sends without a prompt. A user-configured global `.ask`
   on the publish tool narrows even an autonomous binding on unattended runs
   to queued operator approval — the run proceeds, but the human gate moves
   into the outbox instead of the provider write happening.
5. **Thread contract** — a binding-pinned thread always wins; a model-supplied
   `thread_id` is honored only when the binding leaves the thread open, and a
   conflicting request is refused before any ledger claim.
6. **Send-time policy** — at the moment of a provider write: global write
   kill switch, connection enabled, connection write access, room write
   allowlist (or thread-reply support for thread routes), and the binding's
   rate policy against the durable ledger. Provider `confirmSend` is enforced
   a second time at the provider boundary. The policy check and the provider
   write run inside a per-binding lock, so concurrent sends for one binding
   cannot pass the same rate headroom twice.
7. **Approval-time route pinning** — operator actions on a queued/draft/
   unknown item (approve, send, retry) additionally compare the intent's
   STORED route (connection, room, thread) and the run source that queued it
   against the current binding. A binding repointed or narrowed since the
   item was recorded refuses the send (`binding_route_changed` /
   `run_source_not_allowed`) instead of silently following the edit.

Permission composition is strictest-wins: the registry combines the configured
per-tool policy with the binding-resolved contextual policy via
`ToolPermissionPolicy.strictest` (`deny` > `ask` > `auto`), so a global user
setting can narrow a binding but a permissive binding can never loosen a user
setting.

Idempotency and durability: every attempt claims a row in the
`channel_outbound_intents` ledger keyed by (agent, binding, `intent_key`)
before any policy that could vary over time is consulted, so a replayed key
deterministically reports `duplicate` rather than the current rate/kill-switch
state. Status transitions are compare-and-set, which serializes concurrent
sends of one intent down to a single provider write. Send-time denials release
the claim to `failed` with a typed code; retryable failures (deterministic
provider rejections, rate limits) can be retried under the same key without
double-sending.

Ambiguous provider failures — a timeout after dispatch, a 5xx, or an
undecodable success response, where the message MAY have been accepted — are
never treated as retryable. The intent parks as `delivery_unknown`: replays of
the key report `duplicate`, no automatic retry ever runs, and only an operator
may resolve the row (mark it sent, discard it, or explicitly resend knowing a
duplicate is possible). `sending` rows left behind by a crashed run are
reconciled to `delivery_unknown` at startup for the same reason. Custom HTTP
connections may declare provider-side idempotency in their action config;
Discord/Slack/Telegram bot sends have no server-side dedupe key, which is
exactly why the ambiguous class exists.

The prompt payload is redacted by design: the dynamic "Where It Can Post"
section lists only the current agent's usable bindings for the current run
source — stable binding ids, labels, connection/room display ids, modes, and
operator guidance. It never includes secrets, sender identities, other agents'
destinations, or bindings the current run source cannot use. Every publish
attempt (accepted, denied, duplicate, failed) is recorded in the channel audit
log with a redacted content preview.

## Replay Store

`ChannelReplayNonceStore` persists nonce records under the Agent Channels data
directory. Records are scoped by channel identity so nonces cannot collide
across providers, installations, groups, threads, or senders.

## Write Kill Switch

`ChannelWriteKillSwitch` persists a global remote/channel write gate in
configuration. Disabling writes increments a generation counter. Outstanding
write tokens issued under older generations are rejected while disabled and
remain rejected after writes are re-enabled.

If the kill-switch state file is missing, writes use the default enabled state.
If the state file is corrupt or unreadable, writes fail closed until the state is
explicitly recovered.

## Credential Vault

`ChannelCredentialVault` stores adapter secrets in Keychain under the
`ai.osaurus.channels` service with channel-scoped account ids. Account ids bind
to provider kind, installation, optional group/thread, and credential id. The
vault is intentionally channel-specific and is not a shared credential
framework.

When keychain-disabled test mode is active, writes return `false`, reads return
`nil`, and deletes are no-ops that return `true`.

## Diagnostics

Channel diagnostics must redact raw credentials and reply tokens. Denials use
specific reasons for sender, group, thread, write-disabled, expired, replayed,
revoked, identity mismatch, disabled kill switch, and replay-store failure
cases so operators can fix policy without seeing secrets.

Receive adapters should persist redacted audit evidence through the Agent
Channel message store after policy evaluation. The audit ledger records
accepted, duplicate, denied, and failed outcomes with bounded summaries and
typed reasons. Exported workbench views omit full payload JSON and apply
best-effort redaction for known credential, token, email, and phone shapes.
They should still be treated as diagnostic exports because unknown secret shapes
can exist in external text. This gives operators a durable answer for
group-channel questions such as which sender was allowed, which room was denied,
and whether an event was dropped as a replay before external text reached the
agent loop. The audit ledger is bounded by a per-connection retention cap and
supports explicit time-based pruning for maintenance jobs.

## Remote Action Safety

`ChannelRemoteSafetyGate.shared` adds a provider-neutral helper layer for live
remote receive, reply, and Computer Use handoff flows. It is intentionally
separate from provider adapters so Discord, Slack, Telegram, and JSON channels
can share the same safety vocabulary before they dispatch into an agent loop. A
live adapter is not protected by this helper until it explicitly invokes the
shared gate instance.

The default policy:

- requires a fresh accepted reply token before dangerous approvals or remote
  Computer Use starts, and re-checks that the accepted token payload matches
  the current identity, expected purpose, expected action, write-gate
  generation, and expiry time before consuming the proof for single use;
- rate-limits remote channel actions per normalized channel identity;
- allows only one active remote Computer Use task per identity until the task is
  finished or its in-memory lease expires;
- classifies inbound channel text as untrusted external data and records
  prompt-injection-like signals without treating the text as policy;
- redacts reply tokens and credentials, then truncates long result/status text
  before it is returned to a channel.

Adapters must validate raw reply-token strings with `ChannelReplyTokenService`
before passing the service-produced validation to `ChannelRemoteSafetyGate`.
The remote safety gate re-checks the accepted payload and adds in-memory
rate/task/replay defenses, but it does not replace cryptographic signature
verification or durable nonce consumption.

Inbound message text can still be passed to the model, but adapters should wrap
it with `ChannelRemoteSafetyGate.wrapUntrustedContent` so the source, risk
classification, and non-authoritative data boundary are explicit. A suspicious
classification is diagnostic evidence, not an automatic authorization grant or
denial. Authorization remains controlled by allowlists, reply tokens, rate
limits, task limits, and the global write kill switch.

Remote safety rate windows and task leases are in-memory process state. They
are defense-in-depth limits for active adapters, not durable authorization
records. Durable authorization still belongs to channel allowlists, reply-token
validation, nonce replay protection, message-store dedupe, and the write kill
switch. The helper prunes stale in-memory rate windows and task leases lazily
when authorized channel requests are evaluated.

## Personal Tools on Channel Runs

A run started by an inbound channel message executes with
`ChatExecutionContext.isExternalSurface == true`, and so does every follow-up
steered into it (`BackgroundTaskManager.submitChannelReply`) and every agent
it hands work to with `run_workflow`. The workflow caller records the flag and
`WorkflowExecutionContext` rebinds it around each step; the delegated chat
session gets it from `DispatchRequest.externalSurface` because it starts
outside the parent's task locals. On that surface `ToolRegistry.isDeniedForCurrentSurface`
refuses everything in `externallyDeniedToolNames`: Apple app tools, folder and
sandbox tools, and `agent_channel_*`.

**Trust Allowlisted Senders** is a per-connection opt-in (default off) that
narrows exactly one part of that denial. It is available on Telegram, Slack,
Discord, iMessage and WhatsApp
(`AgentChannelInboundAuthorizationPolicy.senderTrustKinds`). Those adapters
authenticate the sender id. Email (spoofable `From:`), n8n and custom HTTP
(the caller asserts the sender) are excluded and never mark a message trusted.

- `authorizeInboundMessage` sets `senderTrusted` on the decision only when the
  message was dispatched past the sender allowlist and the policy is on for a
  trusted kind.
- The flag travels on `ChannelInboundMessage` and
  `AgentChannelInboundRelayRequest` into `DispatchRequest.trustedChannelSender`
  and binds the `ChatExecutionContext.isTrustedChannelSender` task local.
  It is narrow-only: it binds only together with an external surface, and
  inside an already external context the inherited value wins, so an HTTP or
  MCP caller cannot mint it.
- With it bound, only `AppleApp.allToolNames` leave the deny set. The per-agent
  Apple Apps switch and each tool's policy still apply; a tool resolving to
  `ask` is refused because an external run has no reviewer. Folder, sandbox
  and `agent_channel_*` tools stay denied.

Denials return a non-retryable `ToolEnvelope` whose message names the setting
for Apple tools, and `AgentDelegationDispatcher` passes the child's terminal
refusal to the parent instead of a generic "Tool call failed". Both deny sites
log to `ToolRegistry` with the run source and trust flag.

## Webhook Ingress (`/channels/`)

The generic inbound route `POST /channels/{kind}/{connection_id}/inbound`, its
poll twin `GET /channels/{kind}/{connection_id}/tasks/{task_id}`, and the
credential-test probe `GET /channels/{kind}/{connection_id}/ping` are
bearer-exempt: they are reachable without an `osk-v1` key because the caller is
an external automation (today: n8n) that cannot hold one. The connection
secret is therefore the entire authentication, and `AgentChannelWebhookIngress`
applies these rules in order, before any other work:

- **Rate limit first.** A dedicated per-source limiter (120 requests/min with
  a 10 s cooldown after a denial) runs before connection lookup, so an unknown
  caller cannot enumerate connection ids cheaply. `401` and foreign-task `404`
  responses penalize the source.
- **Connection gate.** Unknown ids return `404 connection_not_found`, disabled
  connections `403 connection_disabled`, kinds without ingress `400
  unsupported_kind`.
- **Remote transport policy.** Non-loopback plaintext callers receive `426
  secure_channel_required` unless the connection explicitly opts into
  `plaintext_allowed`. Loopback and Secure Channel (`/secure/call`) callers
  always pass. This is the same fail-closed posture the agent request gate
  uses; the Docker-on-the-same-Mac topology is the documented reason the
  opt-in exists.
- **Verify before parse.** Bodies over 256 KiB are refused with `413`. The
  shared-secret header or HMAC-SHA256 body signature is checked with
  constant-time comparison via `AgentChannelAsyncSubstrate.verifyWebhookSource`
  *before* the body is decoded. A failed verification returns `401
  unauthorized`, increments a per-connection `signature_failures` counter,
  and writes nothing to the message store or activity feed. `none` is not an
  accepted verification method for this route.
- **Fail-closed authorization.** After parsing, `authorizeInboundMessage`
  requires non-empty sender and room allowlists that match the envelope;
  denials are recorded as audit rows (`202 rejected` with a typed reason) and
  never dispatched.
- **Dedupe.** `event_id` is the provider event id; replays acknowledge with
  `200 duplicate` and do not create a second dispatch.
- **Poll ownership.** A task is readable only by the connection that
  dispatched it. Unknown and foreign tasks are indistinguishable (`404`), and
  the returned `output` passes through `ChannelRemoteSafetyGate.sanitizeResult`.
- **Redaction.** The verification header is the credential; the HTTP shim logs
  only a redacted header twin and a byte count, and the secret never appears in
  responses, activity rows, audit rows, or diagnostics.

- **Ping is not a task read.** `/ping` verifies the secret on the empty body
  and reports the connection's verification method and the transport it saw
  (`loopback`, `plaintext`, `secure_channel`). It never consults the task
  store, so a credential test cannot probe task ids and does not pay the
  foreign-task penalty.

Residual risk to state, not hide: a `plaintext_allowed` connection reachable
from a non-loopback network relies solely on the secret and rate limiter, and
the read-only poll route is replayable within its window. Secure Channel
remains the default and recommended remote transport.

### Pairing code

The n8n sheet issues a pairing code (`osrs-n8n-1.<base64url JSON>`,
`N8nPairingCode`) that bundles the URL candidates, connection id, verification
method, **the channel secret**, and optionally the address of the bound local
agent. Security properties:

- The code **is** the secret. It is shown once in the sheet, copied to the
  clipboard, and pasted into an n8n credential (encrypted at rest by n8n). It
  is never written to `agent-channels.json`, logs, or diagnostics. Rotating
  the secret invalidates every code issued before.
- The agent address in the code is a **pin**, not a credential. The node
  refuses a `/secure/session` whose transcript signature does not recover to
  that address, so a relay or MITM cannot substitute its own ephemeral key.
- When the address is present the node never downgrades to plaintext: a peer
  that answers `/secure/session` with 404 is reported as unsupported, not
  retried in the clear.
- The Secure Channel inner request carries no `osk-v1` bearer for
  `/channels/` routes; the channel secret remains the only authentication and
  is verified inside the ciphertext exactly as in plaintext.

## Local State Assumption

The nonce table and kill-switch state are local JSON files. They are intended to
fail closed on read, write, or corruption errors, but they are not tamper-proof
against a local actor with write access to Osaurus configuration and data
directories.
