# frozen_string_literal: true

require "concurrent-ruby"
require "monitor"

module FeatureHub
  module Sdk
    # the core implementation of a feature repository
    class FeatureHubRepository < InternalFeatureRepository
      # A local file's
      YAML_SOURCES = %w[local-yaml local-yaml-store].freeze

      # load_count changes whenever the features held are replaced by those of another context
      attr_reader :features, :load_count

      # Whether features from this source are a store's, an application's own included, and not FeatureHub's
      def self.store?(source)
        source.to_s.end_with?("-store") || YAML_SOURCES.include?(source.to_s)
      end

      # Edge always sends a version and a type, and a feature is of no use without them
      def self.feature?(feature)
        feature.is_a?(Hash) && feature["key"].respond_to?(:to_sym) && feature["version"].is_a?(Numeric) &&
          !feature["type"].nil?
      end

      def initialize(apply_features = nil, logger = nil)
        super()
        @strategy_matcher = apply_features || FeatureHub::Sdk::Impl::ApplyFeature.new
        @interceptors = []
        @raw_listeners = []
        # Updates are applied, and queued for the raw listeners, one at a time
        @update_lock = Monitor.new
        @revision = 0
        @feature_hub_set = false
        # what FeatureHub has sent alone while it has not sent a full set, by id
        @sent_alone = {}
        # whether they come from a shared store alone, in read-only mode
        @store_is_source = false
        @deliveries = 0
        @features = {}
        @ready = false
        # the header of the context whose features these are; nil if no connection has given any
        @loaded_for = nil
        @load_count = 0
        @connection = 0
        # the header of the context that was built last; empty if there has been none on this connection
        @current_context = ""
        # the same, but kept when there is a new connection
        @last_context = nil
        # counts the changes of context, as one can change and change back
        @change = 0
        # whether the features held are from before a change of context, and the new one's have still to arrive
        @awaiting = false
        # whether there has been a full set, and whether FeatureHub has sent one since the context last changed
        @full_set = false
        @feature_hub_current = false
        # the connection, and the change of context, that FeatureHub's last full set was for
        @answered = nil
        @logger = logger
        @connection_listeners = []
        @connection_events = []
        # which connection the events are of, and how many there have been, whether or not they could be made
        @round = @rounds = 0
        # what to go back to if the new connection cannot be made, and what listeners were not told as it was being made
        @last_events = nil
        @was_ready = false
        # the threads that are calling a connection listener
        @telling = []
        # the connection that each thread is making
        @making = {}
        @untold = []
      end

      def apply(strategies, key, feature_id, context)
        @strategy_matcher.apply(strategies, key, feature_id, context)
      end

      def notify(status, data, source = "unknown")
        @update_lock.synchronize do
          # before anything says that the features held are the current context's
          next if full_set?(status, data) && too_late?(source)

          # it does not say whose the features are, so they are the current context's
          if full_set?(status, data) && @awaiting && ![nil, :changing].include?(@loaded_for)
            load_for(@current_context) { apply_update(status, data, source) }
          else
            apply_update(status, data, source)
          end
        end
        connection_event(:connection_failed) if %w[failed failure].include?(status.to_s)
      end

      # What an application's own edge service should give a context's features to, if it sends the context: make one
      # for each request or connection, with the header that context_change was given. It ignores everything once
      # the context has changed. (Features given to notify are taken to be the current context's.)
      def receiver_for(header)
        ContextReceiver.new(self, header)
      end

      # Used by ContextReceiver. Deciding whether the context is the current one and applying the update are one step.
      def notify_for(header, status, data, source, change: @change, connection: @connection) # rubocop:disable Metrics/ParameterLists
        telling = nil
        @update_lock.synchronize do
          return false unless current_context?(header) && change == @change && connection == @connection

          # anything else is ignored, and leaves the features held as those of whichever context they were
          if full_set?(status, data)
            load_for(header.to_s) { apply_update(status, data, source) }
          else
            apply_update(status, data, source)
          end
          telling = record_event(:connection_failed) if %w[failed failure].include?(status.to_s)
        end
        telling&.call
        true
      end

      # Used by ContextReceiver
      def mark_environment_stale_for(header, change: @change, connection: @connection)
        telling = @update_lock.synchronize do
          return false unless current_context?(header) && change == @change && connection == @connection

          record_event(:environment_stale)
        end
        telling&.call
        true
      end

      # A block says whether it is still wanted. That and the change are one step, or an older change that was held up
      # could undo a newer one.
      def context_changed(header)
        @update_lock.synchronize do
          next if current_context?(header) || (block_given? && !yield)

          # if it changes back, its features have to be fetched again, but not only because there is a new connection
          unless header.to_s == @last_context
            @loaded_for = :outdated unless @loaded_for.nil?
            # in the same step, or it could undo the new features' arrival
            @ready = false
          end
          @last_context = @current_context = header.to_s
          @change += 1
          @awaiting = @full_set
          @feature_hub_current = false
        end
      end

      # Which change of context this header came with, if it is the current one's; otherwise nil
      def change_of(header)
        @update_lock.synchronize { @change if current_context?(header) }
      end

      # Whether there is nothing more to ask this connection for this context: FeatureHub's features have arrived for
      # it, or there will be no more. A store's are not FeatureHub's answer.
      def answered?(header)
        @update_lock.synchronize do
          current_context?(header) && (@answered == [@connection, @change] || !@connection_events.empty?)
        end
      end

      def current_context?(header)
        @current_context == header.to_s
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
        warn_stale if connection_event(:environment_stale)
      end

      # Called by a connection when there will be no more updates from it, with :connection_failed or
      # :environment_stale. One that has been replaced says nothing about the new one. The block is run once that is
      # known, and before the listeners are told.
      def connection_ended(connection, event)
        telling = @update_lock.synchronize do
          return unless connection == @connection

          @ready = false if event == :connection_failed
          record_event(event)
        end
        warn_stale if telling && event == :environment_stale
        yield if block_given?
        telling&.call
      end

      # Calls the listener with :connection_failed or :environment_stale when either happens, once for each connection,
      # or at once if it already has.
      def add_connection_listener(listener = nil, &block)
        listener ||= block
        raise ArgumentError, "a listener or a block is needed" unless listener.respond_to?(:call)

        past, round = @update_lock.synchronize do
          @connection_listeners += [listener]
          if @last_events
            events, last_round = @last_events
            @untold += events.sort.map { |event| [listener, event, last_round] }
          end
          [@connection_events, @round]
        end
        # a failure first, if there has been both
        past.sort.each { |event| tell(listener, event, round) }
        listener
      end

      # Called when there is a new connection, as what happened to the last one no longer applies. Returns which it is.
      def new_connection
        @update_lock.synchronize do
          @connection += 1
          @change += 1
          # if the last one is still being made, and nothing has happened to it, what matters is the one before it
          unless @last_events && @connection_events.empty?
            @last_events = [@connection_events, @round]
            @was_ready = @ready
            @untold = []
          end
          @connection_events = []
          @round = @rounds += 1
          @current_context = ""
          @connection
        end
      end

      # Called when a connection is to be replaced while it is still being made, if it is. Nothing more is accepted from
      # it, and listeners who have not been told what happened to it are told only if the next one cannot be made.
      def connection_superseded
        @update_lock.synchronize { new_connection if @last_events }
      end

      # Called once the new connection is in use, so what happened to the last one is forgotten. If there is another by
      # now, nothing changes.
      def connection_made(connection)
        @update_lock.synchronize do
          next unless connection == @connection

          @last_events = nil
          @untold = []
        end
      end

      # Called if the new connection could not be made, or is not to be used, so what happened to the last one still
      # applies. If there is another by now, nothing changes.
      def connection_not_made(connection = @connection, detach: false)
        untold = @update_lock.synchronize do
          next [] if connection && connection != @connection

          connection_detached if detach
          # it was given up before it was begun
          next [] unless @last_events

          @connection_events, @round = @last_events
          @last_events = nil
          # nothing will bring any features it gave up to date
          @ready &&= @was_ready
          @untold.tap { @untold = [] }
        end
        untold.each { |listener, event, round| tell(listener, event, round) }
      end

      # Called when a connection is about to be closed. Nothing more is accepted from it, but what it gave is kept.
      def connection_detached
        @update_lock.synchronize do
          @connection += 1
          @change += 1
        end
      end

      # Whether the thread is calling a connection listener, which can be waiting for another thread
      def telling?(thread)
        @telling.include?(thread)
      end

      # Which connection there is, which changes with each new one, or, to a thread that is making one, that one
      def connection
        @update_lock.synchronize { @making.fetch(Thread.current, @connection) }
      end

      # Which connection is the newest, whichever thread asks
      def newest_connection
        @update_lock.synchronize { @connection }
      end

      # Runs the block, which makes the connection. What this thread creates in it is that connection's, even if another
      # thread has made a newer one by then.
      def while_making(connection)
        # a provider can have the config make another connection, and then go on with its own
        outer = @update_lock.synchronize { @making[Thread.current].tap { @making[Thread.current] = connection } }
        yield
      ensure
        @update_lock.synchronize { outer ? @making[Thread.current] = outer : @making.delete(Thread.current) }
      end

      # Runs the block, during which there can be no other connection, if this is the current one
      def while_connected(connection)
        @update_lock.synchronize { yield if connection == @connection }
      end

      # Runs the block, during which nothing here can change, if this context and connection are the current ones.
      # Returns whether they are.
      def while_current(header, change: @change, connection: @connection)
        @update_lock.synchronize do
          return false unless current_context?(header) && change == @change && connection == @connection

          yield
          true
        end
      end

      # Called with the header of the context whose features the block gives to the repository. While they are being
      # replaced they are no context's, so that one read meanwhile is never taken for the new context's.
      def load_for(header)
        # those of the same attributes, fetched again, can be read throughout
        unless header == @loaded_for
          @load_count += 1
          @loaded_for = :changing
        end
        yield
        @loaded_for = header
      end

      def loaded_for?(header)
        [nil, header].include?(@loaded_for)
      end

      # Identifies what the repository holds, once the shared stores have been given all of it; until then, nil
      def settled_revision
        @update_lock.synchronize { @revision if deliveries.zero? }
      end

      # The features held, if FeatureHub has sent a full set of them; otherwise nil
      def feature_hub_features
        @update_lock.synchronize { extract_feature_state if @feature_hub_set }
      end

      # The single features that FeatureHub has sent, by id, if it has not sent a full set
      def features_sent_alone
        @update_lock.synchronize { @feature_hub_set ? {} : @sent_alone.dup }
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
        @update_lock.synchronize do
          apply_update("features", features, source, only_source: true)
          @store_is_source = true
        end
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
        telling = record_event(event)
        telling&.call
        !telling.nil?
      end

      # Returns what tells the listeners, or nil if it has happened already
      def record_event(event)
        @update_lock.synchronize do
          next if @connection_events.include?(event)

          @connection_events += [event]
          listeners = @connection_listeners
          round = @round
          -> { listeners.each { |listener| tell(listener, event, round) } }
        end
      end

      def warn_stale
        @logger&.warn("[featurehubsdk] the environment is stale, so its features will not be updated again")
      end

      # Not once there is a new connection, which an earlier listener can have made, as it is no longer true. If that
      # one is still being made, it is told only if it cannot be.
      def tell(listener, event, round)
        current = @update_lock.synchronize do
          @untold += [[listener, event, round]] if @last_events&.last == round
          round == @round
        end
        return unless current

        calling { listener.call(event) }
      rescue StandardError => e
        @logger&.error("[featurehubsdk] a connection listener failed: #{EdgeUrl.error_text(e)}")
      end

      def calling
        @update_lock.synchronize { @telling += [Thread.current] }
        yield
      ensure
        @update_lock.synchronize { @telling.delete_at(@telling.index(Thread.current)) }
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
          # those held are from before a change of context, so nothing about them matters
          update_features(data, only_source || @awaiting, !self.class.store?(source))
          @awaiting = false
          @full_set = true
          @feature_hub_current ||= !self.class.store?(source)
          @answered = [@connection, @change] unless self.class.store?(source)
          # another process's features, from a shared store, came from FeatureHub too, but a file's did not
          @feature_hub_set ||= !self.class.store?(source)
          @logger&.debug("[featurehubsdk] became ready through updates from #{source}") unless @ready
          @ready = true
          notify_raw_listeners_async { |l| l.process_updates(data, source) }
          @logger&.debug("[featurehubsdk] full update from #{source} with #{data.size} features")
        when :feature
          return unless valid_feature?(data, source)

          # it cannot be mixed with features from before a change of context
          unless @awaiting
            update_feature(data) unless self.class.store?(source) && out_of_date?(data, held_by_id)
            note_sent_alone(data) unless @feature_hub_set || self.class.store?(source)
            @logger&.debug("[featurehubsdk] became ready through updates from #{source}") unless @ready
            @ready = true
          end
          notify_raw_listeners_async { |l| l.process_update(data, source) }
          @logger&.debug("[featurehubsdk] update from #{source} of #{name_of(data)}")
        when :delete_feature
          return unless data && (data["key"] || data["id"])

          delete_feature(data) unless @awaiting
          notify_raw_listeners_async { |l| l.delete_feature(data, source) }
          @logger&.debug("[featurehubsdk] delete from #{source} of #{name_of(data)}")
        end
      end

      # A late one that is older is not used
      def note_sent_alone(feature)
        last = @sent_alone[feature["id"]]
        @sent_alone[feature["id"]] = feature unless last && last["version"] > feature["version"]
      end

      def full_set?(status, data)
        status.to_s == "features" && data.is_a?(Array)
      end

      # A file's features would remove FeatureHub's, which it need not send again
      def too_late?(source)
        return false unless (@feature_hub_set || @store_is_source) && YAML_SOURCES.include?(source)

        @logger&.warn("[featurehubsdk] ignored the features from #{source}, as there are FeatureHub's own")
        true
      end

      def delete_feature(data)
        # by its id whatever its key, as it may have been renamed
        feat = holder_with_id(data["id"]) || @features[data["key"]&.to_sym]
        # a late delete of the old feature must not remove one that was made again with its key
        return if feat.nil? || made_again?(feat.feature_state, data)

        @sent_alone.delete(feat.id)
        feat.update_feature_state(nil)
      end

      def make_feature_holder(key)
        fs = FeatureHub::Sdk::FeatureStateHolder.new(key, self)
        @features[key.to_sym] = fs
        fs
      end

      def valid_feature?(feature, source)
        return true if self.class.feature?(feature)

        @logger&.warn("[featurehubsdk] skipped a feature from #{source} without a key, version or type: " \
                      "#{name_of(feature)}")
        false
      end

      # A feature's key and version, to log. The rest is left out, as is a key that cannot be a feature's: a damaged
      # answer can have a URL anywhere, with an API key or a password in it.
      def name_of(feature)
        key, version = feature.values_at("key", "version") if feature.is_a?(Hash)
        return "(no usable key)" unless key.is_a?(String) && key.match?(/\A[\w.-]+\z/)

        version.is_a?(Integer) ? "#{key} version #{version}" : key
      end

      # This is every feature there is, so any others have gone. A shared store's may be out of date, though, unless it
      # is the only source.
      def update_features(data, only_source, from_feature_hub)
        held = held_by_id
        # a store's copy from before a rename or a change of type says only that the feature is still there
        kept = only_source || from_feature_hub ? [] : data.select { |feature| out_of_date?(feature, held) }
        kept_keys = kept.map { |feature| held[feature["id"]]["key"] }
        moved_keys = kept_keys.zip(kept).filter_map { |key, feature| key if key != feature["key"] }
        # what it has under a key that another feature was renamed to is from before that too
        late, data = (data - kept).partition { |feature| moved_keys.include?(feature["key"]) }

        features = one_for_each_key(data, from_feature_hub)
        accepted = only_source || from_feature_hub ? features : accepted_from_store(features, held)
        accepted.each do |feature|
          replace_feature(feature) do |holder|
            only_source || renamed?(feature, held) || made_again?(feature, holder.feature_state)
          end
        end

        # a feature stays where it is if the store has it with a key from before it was renamed
        rejected_keys = (late + features - accepted).map { |feature| (held[feature["id"]] || feature)["key"] }
        keys = (kept_keys + accepted.map { |feature| feature["key"] } + rejected_keys).to_set(&:to_sym)
        @features.to_a.each do |key, holder|
          holder.update_feature_state(nil) if holder.exists? && !keys.include?(key)
        end
      end

      # Whether a store's feature is a copy from before FeatureHub renamed it or changed its type, neither of which
      # gives it a new version
      def out_of_date?(feature, held)
        other = held[feature["id"]]
        return false unless @feature_hub_current && other && other["version"] >= feature["version"]

        other["key"] != feature["key"] || (other["version"] == feature["version"] && other["type"] != feature["type"])
      end

      # A shared store's features, without those that would undo a rename, or replace a newer feature that has the key
      def accepted_from_store(features, held)
        loop do
          moving = features.select { |feature| renamed?(feature, held) }.to_set { |feature| feature["id"] }
          accepted = features.select { |feature| accepts?(feature, held, moving) }
          return accepted if accepted.size == features.size

          # one that is not to move still has its key
          features = accepted
        end
      end

      def accepts?(feature, held, moving)
        return false if renamed?(feature, held) && !replaces?(feature, held[feature["id"]])

        other = @features[feature["key"].to_sym]&.feature_state
        return true if other.nil? || !made_again?(feature, other) || moving.include?(other["id"])

        replaces?(feature, other)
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
        # a listener of the application's can take for ever, which is not to hold up the stores
        stores, others = @raw_listeners.partition { |listener| listener.is_a?(SharedSessionStore) }
        store_executor, executor = raw_listener_executors
        unless stores.empty?
          @deliveries += 1
          Concurrent::Future.execute(executor: store_executor) do
            stores.each { |store| deliver(store, &block) }
          ensure
            @update_lock.synchronize { @deliveries -= 1 }
          end
        end
        return if others.empty?

        Concurrent::Future.execute(executor: executor) { others.each { |listener| deliver(listener, &block) } }
      end

      # One that fails does not keep the update from the others
      def deliver(listener)
        yield listener
      rescue StandardError => e
        @logger&.error("[featurehubsdk] a raw update listener failed: #{EdgeUrl.error_text(e)}")
      end

      # How many updates the shared stores have still to be given
      def deliveries
        raw_listener_executors
        @deliveries
      end

      # Delivers updates one at a time, in the order they arrived: a listener given a deletion before the full set
      # that preceded it would bring the feature back. Replaced after a fork, as the parent's may have been part way
      # through an update that the child will never finish. The first is for the shared stores.
      def raw_listener_executors
        if @raw_listener_pid != Process.pid
          @raw_listener_pid = Process.pid
          @raw_listener_executors = Array.new(2) do
            Concurrent::SerializedExecutionDelegator.new(Concurrent.global_io_executor)
          end
          @deliveries = 0
        end
        @raw_listener_executors
      end

      # A single update. A feature is its id, so if that is held with another key, it has been renamed.
      def update_feature(feature_state)
        renamed = holder_with_id(feature_state["id"])
        return replace_feature(feature_state) if renamed.nil? || renamed.key == feature_state["key"].to_sym
        return unless replaces?(feature_state, renamed.feature_state)

        other = @features[feature_state["key"].to_sym]
        return if other&.exists? && !replaces?(feature_state, other.feature_state)

        replace_feature(feature_state)
        renamed.update_feature_state(nil)
      end

      def holder_with_id(id)
        @features.values.find { |holder| holder.id == id } unless id.nil?
      end

      def held_by_id
        extract_feature_state.reject { |feature| feature["id"].nil? }.to_h { |feature| [feature["id"], feature] }
      end

      # Whether it is among those held, with another key
      def renamed?(feature_state, held)
        held.key?(feature_state["id"]) && held[feature_state["id"]]["key"].to_s != feature_state["key"].to_s
      end

      # The block says whether to replace the feature held even if its version is higher
      def replace_feature(feature_state)
        key = feature_state["key"].to_sym
        holder = @features[key]
        unless holder
          @features[key] = FeatureHub::Sdk::FeatureStateHolder.new(key, self, feature_state)
          return
        end

        return unless replaces?(feature_state, holder.feature_state) || (block_given? && yield(holder))

        holder.update_feature_state(feature_state)
      end

      # A feature keeps its id, so this one has the key of one that was deleted, and its versions started again
      def made_again?(feature_state, other)
        id = feature_state["id"]
        !id.nil? && !other["id"].nil? && id != other["id"]
      end

      # A server-evaluated feature changes value, but not version, with the context; and a store's feature can have
      # the same version as FeatureHub's, but another lock, say.
      def replaces?(feature_state, held)
        version = held["version"] || -1
        return feature_state["version"] > version if feature_state["version"] != version

        %w[value v l id key type].any? { |field| feature_state[field] != held[field] } ||
          (feature_state["strategies"] || []) != (held["strategies"] || [])
      end
    end
  end
end
