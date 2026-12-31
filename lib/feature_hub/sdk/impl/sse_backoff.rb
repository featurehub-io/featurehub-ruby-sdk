# frozen_string_literal: true

module FeatureHub
  module Sdk
    module Impl
      # Replaces the backoff of SSE::Client, whose longest delay and multiplier cannot be set, and which reconnects in a
      # tight loop if the server says retry: 0. It has the same methods, and as there, half of each delay is random and
      # a connection that lasts a minute starts the delays again.
      class SseBackoff
        INITIAL = 1.0
        MAXIMUM = 30.0
        MULTIPLIER = 2.0
        # No setting may make it reconnect in a tight loop
        MINIMUM = 0.1
        RESET_AFTER = 60

        # The least the server's retry: field can ask for, as in featurehub-protocol.yaml
        SERVER_MINIMUM = 1.0

        attr_reader :base_interval

        def initialize(initial: nil, maximum: nil, multiplier: nil)
          @base_interval = initial || INITIAL
          @maximum = maximum || MAXIMUM
          @multiplier = multiplier || MULTIPLIER
          @attempts = 0
          @connected_at = nil
        end

        # Called with the server's retry: field, in seconds
        def base_interval=(seconds)
          @base_interval = [seconds, SERVER_MINIMUM].max
        end

        def next_interval
          @attempts = 0 if @connected_at && now - @connected_at >= RESET_AFTER
          @connected_at = nil
          # stops growing once at the maximum, so that it cannot overflow
          target = [@base_interval * (@multiplier**@attempts), @maximum].min
          @attempts += 1 if target < @maximum
          [(target / 2) + (rand * target / 2), MINIMUM].max
        end

        def mark_success
          @connected_at = now
        end

        private

        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end
