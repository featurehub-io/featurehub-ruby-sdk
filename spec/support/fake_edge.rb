# frozen_string_literal: true

require "socket"
require "json"

# A stand-in for FeatureHub Edge, or anything else that answers over HTTP. The block is given each request, and returns
# [status, headers, body]; or, for a stream, writes to the request's socket and returns nil.
class FakeEdge
  Request = Struct.new(:verb, :target, :headers, :body, :socket) do
    def stream(*events)
      socket.write("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n#{events.join}")
      nil
    end
  end

  attr_reader :requests

  def initialize(&answer)
    @answer = answer
    @requests = []
    @server = TCPServer.new("127.0.0.1", 0)
    @handlers = []
    @thread = Thread.new { loop { @handlers << Thread.new(@server.accept) { |socket| serve(socket) } } }
    @thread.report_on_exception = false
  end

  def url
    "http://127.0.0.1:#{@server.addr[1]}"
  end

  def close
    @thread.kill
    @thread.join
    @server.close
    # one can still be waiting to answer
    @handlers.each(&:kill).each(&:join)
  end

  private

  def serve(socket)
    request = read(socket)
    @requests << request
    status, headers, body = @answer.call(request)
    return if status.nil?

    lines = { "content-length" => body.to_s.bytesize, "connection" => "close" }.merge(headers || {})
    socket.write("HTTP/1.1 #{status} Status\r\n#{lines.map { |k, v| "#{k}: #{v}\r\n" }.join}\r\n#{body}")
  rescue IOError, SystemCallError
    nil # the client has gone
  ensure
    socket.close
  end

  def read(socket)
    method, target = socket.gets.split
    headers = {}
    while (line = socket.gets.chomp) != ""
      name, value = line.split(": ", 2)
      headers[name.downcase] = value
    end
    Request.new(method, target, headers, socket.read(headers["content-length"].to_i), socket)
  end
end
