# t3_client

Direct native Dart client for an existing T3 Code environment. It does not start
an agent, create a parallel conversation, use MCP, or proxy through DSH.

The supported wire contract is T3 orchestration protocol **2** with Effect
`RpcSerialization.layerJson`. The transport has no third-party dependencies.

Protocol reference: T3 Code commit
[`79bf7b20af7f6d35b8f3bb240e99a449e604a880`](https://github.com/pingdotgg/t3code/tree/79bf7b20af7f6d35b8f3bb240e99a449e604a880).
The implementation was checked against that revision's `packages/contracts/src/`
(`auth.ts`, `environment.ts`, `environmentHttp.ts`, `orchestrationV2.ts`, `rpc.ts`),
`packages/client-runtime/src/{authorization,rpc,connection}/`,
`apps/server/src/auth/RpcAuthorization.ts`, and its pinned Effect
`src/rpc/{RpcMessage,RpcSerialization}.ts`. This is an independent Dart protocol
implementation, not a vendored TypeScript runtime. See `NOTICE` for attribution.

## Connect

```dart
final client = T3Client(
  baseUri: Uri.parse('https://my-t3-host.example'),
  expectedEnvironmentId: savedEnvironmentId,
);
// First connection: credential must be a pairing credential the user supplied.
final token = await client.pair(credential: pairingCredential);
// Save token.toJson() only in secure credential storage. Otherwise restore with:
// client.restoreToken(T3AccessToken.fromJson(savedToken));
await client.connect();
final shell = await client.shellSnapshot();
final detail = await client.threadSnapshot(existingThreadId);
final subscription = client.subscribeThread(
  existingThreadId,
  afterSequence: detail['snapshotSequence'] as int,
).listen(applyThreadUpdate, onError: showConnectionError);
```

`connect` fetches and checks the descriptor before sending credentials, checks the
session, mints a short-lived RPC ticket, opens `/ws`, and verifies the socket's
`server.getConfig` environment. `serverConfig` then contains the raw configuration.
The access token is never put in a URL. Pairing uses the official form-encoded
OAuth token exchange. A token issued before a later session-lookup failure remains
available as `client.token`: the one-time pairing must not be blindly repeated.

HTTPS uses the platform certificate verification with no bypass. HTTP is rejected
unless `allowInsecureLocalNetwork: true` is explicitly selected by the user and the
host is a literal loopback, RFC1918 or IPv6 ULA address. That option **does not
encrypt** credentials or thread contents. Public HTTP and DNS-name HTTP origins
are unsupported. HTTP redirects are not followed.

## Data and live updates

Projects, shell, bounded thread snapshots and history pages remain raw
`Map<String, dynamic>` values matching the T3 contracts; no compact wire features
are advertised. History cursors are opaque. `threadHistory` takes the returned
cursor unchanged.

- Shell snapshots: `{snapshotSequence, projects, threads, archivedThreads, ...}`.
- Thread snapshots: `{snapshotSequence, projection, historyCursor, hasMoreHistory, ...}`.
- Shell stream: `kind: snapshot` wraps `snapshot`; updates such as `thread.updated`
  carry `sequence` and `thread`.
- Thread stream: `kind: snapshot` carries `projection` and `snapshotSequence`;
  `kind: event` carries `sequence` and `event`; `kind: synchronized` ends catch-up.
- History pages: `{snapshotSequence, items, messages?, nextCursor, hasMoreHistory, ...}`.

Commit applied data and its cursor together. The sequence is environment-wide;
gaps are normal for a single thread. Reconnect explicitly and resubscribe with the
last **successfully applied** cursor, or fetch a fresh snapshot first. The server
may supply an authoritative replacement snapshot if it cannot replay. Shells are
partial read models: absence does not prove deletion.

Every stream is single-listener. Canceling sends an Effect `Interrupt` for that
subscription, not a `run.interrupt`. Transport failure errors and ends streams.
There is no hidden reconnect owner or mutation replay. Heartbeats use Effect
`Ping` / `Pong`; acknowledgements are sent for each stream chunk. Flow-control
acknowledgement is not a persisted application cursor.

## Existing-thread commands

`dispatchMessage`, `interruptRun`, and `respondRuntimeRequest` dispatch the real
T3 command union through `orchestration.dispatchCommand`. They require
`orchestration:operate`; reads require `orchestration:read`. Exact session
`permissions` take precedence over legacy `scopes`, including an empty list.
The host remains the final authority for every operation.

Use explicit stable command/message IDs chosen by the calling application. A
message defaults to `dispatchMode: {type: start_immediately}`; callers can select
the actual T3 queue/steer/restart mode and target run. Omitting `modelSelection`
leaves selection to the existing thread. Interrupt always names the observed run.
Approval decisions are `accept`, `acceptForSession`, `acceptAlways`, `decline`, or
`cancel`; show only options the pending request actually offers and require a
human decision. Question answers use the server's question IDs.

`T3Exception` exposes a stable code, optional HTTP status and `outcomeUnknown`.
`T3OutcomeUnknownException` means a sent mutation lost confirmation: read the
existing thread before deciding what to do. It must not trigger automatic resend.
Generic T3 dispatch failures can occur after a commit, so those typed failures
also remain unknown; an authorization denial is a definitive rejection.
Exceptions do not include response bodies, tickets or access tokens.

## Explicit limits

No T3 Connect cloud sign-in, DPoP key/proof implementation, automatic token renewal,
guest/MCP principals, attachment upload, provider management, project/thread
creation, or compact projection codec is implemented. A DPoP-bound pairing is
rejected, not downgraded. An expired Bearer token requires explicit pairing again.
The application owns secure persistence, lifecycle, reconnect policy, projection
application and the approval UI. `close` permanently disposes this client;
`disconnect` leaves it available for a new explicit connection attempt.

## Verification

Run `dart pub get`, `dart analyze`, and `dart test`. Tests include fixture-backed
Effect envelopes, mock HTTP/WS command and auth flows, and real loopback
`HttpServer` / `WebSocketTransformer` transport exchanges. These local tests do not
replace an interoperability pass against a running T3 host.
