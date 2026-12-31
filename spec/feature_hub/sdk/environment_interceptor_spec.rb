# frozen_string_literal: true

RSpec.describe FeatureHub::Sdk::EnvironmentInterceptor do
  it "should pick up overrides from the environment" do
    expect(ENV).to receive(:fetch).with("FEATUREHUB_OVERRIDE_FEATURES", "false").and_return("true")
    expect(ENV).to receive(:fetch).with("FEATUREHUB_blah", nil).and_return("ruby")

    matched, val = FeatureHub::Sdk::EnvironmentInterceptor.new.intercepted_value(:blah, nil, nil)
    expect(matched).to eq(true)
    expect(val).to eq("ruby")
  end

  def overridden(type, value, override)
    allow(ENV).to receive(:fetch).with("FEATUREHUB_OVERRIDE_FEATURES", "false").and_return("true")
    allow(ENV).to receive(:fetch).with("FEATUREHUB_kwong_pastry", nil).and_return(override)
    repo = FeatureHub::Sdk::FeatureHubRepository.new
    repo.notify("features", [{ "id" => "1", "key" => "kwong pastry", "version" => 1, "type" => type,
                               "value" => value }])
    repo.register_interceptor(described_class.new)
    repo.feature("kwong pastry")
  end

  it "turns a boolean on" do
    ["true", "TRUE", " true "].each do |override|
      feature = overridden("BOOLEAN", false, override)
      expect(feature.flag).to eq(true)
      expect(feature).to be_enabled
    end
  end

  it "turns a boolean off" do
    ["false", "off", ""].each do |override|
      feature = overridden("BOOLEAN", true, override)
      expect(feature.flag).to eq(false)
      expect(feature).not_to be_enabled
    end
  end

  it "gives a number, and ignores what is not one" do
    expect(overridden("NUMBER", 1, "2.5").number).to eq(2.5)
    expect(overridden("NUMBER", 1, "fwend").number).to eq(1)
    expect(overridden("NUMBER", 1, "0x10").number).to eq(16.0)
  end

  it "gives strings and JSON as they are" do
    expect(overridden("STRING", "tofu", "true").string).to eq("true")
    expect(overridden("JSON", "{}", '{"shop":"omu&co"}').raw_json).to eq('{"shop":"omu&co"}')
  end
end
