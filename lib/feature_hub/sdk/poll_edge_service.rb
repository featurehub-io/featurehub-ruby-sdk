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

      def initialize(repository, api_keys, edge_url, interval, logger = nil, headers: {}) # rubocop:disable Metrics/ParameterLists
        super(repository, api_keys, edge_url, logger)

        @interval = interval
        @extra_headers = ExtraHeaders.clean(headers)

        # held to look at and change the timer, but not while making a request
        @task_lock = Monitor.new
        @task = nil
        @polled_once = false
        @cancel = false
        @context = nil
        # counts the changes of context: after a change and a change back, the first and the last are not the same
        @change = 0
        # how many contexts it has been given, whether or not they were used yet
        @given = 0
        @etag = nil
        @stopped = false
        @sha_context = nil
        # the context, and the ETag and features that belong to it, change together
        @context_lock = Monitor.new
        # whether the features are those of the context
        @context_loaded = false
        # the change of context whose features the repository is being given, if any
        @giving = nil
        # changes whenever a request for the current context ends, however it ended
        @last_request = nil
        # how many requests have been started, and which of them the features held are from
        @started = 0
        @answered = 0
        # held while fetching a context's features, or starting to poll
        @request_lock = Monitor.new
        # an event for each caller waiting for a context's features, set when it need not wait any longer
        @waiting = []

        generate_url
      end

      # abstract
      def poll
        poll_with_interval
      end

      # Whatever the interval. Those who ask while a request is being made share it.
      def ask_again
        # an application's own repository, which is being given features, is asking
        return if @request_lock.mon_owned? || @context_lock.mon_owned?

        started = now
        last_request = @last_request
        poll
        return if @context_loaded || @stopped || @cancel || !@last_request.equal?(last_request)

        wait_while(started) { |closed| fetch_newest(last_request, closed) }
      end

      def update_interval(interval)
        @interval = interval
        if interval.zero?
          @polled_once = true if active
          shutdown_task
        elsif @task.nil?
          poll
        else
          @task&.execution_interval = interval
        end
      end

      # Waits for the context's features, or those of a newer one if it changes again meanwhile. It returns sooner if
      # the request fails, this is closed, or it has waited as long as a request may take; features that arrive after
      # that limit are still used. A block says whether the context is still wanted: if not, it waits for the newer
      # one's.
      def context_change(new_header, &wanted)
        started = now
        given = @task_lock.synchronize { @given += 1 }
        # It is held while a repository is given features. An application's own can be waiting for the caller meanwhile.
        unless enter_context_lock(started)
          @logger&.warn("featurehub: the repository is still being given features, so the context is built later")
          return Thread.new { change_later(new_header, given, &wanted) }
        end

        begin
          changed = use_context(new_header, &wanted)
        ensure
          @context_lock.exit
        end
        # once it has been rejected there is nothing to wait for, and a listener told of that can be waiting for this
        return if @stopped || (!changed && @context_loaded)

        # An application's own repository, which is being given features, is asking. A timer's request does not hold the
        # request lock, and must not wait for it here: whoever holds it could be waiting for this.
        if @context_lock.mon_owned?
          return if @giving == @change || @stopped
          return get_updates unless @request_lock.mon_owned?
        end

        # none has ended yet for a new context
        last_request = changed ? nil : @last_request
        # this is a listener, called while making a request, which would never end if this waited for it
        return fetch_newest(last_request, @cancel) if @request_lock.mon_owned?

        wait_while(started) { |closed| fetch_newest(last_request, closed) }
      end

      def carry_on(header)
        use_context(header)
      end

      # Without the lock, which can be held for as long as a repository takes to use what it is given
      def current_context?(header)
        header == @context.to_s
      end

      # For good, though it still fetches the features of a context it is given
      def close
        cancel_task
      end

      def active
        !@task.nil?
      end

      private

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # Returns whether it is held, which it is not after as long as a request may take, or if this is closed meanwhile
      def enter_context_lock(started)
        closed = @cancel
        until @context_lock.try_enter
          return false if now - started >= @timeout || (@cancel && !closed)

          sleep(0.01)
        end
        true
      end

      # Whoever built it no longer waits. There can have been a later one by now, or another connection, which has it.
      def change_later(header, given, &wanted)
        closed = @cancel
        changed = @context_lock.synchronize do
          while_connected { given == @given ? use_context(header, &wanted) : nil }
        end
        return if changed.nil?

        fetch_newest(changed ? nil : @last_request, closed) if changed || !@context_loaded
      rescue StandardError => e
        @logger&.error("featurehub: unable to fetch the features of a context: #{EdgeUrl.error_kind(e)}")
      end

      def while_connected(&)
        return yield unless @connection && @repository.respond_to?(:while_connected)

        @repository.while_connected(@connection, &)
      end

      # Does the work in a thread, as a request cannot be given up part way. The block is given whether this was already
      # closed.
      def wait_while(started)
        finished = Concurrent::Event.new
        closed = @task_lock.synchronize do
          @waiting << finished
          @cancel
        end
        Thread.new do
          yield closed
        rescue StandardError => e
          @logger&.error("featurehub: unable to fetch the features of a context: #{EdgeUrl.error_kind(e)}")
        ensure
          finished.set
        end
        finished.wait([@timeout - (now - started), 0].max)
      ensure
        @task_lock.synchronize { @waiting.delete(finished) }
      end

      # Until a request for the newest context has ended, since the one given. Whoever else is waiting may make it.
      def fetch_newest(last_request, closed)
        loop do
          return unless wait_for_request_lock

          begin
            ended = @last_request && !@last_request.equal?(last_request)
            return if @context_loaded || ended || @stopped || (@cancel && !closed)

            fetch_context
          ensure
            @request_lock.exit
          end
        end
      end

      # Returns whether it is held. Once this has stopped for good there is nothing to wait for, and it can be held for
      # as long as a listener that is told of that takes.
      def wait_for_request_lock
        until @request_lock.try_enter
          return false if @stopped

          sleep(0.01)
        end
        true
      end

      # Once closed, it fetches the features but does not start polling again
      def fetch_context
        if active || @polled_once || @cancel
          get_updates
        else
          poll
        end
      end

      # Returns whether it is a different context
      def use_context(new_header)
        @context_lock.synchronize do
          # in one step with the change, as an older one can have been held up
          return false if block_given? && !yield

          # together, so that they always agree on which is the current one
          @repository.context_changed(new_header) if @repository.respond_to?(:context_changed)
          # the repository may have been told of a change, and of a change back, that this was not
          last_change = @repository_change
          @repository_change = @repository.change_of(new_header) if @repository.respond_to?(:change_of)
          return false if new_header == @context && last_change == @repository_change

          # the ETag is of the features for the old context
          @etag = nil
          @context_loaded = false
          @last_request = nil
          @context = new_header
          @change += 1
          @sha_context = ContextHeader.context_sha(@context)
          true
        end
      end

      def poll_with_interval
        # deciding to make the request and making it are one step, or a context's could be made in between
        return if active || !wait_for_request_lock

        begin
          return unless @interval.zero? ? first_poll? : create_task?

          get_updates

          @task_lock.synchronize { @task&.execute } # could have been shutdown
        ensure
          @request_lock.exit
        end
      end

      # Returns false if there is a timer already, or there is not to be one
      def create_task?
        @task_lock.synchronize do
          return false if @cancel || @task || @stopped

          @logger&.debug("starting polling #{EdgeUrl.server(@edge_url)}")
          @task = Concurrent::TimerTask.new(execution_interval: @interval, run_now: false) do
            get_updates(already_closed: false) unless @cancel
          end
          true
        end
      end

      # An interval of 0: `build` polls too, so later calls have to do nothing
      def first_poll?
        @task_lock.synchronize do
          return false if @cancel || @polled_once || @stopped

          @polled_once = true
        end
      end

      def cancel_task
        @task_lock.synchronize do
          @cancel = true
          @waiting.each(&:set)
        end
        shutdown_task
      end

      # Stops polling for good because of the answer to this context's request. Returns false, having changed nothing,
      # if the context has changed since: the new one's request is still made, and finds out for itself. The repository
      # is told of a change first, so it is asked too.
      def stop_for(change, request)
        @context_lock.synchronize do
          return false if superseded?(change, request)

          stopped = while_current(@context, change: @repository_change) do
            @task_lock.synchronize { @stopped = true }
            yield if block_given?
          end
          return false unless stopped
        end
        shutdown_task
        true
      end

      def shutdown_task
        task = @task_lock.synchronize do
          held = @task
          @task = nil
          held
        end
        task&.shutdown
      end

      # Whether the context has changed since the request, or a later one has been answered already: the timer's and a
      # context's can be made at the same time
      def superseded?(change, request)
        change != @change || request < @answered
      end

      def get_updates(already_closed: @cancel)
        context, change, etag, url, request = @context_lock.synchronize do
          [@context, @change, @etag, determine_request_url, @started += 1]
        end
        headers = {
          accept: "application/json",
          "X-SDK": "Ruby",
          "X-SDK-Version": FeatureHub::Sdk::VERSION
        }.merge(@extra_headers)

        headers["x-featurehub"] = context unless context.nil? || context.empty?
        headers["if-none-match"] = etag unless etag.nil?

        @logger&.debug("polling #{EdgeUrl.server(@edge_url)}")
        begin
          resp = @conn.get url, {}, headers
          # there may be another connection by now, whose features these would replace
          return if @cancel && !already_closed

          case resp.status
          when 200
            success(resp, context, change, request)
          when 236
            success(resp, context, change, request)
            notify_stale { request_ended(change) } if stop_for(change, request) && !@cancel
          when 400..499 # the key is not accepted, and asking again will not change that
            rejected(resp.status, change, request)
          when 503 # dacha busy
            @logger&.debug("featurehub: dacha is busy (503), trying again")
          else
            @logger&.debug("featurehub: unknown error #{resp.status}") if resp.status != 304
          end
        rescue StandardError => e
          # we can get timeout errors for transient network failures, this should not prevent the
          # next poll from happening however
          @logger&.error("featurehub: failed to connect or similar error #{EdgeUrl.error_kind(e)}")
        ensure
          request_ended(change)
        end
      end

      # Whoever is waiting is waiting for the current context, so it need not wait any longer, whichever thread asked
      def request_ended(change)
        @context_lock.synchronize do
          next if change != @change

          @last_request = Object.new
          @task_lock.synchronize { @waiting.each(&:set) }
        end
      end

      def rejected(status, change, request)
        closed = @cancel
        # before telling listeners, who may ask for features
        return unless stop_for(change, request) { @cancel = true }

        @logger&.error("featurehub: API key rejected with status #{status}, stopping polling")
        # if closed, it is no longer the repository's connection
        notify_failed("failed", "polling") { request_ended(change) } unless closed
      end

      def success(resp, context, change, request)
        features = features_of(EdgeUrl.parse_json(resp.body))
        @context_lock.synchronize do
          # if the context changed while waiting, another request is on its way for the new one
          return if superseded?(change, request)

          used = giving(change) do
            notify_features("features", features, "polling", context, change: @repository_change)
          end
          # an application's own repository could have changed it
          return if !used || change != @change

          @context_loaded = true
          @answered = request
          # only once the features are in use, or the server would keep replying that nothing has changed
          @etag = resp.headers["etag"]
        end
      end

      def giving(change)
        before = @giving
        @giving = change
        yield
      ensure
        @giving = before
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
        host, edge_query = EdgeUrl.split(@edge_url)
        api_keys = @api_keys.map { |key| "apiKey=#{ContextHeader.encode_uri_component(key)}" }.join("&")
        @url = "features?#{EdgeUrl.join(edge_query, api_keys)}"
        @timeout = ConnectionSettings.new(@logger).poll_timeout
        @conn = EdgeUrl.checked { connect(host) }
        ExtraHeaders.remove_defaults(@conn)
      end

      def connect(host)
        Faraday.new(url: host) do |f|
          f.options.params_encoder = EdgeUrl::AsWritten
          # support whatever compression is available from server
          f.request :gzip
          f.adapter :net_http
          f.options.timeout = @timeout
        end
      end
    end
  end
end
