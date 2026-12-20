#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
# Starts Mosquitto in the background with the spec fixture config and waits until it
# accepts connections on 127.0.0.1:1883. CI calls it before the broker-backed tests.
set -euo pipefail

mosquitto -c spec/v1.0.0/fixtures/mosquitto/mosquitto.conf -d
for i in $(seq 1 30); do
  nc -z 127.0.0.1 1883 && exit 0
  sleep 1
done
echo "::error::Mosquitto did not start on 127.0.0.1:1883"
exit 1
