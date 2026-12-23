# frozen_string_literal: true

module LlmGateway
  module SSEStream
    DONE = "[DONE]"
    RESPONSES = "response.completed"
    MESSAGES = "message_stop"

    module_function

    def read(response, terminal)
      buffer = +""
      response.read_body do |chunk|
        buffer << chunk
        while (separator = /\r?\n\r?\n/.match(buffer))
          raw_event = buffer.slice!(0, separator.end(0))
          event_type = nil
          data_lines = []

          raw_event.each_line do |line|
            line = line.chomp
            if line.start_with?("event:")
              event_type = line.sub(/^event:\s*/, "")
            elsif line.start_with?("data:")
              data_lines << line.sub(/^data:\s*/, "")
            end
          end

          next if data_lines.empty?

          data_str = data_lines.join("\n")
          if data_str == DONE
            return DONE if terminal == DONE

            next
          end

          data = begin
            JSON.parse(data_str).deep_symbolize_keys
          rescue JSON::ParserError
            { raw: data_str }
          end

          event_type ||= data[:type]
          check_error!(event_type, data)
          yield({ event: event_type, data: data })
          return terminal if event_type == terminal && terminal != DONE
        end
      end

      raise Errors::APIConnectionError, "Stream ended before #{terminal}"
    end

    def check_error!(event, data)
      if event == "response.incomplete"
        reason = data.dig(:response, :incomplete_details, :reason) || "unknown"
        raise Errors::APIStatusError.new("Incomplete response: #{reason}", reason)
      end

      return unless event == "error" || event == "response.failed" || data[:error] || data[:type] == "error"

      payload = data.dig(:response, :error) || data[:error]
      error = payload.is_a?(Hash) ? payload : data
      message = error[:message] || error["message"] || "Stream error"
      code = error[:code] || error["code"] || error[:type] || error["type"]

      if Errors.context_overflow_message?(message)
        raise Errors::PromptTooLong.new(message, code)
      end
      if %w[server_is_overloaded overloaded_error].include?(code.to_s)
        raise Errors::OverloadError.new(message, code)
      end

      raise Errors::APIStatusError.new(message, code)
    end
  end
end
