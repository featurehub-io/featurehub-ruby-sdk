# frozen_string_literal: true

require "ld-eventsource"
require "json"

module FeatureHub
  module Sdk
    # provides a streaming service
    class StreamingEdgeService < FeatureHub::Sdk::EdgeService
      attr_reader :sse_client, :url, :stopped

      def initialize(repository, api_keys, edge_url, logger = nil)
        super(repository, api_keys, edge_url, logger)

        @url = "#{edge_url}features/#{api_keys[0]}"
        @sse_client = nil
        @stopped = false
        @context = nil
      end

      def closed
        @sse_client.nil?
      end

      def poll
        start_streaming unless @sse_client || @stopped
      end

      def active
        !@sse_client.nil?
      end

      def close
        close_connection
      end

      private

      def close_connection
        client = @sse_client
        @sse_client = nil
        client&.close
      end

      def stop
        @stopped = true
        close_connection
      end

      def context_change(new_header)
        return if new_header == @context

        @context = new_header
        close
        poll
      end

      def start_streaming
        @logger&.debug("streaming from #{@url}")
        @sse_client = SSE::Client.new(@url) do |client|
          client.on_event { |event| process_event(event) }
          client.on_error { |error| process_error(error) }
        end

        # the client runs in its own thread, so it can be told to stop before new() returns it
        close_connection if @stopped
      end

      def process_event(event)
        case event.type.to_sym
        when :features, :feature, :delete_feature
          @repository.notify(event.type, JSON.parse(event.data), "streaming")
        when :failure
          fail_permanently("FeatureHub reported a failure")
        when :config
          process_config(JSON.parse(event.data))
        end
      end

      # A 4xx means the key is not accepted, and asking again will not change that. The client retries anything else.
      def process_error(error)
        return unless error.is_a?(SSE::Errors::HTTPStatusError) && (400..499).cover?(error.status)

        fail_permanently("API key rejected with status #{error.status}")
      end

      def fail_permanently(reason)
        @logger&.error("featurehub: #{reason}, stopping streaming")
        @repository.notify("failure", nil, "streaming")
        stop
      end

      # The key alone means these are the last features there will be, whatever its value
      def process_config(json_data)
        return unless json_data.is_a?(Hash) && json_data.key?("edge.stale")

        @logger&.warn("featurehub: the environment is stale, so its features will not be updated again")
        stop
      end
    end
  end
end
