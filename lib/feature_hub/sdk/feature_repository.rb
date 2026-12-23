# frozen_string_literal: true

require "concurrent-ruby"
require "monitor"

module FeatureHub
  module Sdk
    # the core implementation of a feature repository
    class FeatureHubRepository < InternalFeatureRepository
      # Updates from any other source are FeatureHub's
      YAML_SOURCES = %w[local-yaml local-yaml-store].freeze
      STORE_SOURCES = (%w[redis-store memcache-store] + YAML_SOURCES).freeze

      attr_reader :features

      def initialize(apply_features = nil, logger = nil)
        super()
        @strategy_matcher = apply_features || FeatureHub::Sdk::Impl::ApplyFeature.new
        @interceptors = []
        @raw_listeners = []
        # Updates are applied, and queued for the raw listeners, one at a time
        @update_lock = Monitor.new
        @revision = 0
        @feature_hub_set = false
        @deliveries = 0
        @features = {}
        @ready = false
        # the header of the context whose features these are; nil if no connection has given any
        @loaded_for = nil
        @logger = logger
        @connection_listeners = []
        @connection_events = []
      end

      def apply(strategies, key, feature_id, context)
        @strategy_matcher.apply(strategies, key, feature_id, context)
      end

      def notify(status, data, source = "unknown")
        @update_lock.synchronize { apply_update(status, data, source) }
        connection_event(:connection_failed) if %w[failed failure].include?(status.to_s)
      end

      # Whether FeatureHub has rejected the connection, so that there will be no more updates from it
      def connection_failed?
        @connection_events.include?(:connection_failed)
      end

      # Whether FeatureHub has said that it will not update this environment's features again
      def environment_stale?
        @connection_events.include?(:environment_stale)
      end

      def mark_environment_stale
        return unless connection_event(:environment_stale)

        @logger&.warn("[featurehubsdk] the environment is stale, so its features will not be updated again")
      end

      # Calls the listener with :connection_failed or :environment_stale when either happens, once for each connection,
      # or at once if it already has.
      def add_connection_listener(listener = nil, &block)
        listener ||= block
        raise ArgumentError, "a listener or a block is needed" unless listener.respond_to?(:call)

        past = @update_lock.synchronize do
          @connection_listeners += [listener]
          @connection_events
        end
        # a failure first, if there has been both
        past.sort.each { |event| tell(listener, event) }
        listener
      end

      # Called when there is a new connection, as what happened to the last one no longer applies
      def new_connection
        @update_lock.synchronize { @connection_events = [] }
      end

      # Called with the header of the context whose features the block gives to the repository. While they are being
      # replaced they are nobody's, so that a reader who asks after reading one is never given another context's.
      def load_for(header)
        @loaded_for = :changing
        yield
        @loaded_for = header
      end

      def loaded_for?(header)
        [nil, header].include?(@loaded_for)
      end

      # Identifies what the repository holds, once its raw update listeners have been given all of it; until then, nil
      def settled_revision
        @update_lock.synchronize { @revision if deliveries.zero? }
      end

      # The features held, if FeatureHub has sent a full set of them; otherwise nil
      def feature_hub_features
        @update_lock.synchronize { extract_feature_state if @feature_hub_set }
      end

      # Gives the repository a full set that was read while it had this revision. Returns false, having changed nothing,
      # if there has been an update since: that could be newer than the set.
      def notify_unless_changed(revision, features, source)
        @update_lock.synchronize do
          return false unless revision == @revision

          notify("features", features, source)
          true
        end
      end

      # Gives the repository a full set that is right whatever it holds, as from the only source there is
      def replace_features(features, source)
        @update_lock.synchronize { apply_update("features", features, source, only_source: true) }
      end

      def feature(key, attrs = nil)
        holder = @features[key.to_sym] || make_feature_holder(key.to_sym)
        return holder unless attrs

        ClientContext.new(self, attrs).feature(key)
      end

      def value(key, default_value = nil, attrs = nil)
        f = feature(key, attrs)
        f.present? ? f.value : default_value
      end

      def register_interceptor(interceptor)
        @interceptors.push(interceptor)
      end

      def register_raw_update_listener(listener)
        @raw_listeners.push(listener)
      end

      def find_interceptor(feature_key, feature_state = nil)
        @interceptors.each do |interceptor|
          matched, value = interceptor.intercepted_value(feature_key, self, feature_state)
          return [true, value] if matched
        end
        [false, nil]
      end

      def close
        @interceptors.each(&:close)
        @raw_listeners.each(&:close)
      end

      def ready?
        @ready
      end

      def not_ready!
        @ready = false
      end

      def extract_feature_state
        @features.values
                 .filter(&:exists?)
                 .map(&:feature_state)
      end

      private

      # Returns whether this is the first time. The listeners are not called while holding the lock, as they may wait
      # for something that needs it.
      def connection_event(event)
        listeners = @update_lock.synchronize do
          return false if @connection_events.include?(event)

          @connection_events += [event]
          @connection_listeners
        end
        listeners.each { |listener| tell(listener, event) }
        true
      end

      def tell(listener, event)
        listener.call(event)
      rescue StandardError => e
        @logger&.error("[featurehubsdk] a connection listener failed: #{e.message}")
      end

      def apply_update(status, data, source = "unknown", only_source: false)
        return unless status

        if %i[failed failure].include?(status.to_sym)
          @ready = false
          return
        end

        return if data.nil?

        @revision += 1
        case status.to_sym
        when :features
          unless data.is_a?(Array)
            @logger&.error("[featurehubsdk] ignored features from #{source} that are not a list")
            return
          end

          data = data.select { |feature| valid_feature?(feature, source) }
          update_features(data, only_source, !STORE_SOURCES.include?(source))
          # another process's features, from a shared store, came from FeatureHub too, but a file's did not
          @feature_hub_set = !STORE_SOURCES.include?(source) || (@feature_hub_set && !YAML_SOURCES.include?(source))
          @logger&.debug("[featurehubsdk] became ready through updates from #{source}") unless @ready
          @ready = true
          notify_raw_listeners_async { |l| l.process_updates(data, source) }
          @logger&.debug("[featurehubsdk] full updates from #{source} are #{data}")
        when :feature
          return unless valid_feature?(data, source)

          update_feature(data)
          @logger&.debug("[featurehubsdk] became ready through updates from #{source}") unless @ready
          @ready = true
          notify_raw_listeners_async { |l| l.process_update(data, source) }
          @logger&.debug("[featurehubsdk] single feature update from #{source} are #{data}")
        when :delete_feature
          return unless data && data["key"]

          delete_feature(data)
          notify_raw_listeners_async { |l| l.delete_feature(data, source) }
          @logger&.debug("[featurehubsdk] delete from #{source} are #{data}")
        end
      end

      def delete_feature(data)
        feat = @features[data["key"].to_sym]
        # a late delete of the old feature must not remove one that was made again with its key
        return if feat.nil? || made_again?(feat.feature_state, data)

        feat.update_feature_state(nil)
      end

      def make_feature_holder(key)
        fs = FeatureHub::Sdk::FeatureStateHolder.new(key, self)
        @features[key.to_sym] = fs
        fs
      end

      # Edge always sends a version and a type, and a feature is of no use without them
      def valid_feature?(feature, source)
        return true if feature.is_a?(Hash) && %w[key version type].none? { |field| feature[field].nil? }

        @logger&.warn("[featurehubsdk] skipped a feature from #{source} without a key, version or type: #{feature}")
        false
      end

      # This is every feature there is, so any others have gone. A shared store's may be out of date, though, unless it
      # is the only source.
      def update_features(data, only_source, from_feature_hub)
        one_for_each_key(data, from_feature_hub).each do |feature|
          update_feature(feature) do |holder|
            only_source || (from_feature_hub && made_again?(feature, holder.feature_state))
          end
        end

        keys = data.to_set { |feature| feature["key"].to_sym }
        @features.to_a.each do |key, holder|
          holder.update_feature_state(nil) if holder.exists? && !keys.include?(key)
        end
      end

      # The environments of several API keys can have the same key, and would replace each other's every time, so
      # the highest version is used, or the last of them. A store's set is of one environment, where the last is the one
      # that was made again.
      def one_for_each_key(data, from_feature_hub)
        data.each_with_object({}) do |feature, chosen|
          other = chosen[feature["key"]]
          next if from_feature_hub && other && other["version"] > feature["version"]

          chosen[feature["key"]] = feature
        end.values
      end

      def notify_raw_listeners_async(&block)
        return if @raw_listeners.empty?

        listeners = @raw_listeners.dup
        executor = raw_listener_executor
        @deliveries += 1
        Concurrent::Future.execute(executor: executor) do
          listeners.each { |listener| deliver(listener, &block) }
        ensure
          @update_lock.synchronize { @deliveries -= 1 }
        end
      end

      # One that fails does not keep the update from the others
      def deliver(listener)
        yield listener
      rescue StandardError => e
        @logger&.error("[featurehubsdk] a raw update listener failed: #{e.message}")
      end

      # How many updates the raw listeners have still to be given
      def deliveries
        raw_listener_executor
        @deliveries
      end

      # Delivers updates one at a time, in the order they arrived: a listener given a deletion before the full set
      # that preceded it would bring the feature back. Replaced after a fork, as the parent's may have been part way
      # through an update that the child will never finish.
      def raw_listener_executor
        if @raw_listener_pid != Process.pid
          @raw_listener_pid = Process.pid
          @raw_listener_executor = Concurrent::SerializedExecutionDelegator.new(Concurrent.global_io_executor)
          @deliveries = 0
        end
        @raw_listener_executor
      end

      # The block says whether to replace the feature held even if its version is higher
      def update_feature(feature_state)
        key = feature_state["key"].to_sym
        holder = @features[key]
        unless holder
          @features[key] = FeatureHub::Sdk::FeatureStateHolder.new(key, self, feature_state)
          return
        end

        return unless replaces?(feature_state, holder) || (block_given? && yield(holder))

        holder.update_feature_state(feature_state)
      end

      # A feature keeps its id, so this one has the key of one that was deleted, and its versions started again
      def made_again?(feature_state, other)
        id = feature_state["id"]
        !id.nil? && !other["id"].nil? && id != other["id"]
      end

      # A server-evaluated feature changes value, but not version, with the context; and a store's feature can have
      # the same version as FeatureHub's, but another lock, say.
      def replaces?(feature_state, holder)
        return feature_state["version"] > holder.version if feature_state["version"] != holder.version

        held = holder.feature_state
        %w[value v l id type].any? { |field| feature_state[field] != held[field] }
      end
    end
  end
end
