#!/bin/sh
# Shows the last event from `sbar trigger`. The first is "start", when the bar starts this.
while read -r message; do
  event=$(printf '%s\n' "$message" | sed 's/.*"event":"\([^"\\]*\)".*/\1/')
  printf '{"text":"%s","symbol":"bell","tint":"#F9E2AF"}\n' "$event"
done
