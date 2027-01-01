## [2.3.0] - 2026-12-22

**Rollout strategies are evaluated differently, so client-evaluated features can give some users a different value than
2.2.0 did.** See "Rollout strategies" below before you upgrade.

New:

- read-only mode: `FeatureHubConfig.read_only(api_key)` gets features only from a `RedisSessionStore` or
`MemcacheSessionStore`. It makes no connection to FeatureHub, never writes to the store, and reads it every 5 seconds
unless `refresh_timeout` is given. Another process has to keep the store up to date.
- passive polling: `use_passive_polling_edge_service(interval)` polls when it starts, and after that only when a feature is
asked for.
- a polling interval of 0 polls once. It used to raise an error.
- `FEATUREHUB_CONNECT_TYPE` and `FEATUREHUB_CONNECT_INTERVAL` choose how to connect, and `FEATUREHUB_POLLING_REQ_TIMEOUT`
and the `FEATUREHUB_SSE_` variables set timeouts and retries, as in the other SDKs. `FEATUREHUB_POLL_INTERVAL`,
`FEATUREHUB_POLLING_INTERVAL` and `FEATUREHUB_POLL_HTTP_TIMEOUT` still work, but are deprecated.
- `use_streaming_edge_service` streams, whatever the environment variables say.
- `extra_headers=` sends headers of your own with every request to FeatureHub.
- `repository.receiver_for(header)`, for an edge service of your own that sends a server-evaluated context: it ignores what
arrives for the user's old attributes once they have changed. See "Your own edge service" in the README.
- `connection_failed?`, `environment_stale?` and `add_connection_listener` say when there will be no more updates.
- `feature_updater`, and `FeatureUpdater`, change a feature's value or lock in FeatureHub, for tests and tools.

Server-evaluated API keys:

- fix: building a context with attributes raised a `NoMethodError` when streaming, which is the default. Streaming cannot
send a context, so it now raises an `ArgumentError` that says to use polling.
- if both `FEATUREHUB_CLIENT_API_KEY` and `FEATUREHUB_SERVER_API_KEY` are set, the client-evaluated key is used. It used
to raise an error.
- fix: a server-evaluated context with more than one attribute was sent to Edge as a single attribute. The
`x-featurehub` header joined attributes with `&`, but Edge splits it on `,`, so `userkey=fred&country=nz` was
read as the user key `fred&country=nz` and rollout strategies matched against the wrong context. Only the first
value of a multi-valued attribute was sent, too.
- the `x-featurehub` header and `contextSha` are now built exactly as the FeatureHub protocol specifies, so every
SDK sends the same values for the same context: keys and values are encoded as JavaScript's `encodeURIComponent`
does (a space is `%20`, no longer `+`), attributes are sorted, and an empty context sends `contextSha=0` and no
header.
- very small and very large numbers in the header are written as JavaScript writes them, and so is a `BigDecimal`: 12345.67,
not 0.1234567e5.

- a server-evaluated key is for one user, and this is now enforced: building a context with another user key raises an
`ArgumentError`, and the context goes back to what it was. Having no user key counts as another user, so give the user key
the first time you call `build`. For another user, close the config and create a new one.
- fix: after the user's attributes changed, a feature could keep its old value if the new one had a lower version, and
single updates were mixed with the old features.
- fix: if the user's attributes changed and changed back, a late answer to the first request could be used.
- fix: building a context that has the same attributes as the one before left the repository not ready. It now waits for
the features if they are being fetched, and asks again if they could not be.
- fix: `build` waits for no longer than `FEATUREHUB_POLLING_REQ_TIMEOUT` in all, and stops waiting when the config is
closed. If the context is changed again meanwhile, it waits for the newest one's features.
- fix: after `force_new_edge_service`, as in a web server's post-fork hook, the first request did not have the user's
attributes, so features were those of nobody until a context was built again.
- fix: if two threads built the same new context at once, the repository could stay not ready though its features had
arrived.
- fix: with passive polling, reading a feature before the first context was built asked FeatureHub for nobody's features.
It now makes no request.
- fix: polling could stop for good if the user's attributes changed just as the request for the old ones was rejected.
- fix: if two requests for the same attributes were made at once, the earlier one's answer could replace the later one's.
- fix: a context value that is not marked as UTF-8, as in a Rack header, is taken to be UTF-8.

