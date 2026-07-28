#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# openhands-aws.sh - Despliega OpenHands (Agent Canvas) en una EC2 de
#                    AWS Academy Learner Lab y lo expone por tunel SSH.
#
# Uso:
#   ./openhands-aws.sh deploy      # crea key pair + security group + EC2 + OpenHands
#   ./openhands-aws.sh status      # estado de la instancia
#   ./openhands-aws.sh tunnel      # abre tunel SSH  http://localhost:8000/canvas
#   ./openhands-aws.sh ssh         # shell en la instancia
#   ./openhands-aws.sh logs        # logs del contenedor de OpenHands
#   ./openhands-aws.sh public-on   # expone http://IP_PUBLICA:8080/canvas (pide API key)
#   ./openhands-aws.sh public-off  # cierra el 8080 y vuelve a solo-tunel
#   ./openhands-aws.sh key         # muestra la API key para entrar a la UI
#   ./openhands-aws.sh url         # URL actual de la UI
#   ./openhands-aws.sh allow-ip    # habilita SSH/8080 desde tu IP publica actual
#   ./openhands-aws.sh stop        # apaga la instancia (deja de gastar creditos)
#   ./openhands-aws.sh start       # la vuelve a encender (IP publica cambia)
#   ./openhands-aws.sh destroy     # borra instancia + security group
#
# Requisitos locales: aws cli, ssh, curl. (jq es opcional)
# Credenciales: exporta las del Learner Lab ("AWS Details" -> "AWS CLI") o
#               pegalas en ~/.aws/credentials. Duran ~4 h; al expirar solo hay
#               que volver a pegarlas y relanzar el comando.
# ------------------------------------------------------------------------------
set -euo pipefail

# ------------------------------- configuracion --------------------------------
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
NAME="${NAME:-openhands}"                       # prefijo de todos los recursos
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.medium}"     # Learner Lab: hasta t3.large
VOLUME_SIZE="${VOLUME_SIZE:-40}"                # GiB (imagenes docker pesan)
KEY_NAME="${KEY_NAME:-${NAME}-key}"
KEY_FILE="${KEY_FILE:-$HOME/.ssh/${KEY_NAME}.pem}"
SG_NAME="${SG_NAME:-${NAME}-sg}"
CANVAS_IMAGE="${CANVAS_IMAGE:-ghcr.io/openhands/agent-canvas:1.6.1}"
PUBLIC="${PUBLIC:-0}"                           # 1 = expone http://IP:8080/canvas (pide API key)
# OJO: agent-canvas 1.6.1 muestra pantalla de API key en el 8080 pero el backend
# NO la valida (/api/settings responde 200 sin key). La proteccion real es el SG,
# por eso 8080 se abre solo a tu IP salvo que fuerces OPEN_TO_WORLD=1.
OPEN_TO_WORLD="${OPEN_TO_WORLD:-0}"             # 1 = abre 22/8080 a 0.0.0.0/0 (inseguro)
API_KEY="${API_KEY:-}"                          # se genera en deploy si esta vacia
UBUNTU_SSM_PARAM="/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
SSH_USER="ubuntu"
LOCAL_PORT="${LOCAL_PORT:-8000}"
STATE_DIR="${STATE_DIR:-$HOME/.openhands-aws}"
STATE_FILE="$STATE_DIR/${NAME}-${AWS_REGION}.env"

export AWS_DEFAULT_REGION="$AWS_REGION"
export AWS_PAGER=""

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "falta el comando '$1'"; }

check_creds() {
  need aws
  aws sts get-caller-identity >/dev/null 2>&1 || die \
"credenciales invalidas o expiradas.
   Abri el Learner Lab -> 'AWS Details' -> 'AWS CLI' -> 'Show' y pega el bloque
   en ~/.aws/credentials (o exporta AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY /
   AWS_SESSION_TOKEN). Duran solo lo que dura la sesion del lab."
}

save_state() {
  mkdir -p "$STATE_DIR"
  { printf 'INSTANCE_ID=%s\n' "$1"; printf 'API_KEY=%s\n' "${2:-}"; } > "$STATE_FILE"
  chmod 600 "$STATE_FILE"
}

