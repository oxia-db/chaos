#!/usr/bin/env bash
# Starts one continuous-chaos run against oxia at <sha>, detached as a systemd user unit (chaos-e2e-<NNN>),
# so it outlives the shell that started it.
#   start.sh <sha> [scenario]          (default scenario: mixed-nasty)
# Env:
#   OXIA_SRC   oxia-db/oxia checkout (a git worktree is fine) used to build the base image oxia/oxia:chaos-main-<sha>
#              when it doesn't exist yet; the build checks out <sha> detached.
#   RUNS_DIR   where run directories go (default ~/chaos-runs); each run is <RUNS_DIR>/<NNN>-<scenario>/.
#   CLUSTER    kind cluster name (default dp); KUBE_CONTEXT defaults to kind-$CLUSTER.
#   YQ, DB_DIGEST  paths of yq (v4) and db_digest when they are not on PATH / in bin/.
# State of the latest run: $RUNS_DIR/state. The pinned image tag is oxia/oxia:chaos-rust-<sha>.
set -eu
L=$(cd "$(dirname "$0")" && pwd)
SHA=$1; SCEN=${2:-mixed-nasty}
RUNS_DIR=${RUNS_DIR:-$HOME/chaos-runs}; CLUSTER=${CLUSTER:-dp}; KUBE_CONTEXT=${KUBE_CONTEXT:-kind-$CLUSTER}
mkdir -p "$RUNS_DIR"
if systemctl --user is-active -q 'chaos-e2e-*' 2>/dev/null; then echo "a chaos-e2e run is already active"; exit 1; fi

# Base image: a plain `docker build` of oxia at <sha>
if ! docker image inspect oxia/oxia:chaos-main-$SHA >/dev/null 2>&1; then
  : "${OXIA_SRC:?set OXIA_SRC to an oxia-db/oxia checkout to build oxia/oxia:chaos-main-$SHA}"
  git -C "$OXIA_SRC" fetch -q origin
  git -C "$OXIA_SRC" checkout -q --detach "$SHA"
  docker build -t oxia/oxia:chaos-main-$SHA "$OXIA_SRC"
fi
GRPC_COMPIO=""
[ -n "${OXIA_SRC:-}" ] && GRPC_COMPIO=$(git -C "$OXIA_SRC" show "$SHA:Cargo.lock" 2>/dev/null | grep -A1 '^name = "grpc-compio"$' | sed -n 's/version = "\(.*\)"/\1/p')

# Chaos Mesh's daemon on iptables-nft (kernels without the legacy iptables filter table never inject NetworkChaos otherwise)
if ! docker exec $CLUSTER-control-plane crictl inspecti ghcr.io/chaos-mesh/chaos-daemon:v2.8.4-nft >/dev/null 2>&1; then
  docker build -t ghcr.io/chaos-mesh/chaos-daemon:v2.8.4-nft "$L/chaos-daemon-nft"
  kind load docker-image ghcr.io/chaos-mesh/chaos-daemon:v2.8.4-nft --name $CLUSTER
fi

LAST=$(ls "$RUNS_DIR" | sed -n 's/^\([0-9]\{3\}\)-.*/\1/p' | sort -n | tail -1)
ITER=$(printf %03d $((10#${LAST:-0} + 1)))
R=$RUNS_DIR/$ITER-$SCEN; mkdir -p "$R"
UNIT=chaos-e2e-$ITER
cat > "$RUNS_DIR/state" <<EOF
ITER=$ITER
SHA=$SHA
SCENARIO=$SCEN
UNIT=$UNIT
RUN_DIR=$R
START=$(date -u +%Y-%m-%dT%H:%MZ)
GRPC_COMPIO=$GRPC_COMPIO
EOF
systemd-run --user --unit=$UNIT --collect \
  --setenv=PATH="$PATH" --setenv=HOME="$HOME" --setenv=CLUSTER=$CLUSTER --setenv=KUBE_CONTEXT=$KUBE_CONTEXT \
  --setenv=BASE=oxia/oxia:chaos-main-$SHA --setenv=TAG=chaos-rust-$SHA \
  ${YQ:+--setenv=YQ=$YQ} ${DB_DIGEST:+--setenv=DB_DIGEST=$DB_DIGEST} \
  bash -c "'$L/run.sh' $SCEN '$R' $SHA > '$R/loop.log' 2>&1; echo \$? > '$R/exit'"
echo "started $UNIT: $SCEN on $SHA -> $R"
