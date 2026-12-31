# frozen_string_literal: true

module FeatureHub
  module Sdk
    module Impl
      # A SemVer 2.0.0 version, as rollout-strategies.yaml matchers.SEMANTIC_VERSION reads one: an optional leading v,
      # and a missing minor or patch is 0.
      class SemanticVersion
        include Comparable

        NUMBER = /0|[1-9]\d*/
        IDENTIFIERS = /[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*/
        VERSION = /\Av?(#{NUMBER})(?:\.(#{NUMBER})(?:\.(#{NUMBER})(?:-(#{IDENTIFIERS}))?(?:\+#{IDENTIFIERS})?)?)?\z/

        attr_reader :release, :prerelease

        # Returns nil if the text is not a version
        def self.parse(text)
          match = VERSION.match(text)
          return nil if match.nil?

          prerelease = match[4]&.split(".") || []
          return nil unless valid_prerelease?(prerelease)

          new([match[1], match[2], match[3]].map(&:to_i), prerelease)
        end

        # Numeric identifiers have no leading zeros
        def self.valid_prerelease?(identifiers)
          identifiers.none? { |id| id.match?(/\A0\d+\z/) }
        end

        def initialize(release, prerelease = [])
          @release = release
          @prerelease = prerelease.map { |id| id.match?(/\A\d+\z/) ? id.to_i : id }
        end

        def prerelease?
          !@prerelease.empty?
        end

        # SemVer precedence; build metadata is ignored
        def <=>(other)
          by_release = release <=> other.release
          return by_release unless by_release.zero?
          return (prerelease? ? 0 : 1) <=> (other.prerelease? ? 0 : 1) unless prerelease? && other.prerelease?

          prerelease.zip(other.prerelease).each do |mine, theirs|
            return 1 if theirs.nil?

            by_identifier = compare_identifiers(mine, theirs)
            return by_identifier unless by_identifier.zero?
          end
          prerelease.size <=> other.prerelease.size
        end

        private

        # a numeric identifier is lower than an alphanumeric one
        def compare_identifiers(mine, theirs)
          return mine <=> theirs if mine.instance_of?(theirs.class)

          mine.is_a?(Integer) ? -1 : 1
        end
      end

      # A range in node-semver 7's syntax, with its default options: comparators joined by spaces (and) and || (or),
      # hyphen ranges, x-ranges, tildes and carets.
      class SemanticVersionRange
        PART = /#{SemanticVersion::NUMBER}|[xX*]/
        PARTIAL = /([v=\s]*)(#{PART})(?:\.(#{PART})(?:\.(#{PART})(?:-(#{SemanticVersion::IDENTIFIERS}))?)?)?/x
        BUILD = /\+#{SemanticVersion::IDENTIFIERS}/
        HYPHEN = /\A\s?#{PARTIAL} - #{PARTIAL}\s?\z/
        COMPARATOR = /\A(\^|~>?|[<>]?=?)#{PARTIAL}\z/
        ZERO = SemanticVersion.new([0, 0, 0])
        # node-semver takes no larger number
        MAX_NUMBER = (2**53) - 1
        NOTHING = [["<", SemanticVersion.new([0, 0, 0], ["0"])]].freeze

        private_constant :PART, :PARTIAL, :BUILD, :HYPHEN, :COMPARATOR, :ZERO, :MAX_NUMBER, :NOTHING

        # Returns nil if the text is not a range
        def self.parse(text)
          # build metadata means nothing in a range, wherever it is
          sets = text.gsub(/\s+/, " ").split("||", -1).map { |set| parse_set(set.strip.gsub(BUILD, "")) }
          return nil if sets.any?(&:nil?) || sets.flatten(1).any? { |_, bound| bound.release.max > MAX_NUMBER }

          # >=0.0.0 is any version. An alternative that is only that is the whole range, so that no other lets a
          # pre-release in.
          sets = sets.map { |set| set.reject { |operator, bound| operator == ">=" && bound == ZERO } }
          new(sets.empty? || sets.any?(&:empty?) ? [[]] : sets)
        end

        # A list of [operator, version], all of which must hold
        def self.parse_set(text)
          hyphen = HYPHEN.match(text)
          if hyphen
            from = hyphen.captures[0..4]
            to = hyphen.captures[5..9]
            return nil unless valid_prereleases?(from.last, to.last) && plain?(*from) && (to.last || plain?(*to))

            return hyphen_range(from.drop(1), to.drop(1))
          end

          tokens = text.gsub(/(?<![<>=~^])(\^|~>?|[<>]=?|=)\s+/, '\1').split
          comparators = tokens.map do |token|
            match = COMPARATOR.match(token)
            return nil if match.nil? || !valid_prereleases?(match[6])
            return nil unless match[1].match?(/[~^]/) || plain?(*match.captures[1..])

            expand(match[1], *match.captures[2..])
          end
          comparators.flatten(1)
        end

        def self.valid_prereleases?(*texts)
          texts.compact.all? { |text| SemanticVersion.valid_prerelease?(text.split(".")) }
        end

        # A whole version has at most a v before it. node-semver lets one that is not have any number of v and =.
        def self.plain?(prefix, *parts, _prerelease)
          numbers_of(*parts).size < 3 || ["", "v"].include?(prefix)
        end

        def self.expand(operator, major, minor, patch, prerelease)
          numbers = numbers_of(major, minor, patch)
          case operator
          when "^" then caret(numbers, prerelease)
          when "~", "~>" then tilde(numbers, prerelease)
          else simple(operator, numbers, prerelease)
          end
        end

        # The parts given, up to the first that is missing or a wildcard
        def self.numbers_of(*parts)
          parts.take_while { |part| part&.match?(/\A\d/) }.map(&:to_i)
        end

        def self.caret(numbers, prerelease)
          return [] if numbers.empty?

          # the leftmost part that is not zero may not change
          fixed = numbers.index { |n| !n.zero? } || (numbers.size - 1)
          [[">=", lowest_of(numbers, prerelease)], ["<", after(numbers[0..fixed])]]
        end

        def self.tilde(numbers, prerelease)
          return [] if numbers.empty?

          [[">=", lowest_of(numbers, prerelease)], ["<", after(numbers[0..1])]]
        end

        def self.simple(operator, numbers, prerelease)
          return %w[< >].include?(operator) ? NOTHING : [] if numbers.empty?

          if numbers.size == 3
            return [[operator.empty? ? "=" : operator, lowest(numbers, prerelease)]]
          end

          case operator
          when ">" then [[">=", SemanticVersion.new(after(numbers).release)]]
          when "<=" then [["<", after(numbers)]]
          when "<" then [["<", lowest(numbers, "0")]]
          when ">=" then [[">=", lowest(numbers)]]
          else [[">=", lowest(numbers)], ["<", after(numbers)]]
          end
        end

        def self.hyphen_range(first, last)
          from = numbers_of(*first[0..2])
          to = numbers_of(*last[0..2])
          range = []
          range << [">=", lowest_of(from, first[3])] unless from.empty?
          range << (to.size == 3 ? ["<=", lowest(to, last[3])] : ["<", after(to)]) unless to.empty?
          range
        end

        # The lowest version starting with these numbers
        def self.lowest(numbers, prerelease = nil)
          SemanticVersion.new(numbers + ([0] * (3 - numbers.size)), prerelease&.split(".") || [])
        end

        # A pre-release belongs to a whole version: 1.2.x-beta is 1.2.x
        def self.lowest_of(numbers, prerelease)
          lowest(numbers, (prerelease if numbers.size == 3))
        end

        # Below every version, pre-releases included, that comes after those starting with these numbers
        def self.after(numbers)
          lowest(numbers[0..-2] + [numbers.last + 1], "0")
        end

        private_class_method :parse_set, :valid_prereleases?, :expand, :numbers_of, :caret, :tilde, :simple,
                             :hyphen_range, :lowest, :lowest_of, :after, :plain?

        def initialize(sets)
          @sets = sets
        end

        def include?(version)
          @sets.any? { |set| satisfies?(version, set) }
        end

        private

        def satisfies?(version, set)
          return false unless set.all? { |operator, bound| holds?(version, operator, bound) }

          # a pre-release is only included by naming one of the same release
          !version.prerelease? || set.any? { |_, bound| bound.prerelease? && bound.release == version.release }
        end

        def holds?(version, operator, bound)
          operator == "=" ? version == bound : version.public_send(operator, bound)
        end
      end
    end
  end
end
