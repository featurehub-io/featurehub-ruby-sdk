# frozen_string_literal: true

require "json"
require_relative "../../support/environment"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml providers.context_change.single_context.used_directly: how long build waits, and for what
RSpec.describe "waiting for a changed context" do
  include EnvironmentHelper

  # each country's requests wait for an answer: a status, or :none to say nothing until the end
  let(:answers) { Hash.new { |all, name| all[name] = Queue.new } }
  let(:edge) do
    FakeEdge.new do |request|
      header = request.headers["x-featurehub"]
      status = header ? answers[header.delete_prefix("country=")].pop : 200
      [status, {}, JSON.generate([{ features: [feature(header || "nobody")] }])]
    end
  end
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(edge.url, ["omuco/isaan/ling"]) }
  let(:context) { config.new_context }

  before { %w[isaan bangkok].each { |name| answers[name] } }

  after do
    config.close
    answers.each_value { |queue| 5.times { queue << 503 } }
    edge.close
  end

  def feature(value)
    { id: "1", key: "shop", version: 1, type: "STRING", value: value, l: false }
  end

  def wait_until
    150.times do
      return if yield

      sleep(0.02)
    end
    raise "it did not happen"
  end

  def sent
    edge.requests.map { |request| request.headers["x-featurehub"] }
  end

  # Returns once the request has been sent, or if there is to be none yet, once it is waiting
  def change_to(name, requests: nil)
    thread = Thread.new { context.country(name).build }
    wait_until { requests ? sent.size == requests : thread.stop? }
    sleep(0.02)
    thread
  end

  # Returns a queue that is given something as each thread that fetches a context's features ends
  def fetches_of(service)
    ended = Queue.new
    allow(service).to receive(:fetch_newest).and_wrap_original do |original, *args|
      original.call(*args)
    ensure
      ended << true
    end
    ended
  end

  def seconds
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
    describe "with #{use}" do
      before do
        config.public_send(use, 30)
        with_env("FEATUREHUB_POLLING_REQ_TIMEOUT" => limit) { config.init }
      end

      let(:limit) { "10s" }

      # conformance: direct-context-change-overtaken
      it "is for the newest one's features, if it was changed again" do
        isaan = change_to("isaan", requests: 2)
        bangkok = change_to("bangkok")
        answers["isaan"] << 200
        wait_until { sent.size == 3 }
        expect([isaan.join(0.1), bangkok.join(0.1), config.repository.ready?]).to eq([nil, nil, false])
        answers["bangkok"] << 200
        expect([isaan.join(2), bangkok.join(2)]).to eq([isaan, bangkok])
        expect([context.string("shop"), config.repository.ready?]).to eq(["country=bangkok", true])
        expect(sent).to eq([nil, "country=isaan", "country=bangkok"])
      end

      it "is for the newest one's features, if a request that failed was being made again" do
        answers["isaan"] << 503
        context.country("isaan").build
        isaan = change_to("isaan", requests: 3)
        bangkok = change_to("bangkok")
        answers["isaan"] << 503
        wait_until { sent.size == 4 }
        expect([isaan.join(0.1), bangkok.join(0.1)]).to eq([nil, nil])
        answers["bangkok"] << 200
        expect([isaan.join(2), bangkok.join(2)]).to eq([isaan, bangkok])
        expect(context.string("shop")).to eq("country=bangkok")
      end

      it "ends for both if the newest one's request fails" do
        threads = [change_to("isaan", requests: 2), change_to("bangkok")]
        answers["isaan"] << 200
        answers["bangkok"] << 503
        expect(threads.map { |thread| thread.join(2) }).to eq(threads)
        expect([context.string("shop"), config.repository.ready?, sent.size]).to eq([nil, false, 3])
      end

      it "ends for both when the key is rejected" do
        threads = [change_to("isaan", requests: 2), change_to("bangkok")]
        answers["isaan"] << 403
        answers["bangkok"] << 403
        expect(threads.map { |thread| thread.join(2) }).to eq(threads)
        expect([config.connection_failed?, sent.size]).to eq([true, 3])
      end

      # conformance: direct-context-change-limit
      it "ends at once when the config is closed, and nothing more is requested or used" do
        repository = config.repository
        ended = fetches_of(config.get_or_create_edge_service)
        threads = [change_to("isaan", requests: 2), change_to("bangkok")]
        config.close
        expect(threads.map { |thread| thread.join(1) }).to eq(threads)
        answers["isaan"] << 200
        answers["bangkok"] << 200
        expect(Array.new(2) { ended.pop(timeout: 2) }).to eq([true, true])
        expect([sent.size, repository.ready?]).to eq([2, false])
      end

      it "leaves the next connection's features alone" do
        ended = fetches_of(config.get_or_create_edge_service)
        change = change_to("isaan", requests: 2)
        config.force_new_edge_service
        expect(change.join(1)).to eq(change)
        answers["bangkok"] << 200
        context.country("bangkok").build
        answers["isaan"] << 200
        expect(ended.pop(timeout: 2)).to be(true)
        expect(context.string("shop")).to eq("country=bangkok")
      end

      context "with a short limit" do
        let(:limit) { "500ms" }

        # conformance: direct-context-change-limit
        it "ends at the limit, however many requests it waits for" do
          isaan = change_to("isaan", requests: 2)
          sleep(0.3)
          bangkok = nil
          # its own request can only start once the other's has timed out
          expect(seconds { (bangkok = change_to("bangkok")).join }).to be_between(0.45, 0.65)
          expect(isaan.join(0.4)).to eq(isaan)
          expect([context.string("shop"), config.repository.ready?]).to eq([nil, false])
          answers["bangkok"] << 200
          wait_until { config.repository.ready? }
          expect(context.string("shop")).to eq("country=bangkok")
        end
      end
    end
  end

  it "can be started by a listener that is told while a request is being made" do
    config.use_polling_edge_service(30)
    config.init
    built = Queue.new
    config.add_connection_listener { built << context.country("bangkok").build }
    answers["isaan"] << 403
    expect(seconds { context.country("isaan").build }).to be < 2
    expect(built.size).to eq(1)
  end

  # conformance: direct-context-change-limit
  it "ends when FeatureHub returns an error, and the next poll's features are used" do
    with_env("FEATUREHUB_TEST_POLLING" => "true") { config.use_polling_edge_service(0.3) }
    config.init
    answers["isaan"] << 503
    expect(seconds { context.country("isaan").build }).to be < 0.3
    expect([context.string("shop"), config.repository.ready?]).to eq([nil, false])
    answers["isaan"] << 200
    wait_until { config.repository.ready? }
    expect(context.string("shop")).to eq("country=isaan")
  end
end
