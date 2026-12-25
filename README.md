# simplemetric-agent

Lightweight server telemetry and network-probe agent for baremetal and VM hosts (Ubuntu 26.04, 24.04, and 22.04), built with **Bash** and **PHP CLI**.

## Architecture Overview

- **Agent side (this repo):** Collects CPU, memory/swap, per-device disk I/O, Ethernet ingress/egress rates, and per-host HTTP/ping probes, then sends JSON payloads over IP + per-host token to a master server.
- **Master side (separate repository):** Stores per-host target URL lists (synced daily around 05:00), authenticates agent tokens, ingests JSON batches, and renders human-readable dashboards.

## Repository Layout

```text
simplemetric-agent/
├── README.md
├── scripts/
│   └── init-layout.sh
├── bin/
│   ├── agentd.sh
│   ├── sync-targets.sh
│   └── self-update.sh
├── php/
│   ├── collect-telemetry.php
│   ├── probe-targets.php
│   └── spool-sender.php
├── etc/
│   └── agent.env.example
└── systemd/
    ├── server-agent.service
    ├── server-agent-sync.service
    ├── server-agent-sync.timer
    ├── server-agent-update.service
    └── server-agent-update.timer