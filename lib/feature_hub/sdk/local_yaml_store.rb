# frozen_string_literal: true

require "digest"
require "json"
require "securerandom"
require_relative "local_yaml_file"

module FeatureHub
  module Sdk
    # Reads feature flags from a local YAML file and loads them into a FeatureHubRepository,
    # allowing the SDK to operate without a FeatureHub Edge server.
    # Implements RawUpdateFeatureListener but silently ignores all incoming update callbacks —
    # the file is the single source of truth and is read exactly once at initialization.
    #
    # Expected YAML format (same as LocalYamlValueInterceptor):
    #   flagValues:
    #     MY_FLAG: true
    #     MY_STRING: "hello"
    #     MY_NUMBER: 42
    class LocalYamlStore < RawUpdateFeatureListener
      SOURCE = "local-yaml"

      # The file can be given as either argument
      def initialize(repository, path = nil, filename: nil, logger: nil)
        super()
        @environment_id = SecureRandom.uuid
        values = LocalYamlFile.new(filename || path, logger).flag_values
        return if values.nil?

        repository.notify("features", values.map { |key, value| build_feature_state(key, value) }, SOURCE)
      end

      private

      # The id is always the same for a key, and version 0 gives way to any version from FeatureHub
      def build_feature_state(key, value)
        {
          "id" => Digest::SHA256.hexdigest(key)[0, 8],
          "key" => key,
          "l" => false,
          "version" => 0,
          "type" => feature_type(value),
          "value" => cast_value(value),
          "environmentId" => @environment_id
        }
      end

      def feature_type(value)
        case value
        when true, false then FeatureValueType::BOOLEAN
        when Integer, Float then FeatureValueType::NUMBER
        when Hash, Array then FeatureValueType::JSON
        else FeatureValueType::STRING
        end
      end

      def cast_value(value)
        case value
        when true, false, nil then value
        when Integer, Float then value.to_f
        when Hash, Array then LocalYamlFile.json(value)
        else LocalYamlFile.text(value)
        end
      end
    end
  end
end