Redis and Memcache stores:

- they do not attach if the config has several API keys, and log an error, as they hold one environment's features.
- fix: `MemcacheSessionStore` never saved live updates, as it did not register itself with the repository. It now
does, so remove any `register_raw_update_listener` call you made for it.
- fix: `MemcacheSessionStore` could overwrite another process's features after losing a race to write, leave its two
items disagreeing, and store a partial set of features after an eviction. It now keeps the features in one item,
`{prefix}_{environment_id}_features`, written only by compare-and-set. The previous two items are no longer used, and
can be deleted. While you upgrade, processes on 2.2.0 and on 2.3.0 do not share features through Memcache.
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
- fix: the Redis and Memcache stores did not always give this process what they had merged from another one. Their
refresh now does, and cannot undo an update from FeatureHub that arrives at the same time.
- the Redis and Memcache stores write only FeatureHub's features, not those of a local YAML file. If FeatureHub's
features arrive before a store is created or has read what is stored, they are written over the stored ones.
- fix: if the Redis and Memcache stores could not remove a deleted feature, their next refresh could bring it back. It
now stays deleted, and the next write removes it.
- fix: a damaged set of stored features, such as `[{}]`, removed every feature. It is now ignored until it is repaired, or
FeatureHub's features are written over it. If only some entries are damaged, the others are used.
- fix: if Redis or Memcache could not be reached at the start, features that had been removed from FeatureHub stayed there.
- fix: a stored copy of a feature could undo a change of its key, type, lock, value or rollout strategies, if it had the
same version as FeatureHub's.
- fix: a change that could not be written to the store could be lost, or a removed feature could come back, when
FeatureHub next sent every feature.
- fix: if every feature that FeatureHub sent first could not be written to the store, the next refresh replaced them with
the stored ones, and features that FeatureHub had removed stayed in the store. If they arrived before
the store was first read, or nothing has ever been stored, each refresh now tries to write them again. Otherwise the
next update from FeatureHub does.
- fix: a single feature that arrived before FeatureHub had sent every feature could be stored with an older version, or be
replaced by a stored copy of the same version if it arrived before the store was created.
- fix: a feature whose version is not a number made the whole update fail. It is now skipped, like one without a version.
- fix: a process whose first update was a single feature could wait for `refresh_timeout` to load the stored features.
- fix: a single feature that arrived while the store was empty was lost when another process stored every feature.
- fix: a feature that another process had stored and then deleted could come back, if this process had failed to store it.
- fix: a feature that was renamed in FeatureHub stayed in the store under its old key until it changed again. The next
change of any feature now stores the new key, or type if that was changed. The rename alone is not a reason to write, as
it does not change the version.
- fix: if the store was emptied, a feature that FeatureHub had sent again with only its lock changed, say, was written as it
was before.
- fix: if the store was emptied, a feature that another process had stored with a new key was written with its old one.

Rollout strategies are now evaluated by the same rules as FeatureHub Edge (rollout strategies 2.0.0):

