# frozen_string_literal: true

require "json"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml providers.context_change.single_context: with a server-evaluated key there is one
# user and one context. When the user's own attributes change, the features held for the old ones are not given.
RSpec.describe "the features of a server-evaluated context" do
  let(:answer) { { status: 200 } }
  let(:edge) do
    FakeEdge.new do |request|
      header = request.headers["x-featurehub"]
      answer[:gate]&.pop
      [answer[:status], {}, JSON.generate([{ features: [feature("for #{header || "nobody"}")] }])]
    end
  end
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(edge.url, ["omuco/isaan/ling"]) }
  let(:context) { config.new_context.country("isaan") }

  after do
    config.close
    edge.close
  end

  def feature(value)
    { id: "1", key: "shop", version: 1, type: "STRING", value: value, l: false }
  end

  def wait_until
    100.times do
      return if yield

      sleep(0.02)
    end
    raise "it did not happen"
  end

  # A queue that is given something whenever a thread is about to ask whether the features are stale, or is asking
  def watch_reads(service)
    Queue.new.tap do |asking|
      service.define_singleton_method(:refresh_if_stale) do
        asking << true
        super()
      end
      service.define_singleton_method(:enter_request_lock) do
        asking << true
        super()
      end
    end
  end

  # conformance: passive-read-as-a-request-ends
  [0, 30].each do |interval|
    it "are fetched once for each plan while flags are read without a pause, polling passively every #{interval}s" do
      config.use_passive_polling_edge_service(interval)
      own = config.new_context
      asking = watch_reads(config.get_or_create_edge_service)
      # each request ends while a flag is being read
      answer[:gate] = Class.new { define_method(:pop) { asking.pop } }.new
      reading = true
      reads = Array.new(8, 0)
      # a moment's rest, or they leave no time for the requests
      readers = Array.new(8) do |i|
        Thread.new { [own.string("shop"), reads[i] += 1, sleep(0.0002)] while reading }
      end
      %w[free paid free paid].each do |plan|
        asking.clear
        own.attribute_value("plan", plan).build
        before = reads.dup
        # each has read a flag from start to end since
        wait_until { reads.zip(before).all? { |now, was| now > was + 1 } }
      end
      reading = false
      readers.each(&:join)
      expect(edge.requests.map { |request| request.headers["x-featurehub"] })
        .to eq(%w[plan=free plan=paid plan=free plan=paid])
    ensure
      reading = false
    end
  end

  # conformance: already-running, for an SDK used directly
  describe "with passive polling, once the interval has passed" do
    before do
      config.use_passive_polling_edge_service(30)
      context.build
      service = config.get_or_create_edge_service
      service.instance_variable_set(:@requested_at, service.instance_variable_get(:@requested_at) - 31)
    end

    def sent
      edge.requests.map { |request| request.headers["x-featurehub"] }
    end

    it "are fetched by one request when the attributes change and a feature is read" do
      expect(context.country("bangkok").build.string("shop")).to eq("for country=bangkok")
      expect(sent).to eq(%w[country=isaan country=bangkok])
    end

    it "are fetched by one request, with the current attributes, on a new connection" do
      config.force_new_edge_service.poll
      expect(context.string("shop")).to eq("for country=isaan")
      expect(sent).to eq(%w[country=isaan country=isaan])
    end
  end

  %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
    describe "with #{use}" do
      before do
        config.public_send(use, 30)
        context.build
      end

      # conformance: direct-context-change
      it "are not given once the attributes change, until those of the new ones arrive, for which build waits" do
        answer[:gate] = Queue.new
        building = Thread.new { context.country("bangkok").build }
        wait_until { edge.requests.size == 2 }
        expect(context.string("shop")).to be_nil
        expect(config.repository).not_to be_ready
        expect(building.join(0.1)).to be_nil
        answer[:gate] << true
        expect(building.join(5)).to be(building)
        expect(config.repository).to be_ready
        expect(context.string("shop")).to eq("for country=bangkok")
      ensure
        answer[:gate] << true
        building.join(5)
      end

      [503, 403].each do |status|
        it "are not given if the request for the new attributes failed with a #{status}" do
          answer[:status] = status
          context.country("bangkok").build
          read = context.feature("shop")
          aggregate_failures do
            expect([read.exists?, read.set?, read.value, read.version]).to eq([false, false, nil, -1])
            expect(read).to be_phantom
            expect(context.exists?("shop")).to be(false)
          end
        end
      end

      it "are fetched again when the last attribute is removed" do
        expect(context.clear.build.string("shop")).to eq("for nobody")
        expect(context.country("isaan").build.string("shop")).to eq("for country=isaan")
      end

      it "are not given through a feature that was read before" do
        answer[:status] = 503
        read = context.feature("shop")
        expect(read.string).to eq("for country=isaan")
        context.country("bangkok").build
        expect(read.string).to be_nil
      end

      it "are given across a new connection, and after it is closed, only while the attributes are the same" do
        answer[:status] = 503
        config.force_new_edge_service
        expect(context.string("shop")).to eq("for country=isaan")
        config.close
        expect(context.string("shop")).to eq("for country=isaan")
        expect(context.country("bangkok").build.string("shop")).to be_nil
      end

      it "do not stop an override" do
        override = Class.new(FeatureHub::Sdk::ValueInterceptor) do
          def intercepted_value(*)
            [true, "tofu"]
          end
        end
        config.register_interceptor(override.new)
        answer[:status] = 503
        expect(context.country("bangkok").build.string("shop")).to eq("tofu")
      end
    end
  end

  it "are never those of the old attributes, while they change" do
    config.use_polling_edge_service(30)
    wrong = Array.new(40) do |i|
      name = i.even? ? "bangkok" : "isaan"
      read = context.country(name).build.string("shop")
      [name, read] unless read == "for country=#{name}"
    end
    expect(wrong.compact).to eq([])
  end

  describe "read while they are being replaced" do
    let(:repository) { config.repository }
    let(:edge_service) { Class.new(FeatureHub::Sdk::EdgeService) }

    before { config.edge_service_provider(edge_service.method(:new)) }

    def replace(country, version: 1)
      repository.load_for("country=#{country}") do
        repository.notify("features", [JSON.parse(JSON.generate(feature(country).merge(version: version)))])
        yield if block_given?
      end
    end

    # Runs the block once, when the held feature's state has been taken but nothing has been done with it
    def after_reading
      done = false
      allow(repository.feature("shop")).to receive(:internal_feature_state).and_wrap_original do |original|
        original.call.tap do
          next if done

          done = true
          yield
        end
      end
    end

    it "are never the old ones, if the new arrive just after those were found to be the old attributes'" do
      context.build
      replace("isaan")
      context.country("bangkok").build
      found = []
      allow(repository).to receive(:loaded_for?).and_wrap_original do |original, header|
        original.call(header).tap do |loaded|
          found << loaded
          replace("bangkok", version: 2) if found.size == 1
        end
      end
      # there was nothing for it to read the first time, so it looks again
      expect(context.feature("shop").version).to eq(2)
      expect(found.first(2)).to eq([false, true])
    end

    it "are the new ones, if the attributes change and theirs arrive just after the old were read" do
      context.build
      replace("isaan")
      after_reading do
        context.country("bangkok").build
        replace("bangkok", version: 2)
      end
      expect(context.feature("shop").version).to eq(2)
    end

    it "are still given while the same attributes' features are fetched again" do
      context.build
      replace("isaan")
      reads = []
      replace("isaan") { reads << context.string("shop") }
      expect(reads).to eq(["isaan"])
    end
  end

  it "are given if they did not come from a connection" do
    config.repository.notify("features", [JSON.parse(JSON.generate(feature("abu")))])
    answer[:status] = 503
    config.use_polling_edge_service(30)
    expect(context.build.string("shop")).to eq("abu")
  end
end
