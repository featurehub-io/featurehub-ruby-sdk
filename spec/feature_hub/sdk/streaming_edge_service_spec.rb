# frozen_string_literal: true

require "json"

RSpec.describe FeatureHub::Sdk::StreamingEdgeService do
  let(:repo) { instance_double(FeatureHub::Sdk::InternalFeatureRepository) }
  let(:sse) { instance_double(SSE::Client) }
  let(:streaming) { FeatureHub::Sdk::StreamingEdgeService.new(repo, ["api_key"], "url/") }

  before do
    expect(SSE::Client).to receive(:new).with("url/features/api_key",
                                              logger: an_instance_of(Logger)).and_yield(sse).and_return(sse)
  end

  it "should notify the repository with the command and json data it is passed if it returns a 200" do
    raw_json_data = '[{"id": 1}]'
    json_data = JSON.parse(raw_json_data)
    ok_event = SSE::StreamEvent.new("features", raw_json_data, "1", "etag-last-event-id")
    expect(sse).to receive(:on_event).and_yield(ok_event)
    expect(sse).to receive(:on_error)
    expect(repo).to receive(:notify).with("features", json_data, "streaming")
    streaming.poll
    expect(streaming.active).to eq(true)
  end

  it "should ignore a normal error" do
    expect(sse).to receive(:on_event)
    error = SSE::Errors::HTTPStatusError.new(503, "some message")
    expect(sse).to receive(:on_error).and_yield(error)

    streaming.poll
    expect(streaming.active).to eq(true)
  end

  def receive_events(*events)
    allow(sse).to receive(:on_error)
    allow(sse).to receive(:on_event) do |&block|
      # as the client gives them, with a symbol for the type
      events.each { |type, data| block.call(SSE::StreamEvent.new(type, data, "1")) }
    end
    streaming.poll
  end

  [400, 401, 403, 404, 429].each do |status|
    it "should stop for good on a #{status}" do
      expect(repo).to receive(:notify).with("failure", nil, "streaming")
      expect(sse).to receive(:on_event)
      expect(sse).to receive(:close)
      error = SSE::Errors::HTTPStatusError.new(status, "some message")
      expect(sse).to receive(:on_error).and_yield(error)

      streaming.poll
      streaming.poll
      expect(streaming.active).to eq(false)
      expect(streaming.stopped).to eq(true)
    end
  end

  %w[true false null].each do |value|
    it "should stop when the environment is stale, with #{value}" do
      expect(repo).to receive(:mark_environment_stale)
      expect(sse).to receive(:close)
      receive_events([:config, "{\"edge.stale\": #{value}}"])
      streaming.poll
      expect(streaming.active).to eq(false)
      expect(streaming.stopped).to eq(true)
    end
  end

  it "should stop on a failure event" do
    expect(repo).to receive(:notify).with("failure", nil, "streaming")
    expect(sse).to receive(:close)
    receive_events([:failure, '{"status": "failed"}'])
    expect(streaming.stopped).to eq(true)
  end

  it "should carry on after other config, an acknowledgement or a goodbye" do
    receive_events([:config, "{}"], [:config, '"fwend"'], [:ack, '"❤️"'], [:ack, "not json"], [:bye, "{}"])
    expect(streaming.active).to eq(true)
    expect(streaming.stopped).to eq(false)
  end
end
