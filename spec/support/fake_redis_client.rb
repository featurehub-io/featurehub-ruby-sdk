# frozen_string_literal: true

# An in-memory stand-in for the parts of Redis the redis store uses, with real WATCH / MULTI / EXEC semantics.
class FakeRedisClient
  def initialize
    @values = {}
    @changes = Hash.new(0)
    @watched = nil
  end

  def get(key)
    @values[key]
  end

  def mget(*keys)
    @values.values_at(*keys)
  end

  def set(key, value)
    @changes[key] += 1
    @values[key] = value
    "OK"
  end

  def del(*keys)
    keys.each do |key|
      @changes[key] += 1
      @values.delete(key)
    end
  end

  def flushdb
    del(*@values.keys)
  end

  def watch(*keys)
    @watched = keys.to_h { |key| [key, @changes[key]] }
    block_given? ? yield(self) : "OK"
  end

  def unwatch
    @watched = nil
    "OK"
  end

  # Returns nil, having set nothing, if a watched key has changed
  def multi
    queued = []
    queue = Object.new
    queue.define_singleton_method(:set) { |key, value| queued << [key, value] }
    yield queue
    unchanged = (@watched || {}).all? { |key, change| @changes[key] == change }
    unwatch
    unchanged ? queued.map { |key, value| set(key, value) } : nil
  end

  def without_reconnect
    yield
  end

  def close; end
end
