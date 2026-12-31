# frozen_string_literal: true

module FeatureHub
  module Sdk
    # Polls only when a feature is asked for, through a context or the config, and the last request ended at least the
    # interval ago. It has no timer, so it does nothing while the application is idle. The caller waits for the request.
    class PassivePollingEdgeService < PollingEdgeService
      def initialize(repository, api_keys, edge_url, interval, logger = nil, headers: {}) # rubocop:disable Metrics/ParameterLists
        super
        @closed = false
        @requested_at = nil
      end

      def poll
        request_if_stale
      end

      def refresh_if_stale
        # before there is a context, FeatureHub would evaluate the features for nobody
        return if @requested_at.nil? && @context.nil? && @api_keys.none? { |key| key.include?("*") }

        request_if_stale
      end

      def update_interval(interval)
        @interval = interval
      end

      def close
        @closed = true
        super
      end

      def active
        !@closed && !@stopped
      end

      private

      def request_if_stale
        # an application's own repository can read a feature while it is being given them
        return if @request_lock.mon_owned? || !stale?

        # one request at a time; those who waited for it find the features fresh
        return unless enter_request_lock

        begin
          request if stale?
        ensure
          @request_lock.exit
        end
      end

      # Waits for no longer than a request may take, as there can be several to wait for. Returns whether it is held.
      def enter_request_lock
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        until @request_lock.try_enter
          return false unless active
          return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= @timeout

          sleep(0.01)
        end
        true
      end

      # Whatever the interval
      def fetch_context
        request
      end

      # With an interval of 0 there is only the first request
      def stale?
        return false unless active

        @requested_at.nil? || (@interval.positive? && now - @requested_at >= @interval)
      end

      # A failure is not tried again until the interval has passed, either
      def request
        get_updates
      ensure
        @requested_at = now
      end
    end
  end
end