# Devuelve el id de la instancia (state file o busqueda por tag)
instance_id() {
  local id=""
  [ -f "$STATE_FILE" ] && id="$(. "$STATE_FILE"; echo "${INSTANCE_ID:-}")"
  if [ -n "$id" ]; then
    local st
    st="$(aws ec2 describe-instances --instance-ids "$id" \
          --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo "")"
    [ -n "$st" ] && [ "$st" != "terminated" ] && [ "$st" != "None" ] && { echo "$id"; return; }
  fi
  aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$NAME" \
              "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'sort_by(Reservations[].Instances[], &LaunchTime)[-1].InstanceId' \
    --output text 2>/dev/null | grep -v '^None$' || true
}

instance_ip() {
  aws ec2 describe-instances --instance-ids "$1" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text
}

my_ip() { curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]'; }

# ----------------------------------- deploy -----------------------------------
ensure_key_pair() {
  if aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
    [ -f "$KEY_FILE" ] || die "el key pair '$KEY_NAME' existe en AWS pero no encuentro $KEY_FILE.
   Borralo con: aws ec2 delete-key-pair --key-name $KEY_NAME   (y volve a correr deploy)
   o usa el del lab:  KEY_NAME=vockey KEY_FILE=/ruta/labsuser.pem ./openhands-aws.sh deploy"
    log "key pair '$KEY_NAME' ya existe"
  else
    log "creando key pair '$KEY_NAME' -> $KEY_FILE"
    mkdir -p "$(dirname "$KEY_FILE")"
    aws ec2 create-key-pair --key-name "$KEY_NAME" \
      --query 'KeyMaterial' --output text > "$KEY_FILE"
    chmod 400 "$KEY_FILE"
  fi
}

ensure_security_group() {
  local vpc sg ip
  vpc="$(aws ec2 describe-vpcs --filters Name=is-default,Values=true \
         --query 'Vpcs[0].VpcId' --output text)"
  [ "$vpc" != "None" ] || die "no hay VPC por defecto en $AWS_REGION"
  sg="$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
        "Name=vpc-id,Values=$vpc" --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo None)"
  if [ "$sg" = "None" ] || [ -z "$sg" ]; then
    log "creando security group '$SG_NAME'"
    sg="$(aws ec2 create-security-group --group-name "$SG_NAME" --vpc-id "$vpc" \
          --description "OpenHands Agent Canvas - solo SSH" --query 'GroupId' --output text)"
  fi
  # Puertos: 22 siempre; 8080 solo con PUBLIC=1. Restringidos a tu IP salvo OPEN_TO_WORLD=1.
  local cidr p ports=(22)
  if [ "$PUBLIC" = "1" ]; then ports+=(8080); fi
  if [ "$OPEN_TO_WORLD" = "1" ]; then
    cidr="0.0.0.0/0"
    warn "OPEN_TO_WORLD=1: abriendo ${ports[*]} a todo internet"
  else
    ip="$(my_ip || true)"
    if [ -n "$ip" ]; then cidr="${ip}/32"
    else warn "no pude detectar tu IP publica; usando 0.0.0.0/0"; cidr="0.0.0.0/0"; fi
  fi
  for p in "${ports[@]}"; do
    aws ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp \
      --port "$p" --cidr "$cidr" >/dev/null 2>&1 \
      && log "puerto $p habilitado desde $cidr" \
      || log "regla $p desde $cidr ya existia"
  done
  echo "$sg"
}

find_ami() {
  local ami
  ami="$(aws ssm get-parameters --names "$UBUNTU_SSM_PARAM" \
         --query 'Parameters[0].Value' --output text 2>/dev/null || echo None)"
  if [ "$ami" = "None" ] || [ -z "$ami" ]; then
    ami="$(aws ec2 describe-images --owners 099720109477 \
      --filters 'Name=name,Values=ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*' \
                'Name=state,Values=available' \
      --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text)"
  fi
  [ -n "$ami" ] && [ "$ami" != "None" ] || die "no encontre AMI de Ubuntu 24.04"
  echo "$ami"
}

