#!/bin/bash
# Runs in the Pod beacon (Question 2): a UDP datagram every two seconds to
# $TARGET, on a port chosen when the Pod starts. The check reads /run/beacon.
port=$((20000 + $(od -An -N2 -tu2 /dev/urandom) % 20000))
echo "${TARGET}:${port}" >/run/beacon
while true; do
  echo beat >"/dev/udp/${TARGET}/${port}" 2>/dev/null || true
  sleep 2
done
