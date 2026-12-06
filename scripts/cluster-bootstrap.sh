#!/usr/bin/env bash
set -euo pipefail
# Runtime assets are extracted by the CloudFormation UserData wrapper before this script runs.
MANAGER1_PRIVATE_IP="${1:?manager1 IP required}"
MANAGER2_PRIVATE_IP="${2:?manager2 IP required}"
MANAGER3_PRIVATE_IP="${3:?manager3 IP required}"
PUBLIC_HOST="${4:?public host required}"
AWS_REGION="${5:?AWS region required}"
GOLD_BUCKET="${6:?Gold bucket name required}"
APP_RUNTIME_SECRET_ARN="${7:?runtime secret ARN required}"
COMPROVANTES_BUCKET="${8:?comprovantes bucket required}"
WORKER_COUNT="${9:?worker count required}"
export DEBIAN_FRONTEND=noninteractive

apt_update() {
  for attempt in $(seq 1 120); do
    if apt-get update -y; then
      return 0
    fi
    echo "Aguardando apt $attempt/120"
    sleep 10
  done
  return 1
}

install_packages() {
  for attempt in $(seq 1 30); do
    if apt-get install -y "$@"; then
      return 0
    fi
    echo "Retry apt $attempt/30"
    sleep 10
  done
  return 1
}

mount_data_volume() {
  DATA_DEVICE=$(blkid -L studio-data || true)
  ROOT_SOURCE=$(findmnt -n -o SOURCE / || true)
  ROOT_DISK=""
  if [ -n "$ROOT_SOURCE" ]; then
    ROOT_DISK=$(lsblk -no PKNAME "$ROOT_SOURCE" 2>/dev/null | head -n 1 || true)
  fi
  if [ -z "$DATA_DEVICE" ]; then
    for attempt in $(seq 1 120); do
      DATA_DEVICE=""
      for dev in $(lsblk -dpno NAME,TYPE | awk '$2=="disk" {print $1}'); do
        if [ "$(basename "$dev")" = "$ROOT_DISK" ]; then
          continue
        fi
        if lsblk -no MOUNTPOINT "$dev" | grep -q '/'; then
          continue
        fi
        if [ "$(lsblk -no NAME "$dev" | wc -l)" -eq 1 ]; then
          DATA_DEVICE="$dev"
          break
        fi
      done
      if [ -n "$DATA_DEVICE" ]; then
        break
      fi
      echo "Aguardando EBS $attempt/120"
      sleep 5
    done
  fi
  if [ -z "$DATA_DEVICE" ]; then
    echo "Volume EBS ausente"
    exit 1
  fi
  if blkid "$DATA_DEVICE" >/dev/null 2>&1; then
    e2label "$DATA_DEVICE" studio-data || true
  else
    mkfs.ext4 -F -L studio-data "$DATA_DEVICE"
  fi
  mkdir -p /data
  mountpoint -q /data || mount "$DATA_DEVICE" /data
  grep -q 'LABEL=studio-data' /etc/fstab || echo 'LABEL=studio-data /data ext4 defaults,nofail 0 2' >> /etc/fstab
  install -d -m 0770 /data/mysql /data/rabbitmq /data/redis
  chown -R 999:999 /data/mysql /data/rabbitmq /data/redis || true
}

apt_update
install_packages ca-certificates curl python3 openssh-server openssh-client e2fsprogs util-linux awscli