user_data() {
  cat <<EOF
#!/bin/bash
set -euxo pipefail
exec > >(tee -a /var/log/openhands-bootstrap.log) 2>&1

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y ca-certificates curl git

# --- Docker Engine (repo oficial) ---
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=\$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \$(. /etc/os-release && echo \$VERSION_CODENAME) stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update -y
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker
usermod -aG docker $SSH_USER

# --- directorios de trabajo del agente (uid del usuario 'openhands' en la imagen) ---
install -d -o 10001 -g 10001 /home/$SSH_USER/.openhands /home/$SSH_USER/projects

docker pull $CANVAS_IMAGE

# --- configuracion (la API key es el login cuando se expone por IP publica) ---
cat >/etc/openhands.env <<CONF
OPENHANDS_IMAGE=$CANVAS_IMAGE
OPENHANDS_PUBLIC=$PUBLIC
OPENHANDS_API_KEY=$API_KEY
CONF
chmod 600 /etc/openhands.env

# --- runner: 8000 solo local (tunel) y 8080 publico con pantalla de API key ---
cat >/usr/local/bin/openhands-run <<'RUN'
#!/bin/bash
set -euo pipefail
. /etc/openhands.env
docker rm -f openhands >/dev/null 2>&1 || true
args=(--rm --name openhands
  -p 127.0.0.1:8000:8000
  -v /home/ubuntu/.openhands:/home/openhands/.openhands
  -v /home/ubuntu/projects:/projects
  -e LOCAL_BACKEND_API_KEY="\$OPENHANDS_API_KEY")
if [ "\${OPENHANDS_PUBLIC:-0}" = "1" ]; then
  args+=(-p 0.0.0.0:8080:8080 -e PUBLIC_MODE_PORT=8080)
fi
exec docker run "\${args[@]}" "\$OPENHANDS_IMAGE"
RUN
chmod 755 /usr/local/bin/openhands-run

cat >/etc/systemd/system/openhands.service <<'UNIT'
[Unit]
Description=OpenHands Agent Canvas
After=docker.service network-online.target
Requires=docker.service

[Service]
Restart=always
RestartSec=10
TimeoutStartSec=0
ExecStart=/usr/local/bin/openhands-run
ExecStop=/usr/bin/docker stop openhands

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now openhands
touch /var/lib/openhands-ready
EOF
}

cmd_deploy() {
  check_creds; need ssh; need curl
  local existing; existing="$(instance_id)"
  if [ -n "$existing" ]; then
    warn "ya existe una instancia ($existing). Usa 'status', 'tunnel' o 'destroy'."
    cmd_status; return
  fi

  ensure_key_pair
  local sg ami iam_arg=() iid ip
  API_KEY="$(openssl rand -hex 24 2>/dev/null || head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  sg="$(ensure_security_group)"
  ami="$(find_ami)"
  log "AMI: $ami   tipo: $INSTANCE_TYPE   region: $AWS_REGION"

  # Learner Lab trae este instance profile ya creado (no se pueden crear roles)
  if aws iam get-instance-profile --instance-profile-name LabInstanceProfile >/dev/null 2>&1; then
    iam_arg=(--iam-instance-profile Name=LabInstanceProfile)
  fi

  local ud; ud="$(mktemp)"; user_data > "$ud"
  local ud_path="$ud"
  command -v cygpath >/dev/null 2>&1 && ud_path="$(cygpath -w "$ud")"
  log "lanzando instancia..."
  iid="$(aws ec2 run-instances \
    --image-id "$ami" --instance-type "$INSTANCE_TYPE" \
    --key-name "$KEY_NAME" --security-group-ids "$sg" \
    --block-device-mappings "[{\"DeviceName\":\"/dev/sda1\",\"Ebs\":{\"VolumeSize\":$VOLUME_SIZE,\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true}}]" \
    --metadata-options "HttpTokens=required" \
    --user-data "file://$ud_path" \
    "${iam_arg[@]}" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME}]" \
    --query 'Instances[0].InstanceId' --output text)"
  rm -f "$ud"
  save_state "$iid" "$API_KEY"
  log "instancia $iid creada; esperando estado running..."
  aws ec2 wait instance-running --instance-ids "$iid"
  ip="$(instance_ip "$iid")"
  log "IP publica: $ip"

  log "esperando SSH..."
  local i
  for i in $(seq 1 60); do
    ssh_cmd "$ip" true 2>/dev/null && break
    sleep 10
  done

  log "instalando Docker + OpenHands (puede tardar 3-6 min)..."
  for i in $(seq 1 90); do
    if ssh_cmd "$ip" 'test -f /var/lib/openhands-ready' 2>/dev/null; then
      log "bootstrap completo"; break
    fi
    sleep 10
  done
  ssh_cmd "$ip" 'test -f /var/lib/openhands-ready' 2>/dev/null || warn \
    "el bootstrap aun no termino; revisa con: $0 logs"

  log "esperando que OpenHands responda en el puerto 8000..."
  for i in $(seq 1 60); do
    ssh_cmd "$ip" 'curl -fsS -o /dev/null http://127.0.0.1:8000/' 2>/dev/null && break
    sleep 10
  done

  if [ "$PUBLIC" = "1" ]; then
    log "esperando el puerto publico 8080..."
    for i in $(seq 1 30); do
      curl -fsS -o /dev/null --max-time 5 "http://$ip:8080/canvas" && break
      sleep 5
    done
  fi

  cat <<EOF

---------------------------------------------------------------
 OpenHands listo en $iid ($ip)
---------------------------------------------------------------
EOF
  if [ "$PUBLIC" = "1" ]; then
    cat <<EOF
 Abri directamente:  http://$ip:8080/canvas
 API key (login):    $API_KEY   (tambien con: $0 key)
EOF
  else
    cat <<EOF
 1) Abri el tunel:   $0 tunnel
 2) Navega a:        http://localhost:$LOCAL_PORT/canvas
    (para IP publica: $0 public-on)
