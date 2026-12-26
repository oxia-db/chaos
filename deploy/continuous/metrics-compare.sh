#!/usr/bin/env bash
# Compares the /metrics of the Go and the Rust data servers (dir with go-*.txt and rust-*.txt).
# Prints DOCUMENTED, KNOWN, KNOWN-GAP and UNEXPECTED lines. docs/rust/4-compatibility.md explains only the DOCUMENTED
# differences; a KNOWN-GAP is a metric that a dashboard still reads.
D=$1
fam() { cat $D/$1-*.txt | awk '/^# TYPE/ {print $3, $4}' | sort -u; }
fam go > $D/go.fam; fam rust > $D/rust.fam
comm -23 $D/go.fam $D/rust.fam | while read f t; do
  case $f in
    go_*|promhttp_*|oxia_server_kv_pebble_*) echo "DOCUMENTED go-only $f" ;;
    oxia_server_wal_*) echo "KNOWN-GAP $f go-only (the Rust log is fanwal, with fanwal_* metrics; oxia-nodes, oxia-shards and oxia-overview read it)" ;;
    *_milliseconds) grep -q "^${f%_milliseconds}_seconds " $D/rust.fam && echo "DOCUMENTED go-only $f, in seconds in Rust (D47)" || echo "UNEXPECTED go-only $f $t" ;;
    *) echo "UNEXPECTED go-only $f $t" ;;
  esac
done
comm -13 $D/go.fam $D/rust.fam | while read f t; do
  case $f in
    roble_*) echo "DOCUMENTED rust-only $f" ;;
    fanwal_*) echo "KNOWN rust-only $f (the log's own metrics; docs/rust/4-compatibility.md doesn't name them yet)" ;;
    oxia_server_*|oxia_dataserver_*) echo "DOCUMENTED rust-only $f (exported from zero; Go once first recorded)" ;;
    *) echo "UNEXPECTED rust-only $f $t" ;;
  esac
done
for f in $(join <(awk '{print $1}' $D/go.fam) <(awk '{print $1}' $D/rust.fam)); do
  [ $f = oxia_build_info ] && continue
  for impl in go rust; do
    cat $D/$impl-*.txt | grep -E "^${f}(_bucket|_sum|_count|_total)?\{" | sed -E 's/\{([^}]*)\}.*/ \1/' \
      | awk '{n=$1; m=split($2, kv, ","); delete a; k=0; for (j=1;j<=m;j++) {split(kv[j], p, "="); if (p[1]=="otel_scope_schema_url"||p[1]=="otel_scope_version") continue; if (p[1]=="le") {v=p[2]; gsub(/"/,"",v); a[++k]=(v=="+Inf" ? "le=+Inf" : sprintf("le=%.10g", v+0))} else a[++k]=p[1]}; asort(a); out=""; for (j=1;j<=k;j++) out=out","a[j]; print n, out}' | sort -u > $D/$impl.$f.labels
  done
  cmp -s $D/go.$f.labels $D/rust.$f.labels || { echo "UNEXPECTED labels-or-buckets $f"; diff $D/go.$f.labels $D/rust.$f.labels | grep '^[<>]' | head -3 | sed 's/^/    /'; }
  a=$(cat $D/go-*.txt | grep -m1 "^# HELP $f "); b=$(cat $D/rust-*.txt | grep -m1 "^# HELP $f ")
  if [ "$a" != "$b" ]; then [ -z "$b" ] && [ "$(echo "$a" | sed "s/^# HELP $f *//")" = "" ] && echo "DOCUMENTED help $f: empty in Go, no HELP line in Rust (OTel exporter)" || echo "UNEXPECTED help $f"; fi
done
rm -f $D/go.*.labels $D/rust.*.labels
