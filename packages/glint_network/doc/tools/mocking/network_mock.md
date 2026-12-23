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

- A matching write never reaches the server while the rule exists. There is no count after which it is let through.
- A delay without an answer on a write is refused with `write_not_forwarded`.
- The app holds each rule on a 15 second lease that glint renews. If glint crashes, the app drops the rule itself.
- Detach and exit remove the rules and restore the app's own HTTP settings.
- After a hot restart the rules are reinstalled. Requests sent before that, writes included, are not covered; the next reply says so.
- If the app replaces `HttpOverrides`, matching requests fail until glint takes over again.

## Reading the result

Mocked traffic carries `mocked: "<rule id> <action>"` in `network_list`, `network_get` and search, and a mocked count in summaries. Every reply carries `mocksActive`. The captured request headers hold `x-glint-mock`; the header is not sent to any server.

## Example

```
network_mock url:"https://host/v1/charge" method:"POST" status:402 json:{"error":"declined"}
```

An app that encrypts its bodies can still be given a status or a fault; a plain body you write may not decrypt.