IMDS_TOKEN=""
for attempt in $(seq 1 30); do
  if IMDS_TOKEN=$(curl -fsS -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600"); then
    break
  fi
  echo "Aguardando IMDS $attempt/30"
  sleep 2
done
if [ -z "$IMDS_TOKEN" ]; then
  echo "IMDS ausente"
  exit 1
fi
INSTANCE_ID=$(curl -fsS -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" http://169.254.169.254/latest/meta-data/instance-id)
ROLE=""
for attempt in $(seq 1 60); do
  ROLE=$(curl -fsS -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" http://169.254.169.254/latest/meta-data/tags/instance/Role || true)
  if [ -n "$ROLE" ]; then
    break
  fi
  echo "Aguardando Role $attempt/60"
  sleep 5
done
if [ -z "$ROLE" ]; then
  echo "Role tag ausente"
  exit 1
fi

case "$ROLE" in
  manager-1) HOSTNAME=manager-1 ;;
  manager-2) HOSTNAME=manager-2 ;;
  manager-3) HOSTNAME=manager-3 ;;
  app) HOSTNAME="app-worker-$INSTANCE_ID" ;;
  mysql) HOSTNAME=mysql-data ;;
  rabbitmq) HOSTNAME=rabbitmq-data ;;
  *)
  echo "Role invalido: $ROLE"
    exit 1
    ;;
esac
hostnamectl set-hostname "$HOSTNAME"

if [ "$ROLE" = "mysql" ] || [ "$ROLE" = "rabbitmq" ]; then
  mount_data_volume
fi

DOCKER_OK=false
for attempt in $(seq 1 30); do
  if curl -fsSL https://get.docker.com -o /tmp/get-docker.sh; then
    if sh /tmp/get-docker.sh; then
      DOCKER_OK=true
      break
    fi
  fi
  echo "Retry Docker $attempt/30"
  sleep 10
done
if [ "$DOCKER_OK" != "true" ]; then
  echo "Docker falhou"
  exit 1
fi
usermod -aG docker ubuntu || true
systemctl enable --now docker

MANAGER1_IP="$MANAGER1_PRIVATE_IP"
MANAGER2_IP="$MANAGER2_PRIVATE_IP"
MANAGER3_IP="$MANAGER3_PRIVATE_IP"

install_token_service() {
  install -d -m 0700 /opt/swarm
  docker swarm join-token -q worker > /opt/swarm/worker-token
  docker swarm join-token -q manager > /opt/swarm/manager-token
  chmod 0600 /opt/swarm/worker-token /opt/swarm/manager-token

  cat >/etc/systemd/system/swarm-token.service <<'UNIT'
[Unit]
Description=Swarm token service
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/swarm
ExecStart=/usr/bin/python3 -m http.server 8081 --bind 0.0.0.0
Restart=always
User=root
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable --now swarm-token.service
}

install_labeler() {
  cat >/usr/local/bin/swarm-labeler.sh <<'LABELER'
#!/bin/bash
set -u
while true; do
  if docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -q active; then
    for node in $(docker node ls --format '{{.ID}}' 2>/dev/null || true); do
      hostname=$(docker node inspect "$node" --format '{{.Description.Hostname}}' 2>/dev/null || true)
      case "$hostname" in
        app-worker-*) role=app ;;
        mysql-data) role=database ;;
        rabbitmq-data) role=rabbitmq ;;
        manager-*) role=manager ;;
        *) continue ;;
      esac
      current=$(docker node inspect "$node" --format '{{index .Spec.Labels "role"}}' 2>/dev/null || true)
      if [ "$current" != "$role" ]; then
        docker node update --label-add "role=$role" "$node" >/dev/null 2>&1 || true
      fi
    done
  fi
  sleep 30
done
LABELER
  chmod 0755 /usr/local/bin/swarm-labeler.sh

  cat >/etc/systemd/system/swarm-labeler.service <<'UNIT'
[Unit]
Description=Swarm node labeler
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/swarm-labeler.sh
Restart=always
User=root
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable --now swarm-labeler.service
}

