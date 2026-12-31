# frozen_string_literal: true

# An in-memory stand-in for the parts of Dalli::Client the memcache store uses, with real CAS semantics.
class FakeMemcacheClient
  attr_reader :writes

  def initialize
    @items = {}
    @token = 0
    @writes = []
  end

  def get(key)
    @items[key]&.first
  end

  def get_cas(key)
    @items.fetch(key, [nil, 0])
  end

  def set(key, value, ttl = nil, options = nil)
    @writes << [key, ttl, options]
    @items[key] = [value, @token += 1]
    @token
  end

  def add(key, value, ttl = nil, options = nil)
    @items.key?(key) ? false : set(key, value, ttl, options)
  end

  # As memcached: a token of 0 is an unconditional set, and an item that has gone is not stored.
  def set_cas(key, value, cas, ttl = nil, options = nil)
    return set(key, value, ttl, options) if cas.zero?
    return nil unless @items.key?(key)
    return false unless @items[key].last == cas

    set(key, value, ttl, options)
  end

  def cas(key)
    value, token = get_cas(key)
    return nil if value.nil?

    set_cas(key, yield(value), token)
  end

  def delete(key)
    !@items.delete(key).nil?
  end

  def flush
    @items.clear
  end

  def close; end
end
