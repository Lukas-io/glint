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
- `all: true`: removes every rule in the app, including another glint_network server's.
