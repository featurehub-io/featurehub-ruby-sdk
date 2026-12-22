# frozen_string_literal: true

require "digest"
require "json"
require "concurrent-ruby"
require_relative "raw_update_feature_listener"

module FeatureHub
  module Sdk
    # What RedisSessionStore and MemcacheSessionStore have in common: sharing one copy of an environment's features
    # between processes. Each starts with the stored features, and picks up what the others write even if its own
    # connection to FeatureHub fails. The behaviour is specified in featurehub-sdk-docs specs/feature-store.yaml.
    #
    # It only attaches with a client-evaluated API key: server-evaluated features belong to one context, so they
    # must not be shared.
    #
    # A subclass has a SOURCE and a CLIENT_GEM, and implements open_client, read_changes and exchange.
    class SharedSessionStore < RawUpdateFeatureListener
      # Attaches to the config's repository, loading any stored features before it returns. If it cannot attach it
      # logs why, and the SDK carries on without it.
      def initialize(connection_or_client, config, options)
        super()

        @repository = config.repository
        @environment_id = config.environment_id
        @prefix = options.prefix
        @backoff_timeout = options.backoff_timeout
        @retry_update_count = options.retry_update_count
        @logger = options.logger

        @last_sha = nil
        # What this process last read or wrote: a full set's missing features are judged against it
        @last_features = []
        # Every feature this process knows of, written or not, to restore a store that was emptied; nil until a full set
        @known_features = nil
        @mutex = Mutex.new
        @closing = Concurrent::Event.new
        @connected = false

        reason = refusal(config)
        if reason
          @logger&.error("[featurehubsdk] #{name} store not attached: #{reason}")
          return
        end

        @owns_client = connection_or_client.is_a?(String)
        @client = @owns_client ? open_client(connection_or_client, options) : connection_or_client
        @connected = true

        check_for_updates
        config.register_raw_update_listener(self)
        start_timer(options.refresh_timeout)
        @logger&.debug("[featurehubsdk] started #{name} store")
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
        @mutex.synchronize { @client.close } if @owns_client
      end

      private

      # A client for a connection string
      def open_client(_connection, _options)
        raise NotImplementedError
      end

      # The stored features and their SHA, or nil if there are none or this process has seen them
      def read_changes
        raise NotImplementedError
      end

      # Yields the stored features (nil if none, or unreadable) and their SHA. Writes the features the block returns,
      # if it returns any, unless another process has written since. Returns whether there is nothing left to do.
      def exchange
        raise NotImplementedError
      end

      # Why the keys cannot be used, if they cannot
      def key_problem; end

      # Whether there is no point in trying again
      def permanent?(_error)
        false
      end

      def name
        self.class::SOURCE.delete_suffix("-store")
      end

      def refusal(config)
        return "it needs an API key, which names the environment" if config.api_keys.empty?

        unless config.client_evaluated
          return "features of a server-evaluated API key belong to one context, and must not be shared"
        end

        key_problem || ("the #{self.class::CLIENT_GEM} gem is not available" unless client_gem_available?)
      end

      def client_gem_available?
        require self.class::CLIENT_GEM
        true
      rescue LoadError
        false
      end

      def base_key
        "#{@prefix}_#{@environment_id}"
      end

      def start_timer(refresh_timeout)
        @task = Concurrent::TimerTask.new(execution_interval: refresh_timeout, run_now: false) do
          check_for_updates
        end
        @task.execute
      end

      # Loads the stored features if they are not the ones this process last saw. If none are stored, changes nothing.
      def check_for_updates
        features = @mutex.synchronize do
          next unless connected?

          features, sha = read_changes
          remember(features, sha) if features
          features
        end
        return if features.nil?

        @logger&.debug("[featurehubsdk] loading #{features.size} feature(s) from #{name}")
        @repository.notify("features", features, self.class::SOURCE)
      rescue StandardError => e
        @logger&.error("[featurehubsdk] unable to read features from #{name}: #{e.message}")
      end

      # Runs one operation at a time, for updates from anywhere but this store
      def follow(source)
        return if source == self.class::SOURCE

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
            break if permanent?(e)
          end
          attempt += 1
        end

        attempts = error && permanent?(error) ? "" : " after #{@retry_update_count} attempts"
        @logger&.error("[featurehubsdk] failed to update #{name}#{attempts}#{": #{error.message}" if error}")
      end

      def attempt_write(incoming)
        features = nil
        done = exchange do |stored, stored_sha|
          # if nothing is stored, a lone feature must not be taken for the full set
          features = stored ? merge_features(without(stored, yield(stored)), incoming) : @known_features
          features unless stored && stored_sha == sha_of(features)
        end
        remember(features, sha_of(features)) if done && features
        done
      end

      def remember(features, sha)
        @last_sha = sha
        @last_features = features
        @known_features = features
      end

      def parse(json)
        return nil unless json.is_a?(String)

        features = JSON.parse(json.dup.force_encoding(Encoding::UTF_8))
        features if features.is_a?(Array) && features.all?(Hash)
      rescue JSON::ParserError
        nil
      end

      # Identifies the features by id and version, in id order (featurehub-protocol.yaml encoding.sha)
      def sha_of(features)
        parts = features.sort_by { |f| f["id"].to_s }.map { |f| "#{f["id"]}:#{version_of(f)}" }
        Digest::SHA256.hexdigest(parts.join("|"))
      end

      # The base features, with each update that is newer or not among them
      def merge_features(base, updates)
        result = base.dup
        updates.each do |update|
          idx = result.find_index { |f| f["id"] == update["id"] }
          if idx
            result[idx] = update if version_of(update) > version_of(result[idx])
          else
            result << update
          end
        end
        result
      end

      def version_of(feature)
        (feature["version"] || 0).to_i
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
    end
  end
end
