# frozen_string_literal: true

require "json"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml providers.context_change.single_context: with a server-evaluated key, the features held are
# those of one context, and no other is given them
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
  let(:ling) { config.new_context.user_key("ling") }
  let(:orm) { config.new_context.user_key("orm") }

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

  %i[use_polling_edge_service use_passive_polling_edge_service].each do |use|
    describe "with #{use}" do
      before do
        config.public_send(use, 30)
        ling.build
      end

      # conformance: direct-context-change
      it "are not given to one whose request has not been answered, for which build waits" do
        answer[:gate] = Queue.new
        building = Thread.new { orm.build }
        wait_until { edge.requests.size == 2 }
        expect([orm.string("shop"), ling.string("shop")]).to eq([nil, "for userkey=ling"])
        expect(config.repository).not_to be_ready
        expect(building.join(0.1)).to be_nil
        answer[:gate] << true
        building.join
        expect(config.repository).to be_ready
        expect([orm.string("shop"), ling.string("shop")]).to eq(["for userkey=orm", nil])
      end

      [503, 403].each do |status|
        it "are not given to one whose request failed with a #{status}, and still are to their own" do
          answer[:status] = status
          orm.build
          read = orm.feature("shop")
          aggregate_failures do
            expect([read.exists?, read.set?, read.value, read.version]).to eq([false, false, nil, -1])
            expect(read).to be_phantom
            expect(orm.exists?("shop")).to be(false)
            expect(ling.string("shop")).to eq("for userkey=ling")
          end
        end
      end

      it "are not given to one with no attributes, which asks for its own" do
        nobody = config.new_context
        expect(nobody.string("shop")).to be_nil
        expect(nobody.build.string("shop")).to eq("for nobody")
        expect(ling.string("shop")).to be_nil
        expect(ling.build.string("shop")).to eq("for userkey=ling")
      end

      it "are not given through a feature that was read before" do
        read = ling.feature("shop")
        expect(read.string).to eq("for userkey=ling")
        orm.build
        expect(read.string).to be_nil
      end

      it "are not given to another across a new connection, or after it is closed" do
        answer[:status] = 503
        config.force_new_edge_service
        orm.build
        expect([orm.string("shop"), ling.string("shop")]).to eq([nil, "for userkey=ling"])
        config.close
        expect(ling.string("shop")).to eq("for userkey=ling")
        expect(ling.user_key("kwong").build.string("shop")).to be_nil
      end

      it "do not stop an override" do
        override = Class.new(FeatureHub::Sdk::ValueInterceptor) do
          def intercepted_value(*)
            [true, "tofu"]
          end
        end
        config.register_interceptor(override.new)
        answer[:status] = 503
        expect(orm.build.string("shop")).to eq("tofu")
      end
    end
  end

  it "are never another's, while contexts change" do
    config.use_polling_edge_service(30)
    wrong = Queue.new
    finished = false
    readers = [ling, orm].zip(%w[ling orm]).map do |context, name|
      context.build
      Thread.new do
        until finished
          read = context.string("shop")
          wrong << [name, read] unless [nil, "for userkey=#{name}"].include?(read)
          sleep(0.0002) # lets the others run
        end
      end
    end
    40.times { [ling, orm].each { |context| config.new_context.user_key(context.get_attr(:userkey).first).build } }
    finished = true
    readers.each(&:join)
    expect(wrong).to be_empty
  end

  it "are any context's if they did not come from a connection" do
    config.repository.notify("features", [JSON.parse(JSON.generate(feature("abu")))])
    answer[:status] = 503
    config.use_polling_edge_service(30)
    expect(ling.build.string("shop")).to eq("abu")
  end
end
