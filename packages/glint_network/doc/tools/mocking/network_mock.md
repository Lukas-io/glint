---
tool: network_mock
description: Make one exact endpoint of the running debug app fail, delay or answer with your content.
when_to_use: You need to reach an error or loading state the backend will not produce on demand, or prove a fix for one.
---

## DO NOT USE THIS TOOL WHEN

- The app is a profile or release build. The reply is `mock_unavailable`.
- The request is made by a native SDK (payments, analytics, `cupertino_http`, cronet). Only dart:io HTTP is covered, so a native request reaches the real server.
- Another isolate makes the request. Only the main isolate is covered.

## Args

- `url` (required): `https://host/path`. Scheme, host, port and path must match. The query is ignored, so leave it out. A trailing slash is ignored. No wildcards.
- `method` (required): one of GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS.
- `status`, `json` or `body`, `headers`: the answer.
- `fault`: `offline` (connection fails), `reset` (closed with no response), `timeout` (never answered).
- `delayMs`: wait before the answer or fault. Alone, only on GET and HEAD, the real response follows.

## Safety

- While glint is connected, a matching write from the main isolate over dart:io is answered or failed inside the app and not sent. There is no count after which it is let through.
- A delay without an answer on a write is refused with `write_not_forwarded`.
- The app holds each rule on a 15 second lease that glint renews. If glint is lost (crash, sleeping computer, dropped connection), reads go to the server again and matching writes fail unsent for 10 more minutes. Then the rule is gone. Restarting the app clears it at once.
- Detach and exit remove the rules and restore the app's own HTTP settings.
- After a hot restart the rules are reinstalled. Requests sent before that, writes included, are not covered; the next reply says so.
- A client made under another `HttpOverrides` is blocked from sending matching writes until glint adopts it, a few seconds.
- A client that also sets its own `findProxy` and is made that way after the mock is set cannot be blocked: its first write reaches the server. glint then reports it and adopts the client. Calling `network_mock` again after it is made covers it before that.
- An app that runs inside `HttpOverrides.runZoned` or `runWithHttpOverrides` gets a clear error for matching requests instead of the mock.
- If the app replaces `HttpOverrides.global`, matching requests fail until glint takes over again.
- A WebSocket upgrade (a GET with `Upgrade: websocket`) passes through, even on a mocked URL. Any other request with an `Upgrade` header is mocked like the rest.
- Another method on a mocked URL still reaches the server, streamed as it arrives. If it cannot, the app sees a closed connection instead of the real TLS, DNS or network error; the next reply names the error type.
- On https, `response.certificate` is null for every response on a mocked URL, real ones of other methods included, so an app that pins through it rejects them.
- Setting a mock walks the app's heap once to find its existing clients, which pauses the app (longer with a larger heap). Renewals do not; a new heap walk happens only after a restart or when a client glint does not know shows up.
- A wrapper client from the app's `HttpOverrides` is mocked when its inner client comes from `HttpClient()`. One built with `super.createHttpClient` after the mock is set cannot be reached: its matching writes are refused; call `network_mock` again to adopt the clients that exist then. A client made per request cannot be mocked in such an app.
- When a session moves to a restarted app, the rules are put back before the attach replies; requests sent in between were not covered.
- Another glint_network server's live rule on the same method and endpoint is not replaced (`mock_conflict`).
- A request blocked because the app replaced `HttpOverrides` or ran in a zone never starts, so it is not in the captured history; the next reply counts it.
- Use a test account for payments.
- If the app sets `HttpClient.enableTimelineLogging` to false, mocks still work but nothing is captured or marked, and an offline or lapsed rule fails every method on its URL.

## Reading the result

A request that was only delayed is real: it carries `delayed`, not `mocked`.

Mocked traffic carries `mocked: "<rule id> <action>"` in `network_list`, `network_get` and search, and a mocked count in summaries. Every reply carries `mocksActive`. The captured request headers hold `x-glint-mock`; the header is not sent to any server.

## Example

```
network_mock url:"https://host/v1/charge" method:"POST" status:402 json:{"error":"declined"}
```

An app that encrypts its bodies can still be given a status or a fault; a plain body you write may not decrypt.
