# frozen_string_literal: true

module FeatureHub
  module Sdk
    # represents internal state of a feature
    class FeatureStateHolder
      attr_reader :key, :internal_feature_state, :encoded_strategies

      def initialize(key, repo, feature_state = nil, parent_state = nil, ctx = nil)
        @key = key.to_sym
        @parent_state = parent_state
        @ctx = ctx
        @repo = repo
        @encoded_strategies = []

        if feature_state
          _set_feature_state(feature_state)
        else
          @internal_feature_state = {}
        end
      end

      def locked?
        fs = feature_state
        fs["l"] || false
      end

      def exists?(top_feature = nil)
        fs = top_feature || feature_state
        !fs.empty?
      end

      def present?
        exists?
      end

      def id
        exists? ? @internal_feature_state["id"] : nil
      end

      def feature_type
        fs = feature_state
        exists?(fs) ? fs["type"] : nil
      end

      def feature_properties
        fs = feature_state
        (exists?(fs) ? fs["fp"] : {}) || {}
      end

      def with_context(ctx)
        FeatureStateHolder.new(@key, @repo, nil, self, ctx)
      end

      def update_feature_state(feature_state)
        _set_feature_state(feature_state)
      end

      def feature_state
        top_feature_state.internal_feature_state
      end

      def value
        get_value(feature_type)
      end

      def version
        fs = feature_state
        exists?(fs) ? fs["version"] : -1
      end

      def string
        get_value(FeatureValueType::STRING)
      end

      def number
        get_value(FeatureValueType::NUMBER)
      end

      def raw_json
        get_value(FeatureValueType::JSON)
      end

      def boolean
        get_value(FeatureValueType::BOOLEAN)
      end

      def flag
        boolean
      end

      def enabled?
        boolean == true
      end

      def set?
        !value.nil?
      end

      def phantom?
        return @parent_state&.phantom? unless @parent_state.nil?

        @internal_feature_state.empty?
      end

      def top_feature_state
        return @parent_state&.top_feature_state if @parent_state

        self
      end

      private

      def _feature_state
        @internal_feature_state
      end

      def _set_feature_state(feature_state)
        @internal_feature_state = feature_state || {}
        found_strategies = @internal_feature_state["strategies"] || []
        @encoded_strategies = found_strategies.map { |s| FeatureHub::Sdk::Impl::RolloutStrategy.new(s) }
      end

      def get_value(feature_type)
        unless locked?
          matched, intercept_value = @repo.find_interceptor(@key, top_feature_state.feature_state)

          return intercept_value if matched
        end

        fs = top_feature_state

        state = fs.internal_feature_state

        return nil if state.nil?

        return nil if fs.nil? || (!feature_type.nil? && fs.feature_type != feature_type)

        if @ctx
          matched = @repo.apply(fs.encoded_strategies, @key, fs.id, @ctx)

          return matched.value if matched.matched
        end

        state["value"]
      end
    end

    # A feature as a server-evaluated context sees it: missing, unless the features held are for its attributes
    class ContextFeatureState < FeatureStateHolder
      # The block returns what identifies the features held if they are, and otherwise nil
      def initialize(key, repo, parent_state, ctx, &held)
        super(key, repo, nil, parent_state, ctx)
        @held = held
      end

      def top_feature_state
        loop do
          held = @held.call
          state = @parent_state.feature_state if held
          # the attributes, and the features, could have changed in between
          return FeatureStateHolder.new(@key, @repo, state) if held == @held.call
        end
      end

      def phantom?
        !exists?
      end
    end
  end
end
