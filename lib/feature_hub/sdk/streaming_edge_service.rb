# frozen_string_literal: true

require "ld-eventsource"
require "json"

module FeatureHub
  module Sdk
    # provides a streaming service
    class StreamingEdgeService < FeatureHub::Sdk::EdgeService
      attr_reader :sse_client, :url, :stopped

      def initialize(repository, api_keys, edge_url, logger = nil, headers: {})
        super(repository, api_keys, edge_url, logger)

        @url = "#{edge_url}features/#{api_keys[0]}"
        @sse_client = nil
        @stopped = false
        @extra_headers = ExtraHeaders.clean(headers)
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

      # FeatureHub would evaluate the features without the context, and give the wrong values
      def check_context(header)
        return if header.nil? || header.empty?

        raise ArgumentError, "a server-evaluated API key cannot be given a context when streaming: use polling " \
                             "(use_polling_edge_service), or a client-evaluated key"
      end

      def context_change(new_header)
        check_context(new_header)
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

      def start_streaming
        @logger&.debug("streaming from #{@url}")
        settings = ConnectionSettings.new(@logger)
        options = settings.sse_options
        options[:headers] = @extra_headers unless @extra_headers.empty?
        backoff = settings.sse_backoff
        @sse_client = SSE::Client.new(@url, **options) do |client|
          use_backoff(client, backoff) if backoff
          client.on_event { |event| process_event(event) }
          client.on_error { |error| process_error(error) }
        end

        # the client runs in its own thread, so it can be told to stop before new() returns it
        close_connection if @stopped
      end

      # SSE::Client has no option for these
      def use_backoff(client, backoff)
        if client.instance_variable_defined?(:@backoff)
          client.instance_variable_set(:@backoff, backoff)
        else
          @logger&.warn("[featurehubsdk] this version of ld-eventsource ignores FEATUREHUB_SSE_MAX_RETRY_DELAY " \
                        "or FEATUREHUB_SSE_BACKOFF_MULTIPLIER")
        end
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
        # first, as listeners may ask for another connection
        stop
        @repository.notify("failure", nil, "streaming")
      end

      # The key alone means these are the last features there will be, whatever its value
      def process_config(json_data)
        return unless json_data.is_a?(Hash) && json_data.key?("edge.stale")

        stop
        @repository.mark_environment_stale
      end
    end
  end
end
