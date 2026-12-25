# frozen_string_literal: true

require "tmpdir"
require_relative "environment"

# feature-store.yaml conformance: read-only-*. Needs client, options, seed, stored, feature, ling, orm, tofu and logger,
# and lets for empty_store, which loses what is stored, and store_text, which replaces it with some text.
RSpec.shared_examples "a read-only store" do |write_commands, read_command|
  include EnvironmentHelper

  let(:key) { "omuco/isaan/ling*orm" }
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.read_only(key) }
  let(:repository) { config.repository }
  let(:store) { described_class.new(client, config, options) }

  def refresh
    store.send(:check_for_updates)
  end

  def forbid_writes(commands)
    commands.each { |command| allow(client).to receive(command).and_raise("wrote with #{command}") }
  end

  it "loads the stored features, evaluates their strategies, and makes no connection" do
    with_env("FEATUREHUB_EDGE_URL" => "http://kwong.example") do
      strategy = { "id" => "juad", "value" => "always wonder",
                   "attributes" => [{ "conditional" => "EQUALS", "fieldName" => "userkey", "type" => "STRING",
                                      "values" => ["lingling kwong"] }] }
      seed([ling.merge("strategies" => [strategy])])
      expect(FeatureHub::Sdk::StreamingEdgeService).not_to receive(:new)
      expect(FeatureHub::Sdk::PollingEdgeService).not_to receive(:new)
      store
      config.use_polling_edge_service(1)
      config.init
      aggregate_failures do
        expect(config.edge_url).to be_nil
        expect(store).to be_connected
        expect(repository).to be_ready
        expect(config.new_context.user_key("lingling kwong").build.feature("ling_key").string).to eq("always wonder")
        expect(config.new_context.user_key("orm").build.feature("ling_key").string).to eq("kwong pastry")
      end
    end
  end

  it "is ready with an empty set" do
    seed([])
    store
    expect(repository).to be_ready
  end

  it "picks up what is added, changed and removed, once" do
    seed([ling, orm])
    store
    seed([feature("ling", 2), tofu])
    refresh
    aggregate_failures do
      expect(repository.feature("ling_key").version).to eq(2)
      expect(repository.feature("tofu_key")).to be_exists
      expect(repository.feature("orm_key")).not_to be_exists
    end
    expect(repository).not_to receive(:replace_features)
    refresh
  end

  # read_only.repository.full_sets
  it "replaces what the repository holds, whatever its versions" do
    seed([feature("ling", 7)])
    store
    seed([feature("ling", 1, "always wonder").merge("id" => "fiona")])
    refresh
    expect(repository.feature("ling_key").string).to eq("always wonder")
    seed([feature("ling", 0, "uni").merge("id" => "fiona"), orm])
    refresh
    expect(repository.feature("ling_key").string).to eq("uni")
    repository.notify("features", [feature("ling", 9, "juad")], "local-yaml")
    expect(repository.feature("ling_key").string).to eq("uni")
  end

  it "refreshes every 5 seconds unless told otherwise" do
    store
    described_class.new(client, config, options.merge(refresh_timeout: 60))
    expect(Concurrent::TimerTask).to have_received(:new).with(hash_including(execution_interval: 5)).once
    expect(Concurrent::TimerTask).to have_received(:new).with(hash_including(execution_interval: 60)).once
  end

  it "never writes" do
    seed([ling])
    forbid_writes(write_commands)
    store
    repository.register_raw_update_listener(store) # as was once needed for Memcache
    repository.notify("features", [feature("ling", 5), orm], "streaming")
    repository.notify("feature", tofu)
    repository.notify("delete_feature", ling)
    refresh
    expect(logger).not_to have_received(:error)
    expect(stored).to eq([ling])
  end

  it "becomes ready when features appear" do
    store
    config.init
    expect(repository).not_to be_ready
    seed([ling])
    refresh
    expect(repository).to be_ready
  end

  it "becomes ready when a store that was out of reach returns" do
    seed([ling])
    down = true
    allow(client).to receive(read_command).and_wrap_original do |original, *args|
      raise IOError, "offline" if down

      original.call(*args)
    end
    store
    expect(repository).not_to be_ready
    expect(logger).to have_received(:error).with(/unable to read features.*offline/)
    down = false
    refresh
    expect(repository).to be_ready
  end

  it "keeps its features when the store fails, is emptied or is unreadable" do
    seed([ling])
    store
    allow(client).to receive(read_command).and_raise(IOError, "offline")
    refresh
    allow(client).to receive(read_command).and_call_original
    empty_store
    refresh
    store_text.call("{fiona")
    refresh
    aggregate_failures do
      expect(repository).to be_ready
      expect(repository.feature("ling_key")).to be_exists
    end
    seed([feature("ling", 2)])
    refresh
    expect(repository.feature("ling_key").version).to eq(2)
  end

  it "keeps its features when a JSON null is stored" do
    seed([ling])
    store
    store_text.call("null")
    refresh
    expect(repository).to be_ready
    expect(repository.feature("ling_key")).to be_exists
  end

  it "keeps its features when a YAML store is created after it, though the shared store is out of reach" do
    seed([ling])
    Dir.mktmpdir do |dir|
      file = File.join(dir, "chago.yaml")
      File.write(file, "flagValues:\n  tofu_key: char-siu\n")
      store
      allow(client).to receive(read_command).and_raise(IOError, "offline")
      FeatureHub::Sdk::LocalYamlStore.new(repository, filename: file)
      aggregate_failures do
        expect(repository.feature("ling_key")).to be_exists
        expect(repository.feature("tofu_key")).not_to be_exists
      end
    end
  end

  def yaml_store(text)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "chago.yaml")
      File.write(file, "flagValues:\n  tofu_key: #{text}\n")
      FeatureHub::Sdk::LocalYamlStore.new(repository, filename: file)
    end
  end

  # as yaml.store.after_featurehub: the store is the source here
  it "keeps its features at every moment while a YAML store is created, and tells no listener of the file's" do
    seed([ling])
    store
    listener = instance_double(FeatureHub::Sdk::RawUpdateFeatureListener, process_updates: nil)
    config.register_raw_update_listener(listener)
    deliveries = 0
    allow(Concurrent::Future).to receive(:execute) { deliveries += 1 }
    yaml_store("char-siu")
    expect([repository.value("ling_key"), repository.value("tofu_key")]).to eq(["kwong pastry", nil])
    expect(deliveries).to eq(0)
  end

  it "uses a YAML store's features until it has some of its own" do
    empty_store
    store
    yaml_store("char-siu")
    expect(repository.value("tofu_key")).to eq("char-siu")
    seed([ling])
    refresh
    expect([repository.value("ling_key"), repository.value("tofu_key")]).to eq(["kwong pastry", nil])
  end

  it "is closed by the config" do
    store
    config.close
    expect(timer).to have_received(:shutdown).once
    expect(store).not_to be_connected
  end

  it "refuses a refresh_timeout that is not more than 0" do
    [0, -1].each do |timeout|
      expect { described_class.new(client, config, options.merge(refresh_timeout: timeout)) }
        .to raise_error(ArgumentError, /refresh_timeout/)
    end
  end

  it "raises if its client's gem is missing, as there is nothing else to use" do
    allow_any_instance_of(described_class).to receive(:client_gem_available?).and_return(false)
    expect { store }.to raise_error(ArgumentError, /gem is not available/)
  end
end
