# frozen_string_literal: true

require "dalli"
require "logger"
require "redis"
require "stringio"
require "tmpdir"
require_relative "../../support/environment"
require_relative "../../support/fake_edge"

# featurehub-protocol.yaml featurehub_edge.request_url.in_logs
RSpec.describe "what is logged" do
  include EnvironmentHelper

  let(:output) { StringIO.new }
  let(:key) { "omuco/isaan/keep*silent" }
  let(:secret) { /silent|always|wonder/ }

  def use(url, mode)
    config = FeatureHub::Sdk::FeatureHubConfig.new(url, [key], nil, nil, Logger.new(output))
    config.public_send(mode, *(30 unless mode == :use_streaming_edge_service))
    config.init
    if mode =~ /stream/
      config.get_or_create_edge_service.send(:process_error,
                                             SSE::Errors::HTTPStatusError.new(401, ""))
    end
    yield config if block_given?
  ensure
    config.close
  end

  %i[use_polling_edge_service use_passive_polling_edge_service use_streaming_edge_service].each do |mode|
    it "has no API key, query or password with #{mode}, though the host can be reached or not" do
      edge = FakeEdge.new { [200, {}, "juad"] }
      [edge.url, "http://127.0.0.1:1"].each do |url|
        use("#{url.sub("//", "//fwend:always@")}/?token=wonder", mode) do |config|
          config.feature_updater(timeout: 2).update("tofu", lock: true)
        end
      end
      expect(output.string).to include("127.0.0.1")
      expect(output.string).not_to match(secret)
    ensure
      edge.close
    end

    it "nor has anything with #{mode}, if the URL has no http://" do
      urls = ["omu.co/?token=wonder", "fwend:always@127.0.0.1", "fwend:always@127.0.0.1:1/?token=wonder",
              "fwend:always/path", "fwend:always", "http:/fwend:always@omu.co", "http:fwend:always@omu.co",
              "fwend://always/path", "//always/path", "http://always%40omu.co/", "http://fwend:always%40omu.co/"]
      errors = urls.map do |url|
        use(url, mode)
      rescue StandardError => e
        e.full_message(highlight: false)
      end
      expect([output.string, *errors].join).not_to match(secret)
      # the name before the : is not a scheme
      expect([output.string, *errors].join).not_to include("fwend")
    end

    # featurehub-protocol.yaml featurehub_edge.request_url.host_name_escapes
    it "looks up nothing with #{mode}, if its host name has an escape" do
      sockets = { Socket => %i[getaddrinfo tcp], TCPSocket => %i[open new], Addrinfo => %i[getaddrinfo] }
      sockets.each { |type, names| names.each { |name| allow(type).to receive(name).and_raise("Fwend") } }
      %w[http://Always%40omu.co/ http://always%2Fx https://always%C3%A9/ http://always%25x/ //always%25x/
         http:/always%25x/ http:///always%61x/ https:///ling@always%C3%A9 http:/\\always%61x/ http:\\/always%61x/
         \\\\always%61x/ http:///\\//always%61x/ http:always%61x/ http://\\/always%61x/].each do |url|
        expect do
          config = FeatureHub::Sdk::FeatureHubConfig.new(url, ["omuco/isaan/ling*orm"])
          config.public_send(mode, *(30 unless mode == :use_streaming_edge_service))
          config.init
        end.to raise_error(URI::InvalidURIError)
      end
      sockets.each { |type, names| names.each { |name| expect(type).not_to have_received(name) } }
    end

    it "says only that the URL is not valid with #{mode}, if its host name has an escape" do
      starts = ["http://", "http://fwend:x@", "//", ""]
      %w[%40omu.co/ %2Fx %25x/ %C3%A9/?token=wonder].product(starts).each do |rest, start|
        use("#{start}Always#{rest}", mode) { |config| config.feature_updater.update("tofu", lock: true) }
      rescue StandardError => e
        expect(e).to be_a(URI::InvalidURIError) unless start.empty?
        expect(e.full_message(highlight: false) + e.inspect).not_to match(/#{secret}|fwend/i)
      else
        expect(start).to eq("")
      end
      expect(output.string).not_to match(/#{secret}|fwend|streaming from|polling http/i)
    end

    it "has only the server with #{mode}, if a password has a / in it" do
      ["always@omu.co", "always%40omu.co", "always?x@omu.co", "always#x@omu.co"].each do |rest|
        use("http://127.0.0.1:1/#{rest}", mode)
      end
      expect(output.string).to include("http://127.0.0.1:1")
      expect(output.string).not_to match(/#{secret}|omu/)
    end

    it "nor has an error with #{mode}, if the URL is not valid" do
      ["http://fwend:always@omu co/?token=wonder", "http://fwend:always@[/?token=wonder",
       "http://fwend:always/path?token=wonder"].each do |url|
        expect { use(url, mode) }.to raise_error(URI::Error) { |error|
          expect(error.full_message(highlight: false).lines.first).to match(/Edge URL is not valid/)
          expect([error.message, error.cause&.message].join).not_to match(secret)
        }
      end
      expect(output.string).not_to match(secret)
    end
  end

  it "has nothing of a URL that is where a feature, or part of one, should be" do
    url = "http://fwend:always@omu.co/features/#{key}?token=wonder"
    good = { "id" => "1", "key" => "tofu", "version" => 1, "type" => "STRING", "value" => "juad", "l" => false }
    fields = good.keys.map { |field| good.merge(field => url) }
    missing = (good.keys - ["key"]).map { |field| good.merge("key" => url).except(field) }
    [url, *fields, *missing].each do |feature|
      repository = FeatureHub::Sdk::FeatureHubRepository.new(nil, Logger.new(output))
      repository.notify("features", [feature], "polling")
      next unless feature.is_a?(Hash) && feature["version"] == 1

      %w[feature delete_feature].each { |status| repository.notify(status, feature, "polling") }
    end
    repository = FeatureHub::Sdk::FeatureHubRepository.new(nil, Logger.new(output))
    repository.notify("features", [good.merge("type" => nil)], "polling")
    expect(output.string).to match(/skipped a feature.*tofu/)
    expect(output.string).not_to match(/fwend|isaan|#{secret}/)
  end

  # JSON's errors quote the start of what they were given, which can cut a key short
  describe "if FeatureHub's answer repeats the URL and is not JSON" do
    let(:answer) { "/features/#{key}?token=wonder" }

    it "has none of it when polling" do
      edge = FakeEdge.new { [200, {}, answer] }
      use(edge.url, :use_polling_edge_service)
      expect(output.string).to include("not JSON")
      expect(output.string).not_to match(/isaan|#{secret}/)
    ensure
      edge.close
    end

    it "has none of it in the error ld-eventsource logs when streaming" do
      service = FeatureHub::Sdk::StreamingEdgeService.new(FeatureHub::Sdk::FeatureHubRepository.new, [key],
                                                          "http://127.0.0.1:1", Logger.new(output))
      %i[features feature delete_feature config].each do |type|
        event = SSE::StreamEvent.new(type, answer)
        expect { service.send(:process_event, event) }.to raise_error(JSON::ParserError) { |error|
          expect(error.full_message(highlight: false)).not_to match(%r{omuco/isaan|#{secret}})
        }
      end
    end
  end

  it "has no password from a Redis URL that is not valid, nor has the error" do
    config = FeatureHub::Sdk::FeatureHubConfig.new("http://127.0.0.1:1", [key])
    ["redis://fwend:always@omu co:6379", "redis://fwend:al/ways@omu.co:6379", "redis://fwend:always@omu.co:kwong",
     "http://fwend:always@omu.co", "fwend:always@omu.co:6379"].each do |url|
      expect { FeatureHub::Sdk::RedisSessionStore.new(url, config, logger: Logger.new(output)) }
        .to raise_error(StandardError, /URL/) { |error|
          expect([error.message, error.cause&.message].join).not_to match(/fwend|always|ways/)
        }
    end
    expect(output.string).not_to match(/fwend|ways/)
  ensure
    config.close
  end

  it "has no password from a Memcache address that is not valid" do
    ["memcached://fwend:al/ways@omu.co:11211", "fwend:always@omu.co:11211"].each do |address|
      config = FeatureHub::Sdk::FeatureHubConfig.new("http://127.0.0.1:1", [key])
      store = FeatureHub::Sdk::MemcacheSessionStore.new(address, config, logger: Logger.new(output))
      store.close
    ensure
      config.close
    end
    expect(output.string).to include("unable to read features from")
    expect(output.string).not_to match(/fwend|ways/)
  end

  # conformance: errors-in-logs
  { "an alias" => "flagValues:\n  chago: *always-wonder", "a quote" => "flagValues:\n  chago: \"always-wonder",
    "a key twice" => "flagValues:\n  always-wonder: 1\n  always-wonder: 2", "text" => "always-wonder",
    "a tag" => "flagValues:\n  chago: !always-wonder 1", "a value" => "flagValues: always-wonder",
    "a directive" => "%always-wonder 1\n---\nflagValues:\n  chago: 1",
    "a class" => "flagValues:\n  chago: !ruby/object:Always-wonder {}" }.each do |what, text|
    it "has nothing of a YAML file with #{what} that cannot be read" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "chago.yaml")
        File.write(path, text)
        FeatureHub::Sdk::LocalYamlStore.new(FeatureHub::Sdk::FeatureHubRepository.new, path, logger: Logger.new(output))
        expect(output.string).to match(/line \d+/) if what == "a quote"
      end
      expect(output.string).not_to match(/wonder/i)
    end
  end

  # conformance: stack-traces. Ruby keeps no variables with an error, but an error reporter can, in this way: those of
  # the method that raises it.
  describe "with an error that an application is given" do
    let(:variables) { [] }
    let(:recorder) do
      TracePoint.new(:raise) do |point|
        frame = point.binding
        variables << [point.raised_exception, frame.local_variables.map { |name| frame.local_variable_get(name) }]
      end
    end
    let(:config) { FeatureHub::Sdk::FeatureHubConfig.new("http://fwend:always@127.0.0.1:1", [key]) }
    let(:read_only) { FeatureHub::Sdk::FeatureHubConfig.read_only(key) }

    sdk = FeatureHub::Sdk
    { "keys of two types" => ->(*) { sdk::FeatureHubConfig.new("http://chago", %w[omuco/silent*orm omuco/silent]) },
      "an Edge URL that is not valid" => ->(*) { sdk::FeatureHubConfig.new("http://a:always@o b", ["silent*"]).init },
      "one whose port is not a number" => lambda { |*|
        sdk::FeatureHubConfig.new("http://chago:kwong/?token=always", ["silent"])
                             .tap(&:use_polling_edge_service).init
      },
      "a server-evaluated key in read-only mode" => ->(*) { sdk::FeatureHubConfig.read_only("omuco/isaan/silent") },
      "no environment in read-only mode" => ->(*) { sdk::FeatureHubConfig.read_only("silent*orm") },
      "an updater without a key" => ->(*) { sdk::FeatureUpdater.new("http://fwend:always@chago", nil) },
      "a Redis URL that is not valid" => ->(config, _) { sdk::RedisSessionStore.new("redis://:always@o b", config) },
      "a store's interval" => lambda { |config, _|
        sdk::RedisSessionStore.new("redis://:always@chago", config, refresh_timeout: 0)
      },
      "a store that cannot be attached in read-only mode" => lambda { |_, read_only|
        allow_any_instance_of(sdk::RedisSessionStore).to receive(:client_gem_available?).and_return(false)
        sdk::RedisSessionStore.new("redis://:always@chago", read_only)
      } }.each do |what, use|
      it "are neither in it, its cause nor the variables recorded with it, for #{what}" do
        given = [config, read_only]
        error = begin
          recorder.enable { instance_exec(*given, &use) }
        rescue StandardError => e
          e
        end
        expect(error).to be_a(StandardError)
        expect(error.cause).to be_nil
        recorded = variables.select { |raised, _| raised.equal?(error) }.map(&:last)
        expect(recorded.size).to be >= 1
        expect([error.full_message, error.inspect, recorded.inspect].join).not_to match(secret)
        expect(error.backtrace.first).not_to include("refuse")
      end
    end
  end

  it "has nothing after a quote in a URL in an application's own error" do
    {
      "no https://omu.co/?name=O'Reilly&token=always today" => "no https://omu.co today",
      "'https://omu.co/?name=O'Reilly&token=always', sorry" => "'https://omu.co', sorry",
      "\"https://omu.co/uni?a=x\".y&token=always\"" => "\"https://omu.co\"",
      "?name=O'Reilly&token=always today" => " today",
      "https://O'Reilly:always@omu.co/" => "https://omu.co",
      "https://O'Reilly:al/ways@omu.co/" => "https://",
      "//ling'x/always'y" => "a URL",
      "at O'Reilly:al'ways@omu.co" => "at omu.co",
      "<https://omu.co/uni>" => "<https://omu.co>"
    }.each { |message, text| expect(FeatureHub::Sdk::EdgeUrl.error_text(StandardError.new(message))).to eq(text) }
  end

  # Dalli's default logger writes to standard output
  it "is all that is written of a Memcache client's problems, unless the application has given Dalli a logger" do
    given = Dalli.instance_variable_get(:@logger)
    config = FeatureHub::Sdk::FeatureHubConfig.new("http://127.0.0.1:1", [key])
    open_store = lambda do
      FeatureHub::Sdk::MemcacheSessionStore.new("memcached://fwend:always@127.0.0.1:1", config,
                                                logger: Logger.new(output)).close
    end
    Dalli.logger = nil
    expect(&open_store).not_to RSpec::Matchers::BuiltIn::Output.new(nil).to_stdout
    expect(output.string).to match(/unable to read features from memcache/)
    expect(output.string).not_to match(/fwend|always/)
    Dalli.logger = own = Logger.new(StringIO.new)
    open_store.call
    expect(Dalli.logger).to be(own)
  ensure
    Dalli.logger = given
    config.close
  end

  it "has only the code of a Redis server's error, and the kind of a Memcache one" do
    text = "ERR unknown command `AUTH`, with args beginning with: `ling`, `always-wonder`"
    config = FeatureHub::Sdk::FeatureHubConfig.new("http://127.0.0.1:1", [key])
    { FeatureHub::Sdk::RedisSessionStore => [Redis::CommandError, /Redis::CommandError ERR/],
      FeatureHub::Sdk::MemcacheSessionStore => [Dalli::DalliError,
                                                /Dalli::DalliError/] }.each do |type, (error, logged)|
      client = double(type.name)
      %i[get get_cas without_reconnect].each { |method| allow(client).to receive(method).and_raise(error, text) }
      store = type.new(client, config, logger: Logger.new(output), backoff_timeout: 1)
      store.process_updates([], "polling")
      store.close
      expect(output.string).to match(logged)
    end
    expect(output.string).to match(/unable to read.*ERR/)
    expect(output.string).to match(/failed to update.*ERR/)
    expect(output.string).not_to match(/AUTH|ling|wonder/)
  ensure
    config.close
  end

  it "has nothing the server says about an error when polling and updating" do
    server = TCPServer.new("127.0.0.1", 0)
    ["HTTP/1.1 503 always-wonder\r\ncontent-type: always/wonder\r\n\r\n", "always-wonder\r\n\r\n"].each do |answer|
      thread = Thread.new do
        loop do
          socket = server.accept
          socket.readpartial(4096)
          socket.write(answer)
          socket.close
        end
      end
      use("http://127.0.0.1:#{server.addr[1]}", :use_polling_edge_service) do |config|
        config.feature_updater(timeout: 2).update("tofu", lock: true)
      end
      thread.kill
    end
    expect(output.string).to match(/503/)
    expect(output.string).not_to match(secret)
  ensure
    server.close
  end

  [[503, "always-wonder"], [200, "http://fwend:always@omu.co/wonder"]].each do |status, type|
    it "says only what kind of error a stream has with #{status}, and nothing on standard output" do
      edge = FakeEdge.new { [status, { "content-type" => type }, "token=wonder"] }
      config = FeatureHub::Sdk::FeatureHubConfig.new(edge.url, [key], nil, nil, Logger.new(output))
      expect do
        config.use_streaming_edge_service
        # if the first attempt cannot connect, the next is soon
        with_env("FEATUREHUB_SSE_INITIAL_RETRY_DELAY" => "50ms") { config.init }
        # not only 503, which the port can have in it
        500.times { output.string.match?(/status 503|ContentType/) ? break : sleep(0.02) }
        config.close
      end.not_to RSpec::Matchers::BuiltIn::Output.new(nil).to_stdout # output is the log
      expect(output.string).to match(status == 503 ? /status 503/ : /HTTPContentTypeError/)
      expect(output.string).not_to match(secret)
    ensure
      edge.close
    end
  end

  it "keeps the host of a URL in a listener's error, but nothing secret" do
    { "bad: http://fwend:always@omu.co:80/features/omuco/isaan/keep*silent?token=wonder now" =>
        "bad: http://omu.co:80 now",
      "no features?token=wonder&apiKey=x there" => "no features there",
      # the first @ is in the query, or the password has a character that ends the server's name
      "bad: https://omu.co?contact=user@tofu.co&token=wonder now" => "bad: https:// now",
      "bad: https://omu.co/features?contact=user@tofu.co&token=wonder now" => "bad: https:// now",
      "bad: https://omu.co#user@tofu.co&token=wonder now" => "bad: https:// now",
      "bad: redis://fwend:won?der@omu.co now" => "bad: redis:// now",
      "bad: redis://fwend:won/der@omu.co now" => "bad: redis:// now",
      "bad: redis://fwend:won@d#er@omu.co now" => "bad: redis:// now",
      "bad: redis://fwend:won@der@omu.co now" => "bad: redis://omu.co now",
      "bad: https://fwend:1/won?der@omu.co now" => "bad: https:// now",
      "bad: https://fwend:1/won%40omu.co now" => "bad: https:// now",
      "bad: https://won%40omu.co/ now" => "bad: https:// now",
      "bad: fwend://wonder/path now" => "bad: a URL now",
      "bad: //wonder/path now" => "bad: a URL now",
      "bad: redis://omu.co:6379/1 now" => "bad: redis://omu.co:6379 now",
      "this // that" => "this // that",
      "bad: https://fwend:won/der now" => "bad: https:// now",
      "bad: https://[::1]:80/?token=wonder now" => "bad: https://[::1]:80 now",
      "bad: https://omu.co?token=wonder now" => "bad: https://omu.co now",
      "is it?" => "is it?" }.each do |message, text|
      expect(FeatureHub::Sdk::EdgeUrl.error_text(StandardError.new(message))).to eq(text)
    end
  end
end
