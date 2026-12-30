#!/usr/bin/env bash
# Runs one chaos scenario (scenarios/<name>.yaml) on a kind cluster (CLUSTER, default dp) against BASE, a build of
# oxia at <tested-sha> (see start.sh), and writes its results to the run directory: image.txt (image + harness commit),
# meta, cases.md, checks.txt, disk.txt, zombies.txt, client-h2.txt and the logs.
#   run.sh <scenario> <run-dir> <tested-sha>
# Exit 0 when every check passed, 1 otherwise.
set -u
L=$(cd "$(dirname "$0")" && pwd)
CLUSTER=${CLUSTER:-dp}; KUBE_CONTEXT=${KUBE_CONTEXT:-kind-$CLUSTER}; export CLUSTER KUBE_CONTEXT
SC=$L/scenarios/$1.yaml; R=$2; TESTED=$3
YQ=${YQ:-yq}
K="kubectl --context $KUBE_CONTEXT -n oxia-chaos"
CHAOS=$(cd "$L/.." && pwd)
BASE_VALUES=$L/scenarios/base-values.yaml
ALL_CASES="basic-kv ephemeral secondary-index sequences notification versioning"
mkdir -p $R
log() { echo "$(date -u +%H:%M:%S) $*" >> $R/timeline.log; }
q() { $YQ "$@" $SC; }
# Removes the release and its data: the PVCs, their PVs and, through local-path-provisioner, the host
# directories, waiting until the node has none of them left, so each run starts on fresh volumes and a
# finished run leaves nothing on the node's disk.
wipe_data() {
  helm --kube-context $KUBE_CONTEXT -n oxia-chaos uninstall chaos-beta --wait >/dev/null 2>&1
  $K delete pvc -l app.kubernetes.io/instance=chaos-beta --wait=true --timeout=180s >/dev/null 2>&1
  local pvs dirs
  for _ in $(seq 1 90); do
    pvs=$(kubectl --context $KUBE_CONTEXT get pv -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="oxia-chaos")]}{.metadata.name} {end}')
    dirs=$(docker exec $CLUSTER-control-plane sh -c 'ls -A /var/local-path-provisioner 2>/dev/null | grep -c _oxia-chaos_')
    [ -z "$pvs" ] && [ "$dirs" = 0 ] && { log "data wiped ($1)"; return 0; }
    sleep 2
  done
  log "data not wiped ($1): pvs=[$pvs] dirs=$dirs"
  return 1
}

N=$(q .servers.count); IMPL=$(q .servers.impl); DUR=$(q .workload.duration)
SHARDS=$(q .namespaces.shards); RF=$(q .namespaces.rf)
CASES=$(q '.namespaces.cases'); [ "$CASES" = all ] && CASES=$ALL_CASES || CASES=$(q '.namespaces.cases[]' | tr '\n' ' ')
BASE=${BASE:-oxia/oxia:chaos-main}; TAG=${TAG:-chaosx-$IMPL-$TESTED}
BOOT0=$(cat /proc/sys/kernel/random/boot_id)
export K L R N

# Image: the wrapper over the build of the tested code (test certs for the TLS scenarios are generated once)
[ -f $L/image/tls/tls.crt ] || $L/image/gen-tls.sh >/dev/null || { echo "gen-tls failed (needs openssl)"; exit 1; }
docker build -q --build-arg BASE=$BASE --build-arg IMPL_DEFAULT=$IMPL -t oxia/oxia:$TAG $L/image > /dev/null || { echo "image build failed"; exit 1; }
kind load docker-image oxia/oxia:$TAG --name $CLUSTER > /dev/null
# Drop the earlier runs' oxia tags and the untagged layers, so they don't pile up on the node's disk. Not
# `crictl rmi --prune`: it also drops the images loaded for this run (the new tag, the Java runner), which no
# container uses yet and no registry can give back. An image a container still uses is refused and kept.
docker exec $CLUSTER-control-plane sh -c "crictl images | awk -v tag=$TAG 'NR > 1 && ((\$1 == \"docker.io/oxia/oxia\" && \$2 != tag) || \$2 == \"<none>\") {print \$3}' | xargs -r crictl rmi" > /dev/null 2>&1

