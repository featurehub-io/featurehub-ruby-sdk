# frozen_string_literal: true

require_relative "../../support/environment"
require_relative "../../support/fake_edge"

RSpec.describe FeatureHub::Sdk::FeatureUpdater do
  include EnvironmentHelper

  let(:reply) { { with: [200, {}, ""] } }
  let(:edge) { FakeEdge.new { reply[:with] } }
  let(:updater) { described_class.new(edge.url, "omuco/isaan/ling*orm", headers: { "X-Gateway" => "chago" }) }
  let(:sent) { edge.requests.last }

  after { edge.close }

  # featurehub-protocol.yaml conformance: feature-update-request
  it "sends the update and nothing else" do
    updater.update("kwong pastry/1", value: "always wonder")
    aggregate_failures do
      expect([sent.verb, sent.target]).to eq(["PUT", "/features/omuco/isaan/ling*orm/kwong%20pastry%2F1"])
      expect(sent.headers).to include("content-type" => "application/json", "x-gateway" => "chago")
      expect(sent.headers).not_to include("x-featurehub")
      expect(JSON.parse(sent.body)).to eq("value" => "always wonder")
    end
  end

  {
    { value: false } => { "value" => false },
    { value: 0 } => { "value" => 0 },
    { value: { shop: ["ormkorn"] } } => { "value" => '{"shop":["ormkorn"]}' },
    { lock: true } => { "lock" => true },
    { value: "หลิงหลิง", lock: false } => { "value" => "หลิงหลิง", "lock" => false },
    { clear: true } => { "updateValue" => true }
  }.each do |update, body|
    it "sends #{update} as #{body}" do
      updater.update(:fiona, **update)
      expect(JSON.parse(sent.body)).to eq(body)
    end
  end

  it "keeps the query string of the host" do
    described_class.new("#{edge.url}/edge/?tenant=omuco", "ling*orm").update("tofu", lock: true)
    expect(sent.target).to eq("/edge/features/ling*orm/tofu?tenant=omuco")
  end

  # feature-update-outcomes
  { 200 => :applied, 201 => :applied, 202 => :unchanged, 400 => :invalid, 403 => :forbidden, 404 => :not_found,
    412 => :not_possible, 503 => :unavailable, 500 => :failed, 302 => :failed }.each do |status, outcome|
    it "is #{outcome} for a #{status}, and is not repeated" do
      reply[:with] = [status, {}, ""]
      result = updater.update("fiona", lock: true)
      expect([result.outcome, result.status, result.retry_after]).to eq([outcome, status, nil])
      expect(result.success?).to be(%i[applied unchanged].include?(outcome))
      expect(edge.requests.size).to eq(1)
    end
  end

  it "says when to try again" do
    now = Time.at(1_798_416_000)
    allow(Time).to receive(:now).and_return(now)
    { "7" => 7, (now + 60).httpdate => 60, "soon" => nil }.each do |header, expected|
      reply[:with] = [503, { "retry-after" => header }, ""]
      expect(updater.update("fiona", lock: true).retry_after).to eq(expected)
    end
  end

  it "fails without raising, and is not repeated, if there is no reply" do
    silent = FakeEdge.new { nil }
    result = described_class.new(silent.url, "ling*orm").update("fiona", lock: true)
    expect([result.outcome, result.status]).to eq([:failed, nil])
    expect(silent.requests.size).to eq(1)
  ensure
    silent.close
  end

  it "refuses what makes no sense" do
    aggregate_failures do
      [{}, { value: 1, clear: true }, { lock: "yes" }].each do |update|
        expect { updater.update("fiona", **update) }.to raise_error(ArgumentError)
      end
      expect { updater.update("", lock: true) }.to raise_error(ArgumentError)
      expect { described_class.new(edge.url, nil) }.to raise_error(ArgumentError)
      expect(edge.requests).to be_empty
    end
  end

  it "comes from a config with a connection" do
    config = FeatureHub::Sdk::FeatureHubConfig.new(edge.url, ["ling*orm"])
    config.extra_headers = { "X-Gateway" => "juad" }
    config.feature_updater.update("fiona", value: true)
    expect(sent.target).to eq("/features/ling*orm/fiona")
    expect(sent.headers["x-gateway"]).to eq("juad")
    with_env("FEATUREHUB_EDGE_URL" => nil) do
      expect { FeatureHub::Sdk::FeatureHubConfig.new.feature_updater }.to raise_error(ArgumentError)
    end
  end
end
