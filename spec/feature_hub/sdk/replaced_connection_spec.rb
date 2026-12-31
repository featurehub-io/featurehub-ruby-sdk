# frozen_string_literal: true

require "json"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml transport.replaced_connection.starts_afresh, conformance: replaced-connection-starts-afresh.
# There is one user, whose plan changes.
RSpec.describe "a connection that replaces one that has stopped for good" do
  let(:status) { { is: 200 } }
  let(:value) { { is: "ling" } }
  let(:version) { { is: 5 } }
  let(:edge) do
    FakeEdge.new do |request|
      plan = request.headers["x-featurehub"]
      feature = { id: "1", key: "shop", version: version[:is], type: "STRING", value: "#{value[:is]} #{plan}",
                  l: false }
      [status[:is], {}, JSON.generate([{ features: [feature] }])]
    end
  end
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(edge.url, ["omuco/isaan/ling"]) }
  let(:context) { config.new_context.attribute_value("plan", "free") }
  let(:told) { [] }

  after do
    config.close
    edge.close
  end

  def sent
    edge.requests.map { |request| request.headers["x-featurehub"] }
  end

  def flags
    [config.connection_failed?, config.environment_stale?]
  end

  ways = { "force_new_edge_service" => ->(config, _) { config.force_new_edge_service.poll },
           "another provider" => lambda do |config, _|
             provider = config.edge_service_provider
             config.edge_service_provider(->(*args) { provider.call(*args) })
             config.init
           end,
           "another mode" => lambda do |config, mode|
             other = %i[use_polling_edge_service use_passive_polling_edge_service] - [mode]
             config.public_send(other.first, 30)
             config.force_new_edge_service.poll
           end }

  %i[use_polling_edge_service use_passive_polling_edge_service].product(ways.to_a).each do |mode, (name, replace)|
    describe "by #{name}, with #{mode}" do
      before do
        config.public_send(mode, 30)
        2.times { |i| config.add_connection_listener { |event| told << [i, event] } }
      end

      { 403 => :connection_failed, 236 => :environment_stale }.each do |code, event|
        it "is not stopped by its #{code}, and is told of again if it stops too" do
          context.build
          status[:is] = code
          config.force_new_edge_service.poll
          expect(flags).to eq([code == 403, code == 236])
          during = nil
          allow(config.repository).to receive(:new_connection).and_wrap_original do |original, *args, &block|
            original.call(*args, &block).tap { during = [flags, config.repository.value("shop")] }
          end
          status[:is] = 200
          value[:is] = "orm"
          replace.call(config, mode)
          expect(during).to eq([[false, false], "ling plan=free"])
          expect([flags, config.repository.ready?,
                  context.string("shop")]).to eq([[false, false], true, "orm plan=free"])
          before = sent.size
          expect(context.attribute_value("plan", "paid").build.string("shop")).to eq("orm plan=paid")
          expect(sent.drop(before)).to eq(["plan=paid"])
          expect(told).to eq([[0, event], [1, event]])

          status[:is] = code
          replace.call(config, mode)
          expect(flags).to eq([code == 403, code == 236])
          expect(told).to eq([[0, event], [1, event]] * 2)
        end
      end

      it "first asks for the plan that was changed while there was none" do
        context.build
        status[:is] = 403
        config.force_new_edge_service.poll
        context.attribute_value("plan", "paid").build
        status[:is] = 200
        # another plan's features are used even if their versions are lower
        version[:is] = 2
        before = sent.size
        replace.call(config, mode)
        expect(context.string("shop")).to eq("ling plan=paid")
        expect(sent.drop(before)).to eq(["plan=paid"])
      end

      it "becomes ready if the first was rejected before there were any features" do
        status[:is] = 403
        context.build
        expect([config.connection_failed?, config.repository.ready?]).to eq([true, false])
        status[:is] = 200
        replace.call(config, mode)
        expect([config.connection_failed?, config.repository.ready?]).to eq([false, true])
      end
    end
  end

  it "changes nothing if it cannot be made, and an application can still make one" do
    config.use_polling_edge_service(30)
    context.build
    status[:is] = 403
    provider = config.edge_service_provider
    config.add_connection_listener do |event|
      told << [0, event]
      config.edge_service_provider(->(*) { raise ArgumentError, "Fwend" })
      config.init
    rescue ArgumentError
      told << :not_made
    end
    config.add_connection_listener { |event| told << [1, event] }
    config.force_new_edge_service.poll
    expect(told).to eq([[0, :connection_failed], :not_made, [1, :connection_failed]])
    expect(config.connection_failed?).to be(true)

    status[:is] = 200
    config.edge_service_provider(provider)
    config.init
    expect([flags, config.repository.ready?]).to eq([[false, false], true])
  end

  describe "when a listener starts to make it in another thread" do
    let(:making) { Queue.new }
    let(:result) { Queue.new }

    before do
      config.use_polling_edge_service(30)
      context.build
      status[:is] = 403
      thread = nil
      config.add_connection_listener do |event|
        told << [0, event]
        next if thread

        config.edge_service_provider(lambda { |*|
          making << true
          result.pop.call
        })
        thread = Thread.new { suppress { config.init } }
        making.pop
      end
      config.add_connection_listener { |event| told << [1, event] }
      config.force_new_edge_service.poll
      # one that is added meanwhile
      config.add_connection_listener { |event| told << [2, event] }
      @told_before = told.dup
      @thread = thread
    end

    def suppress
      yield
    rescue ArgumentError
      nil
    end

    it "tells the others after all if it cannot be made" do
      result << -> { raise ArgumentError, "Fwend" }
      @thread.join
      expect(@told_before).to eq([[0, :connection_failed]])
      expect(told).to contain_exactly(*[0, 1, 2].map { |i| [i, :connection_failed] })
      expect(config).to be_connection_failed
    end

    it "does not tell them if it is made" do
      edge_service = FeatureHub::Sdk::EdgeService.new(config.repository, config.api_keys, edge.url)
      result << -> { edge_service }
      @thread.join
      expect(told).to eq([[0, :connection_failed]])
      expect(config).not_to be_connection_failed
    end
  end

  it "is not taken for one that failed and could not be made" do
    repository = FeatureHub::Sdk::FeatureHubRepository.new
    repository.add_connection_listener do |event|
      told << [0, event]
      repository.connection_not_made
      repository.new_connection
    end
    repository.add_connection_listener { |event| told << [1, event] }
    repository.new_connection
    repository.notify("failed", nil)
    expect(told).to eq([[0, :connection_failed]])
  end

  it "has failed if it says so while it is being made" do
    config.use_polling_edge_service(30)
    context.build
    config.edge_service_provider(lambda do |repository, *args|
      repository.notify("failed", nil)
      FeatureHub::Sdk::EdgeService.new(repository, *args)
    end)
    config.init
    expect([flags, config.repository.ready?]).to eq([[true, false], false])
  end

  it "is replaced again by a listener that is told it failed while it was being made" do
    config.use_polling_edge_service(30)
    context.build
    polling = config.edge_service_provider
    config.add_connection_listener { config.edge_service_provider(polling) }
    config.edge_service_provider(lambda do |repository, *args|
      repository.notify("failed", nil)
      FeatureHub::Sdk::EdgeService.new(repository, *args)
    end)
    value[:is] = "orm"
    config.init
    expect(config.get_or_create_edge_service).to be_a(FeatureHub::Sdk::PollingEdgeService)
    expect([flags, context.string("shop")]).to eq([[false, false], "orm plan=free"])
    expect(context.attribute_value("plan", "paid").build.string("shop")).to eq("orm plan=paid")
  end

  %i[use_polling_edge_service use_passive_polling_edge_service].each do |mode|
    [true, false].each do |had_features|
      it "has the plan's features if it changed and changed back meanwhile, with #{mode} and " \
         "#{had_features ? "some" : "no"} features before" do
        config.public_send(mode, 30)
        context.build if had_features
        status[:is] = 403
        had_features ? config.force_new_edge_service.poll : context.build
        %w[paid free].each { |plan| context.attribute_value("plan", plan).build }
        status[:is] = 200
        value[:is] = "orm"
        version[:is] = 2
        config.force_new_edge_service.poll
        expect([flags, config.repository.ready?]).to eq([[false, false], true])
        expect([context.string("shop"), sent.last]).to eq(["orm plan=free", "plan=free"])
      end
    end
  end

  # featurehub-protocol.yaml repository.connection_events.no_locks, conformance: listeners-still-true
  describe "when a listener waits for another thread" do
    let(:read) { [] }

    # What the listener is told first, with everything it starts, has to end well before a request's time limit
    def listen(&work)
      config.add_connection_listener do |event|
        told << event
        next if told.size > 1

        thread = Thread.new(&work)
        read << (thread.join(3) ? :done : :hung)
        thread.kill
      end
    end

    def run(&block)
      thread = Thread.new(&block)
      expect(thread.join(6)).to be(thread)
    end

    works = { "replaces it, changes the plan and reads a flag" => true, "changes the plan and reads a flag" => false }
    works.each do |name, replaces|
      %i[use_polling_edge_service use_passive_polling_edge_service].each do |mode|
        it "that #{name}, after it was made, with #{mode}" do
          config.public_send(mode, 30)
          context.build
          listen do
            status[:is] = 200
            config.force_new_edge_service.poll if replaces
            context.attribute_value("plan", "paid").build
            read << context.string("shop")
          end
          status[:is] = 403
          run { config.force_new_edge_service.poll }
          expect(read).to eq([replaces ? "ling plan=paid" : nil, :done])
          expect(config.connection_failed?).to be(!replaces)
        end

        it "that #{name}, while it was being made, with #{mode}" do
          config.public_send(mode, 30)
          context.build
          polling = config.edge_service_provider
          failed = nil
          listen do
            if replaces
              config.edge_service_provider(polling)
              config.init
            end
            context.attribute_value("plan", "paid").build
            read << context.string("shop")
          end
          config.edge_service_provider(lambda do |repository, *args|
            failed = polling.call(repository, *args)
            allow(failed).to receive(:close).and_call_original
            repository.notify("failed", nil)
            failed
          end)
          run { config.init }
          expect(read).to eq([replaces ? "ling plan=paid" : nil, :done])
          expect(sent.last).to eq("plan=paid")
          expect(config.connection_failed?).to be(!replaces)
          next unless replaces

          expect(config.get_or_create_edge_service).not_to be(failed)
          expect(failed).to have_received(:close)
          # nothing it says now is taken to be the newer one's
          failed.send(:notify_failed, "failed", "polling")
          expect([flags, config.repository.ready?, context.string("shop")])
            .to eq([[false, false], true, "ling plan=paid"])
        end
      end
    end
  end

  # repository.connection_events.no_locks: nothing is left waiting for a listener
  describe "while a listener is still being told that the last one stopped" do
    let(:entered) { Queue.new }
    let(:leave) { Queue.new }

    before do
      config.add_connection_listener do
        entered << true
        leave.pop(timeout: 5)
      end
    end

    after { leave << true }

    def ends_soon(&block)
      thread = Thread.new(&block)
      expect(thread.join(1)).to be(thread)
    ensure
      thread.kill
    end

    { use_polling_edge_service: 30, use_passive_polling_edge_service: 30 }.each do |mode, interval|
      [403, 236].each do |code|
        describe "with #{mode} and a #{code}" do
          before { config.public_send(mode, interval) }

          it "does not hold up connecting, building the context, reading a flag, or closing" do
            context.build
            status[:is] = code
            asking = Thread.new { config.force_new_edge_service.poll }
            entered.pop(timeout: 3)
            [-> { config.init }, -> { context.build }, -> { context.attribute_value("plan", "paid").build },
             -> { context.string("shop") }, -> { config.close_edge }].each { |work| ends_soon(&work) }
            leave << true
            asking.join(3)
          end

          it "does not hold up whoever built the context, or was already waiting to connect" do
            gate = Queue.new
            allow(FeatureHub::Sdk::EdgeUrl).to receive(:parse_json).and_call_original
            config.init if mode == :use_polling_edge_service
            status[:is] = code
            before = sent.size
            service = config.get_or_create_edge_service
            allow(service).to receive(:stop_for).and_wrap_original do |original, *args, &block|
              gate.pop(timeout: 3)
              original.call(*args, &block)
            end
            building = Thread.new { context.build }
            50.times { sent.size > before ? break : sleep(0.02) }
            connecting = Thread.new { service.poll }
            sleep(0.05)
            gate << true
            entered.pop(timeout: 3)
            expect([building.join(1), connecting.join(1)]).to eq([building, connecting])
            expect(flags).to eq([code == 403, code == 236])
          end
        end
      end
    end
  end

  # conformance: replaced-while-being-made
  [true, false].each do |same|
    it "closes the older one, if that failed while it was being made, #{same ? "unless" : "as"} it is " \
       "#{same ? "the same" : "another"} object" do
      config.use_polling_edge_service(30)
      context.build
      own = Class.new(FeatureHub::Sdk::EdgeService) do
        attr_accessor :calls

        def poll = calls << :poll

        def close = calls << :close

        def carry_on(header) = calls << header
      end
      made = []
      config.add_connection_listener { config.force_new_edge_service if made.size == 1 }
      config.edge_service_provider(lambda do |repository, *args|
        service = same && made.first ? made.first : own.new(repository, *args).tap { |s| s.calls = [] }
        made << service
        repository.notify("failed", nil) if made.size == 1
        service
      end)
      config.init
      expect(made.size).to eq(2)
      expect(made.last.calls).to eq(same ? ["plan=free", "plan=free", :poll] : ["plan=free", :poll])
      expect(made.first.calls).to eq(["plan=free", :close]) unless same
      expect(config.get_or_create_edge_service).to be(made.last)
      expect(config).not_to be_connection_failed
    end
  end

  it "is closed, if the config is closed while it is being made" do
    service = FeatureHub::Sdk::EdgeService.new(config.repository, config.api_keys, edge.url)
    allow(service).to receive(:close)
    config.edge_service_provider(lambda do |*|
      config.close_edge
      service
    end)
    expect(config.get_or_create_edge_service).to be_nil
    expect(service).to have_received(:close).once
  end

  it "leaves the features it brought, but not ready, if it then cannot be made" do
    config.use_polling_edge_service(30)
    context.build
    status[:is] = 403
    config.force_new_edge_service.poll
    config.edge_service_provider(lambda do |repository, *|
      feature = { "id" => "1", "key" => "shop", "version" => 9, "type" => "STRING", "value" => "tofu" }
      repository.notify("features", [feature], "own")
      raise ArgumentError, "Fwend"
    end)
    expect { config.init }.to raise_error(ArgumentError)
    expect([flags, config.repository.ready?]).to eq([[true, false], false])
    expect(config.repository.value("shop")).to eq("tofu")
  end

  # polling_transport.context_changed.same_context, for an application's own
  { "it has answered" => [["plan=free"], false], "it has failed" => [["plan=free"], true],
    "it has not answered" => [%w[plan=free plan=free], nil] }.each do |state, (expected, fails)|
    it "is #{fails.nil? ? "" : "not "}told the same context again by build once #{state}" do
      config.use_polling_edge_service(30)
      context.build
      given = []
      own = Class.new(FeatureHub::Sdk::EdgeService) do
        define_method(:carry_on) { |header| given << header }
        define_method(:context_change) { |header| given << header }
      end
      config.edge_service_provider(->(*args) { own.new(*args) })
      config.init
      feature = { "id" => "1", "key" => "shop", "version" => 9, "type" => "STRING", "value" => "tofu" }
      config.repository.receiver_for("plan=free").notify("features", [feature], "own") if fails == false
      config.repository.notify("failed", nil) if fails
      2.times { context.build }
      expect(given).to eq(expected)
      expect(context.string("shop")).to eq("tofu") if fails == false
      %w[paid free].each { |plan| context.attribute_value("plan", plan).build }
      expect(given.last(2)).to eq(%w[plan=paid plan=free])
    end
  end

  # conformance: transport-context-again
  [false, true].each do |replaced|
    it "is told the same context at the next build if it raised an error#{" and had replaced another" if replaced}" do
      told = []
      own = Class.new(FeatureHub::Sdk::EdgeService) do
        define_method(:context_change) do |header|
          told << header
          raise ArgumentError, "Fwend" if told.size == 1
        end
      end
      if replaced
        config.use_polling_edge_service(30)
        context.build
      end
      config.edge_service_provider(->(*args) { own.new(*args) })
      expect { context.build }.to raise_error(ArgumentError)
      expect(told).to eq(["plan=free"])
      2.times { context.build }
      expect(told).to eq(["plan=free"] * 2)
      context.attribute_value("plan", "paid").build
      expect(told.last).to eq("plan=paid")
    end
  end

  it "is told the plan again if the first attempt to make it failed" do
    config.use_polling_edge_service(30)
    context.build
    own = Class.new(FeatureHub::Sdk::EdgeService) { define_method(:carry_on) { |header| @api_keys << header } }
    keys = []
    attempts = 0
    config.edge_service_provider(lambda do |repository, _, *rest|
      raise ArgumentError, "Fwend" if (attempts += 1) == 1

      own.new(repository, keys, *rest)
    end)
    expect { config.init }.to raise_error(ArgumentError)
    config.init
    expect(keys).to eq(["plan=free"])
  end

  describe "with a provider that returns nothing" do
    let(:asked) { [] }

    before do
      config.edge_service_provider(lambda { |*|
        asked << true
        raise "it was asked again" if asked.size > 1

        nil
      })
    end

    it "asks it once, and says so" do
      expect { config.init }.to raise_error(ArgumentError, /returned nothing/)
      expect(asked.size).to eq(1)
    end

    it "asks it once for a new context too" do
      expect { config.new_context }.to raise_error(ArgumentError, /returned nothing/)
      expect(asked.size).to eq(1)
    end

    it "says what happened to the last one still" do
      config.repository.notify("failed", nil)
      expect { config.init }.to raise_error(ArgumentError)
      expect(config).to be_connection_failed
    end
  end

  it "can be closed while it is being made, in read-only mode" do
    config = FeatureHub::Sdk::FeatureHubConfig.read_only("omuco/isaan/ling*orm")
    config.add_read_only_store(Object.new)
    allow(config).to receive(:create_null_provider).and_wrap_original do |original, *args|
      original.call(*args).tap { config.close_edge }
    end
    config.init
    expect([config.connection_failed?, config.environment_stale?]).to eq([false, false])
  end

  # An application's own provider can return the same object each time
  describe "with the application's own edge service, the same one each time" do
    let(:own) do
      Class.new(FeatureHub::Sdk::EdgeService) do
        attr_accessor :shop, :header

        def poll
          feature = { "id" => "1", "key" => "shop", "version" => 1, "type" => "STRING", "value" => shop }
          shop ? notify_features("features", [feature], "own", header.to_s) : notify_failed("failed", "own")
        end

        def context_change(new_header)
          self.header = new_header
          poll
        end

        def carry_on(new_header) = self.header = new_header
      end
    end

    %w[omuco/isaan/ling omuco/isaan/ling*orm].each do |key|
      it "uses its features when it replaces itself, with #{key.include?("*") ? "client" : "server"} evaluation" do
        service = nil
        config = FeatureHub::Sdk::FeatureHubConfig.new(edge.url, [key], nil, lambda { |*args|
          service ||= own.new(*args)
        })
        config.get_or_create_edge_service.shop = "char-siu"
        context = config.new_context.attribute_value("plan", "free").build
        config.init
        expect(context.string("shop")).to eq("char-siu")

        service.shop = nil
        service.poll
        expect(config).to be_connection_failed

        service.shop = "tofu"
        service.header = "" if key.include?("*")
        expect(config.force_new_edge_service).to be(service)
        service.poll
        expect([config.connection_failed?, config.repository.ready?,
                context.string("shop")]).to eq([false, true, "tofu"])
      ensure
        config&.close
      end
    end
  end

  it "is given the plan that was being changed as it was made" do
    config.use_polling_edge_service(30)
    context.build
    replaced = false
    # after the change began, and before anyone else could know of it
    allow(context).to receive(:check_user).and_wrap_original do |original|
      original.call
      config.force_new_edge_service unless replaced
      replaced = true
    end
    expect(context.attribute_value("plan", "paid").build.string("shop")).to eq("ling plan=paid")
    expect([config.repository.ready?, sent.last]).to eq([true, "plan=paid"])
  end

  describe "when a change of plan was put off" do
    let(:service) { config.get_or_create_edge_service }

    before do
      config.use_polling_edge_service(30)
      context.build
    end

    # Puts it off as if the repository were still being given features
    def put_off(plan)
      deferred = nil
      allow(service).to receive(:enter_context_lock).and_return(false)
      allow(service).to receive(:change_later).and_wrap_original do |original, *args|
        deferred = -> { original.call(*args) }
      end
      context.attribute_value("plan", plan).build
      wait_until { deferred }
      allow(service).to receive(:enter_context_lock).and_call_original
      deferred
    end

    def wait_until
      100.times { yield ? break : sleep(0.01) }
    end

    it "is made" do
      put_off("paid").call
      expect(context.string("shop")).to eq("ling plan=paid")
    end

    it "is not made once there has been another" do
      deferred = put_off("paid")
      context.attribute_value("plan", "trial").build
      deferred.call
      expect([context.string("shop"), config.repository.ready?]).to eq(["ling plan=trial", true])
      expect(sent).to eq(["plan=free", "plan=trial"])
    end

    it "is not made by a connection that has been replaced" do
      deferred = put_off("paid")
      config.force_new_edge_service
      context.attribute_value("plan", "trial").build
      deferred.call
      expect([context.string("shop"), config.repository.ready?]).to eq(["ling plan=trial", true])
    end
  end

  # as the README describes
  it "uses the features of the application's own edge service, without the user's context being built again" do
    own = Class.new(FeatureHub::Sdk::EdgeService) do
      def poll = fetch(@header.to_s)

      def context_change(header) = fetch(header)

      def carry_on(header) = @header = header

      def fetch(header)
        feature = { "id" => "1", "key" => "shop", "version" => 1, "type" => "STRING", "value" => "tofu #{header}" }
        repository.receiver_for(header).notify("features", [feature], "own")
      end
    end
    config.edge_service_provider(->(*args) { own.new(*args) })
    context.build
    expect(context.string("shop")).to eq("tofu plan=free")
    expect(config.force_new_edge_service.poll).to be(true)
    expect([config.repository.ready?, context.string("shop")]).to eq([true, "tofu plan=free"])
    config.edge_service_provider(->(*args) { own.new(*args) })
    expect(config.get_or_create_edge_service.poll).to be(true)
    expect(context.attribute_value("plan", "paid").build.string("shop")).to eq("tofu plan=paid")
  end

  it "changes nothing if the first was only closed" do
    config.use_polling_edge_service(30)
    status[:is] = 403
    context.build
    repository = config.repository
    config.close_edge
    expect(repository).to be_connection_failed
  end
end
