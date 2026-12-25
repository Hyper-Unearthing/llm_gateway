# frozen_string_literal: true

require "test_helper"
require "socket"

class StreamTerminationTest < Test
  PAIRS = {
    "openai-codex" => [ "openai/gpt-5.4", :responses ],
    "openai-responses" => [ "openai/gpt-5.4", :responses ],
    "anthropic-messages" => [ "anthropic/claude-sonnet-4-6", :messages ],
    "openai-completions" => [ "openai/gpt-5.1", :chat ],
    "groq-completions" => [ "groq/openai/gpt-oss-120b", :chat ]
  }.freeze

  PAIRS.each do |name, (model, protocol)|
    %w[close keep-alive].each do |connection|
      [ false, true ].each do |hold_open|
        test "#{name} releases #{connection} socket on #{hold_open ? 'held' : 'normal'} body" do
          events = []
          with_stream(frames(protocol).join, hold_open:, connection:) do
            result = stream(name, model) { |event| events << event }
            assert_answer(result)
            assert_equal [ result.usage ], events.filter_map { |event| event.usage.presence if event.respond_to?(:usage) }
            assert_equal [ result ], events.select { |event| event.type == :message_end }.map(&:message)
          end
        end
      end
    end

    [ 1, 2 ].each do |count|
      test "#{name} rejects EOF after #{count} parts" do
        events = []
        with_stream(frames(protocol).take(count).join) do
          assert_raises(LlmGateway::Errors::APIConnectionError) do
            stream(name, model) { |event| events << event }
          end
        end
        refute_includes events.map(&:type), :message_end
      end
    end

    test "#{name} raw stream terminates without yielding control frames" do
      chunks = []
      with_stream(frames(protocol).join, hold_open: true) do
        adapter(name).raw_stream("hello", model: LlmGateway.models.fetch(model)) { |chunk| chunks << chunk }
      end
      refute_empty chunks
      assert chunks.all? { |chunk| chunk[:data].is_a?(Hash) && !chunk[:data].key?(:raw) }
    end

    test "#{name} raw stream rejects missing terminal" do
      with_stream(frames(protocol).take(2).join) do
        assert_raises(LlmGateway::Errors::APIConnectionError) do
          adapter(name).raw_stream("hello", model: LlmGateway.models.fetch(model)) { |_| }
        end
      end
    end

    test "#{name} proxy round trip preserves completion" do
      with_stream(frames(protocol).join, proxy: true, hold_open: true) do
        assert_answer stream(name, model, proxy: true)
      end
    end

    test "#{name} proxy cannot turn upstream EOF into success" do
      with_stream(frames(protocol).take(2).join, proxy: true) do
        assert_raises(LlmGateway::Errors::APIConnectionError) { stream(name, model, proxy: true) }
      end
    end

    next unless protocol == :chat

    test "#{name} accepts DONE without optional usage" do
      events = []
      with_stream(chat_text + chat_finish + "data: [DONE]\n\n") do
        message = stream(name, model) { |event| events << event }
        assert_equal "hello", message.content.first.text
        assert_equal "stop", message.stop_reason
        assert_empty message.usage[:raw]
        assert_equal 1, events.count { |event| event.type == :message_end }
        refute events.any? { |event| event.respond_to?(:usage) && !event.usage.empty? }
      end
    end

    test "#{name} does not hide errors after usage" do
      events = []
      body = frames(:chat).take(2).join + event("error", message: "late failure")
      with_stream(body, hold_open: true) do
        error = assert_raises(LlmGateway::Errors::APIStatusError) do
          stream(name, model) { |event| events << event }
        end
        assert_equal "late failure", error.message
      end
      refute_includes events.map(&:type), :message_end
    end
  end

  def test_done_cannot_replace_response_completed
    assert_raises(LlmGateway::Errors::APIConnectionError) { stream_codex(answer + "data: [DONE]\n\n") }
  end

  def test_nested_response_failure_through_proxy
    body = answer + event("response.failed", response: { error: { code: "server_is_overloaded", message: "busy" } })
    with_stream(body, proxy: true, hold_open: true) do
      error = assert_raises(LlmGateway::Errors::OverloadError) do
        stream("openai-codex", "openai/gpt-5.4", proxy: true)
      end
      assert_equal "busy", error.message
      assert_equal "server_is_overloaded", error.code
    end
  end

  def test_incomplete_is_a_provider_error_not_eof
    body = answer + event("response.incomplete", response: { incomplete_details: { reason: "max_output_tokens" } })
    error = assert_raises(LlmGateway::Errors::APIStatusError) { stream_codex(body, hold_open: true) }
    assert_equal "max_output_tokens", error.code
  end

  def test_tool_completion_is_not_message_completion
    tool = { id: "call_1", function: { name: "hello", arguments: "{}" } }
    choice = { delta: { tool_calls: [ tool ] }, finish_reason: "tool_calls" }
    body = data(id: "test", model: "gpt-5.1", choices: [ choice ])
    with_stream(body + chat_usage + "data: [DONE]\n\n", hold_open: true) do
      message = stream("openai-completions", "openai/gpt-5.1")
      assert_equal "tool_use", message.stop_reason
      assert_equal 7, message.usage[:total]
    end
  end

  def test_explicit_overload_remains_a_provider_error
    body = event("error", code: "server_is_overloaded", message: "Overloaded")
    assert_raises(LlmGateway::Errors::OverloadError) { stream_codex(body) }
  end

  def test_proxy_done_does_not_wait_for_http_end
    events = []
    with_stream("data: {\"choices\":[]}\n\ndata: [DONE]\n\n", hold_open: true) do
      proxy = LlmGateway::Proxy::Client.new(url: "http://127.0.0.1", adapter: LlmGateway::Adapters::OpenAI::ChatCompletionsAdapter)
      proxy.stream([]) { |event| events << event }
    end
    assert_equal [ { choices: [] } ], events.map { |event| event[:data] }
  end

  def test_chat_completions_done_does_not_wait_for_http_end
    events = []
    with_stream("data: {\"choices\":[]}\n\ndata: [DONE]\n\n", hold_open: true) do
      LlmGateway::Clients::OpenAI.new(api_key: "test").stream([]) { |event| events << event }
    end
    assert_equal [ { choices: [] } ], events.map { |event| event[:data] }
  end

  private

  def adapter(name, proxy: false)
    klass = LlmGateway::Proxy::Protocol.load_adapter(name)
    return klass.build(api_key: "test") unless proxy

    LlmGateway::Proxy::Adapter.build(url: "http://127.0.0.1", adapter: klass, target_config: { api_key: "test" })
  end

  def stream(name, model, proxy: false, &block)
    adapter(name, proxy:).stream("hello", model: LlmGateway.models.fetch(model), &block)
  end

  def frames(protocol)
    case protocol
    when :responses
      [ partial_answer, event("response.output_text.done", text: "hello"), completion ]
    when :messages
      [
        event("message_start", message: { id: "msg", model: "claude", role: "assistant", usage: { input_tokens: 5 } }) +
          event("content_block_start", content_block: { type: "text", text: "" }) +
          event("content_block_delta", delta: { type: "text_delta", text: "hello" }),
        event("content_block_stop") +
          event("message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 2 }),
        event("message_stop")
      ]
    when :chat
      [ chat_text, chat_finish + data(choices: []) + chat_usage, "data: [DONE]\n\n" ]
    end
  end

  def data(**payload)
    "data: #{JSON.generate(payload)}\n\n"
  end

  def chat_text
    data(id: "chat", model: "gpt", choices: [ { delta: { role: "assistant", content: "hello" } } ])
  end

  def chat_finish
    data(choices: [ { delta: {}, finish_reason: "stop" } ])
  end

  def chat_usage
    data(choices: [], usage: { prompt_tokens: 5, completion_tokens: 2 })
  end

  def assert_answer(message)
    assert_equal "hello", message.content.first.text
    assert_equal "stop", message.stop_reason
    assert_equal 7, message.usage[:total]
  end

  def stream_codex(body, hold_open: false)
    with_stream(body, hold_open:) do
      adapter = LlmGateway::Adapters::OpenAICodex::Responses.build(api_key: "test")
      adapter.stream("Say hello", model: LlmGateway.models.fetch("openai/gpt-5.4"))
    end
  end

  def event(type, **payload)
    "event: #{type}\ndata: #{JSON.generate(payload.merge(type:))}\n\n"
  end

  def partial_answer
    event("response.created", response: { id: "resp_test", model: "gpt-5.4" }) +
      event("response.content_part.added", part: { type: "output_text" }) +
      event("response.output_text.delta", delta: "hello")
  end

  def answer
    partial_answer + event("response.output_text.done", text: "hello")
  end

  def completion
    event("response.completed", response: {
      id: "resp_test",
      model: "gpt-5.4",
      status: "completed",
      usage: { input_tokens: 5, output_tokens: 2 }
    })
  end

  # Use real HTTP framing: an unterminated body must not be buffered by WebMock.
  # Redirect only the client socket to loopback, without credentials or TLS.
  def with_stream(body, hold_open: false, connection: "close", proxy: false)
    upstream = TCPServer.new("127.0.0.1", 0)
    downstream = TCPServer.new("127.0.0.1", 0) if proxy
    servers = [ downstream, upstream ].compact
    clients = servers.map do |server|
      http = WebMock::HttpLibAdapters::NetHttpAdapter::OriginalNetHTTP.new("127.0.0.1", server.addr[1], nil)
      http.read_timeout = 2
      http.stubs(:read_timeout=)
      http.stubs(:use_ssl=)
      http
    end
    Net::HTTP.expects(:new).times(clients.size).returns(*clients)

    workers = servers.map do |server|
      Thread.new do
        socket = server.accept
        headers = socket.gets("\r\n\r\n")
        request = socket.read(headers[/Content-Length: (\d+)/i, 1].to_i)
        socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: #{connection}\r\n\r\n")
        chunks = server == downstream ? proxy_body(request) : [ body ]
        begin
          chunks.each do |chunk|
            trailer = hold_open || server == downstream ? "" : "0\r\n\r\n"
            socket.write("#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n#{trailer}")
          end
        rescue LlmGateway::Errors::APIConnectionError
          # Simulate the rack server ending the HTTP body after upstream EOF.
          raise unless server == downstream
        end
        socket.write("0\r\n\r\n") if server == downstream && !hold_open
        begin
          socket.read
        rescue Errno::ECONNRESET
          # Closing with unread HTTP framing may reset rather than FIN.
          ""
        end
      ensure
        socket&.close
      end
    end
    result = yield
    workers.each do |worker|
      assert worker.join(2), "Peer socket was not released"
      assert_empty worker.value
    end
    result
  ensure
    workers&.each { |worker| worker.kill.join }
    servers&.each(&:close)
  end

  def proxy_body(request)
    status, _, body = LlmGateway::Proxy::Server.new.call(
      "REQUEST_METHOD" => "POST", "PATH_INFO" => "/agent/llm_proxy", "rack.input" => StringIO.new(request)
    )
    raise "Proxy returned #{status}" unless status == 200

    body
  end
end
