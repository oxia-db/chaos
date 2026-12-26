#!/usr/bin/env bash
# client-partition.sh <seconds> <storm|all>: partition the data servers from the clients (the storm clients, or
# the storm clients and the Java runners) for the given time; on heal they all reconnect at once.
set -u
S=$1; ts() { date -u +%H:%M:%S; }
[ "$2" = all ] && { W="storm + runners"; NAME=clients-all; } || { W=storm; NAME=clients-storm; }
apply() { cat <<Y | $K apply -f -
apiVersion: chaos-mesh.org/v1alpha1
kind: NetworkChaos
metadata: {name: $1}
spec:
  action: partition
  mode: all
  selector: {namespaces: [oxia-chaos], labelSelectors: {app.kubernetes.io/component: server, app.kubernetes.io/instance: chaos-beta}}
  direction: both
  target: {mode: all, selector: {namespaces: [oxia-chaos], $2}}
  duration: ${S}s
Y
}
echo "$(ts) partition servers <-> $W for ${S}s"
apply $NAME-storm "labelSelectors: {app: storm}"
[ "$2" = all ] && apply $NAME-runners "labelSelectors: {app.kubernetes.io/component: runner}"
sleep $((S + 3)); $K delete networkchaos $NAME-storm $NAME-runners --ignore-not-found --wait=true
echo "$(ts) healed: $W reconnect"
