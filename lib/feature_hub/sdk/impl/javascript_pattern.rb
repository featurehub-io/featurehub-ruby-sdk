# frozen_string_literal: true

require "strscan"

module FeatureHub
  module Sdk
    module Impl
      # FeatureHub's patterns are JavaScript's, without flags. This writes one as Ruby's, which rejects some of them and
      # reads others differently (rollout-strategies.yaml matchers.regex).
      class JavascriptPattern
        SPACE = "\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff"
        WORD = "[a-zA-Z0-9_]"
        # Ruby's \b takes letters of every alphabet for words
        BOUNDARY = "(?:(?<=#{WORD})(?!#{WORD})|(?<!#{WORD})(?=#{WORD}))".freeze
        NOT_BOUNDARY = "(?:(?<=#{WORD})(?=#{WORD})|(?<!#{WORD})(?!#{WORD}))".freeze

        # What is written differently outside a class. The escapes are of characters that are only themselves in
        # JavaScript.
        OUTSIDE = { "^" => "\\A", "$" => "\\z", "." => "[^\\n\\r\\u2028\\u2029]", "\\s" => "[#{SPACE}]",
                    "\\S" => "[^#{SPACE}]", "\\b" => BOUNDARY, "\\B" => NOT_BOUNDARY }.freeze
        INSIDE = { "[" => "\\[", "&" => "\\&", "\\s" => SPACE, "\\S" => "[^#{SPACE}]", "\\b" => "\\x08",
                   "\\B" => "B" }.freeze
        SETS = %w[\\d \\D \\w \\W \\s \\S].freeze
        ONLY_THEMSELVES = /\A\\[AZzhHRXGKaegpPyYNOQqEFCILMTUVijlmo]\z/

        ESCAPE = /\\(?:x\h{2}|u\h{4}|c[A-Za-z]|.)/m
        QUANTIFIER = /(?:[*+?]|\{\d+(?:,\d*)?\})\??/

        ASSERTION = /[$^]|\\b/i

        # \k is the letter k unless the pattern has a group with a name
        NAMED_GROUP = /\A(?:\\.|\[(?:\\.|[^\]\\])*\]|(?!\(\?<[^=!])[^\\\[])*\(\?<[^=!]/m

        # A group's name is a JavaScript identifier, and any of it can be written as an escape, which Ruby does not take
        NAME = /[\p{IDS}_$][\p{IDC}$\u200c\u200d]*/
        NAME_ESCAPE = /\\u(?:\h{4}|\{\h+\})/
        WRITTEN_NAME = /<(?:[\p{IDC}$\u200c\u200d]|#{NAME_ESCAPE})+>/
        NAMED_REFERENCE = /\\k#{WRITTEN_NAME}/
        GROUP_HEADER = /\(\?#{WRITTEN_NAME}/
        # A control character, inside a class only
        CLASS_CONTROL = /\\c[0-9_]/

        private_constant(*constants(false))

        # Raises a RegexpError if the pattern is not valid
        def self.compile(pattern)
          Regexp.new(new(pattern).translate)
        end

        def initialize(pattern)
          @scanner = StringScanner.new(pattern)
          @named_groups = NAMED_GROUP.match?(pattern)
        end

        def translate
          result = +""
          repeatable = true
          until @scanner.eos?
            if (quantifier = @scanner.scan(QUANTIFIER))
              # a++ is possessive in Ruby, and ^* is allowed
              raise RegexpError, "nothing to repeat" unless repeatable

              result << quantifier
              repeatable = false
            else
              repeatable = !@scanner.check(ASSERTION)
              result << outside
            end
          end
          result
        end

        private

        def outside
          return "[^\\x00-\\u{10ffff}]" if @scanner.skip(/\[\]/)
          return "(?m:.)" if @scanner.skip(/\[\^\]/)
          return char_class if @scanner.check(/\[/)
          # options, comments and the like are Ruby's alone
          raise RegexpError, "invalid group" if @scanner.check(/\(\?(?!:|=|!|<)/)

          header = @scanner.scan(GROUP_HEADER)
          return with_plain_name(header) if header
          raise RegexpError, "invalid group name" if @scanner.check(/\(\?<(?![=!])/)

          reference = @scanner.scan(NAMED_REFERENCE) if @named_groups
          return with_plain_name(reference) if reference

          token = @scanner.scan(ESCAPE) || @scanner.getch
          # {,2} is a quantifier in Ruby
          return "\\{" if token == "{"

          OUTSIDE[token] || plain(token)
        end

        # A group's start, or a reference to one, with the escapes in its name as the characters they are
        def with_plain_name(token)
          start, name = token.delete_suffix(">").split("<", 2)
          units = name.scan(/#{NAME_ESCAPE}|./m).map do |part|
            part.length > 1 ? part.delete("\\\\u{}").hex : part.ord
          end
          raise RegexpError, "invalid group name" if units.any? { |unit| unit > 0x10ffff }

          name = joined(units).pack("U*")
          raise RegexpError, "invalid group name" unless name.valid_encoding? && name.match?(/\A#{NAME}\z/)

          "#{start}<#{name}>"
        end

        # A character beyond \uffff can be written as two escapes
        def joined(units)
          units.each_with_object([]) do |unit, result|
            result << if (0xdc00..0xdfff).cover?(unit) && (0xd800..0xdbff).cover?(result.last)
                        (0x10000 + ((result.pop - 0xd800) << 10) + (unit - 0xdc00))
                      else
                        unit
                      end
          end
        end

        def char_class
          result = @scanner.scan(/\[\^?/)
          until @scanner.skip(/\]/)
            raise RegexpError, "premature end of char-class" if @scanner.eos?

            first = member
            if @scanner.check(/-[^\]]/m)
              @scanner.getch
              last = member
              # a hyphen beside a set of characters is only a hyphen
              hyphen = SETS.include?(first) || SETS.include?(last) ? "\\-" : "-"
              result << inside(first) << hyphen << inside(last)
            else
              result << inside(first)
            end
          end
          "#{result}]"
        end

        def member
          control = @scanner.scan(CLASS_CONTROL)
          return format("\\x%02x", control[-1].ord % 32) if control

          @scanner.scan(ESCAPE) || @scanner.getch
        end

        def inside(token)
          return "\\-" if token == "-"

          INSIDE[token] || plain(token)
        end

        def plain(token)
          if token == "\\k"
            raise RegexpError, "invalid named reference" if @named_groups

            return "k"
          end
          # without the letter or hex digits that have to follow
          return token[1] if ["\\x", "\\u"].include?(token)
          return "\\\\c" if token == "\\c"

          ONLY_THEMSELVES.match?(token) ? token[1] : token
        end
      end
    end
  end
end
