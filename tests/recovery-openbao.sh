#!/usr/bin/env bash
# A clean Raft volume, a synthetic static seal and no host mounts or network.
set -euo pipefail
podman run --rm -i --network none --entrypoint sh \
  quay.io/openbao/openbao@sha256:6e7c059d654591ae0bc342e9d86d7f8e8c63ecc3353d1b7ea9087da302969908 -eu <<'SH'
umask 077
cd /tmp
export BAO_ADDR=http://127.0.0.1:8200
head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >seal
cat >server.hcl <<'HCL'
api_addr = "http://127.0.0.1:8200"
cluster_addr = "https://127.0.0.1:8201"
listener "tcp" {
  address = "127.0.0.1:8200"
  tls_disable = true
}
storage "raft" {
  path = "/tmp/data"
  node_id = "openbao-0"
}
seal "static" {
  current_key_id = "1"
  current_key = "file:///tmp/seal"
}
HCL
start() {
  bao server -config=server.hcl >server.log 2>&1 &
  pid=$!
  for i in $(seq 30); do
    kill -0 "$pid" || { grep -iE 'error|failed|invalid' server.log >&2; exit 1; }
    status=0
    bao status >/dev/null 2>&1 || status=$?
    if [ "$status" = "$1" ]; then return; fi
    sleep 1
  done
  exit 1
}
init() {
  mkdir data
  start 2
  bao operator init -recovery-shares=1 -recovery-threshold=1 >init.txt
  BAO_TOKEN=$(awk '/Initial Root Token:/ {print $NF}' init.txt)
  export BAO_TOKEN
  test -n "$BAO_TOKEN"
}
stop() {
  kill "$pid"
  wait "$pid"
}
init
original=$BAO_TOKEN
bao secrets enable -path=secret kv-v2 >/dev/null
marker=$(head -c 24 /dev/urandom | base64)
bao kv put secret/rehearsal value="$marker" >/dev/null
bao operator raft snapshot save backup.snap
stop
mv data lost
init
bao operator raft snapshot restore -force backup.snap
stop
BAO_TOKEN=$original
mv seal original-seal
head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >seal
start 2
sleep 3
bao status >status.txt || test "$?" = 2
grep -Eq '^Initialized[[:space:]]+true' status.txt
grep -Eq '^Sealed[[:space:]]+true' status.txt
stop
mv original-seal seal
start 0
test "$(bao kv get -field=value secret/rehearsal)" = "$marker"
stop
echo 'OpenBao: wrong key left the restore sealed; original key recovered the marker.'
SH
