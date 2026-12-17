#!/bin/sh
# Runs in the clients of ckne-apps (Questions 15 to 17). Every three seconds:
# a request to each server, one that asks $NOISE for the status 404, and,
# where the variables are set, one that asks $FAIL for the status $FAIL_CODE
# (every second round), a DELETE of $DELETE, and a request to $ARCHIVE.
i=0
while true; do
  i=$((i + 1))
  for s in orders stock prices; do curl -s -o /dev/null -m 2 "http://${s}/hostname"; done
  curl -s -o /dev/null -m 2 "http://${NOISE}/echo?msg=page-${i}&code=404"
  if [ -n "$FAIL" ] && [ $((i % 2)) -eq 0 ]; then
    curl -s -o /dev/null -m 2 "http://${FAIL}/echo?msg=x&code=${FAIL_CODE}"
  fi
  if [ -n "$DELETE" ]; then curl -s -o /dev/null -m 2 -X DELETE "http://${DELETE}"; fi
  if [ -n "$ARCHIVE" ]; then curl -s -o /dev/null -m 2 "http://${ARCHIVE}/hostname"; fi
  sleep 3
done
