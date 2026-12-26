#!/usr/bin/env bash
# After a run: stop all data servers gracefully, copy every pod's databases, and compare each shard across the pods that hold it.
set -u
MEMBERS=$(kubectl --context ${KUBE_CONTEXT:-kind-dp} -n oxia-chaos get cm chaos-beta-coordinator -o jsonpath='{.data.config\.yaml}' | grep -oE "internal: chaos-beta-[0-9]+" | sed "s/internal: chaos-beta-/server-/" | tr "\n" " ")
echo "servers in the coordinator config: $MEMBERS"
K="kubectl --context ${KUBE_CONTEXT:-kind-dp} -n oxia-chaos"
D=${REPLICA_DIR:?}
rm -rf $D; mkdir -p $D
# The coordinator's members, not the StatefulSet's replicas: a second check finds it scaled to 0 by the first
N=$(echo $MEMBERS | wc -w)
IMG=$($K get sts chaos-beta -o jsonpath="{.spec.template.spec.containers[0].image}")
# A data server that restarted just before the check is still catching up: wait for the coordinator to mark every
# shard's whole ensemble caught up, so that the comparison doesn't report its catch-up as lag
for _ in $(seq 1 60); do
  status=$($K get cm chaos-beta-status -o jsonpath='{.data.status}' 2>/dev/null)
  shards=$(echo "$status" | grep -cE "^ {16}term:")
  caught_up=$(echo "$status" | grep -cE "^ {16}ensembleCaughtUp: true")
  [ "$shards" -gt 0 ] && [ "$caught_up" -ge "$shards" ] && break
  sleep 5
done
echo "ensembles caught up before the check: $caught_up/$shards"
for i in $(seq 0 $((N-1))); do $K logs -f chaos-beta-$i -c server > $D/server-$i.log 2>&1 & done
$K scale sts chaos-beta --replicas=0
$K wait --for=delete pod -l app.kubernetes.io/component=server --timeout=300s
for i in $(seq 0 $((N-1))); do printf "server-$i shutdown logged closes: "; sed -n '/Shutting down\|shutting down/,$p' $D/server-$i.log | grep -ciE "Closed leader|Follower controller closed|closed (leader|follower)"; done
VOLS=""; MOUNTS=""
for i in $(seq 0 $((N-1))); do VOLS="$VOLS    - {name: d$i, persistentVolumeClaim: {claimName: data-chaos-beta-$i}}
"; MOUNTS="$MOUNTS        - {name: d$i, mountPath: /d$i}
"; done
cat <<POD | $K apply -f -
apiVersion: v1
kind: Pod
metadata: {name: replica-check}
spec:
  restartPolicy: Never
  containers:
    - name: c
      image: $IMG
      command: ["sleep", "3600"]
      volumeMounts:
$MOUNTS  volumes:
$VOLS
POD
# Long enough for a kube-scheduler that is restarting: on a loaded node it loses its lease and comes back minutes later
$K wait --for=condition=Ready pod/replica-check --timeout=600s
for i in $(seq 0 $((N-1))); do mkdir -p $D/p$i; $K exec replica-check -- tar -C /d$i -cf - db | tar -C $D/p$i -xf -; done
$K delete pod replica-check --wait=false
cd "$(dirname "$0")"
for i in $(seq 0 $((N-1))); do
  for nsdir in $D/p$i/db/*/; do
    ns=$(basename $nsdir)
    [ "$ns" = snapshots ] && continue  # reserved snapshot staging dir left by catch-up snapshots, not a namespace
    shards=$(ls $nsdir | sed -n 's/^shard-//p' | sort -n | tr '\n' ' ')
    [ -z "$shards" ] && continue
    ${DB_DIGEST:-bin/db_digest} $D/p$i/db $ns $shards 2>&1 | sed "s/^/server-$i $ns /"
  done
done > $D/digests.txt
awk '{key=$2" "$3; off=$4; v=$5" "$8" "$9; n[key]++; k2=key" "off; if(!(k2 in first)) first[k2]=v; else if(first[k2]!=v) bad[key]=1; offs[key]=offs[key]" "substr(off,15)} END {for(k in n) {t++; if(k in bad) b++; split(offs[k],o," "); mn=o[1]; mx=o[1]; for(x in o){if(o[x]+0<mn+0)mn=o[x]; if(o[x]+0>mx+0)mx=o[x]}; if(mx-mn>0) {l++; lag[k]=mx-mn}}; printf "shards compared: %d, diverged (same offset, different content): %d, lagging replicas: %d\n", t, b+0, l+0; for(k in bad) print "DIVERGED " k; for(k in lag) print "LAGGING " k " by " lag[k] " entries"}' $D/digests.txt
awk '{print $2" "$3}' $D/digests.txt | sort | uniq -c | awk '{print $1}' | sort | uniq -c | sed 's/^/replica-count-histogram: /'
echo "--- lagging copies by server (copies more than 1 entry behind the highest replica of their shard):"
awk '{key=$2" "$3; split($4,o,"="); v[NR]=$1; k[NR]=key; off[NR]=o[2]+0; if(!(key in mx)||off[NR]>mx[key]) mx[key]=off[NR]} END {for(i=1;i<=NR;i++) if(mx[k[i]]-off[i]>1) c[v[i]]++; for(x in c) print x, c[x]}' $D/digests.txt
# Keep the copied databases of a run with a divergence (chaos-run removes $D/p*)
if grep -q '^DIVERGED' <(awk '{key=$2" "$3; off=$4; v=$5" "$8" "$9; k2=key" "off; if(!(k2 in first)) first[k2]=v; else if(first[k2]!=v) print "DIVERGED " key}' $D/digests.txt); then
  for i in $(seq 0 $((N-1))); do mv $D/p$i $D/keep-p$i; done
  echo "divergence: databases kept in $D/keep-p*"
fi
