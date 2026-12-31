#!/usr/bin/env fish
# Run on Lenny as root. List at most one object per bucket, discard the body.
set clients longhorn etcd loki openbao
set buckets longhorn-backups etcd-snapshots loki-chunks openbao-snapshots
for i in (seq 4)
    set dir /run/secrets/vars/garage-$clients[$i]-key
    set id (string collect < $dir/access-key-id); or exit 1
    set secret (string collect < $dir/secret-access-key); or exit 1
    string match -rq '^GK[0-9a-f]{24}$' -- $id; or exit 1
    string match -rq '^[0-9a-f]{64}$' -- $secret; or exit 1
    for j in (seq 4)
        set expected 403
        if test $i -eq $j
            set expected 200
        end
        set code (printf 'user = "%s:%s"\n' $id $secret | curl -q --config - --aws-sigv4 aws:amz:garage:s3 \
            --noproxy '*' --max-time 10 -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:3900/$buckets[$j]?list-type=2&max-keys=1")
        if test "$code" != "$expected"
            echo "$clients[$i] to $buckets[$j]: expected $expected, got $code" >&2
            exit 1
        end
    end
end
echo 'Garage: each key can list its own bucket and no other service bucket.'
