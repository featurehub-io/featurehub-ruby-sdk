# frozen_string_literal: true

require "json"

# The conformance suite of featurehub-sdk-docs specs/rollout-strategies.yaml. The fixture is a copy of the one there
# (specs/fixtures/typescript_golden.json), and must stay identical to it.
RSpec.describe "rollout strategies conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../../../fixtures/typescript_golden.json", __dir__)))

  def evaluate(strategies, attributes, feature_id)
    context = FeatureHub::Sdk::ClientContext.new(nil, attributes)
    strategies = strategies.map { |s| FeatureHub::Sdk::Impl::RolloutStrategy.new(s) }
    result = FeatureHub::Sdk::Impl::ApplyFeature.new.apply(strategies, "ling", feature_id, context)
    [result.matched, result.value]
  end

  it "gives every percentage" do
    calculator = FeatureHub::Sdk::Impl::Murmur3PercentageCalculator.new
    wrong = fixture["percentage"].reject do |c|
      calculator.determine_client_percentage(c["key"], c["id"]) == c["value"]
    end
    expect(wrong).to eq([])
  end

  fixture["matchers"].group_by { |c| c["type"] }.each do |type, cases|
    it "matches #{type} attributes" do
      wrong = cases.reject do |c|
        strategy = { "id" => "orm", "value" => "x",
                     "attributes" => [{ "conditional" => c["conditional"], "fieldName" => "f", "type" => type,
                                        "values" => c["values"] }] }
        # "throw" is where TypeScript raised, which must be no match
        evaluate([strategy], { "f" => [c["supplied"]] }, "isaan").first == (c["result"] == true)
      end
      expect(wrong).to eq([])
    end
  end

  # "empty strategy first" records a TypeScript bug that must not be reproduced
  fixture["apply"].reject { |c| c["name"] == "empty strategy first" }.group_by { |c| c["name"] }.each do |name, cases|
    it "applies strategies: #{name}" do
      wrong = cases.reject do |c|
        evaluate(c["strategies"], c["context"], c["featureValueId"]) == [c["matched"], c["value"]]
      end
      expect(wrong).to eq([])
    end
  end

  it "is not affected by a strategy with neither a percentage nor attributes" do
    strategies = [{ "id" => "a", "value" => "never" }, { "id" => "b", "percentage" => 1_000_000, "value" => "all" }]
    expect(evaluate(strategies, { userkey: "orm" }, "fv")).to eq([true, "all"])
  end
end
