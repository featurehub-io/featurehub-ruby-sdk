# frozen_string_literal: true

require "monitor"

module FeatureHub
  module Sdk
    # interface style definition for all edge services
    class EdgeService
      attr_reader :repository

      def initialize(repository, api_keys, edge_url, logger = nil)
        @repository = repository
        @api_keys = api_keys
        @edge_url = edge_url
        @logger = logger
        connected
      end

      # Called when the config starts to use this, as an application's own provider can return the same object again,
      # with which of the repository's connections it is: that may have been replaced already. If this is the one that
      # replaced it too, it stays the newer one, though the older one finished being made later.
      def connected(connection = nil)
        connection ||= @repository.connection if @repository.respond_to?(:connection)
        @connection = [@connection, connection].compact.max
      end

      # abstract
      def poll; end

      # Called when the application asks again for the features of the context it started with. It polls and, if they
      # have not arrived and the connection has not stopped for good, makes another request if the last one failed.
      def ask_again
        poll
      end

      # abstract
      def context_change(new_header) end

      # abstract. A connection that has been closed is never opened again: the config makes another.
      def close; end

      # Called once, before anything else, with the header of the user's current context, if this replaces a connection
      # that was given one or there has been none until now. It makes no request, but the first has to have the header.
      def carry_on(header); end

      # Called when a feature is asked for: only passive polling does anything
      def refresh_if_stale; end

      # Gives the repository a context's features. Returns false if they are not used, as the context has changed, or
      # there is another connection by now. An
      # application's own repository need not know about contexts. The change is the repository's change_of the context,
      # if it is known.
      def notify_features(type, features, source, context, change: nil)
        if @repository.respond_to?(:notify_for)
          return @repository.notify_for(context.to_s, type, features, source,
                                        **{ change: change, connection: @connection }.compact)
        end

        if @repository.respond_to?(:load_for)
          @repository.load_for(context.to_s) { @repository.notify(type, features, source) }
        else
          @repository.notify(type, features, source)
        end
        true
      end

      # Says that there will be no more updates, unless there is another connection by now. The block is run before any
      # listener is told, which can take for ever, to let go of whoever is waiting for this.
      def notify_failed(status, source, &)
        return @repository.connection_ended(@connection, :connection_failed, &) if @connection

        yield if block_given?
        @repository.notify(status, nil, source)
      end

      def notify_stale(&)
        return @repository.connection_ended(@connection, :environment_stale, &) if @connection

        yield if block_given?
        @repository.mark_environment_stale
      end

      # Runs the block if this context is the repository's current one too, and this its connection. Neither can change
      # meanwhile. Returns whether it did.
      def while_current(context, change: nil, &)
        unless @repository.respond_to?(:while_current)
          yield
          return true
        end

        @repository.while_current(context.to_s, **{ change: change, connection: @connection }.compact, &)
      end

      private :notify_features, :notify_failed, :notify_stale, :while_current

      # An application's own edge service need not be one of these. If it fails, the features held are used.
      def self.refresh(edge, logger = nil)
        edge.refresh_if_stale if edge.respond_to?(:refresh_if_stale)
      rescue StandardError => e
        logger&.error("[featurehubsdk] unable to refresh the features: #{EdgeUrl.error_text(e)}")
      end
    end

    # Who a server-evaluated key is for: the user of the first context that is built, or nobody if it has no user key
    class OneUser
      # the header of the context as last built, for a connection made later; nil if there has been none
      attr_reader :header

      def initialize
        @lock = Mutex.new
        @turns = @last_turn = 0
        @header = nil
        @known = false
        @user_key = nil
      end

      # Which build this is, taken as it starts
      def turn
        @lock.synchronize { @turns += 1 }
      end

      # Returns false, having changed nothing, if a build that started later has asked for another context: a listener
      # that is told of something during this one can have changed it again.
      def ask_for(header, turn)
        @lock.synchronize do
          next false if turn < @last_turn && header != @header

          @last_turn = [turn, @last_turn].max
          @header = header
          true
        end
      end

      # Raises an ArgumentError if it is for someone else
      def check(user_key)
        @lock.synchronize do
          unless @known
            @known = true
            @user_key = user_key
          end
          return if @user_key == user_key
        end
        raise ArgumentError, "a server-evaluated API key is for one user, and this context is for another (having no " \
                             "user key is another too): close this config and create a new one for each user, or use " \
                             "a client-evaluated key"
      end
    end

    # central dispatch class for FeatureHub SDK
    class FeatureHubConfig
      FALLBACK_ENVIRONMENT_ID = "569b0129-d53d-4516-a818-9154af601047"

      attr_reader :edge_url, :api_keys, :client_evaluated, :logger, :extra_headers

      # A config with no connection to FeatureHub, whatever FEATUREHUB_EDGE_URL says: its features are only read from a
      # RedisSessionStore or MemcacheSessionStore, which has to be created with it and never writes. Something else has
      # to keep the store up to date: a process with a connection, and the same kind of store.
      #
      # @param api_key [String, nil] client-evaluated key, which names the environment and is not sent anywhere;
      #   FEATUREHUB_CLIENT_API_KEY if nil
      def self.read_only(api_key = nil, repository: nil, logger: nil)
        api_key = ENV.fetch("FEATUREHUB_CLIENT_API_KEY", nil) if api_key.nil? || api_key.strip.empty?
        if api_key.nil? || api_key.strip.empty?
          EdgeUrl.refuse("read-only mode needs an API key, which names the environment")
        end
        EdgeUrl.refuse("read-only mode needs a client-evaluated API key") unless api_key.include?("*")
        if api_key.strip.split("/")[-2].to_s.strip.empty?
          EdgeUrl.refuse("read-only mode needs an API key with an environment id, as nothing is stored without one")
        end

        config = new(nil, [api_key.strip], repository, nil, logger)
        config.send(:only_read, api_key.strip)
        config
      end

      # Whether features are only read from a shared store: see FeatureHubConfig.read_only
      def read_only?
        @read_only
      end

      # Called by a shared store when it is created with a read-only config
      def add_read_only_store(store)
        @read_only_store = store
      end

      def initialize(edge_url = nil, api_keys = nil, repository = nil, edge_provider = nil, logger = nil) # rubocop:disable Metrics/ParameterLists
        @logger = logger
        @repository = repository || FeatureHub::Sdk::FeatureHubRepository.new(nil, @logger)

        @closed = false
        # held to look at and change the connection, but not to use or close it, which can call the application
        @edge_lock = Monitor.new
        @edge_made = @edge_lock.new_cond
        # the thread that is making a connection, if there is one, and what @edge_wanted was when it began
        @edge_maker = nil
        @edge_making = nil
        # changes when the connection is taken away, so that one still being made is not used
        @edge_wanted = 0
        @extra_headers = {}
        @read_only = false
        @read_only_store = nil
        @one_user = OneUser.new

        resolved_url = resolve_edge_url(edge_url)
        resolved_keys = resolve_api_keys(api_keys)

        if resolved_url && resolved_keys && !resolved_keys.empty?
          detect_client_evaluated(resolved_keys)
          @edge_url = EdgeUrl.normalise(resolved_url)
          @api_keys = resolved_keys
          @edge_service_provider = edge_provider || method(:create_default_provider)
        else
          @edge_url = nil
          @api_keys = []
          @client_evaluated = false
          @edge_service_provider = edge_provider || method(:create_null_provider)
        end
      end

      def repository(repo = nil)
        @repository = repo || @repository
      end

      # Headers to send with every request to FeatureHub, for an API gateway or a proxy in front of it. Set them before
      # calling init or creating a context: a connection keeps those it started with.
      def extra_headers=(headers)
        @extra_headers = ExtraHeaders.clean(headers)
      end

      # Whether FeatureHub has rejected the connection, so that there will be no more updates from it
      def connection_failed?
        @repository&.connection_failed? || false
      end

      # Whether FeatureHub has said that it will not update this environment's features again
      def environment_stale?
        @repository&.environment_stale? || false
      end

      # Calls the listener, or the block, with :connection_failed or :environment_stale. See FeatureHubRepository.
      def add_connection_listener(listener = nil, &)
        @repository.add_connection_listener(listener, &)
      end

      # Changes features in FeatureHub, with the first API key
      def feature_updater(timeout: FeatureUpdater::DEFAULT_TIMEOUT)
        raise ArgumentError, "a feature updater needs a connection to FeatureHub" if @edge_url.nil?

        FeatureUpdater.new(@edge_url, @api_keys.first, headers: @extra_headers, timeout: timeout, logger: @logger)
      end

      def feature(key, attrs = nil)
        EdgeService.refresh(@edge_service, @logger)
        @repository.feature(key, attrs)
      end

      def value(key, default_value = nil, attrs = nil)
        EdgeService.refresh(@edge_service, @logger)
        @repository.value(key, default_value, attrs)
      end

      def register_interceptor(interceptor)
        @repository.register_interceptor(interceptor)
      end

      def register_raw_update_listener(listener)
        @repository ||= FeatureHub::Sdk::FeatureHubRepository.new(nil, @logger)
        @repository.register_raw_update_listener(listener)
      end

      def init
        edge_service = get_or_create_edge_service
        # an application's own need not be an EdgeService
        edge_service.respond_to?(:ask_again) ? edge_service.ask_again : edge_service&.poll
        self
      end

      def force_new_edge_service
        take_edge_service&.close
        get_or_create_edge_service
      end

      # rubocop:disable Naming/AccessorMethodName
      def get_or_create_edge_service
        return nil if @closed

        if @read_only && @read_only_store.nil?
          raise ArgumentError,
                "read-only mode needs a RedisSessionStore or MemcacheSessionStore, created with this config"
        end

        # those that are not wanted by the time they are made
        superseded = []
        loop do
          wanted = @edge_lock.synchronize do
            @edge_made.wait(0.1) while wait_for_maker?
            return @edge_service if @edge_service || @closed || (maker? && (@edge_maker == Thread.current || telling?))

            @edge_maker = Thread.current
            @edge_making = @edge_wanted
          end
          edge_service, used = make_edge_service(wanted)
          return edge_service if used

          superseded << edge_service
        end
      ensure
        # an application's own provider can have returned the same object again
        superseded&.compact&.uniq(&:object_id)&.each { |old| old.close unless old.equal?(@edge_service) }
      end
      # rubocop:enable Naming/AccessorMethodName

      def edge_service_provider(edge_provider = nil)
        return nil if @closed
        return @edge_service_provider if edge_provider.nil?

        previous = @edge_lock.synchronize do
          @edge_service_provider = edge_provider
          take_edge_service
        end
        previous&.close

        edge_provider
      end

      # Polls every interval seconds, or once only if it is 0. Without one, it is FEATUREHUB_CONNECT_INTERVAL, or 30.
      def use_polling_edge_service(interval = nil)
        interval ||= ConnectionSettings.new(@logger).interval || ConnectionSettings::DEFAULT_INTERVAL
        interval = Float(interval) if interval.is_a?(String)
        raise ArgumentError, "the polling interval cannot be negative" if interval.negative?

        @interval = interval
        @edge_service_provider = method(:create_polling_edge_provider)
      end

      # Polls only when a feature is asked for, and at most every interval seconds, or once only if it is 0. Without
      # one, it is FEATUREHUB_CONNECT_INTERVAL.
      def use_passive_polling_edge_service(interval = nil)
        @interval = interval ? ConnectionSettings.check_interval(interval) : ConnectionSettings.new(@logger).interval!
        @edge_service_provider = method(:create_passive_polling_edge_provider)
      end

      # Streams, whatever the environment says. It needs a client-evaluated API key.
      def use_streaming_edge_service
        refuse_server_evaluated_streaming
        @edge_service_provider = method(:create_streaming_edge_provider)
      end

      def new_context
        get_or_create_edge_service
        edge_service = -> { @edge_service || get_or_create_edge_service }

        if @client_evaluated
          ClientEvalFeatureContext.new(@repository, edge_service, @logger)
        else
          # without a key nothing is evaluated for anyone
          one_user = @one_user unless @api_keys.empty?
          ServerEvalFeatureContext.new(@repository, edge_service, @logger, one_user: one_user)
        end
      end

      def close
        # first, as the repository has to be told
        close_edge
      ensure
        unless @repository.nil?
          @logger&.info("[featurehubsdk] repository now closed")
          @repository.close
          @repository = nil
        end
      end

      def close_edge
        edge_service = @edge_lock.synchronize do
          return if @closed

          @closed = true
          take_edge_service
        end
        # if one was being made, nothing replaces it
        nothing_made if edge_service.nil?
        @logger&.info("[featurehubsdk] edge now closed")
        edge_service&.close
      end

      def environment_id
        return FALLBACK_ENVIRONMENT_ID if @api_keys.empty?

        parts = @api_keys.first.split("/")
        parts.length == 3 ? parts[1] : parts[0]
      end

      private

      def only_read(api_key)
        @read_only = true
        @edge_url = nil
        @api_keys = [api_key]
        @client_evaluated = true
      end

      # Whether another thread is making the connection that is wanted. One that has been replaced is not waited for.
      def maker?
        @edge_maker&.alive? && (@edge_making == @edge_wanted || @edge_maker == Thread.current)
      end

      # Whoever is making it may be waiting for this thread's work, though not for its connection, but for one thing: a
      # listener that it is telling of a failure can wait for anything. There is no connection yet, then.
      def wait_for_maker?
        maker? && @edge_maker != Thread.current && !telling?
      end

      def telling?
        @repository.respond_to?(:telling?) && @repository.telling?(@edge_maker)
      end

      def take_edge_service
        @edge_lock.synchronize do
          edge_service = @edge_service
          @edge_service = nil
          @edge_wanted += 1
          # what it is still receiving, or an application's own does after it is closed, is too late
          if edge_service
            @repository.connection_detached if @repository.respond_to?(:connection_detached)
          elsif @repository.respond_to?(:connection_superseded)
            @repository.connection_superseded
          end
          edge_service
        end
      end

      # Without the lock, as an application's own provider can wait for a thread that needs it. Returns it, and
      # whether it is used: it is not if the config was closed meanwhile, or is to have another.
      def make_edge_service(wanted)
        begun, connection = begin_connection(wanted)
        return [nil, false] unless begun

        made = create_edge_service(connection)
        return [made, true] if use_edge_service(made, connection, wanted)

        # unless another thread has made one meanwhile
        @repository.connection_not_made(connection, detach: true) if @repository.respond_to?(:connection_not_made)
        [made, false]
      rescue StandardError
        # it had been replaced, but by nothing that anyone is making
        unmade = @edge_lock.synchronize do
          newest_connection if @edge_service.nil? && [nil, Thread.current].include?(@edge_maker)
        end
        # another can have been begun since, which this leaves alone
        nothing_made(unmade) if unmade
        raise
      ensure
        @edge_lock.synchronize do
          @edge_maker = nil if @edge_maker == Thread.current
          @edge_made.broadcast
        end
      end

      # What happened to the last connection still applies
      def nothing_made(*connection)
        @repository.connection_not_made(*connection) if @repository.respond_to?(:connection_not_made)
      end

      def newest_connection
        @repository.newest_connection if @repository.respond_to?(:newest_connection)
      end

      # Returns whether it is still wanted, and which of the repository's connections it is. They are one step, or the
      # repository would take this for the current one though another thread had made a newer one.
      def begin_connection(wanted)
        @edge_lock.synchronize do
          next [false, nil] unless wanted == @edge_wanted

          # an application's own repository need not know about connections
          [true, (@repository.new_connection if !@read_only && @repository.respond_to?(:new_connection))]
        end
      end

      # Returns whether it is still wanted
      def use_edge_service(made, connection, wanted)
        @edge_lock.synchronize do
          next false unless wanted == @edge_wanted

          @edge_service = made
          @repository.connection_made(connection) if connection && @repository.respond_to?(:connection_made)
          true
        end
      end

      def create_edge_service(connection)
        return create_null_provider(@repository, @api_keys, @edge_url, @logger) if @read_only

        while_making(connection) do
          edge_service = @edge_service_provider.call(@repository, @api_keys, @edge_url, @logger)
          raise ArgumentError, "the edge service provider returned nothing" if edge_service.nil?

          # nor need its own edge service be one of these
          edge_service.connected(connection) if edge_service.respond_to?(:connected)
          carry_on(edge_service, connection) if edge_service.respond_to?(:carry_on)
          edge_service
        end
      rescue StandardError
        @repository.connection_not_made(connection) if @repository.respond_to?(:connection_not_made)
        raise
      end

      # What the first request brings is this context's, before it is built again. If a listener is told of something
      # meanwhile, and changes it, there is nothing yet to tell but this.
      def carry_on(edge_service, connection)
        header = nil
        until header == @one_user.header
          header = @one_user.header
          while_connected(connection) do
            @repository.context_changed(header) if @repository.respond_to?(:context_changed)
          end
          edge_service.carry_on(header)
        end
      end

      # What is made meanwhile is this connection's, though another thread can have replaced it already
      def while_making(connection, &)
        return yield unless connection && @repository.respond_to?(:while_making)

        @repository.while_making(connection, &)
      end

      # Another thread can have replaced it already
      def while_connected(connection, &)
        return yield unless connection && @repository.respond_to?(:while_connected)

        @repository.while_connected(connection, &)
      end

      def create_polling_edge_provider(repo, api_keys, edge_url, logger)
        FeatureHub::Sdk::PollingEdgeService.new(repo, api_keys, edge_url, @interval, logger, headers: @extra_headers)
      end

      def create_passive_polling_edge_provider(repo, api_keys, edge_url, logger)
        FeatureHub::Sdk::PassivePollingEdgeService.new(repo, api_keys, edge_url, @interval, logger,
                                                       headers: @extra_headers)
      end

      def create_streaming_edge_provider(repo, api_keys, edge_url, logger)
        FeatureHub::Sdk::StreamingEdgeService.new(repo, api_keys, edge_url, logger, headers: @extra_headers)
      end

      def refuse_server_evaluated_streaming
        return if @client_evaluated || @api_keys.empty?

        raise ArgumentError, "a server-evaluated API key cannot be used for streaming: use polling, or a " \
                             "client-evaluated key"
      end

      def create_default_provider(repo, api_keys, edge_url, logger)
        settings = ConnectionSettings.new(logger)
        case settings.mode
        when "active"
          use_polling_edge_service(settings.interval!)
        when "passive"
          use_passive_polling_edge_service(settings.interval!)
        when "streaming"
          if ConnectionSettings.env(ConnectionSettings::INTERVAL)
            logger&.warn("[featurehubsdk] #{ConnectionSettings::INTERVAL} is not used by streaming")
          end
          use_streaming_edge_service
        else
          unless @client_evaluated
            logger&.error("[featurehubsdk] a server-evaluated API key should be used with polling " \
                          "(use_polling_edge_service): when streaming, building a context with attributes fails")
          end
          return create_streaming_edge_provider(repo, api_keys, edge_url, logger)
        end
        @edge_service_provider.call(repo, api_keys, edge_url, logger)
      end

      def resolve_edge_url(edge_url)
        edge_url.nil? || edge_url.strip.empty? ? ConnectionSettings.env("FEATUREHUB_EDGE_URL") : edge_url
      end

      def resolve_api_keys(api_keys)
        return api_keys if api_keys.is_a?(Array) && !api_keys.empty?

        [ConnectionSettings.env("FEATUREHUB_CLIENT_API_KEY") || ConnectionSettings.env("FEATUREHUB_SERVER_API_KEY")]
          .compact
      end

      def create_null_provider(repo, api_keys, edge_url, logger)
        EdgeService.new(repo, api_keys, edge_url, logger)
      end

      def detect_client_evaluated(api_keys)
        @client_evaluated = !api_keys.detect { |k| k.include?("*") }.nil?
        if api_keys.detect { |k| (@client_evaluated && !k.include?("*")) || (!@client_evaluated && k.include?("*")) }
          EdgeUrl.refuse("api keys must all be of one type", RuntimeError)
        end
      end
    end
  end
end
