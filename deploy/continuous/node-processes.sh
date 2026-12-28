# Lists the processes of the pods with the given UIDs, separated by |, one per line: pid, parent, state, name and command
# line. It runs on the kind node:  docker exec -i <node> sh -s <uids> < node-processes.sh
cd /proc
for pid in [0-9]*; do
  grep -qE "pod($1)" $pid/cgroup 2>/dev/null || continue
  name="" state="" parent=""
  while read -r key value _; do
    case $key in Name:) name=$value ;; State:) state=$value ;; PPid:) parent=$value ;; esac
  done 2>/dev/null < $pid/status
  echo "$pid $parent $state $name :: $(tr '\0' ' ' 2>/dev/null < $pid/cmdline)"
done
