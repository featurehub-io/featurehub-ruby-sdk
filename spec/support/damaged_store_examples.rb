# frozen_string_literal: true

# feature-store.yaml repository_rules.store-set-with-nothing-valid and redis_store.attach.like_attaching. Needs client,
# config, store, seed, stored, feature, ling, orm, tofu, store_text and break_reads, which makes every read fail until
# the block it returns is called.
RSpec.shared_examples "a store that can be damaged, or out of reach" do
  let(:repository) { config.repository }

  def held
    repository.extract_feature_state.map { |f| f["id"] }.sort
  end

  ["[{}]", "[null]", "[7]", '[{"id":"ling","version":2}]'].each do |text|
    it "changes nothing for #{text}, and loads the set once it is repaired" do
      seed([ling, orm])
      store
      store_text.call(text)
      store.send(:check_for_updates)
      expect(held).to eq(%w[ling orm])
      seed([feature("ling", 2)])
      store.send(:check_for_updates)
      expect(held).to eq(%w[ling])
    end

    it "does not become ready with #{text}, and a write replaces all of it" do
      store_text.call(text)
      store
      expect(repository).not_to be_ready
      repository.notify("features", [ling], "polling")
      expect(stored).to eq([ling])
    end
  end

  it "skips only what is not a feature" do
    store_text.call(JSON.generate([nil, ling, {}]))
    store
    expect([held, repository.ready?]).to eq([%w[ling], true])
  end

  { "a refresh" => ["refresh"], "an update" => ["feature", { "id" => "orm", "version" => 2 }],
    "a deletion" => ["delete_feature", { "id" => "tofu", "version" => 1 }] }.each do |name, (how, changed)|
    it "removes what FeatureHub's set left out while the store was out of reach, when first read by #{name}" do
      seed([ling, orm])
      repair = break_reads
      store
      repository.notify("features", [orm, tofu], "polling")
      repair.call
      changed &&= feature(changed["id"], changed["version"])
      changed ? repository.notify(how, changed, "polling") : store.send(how)
      store.send(:refresh)
      expect(held).to eq(name == "a deletion" ? %w[orm] : %w[orm tofu])
      expect(stored.map { |f| f["id"] }.sort).to eq(held)
    end
  end

  it "merges a lone feature that arrived while the store was out of reach" do
    seed([ling, orm])
    repair = break_reads
    store
    repository.notify("feature", tofu, "polling")
    repair.call
    store.send(:refresh)
    expect(held).to eq(%w[ling orm tofu])
  end
end
