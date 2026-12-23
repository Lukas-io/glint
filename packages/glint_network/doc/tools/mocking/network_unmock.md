---
tool: network_unmock
description: List or remove the rules made by network_mock.
when_to_use: Check what is mocked, or give the app its real network back.
---

## DO NOT USE THIS TOOL WHEN

- You only want to know whether anything is mocked. Every reply already carries `mocksActive`, and `network_status` lists the rules.

## Args

- none: lists the rules and their hits. Removes nothing.
- `id`: removes one rule.
- `all: true`: removes every rule this server set. Another glint_network server's rules stay and are named in the reply; remove one by `id`.
