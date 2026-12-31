# frozen_string_literal: true

require_relative "../../support/environment"
require_relative "../../support/fake_edge"

# A config connected to an HTTP server
RSpec.describe "connecting to FeatureHub" do
  include EnvironmentHelper

  let(:key) { "omuco/isaan/ling*orm" }
  let(:value) { { is: "ling" } }
  let(:status) { { is: 200 } }
  let(:gate) { {} }
  let(:edge) do
    FakeEdge.new do |request|
      if request.target.include?("?apiKey")
        gate[:queue]&.pop
        [status[:is], { "etag" => "\"tofu\"" }, body]
      else
        request.stream("event: features\nid: 1\ndata: #{JSON.generate(features)}\n\n")
        sleep(0.3)
      end
    end
  end
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(edge.url, [key]) }
  let(:requests) { edge.requests }

  after do
    config.close
    edge.close
  end

  def features
    [{ "id" => "1", "key" => "shop", "version" => 1, "type" => "STRING", "value" => value[:is], "l" => false }]
  end

  def body
    JSON.generate([{ "id" => "isaan", "features" => features }])
  end

  def wait_until
    100.times do
      return if yield

      sleep(0.02)
    end
    raise "it did not happen"
  end

  describe "the mode" do
    def edge_class(vars = {})
      with_env(vars) { config.get_or_create_edge_service.class }
    end

    it "streams by default, and polls if the environment says so" do
      expect(edge_class).to eq(FeatureHub::Sdk::StreamingEdgeService)
    end

    { { "FEATUREHUB_CONNECT_TYPE" => "active", "FEATUREHUB_CONNECT_INTERVAL" => "7s" } => ["PollingEdgeService", 7],
      { "FEATUREHUB_CONNECT_TYPE" => "passive", "FEATUREHUB_CONNECT_INTERVAL" => "1m" } =>
        ["PassivePollingEdgeService", 60],
      { "FEATUREHUB_CONNECT_INTERVAL" => "0" } => ["PollingEdgeService", 0],
      { "FEATUREHUB_POLLING_INTERVAL" => "3" } => ["PollingEdgeService", 3] }.each do |vars, (name, interval)|
      it "is #{name} every #{interval} seconds with #{vars}" do
        with_env(vars) do
          service = config.get_or_create_edge_service
          expect(service.class.name).to end_with("::#{name}")
          expect(service.interval).to eq(interval)
        end
      end
    end

    it "ignores the interval when streaming, even one that is not valid" do
      vars = { "FEATUREHUB_CONNECT_TYPE" => "streaming", "FEATUREHUB_CONNECT_INTERVAL" => "3s" }
      expect(edge_class(vars)).to eq(FeatureHub::Sdk::StreamingEdgeService)
    end

    it "needs an interval to poll" do
      with_env("FEATUREHUB_CONNECT_TYPE" => "active") do
        expect { config.init }.to raise_error(ArgumentError, /needs an interval/)
      end
      expect { config.use_passive_polling_edge_service }.to raise_error(ArgumentError, /needs an interval/)
    end

    it "is the one in code, with the interval from the environment if the code has none" do
      with_env("FEATUREHUB_CONNECT_TYPE" => "streaming", "FEATUREHUB_CONNECT_INTERVAL" => "9s") do
        config.use_passive_polling_edge_service
        expect(config.get_or_create_edge_service.interval).to eq(9)
        config.use_polling_edge_service(8)
        expect(config.force_new_edge_service.interval).to eq(8)
        config.use_polling_edge_service
        expect(config.force_new_edge_service.interval).to eq(9)
      end
      with_env("FEATUREHUB_CONNECT_INTERVAL" => "9s") do
        config.use_streaming_edge_service
        expect(config.force_new_edge_service).to be_a(FeatureHub::Sdk::StreamingEdgeService)
      end
    end

    it "keeps accepting any positive interval for polling, but not for passive polling" do
      config.use_polling_edge_service("2")
      expect(config.get_or_create_edge_service.interval).to eq(2)
      expect { config.use_polling_edge_service(-1) }.to raise_error(ArgumentError)
      expect { config.use_passive_polling_edge_service(4) }.to raise_error(ArgumentError)
    end

    it "uses the client-evaluated key if the environment has both" do
      with_env("FEATUREHUB_EDGE_URL" => "http://kwong.example", "FEATUREHUB_CLIENT_API_KEY" => "ling*orm",
               "FEATUREHUB_SERVER_API_KEY" => "chago") do
        expect(FeatureHub::Sdk::FeatureHubConfig.new.api_keys).to eq(["ling*orm"])
      end
    end
  end

  # featurehub-protocol.yaml conformance: server-evaluated-streaming
  describe "a server-evaluated key when streaming" do
    let(:key) { "omuco/isaan/ling" }

    it "refuses a context, however often it is built, and carries on without one" do
      config.init
      wait_until { config.repository.ready? }
      context = config.new_context.user_key("orm")
      2.times { expect { context.build }.to raise_error(ArgumentError, /use polling/) }
      expect(config.repository).to be_ready
      expect(config.new_context.build.string("shop")).to eq("ling")
    end

    it "is refused if streaming is asked for" do
      expect { config.use_streaming_edge_service }.to raise_error(ArgumentError, /server-evaluated/)
      with_env("FEATUREHUB_CONNECT_TYPE" => "streaming") do
        expect { config.init }.to raise_error(ArgumentError, /server-evaluated/)
      end
    end

    it "is sent with the context when polling, whatever its encoding" do
      config.use_polling_edge_service(30)
      config.new_context.user_key("กรณ์นภัส".b).build
      expect(requests.last.headers["x-featurehub"]).to start_with("userkey=%E0%B8%81")
      expect(config.repository).to be_ready
    end
  end

  # same-context-asked-again
  describe "asking for the same context again" do
    let(:key) { "omuco/isaan/ling" }
    let(:contexts) { Array.new(2) { config.new_context.user_key("orm") } }

    { use_polling_edge_service: 0, use_passive_polling_edge_service: 30 }.each do |use, interval|
      it "fetches its features only if that failed before, with #{use}(#{interval})" do
        config.public_send(use, interval)
        status[:is] = 503
        contexts.first.build
        expect(config.repository).not_to be_ready
        status[:is] = 200
        contexts.first.build
        expect([config.repository.ready?, requests.size]).to eq([true, 2])
        contexts.each(&:build)
        expect([config.repository.ready?, requests.size]).to eq([true, 2])
      end
    end

    it "waits for the request that is being made" do
      config.use_polling_edge_service(30)
      queue = gate[:queue] = Queue.new
      contexts
      first = Thread.new { contexts.first.build }
      wait_until { queue.num_waiting == 1 }
      second = Thread.new { contexts.last.build.string("shop") }
      expect(second.join(0.1)).to be_nil
      queue << true
      expect(second.value).to eq("ling")
      first.join
      expect(requests.size).to eq(1)
    end

    # polling-context-change-after-close
    it "makes one request after it is closed, and does not start polling" do
      config.use_polling_edge_service(30)
      service = config.init.get_or_create_edge_service
      service.close
      service.context_change("userkey=orm")
      expect([requests.size, service.active, config.repository.ready?]).to eq([2, false, true])
    end
  end

  describe "one request for a context" do
    let(:key) { "omuco/isaan/ling" }

    def sent
      requests.map { |request| request.headers["x-featurehub"] }
    end

    [0, 30].each do |interval|
      it "is made if its request ends just before one that was about to start, every #{interval} seconds" do
        config.use_polling_edge_service(interval)
        service = config.get_or_create_edge_service
        building = nil
        allow(service).to receive(:get_updates).and_wrap_original do |original|
          # init has decided to make a request
          if building.nil?
            building = Thread.new { config.new_context.user_key("orm").build }
            # it then waits, as this thread is making a request
            wait_until { service.current_context?("userkey=orm") }
          end
          original.call
        end
        config.init
        building.join
        expect(sent).to eq(["userkey=orm"])
        expect(config.repository).to be_ready
      end
    end

    %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
      it "is shared by 20 callers though it fails, until one asks again, with #{use}" do
        config.public_send(use, 30)
        config.init
        status[:is] = 503
        gate[:queue] = Queue.new
        contexts = Array.new(20) { config.new_context.user_key("orm") }
        threads = contexts.map { |context| Thread.new { context.build } }
        wait_until { requests.size == 2 && threads.all?(&:stop?) }
        21.times { gate[:queue] << true }
        threads.each(&:join)
        expect(sent).to eq([nil, "userkey=orm"])

        status[:is] = 200
        contexts.first.build
        expect(sent.size).to eq(3)
        expect(contexts.last.string("shop")).to eq("ling")
      end
    end

    it "is made when starting at the same time, in either order, whether or not it fails" do
      40.times do |i|
        status[:is] = i % 4 < 2 ? 200 : 503
        requests.clear
        other = FeatureHub::Sdk::FeatureHubConfig.new(edge.url, [key])
        other.use_polling_edge_service(i.even? ? 0 : 30)
        context = other.new_context.user_key("orm")
        start = Queue.new
        threads = [-> { other.init }, -> { context.build }].rotate(i / 4).map do |action|
          Thread.new { start.pop && action.call }
        end
        2.times { start << true }
        threads.each(&:join)
        other.close
        expect(sent.count("userkey=orm")).to eq(1)
        expect(sent.count(nil)).to be <= 1
      end
    end

    [200, 503].each do |answer|
      it "is shared by changes made while another was being fetched, for the last of them, with a #{answer}" do
        config.use_polling_edge_service(30)
        config.init
        status[:is] = answer
        gate[:queue] = Queue.new
        context = config.new_context
        threads = %w[isaan bangkok hongkong thailand].map.with_index do |name, i|
          thread = Thread.new { context.country(name).build }
          wait_until { requests.size == 2 && (i.zero? || thread.stop?) }
          sleep(0.01)
          thread
        end
        4.times { gate[:queue] << true }
        threads.each(&:join)
        expect(sent).to eq([nil, "country=isaan", "country=thailand"])
      end
    end

    it "is not shared once the attributes change" do
      config.use_polling_edge_service(30)
      config.init
      status[:is] = 503
      gate[:queue] = Queue.new
      context = config.new_context
      threads = %w[isaan bangkok].map.with_index do |name, i|
        thread = Thread.new { context.country(name).build }
        wait_until { requests.size == 2 && (i.zero? || thread.stop?) }
        thread
      end
      2.times { gate[:queue] << true }
      threads.each(&:join)
      expect(sent).to eq([nil, "country=isaan", "country=bangkok"])
    end
  end

  # polling-zero-interval
  describe "an interval of 0" do
    %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
      it "polls once with #{use}" do
        config.public_send(use, 0)
        config.init
        3.times { config.new_context.user_key("orm").build.string("shop") }
        expect(requests.size).to eq(1)
        expect(config).not_to be_connection_failed
      end
    end

    context "with a server-evaluated key" do
      let(:key) { "omuco/isaan/ling" }

      it "still fetches the features of a new context" do
        config.use_polling_edge_service(0)
        config.init
        config.new_context.user_key("orm").build
        expect(requests.map { |r| r.headers["x-featurehub"] }).to eq([nil, "userkey=orm"])
      end
    end

    it "can be changed while polling" do
      config.use_polling_edge_service(30)
      service = config.init.get_or_create_edge_service
      service.update_interval(0)
      service.poll
      expect([service.active, requests.size]).to eq([false, 1])
      service.update_interval(30)
      expect([service.active, requests.size]).to eq([true, 2])
    end
  end

  describe "passive polling" do
    let(:clock) { { at: 100.0 } }
    let(:service) { config.get_or_create_edge_service }

    before do
      config.use_passive_polling_edge_service(30)
      allow(service).to receive(:now) { clock[:at] }
    end

    # conformance: ready-after-timeout
    it "becomes ready when a feature is asked for, once the interval after a failed first request has passed" do
      status[:is] = 503
      config.init
      status[:is] = 200
      expect([config.value("shop", "tofu"), requests.size]).to eq(["tofu", 1])
      clock[:at] += 30
      expect([config.value("shop", "tofu"), config.repository.ready?, requests.size]).to eq(["ling", true, 2])
    end

    context "with a server-evaluated key" do
      let(:key) { "omuco/isaan/ling" }

      # conformance: passive-asks-again
      it "asks again for a context whose features could not be fetched, once the interval has passed" do
        service
        context = config.new_context.country("isaan").build
        status[:is] = 503
        context.country("bangkok").build
        status[:is] = 200
        value[:is] = "orm"
        # those held are of the old attributes
        expect([context.string("shop"), requests.size]).to eq([nil, 2])
        clock[:at] += 30
        expect([context.string("not held"), requests.size, config.repository.ready?]).to eq([nil, 3, true])
        expect([context.string("shop"), requests.size]).to eq(["orm", 3])
      end
    end

    # conformance: failed-refresh
    it "uses the features held if an application's own edge service cannot refresh them" do
      failing = Class.new(FeatureHub::Sdk::EdgeService) { def refresh_if_stale = raise("Fwend") }
      %w[omuco/isaan/ling*orm omuco/isaan/ling].each do |key|
        logger = double(debug: nil, error: nil)
        own = FeatureHub::Sdk::FeatureHubConfig.new("http://localhost", [key], nil, ->(*args) { failing.new(*args) },
                                                    logger)
        own.init.repository.notify("features", [{ "key" => "shop", "id" => "1", "version" => 1, "type" => "STRING",
                                                  "value" => "ling" }])
        expect([own.value("shop"), own.feature("shop").string, own.new_context.build.string("shop")])
          .to eq(%w[ling ling ling])
        expect(logger).to have_received(:error).with(/unable to refresh the features: Fwend/).exactly(3).times
      end
    end

    # conformance: passive
    it "fetches only when a feature is asked for and the interval has passed" do
      config.init
      context = config.new_context.user_key("orm").build
      value[:is] = "orm"
      clock[:at] += 29
      expect([context.string("shop"), config.feature("shop").string, config.value("shop")]).to eq(%w[ling] * 3)
      expect(requests.size).to eq(1)
      clock[:at] += 1
      expect(context.string("shop")).to eq("orm")
      expect(requests.size).to eq(2)
      clock[:at] += 30
      expect(config.value("shop")).to eq("orm")
      expect(requests.map { |r| r.headers["if-none-match"] }).to eq([nil, "\"tofu\"", "\"tofu\""])
    end

    # conformance: already-running, for an SDK used directly
    it "fetches once more if it is initialised again after the interval, and not before" do
      config.init
      clock[:at] += 29
      2.times { config.init }
      expect(requests.size).to eq(1)
      clock[:at] += 1
      2.times { config.init }
      expect(requests.size).to eq(2)
    end

    it "makes one request if a repository reads a feature while it is being given them" do
      config.init
      read = []
      allow(config.repository).to receive(:notify_for).and_wrap_original do |original, *args, **options|
        read << config.value("shop") if read.size < 5
        original.call(*args, **options)
      end
      value[:is] = "orm"
      clock[:at] += 30
      expect(config.value("shop")).to eq("orm")
      expect([read, requests.size]).to eq([%w[ling], 2])
    end

    it "waits for the interval after a failure too, keeping its features" do
      config.init
      status[:is] = 503
      clock[:at] += 30
      3.times { expect(config.value("shop")).to eq("ling") }
      expect(requests.size).to eq(2)
    end

    it "makes one request when many threads ask at once" do
      Array.new(8) { Thread.new { config.value("shop") } }.each(&:join)
      expect(requests.size).to eq(1)
    end

    it "gives the features held if another request is still being made at the end of the time a poll may take" do
      service.instance_variable_set(:@timeout, 0.2)
      config.init
      clock[:at] += 30
      lock = service.instance_variable_get(:@request_lock)
      locked = Queue.new
      done = Queue.new
      holder = Thread.new { lock.synchronize { (locked << true) && done.pop } }
      locked.pop
      reader = Thread.new { config.value("shop") }
      expect(reader.join(3)&.value).to eq("ling")
    ensure
      done << true
      [holder, reader].each(&:join)
    end

    it "stops for good when the key is rejected, or it is closed" do
      status[:is] = 401
      config.init
      status[:is] = 200
      clock[:at] += 60
      config.value("shop")
      expect(requests.size).to eq(1)
      expect(config.force_new_edge_service.tap(&:poll).tap(&:close).tap(&:poll).active).to be(false)
      expect(requests.size).to eq(2)
    end

    context "with a server-evaluated key" do
      let(:key) { "omuco/isaan/ling" }

      it "fetches at once for a new context, and only then" do
        context = config.new_context.country("isaan").build
        context.country("bangkok").build.build
        expect(requests.map { |r| r.headers["x-featurehub"] }).to eq(%w[country=isaan country=bangkok])
        expect(requests.map { |r| r.headers["if-none-match"] }).to eq([nil, nil])
      end
    end
  end

  # extra-headers-precedence
  describe "extra headers" do
    before do
      config.extra_headers = { "X-Gateway" => "chago", "If-None-Match" => "juad", "LAST-EVENT-ID": "juad",
                               "x-FeatureHub" => "userkey=juad" }
    end

    it "are sent with every poll, without replacing the SDK's own" do
      config.use_polling_edge_service(30)
      config.init
      config.get_or_create_edge_service.send(:get_updates)
      expect(requests.map { |r| r.headers["x-gateway"] }).to eq(%w[chago chago])
      expect(requests.map { |r| r.headers["if-none-match"] }).to eq([nil, "\"tofu\""])
      expect(requests.flat_map { |r| r.headers.keys }).not_to include("x-featurehub", "last-event-id")
    end

    it "are sent with every stream, without replacing the SDK's own" do
      with_env("FEATUREHUB_SSE_INITIAL_RETRY_DELAY" => "100ms", "FEATUREHUB_SSE_MAX_RETRY_DELAY" => "100ms") do
        config.init
      end
      client = config.get_or_create_edge_service.sse_client
      expect(client.instance_variable_get(:@backoff)).to be_a(FeatureHub::Sdk::Impl::SseBackoff)
      wait_until { requests.size >= 2 }
      expect(requests.first(2).map { |r| r.headers["x-gateway"] }).to eq(%w[chago chago])
      expect(requests.first(2).map { |r| r.headers["last-event-id"] }).to eq([nil, "1"])
      expect(requests.flat_map { |r| r.headers.keys }).not_to include("x-featurehub", "if-none-match")
    end
  end

  # connection-events, permanent-failure, edge-stale
  describe "connection events" do
    let(:events) { [] }

    before { config.use_polling_edge_service(30) }

    it "tells listeners once that the key was rejected, after the repository is no longer ready" do
      config.add_connection_listener { raise "Fwend" }
      config.add_connection_listener { |event| events << [event, config.repository.ready?] }
      status[:is] = 403
      config.init
      config.repository.notify("failure", nil)
      expect(events).to eq([[:connection_failed, false]])
      expect([config.connection_failed?, config.environment_stale?]).to eq([true, false])
    end

    it "tells listeners that the environment is stale, once its features are there" do
      config.add_connection_listener { |event| events << [event, config.value("shop")] }
      status[:is] = 236
      config.init
      config.repository.mark_environment_stale
      expect(events).to eq([[:environment_stale, "ling"]])
      expect([config.connection_failed?, config.environment_stale?]).to eq([false, true])
    end

    it "has stopped by the time it tells listeners" do
      config.use_passive_polling_edge_service(30)
      config.add_connection_listener { events << Thread.new { config.value("shop", "tofu") }.value }
      status[:is] = 401
      Thread.new { config.init }.join(5)
      expect([events, requests.size]).to eq([["tofu"], 1])
    end

    it "ignores the rejection of a connection that has been closed" do
      service = config.init.get_or_create_edge_service
      status[:is] = 401
      service.close
      service.send(:get_updates)
      expect([config.connection_failed?, config.repository.ready?]).to eq([false, true])
    end

    it "ignores a rejection that is only reported once there is another connection" do
      service = config.init.get_or_create_edge_service
      status[:is] = 401
      allow(service).to receive(:stop_for).and_wrap_original do |original, *args, &block|
        original.call(*args, &block).tap { config.force_new_edge_service }
      end
      service.send(:get_updates)
      expect([config.connection_failed?, config.repository.ready?]).to eq([false, true])
    end

    it "ignores what a stream says once there is another connection" do
      config.use_streaming_edge_service
      retired = config.get_or_create_edge_service
      config.force_new_edge_service
      retired.send(:process_error, SSE::Errors::HTTPStatusError.new(401, "Fwend"))
      retired.send(:process_event, SSE::StreamEvent.new(:config, '{"edge.stale":true}'))
      retired.send(:process_event, SSE::StreamEvent.new(:features, JSON.generate([features[0].merge("key" => "juad")])))
      expect([config.connection_failed?, config.environment_stale?]).to eq([false, false])
      expect(config.repository.feature("juad")).not_to be_exists
    end

    it "tells a late listener at once, a failure first" do
      config.repository.mark_environment_stale
      config.repository.notify(:failed, nil)
      config.add_connection_listener(events.method(:push))
      expect(events).to eq(%i[connection_failed environment_stale])
    end

    it "starts again with a new connection" do
      config.add_connection_listener(events.method(:push))
      status[:is] = 401
      config.init
      status[:is] = 200
      config.force_new_edge_service.poll
      expect(config).not_to be_connection_failed
      status[:is] = 401
      config.force_new_edge_service.poll
      expect(events).to eq(%i[connection_failed connection_failed])
    end

    it "is told by a stream" do
      config.use_streaming_edge_service
      config.add_connection_listener(events.method(:push))
      config.get_or_create_edge_service.send(:process_config, { "edge.stale" => true })
      expect(events).to eq([:environment_stale])
    end

    it "is told by a stream that has already stopped" do
      config.use_streaming_edge_service
      service = config.get_or_create_edge_service
      config.add_connection_listener { events << service.stopped }
      service.send(:process_error, SSE::Errors::HTTPStatusError.new(401, "Fwend"))
      expect(events).to eq([true])
    end

    it "can be asked about after the config is closed" do
      config.close
      expect([config.connection_failed?, config.environment_stale?]).to eq([false, false])
    end
  end
end
