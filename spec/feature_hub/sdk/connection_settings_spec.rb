# frozen_string_literal: true

require_relative "../../support/environment"

RSpec.describe FeatureHub::Sdk::ConnectionSettings do
  include EnvironmentHelper

  let(:warnings) { [] }
  let(:settings) { described_class.new(double(warn: nil).tap { |l| allow(l).to receive(:warn) { |m| warnings << m } }) }

  # featurehub-protocol.yaml conformance: environment-durations
  it "reads the durations every SDK does, and no others" do
    { "0" => 0, "0s" => 0, "5s" => 5, "30s" => 30, "5000ms" => 5, "1.5m" => 90, "1h" => 3600, "500ms" => 0.5 }
      .each { |text, seconds| expect(described_class.seconds(text)).to eq(seconds) }
    ["30", "1.5", "1m30s", "-30s", "+30s", "30 s", "30S", "1us", ".5s", "ten", "30s\n"]
      .each { |text| expect(described_class.seconds(text)).to be_nil }
  end

  # environment-connect-interval
  it "takes a FEATUREHUB_CONNECT_INTERVAL of 0 or at least 5 seconds" do
    { "0" => 0, "0s" => 0, "5s" => 5, " 30s " => 30, "1.5m" => 90 }.each do |text, seconds|
      with_env("FEATUREHUB_CONNECT_INTERVAL" => text) { expect(settings.interval).to eq(seconds) }
    end
    ["30", "3s", "500ms", "1m30s", "-30s", "30 s", "ten"].each do |text|
      with_env("FEATUREHUB_CONNECT_INTERVAL" => text) { expect { settings.interval }.to raise_error(ArgumentError) }
    end
  end

  # environment-test-polling
  it "allows a shorter interval only in test mode" do
    { " TRUE " => true, "false" => false, "yes" => false }.each do |value, allowed|
      with_env("FEATUREHUB_TEST_POLLING" => value, "FEATUREHUB_CONNECT_INTERVAL" => "500ms") do
        if allowed
          expect(settings.interval).to eq(0.5)
          expect { described_class.check_interval(-1) }.to raise_error(ArgumentError)
        else
          expect { settings.interval }.to raise_error(ArgumentError)
        end
      end
    end
  end

  # environment-mode-selection
  it "chooses the mode" do
    expect(settings.mode).to be_nil
    { "ACTIVE" => "active", " passive " => "passive", "streaming" => "streaming", "" => nil }.each do |text, mode|
      with_env("FEATUREHUB_CONNECT_TYPE" => text) { expect(settings.mode).to eq(mode) }
    end
    with_env("FEATUREHUB_CONNECT_INTERVAL" => "30s") { expect(settings.mode).to eq("active") }
    with_env("FEATUREHUB_CONNECT_TYPE" => "polling") { expect { settings.mode }.to raise_error(ArgumentError) }
  end

  # environment-legacy-names
  it "reads the legacy interval only if neither new variable is set" do
    with_env("FEATUREHUB_POLL_INTERVAL" => "3", "FEATUREHUB_POLLING_INTERVAL" => "9") do
      expect([settings.mode, settings.interval]).to eq(["active", 3])
      expect(warnings).to contain_exactly(/FEATUREHUB_POLL_INTERVAL is deprecated/)
      with_env("FEATUREHUB_CONNECT_INTERVAL" => "30s") { expect(settings.interval).to eq(30) }
      with_env("FEATUREHUB_CONNECT_TYPE" => "passive") do
        expect(settings.interval).to be_nil
        expect { settings.interval! }.to raise_error(ArgumentError, /FEATUREHUB_POLL_INTERVAL is not used/)
      end
    end
    with_env("FEATUREHUB_POLL_INTERVAL" => "often") { expect { settings.interval }.to raise_error(ArgumentError) }
  end

  it "reads how long a poll may take" do
    expect(settings.poll_timeout).to eq(12)
    with_env("FEATUREHUB_POLL_HTTP_TIMEOUT" => "7") do
      expect(settings.poll_timeout).to eq(7)
      with_env("FEATUREHUB_POLLING_REQ_TIMEOUT" => "1500ms") { expect(settings.poll_timeout).to eq(1.5) }
    end
    warnings.clear
    with_env("FEATUREHUB_POLLING_REQ_TIMEOUT" => "15") { expect(settings.poll_timeout).to eq(12) }
    expect(warnings).to contain_exactly(/ignored FEATUREHUB_POLLING_REQ_TIMEOUT/)
  end

  it "reads the streaming timeouts and delays" do
    expect(settings.sse_options).to eq({})
    # SSE::Client's own would reconnect in a tight loop if the server says retry: 0
    expect(settings.sse_backoff).to be_a(FeatureHub::Sdk::Impl::SseBackoff)
    with_env("FEATUREHUB_SSE_CONNECT_TIMEOUT" => "4s", "FEATUREHUB_SSE_READ_TIMEOUT" => "6m",
             "FEATUREHUB_SSE_INITIAL_RETRY_DELAY" => "0") do
      expect(settings.sse_options).to eq(connect_timeout: 4, read_timeout: 360, reconnect_time: 0.1)
    end
    expect(warnings).to be_empty
    with_env("FEATUREHUB_SSE_READ_TIMEOUT" => "5m") { expect(settings.sse_options).to eq(read_timeout: 300) }
    expect(warnings).to contain_exactly(/more than 5m/)
  end

  it "ignores a multiplier that is not a number of at least 1" do
    { "0.5" => 2, "2x" => 2, "-1" => 2, "1" => 1, "1.5" => 1.5 }.each do |text, multiplier|
      with_env("FEATUREHUB_SSE_BACKOFF_MULTIPLIER" => text) do
        expect(settings.sse_backoff.instance_variable_get(:@multiplier)).to eq(multiplier)
      end
    end
  end
end

RSpec.describe FeatureHub::Sdk::Impl::SseBackoff do
  def delays(backoff, count)
    allow(backoff).to receive(:rand).and_return(1.0)
    Array.new(count) { backoff.next_interval }
  end

  it "waits longer after each failure, up to the maximum" do
    expect(delays(described_class.new(initial: 1.0, maximum: 20.0, multiplier: 3.0), 5)).to eq([1, 3, 9, 20, 20])
    expect(delays(described_class.new, 7)).to eq([1, 2, 4, 8, 16, 30, 30])
  end

  it "never reconnects in a tight loop, whatever the server says" do
    backoff = described_class.new
    allow(backoff).to receive(:rand).and_return(0.0)
    [0.0, 0.001].each do |retry_field|
      backoff.base_interval = retry_field
      # the least a server can ask for is 1 second, half of which is random
      expect(Array.new(1100) { backoff.next_interval }.minmax).to eq([0.5, 15])
      backoff = described_class.new
      allow(backoff).to receive(:rand).and_return(0.0)
    end
    expect(described_class.new(initial: 0.1).tap { |b| allow(b).to receive(:rand).and_return(0.0) }.next_interval)
      .to eq(0.1)
  end

  it "starts again after a connection that lasted, but not after one that did not" do
    backoff = described_class.new
    clock = 0
    allow(backoff).to receive(:now) { clock }
    delays(backoff, 3)
    backoff.mark_success
    clock += 59
    expect(backoff.next_interval).to eq(8)
    backoff.mark_success
    clock += 60
    expect(backoff.next_interval).to eq(1)
  end
end
