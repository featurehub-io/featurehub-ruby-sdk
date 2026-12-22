# frozen_string_literal: true

require "tempfile"
require "yaml"

RSpec.describe FeatureHub::Sdk::LocalYamlValueInterceptor do
  let(:logger) { instance_double(Logger, debug: nil) }

  def with_yaml_file(content, opts = nil)
    file = Tempfile.new(["featurehub-features", ".yaml"])
    file.write(content)
    file.close
    allow(ENV).to receive(:fetch).with("FEATUREHUB_LOCAL_YAML", "featurehub-features.yaml").and_return(file.path)
    yield FeatureHub::Sdk::LocalYamlValueInterceptor.new(opts)
  ensure
    file.unlink
  end

  it "returns false when the yaml file does not exist" do
    allow(ENV).to receive(:fetch).with("FEATUREHUB_LOCAL_YAML", "featurehub-features.yaml")
                                 .and_return("/nonexistent.yaml")
    interceptor = FeatureHub::Sdk::LocalYamlValueInterceptor.new
    expect(interceptor.intercepted_value(:MY_FLAG, nil, nil)).to eq([false, nil])
  end

  it "returns false when the key is not in the file" do
    with_yaml_file("flagValues:\n  OTHER: true\n") do |interceptor|
      expect(interceptor.intercepted_value(:MY_FLAG, nil, nil)).to eq([false, nil])
    end
  end

  it "maps a boolean true value" do
    with_yaml_file("flagValues:\n  MY_FLAG: true\n") do |interceptor|
      matched, value = interceptor.intercepted_value(:MY_FLAG, nil, nil)
      expect(matched).to eq(true)
      expect(value).to eq(true)
    end
  end

  it "maps a boolean false value" do
    with_yaml_file("flagValues:\n  MY_FLAG: false\n") do |interceptor|
      matched, value = interceptor.intercepted_value(:MY_FLAG, nil, nil)
      expect(matched).to eq(true)
      expect(value).to eq(false)
    end
  end

  it "maps an integer to a float" do
    with_yaml_file("flagValues:\n  MY_NUM: 42\n") do |interceptor|
      matched, value = interceptor.intercepted_value(:MY_NUM, nil, nil)
      expect(matched).to eq(true)
      expect(value).to eq(42.0)
      expect(value).to be_a(Float)
    end
  end

  it "maps a float value" do
    with_yaml_file("flagValues:\n  MY_NUM: 3.14\n") do |interceptor|
      matched, value = interceptor.intercepted_value(:MY_NUM, nil, nil)
      expect(matched).to eq(true)
      expect(value).to eq(3.14)
    end
  end

  it "maps a string value" do
    with_yaml_file("flagValues:\n  MY_STR: hello\n") do |interceptor|
      matched, value = interceptor.intercepted_value(:MY_STR, nil, nil)
      expect(matched).to eq(true)
      expect(value).to eq("hello")
    end
  end

  it "maps a complex yaml structure to a hash" do
    yaml = "flagValues:\n  MY_JSON:\n    colour: red\n    size: 5\n"
    with_yaml_file(yaml) do |interceptor|
      matched, value = interceptor.intercepted_value(:MY_JSON, nil, nil)
      expect(matched).to eq(true)
      expect(value).to be_a(Hash)
      expect(value["colour"]).to eq("red")
      expect(value["size"]).to eq(5)
    end
  end

  it "accepts an explicit filename via opts" do
    file = Tempfile.new(["explicit", ".yaml"])
    file.write("flagValues:\n  MY_FLAG: true\n")
    file.close
    interceptor = FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: file.path)
    matched, value = interceptor.intercepted_value(:MY_FLAG, nil, nil)
    expect(matched).to eq(true)
    expect(value).to eq(true)
  ensure
    file.unlink
  end

  it "reads the yaml file path from FEATUREHUB_LOCAL_YAML env var" do
    with_yaml_file("flagValues:\n  FLAG: true\n") do |interceptor|
      matched, value = interceptor.intercepted_value(:FLAG, nil, nil)
      expect(matched).to eq(true)
      expect(value).to eq(true)
    end
  end

  describe "logging" do
    it "logs the feature count on initial load" do
      file = Tempfile.new(["featurehub-features", ".yaml"])
      file.write("flagValues:\n  MY_FLAG: true\n  OTHER: false\n")
      file.close
      expect(logger).to receive(:debug).with("[featurehubsdk] loaded 2 feature override(s) from #{file.path}")
      FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: file.path, logger: logger)
    ensure
      file.unlink
    end

    it "logs zero overrides when the file does not exist" do
      expect(logger).to receive(:debug).with("[featurehubsdk] loaded 0 feature override(s) from /nonexistent.yaml")
      FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: "/nonexistent.yaml", logger: logger)
    end
  end

  describe "file watching" do
    it "does not start a watcher by default" do
      file = Tempfile.new(["featurehub-features", ".yaml"])
      file.write("flagValues:\n  MY_FLAG: true\n")
      file.close
      interceptor = FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: file.path)
      expect(interceptor.instance_variable_get(:@watcher)).to be_nil
    ensure
      file.unlink
    end

    it "reloads the file when it changes" do
      file = Tempfile.new(["featurehub-features", ".yaml"])
      file.write("flagValues:\n  MY_FLAG: true\n")
      file.close

      interceptor = FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: file.path, watch: true,
                                                                   watch_interval: 0.1)

      expect(interceptor.intercepted_value(:MY_FLAG, nil, nil)).to eq([true, true])

      # ensure mtime changes by sleeping at least 1 second (filesystem mtime resolution)
      sleep(1.1)
      File.write(file.path, "flagValues:\n  MY_FLAG: false\n")

      sleep(0.3)
      expect(interceptor.intercepted_value(:MY_FLAG, nil, nil)).to eq([true, false])
    ensure
      interceptor&.close
      file.unlink
    end

    it "logs a message when the file is reloaded after a change" do
      file = Tempfile.new(["featurehub-features", ".yaml"])
      file.write("flagValues:\n  MY_FLAG: true\n")
      file.close

      allow(logger).to receive(:debug)
      interceptor = FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: file.path, watch: true,
                                                                   watch_interval: 0.1, logger: logger)

      sleep(1.1)
      File.write(file.path, "flagValues:\n  MY_FLAG: false\n")
      sleep(0.3)

      expect(logger).to have_received(:debug).with(
        "[featurehubsdk] reloaded 1 feature override(s) from #{file.path}"
      )
    ensure
      interceptor&.close
      file.unlink
    end

    it "picks up new keys added to the file" do
      file = Tempfile.new(["featurehub-features", ".yaml"])
      file.write("flagValues:\n  MY_FLAG: true\n")
      file.close

      interceptor = FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: file.path, watch: true,
                                                                   watch_interval: 0.1)

      expect(interceptor.intercepted_value(:NEW_KEY, nil, nil)).to eq([false, nil])

      sleep(1.1)
      File.write(file.path, "flagValues:\n  MY_FLAG: true\n  NEW_KEY: hello\n")

      sleep(0.3)
      expect(interceptor.intercepted_value(:NEW_KEY, nil, nil)).to eq([true, "hello"])
    ensure
      interceptor&.close
      file.unlink
    end

    it "stops watching after close is called" do
      file = Tempfile.new(["featurehub-features", ".yaml"])
      file.write("flagValues:\n  MY_FLAG: true\n")
      file.close

      interceptor = FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: file.path, watch: true,
                                                                   watch_interval: 0.1)
      interceptor.close

      expect(interceptor.instance_variable_get(:@watcher)).to be_nil
    ensure
      file.unlink
    end
  end

  describe "with feature_state type checking" do
    def fs(type)
      { "type" => type }
    end

    it "matches when the yaml boolean type matches the feature state type" do
      with_yaml_file("flagValues:\n  MY_FLAG: true\n") do |interceptor|
        matched, value = interceptor.intercepted_value(:MY_FLAG, nil, fs(FeatureHub::Sdk::FeatureValueType::BOOLEAN))
        expect(matched).to eq(true)
        expect(value).to eq(true)
      end
    end

    it "matches a number value against NUMBER type" do
      with_yaml_file("flagValues:\n  MY_NUM: 7\n") do |interceptor|
        matched, value = interceptor.intercepted_value(:MY_NUM, nil, fs(FeatureHub::Sdk::FeatureValueType::NUMBER))
        expect(matched).to eq(true)
        expect(value).to eq(7.0)
      end
    end

    it "returns false when a number value is checked against BOOLEAN type" do
      with_yaml_file("flagValues:\n  MY_NUM: 7\n") do |interceptor|
        result = interceptor.intercepted_value(:MY_NUM, nil, fs(FeatureHub::Sdk::FeatureValueType::BOOLEAN))
        expect(result).to eq([false, nil])
      end
    end

    conversions = {
      "BOOLEAN" => { "true" => [true, true], '"TRUE"' => [true, true], '"false"' => [true, false],
                     "juad" => [false, nil], "~" => [false, nil] },
      "NUMBER" => { "7" => [true, 7.0], '"99"' => [true, 99.0], '"-2.5"' => [true, -2.5], "12abc" => [false, nil],
                    "true" => [false, nil] },
      "STRING" => { "true" => [true, "true"], "42" => [true, "42"], "1.0" => [true, "1"], "2.5" => [true, "2.5"],
                    "2026-02-14" => [true, "2026-02-14"], "{a: 1}" => [false, nil], "~" => [false, nil] },
      "JSON" => { "{a: 1}" => [true, '{"a":1}'], "[1, uni]" => [true, '[1,"uni"]'], "'{}'" => [true, "{}"],
                  "hello" => [false, nil], "{a: .nan}" => [false, nil], "7" => [true, "7"],
                  "~" => [true, nil] }
    }
    conversions.each do |type, values|
      values.each do |yaml, result|
        it "gives #{result} for a #{type} feature and #{yaml}" do
          with_yaml_file("flagValues:\n  tofu: #{yaml}\n") do |interceptor|
            expect(interceptor.intercepted_value(:tofu, nil, fs(type))).to eq(result)
          end
        end
      end
    end

    it "overrides a JSON feature that a context reads" do
      repo = FeatureHub::Sdk::FeatureHubRepository.new
      repo.notify("features", [{ "id" => "1", "key" => "tofu", "version" => 1, "type" => "JSON", "value" => "{}" }])
      with_yaml_file("flagValues:\n  tofu: {shop: omu&co}\n") do |interceptor|
        repo.register_interceptor(interceptor)
        expect(FeatureHub::Sdk::ClientContext.new(repo).json("tofu")).to eq("shop" => "omu&co")
      end
    end
  end

  it "ignores spaces around FEATUREHUB_LOCAL_YAML, and does not use an empty one" do
    [" chago.yaml ", " "].zip(["chago.yaml", "featurehub-features.yaml"]).each do |setting, path|
      allow(ENV).to receive(:fetch).with("FEATUREHUB_LOCAL_YAML", "featurehub-features.yaml").and_return(setting)
      expect(FeatureHub::Sdk::LocalYamlFile.new.path).to eq(path)
    end
  end

  it "notices a change of size within the same second" do
    file = Tempfile.new(["featurehub-features", ".yaml"])
    File.write(file.path, "flagValues:\n  tofu: uni\n")
    time = File.mtime(file.path)
    interceptor = described_class.new(filename: file.path, watch: true, watch_interval: 0.05)
    File.write(file.path, "flagValues:\n  tofu: char-siu\n")
    File.utime(time, time, file.path)
    sleep(0.3)
    expect(interceptor.intercepted_value(:tofu, nil, nil)).to eq([true, "char-siu"])
  ensure
    interceptor&.close
    file&.unlink
  end
end
