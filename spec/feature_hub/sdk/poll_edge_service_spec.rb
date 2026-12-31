# frozen_string_literal: true

require "json"

RSpec.describe FeatureHub::Sdk::PollingEdgeService do
  let(:repo) { instance_double(FeatureHub::Sdk::InternalFeatureRepository) }
  let(:sse) { instance_double(SSE::Client) }
  let(:timer) { instance_double(Concurrent::TimerTask) }
  let(:interval) { 0 }
  let(:logger) { double("logger") }
  let(:conn) { instance_double(Faraday::Connection, headers: {}) }
  let(:resp) { instance_double(Faraday::Response) }

  context "when polling" do
    let(:poller) { described_class.new(repo, ["api_key"], "url/", interval, logger) }

    before(:each) do
      allow(logger).to receive(:debug)
      allow(logger).to receive(:info)
      allow(Faraday).to receive(:new).with(url: "url/").and_return(conn)
      allow(Concurrent::TimerTask).to receive(:new).with(execution_interval: interval, run_now: false).and_return(timer)
      allow(timer).to receive(:shutdown)
    end

    after(:each) do
      poller.close
    end

    context "conn fails with timeout error" do
      let(:interval) { 20 }

      it "should continue to poll and not cancel if an exception is thrown" do
        expect(Digest::SHA256).to receive(:hexdigest).and_return("12345")
        expect(conn).to receive(:get).with("features?apiKey=api_key&contextSha=12345",
                                           {},
                                           hash_including("x-featurehub" => "blah"))
                                     .and_throw(Faraday::TimeoutError)
        expect(logger).to receive(:error).with("featurehub: failed to connect or similar error UncaughtThrowError")

        expect(timer).to receive(:execute) # starts the next timer going
        expect(repo).not_to receive(:notify)

        poller.context_change("blah")

        expect(poller.cancel).to eq(false)
      end
    end

    context "with a different header" do
      let(:interval) { 20 }

      it "should allow me to set a different header" do
        expect(Digest::SHA256).to receive(:hexdigest).and_return("12345")

        expect(conn).to receive(:get).with("features?apiKey=api_key&contextSha=12345",
                                           {},
                                           hash_including("x-featurehub" => "blah"))
                                     .and_return(resp)

        expect(resp).to receive(:status).and_return(200)
        expect(resp).to receive(:headers).and_return({})
        expect(resp).to receive(:body).and_return("[]")
        expect(repo).to receive(:notify).with("features", [], "polling")
        expect(timer).to receive(:execute)

        poller.context_change("blah")
        expect(poller.sha_context).to eq("12345")
      end
    end

    # test essentially works, can't figure out how to get it to match
    # it "should pick up the etag header and try and use it again" do
    #   expect(conn).to receive(:get).with("features?apiKey=api_key",
    #                                      request: { timeout: 12 },
    #                                      headers: hash_including(accept: "application/json"))
    #                                .and_return(resp)
    #   expect(resp).to receive(:status).and_return(200).at_least(:twice)
    #   expect(resp).to receive(:headers).and_return({"etag" => "12345"}).at_least(:twice)
    #   expect(resp).to receive(:body).and_return("[]").twice
    #   expect(timer).to receive(:execute).twice
    #   expect(timer).to receive(:shutdown)
    #   poller.poll
    #   poller.close
    #   expect(conn).to receive(:get).with("features?apiKey=api_key",
    #                                      request: { timeout: 12 },
    #                                      headers: hash_including("if-none-matches" => "12345"))
    #                                .and_return(resp).once
    #   poller.poll
    # end

    context "setting a 20 second interval" do
      let(:interval) { 20 }

      before do
        expect(conn).to receive(:get).with("features?apiKey=api_key&contextSha=0",
                                           {},
                                           hash_including(accept: "application/json"))
                                     .and_return(resp)
      end

      it "should start polling and process a 236 response" do
        expect(resp).to receive(:status).and_return(236)
        expect(resp).to receive(:headers).and_return({})
        expect(resp).to receive(:body).and_return("[]")
        expect(repo).to receive(:notify).with("features", [], "polling")
        expect(repo).to receive(:mark_environment_stale)
        expect(timer).to receive(:shutdown)

        poller.poll

        expect(poller.stopped).to eq(true)
      end

      it "should try again on a 503" do
        expect(resp).to receive(:status).and_return(503)
        expect(timer).to receive(:execute)
        poller.poll
        expect(poller.cancel).to eq(false)
      end

      [400, 401, 403, 404, 429].each do |status|
        it "should stop for good on a #{status}" do
          expect(resp).to receive(:status).and_return(status).at_least(:once)
          expect(repo).to receive(:notify).with("failed", nil, "polling")
          expect(logger).to receive(:error)
          expect(timer).to receive(:shutdown)
          poller.poll
          expect(poller.cancel).to eq(true)
          expect(poller.stopped).to eq(true)

          poller.poll
          poller.context_change("country=bangkok")
        end
      end

      context "should start polling and process a 200 response" do
        before do
          expect(resp).to receive(:status).and_return(200)
          expect(timer).to receive(:execute)
        end

        context "with an etag header" do
          before do
            expect(resp).to receive(:headers).and_return({ "etag" => "abcd" })
          end

          it "and no data" do
            expect(resp).to receive(:body).and_return("[]")
            expect(repo).to receive(:notify).with("features", [], "polling")

            poller.poll

            expect(poller.etag).to eq("abcd")
          end
        end

        it "does not change the interval for a cache control header" do
          expect(resp).to receive(:headers).and_return({ "cache-control" => "no-store, max-age=24" })
          expect(resp).to receive(:body).and_return("[]")
          expect(repo).to receive(:notify).with("features", [], "polling")

          poller.poll

          expect(poller.interval).to eq(interval)
        end

        context "with no headers" do
          before do
            expect(resp).to receive(:headers).and_return({})
          end

          it "and no data" do
            expect(resp).to receive(:body).and_return("[]")
            expect(repo).to receive(:notify).with("features", [], "polling")

            poller.poll
          end

          it "and gives the features of every environment as one set" do
            expect(resp).to receive(:body)
              .and_return('[{"features": [{"key": "ling"}]}, null, {"id": "isaan"}, {"features": [{"key": "orm"}]}]')
            expect(repo).to receive(:notify).with("features", [{ "key" => "ling" }, { "key" => "orm" }], "polling").once
            poller.poll
          end
        end
      end
    end

    describe "etags" do
      let(:interval) { 20 }
      let(:sent) { [] }

      def reply(body, etag, status = 200)
        instance_double(Faraday::Response, status: status, headers: { "etag" => etag }.compact, body: body)
      end

      def replies(*responses)
        allow(conn).to receive(:get) do |_, _, headers|
          sent << headers["if-none-match"]
          response = responses.shift
          response.respond_to?(:call) ? response.call : response
        end
      end

      before do
        allow(timer).to receive(:execute)
        allow(logger).to receive(:error)
        allow(repo).to receive(:notify)
      end

      it "keeps an etag while nothing changes, and drops it for a new context" do
        replies(reply("[]", "ling"), reply("", nil, 304), reply("", nil, 503), reply("[]", "orm"))
        poller.context_change("country=isaan")
        2.times { poller.send(:get_updates) }
        expect(poller.etag).to eq("ling")
        poller.context_change("country=bangkok")
        expect(sent).to eq([nil, "ling", "ling", nil])
        expect(poller.etag).to eq("orm")
      end

      ["<html>", '{"features": []}', '["fwend"]', '[{"features": {}}]', '[{"features": false}]'].each do |body|
        it "does not keep the etag of #{body}, which it cannot use" do
          replies(reply(body, "ling"))
          poller.poll
          expect(poller.etag).to be_nil
          expect(repo).not_to have_received(:notify)
        end
      end

      it "does not keep an etag if the context changes as the features are applied" do
        replies(reply("[]", "ling"), reply("[]", "orm"))
        changer = nil
        changing = Queue.new
        allow(poller).to receive(:enter_context_lock).and_wrap_original do |original, *args|
          changing << true
          original.call(*args)
        end
        allow(repo).to receive(:notify) do
          next if changer

          changing.clear
          changer = Thread.new { poller.context_change("country=bangkok") }
          # it has to wait for the features and etag of the old context
          expect([changing.pop(timeout: 5), changer.join(0.1)]).to eq([true, nil])
        end
        poller.context_change("country=isaan")
        changer.join
        expect(sent).to eq([nil, nil])
        expect(poller.etag).to eq("orm")
      end

      it "does not keep an etag if a repository changes the context while it is given the features" do
        replies(reply("[]", "ling"), reply("[]", "orm"))
        changed = false
        allow(repo).to receive(:notify) do
          next if changed

          changed = true
          poller.context_change("country=bangkok")
        end
        poller.context_change("country=isaan")
        expect(sent).to eq([nil, nil])
        expect(poller.etag).to eq("orm")
      end

      # by a context's request, and by the timer's
      %i[build timer].each do |how|
        def arrive(how)
          return poller.context_change("country=isaan") if how == :build

          poller.carry_on("country=isaan")
          poller.send(:get_updates)
        end

        it "makes no request for a context whose features a repository is being given: #{how}" do
          replies(*Array.new(5) { |i| reply("[]", "ling #{i}") })
          given = 0
          allow(repo).to receive(:notify) do
            given += 1
            poller.context_change("country=isaan") if given < 5
          end
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          arrive(how)
          expect([sent, given, poller.etag]).to eq([[nil], 1, "ling 0"])
          expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 3
        end

        it "makes one if the repository has changed the context, or changed it back: #{how}" do
          replies(*Array.new(5) { |i| reply("[]", "ling #{i}") })
          changes = ["country=isaan", "country=bangkok"]
          allow(repo).to receive(:notify) { poller.context_change(changes.pop) if changes.any? }
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          arrive(how)
          expect([sent, poller.etag]).to eq([[nil, nil, nil], "ling 2"])
          expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 3
        end
      end

      # nothing says that the other thread is not one of the application's, which has to wait for the features
      { "the same" => "country=isaan", "another" => "country=bangkok" }.each do |which, header|
        it "does not wait for ever for a repository that waits for another thread to build #{which} context" do
          poller.instance_variable_set(:@timeout, 0.2)
          allow(logger).to receive(:warn)
          replies(*Array.new(3) { |i| reply("[]", "ling #{i}") })
          given = 0
          allow(repo).to receive(:notify) do
            given += 1
            Thread.new { poller.context_change(header) }.join(5) || raise("it still waits") if given == 1
          end
          poller.context_change("country=isaan")
          500.times { poller.current_context?(header) && poller.etag ? break : sleep(0.01) }
          changes = which == "another" ? 1 : 0
          expect([poller.current_context?(header), poller.etag, given]).to eq([true, "ling #{changes}", 1 + changes])
          expect(logger).to have_received(:warn).once
        end
      end

      it "makes one if the last request for the context failed" do
        replies(reply("", nil, 503), reply("[]", "orm"))
        2.times { poller.context_change("country=isaan") }
        expect([sent.size, poller.etag]).to eq([2, "orm"])
      end

      it "drops a reply for a context that has since changed" do
        old = lambda do
          poller.context_change("country=bangkok")
          reply('[{"features": [{"key": "ling"}]}]', "ling")
        end
        replies(old, reply('[{"features": [{"key": "orm"}]}]', "orm"))
        poller.context_change("country=isaan")
        expect(poller.etag).to eq("orm")
        expect(repo).to have_received(:notify).once.with("features", [{ "key" => "orm" }], "polling")
      end
    end
  end
end