- fix: of several percentage rollouts, only the first was ever used. With 20% and then 30%, nobody was given the
second value; now 30% of users are.
- fix: `attribute_value(key, [])` removed the attribute, so a date rule used the current time. It now has no value, and the
rule does not match. `nil` still removes it.
- fix: date-time rules never matched. Dates and date-times are now read as ISO-8601, always in UTC, and compared to the
second.
- fix: versions were ordered alphabetically, so 1.10.0 was lower than 1.9.0. They now follow Semantic Versioning,
pre-releases included, and "includes" and "excludes" accept ranges such as `^1.2.0` or `>=1.0.0 <2.0.0`.
- fix: a value that made no sense for a rule, such as an invalid version or IP address, raised an error. It now does not
match, "not equals" and "excludes" included.
- fix: a boolean or a number given to a rule for text, versions or IP addresses raised an error. It is now read as its
text, as FeatureHub reads it, so `1.5` is the version 1.5.0.
- "not equals" and "excludes" need all of a user's values to pass, where one was enough. Someone who is both `admin` and
`viewer` is now excluded by "excludes admin".
- numbers support only "equals", "not equals" and the greater and less comparisons; other conditions never match.
- IP address rules support only IPv4: an IPv6 address or block never matches, "not equals" and "excludes" included.
- regular expressions are read as JavaScript reads them, as in Edge. `^` and `$` are the ends of the whole value, not of a
line, and patterns such as `^[\w-.]+$` or `^\k<a>$`, which never matched, now do. Ruby's own syntax, such as `(?i)`,
never matches. A group's name can be any JavaScript identifier, Unicode escapes included. One difference is left: `.` and `[^]` match an emoji, which is
two characters in JavaScript.
- a date or time that is not real, such as `24:00:00`, never matches.
- fix: a percentage rollout by an attribute given as an empty list, or as a list of only `false`, `0` or `""`, was worked
out as if there were no attribute.
- the `sem_version` gem is no longer a dependency.

Connecting to FeatureHub:

