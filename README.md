# llm_gateway

Provide a unified translation interface for LLM Provider API's, While allowing developers to have as much control as possible, This does make it more complicated because we dont want developers to be blocked at using something that the provider supports. As time progress the library will mature and support more responses

## Table of Contents

- [Principles:](#principles)
- [Installation](#installation)
- [Supported Providers](#supported-providers)
- [Stream Options](#stream-options)
  - [Managed cross-provider options](#managed-cross-provider-options)
  - [Provider-specific options](#provider-specific-options)
- [Quick Start: Streaming (all events)](#quick-start-streaming-all-events)
  - [Model catalog](#model-catalog)
  - [Stream API without handling events (final result only)](#stream-api-without-handling-events-final-result-only)
- [Decisions](#decisions)
- [Prompt classes](#prompt-classes)
- [Migration guides](#migration-guides)
- [Tools](#tools)
  - [Defining Tools](#defining-tools)
  - [Handling Tool Calls](#handling-tool-calls)
  - [Server Tool Use](#server-tool-use)
- [Agents](#agents)
  - [Agent events](#agent-events)
  - [Session managers and persistence](#session-managers-and-persistence)
  - [Queues, steering, and follow-ups](#queues-steering-and-follow-ups)
  - [Compaction](#compaction)
  - [Built-in agent tools](#built-in-agent-tools)
- [Image Input](#image-input)
- [Thinking / Reasoning](#thinking--reasoning)
  - [Streaming Thinking Content](#streaming-thinking-content)
  - [How reasoning values are mapped](#how-reasoning-values-are-mapped)
- [Cross-Provider Handoffs](#cross-provider-handoffs)
- [Proxy](#proxy)
- [Context Serialization](#context-serialization)
  - [Message metadata](#message-metadata)
- [OAuth](#oauth)
  - [Get initial tokens (Codex / OpenAI OAuth)](#get-initial-tokens-codex--openai-oauth)
  - [Get initial tokens (Anthropic OAuth)](#get-initial-tokens-anthropic-oauth)
  - [Get a refresh token](#get-a-refresh-token)
  - [Exchange refresh token for access token](#exchange-refresh-token-for-access-token)
  - [Pass access token in provider requests](#pass-access-token-in-provider-requests)
  - [Token refresh responsibility](#token-refresh-responsibility)
    - [Library’s role (llm_gateway)](#librarys-role-llm_gateway)
    - [User/app’s role](#userapps-role)

## Principles:
1. Transcription integrity is most important
2. Input messages must have bidirectional integrity
3. Allow developers as much control as possible

## Installation

Requires Ruby **3.2 or newer**.

```bash
gem install llm_gateway
```

Or add it to your `Gemfile`:

```ruby
gem "llm_gateway"
```

## Supported Providers

| Provider  | Provider Key                 | Auth  | API Surface            |
|-----------|------------------------------|-------|------------------------|
| Anthropic | `anthropic-messages`         | API key | Messages             |
| OpenAI    | `openai-completions`         | API key | Chat Completions     |
| OpenAI    | `openai-responses`           | API key | Responses            |
| OpenAI Codex | `openai-codex`            | OAuth   | Responses            |
| Groq      | `groq-completions`           | API key | Chat Completions     |

Adapter configuration only contains auth/client settings (for example `api_key` or `access_token`). Pass a catalog model definition per `stream` request with `model:`.

## Decisions

Use a dedicated Decisions adapter for fast, bounded answers rather than text generation. The API follows the same adapter definition, `.build`, and per-request catalog model pattern as streaming:

```ruby
require "llm_gateway"

adapter = LlmGateway::Adapters::TypeSafe::Decisions.build(
  api_key: ENV.fetch("TYPESAFE_API_KEY")
)
model = LlmGateway.models.fetch("typesafe/jev-latest")

team = LlmGateway::ChoiceQuestion.new(
  instructions: "Which team should handle this?",
  criteria: { billing: "Charges and invoices", support: "Technical issues" }
)
request = LlmGateway::DecisionRequest.new(
  message: "I was charged twice.",
  questions: {
    team: team,
    urgent: LlmGateway::PredicateQuestion.new(instructions: "Does this require urgent attention?"),
    severity: LlmGateway::ScoreQuestion.new(
      instructions: "How severe is the customer impact?",
      criteria: [ "Minor", "Major", "Critical" ]
    )
  }
)

response = adapter.decide(request, model: model)
response.answers.team.choice          # => "billing"
response.answers.team.probabilities   # => { "billing" => 0.95, "support" => 0.05 }
response.answers.urgent.probability   # => 0.8
response.answers.severity.score       # => 1.1 (range 0..2 for three levels)
response.answers.severity.probabilities # => { 0 => 0.1, 1 => 0.7, 2 => 0.2 }
response.answers.to_h                 # Explicit conversion to a symbol-keyed hash
response.usage                        # input, output, cache_read, cache_write, total, raw
```

You can also compose requests incrementally using reusable question definitions:

```ruby
request = LlmGateway::DecisionRequest.new(message: ticket.body)
  .with_question(:team, SupportQuestions::TEAM)
  .with_question(:urgent, SupportQuestions::URGENT)

response = adapter.decide(request, model: model)
```

`with_question` returns a new request without changing the original request or the question definition. It rejects duplicate names, treating symbol and string versions of the same name as duplicates. An empty request is valid while building it, but `adapter.decide` requires at least one question. The `questions:` constructor remains available for fixed question sets.

The same request works with these provider/model pairs:

| Adapter definition | Catalog model reference | Client settings |
|---|---|---|
| `LlmGateway::Adapters::TypeSafe::Decisions` | `typesafe/jev-latest`, `typesafe/jev-1.14.0`, or `typesafe/jev-1.13.0` | `api_key:` (defaults to `TYPESAFE_API_KEY`) |
| `LlmGateway::Adapters::Cloudflare::Decisions` | `cloudflare/@cf/cloudflare/clef` or `cloudflare/@cf/cloudflare/clef-flash` | `api_key:`, `account_id:` (default to `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID`) |
| `LlmGateway::Adapters::OpenAI::Decisions` | `openai/gpt-6-luna` | `api_key:` (defaults to `OPENAI_API_KEY`) |

These models are full custom definitions in [`lib/llm_gateway/models/explicit.rb`](lib/llm_gateway/models/explicit.rb), including limits, modalities, capabilities, and pricing. Explicit definitions take precedence over generated entries for the same provider/model; user registrations still take precedence over both.

| Model | Input / 1M tokens | Output / 1M tokens |
|---|---:|---:|
| Jev 1.14, Jev 1.13, `jev-latest` | $0.042 | $0 |
| Clef | $0.24 | $0 |
| Clef Flash | $0.038 | $0 |
| GPT-6 Luna — Decisions API | $0.10 | $0 |

Decision responses include numeric `BigDecimal` costs in `response.usage[:cost]`, just like streaming responses. GPT-6 Luna keeps its normal generation pricing in `model.pricing`; its Decisions rates are available through `model.pricing_for(:decisions)` (`$0.01` cache read and `$0.125` cache write per million tokens). The estimates use these base rates; they do not include regional/processing premiums or unspecified long-context multipliers. Jev's catalog context window represents its default per-request limit; it also imposes a 32k per-question limit.

Custom definitions may set `api_pricing: { decisions: { input: "0.1", output: "0" } }` when API-specific rates differ from the default `pricing:`. `pricing_for` falls back to the default for APIs without an override.

- `PredicateQuestion` returns a `PredicateAnswer` with a probability from 0 to 1. Jev and Clef call this question type `noul`; the adapter translates it.
- `ChoiceQuestion` takes at least two named criteria and returns a `ChoiceAnswer` with a string `choice`, string-keyed `probabilities`, and optional `confidence`.
- `ScoreQuestion` takes 2–10 ordered descriptions. Its `ScoreAnswer` contains a probability-weighted `score`, integer-keyed `probabilities` and `legend`, and optional `confidence`. Level indices start at zero.
- `response.answers` is a dynamically named Ruby `Data` record, so answers have real accessors such as `response.answers.team`. Field bindings are immutable; nested answer objects are not deep-frozen. Use explicit hash conversion (`response.answers.to_h.fetch(:"support-team")`) for dynamic lookups or names that are inconvenient as method calls. `response.answers.to_h` returns a symbol-keyed hash, and `response.to_h` serializes answers to plain nested hashes.
- Question names are not checked against a reserved-name list. A name such as `to_h` can shadow an existing method; avoiding such collisions is the caller's responsibility. Choice values remain strings.
- Response mapping trusts provider semantics: probabilities, confidence, scores, choices, and returned question sets are not checked against mathematical constraints or the request. Values are typed and normalized without renormalizing distributions. Mapping still rejects unsupported answer shapes/types and normalized-key collisions that would silently discard data. Live tests check probability sums, expected choices, and score ranges.
- OpenAI can return a `RefusalAnswer` (`type == "refusal"`) for an individual question. Check the answer type before accessing fields when refusals are possible.
- Models must support the `decisions` catalog capability. Custom models can be added with `LlmGateway.models.register(provider: ..., id: ..., capabilities: { decisions: true })`.

Decisions are non-streaming and separate from Responses/Chat Completions adapters. This initial portable API accepts **text messages, text instructions, and text criteria only**; it does not convert provider-specific image/JSON/conversation input formats. OpenAI supports up to 400 questions per request. Proxy transport currently supports streaming adapters only, not Decisions.

Upstream documentation: [Jev API](https://docs.typesafe.ai/api), [score semantics](https://docs.typesafe.ai/primitives/score), [Cloudflare Clef](https://developers.cloudflare.com/workers-ai/models/clef/), [OpenAI Decisions](https://developers.openai.com/api/docs/guides/decisions).

### Live decision tests

`test/integration/live/decisions_test.rb` exercises predicate, choice, score, usage, and costs for Clef, Clef Flash, OpenAI Decisions, and Jev. Normal runs replay recorded VCR fixtures:

```bash
bundle exec ruby -Itest test/integration/live/decisions_test.rb
```

To make real API calls and refresh the recordings (incurs provider charges):

```bash
LLM_GATEWAY_LIVE_RECORD=1 bundle exec ruby -Itest test/integration/live/decisions_test.rb
```

The tests load `.env` through the existing test helper. Cloudflare needs `CLOUDFLARE_ACCOUNT_ID` and either `CLOUDFLARE_API_TOKEN` or `CLOUDFLARE_AI_API_KEY`; OpenAI needs `OPENAI_API_KEY`; Jev needs `TYPESAFE_API_KEY`. Providers without credentials and recordings skip. Recorded fixtures redact bearer tokens and the Cloudflare account ID, and replay without live credentials.

## Stream Options

In a transcript, `{ role: "agent", content: "Keep replies short." }` is an alias for a `developer` message. The adapter sends it as `developer` or applies its usual fallback to `user`, without changing the original transcript.

Pass options to `stream` as keyword arguments alongside `tools:` and `system:`:

```ruby
result = adapter.stream(
  transcript,
  system: "You are concise.",
  reasoning: "high",
  cache_key: "conversation-123",
  cache_retention: "short",
  max_completion_tokens: 2_000
)
```

Options are split into two groups:

1. **Managed cross-provider options**: normalized by `llm_gateway` and mapped to each provider API when supported.
2. **Provider-specific options**: passed through only when that provider/API pair explicitly allows them.

Unknown provider-specific options raise `ArgumentError` with the valid option list for that provider/API pair.

### Managed cross-provider options

| Option | Accepted values | What it means | Provider mapping notes |
|--------|-----------------|---------------|------------------------|
| `reasoning` | `"none"`, `"low"`, `"medium"`, `"high"`, `"xhigh"` | Request provider reasoning/thinking effort. | Anthropic maps to `thinking` token budgets. OpenAI Responses maps to `reasoning`. OpenAI Chat Completions maps to `reasoning_effort`. Groq maps to `reasoning_effort` and `reasoning_format: "parsed"`; Groq accepts `"default"`, `"low"`, `"medium"`, `"high"` and does not accept `"xhigh"`. |
| `cache_key` | String | Stable prompt/session cache key. | OpenAI Chat Completions and OpenAI Responses map this to `prompt_cache_key`. |
| `cache_retention` | `"short"`, `"long"`, `"none"` | Requested cache retention policy for `cache_key`. | OpenAI maps `"short"` to `"in_memory"`, `"long"` to `"24h"`, and `"none"` removes prompt-cache fields. If `cache_key` is set without retention, OpenAI defaults to `"short"`. |
| `max_completion_tokens` | Integer | Maximum generated tokens using gateway naming. | Anthropic maps to `max_tokens`; OpenAI Responses maps to `max_output_tokens`; OpenAI/Groq Chat Completions use `max_completion_tokens`. OpenAI Codex currently removes token limit parameters before sending. |
| `response_format` | String or Hash, provider-dependent | Requested final response shape, e.g. text or JSON. | OpenAI Chat Completions and Groq pass this as `response_format`; OpenAI Responses maps it under `text.format`; Anthropic maps JSON-ish formats to `output_config`. |

### Provider-specific options

Provider-specific options are maintained as explicit allowlists in the option mapper source. Use the mapper link to see the current allowed Ruby option keys and the provider documentation link for upstream meanings and values.

| Adapter ID | Provider/API pair | Option mapper source | Provider API documentation |
|--------------|-------------------|----------------------|----------------------------|
| `anthropic-messages` | Anthropic Messages Create | [`lib/llm_gateway/adapters/anthropic_option_mapper.rb`](lib/llm_gateway/adapters/anthropic_option_mapper.rb) | [Anthropic Messages API](https://platform.claude.com/docs/en/api/messages/create.md) |
| `openai-completions` | OpenAI Chat Completions Create | [`lib/llm_gateway/adapters/openai/chat_completions/option_mapper.rb`](lib/llm_gateway/adapters/openai/chat_completions/option_mapper.rb) | [OpenAI Chat Completions API](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create/index.md) |
| `openai-responses` | OpenAI Responses Create | [`lib/llm_gateway/adapters/openai/responses/option_mapper.rb`](lib/llm_gateway/adapters/openai/responses/option_mapper.rb) | [OpenAI Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create/index.md) |
| `openai-codex` | OpenAI Codex Responses-compatible endpoint | [`lib/llm_gateway/adapters/openai_codex/option_mapper.rb`](lib/llm_gateway/adapters/openai_codex/option_mapper.rb) | [OpenAI Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create/index.md) |
| `groq-completions` | Groq Chat Completions Create | [`lib/llm_gateway/adapters/groq/option_mapper.rb`](lib/llm_gateway/adapters/groq/option_mapper.rb) | [Groq Chat API](https://console.groq.com/docs/api-reference.md#chat-create) |

Common provider-native options you may pass directly when allowed include OpenAI `prompt_cache_key` / `prompt_cache_retention` and Groq `reasoning_effort` / `reasoning_format`. Prefer the managed options above when you want portable behavior across providers.

### Building adapters

Prefer public adapter definitions so application code does not depend on string IDs or know which client class an adapter needs:

```ruby
LlmGateway::Adapters::OpenAI::Responses.build(api_key: ENV.fetch("OPENAI_API_KEY"))
LlmGateway::Adapters::OpenAI::ChatCompletions.build(api_key: ENV.fetch("OPENAI_API_KEY"))
LlmGateway::Adapters::Anthropic::Messages.build(api_key: ENV.fetch("ANTHROPIC_API_KEY"))
LlmGateway::Adapters::Groq::ChatCompletions.build(api_key: ENV.fetch("GROQ_API_KEY"))
LlmGateway::Adapters::OpenAICodex::Responses.build(api_key: oauth_token)
```

Adapter implementation classes provide the lower-level typed API when needed:

```ruby
adapter_class = LlmGateway::Adapters::OpenAI::ResponsesAdapter
adapter_class.build(api_key: ENV.fetch("OPENAI_API_KEY"))
```

Runtime adapter identity is the implementation class itself. Stable string names exist only in the proxy wire protocol, where `LlmGateway::Proxy::Protocol` maps them to allowlisted adapter classes.

## Quick Start: Streaming (all events)

```ruby
require "llm_gateway"
require "json"

# Select the API by its public definition and supply only transport/auth config.
adapter = LlmGateway::Adapters::OpenAI::Responses.build(
  api_key: ENV.fetch("OPENAI_API_KEY")
)
tools = [
  {
    name: "get_time",
    description: "Get the current time",
    input_schema: {
      type: "object",
      properties: {
        timezone: { type: "string", description: "Optional timezone, e.g. America/New_York" }
      }
    }
  }
]

transcript = [
  { role: "user", content: "What time is it? Think briefly, then call get_time." }
]

streamed_tool_args = Hash.new { |h, k| h[k] = +"" }

response = adapter.stream(transcript, tools: tools, model: LlmGateway.models.fetch("openai/gpt-5.4"), reasoning: "high") do |event|
  case event.type
  # AssistantStreamMessageEvent
  when :message_start
    puts "\n[message_start] #{event.delta.inspect}"
  when :message_delta
    puts "\n[message_delta] #{event.delta.inspect} usage=#{event.usage.inspect}"
  when :message_end
    puts "\n[message_end] final_id=#{event.message.id} stop_reason=#{event.message.stop_reason}"

  # Text events
  when :text_start
    puts "\n[text_start] index=#{event.content_index}"
    print event.delta unless event.delta.empty?
  when :text_delta
    print event.delta
  when :text_end
    puts "\n[text_end] index=#{event.content_index}"

  # Tool-call events
  when :tool_start
    puts "\n[tool_start] id=#{event.id} name=#{event.name} type=#{event.tool_type} index=#{event.content_index}"
  when :tool_delta
    streamed_tool_args[event.content_index] << event.delta
    print event.delta
  when :tool_end
    puts "\n[tool_end] index=#{event.content_index}"
    begin
      puts "tool args: #{JSON.parse(streamed_tool_args[event.content_index])}"
    rescue JSON::ParserError
      puts "tool args (partial/raw): #{streamed_tool_args[event.content_index]}"
    end

  # Reasoning events
  when :reasoning_start
    puts "\n[reasoning_start] sig=#{event.respond_to?(:signature) ? event.signature : ""}"
    print event.delta
  when :reasoning_delta
    print event.delta
  when :reasoning_end
    puts "\n[reasoning_end]"

  end
end

# Final AssistantMessage (assembled from the stream)
puts "\n\n=== Final assistant message ==="
puts "id: #{response.id}"
puts "model: #{response.model}"
puts "provider/api: #{response.provider}/#{response.api}"
puts "role: #{response.role}"
puts "timestamp: #{response.timestamp}" # Unix milliseconds
puts "stop_reason: #{response.stop_reason}"
puts "error_message: #{response.error_message.inspect}" if response.error_message
puts "usage: #{response.usage.inspect}"

response.content.each do |block|
  case block.type
  when "text"
    puts "text: #{block.text}"
  when "reasoning"
    puts "reasoning: #{block.reasoning}"
    puts "signature: #{block.signature}" if block.respond_to?(:signature) && block.signature
  when "tool_use"
    puts "tool_use: #{block.name}(#{block.input.inspect}) id=#{block.id}"
  end
end
```

Stream callback event families:
- `AssistantStreamMessageEvent`: `:message_start`, `:message_delta`
- `AssistantStreamMessageEndEvent`: `:message_end` with the final `event.message`
- `AssistantStreamEvent` (and subclasses):
  - Text: `:text_start`, `:text_delta`, `:text_end`
  - Tool call: `:tool_start`, `:tool_delta`, `:tool_end`
  - Tool result: `:tool_result_start`, `:tool_result_delta`, `:tool_result_end` (emitted by some provider-hosted/server tools)
  - Reasoning: `:reasoning_start`, `:reasoning_delta`, `:reasoning_end`

Non-final stream events expose `event.partial`, a `PartialAssistantMessage` snapshot accumulated so far. The final `:message_end` event exposes the complete `AssistantMessage` as `event.message` instead.

End events include helpers for the finalized current content block:
- `event.content` for `:text_end`, `:reasoning_end`, and `:tool_end`
- `event.text` for `:text_end`
- `event.reasoning` for `:reasoning_end`
- `event.tool_call` / `event.tool` for `:tool_end`

Usage counters are normalized as `:input`, `:cache_write`, `:cache_read`, `:output`, and `:total`. `:total` is the sum of all input-side buckets plus output. `usage[:raw]` contains the original provider usage/token payload. `usage[:cost]` is a USD breakdown (`:input`, `:cache_write`, `:cache_read`, `:output`, `:total`) when the requested model is priced in the built-in catalog; it is `nil` for unknown or unpriced models.

### Model catalog

Adapters require a provider-level model definition. Fetch by qualified reference or with keywords (recommended when an ID contains `/`):

```ruby
model = LlmGateway.models.fetch("openai/gpt-5.5")
groq_model = LlmGateway.models.fetch(provider: "groq", id: "openai/gpt-oss-120b")

model.supports?(:text_generation) # true, false, or nil when unknown
model.supports?(:tool_calling)
model.supports_reasoning?           # true, false, or nil when unknown
model.reasoning_options             # canonical UI symbols, e.g. [:default, :low, :medium, :high, :max]
model.reasoning_control_for(:high)  # internal effort, budget, or toggle control
model.supports_input?(:image)
model.supports_output?(:text)

LlmGateway::Adapters::OpenAI::ResponsesAdapter.supports_model?(model)
LlmGateway::Adapters::OpenAI::ResponsesAdapter.provider_model_key(model)
```

The built-in catalog includes all models returned by models.dev. `reasoning_options` is a canonical, UI-safe projection of the model's controls; `reasoning_controls` retains raw catalog/provider control metadata for adapter mapping. Capabilities are metadata rather than local request validation; unsupported model/API, tool, modality, and reasoning combinations are currently left for the provider API to reject.

Applications can register models released between catalog regenerations or models from custom providers. Duplicate provider/model IDs are rejected unless replacement is explicit:

```ruby
LlmGateway.models.register(
  provider: "custom-provider",
  id: "new-model",
  input_modalities: [:text],
  output_modalities: [:text],
  capabilities: {
    text_generation: true,
    tool_calling: nil,
    structured_output: false,
    reasoning: false
  },
  pricing: { input: "1.25", output: "5.00" }
)

LlmGateway.models.register(updated_definition, replace: true)
```

A definition is unique by provider/model ID and can be shared by multiple adapters. Adapter classes own model support and provider model-key behavior; the default supports catalog models from the adapter's provider and sends the catalog model ID unchanged. Adapter/API aliases such as `openai-responses/gpt-5.5` are not model references. Run `rake models:generate` to refresh the bundled catalog.

### Stream API without handling events (final result only)

If you only care about the final `AssistantMessage`, call `stream` without a block:

```ruby
require "llm_gateway"

adapter = LlmGateway::Adapters::OpenAI::Responses.build(
  api_key: ENV.fetch("OPENAI_API_KEY")
)

result = adapter.stream("Write one short sentence about Ruby.", model: LlmGateway.models.fetch("openai/gpt-5.4"))

puts result.role         # "assistant"
puts result.timestamp    # Unix milliseconds
puts result.stop_reason  # "stop" (usually)
puts result.usage.inspect

text = result.content
  .select { |block| block.type == "text" }
  .map(&:text)
  .join

puts text
```

## Prompt classes

`LlmGateway::Prompt` wraps a reusable prompt, adapter/model defaults, callbacks, optional tools, and prompt-cache options around the `stream` API.

```ruby
class AddTool < LlmGateway::Tool
  name "add"
  description "Adds two numbers"
  input_schema(type: "object")
  cache true # optional: mark the tool definition as cacheable where supported

  def execute(input, tool_use_id:)
    tool_result(input[:left] + input[:right], tool_use_id: tool_use_id)
  end
end

class MathPrompt < LlmGateway::Prompt
  self.adapter = LlmGateway::Adapters::OpenAI::Responses.build(
    api_key: ENV.fetch("OPENAI_API_KEY")
  )
  self.model = LlmGateway.models.fetch("openai/gpt-5.4")

  TOOLS = [AddTool].freeze

  def prompt
    "What is 2 + 3? Use the add tool."
  end

  def system_prompt
    "You are a careful math assistant."
  end
end

response = MathPrompt.new(
  cache_key: "math-prompt-v1",
  cache_retention: "short"
).run

puts response.role # "assistant"
puts response.content.select { |block| block.type == "text" }.map(&:text).join
```

How `Prompt` works now:

- `prompt` is evaluated once per `run`.
- `run(adapter:, model:, reasoning:, **options)` calls `stream` and returns the final normalized `AssistantMessage` after any tool calls complete.
- `stream(input = prompt, adapter:, model:, reasoning:, **options, &block)` forwards to the adapter and returns the normalized `AssistantMessage`.
- Tools are declared as tool classes in a `TOOLS` constant. `run` automatically executes returned `tool_use` blocks, appends `tool_result` messages, and loops until no tool calls remain.
- `LlmGateway::Tool#execute(input, tool_use_id:)` should return a `LlmGateway::Agents::Event::ToolCallResult` or a descendant; use the inherited `tool_result(content, tool_use_id: tool_use_id)` helper for the common case. The original tool call id is passed into `execute` so custom tools can construct their own result object and decide what is serialized into sessions.
- Override the protected `execute_tool_requests(requests:, assistant_message:, session_event:)` hook to wrap tool execution with setup/teardown, result post-processing, or wrapper-message customization; call `yield requests` to let the harness/prompt execute tools normally, then return a `LlmGateway::Agents::Event::ToolResultMessage`. A `Harness` receives the persisted assistant event as `session_event:`; a `Prompt` receives `nil`. The default serializes as `{ role: "user", content: tool_results.map(&:to_h) }`.
- `system_prompt`, `tools`, `model`, `reasoning`, `cache_key`, and `cache_retention` are forwarded as stream options.
- `cache_retention` can also enable provider cache control for prompt-owned system/tool blocks where supported, and `Tool.cache true` marks a tool definition with `cache_control`.
- `before_execute` callbacks receive the resolved input. `after_execute` callbacks receive the final `AssistantMessage`.
- The old `extract_response` and `parse_response` hooks are no longer called; inspect, parse, or transform the returned `AssistantMessage` after `run`.

## Migration guides

- [0.10.0 migration guide](docs/migration_guide_0.10.0.md) — build adapters directly, pass catalog model definitions, and update `Prompt`, `Harness`, and proxy setup.
- [0.9.0 migration guide](docs/migration_guide_0.9.0.md) — update custom tools to return `ToolCallResult`, migrate harness queue behavior, and update tool-result event consumers.
- [0.7.0 migration guide](docs/migration_guide_0.7.0.md) — update `Prompt` subclasses for normalized `AssistantMessage` return values, automatic tool loops, `TOOLS`, and removed response hooks.
- [0.6.0 migration guide](docs/migration_guide_0.6.0.md) — move `model_key` to per-request `model:`, update provider keys, update `Prompt` usage, and migrate stream event/usage changes.
- [Migrating from `chat` to `stream`](docs/migration-guide.md) — use `stream` without a block when you only need the final response.

## Tools

### Defining Tools

```ruby
weather_tool = {
  name: "get_weather",
  description: "Get current weather for a location",
  input_schema: {
    type: "object",
    properties: {
      location: { type: "string", description: "City name or coordinates" },
      units: {
        type: "string",
        enum: ["celsius", "fahrenheit"],
        default: "celsius"
      }
    },
    required: ["location"]
  }
}
```

### Handling Tool Calls

Use `stream` without a block, inspect returned `tool_use` blocks, execute tools, append `tool_result`, then continue:

```ruby
require "llm_gateway"
require "json"

adapter = LlmGateway::Adapters::OpenAI::Responses.build(
  api_key: ENV.fetch("OPENAI_API_KEY")
)
weather_tool = {
  name: "get_weather",
  description: "Get current weather for a location",
  input_schema: {
    type: "object",
    properties: {
      location: { type: "string" },
      units: { type: "string", enum: ["celsius", "fahrenheit"], default: "celsius" }
    },
    required: ["location"]
  }
}

def execute_weather_api(args)
  # Replace with real API call
  {
    location: args[:location] || args["location"],
    units: args[:units] || args["units"] || "celsius",
    temperature: 14,
    condition: "Cloudy"
  }
end

transcript = [
  { role: "user", content: "What is the weather in London?" }
]

# 1) First model pass (stream API, no event block)
response = adapter.stream(transcript, tools: [weather_tool], model: LlmGateway.models.fetch("openai/gpt-5.4"))
transcript << response.to_h

# 2) Execute tool calls returned by the model
response.content.each do |block|
  next unless block.type == "tool_use"

  tool_result = execute_weather_api(block.input)

  transcript << {
    role: "developer",
    content: [
      {
        type: "tool_result",
        tool_use_id: block.id,
        content: JSON.generate(tool_result)
      }
    ]
  }
end

# 3) Continue the conversation after tool execution
if response.content.any? { |b| b.type == "tool_use" }
  final_response = adapter.stream(transcript, tools: [weather_tool], model: LlmGateway.models.fetch("openai/gpt-5.4"))

  final_text = final_response.content
    .select { |b| b.type == "text" }
    .map(&:text)
    .join

  puts final_text
end
```

Notes:
- Tool calls are returned as `ToolCall` blocks with `type: "tool_use"`, `id`, `name`, and `input`.
- Tool results are sent back in the transcript as `{ type: "tool_result", tool_use_id:, content: }` blocks.
- When using `LlmGateway::Tool`, the tool call id is passed to `execute` as `tool_use_id:`. Return `ToolCallResult` directly, or return a descendant if you need custom fields/serialization behavior for session persistence.
- `Prompt`/`Harness` subclasses can override `execute_tool_requests(requests:, assistant_message:, session_event:)` to wrap tool execution, then call `yield requests` for the default execution path and return a `ToolResultMessage` that wraps those tool result blocks.
- For multimodal-capable models, `tool_result` content can include image blocks when supported by the provider/model.

### Server Tool Use

Some providers offer provider-hosted tools, such as OpenAI Responses code interpreter or Anthropic code execution. Pass these tools in the provider's native shape; `llm_gateway` preserves them and normalizes server tool activity in streams and final messages.

```ruby
openai_code_interpreter = {
  type: "code_interpreter",
  container: { type: "auto", memory_limit: "1g" }
}

anthropic_code_execution = {
  type: "code_execution_20250825",
  name: "code_execution"
}

adapter = LlmGateway::Adapters::OpenAI::Responses.build(
  api_key: ENV.fetch("OPENAI_API_KEY")
)
model = LlmGateway.models.fetch("openai/gpt-5.4")
tools = [openai_code_interpreter]

# For Anthropic, build Adapters::Anthropic::Messages, fetch an Anthropic model,
# and use [anthropic_code_execution] instead.
response = adapter.stream("Create a chart from this CSV and save it as PNG.", model: model, tools: tools) do |event|
  case event.type
  when :tool_start
    puts "server tool: #{event.name}" if event.tool_type == "server_tool_use"
  when :tool_delta
    print event.delta # streamed code/input JSON when the provider exposes it
  when :tool_result_start, :tool_result_delta
    print event.delta # provider-hosted result metadata/content when available
  end
end

response.content.each do |block|
  case block.type
  when "server_tool_use"
    puts "server tool #{block.name} input=#{block.input.inspect} id=#{block.id}"
  when "server_tool_result"
    puts "server tool result for #{block.tool_use_id}: #{block.content.inspect}"
  end
end
```

Cross-provider server tool handoffs are best-effort:

- Same provider/API replay keeps `server_tool_use` / `server_tool_result` blocks when possible.
- Cross-provider replay converts server tool uses into normal `tool_use` blocks and server tool results into `tool_result` blocks.
- `llm_gateway` does not translate server tool names between providers. Supply the target provider's server tool definition on the follow-up request.
- Some providers require the same server tool to be selected in `tools:` when replaying prior server tool activity.

## Agents

`LlmGateway::Agents::Harness` wraps the streaming API in a stateful conversation loop. It stores session history, executes `LlmGateway::Tool` classes automatically when the model emits tool calls, appends `tool_result` messages, repeats model turns until there are no more tool calls, supports queued user messages while a turn is running, and compacts older session context when needed.

```ruby
require "llm_gateway"
require "json"

class WeatherTool < LlmGateway::Tool
  name "get_weather"
  description "Get current weather for a location"
  input_schema(
    type: "object",
    properties: {
      location: { type: "string" }
    },
    required: ["location"]
  )

  def execute(input, tool_use_id:)
    location = input[:location] || input["location"]

    tool_result(
      JSON.generate(
        location: location,
        temperature: 14,
        condition: "Cloudy"
      ),
      tool_use_id: tool_use_id
    )
  end
end

class WeatherHarness < LlmGateway::Agents::Harness
  TOOLS = [WeatherTool]

  def system_prompt
    "You are a concise weather assistant. Use tools when useful."
  end
end

adapter = LlmGateway::Adapters::OpenAI::Responses.build(
  api_key: ENV.fetch("OPENAI_API_KEY")
)

session = LlmGateway::Agents::InMemorySessionManager.new("weather-session")
session.change_model(LlmGateway.models.fetch("openai/gpt-5.4"))
session.change_reasoning("high")
harness = WeatherHarness.new(session, adapter: adapter)

harness.prompt_message(
  role: "user",
  content: [ { type: "text", text: "What is the weather in London?" } ]
) do |event|
  case event.type
  when :agent_start
    puts "Agent started"
  when :turn_start
    puts "Turn started"
  when :message_update
    # Streaming provider events are wrapped on message update events.
    stream_event = event.stream_event
    print stream_event.delta if stream_event.respond_to?(:delta)
  when :tool_execution_start
    puts "\nExecuting #{event.parameters[:name]}"
  when :tool_execution_end
    puts "\nTool result: #{event.result.content}"
  when :agent_end
    puts "\nAgent finished"
  end
end

puts harness.transcript.inspect
```

Harness behavior:

- `prompt_message(message)` accepts an LLM-shaped message hash, records it in the session, streams the provider response, records the final assistant message, executes any returned tool calls from the harness class's `TOOLS` constant, records a user `tool_result` message, and continues until no tool calls remain.
- Harnesses receive an already-built adapter and never construct one or read global client configuration.
- Pass optional `cache_key:` and `cache_retention:` values to the Harness constructor; they are forwarded on every model request and can be changed through the inherited accessors.
- Initialize the session with `session.change_model(definition)` and optional `session.change_reasoning(level)`. Set them later with `harness.model = definition` / `harness.reasoning = level`; changes are recorded as session events.
- Use `harness.change_adapter(adapter)` for another compatible adapter. Changing providers requires `harness.change_adapter(adapter, model: definition)`.
- `harness.transcript` (also aliased as `prompt`) returns the current model input: the latest compaction summary, if any, followed by active messages.
- `harness.run` continues from the current session state without adding a new user message. `harness.continue` requires an idle agent; it marks the agent busy, drains queued `:steer` messages and then queued `:follow_up` messages, runs, and marks the agent idle when finished. `prompt_message`/`steer_message`/`follow_up_message` enqueue the new user message; if the agent is idle, they then call `continue`, so existing queued messages in that queue stay ahead of the new message.

### Agent events

When a block is passed to `prompt_message`, `run`, or `continue`, the harness emits typed events:

- `:agent_start`
- `:turn_start`
- `:message_start`
- `:message_update` with `event.stream_event` containing the normalized streaming event from the provider
- `:message_end` with `event.message`
- `:tool_execution_start` with `event.parameters` (`id`, `type`, `name`, `input`)
- `:tool_execution_end` with `event.parameters` and `event.result` (`LlmGateway::Agents::Event::ToolCallResult`, or a descendant returned by the tool)
- `:turn_end` with `event.message` and `event.tool_results` (`LlmGateway::Agents::Event::ToolCallResult` objects, or descendants returned by tools)
- `:agent_end`

### Session managers and persistence

- `LlmGateway::Agents::InMemorySessionManager.new(session_id = nil)` keeps session events in memory for the lifetime of the process.
- `LlmGateway::Agents::FileSessionManager.new(file_name = nil, session_id: nil, session_start: nil, session_dir: nil)` persists session events as JSONL. If `file_name` is omitted, files are created under `LLM_GATEWAY_SESSION_DIR` or `~/.llm_gateway/sessions`.
- File sessions load existing JSONL sessions and append new events to the same file.
- Session event types include `session`, `message`, `model_change`, `reasoning_change`, and `compaction`. Queued messages are kept in memory and are persisted only when drained into the active conversation.

### Queues, steering, and follow-ups

Calls made while a harness is already processing are queued instead of recursively starting another run.

- `prompt_message(message)` queues to the harness's default queue while busy. The default is `:follow_up`.
- `steer_message(message)` and `follow_up_message(message)` enqueue to their matching queue. When idle, they also start `continue` after enqueueing.
- `:steer` messages are drained before the next model request in the current run.
- `:follow_up` messages run after the current turn finishes and after any tool-call loop has completed.
- Queued messages drain as `:all` by default. Set `harness.queue_drain_mode = :one_at_a_time` to drain one FIFO message at a time.
- Set `harness.default_queue_mode = :steer` or `:follow_up` to change where busy `prompt_message` calls are queued.

### Compaction

Before starting a new user message and before draining queued follow-up work, the harness checks whether compaction is needed. It compacts when either:

- the latest recorded message usage exceeds `LlmGateway::Agents::Harness::COMPACTION_TOKEN_THRESHOLD`, or
- the latest assistant message is older than `LlmGateway::Agents::Harness::COMPACTION_IDLE_THRESHOLD_SECONDS`.

Compaction calls the harness adapter with the session's current model definition, stores the returned assistant message as a `compaction` event, and builds future model input as the compaction summary plus messages recorded after that compaction.

### Built-in agent tools

The agent harness can use any `LlmGateway::Tool` subclass in its `TOOLS` constant. The library also provides optional coding-oriented tools. Require the ones you want and include them in your harness:

```ruby
require "llm_gateway/agents/tools/read_tool"
require "llm_gateway/agents/tools/bash_tool"
require "llm_gateway/agents/tools/edit_tool"
require "llm_gateway/agents/tools/write_tool"

class CodingHarness < LlmGateway::Agents::Harness
  TOOLS = [ReadTool, BashTool, EditTool, WriteTool]
end
```

- `ReadTool` (`read`) reads text files and supported images (`jpg`, `png`, `gif`, `webp`). Text output is truncated to 2,000 lines or 50KB from the start; use `offset`/`limit` to continue through large files.
- `BashTool` (`bash`) runs a command in the current working directory, combines stdout/stderr, supports an optional timeout, truncates long output to the last 2,000 lines or 50KB, and saves full truncated output to a temp file.
- `EditTool` (`edit`) edits one file with one or more exact `edits[].oldText` → `edits[].newText` replacements. Each `oldText` must be unique in the original file and edits must not overlap.
- `WriteTool` (`write`) creates parent directories as needed and writes or overwrites a file.

## Image Input

Send images by including an `image` content block in a user message.

```ruby
require "llm_gateway"
require "base64"

adapter = LlmGateway::Adapters::OpenAI::Responses.build(
  api_key: ENV.fetch("OPENAI_API_KEY")
)
image_b64 = Base64.strict_encode64(File.binread("./chart.png"))

message = [
  {
    role: "user",
    content: [
      { type: "text", text: "What do you see in this image?" },
      { type: "image", data: image_b64, media_type: "image/png" }
    ]
  }
]

result = adapter.stream(message, model: LlmGateway.models.fetch("openai/gpt-5.4")) # stream API, no event block

text = result.content
  .select { |b| b.type == "text" }
  .map(&:text)
  .join

puts text
```

Tip: use a model/provider combination that supports vision input.

## Thinking / Reasoning

You can request higher-effort reasoning by passing `reasoning:` to `stream`.

```ruby
require "llm_gateway"

adapter = LlmGateway::Adapters::OpenAI::Responses.build(
  api_key: ENV.fetch("OPENAI_API_KEY")
)

result = adapter.stream(
  "Think step by step and then compute 482 * 17.",
  model: LlmGateway.models.fetch("openai/gpt-5.4"),
  reasoning: "high"
)

puts "stop_reason: #{result.stop_reason}"
puts "usage: #{result.usage.inspect}" # normalized keys: :input, :cache_write, :cache_read, :output, :total, :raw, :cost

result.content.each do |block|
  case block.type
  when "reasoning"
    puts "[reasoning] #{block.reasoning}"
    puts "[signature] #{block.signature}" if block.respond_to?(:signature) && block.signature
  when "text"
    puts "[text] #{block.text}"
  end
end
```

### Streaming Thinking Content

If you want incremental thinking/reasoning tokens as they arrive, pass a block to `stream` and handle reasoning events:

```ruby
reasoning_text = +""

result = adapter.stream("Solve 99 * 99 with brief reasoning.", model: LlmGateway.models.fetch("openai/gpt-5.4"), reasoning: "high") do |event|
  case event.type
  when :reasoning_start
    print "\n[thinking start]\n"
    reasoning_text << event.delta
  when :reasoning_delta
    reasoning_text << event.delta
    print event.delta
  when :reasoning_end
    print "\n[thinking end]\n"
  end
end

puts "\nCollected reasoning chars: #{reasoning_text.length}"
puts "Final stop_reason: #{result.stop_reason}"
```

### How reasoning values are mapped

`llm_gateway` normalizes provider-specific reasoning/thinking output into shared structures:

- Stream events:
  - `:reasoning_start/:reasoning_delta/:reasoning_end`
- Final content block:
  - `ReasoningContent` with `type: "reasoning"`
  - fields: `reasoning` and optional `signature`
- Usage accounting:
  - normalized in `result.usage` when provided by the upstream API
  - keys are `:input`, `:cache_write`, `:cache_read`, `:output`, `:total`, and `:raw`

In practice this means you can:
- listen to `:reasoning_*` stream event variants, and
- always read final reasoning text from `result.content` blocks where `block.type == "reasoning"`.

Notes:
- Reasoning output appears as `ReasoningContent` blocks with `type: "reasoning"`.
- Some providers/models expose explicit reasoning content; others may only reflect reasoning effort in usage fields.
- In streamed callbacks, reasoning events are emitted as `:reasoning_*` variants.

## Cross-Provider Handoffs

Internally, `llm_gateway` handles handoffs by normalizing message history into a provider-agnostic shape, then remapping that shape to the target provider API on each request.

What happens under the hood on `stream`:

1. **Normalize input**
   - String input is converted to a user message.
   - `system` is normalized into system message objects.
   - Prior assistant turns (including `response.to_h`) are treated as structured transcript entries.

2. **Map into canonical gateway format**
   - Provider-specific differences (content block names, tool-call shapes, reasoning/thinking variants) are unified into shared structs.

3. **Sanitize for target provider/model**
   - Before sending, messages are sanitized for the destination provider/API/model.
   - Unsupported or provider-specific fields are adjusted/translated where possible.

4. **Map to outbound provider payload**
   - The adapter input mapper converts canonical messages/tools/options into the exact wire format expected by the selected provider endpoint.

5. **Map response back to canonical output**
   - Stream chunks are mapped into normalized stream events.
   - Final output is accumulated into a normalized `AssistantMessage` (`id`, `model`, `timestamp` as Unix milliseconds, `usage`, `stop_reason`, `content`, etc.).

Why this matters:
- A transcript produced by one provider can be reused with another provider without manually rewriting message structure.
- Tool calls/reasoning/text are exposed through a consistent API even when upstream event formats differ.
- Your app can keep one conversation state format while switching providers for cost, latency, capability, or reliability reasons.

## Proxy

Use `LlmGateway::Proxy` to stream through a remote `LlmGateway::Proxy::Server`. Select the target with an adapter definition (not a provider string), and pass the target adapter's credentials in `target_config`:

```ruby
proxy = LlmGateway::Proxy.build(
  url: "https://gateway.example.com",
  api_key: ENV["PROXY_API_KEY"], # optional proxy authorization
  adapter: LlmGateway::Adapters::OpenAI::Responses,
  target_config: { api_key: ENV.fetch("OPENAI_API_KEY") }
)

response = proxy.stream(
  "Hello",
  model: LlmGateway.models.fetch("openai/gpt-5.4")
)
```

The proxy wire protocol allowlists the built-in adapter definitions. A proxy request must include a catalog model; its provider must be supported by the selected target adapter.

## Context Serialization

`llm_gateway` contexts are plain Ruby hashes/arrays, so they can be serialized to JSON and restored later.

```ruby
require "llm_gateway"
require "json"

adapter = LlmGateway::Adapters::OpenAI::Responses.build(
  api_key: ENV.fetch("OPENAI_API_KEY")
)
# Build context (transcript)
transcript = [
  { role: "user", content: "Plan a 3-day trip to Tokyo." }
]

# Run one turn and persist assistant output
first = adapter.stream(transcript, model: LlmGateway.models.fetch("openai/gpt-5.4"))
transcript << first.to_h

# Serialize (store in DB/file/cache)
json_context = JSON.generate(transcript)

# ...later / elsewhere...
restored_transcript = JSON.parse(json_context)

# Continue conversation from restored context
restored_transcript << { role: "user", content: "Now make it budget-friendly." }
second = adapter.stream(restored_transcript, model: LlmGateway.models.fetch("openai/gpt-5.4"))

puts second.content.select { |b| b.type == "text" }.map(&:text).join
```

What to persist:
- full transcript array (including assistant messages from `response.to_h`)
- any tool result messages you appended
- optional app metadata (user id, conversation id, timestamps) alongside the transcript

Tip: if you serialize to JSON, keys become strings on parse; `llm_gateway` accepts standard hash input and normalizes internally.

### Message metadata

Input messages may include app-owned metadata, for example a `details` hash used for trace IDs, database IDs, UI state, or other per-message decorations:

```ruby
transcript = [
  {
    role: "user",
    content: "Hello",
    details: { trace_id: "msg-123", ui_thread_id: "thread-456" }
  }
]

adapter.stream(transcript, model: LlmGateway.models.fetch("openai/gpt-5.4"))
```

`llm_gateway` preserves this as part of your local transcript shape, but strips `details` before sending user or assistant messages to provider APIs. This lets applications keep message metadata next to the message without leaking unsupported fields to OpenAI, Anthropic, Groq, or Codex request payloads.

## OAuth

Use OAuth-capable providers (for example `openai-codex` and `anthropic-messages`) by supplying an `access_token` when building the adapter.

### Get initial tokens (Codex / OpenAI OAuth)

```ruby
require "llm_gateway"

flow = LlmGateway::Clients::OpenAI::OAuthFlow.new

# 1) Start flow (generate auth URL + PKCE verifier + state)
start = flow.start
puts "Open in browser: #{start[:authorization_url]}"

# 2) After user auth, paste redirect URL (or raw code)
# Example: http://localhost:1455/auth/callback?code=...&state=...
print "Paste callback URL or code: "
input = STDIN.gets&.strip

# 3) Exchange for initial tokens
tokens = flow.exchange_code(input, start[:code_verifier], expected_state: start[:state])

puts tokens
# => {
#   access_token: "...",
#   refresh_token: "...",
#   expires_at: <Time>,
#   account_id: "..."
# }
```

### Get initial tokens (Anthropic OAuth)

```ruby
require "llm_gateway"

flow = LlmGateway::Clients::ClaudeCode::OAuthFlow.new

# 1) Start flow (auth URL + PKCE verifier + state)
start = flow.start
puts "Open in browser: #{start[:authorization_url]}"

# 2) After user auth, paste callback URL (or code)
# Example callback contains ?code=...&state=...
print "Paste callback URL or code: "
input = STDIN.gets&.strip

# 3) Exchange for initial tokens
tokens = flow.exchange_code(input, start[:code_verifier], state: start[:state])

puts tokens
# => {
#   access_token: "...",
#   refresh_token: "...",
#   expires_at: <Time>
# }
```

### Get a refresh token

### Exchange refresh token for access token

Use the built-in token managers in this repo. `on_token_refresh` block will be called when the refresh token is updated and should be persisted.

OpenAI Codex OAuth:

```ruby
require "llm_gateway"

manager = LlmGateway::Clients::OpenAI::TokenManager.new(
  refresh_token: stored_refresh_token,
  access_token: stored_access_token,   # optional
  expires_at: stored_expires_at         # optional
)

manager.on_token_refresh = lambda do |new_access_token, new_refresh_token, new_expires_at|
  # Persist updated credentials in your DB/secrets store
end

manager.ensure_valid_token
current_access_token = manager.access_token
```

OpenAI refresh failures raise `LlmGateway::Errors::OAuthRefreshError` with a safe
message and structured `status`, `code`, and `reason` fields. `reason` is
`:rejected`, `:invalid_response`, or `:transport`; `status` is nil for transport
failures, and `code` is the provider's short OAuth error identifier when available.
For example, `code == "invalid_grant"` indicates that reauthorization is required.
Response bodies and error descriptions are not included in the exception.

Refresh requests are not automatically retried: a lost response may mean the
provider already rotated the refresh token. Serialize refresh and persistence
for each stored grant (for example, with a database lock), and persist tokens in
`on_token_refresh` before using the returned credential. Failed refreshes leave
manager state unchanged and do not invoke the callback. Callback exceptions
propagate unchanged.

Anthropic OAuth:

```ruby
require "llm_gateway"

manager = LlmGateway::Clients::ClaudeCode::TokenManager.new(
  refresh_token: stored_refresh_token,
  access_token: stored_access_token,    # optional
  expires_at: stored_expires_at,        # optional
  client_id: ENV.fetch("ANTHROPIC_CLIENT_ID"),
  client_secret: ENV["ANTHROPIC_CLIENT_SECRET"] # optional depending on app setup
)

manager.on_token_refresh = lambda do |new_access_token, new_refresh_token, new_expires_at|
  # Persist updated credentials
end

current_access_token = manager.access_token
```

### Pass access token in provider requests

Build the provider with the current access token:

```ruby
adapter = LlmGateway::Adapters::OpenAICodex::Responses.build(
  api_key: current_access_token
)

result = adapter.stream("Hello from OAuth auth", model: LlmGateway.models.fetch("openai/gpt-5.4"))
puts result.content.select { |b| b.type == "text" }.map(&:text).join
```

If your app refreshes tokens in the background, rebuild the adapter (or recreate client state) with the newest `access_token` before subsequent calls.

### Codex rate-limit reset metadata

OpenAI Codex usage-limit responses include reset information on `LlmGateway::Errors::RateLimitError`:

```ruby
begin
  adapter.stream("Hello from OAuth auth", model: LlmGateway.models.fetch("openai/gpt-5.4"))
rescue LlmGateway::Errors::RateLimitError => e
  puts e.message                 # "The usage limit has been reached"
  puts e.reset_after_seconds     # primary reset window, when available
  puts e.reset_at                # Time for the primary reset, when available
  puts e.rate_limit_info.inspect # full parsed Codex headers/body metadata
end
```

### Token refresh responsibility

#### Library’s role (llm_gateway)

- Provides token manager helpers.
- Detects expiry from expires_at.
- Refreshes access token when asked (ensure_valid_token / refresh methods).
- Returns updated token values and triggers on_token_refresh callback after successful refresh.
- Uses whatever access token you pass into provider requests.

#### User/app’s role

- Persist tokens securely (DB/secrets store).
- Store and pass access_token, refresh_token, expires_at into the token manager.
- Implement on_token_refresh to save updated credentials.
- Decide refresh/retry policy at app level (e.g., retry failed request after refresh when appropriate).
- Rebuild client/provider state with latest access token for future calls.

In short: library executes refresh mechanics; your app owns token lifecycle persistence and operational policy.

## Contributing

### Recording VCR cassettes

Live integration tests use VCR cassettes stored under `test/fixtures/vcr_cassettes`. To record a new cassette, run the target test with real provider credentials available in your environment or `.env`:

```bash
bundle exec ruby -Itest test/integration/live/stream_test.rb
```

Cassette names are derived from the test file and test name, with VCR sanitizing path segments such as `stream_test.rb` to `stream_test_rb`.

For OAuth-backed providers (`anthropic-messages`, `openai-codex`), the live test helper only loads real OAuth credentials while the cassette is being recorded. Once the cassette exists, replay uses placeholder tokens/account IDs so the test suite can run without local OAuth state. API-key providers still require the relevant API key when recording. Sensitive authorization headers and selected response headers are redacted before cassettes are written.

Some tests pass `redact_request_body: true` to `with_vcr_adapter`; those cassettes match on method and URI only and replace large request bodies with `"<huge prompt body redacted>"`.
