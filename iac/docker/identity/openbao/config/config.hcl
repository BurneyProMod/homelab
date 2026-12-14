storage "file" {
  path = "/openbao/file"
}

listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = true
}

ui       = true
# Address clients are told to use (redirects, OIDC callbacks). *.pve.lan is no
# longer served (Caddy answers 308); the edge name is the live one.
# Takes effect on restart, which seals OpenBao: deploy with the owner present.
api_addr = "https://openbao.burney.network"