# Values: the base nasty values, with the scenario's servers, namespaces and duration
cp $BASE_VALUES $R/values.yaml
$YQ -i ".\"oxia-cluster\".server.replicas = $N | .\"oxia-cluster\".namespaces = []" $R/values.yaml
for c in $ALL_CASES; do
  if echo " $CASES " | grep -q " $c "; then
    $YQ -i ".cases.\"$c\".profiles.nasty.duration = \"$DUR\" | .\"oxia-cluster\".namespaces += [{\"name\": \"oc-java-$c\", \"initialShardCount\": $SHARDS, \"replicationFactor\": $RF}]" $R/values.yaml
  else
    $YQ -i ".cases.\"$c\".enabled = false" $R/values.yaml
  fi
done

# Extra values file of the scenario (TLS, custom pipeline), and extra namespaces (e.g. for storm clients)
VX=""; v=$(q ".values // \"\""); [ -n "$v" ] && VX="-f $L/scenarios/$v"
EXTRA_SHARDS=0
for j in $(seq 0 $(( $(q ".namespaces.extra | length") - 1 ))); do
  en=$(q ".namespaces.extra[$j].name"); es=$(q ".namespaces.extra[$j].shards")
  $YQ -i ".\"oxia-cluster\".namespaces += [{\"name\": \"$en\", \"initialShardCount\": $es, \"replicationFactor\": $RF}]" $R/values.yaml
  EXTRA_SHARDS=$((EXTRA_SHARDS + es))
done
HARNESS=$(git -C $L rev-parse --short HEAD 2>/dev/null)$(git -C $L diff --quiet HEAD -- . 2>/dev/null || echo -dirty)
echo "base=$BASE id=$(docker image inspect -f {{.Id}} $BASE | cut -c8-19) tag=$TAG harness=${HARNESS:-unknown}" > $R/image.txt

# Reset
for o in $(q '.faults.overlays[]') nasty-overlay.yaml; do $K delete -f $L/scenarios/$o --ignore-not-found >/dev/null 2>&1; done
wipe_data reset || { echo "env: the data of the previous run could not be wiped" > $R/checks.txt; exit 1; }
$K delete cm chaos-beta-status --ignore-not-found >/dev/null 2>&1
$K delete workflow --all >/dev/null 2>&1
$K delete networkchaos --all >/dev/null 2>&1; $K delete deploy storm --ignore-not-found >/dev/null 2>&1

