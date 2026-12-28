# frozen_string_literal: true

require "ld-eventsource"
require "json"
require "logger"
require "monitor"
require "concurrent-ruby"

module FeatureHub
  module Sdk
    # provides a streaming service
    class StreamingEdgeService < FeatureHub::Sdk::EdgeService
      attr_reader :sse_client, :url, :stopped

      def initialize(repository, api_keys, edge_url, logger = nil, headers: {})
        super(repository, api_keys, edge_url, logger)

        host, edge_query = EdgeUrl.split(edge_url)
        @url = ["#{host}features/#{api_keys[0]}", edge_query].compact.join("?")
        @sse_client = nil
        @stopped = false
        @closed = false
        @context = nil
        # held to look at and change the client, but not to close it or notify the repository
        @client_lock = Monitor.new
        @extra_headers = ExtraHeaders.clean(headers)
      end

      def closed
        @sse_client.nil?
      end

      def carry_on(header)
        @context = header
      end

      def poll
        check_context(@context)
        @client_lock.synchronize { start_streaming unless @sse_client || @stopped || @closed }
      end

      def active
        !@sse_client.nil?
      end

      # For good, even if it was not streaming yet
      def close
        @client_lock.synchronize { @closed = true }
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
        @context = new_header
      end

      private

      def close_connection
        client, closed = @client_lock.synchronize do
          held = [@sse_client, @client_closed]
          @sse_client = nil
          held
        end
        return if client.nil?

        client.close
        closed.set
      end

      def stop
        @client_lock.synchronize { @stopped = true }
        close_connection
      end

      def start_streaming
        @logger&.debug("streaming from #{EdgeUrl.server(@url)}")
        settings = ConnectionSettings.new(@logger)
        # its own logger writes to standard output what the server says about an error; process_error logs instead
        options = { logger: Logger.new(nil), **settings.sse_options }
        options[:headers] = @extra_headers unless @extra_headers.empty?
        backoff = settings.sse_backoff
        closed = @client_closed = Concurrent::Event.new
        @sse_client = EdgeUrl.checked do
          SSE::Client.new(@url, **options) do |client|
            end_when_closed(client, closed)
            use_backoff(client, backoff)
            client.on_event { |event| process_event(event) }
            client.on_error { |error| process_error(error) }
          end
        end

        # it can be told to stop before new() returns it
        close_connection if @stopped
      end

      # SSE::Client leaves a connection open if it is closed while waiting to retry, as it looks at whether it is closed
      # before the wait and not after, or while connecting. This ends the wait, and closes what it has as it ends.
      def end_when_closed(client, closed)
        client.define_singleton_method(:sleep) do |seconds|
          # ends its loop
          raise StopIteration if closed.wait(seconds)
        end
        client.define_singleton_method(:run_stream) do
          super()
        ensure
          close_connection
        end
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
        # there may be another connection by now
        return if @closed

        case event.type.to_sym
        when :features
          notify_features(event.type, EdgeUrl.parse_json(event.data), "streaming", nil)
        when :feature, :delete_feature
          update(event.type, EdgeUrl.parse_json(event.data))
        when :failure
          fail_permanently("FeatureHub reported a failure")
        when :config
          process_config(EdgeUrl.parse_json(event.data))
        end
      end

      # An application's own repository need not know about connections
      def update(type, feature)
        return @repository.notify(type, feature, "streaming") unless @repository.respond_to?(:notify_for)

        notify_features(type, feature, "streaming", nil)
      end

      # A 4xx means the key is not accepted, and asking again will not change that. The client retries anything else.
      def process_error(error)
        return if @closed

        status = error.status if error.is_a?(SSE::Errors::HTTPStatusError)
        unless (400..499).cover?(status)
          problem = status ? "FeatureHub answered with status #{status}" : EdgeUrl.error_kind(error)
          @logger&.warn("[featurehubsdk] the stream failed and will be tried again: #{problem}")
          return
        end

        fail_permanently("API key rejected with status #{error.status}")
      end

      def fail_permanently(reason)
        @logger&.error("featurehub: #{reason}, stopping streaming")
        # first, as listeners may ask for another connection
        stop
        notify_failed("failure", "streaming")
      end

      # The key alone means these are the last features there will be, whatever its value
      def process_config(json_data)
        return unless json_data.is_a?(Hash) && json_data.key?("edge.stale")

        stop
        notify_stale
      end
    end
  end
end
