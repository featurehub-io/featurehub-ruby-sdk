# frozen_string_literal: true

require "json"
require_relative "../../support/fake_edge"

# The URLs that are requested: featurehub-protocol.yaml featurehub_edge.query_parameters
RSpec.describe "the URL of a request to FeatureHub" do
  let(:keys) { ["omuco/isaan/ling*orm"] }
  let(:targets) { Queue.new }
  let(:edge) do
    FakeEdge.new do |request|
      targets << request.target
      # each environment has a feature of its own
      sets = request.target.scan(/apiKey=omuco%2F(\w+)%2F/).flatten.map do |name|
        { id: name, features: [{ id: name, key: name, version: 1, type: "STRING", value: name, l: false }] }
      end
      [200, { "content-type" => "application/json" }, JSON.generate(sets)]
    end
  end

  after { edge.close }

  # What each way to connect, and an update, asks for with this at the end of the Edge URL
  def requested(ending)
    config = FeatureHub::Sdk::FeatureHubConfig.new("#{edge.url}#{ending}", keys)
    config.init
    streamed = targets.pop(timeout: 3)
    config.use_polling_edge_service(30)
    config.force_new_edge_service.poll
    polled = targets.pop(timeout: 3)
    config.feature_updater.update("shop", lock: true)
    [streamed, polled, targets.pop(timeout: 3)]
  ensure
    config.close
  end

  ["", "/", "/?"].each do |ending|
    it "has no other query if the Edge URL ends with #{ending.inspect}" do
      expect(requested("/kwong#{ending}"))
        .to eq(["/kwong/features/omuco/isaan/ling*orm", "/kwong/features?apiKey=omuco%2Fisaan%2Fling*orm&contextSha=0",
                "/kwong/features/omuco/isaan/ling*orm/shop"])
    end
  end

  # featurehub_edge.query_parameters.host_query
  ["/kwong", "/kwong/", "/kwong//", ""].each do |path|
    it "has the query of an Edge URL whose path is #{path.inspect} first, as it was given" do
      base = path.sub(%r{/+\z}, "")
      query = "tenant=omuco%2Funi&a=1&a=2&url=http://tofu/"
      expect(requested("#{path}?#{query}"))
        .to eq(["#{base}/features/omuco/isaan/ling*orm?#{query}",
                "#{base}/features?#{query}&apiKey=omuco%2Fisaan%2Fling*orm&contextSha=0",
                "#{base}/features/omuco/isaan/ling*orm/shop?#{query}"])
    end
  end

  it "has each of the SDK's own parameters once, whatever the Edge URL has" do
    expect(requested("?contextSha=juad&tenant=omuco&apiKey=juad").first(2))
      .to eq(["/features/omuco/isaan/ling*orm?tenant=omuco",
              "/features?tenant=omuco&apiKey=omuco%2Fisaan%2Fling*orm&contextSha=0"])
  end

  %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
    it "has every API key, in order, and so every environment's features, with #{use}" do
      config = FeatureHub::Sdk::FeatureHubConfig.new(edge.url, %w[omuco/isaan/ling*1 omuco/bangkok/orm*2 omuco/uni/3*])
      config.public_send(use, 30)
      config.init
      expect(targets.pop(timeout: 3)).to eq("/features?apiKey=omuco%2Fisaan%2Fling*1&apiKey=omuco%2Fbangkok%2Form*2" \
                                            "&apiKey=omuco%2Funi%2F3*&contextSha=0")
      expect(%w[isaan bangkok uni].map { |name| config.value(name) }).to eq(%w[isaan bangkok uni])
    ensure
      config.close
    end
  end
end
