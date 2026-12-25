#!/usr/bin/env bash
# Mark non-DDEV docker containers as first OOM victims.
#
# Why: 2026-12-25 00:43 earlyoom ran out of high-score victims and killed the
# desktop session's dbus-daemon -> Budgie logout. Lucas: never restart the
# desktop; free memory by killing non-ddev docker services first (they all have
# restart: unless-stopped/always, so a kill = automatic restart).
#
# Sets oom_score_adj on every process in each non-ddev container's cgroup.
# Children forked later inherit it. Run every minute by oom-priority.timer to
# catch restarted containers. Needs root.
set -u

DEFAULT_ADJ=1000
# Containers that lose state when killed get a lower adj, so they go last.
# graphiti-mcp: ingest queue is in-memory only.
declare -A ADJ=(
  [graphiti-mcp]=500
  [graphiti-neo4j]=500
)

docker ps --format '{{.ID}} {{.Names}}' | while read -r id name; do
  case "$name" in ddev-*) continue ;; esac
  adj=${ADJ[$name]:-$DEFAULT_ADJ}
  full=$(docker inspect -f '{{.Id}}' "$id") || continue
  procs=/sys/fs/cgroup/system.slice/docker-$full.scope/cgroup.procs
  [ -r "$procs" ] || continue
  while read -r pid; do
    cur=$(cat "/proc/$pid/oom_score_adj" 2>/dev/null) || continue
    [ "$cur" = "$adj" ] || echo "$adj" > "/proc/$pid/oom_score_adj" 2>/dev/null
  done < "$procs"
done
