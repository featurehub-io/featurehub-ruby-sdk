# frozen_string_literal: true

module FeatureHub
  module Sdk
    module Impl
      # An IPv4 address or block, in the forms rollout-strategies.yaml matchers.IP_ADDRESS allows: parts may be
      # decimal, octal (a leading 0) or hex (a leading 0x), there may be fewer than four of them, and a block's size is
      # a number of bits or a dotted mask.
      class Ipv4Block
        ALL = 0xffffffff
        PART = /\A(?:0[xX](?<hex>\h+)|0(?<octal>[0-7]+)|(?<decimal>0|[1-9]\d*))\z/

        private_constant :ALL, :PART

        attr_reader :first, :last

        # Returns nil if the text is not an IPv4 address or block
        def self.parse(text)
          address, size, extra = text.split("/", -1)
          return nil if address.nil? || extra

          number = parse_address(address)
          mask = size.nil? ? ALL : parse_mask(size)
          new(number & mask, (number & mask) | (~mask & ALL)) if number && mask
        end

        def self.parse_address(text)
          parts = text.split(".", -1).map { |part| parse_part(part) }
          return nil if parts.empty? || parts.size > 4 || parts.any?(&:nil?)

          # the last part fills whatever the others leave
          *leading, last = parts
          return nil if leading.any? { |part| part > 255 } || last >= 256**(4 - leading.size)

          leading.each_with_index.sum { |part, index| part << (24 - (8 * index)) } + last
        end

        def self.parse_part(text)
          match = PART.match(text)
          return nil if match.nil?

          (match[:hex]&.hex || match[:octal]&.oct || match[:decimal]).to_i
        end

        def self.parse_mask(text)
          if text.include?(".")
            mask = parse_address(text)
            # ones, then zeros
            return mask if mask && (~mask & ALL & ((~mask & ALL) + 1)).zero?
          elsif text.match?(/\A\d+\z/) && text.to_i <= 32
            return (ALL << (32 - text.to_i)) & ALL
          end
          nil
        end

        private_class_method :parse_address, :parse_part, :parse_mask

        def initialize(first, last)
          @first = first
          @last = last
        end

        def include?(other)
          first <= other.first && other.last <= last
        end
      end
    end
  end
end
