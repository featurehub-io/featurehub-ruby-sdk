# frozen_string_literal: true

require_relative "../../support/fake_edge"

# featurehub-protocol.yaml providers.context_change.single_context.one_user_enforced
RSpec.describe "a server-evaluated key" do
  let(:edge) { FakeEdge.new { [200, {}, "[]"] } }
  let(:key) { "omuco/isaan/ling" }
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(edge.url, [key]).tap { |c| c.use_polling_edge_service(30) } }
  let(:context) { config.new_context }

  after do
    config.close
    edge.close
  end

  def refused
    raise_error(ArgumentError, /close this config.*create a new one/i) do |error|
      expect(error.message).not_to match(/kwong|sirilak/i)
    end
  end

  # nil is an anonymous user, and "" is too
  [%w[kwong sirilak], %w[kwong KWONG], [nil, "kwong"], ["", "kwong"], ["kwong", nil],
   ["kwong", ""]].each do |own, other|
    it "keeps serving #{own.inspect}, and refuses #{other.inspect}" do
      context.user_key(own).country("isaan").build
      requests = edge.requests.size
      expect { context.user_key(other).country("bangkok").build }.to refused
      expect([edge.requests.size, config.repository.ready?]).to eq([requests, true])
      # the context is as it was, so the user's own attributes can still change
      expect(context.get_attr(:country)).to eq(["isaan"])
      context.country("bangkok").build
      expect(edge.requests.last.headers["x-featurehub"]).to include("country=bangkok")
      expect(edge.requests.last.headers["x-featurehub"].include?("userkey=kwong")).to eq(own == "kwong")
    end
  end

  it "keeps the user's attributes as they were if the application changes the list, or text, it gave" do
    users = [+"kwong"]
    context.attribute_value(:userkey, users).build
    users[0].replace("sirilak")
    expect { context.build }.to refused
    users[0] = "sirilak"
    context.country("bangkok").build
    expect(edge.requests.last.headers["x-featurehub"]).to eq("country=bangkok,userkey=kwong")
  end

  it "refuses another user in another context of the same config, and after reconnecting" do
    context.user_key("kwong").build
    expect { config.new_context.user_key("sirilak").build }.to refused
    config.force_new_edge_service
    expect { config.new_context.user_key("sirilak").build }.to refused
    config.new_context.user_key("kwong").country("isaan").build
    expect(edge.requests.last.headers["x-featurehub"]).to eq("country=isaan,userkey=kwong")
  end

  # one_user_enforced.afterwards, conformance: another-user-after-restart
  { "closed" => lambda(&:close),
    "closed, and asked for another connection" => lambda do |config|
      config.close
      config.force_new_edge_service
    end,
    "reconnected" => lambda(&:force_new_edge_service) }.each do |how, change|
    it "is still for the same user once the config is #{how}" do
      context.user_key("kwong").attribute_value("plan", "free").build
      held = config.repository.extract_feature_state
      repository = config.repository
      change.call(config)
      requests = edge.requests.size
      ["sirilak", nil].each { |other| expect { context.user_key(other).build }.to refused }
      expect([edge.requests.size, repository.extract_feature_state]).to eq([requests, held])
      expect { context.attribute_value("plan", "paid").build }.not_to raise_error
      other = FeatureHub::Sdk::FeatureHubConfig.new(edge.url, [key])
      other.use_polling_edge_service(30)
      expect { other.new_context.user_key("sirilak").build }.not_to raise_error
      other.close
    end
  end

  it "does not take a config that has only connected to have a user" do
    config.init
    expect { context.user_key("kwong").build }.not_to raise_error
  end

  context "if it is client-evaluated instead" do
    let(:key) { "omuco/isaan/ling*orm" }

    it "takes any number of users" do
      expect { %w[kwong sirilak].each { |user| context.user_key(user).build } }.not_to raise_error
    end
  end
end
