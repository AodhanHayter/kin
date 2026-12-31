#!/usr/bin/env fish
# Run as a cluster operator after creating the fissio-storage namespace.
argparse --min-args=1 --max-args=1 rotate -- $argv; or exit 1
set -l action create
if set -q _flag_rotate
    set action rotate
end
set -l k kubectl --context $argv[1]
$k get namespace fissio-storage >/dev/null; or exit 1

# Keep the short-lived JWT on stdin and the generated account keys inside OpenBao's pod.
$k -n openbao create token openbao-admin --duration=10m | $k -n openbao exec -i openbao-0 -- sh -ec '
    set -o pipefail
    token=$(tr -d "\n" | bao write -field=token auth/kubernetes/login role=admin jwt=-)
    export BAO_TOKEN="$token"
    trap "bao token revoke -self >/dev/null" EXIT
    path=fissio/dev/storage/azurite
    version=0
    if [ "$1" = rotate ]; then
        version=$(bao read -field=current_version "secret/metadata/$path")
    fi
    if [ "$1" = rotate ] || ! bao kv metadata get "secret/$path" >/dev/null 2>&1; then
        accounts=""
        for name in fissiolake fulcrumlake htslake referencelake; do
            key=$(head -c 32 /dev/urandom | base64)
            accounts="${accounts:+$accounts;}$name:$key"
        done
        printf %s "$accounts" | bao kv put -cas="$version" "secret/$path" AZURITE_ACCOUNTS=-
    fi
    echo "path \"secret/data/$path\" { capabilities = [\"read\"] }" | bao policy write fissio-storage -
    bao write auth/kubernetes/role/fissio-storage bound_service_account_names=openbao-reader \
        bound_service_account_namespaces=fissio-storage token_policies=fissio-storage token_ttl=5m token_max_ttl=15m
' sh $action
