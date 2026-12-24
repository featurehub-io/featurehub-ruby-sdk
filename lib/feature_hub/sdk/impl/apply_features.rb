# frozen_string_literal: true

require_relative "../context_header"

module FeatureHub
  module Sdk
    module Impl
      # represents the application of a match, either successfully or not
      class Applied
        attr_reader :matched, :value

        def initialize(matched, value)
          @matched = matched
          @value = value
        end
      end

      # full mechanism for applying client side evaluation
      class ApplyFeature
        def initialize(percent_calculator = nil, matcher_repository = nil)
          @percentage_calculator = percent_calculator || FeatureHub::Sdk::Impl::Murmur3PercentageCalculator.new
          @matcher_repository = matcher_repository || FeatureHub::Sdk::Impl::MatcherRegistry.new
        end

        def apply(strategies, _key, feature_value_id, context)
          return Applied.new(false, nil) if context.nil? || strategies.nil? || strategies.empty?

          percentage = nil
          percentage_key = nil
          base_percentage = Hash.new(0)
          default_percentage_key = context.default_percentage_key
          default_percentage_key = nil if default_percentage_key.to_s.empty?

          strategies.each do |rsi|
            if (rsi.percentage != 0) && (!default_percentage_key.nil? || rsi.percentage_attributes?)
              new_percentage_key = ApplyFeature.determine_percentage_key(context, rsi)

              if percentage.nil? || new_percentage_key != percentage_key
                percentage_key = new_percentage_key
                percentage = @percentage_calculator.determine_client_percentage(percentage_key, feature_value_id)
              end

              # percentages without attributes stack: 20% then 30% is the first fifth, then the next three tenths
              use_base_percentage = rsi.attributes? ? 0 : base_percentage[percentage_key]
              if percentage <= (use_base_percentage + rsi.percentage) &&
                 (!rsi.attributes? || match_attribute(context, rsi))
                return Applied.new(true, rsi.value)
              end

              base_percentage[percentage_key] += rsi.percentage unless rsi.attributes?
            end

            if rsi.percentage.zero? && rsi.attributes? && match_attribute(context, rsi)
              return Applied.new(true, rsi.value)
            end
          end

          Applied.new(false, nil)
        end

        # every attribute has to match
        def match_attribute(context, rs_attr)
          rs_attr.attributes.all? do |attr|
            supplied_values = context.get_attr(attr.field_name)
            supplied_values = current_time(context, attr) if supplied_values.empty?

            matches?(supplied_values, attr)
          end
        end

        def self.determine_percentage_key(context, rsi)
          if rsi.percentage_attributes?
            rsi.percentage_attributes.map { |attr| percentage_text(context, attr) }.join("$")
          else
            context.default_percentage_key
          end
        end

        # a value that JavaScript takes as false is no value, but a list always is one, even without values
        def self.percentage_text(context, attr)
          values = context.get_attr(attr, "<none>")
          return "<none>" if values.all? { |value| js_false?(value) } && !context.list?(attr)

          values.map { |value| ContextHeader.wire_value(value) }.join(",")
        end

        def self.js_false?(value)
          value == false || value == "" || (value.is_a?(Numeric) && (value.zero? || value.to_f.nan?))
        end
        private_class_method :percentage_text, :js_false?

        private

        # A date the context does not have is the current one. One it has, but without a value, is not.
        def current_time(context, attr)
          return [] unless %w[DATE DATETIME].include?(attr.field_type)

          absent = !context.attribute?(attr.field_name) ||
                   (attr.field_name.casecmp?("now") && context.empty_list?(attr.field_name))
          absent ? [Time.now.utc] : []
        end

        # An exclusion needs every supplied value to match, so that none of them is excluded; the others need one.
        # Values that cannot be read as the attribute's type count as not supplied.
        def matches?(supplied_values, attr)
          return false if supplied_values.empty?

          matcher = @matcher_repository.find_matcher(attr)
          supplied_values = supplied_values.select { |value| matcher.accepts?(value) }
          return false if supplied_values.empty?

          if attr.conditional.not_equals? || attr.conditional.excludes?
            supplied_values.all? { |value| matcher.match(value, attr) }
          else
            supplied_values.any? { |value| matcher.match(value, attr) }
          end
        end
      end
    end
  end
end
