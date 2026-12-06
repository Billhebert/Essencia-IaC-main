#!/usr/bin/env bash
set -euo pipefail
umask 077

EIP="${1:?informe o EIP publico}"
AWS_REGION="${2:?informe a regiao AWS}"
GOLD_BUCKET="${3:?informe o nome do bucket Gold}"
APP_RUNTIME_SECRET_ARN="${4:?informe o ARN do segredo runtime}"
COMPROVANTES_BUCKET="${5:?informe o bucket de comprovantes}"
EXPECTED_WORKERS="${6:?informe a quantidade de workers de aplicacao}"
MODE="${7:-configure}"
DIR=/opt/studio
mkdir -p "$DIR"

# Runtime assets were extracted into /opt/studio by the cluster bootstrap.

if [ "$MODE" = run ]; then
  exec >>/var/log/studio-app-deploy.log 2>&1
  set +x
  echo "Deploy da aplicacao iniciado em $(date -Is)"

  # 3 managers + N app workers + one MySQL + one RabbitMQ node.
  REQUIRED_READY=$((EXPECTED_WORKERS + 5))
  REQUIRED_ROLE_NODES=$((EXPECTED_WORKERS + 2))
  READY=0
  ROLE_NODES=0
  for attempt in $(seq 1 120); do
    READY=$(docker node ls 2>/dev/null | grep -c ' Ready' || true)
    ROLE_NODES=$(docker node ls -q 2>/dev/null \
      | xargs -n1 docker node inspect --format '{{index .Spec.Labels "role"}}' 2>/dev/null \
      | grep -cE '^(app|database|rabbitmq)$' || true)
    if [ "$READY" -ge "$REQUIRED_READY" ] && [ "$ROLE_NODES" -ge "$REQUIRED_ROLE_NODES" ]; then
      break
    fi
    sleep 15
  done
  if [ "$READY" -lt "$REQUIRED_READY" ] || [ "$ROLE_NODES" -lt "$REQUIRED_ROLE_NODES" ]; then
    echo "TIMEOUT aguardando nos/labels (ready=$READY roles=$ROLE_NODES)"
    exit 1
  fi

  umask 077
  install -d -m 0700 "$DIR/secrets"
  trap 'rm -f "$DIR/runtime-secrets.json" "$DIR/runtime-config.env" "$DIR"/secrets/*' EXIT
  aws secretsmanager get-secret-value \
    --secret-id "$APP_RUNTIME_SECRET_ARN" \
    --region "$AWS_REGION" \
    --query SecretString --output text > "$DIR/runtime-secrets.json"
  python3 - "$DIR/runtime-secrets.json" "$DIR/secrets" <<'PY'
import json
import shlex
import sys
from pathlib import Path

values = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
mapping = {
    "MYSQL_ROOT_PASSWORD": "mysql-root",
    "MYSQL_USER": "mysql-user",
    "MYSQL_PASSWORD": "mysql-password",
    "JWT_SECRET": "jwt-secret",
    "RABBITMQ_USER": "rabbitmq-user",
    "RABBITMQ_PASSWORD": "rabbitmq-password",
    "WAHA_API_KEY": "waha-api-key",
    "WAHA_DASHBOARD_PASSWORD": "waha-dashboard-password",
    "DASHBOARD_API_TOKEN": "dashboard-api-token",
    "GRAFANA_ADMIN_PASSWORD": "grafana-admin-password",
    "MAIL_USERNAME": "mail-username",
    "MAIL_PASSWORD": "mail-password",
}
optional = {"MAIL_USERNAME", "MAIL_PASSWORD"}
missing = [key for key in mapping if key not in optional and (not isinstance(values.get(key), str) or not values[key].strip())]
if missing:
    raise SystemExit("campos ausentes no segredo runtime: " + ",".join(missing))
for key, filename in mapping.items():
    value = values.get(key, "")
    if not isinstance(value, str) or value != value.strip():
        raise SystemExit("campo do segredo runtime deve ser texto sem espacos laterais: " + key)
    if key in optional and "\n" in value:
        raise SystemExit("credencial SMTP nao pode conter quebras de linha")
    Path(sys.argv[2], filename).write_text(value, encoding="utf-8")

