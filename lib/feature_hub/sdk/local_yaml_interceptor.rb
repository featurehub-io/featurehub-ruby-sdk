# frozen_string_literal: true

require "json"
require "concurrent-ruby"
require_relative "local_yaml_file"

module FeatureHub
  module Sdk
    # Reads feature flag overrides from a local YAML file.
    # The file path is read from FEATUREHUB_LOCAL_YAML or defaults to featurehub-features.yaml.
    # Pass watch: true to reload the file automatically when it changes.
    # Expected format:
    #   flagValues:
    #     MY_FLAG: true
    #     MY_STRING: "hello"
    class LocalYamlValueInterceptor < ValueInterceptor
      NUMBER = /\A[+-]?[0-9]+(\.[0-9]+)?\z/
      NOT_MATCHED = [false, nil].freeze

      private_constant :NUMBER, :NOT_MATCHED

      def initialize(opts = nil)
        super()
        opts ||= {}
        @logger = opts[:logger]
        @file = LocalYamlFile.new(opts[:filename], @logger)
        @mutex = Mutex.new
        @fingerprint = @file.fingerprint
        @flag_values = @file.flag_values || {}
        @logger&.debug("[featurehubsdk] loaded #{@flag_values.size} feature override(s) from #{@file.path}")
        @watcher = nil

        return unless opts[:watch]

        watch_interval = opts[:watch_interval] || 5
        @watcher = Concurrent::TimerTask.new(execution_interval: watch_interval, run_now: false) do
          reload_if_changed
        end
        @watcher.execute
      end

      def intercepted_value(feature_key, _repository, feature_state)
        key = feature_key.to_s
        flag_values = @mutex.synchronize { @flag_values }
        return NOT_MATCHED unless flag_values.key?(key)

        value = flag_values[key]
        return [true, value.is_a?(Integer) ? value.to_f : value] if feature_state.nil?

        convert(value, feature_state["type"])
      end

      def close
        return if @watcher.nil?

        @watcher.shutdown
        @watcher = nil
      end

      private

      def reload_if_changed
        fingerprint = @file.fingerprint
        return if fingerprint == @fingerprint

        @fingerprint = fingerprint
        new_values = @file.flag_values || {}
        @logger&.debug("[featurehubsdk] reloaded #{new_values.size} feature override(s) from #{@file.path}")
        @mutex.synchronize { @flag_values = new_values }
      end

      # The value as the feature's type. One that makes no sense for the type does not override the feature.
      def convert(value, type)
        case type
        when FeatureValueType::BOOLEAN then boolean(value)
        when FeatureValueType::NUMBER then number(value)
        when FeatureValueType::STRING then string(value)
        when FeatureValueType::JSON then json(value)
        else NOT_MATCHED
        end
      end

      def boolean(value)
        case value.to_s.downcase
        when "true" then [true, true]
        when "false" then [true, false]
        else NOT_MATCHED
        end
      end

      def number(value)
        value.is_a?(Numeric) || (value.is_a?(String) && NUMBER.match?(value)) ? [true, value.to_f] : NOT_MATCHED
      end

      def json(value)
        return [true, nil] if value.nil?

        text = value.is_a?(String) ? value : LocalYamlFile.json(value)
        return NOT_MATCHED if text.nil?

        JSON.parse(text)
        [true, text]
      rescue JSON::ParserError
        NOT_MATCHED
      end

      def string(value)
        case value
        when nil, Hash, Array then NOT_MATCHED
        else [true, LocalYamlFile.text(value)]
        end
      end
    end
  end
end
