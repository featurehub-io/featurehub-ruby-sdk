# frozen_string_literal: true

module FeatureHub
  module Sdk
    # How to connect to FeatureHub, where the application has not said so in code, from the environment variables of
    # featurehub-protocol.yaml providers.environment_variables. A blank variable counts as not set.
    class ConnectionSettings
      TYPE = "FEATUREHUB_CONNECT_TYPE"
      INTERVAL = "FEATUREHUB_CONNECT_INTERVAL"
      MODES = %w[active passive streaming].freeze
      # Only used if neither of the above is set
      LEGACY_INTERVALS = %w[FEATUREHUB_POLL_INTERVAL FEATUREHUB_POLLING_INTERVAL].freeze

      POLL_TIMEOUT = "FEATUREHUB_POLLING_REQ_TIMEOUT"
      LEGACY_POLL_TIMEOUT = "FEATUREHUB_POLL_HTTP_TIMEOUT"
      DEFAULT_POLL_TIMEOUT = 12
      DEFAULT_INTERVAL = 30
      MINIMUM_INTERVAL = 5

      # The same in every SDK, so the unit is required
      DURATION = /\A(?:0|(\d+(?:\.\d+)?)(ms|s|m|h))\z/
      SECONDS = { "ms" => 0.001, "s" => 1, "m" => 60, "h" => 3600 }.freeze
      MULTIPLIER = /\A\d+(?:\.\d+)?\z/

      # Edge can be silent for this long on a healthy connection
      QUIET_SECONDS = 300

      # The value of a variable, or nil if it is not set
      def self.env(name)
        value = ENV.fetch(name, "").strip
        value.empty? ? nil : value
      end

      # The seconds in a duration such as 30s, 500ms or 1.5h; nil if it is not one
      def self.seconds(text)
        match = DURATION.match(text)
        match && (match[1] ? match[1].to_f * SECONDS[match[2]] : 0.0)
      end

      # Raises an ArgumentError unless it is 0 (poll once), or long enough not to poll a server too often
      def self.check_interval(seconds, name = "the polling interval")
        minimum = env("FEATUREHUB_TEST_POLLING")&.downcase == "true" ? 0 : MINIMUM_INTERVAL
        return seconds if seconds.zero? || (seconds.positive? && seconds >= minimum)

        raise ArgumentError, "#{name} must be 0 (poll once) or at least #{MINIMUM_INTERVAL} seconds"
      end

      def initialize(logger = nil)
        @logger = logger
      end

      # active, passive or streaming; nil if the environment does not choose
      def mode
        type = env(TYPE)&.downcase
        raise ArgumentError, "#{TYPE} must be active, passive or streaming" unless type.nil? || MODES.include?(type)

        type || ("active" if ([INTERVAL] + LEGACY_INTERVALS).any? { |name| env(name) })
      end

      # The interval in seconds, or nil if there is none
      def interval
        text = env(INTERVAL)
        return legacy_interval if text.nil?

        seconds = self.class.seconds(text)
        raise ArgumentError, "#{INTERVAL} must be a number and a unit, such as 30s: #{text}" if seconds.nil?

        self.class.check_interval(seconds, INTERVAL)
      end

      # The interval, where there has to be one
      def interval!
        interval || begin
          ignored = LEGACY_INTERVALS.find { |name| env(name) }
          raise ArgumentError, "polling needs an interval, in code or as #{INTERVAL}" \
                               "#{" (#{ignored} is not used with #{TYPE})" if ignored}"
        end
      end

      # How long a polling request may take, in seconds
      def poll_timeout
        timeout = duration(POLL_TIMEOUT)
        return timeout if timeout

        legacy = env(LEGACY_POLL_TIMEOUT)
        deprecated(LEGACY_POLL_TIMEOUT, POLL_TIMEOUT) if legacy
        legacy ? legacy.to_i : DEFAULT_POLL_TIMEOUT
      end

      # The options for SSE::Client that are set
      def sse_options
        read_timeout = duration("FEATUREHUB_SSE_READ_TIMEOUT")
        if read_timeout && read_timeout <= QUIET_SECONDS
          @logger&.warn("[featurehubsdk] FEATUREHUB_SSE_READ_TIMEOUT should be more than 5m, as FeatureHub may send " \
                        "nothing for that long")
        end
        { connect_timeout: duration("FEATUREHUB_SSE_CONNECT_TIMEOUT"), read_timeout: read_timeout,
          reconnect_time: retry_delay("FEATUREHUB_SSE_INITIAL_RETRY_DELAY") }.compact
      end

      # How long to wait between attempts to connect a stream; nil to leave it to SSE::Client, as nothing is set
      # that it has no option for
      def sse_backoff
        maximum = retry_delay("FEATUREHUB_SSE_MAX_RETRY_DELAY")
        multiplier = backoff_multiplier
        return nil unless maximum || multiplier

        Impl::SseBackoff.new(initial: retry_delay("FEATUREHUB_SSE_INITIAL_RETRY_DELAY"), maximum: maximum,
                             multiplier: multiplier)
      end

      private

      def env(name)
        self.class.env(name)
      end

      def legacy_interval
        return nil if env(TYPE) || env(INTERVAL)

        name = LEGACY_INTERVALS.find { |n| env(n) }
        return nil if name.nil?

        text = env(name)
        # 0 is now to poll once, which a mistake must not be taken for
        raise ArgumentError, "#{name} must be a number of seconds: #{text}" unless text.match?(/\A\d/)

        deprecated(name, INTERVAL)
        text.to_i
      end

      def deprecated(name, replacement)
        @logger&.warn("[featurehubsdk] #{name} is deprecated: use #{replacement}, with a unit, such as 30s")
      end

      # A timeout in seconds. One that is not a duration, or is 0, is logged and not used.
      def duration(name, zero: false)
        text = env(name)
        return nil if text.nil?

        seconds = self.class.seconds(text)
        return seconds if seconds&.positive? || (zero && seconds)

        ignored(name, text)
      end

      def retry_delay(name)
        delay = duration(name, zero: true)
        delay && [delay, Impl::SseBackoff::MINIMUM].max
      end

      def backoff_multiplier
        text = env("FEATUREHUB_SSE_BACKOFF_MULTIPLIER")
        return nil if text.nil?
        return text.to_f if MULTIPLIER.match?(text) && text.to_f >= 1

        ignored("FEATUREHUB_SSE_BACKOFF_MULTIPLIER", text)
      end

      def ignored(name, text)
        @logger&.warn("[featurehubsdk] ignored #{name}, which is not valid: #{text}")
        nil
      end
    end
  end
end
