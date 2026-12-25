# frozen_string_literal: true

require "digest/sha2"
require "time"

module FeatureHub
  module Sdk
    # The x-featurehub header and contextSha exactly as featurehub-protocol.yaml encoding.evaluation_context
    # specifies them, so every FeatureHub SDK sends the same values for the same context.
    module ContextHeader
      # bytes left as they are by JavaScript's encodeURIComponent: A-Z a-z 0-9 - _ . ! ~ * ' ( )
      UNRESERVED = (("A".."Z").to_a + ("a".."z").to_a + ("0".."9").to_a + %w[- _ . ! ~ * ' ( )])
                   .map(&:ord).freeze

      module_function

      # Each attribute with at least one non-nil value becomes encode_uri_component(key) + "=" +
      # encode_uri_component(values joined by ","); the encoded strings are sorted by ordinal comparison
      # and joined with ",". Returns an empty string when no attribute has a value.
      def x_featurehub_header(attributes)
        return "" if attributes.nil?

        attributes.filter_map do |key, values|
          wire = Array(values).compact.map { |v| wire_value(v) }
          next if wire.empty?

          "#{encode_uri_component(key.to_s)}=#{encode_uri_component(wire.join(","))}"
        end.sort.join(",")
      end

      # The SHA-256 of the header as 64 lowercase hex characters, or "0" when there is no header.
      def context_sha(header)
        header.nil? || header.empty? ? "0" : Digest::SHA256.hexdigest(header)
      end

      # Encodes as JavaScript's encodeURIComponent does: UTF-8, then every byte except
      # A-Z a-z 0-9 - _ . ! ~ * ' ( ) as %XX with uppercase hex. URI.encode_www_form_component is form
      # encoding (a space as "+") and encodes ~ ! ' ( ), so it is not used.
      def encode_uri_component(value)
        utf8(value.to_s).bytes.map do |b|
          UNRESERVED.include?(b) ? b.chr : format("%%%02X", b)
        end.join
      end

      # JavaScript's String(number): the same digits as Ruby's, but plain from 0.000001 up to 1e21
      def js_number(value)
        return "NaN" if value.nan?
        return value.positive? ? "Infinity" : "-Infinity" if value.infinite?
        return "0" if value.zero?

        # 1.0e-05 or 123.45, as digits and where the decimal point is, counted from before the first of them
        mantissa, exponent = value.abs.to_s.split("e")
        whole, fraction = mantissa.split(".")
        digits = (whole + fraction).sub(/\A0+/, "")
        point = whole.length + exponent.to_i - (whole.length + fraction.length - digits.length)
        digits = digits.sub(/0+\z/, "")
        text = if point > 21 || point < -5
                 fraction = digits.length > 1 ? ".#{digits[1..]}" : ""
                 "#{digits[0]}#{fraction}e#{format("%+d", point - 1)}"
               elsif point <= 0
                 "0.#{"0" * -point}#{digits}"
               elsif digits.length <= point
                 digits.ljust(point, "0")
               else
                 "#{digits[0...point]}.#{digits[point..]}"
               end
        value.negative? ? "-#{text}" : text
      end

      # How a value becomes a string (featurehub-protocol.yaml encoding.evaluation_context.wire_value),
      # following JavaScript's String(): whole floats have no fraction (3.0 -> "3"), and times are UTC
      # ISO-8601 to the second.
      def wire_value(value)
        case value
        when Integer
          value.to_s
        when Numeric
          # a BigDecimal, say, which is written 0.1234567e5
          js_number(value.to_f)
        when Time
          value.getutc.iso8601
        when DateTime
          value.to_time.getutc.iso8601
        else
          utf8(value.to_s)
        end
      end

      # Bytes that are not marked as text, as in a Rack header, are taken to be UTF-8
      def utf8(text)
        return text if text.encoding == Encoding::UTF_8
        if [Encoding::BINARY, Encoding::US_ASCII].include?(text.encoding)
          return text.dup.force_encoding(Encoding::UTF_8)
        end

        text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
    end
  end
end
