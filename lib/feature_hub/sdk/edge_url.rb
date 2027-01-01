# frozen_string_literal: true

require "json"
require "uri"

module FeatureHub
  module Sdk
    # The URLs of FeatureHub Edge, exactly as featurehub-protocol.yaml featurehub_edge.request_url specifies them, so
    # that every SDK sends the same ones: a CDN in front of it keeps a copy for each different URL.
    module EdgeUrl
      # The SDK's own, which are not taken from the Edge URL as well
      OWN_PARAMETERS = %w[apiKey contextSha sdk_version xfeaturehub].freeze

      # Those whose server can be logged. Of another, what looks like the scheme can be a user's name.
      SCHEMES = %w[http:// https:// redis:// rediss:// memcached://].freeze

      # The rest of a URL, up to a space or the end. A quote can be in a password or a query, so only one that is last,
      # or has only punctuation after it, is not the URL's.
      REST = /\S*?(?=(?:["'<>][.,;:!?)\]}"'<>]*)?(?:\s|\z))/

      # Gives Faraday a query as it was written. Its own encoders sort the parameters, and one of them keeps only the
      # last of several API keys.
      module AsWritten
        module_function

        def decode(query)
          { query => nil }
        end

        def encode(params)
          params.keys.join("&")
        end
      end

      module_function

      # The Edge URL as it was given, but for any fragment, with a path that ends in one slash
      def normalise(url)
        host, query = url[/\A[^#]*/].split("?", 2)
        text = "#{host.to_s.sub(%r{/*\z}, "")}/"
        query.to_s.empty? ? text : "#{text}?#{query}"
      end

      # What requests' URLs are made from: the Edge URL up to where /features goes, ending in one slash, and the query
      # to send with them, or nil
      def split(url)
        base, query = normalise(url).split("?", 2)
        # it is most likely a password, and what connects could log it
        refuse("the FeatureHub Edge URL is not valid", URI::InvalidURIError) if escaped_host?(base)

        # it may be given with /features, once, but the server itself can be called features
        base = base.sub(%r{(?<=[^/:])/+features/\z}, "/")
        [base, join(*encode_invalid(query.to_s).split("&").reject { |part| own_parameter?(part) })]
      end

      # Whether the server's name has a % in it, but for an IPv6 address
      def escaped_host?(base)
        base[%r{\A(?:[^:/]*:(?=/))?/*([^/]*)}, 1].sub(/\A.*@/m, "").match?(/\A[^\[].*%|\A%/m)
      end

      # The message of an error in the application's own code, such as a listener, without what must not be logged: of a
      # URL only the server is left, as the rest can have a password, an API key, or an application's token
      def error_text(error)
        return error_kind(error) if error.is_a?(URI::Error) || error.is_a?(JSON::ParserError)

        text = ContextHeader.utf8(error.message.to_s).scrub
        text.gsub(%r{([a-z][a-z0-9+.-]*://)(?:[^\s/?#]*@)?([^\s/?#"'<>]*)(#{REST})}i) do
          scheme, server, rest = Regexp.last_match.captures
          next "a URL" unless SCHEMES.include?(scheme.downcase)

          server?(server, rest) ? "#{scheme}#{server}" : scheme
        end
            # nor is it known what is first in a URL without a scheme
            .gsub(%r{(?<![\w:/])//[^\s/"'<>]#{REST}}, "a URL")
            .gsub(/\?[^\s=]*=#{REST}/, "")
            # an address without a scheme
            .gsub(/(?<!\S)(["'<>]*)[^\s:]*:\S*@/, '\1')
      end

      # Whether it is the server's name, and not the start of a password: an @ after it, a port that is not a number,
      # or an escape in it, means that it can be
      def server?(server, rest = "")
        !rest.match?(/@|%40/) && server.match?(/\A(?:\[[\h:.]*\]|[^:%]*)(?::\d*)?\z/)
      end

      # What kind of error it is, to log. Not its message: that can repeat the URL, what a server said, or a part of a
      # password or key that has been cut short.
      def error_kind(error)
        return "the URL is not valid" if error.is_a?(URI::Error)
        return "FeatureHub's answer is not JSON" if error.is_a?(JSON::ParserError)

        # another library's error is often made from a more useful one
        errors = [error]
        while (cause = errors.last.cause) && !errors.include?(cause)
          errors << cause
        end
        errors.map { |e| [e.class.name, redis_code(e)].compact.join(" ") }.uniq.join(", from ")
      end

      # Such as ERR or WRONGPASS
      def redis_code(error)
        error.message.to_s.b[/\A[A-Z]+(?= )/] if error.class.ancestors.any? do |c|
          c.name.to_s.end_with?("CommandError")
        end
      end

      # Parses what FeatureHub sent. JSON's own error quotes some of it, and a server's error page can repeat the URL.
      def parse_json(text)
        JSON.parse(text)
      rescue JSON::ParserError
        raise JSON::ParserError, "FeatureHub's answer is not JSON", cause: nil
      end

      # Runs the block, which connects to a URL. Ruby's error quotes a URL that is not valid, password and all.
      def checked
        yield
      rescue URI::Error
        raise URI::InvalidURIError, "the FeatureHub Edge URL is not valid", cause: nil
      end

      # Raises an error from here, for a method whose local variables have an API key or a URL: an error reporter can
      # send those of the method that raised it
      def refuse(message, type = ArgumentError)
        raise type, message, caller, cause: nil
      end

      # The server alone, to log
      def server(url)
        uri = URI.parse(url)
        return "a URL that is not valid" unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty? && server?(uri.host)

        "#{uri.scheme}://#{uri.host}:#{uri.port}"
      rescue URI::Error
        "a URL that is not valid"
      end

      # Puts the parts of a query together, or returns nil if there are none
      def join(*parts)
        text = parts.compact.reject(&:empty?).join("&")
        text unless text.empty?
      end

      # Leaves only what a query can have, and escapes, as they are
      def encode_invalid(query)
        ContextHeader.utf8(query).b.delete("\t\r\n").gsub(%r{[^A-Za-z0-9\-._~!$()*+,;=:@/?&%]|%(?!\h\h)}n) do |char|
          format("%%%02X", char.ord)
        end.force_encoding(Encoding::UTF_8)
      end

      def own_parameter?(part)
        name = part.split("=", 2).first.to_s.tr("+", " ").b
        OWN_PARAMETERS.include?(name.gsub(/%\h\h/) { |escape| escape.delete_prefix("%").hex.chr })
      end
    end
  end
end
