{ pkgs, ... }:
{
  # Only the constrained intermediate can sign on Atlas. The root key never
  # leaves the generator sandbox, even in encrypted form.
  clan.core.vars.generators.kin-admin = {
    files."root.crt".secret = false;
    files."issuer.crt".secret = false;
    files."issuer.key".secret = true;
    runtimeInputs = [ pkgs.openssl ];
    script = ''
      umask 077
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
        -keyout root.key -out "$out/root.crt" -days 3650 -sha256 \
        -subj '/CN=kin admin root CA' \
        -addext 'basicConstraints=critical,CA:TRUE,pathlen:1' \
        -addext 'keyUsage=critical,keyCertSign,cRLSign'
      openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
        -keyout "$out/issuer.key" -out issuer.csr -subj '/CN=kin admin issuer'
      openssl x509 -req -in issuer.csr -CA "$out/root.crt" -CAkey root.key \
        -out "$out/issuer.crt" -days 3649 -sha256 -extfile /dev/stdin <<'EXT'
      basicConstraints=critical,CA:TRUE,pathlen:0
      keyUsage=critical,keyCertSign,cRLSign
      extendedKeyUsage=serverAuth
      nameConstraints=critical,permitted;DNS:.kin.internal,excluded;IP:0.0.0.0/0.0.0.0,excluded;IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0
      EXT
    '';
  };
}
