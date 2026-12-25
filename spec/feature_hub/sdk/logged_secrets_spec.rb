# frozen_string_literal: true

require "logger"
require "stringio"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml featurehub_edge.request_url.in_logs
RSpec.describe "what is logged" do
  let(:output) { StringIO.new }
  let(:key) { "omuco/isaan/keep*silent" }
  let(:secret) { /silent|always|wonder/ }

  def use(url, mode)
    config = FeatureHub::Sdk::FeatureHubConfig.new(url, [key], nil, nil, Logger.new(output))
    config.public_send(mode, *(30 unless mode == :use_streaming_edge_service))
    config.init
    if mode =~ /stream/
      config.get_or_create_edge_service.send(:process_error,
                                             SSE::Errors::HTTPStatusError.new(401, ""))
    end
    yield config if block_given?
  ensure
    config.close
  end

  %i[use_polling_edge_service use_passive_polling_edge_service use_streaming_edge_service].each do |mode|
    it "has no API key, query or password with #{mode}, though the host can be reached or not" do
      edge = FakeEdge.new { [200, {}, "juad"] }
      [edge.url, "http://127.0.0.1:1"].each do |url|
        use("#{url.sub("//", "//fwend:always@")}/?token=wonder", mode) do |config|
          config.feature_updater(timeout: 2).update("tofu", lock: true)
        end
      end
      expect(output.string).to include("127.0.0.1")
      expect(output.string).not_to match(secret)
    ensure
      edge.close
    end

    it "nor has an error with #{mode}, if the URL is not valid" do
      ["http://fwend:always@omu co/?token=wonder", "http://fwend:always@[/?token=wonder"].each do |url|
        expect { use(url, mode) }.to raise_error(URI::Error) { |error|
          expect(error.full_message(highlight: false).lines.first).to match(/Edge URL is not valid/)
          expect([error.message, error.cause&.message].join).not_to match(secret)
        }
      end
      expect(output.string).not_to match(secret)
    end
  end

  it "has nothing of a URL that is where a feature, or part of one, should be" do
    url = "http://fwend:always@omu.co/features/#{key}?token=wonder"
    good = { "id" => "1", "key" => "tofu", "version" => 1, "type" => "STRING", "value" => "juad", "l" => false }
    fields = good.keys.map { |field| good.merge(field => url) }
    missing = (good.keys - ["key"]).map { |field| good.merge("key" => url).except(field) }
    [url, *fields, *missing].each do |feature|
      repository = FeatureHub::Sdk::FeatureHubRepository.new(nil, Logger.new(output))
      repository.notify("features", [feature], "polling")
      next unless feature.is_a?(Hash) && feature["version"] == 1

      %w[feature delete_feature].each { |status| repository.notify(status, feature, "polling") }
    end
    repository = FeatureHub::Sdk::FeatureHubRepository.new(nil, Logger.new(output))
    repository.notify("features", [good.merge("type" => nil)], "polling")
    expect(output.string).to match(/skipped a feature.*tofu/)
    expect(output.string).not_to match(/fwend|isaan|#{secret}/)
  end

  # JSON's errors quote the start of what they were given, which can cut a key short
  describe "if FeatureHub's answer repeats the URL and is not JSON" do
    let(:answer) { "/features/#{key}?token=wonder" }

    it "has none of it when polling" do
      edge = FakeEdge.new { [200, {}, answer] }
      use(edge.url, :use_polling_edge_service)
      expect(output.string).to include("not JSON")
      expect(output.string).not_to match(/isaan|#{secret}/)
    ensure
      edge.close
    end

    it "has none of it in the error ld-eventsource logs when streaming" do
      service = FeatureHub::Sdk::StreamingEdgeService.new(FeatureHub::Sdk::FeatureHubRepository.new, [key],
                                                          "http://127.0.0.1:1", Logger.new(output))
      %i[features feature delete_feature config].each do |type|
        event = SSE::StreamEvent.new(type, answer)
        expect { service.send(:process_event, event) }.to raise_error(JSON::ParserError) { |error|
          expect(error.full_message(highlight: false)).not_to match(%r{omuco/isaan|#{secret}})
        }
      end
    end
  end

  it "has no password from a Redis URL that is not valid, nor has the error" do
    config = FeatureHub::Sdk::FeatureHubConfig.new("http://127.0.0.1:1", [key])
    ["redis://fwend:always@omu co:6379", "redis://fwend:al/ways@omu.co:6379", "redis://fwend:always@omu.co:kwong",
     "http://fwend:always@omu.co", "fwend:always@omu.co:6379"].each do |url|
      expect { FeatureHub::Sdk::RedisSessionStore.new(url, config, logger: Logger.new(output)) }
        .to raise_error(StandardError, /URL/) { |error|
          expect([error.message, error.cause&.message].join).not_to match(/fwend|always|ways/)
        }
    end
    expect(output.string).not_to match(/fwend|ways/)
  ensure
    config.close
  end

  it "has no password from a Memcache address that is not valid" do
    ["memcached://fwend:al/ways@omu.co:11211", "fwend:always@omu.co:11211"].each do |address|
      config = FeatureHub::Sdk::FeatureHubConfig.new("http://127.0.0.1:1", [key])
      store = FeatureHub::Sdk::MemcacheSessionStore.new(address, config, logger: Logger.new(output))
      store.close
    ensure
      config.close
    end
    expect(output.string).to include("unable to read features from")
    expect(output.string).not_to match(/fwend|ways/)
  end

  it "keeps the host of a URL in another library's error, but nothing secret" do
    { "bad: http://fwend:always@omu.co:80/features/omuco/isaan/keep*silent?token=wonder now" =>
        "bad: http://omu.co:80 now",
      "no features?token=wonder&apiKey=x there" => "no features there",
      "key omuco%2Fisaan%2Fkeep*silent" => "key (API key)",
      "is it?" => "is it?" }.each do |message, text|
      expect(FeatureHub::Sdk::EdgeUrl.error_text(StandardError.new(message), [key])).to eq(text)
    end
  end
end
