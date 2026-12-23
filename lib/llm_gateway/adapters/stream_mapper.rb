# frozen_string_literal: true

require_relative "normalized_stream_accumulator"
require_relative "../sse_stream"

module LlmGateway
  module Adapters
    class StreamMapper
      def initialize(provider:, api:, model_definition: nil)
        @provider = provider
        @api = api
        @model_definition = model_definition
      end

      def result
        accumulator.final_message
      end

      def finish(_terminal)
        result || raise(Errors::APIConnectionError, "Stream ended without a final message")
      end

      private

      attr_reader :provider, :api, :model_definition

      def accumulator
        @accumulator ||= LlmGateway::Adapters::NormalizedStreamAccumulator.new(provider:, api:, model_definition:)
      end

      def push_patches(patches, &block)
        patches.each do |patch|
          accumulator.push(patch, &block)
        end

        nil
      end
    end
  end
end
