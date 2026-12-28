# frozen_string_literal: true

require "json"
require_relative "shared_session_store"

module FeatureHub
  module Sdk
    # Optional configuration for RedisSessionStore.
    class RedisSessionStoreOptions
      attr_reader :prefix, :backoff_timeout, :retry_update_count, :refresh_timeout, :logger, :db

      def initialize(opts = nil)
        opts ||= {}
        @prefix = opts[:prefix] || "featurehub"
        @backoff_timeout = opts[:backoff_timeout] || 500
        @retry_update_count = opts[:retry_update_count] || 10
        @given_refresh_timeout = opts[:refresh_timeout]
        @refresh_timeout = @given_refresh_timeout || 300
        @logger = opts[:logger]
        @db = opts[:db] || 0
      end

      # In read-only mode this is how long a change takes to arrive, so the default is shorter
      def read_only_refresh_timeout
        @given_refresh_timeout || 5
      end
    end

    # Shares one copy of an environment's features between processes in Redis: each starts with the stored features,
    # and picks up what the others write even if its own connection to FeatureHub fails.
    #
    # There are two keys, always written together in a transaction that only commits if no other process has written:
    #   <prefix>_<environment id>      a JSON array of FeatureStates
    #   <prefix>_<environment id>_sha  their SHA, to see that they have changed without reading them
    # The format is specified in featurehub-sdk-docs specs/feature-store.yaml, redis_store. Redis Cluster is not
    # supported, as it may keep the two keys on different nodes.
    #
    # It only attaches with a client-evaluated API key: server-evaluated features belong to one context, so they
    # must not be shared.
    class RedisSessionStore < SharedSessionStore
      SOURCE = "redis-store"
      CLIENT_GEM = "redis"

      # @param connection_or_client [String, Redis] Redis URL or existing client
      # @param config [FeatureHubConfig] SDK config (provides repository, API key and environment_id)
      # @param opts [RedisSessionStoreOptions, Hash, nil] optional configuration
      def initialize(connection_or_client, config, opts = nil)
        super(connection_or_client, config,
              opts.is_a?(RedisSessionStoreOptions) ? opts : RedisSessionStoreOptions.new(opts))
      end

      private

      def open_client(connection, options)
        Redis.new(url: connection, db: options.db)
      rescue URI::Error, ArgumentError => e
        # it quotes the URL, which can have a password
        raise e.class, "[featurehubsdk] unable to connect to Redis: the URL, or an option, is not valid", cause: nil
      end

      def sha_key
        "#{base_key}_sha"
      end

      def read_changes
        sha = @client.get(sha_key)
        return if sha.nil? || sha == @last_sha

        # together, so that they belong together
        sha, json = @client.mget(sha_key, base_key)
        features = parse(json)
        [features, sha] if sha && features
      end

      # The block form of watch keeps other threads' commands off the connection until the transaction ends, and a
      # reconnection would forget the watch, so that is an error to retry instead.
      def exchange
        @client.without_reconnect do
          @client.watch(sha_key) do
            sha = @client.get(sha_key)
            features = yield(sha && parse(@client.get(base_key)), sha)

            if features.nil?
              @client.unwatch
              true
            else
              commit(features)
            end
          end
        end
      end

      # Returns false if the watched key has changed
      def commit(features)
        result = @client.multi do |transaction|
          transaction.set(base_key, features.to_json)
          transaction.set(sha_key, sha_of(features))
        end
        !result.nil?
      end
    end
  end
end
