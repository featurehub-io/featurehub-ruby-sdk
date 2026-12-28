# frozen_string_literal: true

require "date"
require "json"
require "yaml"
require_relative "context_header"

module FeatureHub
  module Sdk
    # The file LocalYamlStore and LocalYamlValueInterceptor share: a map, flagValues, from feature key to value
    class LocalYamlFile
      DEFAULT = "featurehub-features.yaml"

      attr_reader :path

      # How a value is written as a string: 3.0 is "3", as in FeatureHub
      def self.text(value)
        value.is_a?(Date) && !value.is_a?(DateTime) ? value.iso8601 : ContextHeader.wire_value(value)
      end

      # The value as JSON text, or nil if it cannot be (it has .nan, .inf or itself in it)
      def self.json(value)
        value.to_json
      rescue JSON::JSONError
        nil
      end

      def initialize(filename = nil, logger = nil)
        from_env = ENV.fetch("FEATUREHUB_LOCAL_YAML", DEFAULT).to_s.strip
        @path = filename || (from_env.empty? ? DEFAULT : from_env)
        @logger = logger
      end

      # The values by key, or nil if the file is missing or cannot be read
      def flag_values
        return nil unless File.exist?(@path)

        # YAML reads an unquoted 2026-01-31 as a date
        data = YAML.safe_load_file(@path, permitted_classes: [Date, Time], aliases: true)
        data = {} if data.nil?
        values = data["flagValues"] if data.is_a?(Hash)
        values = {} if values.nil? && data.is_a?(Hash)
        return unreadable("flagValues is not a map") unless values.is_a?(Hash)

        values.transform_keys(&:to_s)
      rescue Psych::SyntaxError => e
        unreadable("#{e.class} at line #{e.line}")
      rescue StandardError => e
        # not its message, which can quote the file
        unreadable(e.class)
      end

      # Changes when the file does; nil if there is no file
      def fingerprint
        stat = File.stat(@path)
        [stat.ftype, stat.mtime, stat.size]
      rescue SystemCallError
        nil
      end

      private

      def unreadable(reason)
        @logger&.error("[featurehubsdk] unable to read features from #{@path}: #{reason}")
        nil
      end
    end
  end
end
