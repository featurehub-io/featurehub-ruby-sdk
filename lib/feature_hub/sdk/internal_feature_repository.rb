# frozen_string_literal: true

module FeatureHub
  module Sdk
    # surface features of a repository that must be implemented for any repository wrapper
    class InternalFeatureRepository
      def feature(_key)
        nil
      end

      def value(_key, default_value = nil, _attrs = nil)
        default_value
      end

      def find_interceptor(_feature_key, _feature_state = nil)
        [false, nil]
      end

      def ready?
        false
      end

      def not_ready!; end

      def apply(_strategies, _key, _feature_id, _context)
        Applied.new(false, nil)
      end

      def notify(status, data, source = "unknown"); end

      def connection_failed?
        false
      end

      def environment_stale?
        false
      end

      def mark_environment_stale; end

      def new_connection; end

      # Called if it could not be made after all
      def connection_not_made(_connection = nil, detach: false); end

      # Called with the header of a context that has been built, before its features are asked for
      def context_changed(_header); end

      # Called with the header of the context whose features the block gives to the repository
      def load_for(_header)
        yield
      end

      # Whether the features held are those of the context with this header, if it is known whose they are
      def loaded_for?(_header)
        true
      end

      def add_connection_listener(listener = nil, &); end
    end
  end
end
