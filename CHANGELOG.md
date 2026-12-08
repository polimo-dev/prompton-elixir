# Changelog

## 0.9.0 — 2026-12-09

- Application contracts: `PromptOnSDK.prompt/2`, `template_names/2` and `refresh_prompt_document/2`
  accept `contract:` (default `1`; invalid values return `{:error, :invalid_contract}`).
  `%Prompt{}` carries `contract`.
- Fetch `GET /prompts/:key?environment=…&contract=N`. Freshness, attempt gate, in-flight sharing,
  ETag and disk cache are per `{prompt key, contract}`, and a response for another contract is
  rejected.
- Prompt documents read `deployment.contract` (1 when omitted) and the `contracts` map.
- `mix prompton.export` writes every listed contract into the bundle.
- `PromptOnSDK.Test.stub/2` accepts `contract:`.
- Breaking: a custom `PromptOnSDK.Client` must request `opts[:contract]`; disk cache sidecars are
  keyed `<key>@c<contract>` (bare keys are still read as contract 1); older SDK versions do not
  understand the new sidecar keys.

## 0.8.0

- Reset prompt document decoding to schema v1 only. Runtime prompt detail responses and exported bundles now use readable resource references: deployments carry `provider`, `model`, and `prompt_version`; prompt versions are keyed as `<prompt>@<number>`; models are keyed as `<provider>:<model>`.
- Use `variables` as the only public prompt-variable field across decoded documents, test stubs, conformance fixtures, and exports.
- Export bundles by fetching the lightweight prompt list, fetching each prompt detail, validating project/environment/key identity, and assembling a schema v1 bundle with a locally derived hash.
- Reject legacy resource-reference shapes and mixed response envelopes instead of accepting UUID-backed prompt, model, or version references.

## 0.7.1

- Read schema v9 single-prompt responses from `GET /prompts/:key`, where `prompt`,
  `deployment`, `prompt_version`, and `model` are singular objects instead of one-entry maps.
- Keep bulk prompt documents and exported bundles on schema v8, and preserve the original schema v9
  response bytes, ETag, and per-prompt disk cache for restart fallback.
- Validate schema v9 resource identity before normalization: `prompt.key`, `prompt_version.prompt`,
  `deployment.prompt_version`, and deployment/model provider keys must agree.

## 0.7.0

- Read schema v8 prompt documents with public readable resource references:
  deployments use `provider`, `model`, and a positive `prompt_version` number, prompt versions are
  keyed as `<prompt>@<number>`, and models are keyed as `<provider>:<model>`.
- Keep legacy schema v5-v7 cache and bundle documents working while exposing deprecated resource id
  fields as empty for schema v8 resolutions. `%Prompt{prompt_version: ...}` now preserves the
  version number even when the legacy version id is absent.

## 0.6.0

- Breaking request contract: monitoring logs now send readable prompt evidence only: `deployment_revision`,
  `template`, and `prompt_version_number`. `deployment_id`, `prompt_version_id`, and `model_id`
  remain local response/cache evidence but are stripped from log requests.
- Suppress closed Req connection transport failures from generation logs and error completion events before
  enqueueing, preserving callback results, local telemetry, and application retry behavior.
- Retire dynamic message slot expansion. Chat prompts now render only PromptOn-managed messages;
  applications compose conversation history and the current user turn before calling the provider.
- Reject legacy `%{"type" => "slot"}` messages with
  `Message slots are not supported; compose conversation history in app code.`

## 0.5.0

- Change runtime prompt config loading to demand-driven per-prompt fetches. Startup and idle periods
  load only disk/bundle fallbacks and do not poll PromptOn.
- Fetch `GET /prompts/:key?environment=...` on prompt resolution when that key has no fresh cache,
  with a fixed 10-second freshness window, a separate fixed 10-second attempt gate, same-key
  single-flight sharing, and independent fetches for different keys.
- Bound config fetches to 1 second with no HTTP retry, ignore late responses, and fall back to the
  last valid prompt value even when expired. Cold failures return the existing SDK unresolved state.
- Add `PromptOnSDK.refresh_prompt_document(key)` for manual per-key refreshes. The no-arg refresh
  no longer performs a runtime bulk fetch; `mix prompton.export` keeps the explicit full-document
  export path.
- Add `PromptOnSDK.Client.fetch_prompt/4` for runtime demand fetches. Custom runtime clients must
  implement it; `fetch_prompts/3` remains only for explicit full-document export/bundle tooling.

## 0.4.2

- Read trace-event `/logs` acknowledgements from the nested `events` response, including rejected event evidence and telemetry counts, matching the server contract.
- Make test-mode `log_events(sync: true)` return the same nested acknowledgement shape as live mode.
- Drain the trace-event lane during explicit flush and supervisor shutdown.

## 0.4.1

- Patch release aligning all SDKs on the current `/prompts` API and `prompt_key` log contract. Elixir already used the canonical paths and fields; this release keeps version parity.

## 0.4.0

- Read schema v7 prompt documents with chat tool definitions.
- Preserve native chat message fields, including tool calls and tool response linkage, during rendering.
- Prepare Chat provider requests with canonical tools while stripping PromptOn-only tool metadata.
- Add `PromptOnSDK.log_events/2` for tool-attempt/completion trace events and preserve prepared request messages/tools in generation logs.

## 0.3.1

- Use OpenRouter's System One route `/api/v1/systemone` for new Decision prepared requests.
- Continue accepting legacy pinned OpenRouter Decision deployments that use `/api/alpha/decisions`.

## 0.3.0

- Add `PromptOnSDK.request/3` for explicit deployed API/path and a rendered provider body without provider HTTP.
- Read schema v6 native Decision templates and immutable serving kinds; continue reading legacy schema v5 for existing render APIs.
- Validate native questions, provider routes and typed Decision metadata, including per-call request overrides.
- Preserve prepared-request metadata in cached/bundled documents and test stubs.
- Add `Result.from_decisions/1` and `input_decision` monitoring payloads that retain complete typed answers.

## 0.2.0

- Rename the public runtime vocabulary from resolve/render/generation to prompt/message/log.
- Add `PromptOnSDK.prompt/2` returning `{:ok, %PromptOnSDK.Prompt{}}` or a prompt selection error tuple.
- Add `PromptOnSDK.messages/3`, `PromptOnSDK.text/3`, and `PromptOnSDK.track/3` as the application-facing call flow.
- Add `PromptOnSDK.Result.from_openai/1` and `PromptOnSDK.Result.from_anthropic/1` helpers for tracked provider calls.
- Move runtime prompt document support to schema version 5, `GET /api/v1/prompts`, `POST /api/v1/logs`, `source`, `params`, and `provider_options`.
- Rename conformance fixtures to `prompt.json` and `log_record.json`.
