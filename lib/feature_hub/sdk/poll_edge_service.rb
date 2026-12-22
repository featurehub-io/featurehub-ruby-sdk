# frozen_string_literal: true

require "faraday"
require "faraday/net_http"
require "faraday/gzip"
require "json"
require "monitor"
require "concurrent-ruby"

module FeatureHub
  module Sdk
    # uses a periodic polling mechanism to get updates
    class PollingEdgeService < EdgeService
      attr_reader :api_keys, :edge_url, :interval, :stopped, :etag, :cancel, :sha_context

      def initialize(repository, api_keys, edge_url, interval, logger = nil)
        super(repository, api_keys, edge_url, logger)

        @interval = interval

        @task = nil
        @cancel = false
        @context = nil
        @etag = nil
        @stopped = false
        @sha_context = nil
        # the context, and the ETag and features that belong to it, change together
        @context_lock = Monitor.new

        generate_url
      end

      # abstract
      def poll
        @cancel = false
        poll_with_interval
      end

      def update_interval(interval)
        @interval = interval
        if @task.nil?
          poll
        else
          @task.execution_interval = interval
        end
      end

      def context_change(new_header)
        @context_lock.synchronize do
          return if new_header == @context

          # the ETag is of the features for the old context
          @etag = nil
          @context = new_header
          @sha_context = ContextHeader.context_sha(@context)
        end

        if active
          get_updates
        else
          poll
        end
      end

      def close
        cancel_task
      end

      def active
        !@task.nil?
      end

      private

      def poll_with_interval
        return if @cancel || !@task.nil? || @stopped

        @logger&.debug("starting polling for #{determine_request_url}")
        @task = Concurrent::TimerTask.new(execution_interval: @interval, run_now: false) do
          get_updates
        end

        get_updates

        @task&.execute # could have been shutdown
      end

      def cancel_task
        @cancel = true
        shutdown_task
      end

      def stopped_task
        @stopped = true
        shutdown_task
      end

      def shutdown_task
        return if @task.nil?

        @task.shutdown
        @task = nil
      end

      # rubocop:disable Naming/AccessorMethodName
      def get_updates
        context, etag, url = @context_lock.synchronize { [@context, @etag, determine_request_url] }
        headers = {
          accept: "application/json",
          "X-SDK": "Ruby",
          "X-SDK-Version": FeatureHub::Sdk::VERSION
        }

        headers["x-featurehub"] = context unless context.nil? || context.empty?
        headers["if-none-match"] = etag unless etag.nil?

        @logger&.debug("polling for #{url}")
        begin
          resp = @conn.get url, {}, headers
          case resp.status
          when 200
            success(resp, context)
          when 236
            success(resp, context)
            stopped_task
          when 400..499 # the key is not accepted, and asking again will not change that
            @repository.notify("failed", nil, "polling")
            @cancel = true
            stopped_task
            @logger&.error("featurehub: API key rejected with status #{resp.status}, stopping polling")
          when 503 # dacha busy
            @logger&.debug("featurehub: dacha is busy, trying again")
          else
            @logger&.debug("featurehub: unknown error #{resp.status}") if resp.status != 304
          end
        rescue StandardError => e
          # we can get timeout errors for transient network failures, this should not prevent the
          # next poll from happening however
          @logger&.error("featurehub: failed to connect or similar error #{e&.message}")
        end
      end

      # rubocop:enable Naming/AccessorMethodName

      def success(resp, context)
        features = features_of(JSON.parse(resp.body))
        @context_lock.synchronize do
          # the context changed while waiting, so another request is on its way for the new one
          return if context != @context

          @repository.notify("features", features, "polling")
          # only once the features are in use, or the server would keep replying that nothing has changed
          @etag = resp.headers["etag"]
        end
      end

      # The features of every environment (there is one for each API key) are together the full set
      def features_of(environments)
        raise "the response is not a list of environments" unless environments.is_a?(Array)

        environments.compact.flat_map do |environment|
          raise "the response has an invalid environment" unless environment.is_a?(Hash)

          features = environment["features"]
          features = [] if features.nil?
          raise "the response has an environment whose features are not a list" unless features.is_a?(Array)

          features
        end
      end

      def determine_request_url
        "#{@url}&contextSha=#{@sha_context || "0"}"
      end

      def generate_url
        api_key_cat = (@api_keys.map { |key| "apiKey=#{key}" } * "&")
        @url = "features?#{api_key_cat}"
        @timeout = ENV.fetch("FEATUREHUB_POLL_HTTP_TIMEOUT", "12").to_i
        @conn = Faraday.new(url: @edge_url) do |f|
          # support whatever compression is available from server
          f.request :gzip
          f.adapter :net_http
          f.options.timeout = @timeout
        end
      end
    end
  end
end