config_defaults = {
    "EMAIL_PROVIDER": "noop",
    "EMAIL_FROM": "nao-responda@studioessencia.com",
    "MAIL_HOST": "localhost",
    "MAIL_PORT": "587",
    "MAIL_SMTP_AUTH": "true",
    "MAIL_SMTP_STARTTLS": "true",
}
config = {}
for key, default in config_defaults.items():
    value = values.get(key, default)
    if not isinstance(value, str) or not value:
        raise SystemExit("campo de configuracao runtime invalido: " + key)
    config[key] = value
if config["EMAIL_PROVIDER"] not in {"noop", "smtp"}:
    raise SystemExit("EMAIL_PROVIDER deve ser noop ou smtp")
if not config["MAIL_PORT"].isdigit() or not 1 <= int(config["MAIL_PORT"]) <= 65535:
    raise SystemExit("MAIL_PORT deve ser uma porta TCP valida")
for key in ("MAIL_SMTP_AUTH", "MAIL_SMTP_STARTTLS"):
    config[key] = config[key].lower()
    if config[key] not in {"true", "false"}:
        raise SystemExit(key + " deve ser true ou false")
if config["EMAIL_PROVIDER"] == "smtp" and config["MAIL_SMTP_AUTH"] == "true":
    for key in optional:
        if not values.get(key, "").strip():
            raise SystemExit("SMTP autenticado requer " + key)
