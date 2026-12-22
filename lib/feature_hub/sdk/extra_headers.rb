# frozen_string_literal: true

module FeatureHub
  module Sdk
    # Headers an application adds to every request to FeatureHub, for an API gateway or proxy in front of it
    module ExtraHeaders
      # The SDK's own, whether or not it is sending them: one of these could pin the features to an old context
      RESERVED = %w[x-featurehub if-none-match last-event-id].freeze

      module_function

      def clean(headers)
        (headers || {}).to_h { |name, value| [name.to_s, value.to_s] }
                       .reject { |name, _| RESERVED.include?(name.downcase) }
                       .freeze
      end
    end
  end
end
