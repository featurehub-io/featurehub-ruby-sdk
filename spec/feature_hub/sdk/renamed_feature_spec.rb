# frozen_string_literal: true

# featurehub-protocol.yaml repository.renamed_feature, update_rule and notifications.deleteFeature
RSpec.describe FeatureHub::Sdk::FeatureHubRepository do
  subject(:repo) { described_class.new }

  let!(:old) { repo.feature("old") }
  let!(:new) { repo.feature("new") }

  def feature(id, key, version, value = "#{key} #{version}", **others)
    { "id" => id, "key" => key, "version" => version, "type" => "STRING", "value" => value, "l" => false }
      .merge(others.transform_keys(&:to_s))
  end

  def values
    [old.string, new.string]
  end

  def strategy(value, percentage: nil)
    { "id" => "pastry", "value" => value, "percentage" => percentage,
      "attributes" => [{ "fieldName" => "country", "type" => "STRING", "conditional" => "EQUALS",
                         "values" => ["thailand"] }] }.compact
  end

  # conformance: renamed-feature
  describe "a feature whose key changes" do
    before { repo.notify("features", [feature("1", "old", 1)], "streaming") }

    # FeatureHub does not give it a new version
    ["a full set", "a single update"].product([1, 2]).each do |how, version|
      it "moves to the new one by #{how} at version #{version}, and either key deletes it" do
        %w[old new].each do |deleted|
          renamed = feature("1", "new", version, "new 2")
          how == "a full set" ? repo.notify("features", [renamed]) : repo.notify("feature", renamed)
          expect(values).to eq([nil, "new 2"])
          expect([old.exists?, repo.extract_feature_state]).to eq([false, [renamed]])
          repo.notify("delete_feature", feature("1", deleted, 3))
          expect(values).to eq([nil, nil])
          repo.notify("features", [feature("1", "old", 1)])
        end
      end
    end

    it "moves if only the key is different" do
      repo.notify("feature", feature("1", "new", 1, "old 1"))
      expect(values).to eq([nil, "old 1"])
    end

    # conformance: renamed-feature-late-update
    it "does not move back by a late update, or a store's old set" do
      repo.notify("feature", feature("1", "new", 2))
      repo.notify("feature", feature("1", "old", 1))
      expect(values).to eq([nil, "new 2"])
      %w[redis-store memcache-store].each do |source|
        repo.notify("features", [feature("1", "old", 1)], source)
        expect(values).to eq([nil, "new 2"])
      end
      repo.notify("features", [feature("1", "old", 1)], "streaming")
      expect(values).to eq(["old 1", nil])
    end

    it "moves by a store's newer set, or a read-only one's whatever its version" do
      repo.notify("features", [feature("1", "new", 2)], "redis-store")
      expect(values).to eq([nil, "new 2"])
      repo.replace_features([feature("1", "old", 1)], "redis-store")
      expect(values).to eq(["old 1", nil])
    end

    it "leaves both alone if a single update has a lower version than the new key's feature" do
      repo.notify("features", [feature("1", "old", 1), feature("2", "new", 5)])
      repo.notify("feature", feature("1", "new", 2))
      expect(values).to eq(["old 1", "new 5"])
      repo.notify("feature", feature("1", "new", 6))
      expect(values).to eq([nil, "new 6"])
    end

    it "can change places with another, by any set" do
      %w[streaming redis-store].each_with_index do |source, i|
        repo.notify("features", [feature("1", "old", 1), feature("2", "new", 5)], "polling")
        repo.notify("features", [feature("2", "old", 6 + i), feature("1", "new", 2 + i)], source)
        expect(values).to eq(["old #{6 + i}", "new #{2 + i}"])
      end
    end

    it "can leave its key to another feature" do
      repo.notify("features", [feature("1", "new", 2), feature("2", "old", 1, "made again")])
      expect(values).to eq(["made again", "new 2"])
    end
  end

  # conformance: renamed-feature-store (repository.out_of_date_store)
  describe "a shared store's copy at the version FeatureHub sent" do
    before { repo.notify("features", [feature("1", "new", 2)], "streaming") }

    it "does not undo a rename or a change of type" do
      repo.notify("features", [feature("1", "old", 2), feature("3", "tofu", 1)], "redis-store")
      expect([values, repo.value("tofu")]).to eq([[nil, "new 2"], "tofu 1"])
      repo.notify("feature", feature("1", "old", 2), "redis-store")
      expect(values).to eq([nil, "new 2"])
      repo.notify("features", [feature("1", "new", 2, "true", type: "BOOLEAN")], "memcache-store")
      expect(new.feature_type).to eq("STRING")
    end

    it "leaves a key empty if its feature moves by a newer copy, and an older one of another cannot have it" do
      repo.notify("features", [feature("1", "old", 1), feature("2", "new", 2)], "streaming")
      repo.notify("features", [feature("1", "tofu", 3), feature("2", "old", 1)], "redis-store")
      expect([values, repo.value("tofu")]).to eq([[nil, "new 2"], "tofu 3"])
    end

    it "does not swap two keys back" do
      repo.notify("features", [feature("1", "old", 2), feature("2", "new", 2)], "streaming")
      repo.notify("features", [feature("1", "new", 2), feature("2", "old", 2)], "redis-store")
      expect(repo.extract_feature_state.to_h { |f| [f["id"], f["key"]] }).to eq("1" => "old", "2" => "new")
    end

    it "does not give its key to another feature, whatever the order" do
      others = [feature("1", "old", 2), feature("2", "new", 9), feature("4", "old", 1)]
      others.permutation.each do |set|
        repo.notify("features", set, "redis-store")
        expect(new.string).to eq("new 2")
        repo.notify("features", [feature("1", "new", 2)], "streaming")
      end
    end

    it "is used if it is newer, or FeatureHub has not sent anything" do
      repo.notify("features", [feature("1", "old", 3)], "redis-store")
      expect(values).to eq(["old 3", nil])
      other = described_class.new
      other.notify("features", [feature("1", "new", 2)], "redis-store")
      other.notify("features", [feature("1", "old", 2)], "redis-store")
      expect([other.value("old"), other.value("new")]).to eq(["old 2", nil])
    end
  end

  # featurehub-protocol.yaml required_fields: it counts as not in the set
  it "skips a feature whose version is not a number, or whose key is not text, and uses the others" do
    logger = instance_double(Logger, warn: nil, debug: nil, info: nil)
    repo = described_class.new(nil, logger)
    bad = [feature("1", "old", "2"), feature("3", 7, 1), feature("4", ["old"], 1)]
    2.times { |i| repo.notify("features", [feature("1", "old", 1), feature("2", "new", i)], "polling") }
    repo.notify("features", [*bad, feature("2", "new", 2)], "polling")
    bad.each { |one| repo.notify("feature", one, "polling") }
    expect([repo.value("old"), repo.value("new")]).to eq([nil, "new 2"])
    expect(logger).to have_received(:warn).exactly(6).times
  end

  it "compares by key a feature without an id" do
    repo.notify("features", [feature(nil, "old", 1), feature(nil, "new", 1)])
    repo.notify("feature", feature(nil, "new", 2))
    expect(values).to eq(["old 1", "new 2"])
    repo.notify("delete_feature", feature(nil, "old", 2))
    expect(values).to eq([nil, "new 2"])
  end

  # conformance: late-delete, where the first feature was held too
  it "keeps a feature made again from a late delete of the one that was held before it" do
    { deleted: ->(first) { repo.notify("delete_feature", first) },
      left_out: ->(_) { repo.notify("features", []) },
      replaced: ->(_) {} }.each_value do |remove|
      first = feature("1", "old", 7)
      repo.notify("features", [first])
      remove.call(first)
      repo.notify("features", [feature("2", "old", 1, "always wonder")])
      repo.notify("delete_feature", first)
      expect(old.string).to eq("always wonder")
      repo.notify("features", [])
    end
  end

  # conformance: strategies-only-change
  it "takes a change of only the strategies, at the same version" do
    context = FeatureHub::Sdk::ClientContext.new(repo).country("thailand")
    repo.notify("features", [feature("1", "old", 1, strategies: [strategy("ling")])], "redis-store")
    expect(context.string("old")).to eq("ling")
    repo.notify("features", [feature("1", "old", 1, strategies: [strategy("orm")])])
    expect(context.string("old")).to eq("orm")
    repo.notify("feature", feature("1", "old", 1, strategies: [strategy("fiona")]))
    expect(context.string("old")).to eq("fiona")
    repo.notify("feature", feature("1", "old", 1))
    expect(context.string("old")).to eq("old 1")
  end

  it "takes no strategies, however they are written, for the same" do
    held = feature("1", "old", 1)
    repo.notify("features", [held])
    [nil, []].each { |none| repo.notify("feature", held.merge("strategies" => none)) }
    expect(repo.extract_feature_state).to eq([held])
  end

  # conformance: id-only-change
  it "evaluates a percentage by the new id, if only that changes" do
    context = FeatureHub::Sdk::ClientContext.new(repo).user_key("kornaphat")
    half = [{ "id" => "pastry", "value" => "tofu", "percentage" => 500_000, "attributes" => [] }]
    reads = (1..20).map do |id|
      repo.notify("features", [feature(id.to_s, "old", 1, "juad", strategies: half)])
      expect(old.id).to eq(id.to_s)
      context.string("old")
    end
    expect(reads.uniq).to contain_exactly("tofu", "juad")
  end
end
