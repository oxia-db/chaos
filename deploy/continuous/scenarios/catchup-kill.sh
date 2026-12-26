#!/usr/bin/env bash
# catchup-kill.sh <ordinal> <isolate-seconds>: cut one data server off the network so its followers fall behind
# (past the WAL retention when the isolation is long, which forces a snapshot catch-up), heal it, then
# restart the pod 2s into the catch-up, and kill its server container again 8s after it comes back.
set -u
P=chaos-beta-$1; S=$2; ts() { date -u +%H:%M:%S; }
echo "$(ts) catchup-kill $P: isolating for ${S}s"
cat <<Y | $K apply -f -
apiVersion: chaos-mesh.org/v1alpha1
kind: NetworkChaos
metadata: {name: catchup-$1}
spec:
  action: partition
  mode: all
  selector: {pods: {oxia-chaos: [$P]}}
  direction: both
  duration: ${S}s
Y
sleep $((S + 3)); $K delete networkchaos catchup-$1 --ignore-not-found --wait=true
echo "$(ts) $P healed"; sleep 2
echo "$(ts) $P: pod restart (force delete) mid-catch-up"
$K delete pod $P --grace-period=0 --force --wait=false
for t in $(seq 1 120); do
  st=$($K get pod $P -o jsonpath='{.status.containerStatuses[?(@.name=="server")].state.running.startedAt}' 2>/dev/null)
  [ -n "$st" ] && break; sleep 1
done
echo "$(ts) $P server container running since $st"; sleep 8
cid=$($K get pod $P -o jsonpath='{.status.containerStatuses[?(@.name=="server")].containerID}' | sed 's#containerd://##')
echo "$(ts) $P: kill server container $cid mid-catch-up"
docker exec ${CLUSTER:-dp}-control-plane crictl stop --timeout 0 $cid
$K wait --for=condition=Ready pod/$P --timeout=600s && echo "$(ts) $P ready again"
