# frozen_string_literal: true

require "digest"
require "json"
require "logger"
require "redis"
require_relative "../../support/fake_redis_client"
require_relative "../../support/damaged_store_examples"
require_relative "../../support/read_only_store_examples"

# Runs against an in-memory client. To run against a real Redis, whose database is flushed before each example:
#   FEATUREHUB_TEST_REDIS=redis://localhost:6379/5 bundle exec rspec spec/feature_hub/sdk/redis_session_store_spec.rb
RSpec.describe FeatureHub::Sdk::RedisSessionStore do
  real_server = ENV.fetch("FEATUREHUB_TEST_REDIS", nil)

  let(:client) { real_server ? Redis.new(url: real_server) : FakeRedisClient.new }
  let(:timer) { instance_double(Concurrent::TimerTask, execute: nil, shutdown: nil) }
  let(:logger) { instance_double(Logger, debug: nil, info: nil, warn: nil, error: nil) }
  let(:options) { { backoff_timeout: 1, retry_update_count: 3, logger: logger } }
  let(:features_key) { "featurehub_isaan" }
  let(:sha_key) { "featurehub_isaan_sha" }
  let(:config) { new_config }
  let(:store) { new_store }

  let(:ling) { feature("ling", 1) }
  let(:orm) { feature("orm", 1, "กรณ์นภัส เศรษฐรัตนพงศ์") }
  let(:tofu) { feature("tofu", 1) }

  before do
    client.flushdb
    allow(Concurrent::TimerTask).to receive(:new).and_return(timer)
    # Deliver raw updates synchronously
    allow(Concurrent::Future).to receive(:execute) { |&block| block.call }
  end

  after { client.close }

  def feature(id, version, value = "kwong pastry")
    { "id" => id, "key" => "#{id}_key", "version" => version, "type" => "STRING", "value" => value, "l" => false }
  end

  def new_config(api_key = "omuco/isaan/ling*orm")
    FeatureHub::Sdk::FeatureHubConfig.new("http://localhost:8085", [api_key])
  end

  def new_store(for_config = config, opts = options)
    described_class.new(client, for_config, opts)
  end

  # As the protocol defines it: in id order
  def sha_of(features)
    Digest::SHA256.hexdigest(features.sort_by { |f| f["id"].to_s }.map { |f| "#{f["id"]}:#{f["version"]}" }.join("|"))
  end

  def seed(features, prefix = "featurehub")
    client.set("#{prefix}_isaan", features.to_json)
    client.set("#{prefix}_isaan_sha", sha_of(features))
  end

  def stored
    json = client.get(features_key)
    json && JSON.parse(json)
  end

  def stored_versions
    stored&.to_h { |f| [f["id"], f["version"]] }
  end

  # Runs the block after this process's next write has read Redis, and before it commits
  def before_next_commit
    done = false
    allow(client).to receive(:multi).and_wrap_original do |original, &transaction|
      unless done
        done = true
        yield
      end
      original.call(&transaction)
    end
  end

  describe FeatureHub::Sdk::RedisSessionStoreOptions do
    it "has defaults" do
      opts = described_class.new
      aggregate_failures do
        expect(opts.prefix).to eq("featurehub")
        expect(opts.backoff_timeout).to eq(500)
        expect(opts.retry_update_count).to eq(10)
        expect(opts.refresh_timeout).to eq(300)
        expect(opts.logger).to be_nil
        expect(opts.db).to eq(0)
      end
    end

    it "accepts custom values" do
      opts = described_class.new(prefix: "chago", backoff_timeout: 5, retry_update_count: 2, refresh_timeout: 60, db: 3)
      aggregate_failures do
        expect(opts.prefix).to eq("chago")
        expect(opts.backoff_timeout).to eq(5)
        expect(opts.retry_update_count).to eq(2)
        expect(opts.refresh_timeout).to eq(60)
        expect(opts.db).to eq(3)
      end
    end
  end

  describe "attaching" do
    it "creates a client from a connection string, and closes it" do
      expect(Redis).to receive(:new).with(url: "redis://localhost:6379", db: 2).and_return(client)
      created = described_class.new("redis://localhost:6379", config, options.merge(db: 2))
      expect(client).to receive(:close).at_least(:once).and_call_original
      created.close
    end

    it "accepts an options object" do
      seed([ling], "fiona")
      new_store(config, FeatureHub::Sdk::RedisSessionStoreOptions.new(prefix: "fiona"))
      expect(config.repository.feature("ling_key").string).to eq("kwong pastry")
    end

    it "loads the stored features before it returns" do
      allow(Concurrent::Future).to receive(:execute)
      seed([ling, orm])
      new_store
      aggregate_failures do
        expect(config.repository).to be_ready
        expect(config.repository.feature("orm_key").string).to eq("กรณ์นภัส เศรษฐรัตนพงศ์")
      end
    end

    it "is not ready when nothing is stored" do
      new_store
      expect(config.repository).not_to be_ready
    end

    it "ignores unreadable features, and replaces them" do
      client.set(features_key, "{not json")
      client.set(sha_key, sha_of([ling]))
      store
      expect(config.repository).not_to be_ready
      store.process_updates([ling], "streaming")
      expect(stored).to eq([ling])
    end

    it "follows the repository's updates" do
      new_store
      config.repository.notify("features", [ling], "streaming")
      config.repository.notify("feature", orm, "streaming")
      config.repository.notify("delete_feature", ling, "streaming")
      expect(stored).to eq([orm])
    end

    it "does not write its own features back" do
      seed([ling])
      expect(client).not_to receive(:multi)
      new_store
    end

    it "refuses a server-evaluated key" do
      server_config = new_config("omuco/isaan/ling")
      seed([ling])
      refused = new_store(server_config)
      server_config.repository.notify("features", [orm], "streaming")
      aggregate_failures do
        expect(refused).not_to be_connected
        expect(logger).to have_received(:error).with(/server-evaluated/)
        expect(server_config.repository.feature("ling_key")).not_to be_exists
        expect(stored).to eq([ling])
      end
    end

    it "refuses a config without an API key" do
      refused = new_store(FeatureHub::Sdk::FeatureHubConfig.new(nil, []))
      expect(refused).not_to be_connected
      expect(logger).to have_received(:error).with(/API key/)
    end

    it "logs and carries on without the redis gem" do
      allow_any_instance_of(described_class).to receive(:require).with("redis").and_raise(LoadError)
      expect(new_store).not_to be_connected
      expect(logger).to have_received(:error).with(/redis gem/)
    end

    it "survives Redis being down, and still follows updates" do
      calls = 0
      allow(client).to receive(:get).and_wrap_original do |original, *args|
        calls += 1
        raise Redis::CannotConnectError, "kohn kaen is offline" if calls == 1

        original.call(*args)
      end
      store
      store.process_updates([ling], "streaming")
      expect(stored).to eq([ling])
    end
  end

  it_behaves_like "a store that can be damaged, or out of reach" do
    let(:empty) { -> { client.flushdb } }
    let(:store_text) do
      lambda do |text|
        client.set(features_key, text)
        features = JSON.parse(text).map { |f| f.is_a?(Hash) ? f : {} }
        client.set(sha_key, sha_of(features))
      end
    end

    def break_writes
      broken = true
      %i[multi].each do |command|
        allow(client).to receive(command).and_wrap_original do |original, *args, **options, &block|
          raise Redis::CannotConnectError, "kohn kaen is offline" if broken

          original.call(*args, **options, &block)
        end
      end
      -> { broken = false }
    end

    def break_reads
      broken = true
      %i[get mget].each do |command|
        allow(client).to receive(command).and_wrap_original do |original, *args|
          raise Redis::CannotConnectError, "kohn kaen is offline" if broken

          original.call(*args)
        end
      end
      -> { broken = false }
    end
  end

  describe "the stored format" do
    it "is the features and their SHA in id order" do
      store.process_updates([orm, ling], "streaming")
      aggregate_failures do
        expect(stored).to contain_exactly(ling, orm)
        expect(client.get(sha_key)).to eq(sha_of([ling, orm]))
      end
    end

    it "matches the protocol's SHA test vector" do
      store.process_updates([feature("f2", 1), feature("f1", 2)], "streaming")
      expect(client.get(sha_key)).to eq("90efe21f27585227b23a9782d8aabd8b5139cda839df1a0b8b60fe4c6673c9fd")
    end
  end

  describe "a full set" do
    it "removes the features this process last saw that it leaves out" do
      store.process_updates([ling, orm], "streaming")
      store.process_updates([ling], "streaming")
      expect(stored).to eq([ling])
    end

    it "keeps a feature another process added" do
      store.process_updates([ling], "streaming")
      seed([ling, tofu])
      store.process_updates([feature("ling", 2)], "streaming")
      expect(stored_versions).to eq("ling" => 2, "tofu" => 1)
    end

    it "keeps the higher version of each feature" do
      seed([feature("ling", 5), orm])
      store.process_updates([ling, feature("orm", 2)], "streaming")
      expect(stored_versions).to eq("ling" => 5, "orm" => 2)
    end

    it "writes nothing when nothing changes, whatever the order" do
      seed([ling, orm])
      expect(client).not_to receive(:multi)
      store.process_updates([orm, ling], "polling")
    end

    it "stores an empty set" do
      store.process_updates([ling], "streaming")
      store.process_updates([], "streaming")
      expect(stored).to eq([])
    end
  end

  describe "a single feature" do
    before { seed([ling, orm]) }

    it "is added" do
      store.process_update(tofu, "streaming")
      expect(stored).to contain_exactly(ling, orm, tofu)
    end

    it "replaces an older version only" do
      store.process_update(feature("ling", 3), "streaming")
      store.process_update(feature("ling", 2), "streaming")
      expect(stored_versions).to eq("ling" => 3, "orm" => 1)
    end

    it "is merged with what another process wrote since" do
      store
      seed([feature("ling", 2), orm])
      store.process_update(tofu, "streaming")
      expect(stored_versions).to eq("ling" => 2, "orm" => 1, "tofu" => 1)
    end
  end

  describe "a deletion" do
    before { seed([ling, orm]) }

    it "removes the feature though another process wrote since" do
      store
      seed([ling, orm, tofu])
      store.delete_feature(ling, "streaming")
      expect(stored).to contain_exactly(orm, tofu)
    end

    it "keeps a feature made again with the same key" do
      again = feature("ling2", 1).merge("key" => "ling_key")
      seed([again])
      store.delete_feature(ling, "streaming")
      expect(stored).to eq([again])
    end

    it "falls back to the key without an id" do
      store.delete_feature({ "key" => "ling_key" }, "streaming")
      expect(stored).to eq([orm])
    end

    it "writes nothing for an unknown feature" do
      expect(client).not_to receive(:multi)
      store.delete_feature(tofu, "streaming")
    end
  end

  describe "a lost race" do
    it "merges with the winner's features" do
      seed([ling])
      store
      before_next_commit { seed([feature("ling", 2), tofu]) }
      store.process_update(orm, "streaming")
      expect(stored_versions).to eq("ling" => 2, "tofu" => 1, "orm" => 1)
    end

    it "merges with the winner's features when both make the first write" do
      store
      before_next_commit { seed([tofu]) }
      store.process_updates([ling], "streaming")
      expect(stored).to contain_exactly(ling, tofu)
    end

    it "gives up after the last attempt" do
      seed([ling])
      store
      allow(client).to receive(:multi).and_return(nil)
      store.process_update(orm, "streaming")
      expect(client).to have_received(:multi).exactly(3).times
      expect(logger).to have_received(:error).with(/failed to update redis after 3 attempts/)
    end
  end

  describe "an emptied Redis" do
    before { seed([ling, orm]) }

    it "is given every feature by the next single feature" do
      store
      client.flushdb
      store.process_update(feature("ling", 2), "streaming")
      expect(stored_versions).to eq("ling" => 2, "orm" => 1)
    end

    it "is given every feature by the same full set, though the SHA survived" do
      store
      client.del(features_key)
      store.process_updates([ling, orm], "polling")
      expect(stored).to contain_exactly(ling, orm)
    end

    it "is not given a lone feature by a process that has seen no full set" do
      client.flushdb
      store.process_update(tofu, "streaming")
      expect(stored).to be_nil
    end

    it "is given the last features read, without one that is deleted" do
      store
      client.flushdb
      store.delete_feature(ling, "streaming")
      expect(stored).to eq([orm])
    end

    # feature-store.yaml redis_store.write.known_after_a_write
    it "is not given a feature that another process had removed" do
      store
      seed([orm])
      store.process_update(feature("orm", 2), "streaming")
      client.flushdb
      store.process_update(feature("orm", 3), "streaming")
      expect(stored_versions).to eq("orm" => 3)
    end

    it "is given one that could not be written, and one that another process had added" do
      store
      allow(client).to receive(:multi).and_raise("Fwend")
      store.process_update(feature("ling", 2), "streaming")
      allow(client).to receive(:multi).and_call_original
      seed([ling, orm, tofu])
      store.process_update(feature("orm", 2), "streaming")
      client.flushdb
      store.process_update(feature("orm", 3), "streaming")
      expect(stored_versions).to eq("ling" => 2, "orm" => 3, "tofu" => 1)
    end

    it "is given a feature with the key FeatureHub sent, though the stored one had another" do
      renamed = ling.merge("key" => "lingling")
      store.process_updates([renamed, orm], "polling")
      store.process_update(feature("orm", 2), "streaming")
      client.flushdb
      store.process_update(feature("orm", 3), "streaming")
      expect(stored).to include(renamed)
    end

    it "changes nothing on refresh" do
      store
      client.flushdb
      expect(config.repository).not_to receive(:notify)
      store.send(:check_for_updates)
    end
  end

  it "retries an error" do
    store
    calls = 0
    allow(client).to receive(:multi).and_wrap_original do |original, &transaction|
      calls += 1
      raise Redis::ConnectionError, "Connection lost" if calls == 1

      original.call(&transaction)
    end
    store.process_updates([ling], "streaming")
    expect(stored).to eq([ling])
  end

  describe "refreshing" do
    it "uses the refresh_timeout" do
      expect(Concurrent::TimerTask).to receive(:new).with(execution_interval: 60, run_now: false).and_return(timer)
      expect(timer).to receive(:execute)
      new_store(config, options.merge(refresh_timeout: 60))
    end

    it "loads what another process wrote, once" do
      seed([ling])
      store
      seed([feature("ling", 2, "always wonder")])
      expect(config.repository).to receive(:notify).once.and_call_original
      2.times { store.send(:check_for_updates) }
      expect(config.repository.feature("ling_key").string).to eq("always wonder")
    end

    it "judges a full set against the refreshed features" do
      seed([ling])
      store
      seed([ling, tofu])
      store.send(:check_for_updates)
      store.process_updates([ling], "streaming")
      expect(stored).to eq([ling])
    end

    it "survives an error" do
      store
      allow(client).to receive(:get).and_raise(Redis::CannotConnectError, "offline")
      expect { store.send(:check_for_updates) }.not_to raise_error
    end
  end

  describe "#close" do
    it "stops the timer once, and stops following updates" do
      expect(timer).to receive(:shutdown).once
      expect(store).to be_connected
      2.times { store.close }
      config.repository.notify("features", [ling], "streaming")
      store.send(:check_for_updates)
      expect(store).not_to be_connected
      expect(stored).to be_nil
    end

    it "leaves a client it was given open" do
      expect(client).not_to receive(:close)
      store.close
      RSpec::Mocks.space.proxy_for(client).reset
    end

    it "is closed by the config" do
      store
      config.close
      expect(store).not_to be_connected
    end
  end

  describe "alongside FeatureHub's own updates" do
    let(:repository) { config.repository }

    # Runs the block when the store has read, and before the repository is given what it read
    def before_next_delivery
      done = false
      allow(repository).to receive(:notify_unless_changed).and_wrap_original do |original, *args|
        unless done
          done = true
          yield
        end
        original.call(*args)
      end
    end

    it "does not remove a feature that arrives while it refreshes" do
      seed([ling])
      store
      seed([feature("ling", 2)])
      before_next_delivery { repository.notify("feature", orm, "streaming") }
      store.send(:check_for_updates)
      aggregate_failures do
        expect(repository.feature("orm_key")).to be_exists
        expect(repository.feature("ling_key").version).to eq(2)
        expect(stored_versions).to eq("ling" => 2, "orm" => 1)
      end
    end

    it "does not bring back a feature that is deleted while it refreshes" do
      seed([ling, orm])
      store
      seed([feature("ling", 2), orm])
      before_next_delivery { repository.notify("delete_feature", orm, "streaming") }
      store.send(:check_for_updates)
      expect(repository.feature("orm_key")).not_to be_exists
      expect(stored_versions).to eq("ling" => 2)
    end

    it "keeps what arrives while it starts, and can write all of it" do
      seed([ling])
      before_next_delivery { repository.notify("features", [feature("ling", 2), orm], "streaming") }
      store
      expect(repository.feature("orm_key")).to be_exists
      expect(stored_versions).to eq("ling" => 2, "orm" => 1)
    end

    # feature-store.yaml conformance: redis-follows-first
    it "writes FeatureHub's full set over the stored one if it came first" do
      repository.notify("features", [feature("ling", 2), orm], "streaming")
      seed([ling, tofu])
      store
      aggregate_failures do
        expect(repository.feature("ling_key").version).to eq(2)
        expect(repository.feature("orm_key")).to be_exists
        expect(repository.feature("tofu_key")).not_to be_exists
        expect(stored_versions).to eq("ling" => 2, "orm" => 1)
      end
    end

    it "removes what a full set that arrives during the first read leaves out" do
      seed([ling, tofu])
      before_next_delivery { repository.notify("features", [feature("ling", 2), orm], "streaming") }
      store
      expect(stored_versions).to eq("ling" => 2, "orm" => 1)
      expect(repository.feature("tofu_key")).not_to be_exists
    end

    it "writes a full set, an update and a deletion that arrive during the first read" do
      seed([ling])
      before_next_delivery do
        repository.notify("features", [feature("ling", 2), orm], "streaming")
        repository.notify("feature", tofu, "streaming")
        repository.notify("delete_feature", orm, "streaming")
      end
      store
      expect(stored_versions).to eq("ling" => 2, "tofu" => 1)
      expect(repository.feature("orm_key")).not_to be_exists
    end

    it "does not write a YAML file's features when what was stored has gone" do
      repository.notify("features", [feature("chago", 0)], "local-yaml")
      store
      store.process_update(ling, "streaming")
      expect(stored).to be_nil
    end

    it "takes the stored features if FeatureHub has sent only some, or none, of its own" do
      repository.notify("features", [feature("chago", 0)], "local-yaml")
      seed([ling])
      store
      expect(repository.feature("ling_key")).to be_exists
      expect(stored).to eq([ling])
    end

    # feature-store.yaml conformance: redis-featurehub-only
    it "does not write features from other stores" do
      seed([ling])
      store
      %w[local-yaml local-yaml-store redis-store memcache-store].each do |source|
        repository.notify("features", [feature("chago", 0), feature("ling", 9)], source)
        repository.notify("feature", feature("orm", 9), source)
        repository.notify("delete_feature", ling, source)
      end
      expect(stored).to eq([ling])
    end

    # feature-store.yaml conformance: redis-refuses, memcache-refuses
    it "does not attach with several API keys" do
      several = FeatureHub::Sdk::FeatureHubConfig.new("http://localhost:8085",
                                                      %w[omuco/isaan/ling*orm omuco/uni/fiona*])
      expect(new_store(several)).not_to be_connected
      expect(logger).to have_received(:error).with(/there are 2 API keys/)
      several.repository.notify("features", [ling], "streaming")
      expect(stored).to be_nil
    end

    it "refuses a refresh_timeout that is not more than 0" do
      [0, -1].each do |timeout|
        expect { new_store(config, options.merge(refresh_timeout: timeout)) }
          .to raise_error(ArgumentError, /refresh_timeout must be more than 0/)
      end
    end

    it "writes FeatureHub's full set once the store can be read, if it could not be at the start" do
      seed([ling, tofu])
      repository.notify("features", [ling, orm], "streaming")
      down = true
      allow(client).to receive(:get).and_wrap_original do |original, *args|
        raise IOError, "offline" if down

        original.call(*args)
      end
      store
      down = false
      expect(stored_versions).to eq("ling" => 1, "tofu" => 1)
      store.send(:refresh)
      expect(stored_versions).to eq("ling" => 1, "orm" => 1)
      expect(repository.feature("tofu_key")).not_to be_exists
    end

    it "does not undo a deletion that is made as it starts" do
      repository.notify("features", [ling, orm], "streaming")
      allow(repository).to receive(:feature_hub_features).and_wrap_original do |original|
        features = original.call
        # it has to wait for the store to write these
        deleting = Thread.new { repository.notify("delete_feature", orm, "streaming") }
        deleting.join(0.05)
        (@deletions ||= []) << deleting
        features
      end
      store
      @deletions.each(&:join)
      expect(stored_versions).to eq("ling" => 1)
      expect(repository.feature("orm_key")).not_to be_exists
    end

    it "carries on if the store is unreachable when FeatureHub's full set came first" do
      repository.notify("features", [ling], "streaming")
      calls = 0
      allow_any_instance_of(described_class).to receive(:exchange) { raise IOError, "offline" }
      allow_any_instance_of(described_class).to receive(:read_changes) do
        calls += 1
        raise IOError, "offline"
      end
      store
      expect(calls).to be_positive
      expect(logger).to have_received(:error).with(/unable to read features/).at_least(:once)
      expect(repository.feature("ling_key")).to be_exists
    end

    it "gives the repository what a write merged from another process" do
      seed([ling])
      store
      seed([feature("ling", 2, "always wonder"), tofu])
      repository.notify("feature", orm, "streaming")
      repository.notify("feature", feature("orm", 2), "streaming")
      store.send(:check_for_updates)
      aggregate_failures do
        expect(repository.feature("ling_key").string).to eq("always wonder")
        expect(repository.feature("tofu_key")).to be_exists
        expect(repository.feature("orm_key").version).to eq(2)
      end
      expect(repository).not_to receive(:notify)
      store.send(:check_for_updates)
    end

    it "does not remove a feature it failed to store" do
      seed([ling])
      store
      allow(store).to receive(:exchange).and_return(false)
      repository.notify("feature", orm, "streaming")
      seed([feature("ling", 2)])
      store.send(:check_for_updates)
      expect(repository.feature("orm_key")).to be_exists
      expect(repository.feature("ling_key").version).to eq(2)
    end

    it "does not store an older version when what was stored has gone" do
      store.process_updates([feature("ling", 5), orm], "streaming")
      client.flushdb
      store.process_updates([ling], "streaming")
      expect(stored_versions).to eq("ling" => 5)
    end

    it "tries again later if the repository keeps changing" do
      store
      allow(repository).to receive(:settled_revision).and_return(nil)
      seed([ling])
      store.send(:check_for_updates)
      expect(repository.feature("ling_key")).not_to be_exists
      allow(repository).to receive(:settled_revision).and_call_original
      store.send(:check_for_updates)
      expect(repository.feature("ling_key")).to be_exists
    end
  end

  # feature-store.yaml conformance: redis-undelivered
  describe "a newer feature from another process" do
    let(:repository) { config.repository }
    let(:newer) { feature("ling", 2, "always wonder") }

    def expect_delivered_once
      notified = 0
      allow(repository).to receive(:notify).and_wrap_original do |original, *args|
        notified += 1
        original.call(*args)
      end
      2.times { store.send(:check_for_updates) }
      expect(repository.feature("ling_key").string).to eq("always wonder")
      expect(notified).to eq(1)
    end

    it "is delivered after a write that merged it" do
      seed([ling])
      store
      seed([newer])
      repository.notify("feature", orm, "streaming")
      expect(stored_versions).to eq("ling" => 2, "orm" => 1)
      expect_delivered_once
    end

    it "is delivered after a lost race" do
      seed([ling])
      store
      before_next_commit { seed([newer]) }
      repository.notify("feature", orm, "streaming")
      expect(stored_versions).to eq("ling" => 2, "orm" => 1)
      expect_delivered_once
    end

    it "is delivered when there was nothing to write" do
      seed([ling])
      store
      seed([newer, orm])
      repository.notify("feature", orm, "streaming")
      expect_delivered_once
    end

    it "is delivered, once, if FeatureHub answered first with an older set" do
      repository.notify("features", [ling, orm], "streaming")
      seed([newer])
      expect(repository).to receive(:notify).once.and_call_original
      store
      2.times { store.send(:check_for_updates) }
      expect(repository.feature("ling_key").string).to eq("always wonder")
      expect(repository.feature("orm_key")).to be_exists
      expect(stored_versions).to eq("ling" => 2, "orm" => 1)
    end
  end

  # feature-store.yaml conformance: redis-refresh-keeps-newer
  describe "a refresh while an update waits to be written" do
    let(:repository) { config.repository }
    let(:waiting) { [] }

    before do
      seed([ling])
      store
      allow(Concurrent::Future).to receive(:execute) { |&block| waiting << block }
    end

    it "keeps the update, and delivers what is stored afterwards" do
      repository.notify("feature", orm, "streaming")
      seed([feature("ling", 2)])
      store.send(:check_for_updates)
      expect(repository.feature("orm_key")).to be_exists

      waiting.shift.call
      store.send(:check_for_updates)
      aggregate_failures do
        expect(repository.feature("orm_key")).to be_exists
        expect(repository.feature("ling_key").version).to eq(2)
        expect(stored_versions).to eq("ling" => 2, "orm" => 1)
      end
    end

    it "lets a waiting full set remove what is stored and it leaves out" do
      repository.notify("features", [ling, orm], "streaming")
      seed([ling, tofu])
      store.send(:check_for_updates)
      waiting.shift.call
      expect(stored_versions).to eq("ling" => 1, "orm" => 1)
      expect(repository.feature("tofu_key")).not_to be_exists
    end
  end

  # feature-store.yaml conformance: redis-removal-given-up
  describe "a removal that could not be written" do
    let(:repository) { config.repository }
    let(:ling2) { feature("ling", 2, "always wonder") }
    let(:outage) { { on: false } }

    before do
      seed([ling, orm])
      store
      repository.notify("features", [ling, orm], "streaming")
      allow(store).to receive(:exchange).and_wrap_original do |original, &block|
        outage[:on] ? false : original.call(&block)
      end
    end

    def while_down
      outage[:on] = true
      yield
      outage[:on] = false
    end

    { "a deletion" => ["delete_feature", ->(_ling, orm) { orm }],
      "a full set" => ["features", ->(ling, _orm) { [ling] }] }.each do |what, (status, data)|
      it "does not come back at a refresh, and is made by the next write: #{what}" do
        while_down { repository.notify(status, data.call(ling, orm), "streaming") }
        seed([ling2, orm])
        2.times { store.send(:check_for_updates) }
        aggregate_failures do
          expect(repository.feature("orm_key")).not_to be_exists
          expect(repository.feature("ling_key").version).to eq(2)
          expect(stored).to eq([ling2, orm]) # a refresh only reads
        end

        repository.notify("feature", tofu, "streaming")
        expect(stored_versions).to eq("ling" => 2, "tofu" => 1)
      end
    end

    # feature-store.yaml redis_store.on_update: a remembered copy only wins if it is strictly newer
    { "l" => true, "type" => "JSON", "strategies" => [{ "id" => "chago" }] }.each do |field, value|
      it "is not all that is made up for: so is a full set that changed only a feature's #{field}" do
        changed = ling.merge(field => value)
        while_down { repository.notify("features", [changed, orm], "streaming") }
        client.flushdb
        repository.notify("feature", tofu, "streaming")
        expect(stored).to contain_exactly(changed, orm, tofu)
      end
    end

    it "keeps a newer version that another process has stored since" do
      while_down { repository.notify("delete_feature", orm, "streaming") }
      seed([ling, feature("orm", 2)])
      store.send(:check_for_updates)
      expect(repository.feature("orm_key").version).to eq(2)
      repository.notify("feature", tofu, "streaming")
      expect(stored_versions).to eq("ling" => 1, "orm" => 2, "tofu" => 1)
    end

    it "keeps the feature if FeatureHub sends it again" do
      while_down { repository.notify("delete_feature", orm, "streaming") }
      repository.notify("feature", orm, "streaming")
      expect(repository.feature("orm_key")).to be_exists
      expect(stored_versions).to eq("ling" => 1, "orm" => 1)
    end

    it "is forgotten once a write succeeds" do
      while_down { repository.notify("delete_feature", orm, "streaming") }
      repository.notify("feature", tofu, "streaming")
      seed([ling, orm, tofu])
      store.send(:check_for_updates)
      expect(repository.feature("orm_key")).to be_exists
    end

    it "covers a version, or a feature, that could not be written before a full set left it out" do
      while_down do
        repository.notify("feature", feature("orm", 3), "streaming")
        repository.notify("feature", tofu, "streaming")
        repository.notify("features", [ling], "streaming")
      end
      seed([ling2, feature("orm", 3), tofu])
      store.send(:check_for_updates)
      aggregate_failures do
        expect(repository.feature("ling_key").version).to eq(2)
        expect(repository.feature("orm_key")).not_to be_exists
        expect(repository.feature("tofu_key")).not_to be_exists
      end
    end

    it "covers the version that its last attempt found" do
      store.instance_variable_set(:@retry_update_count, 1)
      orm2 = feature("orm", 2)
      seed([ling, orm2])
      before_next_commit { seed([ling2, orm2]) }
      repository.notify("delete_feature", orm, "streaming")
      store.send(:check_for_updates)
      expect(repository.feature("ling_key").version).to eq(2)
      expect(repository.feature("orm_key")).not_to be_exists
    end
  end

  it "writes what is left when a deletion finds nothing stored" do
    store.process_updates([ling, orm], "streaming")
    client.flushdb
    store.delete_feature(orm, "streaming")
    expect(stored).to eq([ling])
  end

  it "restores a loaded set along with an update that could not be written" do
    seed([ling])
    store
    allow(store).to receive(:exchange).and_return(false)
    store.process_update(orm, "streaming")
    allow(store).to receive(:exchange).and_call_original
    client.flushdb
    store.process_update(tofu, "streaming")
    expect(stored_versions).to eq("ling" => 1, "orm" => 1, "tofu" => 1)
  end

  # feature-store.yaml conformance: redis-single-update-first
  it "loads the stored set soon after a single update that came first, without waiting for the timer" do
    seed([ling, orm])
    repository = config.repository
    interrupted = false
    allow(repository).to receive(:notify_unless_changed).and_wrap_original do |original, *args|
      unless interrupted
        interrupted = true
        repository.notify("feature", tofu, "streaming")
      end
      original.call(*args)
    end
    new_store(config, options.merge(retry_update_count: 1))
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    sleep 0.01 until repository.feature("ling_key").exists? ||
                     Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    aggregate_failures do
      expect(repository.feature("ling_key")).to be_exists
      expect(repository.feature("orm_key")).to be_exists
      expect(repository.feature("tofu_key")).to be_exists
      expect(stored_versions).to eq("ling" => 1, "orm" => 1, "tofu" => 1)
    end
  end

  describe "in read-only mode" do
    let(:empty_store) { client.flushdb }
    let(:store_text) do
      lambda do |text|
        client.set(sha_key, "chago")
        client.set(features_key, text)
      end
    end

    it_behaves_like "a read-only store", %i[set del watch multi unwatch], :get
  end
end
