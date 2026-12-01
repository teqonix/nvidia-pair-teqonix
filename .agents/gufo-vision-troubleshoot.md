<!--
SPDX-FileCopyrightText: Copyright (c) 2026 Teqonix
SPDX-License-Identifier: Apache-2.0
-->

# Skill: GUFO Vision Troubleshooting (amd-ai-core-two.lan)

This skill provides a diagnostic workflow for resolving vision-related failures when using the GUFO engine with the PAIR facade on `amd-ai-core-two.lan`.

## System Architecture
The vision pipeline follows this request flow:
**nVidia PAIR (Port 8080)** $\rightarrow$ **GUFO Masquerade Shim (Port 8081)** $\rightarrow$ **GUFO Engine (Port 18080)**

## Diagnostic Workflow

### 1. Verify Engine Modalities
The first step is to determine if the GUFO engine believes it is vision-capable.
- **Action**: Query the `/props` endpoint of the engine.
- **Command**: `curl http://localhost:18080/props`
- **Success Criteria**: The JSON response must contain `"modalities": {"vision": true}`.
- **Failure**: If `vision` is `false` or missing, the issue is at the engine level (configuration or model loading).

### 2. Inspect Podman Container Runtime
Vision support requires the vision projector (`mmproj`) file to be accessible inside the container.
- **Action**: Verify the mount point and the command line arguments of the running container.
- **Check**:
    - Is the `mmproj` file mounted into the container filesystem?
    - Does the `gufo serve` command include the `--mmproj <path>` flag?
- **Fix**: If missing, update the systemd unit or podman compose file to mount the projector and pass the flag.

### 3. Validate Systemd Drop-in Priority (Lexical Order)
On this host, GUFO is managed via systemd user units. Drop-in configuration files in `.service.d/` are loaded in lexical order.
- **The Gotcha**: Files like `override.conf` or `10-base.conf` are loaded early. If a later configuration (e.g., `20-vision.conf`) is meant to override a base setting, but `override.conf` is present, the behavior may be non-deterministic or overridden by the wrong file.
- **Requirement**: To ensure vision configuration wins, use a prefix that sorts last.
- **Recommended Filename**: `zz-vision-mmproj.conf`

### 4. End-to-End Verification Probe
Run the provided verification script to test the full chain.
- **Path**: `/workspace/nvidia-pair-teqonix/gufo_pair_adoption/verification/vision_probe.py`
- **Critical Note**: The engine is running with `--think on`. Reasoning tokens consume the `max_tokens` budget.
- **Execution**:
  ```bash
  python3 /workspace/nvidia-pair-teqonix/gufo_pair_adoption/verification/vision_probe.py
  ```
- **Warning**: Ensure the probe uses `max_tokens: 512` (or higher). If set too low (e.g., 128), the reasoning chain will fill the buffer, and the `content` field (the actual answer) will be empty, causing a false negative.
