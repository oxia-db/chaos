#!/usr/bin/env bash
# storm.sh up <pods> <clients-per-pod> <rate-per-client>: many `oxia perf` clients (Go client) on namespace storm.
# storm.sh down: save their logs to $R/storm/ and count errors, then delete them.
set -u
case $1 in
up)
  IMG=$($K get sts chaos-beta -o jsonpath='{.spec.template.spec.containers[0].image}')
  cat <<Y | $K apply -f -
apiVersion: apps/v1
kind: Deployment
metadata: {name: storm}
spec:
  replicas: $2
  selector: {matchLabels: {app: storm}}
  template:
    metadata: {labels: {app: storm}}
    spec:
      containers:
        - name: perf
          image: $IMG
          imagePullPolicy: IfNotPresent
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 512Mi}}
          command: ["sh", "-c"]
          args:
            - |
              for c in \$(seq 1 $3); do
                /oxia/bin/oxia-go perf -j -a chaos-beta:6648 -n storm -r $4 --keys-cardinality 2000 --request-timeout 60s --stats-interval 60s 2>&1 | sed "s/^/client-\$c: /" &
              done
              wait
Y
  $K rollout status deploy/storm --timeout=300s ;;
down)
  mkdir -p $R/storm
  for p in $($K get pods -l app=storm -o name); do $K logs $p > $R/storm/${p#pod/}.log 2>&1; done
  cat $R/storm/*.log > $R/storm/all.log
  { echo "storm clients: $(grep -c . <(grep -o '^client-[0-9]*' $R/storm/all.log | sort -u) ) per pod x $(ls $R/storm/*.log | grep -vc all.log) pods"
    echo "error/warn lines: $(grep -ciE 'level=(error|warn)|"level":"(error|warn)"|\bERR\b|\bWRN\b' $R/storm/all.log)"
    echo "authority refusals (unexpected authority): $(grep -c "unexpected authority" $R/storm/all.log)"
    echo "failed-ops stats lines with Failed ops > 0: $(grep -o "Failed ops: *[0-9.]*" $R/storm/all.log | grep -vc "Failed ops: *0.0")"
    echo "by message:"; grep -iE 'level=(error|warn)|"level":"(error|warn)"|\bERR\b|\bWRN\b' $R/storm/all.log | sed -E 's/^client-[0-9]+: //; s/[0-9]{4}-[0-9-]+T[0-9:.]+Z?//g; s/[0-9]+(\.[0-9]+)?(ms|s|µs)/N\2/g' | cut -c1-200 | sort | uniq -c | sort -rn | head -15
    echo "storm pod restarts: $($K get pods -l app=storm --no-headers | awk "{s+=\$4} END {print s+0}")"
    echo "last stats lines:"; grep -i "ops/s\|throughput\|Stats" $R/storm/all.log | tail -4; } > $R/storm/summary.txt
  $K delete deploy storm --wait=true
  $K wait --for=delete pod -l app=storm --timeout=180s; echo "$(date -u +%H:%M:%S) storm clients gone" ;;
esac
