# frozen_string_literal: true

require "json"

RSpec.describe FeatureHub::Sdk::Impl::ApplyFeature do
  let(:percent) { instance_double(FeatureHub::Sdk::PercentageCalculator) }
  let(:matcher) { instance_double(FeatureHub::Sdk::Impl::MatcherRepository) }
  let(:s_matcher) { instance_double(FeatureHub::Sdk::Impl::StrategyMatcher) }
  let(:context) { instance_double(FeatureHub::Sdk::ClientContext) }
  let(:apply) { FeatureHub::Sdk::Impl::ApplyFeature.new(percent, matcher) }

  before do
    allow(matcher).to receive(:find_matcher).and_return(s_matcher)
    allow(s_matcher).to receive(:accepts?).and_return(true)
  end

  it "should always return false when an undefined context" do
    found = apply.apply([FeatureHub::Sdk::Impl::RolloutStrategy.new({})], "key", "fld", nil)
    expect(found.matched).to eq(false)
    expect(found.value).to eq(nil)
  end

  it "should return false when there are no rollout strategies" do
    found = apply.apply([], "key", "fld", context)
    expect(found.matched).to eq(false)
    expect(found.value).to eq(nil)
  end

  it "should return false when strategies are nil" do
    found = apply.apply(nil, "key", "fld", context)
    expect(found.matched).to eq(false)
    expect(found.value).to eq(nil)
  end

  it "should be false if no strategies match context" do
    expect(context).to receive(:default_percentage_key).and_return("userkey-value")
    expect(context).to receive(:get_attr).with("warehouseId").and_return([])
    json_data = JSON.parse({
      attributes: [
        {
          fieldName: "warehouseId",
          conditional: "INCLUDES",
          values: ["ponsonby"],
          type: "STRING"
        }
      ]
    }.to_json)
    found = apply.apply([FeatureHub::Sdk::Impl::RolloutStrategy.new(json_data)], "FEATURE_NAME", "fld", context)

    expect(found.matched).to eq(false)
    expect(found.value).to eq(nil)
  end

  describe "match receivers" do
    before do
      expect(context).to receive(:default_percentage_key).and_return("userkey-value")
      expect(context).to receive(:get_attr).with("warehouseId").and_return(["ponsonby"])
      json_data = JSON.parse({
        value: "sausage",
        attributes: [
          {
            fieldName: "warehouseId",
            conditional: "INCLUDES",
            values: ["ponsonby"],
            type: "STRING"
          }
        ]
      }.to_json)
      @rsi = FeatureHub::Sdk::Impl::RolloutStrategy.new(json_data)
    end

    it "should not match percentage and should match" do
      expect(s_matcher).to receive(:match).with("ponsonby", @rsi.attributes[0]).and_return(true)
      found = apply.apply([@rsi], "FEATURE_NAME", "fld", context)

      expect(found.matched).to eq(true)
      expect(found.value).to eq("sausage")
    end

    it "should not match the field comparison if the value is different" do
      expect(s_matcher).to receive(:match).with("ponsonby", @rsi.attributes[0]).and_return(false)
      found = apply.apply([@rsi], "FEATURE_NAME", "fld", context)

      expect(found.matched).to eq(false)
      expect(found.value).to eq(nil)
    end
  end

  it "should not extract values ouf of context if there are no percentage attributes" do
    expect(context).to receive(:default_percentage_key).and_return("user@email")
    strategy = instance_double(FeatureHub::Sdk::Impl::RolloutStrategy)
    expect(strategy).to receive(:percentage_attributes?).and_return(false)
    expect(FeatureHub::Sdk::Impl::ApplyFeature.determine_percentage_key(context, strategy)).to eq("user@email")
  end

  it "should extract values ouf of context when calculating percentage" do
    expect(context).to receive(:get_attr).with("a", "<none>").and_return(["one-thing"])
    expect(context).to receive(:get_attr).with("b", "<none>").and_return(["two-thing"])
    strategy = instance_double(FeatureHub::Sdk::Impl::RolloutStrategy)
    expect(strategy).to receive(:percentage_attributes?).and_return(true)
    expect(strategy).to receive(:percentage_attributes).and_return(%w[a b])
    expect(FeatureHub::Sdk::Impl::ApplyFeature.determine_percentage_key(context, strategy)).to eq("one-thing$two-thing")
  end

  it "should ignore a bad percentage request" do
    expect(percent).to receive(:determine_client_percentage).with("userkey", "fid").and_return(21)
    expect(context).to receive(:default_percentage_key).and_return("userkey").at_least(:once)
    json_data = JSON.parse({
      value: "sausage",
      percentage: 20
    }.to_json)

    rsi = FeatureHub::Sdk::Impl::RolloutStrategy.new(json_data)
    found = apply.apply([rsi], "FEATURE_NAME", "fid", context)
    expect(found.matched).to eq(false)
    expect(found.value).to eq(nil)
  end

  describe "it should match out percentages" do
    let(:rsi) do
      json_data = JSON.parse({
        value: "sausage",
        percentage: 20,
        attributes: [
          {
            fieldName: "warehouseId",
            conditional: "INCLUDES",
            values: ["ponsonby"],
            type: "STRING"
          }
        ]
      }.to_json)

      FeatureHub::Sdk::Impl::RolloutStrategy.new(json_data)
    end

    before do
      expect(percent).to receive(:determine_client_percentage).with("userkey", "fid").and_return(15)
      expect(context).to receive(:default_percentage_key).and_return("userkey").at_least(:once)
    end

    # this one is more of an integration test as the strategy matchers are not mocked out
    it "should match percentage and match attributes" do
      expect(context).to receive(:get_attr).with("warehouseId").and_return(["ponsonby"]).at_least(:once)
      apply = FeatureHub::Sdk::Impl::ApplyFeature.new(percent, FeatureHub::Sdk::Impl::MatcherRegistry.new)
      found = apply.apply([rsi], "FEATURE_NAME", "fid", context)
      expect(found.matched).to eq(true)
      expect(found.value).to eq("sausage")
    end

    it "should not match the attribute and hence fail the overall percent match" do
      expect(context).to receive(:get_attr).with("warehouseId").and_return([]).at_least(:once)
      apply = FeatureHub::Sdk::Impl::ApplyFeature.new(percent, FeatureHub::Sdk::Impl::MatcherRegistry.new)
      found = apply.apply([rsi], "FEATURE_NAME", "fid", context)
      expect(found.matched).to eq(false)
      expect(found.value).to eq(nil)
    end
  end

  describe "with real matchers" do
    let(:registry) { FeatureHub::Sdk::Impl::MatcherRegistry.new }

    def evaluate(attributes, *strategies)
      calculator = FeatureHub::Sdk::Impl::Murmur3PercentageCalculator.new
      strategies = strategies.map { |s| FeatureHub::Sdk::Impl::RolloutStrategy.new(JSON.parse(s.to_json)) }
      described_class.new(calculator, registry)
                     .apply(strategies, "ling", "fv1", FeatureHub::Sdk::ClientContext.new(nil, attributes))
    end

    def matches?(type, conditional, values, supplied)
      attribute = { fieldName: "shop", type: type, conditional: conditional, values: values }
      evaluate({ shop: supplied }, { id: "1", value: "x", attributes: [attribute] }).matched
    end

    it "should never match an attribute the context does not have" do
      [nil, ["kwong pastry"]].each do |values|
        %w[EQUALS NOT_EQUALS EXCLUDES].each do |conditional|
          expect(matches?("STRING", conditional, values, nil)).to eq(false)
        end
      end
    end

    it "should give the second of two percentages its own share" do
      split = Hash.new(0)
      1000.times do |i|
        applied = evaluate({ userkey: "orm#{i}" }, { id: "1", percentage: 200_000, value: "ling" },
                           { id: "2", percentage: 300_000, value: "orm" })
        split[applied.value] += 1
      end
      aggregate_failures do
        expect(split["ling"]).to be_within(50).of(200)
        expect(split["orm"]).to be_within(50).of(300)
      end
    end

    it "should need every value for an exclusion, and one for anything else" do
      aggregate_failures do
        expect(matches?("STRING", "EXCLUDES", ["isaan"], ["isaan", "kohn kaen"])).to eq(false)
        expect(matches?("STRING", "NOT_EQUALS", ["isaan"], ["isaan", "kohn kaen"])).to eq(false)
        expect(matches?("STRING", "NOT_EQUALS", ["isaan"], ["chago", "kohn kaen"])).to eq(true)
        expect(matches?("STRING", "EQUALS", ["isaan"], ["isaan", "kohn kaen"])).to eq(true)
        expect(matches?("NUMBER", "NOT_EQUALS", [5], ["fwend", 6])).to eq(true)
        expect(matches?("NUMBER", "NOT_EQUALS", [5], ["fwend"])).to eq(false)
      end
    end

    it "should not take a list without values for today" do
      greater = { type: "DATE", conditional: "GREATER", values: ["2000-01-01"] }
      evaluated = lambda do |field, attributes|
        evaluate(attributes, { id: "1", value: "x", attributes: [greater.merge(fieldName: field)] }).matched
      end
      aggregate_failures do
        expect(evaluated.call("shop", { shop: [nil] })).to eq(false)
        expect(evaluated.call("country", { country: [] })).to eq(false)
        expect(evaluated.call("country", { country: nil })).to eq(true)
        expect(evaluated.call("now", { now: [] })).to eq(true)
        expect(evaluated.call("now", { now: [nil] })).to eq(false)
      end
    end

    it "should compare a date with today if the context has none" do
      attribute = { fieldName: "now", type: "DATETIME", conditional: "GREATER", values: ["2000-01-01T00:00:00Z"] }
      expect(evaluate({}, { id: "1", value: "x", attributes: [attribute] }).matched).to eq(true)
    end
  end
end
