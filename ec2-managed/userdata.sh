#!/bin/bash
# First boot of every instance: Docker with the compose plugin, the images the setup uses, a `node`
# command that runs Node in a container (the helper scripts call `node`), and the RDS CA bundle
# (WEBINY_PG_SSL_CA on the API machines, PGSSLROOTCERT for psql on the runner).
set -euxo pipefail
dnf install -y docker
systemctl enable --now docker
usermod -aG docker ec2-user
mkdir -p /usr/libexec/docker/cli-plugins
curl -fsSL https://github.com/docker/compose/releases/download/v2.32.4/docker-compose-linux-aarch64 \
    -o /usr/libexec/docker/cli-plugins/docker-compose
chmod +x /usr/libexec/docker/cli-plugins/docker-compose
cat > /usr/local/bin/node <<'EOF'
#!/bin/sh
exec docker run --rm -i --network host -v "$PWD:$PWD" -w "$PWD" node:24-slim node "$@"
EOF
chmod +x /usr/local/bin/node
curl -fsSL https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem -o /etc/rds-ca.pem
for image in postgres:17 node:24-slim grafana/k6:latest; do
    docker pull "$image"
done
touch /var/lib/lt-ready
