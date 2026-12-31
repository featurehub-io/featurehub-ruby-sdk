# frozen_string_literal: true

require "json"
require "logger"
require_relative "shared_session_store"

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
        @given_refresh_timeout = opts[:refresh_timeout]
        @refresh_timeout = @given_refresh_timeout || 300
        @logger = opts[:logger]
      end

      # In read-only mode this is how long a change takes to arrive, so the default is shorter
      def read_only_refresh_timeout
        @given_refresh_timeout || 5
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
    class MemcacheSessionStore < SharedSessionStore
      SOURCE = "memcache-store"
      CLIENT_GEM = "dalli"

      # Memcache's own rule: 1 to 250 bytes, without whitespace or control characters
      VALID_KEY = /\A[\x21-\x7e]{1,250}\z/
      NEVER_EXPIRE = 0
      # No serializer and no compression, whatever the client's defaults, so that any language can read the item
      PLAIN = { raw: true, compress: false }.freeze

      private_constant :VALID_KEY, :NEVER_EXPIRE, :PLAIN

      # @param connection_or_client [String, Dalli::Client] Memcache connection string or existing client
      # @param config [FeatureHubConfig] SDK config (provides repository, API key and environment_id)
      # @param opts [MemcacheSessionStoreOptions, Hash, nil] optional configuration
      def initialize(connection_or_client, config, opts = nil)
        super(connection_or_client, config,
              opts.is_a?(MemcacheSessionStoreOptions) ? opts : MemcacheSessionStoreOptions.new(opts))
      end

      private

      def open_client(connection, _options)
        # Its default logger writes errors to standard output with their text, and the account's name. The store logs
        # what kind of error it is. An application's own logger, or Rails', is left as it is.
        given = Dalli.instance_variable_get(:@logger) || Dalli.rails_logger
        Dalli.logger = Logger.new(nil) unless given
        Dalli::Client.new(connection, serializer: JSON)
      end

      def item_key
        "#{base_key}_features"
      end

      def key_problem
        "#{item_key.inspect} is not a valid memcache key" unless VALID_KEY.match?(item_key)
      end

      def permanent?(error)
        error.is_a?(Dalli::ValueOverMaxSize)
      end

      def read_changes
        features = parse(@client.get_cas(item_key).first)
        return if features.nil?

        sha = sha_of(features)
        [features, sha] unless sha == @last_sha
      end

      def exchange
        json, cas = @client.get_cas(item_key)
        stored = parse(json)
        features = yield(stored, stored && sha_of(stored))
        return true if features.nil?

        # a token of 0 would be an unconditional set
        if json.nil? || cas.zero?
          !!@client.add(item_key, features.to_json, NEVER_EXPIRE, PLAIN)
        else
          !!@client.set_cas(item_key, features.to_json, cas, NEVER_EXPIRE, PLAIN)
        end
      end
    end
  end
end
