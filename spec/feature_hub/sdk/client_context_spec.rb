# frozen_string_literal: true

class ContextKeys
  include FeatureHub::Sdk::ContextKeys
end

require "json"

RSpec.describe FeatureHub::Sdk::ClientContext do
  before do
    @repo = instance_double(FeatureHub::Sdk::InternalFeatureRepository)
    @ctx = FeatureHub::Sdk::ClientContext.new(@repo)
  end

  it "should store and retrieve context" do
    aggregate_failures do
      expect(@ctx.user_key("fred").get_attr(ContextKeys::USERKEY)).to eq(["fred"])
      country = FeatureHub::Sdk::StrategyAttributeCountryName::Afghanistan
      expect(@ctx.country(country).get_attr(ContextKeys::COUNTRY)).to eq([country])
      device = FeatureHub::Sdk::StrategyAttributeDeviceName::Browser
      expect(@ctx.device(device).get_attr(ContextKeys::DEVICE)).to eq([device])

      version = "1.567"
      expect(@ctx.version(version).get_attr(ContextKeys::VERSION)).to eq([version])

      expect(@ctx.attribute_value("flavour", "cumberlands").get_attr("flavour")).to eq(["cumberlands"])
      expect(@ctx.attribute_value("texture", %w[crisp hearty]).get_attr("texture")).to eq(%w[crisp hearty])

      platform = FeatureHub::Sdk::StrategyAttributePlatformName::Ios
      @ctx.platform(platform)
      expect(@ctx.get_attr(ContextKeys::PLATFORM)).to eq([platform])

      @ctx.clear
      expect(@ctx.get_attr(ContextKeys::PLATFORM)).to eq([])
    end
  end

  it "should be able to use user or session value for default percentage" do
    @ctx.user_key("user")
    expect(@ctx.default_percentage_key).to eq("user")
    @ctx.session_key("session") # session overrides user
    expect(@ctx.default_percentage_key).to eq("session")
  end

  it "should support passthrough" do
    feature = instance_double(FeatureHub::Sdk::FeatureStateHolder)
    expect(@repo).to receive(:feature).with("str_feature").and_return(feature)
    expect(@repo.feature("str_feature")).to eq(feature)
  end

  describe "features support passthrough" do
    before do
      @feature = instance_double(FeatureHub::Sdk::FeatureStateHolder)
      expect(@repo).to receive(:feature).with("feature").and_return(@feature)
      allow(@feature).to receive(:with_context).with(@ctx).and_return(@feature)
    end

    it "string" do
      expect(@feature).to receive(:string).and_return("str")
      expect(@ctx.string("feature")).to eq("str")
    end

    it "number" do
      expect(@feature).to receive(:number).and_return("number")
      expect(@ctx.number("feature")).to eq("number")
    end

    it "boolean" do
      expect(@feature).to receive(:boolean).and_return(true)
      expect(@ctx.boolean("feature")).to eq(true)
    end

    it "flag" do
      expect(@feature).to receive(:flag).and_return(true)
      expect(@ctx.flag("feature")).to eq(true)
    end

    it "json" do
      data = '{"a":1}'
      expect(@feature).to receive(:raw_json).and_return(data)
      expect(@ctx.json("feature")).to eq(JSON.parse(data))
    end

    it "raw_json" do
      expect(@feature).to receive(:raw_json).and_return("raw_json")
      expect(@ctx.raw_json("feature")).to eq("raw_json")
    end

    it "enabled?" do
      expect(@feature).to receive(:enabled?).and_return(true)
      expect(@ctx.enabled?("feature")).to eq(true)
    end

    it "set?" do
      expect(@feature).to receive(:set?).and_return(true)
      expect(@ctx.set?("feature")).to eq(true)
    end

    it "exists?" do
      expect(@feature).to receive(:exists?).and_return(true)
      expect(@ctx.exists?("feature")).to eq(true)
    end

    it "gets the feature" do
      expect(@ctx.feature("feature")).to eq(@feature)
    end
  end

  it "can chain" do
    @ctx.build.build_sync
  end

  describe "initialization with attrs" do
    it "pre-populates attributes from a hash passed to the constructor" do
      ctx = FeatureHub::Sdk::ClientContext.new(@repo, { userkey: "init_user", custom: "val" })
      aggregate_failures do
        expect(ctx.get_attr(ContextKeys::USERKEY)).to eq(["init_user"])
        expect(ctx.get_attr(:custom)).to eq(["val"])
      end
    end

    it "works fine with no attrs argument" do
      ctx = FeatureHub::Sdk::ClientContext.new(@repo)
      expect(ctx.get_attr(ContextKeys::USERKEY)).to eq([])
    end
  end

  describe "#attribute_value" do
    it "removes the key when passed nil" do
      @ctx.attribute_value("flavour", "cumberlands")
      @ctx.attribute_value("flavour", nil)
      expect(@ctx.get_attr(:flavour)).to eq([])
    end

    it "has the key, without values, when passed an empty array" do
      @ctx.attribute_value("flavour", "cumberlands")
      @ctx.attribute_value("flavour", [])
      expect([@ctx.get_attr(:flavour), @ctx.attribute?(:flavour)]).to eq([[], true])
    end

    # rollout-strategies.yaml algorithm.attributes_match
    %w[DATE DATETIME].each do |type|
      it "is not given the current time for a #{type} it has without values, but is for one it lacks" do
        strategy = { "id" => "1", "value" => "chago",
                     "attributes" => [{ "conditional" => "GREATER", "fieldName" => "anniversary", "type" => type,
                                        "values" => ["2000-01-01#{"T00:00:00Z" if type == "DATETIME"}"] }] }
        repo = FeatureHub::Sdk::FeatureHubRepository.new
        repo.notify("features", [{ "id" => "1", "key" => "shop", "version" => 1, "type" => "STRING",
                                   "value" => "uni", "strategies" => [strategy] }])
        context = FeatureHub::Sdk::ClientContext.new(repo)
        expect(context.string("shop")).to eq("chago")
        expect(context.attribute_value("anniversary", []).string("shop")).to eq("uni")
        expect(context.attribute_value("anniversary", nil).string("shop")).to eq("chago")
      end
    end

    it "treats nil the same as empty — does not set the key if it was never set" do
      @ctx.attribute_value("flavour", nil)
      expect(@ctx.get_attr(:flavour)).to eq([])
    end

    it "returns self for chaining when passed nil" do
      expect(@ctx.attribute_value("flavour", nil)).to eq(@ctx)
    end

    it "does nothing when key is nil" do
      @ctx.attribute_value(nil, "cumberlands")
      expect(@ctx.instance_variable_get(:@attributes)).to be_empty
    end

    it "does nothing when key is an empty string" do
      @ctx.attribute_value("", "cumberlands")
      expect(@ctx.get_attr("")).to eq([])
    end

    it "returns self for chaining when key is nil" do
      expect(@ctx.attribute_value(nil, "cumberlands")).to eq(@ctx)
    end
  end

  describe "#assign" do
    it "sets well-known keys via their dedicated methods" do
      @ctx.assign({ userkey: "fred", session: "sess1" })
      aggregate_failures do
        expect(@ctx.get_attr(ContextKeys::USERKEY)).to eq(["fred"])
        expect(@ctx.get_attr(ContextKeys::SESSION)).to eq(["sess1"])
      end
    end

    it "accepts string keys for well-known attributes" do
      @ctx.assign({ "userkey" => "stringuser", "country" => "nz" })
      aggregate_failures do
        expect(@ctx.get_attr(ContextKeys::USERKEY)).to eq(["stringuser"])
        expect(@ctx.get_attr(ContextKeys::COUNTRY)).to eq(["nz"])
      end
    end

    it "merges unknown keys via attribute_value" do
      @ctx.assign({ flavour: "cumberlands", texture: %w[crisp hearty] })
      aggregate_failures do
        expect(@ctx.get_attr(:flavour)).to eq(["cumberlands"])
        expect(@ctx.get_attr(:texture)).to eq(%w[crisp hearty])
      end
    end

    it "handles a mixed hash of well-known and unknown keys" do
      @ctx.assign({ userkey: "u1", platform: "ios", custom_attr: "val" })
      aggregate_failures do
        expect(@ctx.get_attr(ContextKeys::USERKEY)).to eq(["u1"])
        expect(@ctx.get_attr(ContextKeys::PLATFORM)).to eq(["ios"])
        expect(@ctx.get_attr(:custom_attr)).to eq(["val"])
      end
    end

    it "returns self for chaining" do
      expect(@ctx.assign({})).to eq(@ctx)
    end
  end
end
