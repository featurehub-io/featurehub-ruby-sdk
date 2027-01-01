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
    # With a config from FeatureHubConfig.read_only it only reads, and never writes what the repository is given. As
    # nothing else supplies features, it then raises an ArgumentError if it cannot attach.
    #
    # A subclass has a SOURCE and a CLIENT_GEM, and implements open_client, read_changes and exchange.
    class SharedSessionStore < RawUpdateFeatureListener
      # In seconds, for features to stop changing when reading what is stored
      LONGEST_WAIT = 1.0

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
        # What this process last read or wrote, nil if nothing: a full set's missing features are judged against it
        @last_features = nil
        # The features this process has, whether written or not, to restore a store that was emptied; nil until there
        # is a full set, from FeatureHub or the store
        @known_features = nil
        # FeatureHub's features that could not be written, or that arrived alone when there was no full set to add them
        # to: a refresh must not take them from the repository
        @unwritten = []
        # What FeatureHub last sent this process of each feature, by id
        @sent = {}
        # Those whose key or type it has changed. The version stays the same, so the stored one can have the old one.
        @changed = {}
        # Features that could not be removed, as last seen: a stored copy that is no newer counts as not there
        @unremoved = []
        @remembered = 0
        # Whether the repository has had a full set, from FeatureHub or this store
        @full_set = false
        @mutex = Mutex.new
        # Held in read-only mode from reading features until the repository has them
        @delivery = Monitor.new
        @closing = Concurrent::Event.new
        @connected = false
        # Whether what FeatureHub sent before the first read, or its first full set, has still to be written
        @reconciling = false
        # Whether the store has been read, even if it had nothing
        @first_read = false
        # Whether anything has been found in the store, even by a write that then failed
        @found_any = false
        # What a write found there before it failed, until there has been another read or write
        @found = nil
        # Whether a full set could not be written to a store in which this process has never seen or stored any
        @never_filled = false
        # Whether the last read of a refresh found that nothing is stored
        @found_none = false
        @read_only = config.read_only?

        refresh_timeout = @read_only ? options.read_only_refresh_timeout : options.refresh_timeout
        EdgeUrl.refuse("refresh_timeout must be more than 0") unless refresh_timeout.positive?

        reason = refusal(config)
        if reason
          EdgeUrl.refuse("#{name} store not attached: #{reason}") if @read_only

          @logger&.error("[featurehubsdk] #{name} store not attached: #{reason}")
          return
        end

        @owns_client = connection_or_client.is_a?(String)
        @client = @owns_client ? open_client(connection_or_client, options) : connection_or_client
        @connected = true

        if @read_only
          config.add_read_only_store(self)
          config.register_raw_update_listener(self)
          check_for_updates
        else
          # before reading, so as not to miss an update that arrives meanwhile
          config.register_raw_update_listener(self)
          load_features
        end
        start_timer(refresh_timeout)
        @logger&.debug("[featurehubsdk] started #{name} store")
      end

      # Whether the store attached, and has not been closed
      def connected?
        @connected && !@closing.set?
      end

      def process_updates(features, source)
        follow(source) do
          write_full_set(features)
        end
      end

      def process_update(feature, source)
        follow(source) do
          note_changed([feature])
          note_sent(feature)
          @known_features &&= as_sent(merge_features(@known_features, [feature]))
          @unremoved = without(@unremoved, [feature["id"]])

          write([feature]) { [] }
        end
      end

      def delete_feature(feature, source)
        follow(source) do
          seen = merge_features(@known_features || [], @last_features || [])
          ids = matching_ids(seen, feature)
          seen = seen.select { |f| ids.include?(f["id"]) }
          seen = merge_features(seen, [feature]) if feature["id"]
          @known_features &&= without(@known_features, matching_ids(@known_features, feature))
          @unwritten = without(@unwritten, matching_ids(@unwritten, feature))
          ids_of(seen).each { |id| @sent.delete(id) }

          write([], seen) { |stored| matching_ids(stored, feature) }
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

        if config.api_keys.size > 1
          return "it holds one environment's features, and there are #{config.api_keys.size} API keys"
        end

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
        @task = Concurrent::TimerTask.new(execution_interval: refresh_timeout, run_now: false) { refresh }
        @task.execute
        # it could have been closed while the constructor was reading, when there was no timer to stop
        @task.shutdown if @closing.set?
      end

      def refresh
        reconcile if @reconciling
        # what is stored is not to replace what FeatureHub sent, which is still to be written
        return if @reconciling

        @found_none = false
        check_for_updates
        fill if @never_filled && @found_none
      end

      # Writes the features to a store that has never had any, as nothing else would until FeatureHub has a change. An
      # update that is waiting writes them itself.
      def fill
        return if @repository.settled_revision.nil?

        @mutex.synchronize do
          # it is not to bring back what was deleted from a store that had some
          write(@known_features) { [] } if connected? && @never_filled && !had_features?
        end
      end

      # Whether the store has ever had features that this process has seen, or written
      def had_features?
        @found_any || !@last_features.nil?
      end

      # Loads the stored features if they are not the ones this process last saw. If none are stored, changes nothing.
      def check_for_updates
        return read_stored if @read_only

        attempt = 0
        # another listener can keep the repository from settling for as long as it likes
        left = LONGEST_WAIT
        while attempt < @retry_update_count && left.positive?
          if attempt.positive?
            wait = [@backoff_timeout / 1000.0, left].min
            return if @closing.wait(wait)

            left -= wait
          end
          return if refreshed?

          attempt += 1
        end
        @logger&.debug("[featurehubsdk] #{name} is not read while features are changing; trying again later")
        # a process that has had no full set is waiting for these, so it cannot be left to the timer
        Concurrent::ScheduledTask.execute(@backoff_timeout / 1000.0) { check_for_updates } unless @full_set
      rescue StandardError => e
        @logger&.error("[featurehubsdk] unable to read features from #{name}: #{EdgeUrl.error_kind(e)}")
      end

      # A refresh in read-only mode. With no other source of features, there is nothing newer that these could replace.
      def read_stored
        @delivery.synchronize do
          features, sha = @mutex.synchronize { read_changes if connected? }
          next if features.nil?

          @logger&.debug("[featurehubsdk] loading #{features.size} feature(s) from #{name}")
          @repository.replace_features(features, self.class::SOURCE)
          @last_sha = sha
          @last_features = features
        end
      end

      # The first read. If FeatureHub's features arrived first, the stored ones may be older, so they do not replace
      # them: FeatureHub's are written instead, as when a full set arrives later.
      def load_features
        @reconciling = true
        @mutex.synchronize { note_sent_alone }
        refresh
      end

      # What arrived alone before this followed the repository, as process_update would have
      def note_sent_alone
        return unless @repository.respond_to?(:features_sent_alone)

        alone = @repository.features_sent_alone
        @sent = alone.merge(@sent)
        @unwritten = merge_features(@unwritten, alone.values)
      end

      # If the store cannot be read, the next refresh or update tries again. The features are taken from the repository
      # while no update can be written, or they could undo one.
      def reconcile
        @mutex.synchronize { reconcile_now if connected? }
      end

      def reconcile_now
        features = @repository.feature_hub_features
        if features
          @known_features = features
          @unwritten = features
        end
        unless @first_read
          # raises if it still cannot be read
          stored, = read_changes
          @first_read = true
          @found_any ||= !stored.nil?
          # only once: what another process adds before this is written is not one that FeatureHub left out
          @last_features = stored if stored && features
        end
        features ? write_full_set(features) : @reconciling = false
      rescue StandardError => e
        @logger&.error("[featurehubsdk] unable to read features from #{name}: #{EdgeUrl.error_kind(e)}")
      end

      def write_full_set(features)
        note_changed(features)
        @sent = ids_and_features(features)
        removed_ids = ids_of(@last_features || []) - ids_of(features)
        # including any that could not be written, which are newer than those stored
        had = @known_features || @unwritten
        removed = without(merge_features(had, @last_features || []), ids_of(features))
        # one that was sent to this process, but could not be written, may have been stored by another since. A newer
        # copy of it has been made again, and is kept.
        given_up = without(had, ids_of(features))
        known = ids_and_features(had)
        @known_features = features.map { |feature| newest(feature, known[feature["id"]]) }

        @full_set = true
        @unwritten = []
        @unremoved = merge_features(without(@unremoved, ids_of(features)), given_up)
        # if it gives up, the next operation tries again
        @reconciling = false if write(@known_features, removed) { removed_ids }
      end

      # As in the repository, an older version does not replace a newer one, unless it has been renamed
      def newest(feature, known)
        older = known && known["key"] == feature["key"] && version_of(known) > version_of(feature)
        older ? known : feature
      end

      # Returns false if the repository was updated meanwhile. What was read may then be older than what it holds, and
      # would remove a feature that has just been added.
      def refreshed?
        revision = @repository.settled_revision
        features, sha, remembered = @mutex.synchronize { read_for_refresh if connected? }
        return true if features.nil?
        return false if revision.nil?

        @logger&.debug("[featurehubsdk] loading #{features.size} feature(s) from #{name}")
        delivered = @mutex.synchronize { with_given_up(features) }
        return false unless @repository.notify_unless_changed(revision, delivered, self.class::SOURCE)

        @full_set = true
        @mutex.synchronize do
          # if there has been a write since, the next refresh reads again
          remember(features, sha) if remembered == @remembered
        end
        true
      end

      # The stored features as they would be if no write had been given up
      def with_given_up(stored)
        as_sent(as_changed(merge_features(without_unremoved(stored), @unwritten)))
      end

      # One that has the version FeatureHub sent this process stays as it was sent: the stored one may be from before it
      # was renamed, or have another lock, value or strategies.
      def as_sent(features)
        features.map do |feature|
          sent = @sent[feature["id"]]
          sent && version_of(sent) == version_of(feature) ? sent : feature
        end
      end

      # A late one that is older is not used
      def note_sent(feature)
        last = @sent[feature["id"]]
        @sent[feature["id"]] = feature unless last && version_of(last) > version_of(feature)
      end

      # Remembers FeatureHub's features that this process has seen with another key or type at the same version
      def note_changed(features)
        seen = [@changed, *[@known_features, @last_features, @unwritten].map { |held| ids_and_features(held || []) }]
        features.each do |feature|
          id = feature["id"]
          @changed[id] = feature if seen.any? { |held| changed?(held[id], feature) }
        end
      end

      def changed?(held, feature)
        !held.nil? && version_of(held) == version_of(feature) && %w[key type].any? { |f| held[f] != feature[f] }
      end

      def as_changed(features)
        features.map { |f| changed?(f, @changed[f["id"]] || f) ? @changed[f["id"]] : f }
      end

      def without_unremoved(stored)
        versions = @unremoved.to_h { |f| [f["id"], version_of(f)] }
        stored.reject { |f| versions.key?(f["id"]) && version_of(f) <= versions[f["id"]] }
      end

      def read_for_refresh
        features, sha = read_changes
        @found_none = features.nil?
        @found_any ||= !@found_none
        # whether or not they are used, a full set that is waiting removes those it leaves out
        @last_features = features if features
        [features, sha, @remembered]
      end

      # Runs one operation at a time, for updates from FeatureHub: not this store's own, nor another's
      def follow(source)
        return if @read_only || FeatureHubRepository.store?(source)

        @mutex.synchronize do
          next unless connected?

          # the store could not be read when it attached
          reconcile_now if @reconciling
          yield
        end
      end

      # Merges the incoming features into the stored ones, without those whose ids the block returns, given the
      # stored features. If another process writes in between, or there is an error, starts again from a new read.
      # If it gives up, what was not written is remembered, and so is what was not removed: the removed features, and
      # any newer copies of them that it found. Returns whether there is no point in trying it again.
      def write(incoming, removed = [])
        removing = lambda do |stored|
          ids = yield(stored)
          removed = merge_features(removed, stored.select { |f| ids.include?(f["id"]) })
          ids
        end
        error = nil
        attempt = 0
        while attempt < @retry_update_count
          return if attempt.positive? && @closing.wait(@backoff_timeout / 1000.0)

          begin
            return true if attempt_write(incoming, &removing)
          rescue StandardError => e
            error = e
            break if permanent?(e)
          end
          attempt += 1
        end

        @unwritten = merge_features(@unwritten, incoming)
        @unremoved = merge_features(@unremoved, removed)
        # one that is too large stays so until FeatureHub changes it
        @never_filled = !@known_features.nil? && !had_features? && !(error && permanent?(error))
        attempts = error && permanent?(error) ? "" : " after #{@retry_update_count} attempts"
        reason = ": #{EdgeUrl.error_kind(error)}" if error
        @logger&.error("[featurehubsdk] failed to update #{name}#{attempts}#{reason}")
        !error.nil? && permanent?(error)
      end

      def attempt_write(incoming)
        features = nil
        done = exchange do |stored, stored_sha|
          @found_any ||= !stored.nil?
          @found = stored if stored
          # if nothing is stored, a lone feature must not be taken for the full set
          base = stored || base_when_empty
          base &&= as_changed(base)
          features = base && merge_features(without(without_unremoved(base), yield(base)), incoming)
          features unless stored && stored_sha == sha_of(features)
        end
        if done && features.nil?
          @unwritten = merge_features(@unwritten, incoming)
        elsif done
          sha = sha_of(features)
          @unremoved = []
          # if the repository does not have something merged from another process, the next refresh must give it that
          remember(features, sha_of(@repository.extract_feature_state) == sha ? sha : nil)
        end
        done
      end

      # Called with what is stored, once it has been read or written. The known features are what to write again if the
      # store loses them.
      def remember(features, sha)
        @last_sha = sha
        @remembered += 1
        @last_features = features
        @found = nil
        stored = ids_and_features(features)
        # an older copy in the store does not count
        @unwritten = @unwritten.reject { |f| stored[f["id"]] && version_of(stored[f["id"]]) >= version_of(f) }
        @known_features = with_given_up(features)
        @never_filled = false
      end

      # What an update is added to if the store holds nothing; nil to write nothing
      def base_when_empty
        # another process can have stored newer versions than this one has had, or older ones
        if @found && @known_features
          found = ids_of(@found)
          known = @known_features.select { |feature| found.include?(feature["id"]) }
          return with_given_up(merge_features(@found, known))
        end

        @known_features || @last_features
      end

      def parse(json)
        return nil unless json.is_a?(String)

        stored = JSON.parse(json.dup.force_encoding(Encoding::UTF_8))
        return nil unless stored.is_a?(Array)

        # if it has entries, but no feature, it is damaged rather than empty
        features = stored.select { |feature| FeatureHubRepository.feature?(feature) }
        features unless features.empty? && !stored.empty?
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

      def ids_and_features(features)
        features.to_h { |f| [f["id"], f] }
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
