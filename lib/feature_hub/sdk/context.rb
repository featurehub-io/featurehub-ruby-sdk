# frozen_string_literal: true

require "json"

module FeatureHub
  module Sdk
    module ContextKeys
      USERKEY = :userkey
      SESSION = :session
      COUNTRY = :country
      PLATFORM = :platform
      DEVICE = :device
      VERSION = :version
    end

    # the context holding user data
    class ClientContext
      attr_reader :repo

      WELL_KNOWN_KEY_METHODS = {
        ContextKeys::USERKEY => :user_key,
        ContextKeys::SESSION => :session_key,
        ContextKeys::COUNTRY => :country,
        ContextKeys::PLATFORM => :platform,
        ContextKeys::DEVICE => :device,
        ContextKeys::VERSION => :version
      }.freeze

      def initialize(repo, attrs = nil)
        @repo = repo
        @attributes = {}
        # those given as lists, which are not the same as one value for a percentage
        @lists = Set.new
        assign(attrs) if attrs
      end

      def user_key(value)
        set(ContextKeys::USERKEY, value)
        self
      end

      def session_key(value)
        set(ContextKeys::SESSION, value)
        self
      end

      def country(value)
        set(ContextKeys::COUNTRY, value)
        self
      end

      def device(value)
        set(ContextKeys::DEVICE, value)
        self
      end

      def platform(value)
        set(ContextKeys::PLATFORM, value)
        self
      end

      def version(value)
        set(ContextKeys::VERSION, value)
        self
      end

      # this takes an array parameter
      def attribute_value(key, values)
        return self if key.nil? || key.to_s.empty?

        # an empty list is kept: a date that has no value is not the same as no date, which is taken to be now
        if [nil, "", {}].include?(values)
          @attributes.delete(key.to_sym)
        else
          store(key.to_sym, values)
        end

        self
      end

      def assign(attrs)
        attrs.each do |key, value|
          sym_key = key.to_sym
          method_name = WELL_KNOWN_KEY_METHODS[sym_key]
          if method_name
            send(method_name, value)
          else
            attribute_value(sym_key, value)
          end
        end
        self
      end

      def clear
        @attributes = {}
        self
      end

      def get_attr(key, default_val = nil)
        (@attributes[key.to_sym] || [default_val]).compact
      end

      # Whether the context has the attribute, even if only as a list without values
      def attribute?(key)
        @attributes.key?(key.to_sym)
      end

      # Whether the attribute was given as a list
      def list?(key)
        attribute?(key) && @lists.include?(key.to_sym)
      end

      # Whether the attribute was given as a list with nothing in it, not even nil
      def empty_list?(key)
        @attributes[key.to_sym] == []
      end

      def default_percentage_key
        name = [ContextKeys::SESSION, ContextKeys::USERKEY].find { |key| attribute?(key) }
        name && get_attr(name).map { |value| ContextHeader.wire_value(value) }.join(",")
      end

      def enabled?(key)
        feature(key).enabled?
      end

      def feature(key)
        @repo.feature(key).with_context(self)
      end

      def set?(key)
        feature(key).set?
      end

      def number(key)
        feature(key).number
      end

      def string(key)
        feature(key).string
      end

      def json(key)
        data = feature(key).raw_json
        return JSON.parse(data) if data

        nil
      end

      def raw_json(key)
        feature(key).raw_json
      end

      def flag(key)
        feature(key).flag
      end

      def boolean(key)
        feature(key).boolean
      end

      def exists?(key)
        feature(key).exists?
      end

      def build
        self
      end

      def build_sync
        self
      end

      private

      def set(key, value)
        value.nil? ? @attributes.delete(key) : store(key, value)
      end

      def store(key, value)
        list = value.is_a?(Array)
        list ? @lists.add(key) : @lists.delete(key)
        @attributes[key] = list ? value : [value]
      end

      # A config gives a Proc for its connection at the time, which is nil once it is closed
      def connection
        @edge.is_a?(Proc) ? @edge.call : @edge
      end
    end

    # represents the strategies being evaluated locally
    class ClientEvalFeatureContext < ClientContext
      def initialize(repo, edge, logger = nil)
        super(repo)

        @edge = edge
        @logger = logger
      end

      def build
        connection&.poll
        self
      end

      def build_sync
        self
      end

      def feature(key)
        EdgeService.refresh(connection, @logger)
        super
      end
    end

    # context used when evaluating server side
    class ServerEvalFeatureContext < ClientContext
      # one_user is shared by all the contexts of a config; nil if they can be for anyone
      def initialize(repo, edge, logger = nil, one_user: OneUser.new)
        super(repo)

        @one_user = one_user
        # the attributes as last built
        @built = [{}, Set.new]

        @edge = edge
        @logger = logger
        @old_header = nil
        # the connection that was given it
        @told = nil
      end

      # Raises an ArgumentError, and puts the attributes back as they were, if they are another user's
      def build
        turn = @one_user&.turn
        edge = connection
        new_header = ContextHeader.x_featurehub_header(@attributes)
        # a connection that cannot be given a context says nothing about whose it is
        edge.check_context(new_header) if edge.respond_to?(:check_context)
        check_user
        @one_user&.ask_for(new_header, turn)
        # one that was made meanwhile may have been given the last header
        edge = connection

        return self if superseded?(new_header)

        if edge.nil?
          # it is closed, so the features held are not this context's unless it is the last one's
          @old_header = new_header
        elsif @old_header.nil? && new_header.empty? && !another_context?(edge)
          edge.respond_to?(:ask_again) ? edge.ask_again : edge.poll
        else
          change_context(edge, new_header)
        end

        self
      end

      def build_sync
        build
      end

      def feature(key)
        EdgeService.refresh(connection, @logger)
        state = super
        return state unless @repo.respond_to?(:loaded_for?)

        ContextFeatureState.new(key, @repo, state, self) { held_features }
      end

      private

      def check_user
        user_key = get_attr(ContextKeys::USERKEY).map { |value| ContextHeader.wire_value(value) }.join(",")
        @one_user&.check(user_key.empty? ? nil : user_key)
        @built = [copy_of(@attributes), @lists.dup]
      rescue ArgumentError
        @attributes = copy_of(@built.first)
        @lists = @built.last.dup
        raise
      end

      # The application may change a list, or text, that it gave
      def copy_of(attributes)
        attributes.transform_values { |values| values.map(&:dup) }
      end

      # What identifies the features held, if they are for the attributes as last built
      def held_features
        header = @old_header.to_s
        load = @repo.respond_to?(:load_count) ? @repo.load_count : 0
        [header, load] if @repo.loaded_for?(header)
      end

      def another_context?(edge)
        edge.respond_to?(:current_context?) && !edge.current_context?("")
      end

      # Whether the user's context has been changed again since this was built, by a listener that was told of something
      # meanwhile, or by another thread. Then nobody is told of this one, until it is built again.
      def superseded?(new_header)
        return false if @one_user.nil? || @one_user.header == new_header

        # unless it was these attributes that were changed
        if ContextHeader.x_featurehub_header(@attributes) == new_header
          @old_header = new_header
          @told = nil
        end
        true
      end

      def change_context(edge, new_header)
        # another context may have asked for the same since, or for its own
        knows_context = edge.respond_to?(:current_context?)
        current = knows_context && edge.current_context?(new_header)
        return if !knows_context && new_header == @old_header && edge.equal?(@told)

        @old_header = new_header
        @told = edge
        # it was given this context as it was made
        return if !knows_context && @repo.respond_to?(:answered?) && @repo.answered?(new_header)

        wanted = -> { @one_user.nil? || @one_user.header == new_header }
        # first, so that nothing for the last context can make it ready again
        @repo.context_changed(new_header, &wanted) if @repo.respond_to?(:context_changed)
        # an application's own can have changed it again
        return if superseded?(new_header)

        # the SDK's own does this as the context changes: here, it could undo the arrival of the new features
        @repo.not_ready! unless current || @repo.respond_to?(:change_of)
        # if it is the current one, this waits for its features, or asks again if they could not be fetched
        edge.context_change(new_header, &wanted)
      rescue StandardError
        # it is told again when this is next built, though the context is the same
        @told = nil
        raise
      end
    end
  end
end
