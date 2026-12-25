# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module LlmGateway
  module Proxy
    class Client
      attr_reader :url, :adapter_class, :target_config, :path

      def initialize(url:, adapter:, target_config: {}, api_key: nil, path: "/agent/llm_proxy", **_options)
        @url = url.to_s.sub(%r{/+\z}, "")
        @adapter_class = Protocol.adapter_class(adapter)
        @target_config = (target_config || {}).transform_keys(&:to_sym)
        @api_key = api_key
        @path = path.to_s.start_with?("/") ? path.to_s : "/#{path}"
      end

      def stream(messages, tools: nil, system: nil, **options, &block)
        uri = URI("#{url}#{path}")
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.read_timeout = BaseClient::STREAM_READ_TIMEOUT
        http.open_timeout = 10

        request = Net::HTTP::Post.new(uri)
        request["content-type"] = "application/json"
        request["accept"] = "text/event-stream"
        request["accept-encoding"] = "identity"
        request["authorization"] = "Bearer #{@api_key}" if @api_key
        request.body = {
          adapter: Protocol.dump_adapter(adapter_class),
          config: target_config,
          messages: messages,
          system: system,
          tools: tools,
          options: options
        }.to_json

        http.request(request) do |response|
          unless response.code.to_i == 200
            body = +""
            response.read_body { |chunk| body << chunk }
            raise Errors::APIStatusError.new("Proxy request failed with status #{response.code}: #{body}", nil)
          end

          return SSEStream.read(response, terminal, &block)
        end
      end

      private

      def terminal
        case Protocol.dump_adapter(adapter_class)
        when "openai-completions", "groq-completions" then SSEStream::DONE
        when "openai-responses", "openai-codex" then SSEStream::RESPONSES
        when "anthropic-messages" then SSEStream::MESSAGES
        end
      end
    end
  end
end
