# frozen_string_literal: true

require "tempfile"
require "yaml"

RSpec.describe FeatureHub::Sdk::LocalYamlStore do
  let(:repo) { instance_double(FeatureHub::Sdk::FeatureHubRepository) }

  def with_yaml_file(content)
    file = Tempfile.new(["featurehub-features", ".yaml"])
    file.write(content)
    file.close
    yield file.path
  ensure
    file.unlink
  end

  def build(filename)
    FeatureHub::Sdk::LocalYamlStore.new(repo, filename)
  end

  describe "when file does not exist" do
    it "does not call notify on the repository" do
      expect(repo).not_to receive(:notify)
      build("/nonexistent-featurehub.yaml")
    end
  end

  describe "when file exists" do
    it "calls notify with source local-yaml and marks the repo ready" do
      with_yaml_file("flagValues:\n  MY_FLAG: true\n") do |path|
        expect(repo).to receive(:notify) do |status, features, source|
          expect(status).to eq("features")
          expect(source).to eq("local-yaml")
          expect(features.length).to eq(1)
        end
        build(path)
      end
    end

    it "reads the yaml file path from FEATUREHUB_LOCAL_YAML env var" do
      with_yaml_file("flagValues:\n  FLAG: true\n") do |path|
        allow(ENV).to receive(:fetch).with("FEATUREHUB_LOCAL_YAML", "featurehub-features.yaml").and_return(path)
        expect(repo).to receive(:notify).with("features", anything, "local-yaml")
        FeatureHub::Sdk::LocalYamlStore.new(repo)
      end
    end

    it "calls notify with an empty array when flagValues is empty" do
      with_yaml_file("flagValues:\n") do |path|
        expect(repo).to receive(:notify).with("features", [], "local-yaml")
        build(path)
      end
    end

    it "takes the file as filename:" do
      with_yaml_file("flagValues:\n  FLAG: true\n") do |path|
        expect(repo).to receive(:notify).with("features", [include("key" => "FLAG")], "local-yaml")
        FeatureHub::Sdk::LocalYamlStore.new(repo, filename: path)
      end
    end

    it "logs why a file cannot be used" do
      ["flagValues: [", "flagValues: 7\n", "- juad\n", "flagValues: false\n", "false\n"].each do |content|
        with_yaml_file(content) do |path|
          logger = instance_double(Logger)
          expect(logger).to receive(:error).with(/unable to read features from #{path}/)
          FeatureHub::Sdk::LocalYamlStore.new(repo, path, logger: logger)
        end
      end
    end

    it "gives way to FeatureHub's features" do
      repository = FeatureHub::Sdk::FeatureHubRepository.new
      with_yaml_file("flagValues:\n  tofu: juad\n  chago: 1\n") do |path|
        FeatureHub::Sdk::LocalYamlStore.new(repository, path)
      end
      repository.notify("features", [{ "id" => "1", "key" => "tofu", "version" => 0, "type" => "STRING",
                                       "value" => "fiona", "l" => false }])
      expect(repository.value("tofu")).to eq("fiona")
      expect(repository.feature("chago")).not_to be_exists
    end

    # feature-store.yaml yaml.store.after_featurehub
    describe "created once there is a connection" do
      let(:logger) { instance_double(Logger, debug: nil, warn: nil) }
      let(:repository) { FeatureHub::Sdk::FeatureHubRepository.new(nil, logger) }
      let(:listener) { instance_double(FeatureHub::Sdk::RawUpdateFeatureListener, process_updates: nil) }

      def shop(source)
        repository.notify("features", [{ "id" => "1", "key" => "tofu", "version" => 1, "type" => "STRING",
                                         "value" => "fiona", "l" => false }], source)
      end

      def load_yaml
        with_yaml_file("flagValues:\n  chago: 1\n") { |path| FeatureHub::Sdk::LocalYamlStore.new(repository, path) }
      end

      # listeners are told at once, so that it is known when they have not been
      before { allow(Concurrent::Future).to receive(:execute) { |&block| block.call } }

      it "changes nothing if FeatureHub has sent its features, and says so" do
        shop("polling")
        repository.register_raw_update_listener(listener)
        load_yaml
        expect([repository.value("tofu"), repository.value("chago")]).to eq(["fiona", nil])
        expect(listener).not_to have_received(:process_updates)
        expect(logger).to have_received(:warn).with(/local-yaml/)
      end

      it "does not make FeatureHub's features those of the user's new attributes, while they change" do
        repository.context_changed("country=isaan")
        repository.receiver_for("country=isaan").notify("features", [{ "id" => "1", "key" => "tofu", "version" => 1,
                                                                       "type" => "STRING", "value" => "fiona" }])
        repository.context_changed("country=bangkok")
        load_yaml
        expect([repository.loaded_for?("country=bangkok"), repository.ready?]).to eq([false, false])
      end

      it "is used if FeatureHub only rejected the key, or the features came from a shared store" do
        repository.notify("failed", nil, "polling")
        shop("redis-store")
        load_yaml
        expect([repository.value("tofu"), repository.value("chago"), repository.ready?]).to eq([nil, 1.0, true])
      end
    end

    describe "feature state shape" do
      def captured_features(yaml)
        features = nil
        with_yaml_file(yaml) do |path|
          allow(repo).to receive(:notify) { |_, f, _| features = f }
          build(path)
        end
        features
      end

      it "sets version to 0, l to false, and a consistent environmentId across features" do
        fs = captured_features("flagValues:\n  A: true\n  B: false\n")
        aggregate_failures do
          expect(fs.length).to eq(2)
          fs.each do |f|
            expect(f["version"]).to eq(0)
            expect(f["l"]).to eq(false)
            expect(f["environmentId"]).to be_a(String).and(match(/\A[0-9a-f-]{36}\z/))
          end
          expect(fs[0]["environmentId"]).to eq(fs[1]["environmentId"])
        end
      end

      it "generates a unique id per feature" do
        fs = captured_features("flagValues:\n  A: true\n  B: true\n")
        expect(fs[0]["id"]).not_to eq(fs[1]["id"])
      end

      # featurehub-sdk-docs specs/feature-store.yaml yaml.store.id_vectors
      it "gives a key the same id every time" do
        fs = captured_features("flagValues:\n  my-feature: 1\n  alpha: 1\n  kwong-pastry: 1\n")
        expect(fs.map { |f| f["id"] }).to eq(%w[fe6e9d24 8ed3f6ad 51a62218])
      end

      it "loads a key without a value as a string" do
        fs = captured_features("flagValues:\n  tofu: ~\n")
        expect(fs[0]).to include("type" => "STRING", "value" => nil)
      end

      it "loads a map that cannot be JSON without a value, and the other features" do
        fs = captured_features("flagValues:\n  tofu: {a: .nan}\n  chago: 1\n")
        expect(fs.map { |f| [f["type"], f["value"]] }).to eq([["JSON", nil], ["NUMBER", 1.0]])
      end

      it "loads a map that contains itself without a value, and the other features" do
        fs = captured_features("flagValues:\n  tofu: &tofu {a: *tofu}\n  chago: 1\n")
        expect(fs.map { |f| [f["type"], f["value"]] }).to eq([["JSON", nil], ["NUMBER", 1.0]])
      end

      it "loads dates as strings" do
        fs = captured_features("flagValues:\n  first: 2026-02-14\n  second: 2026-02-14T10:00:00Z\n")
        expect(fs.map { |f| [f["type"], f["value"]] }).to eq([%w[STRING 2026-02-14], %w[STRING 2026-02-14T10:00:00Z]])
      end

      it "sets key from the yaml key" do
        fs = captured_features("flagValues:\n  MY_FLAG: true\n")
        expect(fs[0]["key"]).to eq("MY_FLAG")
      end

      it "detects boolean type and preserves value" do
        fs = captured_features("flagValues:\n  FLAG: true\n")
        expect(fs[0]["type"]).to eq(FeatureHub::Sdk::FeatureValueType::BOOLEAN)
        expect(fs[0]["value"]).to eq(true)
      end

      it "detects boolean false" do
        fs = captured_features("flagValues:\n  FLAG: false\n")
        expect(fs[0]["type"]).to eq(FeatureHub::Sdk::FeatureValueType::BOOLEAN)
        expect(fs[0]["value"]).to eq(false)
      end

      it "detects string type" do
        fs = captured_features("flagValues:\n  STR: hello\n")
        expect(fs[0]["type"]).to eq(FeatureHub::Sdk::FeatureValueType::STRING)
        expect(fs[0]["value"]).to eq("hello")
      end

      it "detects number type and casts integer to float" do
        fs = captured_features("flagValues:\n  NUM: 42\n")
        expect(fs[0]["type"]).to eq(FeatureHub::Sdk::FeatureValueType::NUMBER)
        expect(fs[0]["value"]).to eq(42.0)
        expect(fs[0]["value"]).to be_a(Float)
      end

      it "detects number type for floats" do
        fs = captured_features("flagValues:\n  NUM: 3.14\n")
        expect(fs[0]["type"]).to eq(FeatureHub::Sdk::FeatureValueType::NUMBER)
        expect(fs[0]["value"]).to eq(3.14)
      end

      it "detects JSON type for complex values and serialises to a JSON string" do
        fs = captured_features("flagValues:\n  CFG:\n    colour: red\n    size: 5\n")
        expect(fs[0]["type"]).to eq(FeatureHub::Sdk::FeatureValueType::JSON)
        parsed = JSON.parse(fs[0]["value"])
        expect(parsed["colour"]).to eq("red")
        expect(parsed["size"]).to eq(5)
      end
    end

    describe "as a RawUpdateFeatureListener" do
      it "ignores process_updates" do
        with_yaml_file("flagValues:\n  F: true\n") do |path|
          allow(repo).to receive(:notify)
          storage = build(path)
          expect { storage.process_updates([], "streaming") }.not_to raise_error
        end
      end

      it "ignores process_update" do
        with_yaml_file("flagValues:\n  F: true\n") do |path|
          allow(repo).to receive(:notify)
          storage = build(path)
          expect { storage.process_update({}, "polling") }.not_to raise_error
        end
      end

      it "ignores delete_feature" do
        with_yaml_file("flagValues:\n  F: true\n") do |path|
          allow(repo).to receive(:notify)
          storage = build(path)
          expect { storage.delete_feature({}, "streaming") }.not_to raise_error
        end
      end

      it "close is a no-op" do
        with_yaml_file("flagValues:\n  F: true\n") do |path|
          allow(repo).to receive(:notify)
          storage = build(path)
          expect { storage.close }.not_to raise_error
        end
      end
    end
  end
end
