# frozen_string_literal: true

module FeatureHub
  module Sdk
    # The URLs of FeatureHub Edge, exactly as featurehub-protocol.yaml featurehub_edge.query_parameters specifies them,
    # as a CDN in front of it keeps a copy for each different URL.
    module EdgeUrl
      # The SDK's own, which are not taken from the Edge URL as well
      OWN_PARAMETERS = %w[apiKey contextSha].freeze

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

      # The Edge URL with a path that ends in one slash, before any query it has
      def normalise(url)
        host, query = split(url)
        [host.sub(%r{/*\z}, "/"), query].compact.join("?")
      end

      # The URL without its query, and the query or nil
      def split(url)
        host, query = url.split("?", 2)
        [host.to_s, (query unless query.to_s.empty?)]
      end

      # Adds the Edge URL's own query, if it has one, to the front of a request's
      def query(edge_query, own = nil)
        kept = edge_query.to_s.split("&").reject { |parameter| OWN_PARAMETERS.include?(parameter.split("=", 2).first) }
        text = [*kept, own].compact.join("&")
        text unless text.empty?
      end
    end
  end
end
