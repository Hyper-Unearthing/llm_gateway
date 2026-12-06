# frozen_string_literal: true

require_relative "../test_helper"

class OpenAIResponsesStreamMapperTest < Minitest::Test
  def setup
    LlmGateway::Proxy::Protocol.load_adapter("openai-codex")
    @mapper = LlmGateway::Adapters::OpenAI::Responses::StreamMapper.new(provider: "openai", api: "responses")
    @response = { id: "resp_test", model: "gpt-test", created_at: 1 }
    @events = []
    map("response.created", response: @response)
  end

  def test_recovers_text_from_the_done_event_without_deltas
    map("response.content_part.added", part: { type: "output_text", text: "" }, output_index: 1, content_index: 0)
    map("response.output_text.done", text: "Summary", output_index: 1, content_index: 0)
    assert_equal [ "Summary" ], text_deltas

    complete({ type: "reasoning" }, message(text("Summary")))

    assert_equal [ "Summary" ], text_deltas
    assert_equal [ "Summary" ], @mapper.result.content.map(&:text)
    assert_equal "stop", @mapper.result.stop_reason
  end

  def test_recovers_text_from_final_response_when_the_part_never_streamed
    complete(message(text("Summary")), message(text("Summary")))

    assert_equal [ "Summary", "Summary" ], @mapper.result.content.map(&:text)
    assert_equal [ "Summary", "Summary" ], text_deltas
  end

  def test_recovers_only_the_unstreamed_suffix_across_repeated_snapshots
    part = text("Reported result")
    map("response.output_text.delta", delta: "Reported ", output_index: 0, content_index: 0)
    map("response.content_part.done", part:, output_index: 0, content_index: 0)
    map("response.output_item.done", item: message(part), output_index: 0)
    complete(message(part))

    assert_equal [ "Reported ", "result" ], text_deltas
    assert_equal [ "Reported result" ], @mapper.result.content.map(&:text)
    assert_equal "Reported result", @events.find { |event| event.type == :text_end }.text
  end

  def test_recovers_text_from_the_output_item_snapshot
    part = text("Snapshot")
    map("response.output_item.done", item: message(part), output_index: 0)
    assert_equal [ "Snapshot" ], text_deltas

    complete(message(part))

    assert_equal [ "Snapshot" ], text_deltas
    assert_equal [ "Snapshot" ], @mapper.result.content.map(&:text)
  end

  def test_marks_refusal_stream_events_without_turning_them_into_answer_text
    map("response.refusal.done", refusal: "I cannot assist")
    complete

    assert_empty @mapper.result.content
    assert_empty text_deltas
    assert_equal "refusal", @mapper.result.stop_reason
  end

  def test_marks_refusal_from_final_content_and_preserves_other_text
    complete(message(text("Preamble"), { type: "refusal", refusal: "I cannot assist" }))

    assert_equal [ "Preamble" ], @mapper.result.content.map(&:text)
    assert_equal "refusal", @mapper.result.stop_reason
  end

  def test_empty_success_is_not_a_refusal
    complete({ type: "reasoning" })

    assert_empty @mapper.result.content
    assert_equal "stop", @mapper.result.stop_reason
    assert_equal 14, @mapper.result.usage.fetch(:output)
  end

  private

  def map(event, **data)
    @mapper.map({ event:, data: }) { |mapped| @events << mapped }
  end

  def complete(*output)
    map("response.completed", response: @response.merge(output:, usage: { input_tokens: 100, output_tokens: 14 }))
  end

  def text(value)
    { type: "output_text", text: value }
  end

  def message(*content)
    { type: "message", role: "assistant", content: }
  end

  def text_deltas
    @events.select { |event| event.type == :text_delta }.map(&:delta)
  end
end
