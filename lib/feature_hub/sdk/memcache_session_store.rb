# frozen_string_literal: true

require "json"
require "concurrent-ruby"
require_relative "session_store_helpers"

module FeatureHub
  module Sdk
    # Optional configuration for MemcacheSessionStore.
    class MemcacheSessionStoreOptions
      attr_reader :prefix, :backoff_timeout, :retry_update_count, :refresh_timeout, :logger

      def initialize(opts = nil)
        opts ||= {}
        @prefix = opts[:prefix] || "featurehub"
        @backoff_timeout = opts[:backoff_timeout] || 500
        @retry_update_count = opts[:retry_update_count] || 10
        @refresh_timeout = opts[:refresh_timeout] || 300
        @logger = opts[:logger]
      end
    end

    # Shares one copy of an environment's features between processes in Memcache: each starts with the stored
    # features, and picks up what the others write even if its own connection to FeatureHub fails.
    #
    # The features are one item, "<prefix>_<environment id>_features": a JSON array of FeatureStates, stored as plain
    # bytes so SDKs in other languages can share it. Memcache cannot change two items together, and may evict either
    # of them, so unlike the Redis store there is no separate SHA item. Every write is a compare-and-set of the whole
    # item. The format is specified in featurehub-sdk-docs specs/feature-store.yaml, memcache_store.
    #
    # It only attaches with a client-evaluated API key: server-evaluated features belong to one context, so they
    # must not be shared.
    class MemcacheSessionStore < RawUpdateFeatureListener
      include SessionStoreHelpers

      SOURCE = "memcache-store"

      # Memcache's own rule: 1 to 250 bytes, without whitespace or control characters
      VALID_KEY = /\A[\x21-\x7e]{1,250}\z/
      NEVER_EXPIRE = 0
      # No serializer and no compression, whatever the client's defaults, so that any language can read the item
      PLAIN = { raw: true, compress: false }.freeze

      private_constant :VALID_KEY, :NEVER_EXPIRE, :PLAIN

      # Attaches to the config's repository, loading any stored features before it returns. If it cannot attach it
      # logs why, and the SDK carries on without it.
      #
      # @param connection_or_client [String, Dalli::Client] Memcache connection string or existing client
      # @param config [FeatureHubConfig] SDK config (provides repository, API key and environment_id)
      # @param opts [MemcacheSessionStoreOptions, Hash, nil] optional configuration
      def initialize(connection_or_client, config, opts = nil)
        super()

        options = opts.is_a?(MemcacheSessionStoreOptions) ? opts : MemcacheSessionStoreOptions.new(opts)

        @repository = config.repository
        @environment_id = config.environment_id
        @prefix = options.prefix
        @backoff_timeout = options.backoff_timeout
        @retry_update_count = options.retry_update_count
        @logger = options.logger

        @last_sha = nil
        # What this process last read from or wrote to memcache: a full set's missing features are judged against it
        @last_features = []
        # Every feature this process knows of, written or not, to restore an evicted item; nil until a full set
        @known_features = nil
        @mutex = Mutex.new
        @closing = Concurrent::Event.new
        @connected = false

        reason = refusal(config)
        if reason
          @logger&.error("[featurehubsdk] memcache store not attached: #{reason}")
          return
        end

        @owns_client = connection_or_client.is_a?(String)
        @dalli = @owns_client ? Dalli::Client.new(connection_or_client, serializer: JSON) : connection_or_client
        @connected = true

        check_for_updates
        config.register_raw_update_listener(self)
        start_timer(options.refresh_timeout)
        @logger&.debug("[featurehubsdk] started memcache store")
      end

      # Whether the store attached, and has not been closed
      def connected?
        @connected && !@closing.set?
      end

      def process_updates(features, source)
        follow(source) do
          removed = ids_of(@last_features) - ids_of(features)
          @known_features = features

          write(features) { removed }
        end
      end

      def process_update(feature, source)
        follow(source) do
          @known_features &&= merge_features(@known_features, [feature])

          write([feature]) { [] }
        end
      end

      def delete_feature(feature, source)
        follow(source) do
          @known_features &&= without(@known_features, matching_ids(@known_features, feature))

          write([]) { |stored| matching_ids(stored, feature) }
        end
      end

      def close
        return unless connected?

        @closing.set # ends any wait before a retry
        @task&.shutdown
        @mutex.synchronize { @dalli.close } if @owns_client
      end

      private

      def refusal(config)
        return "it needs an API key, which names the environment" if config.api_keys.empty?

        unless config.client_evaluated
          return "features of a server-evaluated API key belong to one context, and must not be shared"
        end
        return "#{item_key.inspect} is not a valid memcache key" unless VALID_KEY.match?(item_key)

        "the dalli gem is not available" unless dalli_available?
      end

      def dalli_available?
        require "dalli"
        true
      rescue LoadError
        false
      end

      def item_key
        "#{features_key}_features"
      end

      def start_timer(refresh_timeout)
        @task = Concurrent::TimerTask.new(execution_interval: refresh_timeout, run_now: false) do
          check_for_updates
        end
        @task.execute
      end

      # Loads the stored features if they are not the ones this process last saw. A missing item changes nothing.
      def check_for_updates
        features = @mutex.synchronize do
          next unless connected?

          stored, = read
          next if stored.nil? || sha_of(stored) == @last_sha

          remember(stored)
          stored
        end
        return if features.nil?

        @logger&.debug("[featurehubsdk] loading #{features.size} feature(s) from memcache")
        @repository.notify("features", features, SOURCE)
      rescue StandardError => e
        @logger&.error("[featurehubsdk] unable to read features from memcache: #{e.message}")
      end

      # Runs one operation at a time, for updates from anywhere but this store
      def follow(source)
        return if source == SOURCE

        @mutex.synchronize { yield if connected? }
      end

      # Merges the incoming features into the stored ones, without those whose ids the block returns, given the
      # stored features. If another process writes in between, or there is an error, starts again from a new read.
      def write(incoming, &)
        error = nil
        attempt = 0
        while attempt < @retry_update_count
          return if attempt.positive? && @closing.wait(@backoff_timeout / 1000.0)

          begin
            return if attempt_write(incoming, &)
          rescue StandardError => e
            error = e
            break if too_large?(e)
          end
          attempt += 1
        end

        @logger&.error("[featurehubsdk] failed to update memcache #{failure(error)}")
      end

      # Returns true when there is nothing left to do, false if another process wrote in between
      def attempt_write(incoming)
        stored, cas = read
        features = stored ? merge_features(without(stored, yield(stored)), incoming) : @known_features
        # nothing is stored, and a lone feature must not be taken for the full set
        return true if features.nil?

        unless stored && sha_of(stored) == sha_of(features)
          json = features.to_json
          written = if cas.zero?
                      @dalli.add(item_key, json, NEVER_EXPIRE, PLAIN)
                    else
                      @dalli.set_cas(item_key, json, cas, NEVER_EXPIRE, PLAIN)
                    end
          return false unless written
        end

        remember(features)
        true
      end

      # The stored features, nil if there are none or they are unreadable, and the item's CAS token, 0 if no item
      def read
        json, cas = @dalli.get_cas(item_key)
        [parse(json), json.nil? ? 0 : cas]
      end

      def parse(json)
        return nil unless json.is_a?(String)

        features = JSON.parse(json.dup.force_encoding(Encoding::UTF_8))
        features if features.is_a?(Array) && features.all?(Hash)
      rescue JSON::ParserError
        nil
      end

      def remember(features)
        @last_sha = sha_of(features)
        @last_features = features
        @known_features = features
      end

      # The protocol's SHA is of the features in id order
      def sha_of(features)
        calculate_sha(features.sort_by { |f| f["id"].to_s })
      end

      def ids_of(features)
        features.map { |f| f["id"] }
      end

      def matching_ids(features, deleted)
        field = deleted["id"] ? "id" : "key"
        ids_of(features.select { |f| f[field] == deleted[field] })
      end

      def without(features, ids)
        features.reject { |f| ids.include?(f["id"]) }
      end

      def too_large?(error)
        error.is_a?(Dalli::ValueOverMaxSize)
      end

      def failure(error)
        return "as the features are too large for one item: #{error.message}" if too_large?(error)

        "after #{@retry_update_count} attempts#{": #{error.message}" if error}"
      end
    end
  end
end