EOF
  fi
  cat <<EOF
 Configura tu LLM (API key del proveedor) en Settings de la UI.
 Para no gastar creditos:  $0 stop     |  borrar todo: $0 destroy
---------------------------------------------------------------
EOF
}

# ---------------------- modo IP publica (sin tunel) ---------------------------
cmd_public_on() {
  check_creds; PUBLIC=1
  local r ip key; r="$(require_running)"; ip="${r##* }"
  ensure_security_group >/dev/null
  ssh_cmd "$ip" "sudo sed -i 's/^OPENHANDS_PUBLIC=.*/OPENHANDS_PUBLIC=1/' /etc/openhands.env && sudo systemctl restart openhands"
  key="$(cmd_key)"
  log "esperando que responda http://$ip:8080/canvas ..."
  local i
  for i in $(seq 1 36); do
    curl -fsS -o /dev/null --max-time 5 "http://$ip:8080/canvas" && break
    sleep 5
  done
  cat <<EOF

 UI publica:  http://$ip:8080/canvas
 API key:     $key
EOF
}

cmd_public_off() {
  check_creds
  local r ip sg; r="$(require_running)"; ip="${r##* }"
  ssh_cmd "$ip" "sudo sed -i 's/^OPENHANDS_PUBLIC=.*/OPENHANDS_PUBLIC=0/' /etc/openhands.env && sudo systemctl restart openhands"
  sg="$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
        --query 'SecurityGroups[0].GroupId' --output text)"
  aws ec2 revoke-security-group-ingress --group-id "$sg" --protocol tcp --port 8080 \
    --cidr "$(my_ip)/32" >/dev/null 2>&1 || true
  aws ec2 revoke-security-group-ingress --group-id "$sg" --protocol tcp --port 8080 \
    --cidr 0.0.0.0/0 >/dev/null 2>&1 || true
  log "8080 cerrado; usa '$0 tunnel'"
}

# Imprime la API key de la UI (la lee de la instancia; fallback al state file)
cmd_key() {
  local r ip k; r="$(require_running)"; ip="${r##* }"
  k="$(ssh_cmd "$ip" 'sudo sh -c ". /etc/openhands.env; printf %s \"\$OPENHANDS_API_KEY\""' 2>/dev/null || true)"
  [ -n "$k" ] || k="$(. "$STATE_FILE" 2>/dev/null; echo "${API_KEY:-}")"
  [ -n "$k" ] || die "no pude obtener la API key"
  echo "$k"
}

cmd_url() {
  check_creds; local r ip; r="$(require_running)"; ip="${r##* }"
  if ssh_cmd "$ip" 'grep -q "^OPENHANDS_PUBLIC=1" /etc/openhands.env' 2>/dev/null; then
    echo "http://$ip:8080/canvas"
  else
    echo "http://localhost:$LOCAL_PORT/canvas  (requiere: $0 tunnel)"
  fi
}