cd $CHAOS
# Pin the beta channel to the image under test; make up reuses this plan (REUSE_CHANNEL_PLAN) instead of resolving nightly-beta
mkdir -p .work
jq --arg t "$TAG" '{beta: (.beta + {imageTag: $t, resolveDigest: false})}' ../config/oxia-channels.json > .work/oxia-channels.json || { log "channel plan failed"; exit 1; }
ARGS="CLUSTER_NAME=$CLUSTER KUBE_CONTEXT=$KUBE_CONTEXT RELEASE_NAME=chaos CHANNELS=beta WORKLOAD_PROFILE=nasty CHAOS_PROFILE=$(q .faults.workflow) REUSE_CHANNEL_PLAN=true PRELOAD_DEPENDENCY_IMAGES=false WORKFLOW_TIMEOUT_SECONDS=7200 RUNNER_TIMEOUT_SECONDS=9000"
log "deploy $TAG: $N servers ($IMPL), cases: $CASES"
make up $ARGS HELM_ARGS="-f $R/values.yaml $VX" > $R/run.log 2>&1 || { log "deploy failed"; echo "deploy failed" > $R/checks.txt; exit 1; }
DEPLOYED=$($K get sts chaos-beta -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$DEPLOYED" = "oxia/oxia:$TAG" ] || { log "deploy ran $DEPLOYED, not oxia/oxia:$TAG"; echo "env: servers run $DEPLOYED, not the image under test" > $R/checks.txt; exit 1; }
for o in $(q '.faults.overlays[]'); do $K apply -f $L/scenarios/$o >> $R/run.log 2>&1; done
log "deployed, workload running"

impl_of() { $K exec $1 -c server -- cat /proc/1/cmdline 2>/dev/null | tr '\0' ' ' | grep -q oxia-rs && echo rust || echo go; }

set_impl() {  # $1: yq map of the step, e.g. {even: rust, odd: go} or {all: go}
  local i want
  for i in $(seq 0 $((N-1))); do
    want=$(echo "$1" | $YQ ".all // (select($((i%2))==0) | .even) // (select($((i%2))==1) | .odd)")
    [ -z "$want" ] || [ "$want" = null ] && continue
    [ "$(impl_of chaos-beta-$i)" = "$want" ] && continue
    for try in $(seq 1 30); do
      $K exec chaos-beta-$i -c server -- sh -c "echo $want > /data/oxia-impl" 2>/dev/null && break; sleep 10
    done
    $K delete pod chaos-beta-$i --wait=true >/dev/null 2>&1
    sleep 5
    $K wait --for=condition=Ready pod/chaos-beta-$i --timeout=600s >/dev/null 2>&1
    log "chaos-beta-$i -> $want: now $(impl_of chaos-beta-$i) ($($K get pod chaos-beta-$i --no-headers | awk '{print $2, $3}'))"
  done
}

timeline() {
  local start=$(date +%s) n i at secs
  n=$(q '.timeline | length')
  for i in $(seq 0 $((n-1))); do
    at=$(q ".timeline[$i].at"); secs=$(( ${at%m} * 60 ))
    while [ $(( $(date +%s) - start )) -lt $secs ]; do sleep 10; done
    if [ "$(q ".timeline[$i] | has(\"set_impl\")")" = true ]; then
      log "step $i at $at: set_impl $(q ".timeline[$i].set_impl" -o=json -I=0)"
      set_impl "$(q ".timeline[$i].set_impl" -o=json -I=0)"
    fi
    if [ "$(q ".timeline[$i] | has(\"run\")")" = true ]; then
      log "step $i at $at: run $(q ".timeline[$i].run")"
      (cd $L/scenarios && eval "$(q ".timeline[$i].run")") >> $R/timeline-steps.log 2>&1 || log "step $i failed (timeline-steps.log)"
    fi
  done
  log "timeline done"
}
timeline & TL=$!

# The logs of the servers and coordinators, streamed across their restarts: `kubectl logs --previous` has only the last of
# them, so a kill hides that a server had ended by itself before, and a deleted pod takes both along
stream_logs() {  # <pod> <container>
  local f=$R/$2-stream/$1.log since=""
  while :; do
    $K logs -f $1 -c $2 --timestamps ${since:+--since-time=$since} >> $f 2>/dev/null
    # Not the last line as it is: kubectl also writes "unable to retrieve container logs" to it, with no time
    since=$(grep -oE "^[0-9-]+T[0-9:.]+Z" $f | tail -1)
    sleep 2
  done
}
mkdir -p $R/coordinator-stream $R/server-stream; CL=""
for i in $(seq 0 $((N-1))); do for c in server coordinator; do stream_logs chaos-beta-$i $c & CL="$CL $!"; done; done

make correctness-test $ARGS HELM_ARGS="-f $R/values.yaml $VX" >> $R/run.log 2>&1; RC1=$?
make test $ARGS HELM_ARGS="-f $R/values.yaml $VX" >> $R/run.log 2>&1; RC2=$?
killtree() { local c; for c in $(pgrep -P $1); do killtree $c; done; kill $1 2>/dev/null; }
killtree $TL; wait $TL 2>/dev/null
$K delete networkchaos --all --wait=false >/dev/null 2>&1  # a step cut short leaves its isolation behind
INJ=$(grep -o 'completed with [0-9]* chaos injections' $R/run.log | grep -o '[0-9]*' | tail -1)
log "workload done: correctness-test=$RC1 test=$RC2 injections=${INJ:-?}"
# make test stops at the first failed runner: wait for the others before reading the verdicts
for w in $(seq 1 120); do
  [ -z "$($K get pods --no-headers 2>/dev/null | awk '/chaos-java/ && ($3=="Running" || $3=="Pending" || $3=="ContainerCreating")')" ] && break
  sleep 30
done
log "runners finished"
for j in $(seq 0 $(( $(q ".after | length") - 1 ))); do
  log "after: $(q ".after[$j]")"
  (cd $L/scenarios && eval "$(q ".after[$j]")") >> $R/timeline-steps.log 2>&1 || log "after step $j failed"
done

: > $R/checks.txt; FAILED=""
check() { echo "$1: $2" >> $R/checks.txt; [ "$3" = ok ] || FAILED="$FAILED $1"; }

# verdicts
PASS=0; NC=0; : > $R/cases.md
for p in $($K get pods --no-headers | awk '/chaos-java/ {print $1}'); do
  c=$(echo $p | sed 's/chaos-beta-oxia-chaos-java-//; s/-r[0-9]*-.*//'); NC=$((NC+1))
  $K logs $p -c runner > $R/runner-$c.log 2>&1
  ops=$(grep -o 'operations=[0-9]*' $R/runner-$c.log | tail -1 | cut -d= -f2)
  if tail -3 $R/runner-$c.log | grep -q 'chaos case passed' && grep -q 'kind=final.*checkpoint passed' $R/runner-$c.log; then
    PASS=$((PASS+1)); echo "| $c | passed | ${ops:-?} |" >> $R/cases.md
  else echo "| $c | **FAILED** | ${ops:-?} |" >> $R/cases.md; fi
done
[ $PASS -eq $NC ] && [ $NC -gt 0 ] && check verdicts "$PASS/$NC cases passed" ok || check verdicts "$PASS/$NC cases passed" fail

# processes, zombies, crashes (an exit other than a kill's, or a panic in a log). Only those of the run's pods: the node
# can have others, with an Oxia of their own
PODS=$($K get pods -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | tr - _ | paste -sd'|')
docker exec -i $CLUSTER-control-plane sh -s "$PODS" < $L/node-processes.sh > $R/processes.txt
NPROC=$(grep -cE " :: .*oxia(-rs|-go)? server" $R/processes.txt)
ZOMB=$(awk '$3 == "Z" {print $4}' $R/processes.txt | sort | uniq -c | tr -s ' \n' ' ')
# zombie evidence: pid, parent and the parent's cmdline (who failed to reap), for diagnosis
awk 'NR == FNR {command[$1] = substr($0, index($0, " :: ") + 4); next}
  $3 == "Z" {print "zombie", $4, "pid=" $1, "ppid=" $2, "parent=" command[$2]}' $R/processes.txt $R/processes.txt > $R/zombies.txt
RESTARTS=$($K get pods --no-headers | awk '/^chaos-beta-[0-9]+ / {printf "%s:%s ", $1, $4}')
CRASH=""
for i in $(seq 0 $((N-1))); do
  p=chaos-beta-$i
  for c in server coordinator; do
    $K logs $p -c $c 2>/dev/null | gzip > $R/$p-$c.log.gz
    $K logs $p -c $c --previous 2>/dev/null | gzip > $R/$p-$c.prev.log.gz
  done
  code=$($K get pod $p -o jsonpath='{.status.containerStatuses[?(@.name=="server")].lastState.terminated.exitCode}')
  # A server ends itself by a panic, also when a slot fails or its store takes no more changes: why is in the lines around it
  { cat $R/server-stream/$p.log; zcat $R/$p-server.log.gz $R/$p-server.prev.log.gz; } | grep -m3 -B3 -A1 -E "panicked at|fatal error:|SIGSEGV|stack overflow" > $R/$p-crash.txt && CRASH="$CRASH $p:panic"
  # `oxia-rs` exits with 1 once one of its slots fails, and only the errors before that say which one, and why
  case "$code" in ""|0|137|143) ;; *)
    CRASH="$CRASH $p:exit$code"
    { echo "exit $code, after these errors:"; zcat $R/$p-server.prev.log.gz | grep -E "ERROR|\bERR\b|panicked at|^Error:|slot .*(failed|stopped)" | tail -20; } >> $R/$p-crash.txt ;;
  esac
done
[ "$NPROC" -eq "$N" ] && [ -z "$ZOMB" ] && check processes "$NPROC/$N server processes, no zombies; restarts: $RESTARTS" ok || check processes "$NPROC/$N server processes, zombies: ${ZOMB:-none}; restarts: $RESTARTS" fail
[ -z "$CRASH" ] && check crashes "none (no exit other than a kill's, no panic in the logs)" ok || check crashes "$CRASH" fail
for i in $(seq 0 $((N-1))); do zcat $R/chaos-beta-$i-server.log.gz $R/chaos-beta-$i-server.prev.log.gz 2>/dev/null | grep "Connection failed" | sed "s/^/chaos-beta-$i: /"; done > $R/connection-failures.txt
NCF=$(wc -l < $R/connection-failures.txt)
if grep -qiE "PROTOCOL_ERROR|protocol error" $R/connection-failures.txt; then
  check http2 "$(grep -ciE "PROTOCOL_ERROR|protocol error" $R/connection-failures.txt) HTTP/2 protocol errors among $NCF failed connections (connection-failures.txt): $(grep -m1 -iE "PROTOCOL_ERROR|protocol error" $R/connection-failures.txt | cut -c1-300)" fail
else
  check http2 "no protocol errors; $NCF failed connections logged" ok
fi
# client side: a GOAWAY / PROTOCOL_ERROR seen by a Java runner (the server-side check above misses these). GRACEFUL is
# a call that met a server on its way down: a pod kill stops it gracefully, and its GOAWAY then has no error
grep -HiE "GOAWAY|PROTOCOL_ERROR" $R/runner-*.log 2>/dev/null > $R/client-h2.txt
GRACEFUL="GOAWAY shut down transport. HTTP/2 error code: NO_ERROR"
NGR=$(grep -cF "$GRACEFUL" $R/client-h2.txt)
NCH=$(grep -cvF "$GRACEFUL" $R/client-h2.txt)
[ "$NCH" = 0 ] && check client-h2 "no GOAWAY/PROTOCOL_ERROR in runner logs, past $NGR of a graceful stop" ok || check client-h2 "$NCH GOAWAY/PROTOCOL_ERROR lines in runner logs (client-h2.txt): $(grep -m1 -vF "$GRACEFUL" $R/client-h2.txt | cut -c1-300)" fail
# environment: a VM reboot during the run makes the verdicts meaningless
[ "$(cat /proc/sys/kernel/random/boot_id)" = "$BOOT0" ] && check env "no VM reboot during the run" ok || check env "VM rebooted during the run (journalctl --list-boots): not an Oxia verdict" fail
# gRPC transport lines in the server logs, per pod (informational, except a handler panic)
: > $R/grpc.txt
for i in $(seq 0 $((N-1))); do
  zcat $R/chaos-beta-$i-server.prev.log.gz $R/chaos-beta-$i-server.log.gz 2>/dev/null > $R/.s.log
  printf "chaos-beta-%s (%s): handler-panicked=%s goaway=%s rst=%s protocol_error=%s unavailable=%s too_many_pings=%s connection_failed=%s warn=%s error=%s\n" $i "$(impl_of chaos-beta-$i)" \
    $(grep -ci "a handler panicked" $R/.s.log) $(grep -ci "goaway" $R/.s.log) $(grep -ciE "rst_stream|\brst\b|reset by peer|connection reset" $R/.s.log) \
    $(grep -ciE "PROTOCOL_ERROR|protocol error" $R/.s.log) $(grep -ci "unavailable" $R/.s.log) $(grep -ci "too_many_pings" $R/.s.log) \
    $(grep -c "Connection failed" $R/.s.log) $(grep -cE '"level":"WARN"|\bWARN\b' $R/.s.log) $(grep -cE '"level":"ERROR"|\bERROR\b' $R/.s.log) >> $R/grpc.txt
done
rm -f $R/.s.log
HP=$(awk '{split($3,a,"="); s+=a[2]} END {print s+0}' $R/grpc.txt)
[ "$HP" = 0 ] && check grpc "no handler panics; per-pod counts in grpc.txt" ok || check grpc "$HP 'a handler panicked' lines (grpc.txt)" fail

# disk
: > $R/disk.txt
for i in $(seq 0 $((N-1))); do
  p=chaos-beta-$i
  d=$($K exec $p -c server -- sh -c 'echo "db $(du -sk /data/db | cut -f1) KiB, wal $(du -sk /data/wal | cut -f1) KiB, $(find /data/db -name "*.sst" | wc -l) sst"' 2>/dev/null)
  echo "$p ($(impl_of $p)): $d" >> $R/disk.txt
done

# metrics: the families, labels and buckets of the Go and the Rust servers, past the documented differences
if q '.checks[]' | grep -qx metrics; then
  mkdir -p $R/metrics
  for i in $(seq 0 $((N-1))); do
    kubectl --context $KUBE_CONTEXT get --raw "/api/v1/namespaces/oxia-chaos/pods/chaos-beta-$i:8080/proxy/metrics" > $R/metrics/$(impl_of chaos-beta-$i)-$i.txt 2>/dev/null
  done
  if ls $R/metrics/go-* >/dev/null 2>&1 && ls $R/metrics/rust-* >/dev/null 2>&1; then
    $L/metrics-compare.sh $R/metrics > $R/metrics.txt
    grep -q '^UNEXPECTED' $R/metrics.txt && check metrics "$(grep -c '^UNEXPECTED' $R/metrics.txt) unexpected differences (metrics.txt); $(grep -c '^KNOWN-GAP' $R/metrics.txt) known gaps" fail \
      || check metrics "same families, labels and buckets past the documented differences; known gaps: $(grep '^KNOWN-GAP' $R/metrics.txt | awk '{print $2}' | tr '\n' ' ')" ok
  else
    check metrics "skipped: not both implementations running" ok
  fi
fi

# replicas
for o in $(q '.faults.overlays[]'); do $K delete -f $L/scenarios/$o --ignore-not-found >/dev/null 2>&1; done
REPLICA_DIR=$R/replica $L/replica-check.sh > $R/replica.txt 2>&1
REP=$(grep '^shards compared' $R/replica.txt | sed 's/ (same offset, different content)//; s/ replicas//')
rm -rf $R/replica/p*
EXPECTED=$(( $(echo $CASES | wc -w) * SHARDS + EXTRA_SHARDS ))
if echo "$REP" | grep -q "^shards compared: $EXPECTED, diverged: 0, lagging: 0"; then check replicas "$REP" ok
else check replicas "${REP:-replica check failed} (expected $EXPECTED shards; replica.txt)" fail; fi
for p in $CL; do killtree $p; done; wait $CL 2>/dev/null
gzip -f $R/coordinator-stream/*.log $R/server-stream/*.log

# teardown: leave nothing on the node's disk. A run whose replicas differ keeps its volumes for the
# investigation; the next run's reset wipes them.
if echo " $FAILED " | grep -q " replicas "; then log "data kept for the investigation of the replicas"
elif wipe_data teardown; then check teardown "release, PVCs, PVs and host directories removed" ok
else check teardown "volumes still on the node after 180s (timeline.log)" fail; fi

VERDICT=PASS; [ -n "$FAILED" ] && VERDICT="FAIL:$FAILED"
cat > $R/meta <<EOF
SCENARIO="$1"
DESCRIPTION="$(q .description | tr -d '"')"
SETUP="$N servers ($IMPL); cases: $CASES; ${SHARDS} shards x RF$RF per namespace; faults: $(q .faults.workflow) workflow (${INJ:-?} injections)$(q '.faults.overlays[]' | sed 's/^/ + /' | tr -d '\n'); $DUR"
VERDICT="$VERDICT"
EOF
log "verdict $VERDICT"
[ -z "$FAILED" ]
