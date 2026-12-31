# frozen_string_literal: true

require "digest"
require "json"
require "uri"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml providers.context_change.requests: a request belongs to one context, with everything it says
# and everything it brings. There is only ever one user, whose own attributes change (single_context.one_user).
RSpec.describe "the requests of a server-evaluated context" do
  # what each country's requests are answered with, once there is something: [status, body]
  let(:answers) { Hash.new { |all, name| all[name] = Queue.new } }
  let(:edge) do
    FakeEdge.new do |request|
      header = request.headers["x-featurehub"]
      status, body = header ? answers[header.delete_prefix("country=")].pop : 200
      [status, { "etag" => "\"#{header}\"" }, body || JSON.generate([{ features: [feature(header || "nobody")] }])]
    end
  end
  let(:config) { FeatureHub::Sdk::FeatureHubConfig.new(edge.url, ["omuco/isaan/ling"]) }
  let(:context) { config.new_context }
  let(:events) { Queue.new }

  before { %w[isaan bangkok].each { |name| answers[name] } }

  after do
    config.close
    answers.each_value { |queue| 100.times { queue << 503 } }
    edge.close
  end

  def feature(value)
    { id: "1", key: "shop", version: 1, type: "STRING", value: value, l: false }
  end

  def wait_until
    150.times do
      return if yield

      sleep(0.02)
    end
    raise "it did not happen"
  end

  def sent
    edge.requests.map { |request| request.headers["x-featurehub"] }
  end

  # The repository is told of a change before the connection is
  it "do not stop a newer context's, if they are rejected just as the attributes change" do
    config.use_polling_edge_service(30)
    config.init
    config.add_connection_listener { |event| events << event }
    service = config.get_or_create_edge_service
    changes = ["country=bangkok"]
    allow(service).to receive(:rejected).and_wrap_original do |original, *args|
      changes.pop(1).each { |header| config.repository.context_changed(header) }
      original.call(*args)
    end
    answers["isaan"] << 403
    context.country("isaan").build
    expect([service.stopped, service.active, events.size]).to eq([false, true, 0])
    answers["bangkok"] << 200
    expect(context.country("bangkok").build.string("shop")).to eq("country=bangkok")
    # the current context's still does
    answers["isaan"] << 403
    context.country("isaan").build
    expect([service.stopped, service.active, events.size]).to eq([true, false, 1])
  end

  it "are not undone by an earlier one for the same context that is answered later" do
    config.use_polling_edge_service(30)
    config.init
    service = config.get_or_create_edge_service
    answers["isaan"] << 503
    context.country("isaan").build
    # as the timer does
    timer = Thread.new { service.send(:get_updates) }
    wait_until { sent.size == 3 && answers["isaan"].num_waiting == 1 }
    # whichever of the two is answered first, it is the later one that is used
    late = answers["isaan"]
    answers["isaan"] = Queue.new << [200, JSON.generate([{ features: [feature("newer").merge(version: 2)] }])]
    expect(context.build.string("shop")).to eq("newer")
    late << [200, JSON.generate([{ features: [] }])]
    timer.join
    expect(context.string("shop")).to eq("newer")
    expect(service.etag).to eq('"country=isaan"')
  end

  %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
    describe "with #{use}" do
      before do
        config.public_send(use, 30)
        config.add_connection_listener { |event| events << event }
        config.init
      end

      # Changes to Bangkok while the request for Isaan is in flight, which is then answered
      def supersede(answer)
        old = Thread.new { context.country("isaan").build }
        wait_until { sent.size == 2 }
        new = Thread.new { context.country("bangkok").build }
        edge_service = config.get_or_create_edge_service
        wait_until { edge_service.current_context?("country=bangkok") }
        answers["isaan"] << answer
        wait_until { sent.size == 3 }
        yield
        expect([old.join(2), new.join(2)]).to eq([old, new])
      end

      it "are asked again if the attributes changed and changed back, whatever the first is answered" do
        edge_service = config.get_or_create_edge_service
        builds = [Thread.new { context.country("isaan").build }]
        wait_until { sent.size == 2 }
        %w[bangkok isaan].each do |name|
          builds << Thread.new { context.country(name).build }
          wait_until { edge_service.current_context?("country=#{name}") }
        end
        answers["isaan"] << 403
        wait_until { sent.size == 3 }
        expect([config.connection_failed?, config.repository.ready?]).to eq([false, false])
        answers["isaan"] << 200
        expect(builds.map { |build| build.join(5) }).to eq(builds)
        expect([sent.last, context.string("shop")]).to eq(["country=isaan"] * 2)
      end

      # requests.early_answer, conformance: early-context-features. The same user's other context asks first.
      it "count if they are answered before the change is marked, and are not made again" do
        answers["isaan"] << 200
        context.country("isaan").build
        before = sent.size
        other = config.new_context.country("bangkok")
        early = false
        edge_service = config.get_or_create_edge_service
        allow(edge_service).to receive(:current_context?).and_wrap_original do |original, header|
          original.call(header).tap do |current|
            next if current || early

            early = true
            answers["bangkok"] << 200
            other.build
          end
        end
        context.country("bangkok").build
        expect([early, sent.drop(before)]).to eq([true, ["country=bangkok"]])
        expect([config.repository.ready?, context.string("shop")]).to eq([true, "country=bangkok"])
      end

      # transport.replaced_connection.carry_on, conformance: replaced-connection-carries-on
      it "have the user's current attributes from the first one of a new connection" do
        answers["isaan"] << 200
        context.country("isaan").build
        answers["isaan"] << 200
        before = sent.size
        config.force_new_edge_service.poll
        expect(sent.drop(before)).to eq(["country=isaan"])
        expect([context.string("shop"), config.repository.ready?]).to eq(["country=isaan", true])
        answers["bangkok"] << 200
        context.country("bangkok").build
        expect([sent.drop(before),
                context.string("shop")]).to eq([%w[country=isaan country=bangkok], "country=bangkok"])
      end

      it "have them too if the connection is replaced by giving the config another edge service" do
        answers["isaan"] << 200
        context.country("isaan").build
        before = sent.size
        config.edge_service_provider(->(*args) { FeatureHub::Sdk::PassivePollingEdgeService.new(*args[0..2], 30) })
        answers["isaan"] << 200
        2.times { expect(context.string("shop")).to eq("country=isaan") }
        expect(sent.drop(before)).to eq(["country=isaan"])
      end

      it "need not wait for an earlier one, if the timer has already fetched the new attributes' features" do
        old = Thread.new { context.country("isaan").build }
        wait_until { sent.size == 2 }
        new = Thread.new { context.country("bangkok").build }
        edge_service = config.get_or_create_edge_service
        wait_until { edge_service.current_context?("country=bangkok") }
        answers["bangkok"] << 200
        Thread.new { edge_service.send(:get_updates) }
        expect([old.join(3), new.join(3)]).to eq([old, new])
        expect([sent.size, context.string("shop")]).to eq([3, "country=bangkok"])
      end

      # two threads building: one has told only the repository of its change when the other changes back
      it "bring nothing from before a change that only the repository was told of" do
        first = Thread.new { context.country("isaan").build }
        wait_until { sent.size == 2 }
        config.repository.context_changed("country=bangkok")
        second = Thread.new { config.new_context.country("isaan").build }
        wait_until { config.repository.current_context?("country=isaan") }
        sleep(0.1)
        answers["isaan"] << [200, JSON.generate([{ features: [feature("late")] }])]
        wait_until { sent.size == 3 }
        expect([config.repository.ready?, config.repository.extract_feature_state.map { |f| f["value"] }])
          .to eq([false, ["nobody"]])
        answers["isaan"] << 200
        expect([first.join(5), second.join(5)]).to eq([first, second])
        expect(context.string("shop")).to eq("country=isaan")
      end

      it "do not make the repository ready for the old attributes, between the change and its request" do
        old = Thread.new { context.country("isaan").build }
        wait_until { sent.size == 2 }
        config.repository.context_changed("country=bangkok")
        config.repository.not_ready!
        answers["isaan"] << 200
        old.join(5)
        expect(config.repository).not_to be_ready
        answers["bangkok"] << 200
        expect(context.country("bangkok").build.string("shop")).to eq("country=bangkok")
      end

      # conformance: context-and-sha-match
      it "say the same context in the header and in the contextSha" do
        answers.each_value { |queue| 100.times { queue << 200 } }
        [0, 1, 3, 10, 30].each do |gap|
          threads = %w[isaan bangkok].map do |name|
            Thread.new { context.country(name).build }.tap { sleep(gap / 1000.0) }
          end
          threads.each(&:join)
        end
        expect(sent).to include("country=isaan", "country=bangkok")
        edge.requests.each do |request|
          header = request.headers["x-featurehub"]
          sha = URI.decode_www_form(URI(request.target).query).to_h["contextSha"]
          expect(sha).to eq(header ? Digest::SHA256.hexdigest(header) : "0")
          # nor may it say that the features of other attributes are held
          expect([nil, "\"#{header}\""]).to include(request.headers["if-none-match"])
        end
      end

      # conformance: superseded-rejection
      [403, 404, 236, [236, "not JSON"]].each do |answer|
        it "do not stop the next context's, if answered with #{answer} once it has changed" do
          supersede(answer) { answers["bangkok"] << 200 }
          expect([context.string("shop"), config.repository.ready?]).to eq(["country=bangkok", true])
          expect([config.connection_failed?, config.environment_stale?, events.size]).to eq([false, false, 0])
        end
      end

      it "leave the next context's to find out for itself" do
        supersede(403) { answers["bangkok"] << 403 }
        expect([config.connection_failed?, events.size, sent.size]).to eq([true, 1, 3])
      end
    end
  end

  # providers.initialisation.first_request, conformance: first-request-has-context
  it "are not made by reading a flag before there is a context" do
    config.use_passive_polling_edge_service(30)
    expect([context.string("shop"), config.feature("shop").string, edge.requests.size]).to eq([nil, nil, 0])
    answers["isaan"] << 200
    context.country("isaan").build
    expect([sent, context.string("shop")]).to eq([["country=isaan"], "country=isaan"])
  end

  # conformance: transport-late-features
  describe "made by an application's own edge service" do
    let(:connection) do
      Class.new(FeatureHub::Sdk::EdgeService) do
        attr_reader :receivers

        def context_change(header)
          (@receivers ||= []) << repository.receiver_for(header)
        end
      end
    end
    let(:repository) { config.repository }
    let(:receivers) { config.get_or_create_edge_service.receivers }

    before do
      config.edge_service_provider(connection.method(:new))
      config.add_connection_listener { |event| events << event }
    end

    def shop(value, version: 1)
      JSON.parse(JSON.generate(feature(value).merge(version: version)))
    end

    it "bring nothing once the context has changed" do
      %w[isaan bangkok].each { |name| context.country(name).build }
      late = receivers.first
      late.notify("features", [shop("isaan's", version: 9)])
      late.notify("feature", shop("isaan's", version: 9))
      late.notify("failed", nil)
      late.mark_environment_stale
      expect([repository.ready?, repository.extract_feature_state, events.size]).to eq([false, [], 0])

      receivers.last.notify("features", [shop("bangkok's")])
      late.notify("features", [shop("isaan's", version: 9)])
      late.notify("delete_feature", shop("isaan's", version: 9))
      expect([context.string("shop"), repository.ready?]).to eq(["bangkok's", true])
      expect(late).not_to be_current
    end

    it "bring everything until then" do
      context.country("isaan").build
      receivers.last.notify("features", [shop("juad")])
      receivers.last.notify("feature", shop("tofu", version: 2))
      expect(context.string("shop")).to eq("tofu")
      receivers.last.notify("delete_feature", shop("tofu", version: 2))
      expect(context.string("shop")).to be_nil
      receivers.last.mark_environment_stale
      receivers.last.notify("failed", nil)
      expect(Array.new(2) { events.pop }).to eq(%i[environment_stale connection_failed])
    end

    # conformance: new-context-single-update, repository.update_rule_new_context
    it "replace everything with the first full set for the new attributes, and nothing before it does" do
      raw = instance_double(FeatureHub::Sdk::RawUpdateFeatureListener, process_updates: nil, process_update: nil,
                                                                       delete_feature: nil, close: nil)
      context.country("isaan").build
      receivers.last.notify("features", [shop("isaan's", version: 9)])
      repository.register_raw_update_listener(raw)
      context.country("bangkok").build
      receivers.last.notify("feature", shop("tofu", version: 10))
      receivers.last.notify("delete_feature", shop("tofu", version: 10))
      expect(repository.extract_feature_state.map { |held| held["value"] }).to eq(["isaan's"])
      expect(repository).not_to be_ready
      wait_until { repository.settled_revision }
      expect(raw).to have_received(:process_update).once
      expect(raw).to have_received(:delete_feature).once
      receivers.last.notify("features", [shop("bangkok's", version: 2)])
      expect(context.string("shop")).to eq("bangkok's")
      receivers.last.notify("feature", shop("tofu", version: 3))
      expect(context.string("shop")).to eq("tofu")
    end

    it "are the new attributes' if they are given to notify, which says nothing of whose they are" do
      context.country("isaan").build
      receivers.last.notify("features", [shop("isaan's")])
      context.country("bangkok").build
      repository.notify("features", [shop("bangkok's")])
      expect(context.string("shop")).to eq("bangkok's")
    end

    # transport.context_of_features.changed_back
    it "bring nothing if they were asked for before the attributes changed and changed back" do
      %w[isaan bangkok isaan].each { |name| context.country(name).build }
      expect(receivers.first).not_to be_current
      receivers.first.notify("features", [shop("late")])
      receivers.first.notify("failed", nil)
      expect([context.string("shop"), config.connection_failed?]).to eq([nil, false])
      receivers.last.notify("features", [shop("juad")])
      expect(context.string("shop")).to eq("juad")
    end

    it "are not read again if the attributes change back, until they are fetched again" do
      context.country("isaan").build
      receivers.last.notify("features", [shop("isaan's")])
      %w[bangkok isaan].each { |name| context.country(name).build }
      expect(context.string("shop")).to be_nil
      receivers.last.notify("features", [shop("isaan's")])
      expect(context.string("shop")).to eq("isaan's")
    end

    it "can still be read after reconnecting with the same attributes" do
      context.country("isaan").build
      receivers.last.notify("features", [shop("isaan's")])
      late = receivers.last
      config.force_new_edge_service
      context.build
      expect(context.string("shop")).to eq("isaan's")
      late.notify("features", [])
      expect(context.string("shop")).to eq("isaan's")
    end

    it "stay the old attributes' if what arrives for the new ones is not features" do
      %w[isaan bangkok].each do |name|
        context.country(name).build
        receivers.last.notify("features", [shop("isaan's")]) if name == "isaan"
      end
      [nil, "juad", {}].each { |data| receivers.last.notify("features", data) }
      expect([context.string("shop"), repository.ready?]).to eq([nil, false])
      receivers.last.notify("features", [])
      expect(repository).to be_ready
    end

    it "are used again if the context changes back" do
      %w[isaan bangkok isaan].each { |name| context.country(name).build }
      expect(receivers.size).to eq(3)
      receivers.last.notify("features", [shop("juad")])
      expect(context.string("shop")).to eq("juad")
    end

    it "start again with a new connection" do
      context.country("isaan").build
      config.force_new_edge_service
      # which is given the header of the user's attributes, so features that are for none are not theirs
      expect(repository.receiver_for("").notify("features", [shop("chago")])).to be(false)
      repository.receiver_for("country=isaan").notify("features", [shop("juad")])
      expect(context.string("shop")).to eq("juad")
    end

    it "are still for the current context if it is not said which they are for" do
      context.country("isaan").build
      repository.notify("features", [shop("juad")])
      expect(context.string("shop")).to eq("juad")
    end

    it "are never resolved as those of the new attributes, while they change" do
      context.country("isaan").build
      all = receivers
      deliver = lambda do
        all.last(3).count { |receiver| receiver.notify("features", [shop(receiver.context)]) || true }
      end
      racing = []
      # features arrive before each change, while it happens, and for every other one, before the first read as well
      allow(repository).to receive(:context_changed).and_wrap_original do |original, *args|
        Thread.new(&deliver).join
        racing << Thread.new(&deliver)
        original.call(*args)
        racing.last.join if racing.size.even?
      end
      wrong = Array.new(500) do |i|
        name = i.even? ? "bangkok" : "isaan"
        read = context.country(name).build.string("shop")
        [name, read] unless [nil, "country=#{name}"].include?(read)
      end
      expect(racing.map(&:value)).to have_attributes(size: 500).and all(be_positive)
      expect(wrong.compact).to eq([])
    end
  end

  # conformance: client-default-headers
  it "do not take the SDK's own headers from Faraday's defaults" do
    answers["isaan"] << 200
    defaults = Faraday.default_connection_options
    begin
      Faraday.default_connection_options = {
        headers: { "X-FeatureHub" => "country=bangkok", "If-None-Match" => "fiona", "Last-Event-ID" => "1",
                   "X-Uni" => "juad" }
      }
      config.use_polling_edge_service(30)
      config.init
      context.country("isaan").build
      config.feature_updater.update("shop", value: "tofu")
    ensure
      Faraday.default_connection_options = defaults
    end
    expect(sent).to eq([nil, "country=isaan", nil])
    edge.requests.each do |request|
      expect(request.headers.values_at("if-none-match", "last-event-id", "x-uni")).to eq([nil, nil, "juad"])
    end
  end
end
