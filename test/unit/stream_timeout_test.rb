# frozen_string_literal: true

require "test_helper"

class StreamTimeoutTest < Minitest::Test
  def test_provider_stream_timeout
    client = LlmGateway::Clients::OpenAI.new(api_key: "test")
    assert_stream_timeouts { client.stream_responses([]) }
  end

  def test_codex_stream_timeout
    client = LlmGateway::Clients::OpenAI.new(api_key: "test")
    assert_stream_timeouts { client.stream_codex([]) }
  end

  def test_proxy_stream_timeout
    proxy = LlmGateway::Proxy::Client.new(url: "https://example.test", adapter: LlmGateway::Adapters::OpenAICodex::ResponsesAdapter)
    assert_stream_timeouts { proxy.stream([]) }
  end

  private

  def assert_stream_timeouts
    http = Net::HTTP.new("example.test")
    http.expects(:request).raises(Net::ReadTimeout)
    Net::HTTP.expects(:new).returns(http)

    assert_raises(Net::ReadTimeout) { yield }
    assert_equal 10, http.open_timeout
    assert_equal 60, http.read_timeout
  end
end
