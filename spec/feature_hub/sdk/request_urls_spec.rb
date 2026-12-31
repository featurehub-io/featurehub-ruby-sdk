# frozen_string_literal: true

require "json"
require_relative "../../support/environment"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml conformance: request-urls.fixture. The fixture is a copy of the one in featurehub-sdk-docs
# (specs/fixtures/request_urls.json), and must stay identical to it. Its snapshot entries are for a client this SDK
# does not have.
RSpec.describe "the URLs every SDK sends" do
  fixture = JSON.parse(File.read(File.expand_path("../../fixtures/request_urls.json", __dir__), encoding: "UTF-8"))

  include EnvironmentHelper

  let(:targets) { Queue.new }
  let(:edge) do
    FakeEdge.new do |request|
      targets << [request.target, request.headers["x-featurehub"]]
      [200, { "content-type" => "text/event-stream" }, "[]"]
    end
  end

  # A server that cannot be reached by its name is asked through a proxy, which is given the whole URL
  around { |example| with_env("http_proxy" => edge.url, "no_proxy" => nil) { example.run } }

  after { edge.close }

  # sdk_version, and contextSha when streaming, are not sent before 3.0.0: known_differences in the protocol, and
  # https://github.com/featurehub-io/featurehub-ruby-sdk/issues/83
  def polled(url)
    sent(url.delete_suffix("&sdk_version=2"))
  end

  def streamed(url)
    sent(url.sub(/[?&]contextSha=0&sdk_version=2\z/, ""))
  end

  def sent(url)
    url.sub("https:", "http:")
  end

  fixture["edge"].each do |entry|
    describe "with #{entry["name"]}" do
      let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(entry["host"].sub("https:", "http:"), entry["api_keys"]) }

      after { config.close }

      %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
        it "are right with #{use}" do
          config.public_send(use, 30)
          config.new_context.assign(entry["context"]).build
          expect(targets.pop(timeout: 3)).to eq([polled(entry["poll"]), entry["x_featurehub"]])
        end
      end

      # a server-evaluated key cannot be given a context when streaming
      if entry["stream"] && entry["x_featurehub"].nil?
        it "are right when streaming" do
          config.new_context.assign(entry["context"]).build
          expect(targets.pop(timeout: 3)).to eq([streamed(entry["stream"]), nil])
        end
      end

      if entry["update"]
        it "are right when updating a feature" do
          config.feature_updater.update(entry["feature_key"], lock: true)
          expect(targets.pop(timeout: 3)).to eq([sent(entry["update"]), nil])
        end
      end
    end
  end
end
