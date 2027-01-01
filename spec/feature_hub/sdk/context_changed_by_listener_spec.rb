# frozen_string_literal: true

require "json"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml providers.context_change.requests.changed_by_a_listener, conformance:
# context-changed-by-a-listener. There is one user, whose plan goes from free to paid, and to gold at once.
RSpec.describe "a user's plan that is changed again by a listener, while it is being changed" do
  let(:edge) do
    FakeEdge.new do |request|
      plan = request.headers["x-featurehub"]
      feature = { id: "1", key: "shop", version: 1, type: "STRING", value: "kwong #{plan}", l: false }
      [200, {}, JSON.generate([{ features: [feature] }])]
    end
  end
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(edge.url, ["omuco/isaan/ling"]) }
  let(:context) { config.new_context.attribute_value("plan", "free") }
  let(:told) { [] }

  after do
    config.close
    edge.close
  end

  def sent
    edge.requests.map { |request| request.headers["x-featurehub"] }
  end

  # The application's own connection. It gives each plan its features, and first reports a failure at the moment given.
  def own_service(moment, told)
    Class.new(FeatureHub::Sdk::EdgeService) do
      define_method(:initialize) do |*args|
        super(*args)
        fail_at(:initialize)
      end

      # as it is made it can still be given the plan from before the change
      define_method(:fail_at) do |now|
        notify_failed("failed", "own") if now == moment && (moment != :context_change || told.last == "plan=paid")
      end

      define_method(:give) do |header|
        feature = { "id" => "1", "key" => "shop", "version" => 1, "type" => "STRING", "value" => "kwong #{header}" }
        notify_features("features", [feature], "own", header)
      end

      define_method(:context_change) do |header|
        told << header
        fail_at(:context_change)
        give(header)
      end

      define_method(:carry_on) do |header|
        told << header
        fail_at(:carry_on)
        give(header)
      end
    end
  end

  # Changes it once, with the same context or another of the config's: they are for the one user
  def change_when_told(same)
    changed = false
    lambda do |*|
      next if changed

      changed = true
      (same ? context : config.new_context).attribute_value("plan", "gold").build
    end
  end

  def expect_gold
    expect(told.last).to eq("plan=gold")
    expect(told.drop_while { |plan| plan != "plan=gold" }.uniq).to eq(["plan=gold"])
    expect(config.repository.value("shop")).to eq("kwong plan=gold")
    expect(config.repository).to be_current_context("plan=gold")
    expect(context.attribute_value("plan", "gold").build.string("shop")).to eq("kwong plan=gold")
    expect(told.last).to eq("plan=gold")
  end

  [true, false].each do |same|
    describe "with #{same ? "the same" : "another"} context" do
      it "is not told to the application's own connection after the newer one, if that failed as it was told" do
        config.edge_service_provider(own_service(:context_change, told).method(:new))
        context.build
        config.add_connection_listener(&change_when_told(same))
        context.attribute_value("plan", "paid").build
        expect_gold
      end

      %i[initialize carry_on].each do |moment|
        it "is not told to one that is made as it changes, and fails in #{moment}" do
          config.use_polling_edge_service(30)
          context.build
          config.add_connection_listener(&change_when_told(same))
          config.edge_service_provider(own_service(moment, told).method(:new))
          context.attribute_value("plan", "paid").build
          expect_gold
        end

        it "is not told to one that is made as it changes, after the context was read, and fails in #{moment}" do
          config.use_polling_edge_service(30)
          context.build
          config.add_connection_listener(&change_when_told(same))
          service = own_service(moment, told)
          allow(context).to receive(:check_user).and_wrap_original do |original|
            original.call
            config.edge_service_provider(service.method(:new)) if told.empty?
          end
          context.attribute_value("plan", "paid").build
          expect_gold
        end
      end

      it "is not told to one that replaces another by itself, and fails as it carries on" do
        config.use_polling_edge_service(30)
        context.build
        context.attribute_value("plan", "paid").build
        config.add_connection_listener(&change_when_told(same))
        config.edge_service_provider(own_service(:carry_on, told).method(:new))
        config.init
        expect_gold
      end

      %i[use_polling_edge_service use_passive_polling_edge_service].product([0, 30]).each do |mode, interval|
        it "is not asked for after the newer one, with #{mode} every #{interval}, and a repository that is told" do
          config.public_send(mode, interval)
          context.build
          change = change_when_told(same)
          allow(config.repository).to receive(:context_changed).and_wrap_original do |original, header|
            original.call(header)
            change.call if header == "plan=paid"
          end
          context.attribute_value("plan", "paid").build
          expect(sent).to eq(%w[plan=free plan=gold])
          expect(config.repository.value("shop")).to eq("kwong plan=gold")
          config.new_context.attribute_value("plan", "paid").build
          expect(config.repository.value("shop")).to eq("kwong plan=paid")
        end
      end
    end
  end

  it "leaves a context that was not told with no values, not its old ones, and it is told when it is built again" do
    config.edge_service_provider(own_service(nil, told).method(:new))
    context.build
    change = change_when_told(false)
    allow(config.repository).to receive(:context_changed).and_wrap_original do |original, header|
      original.call(header)
      change.call if header == "plan=paid"
    end
    context.attribute_value("plan", "paid").build
    expect(told).to eq(%w[plan=free plan=gold])
    config.new_context.attribute_value("plan", "free").build
    expect(context.string("shop")).to be_nil
    2.times { context.build }
    expect(told).to eq(%w[plan=free plan=gold plan=free plan=paid])
    expect(context.string("shop")).to eq("kwong plan=paid")
  end

  it "leaves it with none either if it was changed as the connection was made" do
    config.use_polling_edge_service(30)
    context.build
    config.add_connection_listener(&change_when_told(false))
    config.edge_service_provider(own_service(:initialize, told).method(:new))
    context.attribute_value("plan", "paid").build
    config.new_context.attribute_value("plan", "free").build
    expect(config.repository.value("shop")).to eq("kwong plan=free")
    expect(context.string("shop")).to be_nil
    expect(context.build.string("shop")).to eq("kwong plan=paid")
  end

  # polling_transport.context_changed.same_context
  it "is not told again to a connection that brought its features and then raised an error" do
    service = Class.new(FeatureHub::Sdk::EdgeService) do
      attr_accessor :told

      def context_change(header)
        (self.told ||= []) << header
        feature = { "id" => "1", "key" => "shop", "version" => 1, "type" => "STRING", "value" => header }
        repository.receiver_for(header).notify("features", [feature], "own")
        raise ArgumentError, "Fwend"
      end
    end
    config.edge_service_provider(service.method(:new))
    expect { context.build }.to raise_error(ArgumentError)
    2.times { context.build }
    expect(config.get_or_create_edge_service.told).to eq(["plan=free"])
    expect(context.string("shop")).to eq("plan=free")
  end
end
