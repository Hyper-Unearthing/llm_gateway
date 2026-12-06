# frozen_string_literal: true

require "test_helper"

class OpenaiCodexClientTest < Test
  test "streams a summary that only appears in the final response" do
    events = []
    response = replay_compaction { |event| events << event }

    assert_equal [ { type: "text", text: "Decision: use the blue design." } ], response.content.map(&:to_h)
    assert_equal "Decision: use the blue design.", events.select { |event| event.type == :text_delta }.map(&:delta).join
    assert_equal "stop", response.stop_reason
    assert_same response, events.last.message
  end

  test "returns a distinct refusal from a successful http stream" do
    events = []
    response = replay_compaction { |event| events << event }

    assert_equal "refusal", response.stop_reason
    assert_empty response.content
    refute events.any? { |event| event.type == :text_delta }
    assert_same response, events.last.message
  end

  private

  def replay_compaction(&block)
    adapter = LlmGateway::Proxy::Protocol.load_adapter("openai-codex").build(api_key: "vcr-replay-token")
    VCR.use_cassette(vcr_cassette_name, record: :none, match_requests_on: %i[method uri json_body]) do
      adapter.stream(
        [ { role: "user", content: "The user chose the blue design." } ],
        model: LlmGateway.models.fetch(provider: "openai", id: "gpt-6-astra"),
        system: "Write a plain-text summary.",
        tools: [],
        &block
      )
    end
  end
end
