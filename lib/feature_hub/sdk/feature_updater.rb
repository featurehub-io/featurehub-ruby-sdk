# frozen_string_literal: true

require "faraday"
require "faraday/net_http"
require "json"
require "time"

module FeatureHub
  module Sdk
    # Changes a feature's value or lock in FeatureHub, for tests and tools. The change comes back to this process, as
    # to any other, by polling or streaming.
    #
    # The API key's service account needs permission to change the value, lock or unlock, as well as to read.
    class FeatureUpdater
      DEFAULT_TIMEOUT = 3

      OUTCOMES = { 200 => :applied, 201 => :applied, 202 => :unchanged, 400 => :invalid, 403 => :forbidden,
                   404 => :not_found, 412 => :not_possible, 503 => :unavailable }.freeze

      # outcome is one of those above, or :failed. status is nil if there was no response. retry_after is the seconds
      # FeatureHub asks to wait for, if it is :unavailable and says so.
      Result = Struct.new(:outcome, :status, :retry_after) do
        def success?
          %i[applied unchanged].include?(outcome)
        end
      end

      def initialize(edge_url, api_key, headers: {}, timeout: DEFAULT_TIMEOUT, logger: nil)
        raise ArgumentError, "a feature updater needs the Edge URL and an API key" if [edge_url, api_key].any? do |text|
          text.to_s.strip.empty?
        end

        host, @query = EdgeUrl.split(edge_url.strip)
        @api_key = api_key.strip
        @url = "#{host}features/#{@api_key}"
        @headers = ExtraHeaders.clean(headers).reject { |name, _| name.casecmp?("content-type") }
                                              .merge("content-type" => "application/json")
        @logger = logger
        @conn = Faraday.new do |f|
          f.options.timeout = timeout
          f.options.params_encoder = EdgeUrl::AsWritten
          f.adapter :net_http
        end
        ExtraHeaders.remove_defaults(@conn)
      end

      # @param key [String, Symbol] the feature's key
      # @param value the new value; a Hash or Array for a JSON feature is sent as its JSON text
      # @param lock [Boolean, nil] true to lock the feature, false to unlock it, nil to leave it. The value of a locked
      #   feature can only be changed by unlocking it at the same time.
      # @param clear [Boolean] true to leave the feature without a value, which a boolean cannot be
      # @return [Result] whatever happens to the request, which is never repeated
      def update(key, value: nil, lock: nil, clear: false)
        body = body_of(value, lock, clear)
        raise ArgumentError, "a feature key is needed" if key.to_s.empty?

        send_update(key, body)
      end

      private

      def body_of(value, lock, clear)
        raise ArgumentError, "lock must be true, false or nil" unless [true, false, nil].include?(lock)
        raise ArgumentError, "a feature cannot be given a value and cleared" if clear && !value.nil?

        value = JSON.generate(value) if value.is_a?(Hash) || value.is_a?(Array)
        body = { value: value, lock: lock, updateValue: clear ? true : nil }.compact
        raise ArgumentError, "there is nothing to update: give a value, lock or clear" if body.empty?

        body.to_json
      end

      def send_update(key, body)
        url = "#{@url}/#{ContextHeader.encode_uri_component(key)}#{"?#{@query}" if @query}"
        response = @conn.put(url, body, @headers)
        outcome = OUTCOMES.fetch(response.status, :failed)
        @logger&.debug("[featurehubsdk] update of #{key} was #{outcome} (#{response.status})")
        Result.new(outcome, response.status, outcome == :unavailable ? retry_after(response) : nil)
      rescue StandardError => e
        @logger&.error("[featurehubsdk] unable to update #{key}: #{EdgeUrl.error_text(e, [@api_key])}")
        Result.new(:failed, nil, nil)
      end

      # Either a number of seconds or a date
      def retry_after(response)
        text = response.headers["retry-after"].to_s.strip
        return text.to_i if text.match?(/\A\d+\z/)

        [(Time.httpdate(text) - Time.now).ceil, 0].max
      rescue ArgumentError
        nil
      end
    end
  end
end
