# frozen_string_literal: true

require_relative "../../support/environment"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml transport.one_connection
RSpec.describe "one connection" do
  include EnvironmentHelper

  let(:key) { "omuco/isaan/ling*orm" }
  let(:opened) { Queue.new }
  let(:dropped) { Queue.new }
  let(:stream) { ->(request) { request.stream("event: features\nid: 1\ndata: #{features}\n\n") } }
  let(:features) { '[{"id":"1","key":"shop","version":1,"type":"STRING","value":"ling","l":false}]' }
  # sends the features and is then silent, until the client goes
  let(:edge) do
    FakeEdge.new do |request|
      opened << request.target
      next [200, {}, ""] if request.verb == "PUT"
      next [200, {}, "[{\"features\": #{features}}]"] if request.target.include?("?apiKey")

      answer = stream.call(request)
      next answer if answer

      request.socket.read
      dropped << true
      nil
    end
  end
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(edge.url, [key]) }

  after do
    config.close
    edge.close
  end

  def wait_until
    150.times do
      return if yield

      sleep(0.02)
    end
    raise "it did not happen"
  end

  # repository.connection_events.no_locks: the listener is called by the stream's own thread
  { "a failure" => "event: failure\ndata: {}\n\n",
    "a stale environment" => "event: config\ndata: {\"edge.stale\":true}\n\n" }.each do |name, event|
    it "can be replaced by another thread, which a listener that was told of #{name} waits for" do
      ended = Queue.new
      first = true
      allow(stream).to receive(:call).and_wrap_original do |original, request|
        next original.call(request) unless first

        first = false
        request.stream(event)
      end
      config.add_connection_listener do
        thread = Thread.new do
          config.force_new_edge_service.poll
          wait_until { config.repository.ready? }
          config.value("shop")
        end
        ended << (thread.join(4) ? thread.value : :hung)
        thread.kill
      end
      config.init
      expect(ended.pop(timeout: 5)).to eq("ling")
    end
  end

  # An answer that is already being read when the connection is replaced
  describe "that has been replaced" do
    let(:newer) do
      { "id" => "2", "key" => "tofu", "version" => 1, "type" => "STRING", "value" => "juad", "l" => false }
    end

    def replace_while_reading
      replaced = false
      allow(FeatureHub::Sdk::EdgeUrl).to receive(:parse_json).and_wrap_original do |original, text|
        unless replaced
          replaced = true
          config.force_new_edge_service
          config.repository.notify("features", [newer], "polling")
        end
        original.call(text)
      end
      yield config.get_or_create_edge_service
      expect(replaced).to be(true)
      expect(config.repository.extract_feature_state).to eq([newer])
    end

    { "features" => :itself, "feature" => :first, "delete_feature" => :first }.each do |type, part|
      it "changes nothing by a late #{type} event" do
        data = JSON.generate(JSON.parse(features).public_send(part))
        data = JSON.generate(newer.merge("version" => 9)) if type == "delete_feature"
        replace_while_reading { |old| old.send(:process_event, SSE::StreamEvent.new(type.to_sym, data)) }
      end
    end

    # conformance: replaced-connection, the run for SDKs with threads
    it "is only replaced once an answer that is being applied has been" do
      config.use_polling_edge_service(30)
      old = config.get_or_create_edge_service
      replacing = nil
      detaching = Queue.new
      allow(config.repository).to receive(:connection_detached).and_wrap_original do |original|
        detaching << true
        original.call
      end
      allow(config.repository).to receive(:load_for).and_wrap_original do |original, *args, &block|
        before = config.repository.connection
        replacing = Thread.new { config.force_new_edge_service }
        expect(detaching.pop(timeout: 5)).to be(true)
        expect([replacing.join(0.1), config.repository.connection]).to eq([nil, before])
        original.call(*args, &block)
      end
      old.send(:get_updates)
      expect(replacing.join(2)).to be(replacing)
      held = config.repository.extract_feature_state
      expect(config.repository.receiver_for("").notify("features", [newer], "polling")).to be(true)
      old.send(:get_updates)
      expect([held.size, config.repository.extract_feature_state]).to eq([JSON.parse(features).size, [newer]])
    end

    # what it has still to say once its features are held
    it "does not say that the environment is stale, or that it failed, by polling or streaming" do
      { polling: ->(old) { old.send(:get_updates) },
        streaming: lambda do |old|
          old.send(:process_event, SSE::StreamEvent.new(:features, features))
          old.send(:process_event, SSE::StreamEvent.new(:config, '{"edge.stale": true}'))
          old.send(:process_event, SSE::StreamEvent.new(:failure, "{}"))
        end }.each do |how, late|
        config.use_polling_edge_service(30) if how == :polling
        config.use_streaming_edge_service if how == :streaming
        old = config.force_new_edge_service
        polled = instance_double(Faraday::Response, status: 236, headers: {}, body: "[{\"features\": #{features}}]")
        allow(old.instance_variable_get(:@conn)).to receive(:get).and_return(polled) if how == :polling
        allow(old).to receive(:notify_features).and_wrap_original do |original, *args, **options|
          original.call(*args, **options).tap { config.force_new_edge_service }
        end
        late.call(old)
        expect(old).to have_received(:notify_features).once
        expect([config.environment_stale?, config.connection_failed?]).to eq([false, false])
      end
    end

    # conformance: replaced-connection. A listener is only told late of what is still true.
    { "failed" => [:connection_failed, 403], "is stale" => [:environment_stale, 236] }.each do |what, (event, status)|
      describe "because it #{what}" do
        let(:told) { [] }

        before do
          config.use_polling_edge_service(30)
          answers = [status, 200]
          allow(FeatureHub::Sdk::EdgeUrl).to receive(:parse_json).and_return([{ "features" => [newer] }])
          allow_any_instance_of(Faraday::Connection).to receive(:get) do
            instance_double(Faraday::Response, status: answers.size > 1 ? answers.shift : answers[0], headers: {},
                                               body: "")
          end
        end

        it "is not said to have by listeners that follow the one that replaced it" do
          config.add_connection_listener { |e| (told << [1, e]) && config.force_new_edge_service.poll }
          config.add_connection_listener { |e| told << [2, e] }
          config.init
          expect(told).to eq([[1, event]])
          expect([config.repository.ready?, config.connection_failed?,
                  config.environment_stale?]).to eq([true, false, false])
        end

        it "is said to have by all of them if it has only been closed" do
          config.add_connection_listener { |e| (told << [1, e]) && config.close_edge }
          config.add_connection_listener { |e| told << [2, e] }
          config.init
          expect(told).to eq([[1, event], [2, event]])
        end

        it "is told once to each if the new one does too" do
          config.add_connection_listener do |e|
            told << [1, e]
            next if told.size > 1

            # its own answer is the same
            answers = instance_double(Faraday::Response, status: status, headers: {}, body: "")
            allow_any_instance_of(Faraday::Connection).to receive(:get).and_return(answers)
            config.force_new_edge_service.poll
          end
          config.add_connection_listener { |e| told << [2, e] }
          config.init
          expect(told).to eq([[1, event], [1, event], [2, event]])
        end
      end
    end

    it "changes nothing by a late answer to a poll" do
      config.use_polling_edge_service(30)
      replace_while_reading { |old| old.send(:get_updates) }
    end
  end

  # An application's own edge service, which can go on giving a receiver what arrives
  describe "that is an application's own" do
    let(:receiver) { config.repository.receiver_for("") }

    before do
      config.edge_service_provider(FeatureHub::Sdk::EdgeService.method(:new))
      config.init
      receiver.notify("features", JSON.parse(features), "own")
    end

    { "the config is closed" => :close,
      "its connection is closed" => :close_edge,
      "its provider is replaced" => lambda { |config|
        config.edge_service_provider(FeatureHub::Sdk::EdgeService.method(:new))
      } }.each do |name, detach|
      it "changes nothing once #{name}" do
        repository = config.repository
        detach.is_a?(Symbol) ? config.public_send(detach) : detach.call(config)
        aggregate_failures do
          expect(receiver.notify("features", [], "own")).to be(false)
          expect(receiver.notify("failed", nil, "own")).to be(false)
          expect(receiver.mark_environment_stale).to be(false)
          expect(receiver).not_to be_current
          expect(repository.extract_feature_state).to eq(JSON.parse(features))
          expect([repository.ready?, repository.connection_failed?]).to eq([true, false])
        end
      end
    end
  end

  # Makes the gap between a check and what it guards wide enough for every thread to be in it
  def slow_down(type)
    allow(type).to receive(:new).and_wrap_original do |original, *args, **options, &block|
      sleep(0.02)
      original.call(*args, **options, &block)
    end
  end

  def all_at_once(&block)
    gate = Queue.new
    threads = Array.new(20) { Thread.new { gate.pop && block.call } }
    20.times { gate << true }
    threads.each(&:join)
  end

  describe "from 20 threads at once" do
    it "is one stream, which close ends" do
      slow_down(FeatureHub::Sdk::StreamingEdgeService)
      slow_down(SSE::Client)
      all_at_once { config.new_context.user_key("orm").build }
      wait_until { config.repository.ready? }
      sleep(0.1)
      expect(opened.size).to eq(1)
      config.close
      wait_until { dropped.size == 1 }
    end

    it "is one timer, which close ends" do
      config.use_polling_edge_service(0.1)
      slow_down(FeatureHub::Sdk::PollingEdgeService)
      slow_down(Concurrent::TimerTask)
      all_at_once { config.new_context.user_key("orm").build }
      expect(Concurrent::TimerTask).to have_received(:new).once
      config.close
      before = opened.size
      sleep(0.5)
      # a poll that had begun can still make its request, but a timer would have made more
      expect(opened.size - before).to be <= 1
    end

    it "is one request with an interval of 0" do
      config.use_polling_edge_service(0)
      slow_down(FeatureHub::Sdk::PollingEdgeService)
      all_at_once { config.new_context.user_key("orm").build }
      expect(opened.size).to eq(1)
    end
  end

  describe "that an application's own provider is still making" do
    let(:entered) { Queue.new }
    let(:made) { [] }

    def edge_service
      instance_double(FeatureHub::Sdk::EdgeService, poll: nil, close: nil).tap { |service| made << service }
    end

    it "does not keep the config from being closed, and is closed itself" do
      closer = nil
      config.edge_service_provider(lambda do |*|
        closer = Thread.new { config.close_edge }
        closer.join(3)
        edge_service
      end)
      maker = Thread.new { config.get_or_create_edge_service }
      expect(maker.join(5)&.value).to be_nil
      expect(closer.status).to be(false)
      expect(made.first).to have_received(:close).once
      expect(maker).not_to be_alive
      expect(config.get_or_create_edge_service).to be_nil
    end

    it "is waited for by everyone else, and made again if the provider has changed" do
      go = Queue.new
      config.edge_service_provider(lambda do |*|
        entered << true
        go.pop
        edge_service
      end)
      callers = Array.new(4) { Thread.new { config.get_or_create_edge_service } }
      entered.pop
      expect(callers.map { |caller| caller.join(0.02) }).to all(be_nil)
      newer = edge_service
      config.edge_service_provider(->(*) { newer })
      go << true
      expect(callers.map { |caller| caller.join(3)&.value }).to all(be(newer))
      expect(made.size).to eq(2)
      expect(made.last).to have_received(:close).once
      expect(newer).not_to have_received(:close)
      expect(entered).to be_empty
    end

    it "is made only once more if another thread replaces it, though the first is done sooner" do
      begun = Queue.new
      gates = Array.new(2) { Queue.new }
      made = []
      config.edge_service_provider(lambda do |*args|
        made << FeatureHub::Sdk::EdgeService.new(*args)
        own = made.last
        gate = gates[made.size - 1]
        begun << true
        gate&.pop(timeout: 3)
        own
      end)
      first = Thread.new { config.get_or_create_edge_service }
      begun.pop(timeout: 3)
      second = Thread.new { config.force_new_edge_service }
      begun.pop(timeout: 3)
      gates.first << true
      expect(first.join(0.3)).to be_nil
      gates.last << true
      expect([first.value, second.value]).to eq([made.last] * 2)
      expect(made.size).to eq(2)
    end

    it "can be made by another caller if it fails" do
      failing = true
      service = edge_service
      config.edge_service_provider(->(*) { failing ? raise("Fwend") : service })
      expect { config.get_or_create_edge_service }.to raise_error("Fwend")
      failing = false
      expect(Thread.new { config.get_or_create_edge_service }.join(3)&.value).to be(service)
    end
  end

  describe "once the config is closed" do
    { "streaming" => :use_streaming_edge_service, "polling" => :use_polling_edge_service,
      "passive polling" => :use_passive_polling_edge_service }.each do |name, use|
      it "does not come back when #{name}" do
        with_env("FEATUREHUB_CONNECT_INTERVAL" => "5s") { config.public_send(use) }
        context = config.new_context.user_key("orm").build
        wait_until { context.string("shop") == "ling" }
        service = config.get_or_create_edge_service
        config.close

        context.country("isaan").build
        config.init
        config.force_new_edge_service
        service.poll
        sleep(0.1)
        expect(context.string("shop")).to eq("ling")
        expect(opened.size).to eq(1)
      end
    end

    it "is not asked for the features of changed attributes" do
      server_config = FeatureHub::Sdk::FeatureHubConfig.new(edge.url, ["omuco/isaan/ling"])
      server_config.use_polling_edge_service(30)
      context = server_config.new_context.user_key("orm").build
      server_config.close
      expect(context.string("shop")).to eq("ling")
      context.country("isaan").build
      # those held are of the old attributes
      expect(context.string("shop")).to be_nil
      expect(opened.size).to eq(1)
    end

    it "does not use an application's own edge service" do
      own = instance_double(FeatureHub::Sdk::EdgeService, poll: nil, close: nil)
      config.edge_service_provider(->(*) { own })
      context = config.new_context.build
      config.close
      context.build
      expect(own).to have_received(:poll).once
    end

    context "when it was waiting to retry" do
      let(:stream) { ->(_) { [503, {}, ""] } }

      it "does not retry" do
        waiting = Queue.new
        service = config.get_or_create_edge_service
        allow(service).to receive(:end_when_closed).and_wrap_original do |original, client, closed|
          allow(closed).to receive(:wait).and_wrap_original do |wait, *args|
            waiting << true
            wait.call(*args)
          end
          original.call(client, closed)
        end
        with_env("FEATUREHUB_SSE_INITIAL_RETRY_DELAY" => "300ms") { config.init }
        expect(waiting.pop(timeout: 5)).to be(true)
        config.close
        wait_until { Thread.list.none? { |thread| thread.name == "LD/SSEClient" } }
        sleep(0.4)
        expect(opened.size).to eq(1)
      end
    end

    context "when it was still connecting" do
      let(:closed) { Queue.new }
      let(:stream) do
        lambda do |request|
          closed.pop
          request.stream(": hello\n\n")
        end
      end

      it "is dropped" do
        closed
        config.init
        wait_until { opened.size == 1 }
        config.close
        closed << true
        wait_until { dropped.size == 1 }
      end
    end
  end

  it "is closed at once while silent, from a listener too" do
    took = Queue.new
    listener = FeatureHub::Sdk::RawUpdateFeatureListener.new
    allow(listener).to receive(:process_updates) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      config.close
      took << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
    end
    config.register_raw_update_listener(listener)
    config.init
    expect(took.pop(timeout: 3)).to be < 1
    wait_until { dropped.size == 1 && Thread.list.none? { |thread| thread.name == "LD/SSEClient" } }
  end

  it "is the new one, for a context made before a fork" do
    context = config.new_context.build
    wait_until { config.repository.ready? }
    config.force_new_edge_service.poll
    context.build
    wait_until { opened.size == 2 && dropped.size == 1 }
    sleep(0.1)
    expect([opened.size, dropped.size]).to eq([2, 1])
  end

  # featurehub-protocol.yaml transport.replaced_connection.carry_on
  it "cannot be a stream if the user of a server-evaluated key has attributes, which it cannot send" do
    server = FakeEdge.new { [200, {}, "[]"] }
    server_config = FeatureHub::Sdk::FeatureHubConfig.new(server.url, ["omuco/isaan/ling"])
    server_config.use_polling_edge_service(30)
    context = server_config.new_context.user_key("orm").build
    server_config.edge_service_provider(FeatureHub::Sdk::StreamingEdgeService.method(:new))
    expect { server_config.init }.to raise_error(ArgumentError, /use polling/)
    expect([context.string("tofu"), server.requests.size]).to eq([nil, 1])
  ensure
    server_config.close
    server.close
  end

  it "is given the user's attributes if it is an application's own" do
    given = []
    connection = Class.new(FeatureHub::Sdk::EdgeService) do
      define_method(:carry_on) { |header| given << [:carry_on, header] }
      define_method(:context_change) { |header| given << [:context_change, header] }
      define_method(:poll) { given << [:poll] }
    end
    own_config = FeatureHub::Sdk::FeatureHubConfig.new("http://127.0.0.1:1", ["omuco/isaan/ling"])
    own_config.edge_service_provider(connection.method(:new))
    own_config.new_context.user_key("orm").build
    own_config.force_new_edge_service.poll
    expect(given).to eq([[:context_change, "userkey=orm"], [:carry_on, "userkey=orm"], [:poll]])
  ensure
    own_config.close
  end

  # conformance: replaced-connection-carries-on, the run whose first request fails
  %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
    { "a new provider" => ->(config) { config.edge_service_provider(config.edge_service_provider) },
      "force_new_edge_service" => :force_new_edge_service.to_proc }.each do |name, replace|
      it "is not ready if the user's plan changed and its first request fails, with #{use} and #{name}" do
        sent = Queue.new
        server = FakeEdge.new do |request|
          sent << request.headers["x-featurehub"]
          request.headers["x-featurehub"].include?("paid") ? [503, {}, ""] : [200, {}, "[{\"features\": #{features}}]"]
        end
        server_config = FeatureHub::Sdk::FeatureHubConfig.new(server.url, ["omuco/isaan/ling"])
        server_config.public_send(use, 30)
        context = server_config.new_context.user_key("orm").attribute_value("plan", ["free"]).build
        expect([context.string("shop"), server_config.repository.ready?]).to eq(["ling", true])
        replace.call(server_config)
        context.attribute_value("plan", ["paid"]).build
        expect([context.string("shop"), server_config.repository.ready?]).to eq([nil, false])
        expect(Array.new(sent.size) { sent.pop }).to eq(%w[plan=free,userkey=orm plan=paid,userkey=orm])
      ensure
        server_config.close
        server.close
      end
    end
  end

  it "is told of a context made before a fork, though it has not changed" do
    sent = Queue.new
    server = FakeEdge.new do |request|
      sent << request.headers["x-featurehub"]
      [200, {}, "[]"]
    end
    server_config = FeatureHub::Sdk::FeatureHubConfig.new(server.url, ["omuco/isaan/ling"])
    server_config.use_polling_edge_service(30)
    context = server_config.new_context.user_key("orm").build
    server_config.force_new_edge_service.poll
    2.times { context.build }
    expect(Array.new(sent.size) { sent.pop }).to eq(["userkey=orm", "userkey=orm"])
  ensure
    server_config.close
    server.close
  end

  ["", "/", "//"].each do |slashes|
    it "is to /features if the URL ends with #{slashes.inspect}" do
      slashed = FeatureHub::Sdk::FeatureHubConfig.new("#{edge.url}/kwong#{slashes}", [key])
      slashed.init
      expect(opened.pop(timeout: 3)).to eq("/kwong/features/#{key}")
      slashed.feature_updater.update("shop", value: "orm")
      expect(opened.pop(timeout: 3)).to eq("/kwong/features/#{key}/shop")
      slashed.force_new_edge_service
      slashed.use_polling_edge_service(30)
      slashed.force_new_edge_service.poll
      expect(opened.pop(timeout: 3)).to start_with("/kwong/features?apiKey=")
      slashed.close
    end
  end
end
