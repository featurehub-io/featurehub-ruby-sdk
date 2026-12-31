# frozen_string_literal: true

require "json"

RSpec.describe FeatureHub::Sdk::FeatureHubRepository do
  def raw_good_features
    <<~END_JSON
      [
        {
          "id": "8dbc7ead-55da-4d8e-abb7-2cf7e2e08906",
          "key": "landing_page2",
          "l": true,
          "version": 1,
          "type": "BOOLEAN",
          "value": false
        },
        {
          "id": "25fc2706-8f9b-4e48-926e-4c3fc3321dcc",
          "key": "landing_page",
          "l": false,
          "version": 10,
          "type": "BOOLEAN",
          "value": true
        },
        {
          "id": "32428fd1-c7f4-4691-839e-e8e788ceee37",
          "key": "remote_config",
          "l": false,
          "version": 0,
          "type": "JSON"
        },
        {
          "id": "179a2141-b5d4-41bf-b334-92be7c57fe96",
          "key": "FEATURE_TITLE_TO_UPPERCASE",
          "l": false,
          "version": 37,
          "type": "BOOLEAN",
          "value": true
        },
        {
          "id": "227dc2e8-59e8-424a-b510-328ef52010f7",
          "key": "SUBMIT_COLOR_BUTTON",
          "l": false,
          "version": 28,
          "type": "STRING",
          "value": "orange",
          "strategies": [
            {
              "id": "7000b097-3fcb-4cfb-bd7c-be1640fe0503",
              "value": "green",
              "attributes": [
                {
                  "conditional": "EQUALS",
                  "fieldName": "country",
                  "values": [
                    "australia"
                  ],
                  "type": "STRING"
                }
              ]
            }
          ]
        },
        {
          "id": "34027abd-32f1-4988-9a78-2b81ad468cc6",
          "key": "sample_flag",
          "l": false,
          "version": 2,
          "type": "BOOLEAN",
          "value": true
        }
      ]
    END_JSON
  end

  describe "feature repository" do
    let(:apply_features) { instance_double(FeatureHub::Sdk::Impl::ApplyFeature) }
    let(:repo) { FeatureHub::Sdk::FeatureHubRepository.new(apply_features) }
    let(:all_features) { JSON.parse(raw_good_features) }

    it "should report phantom features correctly" do
      repo.notify("features", all_features)
      expect(repo.feature("sample_flag").phantom?).to eq(false)
      expect(repo.feature("unknown").phantom?).to eq(true)
    end

    it "should receive a json array of features and process it" do
      features = JSON.parse(raw_good_features)

      expect(repo.ready?).to eq(false)
      repo.notify("features", features)
      expect(repo.ready?).to eq(true)

      expect(repo.feature("landing_page2").flag).to eq(false)
      expect(repo.feature("landing_page").flag).to eq(true)
      expect(repo.feature("landing_page2").number).to eq(nil)
      expect(repo.feature("SUBMIT_COLOR_BUTTON").string).to eq("orange")
      expect(repo.feature("SUBMIT_COLOR_BUTTON").number).to eq(nil)

      repo.not_ready!
      expect(repo.ready?).to eq(false)
      expect(repo.extract_feature_state).to eq(features)
    end

    def feature(changes = {})
      { "key" => "tofu", "id" => "char-siu", "version" => 1, "type" => "STRING", "value" => "juad",
        "l" => false }.merge(changes)
    end

    it "should receive a feature creation and correctly evaluate it" do
      repo.notify("feature", feature)
      expect(repo.feature("tofu").string).to eq("juad")
    end

    %w[failed failure].each do |status|
      it "should become not ready if it receives #{status} after a success" do
        repo.notify("feature", feature)
        expect(repo.ready?).to eq(true)
        repo.notify(status, nil)
        expect(repo.ready?).to eq(false)
        expect(repo.value("tofu")).to eq("juad")
      end
    end

    it "should not try and delete a feature we never created" do
      repo.notify("delete_feature", feature)
      expect(repo.features).to be_empty
    end

    it "should no longer have a feature once it is deleted" do
      data = { "key" => "tofu", "id" => "char-siu", "version" => 1, "type" => "STRING", "value" => "juad",
               "l" => false }
      repo.notify("feature", data)
      repo.notify("delete_feature", data)
      aggregate_failures do
        expect(repo.feature("tofu")).not_to be_exists
        expect(repo.value("tofu", "uni")).to eq("uni")
        expect(repo.extract_feature_state).to eq([])
      end
    end

    it "should replace a feature with a newer version" do
      repo.notify("feature", feature)
      repo.notify("feature", feature("version" => 2, "value" => "chago"))
      expect(repo.value("tofu")).to eq("chago")
    end

    it "should reject an older version" do
      repo.notify("feature", feature("version" => 2))
      repo.notify("feature", feature("value" => "chago"))
      expect(repo.value("tofu")).to eq("juad")
    end

    { "value" => "chago", "v" => "strategy-id", "id" => "new-id", "type" => "JSON" }.each do |field, changed|
      it "should replace a feature with the same version but another #{field}" do
        repo.notify("feature", feature)
        repo.notify("feature", feature(field => changed))
        expect(repo.feature("tofu").feature_state[field]).to eq(changed)
      end
    end

    it "should not replace a feature with the same one, whatever an interceptor says its value is" do
      held = feature
      interceptor = instance_double(FeatureHub::Sdk::ValueInterceptor, intercepted_value: [true, "fwend"])
      repo.register_interceptor(interceptor)
      repo.notify("feature", held)
      repo.notify("feature", feature)
      expect(repo.feature("tofu").feature_state).to equal(held)
    end

    it "should update a feature that was asked for before it arrived" do
      holder = repo.feature("tofu")
      repo.notify("feature", feature)
      expect(holder.string).to eq("juad")
    end

    it "should remove features that a full set does not have" do
      holder = repo.feature("tofu")
      repo.notify("features", [feature, feature("key" => "chago", "id" => "2")])
      repo.notify("features", [feature("key" => "chago", "id" => "2")])
      aggregate_failures do
        expect(holder).not_to be_exists
        expect(repo.value("tofu", "uni")).to eq("uni")
        expect(repo.value("chago")).to eq("juad")
      end
    end

    it "should take back a removed feature, even with a lower version" do
      repo.notify("features", [feature("version" => 5)])
      repo.notify("features", [])
      repo.notify("features", [feature("value" => "fiona")])
      expect(repo.value("tofu")).to eq("fiona")
    end

    it "should ignore a full set that is not a list" do
      repo.notify("features", { "tofu" => 1 })
      expect(repo.ready?).to eq(false)
      repo.notify("features", [feature])
      repo.notify("features", "<html>")
      expect(repo.value("tofu")).to eq("juad")
    end

    %w[key version type].each do |field|
      it "should skip a feature with no #{field}, and use the others" do
        repo.notify("features", [feature.except(field), feature("key" => "chago")])
        repo.notify("feature", feature(field => nil))
        aggregate_failures do
          expect(repo.value("chago")).to eq("juad")
          expect(repo.feature("tofu")).not_to be_exists
        end
      end
    end

    it "should treat a feature that does not say whether it is locked as unlocked" do
      repo.notify("features", [feature.except("l"), feature("key" => "chago", "l" => nil)])
      %w[tofu chago].each do |key|
        aggregate_failures do
          expect(repo.feature(key)).to be_exists
          expect(repo.feature(key).locked?).to eq(false)
          expect(repo.value(key, "uni")).to eq("juad")
        end
      end
    end
  end

  describe "#feature with attrs" do
    let(:repo) { FeatureHub::Sdk::FeatureHubRepository.new }

    before do
      repo.notify("features", [{ "id" => "abc", "key" => "SUBMIT_COLOR_BUTTON", "version" => 1,
                                 "type" => "STRING", "value" => "orange", "l" => false,
                                 "strategies" => [{ "id" => "s1", "value" => "green",
                                                    "attributes" => [{ "conditional" => "EQUALS",
                                                                       "fieldName" => "country",
                                                                       "values" => ["nz"],
                                                                       "type" => "STRING" }] }] }])
    end

    it "returns the default value when attrs do not match any strategy" do
      expect(repo.feature("SUBMIT_COLOR_BUTTON", { country: "au" }).string).to eq("orange")
    end

    it "returns the strategy value when attrs match" do
      expect(repo.feature("SUBMIT_COLOR_BUTTON", { country: "nz" }).string).to eq("green")
    end

    it "behaves the same as calling feature without attrs when attrs is nil" do
      expect(repo.feature("SUBMIT_COLOR_BUTTON", nil).string).to eq("orange")
    end
  end

  describe "#value" do
    let(:repo) { FeatureHub::Sdk::FeatureHubRepository.new }

    before do
      repo.notify("features", [
                    { "id" => "abc", "key" => "MY_STRING", "version" => 1,
                      "type" => "STRING", "value" => "hello", "l" => false },
                    { "id" => "def", "key" => "MY_FLAG", "version" => 1,
                      "type" => "BOOLEAN", "value" => true, "l" => false },
                    { "id" => "ghi", "key" => "COLOR", "version" => 1,
                      "type" => "STRING", "value" => "red", "l" => false,
                      "strategies" => [{ "id" => "s1", "value" => "blue",
                                         "attributes" => [{ "conditional" => "EQUALS",
                                                            "fieldName" => "country",
                                                            "values" => ["nz"],
                                                            "type" => "STRING" }] }] }
                  ])
    end

    it "returns the feature value when the feature is present" do
      expect(repo.value("MY_STRING")).to eq("hello")
    end

    it "returns a boolean feature value" do
      expect(repo.value("MY_FLAG")).to eq(true)
    end

    it "returns nil when the feature does not exist and no default is given" do
      expect(repo.value("UNKNOWN")).to be_nil
    end

    it "returns the default value when the feature does not exist" do
      expect(repo.value("UNKNOWN", "fallback")).to eq("fallback")
    end

    it "returns the feature value even when a default is provided and the feature is present" do
      expect(repo.value("MY_STRING", "fallback")).to eq("hello")
    end

    it "returns the matched strategy value when attrs match" do
      expect(repo.value("COLOR", nil, { country: "nz" })).to eq("blue")
    end

    it "returns the default feature value when attrs do not match any strategy" do
      expect(repo.value("COLOR", nil, { country: "au" })).to eq("red")
    end

    it "returns the caller default when feature is absent and attrs are provided" do
      expect(repo.value("UNKNOWN", "default", { country: "nz" })).to eq("default")
    end
  end

  describe "RawUpdateFeatureListener" do
    let(:repo) { FeatureHub::Sdk::FeatureHubRepository.new }
    let(:listener) { instance_double(FeatureHub::Sdk::RawUpdateFeatureListener) }

    before do
      allow(Concurrent::Future).to receive(:execute) { |&block| block.call }
      repo.register_raw_update_listener(listener)
    end

    it "calls process_updates on listeners when features are received" do
      features = JSON.parse('[{"key": "flag", "version": 1, "type": "BOOLEAN", "value": true}]')
      expect(listener).to receive(:process_updates).with(features, "streaming")
      repo.notify("features", features, "streaming")
    end

    it "calls process_update on listeners when a single feature is received" do
      data = JSON.parse('{"key": "flag", "version": 1, "type": "BOOLEAN", "value": true}')
      expect(listener).to receive(:process_update).with(data, "polling")
      repo.notify("feature", data, "polling")
    end

    it "calls delete_feature on listeners when a feature is deleted" do
      data = JSON.parse('{"key": "flag"}')
      expect(listener).to receive(:delete_feature).with(data, "streaming")
      repo.notify("delete_feature", data, "streaming")
    end

    it "passes the default source of unknown when no source is given" do
      features = JSON.parse('[{"key": "flag", "version": 1, "type": "BOOLEAN", "value": true}]')
      expect(listener).to receive(:process_updates).with(features, "unknown")
      repo.notify("features", features)
    end

    it "notifies all registered listeners" do
      listener2 = instance_double(FeatureHub::Sdk::RawUpdateFeatureListener)
      repo.register_raw_update_listener(listener2)
      features = JSON.parse('[{"key": "flag", "version": 1, "type": "BOOLEAN", "value": true}]')
      expect(listener).to receive(:process_updates).with(features, "polling")
      expect(listener2).to receive(:process_updates).with(features, "polling")
      repo.notify("features", features, "polling")
    end

    it "does not call listeners when status is failed" do
      expect(listener).not_to receive(:process_updates)
      expect(listener).not_to receive(:process_update)
      expect(listener).not_to receive(:delete_feature)
      repo.notify("failed", nil)
    end

    it "delivers updates one at a time, in order" do
      allow(Concurrent::Future).to receive(:execute).and_call_original
      received = Queue.new
      # the earlier an update arrives, the longer it takes
      allow(listener).to receive(:process_update) do |data, _|
        sleep((5 - data["version"]) * 0.01)
        received << data["version"]
      end
      versions = (1..5).to_a
      versions.each do |v|
        repo.notify("feature", { "key" => "tofu", "version" => v, "type" => "NUMBER", "value" => v }, "streaming")
      end
      expect(versions.map { received.pop(timeout: 5) }).to eq(versions)
    end

    it "calls close on all listeners when the repository is closed" do
      expect(listener).to receive(:close)
      repo.close
    end
  end

  describe "a set read before an update" do
    let(:repo) { described_class.new }
    let(:ling) { { "id" => "1", "key" => "ling", "version" => 1, "type" => "STRING", "value" => "juad" } }
    let(:orm) { ling.merge("id" => "2", "key" => "orm") }

    it "is only applied if there has been no update since" do
      repo.notify("features", [ling])
      revision = repo.settled_revision
      repo.notify("feature", orm)
      aggregate_failures do
        expect(repo.notify_unless_changed(revision, [ling], "redis-store")).to eq(false)
        expect(repo.feature("orm")).to be_exists
        expect(repo.notify_unless_changed(repo.settled_revision, [ling], "redis-store")).to eq(true)
        expect(repo.feature("orm")).not_to be_exists
      end
    end

    it "is not settled until the shared stores have been told, whether or not the application's listeners have" do
      blocker = Queue.new
      blocked = Queue.new
      listener = FeatureHub::Sdk::RawUpdateFeatureListener.new
      listener.define_singleton_method(:process_updates) { |_, _| blocked.pop(timeout: 5) }
      store = FeatureHub::Sdk::SharedSessionStore.allocate
      store.define_singleton_method(:process_updates) { |_, _| blocker.pop }
      [listener, store].each { |each| repo.register_raw_update_listener(each) }
      repo.notify("features", [ling])
      expect(repo.settled_revision).to be_nil
      blocker << true
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      sleep(0.01) until repo.settled_revision || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      expect(repo.settled_revision).not_to be_nil
    ensure
      blocked << true
    end
  end

  # featurehub-protocol.yaml conformance: recreated-feature
  describe "a feature that is deleted and made again with the same key" do
    let(:repo) { described_class.new }

    def ling_orm(id, version, value)
      { "id" => id, "key" => "ling-orm", "version" => version, "type" => "STRING", "value" => value, "l" => false }
    end

    def value_after(status, data, source)
      repo.notify("features", [ling_orm("1", 7, "keep silent")], "streaming")
      repo.notify(status, data, source)
      repo.feature("ling-orm").string
    end

    it "is replaced by a full set from FeatureHub, but only if its id is different" do
      %w[streaming polling unknown].each do |source|
        expect(value_after("features", [ling_orm("2", 1, "always wonder")], source)).to eq("always wonder")
        repo.notify("delete_feature", ling_orm("2", 1, nil), source)
      end
      expect(value_after("features", [ling_orm("1", 6, "always wonder")], "streaming")).to eq("keep silent")
    end

    it "is the highest version, then the last, if the environments of several API keys have the key" do
      { [7, 1] => "1", [1, 7] => "2", [3, 3] => "2" }.each do |versions, id|
        repo = described_class.new
        set = versions.each_with_index.map { |version, i| ling_orm((i + 1).to_s, version, "fiona") }
        2.times { repo.notify("features", set, "polling") }
        expect(repo.feature("ling-orm").id).to eq(id)
      end
    end

    # featurehub-protocol.yaml conformance: late-delete
    it "is not removed by a late delete of the old one, which is still passed on" do
      listener = instance_double(FeatureHub::Sdk::RawUpdateFeatureListener, process_updates: nil)
      expect(listener).to receive(:delete_feature).with(hash_including("id" => "1"), "streaming")
      allow(Concurrent::Future).to receive(:execute) { |&block| block.call }
      repo.register_raw_update_listener(listener)
      repo.notify("features", [ling_orm("2", 1, "always wonder")], "streaming")
      repo.notify("delete_feature", ling_orm("1", 8, nil), "streaming")
      expect(repo.feature("ling-orm").string).to eq("always wonder")
    end

    it "is removed by a delete with its id, or if either has no id" do
      [%w[2 2], ["2", nil], [nil, "2"]].each do |held, deleted|
        repo.notify("features", [ling_orm(held, 1, "always wonder")], "streaming")
        repo.notify("delete_feature", ling_orm(deleted, 1, nil).compact, "streaming")
        expect(repo.feature("ling-orm")).not_to be_exists
      end
    end

    it "is the last in a store's set" do
      repo.notify("features", [ling_orm("1", 7, "keep silent"), ling_orm("2", 1, "always wonder")], "redis-store")
      expect(repo.feature("ling-orm").string).to eq("always wonder")
    end

    it "is not replaced by a single update, or a store that may be out of date" do
      expect(value_after("feature", ling_orm("2", 1, "always wonder"), "streaming")).to eq("keep silent")
      %w[redis-store memcache-store].each do |source|
        expect(value_after("features", [ling_orm("2", 1, "always wonder")], source)).to eq("keep silent")
      end
    end
  end

  # featurehub-protocol.yaml conformance: lock-only-change
  it "takes a change of only the lock, at the same version" do
    repo = described_class.new
    orm = { "id" => "1", "key" => "orm", "version" => 3, "type" => "STRING", "value" => "tofu", "l" => false }
    repo.notify("features", [orm], "streaming")
    repo.notify("features", [orm.merge("l" => true)], "polling")
    expect(repo.feature("orm")).to be_locked
    repo.notify("feature", orm, "redis-store")
    expect(repo.feature("orm")).not_to be_locked
    repo.notify("feature", orm.merge("l" => true, "version" => 2), "streaming")
    expect(repo.feature("orm")).not_to be_locked
  end

  it "gives an update to the other raw listeners if one fails" do
    allow(Concurrent::Future).to receive(:execute) { |&block| block.call }
    logger = double(debug: nil, error: nil)
    repo = described_class.new(nil, logger)
    failing = instance_double(FeatureHub::Sdk::RawUpdateFeatureListener)
    allow(failing).to receive(:process_updates).and_raise("Fwend")
    listener = instance_double(FeatureHub::Sdk::RawUpdateFeatureListener)
    expect(listener).to receive(:process_updates).with([], "streaming")
    [failing, listener].each { |l| repo.register_raw_update_listener(l) }
    repo.notify("features", [], "streaming")
    expect(logger).to have_received(:error).with(/listener failed: Fwend/)
  end
end