Path(sys.argv[1]).with_name("runtime-config.env").write_text(
    "".join(f"export {key}={shlex.quote(value)}\n" for key, value in config.items()),
    encoding="utf-8",
)
PY
  chmod 0600 "$DIR"/secrets/*
  # Apenas configuracoes nao sensiveis; credenciais SMTP permanecem nos Docker secrets.
  source "$DIR/runtime-config.env"
  rm -f "$DIR/runtime-config.env"
  rm -f "$DIR/runtime-secrets.json"

  declare -A secret_files=(
    [mysql_root_password]=mysql-root
    [mysql_user]=mysql-user
    [mysql_password]=mysql-password
    [jwt_secret]=jwt-secret
    [rabbitmq_user]=rabbitmq-user
    [rabbitmq_password]=rabbitmq-password
    [waha_api_key]=waha-api-key
    [waha_dashboard_password]=waha-dashboard-password
    [dashboard_api_token]=dashboard-api-token
    [grafana_admin_password]=grafana-admin-password
  )
  declare -A active_secrets=()
  for logical_name in "${!secret_files[@]}"; do
    source_name="${logical_name}_v1"
    source_file="$DIR/secrets/${secret_files[$logical_name]}"
    content_hash=$(sha256sum "$source_file" | cut -c1-16)
    active_name="${source_name}_${content_hash}"
    if ! docker secret inspect "$active_name" >/dev/null 2>&1; then
      docker secret create --label studio-essencia=true "$active_name" "$source_file"
    fi
  active_secrets[$logical_name]="$active_name"
  done
  if [ "$EMAIL_PROVIDER" = smtp ] && [ "${MAIL_SMTP_AUTH,,}" = true ]; then
    for logical_name in mail_username mail_password; do
      source_file="$DIR/secrets/${logical_name//_/-}"
      if [ ! -s "$source_file" ]; then
        echo "EMAIL_PROVIDER=smtp com autenticacao requer $logical_name no segredo runtime"
        exit 1
      fi
      active_name="${logical_name}_v1_$(sha256sum "$source_file" | cut -c1-16)"
      if ! docker secret inspect "$active_name" >/dev/null 2>&1; then
        docker secret create --label studio-essencia=true "$active_name" "$source_file"
      fi
      active_secrets[$logical_name]="$active_name"
    done
    for logical_name in mail_username mail_password; do
      sed -i "s#name: ${logical_name}_v1#name: ${active_secrets[$logical_name]}#" "$DIR/compose.yml"
    done
  else
    python3 - "$DIR/compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
result = []
skip_indent = None
for line in lines:
    if skip_indent is not None:
        if not line.strip() or len(line) - len(line.lstrip()) > skip_indent:
            continue
        skip_indent = None
    if line in ("      - source: mail_username", "      - source: mail_password"):
        skip_indent = 6
        continue
    if line in ("  mail_username:", "  mail_password:"):
        skip_indent = 2
        continue
    result.append(line)
path.write_text("\n".join(result) + "\n", encoding="utf-8")
PY
  fi

  declare -A config_files=(
    [rabbitmq_config]=rabbitmq.conf
    [grafana_ini]=grafana/grafana.ini
    [grafana_infinity_datasource]=grafana/provisioning/datasources/studio-gold.yml
    [grafana_dashboard_provider]=grafana/provisioning/dashboards/provider.yml
    [grafana_dashboard]=grafana/dashboards/studio-essencia-gold.json
  )
  declare -A active_configs=()
  for logical_name in "${!config_files[@]}"; do
    source_name="${logical_name}_v1"
    source_file="$DIR/${config_files[$logical_name]}"
    content_hash=$(sha256sum "$source_file" | cut -c1-16)
    active_name="${source_name}_${content_hash}"
    if ! docker config inspect "$active_name" >/dev/null 2>&1; then
      docker config create --label studio-essencia=true "$active_name" "$source_file"
    fi
    active_configs[$logical_name]="$active_name"
  done
  rm -f "$DIR"/secrets/*
  trap - EXIT

  # Update external secret names in this deploy's Compose without putting values in env.
  for logical_name in "${!active_secrets[@]}"; do
    case "$logical_name" in mail_username|mail_password) continue ;; esac
    sed -i "s#name: ${logical_name}_v1#name: ${active_secrets[$logical_name]}#" "$DIR/compose.yml"
  done
  for logical_name in "${!active_configs[@]}"; do
    sed -i "s#name: ${logical_name}_v1#name: ${active_configs[$logical_name]}#" "$DIR/compose.yml"
  done

  # Put secret names only in Compose's external-secret references; values stay in
  # Docker's encrypted Swarm secret store and are mounted inside each task.

  if [ -z "$GOLD_BUCKET" ] || [[ ! "$GOLD_BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]]; then
    echo "Nome de bucket Gold invalido: $GOLD_BUCKET"
    exit 1
  fi

  export AWS_REGION EIP
  export AWS_S3_BUCKET_GOLD="$GOLD_BUCKET"
  export AWS_S3_BUCKET_COMPROVANTES="$COMPROVANTES_BUCKET"
  export AWS_S3_REGION="$AWS_REGION"
  export CORS_ALLOWEDORIGINS="http://$EIP,http://$EIP:8080"
  export API_BASE_URL="http://$EIP:8080"
  export GRAFANA_ROOT_URL="http://$EIP:3001/grafana/"
  export EMAIL_PROVIDER EMAIL_FROM MAIL_HOST MAIL_PORT MAIL_SMTP_AUTH MAIL_SMTP_STARTTLS
  docker stack deploy --with-registry-auth --prune --compose-file "$DIR/compose.yml" studio-essencia

  RUNNING=0
  SERVICE_COUNT=8
  for attempt in $(seq 1 100); do
    RUNNING=$(docker stack services studio-essencia --format '{{.Name}} {{.Replicas}}' 2>/dev/null \
      | awk '$2 == "1/1" {count++} END {print count+0}')
    if [ "$RUNNING" -ge "$SERVICE_COUNT" ]; then
      echo "Deploy concluido: $RUNNING/$SERVICE_COUNT servicos em 1/1"
      exit 0
    fi
    sleep 15
  done
  echo "TIMEOUT: servicos saudaveis em 1/1: $RUNNING/$SERVICE_COUNT"
  docker stack services studio-essencia
  exit 1
fi

cp "$DIR/app-compose.yml" "$DIR/compose.yml"
setsid bash "$0" "$EIP" "$AWS_REGION" "$GOLD_BUCKET" "$APP_RUNTIME_SECRET_ARN" "$COMPROVANTES_BUCKET" "$EXPECTED_WORKERS" run \
  </dev/null >/dev/null 2>&1 &
echo "Publicacao iniciada em background; log em /var/log/studio-app-deploy.log"
