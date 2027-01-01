# frozen_string_literal: true

# feature-store.yaml repository_rules.store-set-with-nothing-valid and redis_store.attach.like_attaching. Needs
# client, config, store, seed, stored, feature, ling, orm, tofu, store_text, empty, and break_reads and break_writes,
# which make every read or write fail until the block they return is called.
RSpec.shared_examples "a store that can be damaged, or out of reach" do
  let(:repository) { config.repository }
  let(:events) { [] }

  def held
    repository.extract_feature_state.map { |f| f["id"] }.sort
  end

  it "has no timer if it is closed while it is being created" do
    seed([ling])
    allow(timer).to receive(:execute) { events << :execute }
    allow(timer).to receive(:shutdown) { events << :shutdown }
    # the config's listener is the store
    allow(repository).to receive(:notify_unless_changed).and_wrap_original do |original, *args|
      repository.instance_variable_get(:@raw_listeners).first.close
      original.call(*args)
    end
    store
    expect(events).to eq(%i[execute shutdown])
    expect(store).not_to be_connected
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

  it "does not bring back what FeatureHub's first set left out, if the store can be read again but not written" do
    seed([ling, orm])
    repair_reads = break_reads
    store
    repository.notify("features", [ling], "polling")
    repair_reads.call
    repair_writes = break_writes
    2.times { store.send(:refresh) }
    expect([held, stored.size]).to eq([%w[ling], 2])
    repair_writes.call
    store.send(:refresh)
    expect([held, stored]).to eq([%w[ling], [ling]])
  end

  it "does not bring it back if only the very first read fails, either" do
    seed([ling, orm])
    repository.notify("features", [ling], "polling")
    repair = break_reads
    # it says so before anything reads again
    allow(logger).to receive(:error) { repair.call }
    store
    expect(logger).to have_received(:error).once
    expect(held).to eq(%w[ling])
    store.send(:refresh)
    expect([held, stored]).to eq([%w[ling], [ling]])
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

  it "keeps a single feature that came before anything was stored, once another process stores a full set" do
    store
    repository.notify("feature", orm, "polling")
    expect(stored).to be_nil
    seed([ling])
    2.times { store.send(:refresh) }
    expect(held).to eq(%w[ling orm])
    seed([ling, feature("orm", 2)])
    store.send(:refresh)
    expect(repository.feature("orm_key").version).to eq(2)
    repository.notify("delete_feature", feature("orm", 3), "polling")
    expect(stored).to eq([ling])
  end

  { "a failed write" => 3, "a write with nothing stored" => 0 }.each do |what, version|
    it "removes, and does not store again, what another process stored and then deleted after #{what}" do
      seed([ling]) if version.positive?
      store
      repair = break_writes if version.positive?
      repository.notify("feature", orm, "polling")
      repair&.call
      [[ling, feature("orm", 1 + version)], [ling]].each do |features|
        seed(features)
        store.send(:refresh)
        expect(held).to eq(features.map { |f| f["id"] })
      end
      empty.call
      repository.notify("feature", tofu, "polling")
      expect(stored).to eq([ling, tofu])
    end
  end

  it "keeps an update that could not be written while what is stored is older" do
    seed([ling, orm])
    store
    repair = break_writes
    repository.notify("feature", feature("orm", 3), "polling")
    repair.call
    seed([ling, feature("orm", 2)])
    2.times { store.send(:refresh) }
    expect(repository.feature("orm_key").version).to eq(3)
  end

  # FeatureHub does not give a renamed feature a new version, so on its own it is not a reason to write
  describe "that has a feature from before it was renamed" do
    let(:renamed) { ling.merge("key" => "sirilak") }

    it "is given a new type too" do
      retyped = ling.merge("type" => "BOOLEAN", "value" => true)
      store
      repository.notify("features", [ling, orm], "polling")
      repository.notify("feature", retyped, "polling")
      expect(stored).to contain_exactly(ling, orm)
      repository.notify("feature", feature("orm", 2), "polling")
      expect(stored).to contain_exactly(retyped, feature("orm", 2))
    end

    # feature-store.yaml redis_store.refresh_keeps_renames: only what FeatureHub has sent this process stays as it was
    [false, true].each do |sent|
      it "is written to an emptied store with #{sent ? "the key FeatureHub sent" : "another process's new one"}" do
        seed([ling, orm])
        store
        repository.notify("features", [ling, orm], "polling") if sent
        seed([renamed, feature("orm", 2)])
        store.send(:refresh)
        empty.call
        repository.notify("feature", tofu, "polling")
        expect(stored_keys).to eq("ling" => sent ? "ling_key" : "sirilak", "orm" => "orm_key", "tofu" => "tofu_key")
      end
    end

    def stored_keys
      stored.to_h { |f| [f["id"], f["key"]] }
    end

    { "a full set" => ["features", :itself], "a single update" => ["feature", :first] }.each do |how, (type, part)|
      it "is given the new key by the next write, if the rename came by #{how}" do
        store
        repository.notify("features", [ling, orm], "polling")
        repository.notify(type, [renamed, orm].public_send(part), "polling")
        expect(stored_keys).to eq("ling" => "ling_key", "orm" => "orm_key")
        repository.notify("feature", feature("orm", 2), "polling")
        expect(stored_keys).to eq("ling" => "sirilak", "orm" => "orm_key")
        repository.notify("feature", ling, "polling")
        repository.notify("feature", feature("orm", 3), "polling")
        expect(stored_keys).to eq("ling" => "ling_key", "orm" => "orm_key")
      end
    end

    it "is given it if FeatureHub had renamed it before this process started" do
      seed([ling, orm])
      store
      repository.notify("features", [renamed, orm], "polling")
      repository.notify("feature", feature("orm", 2), "polling")
      expect(stored_keys).to eq("ling" => "sirilak", "orm" => "orm_key")
    end

    it "keeps another process's new key, if FeatureHub has not told this one" do
      store
      repository.notify("features", [ling, orm], "polling")
      seed([renamed, orm])
      repository.notify("feature", feature("orm", 2), "polling")
      expect(stored_keys).to eq("ling" => "sirilak", "orm" => "orm_key")
    end

    it "is not given one that FeatureHub has already changed back" do
      store
      repository.notify("features", [ling, orm], "polling")
      [renamed, ling].each { |f| repository.notify("feature", f, "polling") }
      repository.notify("feature", feature("orm", 2), "polling")
      expect(stored_keys).to eq("ling" => "ling_key", "orm" => "orm_key")
    end

    it "keeps the old key if it is changed back before any of it can be stored" do
      seed([orm])
      store
      repair = break_writes
      [ling, renamed, ling].each { |f| repository.notify("feature", f, "polling") }
      repair.call
      seed([orm, tofu])
      store.send(:refresh)
      expect(repository.extract_feature_state).to contain_exactly(ling, orm, tofu)
      repository.notify("features", [ling, orm], "polling")
      expect(stored_keys).to eq("ling" => "ling_key", "orm" => "orm_key")
    end

    it "has the new key in the repository, if it was renamed before it could be stored" do
      store
      [ling, renamed].each { |f| repository.notify("feature", f, "polling") }
      seed([orm])
      store.send(:refresh)
      expect(repository.extract_feature_state).to contain_exactly(renamed, orm)
    end

    it "keeps the key of a newer version" do
      store
      repository.notify("features", [ling, orm], "polling")
      repository.notify("features", [renamed, orm], "polling")
      seed([feature("ling", 2).merge("key" => "kornaphat"), orm])
      repository.notify("feature", feature("orm", 2), "polling")
      expect(stored_keys).to eq("ling" => "kornaphat", "orm" => "orm_key")
    end

    it "loses it if FeatureHub deletes it by its new key" do
      store
      repository.notify("features", [ling, orm], "polling")
      repository.notify("features", [renamed, orm], "polling")
      repository.notify("delete_feature", { "key" => "sirilak" }, "polling")
      expect(stored).to eq([orm])
    end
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

  # redis_store.attach.on_error.first_write_given_up, conformance: store-first-write-given-up
  describe "whose first write is given up" do
    def refresh
      store.send(:refresh)
    end

    %w[before while].each do |moment|
      it "tries it again at each refresh, and loads nothing until then, for a set sent #{moment} it could be read" do
        seed([ling, orm])
        repair_writes = break_writes
        repair_reads = break_reads if moment == "before"
        repository.notify("features", [ling], "polling") if moment == "while"
        store
        repository.notify("features", [ling], "polling") if moment == "before"
        repair_reads&.call
        2.times { refresh }
        expect([stored, held]).to eq([[ling, orm], %w[ling]])
        seed([ling, orm, tofu])
        repair_writes.call
        2.times { refresh }
        expect([stored.map { |f| f["id"] }.sort, held]).to eq([%w[ling tofu]] * 2)
        empty.call
        refresh
        expect(stored).to be_nil
      end
    end

    # conformance: store-first-write-keeps-others
    it "keeps what another process then adds to a store that was empty" do
      repair = break_writes
      repository.notify("features", [ling, orm], "polling")
      store
      repair.call
      seed([ling, orm, tofu])
      refresh
      expect(stored).to contain_exactly(ling, orm, tofu)
      expect(held).to eq(%w[ling orm tofu])
    end

    it "is tried again though features were seen, and the store has been emptied since" do
      repair = break_writes
      repository.notify("features", [ling, orm], "polling")
      store
      seed([tofu])
      refresh
      repair.call
      empty.call
      refresh
      expect(stored).to include(ling, orm)
    end

    it "keeps what another process adds to one that was empty between two attempts" do
      repository.notify("features", [ling, orm], "polling")
      attempts = 0
      allow_any_instance_of(described_class).to receive(:exchange).and_wrap_original do |original, &block|
        attempts += 1
        next original.call(&block) if attempts > 1

        original.call { |*found| block.call(*found) && raise("kohn kaen is offline") }
      ensure
        seed([tofu]) if attempts == 1
      end
      store
      refresh
      expect(attempts).to be > 1
      expect(stored).to contain_exactly(ling, orm, tofu)
      expect(held).to eq(%w[ling orm tofu])
    end

    it "loads what is stored if only a single feature has arrived" do
      seed([ling, orm])
      break_writes
      repair_reads = break_reads
      store
      repository.notify("feature", feature("ling", 5), "polling")
      repair_reads.call
      refresh
      expect([held, repository.feature("ling_key").version]).to eq([%w[ling orm], 5])
    end
  end

  # redis_store.attach.on_error.never_filled, conformance: store-never-filled
  describe "that was empty, and whose first full set is given up" do
    let(:newer) { feature("ling", 2, "always wonder") }

    before { store }

    def refresh
      store.send(:refresh)
    end

    it "is given it by a refresh, as it is by then, but not again if it is emptied after that" do
      repair = break_writes
      repository.notify("features", [ling, orm, tofu], "polling")
      refresh
      repository.notify("feature", newer, "polling")
      repository.notify("delete_feature", tofu, "polling")
      refresh
      expect(stored).to be_nil
      repair.call
      refresh
      expect(stored).to contain_exactly(newer, orm)
      expect(repository.extract_feature_state).to contain_exactly(newer, orm)
      empty.call
      refresh
      expect(stored).to be_nil
    end

    it "is not written by a refresh once another process has filled it, whose features are used" do
      repair = break_writes
      repository.notify("features", [ling, orm], "polling")
      repair.call
      seed([newer, tofu])
      2.times { refresh }
      expect(stored).to eq([newer, tofu])
      expect(repository.extract_feature_state).to contain_exactly(newer, orm, tofu)
      empty.call
      refresh
      expect(stored).to be_nil
    end

    it "keeps what another process stores just before the refresh writes" do
      repair = break_writes
      repository.notify("features", [ling, orm], "polling")
      repair.call
      allow(store).to receive(:exchange).and_wrap_original do |original, &block|
        seed([newer, tofu]) if stored.nil?
        original.call(&block)
      end
      refresh
      expect(stored).to contain_exactly(newer, orm, tofu)
      refresh
      expect(held).to eq(%w[ling orm tofu])
    end

    # Another process's features, which each attempt to write reads before it fails
    def fail_after_reading(features)
      allow(store).to receive(:exchange).and_wrap_original do |original, &block|
        seed(features)
        original.call do |*found|
          block.call(*found)
          raise "kohn kaen is offline"
        end
      end
      yield
      allow(store).to receive(:exchange).and_call_original
      empty.call
    end

    it "is not written by a refresh once a write that failed has found another process's set there" do
      [[], [tofu]].each do |features|
        fail_after_reading(features) { repository.notify("features", [ling, orm], "polling") }
        refresh
        expect(stored).to be_nil
      end
    end

    it "is not given an older version than such a write found, when it is next written" do
      fail_after_reading([newer, tofu]) { repository.notify("features", [ling, orm], "polling") }
      repository.notify("feature", feature("orm", 2), "polling")
      expect(stored).to contain_exactly(newer, feature("orm", 2), tofu)
      empty.call
      repository.notify("feature", feature("orm", 3), "polling")
      expect(stored).to contain_exactly(newer, feature("orm", 3), tofu)
    end

    it "is not written by a refresh that cannot read it" do
      repair = break_writes
      repository.notify("features", [ling, orm], "polling")
      repair.call
      repair = break_reads
      allow(store).to receive(:exchange).and_call_original
      refresh
      expect(store).not_to have_received(:exchange)
      repair.call
      refresh
      expect(stored).to contain_exactly(ling, orm)
    end

    it "is given nothing if there has been only a single feature" do
      repair = break_writes
      repository.notify("feature", ling, "polling")
      repair.call
      refresh
      expect(stored).to be_nil
    end

    it "is given nothing if that arrived while it was out of reach, either" do
      repair = break_reads
      repository.notify("feature", ling, "polling")
      repair.call
      expect { refresh }.not_to raise_error
      expect(stored).to be_nil
    end

    it "is left to an update that is waiting to be written" do
      repair = break_writes
      repository.notify("features", [ling, orm], "polling")
      repair.call
      allow(repository).to receive(:settled_revision).and_return(nil)
      refresh
      expect(stored).to be_nil
    end
  end

  # redis_store.on_update.FeatureReceived
  it "writes a feature again as FeatureHub last sent it, though its version is the same, or a late one is older" do
    locked = feature("ling", 2).merge("l" => true)
    store
    repository.notify("features", [feature("ling", 2), orm], "polling")
    empty.call
    repository.notify("feature", locked, "polling")
    expect(stored).to contain_exactly(locked, orm)
    repository.notify("feature", ling, "polling")
    empty.call
    repository.notify("feature", feature("orm", 2), "polling")
    expect(stored).to contain_exactly(locked, feature("orm", 2))
    seed([feature("ling", 2), feature("orm", 3)])
    store.send(:refresh)
    expect(repository.extract_feature_state).to contain_exactly(locked, feature("orm", 3))
  end

  # redis_store.refresh_keeps_renames, for the rest of FeatureHub's copy
  it "does not replace FeatureHub's lock, value and strategies with those of the same version" do
    old = ling.merge("value" => "keep silent", "l" => true, "strategies" => [{ "id" => "fiona", "percentage" => 1 }])
    seed([old, orm])
    store
    repository.notify("features", [ling, orm], "polling")
    seed([old, feature("orm", 2)])
    store.send(:refresh)
    expect(repository.extract_feature_state).to contain_exactly(ling, feature("orm", 2))
    empty.call
    repository.notify("feature", tofu, "polling")
    expect(stored).to contain_exactly(ling, feature("orm", 2), tofu)
  end

  # the same, for one that came as a single feature with no full set before it
  %w[before after].each do |moment|
    { "key" => "sirilak", "value" => "keep silent" }.each do |field, new|
      it "keeps the #{field} FeatureHub sent alone #{moment} the store was created" do
        sent = ling.merge(field => new)
        seed([ling, orm])
        store if moment == "after"
        repository.notify("feature", sent, "polling")
        store
        expect(repository.extract_feature_state).to contain_exactly(sent, orm)
        seed([ling, feature("orm", 2)])
        store.send(:refresh)
        expect(repository.extract_feature_state).to contain_exactly(sent, feature("orm", 2))
        seed([feature("ling", 2), feature("orm", 2)])
        store.send(:refresh)
        expect(repository.extract_feature_state).to contain_exactly(feature("ling", 2), feature("orm", 2))
      end
    end
  end

  it "is not written with an older version that FeatureHub sent alone, late, before the store was created" do
    [5, 3].each { |version| repository.notify("feature", feature("ling", version), "polling") }
    store
    seed([orm])
    store.send(:refresh)
    empty.call
    repository.notify("feature", feature("orm", 2), "polling")
    expect(stored).to contain_exactly(feature("ling", 5), feature("orm", 2))
  end

  it "is not filled by a refresh if only the first read found features, and it has been emptied since" do
    seed([tofu])
    allow_any_instance_of(described_class).to receive(:check_for_updates)
    store
    allow(store).to receive(:check_for_updates).and_call_original
    empty.call
    repair = break_writes
    repository.notify("features", [ling], "polling")
    repair.call
    store.send(:refresh)
    expect(stored).to be_nil
  end

  it "keeps a feature that came alone before the store was created, but not one that was then deleted" do
    seed([orm])
    [ling, tofu].each { |f| repository.notify("feature", f, "polling") }
    repository.notify("delete_feature", tofu, "polling")
    store
    expect(held).to eq(%w[ling orm])
  end

  # featurehub-protocol.yaml transport.replaced_connection.starts_afresh
  it "gives features that can be read while a connection rejected before it had any is replaced" do
    store
    repository.new_connection
    repository.connection_ended(repository.connection, :connection_failed)
    expect(repository).not_to be_ready
    seed([ling])
    store.send(:refresh)
    repository.connection_detached
    repository.new_connection
    expect([repository.value("ling_key"), repository.connection_failed?]).to eq(["kwong pastry", false])
    repository.notify("features", [ling, orm], "polling")
    expect([held, repository.ready?]).to eq([%w[ling orm], true])
  end

  # featurehub-protocol.yaml repository.connection_events.no_locks: it is the SDK's own, so nothing holds it up
  it "is loaded, and written to, while a listener of the application's is blocked" do
    allow(Concurrent::Future).to receive(:execute).and_call_original
    entered = Queue.new
    leave = Queue.new
    listener = FeatureHub::Sdk::RawUpdateFeatureListener.new
    allow(listener).to receive(:process_update) { [entered << true, leave.pop(timeout: 5)] }
    repository.register_raw_update_listener(listener)
    seed([ling, orm])
    repository.notify("feature", tofu, "polling")
    entered.pop(timeout: 3)
    options.merge!(backoff_timeout: 300, retry_update_count: 10)
    creating = Thread.new { store }
    expect([creating.join(1), held]).to eq([creating, %w[ling orm tofu]])
    repository.notify("features", [ling, feature("orm", 2)], "polling")
    50.times { stored_versions == { "ling" => 1, "orm" => 2 } ? break : sleep(0.02) }
    expect(stored_versions).to eq("ling" => 1, "orm" => 2)
  ensure
    leave << true
  end

  it "is not given back an older version that a write found there before it failed" do
    store
    repository.notify("features", [feature("ling", 3), orm], "polling")
    seed([feature("ling", 2), orm])
    repair = break_writes
    repository.notify("feature", tofu, "polling")
    repair.call
    empty.call
    repository.notify("feature", feature("orm", 2), "polling")
    expect(stored).to contain_exactly(feature("ling", 3), feature("orm", 2), tofu)
  end

  it "is not given back an older version that a write found there, from before the feature was renamed" do
    store
    renamed = feature("ling", 3).merge("key" => "lingling kwong")
    repository.notify("features", [renamed, orm], "polling")
    seed([feature("ling", 2), orm])
    repair = break_writes
    repository.notify("feature", tofu, "polling")
    repair.call
    empty.call
    repository.notify("feature", feature("orm", 2), "polling")
    expect(stored).to contain_exactly(renamed, feature("orm", 2), tofu)
  end

  # feature-store.yaml redis_store.attach.on_error.never_filled and first_write_given_up
  it "is given a lock that could not be written by the next refresh, though its version is the same" do
    store
    repair = break_writes
    repository.notify("features", [ling, orm], "polling")
    locked = ling.merge("l" => true)
    repository.notify("feature", locked, "polling")
    repair.call
    store.send(:refresh)
    expect(stored).to contain_exactly(locked, orm)
  end

  # featurehub-protocol.yaml repository.connection_events.no_locks
  it "is created within a second or so though another store is still being given features, and is loaded after that" do
    busy = true
    allow(repository).to(receive(:settled_revision).and_wrap_original { |original| original.call unless busy })
    seed([ling, orm])
    options.merge!(backoff_timeout: 300, retry_update_count: 10)
    creating = Thread.new { store }
    expect([creating.join(1.5), held]).to eq([creating, []])
    busy = false
    100.times { held.size == 2 ? break : sleep(0.02) }
    expect(held).to eq(%w[ling orm])
  end

  # featurehub-protocol.yaml transport.replaced_connection.stores
  it "works again once the connection has been replaced" do
    store
    repository.new_connection
    repository.notify("features", [ling], "polling")
    repository.connection_ended(repository.connection, :connection_failed)
    repository.connection_detached
    repository.new_connection
    repository.notify("features", [ling, orm], "polling")
    expect(stored).to contain_exactly(ling, orm)
    seed([ling, orm, tofu])
    store.send(:refresh)
    expect([held, repository.ready?]).to eq([%w[ling orm tofu], true])
  end

  # redis_store.on_update.before_a_full_set
  it "keeps a single feature that came before the first full set, if it is newer" do
    newer = feature("ling", 5)
    store
    repository.notify("feature", newer, "polling")
    repository.notify("feature", tofu, "polling")
    repository.notify("delete_feature", tofu, "polling")
    expect(stored).to be_nil
    repository.notify("features", [ling, tofu], "polling")
    expect(repository.feature("ling_key").version).to eq(5)
    expect(stored).to contain_exactly(newer, tofu)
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