# ------------------------------ utilidades ssh --------------------------------
ssh_cmd() {
  local host="$1"; shift
  ssh -i "$KEY_FILE" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=10 -o LogLevel=ERROR "$SSH_USER@$host" "$@"
}

require_running() {
  local iid ip st
  iid="$(instance_id)"; [ -n "$iid" ] || die "no hay instancia '$NAME'. Corre: $0 deploy"
  st="$(aws ec2 describe-instances --instance-ids "$iid" \
        --query 'Reservations[0].Instances[0].State.Name' --output text)"
  [ "$st" = "running" ] || die "la instancia esta '$st'. Corre: $0 start"
  ip="$(instance_ip "$iid")"
  echo "$iid $ip"
}

cmd_status() {
  check_creds
  local iid; iid="$(instance_id)"
  [ -n "$iid" ] || { echo "sin instancia '$NAME' en $AWS_REGION"; return; }
  aws ec2 describe-instances --instance-ids "$iid" \
    --query 'Reservations[0].Instances[0].{Id:InstanceId,Tipo:InstanceType,Estado:State.Name,IP:PublicIpAddress,Lanzada:LaunchTime}' \
    --output table
}

cmd_tunnel() {
  check_creds; local r ip; r="$(require_running)"; ip="${r##* }"
  ensure_security_group >/dev/null    # por si cambio tu IP publica
  log "tunel abierto -> http://localhost:$LOCAL_PORT/canvas   (Ctrl+C para cerrar)"
  ssh -i "$KEY_FILE" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 \
      -N -L "${LOCAL_PORT}:127.0.0.1:8000" "$SSH_USER@$ip"
}

cmd_ssh()  { check_creds; local r; r="$(require_running)"; ssh -i "$KEY_FILE" \
             -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$SSH_USER@${r##* }"; }

cmd_logs() {
  check_creds; local r ip; r="$(require_running)"; ip="${r##* }"
  ssh_cmd "$ip" 'echo "--- bootstrap (ultimas 30) ---"; sudo tail -n 30 /var/log/openhands-bootstrap.log 2>/dev/null;
                 echo; echo "--- openhands.service ---"; sudo journalctl -u openhands -n 40 --no-pager 2>/dev/null'
}

cmd_stop() {
  check_creds; local iid; iid="$(instance_id)"; [ -n "$iid" ] || die "no hay instancia"
  aws ec2 stop-instances --instance-ids "$iid" --query 'StoppingInstances[0].CurrentState.Name' --output text
  log "apagando $iid (el disco se conserva; la IP publica cambiara al encender)"
}

cmd_start() {
  check_creds; local iid; iid="$(instance_id)"; [ -n "$iid" ] || die "no hay instancia"
  aws ec2 start-instances --instance-ids "$iid" >/dev/null
  aws ec2 wait instance-running --instance-ids "$iid"
  ensure_security_group >/dev/null   # tu IP publica pudo cambiar
  log "instancia arriba en $(instance_ip "$iid"); abri el tunel con: $0 tunnel"
}

cmd_destroy() {
  check_creds
  local iid; iid="$(instance_id)"
  if [ -n "$iid" ]; then
    log "terminando $iid"
    aws ec2 terminate-instances --instance-ids "$iid" >/dev/null
    aws ec2 wait instance-terminated --instance-ids "$iid"
  fi
  local sg
  sg="$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
        --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo None)"
  [ "$sg" != "None" ] && [ -n "$sg" ] && aws ec2 delete-security-group --group-id "$sg" \
    && log "security group $sg borrado" || true
  rm -f "$STATE_FILE"
  log "listo. El key pair '$KEY_NAME' se conserva (borralo con: aws ec2 delete-key-pair --key-name $KEY_NAME)"
}

case "${1:-deploy}" in
  deploy)  cmd_deploy ;;
  status)  cmd_status ;;
  tunnel)  cmd_tunnel ;;
  ssh)     cmd_ssh ;;
  logs)    cmd_logs ;;
  stop)    cmd_stop ;;
  allow-ip) check_creds; ensure_security_group >/dev/null ;;
  public-on)  cmd_public_on ;;
  public-off) cmd_public_off ;;
  key)     check_creds; cmd_key ;;
  url)     cmd_url ;;
  start)   cmd_start ;;
  destroy) cmd_destroy ;;
  *) sed -n '2,30p' "$0"; exit 1 ;;
esac