- fix: API keys, an Edge URL's query string, user and password, and a Redis or Memcache address's password could be in logs
and in errors. They no longer are. Of an error from a server, another library or a YAML file, only its kind is logged,
with any status number, Redis error code or line number, as its text can repeat them.
- an error reporter that records local variables with an error no longer gets an API key, or a URL with a password, from
the SDK's own errors.
- problems with a stream go to the config's logger. `ld-eventsource` wrote them to standard output.
- if `MemcacheSessionStore` is given an address, and `Dalli.logger` has not been set, Dalli's own log is turned off. It
wrote the account's name and errors to standard output. The store still logs its errors. Set `Dalli.logger` to keep it.
- fix: polling with several API keys only sent the last one, so the other environments' features were missing.
- an Edge URL can end in `/features`, which is not repeated, and a `#fragment` in it is ignored. `apiKey`, `contextSha`,
`sdk_version` and `xfeaturehub` in its query string are not sent, as they are the SDK's own.
- fix: an Edge URL can have a query string, such as `https://edge.example.com/?tenant=acme`. It was put in the wrong
place in the URL, or changed. It is now sent as it is, but for characters that a URL cannot have, which are encoded.
- fix: polling sends the `*` of a client-evaluated key as it is, as the JavaScript SDK does, and no longer as `%2A`, so
that a CDN keeps one copy for both.
- fix: features removed from FeatureHub stayed in the repository until the process restarted. A full set of features now
removes those it does not have. With several API keys, their features are one set, and raw update listeners are
given them in one call.
- fix: a feature that was deleted and made again with the same key kept its old value until its version passed the old
one's, if both happened between two updates.
- fix: a change of only a feature's lock was ignored if its version was the same.
- fix: a change of only a feature's rollout strategies was ignored if its version was the same.
- fix: a late delete of a feature removed another that had been made again with the same key.
- fix: a single update that renamed a feature left it with its old key as well, and a delete with the old key did not remove
it from the new one.
- fix: with a server-evaluated key, polling stopped for good if the user's attributes changed while a request
was being made, and that request was rejected, or said that the environment is stale. The new attributes' request is now
made, and decides.
- fix: `x-featurehub`, `If-None-Match` and `Last-Event-ID` set in `Faraday.default_connection_options` were sent.
- fix: a raw update listener that raised an error kept the update from those registered after it.
- fix: a repository of your own that builds its context again while it is given that context's features no longer causes
another request, and one that changes the context during a timed poll no longer waits for the request timeout.
- fix: with passive polling, a repository of your own that read a feature while it was given features could cause requests
until Ruby ran out of stack. One that waited for another thread to build the context stopped polling for good. That thread
now waits for no longer than the request timeout, and the context is built once the repository has the features.
- an Edge URL whose host name has a `%` in it is refused as not valid, as it is most likely a mistyped password.
- fix: polling could keep the features of the previous context, or keep a response it could not read, as it sent their
ETag again.
- every 4xx response now stops polling or streaming for good, where only 400 and 404 stopped polling, and the next
`build` started it again. `config.force_new_edge_service.poll` starts a new connection.
- the polling interval is always the one you set. It is no longer changed by a `Cache-Control` header.
- fix: a server that sent `retry: 0` made streaming reconnect without waiting. It now waits at least half a second.
- fix: threads that created their first context at the same moment could each open a stream, and `config.close` closed
only one. There is now one connection, however many threads start it.
- fix: building a context after `config.close` connected again. Now nothing does, and a context made before
`config.force_new_edge_service` uses the new connection. An edge service that has been closed stays closed.
- fix: with a server-evaluated key, threads building the same context at the same moment each repeated its request if it
failed. They now share the one request, and building the context again makes another.
- fix: with a server-evaluated key, when the user's attributes changed, features kept their old values until the new ones
arrived, and for good if the request failed. They are now not set until then, so your defaults apply. Use a config and a
context for one user only: for another user, close the config and create a new one.
- fix: a stream closed while connecting, or waiting to retry, could stay open.
- a connection listener can wait for another thread that makes a new connection, changes the context or reads a feature.
Nothing in the SDK waits for a listener to finish. One of your raw update listeners no longer holds up a Redis or Memcache
store.
- fix: with an interval of 0, `config.init` did nothing if the first request had failed. In every polling mode it now asks
again, and so does building a context with no attributes with a server-evaluated key.
- fix: when a connection listener changed the user's attributes while they were already being changed, the older ones could
be asked for after the newer ones. The same could happen when two threads changed them at the same moment.
- fix: a store's copy of a feature from before it was renamed could take the feature's place, or remove another feature, if
its version was lower.
- features from any source whose name ends in `-store` are treated as a store's, and not as FeatureHub's. If you wrote a
store of your own, name its source that way.
- fix: when two threads replaced the connection at the same moment, the updates of the one in use could be ignored.
- what an edge service of your own reports while it is being made is ignored if it has been replaced by then. This needs
`repository.receiver_for`, as `repository.notify` cannot tell which connection called it.
- a logger must not wait for another thread that uses the SDK. See "Your logger" in the README.
- an edge service provider of your own that returns `nil` raises an `ArgumentError` that says so. `init` used to raise a
`NoMethodError`.
- fix: an edge service of your own that raised an error when it was given a context was not given it again until the
context changed.
- fix: an Edge URL that ended with more than one slash was not found.
- fix: streaming ignored FeatureHub saying that an environment is stale, or that the connection has failed.
- fix: a feature that did not say whether it was locked was treated as missing. A feature without a version or type is
skipped, rather than raising an error. This includes any that your tests give to `repository.notify`.

Environment variable overrides:

- fix: `EnvironmentInterceptor` always gave a string, so `enabled?` was false for a feature overridden with `true`. It now
gives the feature's type: `true` or `false` for a boolean, and a number for a number. A value that is not a number no
longer overrides a number.

Local YAML files:

- fix: a date in the file, such as `2026-01-31`, made all of it be ignored. It is now a string.
- fix: `LocalYamlStore.new(repository, filename: "features.yaml")`, as in the README, loaded nothing.
- fix: `LocalYamlValueInterceptor` gave a map or list as a Ruby object, so `json` raised an error. It is now JSON text, as
from FeatureHub.
- fix: `LocalYamlValueInterceptor` ignored a value of another type, even one that could be converted (`"true"` for a
boolean, `42` for a string). Text that is not valid JSON does not override a JSON feature.
- fix: `LocalYamlStore` gave its features a new id each time and version 1, so it could keep its value over FeatureHub's.
Its features now have a fixed id for each key, and version 0. A key without a value is a string rather than JSON.
- a `LocalYamlStore` created once FeatureHub has sent its features is ignored, and logs a warning.
- a file that cannot be read is logged as an error, if there is a logger. When watching, a change of size is noticed, and
deleting the file removes its overrides.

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