install_sftp() {
  mkdir -p /srv/urubu/data
  chown root:root /srv/urubu
  chmod 0755 /srv/urubu
  useradd -m -d /srv/urubu/data -s /usr/sbin/nologin urubu_sftp || true
  chown -R urubu_sftp:urubu_sftp /srv/urubu/data

  if [ ! -f /root/urubusftp ]; then
    ssh-keygen -t ed25519 -f /root/urubusftp -N "" -C "urubu-sftp-key"
  fi

  mkdir -p /srv/urubu/data/.ssh
  cat /root/urubusftp.pub > /srv/urubu/data/.ssh/authorized_keys
  chown -R urubu_sftp:urubu_sftp /srv/urubu/data/.ssh
  chmod 0700 /srv/urubu/data/.ssh
  chmod 0600 /srv/urubu/data/.ssh/authorized_keys

  if ! grep -q '^Match User urubu_sftp' /etc/ssh/sshd_config; then
    cat >> /etc/ssh/sshd_config <<'SFTP'

Match User urubu_sftp
    ForceCommand internal-sftp
    ChrootDirectory /srv/urubu
    PermitTTY no
    X11Forwarding no
    AllowTcpForwarding no
    AuthorizedKeysFile .ssh/authorized_keys
SFTP
  fi

  systemctl daemon-reload
  systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
}

get_worker_token() {
  for attempt in $(seq 1 180); do
    for manager_ip in "$MANAGER1_IP" "$MANAGER2_IP" "$MANAGER3_IP"; do
      if curl -fsS "http://$manager_ip:8081/worker-token" -o /tmp/worker-token; then
        cat /tmp/worker-token
        return 0
      fi
    done
    echo "Aguardando token worker $attempt/180"
    sleep 5
  done
  return 1
}

join_as_worker() {
  WORKER_TOKEN=$(get_worker_token) || {
    echo "Token worker indisponivel"
    exit 1
  }

  for attempt in $(seq 1 60); do
    if [ "$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || true)" = "active" ]; then
      return 0
    fi
    for manager_ip in "$MANAGER1_IP" "$MANAGER2_IP" "$MANAGER3_IP"; do
      if docker swarm join --token "$WORKER_TOKEN" "$manager_ip:2377"; then
        return 0
      fi
    done
    echo "Retry Swarm $attempt/60"
    sleep 5
  done
  return 1
}

publish_application() {
  mkdir -p /opt/studio
  bash /opt/studio/app-bootstrap.sh "$PUBLIC_HOST" "$AWS_REGION" "$GOLD_BUCKET" "$APP_RUNTIME_SECRET_ARN" "$COMPROVANTES_BUCKET" "$WORKER_COUNT"
}

case "$ROLE" in
  manager-1)
    if [ "$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || true)" != "active" ]; then
      docker swarm init \
        --advertise-addr "$MANAGER1_IP" \
        --default-addr-pool 172.30.0.0/16 \
        --default-addr-pool-mask-length 24
    fi
    install_token_service
    install_labeler
    install_sftp
    publish_application
    ;;
  manager-2|manager-3)
    MANAGER_TOKEN=""
    for attempt in $(seq 1 180); do
      if curl -fsS "http://$MANAGER1_IP:8081/manager-token" -o /tmp/manager-token; then
        MANAGER_TOKEN=$(cat /tmp/manager-token)
        break
      fi
      echo "Aguardando token manager $attempt/180"
      sleep 5
    done
    if [ -z "$MANAGER_TOKEN" ]; then
      echo "Token manager indisponivel"
      exit 1
    fi

    if [ "$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || true)" != "active" ]; then
      JOINED=false
      for attempt in $(seq 1 60); do
        if docker swarm join --token "$MANAGER_TOKEN" "$MANAGER1_IP:2377"; then
          JOINED=true
          break
        fi
        echo "Retry manager $attempt/60"
        sleep 5
      done
      if [ "$JOINED" != "true" ]; then
        echo "Falha join manager"
        exit 1
      fi
    fi
    install_token_service
    install_labeler
    ;;
  app|mysql|rabbitmq)
    join_as_worker
    ;;
esac

echo "Bootstrap: $ROLE/$HOSTNAME"
