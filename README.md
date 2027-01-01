# Official FeatureHub Ruby SDK

## Overview

To control the feature flags from the FeatureHub Admin console, either use our [demo](https://demo.featurehub.io) version for evaluation or install the app using our guide [here](https://docs.featurehub.io/featurehub/latest/installation.html).

## SDK installation

Add the featurehub-sdk gem to your Gemfile:

```ruby
gem 'featurehub-sdk'
```

To use it in your code:

```ruby
require 'featurehub-sdk'
```

## Options to get feature updates

There are 3 ways to request feature updates via this SDK:

- **SSE (Server Sent Events) realtime updates**

  Makes a persistent connection to the FeatureHub Edge server. Any updates to features come through in near-realtime, automatically updating the repository. Recommended for long-running server applications.

- **Polling client (GET request)**

  Requests updates at a configurable interval (0 = once only). Useful for short-lived processes such as CLI tools or batch jobs. A server-evaluated API key needs polling, active or passive.

- **Passive polling client (GET request)**

  Requests updates when it starts (`config.init`, or building the first context), and after that only when a feature is asked for and the interval has passed since the last request. Calling `config.init` again also makes a request, with the user's current context, if the interval has passed. Useful for applications that are often idle, or where background threads are a problem.

Streaming and active polling run in the background. With passive polling, the call that asks for the feature waits for the request.

## Quick start

### 1. Copy your API Key

Find and copy your API Key from the FeatureHub Admin Console on the API Keys page. It will look similar to:

```
default/71ed3c04-122b-4312-9ea8-06b2b8d6ceac/fsTmCrcZZoGyl56kPHxfKAkbHrJ7xZMKO3dlBiab5IqUXjgKvqpjxYdI8zdXiJqYCpv92Jrki0jY5taE
```

There are two key types — Server Evaluated and Client Evaluated. More detail [here](https://docs.featurehub.io/#_client_and_server_api_keys).

- **Client Evaluated** keys (contain `*`) send full rollout strategy data to the SDK and evaluate strategies locally, per request. Intended for secure server-side environments such as microservices.
- **Server Evaluated** keys evaluate on the server side. Suitable for insecure clients, or a process that acts for a single user. **A server-evaluated key is for one user, one config and one context: never, ever more.** A server that handles many users needs a client-evaluated key.

### 2. Create FeatureHub config

```ruby
config = FeatureHub::Sdk::FeatureHubConfig.new(
  ENV.fetch("FEATUREHUB_EDGE_URL"),
  [ENV.fetch("FEATUREHUB_CLIENT_API_KEY")]
)
config.init
```

You only ever need to do this once. A `FeatureHubConfig` holds a `FeatureHubRepository` (state) and an edge service (updates). In Rails, create an initializer:

```ruby
Rails.configuration.fh_client = FeatureHub::Sdk::FeatureHubConfig.new(
  ENV.fetch("FEATUREHUB_EDGE_URL"),
  [ENV.fetch("FEATUREHUB_CLIENT_API_KEY")]
).init
```

In Sinatra:

```ruby
class App < Sinatra::Base
  configure do
    set :fh_config, FeatureHub::Sdk::FeatureHubConfig.new(
      ENV.fetch("FEATUREHUB_EDGE_URL"),
      [ENV.fetch("FEATUREHUB_CLIENT_API_KEY")]
    )
  end
end
```

To use the polling client instead of SSE, choose it before calling `init`:

```ruby
config = FeatureHub::Sdk::FeatureHubConfig.new(
  ENV.fetch("FEATUREHUB_EDGE_URL"),
  [ENV.fetch("FEATUREHUB_CLIENT_API_KEY")]
)
config.use_polling_edge_service(30)
config.init
```

If the config is already connected, it keeps that connection until you call `config.force_new_edge_service.poll`. That is also what makes a new connection if you close the connection itself (`config.get_or_create_edge_service.close`): reading a feature or building a context does not. Once `config.close` has been called there are no more connections, so create a new config.

```ruby
# OR — reads FEATUREHUB_CONNECT_INTERVAL env var, defaults to 30 seconds
config.use_polling_edge_service
```

To poll only when a feature is asked for, at most every 30 seconds (it has to be 0 or at least 5), again before `init`:

```ruby
config.use_passive_polling_edge_service(30)
```

`init` and building a context make a request too, if there has not been one yet or the interval has passed. Otherwise only features asked for through a context, `config.feature` or `config.value` cause a request, not those from `config.repository` or a feature you have kept. If FeatureHub is slow, the call waits for up to `FEATUREHUB_POLLING_REQ_TIMEOUT`; if the request fails, the features stay as they were until the interval has passed again.

`config.use_streaming_edge_service`, also before `init`, streams, whatever the environment variables say.

#### Environment variables

These apply where the code does not say otherwise. A duration is a number and a unit (`ms`, `s`, `m` or `h`), such as `30s`, `500ms` or `1.5m`.

| Variable | Meaning |
|---|---|
| `FEATUREHUB_EDGE_URL` | The Edge URL |
| `FEATUREHUB_CLIENT_API_KEY` | A client-evaluated API key |
| `FEATUREHUB_SERVER_API_KEY` | A server-evaluated API key, used if there is no client-evaluated one |
| `FEATUREHUB_CONNECT_TYPE` | `streaming`, `active` (polling) or `passive` (polling). Without it, the SDK polls if there is an interval, and otherwise streams |
| `FEATUREHUB_CONNECT_INTERVAL` | The polling interval: `0` to poll once, or at least `5s`. `active` and `passive` need it |
| `FEATUREHUB_POLLING_REQ_TIMEOUT` | How long a poll may take. Default `12s` |
| `FEATUREHUB_SSE_CONNECT_TIMEOUT` | How long connecting a stream may take. Default `10s` |
| `FEATUREHUB_SSE_READ_TIMEOUT` | How long a stream may be silent before it is reconnected. Default `5m`; if you set it, use more than that |
| `FEATUREHUB_SSE_INITIAL_RETRY_DELAY` | The wait before a stream is first reconnected. Default `1s` |
| `FEATUREHUB_SSE_MAX_RETRY_DELAY` | The longest wait. Default `30s` |
| `FEATUREHUB_SSE_BACKOFF_MULTIPLIER` | How much the wait grows after each failure. Default `2` |

A `FEATUREHUB_CONNECT_TYPE` or `FEATUREHUB_CONNECT_INTERVAL` that is not valid raises an `ArgumentError` when the config connects. The others are logged and ignored.

`FEATUREHUB_POLL_INTERVAL`, `FEATUREHUB_POLLING_INTERVAL` (both in seconds, without a unit) and `FEATUREHUB_POLL_HTTP_TIMEOUT` still work, but are deprecated. The intervals are ignored if either `FEATUREHUB_CONNECT_` variable is set.

#### Extra headers

To send headers of your own with every request to FeatureHub, such as for an API gateway, set them before `init`:

```ruby
config.extra_headers = { "X-Gateway-Key" => ENV.fetch("GATEWAY_KEY") }
```

`x-featurehub`, `If-None-Match` and `Last-Event-ID` belong to the SDK, and are left out.

#### Your own edge service

To get features some other way, give the config something that creates a subclass of `FeatureHub::Sdk::EdgeService`. It overrides `poll` and `close`, and gives what it receives to `repository.notify`.

`repository.notify` cannot tell which connection called it. If yours has been replaced, whatever it still gives to `notify` is taken to be the new one's, so stop calling it once `close` has been called. If one can be replaced while it is still being made, by another thread that calls `force_new_edge_service`, say, use a receiver there too, as below, with `""` as the header for a client-evaluated key. A receiver ignores everything once its connection has been replaced.

With a server-evaluated key it also overrides `context_change(header)`, which is called when a context is built. **Use `repository.receiver_for(header)` there, not `repository.notify`**, with a new receiver for each request or connection. A receiver ignores everything once the user's attributes have changed, so features that arrive late are never taken for those of the new ones:

```ruby
class MyEdgeService < FeatureHub::Sdk::EdgeService
  def context_change(header)
    receiver = repository.receiver_for(header)
    receiver.notify("features", fetch_features(header), "my-edge")
  end
end

config.edge_service_provider(->(*args) { MyEdgeService.new(*args) })
```

If you call `force_new_edge_service`, the new one is given the header of the context that was built last through `carry_on(header)`. Keep it, and send it with the first request. Your code can return the same object again if it can start again after `close`, but only if `close` waits for anything it is still receiving: whatever arrives later is taken to be the new connection's. No other thread may connect until that `close` has returned, either, by calling `config.init` or `new_context`, say. If you cannot be sure of both, return a new object each time. The SDK's own edge services cannot, so create a new one of those each time.

### 3. Check readiness and request feature state

```ruby
if config.repository.ready?
  # safe to evaluate features
end
```

See [Readiness](#readiness) below for details on incorporating this into health checks.

## Evaluating features

### Without a context (no rollout strategies)

```ruby
if config.new_context.build.feature("FEATURE_TITLE_TO_UPPERCASE").flag
  "HELLO WORLD"
else
  "hello world"
end
```

### With a context (rollout strategies)

Build a context with the attributes you want to use for strategy evaluation, then call `build` to push them to the server (server-evaluated keys, which need polling: with streaming, `build` raises an `ArgumentError`) or trigger a poll (client-evaluated keys):

```ruby
ctx = config.new_context
             .user_key(current_user.id)
             .country("australia")
             .platform("ios")
             .version("2.3.1")
             .attribute_value("plan", "premium")
             .build

if ctx.feature("FEATURE_TITLE_TO_UPPERCASE").flag
  # ...
end
```

> **With a server-evaluated key, use one user, one config and one context: never, ever more.** A server that handles many users, as most web applications do, needs a client-evaluated key.

That user's attributes may change: set them and call `build` again, which waits for the new features, for up to `FEATUREHUB_POLLING_REQ_TIMEOUT` (12 seconds by default). Features that arrive later are still used. If the attributes change again while `build` is waiting, it waits for the newest ones' features. Until they arrive, or if the request fails, features read through the context are not set (`set?` is false, and values are `nil`) and `config.repository.ready?` is false.

The first context you build says who the user is. Building one with another user key raises an `ArgumentError`, and the context goes back to what it was. **Having no user key counts as another user**, so give the user key the first time you call `build`. If someone signs in, signs out, or another user takes over, close the config and create a new one.

#### Well-known context attributes

| Method | ContextKey |
|---|---|
| `user_key(value)` | `:userkey` |
| `session_key(value)` | `:session` |
| `country(value)` | `:country` |
| `platform(value)` | `:platform` |
| `device(value)` | `:device` |
| `version(value)` | `:version` |

#### Custom attributes

```ruby
ctx.attribute_value("contract_ids", [2, 17, 45])
```

#### `assign` — bulk-set attributes from a hash

`assign` accepts a hash, maps well-known keys to their dedicated setters, and merges anything else as a custom attribute:

```ruby
ctx.assign(
  userkey: current_user.id,
  country: "nz",
  plan: "enterprise"
)
```

String keys are also accepted (`"userkey"` and `:userkey` are equivalent).

#### Construct a context with initial attributes

Pass a hash directly to `new_context` via the repository, or pre-populate at construction time:

```ruby
ctx = FeatureHub::Sdk::ClientContext.new(repository, { userkey: "u1", country: "nz" })
```

#### One-off feature evaluation with inline attributes

If you only need to check one feature and do not want to build a context, you can pass attributes directly to `feature`:

```ruby
# On the config (delegates to the repository)
config.feature("SUBMIT_COLOR_BUTTON", { country: "nz" }).string

# Or directly on the repository
config.repository.feature("SUBMIT_COLOR_BUTTON", { country: "nz", userkey: "u1" }).string
```

This creates a temporary `ClientContext` internally and evaluates the feature through it.

#### `value` — get a raw value with a default

`value(key, default_value = nil, attrs = nil)` returns the feature's value directly, or `default_value` if the feature does not exist:

```ruby
# Simple lookup with a fallback
color = config.value("SUBMIT_COLOR_BUTTON", "blue")

# With inline attributes for strategy evaluation
color = config.value("SUBMIT_COLOR_BUTTON", "blue", { country: "nz" })

# Also available on the repository directly
color = config.repository.value("SUBMIT_COLOR_BUTTON", "blue")
```

#### Feature value accessors

| Method | Returns |
|---|---|
| `.flag` / `.boolean` | `bool?` |
| `.string` | `String?` |
| `.number` | `Float?` |
| `.raw_json` | `String?` (raw JSON string) |
| `.json` | `Hash?` (parsed JSON) |
| `.enabled?` | `bool` (true if flag is on) |
| `.set?` | `bool` (true if a value has been set) |
| `.exists?` | `bool` (true if the feature exists in the repository) |
| `.present?` | `bool` (alias for `exists?`) |

## Feature interceptors

Interceptors let you override feature values at runtime without changing the repository. They are evaluated before rollout strategies.

### Environment variable interceptor

Override any feature at runtime using environment variables:

```
FEATUREHUB_OVERRIDE_FEATURES=true
FEATUREHUB_MY_FEATURE=true
FEATUREHUB_SUBMIT_COLOR_BUTTON=green
```

```ruby
config.repository.register_interceptor(FeatureHub::Sdk::EnvironmentInterceptor.new)
```

The value is converted to the feature's type. For a boolean, `true` (in any case) is true and anything else is false. A value that is not a number does not override a number.

### Local YAML interceptor

Override features from a YAML file. Useful during development or testing:

```yaml
# featurehub-overrides.yaml
flagValues:
  MY_FEATURE: true
  SUBMIT_COLOR_BUTTON: green
  MAX_RETRIES: 3
```

All options are passed as a single hash:

```ruby
# Default file path (featurehub-features.yaml or FEATUREHUB_LOCAL_YAML env var)
config.repository.register_interceptor(FeatureHub::Sdk::LocalYamlValueInterceptor.new)

# Explicit file path
config.repository.register_interceptor(
  FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: "path/to/overrides.yaml")
)

# Watch for file changes and reload automatically
config.repository.register_interceptor(
  FeatureHub::Sdk::LocalYamlValueInterceptor.new(watch: true, watch_interval: 5)
)

# With a custom logger
config.repository.register_interceptor(
  FeatureHub::Sdk::LocalYamlValueInterceptor.new(filename: "overrides.yaml", logger: my_logger)
)
```

Supported options: `:filename`, `:watch` (default: `false`), `:watch_interval` (seconds, default: `5`), `:logger`.

A value is converted to the feature's type, so `"true"` overrides a boolean, `42` a string (as `"42"`), and a map or list a JSON feature (as JSON text). A value that cannot be converted, such as `hello` for a number, does not override the feature. Neither do values for features that do not exist, or that are locked.

## Offline / local-only mode with LocalYamlStore

`LocalYamlStore` loads features from a YAML file directly into the repository, with no Edge connection required. It uses the same file format as `LocalYamlValueInterceptor`. This is useful for tests, CI environments, or services that manage their own feature state.

```yaml
# features.yaml
flagValues:
  MY_FLAG: true
  SUBMIT_COLOR_BUTTON: green
  MAX_RETRIES: 3
  PRICING_CONFIG:
    base: 9.99
    tiers: [19.99, 49.99]
```

```ruby
repository = FeatureHub::Sdk::FeatureHubRepository.new

# Default file path (featurehub-features.yaml or FEATUREHUB_LOCAL_YAML env var)
store = FeatureHub::Sdk::LocalYamlStore.new(repository)

# Explicit file path
store = FeatureHub::Sdk::LocalYamlStore.new(repository, filename: "features.yaml")

repository.feature("MY_FLAG").flag        # => true
repository.value("SUBMIT_COLOR_BUTTON")   # => "green"
```

The file path defaults to the `FEATUREHUB_LOCAL_YAML` environment variable, or `featurehub-features.yaml`. Complex values (hashes, arrays) are serialised to a JSON string and stored as a `JSON` feature type. Pass `logger:` to be told why a file could not be read.

If you also connect to FeatureHub, its features replace those from the file when they arrive. A `LocalYamlStore` created after that is ignored, with a warning in the log. If the features came from Redis or Memcache because FeatureHub could not be reached, though, a `LocalYamlStore` created later replaces them until FeatureHub answers or the stored features change, so create it before the shared store. To override FeatureHub's features, use `LocalYamlValueInterceptor`.

## Caching feature state in Redis

`RedisSessionStore` shares one copy of an environment's features between processes in Redis. When it is created it loads any stored features into the repository, so they are available before FeatureHub answers. It then follows live updates and writes the changes back, including features that have been removed. A background timer picks up what other processes have written.

It needs a client-evaluated API key. Server-evaluated features belong to one context, so they must not be shared: with a server-evaluated key, several API keys, or none, the store logs an error and does not attach, and the SDK carries on without it. `store.connected?` tells you whether it attached.

Pass a `FeatureHubConfig` as the second argument. The store registers itself as a raw update listener, so you do not need to.

**Create the store before you connect to FeatureHub**, which is before `config.init` and before the first context is built. One that is created later still attaches, but it may have missed what FeatureHub has already sent, such as a feature's new key.

```ruby
# Requires the 'redis' gem: gem 'redis', '~> 5'
store = FeatureHub::Sdk::RedisSessionStore.new(
  "redis://localhost:6379",
  config,                         # FeatureHubConfig, NOT config.repository
  {
    prefix:             "myapp",  # Redis key prefix (default: "featurehub")
    db:                 0,        # Redis DB index (default: 0)
    refresh_timeout:    300,      # Seconds between checks for other processes' writes (default: 300)
    backoff_timeout:    500,      # Milliseconds to wait before retrying a write (default: 500)
    retry_update_count: 10,       # Maximum attempts per write (default: 10)
    logger:             my_logger # Optional logger
  }
)

# Shut down cleanly (config.close does this too)
store.close
```

You can also pass an existing `Redis` client instead of a connection string. The store does not close a client it was given:

```ruby
redis = Redis.new(url: "redis://localhost:6379", db: 1)
store = FeatureHub::Sdk::RedisSessionStore.new(redis, config)
```

What a client of your own logs is up to you. The SDK does not change its settings, so any logging or tracing you have added to it, such as `redis-client` middleware, can record the commands and the features in them, and perhaps the Redis address and password.

You can also pass a `RedisSessionStoreOptions` object directly:

```ruby
opts = FeatureHub::Sdk::RedisSessionStoreOptions.new(prefix: "myapp", db: 2)
store = FeatureHub::Sdk::RedisSessionStore.new("redis://localhost:6379", config, opts)
```

Redis keys used, always written together in a `WATCH`/`MULTI`/`EXEC` transaction, so concurrent writers merge their changes rather than overwrite each other's:
- `{prefix}_{environment_id}` — JSON-encoded array of all feature states
- `{prefix}_{environment_id}_sha` — SHA256 fingerprint used for cross-process change detection

- Redis Cluster is not supported, as it may keep the two keys on different nodes.
- In a web server that forks, create the store in the post-fork hook: a refresh timer started before the fork does not run in the workers.

## Caching feature state in Memcache

`MemcacheSessionStore` shares one copy of an environment's features between processes in Memcache. When it is created it loads any stored features into the repository, so they are available before FeatureHub answers. It then follows live updates and writes the changes back, including features that have been removed. A background timer picks up what other processes have written.

It needs a client-evaluated API key. Server-evaluated features belong to one context, so they must not be shared: with a server-evaluated key, several API keys, or none, the store logs an error and does not attach, and the SDK carries on without it. `store.connected?` tells you whether it attached.

Pass a `FeatureHubConfig` as the second argument. The store registers itself as a raw update listener, so you do not need to.

**Create the store before you connect to FeatureHub**, which is before `config.init` and before the first context is built. One that is created later still attaches, but it may have missed what FeatureHub has already sent, such as a feature's new key.

```ruby
# Requires the 'dalli' gem, version 4 or 5: gem 'dalli', '~> 5'
store = FeatureHub::Sdk::MemcacheSessionStore.new(
  "localhost:11211",
  config,                         # FeatureHubConfig, NOT config.repository
  {
    prefix:             "myapp",  # Key prefix (default: "featurehub")
    refresh_timeout:    300,      # Seconds between checks for other processes' writes (default: 300)
    backoff_timeout:    500,      # Milliseconds to wait before retrying a write (default: 500)
    retry_update_count: 10,       # Maximum attempts per write (default: 10)
    logger:             my_logger # Optional logger
  }
)

# Shut down cleanly (config.close does this too)
store.close
```

You can also pass an existing `Dalli::Client` instead of a connection string. The store does not close a client it was given:

```ruby
dalli = Dalli::Client.new("localhost:11211", serializer: JSON)
store = FeatureHub::Sdk::MemcacheSessionStore.new(dalli, config)
```

**Dalli's own log:** Dalli has one logger for the whole process. If you set `Dalli.logger`, or use Rails, the SDK leaves it as it is. Dalli can then write there the server's address, the Memcache user name, item keys, and errors in full with whatever text the server sent. If this matters, give Dalli a logger that leaves these out. If you have not set one, the store turns Dalli's log off when it opens the client from a connection string. If you pass a client of your own, Dalli writes to standard output by default.

The features are one item, `{prefix}_{environment_id}_features`: an uncompressed JSON array of all feature states that never expires. Every write is a compare-and-set of the whole item, so concurrent writers merge their changes rather than overwrite each other's, and an evicted item is written again in full by the next change.

- Memcache limits an item to 1 MB by default. If your features are larger, the store logs an error and does not write them. To raise the limit, set both memcached's `-I` option and Dalli's `value_max_bytes`.
- In a web server that forks, create the store in the post-fork hook: a refresh timer started before the fork does not run in the workers.

## Your logger

A logger that you give the SDK is called while the SDK is in the middle of things, so it must not wait for another thread that uses the SDK: both could wait for ever. Writing to a file, to standard output or to a queue is fine.

## Read-only mode

A process can get its features from Redis or Memcache alone, with no connection to FeatureHub. This suits processes that are short-lived or one of many, that cannot reach FeatureHub, or whose store credentials only allow reading:

```ruby
config = FeatureHub::Sdk::FeatureHubConfig.read_only("default/environment-id/key*secret")
store = FeatureHub::Sdk::RedisSessionStore.new("redis://localhost:6379", config, { refresh_timeout: 10 })
config.init

config.new_context.user_key("user-123").build.feature("MY_FLAG").boolean
```

**Something else has to keep the store up to date:** at least one process that connects to FeatureHub and has the same kind of store, without read-only mode, for the same environment, with the same `prefix` and the same Redis or Memcache.

- The API key has to be client-evaluated. It names the environment, and is not sent anywhere. If you leave it out, `FEATUREHUB_CLIENT_API_KEY` is used. `FEATUREHUB_EDGE_URL` and the polling settings are ignored.
- The store is read when it is created, and then every `refresh_timeout` seconds: 5 by default in this mode, not 300.
- The store is never written to. Redis credentials need only `GET` and `MGET`, and what your client needs to connect.
- `config.repository.ready?` is false until features have been read. If there are none yet, or the store is out of reach, it keeps looking. Once ready, it keeps the features it has if the store fails or is emptied.
- With a `LocalYamlStore` as well, the features from Redis or Memcache replace those from the file once they have been read. A `LocalYamlStore` created after that is ignored. To override them locally, use `LocalYamlValueInterceptor`.
- As there is no other source of features, a mistake raises an `ArgumentError` rather than being logged: no API key, one without an environment id, a server-evaluated key, no store, or a `refresh_timeout` that is not more than 0.
- In a web server that forks, create the config and the store in the post-fork hook.

## Custom raw update listeners

`RawUpdateFeatureListener` is a base class you can subclass to observe every raw feature update that flows through the repository, regardless of source. Register an instance with the repository (or config) and override only the callbacks you need:

```ruby
class MyAuditListener < FeatureHub::Sdk::RawUpdateFeatureListener
  def process_updates(features, source)
    features.each { |f| Rails.logger.info("bulk update from #{source}: #{f["key"]}") }
  end

  def process_update(feature, source)
    Rails.logger.info("single update from #{source}: #{feature["key"]}")
  end

  def delete_feature(feature, source)
    Rails.logger.warn("deleted from #{source}: #{feature["key"]}")
  end
end

config.register_raw_update_listener(MyAuditListener.new)
```

Callbacks are dispatched asynchronously via `Concurrent::Future`, one at a time. One that takes long holds up your other listeners, but not a `RedisSessionStore` or `MemcacheSessionStore`. The `source` parameter will be `"streaming"`, `"polling"`, `"local-yaml"`, `"redis-store"`, `"memcache-store"`, or `"unknown"`.

**A store of your own:** if you write one that gives features to `repository.notify`, end the name of its source with `-store`, such as `"my-cache-store"`. Features from any other source, except `"local-yaml"`, are taken to be what FeatureHub sent, so they could remove features that it did send, and would be written to your Redis or Memcache store.

All listeners are closed automatically when `config.close` or `repository.close` is called.

## Changing features

For tests and tools, a feature's value or lock can be changed in FeatureHub. The API key's service account needs permission to change the value, lock or unlock:

```ruby
updater = config.feature_updater # or FeatureHub::Sdk::FeatureUpdater.new(edge_url, api_key)

updater.update("BANNER_TEXT", value: "Summer sale")
updater.update("CHECKOUT_OPTIONS", value: { "gift_wrap" => true }) # a JSON feature
updater.update("BANNER_TEXT", value: "Winter sale", lock: false)   # unlock it and change it
updater.update("BANNER_TEXT", lock: true)
result = updater.update("BANNER_TEXT", clear: true)                # leave it without a value

result.success? # true if it was changed, or was like that already
result.outcome  # :applied, :unchanged, :invalid, :forbidden, :not_found, :not_possible, :unavailable or :failed
result.status   # the HTTP status, nil if there was no response
```

A failure is not raised or tried again. If the outcome is `:unavailable`, `result.retry_after` can say how many seconds to wait. The change does not appear in this process at once: it arrives as any other update does.

## Using inside popular web servers

Most popular web servers fork processes to handle traffic. Forking kills the Edge connection but preserves the cached repository. Call `force_new_edge_service.poll` in your framework's post-fork hook to create a new connection and start it. Contexts you have already built carry on with the new connection:

```ruby
config.force_new_edge_service.poll
```

#### Passenger

In `config.ru`:

```ruby
if defined?(PhusionPassenger)
  PhusionPassenger.on_event(:starting_worker_process) do |forked|
    App.settings.fh_config.force_new_edge_service.poll if forked
  end
end
```

#### Puma

```ruby
on_worker_boot do
  App.settings.fh_config.force_new_edge_service.poll
end
```

#### Unicorn

```ruby
after_fork do |_server, _worker|
  App.settings.fh_config.force_new_edge_service.poll
end
```

#### Spring

```ruby
Spring.after_fork do
  App.settings.fh_config.force_new_edge_service.poll
end
```

## Extracting and restoring state

You can snapshot the repository state and reload it later (e.g. as a warm-start cache):

```ruby
require 'json'

# Snapshot
state = config.repository.extract_feature_state
save(state.to_json)

# Restore
config.repository.notify(:features, JSON.parse(read_state))
```

## Readiness

It is recommended to include the repository's ready state in your health/readiness check. The repository becomes ready once it has received its first successful update, and stays ready even through temporary connection loss. It is only not ready if the API key is invalid or no state has ever been received:

```ruby
config.repository.ready?
```

There are two reasons why FeatureHub will send no more updates. The features the repository has can still be used:

```ruby
config.connection_failed?  # FeatureHub rejected the connection, such as for an invalid API key
config.environment_stale?  # FeatureHub will not update this environment's features again

config.add_connection_listener do |event| # :connection_failed or :environment_stale
  Rails.logger.error("no more feature updates: #{event}")
end
```

A listener is called once for each, or at once if it has already happened, but not if there is a new connection by then. `config.force_new_edge_service.poll` starts again with a new connection.

## Examples

Check our example Sinatra app [here](https://github.com/featurehub-io/featurehub-ruby-sdk/tree/main/example/sinatra).
