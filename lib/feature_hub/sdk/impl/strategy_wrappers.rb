# frozen_string_literal: true

require "time"
require_relative "../context_header"
require_relative "ipv4_block"
require_relative "semantic_version"

module FeatureHub
  module Sdk
    module Impl
      # generic strategy matcher (and fallthrough). The matchers follow rollout-strategies.yaml matchers.
      class StrategyMatcher
        # Whether the supplied value can be read as this type. One that cannot is treated as not supplied.
        def accepts?(_supplied_value)
          true
        end

        # Never raises: a value that makes no sense for the type does not match
        def match(_supplied_value, _attr)
          false
        end

        private

        # How FeatureHub writes a value as a string: 3.0 is "3", and times are UTC
        # and not necessarily valid UTF-8 if it came from a request
        def text(value)
          ContextHeader.wire_value(value).dup.force_encoding(Encoding::UTF_8).scrub
        end

        def text_values(attr)
          (attr.values || []).compact.map { |v| text(v) }
        end

        # EQUALS, NOT_EQUALS and the orderings, or nil for any other conditional
        def compare(supplied, conditional, values)
          if conditional.equals? then values.any? { |v| supplied == v }
          elsif conditional.not_equals? then values.none? { |v| supplied == v }
          elsif conditional.greater? then values.any? { |v| supplied > v }
          elsif conditional.greater_equals? then values.any? { |v| supplied >= v }
          elsif conditional.less? then values.any? { |v| supplied < v }
          elsif conditional.less_equals? then values.any? { |v| supplied <= v }
          end
        end
      end

      # comparison for true/false
      class BooleanMatcher < StrategyMatcher
        def accepts?(supplied_value)
          !to_bool(supplied_value).nil?
        end

        # only the first value counts
        def match(supplied_value, attr)
          supplied = to_bool(supplied_value)
          value = (attr.values || []).map { |v| to_bool(v) }.compact.first
          return false if supplied.nil? || value.nil?

          if attr.conditional.equals?
            supplied == value
          elsif attr.conditional.not_equals?
            supplied != value
          else
            false
          end
        end

        private

        def to_bool(value)
          case value.is_a?(Symbol) || value.is_a?(String) ? text(value).downcase : value
          when true, "true" then true
          when false, "false" then false
          end
        end
      end

      # matches for strings
      class StringMatcher < StrategyMatcher
        def match(supplied_value, attr)
          match_text(text(supplied_value), attr.conditional, text_values(attr))
        end

        private

        def match_text(supplied, cond, values)
          if cond.ends_with? then values.any? { |v| supplied.end_with?(v) }
          elsif cond.starts_with? then values.any? { |v| supplied.start_with?(v) }
          elsif cond.includes? then values.any? { |v| supplied.include?(v) }
          elsif cond.excludes? then values.none? { |v| supplied.include?(v) }
          elsif cond.regex? then values.any? { |v| found?(v, supplied) }
          else
            compare(supplied, cond, values) || false
          end
        end

        # An invalid pattern never matches
        def found?(pattern, supplied)
          Regexp.new(ruby_pattern(pattern)).match?(supplied)
        rescue RegexpError, Encoding::CompatibilityError
          false
        end

        # Patterns are JavaScript's, where ^ and $ are the ends of the string, not of a line, and [ is an ordinary
        # character inside a class.
        def ruby_pattern(pattern)
          in_class = false
          pattern.gsub(/\\.|\[\^|[\[\]^$]/m) do |token|
            case token
            when "[", "[^"
              next token.sub("[", "\\[") if in_class

              in_class = true
              token
            when "]"
              in_class = false
              token
            when "^" then in_class ? token : "\\A"
            when "$" then in_class ? token : "\\z"
            else token
            end
          end
        end
      end

      # matches dates, as the strings YYYY-MM-DD in UTC
      class DateMatcher < StringMatcher
        ISO = /\A(\d{4})-(\d{2})-(\d{2})
               (?:T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?)?\z/xi

        private_constant :ISO

        def accepts?(supplied_value)
          !to_time(supplied_value).nil?
        end

        def match(supplied_value, attr)
          time = to_time(supplied_value)
          return false if time.nil?

          match_text(format_time(time), attr.conditional, date_values(attr))
        end

        private

        def format_time(time)
          time.strftime("%Y-%m-%d")
        end

        def date_values(attr)
          text_values(attr)
        end

        # An ISO-8601 date or date-time in UTC, which is what no offset means; nil for anything else
        def to_time(value)
          case value
          when Time then return value.getutc
          when DateTime then return value.to_time.getutc
          when Date then return Time.utc(value.year, value.month, value.day)
          when String, Symbol then match = ISO.match(text(value).strip)
          end
          return nil if match.nil?

          year, month, day, hour, minute, second = match.captures[0..5].map(&:to_i)
          return nil unless Date.valid_date?(year, month, day)

          Time.new(year, month, day, hour, minute, second, offset(match[7])).getutc
        rescue ArgumentError
          nil
        end

        def offset(text)
          return "+00:00" if text.nil? || text.casecmp?("z")

          "#{text[0..2]}:#{text[-2..]}"
        end
      end

      # matches date-times, as the strings YYYY-MM-DDTHH:MM:SSZ
      class DateTimeMatcher < DateMatcher
        private

        def format_time(time)
          time.strftime("%Y-%m-%dT%H:%M:%SZ")
        end

        def date_values(attr)
          text_values(attr).map do |value|
            time = to_time(value)
            time ? format_time(time) : value
          end
        end
      end

      # matches numbers, compared as doubles
      class NumberMatcher < StrategyMatcher
        STRICT = /\A[+-]?[0-9]+(\.[0-9]+)?\z/

        private_constant :STRICT

        def accepts?(supplied_value)
          !to_number(supplied_value).nil?
        end

        def match(supplied_value, attr)
          supplied = to_number(supplied_value)
          return false if supplied.nil?

          compare(supplied, attr.conditional, (attr.values || []).filter_map { |v| to_number(v) }) || false
        end

        private

        def to_number(value)
          case value
          when Numeric
            number = value.to_f
            number if number.finite?
          when String, Symbol
            value.to_f if STRICT.match?(value = text(value))
          end
        end
      end

      # matches using semantic versions, and ranges of them for INCLUDES and EXCLUDES
      class SemanticVersionMatcher < StrategyMatcher
        def accepts?(supplied_value)
          !SemanticVersion.parse(text(supplied_value)).nil?
        end

        def match(supplied_value, attr)
          supplied = SemanticVersion.parse(text(supplied_value))
          return false if supplied.nil?

          cond = attr.conditional
          if cond.includes?
            ranges(attr).any? { |range| range.include?(supplied) }
          elsif cond.excludes?
            ranges(attr).none? { |range| range.include?(supplied) }
          else
            compare(supplied, cond, text_values(attr).filter_map { |v| SemanticVersion.parse(v) }) || false
          end
        end

        private

        def ranges(attr)
          text_values(attr).filter_map { |v| SemanticVersionRange.parse(v) }
        end
      end

      # matches based on IPv4 addresses and blocks
      class IpNetworkMatcher < StrategyMatcher
        def accepts?(supplied_value)
          !Ipv4Block.parse(text(supplied_value)).nil?
        end

        def match(supplied_value, attr)
          supplied = Ipv4Block.parse(text(supplied_value))
          return false if supplied.nil?

          cond = attr.conditional
          blocks = text_values(attr).map { |v| Ipv4Block.parse(v) }
          if cond.includes? || cond.equals?
            blocks.compact.any? { |block| block.include?(supplied) }
          elsif cond.excludes? || cond.not_equals?
            # with an invalid block there is no knowing what was meant to be excluded
            blocks.none? { |block| block.nil? || block.include?(supplied) }
          else
            false
          end
        end
      end

      # interface for the matcher repository finder
      class MatcherRepository
        def find_matcher(attr); end
      end

      # figures out what attribute type this is and passes back the right matcher
      class MatcherRegistry < MatcherRepository
        def find_matcher(attr)
          case attr.field_type
          when "BOOLEAN"
            BooleanMatcher.new
          when "STRING"
            StringMatcher.new
          when "DATE"
            DateMatcher.new
          when "DATETIME", "DATE_TIME"
            DateTimeMatcher.new
          when "SEMANTIC_VERSION"
            SemanticVersionMatcher.new
          when "NUMBER"
            NumberMatcher.new
          when "IP_ADDRESS"
            IpNetworkMatcher.new
          else
            StrategyMatcher.new
          end
        end
      end
    end
  end
end
