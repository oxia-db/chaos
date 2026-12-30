#!/usr/bin/env bash
# kill-pod.sh <ordinal>: restart one data server pod (every client of its shards reconnects).
set -u; echo "$(date -u +%H:%M:%S) force-delete chaos-beta-$1"
$K delete pod chaos-beta-$1 --grace-period=0 --force --wait=false
sleep 5; $K wait --for=condition=Ready pod/chaos-beta-$1 --timeout=600s && echo "$(date -u +%H:%M:%S) chaos-beta-$1 ready"
