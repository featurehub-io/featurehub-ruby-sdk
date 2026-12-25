# frozen_string_literal: true

# feature-store.yaml repository_rules.store-set-with-nothing-valid and redis_store.attach.like_attaching. Needs
# client, config, store, seed, stored, feature, ling, orm, tofu, store_text, empty, and break_reads and break_writes,
# which make every read or write fail until the block they return is called.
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

  # and featurehub-protocol.yaml conformance version-not-a-number
  it "skips only what is not a feature" do
    store_text.call(JSON.generate([nil, ling, {}, orm.merge("version" => "5"), tofu.merge("version" => "kwong")]))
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

  # write_given_up: the first of these is stored, and the second is what FeatureHub sent while writes failed
  describe "after a write that failed" do
    before do
      seed([ling])
      store
      repair = break_writes
      repository.notify("feature", unwritten, "polling")
      repair.call
    end

    context "of a newer version than FeatureHub's next full set has" do
      let(:unwritten) { feature("ling", 5, "always wonder") }

      it "writes the newer one, which the repository has kept" do
        repository.notify("features", [ling], "polling")
        expect(repository.feature("ling_key").version).to eq(5)
        expect(stored).to eq([unwritten])
        store.send(:refresh)
        expect(repository.feature("ling_key").version).to eq(5)
      end
    end

    # feature-store.yaml redis_store.on_update.full_set_with_older
    context "of a newer version, with a store that is then emptied, or a set that has it with another key" do
      let(:unwritten) { feature("ling", 5, "always wonder") }

      it "writes the newer one to the empty store" do
        empty.call
        repository.notify("features", [ling], "polling")
        expect(stored).to eq([unwritten])
      end

      it "writes the one with the new key, as it has been renamed" do
        renamed = feature("ling", 2).merge("key" => "sirilak")
        repository.notify("features", [renamed], "polling")
        expect(stored).to eq([renamed])
        store.send(:refresh)
        expect([repository.value("sirilak"), repository.value("ling_key")]).to eq(["kwong pastry", nil])
      end
    end

    context "of a feature that another process then stores, and FeatureHub's next full set leaves out" do
      let(:unwritten) { orm }

      it "removes it, but not a newer one, nor one this process never had" do
        seed([ling, orm, tofu])
        repository.notify("features", [ling], "polling")
        expect(stored.map { |f| f["id"] }.sort).to eq(%w[ling tofu])
        store.send(:refresh)
        expect(held).to eq(%w[ling tofu])
      end

      it "keeps a newer one" do
        seed([ling, feature("orm", 2)])
        repository.notify("features", [ling], "polling")
        expect(stored.map { |f| f["id"] }.sort).to eq(%w[ling orm])
      end
    end
  end

  it "writes nothing more once it is closed, though it was never read" do
    seed([ling])
    repair = break_reads
    store
    repository.notify("features", [orm], "polling")
    repair.call
    store.close
    store.send(:refresh)
    expect(stored).to eq([ling])
  end
end
