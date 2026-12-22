## [2.2.1] - 2026-12-22

- fix: a server-evaluated context with more than one attribute was sent to Edge as a single attribute. The
`x-featurehub` header joined attributes with `&`, but Edge splits it on `,`, so `userkey=fred&country=nz` was
read as the user key `fred&country=nz` and rollout strategies matched against the wrong context. Only the first
value of a multi-valued attribute was sent, too.
- the `x-featurehub` header and `contextSha` are now built exactly as the FeatureHub protocol specifies, so every
SDK sends the same values for the same context: keys and values are encoded as JavaScript's `encodeURIComponent`
does (a space is `%20`, no longer `+`), attributes are sorted, and an empty context sends `contextSha=0` and no
header.
- fix: `MemcacheSessionStore` never saved live updates, as it did not register itself with the repository. It now
does, so remove any `register_raw_update_listener` call you made for it.
- fix: `MemcacheSessionStore` could overwrite another process's features after losing a race to write, leave its two
items disagreeing, and store a partial set of features after an eviction. It now keeps the features in one item,
`{prefix}_{environment_id}_features`, written only by compare-and-set. The previous two items are no longer used, and
can be deleted.
- `MemcacheSessionStore` removes features that are no longer in FeatureHub, merges with other processes' writes
when it retries, loads the stored features before its constructor returns, and has `connected?`. It logs an error and
does not attach with a server-evaluated API key, or without an API key.
- fix: `RedisSessionStore` kept features that had been removed from FeatureHub, and dropped its own updates once another
process had written, until its next refresh. It now removes them, and merges with the other process's features.
- `RedisSessionStore` now has the same behaviour as `MemcacheSessionStore` above: it loads the stored features before its
constructor returns, writes every feature back if Redis has been emptied, has `connected?`, and does not attach with a
server-evaluated API key, or without an API key. Its SHA is of the features in id order, as in the other SDKs. The keys
and format have not changed. The README no longer suggests a Redis Cluster client, which is not supported.
- fix: deleting a feature the repository held raised an error, so raw update listeners (and so the Redis and Memcache
stores) were never told of it.
- fix: raw update listeners are given updates one at a time, in the order they arrived.

## [2.1.1] - 2026-05-01

- expose Feature Properties capability
- wrap poll in case of transient timeout or similar error to allow it to continue

## [2.1.0] - 2026-04-14
        
- Once the Config is closed it won't reopen
- Added Memcache cache that operates on the same general principles as Redis.
It requires Dalli to be available in your dependencies at least 4.x.
- The requirement for faraday 2+ has been relaxed, just faraday is now required in
the gemspec. It has been tested with 2 and 1.
- Redis session store has been updated so it only uses two keys

## [2.0.1] - 2026-03-27

- Remove `FeatureHub::Sdk.default_logger`; logger now defaults to `nil` instead of a stdout DEBUG logger
- Replace all `logger.` calls with `logger&.` so a nil logger is silently ignored

## [2.0.0] - 2026-03-22

- Refactor FeatureState to FeatureStateHolder to be consistent with other SDKs
- Add FeatureValueType to reduce duplication
- Add local YAML file interceptor with an optional timer to watch for changes
- Add `RawUpdateFeatureListener` base class so custom listeners can react to raw edge updates (including update source tracking)
- Add `LocalYamlStore`: load features from a local YAML file without an Edge server, as an alternative to the value interceptor
- Add `RedisSessionStore`: persist features in Redis so they survive process restarts and are shared across processes (client-evaluated only)
- Support punch-through context evaluation for external stores so per-request context attributes are applied even when features come from Redis or YAML
- Add `value` accessor to `FeatureStateHolder` as a convenience shortcut alongside the typed accessors
- Edge services now explicitly close the repository on shutdown

## [1.3.0] - 2026-01-11

- update gem dependencies
- bump minimum ruby version to 3.2

## [1.2.3] - 2024-01-12

- fix for Interceptor contributed by Lukas

## [1.2.2] - 2023-08-07

- Changed the log levels for API logging to debug
- Widened the possible transitive dependencies

## [1.2.1] - 2022-11-21

- Minor bug fixes (Chris Spalding)

## [1.2.0] - 2022-10-14

- Fixing polling client for server eval
- Added in tests for polling client
- Added in server eval for streaming client
- Added expired environment support for polling and streaming
- Added cache busting for server eval polling client
- 

## [1.1.0] - 2022-10-12

- Adds support for array values in flag evaluation contexts via [this PR](https://github.com/featurehub-io/featurehub-ruby-sdk/pull/12)

## [1.0.0] - 2022-06-06

- Initial release, feature complete
