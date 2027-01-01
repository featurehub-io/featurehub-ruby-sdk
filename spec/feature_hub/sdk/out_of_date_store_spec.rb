# frozen_string_literal: true

# featurehub-protocol.yaml repository.out_of_date_store, conformance: renamed-feature-store; and feature-store.yaml
# raw_feature_updates.which_are_stores, conformance: own-store-is-a-store.
RSpec.describe "a store's features, once FeatureHub has sent its own" do
  let(:repository) { FeatureHub::Sdk::FeatureHubRepository.new }

  def feature(id, key, version, value = "#{id} at #{version}")
    { "id" => id, "key" => key, "version" => version, "type" => "STRING", "value" => value, "l" => false }
  end

  def held(repo = repository)
    repo.extract_feature_state.to_h { |f| [f["key"], f.values_at("id", "version", "value")] }
  end

  [[1, 1, 1], [2, 1, 2], [2, 2, 2]].each do |versions|
    it "change nothing if none is newer, whatever keys they have and in any order, with versions #{versions}" do
      ids = %w[ling orm fiona]
      sent = ids.each_with_index.map { |id, i| feature(id, "key-#{i}", versions[i]) }
      copies = sent.map do |f|
        others = (0..3).map { |i| "key-#{i}" } - [f["key"]]
        [f] + others.product((1..f["version"]).to_a).map { |key, version| feature(f["id"], key, version, "tofu") }
      end
      wrong = copies.first.product(*copies.drop(1)).flat_map { |set| set.permutation.to_a }.reject do |set|
        repo = FeatureHub::Sdk::FeatureHubRepository.new
        repo.notify("features", sent, "polling")
        before = held(repo)
        repo.notify("features", set, "redis-store")
        held(repo) == before
      end
      expect(wrong.first(3)).to eq([])
    end
  end

  [false, true].each do |reversed|
    it "are used if newer, though an older copy of another has the same key, #{reversed ? "after" : "before"} it" do
      repository.notify("features", [feature("ling", "chago", 1), feature("orm", "juad", 1)], "polling")
      set = [feature("ling", "chago", 2), feature("orm", "chago", 1)]
      repository.notify("features", reversed ? set.reverse : set, "redis-store")
      expect(held).to eq("chago" => ["ling", 2, "ling at 2"], "juad" => ["orm", 1, "orm at 1"])
    end
  end

  it "do not remove a feature whose newer copy has the key that another was renamed to" do
    repository.notify("features", [feature("ling", "chago", 2), feature("orm", "juad", 1)], "polling")
    repository.notify("features", [feature("ling", "uni", 1), feature("orm", "chago", 2)], "redis-store")
    expect(held).to eq("chago" => ["ling", 2, "ling at 2"], "juad" => ["orm", 1, "orm at 1"])
  end

  { "my-cache-store" => true, "local-yaml" => true, "redis-store" => true, "my-cache" => false,
    "polling" => false }.each do |source, store|
    it "are #{store ? "" : "not "}those that come from #{source}" do
      repository.notify("features", [feature("ling", "chago", 1)], source)
      expect(repository.feature_hub_features.nil?).to be(store)
      expect(repository.answered?("")).to be(!store)
      repository.notify("features", [feature("ling", "chago", 1)], "polling") if store
      next if source.start_with?("local-yaml")

      repository.notify("features", [feature("ling", "juad", 1)], source)
      expect(held.keys).to eq([store ? "chago" : "juad"])
    end
  end
end
