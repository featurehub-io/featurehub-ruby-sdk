# frozen_string_literal: true

module FeatureHub
  module Sdk
    # What an application's own edge service gives the repository for one context: see
    # FeatureHubRepository#receiver_for. Once the user's attributes change it ignores everything, as features that
    # arrive late would be taken for those of the new ones.
    class ContextReceiver
      # The context's x-featurehub header
      attr_reader :context

      def initialize(repository, context)
        @repository = repository
        @context = context.to_s
        # nil if it is not the current one already
        @change = repository.change_of(@context)
      end

      # As FeatureHubRepository#notify. Returns whether the context is still the current one.
      def notify(status, data, source = "unknown")
        @repository.notify_for(@context, status, data, source, change: @change)
      end

      # As FeatureHubRepository#mark_environment_stale. Returns whether the context is still the current one.
      def mark_environment_stale
        @repository.mark_environment_stale_for(@context, change: @change)
      end

      def current?
        !@change.nil? && @repository.change_of(@context) == @change
      end
    end
  end
end
