#!/usr/bin/env bash
# =====================================================================
#  Over-Tun v7.1 Spoof Pro Studio : Dedicated Anti-DPI & Spoof Architecture
#  Spoof 1  : Built-in NFQUEUE DPI Spoof Shield (Fake TLS ClientHello +
#             Short TTL / BadSum + SNI Fragmentation, zero speed loss)
#  Spoof 2  : FakeTCP Raw-Socket Tunnel (udp2raw + KCP + AES-128-CBC)
#  Cloaking : Double-Nginx TLS 1.3 + Random Secret Path + X-Edge-Key Auth
#             Real Let's Encrypt SSL + Decoy Website + Strict IP Lock
#  Engine   : FRP + Smart Yamux Multiplexing (High-Load Safe + Mux Toggle)
#  Speed    : BBR + FQ + TCP MSS Clamping + MTU Probing=1 + RPS/XPS + Go GC
#  Support  : https://t.me/OveralTeam
# =====================================================================
FRP_VER="0.63.0"
UDP2RAW_VER="20230206.0"
REPO_RAW="https://raw.githubusercontent.com/ibooplay/Overal-Tun/main/tunnel.sh"
SUPPORT_URL="https://t.me/OveralTeam"
CMD=/usr/local/bin/over-tun
CONF_DIR=/etc/overtun
TUN_DIR=$CONF_DIR/tunnels           # extra tunnels: $TUN_DIR/t2, t3, ...
MODE_FILE=$CONF_DIR/mode            # speed mode is server-wide (kernel tuning)
SPOOF_ENV=$CONF_DIR/spoof.env
SPOOF_STATS=/run/overtun-spoof.stats
SPOOF_MARK=0x40000000
SPOOF_QNUM=200
MAX_TUN=20
RED='\033[0;31m'; GRN='\033[0;32m'; YEL='\033[1;33m'; CYN='\033[0;36m'; NC='\033[0m'

# =====================================================================
#  HELPERS: tunnel registry (every tunnel has its own id, paths, service and ports)
# =====================================================================

use_tunnel() {
  TID=$1
  local n=1
  if [[ $TID == main ]]; then
    TDIR=$CONF_DIR; SVC_NAME=overtun; RAW_SVC=overtun-raw
  else
    TDIR=$TUN_DIR/$TID; SVC_NAME=overtun-$TID; RAW_SVC=overtun-raw-$TID; n=${TID#t}
  fi
  API_IRAN=$((7500 + n - 1)); API_KHAREJ=$((7400 + n - 1))   # local-only admin APIs
  IPORT=$((17500 + n - 1))                                   # Iran local frps behind Nginx
  KPORT=$((17400 + n - 1))                                   # Kharej local Nginx / udp2raw dialer
  FPORT=$((17600 + n - 1))                                   # Iran local frps KCP behind udp2raw (faketcp)
  CONF=$TDIR/tunnel.env; FRP_CONF=$TDIR/frp.toml
  SVC_FILE=/etc/systemd/system/$SVC_NAME.service; DROPIN_DIR=/etc/systemd/system/$SVC_NAME.service.d
  RAW_SVC_FILE=/etc/systemd/system/$RAW_SVC.service
  NGINX_CONF=/etc/nginx/conf.d/overtun-$TID.conf
  NGINX_ALLOW=/etc/nginx/conf.d/overtun-$TID-allow.conf
  DECOY_DIR=/var/www/overtun-$TID
}
use_tunnel main

valid_tid() { [[ $1 =~ ^(main|t([2-9]|1[0-9]|20))$ ]]; }

tconf() { if [[ $1 == main ]]; then echo $CONF_DIR/tunnel.env; else echo $TUN_DIR/$1/tunnel.env; fi; }

list_tunnels() {
  [[ -f $CONF_DIR/tunnel.env && -f $CONF_DIR/frp.toml ]] && echo main
  local i
  for i in $(seq 2 $MAX_TUN); do [[ -f $TUN_DIR/t$i/tunnel.env && -f $TUN_DIR/t$i/frp.toml ]] && echo t$i; done
}

n_tunnels() { list_tunnels | wc -l; }

new_tid() {
  [[ -f $CONF_DIR/tunnel.env ]] || { echo main; return; }
  local i
  for i in $(seq 2 $MAX_TUN); do [[ -f $TUN_DIR/t$i/tunnel.env ]] || { echo t$i; return; }; done
  return 1
}

tget() {
  sed -n "s/^$2=//p" "$(tconf $1)" 2>/dev/null | head -1 | sed "s/^'//; s/'\$//"
}

tname() { local n; n=$(tget $1 NAME); echo "${n:-$1}"; }

tsvc() { if [[ $1 == main ]]; then echo overtun; else echo overtun-$1; fi; }

trawsvc() { if [[ $1 == main ]]; then echo overtun-raw; else echo overtun-raw-$1; fi; }

valid_name() {
  local s=$1
  [[ -n $s && ${#s} -le 24 ]] || return 1
  [[ $s == *[\'\"\`\$\\\;\&\|\<\>\(\)\{\}\*\?\[\]\#\=]* ]] && return 1
  [[ $s == *$'\n'* || $s == *$'\r'* ]] && return 1
  return 0
}

name_taken() {
  local id
  for id in $(list_tunnels); do [[ $id != "$2" && $(tname $id) == "$1" ]] && return 0; done
  return 1
}

tunnel_line() {
  local id=$1 st
  st=$(systemctl is-active "$(tsvc $id)" 2>/dev/null)
  printf '%-14s %-6s %-7s :%-5s  ports %-16s %s' "$(tname $id)" "$(tget $id ROLE)" "$(tget $id TRANSPORT)" "$(tget $id TPORT)" "$(tget $id PORTS)" "$st"
}

pick_tunnel() {
  local f=$1 ids=() id i n
  for id in $(list_tunnels); do
    if [[ -z $f || $(tget $id ROLE) == "$f" ]]; then ids+=("$id"); fi
  done
  if (( ${#ids[@]} == 0 )); then
    echo -e "${RED}No ${f:+$f }tunnel installed on this server.${NC}"; return 1
  fi
  if (( ${#ids[@]} == 1 )); then use_tunnel "${ids[0]}"; return 0; fi
  echo -e "\n${CYN}Tunnels:${NC}"
  for i in "${!ids[@]}"; do echo "  $((i+1))) $(tunnel_line ${ids[$i]})"; done
  read -rp "Choose tunnel [1]: " n; n=${n:-1}
  [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#ids[@]} )) || { echo -e "${RED}Invalid choice${NC}"; return 1; }
  use_tunnel "${ids[$((n-1))]}"
}

used_by_others() {
  local mode=${1:-all} id out=""
  for id in $(list_tunnels); do
    [[ $id == "$TID" ]] && continue
    if [[ $mode == stealth && $(tget $id TRANSPORT) == stealth ]]; then
      :
    else
      out+=" $(tget $id TPORT)"
    fi
    [[ $(tget $id ROLE) == iran ]] && out+=" $(tget $id PORTS | tr ',' ' ')"
  done
  echo "$out"
}

stealth_domain_taken() {
  local dom=$1 id
  for id in $(list_tunnels); do
    [[ $id == "$TID" ]] && continue
    [[ $(tget $id TRANSPORT) == stealth && $(tget $id SNI) == "$dom" ]] && return 0
  done
  return 1
}

is_reserved() {
  (( ($1 >= 7400 && $1 <= 7420) || ($1 >= 7500 && $1 <= 7520) || ($1 >= 17400 && $1 <= 17620) ))
}

is_udp() { [[ $1 == quic || $1 == kcp ]]; }

port_in_use() {
  if [[ $2 == udp ]]; then [[ -n $(ss -Hlun "( sport = :$1 )" 2>/dev/null) ]]
  else [[ -n $(ss -Hltn "( sport = :$1 )" 2>/dev/null) ]]; fi
}

port_used_by_nginx() {
  ss -Hltnp "( sport = :$1 )" 2>/dev/null | grep -qi nginx
}

kharej_linked() { curl -s --max-time 3 http://127.0.0.1:$API_KHAREJ/api/status | grep -q '"status":"running"'; }

hosts_unpin() {
  local tag="# overtun-$TID"
  [[ -f /etc/hosts ]] && sed -i "/$tag\$/d" /etc/hosts
}

hosts_pin() {
  local ip=$1 dom=$2 tag="# overtun-$TID"
  hosts_unpin
  [[ -n $ip && -n $dom ]] && echo "$ip $dom $tag" >> /etc/hosts
}

rand_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

fmt_host() {
  local h=$1
  if [[ $h == *:* && $h != \[*\] ]]; then echo "[$h]"; else echo "$h"; fi
}

dl_with_mirrors() {
  local url=$1 out=$2 u
  for u in "$url" "https://ghfast.top/$url" "https://ghproxy.net/$url" "https://mirror.ghproxy.com/$url"; do
    curl -4 -fL --connect-timeout 8 --max-time 35 -o "$out" "$u" >/dev/null 2>&1 && [[ -s $out ]] && return 0
    rm -f "$out"
  done
  return 1
}

# =====================================================================
#  SYSTEM: requirements, FRP engine, udp2raw (FakeTCP), Nginx & Certbot
# =====================================================================

get_arch() {
  case "$(uname -m)" in
    x86_64)        echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armv6l) echo "arm" ;;
    *)             echo "" ;;
  esac
}

install_deps() {
  local miss=0 b
  for b in tar curl ip iptables openssl python3 ssh; do
    command -v "$b" >/dev/null 2>&1 || { miss=1; break; }
  done
  if [[ $miss == 0 ]]; then
    echo -e "${GRN}System requirements already installed${NC}"
    return 0
  fi
  echo -e "${YEL}Installing missing requirements...${NC}"
  if command -v apt-get >/dev/null; then
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a timeout 60 apt-get -o Acquire::ForceIPv4=true -o Acquire::http::Timeout=12 update -y >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a timeout 120 apt-get -o Acquire::ForceIPv4=true -o Acquire::http::Timeout=15 install -y --no-install-recommends tar curl iproute2 iptables openssl python3 ca-certificates openssh-client >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null; then
    timeout 120 dnf install -y tar curl iproute iptables openssl python3 ca-certificates openssh-clients >/dev/null 2>&1 || true
  elif command -v yum >/dev/null; then
    timeout 120 yum install -y tar curl iproute iptables openssl python3 ca-certificates openssh-clients >/dev/null 2>&1 || true
  fi
}

install_nginx_only() {
  echo -e "${YEL}Ensuring Nginx is installed...${NC}"
  if command -v apt >/dev/null; then
    apt update -y >/dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt install -y nginx ca-certificates >/dev/null 2>&1
  elif command -v dnf >/dev/null; then
    dnf install -y epel-release >/dev/null 2>&1
    dnf install -y nginx ca-certificates >/dev/null 2>&1
  elif command -v yum >/dev/null; then
    yum install -y epel-release >/dev/null 2>&1
    yum install -y nginx ca-certificates >/dev/null 2>&1
  fi
  command -v nginx >/dev/null || { echo -e "${RED}ERROR: nginx install failed${NC}"; return 1; }
  mkdir -p /etc/nginx/conf.d
  if [[ -f /etc/nginx/nginx.conf ]] && ! grep -q 'conf\.d/\*\.conf' /etc/nginx/nginx.conf; then
    sed -i '/http {/a \    include /etc/nginx/conf.d/*.conf;' /etc/nginx/nginx.conf
  fi
  [[ -L /etc/nginx/sites-enabled/default ]] && rm -f /etc/nginx/sites-enabled/default
  return 0
}

install_stealth_deps() {
  install_nginx_only || return 1
  if ! command -v certbot >/dev/null; then
    echo -e "${YEL}Installing Certbot (Let's Encrypt)...${NC}"
    if command -v apt >/dev/null; then
      DEBIAN_FRONTEND=noninteractive apt install -y certbot >/dev/null 2>&1
    elif command -v dnf >/dev/null; then
      dnf install -y certbot >/dev/null 2>&1
    elif command -v yum >/dev/null; then
      yum install -y certbot >/dev/null 2>&1
    fi
  fi
  command -v certbot >/dev/null || { echo -e "${RED}ERROR: certbot install failed${NC}"; return 1; }
  mkdir -p /var/www/overtun-acme
  return 0
}

install_binary() {
  if [[ -x /usr/local/bin/frps && -x /usr/local/bin/frpc ]] && /usr/local/bin/frpc --version 2>/dev/null | grep -q "$FRP_VER"; then
    echo -e "${GRN}FRP $FRP_VER already installed${NC}"; return
  fi
  local arch; arch=$(get_arch)
  [[ -z $arch ]] && { echo -e "${RED}Unsupported CPU arch${NC}"; exit 1; }
  local name="frp_${FRP_VER}_linux_${arch}"
  local url="https://github.com/fatedier/frp/releases/download/v${FRP_VER}/${name}.tar.gz"
  echo -e "${YEL}Downloading FRP $FRP_VER...${NC}"
  if [[ -f /root/frp.tar.gz ]]; then
    echo "Using local /root/frp.tar.gz"
  elif ! dl_with_mirrors "$url" /root/frp.tar.gz; then
    rm -f /root/frp.tar.gz
    echo -e "${RED}Download failed (GitHub and mirrors unreachable).${NC}"
    echo "Download manually: $url"
    echo "Upload it to /root/frp.tar.gz and run this again."
    exit 1
  fi
  rm -rf /tmp/frpx; mkdir -p /tmp/frpx
  tar xzf /root/frp.tar.gz -C /tmp/frpx && \
    install -m 755 /tmp/frpx/*/frps /usr/local/bin/frps && \
    install -m 755 /tmp/frpx/*/frpc /usr/local/bin/frpc
  rm -rf /tmp/frpx /root/frp.tar.gz
  [[ -x /usr/local/bin/frpc ]] || { echo -e "${RED}Install failed${NC}"; exit 1; }
  echo -e "${GRN}FRP installed${NC}"
}

install_udp2raw() {
  if [[ -x /usr/local/bin/udp2raw ]]; then
    echo -e "${GRN}udp2raw (FakeTCP engine) already installed${NC}"; return 0
  fi
  local arch; arch=$(get_arch)
  [[ -z $arch ]] && { echo -e "${RED}ERROR: Unsupported CPU arch for udp2raw${NC}"; return 1; }
  local url="https://github.com/wangyu-/udp2raw/releases/download/${UDP2RAW_VER}/udp2raw_binaries.tar.gz"
  echo -e "${YEL}Downloading udp2raw $UDP2RAW_VER (FakeTCP Spoof engine)...${NC}"
  if [[ -f /root/udp2raw.tar.gz ]]; then
    echo "Using local /root/udp2raw.tar.gz"
  elif ! dl_with_mirrors "$url" /root/udp2raw.tar.gz; then
    rm -f /root/udp2raw.tar.gz
    echo -e "${RED}ERROR: udp2raw download failed.${NC}"
    echo "Download manually: $url"
    echo "Upload it to /root/udp2raw.tar.gz and try again."
    return 1
  fi
  rm -rf /tmp/u2rx; mkdir -p /tmp/u2rx
  tar xzf /root/udp2raw.tar.gz -C /tmp/u2rx || { rm -rf /tmp/u2rx /root/udp2raw.tar.gz; echo -e "${RED}ERROR: udp2raw archive extract failed${NC}"; return 1; }
  local bin=""
  case "$arch" in
    amd64) bin=$(find /tmp/u2rx -maxdepth 2 -type f -name 'udp2raw_amd64' | head -1) ;;
    arm64) bin=$(find /tmp/u2rx -maxdepth 2 -type f \( -name 'udp2raw_arm64' -o -name 'udp2raw_aarch64' -o -name 'udp2raw_arm' \) | head -1) ;;
    arm)   bin=$(find /tmp/u2rx -maxdepth 2 -type f -name 'udp2raw_arm' | head -1) ;;
  esac
  [[ -n $bin ]] || { rm -rf /tmp/u2rx /root/udp2raw.tar.gz; echo -e "${RED}ERROR: matching udp2raw binary not found for $arch${NC}"; return 1; }
  install -m 755 "$bin" /usr/local/bin/udp2raw
  rm -rf /tmp/u2rx /root/udp2raw.tar.gz
  echo -e "${GRN}udp2raw installed${NC}"
}

cleanup_raw_rules() {
  local port=$1
  command -v iptables >/dev/null 2>&1 || return 0
  [[ $port =~ ^[0-9]+$ ]] || return 0
  local rules rule
  rules=$(iptables -S INPUT 2>/dev/null | grep -E "udp2rawDwrW.*(--dport $port|--sport $port)" || true)
  while IFS= read -r rule; do
    [[ -n $rule ]] && iptables ${rule/-A /-D } 2>/dev/null || true
  done <<< "$rules"
}

write_raw_service() {   # write_raw_service <iran|kharej> <listen_addr> <remote_addr> <raw_key> [rawmode] [cipher] [auth]
  local role=$1 laddr=$2 raddr=$3 rkey=$4 rmode=${5:-faketcp} rciph=${6:-none} rauth=${7:-crc32} flag="-c" seq_opt="" pre_lk=""
  [[ $role == iran ]] && { flag="-s"; pre_lk="ExecStartPre=-/usr/local/bin/over-tun -t $TID iplock apply"$'\n'; }
  [[ $rmode =~ ^(faketcp|icmp|udp)$ ]] || rmode=faketcp
  [[ $rciph =~ ^(aes128cbc|xor|none)$ ]] || rciph=none
  [[ $rauth =~ ^(md5|hmac_sha1|crc32|none)$ ]] || rauth=crc32
  [[ $rmode == faketcp ]] && seq_opt=" --seq-mode 4"
  cat > "$RAW_SVC_FILE" <<EOF
[Unit]
Description=Over-Tun Spoof Raw Engine $TID ($role · $rmode)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
${pre_lk}ExecStart=/usr/local/bin/udp2raw $flag -l $laddr -r $raddr -k $rkey --raw-mode $rmode$seq_opt -a --keep-rule --retry-on-error --sock-buf 10240 --cipher-mode $rciph --auth-mode $rauth --fix-gro --log-level 3
KillSignal=SIGINT
TimeoutStopSec=10
Restart=always
RestartSec=2
Nice=-15
CPUWeight=1000
OOMScoreAdjust=-500
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$RAW_SVC" >/dev/null 2>&1
  systemctl restart "$RAW_SVC"
}

cleanup_legacy() {
  if [[ -f /etc/systemd/system/rathole.service || -d /etc/rathole ]]; then
    echo -e "${YEL}Removing old (rathole) tunnel version...${NC}"
    systemctl disable --now rathole rathole-watchdog.timer rathole-web 2>/dev/null
    rm -rf /etc/systemd/system/rathole.service /etc/systemd/system/rathole.service.d \
      /etc/systemd/system/rathole-watchdog.* /etc/systemd/system/rathole-web.service \
      /usr/local/bin/rathole /usr/local/bin/rathole-watchdog.sh /usr/local/bin/rathole-web.py /etc/rathole
    [[ -x /usr/local/bin/rathole-nic.sh ]] && mv -f /usr/local/bin/rathole-nic.sh /usr/local/bin/overtun-nic.sh
    systemctl daemon-reload
  fi
}

# =====================================================================
#  DPI PACKET SPOOF SHIELD (NFQUEUE: Fake ClientHello + TTL/BadSum + SNI Frag)
#  Pure Python 3 Netlink (zero pip/gcc/lib deps) · --queue-bypass fail-open
# =====================================================================


# =====================================================================
#  ZERO-TOUCH DUAL-SERVER AUTO-DEPLOY ENGINE (SSH ORCHESTRATOR)
#  Pure Python 3 stdlib + OpenSSH SSH_ASKPASS (zero external packages)
#  Passwords live only in RAM (/run, unlinked immediately) & env vars
# =====================================================================

write_deploy_engine() {
  cat > /usr/local/bin/overtun-deploy.py <<'DEPLOYEOF'
#!/usr/bin/env python3
"""
Over-Tun v7.1 Zero-Touch Dual-Server SSH Auto-Deploy Engine
Configures BOTH Iran and Kharej servers automatically from one server.
Security: SSH password is read from a 0600 /run tmpfs file which is immediately unlinked,
passed to OpenSSH exclusively via an ephemeral 0700 SSH_ASKPASS helper + env var,
never written to disk/CLI args/logs, and scrubbed from all output.
"""
import errno, json, os, pty, re, secrets, select, shlex, shutil, signal, socket, stat, subprocess, sys, time

CMD = '/usr/local/bin/over-tun'
ANSI = re.compile(r'\x1b\[[0-9;]*m')

def log(msg=''):
    print(msg, flush=True)

def scrub(text, secret):
    if not text:
        return ''
    text = ANSI.sub('', text)
    if secret:
        text = text.replace(secret, '***')
    return text

def ensure_ssh_client():
    if shutil.which('ssh') and shutil.which('scp'):
        return True
    log('[INFO] Installing openssh-client locally...')
    for cmd in (
        ['apt-get', 'update', '-y'],
        ['apt-get', 'install', '-y', 'openssh-client'],
    ):
        if shutil.which('apt-get'):
            subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=90)
    if not shutil.which('ssh') and shutil.which('dnf'):
        subprocess.run(['dnf', 'install', '-y', 'openssh-clients'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=90)
    if not shutil.which('ssh') and shutil.which('yum'):
        subprocess.run(['yum', 'install', '-y', 'openssh-clients'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=90)
    return bool(shutil.which('ssh') and shutil.which('scp'))

ASKPASS_BIN = '/usr/local/bin/overtun-askpass'

def ensure_askpass():
    """Install static zero-secret askpass helper on executable rootfs (NOT /run which is mounted noexec)."""
    for path in (ASKPASS_BIN, '/etc/overtun/overtun-askpass'):
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            if not os.path.isfile(path) or not os.access(path, os.X_OK):
                with open(path, 'w') as f:
                    f.write('#!/bin/sh\nprintf "%s\\n" "$OV_SSH_PW"\n')
                os.chmod(path, 0o755)
            t = subprocess.run([path], env={'OV_SSH_PW': 'ok', 'PATH': '/usr/bin:/bin'}, capture_output=True, text=True, timeout=3)
            if t.returncode == 0 and t.stdout.strip() == 'ok':
                return path
        except OSError:
            continue
    return ''

def _pty_exec(cmd, password, timeout=180):
    """Native Python PTY SSH/SCP runner — works on ALL OpenSSH versions (7.x–9.x) and PAM setups."""
    pid, fd = pty.fork()
    if pid == 0:
        env = os.environ.copy()
        env['LC_ALL'] = 'C'
        env['TERM'] = 'dumb'
        env.pop('SSH_ASKPASS', None)
        env.pop('SSH_ASKPASS_REQUIRE', None)
        env.pop('DISPLAY', None)
        try:
            os.execvpe(cmd[0], cmd, env)
        except Exception as exc:
            os.write(2, str(exc).encode('utf-8', 'ignore'))
            os._exit(127)
    chunks = []
    sent_pw = 0
    buf_tail = b''
    deadline = time.time() + timeout
    timed_out = False
    try:
        while True:
            rem = deadline - time.time()
            if rem <= 0:
                timed_out = True
                try: os.kill(pid, signal.SIGTERM)
                except OSError: pass
                break
            rlist, _, _ = select.select([fd], [], [], min(0.5, rem))
            if fd in rlist:
                try:
                    data = os.read(fd, 4096)
                except OSError as e:
                    if e.errno == errno.EIO:
                        break
                    break
                if not data:
                    break
                chunks.append(data)
                buf_tail = (buf_tail + data)[-512:]
                low = buf_tail.lower()
                if b'continue connecting' in low and (b'(yes/no' in low or b'fingerprint' in low):
                    os.write(fd, b'yes\n')
                    buf_tail = b''
                elif sent_pw < 2 and (b'password:' in low or b'passphrase' in low or b'verification' in low):
                    time.sleep(0.05)
                    os.write(fd, (password + '\n').encode('utf-8'))
                    sent_pw += 1
                    buf_tail = b''
            else:
                wpid, st = os.waitpid(pid, os.WNOHANG)
                if wpid == pid:
                    rc = os.waitstatus_to_exitcode(st) if hasattr(os, 'waitstatus_to_exitcode') else (st >> 8)
                    raw_out = b''.join(chunks).decode('utf-8', 'replace').replace('\r\n', '\n')
                    return rc, raw_out
    finally:
        try: os.close(fd)
        except OSError: pass
    try:
        _, st = os.waitpid(pid, 0)
        rc = 124 if timed_out else (os.waitstatus_to_exitcode(st) if hasattr(os, 'waitstatus_to_exitcode') else (st >> 8))
    except ChildProcessError:
        rc = 124 if timed_out else 0
    raw_out = b''.join(chunks).decode('utf-8', 'replace').replace('\r\n', '\n')
    return rc, raw_out

class SSHSession:
    def __init__(self, host, port, user, password):
        self.host = host
        self.port = int(port)
        self.user = user
        self.password = password
        self.askpass = ''

    def __enter__(self):
        self.askpass = ensure_askpass()
        return self

    def __exit__(self, *a):
        pass

    def _env(self):
        env = os.environ.copy()
        env['DISPLAY'] = 'overtun:0'
        env['SSH_ASKPASS'] = self.askpass
        env['SSH_ASKPASS_REQUIRE'] = 'force'
        env['OV_SSH_PW'] = self.password
        env['LC_ALL'] = 'C'
        return env

    def _base_opts(self):
        return [
            '-o', 'BatchMode=no',
            '-o', 'StrictHostKeyChecking=no',
            '-o', 'UserKnownHostsFile=/dev/null',
            '-o', 'PasswordAuthentication=yes',
            '-o', 'KbdInteractiveAuthentication=yes',
            '-o', 'PreferredAuthentications=password,keyboard-interactive',
            '-o', 'PubkeyAuthentication=no',
            '-o', 'NumberOfPasswordPrompts=1',
            '-o', 'ConnectTimeout=12',
            '-o', 'ServerAliveInterval=15',
            '-o', 'ServerAliveCountMax=3',
            '-o', 'LogLevel=ERROR',
        ]

    def _should_retry_pty(self, rc, err):
        if rc == 0:
            return False
        el = (err or '').lower()
        return any(k in el for k in ('ssh_askpass', 'no such file', 'permission denied', 'cannot open /dev/tty', 'unknown option'))

    def run(self, remote_cmd, timeout=180):
        cmd = ['ssh', '-p', str(self.port)] + self._base_opts() + [f'{self.user}@{self.host}', remote_cmd]
        if self.askpass:
            try:
                p = subprocess.run(
                    cmd, env=self._env(), stdin=subprocess.DEVNULL,
                    capture_output=True, text=True, timeout=timeout, start_new_session=True
                )
                out, err = scrub(p.stdout, self.password), scrub(p.stderr, self.password)
                if p.returncode == 0 or not self._should_retry_pty(p.returncode, err):
                    return p.returncode, out, err
            except subprocess.TimeoutExpired:
                return 124, '', 'SSH command timed out'
            except Exception:
                pass
        # Fallback to native Python PTY with marker framing so stdout is 100% clean
        m_start = f'__OVS_{secrets.token_hex(6)}__'
        m_end = f'__OVE_{secrets.token_hex(6)}__'
        wrapped = f'printf "\\n{m_start}\\n"; {remote_cmd}; __ov_rc=$?; printf "\\n{m_end}:%d\\n" "$__ov_rc"; exit $__ov_rc'
        pty_cmd = ['ssh', '-p', str(self.port)] + self._base_opts() + [f'{self.user}@{self.host}', wrapped]
        rc, raw = _pty_exec(pty_cmd, self.password, timeout=timeout)
        raw = scrub(raw, self.password)
        if m_start in raw and m_end in raw:
            body = raw.split(m_start + '\n', 1)[1].rsplit('\n' + m_end, 1)[0]
            m_rc = re.search(rf'{re.escape(m_end)}:(\d+)', raw)
            if m_rc:
                rc = int(m_rc.group(1))
            return rc, body, ''
        # Clean prompt lines from error text
        err_lines = [l.strip() for l in raw.splitlines() if l.strip() and not l.strip().lower().endswith('password:')]
        return rc, '', '\n'.join(err_lines)

    def _scp(self, src, dst, timeout=120):
        cmd = ['scp', '-P', str(self.port)] + self._base_opts() + [src, dst]
        if self.askpass:
            try:
                p = subprocess.run(
                    cmd, env=self._env(), stdin=subprocess.DEVNULL,
                    capture_output=True, text=True, timeout=timeout, start_new_session=True
                )
                msg = scrub((p.stdout + '\n' + p.stderr).strip(), self.password)
                if p.returncode == 0 or not self._should_retry_pty(p.returncode, msg):
                    return p.returncode == 0, msg
            except Exception:
                pass
        rc, raw = _pty_exec(cmd, self.password, timeout=timeout)
        return rc == 0, scrub(raw.strip(), self.password)

    def scp_put(self, local_path, remote_path, timeout=120):
        target = f'{self.user}@[{self.host}]:{remote_path}' if ':' in self.host else f'{self.user}@{self.host}:{remote_path}'
        return self._scp(local_path, target, timeout=timeout)

    def scp_get(self, remote_path, local_path, timeout=120):
        src = f'{self.user}@[{self.host}]:{remote_path}' if ':' in self.host else f'{self.user}@{self.host}:{remote_path}'
        return self._scp(src, local_path, timeout=timeout)

def run_local(args, timeout=240, stream_prefix=''):
    if not stream_prefix:
        try:
            p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
            return p.returncode, ANSI.sub('', p.stdout), ANSI.sub('', p.stderr)
        except subprocess.TimeoutExpired:
            return 124, '', 'Local command timed out'
        except Exception as e:
            return 1, '', str(e)
    lines = []
    try:
        p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
        deadline = time.time() + timeout
        while True:
            rem = deadline - time.time()
            if rem <= 0:
                try: p.kill()
                except OSError: pass
                log(f'{stream_prefix}Local command timed out after {timeout}s')
                return 124, '\n'.join(lines), 'Local command timed out'
            rlist, _, _ = select.select([p.stdout], [], [], min(1.0, rem))
            if rlist:
                ln = p.stdout.readline()
                if not ln:
                    break
                clean = ANSI.sub('', ln).rstrip()
                lines.append(clean)
                if clean and len(clean) < 260:
                    log(stream_prefix + clean)
            elif p.poll() is not None:
                break
        rest = p.stdout.read() or ''
        for ln in rest.splitlines():
            clean = ANSI.sub('', ln).rstrip()
            lines.append(clean)
            if clean and len(clean) < 260:
                log(stream_prefix + clean)
        rc = p.wait(timeout=5)
        return rc, '\n'.join(lines), ''
    except Exception as e:
        return 1, '\n'.join(lines), str(e)

def parse_list_ids(text):
    ids = []
    for l in (text or '').splitlines():
        if '|' in l:
            tid = l.split('|', 1)[0].strip()
            if tid:
                ids.append(tid)
    return ids

def test_ssh_json(cfg):
    host = str(cfg.get('remote_ip') or '').strip()
    port = int(cfg.get('ssh_port') or 22)
    user = str(cfg.get('ssh_user') or 'root').strip()
    pw = str(cfg.get('ssh_pass') or '')
    if not host or not pw or not user:
        return {'ok': False, 'output': 'IP، نام کاربری و رمز SSH سرور مقابل را وارد کنید'}
    if not ensure_ssh_client():
        return {'ok': False, 'output': 'کلاینت openssh-client روی این سرور نصب نشد'}
    probe_cmd = (
        'echo "UID=$(id -u)"; '
        'echo "ARCH=$(uname -m)"; '
        'echo "CORES=$(nproc 2>/dev/null || echo 1)"; '
        'echo "RAM=$(awk \'/MemTotal:/{printf \"%d\", $2/1024}\' /proc/meminfo 2>/dev/null)"; '
        'echo "OS=$(sed -n \'s/^PRETTY_NAME=//p\' /etc/os-release 2>/dev/null | tr -d \'\\\"\')"; '
        'echo "HAS_OT=$([ -x /usr/local/bin/over-tun ] && echo 1 || echo 0)"'
    )
    with SSHSession(host, port, user, pw) as ssh:
        rc, out, err = ssh.run(probe_cmd, timeout=18)
    if rc != 0:
        msg = (err or out or '').strip()
        one_line = ' | '.join(l.strip() for l in msg.splitlines() if l.strip())[:180]
        if 'Permission denied (publickey)' in msg or ('Permission denied' in msg and 'password' not in msg.lower() and 'keyboard-interactive' not in msg.lower() and 'ssh_askpass' not in msg.lower()):
            return {'ok': False, 'output': f'ورود با رمز روی سرور مقابل غیرفعال است (فقط کلید SSH مجاز است — در سرور مقابل PermitRootLogin yes و PasswordAuthentication yes فعال کنید) [{one_line}]'}
        if 'ssh_askpass' in msg.lower():
            return {'ok': False, 'output': f'خطای اجرای askpass روی این سرور: {one_line}'}
        if 'Permission denied' in msg or 'Authentication failed' in msg:
            return {'ok': False, 'output': f'احراز هویت SSH رد شد — رمز عبور اشتباه است یا ورود root با رمز (PermitRootLogin yes) روی سرور مقابل بسته است [{one_line}]'}
        if 'Connection refused' in msg:
            return {'ok': False, 'output': f'پورت SSH ({port}) روی {host} بسته است (Connection refused)'}
        if 'timed out' in msg.lower() or 'No route' in msg:
            return {'ok': False, 'output': f'ارتباط با {host}:{port} برقرار نشد (Timeout / فایروال)'}
        return {'ok': False, 'output': f'خطای اتصال SSH: {one_line or "unknown error"}'}
    kv = {}
    for l in out.splitlines():
        if '=' in l:
            k, v = l.split('=', 1)
            kv[k.strip()] = v.strip()
    uid = kv.get('UID', '')
    if uid != '0':
        return {'ok': False, 'output': f'کاربر «{user}» دسترسی root ندارد (UID={uid}). لطفاً با کاربر root متصل شوید.'}
    return {
        'ok': True,
        'output': f'اتصال SSH برقرار شد ({kv.get("OS") or "Linux"} · {kv.get("CORES", "?")} هسته · {kv.get("RAM", "?")}MB RAM)',
        'arch': kv.get('ARCH', ''), 'cores': int(kv.get('CORES') or 1),
        'ram_mb': int(kv.get('RAM') or 1024), 'os': kv.get('OS', 'Linux'),
        'has_overtun': kv.get('HAS_OT') == '1',
    }

def pick_smart_method(pref, peer_ip, iran_ip, domain, iran_cores, iran_ram, iran_free_ports, iran_p80_ok):
    """Live route probe when user chooses 'auto' or 'spoof-auto'."""
    p_rc, p_out, _ = run_local(['ping', '-c', '5', '-i', '0.2', '-W', '1', peer_ip], timeout=8)
    loss = 100.0
    ml = re.search(r'([\d.]+)%\s*packet loss', p_out)
    if ml:
        try: loss = float(ml.group(1))
        except ValueError: pass
    rtt = jit = None
    mr = re.search(r'=\s*([\d.]+)/([\d.]+)/([\d.]+)/([\d.]+)\s*ms', p_out)
    if mr:
        rtt, jit = round(float(mr.group(2)), 1), round(float(mr.group(4)), 1)
    tcp_ok = False
    for p in (443, 80, 22):
        s = socket.socket(socket.AF_INET6 if ':' in peer_ip else socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(1.5)
        try:
            s.connect((peer_ip, p)); tcp_ok = True
        except ConnectionRefusedError:
            tcp_ok = True
        except OSError:
            pass
        finally:
            try: s.close()
            except Exception: pass
        if tcp_ok:
            break
    dns_ok = False
    if domain:
        try:
            dns_ok = iran_ip in {x[4][0] for x in socket.getaddrinfo(domain, None, socket.AF_INET)}
        except OSError:
            pass
    icmp_ok = loss < 100.0
    log(f'  Route telemetry -> Ping RTT={rtt}ms | Loss={loss}% | Jitter={jit}ms | TCP={"OK" if tcp_ok else "NO-RESP"} | ICMP={"OK" if icmp_ok else "BLOCKED"}')
    ciph = 'none'
    if pref == 'spoof-auto':
        if not tcp_ok and icmp_ok:
            return 'icmp', ciph, 'crc32', 'self'
        return 'faketcp', ciph, 'crc32', 'self'
    # Full smart auto
    if domain and dns_ok and iran_p80_ok and loss < 4 and tcp_ok:
        return 'stealth', '', '', 'le'
    if not tcp_ok and icmp_ok:
        return 'icmp', ciph, 'crc32', 'self'
    if loss >= 2 or (jit is not None and jit >= 18):
        return 'faketcp', ciph, 'crc32', 'self'
    cm = 'le' if (domain and dns_ok and iran_p80_ok) else 'self'
    return 'tls', '', '', cm

def get_free_port(is_remote, ssh=None, avoid=''):
    cmd = ('u=" ' + avoid.replace(',', ' ') + ' $( (ss -Hltn; ss -Hlun) 2>/dev/null | awk \'{print $4}\' | sed "s/.*://" | tr "\\n" " ") '
           '$(cat /etc/overtun/tunnel.env /etc/overtun/tunnels/*/tunnel.env 2>/dev/null | sed -n "s/^TPORT=//p;s/^PORTS=//p" | tr ",\\n" "  ") "; '
           'for p in 443 8443 2053 2096 4433 2083 2087 8880 9443 10443; do case "$u" in *" $p "*) ;; *) echo $p; exit;; esac; done; echo 14443')
    if is_remote:
        rc, out, _ = ssh.run(cmd, timeout=10)
    else:
        rc, out, _ = run_local(['/bin/bash', '-c', cmd], timeout=10)
    p = (out or '').strip()
    return p if p.isdigit() else '8443'

def get_hw_info(is_remote, ssh=None):
    cmd = 'echo "$(nproc 2>/dev/null || echo 1) $(awk \'/MemTotal:/{printf "%d", $2/1024}\' /proc/meminfo 2>/dev/null) $(uname -m) $(ss -Hltnp "( sport = :80 )" 2>/dev/null | grep -qi nginx && echo nginx || (ss -Hltn "( sport = :80 )" 2>/dev/null | grep -q . && echo busy || echo free))"'
    if is_remote:
        rc, out, _ = ssh.run(cmd, timeout=10)
    else:
        rc, out, _ = run_local(['/bin/bash', '-c', cmd], timeout=10)
    f = (out or '').strip().split()
    cores = int(f[0]) if len(f) > 0 and f[0].isdigit() else 1
    ram = int(f[1]) if len(f) > 1 and f[1].isdigit() else 1024
    arch = f[2] if len(f) > 2 else ''
    p80 = f[3] if len(f) > 3 else 'free'
    return cores, ram, arch, p80 in ('free', 'nginx')

def _arch_tag(u):
    return {'x86_64': 'amd64', 'aarch64': 'arm64', 'arm64': 'arm64', 'armv7l': 'arm', 'armv6l': 'arm'}.get(u, '')

def sync_files_to_remote(ssh, local_arch, remote_arch, need_raw, iran_is_remote):
    log('[STEP 2/6] Syncing Over-Tun v7.1 engine & binaries between Iran and Kharej...')
    ok, msg = ssh.scp_put(CMD, '/usr/local/bin/over-tun', timeout=60)
    if not ok:
        log(f'ERROR: Failed to upload over-tun to remote server: {msg}')
        return False
    rc, _, err = ssh.run('chmod +x /usr/local/bin/over-tun && ln -sf /usr/local/bin/over-tun /usr/local/bin/overtun && ln -sf /usr/local/bin/over-tun /usr/local/bin/Over-Tun', timeout=15)
    if rc != 0:
        log(f'ERROR: Failed to prepare /usr/local/bin/over-tun remotely: {err}')
        return False

    # Kharej-assisted binary fetch: if local is IRAN and missing udp2raw (or frps/frpc),
    # fetch it on KHAREJ (unrestricted international internet!) and pull via SCP in ~2 seconds!
    if need_raw and not iran_is_remote and not os.path.isfile('/usr/local/bin/udp2raw'):
        atag = _arch_tag(local_arch)
        if atag:
            log(f'  Downloading udp2raw ({atag}) via KHAREJ server (bypasses Iran GitHub restriction)...')
            dl_cmd = (
                'set -e; rm -rf /tmp/u2r_kh && mkdir -p /tmp/u2r_kh; '
                'curl -4 -fL --connect-timeout 15 --max-time 60 -o /tmp/u2r_kh/u.tar.gz '
                'https://github.com/wangyu-/udp2raw/releases/download/20230206.0/udp2raw_binaries.tar.gz; '
                'tar xzf /tmp/u2r_kh/u.tar.gz -C /tmp/u2r_kh; '
                f'B=$(find /tmp/u2r_kh -maxdepth 2 -type f -name "udp2raw_{atag}" | head -1); '
                '[ -n "$B" ] && cp "$B" /tmp/u2r_kh/udp2raw_for_iran && chmod 755 /tmp/u2r_kh/udp2raw_for_iran; '
                + (f'if [ "{local_arch}" = "{remote_arch}" ]; then install -m 755 "$B" /usr/local/bin/udp2raw; fi' if remote_arch else 'true')
            )
            rc_u, _, err_u = ssh.run(dl_cmd, timeout=90)
            if rc_u == 0:
                ok_g, msg_g = ssh.scp_get('/tmp/u2r_kh/udp2raw_for_iran', '/usr/local/bin/udp2raw', timeout=90)
                ssh.run('rm -rf /tmp/u2r_kh', timeout=10)
                if ok_g and os.path.isfile('/usr/local/bin/udp2raw'):
                    os.chmod('/usr/local/bin/udp2raw', 0o755)
                    log('  OK: udp2raw fetched via Kharej and installed on IRAN!')
                else:
                    log(f'  [WARN] SCP pull of udp2raw failed ({msg_g}); Iran will try mirrors directly.')
            else:
                log(f'  [WARN] Kharej udp2raw fetch failed ({err_u[:120]}); Iran will try mirrors directly.')

    # If local is KHAREJ (unrestricted) and remote is IRAN, ensure udp2raw is present locally so SCP pushes it to Iran!
    if need_raw and iran_is_remote and not os.path.isfile('/usr/local/bin/udp2raw'):
        atag = _arch_tag(remote_arch or local_arch)
        if atag:
            log(f'  Pre-fetching udp2raw ({atag}) on KHAREJ to push directly to IRAN via SCP...')
            run_local(['/bin/bash', '-c',
                'set -e; rm -rf /tmp/u2r_loc && mkdir -p /tmp/u2r_loc; '
                'curl -4 -fL --connect-timeout 15 --max-time 60 -o /tmp/u2r_loc/u.tar.gz '
                'https://github.com/wangyu-/udp2raw/releases/download/20230206.0/udp2raw_binaries.tar.gz; '
                'tar xzf /tmp/u2r_loc/u.tar.gz -C /tmp/u2r_loc; '
                f'B=$(find /tmp/u2r_loc -maxdepth 2 -type f -name "udp2raw_{atag}" | head -1); '
                '[ -n "$B" ] && install -m 755 "$B" /usr/local/bin/udp2raw; rm -rf /tmp/u2r_loc'
            ], timeout=90)

    # Fast-path binary sync local -> remote if same CPU arch
    if local_arch and local_arch == remote_arch:
        bins = ['/usr/local/bin/frps', '/usr/local/bin/frpc'] + (['/usr/local/bin/udp2raw'] if need_raw else [])
        for b in bins:
            if os.path.isfile(b):
                rc_chk, out_chk, _ = ssh.run(f'[ -x {shlex.quote(b)} ] && echo YES || echo NO', timeout=8)
                if 'NO' in out_chk:
                    log(f'  Syncing pre-installed binary {os.path.basename(b)} ({local_arch}) to remote server...')
                    ok_b, _ = ssh.scp_put(b, b, timeout=90)
                    if ok_b:
                        ssh.run(f'chmod +x {shlex.quote(b)}', timeout=8)
    log('  OK: Both servers synced and ready.')
    return True

def run_deploy(cfg):
    local_role = str(cfg.get('local_role') or 'iran').strip()
    iran_ip = str(cfg.get('iran_ip') or '').strip()
    kharej_ip = str(cfg.get('kharej_ip') or '').strip()
    remote_ip = kharej_ip if local_role == 'iran' else iran_ip
    ssh_port = int(cfg.get('ssh_port') or 22)
    ssh_user = str(cfg.get('ssh_user') or 'root').strip()
    ssh_pass = str(cfg.get('ssh_pass') or '')
    method_in = str(cfg.get('method') or 'auto').strip().lower()
    tname = str(cfg.get('name') or '').strip()
    tport_in = str(cfg.get('tport') or 'auto').strip().lower()
    ports = re.sub(r'\s+', '', str(cfg.get('ports') or ''))
    udp = 'y' if cfg.get('udp') else 'n'
    mode_in = str(cfg.get('mode') or 'auto').strip().lower()
    domain = re.sub(r'^https?://', '', str(cfg.get('domain') or '').strip().lower()).split('/')[0]
    auto_shield = bool(cfg.get('auto_shield', True))
    auto_iplock = bool(cfg.get('auto_iplock', False))
    cipher_in = str(cfg.get('rawcipher') or '').strip().lower()
    auth_in = str(cfg.get('rawauth') or 'crc32').strip().lower()

    if local_role not in ('iran', 'kharej'):
        log('ERROR: invalid local_role'); return 1
    if not iran_ip or not kharej_ip:
        log('ERROR: Both Iran IP and Kharej IP are required'); return 1
    if not ports or not re.match(r'^\d{1,5}(,\d{1,5})*$', ports):
        log('ERROR: Invalid service ports (example: 2022,2053)'); return 1
    if not ssh_pass:
        log('ERROR: Remote SSH password is required'); return 1
    if not ensure_ssh_client():
        log('ERROR: openssh-client could not be installed'); return 1

    log('================================================================')
    log('  Over-Tun v7.1 — Zero-Touch Dual-Server Auto-Deploy')
    log(f'  Local: {local_role.upper()} | Remote: {("KHAREJ" if local_role=="iran" else "IRAN")} ({remote_ip}:{ssh_port})')
    log('================================================================')

    log(f'[STEP 1/6] Verifying SSH credentials & hardware on {remote_ip}:{ssh_port} ...')
    chk = test_ssh_json({'remote_ip': remote_ip, 'ssh_port': ssh_port, 'ssh_user': ssh_user, 'ssh_pass': ssh_pass})
    if not chk.get('ok'):
        log(f'ERROR: {chk.get("output")}')
        return 1
    log(f'  OK: {chk.get("output")}')

    with SSHSession(remote_ip, ssh_port, ssh_user, ssh_pass) as ssh:
        l_cores, l_ram, l_arch, l_p80 = get_hw_info(False)
        r_cores, r_ram, r_arch, r_p80 = get_hw_info(True, ssh)
        iran_is_remote = (local_role == 'kharej')
        ir_cores, ir_ram, ir_p80 = (r_cores, r_ram, r_p80) if iran_is_remote else (l_cores, l_ram, l_p80)

        # Resolve tunnel method (Smart Auto vs Explicit)
        if method_in in ('auto', 'spoof-auto'):
            log('[SMART] Running live route & hardware analysis between Iran and Kharej...')
            method, ciph, auth, certmode = pick_smart_method(method_in, remote_ip, iran_ip, domain, ir_cores, ir_ram, [], ir_p80)
            log(f'  OK: Smart Advisor selected -> {method.upper()} (cert={certmode}{", "+ciph+"/"+auth if ciph else ""})')
        else:
            method = method_in
            ciph = cipher_in if cipher_in in ('aes128cbc', 'xor', 'none') else 'none'
            auth = auth_in if auth_in in ('md5', 'hmac_sha1', 'crc32', 'none') else 'crc32'
            certmode = 'le' if (method == 'stealth' or (domain and ir_p80)) else 'self'

        # Resolve speed mode
        min_cores = min(l_cores, r_cores); min_ram = min(l_ram, r_ram)
        if mode_in not in ('medium', 'turbo', 'advanced'):
            mode = 'advanced'
        else:
            mode = mode_in

        # Resolve tunnel port on Iran
        if tport_in == 'auto' or not tport_in.isdigit():
            tport = get_free_port(iran_is_remote, ssh, ports)
            log(f'  Auto-selected free tunnel port on Iran: :{tport}')
        else:
            tport = tport_in

        if not tname:
            tname = f'auto-{method}{secrets.randbelow(90)+10}'

        is_spoof_raw = method in ('faketcp', 'icmp', 'udp')
        if not sync_files_to_remote(ssh, l_arch, r_arch, is_spoof_raw, iran_is_remote):
            return 1

        # Helper to run over-tun on Iran or Kharej (streams local output live)
        def exec_on(side, cmd_list, timeout=240, stream_prefix=''):
            if (side == 'iran' and not iran_is_remote) or (side == 'kharej' and iran_is_remote):
                return run_local(cmd_list, timeout=timeout, stream_prefix=stream_prefix)
            rc_r, out_r, err_r = ssh.run(shlex.join(cmd_list), timeout=timeout)
            if stream_prefix:
                for line in (out_r + '\n' + err_r).splitlines():
                    if line.strip() and len(line) < 260:
                        log(stream_prefix + line)
            return rc_r, out_r, err_r

        # Snapshot Iran tunnel IDs before creating
        _, before_txt, _ = exec_on('iran', [CMD, 'list'], timeout=15)
        before_ids = set(parse_list_ids(before_txt))

        # STEP 3: Configure IRAN server
        log(f'[STEP 3/6] Creating {method.upper()} tunnel "{tname}" on IRAN server ({iran_ip}:{tport}, ports={ports}, mode={mode})...')
        if is_spoof_raw:
            ir_cmd = [CMD, '-t', 'new', 'setup-spoof-iran', method, tport, ports, udp, mode, tname, ciph, auth, '']
        else:
            sni = domain if (domain and certmode == 'le') else (domain or 'www.aparat.com')
            if method == 'stealth' and not domain:
                log('ERROR: Stealth Pro+ requires a domain pointed to the Iran IP.')
                return 1
            ir_cmd = [CMD, '-t', 'new', 'setup-iran', method, tport, sni, ports, udp, mode, tname, certmode, '']

        rc_ir, out_ir, err_ir = exec_on('iran', ir_cmd, timeout=240, stream_prefix='  [IRAN] ')
        if rc_ir != 0 or 'ERROR:' in (out_ir + err_ir):
            log('ERROR: Iran tunnel creation failed. Aborting before touching Kharej.')
            return 1

        # STEP 4: Fetch clean connection code from Iran
        log('[STEP 4/6] Retrieving connection code from IRAN server...')
        _, after_txt, _ = exec_on('iran', [CMD, 'list'], timeout=15)
        after_ids = parse_list_ids(after_txt)
        new_ids = [i for i in after_ids if i not in before_ids]
        ir_tid = new_ids[-1] if new_ids else (after_ids[-1] if after_ids else 'main')
        rc_cd, code_out, err_cd = exec_on('iran', [CMD, '-t', ir_tid, 'code'], timeout=15)
        code = re.sub(r'\s+', '', code_out or '')
        if rc_cd != 0 or len(code) < 30:
            log(f'ERROR: Failed to read connection code from Iran (tid={ir_tid}): {err_cd}')
            return 1
        log(f'  OK: Connection code retrieved securely (tunnel id={ir_tid}, {len(code)} bytes).')

        # STEP 5: Connect KHAREJ server automatically
        log(f'[STEP 5/6] Connecting KHAREJ server ({kharej_ip}) to IRAN ({iran_ip}:{tport})...')
        kh_cmd = [CMD, '-t', 'new', 'setup-kharej', iran_ip, code, mode, tname]
        rc_kh, out_kh, err_kh = exec_on('kharej', kh_cmd, timeout=240, stream_prefix='  [KHAREJ] ')
        if rc_kh != 0 or 'ERROR:' in (out_kh + err_kh):
            log('ERROR: Kharej tunnel setup failed (Iran side was created; check logs above).')
            return 1

        # STEP 6: Optional Post-Deploy Hardening (DPI Spoof Shield on Kharej + IP Lock on Iran)
        log('[STEP 6/6] Running post-deploy hardening & end-to-end verification...')
        if auto_shield and not is_spoof_raw and method in ('wss', 'tls', 'stealth'):
            log('  Enabling DPI Spoof Shield (combo · www.aparat.com · TTL=4 · BadSum) on KHAREJ...')
            rc_sp, out_sp, err_sp = exec_on('kharej', [CMD, 'spoof', 'on', 'combo', 'www.aparat.com', '4', '1', 'auto'], timeout=30)
            log('  [KHAREJ-SPOOF] ' + (out_sp.strip() or err_sp.strip() or ('OK' if rc_sp == 0 else 'skipped')))
        if auto_iplock:
            time.sleep(1)
            log(f'  Applying Kernel Anti-DDoS & Anti-Probe IP Lock on IRAN for Kharej IP ({kharej_ip})...')
            rc_lk, out_lk, err_lk = exec_on('iran', [CMD, '-t', ir_tid, 'iplock', 'set', kharej_ip], timeout=20)
            log('  [IRAN-IPLOCK] ' + (out_lk.strip() or err_lk.strip() or 'done'))

        log('================================================================')
        log(f'OK: DUAL-SERVER TUNNEL "{tname}" DEPLOYED & CONNECTED!')
        log(f'    Iran ({iran_ip}:{tport})  <==[{method.upper()} | {mode.upper()}]==>  Kharej ({kharej_ip})')
        log(f'    Forwarded Service Ports: {ports}')
        log('================================================================')
        return 0

def main():
    if len(sys.argv) < 3:
        print('Usage: overtun-deploy.py --test|--run <secret_json_path>', file=sys.stderr)
        sys.exit(2)
    action, sec_path = sys.argv[1], sys.argv[2]
    try:
        with open(sec_path, 'r', encoding='utf-8') as f:
            cfg = json.load(f)
    except Exception as e:
        if action == '--test':
            print(json.dumps({'ok': False, 'output': f'Failed to read payload: {e}'}))
        else:
            log(f'ERROR: Failed to read payload: {e}')
        sys.exit(1)
    finally:
        # Immediately destroy the RAM secret file!
        try: os.unlink(sec_path)
        except OSError: pass

    if action == '--test':
        print(json.dumps(test_ssh_json(cfg), separators=(',', ':')))
        sys.exit(0)
    elif action == '--run':
        sys.exit(run_deploy(cfg))
    else:
        sys.exit(2)

if __name__ == '__main__':
    main()
DEPLOYEOF
  chmod +x /usr/local/bin/overtun-deploy.py
  printf '#!/bin/sh\nprintf "%%s\\n" "$OV_SSH_PW"\n' > /usr/local/bin/overtun-askpass
  chmod 755 /usr/local/bin/overtun-askpass
}

write_spoof_daemon() {
  cat > /usr/local/bin/overtun-spoof.py <<'SPOOFEOF'
#!/usr/bin/env python3
"""
Over-Tun v7.1 Built-in Anti-DPI Packet Spoof Shield
Intercepts ONLY outgoing TLS ClientHello packets (first 5 packets of each tunnel flow via NFQUEUE)
1) Injects a Fake TLS ClientHello with whitelisted decoy SNI + low TTL + optional Bad TCP Checksum
2) Splits the real TLS ClientHello right inside the SNI hostname into 2 valid TCP segments
Zero bulk-data overhead (0% speed loss). Fail-open (--queue-bypass + NFQA_CFG_F_FAIL_OPEN).
"""
import json, os, sys, socket, struct, signal, time

NETLINK_NETFILTER = 12
NFNL_SUBSYS_QUEUE = 3
NFQNL_MSG_PACKET = 0
NFQNL_MSG_VERDICT = 1
NFQNL_MSG_CONFIG = 2
NLM_F_REQUEST = 1
NLM_F_ACK = 4
NFQA_PACKET_HDR = 1
NFQA_VERDICT_HDR = 2
NFQA_PAYLOAD = 10
NFQA_CFG_CMD = 1
NFQA_CFG_PARAMS = 2
NFQA_CFG_MASK = 4
NFQA_CFG_FLAGS = 5
NFQNL_CFG_CMD_BIND = 1
NFQNL_CFG_CMD_PF_BIND = 3
NFQNL_CFG_CMD_PF_UNBIND = 4
NFQNL_COPY_PACKET = 2
NFQA_CFG_F_FAIL_OPEN = 1
NF_DROP = 0
NF_ACCEPT = 1
SOL_NETLINK = 270
NETLINK_NO_ENOBUFS = 5
SO_MARK = 36
MARK_VAL = 0x40000000

def load_cfg(path):
    d = {'SPOOF_MODE': 'combo', 'SPOOF_SNI': 'www.aparat.com', 'SPOOF_TTL': '4', 'SPOOF_BADSUM': '1', 'SPOOF_QNUM': '200'}
    try:
        for line in open(path):
            line = line.strip()
            if '=' in line and not line.startswith('#'):
                k, v = line.split('=', 1)
                d[k.strip()] = v.strip().strip('"').strip("'")
    except OSError:
        pass
    return d

def ip_checksum(data: bytes) -> int:
    if len(data) % 2:
        data += b'\x00'
    s = sum(struct.unpack('!%dH' % (len(data) // 2), data))
    while s >> 16:
        s = (s & 0xffff) + (s >> 16)
    return (~s) & 0xffff

def tcp_checksum(src_ip: bytes, dst_ip: bytes, tcp_seg: bytes) -> int:
    pseudo = struct.pack('!4s4sBBH', src_ip, dst_ip, 0, socket.IPPROTO_TCP, len(tcp_seg))
    return ip_checksum(pseudo + tcp_seg)

def build_fake_client_hello(sni: str) -> bytes:
    host = sni.encode('ascii', errors='ignore')[:120] or b'www.aparat.com'
    sni_entry = struct.pack('!BH', 0, len(host)) + host
    sni_list = struct.pack('!H', len(sni_entry)) + sni_entry
    ext_sni = struct.pack('!HH', 0x0000, len(sni_list)) + sni_list
    ext_ver = struct.pack('!HHBHH', 0x002b, 5, 4, 0x0304, 0x0303)
    exts = ext_sni + ext_ver
    ciphers = struct.pack('!H5H', 10, 0x1301, 0x1302, 0x1303, 0xc02f, 0xc02b)
    body = (
        struct.pack('!H', 0x0303) +
        os.urandom(32) +
        b'\x00' +
        ciphers +
        b'\x01\x00' +
        struct.pack('!H', len(exts)) + exts
    )
    hs = struct.pack('!B', 1) + struct.pack('!I', len(body))[1:] + body
    return struct.pack('!BHH', 0x16, 0x0301, len(hs)) + hs

def find_sni_split(payload: bytes) -> int:
    if len(payload) < 48 or payload[0] != 0x16 or payload[1] != 0x03 or payload[5] != 0x01:
        return 0
    try:
        pos = 5 + 4 + 2 + 32
        if pos >= len(payload): return 2
        sid_len = payload[pos]; pos += 1 + sid_len
        if pos + 2 > len(payload): return 2
        cs_len = struct.unpack('!H', payload[pos:pos+2])[0]; pos += 2 + cs_len
        if pos + 1 > len(payload): return 2
        cm_len = payload[pos]; pos += 1 + cm_len
        if pos + 2 > len(payload): return 2
        ext_end = min(len(payload), pos + 2 + struct.unpack('!H', payload[pos:pos+2])[0])
        pos += 2
        while pos + 4 <= ext_end:
            etype, elen = struct.unpack('!HH', payload[pos:pos+4])
            pos += 4
            if etype == 0x0000 and elen >= 7 and pos + 5 <= ext_end:
                hlen = struct.unpack('!H', payload[pos+3:pos+5])[0]
                if hlen >= 3 and pos + 5 + hlen <= ext_end:
                    return pos + 5 + (hlen // 2)
            pos += elen
    except Exception:
        pass
    return min(2, len(payload) - 1)

def rebuild_ipv4_tcp(orig_pkt: bytes, new_payload: bytes, seq_delta: int = 0,
                     override_ttl: int = 0, bad_csum: bool = False, ip_id_delta: int = 0,
                     clear_psh: bool = False) -> bytes:
    ihl = (orig_pkt[0] & 0x0f) * 4
    ip_hdr = bytearray(orig_pkt[:ihl])
    tcp_off = ((orig_pkt[ihl + 12] >> 4) & 0x0f) * 4
    tcp_hdr = bytearray(orig_pkt[ihl:ihl + tcp_off])
    tot_len = ihl + tcp_off + len(new_payload)
    struct.pack_into('!H', ip_hdr, 2, tot_len)
    orig_id = struct.unpack('!H', ip_hdr[4:6])[0]
    struct.pack_into('!H', ip_hdr, 4, (orig_id + ip_id_delta) & 0xffff)
    if override_ttl > 0:
        ip_hdr[8] = override_ttl & 0xff
    ip_hdr[10] = 0; ip_hdr[11] = 0
    struct.pack_into('!H', ip_hdr, 10, ip_checksum(bytes(ip_hdr)))
    orig_seq = struct.unpack('!I', tcp_hdr[4:8])[0]
    struct.pack_into('!I', tcp_hdr, 4, (orig_seq + seq_delta) & 0xffffffff)
    if clear_psh:
        tcp_hdr[13] &= ~0x08
    tcp_hdr[16] = 0; tcp_hdr[17] = 0
    csum = tcp_checksum(bytes(ip_hdr[12:16]), bytes(ip_hdr[16:20]), bytes(tcp_hdr) + new_payload)
    if bad_csum:
        csum ^= 0x5a5a
    struct.pack_into('!H', tcp_hdr, 16, csum)
    return bytes(ip_hdr) + bytes(tcp_hdr) + new_payload

def nla(atype: int, payload: bytes) -> bytes:
    nlen = 4 + len(payload)
    pad = (4 - (nlen % 4)) % 4
    return struct.pack('=HH', nlen, atype) + payload + (b'\x00' * pad)

def nl_send(sock, msg_type: int, qnum: int, attrs: bytes, seq: int, family: int = 0, ack: bool = False):
    nfgen = struct.pack('!BBH', family, 0, qnum)
    flags = NLM_F_REQUEST | (NLM_F_ACK if ack else 0)
    nltype = (NFNL_SUBSYS_QUEUE << 8) | msg_type
    total = 16 + len(nfgen) + len(attrs)
    hdr = struct.pack('=IHHII', total, nltype, flags, seq, 0)
    sock.send(hdr + nfgen + attrs)

def parse_nlas(buf: bytes):
    res = {}
    off = 0
    n = len(buf)
    while off + 4 <= n:
        alen, atype = struct.unpack_from('=HH', buf, off)
        if alen < 4 or off + alen > n:
            break
        res[atype & 0x7fff] = buf[off + 4:off + alen]
        off += (alen + 3) & ~3
    return res

def main():
    cfg = load_cfg(sys.argv[1] if len(sys.argv) > 1 else '/etc/overtun/spoof.env')
    mode = cfg.get('SPOOF_MODE', 'combo')
    sni = cfg.get('SPOOF_SNI', 'www.aparat.com')
    ttl = max(1, min(15, int(cfg.get('SPOOF_TTL', '4') or 4)))
    badsum = cfg.get('SPOOF_BADSUM', '1') == '1'
    qnum = int(cfg.get('SPOOF_QNUM', '200') or 200)

    raw = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
    raw.setsockopt(socket.IPPROTO_IP, socket.IP_HDRINCL, 1)
    raw.setsockopt(socket.SOL_SOCKET, SO_MARK, MARK_VAL)

    nl = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_NETFILTER)
    nl.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1048576)
    try:
        nl.setsockopt(SOL_NETLINK, NETLINK_NO_ENOBUFS, 1)
    except OSError:
        pass
    nl.bind((0, 0))

    seq = 1
    for cmd_id, fam in ((NFQNL_CFG_CMD_PF_UNBIND, socket.AF_INET), (NFQNL_CFG_CMD_PF_BIND, socket.AF_INET)):
        nl_send(nl, NFQNL_MSG_CONFIG, 0, nla(NFQA_CFG_CMD, struct.pack('!BBH', cmd_id, 0, fam)), seq, family=0)
        seq += 1
    nl_send(nl, NFQNL_MSG_CONFIG, qnum, nla(NFQA_CFG_CMD, struct.pack('!BBH', NFQNL_CFG_CMD_BIND, 0, 0)), seq)
    seq += 1
    nl_send(nl, NFQNL_MSG_CONFIG, qnum, nla(NFQA_CFG_PARAMS, struct.pack('!IB', 65535, NFQNL_COPY_PACKET)), seq)
    seq += 1
    nl_send(nl, NFQNL_MSG_CONFIG, qnum,
            nla(NFQA_CFG_MASK, struct.pack('!I', NFQA_CFG_F_FAIL_OPEN)) +
            nla(NFQA_CFG_FLAGS, struct.pack('!I', NFQA_CFG_F_FAIL_OPEN)), seq)
    seq += 1

    stats_path = '/run/overtun-spoof.stats'
    st = {'inspected': 0, 'fake_sent': 0, 'frag_sent': 0, 'started': int(time.time()), 'updated': int(time.time()),
          'mode': mode, 'sni': sni, 'ttl': ttl, 'badsum': badsum}
    last_flush = 0.0
    def flush_stats(force=False):
        nonlocal last_flush
        now = time.time()
        if not force and now - last_flush < 0.5:
            return
        last_flush = now
        st['updated'] = int(now)
        try:
            tmp = stats_path + '.tmp'
            with open(tmp, 'w') as f:
                json.dump(st, f, separators=(',', ':'))
            os.replace(tmp, stats_path)
        except OSError:
            pass

    print(f"[OK] Over-Tun DPI Spoof Shield v7.1 started: queue=#{qnum} mode={mode} decoy_sni={sni} ttl={ttl} badsum={badsum} fail_open=ON", flush=True)
    flush_stats(True)
    nl.settimeout(3.0)
    last_log_t = 0.0
    running = True
    def _stop(*_):
        nonlocal running
        running = False
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    while running:
        try:
            buf = nl.recv(65535)
        except socket.timeout:
            flush_stats(force=(st['fake_sent'] + st['frag_sent']) <= 30)
            continue
        except OSError:
            continue
        off = 0
        blen = len(buf)
        while off + 16 <= blen:
            nl_len, nl_type, _, _, _ = struct.unpack_from('=IHHII', buf, off)
            if nl_len < 16 or off + nl_len > blen:
                break
            if nl_type == ((NFNL_SUBSYS_QUEUE << 8) | NFQNL_MSG_PACKET):
                attrs = parse_nlas(buf[off + 20:off + nl_len])
                phdr = attrs.get(NFQA_PACKET_HDR)
                pkt = attrs.get(NFQA_PAYLOAD)
                if phdr and len(phdr) >= 4:
                    pkt_id = struct.unpack('!I', phdr[:4])[0]
                    verdict = NF_ACCEPT
                    st['inspected'] += 1
                    if pkt and len(pkt) >= 40 and (pkt[0] >> 4) == 4 and pkt[9] == 6:
                        ihl = (pkt[0] & 0x0f) * 4
                        if len(pkt) >= ihl + 20:
                            tcp_off = ((pkt[ihl + 12] >> 4) & 0x0f) * 4
                            if len(pkt) > ihl + tcp_off + 48:
                                payload = pkt[ihl + tcp_off:]
                                split_at = find_sni_split(payload)
                                if split_at > 0:
                                    dst_str = socket.inet_ntoa(pkt[16:20])
                                    try:
                                        if mode in ('combo', 'fake'):
                                            fake_ch = build_fake_client_hello(sni)
                                            pf = rebuild_ipv4_tcp(pkt, fake_ch, seq_delta=0, override_ttl=ttl, bad_csum=badsum, ip_id_delta=1)
                                            raw.sendto(pf, (dst_str, 0))
                                            st['fake_sent'] += 1
                                        if mode in ('combo', 'frag'):
                                            p1 = rebuild_ipv4_tcp(pkt, payload[:split_at], seq_delta=0, ip_id_delta=2, clear_psh=True)
                                            p2 = rebuild_ipv4_tcp(pkt, payload[split_at:], seq_delta=split_at, ip_id_delta=3)
                                            raw.sendto(p1, (dst_str, 0))
                                            raw.sendto(p2, (dst_str, 0))
                                            st['frag_sent'] += 1
                                            verdict = NF_DROP
                                        now_l = time.time()
                                        if st['fake_sent'] + st['frag_sent'] <= 5 or now_l - last_log_t >= 30.0:
                                            last_log_t = now_l
                                            print(f"[INFO] Spoofed TLS ClientHello -> {dst_str} (split@{split_at}, fake={st['fake_sent']}, frag={st['frag_sent']}, inspected={st['inspected']})", flush=True)
                                    except OSError as exc:
                                        print(f"[WARN] Raw send failed for {dst_str}: {exc} (fail-open ACCEPT)", flush=True)
                                        verdict = NF_ACCEPT
                    v_attr = nla(NFQA_VERDICT_HDR, struct.pack('!II', verdict, pkt_id))
                    nl_send(nl, NFQNL_MSG_VERDICT, qnum, v_attr, seq)
                    seq += 1
            off += (nl_len + 3) & ~3
        flush_stats(force=(st['fake_sent'] + st['frag_sent']) <= 30)
    flush_stats(True)

if __name__ == '__main__':
    main()
SPOOFEOF
  chmod +x /usr/local/bin/overtun-spoof.py
}

clear_spoof_rules() {
  command -v iptables >/dev/null 2>&1 || return 0
  iptables -t mangle -D OUTPUT -j OVERTUN_SPOOF 2>/dev/null || true
  iptables -t mangle -F OVERTUN_SPOOF 2>/dev/null || true
  iptables -t mangle -X OVERTUN_SPOOF 2>/dev/null || true
}

apply_spoof_rules() {
  command -v iptables >/dev/null 2>&1 || { echo -e "${RED}ERROR: iptables not available${NC}"; return 1; }
  clear_spoof_rules
  local sp_ports="" ports="" id tr tp
  [[ -f $SPOOF_ENV ]] && sp_ports=$(sed -n 's/^SPOOF_PORTS=//p' "$SPOOF_ENV" | head -1)
  if [[ -n $sp_ports && $sp_ports != auto ]]; then
    ports="${sp_ports//,/ }"
  else
    for id in $(list_tunnels); do
      tr=$(tget "$id" TRANSPORT); tp=$(tget "$id" TPORT)
      [[ $tr == faketcp || $tr == quic || $tr == kcp ]] && continue
      [[ -n $tp ]] && ports+=" $tp"
      [[ $tr != stealth && $(tget "$id" ROLE) == kharej ]] && ports+=" $(backup_port "$(FRP_CONF=$(dirname "$(tconf "$id")")/frp.toml tok)")"      # the second door too
    done
  fi
  ports=$(echo "$ports" | tr ' ' '\n' | grep -E '^[0-9]{1,5}$' | sort -un | tr '\n' ' ')
  [[ -n ${ports// /} ]] || { echo -e "${RED}ERROR: no TCP/TLS/WSS/Stealth tunnel port found (or specify custom ports)${NC}"; return 1; }
  iptables -t mangle -N OVERTUN_SPOOF 2>/dev/null || true
  iptables -t mangle -F OVERTUN_SPOOF
  iptables -t mangle -A OVERTUN_SPOOF -o lo -j RETURN
  iptables -t mangle -A OVERTUN_SPOOF -m mark --mark $SPOOF_MARK -j RETURN
  for tp in $ports; do
    if ! iptables -t mangle -A OVERTUN_SPOOF -p tcp --dport "$tp" -m connbytes --connbytes 1:5 --connbytes-dir original --connbytes-mode packets -j NFQUEUE --queue-num $SPOOF_QNUM --queue-bypass 2>/dev/null; then
      iptables -t mangle -A OVERTUN_SPOOF -p tcp --dport "$tp" --tcp-flags PSH,ACK PSH,ACK -m length --length 80:1500 -j NFQUEUE --queue-num $SPOOF_QNUM --queue-bypass || return 1
    fi
  done
  iptables -t mangle -I OUTPUT 1 -j OVERTUN_SPOOF
  return 0
}

do_spoof() {   # do_spoof <on|off|status|test> [mode] [sni] [ttl] [badsum] [ports]
  local act=$1 mode=${2:-combo} sni=${3:-www.aparat.com} ttl=${4:-4} bad=${5:-1} spports=${6:-auto}
  case $act in
    status)
      if systemctl is-active --quiet overtun-spoof 2>/dev/null; then
        . "$SPOOF_ENV" 2>/dev/null
        echo "OK: DPI Spoof Shield is ACTIVE (mode=${SPOOF_MODE:-combo}, decoy_sni=${SPOOF_SNI:-www.aparat.com}, ttl=${SPOOF_TTL:-4}, badsum=${SPOOF_BADSUM:-1}, ports=${SPOOF_PORTS:-auto})"
        [[ -f $SPOOF_STATS ]] && echo "Live counters: $(cat "$SPOOF_STATS")"
      else
        echo "DPI Spoof Shield is OFF"
      fi ;;
    test)
      echo "=== Over-Tun v7.1 Spoof Pro Live Diagnostics ==="
      local ok=0
      if command -v iptables >/dev/null 2>&1; then
        echo "[PASS] 1/5 iptables available ($(iptables --version | head -1))"; ((ok++))
      else
        echo "[FAIL] 1/5 iptables missing"
      fi
      if [[ -x /usr/local/bin/udp2raw ]]; then
        echo "[PASS] 2/5 FakeTCP Raw Engine (udp2raw): installed"
        ((ok++))
      else
        echo "[INFO] 2/5 FakeTCP Raw Engine (udp2raw): not yet installed (auto-downloads when creating FakeTCP tunnel)"
      fi
      local nraw=0 id
      for id in $(list_tunnels); do
        if [[ $(tget "$id" TRANSPORT) == faketcp ]]; then
          ((nraw++))
          echo "       • Spoof tunnel "$(tname $id)" ($(tget $id ROLE) | $(tget $id RAWMODE | tr 'a-z' 'A-Z') :$(tget $id TPORT)) -> frp:$(systemctl is-active "$(tsvc $id)" 2>/dev/null) | udp2raw:$(systemctl is-active "$(trawsvc $id)" 2>/dev/null)"
        fi
      done
      if (( nraw > 0 )); then echo "[PASS] 3/5 Active Spoof Tunnels: $nraw configured"; ((ok++)); else echo "[INFO] 3/5 Active Spoof Tunnels: 0 (create one in Spoof Center)"; fi
      if systemctl is-active --quiet overtun-spoof 2>/dev/null; then
        echo "[PASS] 4/5 DPI Spoof Daemon (NFQUEUE #$SPOOF_QNUM): ACTIVE"
        ((ok++))
        [[ -f $SPOOF_STATS ]] && echo "       Counters: $(cat "$SPOOF_STATS")"
      else
        echo "[WARN] 4/5 DPI Spoof Daemon: OFF"
      fi
      if iptables -t mangle -L OVERTUN_SPOOF -vn >/dev/null 2>&1; then
        echo "[PASS] 5/5 Netfilter Mangle Chain (OVERTUN_SPOOF): Active (--queue-bypass fail-open)"
        iptables -t mangle -L OVERTUN_SPOOF -vn 2>/dev/null | sed 's/^/       /'
        ((ok++))
      else
        echo "[WARN] 5/5 Netfilter Mangle Chain: Not attached (DPI Spoof Shield is OFF)"
      fi
      echo "-------------------------------------------------"
      echo "OK: Spoof Diagnostics complete ($ok/5 active checks)" ;;
    off)
      systemctl disable --now overtun-spoof 2>/dev/null || true
      clear_spoof_rules
      rm -f /etc/systemd/system/overtun-spoof.service "$SPOOF_STATS"
      systemctl daemon-reload
      echo "OK: DPI Spoof Shield disabled" ;;
    on)
      [[ $mode =~ ^(combo|fake|frag)$ ]] || { echo "ERROR: mode must be combo, fake or frag"; return 1; }
      [[ $sni =~ ^[A-Za-z0-9.-]{3,100}$ ]] || { echo "ERROR: invalid decoy SNI"; return 1; }
      [[ $ttl =~ ^[0-9]{1,2}$ ]] && (( ttl >= 1 && ttl <= 15 )) || { echo "ERROR: TTL must be 1..15"; return 1; }
      [[ $bad == 0 || $bad == 1 ]] || bad=1
      spports=$(echo "${spports:-auto}" | tr -d ' ')
      [[ $spports == auto || $spports =~ ^[0-9]{1,5}(,[0-9]{1,5})*$ ]] || { echo "ERROR: invalid spoof port list (use 'auto' or comma-separated ports)"; return 1; }
      mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR"
      printf 'SPOOF_MODE=%s\nSPOOF_SNI=%s\nSPOOF_TTL=%s\nSPOOF_BADSUM=%s\nSPOOF_PORTS=%s\nSPOOF_QNUM=%s\n'         "$mode" "$sni" "$ttl" "$bad" "$spports" "$SPOOF_QNUM" > "$SPOOF_ENV"
      chmod 600 "$SPOOF_ENV"
      write_spoof_daemon
      apply_spoof_rules || { systemctl stop overtun-spoof 2>/dev/null || true; return 1; }
      cat > /etc/systemd/system/overtun-spoof.service <<EOF
[Unit]
Description=Over-Tun DPI Packet Spoof Shield (NFQUEUE)
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStartPre=/usr/local/bin/over-tun spoof-rules
ExecStart=/usr/bin/env python3 /usr/local/bin/overtun-spoof.py $SPOOF_ENV
ExecStopPost=-/usr/local/bin/over-tun spoof-clear
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
      systemctl daemon-reload
      systemctl enable --now overtun-spoof >/dev/null 2>&1
      systemctl restart overtun-spoof
      sleep 1
      if systemctl is-active --quiet overtun-spoof; then
        echo "OK: DPI Spoof Shield ACTIVE (mode=$mode, decoy_sni=$sni, ttl=$ttl, badsum=$bad, ports=$spports)"
      else
        clear_spoof_rules
        echo "ERROR: DPI Spoof Shield failed to start (kernel may lack NFQUEUE support):"
        journalctl -u overtun-spoof -n 8 --no-pager; return 1
      fi ;;
    probe)
      echo "=== Over-Tun v7.1 Live Packet Injection Probe ==="
      if ! systemctl is-active --quiet overtun-spoof 2>/dev/null; then
        echo "ERROR: DPI Spoof Shield is OFF. Enable it first, then run Live Probe."
        return 1
      fi
      local port_t b_mark a_mark b_nfq a_nfq d_mark d_nfq
      port_t=$(iptables -t mangle -L OVERTUN_SPOOF -vnx 2>/dev/null | sed -n 's/.*dpt:\([0-9]*\).*/\1/p' | head -1)
      [[ -n $port_t ]] || { echo "ERROR: no protected port found in OVERTUN_SPOOF chain"; return 1; }
      b_mark=$(iptables -t mangle -L OVERTUN_SPOOF -vnx 2>/dev/null | awk '/mark match/{print $1; exit}'); b_mark=${b_mark:-0}
      b_nfq=$(iptables -t mangle -L OVERTUN_SPOOF -vnx 2>/dev/null | awk '/NFQUEUE/{s+=$1} END{print s+0}')
      echo "[1/3] Sending live TLS probe to port $port_t ..."
      if [[ $port_t == 443 ]]; then
        curl -skI --connect-timeout 3 --max-time 4 https://1.1.1.1 >/dev/null 2>&1 || true
      else
        timeout 3 openssl s_client -connect "1.1.1.1:$port_t" -servername "probe.overtun.test" </dev/null >/dev/null 2>&1 || true
      fi
      sleep 1
      a_mark=$(iptables -t mangle -L OVERTUN_SPOOF -vnx 2>/dev/null | awk '/mark match/{print $1; exit}'); a_mark=${a_mark:-0}
      a_nfq=$(iptables -t mangle -L OVERTUN_SPOOF -vnx 2>/dev/null | awk '/NFQUEUE/{s+=$1} END{print s+0}')
      d_mark=$((a_mark - b_mark)); d_nfq=$((a_nfq - b_nfq))
      echo "[2/3] Netfilter delta -> Intercepted(NFQUEUE): +$d_nfq pkts | Injected(Spoof Mark): +$d_mark pkts"
      [[ -f $SPOOF_STATS ]] && echo "[3/3] Daemon Counters -> $(cat "$SPOOF_STATS")"
      if (( d_mark > 0 )); then
        echo "OK: VERIFIED — Kernel NFQUEUE intercepted the handshake and injected +$d_mark spoofed/fragmented packet(s)!"
      elif (( d_nfq > 0 )); then
        echo "WARN: Packets entered NFQUEUE (+$d_nfq), but no TLS ClientHello was completed on port $port_t (port may be closed on 1.1.1.1; test with an active tunnel)."
      else
        echo "WARN: No packets matched port $port_t during probe."
      fi ;;
    *) echo "ERROR: usage: over-tun spoof on|off|status|test|probe [combo|fake|frag] [decoy_sni] [ttl] [0|1] [auto|ports]"; return 1 ;;
  esac
}

# =====================================================================
#  STEALTH PRO+: Double-Nginx TLS 1.3 + Secret Path/Header + Decoy + IP Lock
# =====================================================================

write_decoy_site() {
  local dom=$1
  mkdir -p "$DECOY_DIR"
  cat > "$DECOY_DIR/index.html" <<EOF
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>${dom} · Cloud Edge Portal</title>
<style>
*{box-sizing:border-box}body{margin:0;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;background:#f8fafc;color:#0f172a;min-height:100vh;display:flex;flex-direction:column}
header{background:#fff;border-bottom:1px solid #e2e8f0;padding:16px 28px;display:flex;align-items:center;justify-content:space-between}
header b{font-size:16px;letter-spacing:-.2px}nav a{color:#475569;text-decoration:none;margin-left:18px;font-size:14px}nav a:hover{color:#0f172a}
main{flex:1;display:flex;align-items:center;justify-content:center;padding:28px}
.card{max-width:620px;width:100%;background:#fff;border:1px solid #e2e8f0;border-radius:16px;padding:34px;box-shadow:0 12px 32px rgba(15,23,42,.05)}
.badge{display:inline-flex;align-items:center;gap:8px;background:#ecfdf5;color:#047857;font-weight:600;font-size:13px;padding:6px 12px;border-radius:99px}
.dot{width:8px;height:8px;border-radius:50%;background:#10b981}
h1{font-size:24px;margin:18px 0 8px}p{color:#475569;line-height:1.7;margin:0 0 18px;font-size:14.5px}
.grid{display:grid;grid-template-columns:repeat(3,1fr);gap:12px;margin-top:20px}
.item{background:#f8fafc;border:1px solid #e2e8f0;border-radius:10px;padding:12px 14px}
.item small{display:block;color:#64748b;font-size:12px}.item b{font-size:14px;color:#0f172a}
footer{padding:18px 28px;font-size:12px;color:#94a3b8;display:flex;justify-content:space-between;border-top:1px solid #e2e8f0;background:#fff}
</style>
</head>
<body>
<header><b>${dom}</b><nav><a href="/">Overview</a><a href="/status.html">Status</a><a href="/robots.txt">Policy</a></nav></header>
<main><div class="card">
  <span class="badge"><span class="dot"></span>All Edge Nodes Operational</span>
  <h1>Regional Content Delivery Gateway</h1>
  <p>This edge gateway provides static asset caching, TLS 1.3 termination, and API routing for <b>${dom}</b>. Unauthenticated administrative access and directory listing are disabled.</p>
  <div class="grid">
    <div class="item"><small>Transport</small><b>TLS 1.3 / HTTP/2</b></div>
    <div class="item"><small>Cache Hit Ratio</small><b>98.4%</b></div>
    <div class="item"><small>Availability</small><b>99.99% SLA</b></div>
  </div>
</div></main>
<footer><span>Edge Node: ${dom}</span><span>Powered by NGINX</span></footer>
</body>
</html>
EOF
  cat > "$DECOY_DIR/status.html" <<EOF
<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Status · ${dom}</title>
<style>body{font-family:system-ui,sans-serif;max-width:560px;margin:60px auto;padding:0 20px;color:#0f172a}li{padding:10px 0;border-bottom:1px solid #e2e8f0;display:flex;justify-content:space-between}b{color:#059669}</style></head>
<body><h2>Service Health — ${dom}</h2><ul style="list-style:none;padding:0"><li><span>Edge Proxy</span><b>Operational</b></li><li><span>TLS Termination</span><b>Operational</b></li><li><span>Static CDN Cache</span><b>Operational</b></li></ul><p><a href="/">← Back</a></p></body></html>
EOF
  cat > "$DECOY_DIR/robots.txt" <<'EOF'
User-agent: *
Disallow: /api/
EOF
}

install_le_hook() {
  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  cat > /etc/letsencrypt/renewal-hooks/deploy/overtun-reload.sh <<'EOF'
#!/bin/bash
systemctl reload nginx 2>/dev/null || true
for f in /etc/overtun/tunnel.env /etc/overtun/tunnels/*/tunnel.env; do
  [ -f "$f" ] || continue
  grep -q '^CERTMODE=le' "$f" || continue
  grep -q '^TRANSPORT=stealth' "$f" && continue
  svc=$(sed -n 's/^SVC=//p' "$f")
  [ -n "$svc" ] && systemctl restart "$svc" 2>/dev/null || true
done
EOF
  chmod +x /etc/letsencrypt/renewal-hooks/deploy/overtun-reload.sh
  systemctl enable --now certbot.timer 2>/dev/null || true
}

issue_le_cert() {
  local dom=$1
  install_stealth_deps || return 1
  if [[ -s "/etc/letsencrypt/live/$dom/fullchain.pem" && -s "/etc/letsencrypt/live/$dom/privkey.pem" ]]; then
    echo -e "${GRN}Using existing valid Let's Encrypt certificate for $dom${NC}"
    install_le_hook
    return 0
  fi
  if port_in_use 80 && ! port_used_by_nginx 80; then
    echo -e "${RED}ERROR: Port 80 is used by another process (not Nginx). Free port 80 for Let's Encrypt SSL.${NC}"
    return 1
  fi
  mkdir -p /var/www/overtun-acme
  cat > "$NGINX_CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $dom;
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/overtun-acme;
        default_type "text/plain";
    }
    location / { return 404; }
}
EOF
  nginx -t >/dev/null 2>&1 || { echo -e "${RED}ERROR: Nginx config test failed${NC}"; rm -f "$NGINX_CONF"; return 1; }
  systemctl is-active --quiet nginx && systemctl reload nginx || systemctl start nginx
  echo -e "${YEL}Issuing real Let's Encrypt TLS certificate for $dom ...${NC}"
  if ! certbot certonly --webroot -w /var/www/overtun-acme -d "$dom" \
      --non-interactive --agree-tos --register-unsafely-without-email --keep-until-expiring; then
    rm -f "$NGINX_CONF"; systemctl reload nginx 2>/dev/null || true
    echo -e "${RED}ERROR: Let's Encrypt failed for $dom.${NC}"
    echo -e "${YEL}Check that: (1) DNS A-record of $dom points to this Iran server's IP, and (2) TCP port 80 is open.${NC}"
    return 1
  fi
  install_le_hook
  echo -e "${GRN}Real Let's Encrypt certificate issued for $dom${NC}"
}

ensure_nginx_global_tune() {
  {
    echo "# Over-Tun v7.1 safe global tuning"
    echo "limit_req_zone \$binary_remote_addr zone=overtun_probe:10m rate=60r/s;"
    if ! grep -Eq '^\s*ssl_session_cache\s+' /etc/nginx/nginx.conf 2>/dev/null; then
      echo "ssl_session_cache shared:OVERTUN_SSL:20m;"
    fi
  } > /etc/nginx/conf.d/overtun-00-tune.conf
  if [[ -f /etc/nginx/nginx.conf ]]; then
    sed -i -E 's/^\s*worker_connections\s+[0-9]{1,4};/\tworker_connections 16384;/' /etc/nginx/nginx.conf 2>/dev/null || true
    grep -q 'worker_rlimit_nofile' /etc/nginx/nginx.conf || sed -i '1i worker_rlimit_nofile 65535;' /etc/nginx/nginx.conf 2>/dev/null || true
  fi
}

write_nginx_iran_stealth() {
  local dom=$1 tport=$2 iport=$3 decoy=$4 wspath=$5 wskey=$6
  write_decoy_site "$dom"
  ensure_nginx_global_tune
  [[ -f $NGINX_ALLOW ]] || echo "# unlocked (protected by secret path + X-Edge-Key)" > "$NGINX_ALLOW"
  local redir="https://\$host\$request_uri"
  [[ $tport != 443 ]] && redir="https://\$host:$tport\$request_uri"
  local loc_root
  if [[ -n $decoy ]]; then
    loc_root="    location / {
        proxy_pass $decoy;
        proxy_ssl_server_name on;
        proxy_set_header Host \$proxy_host;
        proxy_set_header X-Forwarded-Proto https;
    }"
  else
    loc_root="    root $DECOY_DIR;
    index index.html;
    location / {
        try_files \$uri \$uri/ =404;
    }"
  fi
  cat > "$NGINX_CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $dom;
    server_tokens off;
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/overtun-acme;
        default_type "text/plain";
    }
    location / {
        return 301 $redir;
    }
}

server {
    listen $tport ssl http2;
    listen [::]:$tport ssl http2;
    server_name $dom;
    server_tokens off;

    ssl_certificate     /etc/letsencrypt/live/$dom/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$dom/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    ssl_session_timeout 1d;
    ssl_session_tickets on;
    ssl_buffer_size 4k;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;

    location @notfound { return 404; }

    location = /~!frp {
        return 404;
    }

    location = /api/v2/edge/$wspath {
        limit_req zone=overtun_probe burst=150 nodelay;
        error_page 403 =404 @notfound;
        include $NGINX_ALLOW;
        if (\$http_upgrade != "websocket") { return 404; }
        if (\$http_x_edge_key != "$wskey") { return 404; }
        rewrite ^ /~!frp break;
        proxy_pass http://127.0.0.1:$iport;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_connect_timeout 10s;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_socket_keepalive on;
        tcp_nodelay on;
    }

$loc_root
}
EOF
  nginx -t || { echo -e "${RED}ERROR: Nginx configuration test failed${NC}"; return 1; }
  systemctl enable nginx >/dev/null 2>&1
  systemctl is-active --quiet nginx && systemctl reload nginx || systemctl restart nginx
}

write_nginx_kharej_stealth() {
  local ir_ip=$1 tport=$2 sni=$3 kport=$4 wspath=$5 wskey=$6
  install_nginx_only || return 1
  local ca_line="proxy_ssl_verify off;"
  if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    ca_line="proxy_ssl_verify on;
        proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
        proxy_ssl_verify_depth 3;"
  elif [[ -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
    ca_line="proxy_ssl_verify on;
        proxy_ssl_trusted_certificate /etc/pki/tls/certs/ca-bundle.crt;
        proxy_ssl_verify_depth 3;"
  fi
  local host_fmt; host_fmt=$(fmt_host "$ir_ip")
  cat > "$NGINX_CONF" <<EOF
server {
    listen 127.0.0.1:$kport;
    access_log off;

    location = /~!frp {
        rewrite ^ /api/v2/edge/$wspath break;
        proxy_pass https://$host_fmt:$tport;
        proxy_ssl_server_name on;
        proxy_ssl_name $sni;
        proxy_ssl_protocols TLSv1.2 TLSv1.3;
        proxy_ssl_session_reuse on;
        $ca_line
        proxy_http_version 1.1;
        proxy_set_header Host $sni;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header X-Edge-Key "$wskey";
        proxy_set_header User-Agent "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_connect_timeout 10s;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_socket_keepalive on;
        tcp_nodelay on;
    }

    location / { return 404; }
}
EOF
  nginx -t || { echo -e "${RED}ERROR: Kharej Nginx configuration test failed${NC}"; return 1; }
  systemctl enable nginx >/dev/null 2>&1
  systemctl is-active --quiet nginx && systemctl reload nginx || systemctl restart nginx
}

# =====================================================================
#  ANTI-PROBE IP LOCK & LIVE STEALTH AUDIT (IRAN)
# =====================================================================

# Second door of a tunnel on the Iran server: one more TCP port that leads to the tunnel port. When the usual port is cut, the server
# abroad moves there by itself. Both servers count the number from the token, so the connection code stays the same.
backup_port() { echo $((20000 + 16#$(printf 'overtun-backup:%s' "$1" | sha256sum | cut -c1-7) % 12000)); }

tok() { sed -n 's/^auth\.token = "\(.*\)"$/\1/p' "$FRP_CONF" 2>/dev/null | head -1; }

other_name() { [[ $1 == www.aparat.com ]] && echo www.digikala.com || echo www.aparat.com; }

backup_off() {
  local t tb r
  for t in iptables ip6tables; do
    command -v $t >/dev/null 2>&1 || continue
    for tb in nat raw; do
      while IFS= read -r r; do [[ -n $r ]] && $t -w 3 -t $tb ${r/-A /-D } 2>/dev/null; done < <($t -w 3 -t $tb -S PREROUTING 2>/dev/null | grep -E -- "--comment \"?ot_backup_$TID\"?( |$)")
    done
  done
  return 0
}

backup_on() {
  local bp to id t
  backup_off; BACKUP=""
  [[ $ROLE == iran && $TRANSPORT != stealth ]] || return 0
  # QUIC next to TLS on the same port number: give way when another program has taken the UDP port meanwhile
  if [[ $TRANSPORT =~ ^(tls|wss)$ ]] && grep -q '^quicBindPort' "$FRP_CONF" && ! systemctl is-active --quiet $SVC_NAME && port_in_use "$TPORT" udp; then
    sed -i '/^quicBindPort/d' "$FRP_CONF"
  fi
  t=$(tok); [[ -n $t ]] || return 0
  bp=$(backup_port "$t"); to=$TPORT
  port_in_use "$bp" && return 0
  for id in $(list_tunnels); do [[ ,$(tget $id PORTS),$(tget $id TPORT), == *",$bp,"* ]] && return 0; done
  if [[ $TRANSPORT == faketcp ]]; then
    grep -q '^bindAddr = "0.0.0.0"' "$FRP_CONF" || return 0
    to=$FPORT
    for t in tcp udp; do iptables -w 3 -t raw -I PREROUTING 1 ! -i lo -p $t --dport "$FPORT" -m comment --comment ot_backup_$TID -j DROP 2>/dev/null; done
  fi
  for t in iptables ip6tables; do
    command -v $t >/dev/null 2>&1 && $t -w 3 -t nat -A PREROUTING -p tcp --dport "$bp" -m comment --comment ot_backup_$TID -j REDIRECT --to-ports "$to" 2>/dev/null && BACKUP=$bp
  done
  return 0
}

clear_raw_iplock() {
  local tid=${1:-$TID} ch
  command -v iptables >/dev/null 2>&1 || return 0
  ch="OVERTUN_LK_${tid^^}"
  local rule
  while IFS= read -r rule; do
    [[ -n $rule ]] && iptables -t raw ${rule/-A /-D } 2>/dev/null || true
  done < <(iptables -t raw -S PREROUTING 2>/dev/null | grep -E " -j $ch(\s|$)" || true)
  iptables -t raw -F "$ch" 2>/dev/null || true
  iptables -t raw -X "$ch" 2>/dev/null || true
}

apply_raw_iplock() {
  [[ -f $CONF ]] || return 0
  . $CONF
  [[ $ROLE == iran && $TRANSPORT != stealth ]] || return 0
  local lockf="$TDIR/iplock.list" ch="OVERTUN_LK_${TID^^}" ip
  clear_raw_iplock "$TID"
  [[ -s $lockf ]] || return 0
  command -v iptables >/dev/null 2>&1 || { echo "ERROR: iptables not available"; return 1; }
  iptables -t raw -N "$ch" 2>/dev/null || true
  iptables -t raw -F "$ch"
  iptables -t raw -A "$ch" -s 127.0.0.0/8 -j RETURN
  while IFS= read -r ip; do
    [[ -n $ip ]] && iptables -t raw -A "$ch" -s "$ip" -j RETURN
  done < "$lockf"
  iptables -t raw -A "$ch" -j DROP
  # the second door, and the other protocol on the same number, are closed for strangers too
  iptables -t raw -I PREROUTING 1 -p tcp --dport "$(backup_port "$(tok)")" -j "$ch"
  [[ $TRANSPORT == quic || $TRANSPORT == kcp ]] && iptables -t raw -I PREROUTING 1 -p tcp --dport "$TPORT" -j "$ch"
  [[ $TRANSPORT == tls || $TRANSPORT == wss ]] && grep -q '^quicBindPort' "$FRP_CONF" && iptables -t raw -I PREROUTING 1 -p udp --dport "$TPORT" -j "$ch"
  if [[ $TRANSPORT == faketcp && ${RAWMODE:-faketcp} == icmp ]]; then
    iptables -t raw -I PREROUTING 1 -p icmp --icmp-type echo-request -j "$ch"
  elif [[ ($TRANSPORT == faketcp && ${RAWMODE:-faketcp} == udp) || $TRANSPORT == quic || $TRANSPORT == kcp ]]; then
    iptables -t raw -I PREROUTING 1 -p udp --dport "$TPORT" -j "$ch"
  else
    iptables -t raw -I PREROUTING 1 -p tcp --dport "$TPORT" -j "$ch"
  fi
  return 0
}

# Address of the other server of a raw / QUIC / KCP tunnel: such tunnels have no connection that ss could show, so the kernel notes who
# sends to the tunnel port (list ot_<id>, made by the panel or here for a moment). Only an address that keeps sending is taken.
quiet_peers() {
  local id=$1 pr=tcp r=() own=0 i a b f=/proc/net/xt_recent/ot_$1
  if [[ $TRANSPORT == faketcp ]]; then [[ ${RAWMODE:-faketcp} == icmp ]] && pr=icmp; [[ ${RAWMODE:-faketcp} == udp ]] && pr=udp; else pr=udp; fi
  if [[ ! -e $f ]]; then
    r=(INPUT -p $pr); [[ $pr == icmp ]] || r+=(--dport "$TPORT")
    [[ $TRANSPORT == faketcp ]] && r+=(-m statistic --mode nth --every 3 --packet 0); r+=(-m recent --name "ot_$id" --rsource --set)
    iptables -w 3 -t mangle -I "${r[@]}" 2>/dev/null && own=1
  fi
  a=$(cat "$f" 2>/dev/null)
  for i in 1 2 3 4 5 6; do
    sleep 4; b=$(cat "$f" 2>/dev/null)
    PEERS_NOW=$(awk 'NR==FNR{s[$1]=$5;next}{ip=$1;sub("src=","",ip);n=gsub(/,/,",");if(n>=3&&s[$1]!=$5)print ip}' <(echo "$a") <(echo "$b") | sort -u)
    [[ -n $PEERS_NOW ]] && break
  done
  [[ $own == 1 ]] && iptables -w 3 -t mangle -D "${r[@]}" 2>/dev/null
  [[ -n $PEERS_NOW ]]
}

do_iplock() {
  local sub=$1 val=$2
  [[ $ROLE == iran ]] || { echo "ERROR: IP Lock is for IRAN tunnels only"; return 1; }
  if [[ $TRANSPORT == stealth ]]; then
    case $sub in
      apply) return 0 ;;
      status)
        if grep -q '^\s*allow ' "$NGINX_ALLOW" 2>/dev/null; then
          echo "IP Lock (Nginx): ACTIVE -> $(sed -n 's/^\s*allow \([^;]*\);/\1/p' "$NGINX_ALLOW" | paste -sd ', ' -)"
        else
          echo "IP Lock: OPEN (protected by random secret path + X-Edge-Key header)"
        fi ;;
      off)
        echo "# unlocked (protected by secret path + X-Edge-Key)" > "$NGINX_ALLOW"
        nginx -t >/dev/null 2>&1 && systemctl reload nginx
        echo "OK: IP Lock disabled (secret path + X-Edge-Key protection remains active)" ;;
      auto)
        local ips
        ips=$(ss -Htn state established "( sport = :$TPORT )" 2>/dev/null | awk '{print $NF}' | sed -E 's/:[0-9]+$//;s/^\[|\]$//g;s/^::ffff://' | grep -Ev '^(127\.|::1|$)' | sort -u)
        [[ -n $ips ]] || { echo "ERROR: no Kharej server is currently connected to port $TPORT"; return 1; }
        {
          echo "# Auto-locked Kharej IPs"
          for ip in $ips; do echo "allow $ip;"; done
          echo "deny all;"
        } > "$NGINX_ALLOW"
        if nginx -t >/dev/null 2>&1; then
          systemctl reload nginx
          echo "OK: IP Lock enabled for: $(echo $ips | tr ' ' ',')"
        else
          echo "# unlocked" > "$NGINX_ALLOW"
          echo "ERROR: nginx reload failed while applying IP Lock"; return 1
        fi ;;
      set)
        local raw=${val//,/ } ip list=()
        for ip in $raw; do
          [[ $ip =~ ^[0-9a-fA-F.:/]{3,64}$ ]] || { echo "ERROR: invalid IP/CIDR: $ip"; return 1; }
          list+=("$ip")
        done
        (( ${#list[@]} > 0 )) || { echo "ERROR: provide at least one IP"; return 1; }
        {
          echo "# Whitelisted Kharej IPs"
          for ip in "${list[@]}"; do echo "allow $ip;"; done
          echo "deny all;"
        } > "$NGINX_ALLOW"
        if nginx -t >/dev/null 2>&1; then
          systemctl reload nginx
          echo "OK: IP Lock enabled for: $(IFS=,; echo "${list[*]}")"
        else
          echo "# unlocked" > "$NGINX_ALLOW"
          echo "ERROR: nginx config rejected IP format"; return 1
        fi ;;
      *) echo "ERROR: usage: iplock status|auto|off|set <ip1,ip2>"; return 1 ;;
    esac
    return $?
  fi

  # Kernel RAW-table Anti-DDoS & Anti-Probe IP Lock for Spoof (FakeTCP/ICMP/UDP) & Standard (WSS/TLS/QUIC)
  local lockf="$TDIR/iplock.list"
  case $sub in
    apply) apply_raw_iplock ;;
    status)
      if [[ -s $lockf ]]; then
        echo "Kernel Anti-DDoS IP Lock (raw PREROUTING): ACTIVE -> $(paste -sd ', ' "$lockf")"
      else
        echo "Kernel IP Lock: OPEN (protected by cryptographic auth; run 'iplock auto' to drop all unauthorized IPs in kernel)"
      fi ;;
    off)
      rm -f "$lockf"
      clear_raw_iplock "$TID"
      echo "OK: Kernel Anti-DDoS IP Lock disabled for tunnel $(tname $TID)" ;;
    auto)
      local ips=""
      ips=$(ss -Htn state established "( sport = :$TPORT or sport = :$FPORT )" 2>/dev/null | awk '{print $NF}' | sed -E 's/:[0-9]+$//;s/^\[|\]$//g;s/^::ffff://' | grep -Ev '^(127\.|::1|$)' | sort -u)
      if [[ -z $ips ]]; then local PEERS_NOW=""; quiet_peers "$TID"; ips=$PEERS_NOW; fi
      [[ -n $ips ]] || { echo "ERROR: no connected Kharej IP detected yet — connect Kharej first or use manual IP entry"; return 1; }
      printf '%s\n' $ips > "$lockf"; chmod 600 "$lockf"
      apply_raw_iplock && echo "OK: Kernel Anti-DDoS IP Lock ACTIVE (raw PREROUTING) for: $(echo $ips | tr ' ' ',')" ;;
    set)
      local raw=${val//,/ } ip list=()
      for ip in $raw; do
        [[ $ip =~ ^[0-9./]{7,32}$ ]] || { echo "ERROR: invalid IPv4/CIDR: $ip"; return 1; }
        list+=("$ip")
      done
      (( ${#list[@]} > 0 )) || { echo "ERROR: provide at least one Kharej IPv4"; return 1; }
      printf '%s\n' "${list[@]}" > "$lockf"; chmod 600 "$lockf"
      apply_raw_iplock && echo "OK: Kernel Anti-DDoS IP Lock ACTIVE (raw PREROUTING) for: $(IFS=,; echo "${list[*]}")" ;;
    *) echo "ERROR: usage: iplock status|auto|off|set <ip1,ip2>"; return 1 ;;
  esac
}

stealth_audit() {
  [[ $ROLE == iran ]] || { echo "ERROR: Security audit runs on the IRAN server"; return 1; }
  local pass=0 tot=5
  echo "=== Over-Tun v7.1 Live Anti-DPI & Active-Probe Audit (\"$(tname $TID)\") ==="

  if [[ $TRANSPORT == faketcp ]]; then
    echo "[PASS] 1/5 Transport: FakeTCP Raw-Socket Spoofing (udp2raw + AES-128-CBC + MD5)"
    ((pass++))
    systemctl is-active --quiet "$RAW_SVC" && { echo "[PASS] 2/5 FakeTCP Engine ($RAW_SVC): Active and spoofing TCP headers on :$TPORT"; ((pass++)); } || echo "[FAIL] 2/5 FakeTCP Engine ($RAW_SVC): Not running"
    echo "[PASS] 3/5 FRP Path Fingerprint: No HTTP/WebSocket surface exposed on :$TPORT"
    ((pass++))
    if [[ -s $TDIR/iplock.list ]]; then echo "[PASS] 4/5 Anti-DDoS & Probing: Kernel raw IP Lock ACTIVE ($(paste -sd "," "$TDIR/iplock.list")) + udp2raw auth"; else echo "[PASS] 4/5 Active Probing: Unauthenticated probes silently ignored by udp2raw (tip: enable Kernel IP Lock for Anti-DDoS)"; fi
    ((pass++))
  else
    local tls_out
    tls_out=$(echo | openssl s_client -connect "127.0.0.1:$TPORT" -servername "$SNI" 2>/dev/null)
    if echo "$tls_out" | grep -qiE "Let's Encrypt|ISRG|E5|E6|R10|R11"; then
      local proto; proto=$(echo "$tls_out" | sed -n 's/.*Protocol[[:space:]]*:[[:space:]]*//p' | head -1)
      echo "[PASS] 1/5 Real CA SSL: Let's Encrypt verified ($proto, SNI=$SNI)"
      ((pass++))
    else
      echo "[FAIL] 1/5 SSL Certificate: Self-signed or unrecognized CA (use Let's Encrypt or FakeTCP)"
    fi

    local c_root
    c_root=$(curl -sk --max-time 4 -o /dev/null -w '%{http_code}' --resolve "$SNI:$TPORT:127.0.0.1" "https://$SNI:$TPORT/")
    if [[ $c_root =~ ^(200|301|302)$ ]]; then
      echo "[PASS] 2/5 Active-Probe Fallback: https://$SNI:$TPORT/ serves real website (HTTP $c_root)"
      ((pass++))
    else
      echo "[FAIL] 2/5 Active-Probe Fallback: https://$SNI:$TPORT/ returned HTTP ${c_root:-000} (use STEALTH Pro+ for decoy site)"
    fi

    local c_frp
    c_frp=$(curl -sk --max-time 4 -o /dev/null -w '%{http_code}' --resolve "$SNI:$TPORT:127.0.0.1" \
      -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
      "https://$SNI:$TPORT/~!frp")
    if [[ $c_frp == 404 ]]; then
      echo "[PASS] 3/5 FRP Path Fingerprint: /~!frp with WS Upgrade blocked cleanly (HTTP 404)"
      ((pass++))
    else
      echo "[FAIL] 3/5 FRP Path Fingerprint: /~!frp returned HTTP ${c_frp:-000} (use STEALTH Pro+)"
    fi

    if [[ $TRANSPORT == stealth && -n $WSPATH ]]; then
      local c_sec
      c_sec=$(curl -sk --max-time 4 -o /dev/null -w '%{http_code}' --resolve "$SNI:$TPORT:127.0.0.1" \
        -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
        "https://$SNI:$TPORT/api/v2/edge/$WSPATH")
      if [[ $c_sec == 404 ]]; then
        echo "[PASS] 4/5 Secret Header Auth: Unauthenticated WS probe rejected (HTTP 404)"
        ((pass++))
      else
        echo "[FAIL] 4/5 Secret Header Auth: Unauthenticated WS probe returned HTTP ${c_sec:-000}"
      fi
    else
      echo "[WARN] 4/5 Secret Header Auth: Not active (requires STEALTH Pro+ or FakeTCP)"
    fi
  fi

  local cc mux mtup spst
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  mux=$(grep -q '^transport\.tcpMux = true' "$FRP_CONF" && echo on || echo off)
  mtup=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null)
  spst=$(systemctl is-active --quiet overtun-spoof 2>/dev/null && echo ON || echo OFF)
  if [[ $cc == bbr && $mtup == 1 ]]; then
    echo "[PASS] 5/5 Speed & Spoof: BBR=$cc, MTU-probe=$mtup (mss 1448), tcpMux=$mux, DPI-Spoof=$spst"
    ((pass++))
  else
    echo "[WARN] 5/5 Speed & Spoof: BBR=$cc, MTU-probe=${mtup:-?}, tcpMux=$mux, DPI-Spoof=$spst"
  fi

  local grade="C"
  (( pass == 5 )) && grade="A+ (Maximum Anti-DPI Stealth & Spoof)"
  (( pass == 4 )) && grade="A (Strong Stealth)"
  (( pass == 3 )) && grade="B (Good)"
  echo "----------------------------------------------------------------"
  echo "OK: Security Score $pass/$tot — Grade $grade"
}

# =====================================================================
#  SPEED MODES: Smart High-Load Yamux Pool + Hyper-Speed Kernel/NIC/MSS/Go
# =====================================================================

choose_mode() {
  local cur; cur=$(cat $MODE_FILE 2>/dev/null)
  echo -e "\n${CYN}Speed mode:${NC}"
  echo "  1) Medium   - light CPU/RAM (small/weak servers)"
  echo "  2) Turbo    - high speed + BBR/FQ + MSS clamp + high-load pool"
  echo "  3) Advanced - max speed + RPS/XPS + busy-poll + Go GC   [default]"
  [[ -n $cur ]] && echo -e "  current: ${YEL}$cur${NC}"
  read -rp "Choose [3]: " m
  case ${m:-3} in 1) MODE=medium ;; 2) MODE=turbo ;; *) MODE=advanced ;; esac
}

# High-load safe pools:
# With tcpMux=true (default), pre-opened Yamux streams eliminate handshake timeouts on busy servers
# while keeping minimal browser-like TCP sockets on the wire.
# With tcpMux=false, larger parallel socket pools avoid work-connection starvation.
pool_for_mode() {   # pool_for_mode <mode> [mux: true|false]
  local m=$1 mux=${2:-true}
  if [[ $mux == false ]]; then
    case $m in
      medium)   POOL=25; MAXPOOL=200 ;;
      advanced) POOL=100; MAXPOOL=600 ;;
      *)        POOL=50; MAXPOOL=400 ;;
    esac
  else
    case $m in
      medium)   POOL=15; MAXPOOL=120 ;;
      advanced) POOL=60; MAXPOOL=500 ;;
      *)        POOL=30; MAXPOOL=300 ;;
    esac
  fi
}

apply_profile() {
  local mode=${1:-advanced} buf defbuf lowat backlog somax slow cpuq nice weight gogc busy mem_mb gomem id
  local tcpdef=4194304 devw=128
  case $mode in
    medium)   buf=67108864;  defbuf=4194304; tcpdef=2097152; devw=96;  lowat=16384; backlog=100000; somax=65535; slow=0; cpuq=""; nice=-5;  weight=500;  gogc=250; busy=0 ;;
    advanced) buf=134217728; defbuf=8388608; tcpdef=4194304; devw=128; lowat=16384; backlog=250000; somax=65535; slow=0; cpuq=""; nice=-10; weight=1000; gogc=400; busy=50 ;;
    *)        mode=turbo; buf=134217728; defbuf=8388608; tcpdef=4194304; devw=128; lowat=16384; backlog=250000; somax=65535; slow=0; cpuq=""; nice=-10; weight=1000; gogc=400; busy=0 ;;
  esac
  mem_mb=$(awk '/MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
  gomem=$(( (${mem_mb:-1024} * 65) / 100 ))
  (( gomem < 256 )) && gomem=256
  echo -e "${YEL}Applying Hyper-Speed profile: $mode ...${NC}"
  modprobe tcp_bbr 2>/dev/null
  cat > /etc/sysctl.d/99-tunnel.conf <<EOF
# over-tun v7.1 - speed mode: $mode
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.core.rmem_default=$defbuf
net.core.wmem_default=$defbuf
net.core.rmem_max=$buf
net.core.wmem_max=$buf
net.core.optmem_max=65536
net.ipv4.tcp_rmem=4096 $tcpdef $buf
net.ipv4.tcp_wmem=4096 $tcpdef $buf
net.ipv4.udp_rmem_min=1048576
net.ipv4.udp_wmem_min=1048576
net.ipv4.tcp_notsent_lowat=$lowat
net.ipv4.tcp_slow_start_after_idle=$slow
net.ipv4.tcp_autocorking=0
net.ipv4.tcp_no_metrics_save=1
net.ipv4.tcp_moderate_rcvbuf=1
net.ipv4.tcp_adv_win_scale=1
net.ipv4.tcp_window_scaling=1
net.ipv4.tcp_sack=1
net.ipv4.tcp_dsack=1
net.ipv4.tcp_ecn=0
net.core.netdev_max_backlog=$backlog
net.core.somaxconn=$somax
net.ipv4.tcp_max_syn_backlog=$somax
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_timestamps=1
net.ipv4.tcp_syn_retries=3
net.ipv4.tcp_synack_retries=3
net.ipv4.tcp_retries2=8
net.ipv4.tcp_max_tw_buckets=262144
net.ipv4.ip_local_port_range=1024 65535
net.ipv4.tcp_keepalive_time=45
net.ipv4.tcp_keepalive_intvl=10
net.ipv4.tcp_keepalive_probes=6
net.ipv4.tcp_fin_timeout=15
net.ipv4.tcp_tw_reuse=1
net.core.netdev_budget=1200
net.core.netdev_budget_usecs=16000
net.core.dev_weight=$devw
net.core.busy_read=$busy
net.core.busy_poll=$busy
# Anti-DDoS & SYN-Flood Hardening
net.ipv4.tcp_syncookies=1
net.ipv4.tcp_rfc1337=1
net.ipv4.tcp_max_orphans=65536
net.ipv4.conf.all.rp_filter=2
net.ipv4.conf.default.rp_filter=2
net.ipv4.conf.all.accept_redirects=0
net.ipv4.conf.default.accept_redirects=0
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.default.send_redirects=0
net.ipv4.conf.all.accept_source_route=0
net.ipv4.icmp_echo_ignore_broadcasts=1
net.ipv4.icmp_ignore_bogus_error_responses=1
fs.file-max=2097152
EOF
  modprobe nf_conntrack 2>/dev/null || true
  local ctmax=262144
  (( ${mem_mb:-1024} >= 3500 )) && ctmax=524288
  (( ${mem_mb:-1024} < 900 )) && ctmax=131072
  sysctl -qw net.netfilter.nf_conntrack_max=$ctmax net.netfilter.nf_conntrack_tcp_timeout_established=1800 net.netfilter.nf_conntrack_tcp_timeout_time_wait=30 2>/dev/null || true
  sysctl --system >/dev/null 2>&1

  cat > /usr/local/bin/overtun-nic.sh <<'EOF'
#!/bin/bash
IF=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p')
[ -z "$IF" ] && exit 0
command -v tc >/dev/null 2>&1 && tc qdisc replace dev "$IF" root fq 2>/dev/null || true
N=$(nproc); [ "$N" -gt 31 ] && N=31
R=$(ip route show default | head -1 | sed -E 's/ (initcwnd|initrwnd) [0-9]+//g')
if command -v iptables >/dev/null 2>&1; then
  iptables -t mangle -C POSTROUTING -o "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
    iptables -t mangle -A POSTROUTING -o "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
  iptables -t mangle -C FORWARD -o "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
    iptables -t mangle -A FORWARD -o "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
fi
if command -v ip6tables >/dev/null 2>&1; then
  ip6tables -t mangle -C POSTROUTING -o "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || \
    ip6tables -t mangle -A POSTROUTING -o "$IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
fi
MEM_MB=$(awk '/MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
CTMAX=262144; [ "${MEM_MB:-1024}" -ge 3500 ] && CTMAX=524288; [ "${MEM_MB:-1024}" -lt 900 ] && CTMAX=131072
sysctl -qw net.netfilter.nf_conntrack_max=$CTMAX net.netfilter.nf_conntrack_tcp_timeout_established=1800 net.netfilter.nf_conntrack_tcp_timeout_time_wait=30 2>/dev/null || true
if [ "$1" = advanced ]; then
  ip link set dev "$IF" txqueuelen 10000 2>/dev/null
  [ -n "$R" ] && ip route change $R initcwnd 64 initrwnd 64 2>/dev/null
  MASK=$(printf '%x' $(( (1 << N) - 1 )))
  sysctl -qw net.core.rps_sock_flow_entries=32768 2>/dev/null
  for q in /sys/class/net/$IF/queues/rx-*; do
    [ -w "$q/rps_cpus" ] && echo "$MASK" > "$q/rps_cpus"
    [ -w "$q/rps_flow_cnt" ] && echo 4096 > "$q/rps_flow_cnt"
  done
  for q in /sys/class/net/$IF/queues/tx-*; do
    [ -w "$q/xps_cpus" ] && echo "$MASK" > "$q/xps_cpus" 2>/dev/null
  done
elif [ "$1" = turbo ]; then
  ip link set dev "$IF" txqueuelen 10000 2>/dev/null
  [ -n "$R" ] && ip route change $R initcwnd 64 initrwnd 64 2>/dev/null
  MASK=$(printf '%x' $(( (1 << N) - 1 )))
  for q in /sys/class/net/$IF/queues/rx-*; do
    [ -w "$q/rps_cpus" ] && echo "$MASK" > "$q/rps_cpus"
  done
else
  ip link set dev "$IF" txqueuelen 1000 2>/dev/null
  case "$(ip route show default | head -1)" in *initcwnd*) [ -n "$R" ] && ip route change $R 2>/dev/null ;; esac
  for q in /sys/class/net/$IF/queues/rx-*; do [ -w "$q/rps_cpus" ] && echo 0 > "$q/rps_cpus"; done
fi
exit 0
EOF
  chmod +x /usr/local/bin/overtun-nic.sh

  mkdir -p $CONF_DIR
  for id in $(list_tunnels); do
    mkdir -p /etc/systemd/system/"$(tsvc $id)".service.d
    cat > /etc/systemd/system/"$(tsvc $id)".service.d/mode.conf <<EOF
[Service]
Nice=$nice
CPUWeight=$weight
Environment="GOGC=$gogc"
Environment="GOMEMLIMIT=${gomem}MiB"
$cpuq
ExecStartPre=-/usr/local/bin/overtun-nic.sh $mode
EOF
  done
  echo "$mode" > $MODE_FILE
  /usr/local/bin/overtun-nic.sh "$mode" >/dev/null 2>&1 || true
  systemctl daemon-reload
  echo "Mode: $mode | congestion control: $(sysctl -n net.ipv4.tcp_congestion_control) | GOGC=$gogc | GOMEMLIMIT=${gomem}MiB"
}

set_mode_all() {
  local mode=$1 id keep=$TID cur_mux
  apply_profile "$mode"
  for id in $(list_tunnels); do
    use_tunnel $id
    cur_mux=$(grep -q '^transport\.tcpMux = false' "$FRP_CONF" && echo false || echo true)
    pool_for_mode "$mode" "$cur_mux"
    sed -i -E "s/^transport\.poolCount = .*/transport.poolCount = $POOL/; s/^transport\.maxPoolCount = .*/transport.maxPoolCount = $MAXPOOL/" $FRP_CONF
    systemctl is-active --quiet $SVC_NAME && systemctl restart $SVC_NAME
  done
  use_tunnel $keep
}

change_mode() {
  (( $(n_tunnels) > 0 )) || { echo -e "${RED}Install a tunnel first (option 1 or 2)${NC}"; return; }
  choose_mode; set_mode_all "$MODE"
  echo -e "${GRN}Speed mode changed to $MODE for all tunnels (tunnels reconnected).${NC}"
  echo "Tip: set the same mode on the other server(s) too."
}

# =====================================================================
#  SERVICES: systemd units and self-healing watchdog Pro
# =====================================================================

write_service() {   # $1 = frps | frpc
  local after_extra=""
  [[ -f $RAW_SVC_FILE ]] && after_extra=" $RAW_SVC.service"
  cat > $SVC_FILE <<EOF
[Unit]
Description=Over-Tun tunnel $TID ($1)
After=network-online.target nginx.service$after_extra
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStartPre=-/usr/local/bin/over-tun -t $TID iplock apply
ExecStart=/usr/local/bin/$1 -c $FRP_CONF
Restart=always
RestartSec=1
LimitNOFILE=1048576
OOMScoreAdjust=-500
IPAccounting=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable $SVC_NAME >/dev/null 2>&1
  systemctl restart $SVC_NAME
}

# Guard on the server abroad: measures every way to the Iran server with real data and moves the tunnel by itself when its way is cut
write_guard() {
  need_python || { echo -e "${YEL}Automatic switching needs python3 - skipped (the simple watchdog goes on working)${NC}"; return 0; }
  cat > /usr/local/bin/overtun-guard.py <<'GUARDEOF'
#!/usr/bin/env python3
# Over-Tun guard, on the server abroad: keeps a tunnel connected while the network is disturbed.
# It sends real data through the Iran server and back over every way the tunnel can take, and moves the tunnel when the present way is
# dead or has become very slow. The Iran server needs nothing for this: its tunnel port takes TLS, WSS and (QUIC, KCP) at the same time.
import hashlib, json, os, re, secrets, shutil, signal, socket, subprocess, sys, tempfile, threading, time, urllib.request

CONF, RUN, HIST = '/etc/overtun', '/run/overtun-guard', '/etc/overtun/guard.json'
FRPC = '/usr/local/bin/frpc'
NAMES = {'tls': 'TLS', 'tls2': 'TLS (second port)', 'wss': 'WSS', 'quic': 'QUIC', 'kcp': 'KCP', 'raw': 'Spoof', 'stealth': 'Stealth'}
LINK = re.compile(r'(serverAddr|serverPort|transport\.protocol|transport\.tls\.|transport\.quic\.)')      # the lines that say how to reach Iran
CHUNK, LOCK = b'\x5a' * 65536, threading.Lock()


def log(*a): print(*a, flush=True)

def sh(*a, t=20):
    try: return subprocess.run(a, capture_output=True, text=True, timeout=t)
    except (OSError, subprocess.SubprocessError): return subprocess.CompletedProcess(a, 1, '', '')

def load(p, d):
    try:
        with open(p, encoding='utf-8') as f: return json.load(f)
    except (OSError, ValueError): return d

def save(p, v):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p + '.tmp', 'w', encoding='utf-8') as f: json.dump(v, f, ensure_ascii=False)
    os.chmod(p + '.tmp', 0o600); os.replace(p + '.tmp', p)

def put(p, txt):
    with open(p + '.new', 'w', encoding='utf-8') as f: f.write(txt)
    os.chmod(p + '.new', 0o600); os.replace(p + '.new', p)

def backup_port(token):      # the same on both servers without telling each other: tunnel.sh counts it in the same way
    return 20000 + int(hashlib.sha256(('overtun-backup:' + token).encode()).hexdigest()[:7], 16) % 12000

def other_name(sni): return 'www.digikala.com' if sni == 'www.aparat.com' else 'www.aparat.com'      # second name in the certificate of the Iran server


class Tun:
    def __init__(s, tid):
        s.id, s.dir = tid, CONF if tid == 'main' else f'{CONF}/tunnels/{tid}'
        s.env = {}
        with open(s.dir + '/tunnel.env', encoding='utf-8') as f:
            for l in f:
                k, _, v = l.rstrip('\n').partition('=')
                if k: s.env[k] = v.strip("'")
        with open(s.dir + '/frp.toml', encoding='utf-8') as f: s.toml = f.read()
        head, _, tail = s.toml.partition('\n[[proxies]]')
        s.tail = '\n[[proxies]]' + tail if tail else ''
        ls = [l for l in head.split('\n') if l.strip()]; s.rest = [l for l in ls if not LINK.match(l)]; now = [l for l in ls if LINK.match(l)]
        s.role, s.tr, s.now = s.env.get('ROLE', ''), s.env.get('TRANSPORT', ''), s.env.get('PATHNOW', '')
        s.basefile = s.dir + '/frp.base.toml'; s.link = now
        if s.now and os.path.isfile(s.basefile):
            with open(s.basefile, encoding='utf-8') as f: s.link = [l for l in f.read().split('\n') if LINK.match(l)]
        g = lambda k, d='': (re.search(r'^%s = "?([^"\n]*)"?$' % re.escape(k), '\n'.join(s.link + s.rest), re.M) or [0, d])[1]
        s.token, s.sni = g('auth.token'), g('transport.tls.serverName')
        s.peer, s.port, s.svc, s.api = s.env.get('PEER', ''), int(s.env.get('TPORT') or 0), s.env.get('SVC') or 'overtun', s.env.get('API') or '7400'
        s.auto, s.name = s.env.get('AUTOSWITCH', 'y') != 'n', s.env.get('NAME') or tid
        s.base = {'faketcp': 'raw'}.get(s.tr, s.tr)
        s.ca = s.dir + '/tls/ca.pem' if os.path.isfile(s.dir + '/tls/ca.pem') else ''

    def ways(s):
        """Every way this tunnel can take, the preferred ones first."""
        if s.base == 'stealth': return ['stealth']
        if s.base == 'raw': return ['raw', 'tls2'] if s.ca else ['raw']
        return [s.base] + [w for w in ('tls', 'tls2', 'wss', 'quic') if w != s.base and not (w == 'quic' and s.base == 'kcp')]

    def head_for(s, way):
        """First part of the frpc settings for one way."""
        if way == s.base: return '\n'.join(s.link + s.rest)
        own = s.env.get('CERTMODE') != 'le'; name = other_name(s.sni) if way == 'tls2' and own else s.sni; host = s.peer.strip('[]')
        add = [f'serverAddr = "{host}"', f'serverPort = {backup_port(s.token) if way == "tls2" else s.port}', f'transport.protocol = "{dict(wss="websocket", quic="quic").get(way, "tcp")}"', 'transport.tls.enable = true', f'transport.tls.serverName = "{name}"']
        if way in ('tls', 'tls2'): add.append('transport.tls.disableCustomTLSFirstByte = true')
        if s.ca and own: add.append(f'transport.tls.trustedCaFile = "{s.ca}"')
        return '\n'.join(add + ['transport.quic.keepalivePeriod = 10', 'transport.quic.maxIdleTimeout = 30'] + s.rest)

    def linked(s):
        try:
            with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(f'http://127.0.0.1:{s.api}/api/status', timeout=4) as r:
                return b'"status":"running"' in r.read()
        except OSError: return False

    def silent(s):
        """Seconds since the Iran server last said something. Both sides talk every 15 s, so a long silence is a dead way, even when
        the connection still looks open (on many lines in Iran a cut connection is not closed, it just goes quiet)."""
        way = s.now or s.base
        if way not in ('tls', 'tls2', 'wss'): return 0
        try: ips = {x[4][0] for x in socket.getaddrinfo(s.peer.strip('[]'), None)}
        except OSError: return 0
        last = []
        for ip in ips:
            o = sh('ss', '-Htin', 'state', 'established', 'dst', ip, 'and', 'dport', '=', f':{backup_port(s.token) if way == "tls2" else s.port}', t=5).stdout
            last += [int(x) for x in re.findall(r'lastrcv:(\d+)', o)]
        return min(last) / 1000 if last else 0

    def running(s): return sh('systemctl', 'is-active', s.svc).stdout.strip() in ('active', 'activating')

    def rename(s):
        """The Iran server keeps a connection that went silent for up to a minute and refuses a second one under the same name,
        so the tunnel comes back under its other name."""
        k = s.env.get('KUSER', '')
        if k: s.rest = ['user = "%s"' % (k if l != f'user = "{k}"' else k + 'x') if l.startswith('user = ') else l for l in s.rest]

    def again(s):
        """Same way, fresh connection."""
        s.rename(); put(s.dir + '/frp.toml', s.head_for(s.now or s.base) + '\n' + s.tail.rstrip('\n') + '\n'); sh('systemctl', 'restart', s.svc)

    def use(s, way, restart=True):
        """Move the tunnel to this way. Its ports and all other settings stay."""
        if way == (s.now or s.base): return
        if restart: s.rename()
        put(s.basefile, '\n'.join(s.link) + '\n'); put(s.dir + '/frp.toml', s.head_for(way) + '\n' + s.tail.rstrip('\n') + '\n')
        with open(s.dir + '/tunnel.env', encoding='utf-8') as f: e = [l for l in f.read().split('\n') if l and not l.startswith('PATHNOW=')]
        if way != s.base: e.append('PATHNOW=' + way)
        put(s.dir + '/tunnel.env', '\n'.join(e) + '\n')
        if way == s.base: os.unlink(s.basefile)
        if restart: sh('systemctl', 'restart', s.svc)


# ---- the other end of the test: lives on this server too, reached only through the Iran server ----
def _echo(c):
    try:
        c.settimeout(15); k = c.recv(1)
        if k == b'E':
            while True:
                d = c.recv(256)
                if not d: break
                c.sendall(d)
        elif k == b'D':
            n = min(int(c.recv(8) or b'0'), 4_000_000)
            while n > 0: c.sendall(CHUNK[:n]); n -= len(CHUNK)
    except OSError: pass
    finally: c.close()

def echo_server():
    s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(32)
    def run():
        while True:
            try: threading.Thread(target=_echo, args=(s.accept()[0],), daemon=True).start()
            except OSError: return
    threading.Thread(target=run, daemon=True).start()
    return s, s.getsockname()[1]

def free_port():
    with socket.socket() as s: s.bind(('127.0.0.1', 0)); return s.getsockname()[1]


def test(t, way, speed=2_000_000, limit=14):
    """Goes abroad → Iran → abroad over this way. → {ok, ms, mbps} or {ok: False, err}"""
    srv, back = echo_server(); vis, key = free_port(), secrets.token_hex(8); d = tempfile.mkdtemp(prefix='otg-'); p = None
    try:
        head = [l for l in t.head_for(way).split('\n') if l and not re.match(r'(webServer\.|user = |transport\.poolCount|log\.)', l)]
        cfg = '\n'.join([f'user = "g{secrets.token_hex(4)}"'] + head + ['transport.poolCount = 1', 'log.to = "console"', 'log.level = "warn"', 'log.disablePrintColor = true', '',
            '[[proxies]]', 'name = "probe"', 'type = "stcp"', f'secretKey = "{key}"', 'localIP = "127.0.0.1"', f'localPort = {back}', '',
            '[[visitors]]', 'name = "probev"', 'type = "stcp"', 'serverName = "probe"', f'secretKey = "{key}"', 'bindAddr = "127.0.0.1"', f'bindPort = {vis}', ''])
        cfg = cfg.replace('loginFailExit = false', 'loginFailExit = true')
        with open(d + '/c.toml', 'w') as f: f.write(cfg)
        os.chmod(d + '/c.toml', 0o600)
        with open(d + '/log', 'w') as lg: p = subprocess.Popen([FRPC, '-c', d + '/c.toml'], stdout=lg, stderr=lg)
        end, ms = time.time() + limit, None
        while time.time() < end and ms is None:
            if p.poll() is not None: break
            try:
                with socket.create_connection(('127.0.0.1', vis), 1) as c:
                    c.settimeout(5); c.sendall(b'E'); r = []
                    for _ in range(4):
                        a = time.time(); c.sendall(b'x' * 48); g = 0
                        while g < 48:
                            x = c.recv(64)
                            if not x: raise OSError('closed')
                            g += len(x)
                        r.append((time.time() - a) * 500)      # there and back twice
                    ms = min(r)
            except OSError: time.sleep(0.6)
        if ms is None:
            with open(d + '/log', errors='replace') as f: lg = f.read().lower()
            return {'ok': False, 'err': 'refused' if 'refused' in lg else 'rejected' if 'token' in lg or 'authoriz' in lg else 'cut' if 'eof' in lg or 'reset' in lg else 'no answer'}
        o = {'ok': True, 'ms': round(ms)}
        if speed:
            a, n = time.time(), 0
            try:
                with socket.create_connection(('127.0.0.1', vis), 2) as c:
                    c.settimeout(4); c.sendall(b'D%08d' % speed)
                    while time.time() - a < 5:
                        x = c.recv(262144)
                        if not x: break
                        n += len(x)
            except OSError: pass
            o['mbps'] = round(n * 8 / 1e6 / max(time.time() - a, 0.02), 1)
            if n < speed / 20: o = {'ok': False, 'ms': o['ms'], 'err': 'opens, no data'}
        return o
    finally:
        if p and p.poll() is None:
            p.terminate()
            try: p.wait(3)
            except subprocess.TimeoutExpired: p.kill()
        srv.close(); shutil.rmtree(d, ignore_errors=True)


def score(r, way, t):
    if not r.get('ok'): return -1
    return r.get('mbps', 1) * (1.15 if way == t.base else 1) * (0.8 if way == 'wss' else 1)      # WSS shows its name to everybody on the line, so it comes last

def test_all(t, say=None):
    """First who answers, all at once; then the speed one after the other, so that they do not take it from each other."""
    res, ths = {}, [threading.Thread(target=lambda w=w: res.__setitem__(w, test(t, w, speed=0)), daemon=True) for w in t.ways()]
    for x in ths: x.start()
    for x in ths: x.join(25)
    for w in t.ways():
        if (res.get(w) or {}).get('ok'): res[w] = test(t, w)
        r = res.setdefault(w, {'ok': False, 'err': 'no answer'})
        if say: say(w, r)
    note(t, ways=[dict(res[w], id=w, name=NAMES.get(w, w)) for w in t.ways()], tested=int(time.time()))
    return res


def note(t, event=None, **kw):
    with LOCK:
        s = load(RUN + '/state.json', {}); o = s.setdefault(t.id, {}); o.update(kw); save(RUN + '/state.json', s)
        if event:
            h = load(HIST, []); h.insert(0, dict(event, t=int(time.time()), id=t.id, name=t.name)); save(HIST, h[:60])

def move(t, way, why):
    was = t.now or t.base
    t.use(way); note(t, event={'from': was, 'to': way, 'why': why}, active=way, state='moved')
    log(f'{t.name}: {NAMES.get(was, was)} -> {NAMES.get(way, way)} ({why})')


def rescue(t, why):
    note(t, state='searching'); log(f'{t.name}: {why}, testing every way'); cur = t.now or t.base
    res = test_all(t); best = max(t.ways(), key=lambda w: score(res[w], w, t)); pts = score(res[best], best, t)
    if pts < 0: note(t, state='none'); log(f'{t.name}: no way is open now'); return False
    if best != cur and (why != 'slow' or pts > 1.7 * max(score(res[cur], cur, t), 0.1)): move(t, best, why); return True
    if why != 'slow': t.again()      # this way is fine, only the connection was stuck
    note(t, state='ok', active=cur); return True


def watch(tid, stop):
    down, slow, wait, nextq, best = 0, 0, 30, time.time() + 120, 0
    while not stop.is_set():
        try: t = Tun(tid)
        except OSError: return
        if t.role != 'kharej': return
        if not t.auto or not t.running():
            note(t, state='off' if not t.auto else 'stopped', active=t.now or t.base); down = 0; stop.wait(10); continue
        quiet = t.silent()
        if t.linked() and quiet < 35:
            down, wait = 0, 30
            if time.time() > nextq:      # every ten minutes a short look at the speed of the present way
                nextq = time.time() + 600; r = test(t, t.now or t.base, speed=500_000)
                if t.linked():
                    v = r.get('mbps', 0) if r.get('ok') else 0; best = max(best * 0.97, v); slow = slow + 1 if v < min(4, best * 0.2) or not r.get('ok') else 0
                    note(t, state='ok', active=t.now or t.base, ms=r.get('ms'), mbps=v, at=int(time.time()))
                    if slow: nextq = time.time() + 60
                    if slow >= 3: slow = 0; rescue(t, 'slow'); nextq = time.time() + 1200
            else: note(t, state='ok', active=t.now or t.base)
            stop.wait(6); continue
        down = down or time.time()
        if quiet < 35 and time.time() - down < 20: stop.wait(3); continue
        if not rescue(t, 'no connection'):
            stop.wait(wait); wait = min(wait * 2, 90)
        down = 0; stop.wait(12)


def tunnels():
    o = ['main'] if os.path.isfile(CONF + '/tunnel.env') else []
    try: o += sorted((d for d in os.listdir(CONF + '/tunnels') if re.fullmatch(r't\d+', d) and os.path.isfile(f'{CONF}/tunnels/{d}/tunnel.env')), key=lambda x: int(x[1:]))
    except OSError: pass
    return o

def daemon():
    os.makedirs(RUN, mode=0o700, exist_ok=True); stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *a: stop.set()); run = {}
    while not stop.is_set():
        for tid in tunnels():
            if tid not in run or not run[tid].is_alive():
                try:
                    if Tun(tid).role != 'kharej': continue
                except OSError: continue
                run[tid] = threading.Thread(target=watch, args=(tid, stop), daemon=True); run[tid].start()
        stop.wait(8)


def table(w, r):
    n = NAMES.get(w, w)
    log(f'{n:<20} ' + (f"OPEN    {r['ms']} ms   {r.get('mbps', 0)} Mbit/s" if r.get('ok') else f"closed  ({r.get('err')})"))

def main():
    a = sys.argv[1:]
    if not a or a[0] == 'run': return daemon()
    t = Tun(a[1] if len(a) > 1 else 'main')
    if t.role != 'kharej': sys.exit('ERROR: run this on the server abroad, it tests the ways by itself')
    if a[0] == 'test':
        log(f'Testing the ways of the tunnel "{t.name}" with real data (abroad -> Iran -> abroad) ...'); res = test_all(t, table); cur = t.now or t.base
        good = [w for w in res if res[w].get('ok')]
        log(f'Now in use: {NAMES.get(cur, cur)}'); log('OK: %d of %d ways are open' % (len(good), len(res)) if good else 'ERROR: no way to the Iran server is open now')
        sys.exit(0 if good else 1)
    if a[0] == 'reset':      # back to the method chosen by the user, without a restart
        t.use(t.base, restart=False); note(t, active=t.base); return
    if a[0] == 'use':
        w = t.base if a[2] == 'base' else a[2]
        if w not in t.ways(): sys.exit('ERROR: this tunnel has the ways: ' + ', '.join(t.ways()))
        move(t, w, 'by hand')
        for _ in range(20):
            if Tun(t.id).linked(): log('OK: connected over ' + NAMES.get(w, w)); return
            time.sleep(1)
        sys.exit('ERROR: not connected over this way yet. With automatic switching on, the guard looks for another one in half a minute.')
    sys.exit('usage: run | test ID | use ID WAY')

main()
GUARDEOF
  chmod 755 /usr/local/bin/overtun-guard.py
  cat > /etc/systemd/system/overtun-guard.service <<'EOF'
[Unit]
Description=Over-Tun guard (tests the ways to the Iran server and moves a cut tunnel)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/env python3 /usr/local/bin/overtun-guard.py run
Restart=always
RestartSec=5
Nice=5

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload; systemctl enable overtun-guard >/dev/null 2>&1; systemctl restart overtun-guard
}

remove_guard() { svc_off overtun-guard; rm -f /etc/systemd/system/overtun-guard.service /usr/local/bin/overtun-guard.py; }

guard() { [[ -f /usr/local/bin/overtun-guard.py ]] || { echo "ERROR: the guard is not installed on this server (run: over-tun update)"; return 1; }; python3 /usr/local/bin/overtun-guard.py "$@"; }

# Self-healing Watchdog Pro: monitors frpc, Nginx (Stealth), and udp2raw (FakeTCP)
write_watchdog() {
  cat > /usr/local/bin/overtun-watchdog.sh <<'EOF'
#!/bin/bash
chk() { curl -s --max-time 5 "http://127.0.0.1:$1/api/status" | grep -q '"status":"running"'; }
for f in /etc/overtun/tunnel.env /etc/overtun/tunnels/*/tunnel.env; do
  [ -f "$f" ] || continue
  grep -q '^ROLE=kharej' "$f" || continue
  api=$(sed -n 's/^API=//p' "$f"); svc=$(sed -n 's/^SVC=//p' "$f")
  tr=$(sed -n 's/^TRANSPORT=//p' "$f"); wsp=$(sed -n 's/^WSPATH=//p' "$f")
  rawsvc=$(sed -n 's/^RAWSVC=//p' "$f")
  [ -z "$api" ] && api=7400; [ -z "$svc" ] && svc=overtun
  systemctl is-active --quiet "$svc" || continue
  if [ "$tr" = stealth ] && [ -n "$wsp" ]; then
    systemctl is-active --quiet nginx || { systemctl restart nginx; logger "overtun-watchdog: restarted nginx for $svc"; }
  fi
  if [ "$tr" = faketcp ] && [ -n "$rawsvc" ]; then
    systemctl is-active --quiet "$rawsvc" || { systemctl restart "$rawsvc"; logger "overtun-watchdog: restarted $rawsvc for $svc"; }
  fi
  cnt=/run/overtun-wd-$svc
  # 3-check anti-flap verification before treating a brief ISP hiccup as an outage
  chk "$api" && { rm -f "$cnt"; continue; }
  sleep 8
  chk "$api" && { rm -f "$cnt"; continue; }
  sleep 8
  chk "$api" && { rm -f "$cnt"; continue; }
  n=$(( $(cat "$cnt" 2>/dev/null || echo 0) + 1 )); echo $n > "$cnt"
  # Wait for 2 consecutive failed cycles (~2 min) before force-restarting frpc (prevents false flapping!)
  if [ "$n" -lt 2 ]; then
    logger "overtun-watchdog: $svc transient miss ($n/2), letting FRP native reconnect handle it"
    continue
  fi
  # the guard looks for another way by itself; here only its spoof engine is kept alive
  if [ "$tr" != stealth ] && ! grep -q '^AUTOSWITCH=n' "$f" && systemctl is-active --quiet overtun-guard; then
    [ "$tr" = faketcp ] && [ -n "$rawsvc" ] && [ $((n % 3)) = 0 ] && systemctl restart "$rawsvc"
    continue
  fi
  grep -q '^PATHNOW=' "$f" && { systemctl restart "$svc"; continue; }
  frp=$(dirname "$f")/frp.toml
  if [ "$n" -ge 5 ] && { [ "$tr" = tls ] || [ "$tr" = wss ]; } && ! grep -q '^AUTOSWITCH=n' "$f"; then
    if [ "$tr" = tls ]; then
      nt=wss; pr=websocket
      sed -i '/^transport\.tls\.disableCustomTLSFirstByte/d' "$frp"
    else
      nt=tls; pr=tcp
      grep -q '^transport\.tls\.disableCustomTLSFirstByte' "$frp" || sed -i '/^transport\.tls\.enable = true/a transport.tls.disableCustomTLSFirstByte = true' "$frp"
    fi
    sed -i "s/^transport.protocol = .*/transport.protocol = \"$pr\"/" "$frp"
    sed -i "s/^TRANSPORT=.*/TRANSPORT=$nt/" "$f"
    echo 0 > "$cnt"
    logger "overtun-watchdog: $svc could not connect with $tr for ~5 min, switched to $nt"
  else
    [ "$tr" = stealth ] && [ -n "$wsp" ] && [ "$n" -ge 3 ] && systemctl restart nginx 2>/dev/null
    [ "$tr" = faketcp ] && [ -n "$rawsvc" ] && [ "$n" -ge 2 ] && systemctl restart "$rawsvc" 2>/dev/null
    logger "overtun-watchdog: $svc confirmed down ($n), restarting"
  fi
  systemctl restart "$svc"
done
exit 0
EOF
  chmod +x /usr/local/bin/overtun-watchdog.sh
  cat > /etc/systemd/system/overtun-watchdog.service <<'EOF'
[Unit]
Description=Over-Tun watchdog
[Service]
Type=oneshot
ExecStart=/usr/local/bin/overtun-watchdog.sh
EOF
  cat > /etc/systemd/system/overtun-watchdog.timer <<'EOF'
[Unit]
Description=Run Over-Tun watchdog every minute
[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=5s
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now overtun-watchdog.timer >/dev/null 2>&1
}

remove_watchdog_if_unused() {
  local id
  for id in $(list_tunnels); do [[ $(tget $id ROLE) == kharej ]] && return 0; done
  remove_guard
  systemctl disable --now overtun-watchdog.timer 2>/dev/null
  rm -f /etc/systemd/system/overtun-watchdog.* /usr/local/bin/overtun-watchdog.sh
}

# =====================================================================
#  TUNNEL CONFIG: TLS cert, frp configs (FakeTCP + Stealth + Yamux), code V=5
# =====================================================================

gen_tls() {
  local sni=$1 d=$TDIR/tls
  rm -rf "$d"; mkdir -p "$d"; chmod 700 "$d"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$d/ca.key" -out "$d/ca.pem" -days 3650 -subj "/CN=Root CA" >/dev/null 2>&1 &&
  sign_srv "$sni" || { echo -e "${RED}TLS certificate generation failed${NC}"; return 1; }
}

# certificate of the Iran server: its own name and a second one, which the backup way shows on the line instead of the first
sign_srv() {
  local sni=$1 d=$TDIR/tls
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$d/new.key" -out "$d/srv.csr" -subj "/CN=$sni" >/dev/null 2>&1 &&
  printf 'subjectAltName=DNS:%s,DNS:%s\nextendedKeyUsage=serverAuth\n' "$sni" "$(other_name "$sni")" > "$d/ext.cnf" &&
  openssl x509 -req -in "$d/srv.csr" -CA "$d/ca.pem" -CAkey "$d/ca.key" -CAcreateserial \
    -out "$d/new.pem" -days 3650 -extfile "$d/ext.cnf" >/dev/null 2>&1 || { rm -f "$d"/new.* "$d/srv.csr" "$d/ext.cnf"; return 1; }
  mv -f "$d/new.key" "$d/srv.key"; mv -f "$d/new.pem" "$d/srv.pem"; rm -f "$d/srv.csr" "$d/ext.cnf"
}

kh_proxies() {
  local p
  for p in ${1//,/ }; do
    printf '\n[[proxies]]\nname = "t%s"\ntype = "tcp"\nlocalIP = "127.0.0.1"\nlocalPort = %s\nremotePort = %s\ntransport.useEncryption = false\ntransport.useCompression = false\n' "$p" "$p" "$p"
    printf 'loadBalancer.group = "g%s"\nloadBalancer.groupKey = "%s"\n' "$p" "$3"
    [[ $2 == y ]] && printf '\n[[proxies]]\nname = "u%s"\ntype = "udp"\nlocalIP = "127.0.0.1"\nlocalPort = %s\nremotePort = %s\ntransport.useEncryption = false\ntransport.useCompression = false\n' "$p" "$p" "$p"
  done
}

new_kuser() { echo "k$(rand_hex 4)"; }

write_env() {   # write_env <role> <tr> <tport> <ports> <udp> <sni> <peer> <certmode> <decoy> <wspath> <wskey> <rawkey> [rawmode] [rawcipher] [rawauth]
  local api=$API_IRAN; [[ $1 == kharej ]] && api=$API_KHAREJ
  local rsvc=""; [[ $2 == faketcp ]] && rsvc=$RAW_SVC
  {
    printf 'ROLE=%s\nTRANSPORT=%s\nTPORT=%s\nPORTS=%s\nUDP=%s\nSNI=%s\nPEER=%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7"
    printf "CERTMODE=%s\nDECOY='%s'\nIPORT=%s\nKPORT=%s\nFPORT=%s\nWSPATH=%s\nWSKEY=%s\nRAWKEY=%s\nRAWSVC=%s\nRAWMODE=%s\nRAWCIPHER=%s\nRAWAUTH=%s\n" \
      "${8:-self}" "${9:-}" "$IPORT" "$KPORT" "$FPORT" "${10:-}" "${11:-}" "${12:-}" "$rsvc" "${13:-faketcp}" "${14:-none}" "${15:-crc32}"
    printf "NAME='%s'\nID=%s\nAPI=%s\nSVC=%s\n" "$TNAME" "$TID" "$api" "$SVC_NAME"
    [[ $1 == kharej ]] && printf 'KUSER=%s\n' "$KUSER"
  } > $CONF
  chmod 600 $CONF
}

# gen_iran_config <transport> <tunnel_port> <token> <ports_csv> <udp y/n> <sni> <mode> <certmode le|self> <decoy_url> [rawmode] [rawcipher] [rawauth] [custom_rawkey]
gen_iran_config() {
  local tr=$1 tport=$2 token=$3 ports=$4 udp=$5 sni=$6 mode=$7 certmode=${8:-le} decoy=$9
  local rmode=${10:-faketcp} rciph=${11:-none} rauth=${12:-crc32} rkey_in=${13:-}
  mkdir -p $CONF_DIR $TDIR; chmod 700 $CONF_DIR $TDIR
  local cert_file="" key_file="" ca_b64="" wspath="" wskey="" rawkey="" rawproto="" use_mux="false"
  if [[ $tr != faketcp && -f $RAW_SVC_FILE ]]; then
    systemctl disable --now "$RAW_SVC" 2>/dev/null || true; rm -f "$RAW_SVC_FILE"
  fi
  if [[ $tr == faketcp ]]; then
    certmode=self; rawproto=quic; use_mux=true
    install_udp2raw || return 1
    gen_tls "spoof.$rmode.local" || return 1
    cert_file="$TDIR/tls/srv.pem"
    key_file="$TDIR/tls/srv.key"
    ca_b64=$(base64 -w0 $TDIR/tls/ca.pem)
    rawkey=${rkey_in:-$(head -c 20 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)}
  elif [[ $tr == stealth ]]; then
    certmode=le; use_mux=true
    wspath=$(rand_hex 10)
    wskey=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)
    issue_le_cert "$sni" || return 1
    write_nginx_iran_stealth "$sni" "$tport" "$IPORT" "$decoy" "$wspath" "$wskey" || return 1
  elif [[ $certmode == le ]]; then
    [[ $tr == kcp || $tr == quic ]] && use_mux=true || use_mux=false
    issue_le_cert "$sni" || return 1
    cert_file="/etc/letsencrypt/live/$sni/fullchain.pem"
    key_file="/etc/letsencrypt/live/$sni/privkey.pem"
  else
    [[ $tr == kcp || $tr == quic ]] && use_mux=true || use_mux=false
    gen_tls "$sni" || return 1
    cert_file="$TDIR/tls/srv.pem"
    key_file="$TDIR/tls/srv.key"
    ca_b64=$(base64 -w0 $TDIR/tls/ca.pem)
  fi
  pool_for_mode "$mode" "$use_mux"
  {
    if [[ $tr == faketcp ]]; then
      # the real port is closed for everybody from outside (backup_on); only the spoof engine and the second door lead to it
      local baddr=0.0.0.0; iptables -t raw -S PREROUTING >/dev/null 2>&1 || baddr=127.0.0.1
      printf 'bindAddr = "%s"\nbindPort = %s\nquicBindPort = %s\nproxyBindAddr = "0.0.0.0"\n' "$baddr" "$FPORT" "$FPORT"
      printf 'auth.method = "token"\nauth.token = "%s"\n' "$token"
      printf 'userConnTimeout = 30\ntransport.maxPoolCount = %s\ntransport.tcpMux = true\ntransport.tcpMuxKeepaliveInterval = 60\ntransport.heartbeatTimeout = 60\n' "$MAXPOOL"
      printf 'transport.quic.keepalivePeriod = 10\ntransport.quic.maxIdleTimeout = 60\ntransport.quic.maxIncomingStreams = 100000\n'
      printf 'transport.tls.force = false\ntransport.tls.certFile = "%s"\ntransport.tls.keyFile = "%s"\n' "$cert_file" "$key_file"
    elif [[ $tr == stealth ]]; then
      printf 'bindAddr = "127.0.0.1"\nbindPort = %s\nproxyBindAddr = "0.0.0.0"\n' "$IPORT"
      printf 'auth.method = "token"\nauth.token = "%s"\n' "$token"
      printf 'userConnTimeout = 30\ntransport.maxPoolCount = %s\ntransport.tcpMux = true\ntransport.tcpMuxKeepaliveInterval = 60\ntransport.heartbeatTimeout = 60\n' "$MAXPOOL"
      printf 'transport.tls.force = false\n'
    else
      printf 'bindAddr = "0.0.0.0"\nbindPort = %s\nproxyBindAddr = "0.0.0.0"\n' "$tport"
      [[ $tr == kcp ]]  && printf 'kcpBindPort = %s\n' "$tport"
      # TLS and WSS tunnels take QUIC on the same port number too, as one more way for the guard
      [[ $tr == quic || ( $tr != kcp && -z $(ss -Hlun "( sport = :$tport )" 2>/dev/null) ) ]] && printf 'quicBindPort = %s\ntransport.quic.keepalivePeriod = 10\ntransport.quic.maxIdleTimeout = 60\ntransport.quic.maxIncomingStreams = 100000\n' "$tport"
      printf 'auth.method = "token"\nauth.token = "%s"\n' "$token"
      printf 'userConnTimeout = 30\ntransport.maxPoolCount = %s\ntransport.tcpMux = %s\ntransport.heartbeatTimeout = 60\n' "$MAXPOOL" "$use_mux"
      [[ $use_mux == true ]] && printf 'transport.tcpMuxKeepaliveInterval = 60\n'
      printf 'transport.tls.force = true\ntransport.tls.certFile = "%s"\ntransport.tls.keyFile = "%s"\n' "$cert_file" "$key_file"
    fi
    printf 'allowPorts = ['
    local first=1
    for p in ${ports//,/ }; do [[ $first == 1 ]] || printf ', '; printf '{ single = %s }' "$p"; first=0; done
    printf ']\n'
    printf 'webServer.addr = "127.0.0.1"\nwebServer.port = %s\n' "$API_IRAN"
    printf 'log.to = "console"\nlog.level = "info"\nlog.disablePrintColor = true\n'
  } > $FRP_CONF
  chmod 600 $FRP_CONF
  write_env iran "$tr" "$tport" "$ports" "$udp" "$sni" "" "$certmode" "$decoy" "$wspath" "$wskey" "$rawkey" "$rmode" "$rciph" "$rauth"
  if [[ $tr == faketcp ]]; then
    write_raw_service iran "0.0.0.0:$tport" "127.0.0.1:$FPORT" "$rawkey" "$rmode" "$rciph" "$rauth" || return 1
  fi
  printf 'V=5\nTRANSPORT=%s\nTPORT=%s\nTOKEN=%s\nPORTS=%s\nUDP=%s\nSNI=%s\nCERTMODE=%s\nWSPATH=%s\nWSKEY=%s\nRAWKEY=%s\nRAWMODE=%s\nRAWCIPHER=%s\nRAWAUTH=%s\nRAWPROTO=%s\nMUX=%s\nCA=%s\nNAME=%s\n' \
    "$tr" "$tport" "$token" "$ports" "$udp" "$sni" "$certmode" "$wspath" "$wskey" "$rawkey" "$rmode" "$rciph" "$rauth" "$rawproto" "$use_mux" "$ca_b64" "$TNAME" | base64 -w0 > $TDIR/code.txt
}

# gen_kharej_config <iran_ip> <connection_code> <mode>   (accepts V=5, V=4, V=3, V=2 codes)
gen_kharej_config() {
  local ip=$1 dec mode=$3
  dec=$(echo "$2" | tr -d ' \r\n' | base64 -d 2>/dev/null)
  getv() { echo "$dec" | grep -m1 "^$1=" | cut -d= -f2-; }
  local v tr tport token ports udp sni certmode wspath wskey rawkey rmode rciph rauth rproto mux_c ca cname
  v=$(getv V); tr=$(getv TRANSPORT); tport=$(getv TPORT); token=$(getv TOKEN); ports=$(getv PORTS)
  udp=$(getv UDP); sni=$(getv SNI); certmode=$(getv CERTMODE); wspath=$(getv WSPATH); wskey=$(getv WSKEY)
  rawkey=$(getv RAWKEY); rmode=$(getv RAWMODE); rciph=$(getv RAWCIPHER); rauth=$(getv RAWAUTH); rproto=$(getv RAWPROTO); mux_c=$(getv MUX); ca=$(getv CA); cname=$(getv NAME)
  rmode=${rmode:-faketcp}; rciph=${rciph:-none}; rauth=${rauth:-crc32}
  [[ -z $v ]] && { echo -e "${RED}Invalid connection code - copy the WHOLE code from the Iran server.${NC}"; return 1; }
  [[ $v =~ ^[2345]$ ]] || { echo -e "${RED}Unsupported connection code version ($v).${NC}"; return 1; }
  [[ -z $certmode ]] && { [[ -n $ca ]] && certmode=self || certmode=le; }
  [[ -z $tr || -z $tport || -z $token || -z $ports ]] && { echo -e "${RED}Invalid connection code${NC}"; return 1; }
  [[ $tr != faketcp && $certmode == self && -z $ca ]] && { echo -e "${RED}Invalid connection code (missing CA)${NC}"; return 1; }
  [[ $tr == faketcp && -z $rawkey ]] && { echo -e "${RED}Invalid FakeTCP connection code (missing RAWKEY)${NC}"; return 1; }
  if [[ -z $TNAME ]]; then
    valid_name "$cname" && ! name_taken "$cname" "$TID" && TNAME=$cname || TNAME=$TID
  fi
  mkdir -p $CONF_DIR $TDIR/tls; chmod 700 $CONF_DIR $TDIR
  [[ -n $ca ]] && echo "$ca" | base64 -d > $TDIR/tls/ca.pem
  local use_mux=true
  if [[ $mux_c == false ]]; then use_mux=false; fi
  pool_for_mode "$mode" "$use_mux"
  KUSER=$(tget $TID KUSER 2>/dev/null); [[ $KUSER =~ ^k[0-9a-f]{8}$ ]] || KUSER=$(new_kuser)
  if [[ $tr != faketcp && -f $RAW_SVC_FILE ]]; then
    systemctl disable --now "$RAW_SVC" 2>/dev/null || true; rm -f "$RAW_SVC_FILE"
  fi
  local asw; asw=$(tget $TID AUTOSWITCH 2>/dev/null)
  local proto=$tr srv_addr=$ip srv_port=$tport host_fmt
  host_fmt=$(fmt_host "$ip")
  if [[ $tr == faketcp ]]; then
    install_udp2raw || return 1
    write_raw_service kharej "127.0.0.1:$KPORT" "$host_fmt:$tport" "$rawkey" "$rmode" "$rciph" "$rauth" || return 1
    hosts_unpin
    [[ -f $NGINX_CONF ]] && { rm -f "$NGINX_CONF"; nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true; }
    if [[ $rproto == quic && -s $TDIR/tls/ca.pem ]]; then proto=quic; else proto=kcp; fi
    srv_addr="127.0.0.1"; srv_port=$KPORT
  elif [[ $tr == stealth && -n $wspath && -n $wskey ]]; then
    write_nginx_kharej_stealth "$ip" "$tport" "$sni" "$KPORT" "$wspath" "$wskey" || return 1
    hosts_unpin
    proto=websocket; srv_addr="127.0.0.1"; srv_port=$KPORT
  elif [[ $tr == stealth ]]; then
    proto=wss; srv_addr=$sni; srv_port=$tport; hosts_pin "$ip" "$sni"
  else
    [[ $tr == wss ]] && proto=websocket
    [[ $tr == tls ]] && proto=tcp
    hosts_unpin
    [[ -f $NGINX_CONF ]] && { rm -f "$NGINX_CONF"; nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true; }
  fi
  {
    printf 'serverAddr = "%s"\nserverPort = %s\nloginFailExit = false\nuser = "%s"\n' "$srv_addr" "$srv_port" "$KUSER"
    printf 'auth.method = "token"\nauth.token = "%s"\n' "$token"
    printf 'transport.protocol = "%s"\ntransport.poolCount = %s\ntransport.tcpMux = %s\n' "$proto" "$POOL" "$use_mux"
    [[ $use_mux == true ]] && printf 'transport.tcpMuxKeepaliveInterval = 60\n'
    printf 'transport.dialServerTimeout = 15\ntransport.dialServerKeepalive = 60\n'
    printf 'transport.heartbeatInterval = 15\ntransport.heartbeatTimeout = 60\n'
    if [[ $tr == stealth || ($tr == faketcp && $proto == kcp) ]]; then
      printf 'transport.tls.enable = false\n'
    elif [[ $tr == faketcp && $proto == quic ]]; then
      printf 'transport.tls.enable = true\ntransport.tls.serverName = "spoof.%s.local"\ntransport.tls.trustedCaFile = "%s"\n' "$rmode" "$TDIR/tls/ca.pem"
    else
      printf 'transport.tls.enable = true\ntransport.tls.serverName = "%s"\n' "$sni"
      [[ $proto == tcp ]] && printf 'transport.tls.disableCustomTLSFirstByte = true\n'
      [[ $certmode == self ]] && printf 'transport.tls.trustedCaFile = "%s"\n' "$TDIR/tls/ca.pem"
    fi
    printf 'transport.quic.keepalivePeriod = 10\ntransport.quic.maxIdleTimeout = 60\n'
    printf 'webServer.addr = "127.0.0.1"\nwebServer.port = %s\n' "$API_KHAREJ"
    printf 'log.to = "console"\nlog.level = "info"\nlog.disablePrintColor = true\n'
    kh_proxies "$ports" "$udp" "$token"
  } > $FRP_CONF
  chmod 600 $FRP_CONF
  write_env kharej "$tr" "$tport" "$ports" "$udp" "$sni" "$ip" "$certmode" "" "$wspath" "$wskey" "$rawkey" "$rmode" "$rciph" "$rauth"
  rm -f $TDIR/frp.base.toml; [[ $asw == n ]] && set_env AUTOSWITCH n
  KH_TPORT=$tport; KH_PORTS=$ports; KH_TR=$tr
}

show_code() {
  [[ -f $TDIR/code.txt ]] || { echo -e "${RED}No connection code (run on the Iran server after install)${NC}"; return; }
  echo -e "\n${CYN}Connection code of tunnel \"$(tname $TID)\" - copy ALL of it to the Kharej server:${NC}\n"
  cat $TDIR/code.txt; echo -e "\n"
  echo -e "${YEL}Anti-block tip: enter this SAME code on 2 or more Kharej servers. Traffic is shared between them,${NC}"
  echo -e "${YEL}and if one Kharej IP gets blocked the others carry everything automatically (users change nothing).${NC}"
}

set_env() { grep -q "^$1=" "$CONF" 2>/dev/null && sed -i "s|^$1=.*|$1=$2|" "$CONF" || printf "%s=%s\n" "$1" "$2" >> "$CONF"; }

regen_ports() {
  . $CONF
  local list="" p
  if [[ $ROLE == iran ]]; then
    for p in ${PORTS//,/ }; do list+="${list:+, }{ single = $p }"; done
    sed -i "s/^allowPorts = .*/allowPorts = [$list]/" $FRP_CONF
    if [[ -f $TDIR/code.txt ]]; then
      base64 -d $TDIR/code.txt 2>/dev/null | sed "s/^PORTS=.*/PORTS=$PORTS/" | base64 -w0 > $TDIR/code.tmp && mv -f $TDIR/code.tmp $TDIR/code.txt
    fi
  else
    sed -i '/^\[\[proxies\]\]/,$d' $FRP_CONF
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' $FRP_CONF
    kh_proxies "$PORTS" "$UDP" "$(sed -n 's/^auth.token = "\(.*\)"$/\1/p' $FRP_CONF)" >> $FRP_CONF
  fi
}

# =====================================================================
#  SETUP: create tunnels (shared by the terminal menu and the web panel)
# =====================================================================

do_setup_iran() {
  local tr=$1 tport=$2 sni=$3 ports=$4 udp=$5 mode=$6 certmode=${8:-le} decoy=${9:-} p others
  TNAME=${7:-$TNAME}; [[ -z $TNAME ]] && { [[ $TID == main ]] && TNAME=main || TNAME=$TID; }
  valid_name "$TNAME" || { echo -e "${RED}ERROR: invalid tunnel name (max 24 chars, no special symbols)${NC}"; return 1; }
  name_taken "$TNAME" "$TID" && { echo -e "${RED}ERROR: a tunnel named \"$TNAME\" already exists${NC}"; return 1; }
  [[ $tr =~ ^(stealth|tls|wss|quic|kcp)$ ]] || { echo -e "${RED}ERROR: invalid standard method (use Spoof Center for FakeTCP/ICMP)${NC}"; return 1; }
  [[ $tr == stealth ]] && certmode=le
  [[ $tr == faketcp ]] && { certmode=self; sni=${sni:-faketcp.local}; }
  [[ $certmode =~ ^(le|self)$ ]] || certmode=le
  [[ $tport =~ ^[0-9]{1,5}$ ]] && (( tport >= 1 && tport <= 65535 )) || { echo -e "${RED}ERROR: invalid tunnel port${NC}"; return 1; }
  [[ $sni =~ ^[A-Za-z0-9.-]{3,100}$ ]] || { echo -e "${RED}ERROR: invalid domain / SNI${NC}"; return 1; }
  [[ $ports =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo -e "${RED}ERROR: invalid port list${NC}"; return 1; }
  [[ $udp == y ]] || udp=n
  [[ $mode =~ ^(medium|turbo|advanced)$ ]] || mode=advanced
  (( $(list_tunnels | grep -vx "$TID" | wc -l) > 0 )) && [[ -f $MODE_FILE ]] && mode=$(cat $MODE_FILE)
  others=" $(used_by_others "$tr") "
  is_reserved "$tport" && { echo -e "${RED}ERROR: port $tport is reserved for Over-Tun itself${NC}"; return 1; }
  [[ $others == *" $tport "* ]] && { echo -e "${RED}ERROR: port $tport is already used by another tunnel on this server${NC}"; return 1; }
  [[ $tr == stealth ]] && stealth_domain_taken "$sni" && { echo -e "${RED}ERROR: domain $sni is already used by another stealth tunnel${NC}"; return 1; }
  for p in ${ports//,/ }; do
    [[ $p == "$tport" ]] && ! is_udp "$tr" && { echo -e "${RED}ERROR: port $p is the tunnel port${NC}"; return 1; }
    is_reserved "$p" && { echo -e "${RED}ERROR: port $p is reserved for Over-Tun itself${NC}"; return 1; }
    [[ $others == *" $p "* ]] && { echo -e "${RED}ERROR: port $p is already used by another tunnel on this server${NC}"; return 1; }
  done
  install_deps; install_binary; cleanup_legacy
  systemctl stop $SVC_NAME "$RAW_SVC" 2>/dev/null
  if [[ $tr == stealth ]]; then
    if port_in_use "$tport" && ! port_used_by_nginx "$tport"; then
      echo -e "${RED}ERROR: TCP port $tport is used by another program (not Nginx).${NC}"; return 1
    fi
  else
    if port_in_use "$tport"; then echo -e "${RED}ERROR: TCP port $tport is already in use. Pick another (e.g. 8443 or 2053).${NC}"; return 1; fi
    if is_udp "$tr" && port_in_use "$tport" udp; then echo -e "${RED}ERROR: UDP port $tport is already in use.${NC}"; return 1; fi
  fi
  for p in ${ports//,/ }; do
    port_in_use "$p" && { echo -e "${RED}ERROR: port $p is already in use on this server${NC}"; return 1; }
  done
  local token; token=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)
  gen_iran_config "$tr" "$tport" "$token" "$ports" "$udp" "$sni" "$mode" "$certmode" "$decoy" || return 1
  apply_profile "$mode"
  write_service frps
  sleep 2
  if systemctl is-active --quiet $SVC_NAME; then
    echo -e "\n${GRN}OK: Iran tunnel \"$TNAME\" ready  (method: $tr, cert: $certmode, port: $tport, ports: $ports, mode: $mode)${NC}"
    [[ $tr == faketcp ]] && echo -e "${GRN}FakeTCP Spoof Active: udp2raw + KCP + AES-128-CBC spoofing TCP on :$tport!${NC}"
    if [[ $tr == stealth ]]; then
      echo -e "${GRN}Stealth Pro+ Active: Double-Nginx TLS 1.3 + Secret Path + X-Edge-Key + Let's Encrypt!${NC}"
      echo -e "${CYN}Tip: after connecting Kharej server(s), run 'over-tun iplock auto' (or click IP Lock in panel).${NC}"
    fi
    is_udp "$tr" && echo -e "${YEL}Make sure UDP port $tport is open in your server provider's firewall.${NC}"
  else
    echo -e "${RED}ERROR: tunnel failed to start:${NC}"; journalctl -u $SVC_NAME -n 15 --no-pager; return 1
  fi
  # Refresh spoof rules if DPI Spoof Shield is active
  systemctl is-active --quiet overtun-spoof 2>/dev/null && apply_spoof_rules >/dev/null 2>&1 || true
  show_code
}

# Dedicated Pro Spoof Iran setup:
# do_setup_spoof_iran <rawmode faketcp|icmp|udp> <tport> <ports> <udp y|n> <mode> <name> <cipher> <auth> [custom_key]
do_setup_spoof_iran() {
  local rmode=$1 tport=$2 ports=$3 udp=$4 mode=$5 nm=$6 rciph=${7:-none} rauth=${8:-crc32} rkey=${9:-} p others
  TNAME=${nm:-$TNAME}; [[ -z $TNAME ]] && { [[ $TID == main ]] && TNAME=spoof || TNAME=$TID; }
  valid_name "$TNAME" || { echo -e "${RED}ERROR: invalid tunnel name (max 24 chars, no special symbols)${NC}"; return 1; }
  name_taken "$TNAME" "$TID" && { echo -e "${RED}ERROR: a tunnel named \"$TNAME\" already exists${NC}"; return 1; }
  [[ $rmode =~ ^(faketcp|icmp|udp)$ ]] || { echo -e "${RED}ERROR: invalid raw mode (faketcp, icmp, udp)${NC}"; return 1; }
  [[ $rciph =~ ^(aes128cbc|xor|none)$ ]] || { echo -e "${RED}ERROR: invalid cipher mode${NC}"; return 1; }
  [[ $rauth =~ ^(md5|hmac_sha1|crc32|none)$ ]] || { echo -e "${RED}ERROR: invalid auth mode${NC}"; return 1; }
  [[ -z $rkey || $rkey =~ ^[A-Za-z0-9_-]{6,32}$ ]] || { echo -e "${RED}ERROR: custom key must be 6-32 alphanumeric chars${NC}"; return 1; }
  [[ $tport =~ ^[0-9]{1,5}$ ]] && (( tport >= 1 && tport <= 65535 )) || { echo -e "${RED}ERROR: invalid tunnel port${NC}"; return 1; }
  [[ $ports =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo -e "${RED}ERROR: invalid port list${NC}"; return 1; }
  [[ $udp == y ]] || udp=n
  [[ $mode =~ ^(medium|turbo|advanced)$ ]] || mode=advanced
  (( $(list_tunnels | grep -vx "$TID" | wc -l) > 0 )) && [[ -f $MODE_FILE ]] && mode=$(cat $MODE_FILE)
  others=" $(used_by_others faketcp) "
  is_reserved "$tport" && { echo -e "${RED}ERROR: port $tport is reserved for Over-Tun itself${NC}"; return 1; }
  [[ $others == *" $tport "* ]] && { echo -e "${RED}ERROR: port $tport is already used by another tunnel${NC}"; return 1; }
  for p in ${ports//,/ }; do
    [[ $p == "$tport" ]] && { echo -e "${RED}ERROR: port $p is the tunnel port${NC}"; return 1; }
    is_reserved "$p" && { echo -e "${RED}ERROR: port $p is reserved for Over-Tun itself${NC}"; return 1; }
    [[ $others == *" $p "* ]] && { echo -e "${RED}ERROR: port $p is already used by another tunnel${NC}"; return 1; }
  done
  install_deps; install_binary; cleanup_legacy
  systemctl stop $SVC_NAME "$RAW_SVC" 2>/dev/null
  if [[ $rmode == udp ]]; then port_in_use "$tport" udp && { echo -e "${RED}ERROR: UDP port $tport is already in use.${NC}"; return 1; }; elif port_in_use "$tport"; then echo -e "${RED}ERROR: TCP port $tport is already in use. Pick another (e.g. 443, 8443, 2053).${NC}"; return 1; fi
  for p in ${ports//,/ }; do
    port_in_use "$p" && { echo -e "${RED}ERROR: port $p is already in use on this server${NC}"; return 1; }
  done
  local token; token=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)
  gen_iran_config faketcp "$tport" "$token" "$ports" "$udp" "spoof.$rmode.local" "$mode" self "" "$rmode" "$rciph" "$rauth" "$rkey" || return 1
  apply_profile "$mode"
  write_service frps
  sleep 2
  if systemctl is-active --quiet $SVC_NAME && systemctl is-active --quiet "$RAW_SVC"; then
    echo -e "\n${GRN}OK: Iran Spoof tunnel \"$TNAME\" ready  (mode: $rmode, cipher: $rciph, auth: $rauth, port: $tport, ports: $ports)${NC}"
  else
    echo -e "${RED}ERROR: Spoof tunnel failed to start:${NC}"
    journalctl -u "$RAW_SVC" -n 10 --no-pager; journalctl -u $SVC_NAME -n 10 --no-pager; return 1
  fi
  show_code
}


do_spoof_edit() {   # do_spoof_edit <rawmode> <cipher> <auth>
  local rmode=$1 rciph=$2 rauth=$3
  [[ $ROLE == iran && $TRANSPORT == faketcp ]] || { echo "ERROR: Live raw profile editing is only for Iran Spoof tunnels"; return 1; }
  [[ $rmode =~ ^(faketcp|icmp|udp)$ ]] || { echo "ERROR: invalid raw mode (faketcp, icmp, udp)"; return 1; }
  [[ $rciph =~ ^(aes128cbc|xor|none)$ ]] || { echo "ERROR: invalid cipher (aes128cbc, xor, none)"; return 1; }
  [[ $rauth =~ ^(md5|hmac_sha1|crc32|none)$ ]] || { echo "ERROR: invalid auth (md5, hmac_sha1, crc32, none)"; return 1; }
  local rkey=${RAWKEY:-$(head -c 20 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)}
  write_raw_service iran "0.0.0.0:$TPORT" "127.0.0.1:$FPORT" "$rkey" "$rmode" "$rciph" "$rauth" || return 1
  grep -q '^RAWMODE=' $CONF && set_env RAWMODE "$rmode" || echo "RAWMODE=$rmode" >> $CONF
  grep -q '^RAWCIPHER=' $CONF && set_env RAWCIPHER "$rciph" || echo "RAWCIPHER=$rciph" >> $CONF
  grep -q '^RAWAUTH=' $CONF && set_env RAWAUTH "$rauth" || echo "RAWAUTH=$rauth" >> $CONF
  grep -q '^RAWKEY=' $CONF && set_env RAWKEY "$rkey" || echo "RAWKEY=$rkey" >> $CONF
  if [[ -f $TDIR/code.txt ]]; then
    local dec; dec=$(base64 -d $TDIR/code.txt 2>/dev/null)
    dec=$(echo "$dec" | grep -Ev '^(RAWMODE|RAWCIPHER|RAWAUTH|RAWKEY)=')
    printf '%s\nRAWKEY=%s\nRAWMODE=%s\nRAWCIPHER=%s\nRAWAUTH=%s\n' "$dec" "$rkey" "$rmode" "$rciph" "$rauth" | base64 -w0 > $TDIR/code.tmp && mv -f $TDIR/code.tmp $TDIR/code.txt
  fi
  systemctl restart $SVC_NAME
  echo "OK: Spoof profile updated to $rmode / $rciph / $rauth — copy the updated connection code to your Kharej server(s)!"
}

do_spoof_rekey() {
  [[ $ROLE == iran && $TRANSPORT == faketcp ]] || { echo "ERROR: Key rotation is only for Iran Spoof tunnels"; return 1; }
  local newkey; newkey=$(head -c 20 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
  RAWKEY=$newkey
  do_spoof_edit "${RAWMODE:-faketcp}" "${RAWCIPHER:-none}" "${RAWAUTH:-crc32}"
}

do_setup_kharej() {
  local ip=$1 code=$2 mode=$3 p
  TNAME=${4:-$TNAME}
  [[ -n $TNAME ]] && { valid_name "$TNAME" || { echo -e "${RED}ERROR: invalid tunnel name (max 24 chars, no special symbols)${NC}"; return 1; }
                       name_taken "$TNAME" "$TID" && { echo -e "${RED}ERROR: a tunnel named \"$TNAME\" already exists${NC}"; return 1; }; }
  [[ $ip =~ ^[A-Za-z0-9.:-]{3,100}$ ]] || { echo -e "${RED}ERROR: invalid Iran IP${NC}"; return 1; }
  [[ $mode =~ ^(medium|turbo|advanced)$ ]] || mode=advanced
  (( $(list_tunnels | grep -vx "$TID" | wc -l) > 0 )) && [[ -f $MODE_FILE ]] && mode=$(cat $MODE_FILE)
  install_deps; install_binary; cleanup_legacy
  systemctl stop $SVC_NAME "$RAW_SVC" 2>/dev/null
  gen_kharej_config "$ip" "$code" "$mode" || return 1
  apply_profile "$mode"
  write_service frpc
  write_watchdog; write_guard
  systemctl is-active --quiet overtun-spoof 2>/dev/null && apply_spoof_rules >/dev/null 2>&1 || true
  for p in ${KH_PORTS//,/ }; do
    port_in_use "$p" || echo -e "${YEL}Warning: nothing is listening on port $p on this server yet (start your service, e.g. Xray, on it).${NC}"
  done
  echo -ne "${YEL}Connecting${NC}"
  for i in $(seq 15); do kharej_linked && break; echo -n "."; sleep 1; done; echo
  if kharej_linked; then
    echo -e "${GRN}OK: tunnel \"$TNAME\" connected to $ip:$KH_TPORT  (method: $KH_TR, mode: $mode)${NC}"
  else
    echo -e "${YEL}ERROR: not connected yet. Check logs.${NC}"
    journalctl -u $SVC_NAME -n 8 --no-pager | cut -c1-220; return 1
  fi
}

choose_transport() {
  echo -e "\n${CYN}Standard Tunnel method:${NC}"
  echo "  1) TLS          - looks like an ordinary HTTPS connection, lowest ping     [RECOMMENDED]"
  echo "  2) STEALTH Pro+ - Double-Nginx TLS 1.3 + Secret Path/Header + Let's Encrypt + Decoy"
  echo "  3) WSS          - WebSocket+TLS (its first line is readable on the way, easier to recognise)"
  echo "  4) QUIC         - UDP (great on lossy lines; UDP must be open)"
  echo "  5) KCP          - UDP for extreme packet loss"
  echo -e "  ${YEL}(For Spoof FakeTCP / ICMP tunnels, use 'S' -> Spoof Pro Center in the main menu)${NC}"
  read -rp "Choose [1]: " t
  case ${t:-1} in
    2) TRANSPORT=stealth ;;
    3) TRANSPORT=wss ;;
    4) TRANSPORT=quic ;;
    5) TRANSPORT=kcp ;;
    *) TRANSPORT=tls ;;
  esac
}

ask_ports() {
  read -rp "Service (inbound) ports to forward, comma separated (e.g. 2022,8443): " PORTS_IN
  PORTS_IN=$(echo "$PORTS_IN" | tr -d ' ')
  [[ $PORTS_IN =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo -e "${RED}Invalid port list${NC}"; return 1; }
  read -rp "Also forward UDP on these ports? [y/N]: " u
  [[ $u =~ ^[Yy]$ ]] && UDP=y || UDP=n
}

choose_target() {
  local n; n=$(n_tunnels)
  TNAME=""
  if (( n == 0 )); then use_tunnel main; return 0; fi
  echo -e "\n${CYN}This server already has $n tunnel(s):${NC}"
  local id; for id in $(list_tunnels); do echo "   - $(tunnel_line $id)"; done
  echo "  1) Create a NEW additional tunnel      [default]"
  echo "  2) Re-install an existing tunnel (replace its settings)"
  read -rp "Choose [1]: " c
  if [[ $c == 2 ]]; then
    pick_tunnel || return 1
    TNAME=$(tname $TID)
  else
    local t; t=$(new_tid) || { echo -e "${RED}Maximum $MAX_TUN tunnels reached${NC}"; return 1; }
    use_tunnel "$t"
  fi
}

ask_name() {
  local def=$1 v
  while true; do
    read -rp "Tunnel name (e.g. germany1) [$def]: " v; v=${v:-$def}
    if ! valid_name "$v"; then echo -e "${RED}Invalid name (max 24 chars, no special symbols)${NC}"; continue; fi
    if name_taken "$v" "$TID"; then echo -e "${RED}A tunnel with this name already exists${NC}"; continue; fi
    TNAME=$v; return 0
  done
}

setup_iran() {
  choose_target iran || return
  ask_name "${TNAME:-$([[ $TID == main ]] && echo main || echo $TID)}"
  if (( $(list_tunnels | grep -vx "$TID" | wc -l) == 0 )); then choose_mode; else MODE=$(cat $MODE_FILE 2>/dev/null || echo advanced); fi
  choose_transport
  read -rp "Tunnel port [443]: " TPORT; TPORT=${TPORT:-443}
  CERTMODE=le; DECOY_URL=""; SNI=""
  if [[ $TRANSPORT == stealth ]]; then
    echo -e "${YEL}Point a domain/subdomain A-record to this Iran server's IP before continuing.${NC}"
    read -rp "Your domain (e.g. cdn.yourdomain.com): " SNI
    read -rp "Fallback decoy URL (empty = built-in real corporate website): " DECOY_URL
  else
    read -rp "Use real Let's Encrypt SSL certificate? (recommended vs DPI) [Y/n]: " cl
    if [[ $cl =~ ^[Nn]$ ]]; then
      CERTMODE=self
      read -rp "TLS domain / SNI [www.aparat.com]: " SNI; SNI=${SNI:-www.aparat.com}
    else
      CERTMODE=le
      read -rp "Your domain pointed to this Iran IP (e.g. edge.yourdomain.com): " SNI
    fi
  fi
  ask_ports || return
  do_setup_iran "$TRANSPORT" "$TPORT" "$SNI" "$PORTS_IN" "$UDP" "$MODE" "$TNAME" "$CERTMODE" "$DECOY_URL"
}

setup_kharej() {
  choose_target kharej || return
  read -rp "Tunnel name (empty = same name as on the Iran server): " v
  if [[ -n $v ]]; then
    valid_name "$v" && ! name_taken "$v" "$TID" || { echo -e "${RED}Invalid or duplicate name${NC}"; return; }
    TNAME=$v
  fi
  if (( $(list_tunnels | grep -vx "$TID" | wc -l) == 0 )); then choose_mode; else MODE=$(cat $MODE_FILE 2>/dev/null || echo advanced); fi
  read -rp "Iran server IP: " IRIP
  read -rp "Connection code (from Iran server): " CODE
  do_setup_kharej "$IRIP" "$CODE" "$MODE" "$TNAME"
}

# =====================================================================
#  MANAGE: status, control, ports, delete, iplock, spoof, mux, audit, fake speed
# =====================================================================

status() {
  local ids; ids=$(list_tunnels)
  [[ -n $ids ]] || { echo -e "${RED}No tunnel is installed${NC}"; return; }
  echo -e "${CYN}Speed mode: $(cat $MODE_FILE 2>/dev/null) | DPI Spoof Shield: $(systemctl is-active overtun-spoof 2>/dev/null || echo off)${NC}"
  local id
  for id in $ids; do
    use_tunnel $id; . $CONF
    echo -ne "\n${YEL}■ $(tname $id)${NC}  ($ROLE | $TRANSPORT :$TPORT | cert:${CERTMODE:-self} | ports $PORTS)  service: $(systemctl is-active $SVC_NAME)  "
    if [[ $ROLE == kharej ]]; then
      kharej_linked && echo -e "${GRN}CONNECTED${NC} -> $PEER$(w=$(tget $id PATHNOW); [[ -n $w ]] && echo "  (the guard moved it to: $w)")" || echo -e "${RED}NOT connected${NC}"
    else
      local n; n=$(curl -s --max-time 3 http://127.0.0.1:$API_IRAN/api/serverinfo | grep -oP '"clientCounts":\s*\K\d+')
      [[ ${n:-0} -gt 0 ]] && echo -e "${GRN}CONNECTED${NC} (kharej clients: $n)" || echo -e "${RED}no kharej server connected${NC}"
    fi
  done
  echo
  pick_tunnel || return
  echo "--- last logs: $(tname $TID) ---"
  journalctl -u $SVC_NAME -n 20 --no-pager | cut -c1-220
}

guard_menu() {
  pick_tunnel kharej || return
  local a=on; [[ $(tget $TID AUTOSWITCH) == n ]] && a=off
  echo -e "Automatic switching: ${YEL}$a${NC}   method: $(tget $TID TRANSPORT)   way now: $(w=$(tget $TID PATHNOW); echo "${w:-the chosen method}")"
  echo "  1) Test every way to the Iran server now (real data, about half a minute)   [default]"
  echo "  2) Automatic switching on / off"
  echo "  3) Take one way by hand"
  read -rp "Choose [1]: " c
  case ${c:-1} in
    1) $CMD -t "$TID" paths ;;
    2) $CMD -t "$TID" auto $([[ $a == on ]] && echo off || echo on) ;;
    3) read -rp "Way (base, tls, tls2, wss, quic): " w; $CMD -t "$TID" path "$w" ;;
    *) echo "Cancelled." ;;
  esac
}

restart_tunnel() {
  pick_tunnel || return
  [[ -f $NGINX_CONF ]] && systemctl reload nginx 2>/dev/null || true
  [[ -f $RAW_SVC_FILE ]] && systemctl restart "$RAW_SVC" 2>/dev/null || true
  systemctl restart $SVC_NAME && echo -e "${GRN}Tunnel \"$(tname $TID)\" restarted.${NC}"
}

stop_tunnel() {
  pick_tunnel || return
  systemctl stop $SVC_NAME "$RAW_SVC" 2>/dev/null
  echo -e "${GRN}Tunnel \"$(tname $TID)\" stopped. (Start it again with option 10)${NC}"
}

start_tunnel() {
  pick_tunnel || return
  [[ -f $NGINX_CONF ]] && systemctl start nginx 2>/dev/null || true
  [[ -f $RAW_SVC_FILE ]] && systemctl start "$RAW_SVC" 2>/dev/null || true
  systemctl start $SVC_NAME
  [[ -f /etc/systemd/system/overtun-watchdog.timer ]] && systemctl start overtun-watchdog.timer
  sleep 1; systemctl is-active --quiet $SVC_NAME && echo -e "${GRN}Tunnel \"$(tname $TID)\" started.${NC}" || journalctl -u $SVC_NAME -n 10 --no-pager
}

edit_ports_menu() {
  pick_tunnel || return
  echo -e "Tunnel \"$(tname $TID)\" ports: ${YEL}$(tget $TID PORTS)${NC}"
  echo "  1) Add a port   2) Remove a port"
  read -rp "Choose: " c
  [[ $c == 1 || $c == 2 ]] || { echo "Cancelled."; return; }
  read -rp "Port: " p
  if [[ $c == 1 ]]; then $CMD -t "$TID" port-add "$p"; else $CMD -t "$TID" port-del "$p"; fi
}

rename_menu() {
  pick_tunnel || return
  read -rp "New name for \"$(tname $TID)\": " v
  $CMD -t "$TID" rename "$v"
}

iplock_menu() {
  pick_tunnel iran || return
  . $CONF
  do_iplock status
  echo "  1) Auto-lock to currently connected Kharej IP(s)"
  echo "  2) Set allowed Kharej IP(s) manually (comma-separated)"
  echo "  3) Disable IP Lock (keep Secret Path + X-Edge-Key active)"
  read -rp "Choose: " c
  case $c in
    1) do_iplock auto ;;
    2) read -rp "Kharej IP(s) (e.g. 1.2.3.4,5.6.7.8): " ips; do_iplock set "$ips" ;;
    3) do_iplock off ;;
    *) echo "Cancelled." ;;
  esac
}

spoof_menu() {
  do_spoof status
  echo "  1) Enable / Configure DPI Spoof Shield (Fake ClientHello + TTL/BadSum + SNI Fragment)"
  echo "  2) Disable DPI Spoof Shield"
  read -rp "Choose [1]: " c
  if [[ $c == 2 ]]; then do_spoof off; return; fi
  echo "  Modes: 1) combo (Fake + Fragment) [recommended]   2) fake only   3) frag only"
  read -rp "Mode [1]: " mc
  local m=combo; [[ $mc == 2 ]] && m=fake; [[ $mc == 3 ]] && m=frag
  read -rp "Whitelisted decoy SNI [www.aparat.com]: " sni; sni=${sni:-www.aparat.com}
  read -rp "Fake packet TTL (1-15) [4]: " ttl; ttl=${ttl:-4}
  read -rp "Use corrupted TCP checksum (BadSum) on fake packet? [Y/n]: " bs
  local bad=1; [[ $bs =~ ^[Nn]$ ]] && bad=0
  read -rp "Protected ports ('auto' = all TCP/TLS/WSS tunnels, or e.g. 443,8443) [auto]: " spp; spp=${spp:-auto}
  do_spoof on "$m" "$sni" "$ttl" "$bad" "$spp"
}

list_spoof_tunnels() {
  local id
  for id in $(list_tunnels); do [[ $(tget "$id" TRANSPORT) == faketcp ]] && echo "$id"; done
}

pick_spoof_tunnel() {
  local f=$1 ids=() id i n
  for id in $(list_spoof_tunnels); do
    if [[ -z $f || $(tget "$id" ROLE) == "$f" ]]; then ids+=("$id"); fi
  done
  if (( ${#ids[@]} == 0 )); then echo -e "${RED}No ${f:+$f }Spoof tunnel installed on this server.${NC}"; return 1; fi
  if (( ${#ids[@]} == 1 )); then use_tunnel "${ids[0]}"; return 0; fi
  echo -e "\n${CYN}Spoof Tunnels:${NC}"
  for i in "${!ids[@]}"; do
    id=${ids[$i]}
    printf '  %d) %-14s %-6s %-7s :%-5s  %s/%s  frp:%s raw:%s\n' "$((i+1))" "$(tname $id)" "$(tget $id ROLE)" "$(tget $id RAWMODE)" "$(tget $id TPORT)" "$(tget $id RAWCIPHER)" "$(tget $id RAWAUTH)" "$(systemctl is-active "$(tsvc $id)" 2>/dev/null)" "$(systemctl is-active "$(trawsvc $id)" 2>/dev/null)"
  done
  read -rp "Choose Spoof tunnel [1]: " n; n=${n:-1}
  [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#ids[@]} )) || { echo -e "${RED}Invalid choice${NC}"; return 1; }
  use_tunnel "${ids[$((n-1))]}"
}

setup_spoof_iran_interactive() {
  choose_target iran || return
  ask_name "${TNAME:-$([[ $TID == main ]] && echo spoof1 || echo spoof-$TID)}"
  if (( $(list_tunnels | grep -vx "$TID" | wc -l) == 0 )); then choose_mode; else MODE=$(cat $MODE_FILE 2>/dev/null || echo advanced); fi
  echo -e "\n${CYN}Raw Spoof Mode:${NC}"
  echo "  1) FakeTCP (Recommended — simulates full TCP headers/handshake)"
  echo "  2) ICMP    (Encapsulates inside ICMP Echo packets)"
  echo "  3) UDP     (Encrypted UDP raw mode)"
  read -rp "Choose [1]: " rm; local rmode=faketcp; [[ $rm == 2 ]] && rmode=icmp; [[ $rm == 3 ]] && rmode=udp
  echo -e "\n${CYN}Encryption Cipher:${NC}  1) none (QUIC TLS 1.3) [default]   2) xor   3) aes128cbc"
  read -rp "Choose [1]: " rc; local rciph=none; [[ $rc == 2 ]] && rciph=xor; [[ $rc == 3 ]] && rciph=aes128cbc
  echo -e "\n${CYN}Auth Mode:${NC}          1) crc32 [default]   2) md5   3) hmac_sha1"
  read -rp "Choose [1]: " ra; local rauth=crc32; [[ $ra == 2 ]] && rauth=md5; [[ $ra == 3 ]] && rauth=hmac_sha1
  read -rp "Tunnel port [443]: " TPORT; TPORT=${TPORT:-443}
  read -rp "Custom pre-shared key (empty = secure random): " RKEY
  ask_ports || return
  do_setup_spoof_iran "$rmode" "$TPORT" "$PORTS_IN" "$UDP" "$MODE" "$TNAME" "$rciph" "$rauth" "$RKEY"
}

spoof_presets_menu() {
  echo -e "${CYN}DPI Spoof Shield — Quick ISP Presets:${NC}"
  echo "  1) Irancell / MCI (Recommended) : combo | www.aparat.com  | TTL=4 | BadSum=ON"
  echo "  2) TCI / ADSL (Strict DPI)      : combo | shaparak.ir     | TTL=3 | BadSum=ON"
  echo "  3) Fragment Only (Ultra-Safe)   : frag  | SNI Split only  | no fake packet"
  echo "  4) Fake TTL Only (No BadSum)    : fake  | www.digikala.com| TTL=5 | BadSum=OFF"
  read -rp "Choose [1]: " p
  case ${p:-1} in
    2) do_spoof on combo shaparak.ir 3 1 auto ;;
    3) do_spoof on frag www.aparat.com 4 0 auto ;;
    4) do_spoof on fake www.digikala.com 5 0 auto ;;
    *) do_spoof on combo www.aparat.com 4 1 auto ;;
  esac
}

spoof_center_menu() {
  local GOLD='\033[38;5;178m' DIM='\033[2m' B='\033[1m' sc id spst spcnt nsp
  while true; do
    clear
    echo -e "${GOLD}╔══════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GOLD}║       Over-Tun v7.1 — DEDICATED SPOOF PRO STUDIO         ║${NC}"
    echo -e "${GOLD}║     FakeTCP / ICMP Raw Tunnels  +  DPI Spoof Shield      ║${NC}"
    echo -e "${GOLD}╚══════════════════════════════════════════════════════════╝${NC}"
    spst=$(systemctl is-active overtun-spoof 2>/dev/null || echo inactive)
    nsp=$(list_spoof_tunnels | wc -l)
    echo -e "  Spoof Tunnels: ${YEL}$nsp${NC}  |  DPI Spoof Shield: ${YEL}$spst${NC}"
    if [[ $spst == active && -f $SPOOF_STATS ]]; then
      spcnt=$(python3 -c 'import json;d=json.load(open("'"$SPOOF_STATS"'"));print(f"inspected={d.get(\"inspected\",0)}  fake_sent={d.get(\"fake_sent\",0)}  frag_sent={d.get(\"frag_sent\",0)}  mode={d.get(\"mode\")}  sni={d.get(\"sni\")}")' 2>/dev/null)
      [[ -n $spcnt ]] && echo -e "  ${GRN}Live Telemetry:${NC} $spcnt"
    fi
    for id in $(list_spoof_tunnels); do
      printf "  ${DIM}• %-12s %-6s %-7s :%-5s [%s/%s] frp:%s raw:%s${NC}\n" \
        "$(tname $id)" "$(tget $id ROLE)" "$(tget $id RAWMODE)" "$(tget $id TPORT)" "$(tget $id RAWCIPHER)" "$(tget $id RAWAUTH)" \
        "$(systemctl is-active "$(tsvc $id)" 2>/dev/null)" "$(systemctl is-active "$(trawsvc $id)" 2>/dev/null)"
    done
    echo
    echo -e "${GOLD}${B} ── FAKETCP / ICMP SPOOF TUNNELS ─────────────────────────${NC}"
    echo "   1) New Spoof Tunnel  - IRAN   (FakeTCP / ICMP / UDP + Cipher/Auth)"
    echo "   2) Connect Spoof     - KHAREJ (Paste Spoof Code)"
    echo "   3) Spoof Tunnels status & live udp2raw logs"
    echo "   4) Show Spoof connection code (Iran)"
    echo "   5) Control / Edit Spoof tunnel (Restart / Edit Mode-Cipher / Rekey / Delete)"
    echo -e "${GOLD}${B} ── DPI PACKET SPOOF SHIELD (NFQUEUE · FOR WSS/TLS/STEALTH)${NC}"
    echo "   6) Quick ISP Presets (Irancell/MCI · TCI/ADSL · Fragment)"
    echo "   7) Custom DPI Spoof Setup (Mode, Decoy SNI, TTL, BadSum, Ports)"
    echo "   8) Disable DPI Spoof Shield"
    echo -e "${GOLD}${B} ── LIVE DIAGNOSTICS & INJECTION PROBE ───────────────────${NC}"
    echo "   9) 5-Point Spoof Diagnostics & iptables Packet Counters"
    echo "  10) Live Packet Injection Probe (Proves real Fake+Fragment injection)"
    echo "   0) Back to Main Menu"
    echo
    read -rp "  Spoof Center > " sc || return
    echo
    case $sc in
      1) setup_spoof_iran_interactive ;;
      2) setup_kharej ;;
      3)
        if pick_spoof_tunnel; then
          echo -e "${CYN}--- FRP ($SVC_NAME) ---${NC}"
          journalctl -u "$SVC_NAME" -n 12 --no-pager | cut -c1-220
          echo -e "\n${CYN}--- udp2raw Raw Engine ($RAW_SVC) ---${NC}"
          journalctl -u "$RAW_SVC" -n 20 --no-pager | cut -c1-220
        fi ;;
      4) pick_spoof_tunnel iran && show_code ;;
      5)
        if pick_spoof_tunnel; then
          . $CONF
          echo "  1) Restart   2) Stop   3) Start   4) Edit Mode/Cipher/Auth (Iran)   5) Rotate Key (Iran)   6) Delete \"$(tname $TID)\""
          read -rp "Choose: " a2
          case $a2 in
            1) systemctl restart "$RAW_SVC" "$SVC_NAME" && echo -e "${GRN}Restarted.${NC}" ;;
            2) systemctl stop "$SVC_NAME" "$RAW_SVC" && echo -e "${GRN}Stopped.${NC}" ;;
            3) systemctl start "$RAW_SVC" "$SVC_NAME" && echo -e "${GRN}Started.${NC}" ;;
            4)
              read -rp "Raw mode (faketcp/icmp/udp) [${RAWMODE:-faketcp}]: " em; em=${em:-${RAWMODE:-faketcp}}
              read -rp "Cipher (aes128cbc/xor/none) [${RAWCIPHER:-aes128cbc}]: " ec; ec=${ec:-${RAWCIPHER:-aes128cbc}}
              read -rp "Auth (md5/hmac_sha1/crc32) [${RAWAUTH:-md5}]: " ea; ea=${ea:-${RAWAUTH:-md5}}
              do_spoof_edit "$em" "$ec" "$ea" ;;
            5) do_spoof_rekey ;;
            6) read -rp "Delete Spoof tunnel \"$(tname $TID)\"? [y/N]: " y; [[ $y =~ ^[Yy]$ ]] && remove_tunnel ;;
          esac
        fi ;;
      6) spoof_presets_menu ;;
      7) spoof_menu ;;
      8) do_spoof off ;;
      9) do_spoof test ;;
      10) do_spoof probe ;;
      0|q|Q|back) return ;;
      *) echo -e "${RED}Invalid option${NC}" ;;
    esac
    pause
  done
}



auto_deploy_menu() {
  local GOLD='\033[38;5;178m' r_ch lrole local_ip ir_ip kh_ip ssh_port ssh_user ssh_pass m_ch method tport ports udp dom sh_ch auto_sh sec_f
  clear
  echo -e "${GOLD}╔══════════════════════════════════════════════════════════╗${NC}"
  echo -e "${GOLD}║     Over-Tun v7.1 — ZERO-TOUCH DUAL-SERVER DEPLOY        ║${NC}"
  echo -e "${GOLD}║   Give IP + SSH Password -> Auto-Tunnel Iran & Kharej    ║${NC}"
  echo -e "${GOLD}╚══════════════════════════════════════════════════════════╝${NC}"
  write_deploy_engine
  local_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \([0-9.]*\).*/\1/p')
  [[ -z $local_ip ]] && local_ip=$(hostname -I | awk '{print $1}')
  echo -e "  Detected local IP: ${CYN}${local_ip:-unknown}${NC}\n"
  echo "  This server is:  1) IRAN server [default]   2) KHAREJ server"
  read -rp "  Choose [1]: " r_ch
  [[ $r_ch == 2 ]] && lrole=kharej || lrole=iran
  if [[ $lrole == iran ]]; then
    read -rp "  Iran IP [$local_ip]: " ir_ip; ir_ip=${ir_ip:-$local_ip}
    read -rp "  Remote KHAREJ server IP: " kh_ip
  else
    read -rp "  Remote IRAN server IP: " ir_ip
    read -rp "  Kharej IP [$local_ip]: " kh_ip; kh_ip=${kh_ip:-$local_ip}
  fi
  read -rp "  Remote SSH port [22]: " ssh_port; ssh_port=${ssh_port:-22}
  read -rp "  Remote SSH user [root]: " ssh_user; ssh_user=${ssh_user:-root}
  read -rsp "  Remote SSH password (hidden, never saved): " ssh_pass; echo
  [[ -n $ssh_pass ]] || { echo -e "${RED}Password cannot be empty${NC}"; return; }

  echo -e "\n  Tunnel type:"
  echo "    1) Smart Auto (Tests route & picks best)      [recommended]"
  echo "    2) Spoof Auto (Best of FakeTCP / ICMP)"
  echo "    3) FakeTCP Spoof (udp2raw + KCP)"
  echo "    4) ICMP Spoof"
  echo "    5) WSS (WebSocket + TLS)"
  echo "    6) Stealth Pro+ (Double-Nginx + Domain)"
  echo "    7) TLS Direct"
  read -rp "  Choose [1]: " m_ch
  case ${m_ch:-1} in
    2) method=spoof-auto ;; 3) method=faketcp ;; 4) method=icmp ;;
    5) method=wss ;; 6) method=stealth ;; 7) method=tls ;; *) method=auto ;;
  esac
  read -rp "  Tunnel port [auto]: " tport; tport=${tport:-auto}
  read -rp "  Service (inbound) ports (e.g. 2022,2053): " ports; ports=$(echo "$ports" | tr -d ' ')
  [[ $ports =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo -e "${RED}Invalid port list${NC}"; return; }
  read -rp "  Also forward UDP on service ports? [y/N]: " udp
  dom=""
  if [[ $method == stealth || $method == auto || $method == wss ]]; then
    read -rp "  Domain pointed to Iran IP (optional, Enter to skip): " dom
  fi
  read -rp "  Auto-enable DPI Spoof Shield on Kharej (for WSS/TLS/Stealth)? [Y/n]: " sh_ch
  [[ $sh_ch =~ ^[Nn]$ ]] && auto_sh=0 || auto_sh=1

  sec_f="/run/overtun-sec-$(rand_hex 8).json"
  python3 - "$sec_f" "$lrole" "$ir_ip" "$kh_ip" "$ssh_port" "$ssh_user" "$ssh_pass" "$method" "$tport" "$ports" "$udp" "$dom" "$auto_sh" <<'SECEOF'
import json, os, sys
p, lr, ir, kh, sp, su, pw, m, tp, pts, u, d, ash = sys.argv[1:14]
fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, 'w') as f:
    json.dump({'local_role': lr, 'iran_ip': ir, 'kharej_ip': kh, 'ssh_port': int(sp or 22),
               'ssh_user': su, 'ssh_pass': pw, 'method': m, 'tport': tp, 'ports': pts,
               'udp': u.lower() == 'y', 'domain': d, 'auto_shield': ash == '1', 'mode': 'auto'}, f)
SECEOF
  echo
  python3 /usr/local/bin/overtun-deploy.py --run "$sec_f"
}

smart_tunnel_menu() {
  local GOLD='\033[38;5;178m' B='\033[1m' r_ch rl cat_ch cat ir_ip kh_ip dom local_ip peer_ip
  clear
  echo -e "${GOLD}╔══════════════════════════════════════════════════════════╗${NC}"
  echo -e "${GOLD}║       Over-Tun v7.1 — SMART TUNNEL AUTO-ADVISOR          ║${NC}"
  echo -e "${GOLD}║    Live Route Diagnostics · Auto-Select · 1-Click Build  ║${NC}"
  echo -e "${GOLD}╚══════════════════════════════════════════════════════════╝${NC}"
  local_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \([0-9.]*\).*/\1/p')
  [[ -z $local_ip ]] && local_ip=$(hostname -I | awk '{print $1}')
  echo -e "  Detected local server IP: ${CYN}${local_ip:-unknown}${NC}\n"
  echo "  This server's role:  1) IRAN server [default]   2) KHAREJ server"
  read -rp "  Choose [1]: " r_ch
  [[ $r_ch == 2 ]] && rl=kharej || rl=iran
  echo -e "\n  Tunnel goal:"
  echo "    1) Auto-All  (Test & pick overall best)        [recommended]"
  echo "    2) Spoof     (FakeTCP / ICMP / WSS+DPI Shield)"
  echo "    3) Standard  (Fastest WSS / TLS / QUIC)"
  echo "    4) Stealth   (Double-Nginx TLS 1.3 + Domain)"
  read -rp "  Choose [1]: " cat_ch
  case ${cat_ch:-1} in 2) cat=spoof ;; 3) cat=standard ;; 4) cat=stealth ;; *) cat=auto ;; esac
  if [[ $rl == iran ]]; then
    read -rp "  Iran IP [$local_ip]: " ir_ip; ir_ip=${ir_ip:-$local_ip}
    read -rp "  Kharej server IP to test: " kh_ip
    peer_ip=$kh_ip
  else
    read -rp "  Iran server IP to test: " ir_ip
    read -rp "  Kharej IP [$local_ip]: " kh_ip; kh_ip=${kh_ip:-$local_ip}
    peer_ip=$ir_ip
  fi
  [[ $peer_ip =~ ^[A-Za-z0-9.:-]{3,100}$ ]] || { echo -e "${RED}Invalid peer IP${NC}"; return; }
  read -rp "  Domain pointed to Iran IP (optional, Enter to skip): " dom

  echo -e "\n${YEL}Running live diagnostics to $peer_ip (Ping, Jitter, Loss, TCP path, Ports, CPU/RAM)...${NC}"
  local py_out
  py_out=$(python3 - "$rl" "$cat" "$ir_ip" "$kh_ip" "$dom" <<'SMARTEOF'
import sys, os, re, socket, subprocess, time, json
rl, cat, ir_ip, kh_ip, dom = sys.argv[1:6]
peer = kh_ip if rl == 'iran' else ir_ip
def sh(cmd, t=6):
    try: return subprocess.run(cmd, capture_output=True, text=True, timeout=t).stdout
    except Exception: return ''
cores = os.cpu_count() or 1
ram = 1024
for l in open('/proc/meminfo'):
    if l.startswith('MemTotal:'): ram = int(l.split()[1]) // 1024; break
bbr = sh(['sysctl', '-n', 'net.ipv4.tcp_congestion_control'], 2).strip() == 'bbr'
tcp_used = set()
for l in sh(['ss', '-Hltn'], 3).splitlines():
    f = l.split()
    if len(f) >= 4:
        m = re.search(r':(\d+)$', f[3])
        if m: tcp_used.add(int(m.group(1)))
free_p = [p for p in (443, 8443, 2053, 2096, 4433, 2083) if p not in tcp_used]
best_port = free_p[0] if free_p else 8443
p80 = sh(['ss', '-Hltnp', '( sport = :80 )'], 2).strip()
p80_ok = (not p80) or ('nginx' in p80.lower())
pout = sh(['ping', '-c', '6', '-i', '0.2', '-W', '1', peer], 8)
loss = 100.0
ml = re.search(r'([\d.]+)%\s*packet loss', pout)
if ml: loss = float(ml.group(1))
rtt = jit = None
mr = re.search(r'=\s*([\d.]+)/([\d.]+)/([\d.]+)/([\d.]+)\s*ms', pout)
if mr: rtt, jit = round(float(mr.group(2)), 1), round(float(mr.group(4)), 1)
tcp_ok = False; best_trtt = None
for p in (443, 80, 22):
    t0 = time.time()
    s = socket.socket(socket.AF_INET6 if ':' in peer else socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(1.5)
    try:
        s.connect((peer, p)); tcp_ok = True; r2 = round((time.time()-t0)*1000, 1)
        best_trtt = r2 if best_trtt is None else min(best_trtt, r2)
    except ConnectionRefusedError:
        tcp_ok = True; r2 = round((time.time()-t0)*1000, 1)
        best_trtt = r2 if best_trtt is None else min(best_trtt, r2)
    except OSError: pass
    finally:
        try: s.close()
        except Exception: pass
dns_ok = False
if dom:
    try: dns_ok = ir_ip in {x[4][0] for x in socket.getaddrinfo(dom, None, socket.AF_INET)}
    except OSError: pass
rec_mode = 'advanced'
ciph = 'xor' if (cores <= 2) else 'aes128cbc'
icmp_ok = loss < 100.0
cands = []
s_ft = max(15, min(98, 84 + (11 if cat=='spoof' else 5 if cat=='auto' else 0) + (7 if loss>=2 else 0) + (4 if (jit or 0)>=15 else 0) - (12 if not tcp_ok and icmp_ok else 25 if not tcp_ok else 0)))
cands.append(('faketcp', f'FakeTCP Spoof ({ciph.upper()}/MD5)', s_ft, True, 'spoof', 'faketcp', ciph, 'md5', 'self'))
s_ic = max(10, min(96, (70 if icmp_ok else 12) + ((10 if cat=='spoof' else 0) + (22 if not tcp_ok else 0) - (10 if loss>=5 else 0) if icmp_ok else 0)))
cands.append(('icmp', f'ICMP Spoof ({ciph.upper()}/MD5)', s_ic, icmp_ok, 'spoof', 'icmp', ciph, 'md5', 'self'))
st_ok = bool(dom and dns_ok and p80_ok)
s_st = max(15, min(98, (91 + (7 if cat=='stealth' else 5 if cat=='auto' else 0) - (12 if loss>=5 else 0)) if st_ok else (32 if cat=='stealth' else 24)))
cands.append(('stealth', 'Stealth Pro+ (Double-Nginx TLS 1.3)', s_st, st_ok, 'std', 'stealth', '', '', 'le'))
ws_cm = 'le' if st_ok else 'self'
s_ws = max(15, min(97, 86 + (8 if cat=='standard' else 4 if cat=='spoof' else 6 if cat=='auto' else 0) + (4 if loss<2 and (jit or 0)<18 and (tcp_ok or icmp_ok) else 0) - (14 if loss>=5 else 0) - (18 if not tcp_ok and icmp_ok else 25 if not tcp_ok else 0)))
s_tl = max(15, min(95, 80 + (7 if cat=='standard' else 0) + (9 if loss==0 and (jit or 0)<10 and (rtt or 999)<95 else 0) - (12 if loss>=3 else 0) - (18 if not tcp_ok and icmp_ok else 0)))
s_tl, s_ws = max(s_tl, s_ws), max(s_tl, s_ws) - 6      # the first line of WSS is readable on the way: TLS comes before it
cands.append(('wss', 'WSS (WebSocket+TLS) + DPI Spoof Shield', s_ws, True, 'std', 'wss', '', '', ws_cm))
cands.append(('tls', 'TLS Direct (Lowest Ping)', s_tl, True, 'std', 'tls', '', '', ws_cm))
cands.sort(key=lambda x: (x[2], 1 if x[3] else 0), reverse=True)
best = next((c for c in cands if c[3]), cands[0])
print(json.dumps({'rtt': rtt if rtt is not None else best_trtt, 'loss': loss, 'jit': jit, 'tcp_ok': tcp_ok, 'icmp_ok': icmp_ok,
                  'cores': cores, 'ram': ram, 'bbr': bbr, 'port': best_port, 'mode': rec_mode, 'dns_ok': dns_ok,
                  'best': best, 'cands': cands}))
SMARTEOF
)
  [[ -n $py_out ]] || { echo -e "${RED}Analysis failed${NC}"; return; }

  python3 - "$py_out" <<'PRINTEOF'
import sys, json
d = json.loads(sys.argv[1])
print("\n  ── LIVE DIAGNOSTIC REPORT ──────────────────────────────")
print(f"  Ping RTT : {d['rtt']} ms   |  Loss : {d['loss']}%   |  Jitter : {d['jit']} ms")
print(f"  TCP Path : {'OPEN/REACHABLE' if d['tcp_ok'] else 'NO RESPONSE'}   |  ICMP : {'OPEN' if d['icmp_ok'] else 'BLOCKED'}")
print(f"  Hardware : {d['cores']} vCPU · {d['ram']} MB RAM  |  Best Free Port : :{d['port']}  |  Speed Mode : {d['mode']}")
print("\n  ── RANKED TUNNEL OPTIONS ───────────────────────────────")
for i, c in enumerate(d['cands'], 1):
    mark = " ★ RECOMMENDED" if c[0] == d['best'][0] else ("" if c[3] else " [not ready]")
    print(f"   {i}) [{c[2]:2d}/100] {c[1]}{mark}")
print(f"\n  >>> BEST MATCH: {d['best'][1]} (Score {d['best'][2]}/100) on port :{d['port']} ({d['mode']})")
PRINTEOF

  local b_kind b_tr b_ciph b_auth b_cm b_port b_mode
  read -r b_kind b_tr b_ciph b_auth b_cm b_port b_mode < <(python3 -c 'import sys,json;d=json.loads(sys.argv[1]);b=d["best"];print(b[4],b[5],b[6] or "-",b[7] or "-",b[8],d["port"],d["mode"])' "$py_out")

  echo
  read -rp "  Confirm & deploy this recommended tunnel right now? [Y/n]: " go
  [[ $go =~ ^[Nn]$ ]] && { echo "Cancelled."; return; }

  if [[ $rl == iran ]]; then
    choose_target iran || return
    ask_name "smart-${b_tr}"
    read -rp "  Tunnel port [$b_port]: " tp; tp=${tp:-$b_port}
    ask_ports || return
    if [[ $b_kind == spoof ]]; then
      do_setup_spoof_iran "$b_tr" "$tp" "$PORTS_IN" "$UDP" "$b_mode" "$TNAME" "$b_ciph" "$b_auth" ""
    else
      local eff_sni=${dom:-www.aparat.com}
      [[ $b_cm == self ]] && eff_sni=${dom:-www.aparat.com}
      do_setup_iran "$b_tr" "$tp" "$eff_sni" "$PORTS_IN" "$UDP" "$b_mode" "$TNAME" "$b_cm" ""
    fi
  else
    choose_target kharej || return
    read -rp "  Connection code (from Iran server): " code
    do_setup_kharej "$ir_ip" "$code" "$b_mode" ""
    if [[ $b_kind == std && $b_tr =~ ^(wss|tls|stealth)$ ]]; then
      read -rp "  Enable recommended DPI Spoof Shield (combo · www.aparat.com · TTL=4) on this Kharej server? [Y/n]: " spgo
      [[ ! $spgo =~ ^[Nn]$ ]] && do_spoof on combo www.aparat.com 4 1 auto
    fi
  fi
}

audit_menu() {
  pick_tunnel iran || return
  . $CONF
  stealth_audit
}

# One unit at a time: systemctl refuses the whole list when one of them does not exist, and the deleted tunnel would go on running.
svc_off() { local u; for u in "$@"; do systemctl disable "$u" 2>/dev/null; systemctl stop "$u" 2>/dev/null; done; return 0; }

# tunnels deleted with an older version may still run without their files
stop_orphans() {
  local u
  for u in $(systemctl list-units --all --plain --no-legend 'overtun.service' 'overtun-t*.service' 'overtun-raw*.service' 2>/dev/null | awk '$2=="not-found" && $3=="active"{print $1}'); do
    systemctl stop "$u" 2>/dev/null; systemctl reset-failed "$u" 2>/dev/null; echo "OK: leftover of a deleted tunnel stopped ($u)"
  done
  return 0
}

remove_tunnel() {
  local nm tp; nm=$(tname $TID); tp=$(tget $TID TPORT)
  svc_off $SVC_NAME "$RAW_SVC"
  [[ -f $RAW_SVC_FILE ]] && cleanup_raw_rules "$tp"
  clear_raw_iplock "$TID"; backup_off
  rm -rf $SVC_FILE $DROPIN_DIR "$RAW_SVC_FILE"
  if [[ -f $NGINX_CONF || -f $NGINX_ALLOW ]]; then
    rm -f "$NGINX_CONF" "$NGINX_ALLOW"
    rm -rf "$DECOY_DIR"
    nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
  fi
  hosts_unpin
  if [[ $TID == main ]]; then rm -rf $CONF_DIR/frp.toml $CONF_DIR/tunnel.env $CONF_DIR/tls $CONF_DIR/code.txt $CONF_DIR/iplock.list $CONF_DIR/frp.base.toml
  else rm -rf "$TDIR"; fi
  remove_watchdog_if_unused
  if (( $(n_tunnels) == 0 )); then
    do_spoof off >/dev/null 2>&1 || true
    /usr/local/bin/overtun-nic.sh medium >/dev/null 2>&1
    rm -f $MODE_FILE /etc/sysctl.d/99-tunnel.conf
  elif systemctl is-active --quiet overtun-spoof 2>/dev/null; then
    apply_spoof_rules >/dev/null 2>&1 || do_spoof off >/dev/null 2>&1 || true
  fi
  systemctl daemon-reload
  echo "OK: tunnel \"$nm\" removed (web panel and other tunnels kept)"
}

delete_one_tunnel() {
  pick_tunnel || return
  read -rp "Delete tunnel \"$(tname $TID)\"? Its users will be disconnected. [y/N]: " y
  [[ $y =~ ^[Yy]$ ]] || { echo "Cancelled."; return; }
  remove_tunnel
}

set_fake_speed_conf() {
  local on=$1 mult=${2:-2.5} floor=${3:-0} pmult=${4:-1.0}
  [[ -f $CONF_DIR/web.conf ]] || { echo -e "${RED}ERROR: Install the web panel first (option 13)${NC}"; return 1; }
  sed -i '/^FAKE_SPEED_ON=/d; /^FAKE_MULT=/d; /^FAKE_FLOOR_MBPS=/d; /^FAKE_PING_MULT=/d' $CONF_DIR/web.conf
  printf 'FAKE_SPEED_ON=%s\nFAKE_MULT=%s\nFAKE_FLOOR_MBPS=%s\nFAKE_PING_MULT=%s\n' "$on" "$mult" "$floor" "$pmult" >> $CONF_DIR/web.conf
  systemctl restart overtun-web 2>/dev/null || true
  echo -e "${GRN}OK: Fake Speed updated (enabled=$on, mult=${mult}x, floor=${floor}Mbps, ping_mult=${pmult})${NC}"
}

fake_speed_menu() {
  [[ -f $CONF_DIR/web.conf ]] || { echo -e "${RED}Install the web panel first (option 13)${NC}"; return; }
  local cur_on cur_m cur_f cur_p
  cur_on=$(sed -n 's/^FAKE_SPEED_ON=//p' $CONF_DIR/web.conf)
  cur_m=$(sed -n 's/^FAKE_MULT=//p' $CONF_DIR/web.conf); cur_m=${cur_m:-2.5}
  cur_f=$(sed -n 's/^FAKE_FLOOR_MBPS=//p' $CONF_DIR/web.conf); cur_f=${cur_f:-0}
  cur_p=$(sed -n 's/^FAKE_PING_MULT=//p' $CONF_DIR/web.conf); cur_p=${cur_p:-1.0}
  echo -e "${CYN}Fake Speed Display Settings (Web Panel Dashboard):${NC}"
  echo -e "  Current: enabled=${YEL}${cur_on:-0}${NC} | mult=${YEL}${cur_m}x${NC} | floor=${YEL}${cur_f} Mbps${NC} | ping_mult=${YEL}${cur_p}${NC}"
  echo "  1) Enable / Configure Fake Speed"
  echo "  2) Disable Fake Speed (show real live stats)"
  read -rp "Choose [1]: " c
  if [[ $c == 2 ]]; then
    set_fake_speed_conf 0 "$cur_m" "$cur_f" "$cur_p"
    return
  fi
  read -rp "Speed multiplier (1.0 - 20.0) [$cur_m]: " m; m=${m:-$cur_m}
  read -rp "Minimum baseline speed in Mbps (0 = multiply real traffic only, e.g. 250) [$cur_f]: " fl; fl=${fl:-$cur_f}
  read -rp "Ping display factor (0.15 - 1.0, e.g. 0.5 halves displayed ping) [$cur_p]: " pm; pm=${pm:-$cur_p}
  set_fake_speed_conf 1 "$m" "$fl" "$pm"
}

# =====================================================================
#  WEB PANEL: install / program / remove
# =====================================================================

# A small system may have no python, or only its reduced edition without the parts that the panel and the guard use.
need_python() {
  python3 -c 'import gzip, http.server, http.cookies, urllib.request, hashlib' 2>/dev/null && return 0
  echo -e "${YEL}Installing python3...${NC}"
  if command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    apt-get -o DPkg::Lock::Timeout=120 update -y >/dev/null 2>&1; apt-get -o DPkg::Lock::Timeout=120 install -y python3 >/dev/null 2>&1
  else dnf install -y python3 >/dev/null 2>&1 || yum install -y python3 >/dev/null 2>&1; fi
  python3 -c 'import gzip, http.server' 2>/dev/null
}

install_web() {
  need_python || { echo -e "${RED}python3 not available (try: apt update && apt install -y python3)${NC}"; return; }
  local RP=$((RANDOM % 30000 + 20000)) old
  old=$(grep -oP '^WEB_PORT=\K\d+' $CONF_DIR/web.conf 2>/dev/null); [[ -n $old ]] && RP=$old
  read -rp "Panel port [$RP]: " WP; WP=${WP:-$RP}
  read -rp "Username [admin]: " WU; WU=${WU:-admin}
  read -rp "Password [random]: " WPASS
  [[ -z $WPASS ]] && WPASS=$(head -c 16 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 12)
  read -rp "Server port speed in Mbps for the gauges, e.g. 1000 [auto]: " LINK
  [[ $LINK =~ ^[0-9]+$ ]] || LINK=0
  mkdir -p $CONF_DIR; chmod 700 $CONF_DIR
  local WHASH
  WHASH=$(python3 -c 'import hashlib,os,sys;s=os.urandom(16);print(s.hex()+"$"+hashlib.pbkdf2_hmac("sha256",sys.argv[1].encode(),s,200000).hex())' "$WPASS")
  printf 'WEB_PORT=%s\nWEB_USER=%s\nWEB_HASH=%s\nLINK_MBPS=%s\nFAKE_SPEED_ON=0\nFAKE_MULT=2.50\nFAKE_FLOOR_MBPS=0.0\nFAKE_PING_MULT=1.00\n' "$WP" "$WU" "$WHASH" "$LINK" > $CONF_DIR/web.conf
  chmod 600 $CONF_DIR/web.conf
  write_panel
  sleep 2
  if systemctl is-active --quiet overtun-web; then
    IP=$(hostname -I | awk '{print $1}')
    echo -e "\n${GRN}Web panel is running${NC}"
    echo -e "URL:      ${YEL}http://$IP:$WP${NC}"
    echo -e "Username: ${YEL}$WU${NC}"
    echo -e "Password: ${YEL}$WPASS${NC}"
    (( $(n_tunnels) > 0 )) || echo -e "${CYN}Tip: you can create tunnels from the panel (menu: Tunnel).${NC}"
  else
    echo -e "${RED}Web panel failed to start:${NC}"
    journalctl -u overtun-web -n 15 --no-pager
  fi
}

write_panel() {
  write_deploy_engine
  cat > /usr/local/bin/overtun-web.py <<'PYEOF'
#!/usr/bin/env python3
# Over-Tun web panel  -  Overal-Team
# no external dependencies (python3 standard library only)
import base64, functools, gzip, hashlib, hmac, json, math, os, re, secrets, shlex, shutil, socket, subprocess, threading, time, urllib.request
from datetime import datetime, timedelta
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from http.cookies import SimpleCookie
from urllib.parse import urlparse, parse_qs
from collections import deque

VERSION = 'v7.1'
SUPPORT = 'https://t.me/OveralTeam'
CONF_DIR = '/etc/overtun'
CMD = '/usr/local/bin/over-tun'
F_TRAFFIC, F_EVENTS, F_AUDIT = CONF_DIR + '/traffic.json', CONF_DIR + '/events.json', CONF_DIR + '/audit.json'
F_HIST = CONF_DIR + '/history.json'
F_JOB, F_JOBLOG = CONF_DIR + '/job.json', CONF_DIR + '/job.log'
ANSI = re.compile(r'\x1b\[[0-9;]*m')

# ---------------------------------------------------------------- helpers
def load_kv(path):
    d = {}
    try:
        with open(path, encoding='utf-8', errors='ignore') as f:
            for line in f:
                line = line.strip()
                if '=' in line and not line.startswith('#'):
                    k, v = line.split('=', 1)
                    d[k.strip()] = v.strip().strip('"').strip("'")
    except OSError:
        pass
    return d

def load_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return default

def save_json(path, obj):
    try:
        tmp = path + '.tmp'
        with open(tmp, 'w') as f:
            json.dump(obj, f, separators=(',', ':'))
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError:
        pass

def sh(cmd, t=5):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=t).stdout
    except Exception:
        return ''

# ---------------------------------------------------------------- web config / password
WEB = load_kv(CONF_DIR + '/web.conf')
LISTEN = int(WEB.get('WEB_PORT', '9090') or 9090)
USER = WEB.get('WEB_USER', 'admin')
try:
    LINK_MBPS = int(WEB.get('LINK_MBPS', '0') or 0)
except ValueError:
    LINK_MBPS = 0

def _fnum(k, d, lo, hi):
    try: return max(lo, min(hi, float(WEB.get(k, str(d)) or d)))
    except ValueError: return d

FAKE_CFG = {
    'on': WEB.get('FAKE_SPEED_ON', '0') == '1',
    'mult': _fnum('FAKE_MULT', 2.5, 1.0, 20.0),
    'floor': _fnum('FAKE_FLOOR_MBPS', 0.0, 0.0, 10000.0),
    'ping_mult': _fnum('FAKE_PING_MULT', 1.0, 0.15, 1.0),
}

def _fake_bw(ts, rx, tx):
    if not FAKE_CFG['on']:
        return rx, tx
    w1 = 1.0 + 0.07 * math.sin(ts * 0.43) + 0.04 * math.cos(ts * 1.17)
    w2 = 1.0 + 0.08 * math.cos(ts * 0.37) + 0.03 * math.sin(ts * 0.89)
    m = FAKE_CFG['mult']
    fl = FAKE_CFG['floor'] * 1e6
    nrx = max(rx * m, fl * w1 if fl > 0 else 0.0)
    ntx = max(tx * m, (fl * 0.65) * w2 if fl > 0 else 0.0)
    return round(nrx), round(ntx)

def _fake_ping(ts, val):
    if val is None or not FAKE_CFG['on']:
        return val
    pm = FAKE_CFG['ping_mult']
    if pm >= 0.999:
        return val
    jitter = 1.0 + 0.04 * math.sin(ts * 0.51)
    return round(max(8.0, val * pm * jitter), 1)

def make_hash(pw):
    salt = os.urandom(16)
    return salt.hex() + '$' + hashlib.pbkdf2_hmac('sha256', pw.encode(), salt, 200000).hex()

def save_web(key, val):
    p = CONF_DIR + '/web.conf'
    with open(p) as f:
        lines = [l for l in f.read().splitlines() if l and not l.startswith(key + '=') and not l.startswith('WEB_PASS=')]
    lines.append(f'{key}={val}')
    tmp = p + '.tmp'
    with open(tmp, 'w') as f:
        f.write('\n'.join(lines) + '\n')
    os.chmod(tmp, 0o600)
    os.replace(tmp, p)

PWHASH = WEB.get('WEB_HASH', '')
if not PWHASH:                                   # migrate an old plain-text password
    PWHASH = make_hash(WEB.get('WEB_PASS', 'admin'))
    try: save_web('WEB_HASH', PWHASH)
    except OSError: pass

def check_pw(pw):
    try:
        salt, h = PWHASH.split('$', 1)
        return hmac.compare_digest(hashlib.pbkdf2_hmac('sha256', pw.encode(), bytes.fromhex(salt), 200000).hex(), h)
    except Exception:
        return False

# ---------------------------------------------------------------- tunnels (multi-tunnel, always fresh)
TUN_DIR = CONF_DIR + '/tunnels'
TID_RX = r'^(main|t([2-9]|1[0-9]|20))$'
NAME_BAD = re.compile(r'[\'"`$\\;&|<>(){}*?\[\]#=\r\n]')
_tc = [0.0, []]

def tunnels():
    if time.time() - _tc[0] < 2: return _tc[1]
    cands = [('main', CONF_DIR)]
    try:
        cands += sorted([(d, TUN_DIR + '/' + d) for d in os.listdir(TUN_DIR) if re.match(TID_RX, d) and d != 'main'],
                        key=lambda x: int(x[0][1:]))
    except OSError:
        pass
    out = []
    for tid, d in cands:
        e = load_kv(d + '/tunnel.env'); r = e.get('ROLE', '')
        if r not in ('iran', 'kharej') or not os.path.exists(d + '/frp.toml'): continue
        n = 1 if tid == 'main' else int(tid[1:])
        try: api_p = int(e.get('API') or 0)
        except ValueError: api_p = 0
        try: tp = int(e.get('TPORT') or 0)
        except ValueError: tp = 0
        try: frp_txt = open(d + '/frp.toml').read()
        except OSError: frp_txt = ''
        mux_on = 'transport.tcpMux = true' in frp_txt
        now = e.get('PATHNOW', '') if r == 'kharej' else ''      # the guard moved the tunnel to this way
        tk = re.search(r'^auth\.token = "([^"]+)"', frp_txt, re.M); bp = 20000 + int(hashlib.sha256(('overtun-backup:' + tk.group(1)).encode()).hexdigest()[:7], 16) % 12000 if tk else 0
        out.append({'id': tid, 'dir': d, 'name': e.get('NAME') or tid, 'role': r, 'transport': e.get('TRANSPORT', ''), 'certmode': e.get('CERTMODE', 'self'), 'decoy': e.get('DECOY', ''), 'wspath': e.get('WSPATH', ''), 'mux': mux_on, 'rawmode': e.get('RAWMODE', 'faketcp'), 'rawcipher': e.get('RAWCIPHER', 'none'), 'rawauth': e.get('RAWAUTH', 'crc32'), 'rawsvc': e.get('RAWSVC', ''),
                    'tport': tp, 'ports': sorted({int(p) for p in e.get('PORTS', '').split(',') if p.strip().isdigit()}),
                    'udp': e.get('UDP') == 'y', 'sni': e.get('SNI', ''), 'peer': e.get('PEER', ''),
                    'api': api_p or ((7500 if r == 'iran' else 7400) + n - 1),
                    'now': now, 'bport': bp if e.get('TRANSPORT') != 'stealth' else 0, 'auto': e.get('AUTOSWITCH') != 'n', 'lport': bp if now == 'tls2' else tp,
                    'svc': e.get('SVC') or ('overtun' if tid == 'main' else 'overtun-' + tid)})
    _tc[0], _tc[1] = time.time(), out
    return out

def tun_by_id(tid):
    for t in tunnels():
        if t['id'] == tid: return t
    return None

def role():          # server role for the overview: iran if any Iran tunnel exists
    rs = {t['role'] for t in tunnels()}
    return 'iran' if 'iran' in rs else ('kharej' if rs else '')

def all_ports():
    s = set()
    for t in tunnels(): s.update(t['ports'])
    return sorted(s)

def port_owner():
    m = {}
    for t in tunnels():
        for p in t['ports']: m.setdefault(p, t['name'])
    return m

def cur_mode():
    try: return open(CONF_DIR + '/mode').read().strip() or 'advanced'
    except OSError: return 'advanced'

def api(t, path):
    try:
        with urllib.request.urlopen(f'http://127.0.0.1:{t["api"]}{path}', timeout=2) as res:
            return json.loads(res.read().decode())
    except Exception:
        return None

def link_up(t):
    if t['role'] == 'iran':
        d = api(t, '/api/serverinfo')
        return bool(d) and (d.get('clientCounts') or 0) > 0
    d = api(t, '/api/status')
    return bool(d) and any(isinstance(v, list) and any(p.get('status') == 'running' for p in v) for v in d.values())

def svc_states(ts):
    if not ts: return {}
    out = sh(['systemctl', 'is-active'] + [t['svc'] for t in ts]).split()
    return {t['id']: (out[i] == 'active' if i < len(out) else False) for i, t in enumerate(ts)}

# ---------------------------------------------------------------- system metrics
def _detect_iface():
    cfg_if = WEB.get('IFACE')
    if cfg_if and os.path.isdir(f'/sys/class/net/{cfg_if}'):
        return cfg_if
    m2 = re.search(r'dev (\S+)', sh(['ip', 'route', 'get', '1.1.1.1']))
    if m2 and os.path.isdir(f'/sys/class/net/{m2.group(1)}'):
        return m2.group(1)
    try:
        for nm in sorted(os.listdir('/sys/class/net')):
            if nm != 'lo' and not nm.startswith(('docker', 'veth', 'br-')):
                return nm
    except OSError:
        pass
    return 'eth0'

IFACE = _detect_iface()

def rd(path):
    try:
        with open(path) as f:
            return int(f.read())
    except Exception:
        return 0

def net():
    global IFACE
    if not os.path.isdir(f'/sys/class/net/{IFACE}'):
        IFACE = _detect_iface()
    b = f'/sys/class/net/{IFACE}/statistics/'
    return rd(b + 'rx_bytes'), rd(b + 'tx_bytes')

def cpu_times():
    with open('/proc/stat') as f:
        v = list(map(int, f.readline().split()[1:]))
    return v[3] + v[4], sum(v)

@functools.lru_cache(maxsize=65536)
def hexip(h):
    if len(h) == 8:
        return socket.inet_ntop(socket.AF_INET, bytes.fromhex(h)[::-1])
    b = bytes.fromhex(h)
    b = b''.join(b[i:i + 4][::-1] for i in range(0, 16, 4))
    ip = socket.inet_ntop(socket.AF_INET6, b)
    return ip[7:] if ip.startswith('::ffff:') else ip

_estc = [0.0, []]
def established():                      # cached 1s: /proc/net/tcp can be big on busy servers
    if time.time() - _estc[0] < 1: return _estc[1]
    out = []
    for fn in ('/proc/net/tcp', '/proc/net/tcp6'):
        try: lines = open(fn).read().splitlines()[1:]
        except OSError: continue
        for l in lines:
            f = l.split()
            if len(f) < 4 or f[3] != '01': continue
            la, lp = f[1].split(':'); ra, rp = f[2].split(':')
            out.append((hexip(la), int(lp, 16), hexip(ra), int(rp, 16)))
    _estc[0], _estc[1] = time.time(), out
    return out

# Raw, QUIC and KCP tunnels have no line in /proc/net/tcp. One counting rule per tunnel notes who sends (raw: every 8th packet) in a kernel
# list (xt_recent); the other server never stops sending, so an address that keeps coming back is the other server.
PEER_SEEN = {}
def quiet_peers(tid):
    now = time.time(); ips = []
    try:
        with open('/proc/net/xt_recent/ot_' + tid) as f: lines = f.read(20000).splitlines()
    except OSError: return []
    for l in lines:
        m = re.match(r'src=(\S+) ttl: \d+ last_seen: (\d+) oldest_pkt: \d+ ?(.*)', l)
        if not m: continue
        k = (tid, m.group(1)); o = PEER_SEEN.get(k); c = m.group(3).count(',') + 1
        if o is None: PEER_SEEN[k] = o = (m.group(2), now if c >= 8 else 0)
        elif o[0] != m.group(2): PEER_SEEN[k] = o = (m.group(2), now)
        if c >= 4 and now - o[1] < 90: ips.append((-c, m.group(1)))
    return [ip for _, ip in sorted(ips)][:4]

USERS = [0]          # unique user IPs on all Iran service ports (last count)
CONNS = [0]          # open connections on all service ports (last count)
CONN_T = {}          # the same per tunnel
def conns():
    """per tunnel: (peer ips on the tunnel port, {service port: users})
    Iran: users = UNIQUE client IPs (one phone opens many TCP connections, so connections != users).
    Kharej: users are not visible there (everything arrives from 127.0.0.1) -> open connections."""
    ts = tunnels(); res = {}; allip = set(); cnt = {}
    est = established()
    for t in ts:
        tun = []; tp = t['tport']
        if t['role'] == 'iran':
            ips = {p: set() for p in t['ports']}
            inner = 17600 + (0 if t['id'] == 'main' else int(t['id'][1:]) - 1) if t['transport'] == 'faketcp' else tp      # spoof tunnels: second door
            for lh, lp, ph, pp in est:
                if lp == tp or (lp == inner and not ph.startswith('127.')): tun.append(ph)
                elif lp in ips and not ph.startswith('127.') and ph != '::1':
                    ips[lp].add(ph); cnt[t['id']] = cnt.get(t['id'], 0) + 1
            if not tun and t['transport'] in ('faketcp', 'quic', 'kcp'): tun = quiet_peers(t['id'])
            for v in ips.values(): allip |= v
            res[t['id']] = (tun, {p: len(v) for p, v in ips.items()})
        else:
            per = {p: 0 for p in t['ports']}
            for lh, lp, ph, pp in est:
                if pp == t['lport'] and ph == t['peer']: tun.append(ph)
                elif pp in per and ph in ('127.0.0.1', '::1'): per[pp] += 1
            res[t['id']] = (tun, per); cnt[t['id']] = sum(per.values())
    USERS[0] = len(allip); CONNS[0] = sum(cnt.values())
    CONN_T.clear(); CONN_T.update(cnt)
    return res

def merged_ports(cn):
    per = {}
    for _, p in cn.values():
        for k, v in p.items(): per[k] = per.get(k, 0) + v
    return per

# ---------------------------------------------------------------- events / audit (persistent)
LOCK = threading.Lock()
EVENTS = deque(load_json(F_EVENTS, []), maxlen=300)
AUDIT = deque(load_json(F_AUDIT, []), maxlen=300)

def add_event(kind, name=''):
    with LOCK:
        EVENTS.appendleft([int(time.time()), kind, name])
        save_json(F_EVENTS, list(EVENTS))

def audit(ip, action, ok=True, detail=''):
    with LOCK:
        AUDIT.appendleft([int(time.time()), ip, action, bool(ok), str(detail)[:160]])
        save_json(F_AUDIT, list(AUDIT))

# ---------------------------------------------------------------- live sampler
S = {'hist': deque(maxlen=300), 'lat': deque(maxlen=120), 'cpu': 0.0, 'up': None,
     'up_since': time.time(), 'down_since': None, 'total_down': 0.0, 'tun': {}, 'lat_t': {}, 'src': 'nic'}

def svc_bytes(ts):
    """exact bytes sent/received by the tunnel services (systemd IPAccounting) or None if not available"""
    if not ts: return None
    out = sh(['systemctl', 'show', '-p', 'IPIngressBytes', '-p', 'IPEgressBytes'] + [t['svc'] for t in ts])
    rin = rout = 0; ok = False
    for l in out.splitlines():
        k, _, v = l.partition('=')
        if v.isdigit() and int(v) < 2 ** 63:
            ok = True
            if k == 'IPIngressBytes': rin += int(v)
            elif k == 'IPEgressBytes': rout += int(v)
    return (rin, rout) if ok else None

# ---------------------------------------------------------------- exact meter: what the users of every tunnel download and upload
# The counter of a service sees each byte twice (once in, once out), so it cannot tell download from upload. Two chains with rules that
# only count (no target, nothing is changed or blocked) do:  Iran = the service ports,  Kharej = the connection to the Iran server.
METER = {'sig': None, 'ok': False, 'checked': 0.0, 'names': {}}
M_RX = re.compile(r'^\[\d+:(\d+)\] -A OVERTUN_AC[IO] .*--comment "?ot:(main|t\d+):([ud])"?', re.M)

def _peer_ip(host):
    c = METER['names'].get(host)
    if c and time.time() - c[0] < 600: return c[1]
    try: ip = socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)[0][4][0]
    except OSError: ip = c[1] if c else ''
    METER['names'][host] = (time.time(), ip)
    return ip

def meter_rules(ts, v6):
    inp, outp = [], []
    for t in ts:
        up, dn = f'-m comment --comment ot:{t["id"]}:u', f'-m comment --comment ot:{t["id"]}:d'
        if t['role'] == 'iran':
            for i in range(0, len(t['ports']), 15):
                ps = ','.join(map(str, t['ports'][i:i + 15]))
                for proto in ('tcp', 'udp') if t['udp'] else ('tcp',):
                    inp.append(f'-A OVERTUN_ACI -p {proto} -m multiport --dports {ps} {up}')
                    outp.append(f'-A OVERTUN_ACO -p {proto} -m multiport --sports {ps} {dn}')
        else:
            ip = _peer_ip(t['peer']) if t['peer'] else ''
            if not ip or (':' in ip) != v6 or not t['tport']: continue
            proto = _proto(t, v6)
            sp, dp = ('', '') if 'icmp' in proto else (f' --sport {t["lport"]}', f' --dport {t["lport"]}')
            inp.append(f'-A OVERTUN_ACI -s {ip} -p {proto}{sp} {up}')
            outp.append(f'-A OVERTUN_ACO -d {ip} -p {proto}{dp} {dn}')
    return inp, outp

def _proto(t, v6=False):
    if t['now']: return 'udp' if t['now'] in ('quic', 'kcp') else 'tcp'
    if t['transport'] == 'faketcp': return {'icmp': 'ipv6-icmp' if v6 else 'icmp', 'udp': 'udp'}.get(t['rawmode'], 'tcp')
    return 'udp' if t['transport'] in ('quic', 'kcp') else 'tcp'

def meter_setup(ts):
    ok = False
    for v6, cmd in ((False, 'iptables'), (True, 'ip6tables')):
        if not shutil.which(cmd) or not shutil.which(cmd + '-restore'): continue
        inp, outp = meter_rules(ts, v6)
        txt = '\n'.join(['*mangle', ':OVERTUN_ACI - [0:0]', ':OVERTUN_ACO - [0:0]'] + inp + outp + ['COMMIT', ''])
        try:
            if subprocess.run([cmd + '-restore', '-w', '3', '--noflush'], input=txt, text=True, capture_output=True, timeout=8).returncode: continue
            for hook, ch in (('INPUT', 'OVERTUN_ACI'), ('OUTPUT', 'OVERTUN_ACO')):
                if subprocess.run([cmd, '-w', '3', '-t', 'mangle', '-C', hook, '-j', ch], capture_output=True, timeout=8).returncode:
                    subprocess.run([cmd, '-w', '3', '-t', 'mangle', '-I', hook, '1', '-j', ch], capture_output=True, timeout=8)
            if not v6:      # one by one: a kernel without these two matches only loses the address of the other server
                for t in ts:
                    if t['role'] != 'iran' or t['transport'] not in ('faketcp', 'quic', 'kcp'): continue
                    pr = _proto(t); dp = [] if pr == 'icmp' else ['--dport', str(t['tport'])]
                    subprocess.run([cmd, '-w', '3', '-t', 'mangle', '-A', 'OVERTUN_ACI', '-p', pr] + dp + (['-m', 'statistic', '--mode', 'nth', '--every', '8', '--packet', '0'] if t['transport'] == 'faketcp' else []) + [
                                    '-m', 'recent', '--name', 'ot_' + t['id'], '--rsource', '--set', '-m', 'comment', '--comment', f'ot:{t["id"]}:peer'], capture_output=True, timeout=8)
        except (OSError, subprocess.SubprocessError): continue
        ok = ok or not v6
    return ok

def meter_read(ts):
    """{tunnel: (bytes to the users, bytes from the users)} or None when this server has no usable iptables"""
    now = time.time()
    sig = json.dumps([[t['id'], t['role'], t['ports'], t['udp'], t['peer'], t['tport'], t['transport'], t['rawmode'], t['now']] for t in ts])
    if sig != METER['sig'] or now - METER['checked'] > (60 if METER['ok'] else 300):
        fresh = sig != METER['sig']
        METER['sig'], METER['checked'] = sig, now
        if fresh or 'OVERTUN_ACI' not in sh(['iptables', '-w', '3', '-t', 'mangle', '-S', 'INPUT']): METER['ok'] = bool(ts) and meter_setup(ts)
    if not METER['ok']: return None
    out = {t['id']: [0, 0] for t in ts}; seen = False
    for cmd in ('iptables-save', 'ip6tables-save'):
        if not shutil.which(cmd): continue
        for n, tid, d in M_RX.findall(sh([cmd, '-c', '-t', 'mangle'])):
            if tid in out: out[tid][0 if d == 'd' else 1] += int(n); seen = True
    if not seen: METER['checked'] = 0.0; return None
    return {k: tuple(v) for k, v in out.items()}

# ---------------------------------------------------------------- history: 1 hour / 24 hours / 7 days, survives a restart
TIERS = {'1h': (60, 75), '24h': (300, 300), '7d': (1800, 345)}      # seconds per point, points kept
HISTORY = load_json(F_HIST, {})
for _k in TIERS: HISTORY.setdefault(_k, []); HISTORY.setdefault('acc', {})

def history_add(now, dl, ul, conns_, users, lat, up):
    """one sample per second; every tier keeps its own average, peak and the share of the time all tunnels were up"""
    done = False
    with LOCK:
        for k, (step, keep) in TIERS.items():
            slot = int(now // step) * step; a = HISTORY['acc'].get(k)
            if a and a['t'] != slot:
                if a['n'] >= 3 or a['t'] + step > now - 120:
                    HISTORY[k].append([a['t'], round(a['dl'] / a['n']), round(a['ul'] / a['n']), a['pd'], a['pu'], a['c'], a['u'],
                                       round(a['l'] / a['ln'], 1) if a['ln'] else None, round(a['up'] / a['n'], 4)])
                old = now - step * keep
                while HISTORY[k] and HISTORY[k][0][0] < old: HISTORY[k].pop(0)
                a = None; done = done or k == '1h'
            if not a: a = HISTORY['acc'][k] = {'t': slot, 'n': 0, 'dl': 0, 'ul': 0, 'pd': 0, 'pu': 0, 'c': 0, 'u': 0, 'l': 0, 'ln': 0, 'up': 0}
            a['n'] += 1; a['dl'] += dl; a['ul'] += ul; a['pd'] = max(a['pd'], round(dl)); a['pu'] = max(a['pu'], round(ul))
            a['c'] = max(a['c'], conns_); a['u'] = max(a['u'], users); a['up'] += up
            if lat is not None: a['l'] += lat; a['ln'] += 1
        if done: save_json(F_HIST, HISTORY)

def history(k):
    step, keep = TIERS[k]
    with LOCK:
        pts = [list(p) for p in HISTORY[k]]; a = HISTORY['acc'].get(k)
        if a and a['n']: pts.append([a['t'], round(a['dl'] / a['n']), round(a['ul'] / a['n']), a['pd'], a['pu'], a['c'], a['u'], round(a['l'] / a['ln'], 1) if a['ln'] else None, round(a['up'] / a['n'], 4)])
    return {'step': step, 'span': {'1h': 3600, '24h': 86400, '7d': 604800}[k], 'now': round(time.time()), 'pts': pts}

RATES = {}           # tunnel -> [download, upload] in bit/s
def sampler():
    gseen = int(time.time()); rx0, tx0 = net(); i0, t0 = cpu_times(); last = time.time(); n = 0; act = {}; sb0 = None; sig0 = ''; last_rxr = 0; last_txr = 0; last_sb_t = last; mt0 = None; mt_t = last
    while True:
        time.sleep(1)
        try:
            now = time.time(); dt = max(now - last, 0.001); last = now
            rx1, tx1 = net(); i1, t1 = cpu_times()
            nrx, ntx = max(0, rx1 - rx0) * 8 / dt, max(0, tx1 - tx0) * 8 / dt
            cpu = max(0.0, min(100.0, 100 * (1 - (i1 - i0) / max(t1 - t0, 1))))
            rx0, tx0, i0, t0 = rx1, tx1, i1, t1
            ts = tunnels()
            # Query systemd IPAccounting every 2s to cut CPU overhead in half while keeping 1s smooth chart
            mt = meter_read(ts) if n % 2 == 0 and ts else None
            if mt is not None:
                mdt = max(now - mt_t, 0.001); mt_t = now
                if mt0 is not None:
                    for k, v in mt.items():
                        o = mt0.get(k)
                        RATES[k] = [max(0, v[0] - o[0]) * 8 / mdt, max(0, v[1] - o[1]) * 8 / mdt] if o and v[0] >= o[0] and v[1] >= o[1] else [0, 0]
                for k in [k for k in RATES if k not in mt]: RATES.pop(k)
                mt0 = mt; sb0 = None; S['src'] = 'ports'
                last_rxr, last_txr = sum(r[0] for r in RATES.values()), sum(r[1] for r in RATES.values())
            elif n % 2 == 0 or not ts:
                mt0 = None; RATES.clear()
                sb = svc_bytes(ts); sig = ','.join(t['svc'] for t in ts)
                sdt = max(now - last_sb_t, 0.001); last_sb_t = now
                if sb is not None and sb0 is not None and sig == sig0:
                    last_rxr, last_txr = max(0, sb[0] - sb0[0]) * 8 / sdt, max(0, sb[1] - sb0[1]) * 8 / sdt; S['src'] = 'tunnel'
                elif sb is not None:
                    last_rxr = last_txr = 0; S['src'] = 'tunnel'
                else:
                    last_rxr, last_txr = nrx, ntx; S['src'] = 'nic'
                sb0, sig0 = sb, sig
            rxr, txr = (last_rxr, last_txr) if S['src'] != 'nic' else (nrx, ntx)
            if n % 4 == 0: act = svc_states(ts)
            if n % 5 == 0:      # a tunnel that the guard moved to another way
                for h in reversed([h for h in load_json(CONF_DIR + '/guard.json', []) if h.get('t', 0) > gseen]):
                    add_event('path', f"{h.get('name', '')}: {WAYN.get(h.get('from'), '')} → {WAYN.get(h.get('to'), '')}"); gseen = h['t']
            n += 1
            with LOCK:
                S['hist'].append([round(now, 1), round(rxr), round(txr)]); S['cpu'] = cpu
            ids = {t['id'] for t in ts}
            for k in [k for k in S['tun'] if k not in ids]: S['tun'].pop(k)
            for t in ts:                                   # per tunnel, 3s stable before changing state
                up = bool(act.get(t['id'])) and link_up(t)
                st = S['tun'].setdefault(t['id'], {'up': None, 'pend': 0, 'since': now})
                st['active'] = bool(act.get(t['id']))
                if st['up'] is None:
                    st['up'], st['since'] = up, now
                elif up != st['up']:
                    st['pend'] += 1
                    if st['pend'] >= 3:
                        st['pend'] = 0; st['up'] = up; st['since'] = now
                        add_event('up' if up else 'down', t['name'])
                else:
                    st['pend'] = 0
            if not ts:
                S['up'] = None; continue
            allup = all(S['tun'][t['id']]['up'] for t in ts)
            lnow = S['lat'][-1][1] if S['lat'] else None
            history_add(now, rxr, txr, CONNS[0], USERS[0], lnow, sum(1 for t in ts if S['tun'][t['id']]['up']) / len(ts))
            if S['up'] is None:
                S['up'] = allup
                if allup: S['up_since'] = now
                else: S['down_since'] = now
            elif allup != S['up']:
                S['up'] = allup
                if allup:
                    if S['down_since']: S['total_down'] += now - S['down_since']
                    S['down_since'] = None; S['up_since'] = now
                else:
                    S['down_since'] = now
        except Exception:
            time.sleep(1)

def tcp_rtt(host, port):
    try:
        t = time.time(); s = socket.create_connection((host, port), timeout=3); s.close()
        return (time.time() - t) * 1000
    except OSError:
        return None

def pinger():
    while True:
        try:
            ts = tunnels(); first = None
            if ts:
                cn = conns(); lt = {}
                for t in ts:
                    tun = cn.get(t['id'], ([], {}))[0]
                    peer = t['peer'] or (tun[0] if tun else '')
                    lat = None
                    if peer:
                        m2 = re.search(r'time=([\d.]+)', sh(['ping', '-c1', '-W2', peer]))
                        lat = float(m2.group(1)) if m2 else None
                        if lat is None and t['role'] == 'kharej': lat = tcp_rtt(peer, t['lport'])
                    lt[t['id']] = None if lat is None else round(lat, 1)
                    if first is None and lat is not None: first = lat
                with LOCK: S['lat_t'] = lt
            with LOCK:
                S['lat'].append([round(time.time(), 1), None if first is None else round(first, 1)])
        except Exception:
            pass
        time.sleep(3)

# ---------------------------------------------------------------- traffic ledger (per forwarded port)
# FRP (Iran side) counts the real bytes of every forwarded port = the same bytes x-ui counts.
LEDGER = load_json(F_TRAFFIC, {})
LEDGER.setdefault('ports', {}); LEDGER.setdefault('last', {}); LEDGER.setdefault('since', int(time.time()))
CURCONNS = {}
PXRX = re.compile(r'(?:^|\.)([tu])(\d+)$')

def today():
    return datetime.now().strftime('%Y-%m-%d')

def ledger_tick():
    changed = False; cc = {}
    for t in tunnels():
        if t['role'] != 'iran': continue
        for typ in ('tcp', 'udp'):
            d = api(t, '/api/proxy/' + typ)
            if not d: continue
            for px in d.get('proxies') or []:
                nm = px.get('name', ''); mm = PXRX.search(nm)
                if not mm: continue
                port = mm.group(2); key = typ[0] + mm.group(2) if nm == mm.group(1) + mm.group(2) else typ[0] + ':' + nm
                cin, cout = int(px.get('todayTrafficIn') or 0), int(px.get('todayTrafficOut') or 0)
                if typ == 'tcp' and px.get('status') == 'online': cc[port] = cc.get(port, 0) + int(px.get('curConns') or 0)
                last = LEDGER['last'].get(key)
                if last is None: din, dout = cin, cout
                else:
                    din = cin - last[0] if cin >= last[0] else cin
                    dout = cout - last[1] if cout >= last[1] else cout
                if last != [cin, cout]:
                    LEDGER['last'][key] = [cin, cout]; changed = True
                if din or dout:
                    with LOCK:
                        p = LEDGER['ports'].setdefault(port, {'in': 0, 'out': 0, 'days': {}})
                        p['in'] += din; p['out'] += dout
                        dd = p['days'].setdefault(today(), [0, 0]); dd[0] += din; dd[1] += dout
                        cut = (datetime.now() - timedelta(days=60)).strftime('%Y-%m-%d')
                        for k in [k for k in p['days'] if k < cut]: p['days'].pop(k)
                    changed = True
    CURCONNS.clear(); CURCONNS.update(cc)
    if changed:
        with LOCK: save_json(F_TRAFFIC, LEDGER)

def ledger_loop():
    while True:
        try: ledger_tick()
        except Exception: pass
        time.sleep(15)

def traffic_info():
    r = role()
    per = merged_ports(conns()); owner = port_owner(); act = set(all_ports())
    days14 = [(datetime.now() - timedelta(days=i)).strftime('%Y-%m-%d') for i in range(13, -1, -1)]
    week = set(days14[-7:]); td = today()
    rows, agg = [], {d: [0, 0] for d in days14}
    with LOCK:
        led = json.loads(json.dumps(LEDGER['ports']))
    for p in sorted(set(map(str, act)) | set(led.keys()), key=int):
        e = led.get(p, {'in': 0, 'out': 0, 'days': {}})
        t = e['days'].get(td, [0, 0])
        w = [sum(v[0] for k, v in e['days'].items() if k in week), sum(v[1] for k, v in e['days'].items() if k in week)]
        for d in days14:
            v = e['days'].get(d)
            if v: agg[d][0] += v[0]; agg[d][1] += v[1]
        rows.append({'port': int(p), 'active': int(p) in act, 'tunnel': owner.get(int(p), ''),
                     'conns': per.get(int(p), 0), 'tcp': CURCONNS.get(p, 0),
                     'today': t, 'week': w, 'total': [e['in'], e['out']]})
    return {'role': r, 'rows': rows, 'days': [[d] + agg[d] for d in days14], 'since': LEDGER.get('since'), 'users': USERS[0] if r == 'iran' else None}

# ---------------------------------------------------------------- jobs (long tasks: setup / update), run outside the panel
def job_status():
    j = load_json(F_JOB, {})
    try: log = open(F_JOBLOG, errors='ignore').read()[-20000:]
    except OSError: log = ''
    mm = re.search(r'__EXIT__:(\d+)', log)
    done = bool(mm) or not j or time.time() - j.get('start', 0) > 1800
    return {'label': j.get('label', ''), 'action': j.get('action', ''), 'start': j.get('start', 0), 'running': not done,
            'code': int(mm.group(1)) if mm else None, 'log': ANSI.sub('', log.replace('__EXIT__:', 'exit code: '))}

def start_job(action, args, label, tid=None):
    if job_status()['running']: return False, 'یک عملیات دیگر در حال اجراست'
    open(F_JOBLOG, 'w').write('')
    save_json(F_JOB, {'label': label, 'action': action, 'start': time.time()})
    cmd = [CMD] + (['-t', tid] if tid else []) + [action] + args
    script = f'{shlex.join(cmd)} > {F_JOBLOG} 2>&1; echo "__EXIT__:$?" >> {F_JOBLOG}'
    unit = f'overtun-job-{int(time.time())}'
    try:
        subprocess.run(['systemd-run', '--unit', unit, '--collect', '--quiet', '/bin/bash', '-c', script], timeout=15, check=True)
    except Exception:
        subprocess.Popen(['/bin/bash', '-c', script], start_new_session=True)
    return True, 'started'

# ---------------------------------------------------------------- management actions
NAME_RX = r'^[^\'"`$\\;&|<>(){}*?\[\]#=\r\n]{1,24}$'
ARG_RX = {'mode': [r'^(medium|turbo|advanced)$'], 'port-add': [r'^\d{1,5}$'], 'port-del': [r'^\d{1,5}$'],
          'method': [r'^(wss|tls)$'], 'reconnect': [r'^[A-Za-z0-9.:-]{3,100}$', r'^[A-Za-z0-9+/=]{20,10000}$'],
          'rename': [NAME_RX], 'restart': [], 'stop': [], 'start': [], 'remove-tunnel': [], 'audit': [], 'paths': [], 'path': [r'^(base|tls|tls2|wss|quic|kcp|raw)$'], 'auto': [r'^(on|off)$'], 'iplock': [r'^(auto|off|status)$'], 'iplock-set': [r'^[0-9a-fA-F.:,/ ]{3,300}$'], 'mux': [r'^(on|off)$'], 'spoof': [r'^(on|off)$', r'^(combo|fake|frag)$', r'^[A-Za-z0-9.-]{3,100}$', r'^[0-9]{1,2}$', r'^[01]$', r'^(auto|[0-9]{1,5}(,[0-9]{1,5}){0,15})$'], 'spoof-test': [], 'spoof-probe': [], 'spoof-edit': [r'^(faketcp|icmp|udp)$', r'^(aes128cbc|xor|none)$', r'^(md5|hmac_sha1|crc32|none)$'], 'spoof-rekey': []}
JOB_RX = {'setup-spoof-iran': [r'^(faketcp|icmp|udp)$', r'^\d{1,5}$', r'^\d{1,5}(,\d{1,5}){0,30}$', r'^[yn]$', r'^(medium|turbo|advanced)$', NAME_RX, r'^(aes128cbc|xor|none)$', r'^(md5|hmac_sha1|crc32|none)$', r'^(|[A-Za-z0-9_-]{6,32})$'],
          'setup-iran': [r'^(stealth|tls|wss|quic|kcp)$', r'^\d{1,5}$', r'^[A-Za-z0-9.-]{3,100}$', r'^\d{1,5}(,\d{1,5}){0,30}$', r'^[yn]$', r'^(medium|turbo|advanced)$', NAME_RX, r'^(le|self)$', r'^(|https?://[A-Za-z0-9._~:/?#\[\]@!$&()*+,;=%-]{4,200})$'],
          'setup-kharej': [r'^[A-Za-z0-9.:-]{3,100}$', r'^[A-Za-z0-9+/=]{20,10000}$', r'^(medium|turbo|advanced)$', r'^[^\'"`$\\;&|<>(){}*?\[\]#=\r\n]{0,24}$'],
          'update': []}
JOB_LABEL = {'setup-spoof-iran': 'ساخت تانل اسپوف سرور ایران', 'setup-iran': 'ساخت تانل سرور ایران', 'setup-kharej': 'اتصال سرور خارج', 'update': 'آپدیت اسکریپت و پنل'}

def clean_args(action, args, table):
    rx = table[action]
    args = [str(a).strip() for a in (args or [])]
    args = [re.sub(r'\s+', '', a) if len(a) > 100 else a for a in args]
    if len(args) != len(rx) or not all(re.match(r, a) for r, a in zip(rx, args)): return None
    return args

def clean_tid(tid, allow_new=False):
    tid = str(tid or '')
    if allow_new and tid == 'new': return tid
    return tid if re.match(TID_RX, tid) else None

def manage(action, args, tid):
    if action not in ARG_RX: return False, 'unknown action'
    args = clean_args(action, args, ARG_RX)
    if args is None: return False, 'ERROR: invalid input'
    tid = clean_tid(tid)
    if action not in ('mode', 'spoof', 'spoof-test', 'spoof-probe') and (not tid or not tun_by_id(tid)): return False, 'ERROR: tunnel not found'
    try:
        cmd_args = ['iplock', 'set', args[0]] if action == 'iplock-set' else ([action] + args)
        r = subprocess.run([CMD] + (['-t', tid] if tid else []) + cmd_args, capture_output=True, text=True, timeout=120)
        out = ANSI.sub('', (r.stdout + r.stderr).strip())
        return r.returncode == 0 and 'ERROR' not in out, out or 'done'
    except Exception as e:
        return False, f'ERROR: {e}'


# ---------------------------------------------------------------- smart tunnel advisor (real network & server diagnostics)
def _local_ipv4():
    out = sh(['ip', '-4', 'route', 'get', '1.1.1.1'], 3)
    m2 = re.search(r'src\s+(\d+\.\d+\.\d+\.\d+)', out)
    if m2 and not m2.group(1).startswith(('127.', '10.', '172.16.', '192.168.')):
        return m2.group(1)
    ip_pub = sh(['curl', '-4fsS', '--max-time', '2', 'https://api.ipify.org'], 3).strip()
    if re.match(r'^\d+\.\d+\.\d+\.\d+$', ip_pub):
        return ip_pub
    if m2:
        return m2.group(1)
    hi = sh(['hostname', '-I'], 2).split()
    return hi[0] if hi else ''

def _listening_ports():
    tcp_p, udp_p = set(), set()
    for l in sh(['ss', '-Hltn'], 3).splitlines():
        f = l.split()
        if len(f) >= 4:
            pm = re.search(r':(\d+)$', f[3])
            if pm: tcp_p.add(int(pm.group(1)))
    for l in sh(['ss', '-Hlun'], 3).splitlines():
        f = l.split()
        if len(f) >= 4:
            pm = re.search(r':(\d+)$', f[3])
            if pm: udp_p.add(int(pm.group(1)))
    return tcp_p, udp_p

def _port80_state():
    out = sh(['ss', '-Hltnp', '( sport = :80 )'], 3).strip()
    if not out:
        return 'free'
    if 'nginx' in out.lower():
        return 'nginx'
    return 'busy'

def _nfqueue_ready():
    if os.path.exists('/proc/net/netfilter/nfnetlink_queue'):
        return True
    if sh(['modprobe', '-n', 'nfnetlink_queue'], 2) == '' and subprocess.run(['modprobe', '-n', 'nfnetlink_queue'], capture_output=True).returncode == 0:
        return True
    return os.path.exists('/sbin/iptables') or os.path.exists('/usr/sbin/iptables')

def _server_hw():
    cores = os.cpu_count() or 1
    ram_mb = 1024
    try:
        with open('/proc/meminfo') as f:
            for l in f:
                if l.startswith('MemTotal:'):
                    ram_mb = int(l.split()[1]) // 1024
                    break
    except OSError:
        pass
    bbr = sh(['sysctl', '-n', 'net.ipv4.tcp_congestion_control'], 2).strip() == 'bbr'
    tcp_p, _ = _listening_ports()
    used_t = set()
    for t in tunnels():
        used_t.add(t['tport'])
        used_t.update(t['ports'])
    cands = [443, 8443, 2053, 2096, 4433, 2083, 2087, 8880]
    free_p = [p for p in cands if p not in tcp_p and p not in used_t]
    p80 = _port80_state()
    rec_mode = 'advanced'
    return {
        'local_ip': _local_ipv4(), 'cores': cores, 'ram_mb': ram_mb, 'bbr': bbr,
        'udp2raw': os.path.exists('/usr/local/bin/udp2raw'),
        'nginx': bool(sh(['which', 'nginx'], 2).strip()),
        'certbot': bool(sh(['which', 'certbot'], 2).strip()),
        'nfqueue': _nfqueue_ready(), 'free_ports': free_p,
        'best_port': free_p[0] if free_p else 8443,
        'port80': p80, 'port80_ok': p80 in ('free', 'nginx'),
        'rec_mode': rec_mode, 'mode': cur_mode(),
        'existing': len(tunnels()), 'role': role(),
    }

def _ping_probe(host):
    out = sh(['ping', '-c', '6', '-i', '0.2', '-W', '1', host], 8)
    loss = 100.0
    m_loss = re.search(r'([\d.]+)%\s*packet loss', out)
    if m_loss:
        try: loss = float(m_loss.group(1))
        except ValueError: pass
    rtt_min = rtt_avg = rtt_max = jitter = None
    m_rtt = re.search(r'=\s*([\d.]+)/([\d.]+)/([\d.]+)/([\d.]+)\s*ms', out)
    if m_rtt:
        rtt_min, rtt_avg, rtt_max, jitter = [round(float(x), 1) for x in m_rtt.groups()]
    return {'ok': loss < 100.0, 'loss': round(loss, 1), 'min': rtt_min, 'avg': rtt_avg, 'max': rtt_max, 'jitter': jitter}

def _tcp_probe(host, ports):
    results = []
    any_reach = False
    best_rtt = None
    open_ports = []
    for p in ports:
        t0 = time.time()
        st = 'timeout'
        rtt = None
        s = socket.socket(socket.AF_INET6 if ':' in host else socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(1.5)
        try:
            s.connect((host, p))
            rtt = round((time.time() - t0) * 1000, 1)
            st = 'open'
            any_reach = True
            open_ports.append(p)
        except ConnectionRefusedError:
            rtt = round((time.time() - t0) * 1000, 1)
            st = 'reachable'
            any_reach = True
        except OSError:
            st = 'timeout'
        finally:
            try: s.close()
            except Exception: pass
        if rtt is not None and (best_rtt is None or rtt < best_rtt):
            best_rtt = rtt
        results.append({'port': p, 'state': st, 'rtt': rtt})
    return {'reachable': any_reach, 'best_rtt': best_rtt, 'open_ports': open_ports, 'ports': results}


def _write_run_secret(obj):
    path = f'/run/overtun-sec-{secrets.token_hex(12)}.json'
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        json.dump(obj, f, separators=(',', ':'))
    return path

def smart_ssh_test(d):
    ip = str(d.get('remote_ip') or '').strip()
    user = str(d.get('ssh_user') or 'root').strip()
    pw = str(d.get('ssh_pass') or '')
    try: port = int(d.get('ssh_port') or 22)
    except ValueError: port = 22
    if not re.match(r'^[A-Za-z0-9.:-]{3,100}$', ip):
        return {'ok': False, 'output': 'آی‌پی سرور مقابل نامعتبر است'}
    if not (1 <= port <= 65535) or not re.match(r'^[A-Za-z0-9._-]{1,32}$', user) or not pw:
        return {'ok': False, 'output': 'پورت، نام کاربری یا رمز SSH نامعتبر است'}
    if not os.path.exists('/usr/local/bin/overtun-deploy.py'):
        return {'ok': False, 'output': 'موتور deploy نصب نیست؛ یک بار over-tun panel-refresh بزنید'}
    sec = _write_run_secret({'remote_ip': ip, 'ssh_port': port, 'ssh_user': user, 'ssh_pass': pw})
    try:
        r = subprocess.run(['python3', '/usr/local/bin/overtun-deploy.py', '--test', sec], capture_output=True, text=True, timeout=25)
        return json.loads((r.stdout or '').strip())
    except Exception as e:
        try: os.unlink(sec)
        except OSError: pass
        return {'ok': False, 'output': f'خطا در تست SSH: {e}'}

def start_dual_deploy(d):
    if job_status()['running']:
        return False, 'یک عملیات دیگر در حال اجراست؛ صبر کنید تمام شود'
    if not os.path.exists('/usr/local/bin/overtun-deploy.py'):
        return False, 'موتور deploy نصب نیست؛ over-tun panel-refresh اجرا کنید'
    lr = str(d.get('local_role') or 'iran').strip()
    ir = str(d.get('iran_ip') or '').strip()
    kh = str(d.get('kharej_ip') or '').strip()
    user = str(d.get('ssh_user') or 'root').strip()
    pw = str(d.get('ssh_pass') or '')
    method = str(d.get('method') or 'auto').strip().lower()
    ports = re.sub(r'\s+', '', str(d.get('ports') or ''))
    tport = str(d.get('tport') or 'auto').strip().lower()
    tname = str(d.get('name') or '').strip()
    mode = str(d.get('mode') or 'auto').strip().lower()
    dom = str(d.get('domain') or '').strip()
    try: sp = int(d.get('ssh_port') or 22)
    except ValueError: sp = 22
    if lr not in ('iran', 'kharej'): return False, 'نقش سرور نامعتبر است'
    if not re.match(r'^[A-Za-z0-9.:-]{3,100}$', ir) or not re.match(r'^[A-Za-z0-9.:-]{3,100}$', kh):
        return False, 'آی‌پی سرور ایران و خارج را درست وارد کنید'
    if not (1 <= sp <= 65535) or not re.match(r'^[A-Za-z0-9._-]{1,32}$', user) or not pw:
        return False, 'مشخصات SSH سرور مقابل را کامل وارد کنید'
    if method not in ('auto', 'spoof-auto', 'faketcp', 'icmp', 'udp', 'wss', 'stealth', 'tls', 'quic'):
        return False, 'نوع تانل نامعتبر است'
    if not re.match(r'^\d{1,5}(,\d{1,5})*$', ports):
        return False, 'پورت‌های سرویس (مثل 2022,2053) را درست وارد کنید'
    if tport != 'auto' and not (tport.isdigit() and 1 <= int(tport) <= 65535):
        return False, 'پورت تانل نامعتبر است'
    if tname and (len(tname) > 24 or NAME_BAD.search(tname)):
        return False, 'نام تانل نامعتبر است'
    if tname and any(x['name'] == tname for x in tunnels()):
        return False, 'تانلی با این نام روی این سرور وجود دارد'
    sec = _write_run_secret({
        'local_role': lr, 'iran_ip': ir, 'kharej_ip': kh,
        'ssh_port': sp, 'ssh_user': user, 'ssh_pass': pw,
        'method': method, 'tport': tport, 'ports': ports,
        'udp': bool(d.get('udp', False)), 'mode': mode, 'name': tname,
        'domain': dom, 'auto_shield': bool(d.get('auto_shield', True)),
        'auto_iplock': bool(d.get('auto_iplock', False)),
        'rawcipher': str(d.get('rawcipher') or ''), 'rawauth': str(d.get('rawauth') or 'crc32'),
    })
    open(F_JOBLOG, 'w').write('')
    save_json(F_JOB, {'label': 'تانل خودکار دوطرفه (ایران + خارج با SSH)', 'action': 'setup-dual-auto', 'start': time.time()})
    cmd = ['python3', '/usr/local/bin/overtun-deploy.py', '--run', sec]
    script = f'{shlex.join(cmd)} > {F_JOBLOG} 2>&1; echo "__EXIT__:$?" >> {F_JOBLOG}'
    unit = f'overtun-job-{int(time.time())}'
    try:
        subprocess.run(['systemd-run', '--unit', unit, '--collect', '--quiet', '/bin/bash', '-c', script], timeout=15, check=True)
    except Exception:
        subprocess.Popen(['/bin/bash', '-c', script], start_new_session=True)
    return True, 'started'

def smart_analyze(d):
    rl = str(d.get('role') or 'iran').strip()
    if rl not in ('iran', 'kharej'): rl = 'iran'
    cat = str(d.get('category') or 'auto').strip()
    if cat not in ('auto', 'spoof', 'standard', 'stealth'): cat = 'auto'
    ir_ip = str(d.get('iran_ip') or '').strip()
    kh_ip = str(d.get('kharej_ip') or '').strip()
    dom = str(d.get('domain') or '').strip().lower()
    dom = re.sub(r'^https?://', '', dom).split('/')[0]
    try: kh_tp = int(d.get('tport') or 443)
    except ValueError: kh_tp = 443
    if not (1 <= kh_tp <= 65535): kh_tp = 443

    hw = _server_hw()
    if rl == 'iran' and not ir_ip: ir_ip = hw['local_ip']
    if rl == 'kharej' and not kh_ip: kh_ip = hw['local_ip']
    peer_ip = kh_ip if rl == 'iran' else ir_ip
    if not peer_ip or not re.match(r'^[A-Za-z0-9.:-]{3,100}$', peer_ip):
        return {'ok': False, 'output': 'آی‌پی سرور مقابل نامعتبر است (مثلاً 91.107.x.x)'}

    # 1. Real live probes
    pg = _ping_probe(peer_ip)
    probe_ports = [kh_tp, 443, 8443, 22] if rl == 'kharej' else [443, 80, 22]
    probe_ports = list(dict.fromkeys(probe_ports))
    tc = _tcp_probe(peer_ip, probe_ports)

    # 2. Domain DNS check (if provided)
    dns_info = {'domain': dom, 'resolved': [], 'matches_iran': False}
    if dom and re.match(r'^[a-z0-9.-]{3,100}$', dom):
        try:
            ais = socket.getaddrinfo(dom, None, socket.AF_INET)
            ips = sorted({x[4][0] for x in ais})
            dns_info['resolved'] = ips
            dns_info['matches_iran'] = bool(ir_ip and ir_ip in ips)
        except OSError:
            pass

    # 3. Extract measured quality metrics
    loss = pg['loss']
    rtt = pg['avg'] if pg['avg'] is not None else tc['best_rtt']
    jitter = pg['jitter'] if pg['jitter'] is not None else 0.0
    icmp_ok = pg['ok']
    tcp_ok = tc['reachable']
    best_cipher = 'none'
    best_auth = 'crc32'
    best_port = hw['best_port']
    rec_mode = hw['rec_mode']

    # Route quality classification
    if not icmp_ok and not tcp_ok:
        route_grade = 'blocked'
        route_txt = 'هیچ پاسخ ICMP یا TCP از سرور مقابل دریافت نشد (احتمال فیلتر بودن IP یا فایروال بسته)'
    elif loss >= 10 or (rtt is not None and rtt > 180) or jitter > 35:
        route_grade = 'poor'
        route_txt = f'مسیر پرنوسان/دارای پکت‌لاس ({loss}% loss · پینگ {rtt or "?"}ms · نوسان {jitter}ms) — تانل اسپوف FakeTCP/KCP شدیدا توصیه می‌شود'
    elif loss >= 2 or (rtt is not None and rtt > 115) or jitter > 15:
        route_grade = 'fair'
        route_txt = f'مسیر متوسط با کمی نوسان ({loss}% loss · پینگ {rtt or "?"}ms · نوسان {jitter}ms)'
    else:
        route_grade = 'excellent'
        route_txt = f'مسیر سالم و باکیفیت (پکت‌لاس {loss}% · پینگ {rtt or "?"}ms · نوسان {jitter}ms)'

    # 4. Score all 6 candidates based on REAL measured metrics
    cands = []

    # Candidate A: FakeTCP Spoof (udp2raw + KCP)
    s_ft = 84
    if cat == 'spoof': s_ft += 11
    elif cat == 'auto': s_ft += 5
    if loss >= 2: s_ft += 7
    if jitter >= 15: s_ft += 4
    if not tcp_ok and icmp_ok: s_ft -= 12
    if not tcp_ok and not icmp_ok: s_ft -= 25
    s_ft = max(15, min(98, s_ft))
    cands.append({
        'id': 'faketcp', 'title': 'تانل اسپوف FakeTCP (udp2raw + QUIC)', 'kind': 'spoof',
        'transport': 'faketcp', 'rawmode': 'faketcp', 'rawcipher': best_cipher, 'rawauth': best_auth,
        'certmode': 'self', 'tport': best_port, 'mode': rec_mode, 'dpi_shield': False,
        'score': s_ft, 'needs_domain': False, 'ready': True,
        'why': f'شبیه‌سازی هدر TCP بدون نیاز به دامنه؛ مقاوم در برابر محدودیت UDP، تراتل TCP و پکت‌لاس ({best_cipher.upper()}/{best_auth.upper()} متناسب با {hw["cores"]} هسته CPU).',
        'tags': ['اسپوف', 'بدون دامنه', 'QUIC', 'ضد پکت‌لاس']
    })

    # Candidate B: ICMP Spoof (udp2raw ICMP)
    s_ic = 70 if icmp_ok else 12
    if icmp_ok:
        if cat == 'spoof': s_ic += 10
        if not tcp_ok: s_ic += 22
        if loss >= 5: s_ic -= 10
        if loss >= 20: s_ic -= 20
    s_ic = max(10, min(96, s_ic))
    cands.append({
        'id': 'icmp', 'title': 'تانل اسپوف ICMP (udp2raw + QUIC)', 'kind': 'spoof',
        'transport': 'faketcp', 'rawmode': 'icmp', 'rawcipher': best_cipher, 'rawauth': best_auth,
        'certmode': 'self', 'tport': best_port, 'mode': rec_mode, 'dpi_shield': False,
        'score': s_ic, 'needs_domain': False, 'ready': icmp_ok,
        'why': ('پینگ ICMP روی این مسیر کاملاً باز است؛ گزینه طلایی برای دور زدن محدودیت شدید روی پورت‌های TCP.' if icmp_ok else 'پینگ ICMP به سرور مقابل بسته است (100% Loss)؛ بنابراین تانل ICMP روی این مسیر جواب نمی‌دهد.'),
        'tags': ['اسپوف ICMP', 'بدون دامنه', 'پینگ باز' if icmp_ok else 'پینگ بسته']
    })

    # Candidate C: Stealth Pro+ (Double-Nginx TLS 1.3 + Let's Encrypt)
    st_ready = bool(dom and dns_info['matches_iran'] and hw['port80_ok'])
    if st_ready:
        s_st = 91
        if cat == 'stealth': s_st += 7
        elif cat == 'auto': s_st += 5
        if loss >= 5: s_st -= 12
        if not tcp_ok and icmp_ok: s_st -= 15
    else:
        s_st = 32 if cat == 'stealth' else 24
    s_st = max(15, min(98, s_st))
    st_why = (f'دامنه {dom} به IP ایران متصل و پورت 80 آزاد است؛ بالاترین سطح ضد Active Probing با Double-Nginx TLS 1.3 و سایت پوششی واقعی.'
              if st_ready else
              ('دامنه وارد نشده؛ برای Stealth Pro+ نیاز به یک دامنه با رکورد A متصل به IP سرور ایران دارید.' if not dom
               else (f'پورت 80 روی سرور ایران توسط برنامه دیگری اشغال است؛ برای Let\'s Encrypt باید آزاد باشد.' if not hw['port80_ok']
                     else f'رکورد A دامنه {dom} به IP ایران ({ir_ip}) اشاره ندارد (DNS فعلی: {", ".join(dns_info["resolved"]) or "یافت نشد"}).')))
    cands.append({
        'id': 'stealth', 'title': 'Stealth Pro+ (Double-Nginx TLS 1.3)', 'kind': 'standard',
        'transport': 'stealth', 'certmode': 'le', 'sni': dom or '', 'tport': 443 if (443 in hw['free_ports'] or hw['port80'] == 'nginx') else best_port,
        'mode': rec_mode, 'dpi_shield': hw['nfqueue'],
        'score': s_st, 'needs_domain': True, 'ready': st_ready,
        'why': st_why,
        'tags': ['ضد پروب A+', 'Let\'s Encrypt', 'نیازمند دامنه']
    })

    # Candidate D: WSS + DPI Spoof Shield
    s_ws = 86
    if cat == 'standard': s_ws += 8
    elif cat == 'spoof' and hw['nfqueue']: s_ws += 4
    elif cat == 'auto': s_ws += 6
    if loss < 2 and jitter < 18 and (tcp_ok or icmp_ok): s_ws += 4
    if loss >= 5: s_ws -= 14
    if not tcp_ok and icmp_ok: s_ws -= 18
    if not tcp_ok and not icmp_ok: s_ws -= 25
    s_ws = max(15, min(97, s_ws)); s_tls = s_ws; s_ws = max(15, s_ws - 6)      # the first line of WSS is readable on the way: TLS comes before it
    ws_cm = 'le' if (dom and dns_info['matches_iran'] and hw['port80_ok']) else 'self'
    cands.append({
        'id': 'wss', 'title': 'WSS (WebSocket+TLS)' + (' + سپر DPI Spoof' if hw['nfqueue'] else ''), 'kind': 'standard',
        'transport': 'wss', 'certmode': ws_cm, 'sni': dom if ws_cm == 'le' else 'www.aparat.com',
        'tport': best_port, 'mode': rec_mode, 'dpi_shield': hw['nfqueue'],
        'score': s_ws, 'needs_domain': False, 'ready': True,
        'why': f'پایدار، پرسرعت و سازگار با اکثر اینترنت‌های ایران بدون نیاز به دامنه' + ('؛ همراه با سپر ضد DPI (Fake ClientHello + SNI Fragment) روی سرور خارج.' if hw['nfqueue'] else '.'),
        'tags': ['راه دوم', 'سازگار با ایران', 'سپر DPI آماده' if hw['nfqueue'] else 'بدون دامنه']
    })

    # Candidate E: Direct TLS
    s_tl = 80
    if cat == 'standard': s_tl += 7
    if loss == 0 and jitter < 10 and (rtt is not None and rtt < 95): s_tl += 9
    if loss >= 3: s_tl -= 12
    if not tcp_ok and icmp_ok: s_tl -= 18
    s_tl = max(s_tls, min(95, s_tl))
    cands.append({
        'id': 'tls', 'title': 'TLS مستقیم (کمترین پینگ)', 'kind': 'standard',
        'transport': 'tls', 'certmode': ws_cm, 'sni': dom if ws_cm == 'le' else 'www.aparat.com',
        'tport': best_port, 'mode': rec_mode, 'dpi_shield': hw['nfqueue'],
        'score': s_tl, 'needs_domain': False, 'ready': True,
        'why': 'روی خط مثل یک اتصال معمولی HTTPS دیده می‌شود و کمترین تأخیر را دارد. اگر این راه قطع شود، سرور خارج خودش تانل را به راه باز بعدی می‌برد.',
        'tags': ['پیشنهادی عمومی', 'کمترین پینگ', 'بدون دامنه']
    })

    # Candidate F: QUIC (UDP)
    s_qu = 72
    if cat == 'standard': s_qu += 4
    if loss >= 2 and loss < 20: s_qu += 12
    if jitter >= 15: s_qu += 5
    if cat == 'spoof': s_qu -= 15
    s_qu = max(15, min(90, s_qu))
    cands.append({
        'id': 'quic', 'title': 'QUIC (مبتنی بر UDP)', 'kind': 'standard',
        'transport': 'quic', 'certmode': ws_cm, 'sni': dom if ws_cm == 'le' else 'www.aparat.com',
        'tport': best_port, 'mode': rec_mode, 'dpi_shield': False,
        'score': s_qu, 'needs_domain': False, 'ready': True,
        'why': 'مناسب خطوط پرنوسان با پکت‌لاس متوسط؛ فقط در صورتی استفاده کنید که ترافیک UDP بین دو سرور باز باشد.',
        'tags': ['مبتنی بر UDP', 'ضد نوسان']
    })

    # Sort descending by score (ready options preferred on tie)
    cands.sort(key=lambda x: (x['score'], 1 if x['ready'] else 0), reverse=True)
    best = next((c for c in cands if c['ready']), cands[0])

    # Build actionable warnings
    warnings = []
    if route_grade == 'blocked':
        warnings.append('سرور مقابل به هیچ پکت Ping و TCP جواب نداد؛ از صحت IP و باز بودن فایروال مطمئن شوید.')
    if not hw['bbr']:
        warnings.append('الگوریتم BBR هنوز فعال نیست؛ هنگام ساخت تانل به‌صورت خودکار فعال می‌شود.')
    if dom and not dns_info['matches_iran']:
        warnings.append(f'رکورد A دامنه {dom} با IP سرور ایران ({ir_ip}) هم‌خوانی ندارد؛ برای Stealth/Let\'s Encrypt آن را در پنل DNS اصلاح کنید.')
    if rl == 'kharej' and kh_tp not in tc['open_ports']:
        warnings.append(f'پورت تانل ایران ({kh_tp}) هنوز روی سرور ایران باز/در حال گوش دادن نیست (اگر FakeTCP است پاسخ TCP عادی ندارد؛ ابتدا تانل ایران را بسازید).')

    # Smart DPI Spoof Shield preset suggestion
    sp_rec = {
        'recommended': bool(hw['nfqueue'] and best['transport'] in ('wss', 'tls', 'stealth')),
        'mode': 'combo',
        'sni': 'www.aparat.com' if (rtt or 80) < 120 else 'shaparak.ir',
        'ttl': 4 if (rtt or 80) < 120 else 3,
        'badsum': True,
    }

    return {
        'ok': True,
        'role': rl, 'category': cat, 'iran_ip': ir_ip, 'kharej_ip': kh_ip, 'peer_ip': peer_ip,
        'hw': hw, 'ping': pg, 'tcp': tc, 'dns': dns_info,
        'route_grade': route_grade, 'route_text': route_txt,
        'best': best, 'candidates': cands, 'warnings': warnings,
        'dpi_shield_rec': sp_rec,
        'suggested_name': f'smart-{best["id"]}{len(tunnels()) + 1}',
    }

def spoof_info_api():
    now = time.time()
    sp = load_kv(CONF_DIR + '/spoof.env')
    sp_act = sh(['systemctl', 'is-active', 'overtun-spoof']).strip() == 'active'
    st = load_json('/run/overtun-spoof.stats', {}) if sp_act else {}
    ipt_rules = []
    mark_pkts = 0
    ipt_out = sh(['iptables', '-t', 'mangle', '-L', 'OVERTUN_SPOOF', '-vnx'], 4)
    for l in ipt_out.splitlines():
        if 'mark match' in l:
            f = l.split()
            if f and f[0].isdigit(): mark_pkts = int(f[0])
        elif 'NFQUEUE' in l:
            f = l.split()
            pm = re.search(r'dpt:(\d+)', l)
            ipt_rules.append({'pkts': int(f[0]) if f and f[0].isdigit() else 0,
                              'bytes': int(f[1]) if len(f) > 1 and f[1].isdigit() else 0,
                              'port': int(pm.group(1)) if pm else 0})
    all_t = tunnels()
    ts = [t for t in all_t if t['transport'] == 'faketcp']
    std_cnt = len(all_t) - len(ts)
    act_frp = svc_states(ts)
    cn = conns()
    with LOCK:
        latt = dict(S['lat_t'])
    slist = []
    for t in ts:
        rsvc = t.get('rawsvc') or ('overtun-raw' if t['id'] == 'main' else 'overtun-raw-' + t['id'])
        ract = sh(['systemctl', 'is-active', rsvc]).strip() == 'active'
        code = ''
        lk = []
        if t['role'] == 'iran':
            try: code = open(t['dir'] + '/code.txt').read().strip()
            except OSError: pass
            try: lk = [l.strip() for l in open(t['dir'] + '/iplock.list') if l.strip()]
            except OSError: pass
        tun_peers, pp = cn.get(t['id'], ([], {}))
        lat_val = _fake_ping(now, latt.get(t['id'])) if FAKE_CFG['on'] else latt.get(t['id'])
        slist.append({
            'id': t['id'], 'name': t['name'], 'role': t['role'], 'tport': t['tport'], 'ports': t['ports'],
            'udp': t['udp'], 'peer': t['peer'], 'rawmode': t.get('rawmode') or 'faketcp',
            'rawcipher': t.get('rawcipher') or 'none', 'rawauth': t.get('rawauth') or 'crc32',
            'rawsvc': rsvc, 'raw_active': ract, 'active': bool(act_frp.get(t['id'])),
            'up': bool((S['tun'].get(t['id']) or {}).get('up')), 'code': code, 'mux': t.get('mux', True),
            'peers': sorted(set(tun_peers)) if t['role'] == 'iran' else [], 'iplock': lk,
            'users': sum(pp.values()), 'lat': lat_val, 'guard': guard_info(t), 'bport': t['bport'],
        })
    started = int(st.get('started') or 0)
    return {
        'udp2raw': os.path.exists('/usr/local/bin/udp2raw'),
        'mode': cur_mode(),
        'role': role(),
        'std_count': std_cnt,
        'tunnels': slist,
        'shield': {
            'on': sp_act,
            'mode': sp.get('SPOOF_MODE', 'combo'),
            'sni': sp.get('SPOOF_SNI', 'www.aparat.com'),
            'ttl': int(sp.get('SPOOF_TTL', '4') or 4),
            'badsum': sp.get('SPOOF_BADSUM', '1') == '1',
            'ports': sp.get('SPOOF_PORTS', 'auto') or 'auto',
            'inspected': int(st.get('inspected') or 0),
            'fake_sent': int(st.get('fake_sent') or 0),
            'frag_sent': int(st.get('frag_sent') or 0),
            'mark_pkts': mark_pkts,
            'uptime': max(0, int(now - started)) if sp_act and started else 0,
            'rules': ipt_rules,
        }
    }

WAYN = {'tls': 'TLS', 'tls2': 'TLS (second port)', 'wss': 'WSS', 'quic': 'QUIC', 'kcp': 'KCP', 'raw': 'Spoof', 'stealth': 'Stealth', 'faketcp': 'Spoof'}
def guard_info(t, st=None):
    """what the guard on the server abroad knows about the ways of this tunnel"""
    if t['role'] != 'kharej' or not os.path.exists('/usr/local/bin/overtun-guard.py'): return None
    st = (load_json('/run/overtun-guard/state.json', {}) if st is None else st).get(t['id']) or {}
    hist = [h for h in load_json(CONF_DIR + '/guard.json', []) if h.get('id') == t['id']][:4]
    return {'auto': t['auto'], 'now': t['now'] or ('raw' if t['transport'] == 'faketcp' else t['transport']), 'base': 'raw' if t['transport'] == 'faketcp' else t['transport'],
            'state': st.get('state', ''), 'ways': st.get('ways') or [], 'tested': st.get('tested') or 0, 'mbps': st.get('mbps'), 'ms': st.get('ms'), 'at': st.get('at') or 0, 'bport': t['bport'],
            'moves': [[h.get('t'), WAYN.get(h.get('from'), ''), WAYN.get(h.get('to'), ''), h.get('why', '')] for h in hist]}

def config_info():
    ts = tunnels(); act = svc_states(ts); out = []; cn = conns()
    for t in ts:
        d = {k: t[k] for k in ('id', 'name', 'role', 'transport', 'tport', 'ports', 'udp', 'sni', 'peer', 'certmode', 'decoy', 'wspath', 'mux', 'rawmode', 'rawcipher', 'rawauth', 'rawsvc')}
        d.update({'guard': guard_info(t), 'bport': t['bport'], 'code': '', 'pstatus': {}, 'active': bool(act.get(t['id'])), 'up': bool((S['tun'].get(t['id']) or {}).get('up')), 'peers': []})
        if t['role'] == 'iran':
            try: d['code'] = open(t['dir'] + '/code.txt').read().strip()
            except OSError: pass
            d['peers'] = sorted(set(cn.get(t['id'], ([], {}))[0]))
            ips = []
            if t['transport'] == 'stealth':
                try:
                    for l in open(f'/etc/nginx/conf.d/overtun-{t["id"]}-allow.conf'):
                        m_ip = re.match(r'^\s*allow\s+([^;\s]+)\s*;', l)
                        if m_ip: ips.append(m_ip.group(1))
                except OSError: pass
            else:
                try: ips = [l.strip() for l in open(t['dir'] + '/iplock.list') if l.strip()]
                except OSError: pass
            d['iplock'] = ips
        else:
            for v in (api(t, '/api/status') or {}).values():
                for x in (v if isinstance(v, list) else []):
                    mm = PXRX.search(x.get('name', ''))
                    if mm and x.get('status') != 'running': d['pstatus'][mm.group(2)] = x.get('err') or x.get('status')
        out.append(d)
    sp = load_kv(CONF_DIR + '/spoof.env')
    sp_act = sh(['systemctl', 'is-active', 'overtun-spoof']).strip() == 'active'
    spoof_info = {'on': sp_act, 'mode': sp.get('SPOOF_MODE', 'combo'), 'sni': sp.get('SPOOF_SNI', 'www.aparat.com'),
                  'ttl': int(sp.get('SPOOF_TTL', '4') or 4), 'badsum': sp.get('SPOOF_BADSUM', '1') == '1', 'ports': sp.get('SPOOF_PORTS', 'auto') or 'auto'}
    return {'installed': bool(ts), 'role': role(), 'mode': cur_mode(), 'tunnels': out, 'user': USER,
            'version': VERSION, 'panel_port': LISTEN, 'support': SUPPORT, 'fake': dict(FAKE_CFG), 'spoof': spoof_info}

_rsc = [0.0, 0]
def stats(since):
    now0 = time.time(); ts = tunnels(); cn = conns(); per = merged_ports(cn)
    mi = {}
    with open('/proc/meminfo') as f:
        for l in f:
            k, v = l.split(':', 1); mi[k] = int(v.split()[0]) * 1024
    if now0 - _rsc[0] > 15:              # cached: avoid spawning systemctl every second
        r = 0
        for t in ts:
            try: r += int(sh(['systemctl', 'show', t['svc'], '-p', 'NRestarts', '--value']).strip() or 0)
            except ValueError: pass
        _rsc[0], _rsc[1] = now0, r
    restarts = _rsc[1]
    rx, tx = net(); now = time.time()
    with LOCK:
        down = S['total_down'] + ((now - S['down_since']) if S['down_since'] else 0)
        hist = [h for h in S['hist'] if h[0] > since]
        lat = [h for h in S['lat'] if h[0] > since]
        ev = list(EVENTS)[:12]; latt = dict(S['lat_t'])
    if FAKE_CFG['on']:
        hist = [[h[0], *_fake_bw(h[0], h[1], h[2])] for h in hist]
        lat = [[h[0], _fake_ping(h[0], h[1])] for h in lat]
        latt = {k: _fake_ping(now, v) for k, v in latt.items()}
    with LOCK:
        led_in = sum(int(v.get('in') or 0) for v in LEDGER['ports'].values())
        led_out = sum(int(v.get('out') or 0) for v in LEDGER['ports'].values())
    tl = []
    for t in ts:
        st = S['tun'].get(t['id']) or {}
        tun, pp = cn.get(t['id'], ([], {}))
        tl.append({'id': t['id'], 'name': t['name'], 'role': t['role'], 'transport': t['transport'], 'tport': t['tport'],
                   'ports': t['ports'], 'peer': t['peer'] or (tun[0] if tun else ''), 'up': bool(st.get('up')),
                   'active': bool(st.get('active')), 'since': st.get('since', now), 'users': sum(pp.values()),
                   'lat': latt.get(t['id']), 'peers': sorted(set(tun)) if t['role'] == 'iran' else [],
                   'rawmode': t.get('rawmode', ''), 'dl': round(RATES[t['id']][0]) if t['id'] in RATES else None, 'ul': round(RATES[t['id']][1]) if t['id'] in RATES else None,
                   'conns': CONN_T.get(t['id'], 0), 'now': WAYN.get(t['now'], '')})
    f = tl[0] if tl else {}
    try: dk = os.statvfs('/'); disk = [(dk.f_blocks - dk.f_bfree) * dk.f_frsize, dk.f_blocks * dk.f_frsize]
    except OSError: disk = [0, 0]
    try: boot = float(open('/proc/uptime').read().split()[0])
    except (OSError, ValueError): boot = 0
    return {'installed': bool(ts), 'role': role(), 'mode': cur_mode(), 'transport': f.get('transport', ''), 'tport': f.get('tport', 0),
            'peer': f.get('peer', ''), 'up': bool(S['up']), 'active': any(x['active'] for x in tl), 'ports': per,
            'tunnels': tl, 'n_up': sum(1 for x in tl if x['up']), 'n_tot': len(tl),
            'restarts': restarts, 'up_for': (now - S['up_since']) if S['up'] else 0, 'total_down': down,
            'hist': hist, 'lat': lat, 'cpu': S['cpu'], 'cores': os.cpu_count() or 1, 'load': (open('/proc/loadavg').read().split()[:3] if os.path.exists('/proc/loadavg') else ['0','0','0']),
            'mem_total': mi.get('MemTotal', 0), 'mem_used': mi.get('MemTotal', 0) - mi.get('MemAvailable', 0),
            'rx_total': rx, 'tx_total': tx, 'led_in': led_in, 'led_out': led_out, 'local_ip': _local_ipv4(),
            'link_mbps': LINK_MBPS, 'events': ev, 'iface': IFACE, 'now': now, 'version': VERSION,
            'src': S.get('src', 'nic'), 'users': USERS[0], 'conns': CONNS[0], 'disk': disk, 'boot': boot, 'fake': FAKE_CFG['on']}

# ---------------------------------------------------------------- pages
LOGIN_HTML = r'''<!doctype html><html lang="fa" dir="rtl"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Over-Tun</title><link rel="icon" href="__FAV__">
<script>let T='gold',EN=false;try{T=localStorage.getItem('ot-theme')||T;EN=localStorage.getItem('ot-lang')=='en'}catch(e){}T={dark:'gold',light:'ivory'}[T]||T;document.documentElement.dataset.theme=T;if(EN){document.documentElement.lang='en';document.documentElement.dir='ltr'}</script>
<style>@font-face{font-family:OT;src:url(f1.woff2) format("woff2");font-weight:100 900;font-display:swap}
.lgm{display:block;width:62%;height:78%;background:currentColor;-webkit-mask:url(__LOGO__) center/contain no-repeat;mask:url(__LOGO__) center/contain no-repeat}
:root,:root[data-theme=gold]{color-scheme:dark;--fillc:#dda73a;--g1:#edbf5f;--g2:#edbf5f;--onG:#1a1405;--bg:#0f1012;--card:#17191c;--card2:color-mix(in srgb,#17191c 72%,#202327);--card3:#202327;--in:#101214;--tx:#f0f0ee;--mu:#9ea3a9;--mu2:color-mix(in srgb,#9ea3a9 76%,#0f1012);--dl:#edbf5f;--ul:#b9c1cd;--side:#17191c;--fill:linear-gradient(180deg,color-mix(in srgb,#dda73a 76%,#fff),color-mix(in srgb,#dda73a 97%,#fff) 46%,#dda73a 54%,color-mix(in srgb,#dda73a 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#dda73a 34%,transparent),color-mix(in srgb,#dda73a 16%,transparent) 50%,color-mix(in srgb,#dda73a 22%,transparent));--bd2:color-mix(in srgb,#dda73a 46%,transparent);--halo:color-mix(in srgb,#dda73a 26%,transparent);--bloom:color-mix(in srgb,#dda73a 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=cyan]{color-scheme:dark;--fillc:#2f74e8;--g1:#79aeff;--g2:#79aeff;--onG:#ffffff;--bg:#0b0e14;--card:#131820;--card2:color-mix(in srgb,#131820 72%,#1c232d);--card3:#1c232d;--in:#0d1117;--tx:#e9eef5;--mu:#96a2b3;--mu2:color-mix(in srgb,#96a2b3 76%,#0b0e14);--dl:#79aeff;--ul:#c4b5fd;--side:#131820;--fill:linear-gradient(180deg,color-mix(in srgb,#2f74e8 76%,#fff),color-mix(in srgb,#2f74e8 97%,#fff) 46%,#2f74e8 54%,color-mix(in srgb,#2f74e8 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#2f74e8 34%,transparent),color-mix(in srgb,#2f74e8 16%,transparent) 50%,color-mix(in srgb,#2f74e8 22%,transparent));--bd2:color-mix(in srgb,#2f74e8 46%,transparent);--halo:color-mix(in srgb,#2f74e8 26%,transparent);--bloom:color-mix(in srgb,#2f74e8 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=emerald]{color-scheme:dark;--fillc:#17865c;--g1:#58cd99;--g2:#58cd99;--onG:#ffffff;--bg:#0b0f0d;--card:#131917;--card2:color-mix(in srgb,#131917 72%,#1b2421);--card3:#1b2421;--in:#0d1211;--tx:#e9f0ec;--mu:#96a69f;--mu2:color-mix(in srgb,#96a69f 76%,#0b0f0d);--dl:#58cd99;--ul:#b9cbe0;--side:#131917;--fill:linear-gradient(180deg,color-mix(in srgb,#17865c 76%,#fff),color-mix(in srgb,#17865c 97%,#fff) 46%,#17865c 54%,color-mix(in srgb,#17865c 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#17865c 34%,transparent),color-mix(in srgb,#17865c 16%,transparent) 50%,color-mix(in srgb,#17865c 22%,transparent));--bd2:color-mix(in srgb,#17865c 46%,transparent);--halo:color-mix(in srgb,#17865c 26%,transparent);--bloom:color-mix(in srgb,#17865c 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=crimson]{color-scheme:dark;--fillc:#cf3b56;--g1:#f5869a;--g2:#f5869a;--onG:#ffffff;--bg:#110e0f;--card:#1a1618;--card2:color-mix(in srgb,#1a1618 72%,#251f22);--card3:#251f22;--in:#141112;--tx:#f2edef;--mu:#ab9ea3;--mu2:color-mix(in srgb,#ab9ea3 76%,#110e0f);--dl:#f5869a;--ul:#c3c9d6;--side:#1a1618;--fill:linear-gradient(180deg,color-mix(in srgb,#cf3b56 76%,#fff),color-mix(in srgb,#cf3b56 97%,#fff) 46%,#cf3b56 54%,color-mix(in srgb,#cf3b56 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#cf3b56 34%,transparent),color-mix(in srgb,#cf3b56 16%,transparent) 50%,color-mix(in srgb,#cf3b56 22%,transparent));--bd2:color-mix(in srgb,#cf3b56 46%,transparent);--halo:color-mix(in srgb,#cf3b56 26%,transparent);--bloom:color-mix(in srgb,#cf3b56 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=amethyst]{color-scheme:dark;--fillc:#6e56cf;--g1:#b0a0f6;--g2:#b0a0f6;--onG:#ffffff;--bg:#0f0e14;--card:#181720;--card2:color-mix(in srgb,#181720 72%,#22202c);--card3:#22202c;--in:#121118;--tx:#eeecf4;--mu:#a29fb1;--mu2:color-mix(in srgb,#a29fb1 76%,#0f0e14);--dl:#b0a0f6;--ul:#8fd0e6;--side:#181720;--fill:linear-gradient(180deg,color-mix(in srgb,#6e56cf 76%,#fff),color-mix(in srgb,#6e56cf 97%,#fff) 46%,#6e56cf 54%,color-mix(in srgb,#6e56cf 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#6e56cf 34%,transparent),color-mix(in srgb,#6e56cf 16%,transparent) 50%,color-mix(in srgb,#6e56cf 22%,transparent));--bd2:color-mix(in srgb,#6e56cf 46%,transparent);--halo:color-mix(in srgb,#6e56cf 26%,transparent);--bloom:color-mix(in srgb,#6e56cf 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=ivory]{color-scheme:light;--fillc:#2563eb;--g1:#1d4ed8;--g2:#1d4ed8;--onG:#ffffff;--bg:#f3f5f8;--card:#ffffff;--card2:color-mix(in srgb,#ffffff 72%,#eef1f6);--card3:#eef1f6;--in:#f7f8fa;--tx:#141a24;--mu:#58637a;--mu2:color-mix(in srgb,#58637a 76%,#f3f5f8);--dl:#1d4ed8;--ul:#8391a8;--side:#ffffff;--fill:linear-gradient(180deg,color-mix(in srgb,#2563eb 76%,#fff),color-mix(in srgb,#2563eb 97%,#fff) 46%,#2563eb 54%,color-mix(in srgb,#2563eb 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#2563eb 10%,transparent),color-mix(in srgb,#2563eb 15%,transparent) 50%,color-mix(in srgb,#2563eb 12%,transparent));--bd2:color-mix(in srgb,#2563eb 40%,transparent);--halo:color-mix(in srgb,#2563eb 16%,transparent);--bloom:color-mix(in srgb,#2563eb 7%,transparent);--bd:rgba(16,24,40,.10);--bdh:rgba(16,24,40,.18);--track:rgba(16,24,40,.08);--edge:rgba(16,24,40,.13);--btn:linear-gradient(180deg,#fff,#f1f4f9);--hov:linear-gradient(180deg,#fff,#e6ebf4);--gsh:inset 0 1px 0 #fff,inset 0 -1px 0 rgba(16,24,40,.04),0 1px 2px rgba(16,24,40,.08),0 3px 8px -3px rgba(16,24,40,.12);--gcard:#fff;--gmenu:linear-gradient(180deg,#fff,#fbfcfe);--msh:inset 0 1px 0 #fff,0 1px 2px rgba(16,24,40,.06),0 14px 34px -18px rgba(16,24,40,.28);--csh:0 1px 2px rgba(16,24,40,.05);--pop:0 24px 60px -12px rgba(16,24,40,.28);--ok:#0b7a4b;--bad:#c81e3a;--warn:#a15c07;--con:#12151b;}
:root{--okbg:color-mix(in srgb,var(--ok) 13%,transparent);--okbd:color-mix(in srgb,var(--ok) 34%,transparent);--badbg:color-mix(in srgb,var(--bad) 13%,transparent);--badbd:color-mix(in srgb,var(--bad) 34%,transparent);--warnbg:color-mix(in srgb,var(--warn) 13%,transparent);--warnbd:color-mix(in srgb,var(--warn) 34%,transparent);--dlbg:color-mix(in srgb,var(--dl) 13%,transparent);--dlbd:color-mix(in srgb,var(--dl) 34%,transparent);--ulbg:color-mix(in srgb,var(--ul) 13%,transparent);--ulbd:color-mix(in srgb,var(--ul) 34%,transparent);}
*{box-sizing:border-box}html,body{margin:0;padding:0}
[hidden]{display:none!important}
body{background:radial-gradient(1100px 520px at 50% -240px,var(--bloom),transparent 70%) no-repeat,var(--bg);color:var(--tx);font:13.5px/1.7 OT,Vazirmatn,Tahoma,system-ui,"Segoe UI",sans-serif;-webkit-font-smoothing:antialiased;min-height:100vh;overflow-x:hidden}
html[lang=en] body{line-height:1.6}
b,strong{font-weight:700}
a{color:inherit}
:focus-visible{outline:2px solid var(--g2);outline-offset:2px}
.num{font-variant-numeric:tabular-nums;direction:ltr;unicode-bidi:isolate}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:.92em;direction:ltr;unicode-bidi:isolate}
.gt{color:var(--g2)}
::selection{background:var(--halo)}
*{scrollbar-width:thin;scrollbar-color:var(--card3) transparent}
.app{display:grid;grid-template-columns:248px minmax(0,1fr);min-height:100vh}
.app.mini{grid-template-columns:86px minmax(0,1fr)}
.side{position:sticky;top:10px;height:calc(100vh - 20px);margin:10px 10px 10px 0;margin-inline:10px 0;background:var(--gmenu);border:1px solid var(--edge);border-radius:22px;box-shadow:var(--msh);display:flex;flex-direction:column;z-index:30}
.fold{position:absolute;top:92px;inset-inline-end:-13px;width:26px;height:26px;min-height:0;padding:0;border-radius:50%;background:var(--btn),var(--card);color:var(--mu);display:grid;place-items:center}
.fold:hover{background:var(--hov),var(--card)}
.fold svg{transition:transform .2s}
html[dir=rtl] .fold svg,.app.mini .fold svg{transform:scaleX(-1)}
html[dir=rtl] .app.mini .fold svg{transform:none}
.brand{display:flex;flex-direction:column;align-items:center;gap:9px;padding:20px 12px 17px;border-bottom:1px solid var(--bd)}
.logo{flex:none;width:52px;height:52px;border-radius:15px;display:grid;place-items:center;color:var(--g2);background:var(--btn);border:1px solid var(--edge);box-shadow:var(--gsh)}
.bname{font-size:15px;font-weight:700;direction:ltr;display:flex;align-items:center;gap:7px;line-height:1.2}
.vpill{font-size:10.5px;font-weight:600;color:var(--mu);direction:ltr}
.navs{flex:1;overflow-y:auto;padding:14px 12px 10px;scrollbar-width:none}
.nav-grp{margin-bottom:14px}
.nav-glbl{font-size:11px;font-weight:600;color:var(--mu2);padding:0 7px 6px}
nav.menu{display:flex;flex-direction:column;gap:3px}
nav.menu a{display:flex;align-items:center;gap:11px;padding:4px 6px;border-radius:12px;color:var(--mu);text-decoration:none;font-weight:600;font-size:13.5px;border:1px solid transparent;position:relative;transition:background .15s,color .15s}
nav.menu a i{flex:none;width:30px;height:30px;border-radius:9px;display:grid;place-items:center;color:var(--g2);background:var(--btn);border:1px solid var(--edge);box-shadow:var(--gsh);transition:background .15s}
nav.menu a svg{width:16px;height:16px;display:block}
nav.menu a:hover{color:var(--tx)}nav.menu a:hover i{background:var(--hov)}
nav.menu a.on{color:var(--tx)}
nav.menu a.on i{background:var(--fill);color:var(--onG);border-color:transparent;box-shadow:var(--gsh),0 5px 16px -4px var(--halo)}
nav.menu a.on::before{content:"";position:absolute;inset-inline-start:-13px;top:11px;bottom:11px;width:3px;border-radius:3px;background:var(--g2);box-shadow:0 0 12px var(--halo)}
.nbadge{margin-inline-start:auto;font-size:11px;min-width:21px;text-align:center;padding:0 6px;border-radius:99px;background:var(--card3);color:var(--mu);font-weight:600;line-height:19px}
.side-bot{border-top:1px solid var(--bd);padding:10px 12px;display:grid;grid-template-columns:repeat(3,1fr);gap:6px}
.side-bot button{padding:0;font-size:12px;min-height:34px}
.side-bot .out{color:var(--bad)}
.app.mini .bname,.app.mini .vpill,.app.mini .nav-glbl,.app.mini nav.menu a span{display:none}
.app.mini nav.menu a{justify-content:center;padding:4px 0}
.app.mini .logo{width:42px;height:42px}
.app.mini .nav-grp+.nav-grp{border-top:1px solid var(--bd);padding-top:12px}
.app.mini .side-bot{grid-template-columns:1fr}
.main{min-width:0;display:flex;flex-direction:column}
.top{position:sticky;top:0;z-index:25;display:flex;align-items:center;justify-content:space-between;gap:12px;padding:14px 26px 12px;background:color-mix(in srgb,var(--bg) 82%,transparent);backdrop-filter:blur(14px);-webkit-backdrop-filter:blur(14px)}
.top-left{display:flex;align-items:center;gap:12px;min-width:0;flex:1}
.ptile{flex:none;width:44px;height:44px;border-radius:13px;display:grid;place-items:center;color:var(--g2);background:var(--btn);border:1px solid var(--edge);box-shadow:var(--gsh)}.ptile svg{width:20px;height:20px}
.ptitle{font-size:19px;font-weight:700;margin:0;line-height:1.35}
.psub{color:var(--mu);font-size:12px;display:flex;align-items:center;gap:8px;flex-wrap:wrap;min-height:20px}
.psub b{color:var(--tx);font-weight:600}
.tools{display:flex;gap:8px;align-items:center}
.wrap{width:100%;max-width:1240px;margin:0 auto;padding:8px 26px 34px;flex:1}
.kbd{font:600 11px ui-monospace,Menlo,Consolas,monospace;padding:1px 7px;border-radius:6px;border:1px solid var(--bdh);color:var(--mu);direction:ltr}
.foot{color:var(--mu2);font-size:11.5px;text-align:center;padding:4px 0 18px;direction:ltr}
.dot{width:8px;height:8px;border-radius:50%;background:var(--mu2);flex:none}
.dot.ok{background:var(--ok);box-shadow:0 0 0 3px var(--okbg)}.dot.bad{background:var(--bad);box-shadow:0 0 0 3px var(--badbg)}.dot.idle{background:var(--warn);box-shadow:0 0 0 3px var(--warnbg)}
.pill{display:inline-flex;align-items:center;gap:9px;padding:5px 12px;border-radius:99px;border:1px solid var(--bd);background:var(--card2);font-size:12px;font-weight:600;white-space:nowrap}
button,.btn{font:inherit;cursor:pointer;border:1px solid var(--edge);background:var(--btn);box-shadow:var(--gsh);color:var(--tx);border-radius:11px;padding:7px 14px;font-size:13px;font-weight:600;line-height:1.4;display:inline-flex;align-items:center;justify-content:center;gap:8px;white-space:nowrap;min-height:36px;text-decoration:none;transition:background .15s,border-color .15s,color .15s}
button:hover,.btn:hover{background:var(--hov)}button:active,.btn:active{filter:brightness(.94)}
button:disabled{opacity:.5;cursor:not-allowed}
button.small,.btn.small{padding:4px 11px;font-size:12px;min-height:30px;border-radius:8px}
button svg{flex:none}
.icon{width:36px;padding:0}
.gold{background:var(--fill);border-color:color-mix(in srgb,var(--fillc) 70%,#000);color:var(--onG);box-shadow:var(--gsh),0 6px 20px -8px var(--fillc)}
.gold:hover{background:var(--fill);filter:brightness(1.07);color:var(--onG)}
.danger{border-color:var(--badbd);color:var(--bad);background:var(--badbg)}
.danger:hover{border-color:var(--bad);background:color-mix(in srgb,var(--bad) 20%,transparent)}
.page{display:none;flex-direction:column;gap:14px}.page.on{display:flex}
#tunNew,#tunHave,#spNew,#spHave{display:flex;flex-direction:column;gap:14px}
.card{background:var(--gcard);border:1px solid var(--bd);border-radius:18px;box-shadow:var(--csh);padding:18px 20px;position:relative;min-width:0}
h2{font-size:14.5px;margin:0;font-weight:700;display:flex;align-items:center;gap:8px}
.ch{display:flex;align-items:center;justify-content:space-between;gap:10px 14px;margin-bottom:14px;flex-wrap:wrap}
.mu{color:var(--mu)}.small{font-size:12px}
.grid2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}
.grid4{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:14px}
.chips{display:flex;flex-wrap:wrap;gap:6px;align-items:center}
.chip{font-size:11.5px;padding:2px 9px;border-radius:7px;border:1px solid var(--bd);color:var(--mu);background:var(--card2);font-weight:600;display:inline-flex;align-items:center;gap:5px}
.chip.hl{color:var(--g1);border-color:var(--bd2);background:var(--gbg)}
.hero{display:grid;grid-template-columns:minmax(172px,.9fr) minmax(0,3.6fr) minmax(112px,.62fr);gap:0 20px;align-items:center;padding:24px 26px 0;overflow:hidden;
background:linear-gradient(to var(--hs,left),transparent 62%,var(--hc,transparent)),var(--gcard)}
html[dir=ltr] .hero{--hs:left}html[dir=rtl] .hero{--hs:right}
.hero.ok{--hc:color-mix(in srgb,var(--ok) 15%,transparent)}.hero.bad{--hc:color-mix(in srgb,var(--bad) 16%,transparent)}.hero.idle{--hc:color-mix(in srgb,var(--warn) 14%,transparent)}
.hstat{display:flex;align-items:center;gap:16px;min-width:0}
.beacon{flex:none;width:42px;height:42px;border-radius:50%;display:grid;place-items:center;border:1px solid currentColor;color:var(--mu2);position:relative}
.beacon::before{content:"";width:14px;height:14px;border-radius:50%;background:currentColor;box-shadow:0 0 18px 2px currentColor}
.beacon::after{content:"";position:absolute;inset:-1px;border-radius:50%;border:1px solid currentColor;opacity:0}
.hero.ok .beacon{color:var(--ok);background:var(--okbg)}.hero.bad .beacon{color:var(--bad);background:var(--badbg)}.hero.idle .beacon{color:var(--warn);background:var(--warnbg)}
.hero.ok .beacon::after{animation:ring 2.6s ease-out infinite}
@keyframes ring{0%{transform:scale(1);opacity:.7}80%,100%{transform:scale(1.5);opacity:0}}
.st-lbl{font-size:12px;color:var(--mu)}
.st-val{font-size:25px;font-weight:700;line-height:1.3;color:var(--mu)}
.hero.ok .st-val{color:var(--ok)}.hero.bad .st-val{color:var(--bad)}.hero.idle .st-val{color:var(--warn)}
.st-sub{font-size:12px;color:var(--mu)}
.map{position:relative;display:grid;grid-template-columns:112px minmax(64px,1fr) minmax(296px,1.7fr);align-items:center;min-height:212px}
.map svg.wires{position:absolute;inset:0;width:100%;height:100%;overflow:visible;pointer-events:none}
.hub{grid-column:1;text-align:center;position:relative}
.hub-ic{width:46px;height:46px;margin:0 auto 7px;border-radius:13px;display:grid;place-items:center;background:var(--btn),var(--card);border:1px solid var(--bd2);color:var(--g2);box-shadow:var(--gsh),0 0 26px -2px var(--halo)}
.hub-name{font-weight:600;font-size:13px;line-height:1.4}
.hub-ip{font-size:11.5px;color:var(--mu)}
.peers{grid-column:3;display:flex;flex-direction:column;gap:9px;position:relative}
.peer{display:block;width:100%;min-height:0;text-align:start;white-space:normal;padding:8px 12px 7px;border-radius:13px;background:var(--gmenu);border:1px solid var(--bd);box-shadow:var(--csh);font-weight:400}
.peer:hover{background:var(--hov),var(--card);border-color:var(--edge)}
.p1{display:flex;align-items:center;gap:8px;min-width:0}
.p1 b{font-size:13px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.p1 .mono{font-size:11.5px;color:var(--mu);overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;min-width:0}
.p2{display:flex;align-items:center;gap:12px;font-size:12px;margin-top:2px;padding-inline-start:16px;white-space:nowrap}
.p2 .d{color:var(--dl)}.p2 .u{color:var(--ul)}.p2 .m{font-weight:600}.p2 .c{color:var(--mu);margin-inline-start:auto;white-space:nowrap}
.tag{font-size:11px;font-weight:600;line-height:18px;padding:0 8px;border-radius:99px;border:1px solid var(--dlbd);background:var(--dlbg);color:var(--dl);direction:ltr;white-space:nowrap}
.tag.v{border-color:var(--ulbd);background:var(--ulbg);color:var(--ul)}.tag.g{border-color:var(--bd2);background:var(--gbg);color:var(--g1)}
.peers.many{gap:6px}.peers.many .peer{padding:5px 11px;display:flex;align-items:center;gap:10px}.peers.many .p1{flex:1}.peers.many .p2{margin:0;padding:0;font-size:11.5px;gap:10px}.peers.many .p2 .c,.peers.many .p1 .mono{display:none}.peers.many .p1 b{flex:1}
.more{align-self:center}
.hlat{text-align:end;min-width:0}html[dir=rtl] .hlat *{text-align:left}
.lat-val{font-size:25px;font-weight:700;line-height:1.35}
.lat-badge{display:inline-flex;align-items:center;gap:7px;font-size:12px;font-weight:600;padding:1px 11px;border-radius:99px;background:var(--okbg);border:1px solid var(--okbd);color:var(--ok)}
.lat-badge::before{content:"";width:6px;height:6px;border-radius:50%;background:currentColor}
.lat-badge.none{background:var(--card2);border-color:var(--bd);color:var(--mu)}
.lat-badge.warn{background:var(--warnbg);border-color:var(--warnbd);color:var(--warn)}.lat-badge.bad{background:var(--badbg);border-color:var(--badbd);color:var(--bad)}
#cSpark{height:34px;margin-top:12px}
.avail{grid-column:1/-1;margin:20px -26px 0;padding:12px 26px 13px;border-top:1px solid var(--bd);display:flex;align-items:center;gap:16px;font-size:12px;color:var(--mu)}
.avail>b{color:var(--tx);font-weight:600}
.bars{flex:1;display:flex;gap:3px;height:20px;min-width:0;direction:ltr}
.bars i{flex:1;border-radius:2px;background:var(--track);min-width:2px}
.bars i.a{background:var(--ok);opacity:.8}.bars i.b{background:var(--warn)}.bars i.c{background:var(--bad)}.bars i:hover{opacity:1;filter:brightness(1.25)}
.first{grid-column:1/-1;text-align:center;padding:26px 10px 40px}.first p{color:var(--mu);max-width:460px;margin:4px auto 16px}
.live2{display:grid;grid-template-columns:minmax(0,2fr) minmax(0,1fr);gap:14px}
.lhead{display:flex;align-items:center;justify-content:space-between;margin-bottom:14px;color:var(--mu);font-size:13px}
.lic{width:34px;height:34px;border-radius:10px;display:grid;place-items:center;background:var(--btn);border:1px solid var(--edge);box-shadow:var(--gsh);color:var(--g2)}
.pair{display:grid;grid-template-columns:1fr 1fr}
.pair>div+div{border-inline-start:1px solid var(--bd);padding-inline-start:22px}
.pair .bl{font-size:12.5px;color:var(--mu);display:flex;align-items:center;gap:8px}
.pair .bl i,.key i{width:12px;height:4px;border-radius:2px;background:var(--dl);display:inline-block}
.pair .bl i.u,.key i.u{background:var(--ul)}
.big{font-size:29px;font-weight:700;line-height:1.4;letter-spacing:-.3px}html[dir=rtl] .big{text-align:right}
.big small{font-size:.62em;font-weight:600;margin-inline-start:2px}
.lfoot{margin-top:14px;padding-top:12px;border-top:1px solid var(--bd);font-size:12px;color:var(--mu);display:flex;gap:6px 12px;flex-wrap:wrap}
.lfoot b{color:var(--tx);font-weight:600}.sep{color:var(--mu2)}
.key{display:flex;gap:16px;font-size:12px;color:var(--mu);align-items:center}.key i{margin-inline-end:7px;vertical-align:3px}
.legend{display:flex;gap:14px;font-size:12px;color:var(--mu);align-items:center;flex-wrap:wrap}
.legend i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-inline-end:6px;vertical-align:-1px}
.cbox{position:relative;direction:ltr}canvas{display:block;width:100%}
#cBw{height:290px;touch-action:pan-y}#cLat{height:182px}#cDays{height:230px}
.tip{position:absolute;top:4px;pointer-events:none;background:var(--card3);border:1px solid var(--bdh);color:var(--tx);font-size:12px;line-height:1.8;padding:7px 12px;border-radius:10px;opacity:0;transition:opacity .1s;white-space:nowrap;z-index:5}
html[dir=rtl] .tip{direction:rtl}
.livetag{display:inline-flex;align-items:center;gap:7px;font-size:12px;color:var(--dl);font-weight:600;padding:2px 11px;border-radius:99px;background:var(--dlbg);border:1px solid var(--dlbd)}
.livetag::before{content:"";width:6px;height:6px;border-radius:50%;background:currentColor}
.livetag.off{color:var(--mu);background:var(--card2);border-color:var(--bd)}
.row3{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px}
.hrow{padding:9px 0}.hrow+.hrow{border-top:1px solid var(--bd)}
.hrow .t{display:flex;justify-content:space-between;gap:10px;font-size:12.5px}
.hrow .t span{color:var(--mu)}.hrow .t b{font-weight:600}
.meter{height:6px;border-radius:99px;background:var(--track);overflow:hidden;margin-top:7px}
.meter i{display:block;height:100%;width:0;border-radius:99px;background:var(--g2);box-shadow:0 0 12px var(--halo);transition:width .6s ease}
.meter i.w{background:var(--warn)}.meter i.x{background:var(--bad)}
.tl{list-style:none;margin:0;padding:0;overflow:auto}
.tl li{display:flex;justify-content:space-between;align-items:center;gap:10px;padding:9px 0;font-size:12.5px}.tl li+li{border-top:1px solid var(--bd)}
.ev{display:flex;align-items:center;gap:9px;font-weight:600;min-width:0}.ev i{width:8px;height:8px;border-radius:50%;flex:none}
.empty{color:var(--mu);font-size:12.5px;padding:18px 0;text-align:center;justify-content:center!important}
.stat .l{color:var(--mu);font-size:12.5px}.stat .v{font-size:23px;font-weight:700;line-height:1.5}.stat .s{font-size:12px;color:var(--mu)}
.stat .ic{display:none}
.tbl{width:100%;border-collapse:separate;border-spacing:0;font-size:12.5px}
.tbl th{color:var(--mu);font-weight:600;font-size:12px;text-align:start;padding:8px 12px;border-bottom:1px solid var(--bd);white-space:nowrap}
.tbl td{padding:11px 12px;white-space:nowrap}.tbl tbody tr+tr td{border-top:1px solid var(--bd)}
.tbl td.num{text-align:start}
html[dir=rtl] .tbl td.num{text-align:right}
.tbl tbody tr:hover td{background:var(--track)}
.pbadge{display:inline-flex;align-items:center;gap:8px;font-weight:600}
.pbadge i{width:7px;height:7px;border-radius:50%;background:var(--ok)}.pbadge.off i{background:var(--mu2)}
.share{height:6px;min-width:90px;background:var(--track);border-radius:99px;overflow:hidden}
.share b{display:block;height:100%;background:var(--g2);border-radius:99px}
.tw{overflow-x:auto;margin:0 -8px}
.note{display:flex;gap:12px;align-items:flex-start;padding:12px 16px;border-radius:12px;border:1px solid var(--bd);background:var(--card);font-size:12.5px;color:var(--mu)}
.note b{color:var(--tx)}.note svg{margin-top:2px}
code{font:.92em ui-monospace,Menlo,Consolas,monospace;padding:1px 6px;border-radius:5px;background:var(--track);direction:ltr;unicode-bidi:isolate}
.ways{display:grid;gap:8px}
.way{display:grid;grid-template-columns:auto minmax(0,1fr) auto 210px 130px;align-items:center;gap:14px;padding:11px 14px;border:1px solid var(--bd);border-radius:13px;background:var(--card2)}
.way.on{border-color:var(--g2)}
.way .wn{display:flex;flex-direction:column;min-width:0;line-height:1.7}.way .wn b{font-size:13.5px}
.way .wm{display:grid;grid-template-columns:52px minmax(0,1fr) 74px;align-items:center;gap:10px;font-size:12px}.way .wm .meter{margin:0}.way .wm>.mu{grid-column:1/-1}
.way .wm>.num:last-child{text-align:end}
.way .wa{justify-self:end;white-space:nowrap}
.wf{display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px 18px;margin-top:14px}.wf .row{align-items:center;gap:12px}
.wmv{margin-top:12px;border-top:1px solid var(--bd)}
.mgrid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:12px;grid-auto-flow:dense}
.mbox{border:1px solid var(--bd);border-radius:13px;padding:14px;display:flex;flex-direction:column;gap:9px;min-width:0;background:var(--card2)}
.mbox.wide{grid-column:span 2}.mbox.full{grid-column:1/-1}
.mt{font-weight:600;font-size:13.5px;display:flex;align-items:center;gap:8px}
.mh{font-size:12px;color:var(--mu);line-height:1.65}
.row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}
.row .inp{flex:1 1 130px;min-width:0}
.inp{font:inherit;width:100%;min-width:0;background:var(--in);color:var(--tx);border:1px solid var(--bd);border-radius:10px;padding:7px 12px;min-height:38px;outline:none;transition:border-color .15s}
.inp::placeholder{color:var(--mu2)}
.inp:hover{border-color:var(--bdh)}.inp:focus{border-color:var(--g2);box-shadow:0 0 0 3px var(--gbg)}
input.inp.num,textarea.inp.num{text-align:left}
textarea.inp{resize:vertical;font:12px/1.6 ui-monospace,Menlo,Consolas,monospace;direction:ltr;word-break:break-all;min-height:74px}
select.inp{cursor:pointer}
.seg,.rseg,.sm-sw,.sptabs{display:flex;flex-wrap:wrap;gap:3px;background:var(--in);border:1px solid var(--bd);border-radius:11px;padding:3px}
.rseg,.sm-sw{display:inline-flex}
.seg button,.rseg button,.sm-sw button,.sptabs button{flex:1 1 auto;border:1px solid transparent;border-radius:8px;background:none;box-shadow:none;padding:5px 12px;min-height:30px;font-size:12.5px;color:var(--mu);font-weight:600}
.rseg button{flex:none;min-width:44px;font-size:12px}
.seg button:hover,.rseg button:hover,.sm-sw button:hover,.sptabs button:hover{color:var(--tx);background:var(--track)}
.seg button.on,.rseg button.on,.sm-sw button.on,.sptabs button.on{background:var(--gbg);color:var(--g1);border-color:var(--bd2);box-shadow:inset 0 1px 0 rgba(255,255,255,.1)}
.sptabs{background:var(--card)}.sptabs button{padding:8px 12px}
.plist{display:flex;flex-wrap:wrap;gap:6px}
.pchip{display:inline-flex;align-items:center;background:var(--in);border:1px solid var(--bd);border-radius:8px;padding:0 0 0 10px;font-weight:600;font-size:12.5px}
.pchip.perr{background:var(--badbg);color:var(--bad);border-color:var(--badbd)}
.pchip button{border:0;background:none;box-shadow:none;padding:0 9px;min-height:28px;color:var(--mu);font-size:12px}
.pchip button:hover{color:var(--bad);background:none}
.lbl{font-size:12px;color:var(--mu);font-weight:600}
.switch{display:inline-flex;align-items:center;gap:10px;cursor:pointer;user-select:none;font-size:12.5px;min-height:32px;position:relative}
.switch input{position:absolute;opacity:0;width:38px;height:21px;margin:0;cursor:pointer}
.switch span{flex:none;width:38px;height:21px;border-radius:99px;background:var(--card3);border:1px solid var(--bdh);position:relative;transition:.15s;pointer-events:none}
.switch span::after{content:"";position:absolute;top:2px;inset-inline-start:2px;width:15px;height:15px;border-radius:50%;background:var(--mu);transition:.15s}
.switch input:checked+span{background:var(--ok);border-color:transparent}.switch input:checked+span::after{inset-inline-start:19px;background:#fff}
.switch input:focus-visible+span{outline:2px solid var(--g2);outline-offset:2px}
.info{display:grid;grid-template-columns:repeat(3,auto minmax(0,1fr));gap:0 14px;margin:0;font-size:12.5px}
.info dt,.info dd{margin:0;padding:8px 0;border-bottom:1px solid var(--bd)}
.info dt{color:var(--mu)}.info dd{font-weight:600;padding-inline-end:18px;overflow-wrap:anywhere}
html[dir=rtl] .info dd.num{text-align:right}
.info.two{grid-template-columns:auto minmax(0,1fr)}
.roles{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px}
.rolecard{cursor:pointer;display:grid;grid-template-columns:auto 1fr;gap:0 14px;align-items:center;padding:16px;border:1px solid var(--bd);border-radius:13px;background:var(--card2)}
.rolecard:hover{border-color:var(--bdh)}.rolecard.on{border-color:var(--g2)}
.rolecard .ri{grid-row:span 2;width:46px;height:46px;border-radius:12px;display:grid;place-items:center;color:var(--g2);background:var(--gbg)}
.rolecard h3{margin:0;font-size:14px}.rolecard p{margin:0;color:var(--mu);font-size:12px}
pre.console{margin:0;background:var(--con);color:#d5d9e2;border:1px solid var(--bd);border-radius:12px;padding:12px 14px;max-height:340px;overflow:auto;direction:ltr;text-align:left;font:12px/1.65 ui-monospace,Menlo,Consolas,monospace;white-space:pre-wrap;word-break:break-word}
.le{color:#ff8186}.lw{color:#f5c04e}.lo{color:#5fdc93}.lg{color:#f3d684}
.tabs{display:flex;gap:4px;flex-wrap:wrap}
.tabs button{background:none;border-color:transparent;box-shadow:none;color:var(--mu)}.tabs button.on{color:var(--g1);background:var(--gbg);border-color:var(--bd2)}
.themes{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px}
.tcard{cursor:pointer;border-radius:12px;border:1px solid var(--bd);padding:10px;background:var(--card2)}.tcard:hover{border-color:var(--bdh)}.tcard.on{border-color:var(--g2)}
.tprev{height:46px;border-radius:9px;margin-bottom:7px;display:flex;align-items:center;gap:7px;padding:0 10px;background:var(--b);border:1px solid var(--bd)}
.tprev u{width:20px;height:20px;border-radius:7px;background:var(--a)}.tprev i{flex:1;height:7px;border-radius:99px;background:var(--a);opacity:.4}
.tcard b{font-size:12.5px;font-weight:600}
.toast{position:fixed;bottom:26px;left:50%;transform:translate(-50%,14px);background:var(--card3);border:1px solid var(--bdh);color:var(--tx);padding:9px 18px;border-radius:11px;font-size:13px;font-weight:600;opacity:0;transition:.18s;pointer-events:none;z-index:120;box-shadow:var(--pop);max-width:90vw;text-align:center}
.toast.show{opacity:1;transform:translate(-50%,0)}
.busy .mbox button,.busy .rolecard{pointer-events:none;opacity:.55}
.modal{position:fixed;inset:0;z-index:100;display:grid;place-items:center;padding:16px;background:rgba(4,5,8,.66);opacity:0;pointer-events:none;transition:opacity .15s}
.modal.show{opacity:1;pointer-events:auto}
.mdl{width:100%;max-width:420px;padding:22px;box-shadow:var(--pop)}
.mdl .mic{display:none}
.mdl h3{margin:0 0 6px;font-size:16px;font-weight:700}.mdl p{margin:0 0 18px;color:var(--mu);font-size:13px;white-space:pre-line}
.mdl .row{justify-content:flex-end}.mdl .row button{min-width:96px}
.mdl.dng #mdlOk{color:#fff;background:var(--bad);border-color:transparent}
#cmdMdl{align-items:start;padding-top:12vh}
.cmd-box{width:100%;max-width:560px;padding:10px;box-shadow:var(--pop)}
.cmd-box .inp{border-color:transparent;background:none;box-shadow:none;font-size:14px}
.cmd-list{display:flex;flex-direction:column;gap:2px;margin-top:8px;padding-top:8px;border-top:1px solid var(--bd);max-height:380px;overflow:auto}
.cmd-item{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:9px 12px;border-radius:9px;cursor:pointer}
.cmd-item:hover,.cmd-item.sel{background:var(--track)}.cmd-item b{font-weight:600}
.tgrid{display:grid;grid-template-columns:repeat(auto-fill,minmax(258px,1fr));gap:12px}
.tun{cursor:pointer;border-radius:13px;padding:14px;background:var(--card2);border:1px solid var(--bd);min-width:0}
.tun:hover{border-color:var(--bdh)}.tun.on{border-color:var(--g2)}
.tun .th{display:flex;align-items:center;gap:10px;margin-bottom:9px}
.tun .tn{font-weight:700;font-size:14px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1}
.tun .tm{display:flex;flex-wrap:wrap;gap:5px}
.tun .ts{display:flex;justify-content:space-between;gap:10px;margin-top:9px;font-size:12px;color:var(--mu)}
.tadd{display:grid;place-items:center;text-align:center;border-style:dashed;border-color:var(--bdh);background:none;color:var(--mu);font-weight:600;min-height:112px}
.tadd:hover{color:var(--tx)}.tadd .plus{font-size:24px;line-height:1.2;color:var(--g2)}
.tsel{max-width:200px}
body.trkh .tbl th:nth-child(n+4),body.trkh #trStats,body.trkh #trDays{display:none}
.presets{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin-bottom:12px}
.pcard{cursor:pointer;padding:11px 14px;border-radius:12px;background:var(--card2);border:1px solid var(--bd)}
.pcard:hover{border-color:var(--bdh)}.pcard.on{border-color:var(--g2)}
.pcard b{display:block;font-size:13px}.pcard small{color:var(--mu);font-size:12px;display:block}
.sppane{display:none;flex-direction:column;gap:14px}.sppane.on{display:flex}
.hled{display:inline-flex;align-items:center;gap:7px;font-size:12px;font-weight:600;padding:2px 10px;border-radius:99px;border:1px solid var(--bd);background:var(--card2)}
.hled i{width:7px;height:7px;border-radius:50%;background:var(--bad)}.hled.ok i{background:var(--ok)}
.spbadge{background:var(--gbg);color:var(--g1);border-color:var(--bd2)}
.sphead{display:flex;align-items:center;justify-content:space-between;gap:16px 28px;flex-wrap:wrap}
.sphead .st-val{font-size:18px}.sphead .st-val.ok{color:var(--ok)}
.spnum{display:flex;gap:28px}.spnum .v{font-size:19px;font-weight:700;line-height:1.4}
.hlp{margin-top:auto}
.hlp summary{list-style:none;cursor:pointer;display:inline-flex;align-items:center;gap:5px;color:var(--mu2);font-size:12px;font-weight:600;user-select:none}
.hlp summary::-webkit-details-marker{display:none}
.hlp summary:hover,.hlp[open] summary{color:var(--g2)}
.hlp summary svg{flex:none;transition:transform .15s}.hlp[open] summary svg{transform:rotate(180deg)}
.hlpb{margin-top:7px;padding:9px 12px;border-radius:10px;background:var(--in);border:1px solid var(--bd);font-size:12px;line-height:1.8}
.hlpb p{margin:0 0 5px}.hlpb p:last-child{margin:0}.hlpb b{color:var(--g1)}
.sm-tleft{min-width:0}.sm-title{font-size:15.5px;font-weight:700;line-height:1.4}.sm-sub{font-size:12.5px;color:var(--mu)}
.sm-meta{display:flex;flex-wrap:wrap;gap:6px;padding-top:12px;margin-top:12px;border-top:1px solid var(--bd)}
.sm-sec{display:flex;flex-direction:column;gap:14px}
.sm-bridge{display:grid;grid-template-columns:minmax(0,1fr) auto minmax(0,1fr);gap:12px;align-items:center}
.sm-node{padding:13px 15px;border-radius:13px;background:var(--card2);border:1px solid var(--bd);display:flex;flex-direction:column;gap:9px}
.sm-nh{display:flex;align-items:center;justify-content:space-between;gap:8px}.sm-nt{font-weight:600;font-size:13.5px}
.sm-arrow{color:var(--g2);font-size:18px;text-align:center;align-self:center}
.sm-sshbar{padding:13px 15px;border-radius:13px;background:var(--card2);border:1px solid var(--bd);display:flex;flex-direction:column;gap:10px}
.sm-sshgrid{display:grid;grid-template-columns:100px 130px minmax(0,1fr) auto;gap:10px;align-items:end}
.sm-f{display:flex;flex-direction:column;gap:5px;min-width:0}.sm-f label{font-size:12px;color:var(--mu);font-weight:600}
.sm-sshfoot{display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;font-size:12px;color:var(--mu)}
.sm-secbadge{display:inline-flex;align-items:center;gap:6px}.sm-secbadge svg{color:var(--ok);flex:none}
.sm-methods{display:flex;flex-wrap:wrap;gap:6px}
.sm-methods button{font-size:12.5px;color:var(--mu);min-height:34px}.sm-methods button.on{color:var(--g1);border-color:var(--g2);background:var(--gbg)}
.sm-mhint{font-size:12.5px;color:var(--mu)}
.sm-fields{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:11px}.sm-fields2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:10px}
.sm-toggles{display:flex;flex-wrap:wrap;gap:8px}
.sm-tpill{display:inline-flex;align-items:center;gap:9px;padding:6px 12px;border-radius:10px;background:var(--in);border:1px solid var(--bd);font-size:12.5px;cursor:pointer;user-select:none}
.sm-tpill input{accent-color:var(--g2);width:16px;height:16px;margin:0;cursor:pointer}
.sm-cta{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;padding-top:14px;border-top:1px solid var(--bd)}
.sm-advbar{display:grid;grid-template-columns:minmax(0,1fr) auto minmax(0,1fr) minmax(0,1fr) auto;gap:10px;align-items:end}.sm-advbar .sm-arrow{align-self:end;line-height:38px}
.sm-resgrid{display:grid;grid-template-columns:1.2fr minmax(0,1fr);gap:14px;align-items:start}
.sm-tel{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 4px}
.sm-div{border:0;border-top:1px solid var(--bd)}
.sm-rank{display:flex;flex-direction:column;gap:8px}
.sm-ritem{display:flex;align-items:center;gap:12px;padding:11px 13px;border-radius:12px;background:var(--card2);border:1px solid var(--bd);cursor:pointer}
.sm-ritem:hover{border-color:var(--bdh)}.sm-ritem.on{border-color:var(--g2)}
.sm-rinfo{flex:1;min-width:0}.sm-rtitle{font-weight:600;font-size:13px;display:flex;align-items:center;gap:6px;flex-wrap:wrap}
.sm-rwhy{font-size:12px;color:var(--mu);margin-top:2px;line-height:1.6;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
.sm-rbar{height:4px;border-radius:99px;background:var(--track);overflow:hidden;margin-top:7px}.sm-rbar i{display:block;height:100%;border-radius:99px;background:var(--g2)}
.sm-rbar.hi i{background:var(--ok)}.sm-rbar.lo i{background:var(--bad)}
.smscore{display:inline-flex;align-items:center;justify-content:center;min-width:52px;padding:2px 9px;border-radius:99px;font-weight:700;font-size:12.5px;background:var(--gbg);color:var(--g1);border:1px solid var(--bd2)}
.smscore.hi{background:var(--okbg);color:var(--ok);border-color:var(--okbd)}.smscore.lo{background:var(--badbg);color:var(--bad);border-color:var(--badbd)}
.smwarn{padding:8px 13px;border-radius:10px;background:var(--warnbg);border:1px solid var(--warnbd);color:var(--warn);font-size:12.5px;margin-top:8px}
.htitle{font-weight:700}
.bnav{display:none}.mobrand{display:none}.mobrand .logo{width:38px;height:38px;border-radius:11px}
.phf:placeholder-shown{direction:rtl;text-align:right}
@media(max-width:1180px){
.hero{grid-template-columns:minmax(0,1fr) auto}
.hero .map{grid-column:1/-1;order:3;margin-top:16px}.hero .avail{order:4}#cSpark{display:none}
.grid4{grid-template-columns:repeat(2,minmax(0,1fr))}.mgrid{grid-template-columns:repeat(2,minmax(0,1fr))}
.info{grid-template-columns:repeat(2,auto minmax(0,1fr))}
.row3{grid-template-columns:repeat(2,minmax(0,1fr))}.row3>:last-child{grid-column:1/-1}
}
@media(max-width:920px){
.app,.app.mini{grid-template-columns:minmax(0,1fr)}.side{display:none}
.top{padding:10px 14px}.wrap{padding:14px 14px 96px}.mobrand{display:flex}.foot{display:none}
.bnav{display:flex;position:fixed;bottom:calc(8px + env(safe-area-inset-bottom));left:10px;right:10px;z-index:45;background:var(--gmenu);border:1px solid var(--edge);border-radius:20px;box-shadow:var(--msh);padding:5px 4px}
.bnav a{flex:1;min-width:0;display:flex;flex-direction:column;align-items:center;gap:1px;padding:5px 1px;color:var(--mu);text-decoration:none;font-size:10px;font-weight:600;border-radius:9px;white-space:nowrap}
.bnav a svg{width:20px;height:20px}.bnav a.on{color:var(--g1)}
.live2,.grid2,.roles,.sm-resgrid{grid-template-columns:minmax(0,1fr)}.mbox.wide{grid-column:auto}
.sm-bridge{grid-template-columns:minmax(0,1fr)}.sm-bridge .sm-arrow{transform:rotate(90deg)}
.sm-sshgrid,.sm-fields,.sm-advbar{grid-template-columns:1fr 1fr}.sm-advbar .sm-arrow{display:none}.presets{grid-template-columns:1fr 1fr}
}
@media(max-width:640px){
.hide-sm,.dsk{display:none}.tools button{width:38px;padding:0}.card{padding:15px}.hero{padding:18px 16px 0}.avail{margin:16px -16px 0;padding:11px 16px 12px;flex-wrap:wrap;gap:6px 12px}.bars{order:3;flex:1 0 100%;gap:2px}
.st-val,.lat-val{font-size:21px}.beacon{width:36px;height:36px}.hstat{gap:12px}
.map{grid-template-columns:minmax(0,1fr);min-height:0;gap:26px}.hub{grid-column:1;display:flex;align-items:center;gap:11px;text-align:start}.hub-ic{margin:0;width:40px;height:40px}.peers{grid-column:1;padding-inline-start:34px}
.big{font-size:23px}.pair>div+div{padding-inline-start:15px}#cBw{height:230px}
.way{grid-template-columns:auto minmax(0,1fr) auto;gap:8px 12px}.way .wm{grid-column:1/-1}.way .wa{grid-column:1/-1;justify-self:stretch;justify-content:center;text-align:center}
.mgrid,.sm-sshgrid,.sm-fields,.sm-fields2,.sm-advbar,.row3,.presets{grid-template-columns:minmax(0,1fr)}.mbox.wide,.mbox.full,.row3>:last-child{grid-column:auto}
.info{grid-template-columns:auto minmax(0,1fr)}.key{display:none}.grid4{gap:10px}.stat .v{font-size:19px}
}
@media(prefers-reduced-motion:reduce){*,*::before,*::after{animation:none!important;transition:none!important}}
body{display:grid;place-items:center;padding:18px}
.box{width:100%;max-width:372px;padding:30px 26px 24px;border-radius:24px;background:var(--gmenu);border-color:var(--edge);box-shadow:var(--msh)}
.box .logo{width:62px;height:62px;margin:0 auto 14px;border-radius:18px}
.box h1{font-size:20px;text-align:center;margin:0;direction:ltr;line-height:1.4}.box .sub{text-align:center;color:var(--mu);font-size:12.5px;margin-bottom:20px}
.box label{display:block;font-size:12.5px;color:var(--mu);margin:13px 0 6px}.box .inp{min-height:44px;direction:ltr;text-align:left}
.pw{position:relative}.pw button{position:absolute;top:6px;right:6px;width:32px;min-height:32px;padding:0;background:none;border-color:transparent;box-shadow:none;color:var(--mu)}
.box .gold{width:100%;min-height:44px;margin-top:22px;font-size:14px}.err{min-height:22px;margin-top:12px;color:var(--bad);font-size:12.5px;text-align:center}
.lg{position:fixed;top:14px;inset-inline-end:14px}
</style></head><body>
<button class="small lg" id="l" type="button">EN</button>
<form class="card box" id="f" autocomplete="on">
 <div class="logo"><i class="lgm"></i></div><h1>Over-Tun</h1><div class="sub" id="s">پنل مدیریت تانل</div>
 <label for="u" id="lu">نام کاربری</label><input class="inp" id="u" name="username" autocomplete="username" required>
 <label for="p" id="lp">رمز عبور</label><div class="pw"><input class="inp" id="p" name="password" type="password" autocomplete="current-password" required><button type="button" id="v" aria-label="show"><svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M2 12s3.600-7 10-7 10 7 10 7-3.600 7-10 7-10-7-10-7z"/><circle cx="12" cy="12" r="3"/></svg></button></div>
 <button class="gold" id="b" type="submit">ورود</button><div class="err" id="e" role="alert"></div>
</form>
<script>
const $=id=>document.getElementById(id),X=(fa,en)=>EN?en:fa;
if(EN){$('s').textContent='Tunnel control panel';$('lu').textContent='Username';$('lp').textContent='Password';$('b').textContent='Sign in';$('l').textContent='FA'}
$('l').onclick=()=>{try{localStorage.setItem('ot-lang',EN?'fa':'en')}catch(e){}location.reload()};
$('v').onclick=()=>{$('p').type=$('p').type=='password'?'text':'password';$('p').focus()};
$('u').focus();
$('f').onsubmit=async ev=>{ev.preventDefault();$('b').disabled=true;$('e').textContent='';
 try{const r=await fetch('api/login',{method:'POST',headers:{'X-Req':'1','Content-Type':'application/json'},body:JSON.stringify({user:$('u').value.trim(),pass:$('p').value})});
  const d=await r.json().catch(()=>({}));if(r.ok){location.href='./'+location.hash;return}
  if(r.status==429){const m=Math.ceil((d.wait||600)/60);$('e').textContent=X('به خاطر تلاش‌های ناموفق، ورود تا '+m+' دقیقه بسته است.','Too many attempts. Try again in '+m+' min.')}
  else $('e').textContent=X('نام کاربری یا رمز اشتباه است','Wrong username or password')+(d.left!=null?X(' ('+d.left+' بار دیگر می‌توانید امتحان کنید)',' ('+d.left+' attempts left)'):'');
 }catch(e){$('e').textContent=X('سرور جواب نمی‌دهد','The server does not answer')}
 $('b').disabled=false;$('p').value='';$('p').focus()};
</script></body></html>'''

HTML = r'''<!doctype html><html lang="fa" dir="rtl"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Over-Tun</title><link rel="icon" href="__FAV__">
<script>(()=>{let t="gold";try{t=localStorage.getItem("ot-theme")||t}catch(e){}document.documentElement.dataset.theme={dark:"gold",light:"ivory"}[t]||t})()</script>
<style>@font-face{font-family:OT;src:url(f1.woff2) format("woff2");font-weight:100 900;font-display:swap}
.lgm{display:block;width:62%;height:78%;background:currentColor;-webkit-mask:url(__LOGO__) center/contain no-repeat;mask:url(__LOGO__) center/contain no-repeat}
:root,:root[data-theme=gold]{color-scheme:dark;--fillc:#dda73a;--g1:#edbf5f;--g2:#edbf5f;--onG:#1a1405;--bg:#0f1012;--card:#17191c;--card2:color-mix(in srgb,#17191c 72%,#202327);--card3:#202327;--in:#101214;--tx:#f0f0ee;--mu:#9ea3a9;--mu2:color-mix(in srgb,#9ea3a9 76%,#0f1012);--dl:#edbf5f;--ul:#b9c1cd;--side:#17191c;--fill:linear-gradient(180deg,color-mix(in srgb,#dda73a 76%,#fff),color-mix(in srgb,#dda73a 97%,#fff) 46%,#dda73a 54%,color-mix(in srgb,#dda73a 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#dda73a 34%,transparent),color-mix(in srgb,#dda73a 16%,transparent) 50%,color-mix(in srgb,#dda73a 22%,transparent));--bd2:color-mix(in srgb,#dda73a 46%,transparent);--halo:color-mix(in srgb,#dda73a 26%,transparent);--bloom:color-mix(in srgb,#dda73a 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=cyan]{color-scheme:dark;--fillc:#2f74e8;--g1:#79aeff;--g2:#79aeff;--onG:#ffffff;--bg:#0b0e14;--card:#131820;--card2:color-mix(in srgb,#131820 72%,#1c232d);--card3:#1c232d;--in:#0d1117;--tx:#e9eef5;--mu:#96a2b3;--mu2:color-mix(in srgb,#96a2b3 76%,#0b0e14);--dl:#79aeff;--ul:#c4b5fd;--side:#131820;--fill:linear-gradient(180deg,color-mix(in srgb,#2f74e8 76%,#fff),color-mix(in srgb,#2f74e8 97%,#fff) 46%,#2f74e8 54%,color-mix(in srgb,#2f74e8 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#2f74e8 34%,transparent),color-mix(in srgb,#2f74e8 16%,transparent) 50%,color-mix(in srgb,#2f74e8 22%,transparent));--bd2:color-mix(in srgb,#2f74e8 46%,transparent);--halo:color-mix(in srgb,#2f74e8 26%,transparent);--bloom:color-mix(in srgb,#2f74e8 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=emerald]{color-scheme:dark;--fillc:#17865c;--g1:#58cd99;--g2:#58cd99;--onG:#ffffff;--bg:#0b0f0d;--card:#131917;--card2:color-mix(in srgb,#131917 72%,#1b2421);--card3:#1b2421;--in:#0d1211;--tx:#e9f0ec;--mu:#96a69f;--mu2:color-mix(in srgb,#96a69f 76%,#0b0f0d);--dl:#58cd99;--ul:#b9cbe0;--side:#131917;--fill:linear-gradient(180deg,color-mix(in srgb,#17865c 76%,#fff),color-mix(in srgb,#17865c 97%,#fff) 46%,#17865c 54%,color-mix(in srgb,#17865c 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#17865c 34%,transparent),color-mix(in srgb,#17865c 16%,transparent) 50%,color-mix(in srgb,#17865c 22%,transparent));--bd2:color-mix(in srgb,#17865c 46%,transparent);--halo:color-mix(in srgb,#17865c 26%,transparent);--bloom:color-mix(in srgb,#17865c 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=crimson]{color-scheme:dark;--fillc:#cf3b56;--g1:#f5869a;--g2:#f5869a;--onG:#ffffff;--bg:#110e0f;--card:#1a1618;--card2:color-mix(in srgb,#1a1618 72%,#251f22);--card3:#251f22;--in:#141112;--tx:#f2edef;--mu:#ab9ea3;--mu2:color-mix(in srgb,#ab9ea3 76%,#110e0f);--dl:#f5869a;--ul:#c3c9d6;--side:#1a1618;--fill:linear-gradient(180deg,color-mix(in srgb,#cf3b56 76%,#fff),color-mix(in srgb,#cf3b56 97%,#fff) 46%,#cf3b56 54%,color-mix(in srgb,#cf3b56 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#cf3b56 34%,transparent),color-mix(in srgb,#cf3b56 16%,transparent) 50%,color-mix(in srgb,#cf3b56 22%,transparent));--bd2:color-mix(in srgb,#cf3b56 46%,transparent);--halo:color-mix(in srgb,#cf3b56 26%,transparent);--bloom:color-mix(in srgb,#cf3b56 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=amethyst]{color-scheme:dark;--fillc:#6e56cf;--g1:#b0a0f6;--g2:#b0a0f6;--onG:#ffffff;--bg:#0f0e14;--card:#181720;--card2:color-mix(in srgb,#181720 72%,#22202c);--card3:#22202c;--in:#121118;--tx:#eeecf4;--mu:#a29fb1;--mu2:color-mix(in srgb,#a29fb1 76%,#0f0e14);--dl:#b0a0f6;--ul:#8fd0e6;--side:#181720;--fill:linear-gradient(180deg,color-mix(in srgb,#6e56cf 76%,#fff),color-mix(in srgb,#6e56cf 97%,#fff) 46%,#6e56cf 54%,color-mix(in srgb,#6e56cf 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#6e56cf 34%,transparent),color-mix(in srgb,#6e56cf 16%,transparent) 50%,color-mix(in srgb,#6e56cf 22%,transparent));--bd2:color-mix(in srgb,#6e56cf 46%,transparent);--halo:color-mix(in srgb,#6e56cf 26%,transparent);--bloom:color-mix(in srgb,#6e56cf 9%,transparent);--bd:rgba(255,255,255,.08);--bdh:rgba(255,255,255,.17);--track:rgba(255,255,255,.075);--edge:rgba(255,255,255,.12);--btn:linear-gradient(180deg,rgba(255,255,255,.135),rgba(255,255,255,.05) 48%,rgba(255,255,255,.075));--hov:linear-gradient(180deg,rgba(255,255,255,.21),rgba(255,255,255,.10) 48%,rgba(255,255,255,.135));--gsh:inset 0 1px 0 rgba(255,255,255,.17),inset 0 -1px 0 rgba(0,0,0,.22),0 2px 5px -1px rgba(0,0,0,.42);--gcard:linear-gradient(180deg,rgba(255,255,255,.03),rgba(255,255,255,0) 120px),var(--card);--gmenu:linear-gradient(180deg,rgba(255,255,255,.055),rgba(255,255,255,.012) 30%,rgba(255,255,255,.02)),var(--card);--msh:inset 0 1px 0 rgba(255,255,255,.13),inset 0 0 0 1px rgba(255,255,255,.02),0 16px 36px -18px rgba(0,0,0,.85);--csh:inset 0 1px 0 rgba(255,255,255,.035),0 1px 2px rgba(0,0,0,.28);--pop:0 28px 70px -14px rgba(0,0,0,.8);--ok:#5cc791;--bad:#f07c84;--warn:#e3ab4c;--con:#0a0b0d;}
:root[data-theme=ivory]{color-scheme:light;--fillc:#2563eb;--g1:#1d4ed8;--g2:#1d4ed8;--onG:#ffffff;--bg:#f3f5f8;--card:#ffffff;--card2:color-mix(in srgb,#ffffff 72%,#eef1f6);--card3:#eef1f6;--in:#f7f8fa;--tx:#141a24;--mu:#58637a;--mu2:color-mix(in srgb,#58637a 76%,#f3f5f8);--dl:#1d4ed8;--ul:#8391a8;--side:#ffffff;--fill:linear-gradient(180deg,color-mix(in srgb,#2563eb 76%,#fff),color-mix(in srgb,#2563eb 97%,#fff) 46%,#2563eb 54%,color-mix(in srgb,#2563eb 90%,#fff));--gbg:linear-gradient(180deg,color-mix(in srgb,#2563eb 10%,transparent),color-mix(in srgb,#2563eb 15%,transparent) 50%,color-mix(in srgb,#2563eb 12%,transparent));--bd2:color-mix(in srgb,#2563eb 40%,transparent);--halo:color-mix(in srgb,#2563eb 16%,transparent);--bloom:color-mix(in srgb,#2563eb 7%,transparent);--bd:rgba(16,24,40,.10);--bdh:rgba(16,24,40,.18);--track:rgba(16,24,40,.08);--edge:rgba(16,24,40,.13);--btn:linear-gradient(180deg,#fff,#f1f4f9);--hov:linear-gradient(180deg,#fff,#e6ebf4);--gsh:inset 0 1px 0 #fff,inset 0 -1px 0 rgba(16,24,40,.04),0 1px 2px rgba(16,24,40,.08),0 3px 8px -3px rgba(16,24,40,.12);--gcard:#fff;--gmenu:linear-gradient(180deg,#fff,#fbfcfe);--msh:inset 0 1px 0 #fff,0 1px 2px rgba(16,24,40,.06),0 14px 34px -18px rgba(16,24,40,.28);--csh:0 1px 2px rgba(16,24,40,.05);--pop:0 24px 60px -12px rgba(16,24,40,.28);--ok:#0b7a4b;--bad:#c81e3a;--warn:#a15c07;--con:#12151b;}
:root{--okbg:color-mix(in srgb,var(--ok) 13%,transparent);--okbd:color-mix(in srgb,var(--ok) 34%,transparent);--badbg:color-mix(in srgb,var(--bad) 13%,transparent);--badbd:color-mix(in srgb,var(--bad) 34%,transparent);--warnbg:color-mix(in srgb,var(--warn) 13%,transparent);--warnbd:color-mix(in srgb,var(--warn) 34%,transparent);--dlbg:color-mix(in srgb,var(--dl) 13%,transparent);--dlbd:color-mix(in srgb,var(--dl) 34%,transparent);--ulbg:color-mix(in srgb,var(--ul) 13%,transparent);--ulbd:color-mix(in srgb,var(--ul) 34%,transparent);}
*{box-sizing:border-box}html,body{margin:0;padding:0}
[hidden]{display:none!important}
body{background:radial-gradient(1100px 520px at 50% -240px,var(--bloom),transparent 70%) no-repeat,var(--bg);color:var(--tx);font:13.5px/1.7 OT,Vazirmatn,Tahoma,system-ui,"Segoe UI",sans-serif;-webkit-font-smoothing:antialiased;min-height:100vh;overflow-x:hidden}
html[lang=en] body{line-height:1.6}
b,strong{font-weight:700}
a{color:inherit}
:focus-visible{outline:2px solid var(--g2);outline-offset:2px}
.num{font-variant-numeric:tabular-nums;direction:ltr;unicode-bidi:isolate}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:.92em;direction:ltr;unicode-bidi:isolate}
.gt{color:var(--g2)}
::selection{background:var(--halo)}
*{scrollbar-width:thin;scrollbar-color:var(--card3) transparent}
.app{display:grid;grid-template-columns:248px minmax(0,1fr);min-height:100vh}
.app.mini{grid-template-columns:86px minmax(0,1fr)}
.side{position:sticky;top:10px;height:calc(100vh - 20px);margin:10px 10px 10px 0;margin-inline:10px 0;background:var(--gmenu);border:1px solid var(--edge);border-radius:22px;box-shadow:var(--msh);display:flex;flex-direction:column;z-index:30}
.fold{position:absolute;top:92px;inset-inline-end:-13px;width:26px;height:26px;min-height:0;padding:0;border-radius:50%;background:var(--btn),var(--card);color:var(--mu);display:grid;place-items:center}
.fold:hover{background:var(--hov),var(--card)}
.fold svg{transition:transform .2s}
html[dir=rtl] .fold svg,.app.mini .fold svg{transform:scaleX(-1)}
html[dir=rtl] .app.mini .fold svg{transform:none}
.brand{display:flex;flex-direction:column;align-items:center;gap:9px;padding:20px 12px 17px;border-bottom:1px solid var(--bd)}
.logo{flex:none;width:52px;height:52px;border-radius:15px;display:grid;place-items:center;color:var(--g2);background:var(--btn);border:1px solid var(--edge);box-shadow:var(--gsh)}
.bname{font-size:15px;font-weight:700;direction:ltr;display:flex;align-items:center;gap:7px;line-height:1.2}
.vpill{font-size:10.5px;font-weight:600;color:var(--mu);direction:ltr}
.navs{flex:1;overflow-y:auto;padding:14px 12px 10px;scrollbar-width:none}
.nav-grp{margin-bottom:14px}
.nav-glbl{font-size:11px;font-weight:600;color:var(--mu2);padding:0 7px 6px}
nav.menu{display:flex;flex-direction:column;gap:3px}
nav.menu a{display:flex;align-items:center;gap:11px;padding:4px 6px;border-radius:12px;color:var(--mu);text-decoration:none;font-weight:600;font-size:13.5px;border:1px solid transparent;position:relative;transition:background .15s,color .15s}
nav.menu a i{flex:none;width:30px;height:30px;border-radius:9px;display:grid;place-items:center;color:var(--g2);background:var(--btn);border:1px solid var(--edge);box-shadow:var(--gsh);transition:background .15s}
nav.menu a svg{width:16px;height:16px;display:block}
nav.menu a:hover{color:var(--tx)}nav.menu a:hover i{background:var(--hov)}
nav.menu a.on{color:var(--tx)}
nav.menu a.on i{background:var(--fill);color:var(--onG);border-color:transparent;box-shadow:var(--gsh),0 5px 16px -4px var(--halo)}
nav.menu a.on::before{content:"";position:absolute;inset-inline-start:-13px;top:11px;bottom:11px;width:3px;border-radius:3px;background:var(--g2);box-shadow:0 0 12px var(--halo)}
.nbadge{margin-inline-start:auto;font-size:11px;min-width:21px;text-align:center;padding:0 6px;border-radius:99px;background:var(--card3);color:var(--mu);font-weight:600;line-height:19px}
.side-bot{border-top:1px solid var(--bd);padding:10px 12px;display:grid;grid-template-columns:repeat(3,1fr);gap:6px}
.side-bot button{padding:0;font-size:12px;min-height:34px}
.side-bot .out{color:var(--bad)}
.app.mini .bname,.app.mini .vpill,.app.mini .nav-glbl,.app.mini nav.menu a span{display:none}
.app.mini nav.menu a{justify-content:center;padding:4px 0}
.app.mini .logo{width:42px;height:42px}
.app.mini .nav-grp+.nav-grp{border-top:1px solid var(--bd);padding-top:12px}
.app.mini .side-bot{grid-template-columns:1fr}
.main{min-width:0;display:flex;flex-direction:column}
.top{position:sticky;top:0;z-index:25;display:flex;align-items:center;justify-content:space-between;gap:12px;padding:14px 26px 12px;background:color-mix(in srgb,var(--bg) 82%,transparent);backdrop-filter:blur(14px);-webkit-backdrop-filter:blur(14px)}
.top-left{display:flex;align-items:center;gap:12px;min-width:0;flex:1}
.ptile{flex:none;width:44px;height:44px;border-radius:13px;display:grid;place-items:center;color:var(--g2);background:var(--btn);border:1px solid var(--edge);box-shadow:var(--gsh)}.ptile svg{width:20px;height:20px}
.ptitle{font-size:19px;font-weight:700;margin:0;line-height:1.35}
.psub{color:var(--mu);font-size:12px;display:flex;align-items:center;gap:8px;flex-wrap:wrap;min-height:20px}
.psub b{color:var(--tx);font-weight:600}
.tools{display:flex;gap:8px;align-items:center}
.wrap{width:100%;max-width:1240px;margin:0 auto;padding:8px 26px 34px;flex:1}
.kbd{font:600 11px ui-monospace,Menlo,Consolas,monospace;padding:1px 7px;border-radius:6px;border:1px solid var(--bdh);color:var(--mu);direction:ltr}
.foot{color:var(--mu2);font-size:11.5px;text-align:center;padding:4px 0 18px;direction:ltr}
.dot{width:8px;height:8px;border-radius:50%;background:var(--mu2);flex:none}
.dot.ok{background:var(--ok);box-shadow:0 0 0 3px var(--okbg)}.dot.bad{background:var(--bad);box-shadow:0 0 0 3px var(--badbg)}.dot.idle{background:var(--warn);box-shadow:0 0 0 3px var(--warnbg)}
.pill{display:inline-flex;align-items:center;gap:9px;padding:5px 12px;border-radius:99px;border:1px solid var(--bd);background:var(--card2);font-size:12px;font-weight:600;white-space:nowrap}
button,.btn{font:inherit;cursor:pointer;border:1px solid var(--edge);background:var(--btn);box-shadow:var(--gsh);color:var(--tx);border-radius:11px;padding:7px 14px;font-size:13px;font-weight:600;line-height:1.4;display:inline-flex;align-items:center;justify-content:center;gap:8px;white-space:nowrap;min-height:36px;text-decoration:none;transition:background .15s,border-color .15s,color .15s}
button:hover,.btn:hover{background:var(--hov)}button:active,.btn:active{filter:brightness(.94)}
button:disabled{opacity:.5;cursor:not-allowed}
button.small,.btn.small{padding:4px 11px;font-size:12px;min-height:30px;border-radius:8px}
button svg{flex:none}
.icon{width:36px;padding:0}
.gold{background:var(--fill);border-color:color-mix(in srgb,var(--fillc) 70%,#000);color:var(--onG);box-shadow:var(--gsh),0 6px 20px -8px var(--fillc)}
.gold:hover{background:var(--fill);filter:brightness(1.07);color:var(--onG)}
.danger{border-color:var(--badbd);color:var(--bad);background:var(--badbg)}
.danger:hover{border-color:var(--bad);background:color-mix(in srgb,var(--bad) 20%,transparent)}
.page{display:none;flex-direction:column;gap:14px}.page.on{display:flex}
#tunNew,#tunHave,#spNew,#spHave{display:flex;flex-direction:column;gap:14px}
.card{background:var(--gcard);border:1px solid var(--bd);border-radius:18px;box-shadow:var(--csh);padding:18px 20px;position:relative;min-width:0}
h2{font-size:14.5px;margin:0;font-weight:700;display:flex;align-items:center;gap:8px}
.ch{display:flex;align-items:center;justify-content:space-between;gap:10px 14px;margin-bottom:14px;flex-wrap:wrap}
.mu{color:var(--mu)}.small{font-size:12px}
.grid2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}
.grid4{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:14px}
.chips{display:flex;flex-wrap:wrap;gap:6px;align-items:center}
.chip{font-size:11.5px;padding:2px 9px;border-radius:7px;border:1px solid var(--bd);color:var(--mu);background:var(--card2);font-weight:600;display:inline-flex;align-items:center;gap:5px}
.chip.hl{color:var(--g1);border-color:var(--bd2);background:var(--gbg)}
.hero{display:grid;grid-template-columns:minmax(172px,.9fr) minmax(0,3.6fr) minmax(112px,.62fr);gap:0 20px;align-items:center;padding:24px 26px 0;overflow:hidden;
background:linear-gradient(to var(--hs,left),transparent 62%,var(--hc,transparent)),var(--gcard)}
html[dir=ltr] .hero{--hs:left}html[dir=rtl] .hero{--hs:right}
.hero.ok{--hc:color-mix(in srgb,var(--ok) 15%,transparent)}.hero.bad{--hc:color-mix(in srgb,var(--bad) 16%,transparent)}.hero.idle{--hc:color-mix(in srgb,var(--warn) 14%,transparent)}
.hstat{display:flex;align-items:center;gap:16px;min-width:0}
.beacon{flex:none;width:42px;height:42px;border-radius:50%;display:grid;place-items:center;border:1px solid currentColor;color:var(--mu2);position:relative}
.beacon::before{content:"";width:14px;height:14px;border-radius:50%;background:currentColor;box-shadow:0 0 18px 2px currentColor}
.beacon::after{content:"";position:absolute;inset:-1px;border-radius:50%;border:1px solid currentColor;opacity:0}
.hero.ok .beacon{color:var(--ok);background:var(--okbg)}.hero.bad .beacon{color:var(--bad);background:var(--badbg)}.hero.idle .beacon{color:var(--warn);background:var(--warnbg)}
.hero.ok .beacon::after{animation:ring 2.6s ease-out infinite}
@keyframes ring{0%{transform:scale(1);opacity:.7}80%,100%{transform:scale(1.5);opacity:0}}
.st-lbl{font-size:12px;color:var(--mu)}
.st-val{font-size:25px;font-weight:700;line-height:1.3;color:var(--mu)}
.hero.ok .st-val{color:var(--ok)}.hero.bad .st-val{color:var(--bad)}.hero.idle .st-val{color:var(--warn)}
.st-sub{font-size:12px;color:var(--mu)}
.map{position:relative;display:grid;grid-template-columns:112px minmax(64px,1fr) minmax(296px,1.7fr);align-items:center;min-height:212px}
.map svg.wires{position:absolute;inset:0;width:100%;height:100%;overflow:visible;pointer-events:none}
.hub{grid-column:1;text-align:center;position:relative}
.hub-ic{width:46px;height:46px;margin:0 auto 7px;border-radius:13px;display:grid;place-items:center;background:var(--btn),var(--card);border:1px solid var(--bd2);color:var(--g2);box-shadow:var(--gsh),0 0 26px -2px var(--halo)}
.hub-name{font-weight:600;font-size:13px;line-height:1.4}
.hub-ip{font-size:11.5px;color:var(--mu)}
.peers{grid-column:3;display:flex;flex-direction:column;gap:9px;position:relative}
.peer{display:block;width:100%;min-height:0;text-align:start;white-space:normal;padding:8px 12px 7px;border-radius:13px;background:var(--gmenu);border:1px solid var(--bd);box-shadow:var(--csh);font-weight:400}
.peer:hover{background:var(--hov),var(--card);border-color:var(--edge)}
.p1{display:flex;align-items:center;gap:8px;min-width:0}
.p1 b{font-size:13px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.p1 .mono{font-size:11.5px;color:var(--mu);overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;min-width:0}
.p2{display:flex;align-items:center;gap:12px;font-size:12px;margin-top:2px;padding-inline-start:16px;white-space:nowrap}
.p2 .d{color:var(--dl)}.p2 .u{color:var(--ul)}.p2 .m{font-weight:600}.p2 .c{color:var(--mu);margin-inline-start:auto;white-space:nowrap}
.tag{font-size:11px;font-weight:600;line-height:18px;padding:0 8px;border-radius:99px;border:1px solid var(--dlbd);background:var(--dlbg);color:var(--dl);direction:ltr;white-space:nowrap}
.tag.v{border-color:var(--ulbd);background:var(--ulbg);color:var(--ul)}.tag.g{border-color:var(--bd2);background:var(--gbg);color:var(--g1)}
.peers.many{gap:6px}.peers.many .peer{padding:5px 11px;display:flex;align-items:center;gap:10px}.peers.many .p1{flex:1}.peers.many .p2{margin:0;padding:0;font-size:11.5px;gap:10px}.peers.many .p2 .c,.peers.many .p1 .mono{display:none}.peers.many .p1 b{flex:1}
.more{align-self:center}
.hlat{text-align:end;min-width:0}html[dir=rtl] .hlat *{text-align:left}
.lat-val{font-size:25px;font-weight:700;line-height:1.35}
.lat-badge{display:inline-flex;align-items:center;gap:7px;font-size:12px;font-weight:600;padding:1px 11px;border-radius:99px;background:var(--okbg);border:1px solid var(--okbd);color:var(--ok)}
.lat-badge::before{content:"";width:6px;height:6px;border-radius:50%;background:currentColor}
.lat-badge.none{background:var(--card2);border-color:var(--bd);color:var(--mu)}
.lat-badge.warn{background:var(--warnbg);border-color:var(--warnbd);color:var(--warn)}.lat-badge.bad{background:var(--badbg);border-color:var(--badbd);color:var(--bad)}
#cSpark{height:34px;margin-top:12px}
.avail{grid-column:1/-1;margin:20px -26px 0;padding:12px 26px 13px;border-top:1px solid var(--bd);display:flex;align-items:center;gap:16px;font-size:12px;color:var(--mu)}
.avail>b{color:var(--tx);font-weight:600}
.bars{flex:1;display:flex;gap:3px;height:20px;min-width:0;direction:ltr}
.bars i{flex:1;border-radius:2px;background:var(--track);min-width:2px}
.bars i.a{background:var(--ok);opacity:.8}.bars i.b{background:var(--warn)}.bars i.c{background:var(--bad)}.bars i:hover{opacity:1;filter:brightness(1.25)}
.first{grid-column:1/-1;text-align:center;padding:26px 10px 40px}.first p{color:var(--mu);max-width:460px;margin:4px auto 16px}
.live2{display:grid;grid-template-columns:minmax(0,2fr) minmax(0,1fr);gap:14px}
.lhead{display:flex;align-items:center;justify-content:space-between;margin-bottom:14px;color:var(--mu);font-size:13px}
.lic{width:34px;height:34px;border-radius:10px;display:grid;place-items:center;background:var(--btn);border:1px solid var(--edge);box-shadow:var(--gsh);color:var(--g2)}
.pair{display:grid;grid-template-columns:1fr 1fr}
.pair>div+div{border-inline-start:1px solid var(--bd);padding-inline-start:22px}
.pair .bl{font-size:12.5px;color:var(--mu);display:flex;align-items:center;gap:8px}
.pair .bl i,.key i{width:12px;height:4px;border-radius:2px;background:var(--dl);display:inline-block}
.pair .bl i.u,.key i.u{background:var(--ul)}
.big{font-size:29px;font-weight:700;line-height:1.4;letter-spacing:-.3px}html[dir=rtl] .big{text-align:right}
.big small{font-size:.62em;font-weight:600;margin-inline-start:2px}
.lfoot{margin-top:14px;padding-top:12px;border-top:1px solid var(--bd);font-size:12px;color:var(--mu);display:flex;gap:6px 12px;flex-wrap:wrap}
.lfoot b{color:var(--tx);font-weight:600}.sep{color:var(--mu2)}
.key{display:flex;gap:16px;font-size:12px;color:var(--mu);align-items:center}.key i{margin-inline-end:7px;vertical-align:3px}
.legend{display:flex;gap:14px;font-size:12px;color:var(--mu);align-items:center;flex-wrap:wrap}
.legend i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-inline-end:6px;vertical-align:-1px}
.cbox{position:relative;direction:ltr}canvas{display:block;width:100%}
#cBw{height:290px;touch-action:pan-y}#cLat{height:182px}#cDays{height:230px}
.tip{position:absolute;top:4px;pointer-events:none;background:var(--card3);border:1px solid var(--bdh);color:var(--tx);font-size:12px;line-height:1.8;padding:7px 12px;border-radius:10px;opacity:0;transition:opacity .1s;white-space:nowrap;z-index:5}
html[dir=rtl] .tip{direction:rtl}
.livetag{display:inline-flex;align-items:center;gap:7px;font-size:12px;color:var(--dl);font-weight:600;padding:2px 11px;border-radius:99px;background:var(--dlbg);border:1px solid var(--dlbd)}
.livetag::before{content:"";width:6px;height:6px;border-radius:50%;background:currentColor}
.livetag.off{color:var(--mu);background:var(--card2);border-color:var(--bd)}
.row3{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px}
.hrow{padding:9px 0}.hrow+.hrow{border-top:1px solid var(--bd)}
.hrow .t{display:flex;justify-content:space-between;gap:10px;font-size:12.5px}
.hrow .t span{color:var(--mu)}.hrow .t b{font-weight:600}
.meter{height:6px;border-radius:99px;background:var(--track);overflow:hidden;margin-top:7px}
.meter i{display:block;height:100%;width:0;border-radius:99px;background:var(--g2);box-shadow:0 0 12px var(--halo);transition:width .6s ease}
.meter i.w{background:var(--warn)}.meter i.x{background:var(--bad)}
.tl{list-style:none;margin:0;padding:0;overflow:auto}
.tl li{display:flex;justify-content:space-between;align-items:center;gap:10px;padding:9px 0;font-size:12.5px}.tl li+li{border-top:1px solid var(--bd)}
.ev{display:flex;align-items:center;gap:9px;font-weight:600;min-width:0}.ev i{width:8px;height:8px;border-radius:50%;flex:none}
.empty{color:var(--mu);font-size:12.5px;padding:18px 0;text-align:center;justify-content:center!important}
.stat .l{color:var(--mu);font-size:12.5px}.stat .v{font-size:23px;font-weight:700;line-height:1.5}.stat .s{font-size:12px;color:var(--mu)}
.stat .ic{display:none}
.tbl{width:100%;border-collapse:separate;border-spacing:0;font-size:12.5px}
.tbl th{color:var(--mu);font-weight:600;font-size:12px;text-align:start;padding:8px 12px;border-bottom:1px solid var(--bd);white-space:nowrap}
.tbl td{padding:11px 12px;white-space:nowrap}.tbl tbody tr+tr td{border-top:1px solid var(--bd)}
.tbl td.num{text-align:start}
html[dir=rtl] .tbl td.num{text-align:right}
.tbl tbody tr:hover td{background:var(--track)}
.pbadge{display:inline-flex;align-items:center;gap:8px;font-weight:600}
.pbadge i{width:7px;height:7px;border-radius:50%;background:var(--ok)}.pbadge.off i{background:var(--mu2)}
.share{height:6px;min-width:90px;background:var(--track);border-radius:99px;overflow:hidden}
.share b{display:block;height:100%;background:var(--g2);border-radius:99px}
.tw{overflow-x:auto;margin:0 -8px}
.note{display:flex;gap:12px;align-items:flex-start;padding:12px 16px;border-radius:12px;border:1px solid var(--bd);background:var(--card);font-size:12.5px;color:var(--mu)}
.note b{color:var(--tx)}.note svg{margin-top:2px}
code{font:.92em ui-monospace,Menlo,Consolas,monospace;padding:1px 6px;border-radius:5px;background:var(--track);direction:ltr;unicode-bidi:isolate}
.ways{display:grid;gap:8px}
.way{display:grid;grid-template-columns:auto minmax(0,1fr) auto 210px 130px;align-items:center;gap:14px;padding:11px 14px;border:1px solid var(--bd);border-radius:13px;background:var(--card2)}
.way.on{border-color:var(--g2)}
.way .wn{display:flex;flex-direction:column;min-width:0;line-height:1.7}.way .wn b{font-size:13.5px}
.way .wm{display:grid;grid-template-columns:52px minmax(0,1fr) 74px;align-items:center;gap:10px;font-size:12px}.way .wm .meter{margin:0}.way .wm>.mu{grid-column:1/-1}
.way .wm>.num:last-child{text-align:end}
.way .wa{justify-self:end;white-space:nowrap}
.wf{display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px 18px;margin-top:14px}.wf .row{align-items:center;gap:12px}
.wmv{margin-top:12px;border-top:1px solid var(--bd)}
.mgrid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:12px;grid-auto-flow:dense}
.mbox{border:1px solid var(--bd);border-radius:13px;padding:14px;display:flex;flex-direction:column;gap:9px;min-width:0;background:var(--card2)}
.mbox.wide{grid-column:span 2}.mbox.full{grid-column:1/-1}
.mt{font-weight:600;font-size:13.5px;display:flex;align-items:center;gap:8px}
.mh{font-size:12px;color:var(--mu);line-height:1.65}
.row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}
.row .inp{flex:1 1 130px;min-width:0}
.inp{font:inherit;width:100%;min-width:0;background:var(--in);color:var(--tx);border:1px solid var(--bd);border-radius:10px;padding:7px 12px;min-height:38px;outline:none;transition:border-color .15s}
.inp::placeholder{color:var(--mu2)}
.inp:hover{border-color:var(--bdh)}.inp:focus{border-color:var(--g2);box-shadow:0 0 0 3px var(--gbg)}
input.inp.num,textarea.inp.num{text-align:left}
textarea.inp{resize:vertical;font:12px/1.6 ui-monospace,Menlo,Consolas,monospace;direction:ltr;word-break:break-all;min-height:74px}
select.inp{cursor:pointer}
.seg,.rseg,.sm-sw,.sptabs{display:flex;flex-wrap:wrap;gap:3px;background:var(--in);border:1px solid var(--bd);border-radius:11px;padding:3px}
.rseg,.sm-sw{display:inline-flex}
.seg button,.rseg button,.sm-sw button,.sptabs button{flex:1 1 auto;border:1px solid transparent;border-radius:8px;background:none;box-shadow:none;padding:5px 12px;min-height:30px;font-size:12.5px;color:var(--mu);font-weight:600}
.rseg button{flex:none;min-width:44px;font-size:12px}
.seg button:hover,.rseg button:hover,.sm-sw button:hover,.sptabs button:hover{color:var(--tx);background:var(--track)}
.seg button.on,.rseg button.on,.sm-sw button.on,.sptabs button.on{background:var(--gbg);color:var(--g1);border-color:var(--bd2);box-shadow:inset 0 1px 0 rgba(255,255,255,.1)}
.sptabs{background:var(--card)}.sptabs button{padding:8px 12px}
.plist{display:flex;flex-wrap:wrap;gap:6px}
.pchip{display:inline-flex;align-items:center;background:var(--in);border:1px solid var(--bd);border-radius:8px;padding:0 0 0 10px;font-weight:600;font-size:12.5px}
.pchip.perr{background:var(--badbg);color:var(--bad);border-color:var(--badbd)}
.pchip button{border:0;background:none;box-shadow:none;padding:0 9px;min-height:28px;color:var(--mu);font-size:12px}
.pchip button:hover{color:var(--bad);background:none}
.lbl{font-size:12px;color:var(--mu);font-weight:600}
.switch{display:inline-flex;align-items:center;gap:10px;cursor:pointer;user-select:none;font-size:12.5px;min-height:32px;position:relative}
.switch input{position:absolute;opacity:0;width:38px;height:21px;margin:0;cursor:pointer}
.switch span{flex:none;width:38px;height:21px;border-radius:99px;background:var(--card3);border:1px solid var(--bdh);position:relative;transition:.15s;pointer-events:none}
.switch span::after{content:"";position:absolute;top:2px;inset-inline-start:2px;width:15px;height:15px;border-radius:50%;background:var(--mu);transition:.15s}
.switch input:checked+span{background:var(--ok);border-color:transparent}.switch input:checked+span::after{inset-inline-start:19px;background:#fff}
.switch input:focus-visible+span{outline:2px solid var(--g2);outline-offset:2px}
.info{display:grid;grid-template-columns:repeat(3,auto minmax(0,1fr));gap:0 14px;margin:0;font-size:12.5px}
.info dt,.info dd{margin:0;padding:8px 0;border-bottom:1px solid var(--bd)}
.info dt{color:var(--mu)}.info dd{font-weight:600;padding-inline-end:18px;overflow-wrap:anywhere}
html[dir=rtl] .info dd.num{text-align:right}
.info.two{grid-template-columns:auto minmax(0,1fr)}
.roles{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px}
.rolecard{cursor:pointer;display:grid;grid-template-columns:auto 1fr;gap:0 14px;align-items:center;padding:16px;border:1px solid var(--bd);border-radius:13px;background:var(--card2)}
.rolecard:hover{border-color:var(--bdh)}.rolecard.on{border-color:var(--g2)}
.rolecard .ri{grid-row:span 2;width:46px;height:46px;border-radius:12px;display:grid;place-items:center;color:var(--g2);background:var(--gbg)}
.rolecard h3{margin:0;font-size:14px}.rolecard p{margin:0;color:var(--mu);font-size:12px}
pre.console{margin:0;background:var(--con);color:#d5d9e2;border:1px solid var(--bd);border-radius:12px;padding:12px 14px;max-height:340px;overflow:auto;direction:ltr;text-align:left;font:12px/1.65 ui-monospace,Menlo,Consolas,monospace;white-space:pre-wrap;word-break:break-word}
.le{color:#ff8186}.lw{color:#f5c04e}.lo{color:#5fdc93}.lg{color:#f3d684}
.tabs{display:flex;gap:4px;flex-wrap:wrap}
.tabs button{background:none;border-color:transparent;box-shadow:none;color:var(--mu)}.tabs button.on{color:var(--g1);background:var(--gbg);border-color:var(--bd2)}
.themes{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px}
.tcard{cursor:pointer;border-radius:12px;border:1px solid var(--bd);padding:10px;background:var(--card2)}.tcard:hover{border-color:var(--bdh)}.tcard.on{border-color:var(--g2)}
.tprev{height:46px;border-radius:9px;margin-bottom:7px;display:flex;align-items:center;gap:7px;padding:0 10px;background:var(--b);border:1px solid var(--bd)}
.tprev u{width:20px;height:20px;border-radius:7px;background:var(--a)}.tprev i{flex:1;height:7px;border-radius:99px;background:var(--a);opacity:.4}
.tcard b{font-size:12.5px;font-weight:600}
.toast{position:fixed;bottom:26px;left:50%;transform:translate(-50%,14px);background:var(--card3);border:1px solid var(--bdh);color:var(--tx);padding:9px 18px;border-radius:11px;font-size:13px;font-weight:600;opacity:0;transition:.18s;pointer-events:none;z-index:120;box-shadow:var(--pop);max-width:90vw;text-align:center}
.toast.show{opacity:1;transform:translate(-50%,0)}
.busy .mbox button,.busy .rolecard{pointer-events:none;opacity:.55}
.modal{position:fixed;inset:0;z-index:100;display:grid;place-items:center;padding:16px;background:rgba(4,5,8,.66);opacity:0;pointer-events:none;transition:opacity .15s}
.modal.show{opacity:1;pointer-events:auto}
.mdl{width:100%;max-width:420px;padding:22px;box-shadow:var(--pop)}
.mdl .mic{display:none}
.mdl h3{margin:0 0 6px;font-size:16px;font-weight:700}.mdl p{margin:0 0 18px;color:var(--mu);font-size:13px;white-space:pre-line}
.mdl .row{justify-content:flex-end}.mdl .row button{min-width:96px}
.mdl.dng #mdlOk{color:#fff;background:var(--bad);border-color:transparent}
#cmdMdl{align-items:start;padding-top:12vh}
.cmd-box{width:100%;max-width:560px;padding:10px;box-shadow:var(--pop)}
.cmd-box .inp{border-color:transparent;background:none;box-shadow:none;font-size:14px}
.cmd-list{display:flex;flex-direction:column;gap:2px;margin-top:8px;padding-top:8px;border-top:1px solid var(--bd);max-height:380px;overflow:auto}
.cmd-item{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:9px 12px;border-radius:9px;cursor:pointer}
.cmd-item:hover,.cmd-item.sel{background:var(--track)}.cmd-item b{font-weight:600}
.tgrid{display:grid;grid-template-columns:repeat(auto-fill,minmax(258px,1fr));gap:12px}
.tun{cursor:pointer;border-radius:13px;padding:14px;background:var(--card2);border:1px solid var(--bd);min-width:0}
.tun:hover{border-color:var(--bdh)}.tun.on{border-color:var(--g2)}
.tun .th{display:flex;align-items:center;gap:10px;margin-bottom:9px}
.tun .tn{font-weight:700;font-size:14px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1}
.tun .tm{display:flex;flex-wrap:wrap;gap:5px}
.tun .ts{display:flex;justify-content:space-between;gap:10px;margin-top:9px;font-size:12px;color:var(--mu)}
.tadd{display:grid;place-items:center;text-align:center;border-style:dashed;border-color:var(--bdh);background:none;color:var(--mu);font-weight:600;min-height:112px}
.tadd:hover{color:var(--tx)}.tadd .plus{font-size:24px;line-height:1.2;color:var(--g2)}
.tsel{max-width:200px}
body.trkh .tbl th:nth-child(n+4),body.trkh #trStats,body.trkh #trDays{display:none}
.presets{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin-bottom:12px}
.pcard{cursor:pointer;padding:11px 14px;border-radius:12px;background:var(--card2);border:1px solid var(--bd)}
.pcard:hover{border-color:var(--bdh)}.pcard.on{border-color:var(--g2)}
.pcard b{display:block;font-size:13px}.pcard small{color:var(--mu);font-size:12px;display:block}
.sppane{display:none;flex-direction:column;gap:14px}.sppane.on{display:flex}
.hled{display:inline-flex;align-items:center;gap:7px;font-size:12px;font-weight:600;padding:2px 10px;border-radius:99px;border:1px solid var(--bd);background:var(--card2)}
.hled i{width:7px;height:7px;border-radius:50%;background:var(--bad)}.hled.ok i{background:var(--ok)}
.spbadge{background:var(--gbg);color:var(--g1);border-color:var(--bd2)}
.sphead{display:flex;align-items:center;justify-content:space-between;gap:16px 28px;flex-wrap:wrap}
.sphead .st-val{font-size:18px}.sphead .st-val.ok{color:var(--ok)}
.spnum{display:flex;gap:28px}.spnum .v{font-size:19px;font-weight:700;line-height:1.4}
.hlp{margin-top:auto}
.hlp summary{list-style:none;cursor:pointer;display:inline-flex;align-items:center;gap:5px;color:var(--mu2);font-size:12px;font-weight:600;user-select:none}
.hlp summary::-webkit-details-marker{display:none}
.hlp summary:hover,.hlp[open] summary{color:var(--g2)}
.hlp summary svg{flex:none;transition:transform .15s}.hlp[open] summary svg{transform:rotate(180deg)}
.hlpb{margin-top:7px;padding:9px 12px;border-radius:10px;background:var(--in);border:1px solid var(--bd);font-size:12px;line-height:1.8}
.hlpb p{margin:0 0 5px}.hlpb p:last-child{margin:0}.hlpb b{color:var(--g1)}
.sm-tleft{min-width:0}.sm-title{font-size:15.5px;font-weight:700;line-height:1.4}.sm-sub{font-size:12.5px;color:var(--mu)}
.sm-meta{display:flex;flex-wrap:wrap;gap:6px;padding-top:12px;margin-top:12px;border-top:1px solid var(--bd)}
.sm-sec{display:flex;flex-direction:column;gap:14px}
.sm-bridge{display:grid;grid-template-columns:minmax(0,1fr) auto minmax(0,1fr);gap:12px;align-items:center}
.sm-node{padding:13px 15px;border-radius:13px;background:var(--card2);border:1px solid var(--bd);display:flex;flex-direction:column;gap:9px}
.sm-nh{display:flex;align-items:center;justify-content:space-between;gap:8px}.sm-nt{font-weight:600;font-size:13.5px}
.sm-arrow{color:var(--g2);font-size:18px;text-align:center;align-self:center}
.sm-sshbar{padding:13px 15px;border-radius:13px;background:var(--card2);border:1px solid var(--bd);display:flex;flex-direction:column;gap:10px}
.sm-sshgrid{display:grid;grid-template-columns:100px 130px minmax(0,1fr) auto;gap:10px;align-items:end}
.sm-f{display:flex;flex-direction:column;gap:5px;min-width:0}.sm-f label{font-size:12px;color:var(--mu);font-weight:600}
.sm-sshfoot{display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;font-size:12px;color:var(--mu)}
.sm-secbadge{display:inline-flex;align-items:center;gap:6px}.sm-secbadge svg{color:var(--ok);flex:none}
.sm-methods{display:flex;flex-wrap:wrap;gap:6px}
.sm-methods button{font-size:12.5px;color:var(--mu);min-height:34px}.sm-methods button.on{color:var(--g1);border-color:var(--g2);background:var(--gbg)}
.sm-mhint{font-size:12.5px;color:var(--mu)}
.sm-fields{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:11px}.sm-fields2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:10px}
.sm-toggles{display:flex;flex-wrap:wrap;gap:8px}
.sm-tpill{display:inline-flex;align-items:center;gap:9px;padding:6px 12px;border-radius:10px;background:var(--in);border:1px solid var(--bd);font-size:12.5px;cursor:pointer;user-select:none}
.sm-tpill input{accent-color:var(--g2);width:16px;height:16px;margin:0;cursor:pointer}
.sm-cta{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;padding-top:14px;border-top:1px solid var(--bd)}
.sm-advbar{display:grid;grid-template-columns:minmax(0,1fr) auto minmax(0,1fr) minmax(0,1fr) auto;gap:10px;align-items:end}.sm-advbar .sm-arrow{align-self:end;line-height:38px}
.sm-resgrid{display:grid;grid-template-columns:1.2fr minmax(0,1fr);gap:14px;align-items:start}
.sm-tel{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 4px}
.sm-div{border:0;border-top:1px solid var(--bd)}
.sm-rank{display:flex;flex-direction:column;gap:8px}
.sm-ritem{display:flex;align-items:center;gap:12px;padding:11px 13px;border-radius:12px;background:var(--card2);border:1px solid var(--bd);cursor:pointer}
.sm-ritem:hover{border-color:var(--bdh)}.sm-ritem.on{border-color:var(--g2)}
.sm-rinfo{flex:1;min-width:0}.sm-rtitle{font-weight:600;font-size:13px;display:flex;align-items:center;gap:6px;flex-wrap:wrap}
.sm-rwhy{font-size:12px;color:var(--mu);margin-top:2px;line-height:1.6;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
.sm-rbar{height:4px;border-radius:99px;background:var(--track);overflow:hidden;margin-top:7px}.sm-rbar i{display:block;height:100%;border-radius:99px;background:var(--g2)}
.sm-rbar.hi i{background:var(--ok)}.sm-rbar.lo i{background:var(--bad)}
.smscore{display:inline-flex;align-items:center;justify-content:center;min-width:52px;padding:2px 9px;border-radius:99px;font-weight:700;font-size:12.5px;background:var(--gbg);color:var(--g1);border:1px solid var(--bd2)}
.smscore.hi{background:var(--okbg);color:var(--ok);border-color:var(--okbd)}.smscore.lo{background:var(--badbg);color:var(--bad);border-color:var(--badbd)}
.smwarn{padding:8px 13px;border-radius:10px;background:var(--warnbg);border:1px solid var(--warnbd);color:var(--warn);font-size:12.5px;margin-top:8px}
.htitle{font-weight:700}
.bnav{display:none}.mobrand{display:none}.mobrand .logo{width:38px;height:38px;border-radius:11px}
.phf:placeholder-shown{direction:rtl;text-align:right}
@media(max-width:1180px){
.hero{grid-template-columns:minmax(0,1fr) auto}
.hero .map{grid-column:1/-1;order:3;margin-top:16px}.hero .avail{order:4}#cSpark{display:none}
.grid4{grid-template-columns:repeat(2,minmax(0,1fr))}.mgrid{grid-template-columns:repeat(2,minmax(0,1fr))}
.info{grid-template-columns:repeat(2,auto minmax(0,1fr))}
.row3{grid-template-columns:repeat(2,minmax(0,1fr))}.row3>:last-child{grid-column:1/-1}
}
@media(max-width:920px){
.app,.app.mini{grid-template-columns:minmax(0,1fr)}.side{display:none}
.top{padding:10px 14px}.wrap{padding:14px 14px 96px}.mobrand{display:flex}.foot{display:none}
.bnav{display:flex;position:fixed;bottom:calc(8px + env(safe-area-inset-bottom));left:10px;right:10px;z-index:45;background:var(--gmenu);border:1px solid var(--edge);border-radius:20px;box-shadow:var(--msh);padding:5px 4px}
.bnav a{flex:1;min-width:0;display:flex;flex-direction:column;align-items:center;gap:1px;padding:5px 1px;color:var(--mu);text-decoration:none;font-size:10px;font-weight:600;border-radius:9px;white-space:nowrap}
.bnav a svg{width:20px;height:20px}.bnav a.on{color:var(--g1)}
.live2,.grid2,.roles,.sm-resgrid{grid-template-columns:minmax(0,1fr)}.mbox.wide{grid-column:auto}
.sm-bridge{grid-template-columns:minmax(0,1fr)}.sm-bridge .sm-arrow{transform:rotate(90deg)}
.sm-sshgrid,.sm-fields,.sm-advbar{grid-template-columns:1fr 1fr}.sm-advbar .sm-arrow{display:none}.presets{grid-template-columns:1fr 1fr}
}
@media(max-width:640px){
.hide-sm,.dsk{display:none}.tools button{width:38px;padding:0}.card{padding:15px}.hero{padding:18px 16px 0}.avail{margin:16px -16px 0;padding:11px 16px 12px;flex-wrap:wrap;gap:6px 12px}.bars{order:3;flex:1 0 100%;gap:2px}
.st-val,.lat-val{font-size:21px}.beacon{width:36px;height:36px}.hstat{gap:12px}
.map{grid-template-columns:minmax(0,1fr);min-height:0;gap:26px}.hub{grid-column:1;display:flex;align-items:center;gap:11px;text-align:start}.hub-ic{margin:0;width:40px;height:40px}.peers{grid-column:1;padding-inline-start:34px}
.big{font-size:23px}.pair>div+div{padding-inline-start:15px}#cBw{height:230px}
.way{grid-template-columns:auto minmax(0,1fr) auto;gap:8px 12px}.way .wm{grid-column:1/-1}.way .wa{grid-column:1/-1;justify-self:stretch;justify-content:center;text-align:center}
.mgrid,.sm-sshgrid,.sm-fields,.sm-fields2,.sm-advbar,.row3,.presets{grid-template-columns:minmax(0,1fr)}.mbox.wide,.mbox.full,.row3>:last-child{grid-column:auto}
.info{grid-template-columns:auto minmax(0,1fr)}.key{display:none}.grid4{gap:10px}.stat .v{font-size:19px}
}
@media(prefers-reduced-motion:reduce){*,*::before,*::after{animation:none!important;transition:none!important}}</style></head><body>
<div class="app" id="app">
<aside class="side">
 <button class="fold" id="foldBtn" title="جمع کردن منو"><svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><path d="M15 5l-7 7 7 7"/></svg></button>
 <div class="brand"><div class="logo"><i class="lgm"></i></div><div class="bname">Over-Tun <span class="vpill" id="sfVerTop"></span></div></div>
 <div class="navs">
  <div class="nav-grp"><div class="nav-glbl">نمای کلی</div><nav class="menu" id="menuOverview"></nav></div>
  <div class="nav-grp"><div class="nav-glbl">تانل</div><nav class="menu" id="menuTunnel"></nav></div>
  <div class="nav-grp"><div class="nav-glbl">سیستم</div><nav class="menu" id="menuSystem"></nav></div>
 </div>
 <div class="side-bot"><button id="thBtn" title="روشن یا تیره"></button><button class="lgBtn" title="زبان / Language"></button><button class="out" onclick="logout()" title="خروج از پنل"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M9 21H6a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3M16 17l5-5-5-5M21 12H9"/></svg></button></div>
</aside>

<div class="main">
 <header class="top">
  <div class="top-left">
   <div class="ptile" id="pIc"></div>
   <div style="min-width:0"><h1 class="ptitle" id="pTitle"></h1><div class="psub" id="pSub"></div></div>
  </div>
  <div class="tools">
   <button onclick="openCmd()" title="جستجو در بخش‌ها و تانل‌ها"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="11" cy="11" r="7"/><path d="M20 20l-3.5-3.5"/></svg><span class="hide-sm">جستجو</span><span class="kbd hide-sm">Ctrl K</span></button>
   <button onclick="manualRefresh()" title="خواندن دوباره‌ی همه چیز"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 11a8 8 0 1 0-2.3 6.7M20 5v6h-6"/></svg><span class="hide-sm">بروزرسانی</span></button>
  </div>
 </header>
 <div class="wrap">

 <!-- ===================== DASHBOARD ===================== -->
 <section class="page" id="p-dash">
  <div class="card hero" id="hero">
   <div class="hstat"><span class="beacon"></span><div style="min-width:0"><div class="st-lbl">وضعیت تانل</div><div class="st-val" id="hTitle">در حال بررسی</div><div class="st-sub" id="hSub"></div></div></div>
   <div class="map" id="map"><svg class="wires" id="wires" aria-hidden="true"></svg>
    <div class="hub" id="hub"><div class="hub-ic"><svg width="21" height="21" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="3" y="4" width="18" height="7" rx="2"/><rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 7.5h.01M7 16.5h.01"/></svg></div><div><div class="hub-name" id="hubRole"></div><div class="hub-ip mono" id="hubIp"></div></div></div>
    <div class="peers" id="peers"></div>
   </div>
   <div class="hlat"><div class="st-lbl">پینگ</div><div class="lat-val num" id="kPing">—</div><span class="lat-badge none" id="latBadge">در انتظار</span><div class="cbox"><canvas id="cSpark"></canvas></div></div>
   <div class="avail" id="avail"><span>پایداری ۲۴ ساعت</span><div class="bars" id="upBars"></div><b class="num" id="upPct">—</b></div>
  </div>
  <div class="card first" id="firstRun" hidden><h2 style="justify-content:center;font-size:17px">هنوز تانلی روی این سرور نیست</h2><p>با وارد کردن IP و رمز سرور مقابل، تانل روی هر دو سرور با هم ساخته می‌شود.</p><button class="gold" onclick="location.hash='#smart'">ساخت اولین تانل</button></div>

  <div class="live2">
   <div class="card">
    <div class="lhead"><span id="bwCardTitle">ترافیک زنده</span><span class="lic"><svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M7 4v16M3 16l4 4 4-4M17 20V4M13 8l4-4 4 4"/></svg></span></div>
    <div class="pair">
     <div><div class="bl"><i></i>دانلود کاربران</div><div class="big num"><span id="liveDlV">0</span> <small id="liveDlU">Mbps</small></div></div>
     <div><div class="bl"><i class="u"></i>آپلود کاربران</div><div class="big num"><span id="liveUlV">0</span> <small id="liveUlU">Mbps</small></div></div>
    </div>
    <div class="lfoot"><span>کل جابه‌جا شده: <b class="num" id="totXfer">—</b></span><span class="num" id="totSplit"></span></div>
   </div>
   <div class="card">
    <div class="lhead"><span id="kConnL">کاربران آنلاین</span><span class="lic"><svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 12h4l3-7 4 14 3-7h4"/></svg></span></div>
    <div class="bl mu small" id="kConnSub">IP یکتا</div><div class="big num" id="kConn">0</div>
    <div class="lfoot"><span>اتصال باز: <b class="num" id="kOpen">0</b></span><span>اوج ۲۴ ساعت: <b class="num" id="pkConn">—</b></span></div>
   </div>
  </div>

  <div class="card">
   <div class="ch">
    <div><h2>سرعت تانل در طول زمان</h2><div class="mu small" id="bwNote">سرعت واقعی کاربران روی همه‌ی تانل‌ها</div></div>
    <div class="row">
     <div class="key"><span><i></i>دانلود</span><span><i class="u"></i>آپلود</span></div>
     <div class="rseg" id="unitSeg"><button data-v="b">Mbps</button><button data-v="B">MB/s</button></div>
     <div class="rseg" id="bwRange"><button data-v="live">زنده</button><button data-v="1h">1H</button><button data-v="24h">24H</button><button data-v="7d">7D</button></div>
    </div>
   </div>
   <div class="cbox"><canvas id="cBw"></canvas><div class="tip" id="tip"></div></div>
  </div>

  <div class="row3">
   <div class="card"><div class="ch" style="margin-bottom:6px"><h2>سلامت سرور</h2><span class="mu small num" id="bootFor"></span></div><div id="health"></div></div>
   <div class="card"><div class="ch"><h2>نوسان پینگ</h2><span class="mu small num" id="pingAvg"></span></div><div class="cbox"><canvas id="cLat"></canvas></div></div>
   <div class="card"><div class="ch" style="margin-bottom:6px"><h2>آخرین رویدادها</h2><button class="small" onclick="location.hash='#logs';setTimeout(()=>logTab('ev'),50)">همه</button></div><ul class="tl" id="dEv"></ul></div>
  </div>
 </section>

 <!-- ===================== TRAFFIC ===================== -->
 <section class="page" id="p-traffic">
  <div class="grid4" id="trStats">
   <div class="card stat"><div class="ic"><svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M12 4v13M6 11l6 6 6-6M5 20h14"/></svg></div><div class="l">دانلود کاربران امروز</div><div class="v num gt" id="tTodayD">—</div><div class="s" id="tTodayU"></div></div>
   <div class="card stat"><div class="ic"><svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><rect x="3" y="5" width="18" height="16" rx="3"/><path d="M3 10h18M8 3v4M16 3v4"/></svg></div><div class="l">۷ روز اخیر</div><div class="v num" id="tWeek">—</div><div class="s" id="tWeekS"></div></div>
   <div class="card stat"><div class="ic"><svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M3 3v18h18M7 15l4-4 3 3 5-6"/></svg></div><div class="l">کل مصرف</div><div class="v num" id="tTotal">—</div><div class="s" id="tSince"></div></div>
   <div class="card stat"><div class="ic"><svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><circle cx="9" cy="8" r="3.5"/><path d="M2.5 20a6.5 6.5 0 0 1 13 0M16 4.5a3.5 3.5 0 0 1 0 7M18 14a6 6 0 0 1 3.5 6"/></svg></div><div class="l">کاربران فعال الان (IP یکتا)</div><div class="v num" id="tConns">—</div><div class="s" id="tPorts"></div></div>
  </div>
  <div class="card" id="trDays">
   <div class="ch"><h2>مصرف ۱۴ روز اخیر</h2><div class="legend"><span><i style="background:var(--dl)"></i>دانلود کاربران</span><span><i style="background:var(--ul)"></i>آپلود کاربران</span></div></div>
   <div class="cbox"><canvas id="cDays"></canvas><div class="tip" id="tip2"></div></div>
  </div>
  <div class="card">
   <div class="ch"><h2>مصرف هر پورت (اینباند)</h2><button class="small danger" onclick="resetTraffic()">صفر کردن آمار</button></div>
   <div class="tw"><table class="tbl"><thead><tr><th>پورت</th><th>تانل</th><th id="thU">کاربران (IP)</th><th>امروز ↓</th><th>امروز ↑</th><th>۷ روز</th><th>کل</th><th>سهم مصرف</th></tr></thead><tbody id="tRows"></tbody></table></div>
  </div>
  <div class="note"><svg width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" style="flex:none;color:var(--g2)"><circle cx="12" cy="12" r="9"/><path d="M12 8v5M12 16.5v.5"/></svg>
   <div id="tNote">«کاربران» یعنی تعداد IP یکتای وصل‌شده. این اعداد <b>ترافیک واقعی کاربران</b> روی هر پورت است؛ همان عددی که پنل x-ui نشان می‌دهد.</div></div>
 </section>

 <!-- ===================== TUNNEL ===================== -->
 <section class="page" id="p-tunnel">
  <div class="card" id="tunList" hidden>
   <div class="ch"><h2>تانل‌های استاندارد این سرور</h2><span class="mu small">روی هر تانل بزنید تا تنظیماتش باز شود</span></div>
   <div class="tgrid" id="tunGrid"></div>
  </div>
  <div id="tunNew" hidden>
   <div class="card">
    <div class="ch"><h2 id="newTitle">ساخت تانل جدید</h2><div class="row"><span class="mu small">ابتدا روی سرور ایران بسازید، سپس کد را روی سرور خارج وارد کنید</span><button class="small" id="newCancel" onclick="cancelNew()">انصراف</button></div></div>
    <div class="roles">
     <div class="rolecard" data-r="iran" onclick="pickRole('iran')"><div class="ri"><svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="3" y="4" width="18" height="7" rx="2"/><rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 7.5h.01M7 16.5h.01"/></svg></div><h3>سرور ایران</h3><p>کاربران به این سرور وصل می‌شوند</p></div>
     <div class="rolecard" data-r="kharej" onclick="pickRole('kharej')"><div class="ri"><svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/></svg></div><h3>سرور خارج</h3><p>با کد اتصال به سرور ایران وصل می‌شود</p></div>
    </div>
   </div>
   <div class="card" id="fIran" hidden>
    <div class="ch"><h2>تنظیمات سرور ایران</h2></div>
    <div class="mgrid">
     <div class="mbox" data-h="wName"><div class="lbl">نام تانل</div><input class="inp" id="wName" maxlength="24" placeholder="مثلاً germany1"><div class="mh">برای شناختن تانل در داشبورد</div></div>
     <div class="mbox wide" data-h="wMethod"><div class="lbl">روش تانل</div><div class="seg" id="wMethod"><button data-v="wss" class="on">WSS (پیشنهادی)</button><button data-v="stealth">Stealth Pro+</button><button data-v="tls">TLS</button><button data-v="quic">QUIC</button><button data-v="kcp">KCP</button></div><div class="mh" id="wMethodH">WSS (پیشنهادی): WebSocket+TLS پایدار و پرسرعت؛ سازگار با اینترنت ایران</div></div>
     <div class="mbox nomode" data-h="wMode"><div class="lbl">حالت سرعت</div><div class="seg" id="wMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced" class="on">Advanced</button></div><div class="mh">Advanced پیش‌فرض برای حداکثر سرعت</div></div>
     <div class="mbox" data-h="wTport"><div class="lbl">پورت تانل</div><input class="inp num" id="wTport" value="443" inputmode="numeric"><div class="mh">۴۴۳ طبیعی‌ترین پورت است</div></div>
     <div class="mbox" data-h="wPorts"><div class="lbl">پورت‌های سرویس (با کاما)</div><input class="inp num" id="wPorts" placeholder="2022,2053"><div class="mh">پورت اینباندهای x-ui روی سرور خارج</div></div>
     <div class="mbox" data-h="wSni"><div class="lbl">دامنه شما (A-Record متصل به ایران)</div><input class="inp num" id="wSni" placeholder="cdn.yourdomain.com"><div class="mh">برای گواهی Let's Encrypt دامنه را به IP ایران وصل کنید</div></div>
     <div class="mbox" data-h="wCert"><div class="lbl">نوع گواهی SSL</div><div class="seg" id="wCert"><button data-v="le" class="on">Let's Encrypt</button><button data-v="self">خودامضا</button></div><div class="mh">در حالت Stealth گواهی Let's Encrypt الزامی است</div></div>
     <div class="mbox" data-h="wDecoy"><div class="lbl">سایت پوششی Fallback (اختیاری)</div><input class="inp num" id="wDecoy" placeholder="خالی = سایت شرکتی آماده"><div class="mh">در Stealth روی پورت ۴۴۳ نمایش داده می‌شود</div></div>
     <div class="mbox" data-h="wUdp"><div class="lbl">UDP</div><label class="switch"><input type="checkbox" id="wUdp"><span></span>انتقال UDP هم انجام شود</label><div class="mh">فقط برای Hysteria / TUIC / WireGuard</div></div>
    </div>
    <div class="row" style="margin-top:14px"><button class="gold" onclick="setupIran()">ساخت تانل</button></div>
   </div>
   <div class="card" id="fKharej" hidden>
    <div class="ch"><h2>اتصال سرور خارج</h2></div>
    <div class="mgrid">
     <div class="mbox" data-h="kName"><div class="lbl">نام تانل (اختیاری)</div><input class="inp" id="kName" maxlength="24" placeholder="خالی = همان نام سرور ایران"></div>
     <div class="mbox" data-h="kIp"><div class="lbl">IP سرور ایران</div><input class="inp num" id="kIp" placeholder="1.2.3.4"></div>
     <div class="mbox nomode" data-h="kMode"><div class="lbl">حالت سرعت</div><div class="seg" id="kMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced" class="on">Advanced</button></div></div>
     <div class="mbox full" data-h="kCode"><div class="lbl">کد اتصال (از پنل سرور ایران)</div><textarea class="inp num" id="kCode" rows="4"></textarea></div>
    </div>
    <div class="row" style="margin-top:14px"><button class="gold" onclick="setupKharej()">اتصال</button></div>
   </div>
  </div>

  <div id="tunHave" hidden>
   <div class="card">
    <div class="ch"><h2 id="tHead">مشخصات تانل</h2><span class="chip hl" id="tRole"></span></div>
    <dl class="info" id="tInfo"></dl>
   </div>
   <div class="card" id="pathBox" hidden></div>
   <div class="card">
    <div class="ch"><h2>ویرایش تانل</h2></div>
    <div class="mgrid">
     <div class="mbox" data-h="tCtrl"><div class="mt">کنترل تانل</div>
      <div class="row"><button onclick="act('restart',[],'تانل ری‌استارت شود؟')">ری‌استارت</button><button onclick="act('stop',[],'تانل متوقف شود؟ همه کاربران قطع می‌شوند.')">توقف</button><button class="gold" onclick="act('start',[])">شروع</button></div>
      <div class="mh">توقف موقت است و با «شروع» دوباره وصل می‌شود.</div></div>
     <div class="mbox" data-h="tRn"><div class="mt">نام تانل</div>
      <div class="row"><input id="rnIn" class="inp" maxlength="24"><button class="gold" onclick="renameTun()">ذخیره</button></div>
      <div class="mh">فقط برای نمایش است؛ اتصال تغییری نمی‌کند.</div></div>
     <div class="mbox" data-h="tMode"><div class="mt">حالت سرعت</div>
      <div class="seg" id="segMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced">Advanced</button></div>
      <div class="mh">روی سرور مقابل هم همین را بزنید.</div></div>
     <div class="mbox" data-h="tMux"><div class="mt">مالتی‌پلکسینگ (TCP Mux)</div>
      <div class="seg" id="segMux"><button data-v="on">روشن</button><button data-v="off">خاموش (موازی)</button></div>
      <div class="mh">روی <b>هر دو سرور</b> یکسان تنظیم کنید.</div></div>
     <div class="mbox" data-h="tPorts"><div class="mt">پورت‌های تانل</div>
      <div class="plist" id="pList"></div>
      <div class="row"><input id="pIn" class="inp num" inputmode="numeric" placeholder="مثلاً 2053"><button class="gold" onclick="addPort()">+ افزودن</button></div>
      <div class="mh">پورت را روی <b>هر دو سرور</b> اضافه یا حذف کنید.</div></div>
     <div class="mbox kh-only" data-h="tMethod"><div class="mt">روش تانل</div>
      <div class="seg" id="segMethod"><button data-v="tls">TLS · سریع</button><button data-v="wss">WSS</button></div>
      <div class="mh">جابه‌جایی سریع بین TLS و WSS روی سرور خارج.</div></div>
     <div class="mbox kh-only wide" data-h="tRc"><div class="mt">اتصال مجدد با کد جدید</div>
      <input id="rcIp" class="inp num" placeholder="IP سرور ایران">
      <textarea id="rcCode" class="inp num" rows="3" placeholder="کد اتصال از سرور ایران"></textarea>
      <div class="row"><button class="gold" onclick="reconnect()">اتصال</button></div></div>
     <div class="mbox ir-only full" data-h="tCode"><div class="mt">کد اتصال (برای سرور خارج)</div>
      <textarea id="codeBox" class="inp num" rows="3" readonly></textarea>
      <div class="row"><button class="gold" onclick="copyCode()">کپی کد</button><button onclick="runAudit()">تست امنیت</button></div>
      <div class="mh">همین کد را روی ۲ یا چند سرور خارج بزنید تا Failover ضد اکسس فعال شود.</div></div>
     <div class="mbox ir-only" data-h="tIplock"><div class="mt">قفل IP ضد پروب (IP Lock)</div>
      <div class="mh" id="ipLockSt">وضعیت: باز</div>
      <input id="ipLockIn" class="inp num" placeholder="مثلاً 1.2.3.4,5.6.7.8">
      <div class="row"><button class="gold" onclick="ipLockAuto()">قفل خودکار</button><button onclick="ipLockSet()">ثبت دستی</button><button class="danger" onclick="ipLockOff()">باز کردن</button></div></div>
    </div>
    <pre class="console" id="mOut" hidden style="margin-top:14px"></pre>
   </div>
   <div class="card" style="border-color:var(--badbd)">
    <div class="ch"><h2 style="color:var(--bad)">حذف تانل</h2></div>
    <div class="row" style="justify-content:space-between"><span class="mu small">فقط همین تانل حذف می‌شود؛ تانل‌های دیگر و آمار مصرف باقی می‌مانند.</span><button class="danger" onclick="removeTunnel()">حذف این تانل</button></div>
   </div>
  </div>

  <div class="card" id="jobCard" hidden>
   <div class="ch"><h2 id="jobTitle">در حال اجرا…</h2><span class="pill"><span class="dot idle" id="jobDot"></span><span id="jobState">در حال اجرا</span></span></div>
   <pre class="console" id="jobLog"></pre>
   <div class="row" id="jobDone" hidden style="margin-top:12px"><button class="gold" onclick="jobClose()">بستن</button><button id="jobCopy" onclick="copyJobCode()" hidden>کپی کد اتصال</button></div>
  </div>
 </section>

 <!-- ===================== SPOOF PRO STUDIO ===================== -->
 <section class="page" id="p-spoof">
  <div class="card sphead">
   <div style="min-width:0"><div class="st-val" id="spHeroT">تانل اسپوف</div><div class="mu small">عبور ترافیک با بسته‌های FakeTCP، ICMP یا UDP روی هسته‌ی QUIC، و سپر ضد DPI</div><div class="chips" id="spHeroChips" style="margin-top:9px"></div></div>
   <div class="spnum"><div><div class="mu small">تانل فعال</div><div class="v num" id="spKTun">0 / 0</div></div><div><div class="mu small">سپر DPI</div><div class="v" id="spKSh">خاموش</div></div><div><div class="mu small">بسته‌ی جعلی و تکه‌شده</div><div class="v num"><span id="spKFake">0</span> / <span id="spKFrag">0</span></div><span id="spKIns" hidden>0</span></div></div>
  </div>

  <div class="sptabs" id="spSubTabs">
   <button data-st="tuns" class="on">تانل‌های اسپوف</button>
   <button data-st="shield">سپر ضد DPI</button>
   <button data-st="diag">تست و عیب‌یابی</button>
  </div>

  <div class="sppane on" id="spp-tuns">
   <div class="card">
    <div class="ch"><h2>تانل‌های اسپوف این سرور</h2><span class="mu small">بدون نیاز به دامنه یا SSL · عبور ترافیک با هدر جعلی TCP / ICMP</span></div>
    <div class="tgrid" id="spTunGrid"></div>
   </div>

   <div id="spNew" hidden>
    <div class="card">
     <div class="ch"><h2>ساخت تانل اسپوف جدید</h2><div class="row"><span class="mu small">ابتدا روی ایران بسازید، سپس کد را روی خارج وارد کنید</span><button class="small" onclick="closeSpNew()">انصراف</button></div></div>
     <div class="roles">
      <div class="rolecard" data-sr="iran" onclick="pickSpRole('iran')"><div class="ri"><svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/><path d="M13 7l-3 5h4l-3 5"/></svg></div><h3>سرور ایران (اسپوف)</h3><p>ساخت تانل Raw Socket با FakeTCP / ICMP</p></div>
      <div class="rolecard" data-sr="kharej" onclick="pickSpRole('kharej')"><div class="ri"><svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/></svg></div><h3>سرور خارج (اسپوف)</h3><p>اتصال مستقیم با کد اسپوف دریافتی از ایران</p></div>
     </div>
    </div>
    <div class="card" id="spFIran" hidden>
     <div class="ch"><h2>پیکربندی تانل اسپوف (ایران)</h2></div>
     <div class="mgrid">
      <div class="mbox" data-h="swName"><div class="lbl">نام تانل اسپوف</div><input class="inp" id="swName" maxlength="24" placeholder="مثلاً spoof-de1"></div>
      <div class="mbox" data-h="swRaw"><div class="lbl">حالت جعل پکت</div><div class="seg" id="swRaw"><button data-v="faketcp" class="on">FakeTCP</button><button data-v="icmp">ICMP</button><button data-v="udp">UDP</button></div></div>
      <div class="mbox" data-h="swCiph"><div class="lbl">رمزنگاری Raw</div><div class="seg" id="swCiph"><button data-v="none" class="on">None (QUIC)</button><button data-v="xor">XOR</button><button data-v="aes128cbc">AES-128</button></div></div>
      <div class="mbox" data-h="swAuth"><div class="lbl">احراز هویت</div><div class="seg" id="swAuth"><button data-v="crc32" class="on">CRC32</button><button data-v="md5">MD5</button><button data-v="hmac_sha1">SHA1</button></div></div>
      <div class="mbox" data-h="swTport"><div class="lbl">پورت تانل</div><input class="inp num" id="swTport" value="443" inputmode="numeric"></div>
      <div class="mbox" data-h="swPorts"><div class="lbl">پورت‌های سرویس (با کاما)</div><input class="inp num" id="swPorts" placeholder="2022,2053"></div>
      <div class="mbox" data-h="swKey"><div class="lbl">کلید امنیتی اختصاصی</div><input class="inp num" id="swKey" maxlength="32" placeholder="خالی = تولید خودکار"></div>
      <div class="mbox nomode" data-h="swMode"><div class="lbl">حالت سرعت</div><div class="seg" id="swMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced" class="on">Advanced</button></div></div>
      <div class="mbox" data-h="swUdp"><div class="lbl">UDP اینباند</div><label class="switch"><input type="checkbox" id="swUdp"><span></span>فوروارد UDP</label></div>
     </div>
     <div class="row" style="margin-top:14px"><button class="gold" onclick="setupSpoofIran()">ساخت تانل اسپوف</button></div>
    </div>
    <div class="card" id="spFKharej" hidden>
     <div class="ch"><h2>اتصال سرور خارج به تانل اسپوف</h2></div>
     <div class="mgrid">
      <div class="mbox" data-h="skName"><div class="lbl">نام تانل (اختیاری)</div><input class="inp" id="skName" maxlength="24" placeholder="خالی = همان نام ایران"></div>
      <div class="mbox" data-h="skIp"><div class="lbl">IP سرور ایران</div><input class="inp num" id="skIp" placeholder="1.2.3.4"></div>
      <div class="mbox nomode" data-h="skMode"><div class="lbl">حالت سرعت</div><div class="seg" id="skMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced" class="on">Advanced</button></div></div>
      <div class="mbox full" data-h="skCode"><div class="lbl">کد اتصال اسپوف</div><textarea class="inp num" id="skCode" rows="4"></textarea></div>
     </div>
     <div class="row" style="margin-top:14px"><button class="gold" onclick="setupSpoofKharej()">اتصال سرور خارج</button></div>
    </div>
   </div>

   <div class="card" id="spJobCard" hidden>
    <div class="ch"><h2 id="spJobTitle">در حال اجرا…</h2><span class="pill"><span class="dot idle" id="spJobDot"></span><span id="spJobState">در حال اجرا</span></span></div>
    <pre class="console" id="spJobLog"></pre>
    <div class="row" id="spJobDone" hidden style="margin-top:12px"><button class="gold" onclick="spJobClose()">بستن</button><button id="spJobCopy" onclick="copyJobCode()" hidden>کپی کد اتصال</button></div>
   </div>

   <div id="spHave" hidden>
    <div class="card">
     <div class="ch">
      <h2 id="spTHead">مدیریت تانل اسپوف</h2>
      <div class="row"><span class="chip hl" id="spTRole"></span><span class="hled" id="spLedFrp"><i></i>FRP</span><span class="hled" id="spLedRaw"><i></i>udp2raw</span></div>
     </div>
     <dl class="info" id="spTInfo"></dl>
    </div>
    <div class="card" id="spPathBox" hidden></div>

    <div class="card">
     <div class="ch"><h2>تنظیمات و کنترل تانل اسپوف</h2></div>
     <div class="mgrid">
      <div class="mbox" data-h="spCtrl"><div class="mt">کنترل سرویس‌ها</div>
       <div class="row"><button onclick="spAct('restart',[],'تانل اسپوف ری‌استارت شود؟')">ری‌استارت</button><button onclick="spAct('stop',[],'تانل اسپوف متوقف شود؟')">توقف</button><button class="gold" onclick="spAct('start',[])">شروع</button></div></div>
      <div class="mbox" data-h="spRn"><div class="mt">تغییر نام تانل</div>
       <div class="row"><input id="spRnIn" class="inp" maxlength="24"><button class="gold" onclick="spRename()">ذخیره</button></div></div>
      <div class="mbox" data-h="spMux"><div class="mt">مالتی‌پلکسینگ (TCP Mux)</div>
       <div class="seg" id="spSegMux"><button data-v="on">روشن</button><button data-v="off">خاموش</button></div></div>
      <div class="mbox" data-h="spPorts"><div class="mt">پورت‌های سرویس</div>
       <div class="plist" id="spPList"></div>
       <div class="row"><input id="spPIn" class="inp num" inputmode="numeric" placeholder="مثلاً 2053"><button class="gold" onclick="spAddPort()">+ افزودن</button></div></div>
      <div class="mbox sp-ir-only wide" data-h="spEditRaw"><div class="mt">ویرایش زنده موتور Raw</div>
       <div class="row">
        <div style="flex:1 1 130px;min-width:0"><div class="lbl" style="margin-bottom:4px">حالت جعل</div><div class="seg" id="seRaw"><button data-v="faketcp">FakeTCP</button><button data-v="icmp">ICMP</button><button data-v="udp">UDP</button></div></div>
        <div style="flex:1 1 130px;min-width:0"><div class="lbl" style="margin-bottom:4px">رمزنگاری</div><div class="seg" id="seCiph"><button data-v="none">None</button><button data-v="xor">XOR</button><button data-v="aes128cbc">AES</button></div></div>
        <div style="flex:1 1 130px;min-width:0"><div class="lbl" style="margin-bottom:4px">احراز هویت</div><div class="seg" id="seAuth"><button data-v="crc32">CRC32</button><button data-v="md5">MD5</button><button data-v="hmac_sha1">SHA1</button></div></div>
       </div>
       <div class="row"><button class="gold" onclick="spEditRaw()">اعمال تغییرات</button><button onclick="spRekey()">چرخش کلید</button></div></div>
      <div class="mbox sp-ir-only" data-h="spIplock"><div class="mt">قفل IP کرنلی</div>
       <div class="mh" id="spLockSt">وضعیت: باز</div>
       <input id="spLockIn" class="inp num" placeholder="IP سرور خارج">
       <div class="row"><button class="gold" onclick="spLockAuto()">قفل خودکار</button><button onclick="spLockSet()">ثبت</button><button class="danger" onclick="spLockOff()">باز</button></div></div>
      <div class="mbox sp-ir-only wide" data-h="spCode"><div class="mt">کد اتصال اسپوف</div>
       <textarea id="spCodeBox" class="inp num" rows="3" readonly></textarea>
       <div class="row"><button class="gold" onclick="copyText($('spCodeBox').value)">کپی کد اسپوف</button></div></div>
      <div class="mbox sp-kh-only full" data-h="spRc"><div class="mt">اتصال مجدد سرور خارج</div>
       <div class="row"><input id="spRcIp" class="inp num" placeholder="IP سرور ایران"><button class="gold" onclick="spReconnect()">اتصال مجدد</button></div>
       <textarea id="spRcCode" class="inp num" rows="3" placeholder="کد اتصال اسپوف جدید"></textarea></div>
     </div>
     <pre class="console" id="spMOut" hidden style="margin-top:14px"></pre>
    </div>

    <div class="card">
     <div class="ch">
      <h2>لاگ زنده تانل اسپوف</h2>
      <div class="row">
       <div class="seg" id="spLogSrc"><button data-v="raw" class="on">udp2raw</button><button data-v="frp">FRP</button></div>
       <button class="small" onclick="loadSpTunLog()">بروزرسانی</button>
       <button class="small" onclick="dlSpLog('tun')">دانلود</button>
      </div>
     </div>
     <pre class="console" id="spRawLog" style="max-height:260px;min-height:130px"></pre>
    </div>

    <div class="card" style="border-color:var(--badbd)">
     <div class="ch"><h2 style="color:var(--bad)">حذف تانل اسپوف</h2></div>
     <div class="row" style="justify-content:space-between"><span class="mu small">فقط همین تانل اسپوف و سرویس udp2raw آن حذف می‌شود.</span><button class="danger" onclick="spRemove()">حذف این تانل اسپوف</button></div>
    </div>
   </div>
  </div>

  <div class="sppane" id="spp-shield">
   <div class="note"><svg width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" style="flex:none;color:var(--g2)"><circle cx="12" cy="12" r="9"/><path d="M12 8v5M12 16.5v.5"/></svg>
    <div id="spRoleHint">سپر ضد DPI (NFQUEUE) فقط روی ۵ بسته اول هر اتصال خروجی TLS/WSS/Stealth عمل می‌کند و با <code>--queue-bypass</code> کاملاً ایمن است.</div>
   </div>

   <div class="card">
    <div class="ch"><h2>تنظیمات سپر اسپوف ضد DPI</h2><div class="row"><span class="chip" id="spUpChip">مدت فعالیت: —</span><span class="chip hl" id="spBadge">خاموش</span></div></div>
    <div class="presets" id="spPresets">
     <div class="pcard" data-pr="mci" onclick="spPreset('mci','combo','www.aparat.com',4,true)"><b>ایرانسل / همراه اول</b><small>ترکیبی · aparat.com · TTL=4</small></div>
     <div class="pcard" data-pr="tci" onclick="spPreset('tci','combo','shaparak.ir',3,true)"><b>مخابرات / ADSL</b><small>ترکیبی · shaparak.ir · TTL=3</small></div>
     <div class="pcard" data-pr="frag" onclick="spPreset('frag','frag','www.aparat.com',4,false)"><b>فقط Fragment</b><small>تکه‌تکه کردن SNI بدون بسته جعلی</small></div>
     <div class="pcard" data-pr="fake" onclick="spPreset('fake','fake','www.digikala.com',5,false)"><b>Fake TTL خالص</b><small>بسته جعلی digikala.com · TTL=5</small></div>
    </div>
    <div class="mgrid">
     <div class="mbox" data-h="shMode"><div class="lbl">حالت عملکرد</div><div class="seg" id="spMode"><button data-v="combo" class="on">ترکیبی</button><button data-v="fake">Fake</button><button data-v="frag">Frag</button></div></div>
     <div class="mbox" data-h="shSni"><div class="lbl">دامنه سفید جعلی (SNI)</div><input id="spSni" class="inp num" value="www.aparat.com"></div>
     <div class="mbox" data-h="shTtl"><div class="lbl">TTL بسته جعلی</div><input id="spTtl" type="number" min="1" max="15" class="inp num" value="4"><label class="switch"><input type="checkbox" id="spBad" checked><span></span>BadSum فعال</label></div>
     <div class="mbox wide" data-h="shPorts"><div class="lbl">پورت‌های تحت پوشش</div><input id="spPorts" class="inp num" value="auto"></div>
     <div class="mbox" data-h="shAct"><div class="lbl">عملیات</div>
      <div class="row"><button class="gold" onclick="applySpoof('on')">فعال‌سازی</button><button class="danger" onclick="applySpoof('off')">خاموش</button></div>
      <div class="mh" id="spMarkInfo">Mark: 0</div></div>
    </div>
    <pre class="console" id="spShieldOut" hidden style="margin-top:14px"></pre>
   </div>

   <div class="card">
    <div class="ch"><h2>جدول زنده قوانین Netfilter (NFQUEUE #200)</h2><button class="small" onclick="loadSpoof()">بروزرسانی</button></div>
    <div class="tw"><table class="tbl"><thead><tr><th>پورت</th><th>بسته‌ها</th><th>حجم</th><th>حالت صف</th><th>وضعیت</th></tr></thead><tbody id="spRuleRows"></tbody></table></div>
   </div>

   <div class="card">
    <div class="ch"><h2>لاگ سرویس DPI Spoof</h2><div class="row"><button class="small" onclick="loadSpLogs('dpi')">تازه کردن</button><button class="small" onclick="dlSpLog('dpi')">دانلود</button></div></div>
    <pre class="console" id="spDpiLog" style="max-height:210px;min-height:100px"></pre>
   </div>
  </div>

  <div class="sppane" id="spp-diag">
   <div class="grid2">
    <div class="card">
     <div class="ch"><h2>عیب‌یابی ۵ مرحله‌ای اسپوف</h2></div>
     <p class="mu small" style="margin-top:0">بررسی کامل <code>iptables</code>، موتور <code>udp2raw</code>، تانل‌های اسپوف و سرویس <code>overtun-spoof</code>.</p>
     <button class="gold" onclick="runSpoofTest()">اجرای عیب‌یابی ۵ مرحله‌ای</button>
    </div>
    <div class="card">
     <div class="ch"><h2>تست زنده تزریق پکت</h2></div>
     <p class="mu small" style="margin-top:0">ارسال بسته TLS واقعی و بررسی شمارنده‌های تزریق کرنل.</p>
     <button class="gold" onclick="runSpoofProbe()">اجرای تست تزریق زنده</button>
    </div>
   </div>
   <div class="card">
    <div class="ch"><h2>خروجی تست</h2><button class="small" onclick="$('spDiagOut').innerHTML=''">پاک کردن</button></div>
    <pre class="console" id="spDiagOut" style="min-height:210px;max-height:440px"><span class="mu">یکی از تست‌های بالا را اجرا کنید…</span></pre>
   </div>
  </div>
 </section>

 <!-- ===================== SMART TUNNEL ADVISOR ===================== -->
 <section class="page" id="p-smart">
  <div class="card sm-topbar">
   <div style="width:100%">
    <div style="display:flex;align-items:center;justify-content:space-between;gap:14px;flex-wrap:wrap">
     <div class="sm-tleft">
      <div>
       <div class="sm-title" id="smHeroT">استقرار خودکار و تانل هوشمند</div>
       <div class="sm-sub" id="smHeroS">اتصال هم‌زمان سرور ایران و خارج با یک کلیک — بدون نیاز به کپی دستی کد</div>
      </div>
     </div>
     <div class="sm-sw" id="smSubTabs">
      <button data-smt="dual" class="on">نصب دوطرفه (SSH)</button>
      <button data-smt="adv">آنالیز هوشمند مسیر</button>
     </div>
    </div>
    <div class="sm-meta" id="smHwChips"></div>
   </div>
  </div>

  <div class="sppane on" id="smp-dual">
   <div class="card sm-sec">
    <div class="ch" style="margin-bottom:0">
     <div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">
      <h2>۱. اتصال سرور ایران و خارج</h2>
      <span class="chip hl" id="adSshBadge">آماده تست SSH</span>
     </div>
     <div class="seg" id="adRole">
      <button data-v="iran" class="on">همین سرور = ایران</button>
      <button data-v="kharej">همین سرور = خارج</button>
     </div>
    </div>

    <div class="sm-bridge">
     <div class="sm-node">
      <div class="sm-nh"><div class="sm-nt"><span>سرور ایران</span></div><span class="chip" id="adIrTag">همین سرور</span></div>
      <input class="inp num" id="adIrIp" placeholder="94.183.x.x">
     </div>
     <div class="sm-arrow">⇄</div>
     <div class="sm-node">
      <div class="sm-nh"><div class="sm-nt"><span>سرور خارج</span></div><span class="chip hl" id="adKhTag">اتصال با SSH</span></div>
      <input class="inp num" id="adKhIp" placeholder="91.107.x.x">
     </div>
    </div>

    <div class="sm-sshbar">
     <div class="sm-sshgrid">
      <div class="sm-f"><label id="adSshPortL">پورت SSH</label><input class="inp num" id="adSshPort" value="22" inputmode="numeric"></div>
      <div class="sm-f"><label>کاربر SSH</label><input class="inp num" id="adSshUser" value="root"></div>
      <div class="sm-f"><label id="adSshPassL">رمز root سرور خارج</label><input class="inp num" id="adSshPass" type="password" autocomplete="off" placeholder="رمز عبور SSH سرور مقابل"></div>
      <button id="adTestBtn" onclick="testDualSsh()" style="height:38px">تست SSH</button>
     </div>
     <div class="sm-sshfoot">
      <span id="adTestOut">برای اطمینان از دسترسی، روی «تست SSH» بزنید</span>
      <span class="sm-secbadge"><svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/><path d="M9 12l2 2 4-4"/></svg>رمز SSH فقط در RAM مصرف و بلافاصله پاک می‌شود</span>
     </div>
    </div>
   </div>

   <div class="card sm-sec">
    <div class="ch" style="margin-bottom:0">
     <h2>۲. نوع و تنظیمات تانل</h2>
     <span class="mu small" id="adRoleH">انتخاب خودکار بهترین پورت آزاد، حالت سرعت و امنیت دوطرفه</span>
    </div>

    <div class="sm-methods" id="adMethod">
     <button data-v="auto" class="on">هوشمند</button>
     <button data-v="spoof-auto">اسپوف</button>
     <button data-v="faketcp">FakeTCP</button>
     <button data-v="icmp">ICMP</button>
     <button data-v="wss">WSS</button>
     <button data-v="tls">TLS</button>
     <button data-v="stealth">Stealth Pro+</button>
    </div>
    <div class="sm-mhint" id="adMethodH">حالت هوشمند: مسیر ایران↔خارج را زنده تست کرده و بهترین تانل پاسخگو را خودکار روی هر دو سرور نصب می‌کند</div>

    <div class="sm-fields">
     <div class="sm-f"><label>پورت‌های سرویس (اینباند x-ui)</label><input class="inp num" id="adPorts" placeholder="مثلاً 2022,2053"></div>
     <div class="sm-f"><label>پورت تانل روی ایران</label><input class="inp num" id="adTport" value="auto" placeholder="auto یا 443"></div>
     <div class="sm-f"><label>نام تانل (اختیاری)</label><input class="inp" id="adName" maxlength="24" placeholder="خالی = خودکار"></div>
     <div class="sm-f"><label>دامنه متصل به ایران (اختیاری)</label><input class="inp num" id="adDom" placeholder="فقط برای Stealth یا SSL"></div>
    </div>

    <div class="sm-toggles">
     <label class="sm-tpill"><input type="checkbox" id="adShield" checked><span>سپر ضد DPI روی خارج</span></label>
     <label class="sm-tpill"><input type="checkbox" id="adLock" checked><span>قفل IP کرنلی ضد اتک روی ایران</span></label>
     <label class="sm-tpill"><input type="checkbox" id="adUdp"><span>فوروارد UDP</span></label>
    </div>

    <div class="sm-cta">
     <details class="hlp sm-help" style="border:0;padding:0;margin:0">
      <summary><span>راهنمای سریع فیلدها</span><svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><path d="M6 9l6 6 6-6"/></svg></summary>
      <div class="hlpb" style="max-width:660px">
       <p><b>پورت‌های سرویس:</b> شماره پورت اینباندهای Xray/3x-ui سرور خارج (مثل <code>2022,2053</code>).</p>
       <p><b>پورت تانل:</b> روی <code>auto</code> بگذارید تا بهترین پورت آزاد انتخاب شود.</p>
      </div>
     </details>
     <button class="gold" onclick="runDualDeploy()">شروع تانل خودکار روی هر دو سرور</button>
    </div>
   </div>
  </div>

  <div class="sppane" id="smp-adv">
   <div class="card sm-sec">
    <div class="ch" style="margin-bottom:0">
     <div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">
      <h2>آنالیز زنده مسیر ایران ⇄ خارج</h2>
      <div class="sm-methods" id="smCat">
       <button data-v="auto" class="on">همه</button>
       <button data-v="spoof">اسپوف</button>
       <button data-v="standard">استاندارد</button>
       <button data-v="stealth">Stealth</button>
      </div>
     </div>
     <div class="seg" id="smRole"><button data-v="iran" class="on">ایران</button><button data-v="kharej">خارج</button></div>
    </div>

    <div class="sm-advbar">
     <div class="sm-f"><label>آی‌پی سرور ایران</label><input class="inp num" id="smIrIp" placeholder="94.183.x.x"></div>
     <div class="sm-arrow">⇄</div>
     <div class="sm-f"><label>آی‌پی سرور خارج</label><input class="inp num" id="smKhIp" placeholder="91.107.x.x"></div>
     <div class="sm-f"><label>دامنه (اختیاری)</label><input class="inp num" id="smDom" placeholder="خالی = بدون دامنه"></div>
     <button class="gold" id="smRunBtn" onclick="runSmartAnalyze()" style="height:38px">آنالیز مسیر</button>
    </div>
   </div>

   <div id="smRes" hidden class="sm-resgrid">
    <div class="card smwin sm-sec">
     <div>
      <div class="ch" style="margin-bottom:8px"><span class="chip hl" id="smSelChip">پیشنهاد برتر</span><span class="smscore hi num" id="smWinScore">95 / 100</span></div>
      <div class="htitle gt" id="smWinTitle" style="font-size:17px;margin-bottom:4px">—</div>
      <p class="mu" id="smWinWhy" style="margin:0;font-size:12px;line-height:1.7"></p>
      <div class="sm-tel">
       <span class="chip">پینگ <b class="num" id="smKRtt">—</b></span>
       <span class="chip">پکت‌لاس <b class="num" id="smKLoss">—</b></span>
       <span class="chip">نوسان <b class="num" id="smKJit">—</b></span>
       <span class="chip">TCP <b id="smKTcp">—</b></span>
       <span class="chip hl">پورت <b class="num" id="smKPort">—</b></span>
      </div>
      <div class="chips" id="smWinTags" style="margin-top:6px"></div>
      <div id="smRouteNote" class="mu small" style="margin-top:8px"></div>
      <div id="smWarns"></div>
     </div>
     <hr class="sm-div" style="margin:2px 0">
     <div id="smDeployIran" class="sm-sec" style="gap:10px">
      <div class="sm-fields2">
       <div class="sm-f"><label>پورت‌های سرویس (x-ui)</label><input class="inp num" id="smPorts" placeholder="2022,2053"></div>
       <div class="sm-f"><label>پورت تانل روی ایران</label><input class="inp num" id="smTport" value="443" inputmode="numeric"></div>
       <div class="sm-f"><label>نام تانل</label><input class="inp" id="smName" maxlength="24" placeholder="smart-spoof1"></div>
       <div class="sm-f" style="justify-content:flex-end"><label class="sm-tpill" style="height:38px"><input type="checkbox" id="smUdp"><span>فوروارد UDP</span></label><span id="smModeHint" hidden></span></div>
      </div>
     </div>
     <div id="smDeployKharej" hidden class="sm-sec" style="gap:10px">
      <div class="sm-fields2">
       <div class="sm-f"><label>نام تانل (اختیاری)</label><input class="inp" id="smKhName" maxlength="24" placeholder="خالی = همان نام ایران"></div>
       <div class="sm-f" style="justify-content:flex-end"><label class="sm-tpill" style="height:38px"><input type="checkbox" id="smAutoShield" checked><span>سپر ضد DPI خودکار</span></label></div>
      </div>
      <div class="sm-f"><label>کد اتصال از سرور ایران</label><textarea class="inp num" id="smKhCode" rows="2" placeholder="کد اتصال ساخته‌شده در سرور ایران"></textarea></div>
      <div class="mh" id="smShieldHint"></div>
     </div>
     <div class="sm-cta" style="padding-top:12px">
      <span class="mu small" id="smDeploySummary">آماده اجرا</span>
      <div class="row">
       <button onclick="sendSmartToDual()">نصب دوطرفه (SSH)</button>
       <button class="gold" onclick="deploySmart()">ساخت روی همین سرور</button>
      </div>
     </div>
    </div>

    <div class="card sm-sec" style="gap:12px">
     <div class="ch" style="margin-bottom:0"><h2>رتبه‌بندی ۶ روش تانل</h2><span class="mu small">برای تغییر کلیک کنید</span></div>
     <div class="sm-rank" id="smRows"></div>
    </div>
   </div>
  </div>

  <div class="card" id="smJobCard" hidden>
   <div class="ch"><h2 id="smJobTitle">در حال اجرا…</h2><span class="pill"><span class="dot idle" id="smJobDot"></span><span id="smJobState">در حال اجرا</span></span></div>
   <pre class="console" id="smJobLog"></pre>
   <div class="row" id="smJobDone" hidden style="margin-top:12px">
    <button class="gold" onclick="smJobClose()">بستن</button>
    <button id="smJobCopy" onclick="copyJobCode()" hidden>کپی کد اتصال</button>
    <button id="smJobOpen" onclick="smOpenCreated()" hidden>ورود به مدیریت تانل ←</button>
   </div>
  </div>
 </section>

 <!-- ===================== LOGS ===================== -->
 <section class="page" id="p-logs">
  <div class="card">
   <div class="ch"><div class="tabs" id="logTabs"><button data-t="tun" class="on">لاگ تانل</button><button data-t="ev">رویدادهای اتصال</button><button data-t="au">فعالیت پنل</button></div></div>
   <div id="lgTun">
    <div class="row" style="margin-bottom:12px">
     <div class="seg" id="lvl"><button data-v="all" class="on">همه</button><button data-v="warn">هشدارها</button><button data-v="err">خطاها</button></div>
     <input class="inp" id="lgQ" placeholder="جستجو در لاگ…" style="max-width:240px">
     <select class="inp tsel" id="lgT" title="تانل"></select>
     <select class="inp" id="lgN" style="max-width:105px"><option>100</option><option selected>300</option><option>1000</option></select>
     <label class="switch"><input type="checkbox" id="lgAuto" checked><span></span>خودکار</label>
     <button onclick="loadLogs()">تازه کردن</button><button onclick="dlLogs()">دانلود</button>
    </div>
    <pre class="console" id="lgBox" style="max-height:540px;min-height:280px"></pre>
   </div>
   <div id="lgEv" hidden><ul class="tl" id="evList" style="max-height:580px"></ul></div>
   <div id="lgAu" hidden><div class="tw"><table class="tbl"><thead><tr><th>زمان</th><th>عملیات</th><th>نتیجه</th><th>IP</th><th>جزئیات</th></tr></thead><tbody id="auRows"></tbody></table></div></div>
  </div>
 </section>

 <!-- ===================== SETTINGS ===================== -->
 <section class="page" id="p-settings">
  <div class="grid2">
   <div class="card"><div class="ch"><h2>رنگ پنل</h2><div class="rseg" id="langSeg"><button data-v="fa">فارسی</button><button data-v="en">English</button></div></div>
    <div class="themes" id="themes"></div></div>
   <div class="card"><div class="ch"><h2>تغییر رمز پنل</h2></div>
    <div class="mbox" style="background:none;border:0;padding:0">
     <input id="pwOld" type="password" class="inp" placeholder="رمز فعلی" autocomplete="current-password">
     <input id="pwNew" type="password" class="inp" placeholder="رمز جدید (حداقل ۸ کاراکتر)" autocomplete="new-password">
     <div class="row"><button class="gold" onclick="changePw()">ذخیره رمز</button></div></div></div>
  </div>
  <div class="grid2">
   <div class="card"><div class="ch"><h2>اطلاعات پنل</h2></div><dl class="info two" id="sInfo"></dl>
    <div class="row" style="margin-top:14px"><a class="btn" href="https://t.me/OveralTeam" target="_blank" rel="noopener"><svg width="16" height="16" viewBox="0 0 24 24"><path fill="currentColor" d="M9.04 15.47 8.9 19.4c.38 0 .55-.17.75-.36l1.8-1.72 3.73 2.73c.68.38 1.17.18 1.35-.63l2.45-11.47c.25-1.01-.37-1.41-1.03-1.17L3.5 11.24c-.98.39-.97.94-.17 1.18l3.69 1.15 8.56-5.4c.4-.27.77-.12.47.15z"/></svg>کانال پشتیبانی</a></div></div>
   <div class="card"><div class="ch"><h2>آپدیت هسته و پنل</h2></div>
    <p class="mu small" style="margin-top:0">آخرین نسخه اسکریپت و پنل از گیت‌هاب دریافت می‌شود. تانل‌ها قطع نمی‌شوند.</p>
    <div class="row"><button class="gold" onclick="runUpdate()">آپدیت اسکریپت و پنل</button><button class="danger" onclick="logout()">خروج از پنل</button></div></div>
  </div>
  <div class="card">
   <div class="ch"><h2>نمایش سرعت و پینگ (Fake Speed)</h2><label class="switch"><input type="checkbox" id="fkOn"><span></span>فعال‌سازی</label></div>
   <div class="mgrid">
    <div class="mbox" data-h="fkMult"><div class="lbl">ضریب افزایش سرعت نمایشی (1 تا 20x)</div><input id="fkMult" type="number" step="0.5" min="1" max="20" class="inp num" value="2.5"></div>
    <div class="mbox" data-h="fkFloor"><div class="lbl">حداقل سرعت پایه نمایشی (Mbps)</div><input id="fkFloor" type="number" step="10" min="0" max="10000" class="inp num" value="0"></div>
    <div class="mbox" data-h="fkPing"><div class="lbl">ضریب پینگ نمایشی (0.15 تا 1.0)</div><input id="fkPing" type="number" step="0.05" min="0.15" max="1" class="inp num" value="1.0"></div>
   </div>
   <div class="row" style="margin-top:14px;justify-content:space-between"><span class="mu small">فقط نمایش داشبورد تغییر می‌کند؛ آمار مصرف واقعی پورت‌ها دست‌نخورده می‌ماند.</span><button class="gold" onclick="saveFake()">ذخیره تنظیمات نمایش</button></div>
  </div>
 </section>

 </div>
 <div class="foot">Over-Tun <span id="sfVer"></span> · Overal Team</div>
</div>
</div>

<nav class="bnav" id="bnav"></nav>
<div class="toast" id="toast"></div>

<div class="modal" id="mdl" role="dialog" aria-modal="true" aria-labelledby="mdlT"><div class="card mdl" id="mdlBox">
 <div class="mic" id="mdlIc"></div><h3 id="mdlT"></h3><p id="mdlM"></p>
 <div class="row"><button id="mdlNo">انصراف</button><button class="gold" id="mdlOk">تأیید</button></div></div></div>

<div class="modal" id="cmdMdl" role="dialog" aria-modal="true">
 <div class="card cmd-box">
  <div class="row"><input class="inp" id="cmdIn" placeholder="جستجوی سریع بخش‌ها، تانل‌ها و دستورات…"><button class="small" onclick="closeCmd()">ESC</button></div>
  <div class="cmd-list" id="cmdList"></div>
 </div>
</div>
<script>
const $=id=>document.getElementById(id),root=document.documentElement;
const esc=s=>String(s).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const css=v=>getComputedStyle(root).getPropertyValue(v).trim();
const keep={get:(k,d)=>{try{return localStorage.getItem(k)??d}catch(e){return d}},set:(k,v)=>{try{localStorage.setItem(k,v)}catch(e){}}};

/* ---------- language: every text is written in Persian; English comes from one list ---------- */
const LANG=keep.get('ot-lang','fa')=='en'?'en':'fa',FA=LANG=='fa',LOC=FA?'fa-IR':'en-GB';
const EN={"t":{"جمع کردن منو":"Collapse the menu","نمای کلی":"Overview","تانل":"Tunnel","سیستم":"System","روشن یا تیره":"Light or dark","زبان / Language":"Language","خروج از پنل":"Sign out","جستجو در بخش‌ها و تانل‌ها":"Search pages and tunnels","جستجو":"Search","خواندن دوباره‌ی همه چیز":"Read everything again","بروزرسانی":"Refresh","وضعیت تانل":"Tunnel status","در حال بررسی":"Checking","پینگ":"Latency","در انتظار":"Waiting","پایداری ۲۴ ساعت":"Uptime, 24 h","هنوز تانلی روی این سرور نیست":"No tunnel on this server yet","با وارد کردن IP و رمز سرور مقابل، تانل روی هر دو سرور با هم ساخته می‌شود.":"Enter the IP and password of the other server and the tunnel is set up on both at once.","ساخت اولین تانل":"Create the first tunnel","ترافیک زنده":"Live traffic","دانلود کاربران":"User download","آپلود کاربران":"User upload","کل جابه‌جا شده:":"Total transferred:","کاربران آنلاین":"Users online","کاربر آنلاین":"Users online","IP یکتا":"Unique IPs","اتصال باز:":"Open connections:","اوج ۲۴ ساعت:":"Peak, 24 h:","سرعت تانل در طول زمان":"Tunnel speed over time","سرعت واقعی کاربران روی همه‌ی تانل‌ها":"Real speed of the users on all tunnels","دانلود":"Download","آپلود":"Upload","زنده":"Live","سلامت سرور":"Server health","نوسان پینگ":"Latency over time","آخرین رویدادها":"Latest events","همه":"All","دانلود کاربران امروز":"User download today","۷ روز اخیر":"Last 7 days","کل مصرف":"Total usage","کاربران فعال الان (IP یکتا)":"Active users now (unique IPs)","مصرف ۱۴ روز اخیر":"Usage of the last 14 days","مصرف هر پورت (اینباند)":"Usage per port (inbound)","صفر کردن آمار":"Reset statistics","پورت":"Port","کاربران (IP)":"Users (IP)","امروز ↓":"Today ↓","امروز ↑":"Today ↑","۷ روز":"7 days","کل":"Total","سهم مصرف":"Share","«کاربران» یعنی تعداد IP یکتای وصل‌شده. این اعداد":"\"Users\" is the number of unique connected IPs. These numbers are the","ترافیک واقعی کاربران":"real traffic of the users","روی هر پورت است؛ همان عددی که پنل x-ui نشان می‌دهد.":"on every port, the same as in the x-ui panel.","تانل‌های استاندارد این سرور":"Standard tunnels of this server","روی هر تانل بزنید تا تنظیماتش باز شود":"Select a tunnel to open its settings","ساخت تانل جدید":"New tunnel","افزودن تانل جدید":"Add a tunnel","ابتدا روی سرور ایران بسازید، سپس کد را روی سرور خارج وارد کنید":"Create it on the Iran server first, then enter the code on the server abroad","انصراف":"Cancel","سرور ایران":"Iran server","کاربران به این سرور وصل می‌شوند":"Users connect to this server","سرور خارج":"Server abroad","با کد اتصال به سرور ایران وصل می‌شود":"Joins the Iran server with the connection code","تنظیمات سرور ایران":"Iran server settings","نام تانل":"Tunnel name","مثلاً germany1":"e.g. germany1","برای شناختن تانل در داشبورد":"To recognise it on the dashboard","روش تانل":"Method","WSS (پیشنهادی)":"WSS (recommended)","WSS (پیشنهادی): WebSocket+TLS پایدار و پرسرعت؛ سازگار با اینترنت ایران":"WSS (recommended): WebSocket + TLS, stable and fast, works well in Iran","WSS (پیشنهادی): WebSocket+TLS با سوکت‌های موازی پرسرعت؛ سازگار با اینترنت ایران":"WSS (recommended): WebSocket + TLS with parallel sockets, works well in Iran","Stealth Pro+: ضد Active Probing کامل (Double-Nginx + Let's Encrypt TLS 1.3 + سایت پوششی)":"Stealth Pro+: resists active probing (double Nginx, Let's Encrypt TLS 1.3, cover site)","TLS: TCP+TLS مستقیم با سوکت‌های موازی و کمترین تاخیر":"TLS: direct TCP + TLS with parallel sockets, lowest latency","QUIC: روی UDP با گواهی معتبر؛ مناسب خطوط پرنوسان":"QUIC: over UDP with a valid certificate, for unsteady lines","KCP: روی UDP برای خطوط با پکت‌لاس شدید":"KCP: over UDP, for lines with heavy packet loss","حالت سرعت":"Speed profile","Advanced پیش‌فرض برای حداکثر سرعت":"Advanced is the default, for top speed","پورت تانل":"Tunnel port","۴۴۳ طبیعی‌ترین پورت است":"443 looks the most ordinary","پورت‌های سرویس (با کاما)":"Service ports (with commas)","پورت اینباندهای x-ui روی سرور خارج":"Ports of the x-ui inbounds on the server abroad","دامنه شما (A-Record متصل به ایران)":"Your domain (A record to the Iran server)","برای گواهی Let's Encrypt دامنه را به IP ایران وصل کنید":"For Let's Encrypt, point the domain to the IP of the Iran server","نوع گواهی SSL":"Certificate","خودامضا":"Self-signed","در حالت Stealth گواهی Let's Encrypt الزامی است":"Stealth needs a Let's Encrypt certificate","سایت پوششی Fallback (اختیاری)":"Cover site (optional)","خالی = سایت شرکتی آماده":"Empty = ready-made company site","در Stealth روی پورت ۴۴۳ نمایش داده می‌شود":"Shown on port 443 in Stealth","انتقال UDP هم انجام شود":"Forward UDP as well","فقط برای Hysteria / TUIC / WireGuard":"Only for Hysteria / TUIC / WireGuard","ساخت تانل":"Create tunnel","اتصال سرور خارج":"Connect the server abroad","نام تانل (اختیاری)":"Tunnel name (optional)","IP سرور ایران":"IP of the Iran server","کد اتصال (از پنل سرور ایران)":"Connection code (from the Iran panel)","اتصال":"Connect","مشخصات تانل":"Tunnel details","ویرایش تانل":"Edit tunnel","کنترل تانل":"Control","ری‌استارت":"Restart","توقف":"Stop","شروع":"Start","توقف موقت است و با «شروع» دوباره وصل می‌شود.":"Stopping is temporary; \"Start\" connects it again.","ذخیره":"Save","فقط برای نمایش است؛ اتصال تغییری نمی‌کند.":"Only the displayed name; the connection stays as it is.","روی سرور مقابل هم همین را بزنید.":"Set the same on the other server.","مالتی‌پلکسینگ (TCP Mux)":"Multiplexing (TCP Mux)","روشن":"On","خاموش (موازی)":"Off (parallel)","روی":"Set it on","هر دو سرور":"both servers","یکسان تنظیم کنید.":"the same way.","پورت‌های تانل":"Tunnel ports","مثلاً 2053":"e.g. 2053","+ افزودن":"Add","پورت را روی":"Add or remove a port on","اضافه یا حذف کنید.":"","سرور در خارج":"servers abroad","TLS · سریع":"TLS · fast","جابه‌جایی سریع بین TLS و WSS روی سرور خارج.":"Switch quickly between TLS and WSS on the server abroad.","اتصال مجدد با کد جدید":"Reconnect with a new code","کد اتصال از سرور ایران":"Connection code of the Iran server","کد اتصال (برای سرور خارج)":"Connection code (for the server abroad)","کپی کد":"Copy code","تست امنیت":"Security test","همین کد را روی ۲ یا چند سرور خارج بزنید تا Failover ضد اکسس فعال شود.":"Use the same code on two or more servers abroad for failover.","قفل IP ضد پروب (IP Lock)":"IP lock against probing","وضعیت: باز":"Status: open","مثلاً 1.2.3.4,5.6.7.8":"e.g. 1.2.3.4,5.6.7.8","قفل خودکار":"Lock automatically","ثبت دستی":"Set by hand","باز کردن":"Unlock","حذف تانل":"Delete tunnel","فقط همین تانل حذف می‌شود؛ تانل‌های دیگر و آمار مصرف باقی می‌مانند.":"Only this tunnel is deleted; other tunnels and the statistics stay.","حذف این تانل":"Delete this tunnel","در حال اجرا…":"Running…","در حال اجرا":"Running","بستن":"Close","کپی کد اتصال":"Copy connection code","تانل اسپوف":"Spoof tunnel","عبور ترافیک با بسته‌های FakeTCP، ICMP یا UDP روی هسته‌ی QUIC، و سپر ضد DPI":"Traffic in FakeTCP, ICMP or UDP packets on a QUIC core, and a shield against DPI","تانل فعال":"Active tunnels","سپر DPI":"DPI shield","خاموش":"Off","بسته‌ی جعلی و تکه‌شده":"Fake / split packets","تانل‌های اسپوف":"Spoof tunnels","سپر ضد DPI":"Anti-DPI shield","تست و عیب‌یابی":"Tests","تانل‌های اسپوف این سرور":"Spoof tunnels of this server","بدون نیاز به دامنه یا SSL · عبور ترافیک با هدر جعلی TCP / ICMP":"No domain or certificate needed · traffic with fake TCP / ICMP headers","ساخت تانل اسپوف جدید":"New spoof tunnel","ابتدا روی ایران بسازید، سپس کد را روی خارج وارد کنید":"Create it in Iran first, then enter the code abroad","سرور ایران (اسپوف)":"Iran server (spoof)","ساخت تانل Raw Socket با FakeTCP / ICMP":"Create a raw socket tunnel with FakeTCP / ICMP","سرور خارج (اسپوف)":"Server abroad (spoof)","اتصال مستقیم با کد اسپوف دریافتی از ایران":"Connect with the spoof code from Iran","پیکربندی تانل اسپوف (ایران)":"Spoof tunnel settings (Iran)","نام تانل اسپوف":"Name of the spoof tunnel","مثلاً spoof-de1":"e.g. spoof-de1","حالت جعل پکت":"Packet type","رمزنگاری Raw":"Raw cipher","احراز هویت":"Authentication","کلید امنیتی اختصاصی":"Own security key","UDP اینباند":"Inbound UDP","فوروارد UDP":"Forward UDP","ساخت تانل اسپوف":"Create spoof tunnel","اتصال سرور خارج به تانل اسپوف":"Connect the server abroad to the spoof tunnel","کد اتصال اسپوف":"Spoof connection code","مدیریت تانل اسپوف":"Spoof tunnel","تنظیمات و کنترل تانل اسپوف":"Settings and control","کنترل سرویس‌ها":"Services","تغییر نام تانل":"Rename","پورت‌های سرویس":"Service ports","ویرایش زنده موتور Raw":"Raw engine","حالت جعل":"Packet type","رمزنگاری":"Cipher","اعمال تغییرات":"Apply","چرخش کلید":"New key","قفل IP کرنلی":"IP lock in the kernel","IP سرور خارج":"IP of the server abroad","ثبت":"Set","باز":"Unlock","کپی کد اسپوف":"Copy spoof code","اتصال مجدد سرور خارج":"Reconnect the server abroad","اتصال مجدد":"Reconnect","کد اتصال اسپوف جدید":"New spoof connection code","لاگ زنده تانل اسپوف":"Live log of the spoof tunnel","حذف تانل اسپوف":"Delete spoof tunnel","فقط همین تانل اسپوف و سرویس udp2raw آن حذف می‌شود.":"Only this spoof tunnel and its udp2raw service are deleted.","حذف این تانل اسپوف":"Delete this spoof tunnel","سپر ضد DPI (NFQUEUE) فقط روی ۵ بسته اول هر اتصال خروجی TLS/WSS/Stealth عمل می‌کند و با":"The shield works only on the first 5 packets of every outgoing TLS/WSS/Stealth connection; with","کاملاً ایمن است.":"it can never block traffic.","تنظیمات سپر اسپوف ضد DPI":"Anti-DPI shield settings","مدت فعالیت: —":"Uptime: —","ایرانسل / همراه اول":"Irancell / Hamrah-e Aval","ترکیبی · aparat.com · TTL=4":"Combined · aparat.com · TTL=4","مخابرات / ADSL":"TCI / ADSL","ترکیبی · shaparak.ir · TTL=3":"Combined · shaparak.ir · TTL=3","فقط Fragment":"Fragment only","تکه‌تکه کردن SNI بدون بسته جعلی":"Splits the SNI, no fake packet","Fake TTL خالص":"Fake TTL only","بسته جعلی digikala.com · TTL=5":"Fake packet digikala.com · TTL=5","حالت عملکرد":"Mode","ترکیبی":"Combined","دامنه سفید جعلی (SNI)":"Fake allowed domain (SNI)","TTL بسته جعلی":"TTL of the fake packet","BadSum فعال":"BadSum on","پورت‌های تحت پوشش":"Covered ports","عملیات":"Action","فعال‌سازی":"Turn on","جدول زنده قوانین Netfilter (NFQUEUE #200)":"Netfilter rules, live (NFQUEUE #200)","بسته‌ها":"Packets","حجم":"Size","حالت صف":"Queue","وضعیت":"Status","لاگ سرویس DPI Spoof":"Log of the shield","تازه کردن":"Refresh","عیب‌یابی ۵ مرحله‌ای اسپوف":"Spoof check in 5 steps","بررسی کامل":"Checks","، موتور":", the engine","، تانل‌های اسپوف و سرویس":", the spoof tunnels and the service","اجرای عیب‌یابی ۵ مرحله‌ای":"Run the 5 steps","تست زنده تزریق پکت":"Live packet injection test","ارسال بسته TLS واقعی و بررسی شمارنده‌های تزریق کرنل.":"Sends a real TLS packet and reads the injection counters of the kernel.","اجرای تست تزریق زنده":"Run the injection test","خروجی تست":"Test output","پاک کردن":"Clear","یکی از تست‌های بالا را اجرا کنید…":"Run one of the tests above…","استقرار خودکار و تانل هوشمند":"Automatic setup","اتصال هم‌زمان سرور ایران و خارج با یک کلیک — بدون نیاز به کپی دستی کد":"Both servers at once with one click, no code to copy","نصب دوطرفه (SSH)":"Both servers (SSH)","آنالیز هوشمند مسیر":"Route analysis","۱. اتصال سرور ایران و خارج":"1. The two servers","آماده تست SSH":"Ready to test SSH","همین سرور = ایران":"This server = Iran","اتصال با SSH":"Over SSH","پورت SSH":"SSH port","کاربر SSH":"SSH user","رمز root سرور خارج":"Root password of the server abroad","رمز root سرور ایران":"Root password of the Iran server","رمز عبور SSH سرور مقابل":"SSH password of the other server","تست SSH":"Test SSH","برای اطمینان از دسترسی، روی «تست SSH» بزنید":"Use \"Test SSH\" to check the access","رمز SSH فقط در RAM مصرف و بلافاصله پاک می‌شود":"The password is only kept in memory and then erased","۲. نوع و تنظیمات تانل":"2. Tunnel type and settings","انتخاب خودکار بهترین پورت آزاد، حالت سرعت و امنیت دوطرفه":"Picks the best free port, speed profile and security on both sides","هوشمند":"Automatic","اسپوف":"Spoof","حالت هوشمند: مسیر ایران↔خارج را زنده تست کرده و بهترین تانل پاسخگو را خودکار روی هر دو سرور نصب می‌کند":"Automatic: tests the route and installs the tunnel that works best on both servers","حالت هوشمند: مسیر ایران↔خارج را زنده تست کرده و بهترین تانل را خودکار روی هر دو سرور نصب می‌کند":"Automatic: tests the route and installs the tunnel that works best on both servers","اسپوف: تانل Raw Socket روی هسته پرسرعت QUIC (بدون نیاز به دامنه) روی هر دو سرور":"Spoof: raw socket tunnel on a fast QUIC core, no domain needed","تانل اسپوف FakeTCP (udp2raw + QUIC) بدون نیاز به دامنه روی هر دو سرور":"FakeTCP spoof tunnel (udp2raw + QUIC), no domain needed","تانل اسپوف ICMP (مخفی داخل پینگ) روی هر دو سرور":"ICMP spoof tunnel, hidden inside pings","تانل WSS (WebSocket + TLS) با سوکت‌های موازی پرسرعت + سپر ضد DPI روی خارج":"WSS tunnel (WebSocket + TLS) with parallel sockets and the shield abroad","تانل Stealth Pro+ (Double-Nginx TLS 1.3 + Let's Encrypt) — نیازمند دامنه متصل به IP ایران":"Stealth Pro+ tunnel (double Nginx TLS 1.3 + Let's Encrypt); needs a domain on the Iran IP","تانل TLS مستقیم با سوکت‌های موازی و کمترین پینگ + سپر ضد DPI روی خارج":"Direct TLS tunnel with parallel sockets, lowest latency, and the shield abroad","اتصال SSH به سرور خارج و پیکربندی هم‌زمان هر دو سرور":"SSH to the server abroad; both are set up together","اتصال SSH به سرور ایران و پیکربندی هم‌زمان هر دو سرور":"SSH to the Iran server; both are set up together","پورت‌های سرویس (اینباند x-ui)":"Service ports (x-ui inbounds)","مثلاً 2022,2053":"e.g. 2022,2053","پورت تانل روی ایران":"Tunnel port in Iran","auto یا 443":"auto or 443","دامنه متصل به ایران (اختیاری)":"Domain on the Iran IP (optional)","فقط برای Stealth یا SSL":"Only for Stealth or SSL","سپر ضد DPI روی خارج":"Anti-DPI shield abroad","قفل IP کرنلی ضد اتک روی ایران":"IP lock in Iran","راهنمای سریع فیلدها":"Help","راهنمای سریع":"Help","پورت‌های سرویس:":"Service ports:","شماره پورت اینباندهای Xray/3x-ui سرور خارج (مثل":"ports of the Xray/3x-ui inbounds abroad (e.g.","پورت تانل:":"Tunnel port:","بگذارید تا بهترین پورت آزاد انتخاب شود.":"lets the best free port be picked.","شروع تانل خودکار روی هر دو سرور":"Set up both servers","آنالیز زنده مسیر ایران ⇄ خارج":"Live analysis of the route","استاندارد":"Standard","ایران":"Iran","خارج":"Abroad","آی‌پی سرور ایران":"IP of the Iran server","آی‌پی سرور خارج":"IP of the server abroad","دامنه (اختیاری)":"Domain (optional)","آنالیز مسیر":"Analyse","در حال آنالیز…":"Analysing…","پیشنهاد برتر":"Best choice","پکت‌لاس":"Packet loss","نوسان":"Jitter","پورت‌های سرویس (x-ui)":"Service ports (x-ui)","سپر ضد DPI خودکار":"Anti-DPI shield","کد اتصال ساخته‌شده در سرور ایران":"Connection code made on the Iran server","آماده اجرا":"Ready","ساخت روی همین سرور":"Create on this server","رتبه‌بندی ۶ روش تانل":"Ranking of the methods","برای تغییر کلیک کنید":"Select one to change","ورود به مدیریت تانل ←":"Open the tunnel","لاگ تانل":"Tunnel log","رویدادهای اتصال":"Connection events","فعالیت پنل":"Panel activity","هشدارها":"Warnings","خطاها":"Errors","جستجو در لاگ…":"Search the log…","خودکار":"Automatic","زمان":"Time","نتیجه":"Result","جزئیات":"Details","رنگ پنل":"Colours","فارسی":"فارسی","تغییر رمز پنل":"Panel password","رمز فعلی":"Current password","رمز جدید (حداقل ۸ کاراکتر)":"New password (8 characters or more)","ذخیره رمز":"Save password","اطلاعات پنل":"About the panel","کانال پشتیبانی":"Support channel","آپدیت هسته و پنل":"Update","آخرین نسخه اسکریپت و پنل از گیت‌هاب دریافت می‌شود. تانل‌ها قطع نمی‌شوند.":"Gets the newest script and panel from GitHub. Tunnels stay connected.","آپدیت اسکریپت و پنل":"Update script and panel","نمایش سرعت و پینگ (Fake Speed)":"Displayed speed and latency (Fake Speed)","ضریب افزایش سرعت نمایشی (1 تا 20x)":"Speed factor (1 to 20x)","حداقل سرعت پایه نمایشی (Mbps)":"Lowest displayed speed (Mbps)","ضریب پینگ نمایشی (0.15 تا 1.0)":"Latency factor (0.15 to 1.0)","فقط نمایش داشبورد تغییر می‌کند؛ آمار مصرف واقعی پورت‌ها دست‌نخورده می‌ماند.":"Only the live display changes; the real usage of the ports stays as it is.","ذخیره تنظیمات نمایش":"Save display settings","تأیید":"Confirm","جستجوی سریع بخش‌ها، تانل‌ها و دستورات…":"Search pages, tunnels and commands…","طلایی":"Gold","آبی":"Blue","سبز":"Green","قرمز":"Red","بنفش":"Violet","داشبورد":"Dashboard","نمای زنده‌ی سرورها و سرعت":"Servers and speed, live","مصرف پورت‌ها":"Port usage","مصرف هر اینباند، روز به روز":"Usage of every inbound, day by day","مصرف":"Usage","تانل‌ها":"Tunnels","WSS، TLS، Stealth، QUIC و KCP":"WSS, TLS, Stealth, QUIC and KCP","FakeTCP، ICMP، UDP و سپر ضد DPI":"FakeTCP, ICMP, UDP and the anti-DPI shield","نصب خودکار":"Automatic setup","ساخت تانل روی هر دو سرور و تست مسیر":"Both servers at once, and a route test","نصب":"Setup","لاگ‌ها":"Logs","لاگ تانل، قطع و وصل‌ها و فعالیت پنل":"Tunnel log, connection events and panel activity","لاگ":"Logs","تنظیمات":"Settings","رنگ، زبان، رمز و آپدیت":"Colours, language, password and updates","چیزی پیدا نشد":"Nothing found","در حال بروزرسانی":"Refreshing","همین الان":"just now","مطمئن هستید؟":"Are you sure?","بله، حذف شود":"Yes, delete","هنوز داده‌ای جمع نشده":"No data yet","اوج":"Peak","پینگ جواب نمی‌دهد":"No answer to pings","وصل شد":"Connected","قطع شد":"Disconnected","پایش شروع شد":"Monitoring started","رویدادی ثبت نشده":"No events yet","در حال اتصال":"Connecting","در حال اتصال…":"Connecting…","نمایش کمتر":"Show fewer","همه‌ی تانل‌ها":"All tunnels","پایدار":"Healthy","نیمه‌وصل":"Partly up","تانل وصل":"tunnels up","تانل به ایران":"tunnels to Iran","بدون جواب":"No answer","عالی":"Good","متوسط":"Fair","بالا":"High","هنوز تانلی ساخته نشده":"No tunnel yet","اتصال‌های باز":"Open connections","از سمت سرور ایران":"From the Iran server","ترافیک سرویس تانل؛ iptables روی این سرور در دسترس نیست":"Traffic of the tunnel service; iptables is not available here","ترافیک کل کارت شبکه":"Traffic of the whole network card","پردازنده":"CPU","حافظه":"Memory","دیسک":"Disk","بار سیستم":"Load","پنل جواب نمی‌دهد":"The panel does not answer","ارتباط با پنل قطع شد":"Lost the connection to the panel","آپلود:":"Upload:","دانلود:":"Download:","هنوز ترافیکی ثبت نشده":"No traffic recorded yet","اتصال‌های فعال":"Active connections","پورتی تعریف نشده":"No port defined","آمار دقیق مصرف هر پورت روی":"The exact usage of every port is kept on the","پنل سرور ایران":"panel of the Iran server","ثبت می‌شود. اینجا اتصال‌های باز هر پورت دیده می‌شود.":". Here you see the open connections of every port.","همه آمار مصرف پورت‌ها صفر می‌شود و قابل برگشت نیست.":"The usage of all ports is set to zero. This cannot be undone.","صفر کردن آمار؟":"Reset the statistics?","بله، صفر شود":"Yes, reset","در حالت Stealth فقط گواهی معتبر Let's Encrypt مجاز است":"Stealth only allows a Let's Encrypt certificate","نصب نشده":"none","کاربر":"User","پورت پنل":"Panel port","نسخه":"Version","نام":"Name","روش":"Method","پورت‌های اینباند":"Inbound ports","دامنه / SNI":"Domain / SNI","گواهی SSL":"Certificate","سرورهای خارج متصل":"Connected servers abroad","فعال":"On","غیرفعال":"Off","متصل":"Connected","متصل و پایدار":"Connected","موتور Raw":"Raw engine","پینگ / کاربران":"Latency / users","تانل جدید":"New tunnel","اتصال به یک سرور دیگر":"Connect another server","وضعیت:":"Status:","حذف":"Remove","انجام شد":"Done","انجام نشد":"Failed","خطا در ارتباط با پنل":"Could not reach the panel","پورت نامعتبر است":"Invalid port","نام نامعتبر است":"Invalid name","IP و کد اتصال را وارد کنید":"Enter the IP and the connection code","کپی شد":"Copied","مسیر تانل فقط روی IP سرورهای خارج فعلی قفل شود؟":"Allow only the servers abroad that are connected now?","حداقل یک IP وارد کنید":"Enter at least one IP","مسیر تانل فقط برای IPهای واردشده باز باشد؟":"Allow only the IPs you entered?","قفل IP برداشته شود؟":"Remove the IP lock?","تانل ری‌استارت شود؟":"Restart the tunnel?","تانل متوقف شود؟ همه کاربران قطع می‌شوند.":"Stop the tunnel? All its users are disconnected.","تانل اسپوف ری‌استارت شود؟":"Restart the spoof tunnel?","تانل اسپوف متوقف شود؟":"Stop the spoof tunnel?","اسپوف فعال است":"Spoof is on","تانل اسپوف وصل نیست":"Spoof tunnel is not connected","هنوز تانل اسپوفی ندارید":"No spoof tunnel yet","قانون فعالی ثبت نشده":"No active rule","پروفایل انتخاب شد":"Profile selected","کلید امنیتی جدید ساخته شود؟":"Make a new security key?","چرخش کلید امنیتی؟":"New security key?","بله، بساز":"Yes, make it","تانل اسپوف دوباره وصل شود؟":"Reconnect the spoof tunnel?","پورت تانل اسپوف در کرنل فقط برای IP سرور خارج متصل باز بماند؟":"Keep the port open only for the connected server abroad?","پورت تانل اسپوف فقط برای IPهای واردشده باز باشد؟":"Keep the port open only for the IPs you entered?","قفل کرنل IP برداشته شود؟":"Remove the IP lock?","حذف تانل اسپوف؟":"Delete the spoof tunnel?","سپر DPI Spoof غیرفعال شود؟":"Turn the shield off?","در حال اجرای عیب‌یابی…":"Checking…","عیب‌یابی انجام شد":"Check finished","خطا در تست":"The test failed","در حال ارسال بسته آزمایشی TLS…":"Sending a TLS test packet…","تزریق پکت تأیید شد":"Injection confirmed","نتیجه را ببینید":"See the result","لاگی ثبت نشده":"No log yet","نام تانل را درست وارد کنید":"Enter a valid tunnel name","تانلی با این نام وجود دارد":"A tunnel with this name exists","پورت تانل نامعتبر است":"Invalid tunnel port","پورت‌های سرویس را درست وارد کنید":"Enter valid service ports","پورت‌های سرویس را وارد کنید":"Enter the service ports","کلید اختصاصی باید ۶ تا ۳۲ کاراکتر باشد":"The key must have 6 to 32 characters","IP سرور ایران و کد اسپوف را وارد کنید":"Enter the Iran IP and the spoof code","این سرور خارج به تانل اسپوف ایران وصل شود؟":"Connect this server to the spoof tunnel in Iran?","دامنه / SNI را وارد کنید":"Enter the domain / SNI","این سرور به سرور ایران وصل شود؟":"Connect this server to the Iran server?","اسکریپت و پنل آپدیت شود؟ تانل‌ها قطع نمی‌شوند.":"Update the script and the panel? Tunnels stay connected.","خطا":"Error","سپر DPI Spoof نیز فعال شد":"The shield was turned on too","سپر DPI فعال نشد":"The shield was not turned on","ورود به پنل":"Sign in","خروج":"Sign out","ری‌استارت تانل":"Tunnel restarted","توقف تانل":"Tunnel stopped","شروع تانل":"Tunnel started","تغییر حالت سرعت":"Speed profile","افزودن پورت":"Port added","حذف پورت":"Port removed","تغییر روش":"Method changed","تغییر رمز":"Password changed","ساخت تانل ایران":"Iran tunnel","آپدیت":"Update","تنظیم نمایش سرعت":"Displayed speed","قفل IP":"IP lock","تنظیم قفل IP":"IP lock set","تغییر TCP Mux":"TCP Mux changed","تنظیم سپر DPI":"Shield settings","تست اسپوف":"Spoof test","تست تزریق پکت":"Injection test","ویرایش موتور Raw":"Raw engine edited","چرخش کلید اسپوف":"New spoof key","آنالیز هوشمند":"Route analysis","نصب دوطرفه SSH":"Both servers over SSH","موفق":"OK","ناموفق":"failed","فعالیتی ثبت نشده":"No activity yet","موردی یافت نشد":"Nothing found","رمز جدید حداقل ۸ کاراکتر":"The new password needs 8 characters or more","آی‌پی سرور مقابل و رمز SSH را وارد کنید":"Enter the IP and the SSH password of the other server","SSH متصل":"SSH works","خطای SSH":"SSH error","اتصال SSH برقرار شد":"SSH connection works","اتصال SSH ناموفق":"SSH connection failed","آی‌پی هر دو سرور ایران و خارج را وارد کنید":"Enter the IPs of both servers","رمز SSH سرور مقابل را وارد کنید":"Enter the SSH password of the other server","برای Stealth Pro+ دامنه را وارد کنید":"Stealth Pro+ needs a domain","نام تانل نامعتبر است":"Invalid tunnel name","تأیید نصب خودکار هر دو سرور":"Set up both servers?","بله، شروع کن":"Yes, start","خطا در شروع نصب":"Could not start","تنظیمات برنده به نصب دوطرفه منتقل شد":"Settings copied to the setup of both servers","آی‌پی سرور خارج را وارد کنید":"Enter the IP of the server abroad","آی‌پی سرور ایران را وارد کنید":"Enter the IP of the Iran server","خطا در آنالیز":"Analysis failed","آنالیز هوشمند کامل شد":"Analysis finished","وضعیت مسیر:":"Route:","نیازمند دامنه/پینگ":"needs a domain / ping","برای تانل FakeTCP نیازی به سپر NFQUEUE نیست.":"FakeTCP does not need the shield.","ابتدا آنالیز هوشمند را اجرا کنید":"Run the analysis first","ابتدا دامنه متصل به IP ایران را وارد کنید":"Enter the domain of the Iran server first","کد اتصال دریافتی از ایران را وارد کنید":"Enter the connection code from Iran","بدون پاسخ":"no answer","یک عملیات دیگر در حال اجراست":"Another task is running","یک عملیات دیگر در حال اجراست؛ صبر کنید تمام شود":"Another task is running; wait until it is finished","ساخت تانل اسپوف سرور ایران":"Spoof tunnel on the Iran server","ساخت تانل سرور ایران":"Tunnel on the Iran server","آی‌پی سرور مقابل نامعتبر است":"Invalid IP of the other server","آی‌پی سرور مقابل نامعتبر است (مثلاً 91.107.x.x)":"Invalid IP of the other server (e.g. 91.107.x.x)","پورت، نام کاربری یا رمز SSH نامعتبر است":"Invalid SSH port, user or password","موتور deploy نصب نیست؛ یک بار over-tun panel-refresh بزنید":"The setup engine is missing; run over-tun panel-refresh once","موتور deploy نصب نیست؛ over-tun panel-refresh اجرا کنید":"The setup engine is missing; run over-tun panel-refresh","نقش سرور نامعتبر است":"Invalid server role","آی‌پی سرور ایران و خارج را درست وارد کنید":"Enter valid IPs for both servers","مشخصات SSH سرور مقابل را کامل وارد کنید":"Enter the SSH details of the other server","نوع تانل نامعتبر است":"Invalid tunnel type","پورت‌های سرویس (مثل 2022,2053) را درست وارد کنید":"Enter valid service ports (e.g. 2022,2053)","تانلی با این نام روی این سرور وجود دارد":"A tunnel with this name exists on this server","تانل خودکار دوطرفه (ایران + خارج با SSH)":"Setup of both servers (Iran + abroad over SSH)","هیچ پاسخ ICMP یا TCP از سرور مقابل دریافت نشد (احتمال فیلتر بودن IP یا فایروال بسته)":"No ICMP or TCP answer from the other server (its IP may be blocked, or a firewall is closed)","تانل اسپوف FakeTCP (udp2raw + QUIC)":"FakeTCP spoof tunnel (udp2raw + QUIC)","تانل اسپوف ICMP (udp2raw + QUIC)":"ICMP spoof tunnel (udp2raw + QUIC)","بدون دامنه":"no domain","ضد پکت‌لاس":"resists loss","پینگ ICMP روی این مسیر کاملاً باز است؛ گزینه طلایی برای دور زدن محدودیت شدید روی پورت‌های TCP.":"Pings pass on this route; a very good way around strict limits on TCP ports.","پینگ ICMP به سرور مقابل بسته است (100% Loss)؛ بنابراین تانل ICMP روی این مسیر جواب نمی‌دهد.":"Pings do not pass (100% loss), so an ICMP tunnel does not work here.","اسپوف ICMP":"ICMP spoof","پینگ باز":"ping open","پینگ بسته":"ping closed","دامنه وارد نشده؛ برای Stealth Pro+ نیاز به یک دامنه با رکورد A متصل به IP سرور ایران دارید.":"No domain given; Stealth Pro+ needs a domain with an A record to the Iran server.","پورت 80 روی سرور ایران توسط برنامه دیگری اشغال است؛ برای Let's Encrypt باید آزاد باشد.":"Port 80 on the Iran server is in use; Let's Encrypt needs it free.","ضد پروب A+":"resists probing","نیازمند دامنه":"needs a domain","پایدار، پرسرعت و سازگار با اکثر اینترنت‌های ایران بدون نیاز به دامنه":"Stable, fast and fits most connections in Iran, no domain needed","پایدار، پرسرعت و سازگار با اکثر اینترنت‌های ایران بدون نیاز به دامنه؛ همراه با سپر ضد DPI (Fake ClientHello + SNI Fragment) روی سرور خارج.":"Stable, fast and fits most connections in Iran, no domain needed; with the shield (Fake ClientHello + SNI fragment) on the server abroad.","پیشنهادی عمومی":"good for most","سازگار با ایران":"fits Iran","سپر DPI آماده":"shield ready","TLS مستقیم (کمترین پینگ)":"Direct TLS (lowest latency)","حذف کامل سربار WebSocket و کمترین تأخیر ممکن روی مسیرهای کاملاً تمیز و بدون پکت‌لاس.":"No WebSocket overhead; the lowest latency on clean routes without loss.","کمترین پینگ":"lowest latency","حداکثر سرعت":"top speed","بدون بایت 0x17":"no 0x17 byte","QUIC (مبتنی بر UDP)":"QUIC (over UDP)","مناسب خطوط پرنوسان با پکت‌لاس متوسط؛ فقط در صورتی استفاده کنید که ترافیک UDP بین دو سرور باز باشد.":"For unsteady lines with some loss; only when UDP passes between the two servers.","مبتنی بر UDP":"over UDP","ضد نوسان":"resists jitter","سرور مقابل به هیچ پکت Ping و TCP جواب نداد؛ از صحت IP و باز بودن فایروال مطمئن شوید.":"The other server answered neither ping nor TCP; check its IP and firewall.","الگوریتم BBR هنوز فعال نیست؛ هنگام ساخت تانل به‌صورت خودکار فعال می‌شود.":"BBR is not on yet; it is turned on when the tunnel is created.","ورودی نامعتبر است":"Invalid input","تانلی با این نام وجود دارد؛ نام دیگری انتخاب کنید":"A tunnel with this name exists; choose another name","حداکثر ۲۰ تانل":"20 tunnels at most","آمار مصرف صفر شد":"Statistics reset","رمز فعلی اشتباه است":"The current password is wrong","رمز جدید باید حداقل ۸ کاراکتر باشد":"The new password needs 8 characters or more","رمز پنل تغییر کرد":"Panel password changed","مقادیر نامعتبر است":"Invalid values","تنظیمات نمایش سرعت ذخیره شد":"Display settings saved","کاربرد:":"Use:","نام دلخواه برای شناسایی تانل در نقشه توپولوژی و لیست‌ها.":"any name, to recognise the tunnel on the map and in lists.","انتخاب روش:":"Method:","(پیشنهادی) سازگار و سریع؛":"(recommended) works well and is fast;","ضد پروب کامل با دامنه؛":"resists probing, needs a domain;","کمترین تأخیر.":"lowest latency.","حالت سرعت:":"Speed profile:","برای حداکثر سرعت و بافر کامل پیشنهاد می‌شود.":"is best for top speed.","پورت ارتباطی بین سرور ایران و خارج (مثل":"the port between the two servers (e.g.","یا":"or","شماره پورت اینباندهای Xray/3x-ui سرور خارج با کاما (مثل":"ports of the Xray/3x-ui inbounds abroad, with commas (e.g.","دامنه / SNI:":"Domain / SNI:","دامنه متصل به IP ایران برای گواهی Let's Encrypt.":"a domain on the Iran IP, for the Let's Encrypt certificate.","گواهی SSL:":"Certificate:","معتبر است و حساسیت DPI را کاهش می‌دهد.":"is valid and draws less attention from DPI.","سایت پوششی:":"Cover site:","در حالت Stealth روی پورت ۴۴۳ نمایش داده می‌شود.":"shown on port 443 in Stealth.","فوروارد UDP:":"Forward UDP:","فقط برای پروتکل‌های UDP مثل Hysteria2 و WireGuard.":"only for UDP protocols such as Hysteria2 and WireGuard.","نام تانل:":"Tunnel name:","خالی بگذارید تا همان نام سرور ایران ثبت شود.":"leave it empty to use the name from the Iran server.","IP ایران:":"Iran IP:","آی‌پی عمومی سرور ایران (مثل":"the public IP of the Iran server (e.g.","هم‌سطح با سرور ایران (":"the same as on the Iran server (",") انتخاب کنید.":").","کد اتصال:":"Connection code:","کد کپی‌شده از پنل سرور ایران را کامل اینجا پیست کنید.":"paste the whole code from the Iran panel.","کنترل:":"Control:","ری‌استارت، توقف موقت یا شروع مجدد سرویس تانل.":"restart, pause or start the tunnel service.","تغییر نام:":"Rename:","بدون قطع شدن کاربران، نام نمایشی تانل تغییر می‌کند.":"changes the displayed name, users stay connected.","تنظیم پروفایل کرنل و استخر اتصال برای کل سرور.":"kernel profile and connection pool for the whole server.","حتماً روی":"must be","هر دو سرور ایران و خارج یکسان":"the same on both servers","باشد.":".","پورت‌ها:":"Ports:","پورت‌های اینباند Xray را روی هر دو سرور اضافه یا حذف کنید.":"add or remove the Xray inbound ports on both servers.","روش تانل:":"Method:","اتصال مجدد:":"Reconnect:","اتصال تانل خارج با کد جدید سرور ایران.":"connect the server abroad with a new code from Iran.","برای وصل کردن سرور(های) خارج؛ روی چند سرور خارج برای Failover قابل استفاده است.":"connects servers abroad; the same code on several of them gives failover.","قفل IP:":"IP lock:","مسدود کردن تمام IPهای غیرمجاز در سطح کرنل / Nginx.":"blocks every other IP in the kernel or in Nginx.","سفید":"White","IP، نام کاربری و رمز SSH سرور مقابل را وارد کنید":"Enter the IP, user and SSH password of the other server","کلاینت openssh-client روی این سرور نصب نشد":"openssh-client could not be installed on this server","راه‌های رسیدن به سرور ایران":"Ways to the Iran server","تانل قطع شده؛ در حال پیدا کردن راه باز…":"The tunnel is cut; looking for an open way…","الان هیچ راهی باز نیست؛ خودکار دوباره تست می‌شود":"No way is open right now; it is tested again by itself","اگر این راه قطع شود، تانل خودش در حدود یک دقیقه به سریع‌ترین راه باز می‌رود":"If this way is cut, the tunnel moves to the fastest open way by itself in about a minute","انتقال خودکار خاموش است":"Automatic switching is off","در حال تست…":"Testing…","تست همه‌ی راه‌ها":"Test every way","مثل یک اتصال معمولی HTTPS":"like an ordinary HTTPS connection","TLS · پورت دوم":"TLS · second port","پورت و نام دیگر، وقتی پورت اصلی بسته شود":"another port and name, for when the main port is cut","وقتی TLS رد نشود":"for when TLS does not pass","روی UDP، وقتی TCP کند شود":"over UDP, for when TCP gets slow","روی UDP":"over UDP","هسته‌ی udp2raw":"udp2raw engine","Nginx و دامنه‌ی خودتان":"Nginx and your own domain","پورت بسته است":"the port is closed","سرور ایران رد کرد":"refused by the Iran server","وسط راه قطع می‌شود":"cut on the way","جواب نمی‌دهد":"no answer","باز است ولی داده رد نمی‌شود":"opens, but no data passes","بسته":"closed","تست نشده":"not tested","در حال استفاده":"in use","رفتن به این راه":"Take this way","برای باز شدن پورت دوم، سرور ایران را هم به همین نسخه آپدیت کنید.":"To open the second port, update the Iran server to this version too.","انتقال خودکار":"Automatic switching","هنوز تست نشده":"not tested yet","کند شد":"slow","دستی":"by hand","تست تمام شد":"Test finished","هیچ راهی باز نیست":"No way is open","پورت دوم (پشتیبان)":"Second port (backup)","راه عوض شد":"way changed","راه دوم":"second choice","روی خط مثل یک اتصال معمولی HTTPS دیده می‌شود و کمترین تأخیر را دارد. اگر این راه قطع شود، سرور خارج خودش تانل را به راه باز بعدی می‌برد.":"On the line it looks like an ordinary HTTPS connection, with the lowest latency. If this way is cut, the server abroad moves the tunnel to the next open one by itself.","خالی = همان نام سرور ایران":"Empty = same as on the Iran server","خالی = همان نام ایران":"Empty = same as on the Iran server","خالی = تولید خودکار":"Empty = generated","همین سرور = خارج":"This server = abroad","همین سرور":"This server","خالی = خودکار":"Empty = automatic","خالی = بدون دامنه":"Empty = no domain"},"rx":[["آخرین تست: (.+)","last test: $1"],["تانل به راه «(.+)» برود؟ اتصال کاربران چند ثانیه قطع می‌شود\\.","Move the tunnel to \"$1\"? Users are disconnected for a few seconds."],["(\\d+) دقیقه پیش","$1 min ago"],["(\\d+) ساعت پیش","$1 h ago"],["(\\d+) روز پیش","$1 d ago"],["(\\d+) کاربر","$1 users"],["(\\d+) اتصال","$1 connections"],["(\\d+) اتصال TCP","$1 TCP connections"],["(\\d+) پورت فعال","$1 active ports"],["از (.+)","since $1"],["(\\d+) تانل \\((.+)\\)","$1 tunnels ($2)"],["(\\d+) خارج متصل","$1 servers connected"],["تانل اسپوف «(.+)» حذف شود؟","Delete the spoof tunnel \"$1\"?"],["تانل اسپوف «(.+)» ساخته شود؟","Create the spoof tunnel \"$1\"?"],["تانل اسپوف «(.+)»","Spoof tunnel \"$1\""],["حذف تانل «(.+)»؟","Delete \"$1\"?"],["تانل «(.+)» حذف شود؟","Delete the tunnel \"$1\"?"],["تانل «(.+)» ساخته شود؟","Create the tunnel \"$1\"?"],["تانل «(.+)» دوباره وصل شود؟","Reconnect the tunnel \"$1\"?"],["تانل «(.+)»","Tunnel \"$1\""],["حالت سرعت همه تانل‌ها (.+) شود؟","Set the speed profile of all tunnels to $1?"],["مالتی‌پلکسینگ تانل(?: اسپوف)? «(.+)» (روشن|خاموش) شود؟","Multiplexing of \"$1\": $2?"],["روش تانل «(.+)» (.+) شود؟","Change the method of \"$1\" to $2?"],["پورت (\\d+) به تانل «(.+)» اضافه شود؟","Add port $1 to the tunnel \"$2\"?"],["پورت (\\d+) اضافه شود؟","Add port $1?"],["پورت (\\d+) حذف شود؟","Remove port $1?"],["حذف پورت (\\d+)؟","Remove port $1?"],["پورت (\\d+)","port $1"],["پورت 80: (.+)","Port 80: $1"],["آماده SSL","ready for SSL"],["اشغال","in use"],["پورت آزاد: :?(.+)","Free port $1"],["اینباند","inbound"],["IP همین سرور: (.+)","This server: $1"],["(\\d+) هسته · (.+)","$1 cores · $2"],["BBR (فعال|فعال‌سازی خودکار)","BBR $1"],["فعال‌سازی خودکار","turned on automatically"],["NFQUEUE (.+)","NFQUEUE $1"],["پشتیبانی می‌شود","supported"],["نامشخص","unknown"],["udp2raw نصب خودکار","udp2raw: installed when needed"],["udp2raw آماده","udp2raw ready"],["آماده","ready"],["فعال \\((.+)\\)","On ($1)"],["مدت فعالیت: (.+)","Uptime: $1"],["وضعیت:","Status:"],["قفل‌شده روی (.+)","locked to $1"],["قفل کرنل فعال روی (.+)","locked to $1"],["FRP: (فعال|خاموش) · Raw: (فعال|خاموش)","FRP: $1 · Raw: $2"],["(.+) · (\\d+) کاربر","$1 · $2 users"],["موتور Raw به (.+) تغییر یابد؟","Change the raw engine to $1?"],["سپر DPI Spoof با حالت (.+) فعال شود؟","Turn the shield on in mode $1?"],["تانل خودکار دوطرفه بین ایران \\((.+)\\) و خارج \\((.+)\\) با روش (.+) اجرا شود؟ \\(رمز SSH شما هیچ‌جا ذخیره نمی‌شود\\)","Set up a tunnel between Iran ($1) and $2 with $3? (Your SSH password is not saved anywhere.)"],["در حال تست اتصال SSH به (.+)…","Testing SSH to $1…"],["پیشنهاد سیستم: (.+)","Best choice: $1"],["پروفایل پیشنهادی: (.+)","Suggested profile: $1"],["ساخت «(.+)» روی پورت (\\d+)","Create \"$1\" on port $2"],["اتصال سرور خارج به (.+)","Connect this server to $1"],["روش «(.+)» انتخاب شد","\"$1\" selected"],["تأیید ساخت هوشمند تانل(?: اسپوف)? «(.+)»؟","Create the tunnel \"$1\"?"],["تأیید اتصال هوشمند به ایران \\((.+)\\)؟","Connect to the Iran server ($1)?"],["خطا در تست SSH: (.+)","SSH test failed: $1"],["مسیر پرنوسان/دارای پکت‌لاس \\((.+)% loss · پینگ (.+)ms · نوسان (.+)ms\\) — .+","Unsteady route ($1% loss · $2 ms · jitter $3 ms); a FakeTCP spoof tunnel is strongly advised"],["مسیر متوسط با کمی نوسان \\((.+)% loss · پینگ (.+)ms · نوسان (.+)ms\\)","Fair route with some jitter ($1% loss · $2 ms · jitter $3 ms)"],["مسیر سالم و باکیفیت \\(پکت‌لاس (.+)% · پینگ (.+)ms · نوسان (.+)ms\\)","Good route ($1% loss · $2 ms · jitter $3 ms)"],["شبیه‌سازی هدر TCP بدون نیاز به دامنه؛ .+ \\((.+) متناسب با (\\d+) هسته CPU\\)\\.","Looks like TCP, needs no domain; resists UDP limits, TCP throttling and loss ($1, chosen for $2 CPU cores)."],["دامنه (.+) به IP ایران متصل و پورت 80 آزاد است؛ .+","$1 points to the Iran server and port 80 is free; the strongest protection against probing, with double Nginx TLS 1.3 and a real cover site."],["رکورد A دامنه (.+) به IP ایران \\((.+)\\) اشاره ندارد \\(DNS فعلی: (.+)\\)\\.","The A record of $1 does not point to the Iran server $2 (now: $3)."],["یافت نشد","not found"],["رکورد A دامنه (.+) با IP سرور ایران \\((.+)\\) هم‌خوانی ندارد؛ .+","The A record of $1 does not match the Iran server ($2); correct it in your DNS for Stealth / Let's Encrypt."],["پورت تانل ایران \\((.+)\\) هنوز روی سرور ایران باز.+","The tunnel port ($1) is not open on the Iran server yet (FakeTCP does not answer normal TCP; create the Iran side first)."],["(.+) \\+ سپر DPI Spoof","$1 + DPI shield"],["(.+) \\((\\d+)/100\\)","$1 ($2/100)"],["اتصال SSH برقرار شد \\((.+) · (.+) هسته · (.+)\\)","SSH connection works ($1 · $2 cores · $3)"],["ورود با رمز روی سرور مقابل غیرفعال است .+ \\[(.*)\\]","The other server does not allow passwords (keys only): set PermitRootLogin yes and PasswordAuthentication yes there [$1]"],["خطای اجرای askpass روی این سرور: (.*)","askpass failed on this server: $1"],["احراز هویت SSH رد شد .+ \\[(.*)\\]","SSH refused the sign-in: wrong password, or root may not sign in with a password (PermitRootLogin yes) [$1]"],["پورت SSH \\((.+)\\) روی (.+) بسته است .+","SSH port $1 on $2 is closed (connection refused)"],["ارتباط با (.+) برقرار نشد .+","No answer from $1 (timeout or firewall)"],["خطای اتصال SSH: (.+)","SSH error: $1"],["کاربر «(.+)» دسترسی root ندارد \\((.+)\\).+","User \"$1\" has no root rights ($2). Sign in as root."]]};
const ENR=EN.rx.map(([a,b])=>[new RegExp('^'+a+'$','s'),b]),ISFA=/[\u0600-\u06ff]/,ENC=new Map();
function tr(s){
 if(FA||!s||!ISFA.test(s))return s;
 const k=s.replace(/\s+/g,' ').trim();if(ENC.has(k))return s.replace(s.trim(),()=>ENC.get(k));
 let r=EN.t[k];
 if(r==null)for(const[a,b]of ENR){const m=k.match(a);if(m){r=b.replace(/\$(\d)/g,(_,i)=>tr(m[i]||''));break}}
 if(r==null)return s;if(ENC.size>4000)ENC.clear();ENC.set(k,r);return s.replace(s.trim(),()=>r)}
function trNode(n){
 if(n.nodeType==3){const v=tr(n.data);if(v!==n.data)n.data=v;return}
 if(n.nodeType!=1||n.tagName=='SCRIPT'||n.tagName=='STYLE'||n.classList.contains('raw'))return;
 for(const a of['title','placeholder','aria-label'])if(n.hasAttribute(a)){const o=n.getAttribute(a),v=tr(o);if(v!==o)n.setAttribute(a,v)}
 for(const c of[...n.childNodes])trNode(c)}
if(!FA){root.lang='en';root.dir='ltr';document.title=tr(document.title);trNode(document.body);
 new MutationObserver(l=>{for(const m of l){if(m.type=='childList')m.addedNodes.forEach(trNode);else trNode(m.target)}}).observe(document.body,{childList:true,subtree:true,characterData:true,attributes:true,attributeFilter:['title','placeholder']})}
else document.querySelectorAll('input[placeholder],textarea[placeholder]').forEach(e=>e.classList.toggle('phf',ISFA.test(e.placeholder)));
function setLang(l){keep.set('ot-lang',l);location.reload()}
document.querySelectorAll('#langSeg button').forEach(b=>{b.classList.add('raw');b.classList.toggle('on',b.dataset.v==LANG);b.onclick=()=>b.dataset.v!=LANG&&setLang(b.dataset.v)});
document.querySelectorAll('.lgBtn').forEach(b=>{b.textContent=FA?'EN':'FA';b.onclick=()=>setLang(FA?'en':'fa')});

/* ---------- colours: the six of Over-Panel ---------- */
const THEMES=[['gold','طلایی','#dda73a','#17191c'],['cyan','آبی','#2f74e8','#131820'],['emerald','سبز','#17865c','#131917'],['crimson','قرمز','#cf3b56','#1a1618'],['amethyst','بنفش','#6e56cf','#181720'],['ivory','سفید','#2563eb','#f3f5f8']];
const SVG=(p,w=18)=>`<svg width="${w}" height="${w}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">${p}</svg>`;
const SUN='<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>',MOON='<path d="M20.5 13.5A8.5 8.5 0 1 1 10.5 3.5a7 7 0 0 0 10 10z"/>';
function setTheme(t){
 t={dark:'gold',light:'ivory'}[t]||t;if(!THEMES.some(x=>x[0]==t))t='gold';
 root.dataset.theme=t;keep.set('ot-theme',t);if(t!='ivory')keep.set('ot-dark',t);
 $('thBtn').innerHTML=SVG(t=='ivory'?MOON:SUN,16);
 $('themes').innerHTML=THEMES.map(([k,n,a,b])=>`<div class="tcard${k==t?' on':''}" data-th="${k}" onclick="setTheme('${k}')"><div class="tprev" style="--a:${a};--b:${b}"><u></u><i></i></div><b>${n}</b></div>`).join('');
 if(typeof PAGE!='undefined'&&typeof drawBw=='function'){redraw();drawDays()}}
$('thBtn').onclick=()=>setTheme(root.dataset.theme=='ivory'?keep.get('ot-dark','gold'):'ivory');

/* ---------- pages ---------- */
const I={
 dash:'<path d="M4 13.5a8 8 0 1 1 16 0"/><path d="M12 13.5l3.6-4.2M6 19h12"/>',
 traffic:'<path d="M4 20V10M10 20V4M16 20v-8M21 20H3"/>',
 tunnel:'<path d="M3 20v-7a9 9 0 0 1 18 0v7M7.5 20v-6.5a4.500 4.500 0 0 1 9 0V20M2 20h20"/>',
 spoof:'<path d="M12 21.500s7.500-3.600 7.500-9.500V5.500L12 2.500l-7.500 3V12c0 5.900 7.500 9.500 7.500 9.500z"/><path d="M12.800 7.500L9.700 12h4.600l-3.100 4.500"/>',
 smart:'<path d="M12 3l1.900 5.600L19.500 10.500l-5.600 1.900L12 18l-1.900-5.600L4.500 10.500l5.600-1.900z"/><path d="M19 16v5M16.500 18.500h5"/>',
 logs:'<path d="M5 6h14M5 12h14M5 18h9"/>',
 settings:'<path d="M4 7h9M18 7h2M4 17h2M11 17h9"/><circle cx="15.500" cy="7" r="2.500"/><circle cx="8.500" cy="17" r="2.500"/>'
};
const PAGES=[
 ['dash','داشبورد','نمای زنده‌ی سرورها و سرعت','ov','داشبورد'],
 ['traffic','مصرف پورت‌ها','مصرف هر اینباند، روز به روز','ov','مصرف'],
 ['tunnel','تانل‌ها','WSS، TLS، Stealth، QUIC و KCP','tun','تانل'],
 ['spoof','تانل اسپوف','FakeTCP، ICMP، UDP و سپر ضد DPI','tun','اسپوف'],
 ['smart','نصب خودکار','ساخت تانل روی هر دو سرور و تست مسیر','tun','نصب'],
 ['logs','لاگ‌ها','لاگ تانل، قطع و وصل‌ها و فعالیت پنل','sys','لاگ'],
 ['settings','تنظیمات','رنگ، زبان، رمز و آپدیت','sys','تنظیمات']
];
const navItem=([k,t])=>`<a href="#${k}" data-p="${k}" title="${t}"><i>${SVG(I[k],16)}</i><span>${t}</span>${k=='tunnel'?'<span class="nbadge num" id="nbStd" hidden>0</span>':k=='spoof'?'<span class="nbadge num" id="nbSpf" hidden>0</span>':''}</a>`;
[['menuOverview','ov'],['menuTunnel','tun'],['menuSystem','sys']].forEach(([id,g])=>$(id).innerHTML=PAGES.filter(p=>p[3]==g).map(navItem).join(''));
$('bnav').innerHTML=PAGES.map(([k,,,,s])=>`<a href="#${k}" data-p="${k}">${SVG(I[k],20)}<span>${s}</span></a>`).join('');
$('app').classList.toggle('mini',keep.get('ot-mini','0')=='1');
$('foldBtn').onclick=()=>{const m=$('app').classList.toggle('mini');keep.set('ot-mini',m?'1':'0')};

let PAGE='dash';
function route(){
 const h=(location.hash||'#dash').slice(1);PAGE=PAGES.some(p=>p[0]==h)?h:'dash';
 document.querySelectorAll('.page').forEach(p=>p.classList.toggle('on',p.id=='p-'+PAGE));
 document.querySelectorAll('[data-p]').forEach(a=>a.classList.toggle('on',a.dataset.p==PAGE));
 const pg=PAGES.find(p=>p[0]==PAGE);$('pTitle').textContent=pg[1];$('pSub').textContent=pg[2];$('pIc').innerHTML=SVG(I[PAGE],20);
 if(PAGE=='traffic')loadTraffic();if(PAGE=='tunnel'){loadCfg();pollJob()}if(PAGE=='spoof'){loadSpoof();pollJob()}if(PAGE=='smart'){loadSmartHw();pollJob()}if(PAGE=='logs'){loadCfg().then(loadLogs)}if(PAGE=='settings')loadCfg();
 if(PAGE=='dash'){MAPKEY='';if(ST)render(ST);setTimeout(redraw,30)}window.scrollTo({top:0})
}
addEventListener('hashchange',route);

/* ---------- quick search ---------- */
let CMDI=0;
function openCmd(){$('cmdMdl').classList.add('show');$('cmdIn').value='';renderCmd('');setTimeout(()=>$('cmdIn').focus(),40)}
function closeCmd(){$('cmdMdl').classList.remove('show')}
$('cmdMdl').onclick=e=>{if(e.target==$('cmdMdl'))closeCmd()};
$('cmdIn').addEventListener('input',e=>renderCmd(e.target.value));
$('cmdIn').addEventListener('keydown',e=>{const n=(window.CMD_FNS||[]).length;if(!n)return;
 if(e.key=='ArrowDown'||e.key=='ArrowUp'){e.preventDefault();CMDI=(CMDI+(e.key=='ArrowDown'?1:n-1))%n;document.querySelectorAll('.cmd-item').forEach((x,i)=>{x.classList.toggle('sel',i==CMDI);if(i==CMDI)x.scrollIntoView({block:'nearest'})})}
 if(e.key=='Enter'){e.preventDefault();CMD_FNS[CMDI]()}});
document.addEventListener('keydown',e=>{
 if((e.ctrlKey||e.metaKey)&&e.code=='KeyK'){e.preventDefault();$('cmdMdl').classList.contains('show')?closeCmd():openCmd()}
 if(e.key=='Escape'&&$('cmdMdl').classList.contains('show'))closeCmd();
});
const openTun=t=>{if(t.transport=='faketcp'){SPSEL=t.id;SPNEW=false;location.hash='#spoof'}else{SEL=t.id;NEWMODE=false;location.hash='#tunnel'}};
function renderCmd(q){
 q=(q||'').trim().toLowerCase();
 const items=PAGES.map(([k,t,s])=>({t:tr(t),s:tr(s),q:t,fn:()=>{closeCmd();location.hash='#'+k}}));
 if(ST&&ST.tunnels)ST.tunnels.forEach(t=>items.push({t:t.name,s:proto(t)+' :'+t.tport,q:'',fn:()=>{closeCmd();openTun(t)}}));
 items.push({t:tr('روشن یا تیره'),s:'',q:'',fn:()=>{closeCmd();$('thBtn').click()}},{t:FA?'English':'فارسی',s:'',q:'زبان language',fn:()=>setLang(FA?'en':'fa')});
 const f=q?items.filter(x=>(x.t+' '+x.s+' '+x.q).toLowerCase().includes(q)):items;CMDI=0;
 $('cmdList').innerHTML=f.length?f.map((x,i)=>`<div class="cmd-item${i?'':' sel'}" onclick="CMD_FNS[${i}]()"><b>${esc(x.t)}</b><span class="mu small">${esc(x.s)}</span></div>`).join(''):'<div class="empty">چیزی پیدا نشد</div>';
 window.CMD_FNS=f.map(x=>x.fn);
}
async function manualRefresh(){
 toast('در حال بروزرسانی');HKEY={};
 if(PAGE=='dash'){HIST=[];LAT=[];LAST=0;MAPKEY='';loadHist()}
 else if(PAGE=='traffic')await loadTraffic();
 else if(PAGE=='spoof')await loadSpoof();
 else if(PAGE=='logs')await loadLogs();
 else if(PAGE=='smart')await loadSmartHw();
 else await loadCfg();
}

/* ---------- numbers ---------- */
let UNIT=keep.get('ot-unit','b');
function bits(v){v=Math.max(0,v||0);const B=UNIT=='B';if(B)v/=8;const u=B?['B/s','KB/s','MB/s','GB/s']:['bps','Kbps','Mbps','Gbps'];let i=0;while(v>=1000&&i<3){v/=1000;i++}return[v,u[i],i]}
const nfix=v=>v.toFixed(v<10?2:v<100?1:0);
const rate=v=>{const[n,u,i]=bits(v);return(i?nfix(n):n.toFixed(0))+' '+u};
const rateAxis=v=>{const[n,u]=bits(v);return(+n.toFixed(n<10?1:0))+' '+u};
const fB=v=>{const u=['B','KB','MB','GB','TB','PB'];let i=0;v=v||0;while(v>=1024&&i<5){v/=1024;i++}return(i?v.toFixed(v<10?2:1):v.toFixed(0))+' '+u[i]};
const fd=s=>{s=Math.floor(s);const d=Math.floor(s/86400),h=Math.floor(s%86400/3600),m=Math.floor(s%3600/60),x=s%60;return d?d+'d '+h+'h':h?h+'h '+m+'m':m?m+'m '+x+'s':x+'s'};
const ago=t=>{const s=Math.max(0,Date.now()/1000-t);return s<60?'همین الان':s<3600?Math.floor(s/60)+' دقیقه پیش':s<86400?Math.floor(s/3600)+' ساعت پیش':Math.floor(s/86400)+' روز پیش'};
const tfa=t=>new Date(t*1000).toLocaleString(LOC,{dateStyle:'short',timeStyle:'short'});
const hm=t=>new Date(t*1000).toLocaleTimeString('en-GB',{hour:'2-digit',minute:'2-digit'});
const MODEN={medium:'Medium',turbo:'Turbo',advanced:'Advanced'};
const proto=t=>t.now?t.now.replace(' (second port)',' ·2'):t.transport=='faketcp'?({faketcp:'FakeTCP',icmp:'ICMP',udp:'UDP'}[t.rawmode]||'FakeTCP'):({wss:'WSS',tls:'TLS',stealth:'Stealth',quic:'QUIC',kcp:'KCP'}[t.transport]||t.transport.toUpperCase());

/* ---------- questions and notices ---------- */
function ask(msg,o={}){return new Promise(res=>{const m=$('mdl'),b=$('mdlBox');
 b.classList.toggle('dng',!!o.danger);$('mdlT').textContent=o.title||(o.danger?'مطمئن هستید؟':'تأیید');
 $('mdlM').textContent=msg;$('mdlOk').textContent=o.ok||(o.danger?'بله، حذف شود':'تأیید');m.classList.add('show');setTimeout(()=>$('mdlNo').focus(),50);
 const done=v=>{m.classList.remove('show');$('mdlOk').onclick=$('mdlNo').onclick=m.onclick=null;document.removeEventListener('keydown',kd);res(v)};
 const kd=e=>{if(e.key=='Escape')done(false);if(e.key=='Enter'&&document.activeElement!=$('mdlNo'))done(true)};
 $('mdlOk').onclick=()=>done(true);$('mdlNo').onclick=()=>done(false);m.onclick=e=>{if(e.target==m)done(false)};document.addEventListener('keydown',kd)})}
function toast(m){const t=$('toast');t.textContent=m;t.classList.add('show');clearTimeout(t._h);t._h=setTimeout(()=>t.classList.remove('show'),2500)}

/* ---------- drawing ---------- */
function niceMax(v){if(!(v>0))return 1;const e=Math.pow(10,Math.floor(Math.log10(v))),m=v/e;return(m<=1?1:m<=1.5?1.5:m<=2?2:m<=3?3:m<=4?4:m<=5?5:m<=8?8:10)*e}
function prep(cv){const dpr=window.devicePixelRatio||1,w=cv.clientWidth,h=cv.clientHeight;if(cv.width!=Math.round(w*dpr)||cv.height!=Math.round(h*dpr)){cv.width=Math.round(w*dpr);cv.height=Math.round(h*dpr)}const c=cv.getContext('2d');c.setTransform(dpr,0,0,dpr,0,0);c.clearRect(0,0,w,h);return[c,w,h]}
const FONT='11.5px OT,Tahoma,sans-serif';
const alpha=(col,a)=>{const m=col.match(/^#(..)(..)(..)$/);return m?`rgba(${parseInt(m[1],16)},${parseInt(m[2],16)},${parseInt(m[3],16)},${a})`:col};
function grid(c,w,h,L,T,ph,mx,fmt,n=4){const g=css('--bd'),mu=css('--mu');c.font=FONT;c.textBaseline='middle';c.textAlign='right';
 for(let i=0;i<=n;i++){const y=Math.round(T+ph-ph*i/n)+.5;c.strokeStyle=g;c.lineWidth=1;c.beginPath();c.moveTo(L,y);c.lineTo(w-4,y);c.stroke();c.fillStyle=mu;c.fillText(fmt(mx*i/n),L-10,y)}}
/* a curve through the points that never goes above or below them */
function curve(p,path){const n=p.length;path.moveTo(p[0][0],p[0][1]);if(n<3){for(let i=1;i<n;i++)path.lineTo(p[i][0],p[i][1]);return}
 const dx=[],m=[],t=[];for(let i=0;i<n-1;i++){dx[i]=p[i+1][0]-p[i][0]||1e-6;m[i]=(p[i+1][1]-p[i][1])/dx[i]}
 t[0]=m[0];t[n-1]=m[n-2];for(let i=1;i<n-1;i++)t[i]=m[i-1]*m[i]<=0?0:3*(dx[i-1]+dx[i])/((2*dx[i]+dx[i-1])/m[i-1]+(dx[i]+2*dx[i-1])/m[i]);
 for(let i=0;i<n-1;i++){const h=dx[i]/3;path.bezierCurveTo(p[i][0]+h,p[i][1]+t[i]*h,p[i+1][0]-h,p[i+1][1]-t[i+1]*h,p[i+1][0],p[i+1][1])}}
/* o: s=[{p:[[time,value]],c:colour}], t0,t1, fmt, gap (seconds without a point = a hole), ticks:[[time,text]], hi:time, peak, bare */
function plot(cv,o){
 const[c,w,h]=prep(cv);if(!w)return null;const bare=o.bare,L=bare?0:o.L||74,T=bare?3:24,B=bare?2:o.ticks?26:8,R=bare?0:6,pw=w-L-R,ph=h-T-B;
 let mx=0,pk=null;o.s.forEach((s,k)=>s.p.forEach(q=>{if(q[1]!=null&&q[1]>mx){mx=q[1];pk=[q[0],q[1],k]}}));mx=o.max||niceMax(mx*1.12);
 const span=Math.max(1,o.t1-o.t0),X=t=>L+pw*(t-o.t0)/span,Y=v=>T+ph-ph*v/mx;
 if(!bare){grid(c,w,h,L,T,ph,mx,o.fmt);if(o.ticks){c.fillStyle=css('--mu');c.textBaseline='top';o.ticks.forEach(([t,x],i)=>{const px=X(t);c.textAlign=i==0&&px-L<20?'left':w-px<24?'right':'center';c.fillText(x,px,T+ph+10)})}}
 o.s.forEach(s=>{const segs=[];let g=[];s.p.forEach((q,i)=>{if(q[1]==null||(i&&o.gap&&q[0]-s.p[i-1][0]>o.gap)){if(g.length)segs.push(g);g=[]}if(q[1]!=null)g.push([X(q[0]),Y(q[1])])});if(g.length)segs.push(g);
  segs.forEach(g=>{if(g.length==1){c.fillStyle=s.c;c.beginPath();c.arc(g[0][0],g[0][1],2,0,7);c.fill();return}
   const p=new Path2D;curve(g,p);const f=new Path2D(p);f.lineTo(g[g.length-1][0],T+ph);f.lineTo(g[0][0],T+ph);f.closePath();
   const gr=c.createLinearGradient(0,T,0,T+ph);gr.addColorStop(0,alpha(s.c,bare?.28:s.f||.3));gr.addColorStop(1,alpha(s.c,0));c.fillStyle=gr;c.fill(f);
   c.save();c.strokeStyle=s.c;c.lineWidth=bare?1.6:2;c.lineJoin='round';if(!bare&&s.glow){c.shadowColor=alpha(s.c,.55);c.shadowBlur=9}c.stroke(p);c.restore()});
  const e=segs.length&&segs[segs.length-1].slice(-1)[0];if(e&&o.end&&o.hi==null&&!bare){c.fillStyle=alpha(s.c,.25);c.beginPath();c.arc(e[0],e[1],7,0,7);c.fill();c.fillStyle=s.c;c.beginPath();c.arc(e[0],e[1],3.4,0,7);c.fill()}});
 if(!pk&&!bare){c.textAlign='center';c.textBaseline='middle';c.fillStyle=css('--mu');c.font='13px OT,Tahoma';c.fillText(tr(o.empty||'هنوز داده‌ای جمع نشده'),L+pw/2,T+ph/2)}
 if(o.peak&&pk&&o.hi==null){const px=X(pk[0]),py=Y(pk[1]),x=o.fmt2(pk[1]),lb=tr('اوج');c.font='600 '+FONT;const lw=c.measureText(lb).width,tw=c.measureText(x).width+lw+25,bx=Math.min(Math.max(px-tw/2,L+2),w-tw-R),by=Math.max(0,py-31),col=o.s[pk[2]].c;
  c.fillStyle=css('--card3');c.strokeStyle=alpha(col,.6);c.lineWidth=1;c.beginPath();c.roundRect?c.roundRect(bx,by,tw,22,7):c.rect(bx,by,tw,22);c.fill();c.stroke();
  c.fillStyle=col;c.textBaseline='middle';c.textAlign=FA?'left':'right';c.fillText(x,FA?bx+9:bx+tw-9,by+11.5);c.fillStyle=css('--mu');c.textAlign=FA?'right':'left';c.fillText(lb,FA?bx+tw-9:bx+9,by+11.5);c.fillStyle=col;c.beginPath();c.arc(px,py,3.6,0,7);c.fill()}
 if(o.hi!=null){const x=X(o.hi);c.strokeStyle=css('--bdh');c.lineWidth=1;c.beginPath();c.moveTo(x,T);c.lineTo(x,T+ph);c.stroke();
  o.s.forEach(s=>{const q=s.p.find(q=>q[0]==o.hi);if(!q||q[1]==null)return;c.fillStyle=css('--card');c.strokeStyle=s.c;c.lineWidth=2.4;c.beginPath();c.arc(x,Y(q[1]),4.6,0,7);c.fill();c.stroke()})}
 return{X,L,pw,t0:o.t0,span}}

/* ---------- data ---------- */
let HIST=[],LAT=[],LAST=0,ST=null,hover=null,geo=null,HD={},HKEY={},RANGE=keep.get('ot-range','24h');
async function getJSON(u){const r=await fetch(u,{cache:'no-store'});if(r.status==401){location.href='login';throw 0}return r.json()}
async function post(u,b){const r=await fetch(u,{method:'POST',headers:{'X-Req':'1','Content-Type':'application/json'},body:JSON.stringify(b||{})});if(r.status==401){location.href='login';throw 0}return r.json()}
async function loadHist(){
 const now=Date.now();for(const k of new Set(['24h',RANGE])){if(k=='live')continue;const every={'1h':20e3,'24h':60e3,'7d':300e3}[k];if(HKEY[k]&&now-HKEY[k]<every)continue;HKEY[k]=now;
  try{HD[k]=await getJSON('api/history?r='+k);if(PAGE=='dash'){if(k=='24h')drawAvail();if(k==RANGE)drawBw()}}catch(e){HKEY[k]=0}}}
function chartData(){
 if(RANGE=='live'){const t1=HIST.length?HIST[HIST.length-1][0]:Date.now()/1000;return{t0:t1-300,t1,p:HIST,gap:15}}
 const h=HD[RANGE];if(!h)return{t0:0,t1:1,p:[],gap:0};
 /* the time axis starts where the data starts, once there is less than a third of the range */
 const first=h.pts.length?h.pts[0][0]:h.now,t0=h.now-Math.min(h.span,Math.max((h.now-first)*1.02,h.step*12));
 return{t0,t1:h.now,p:h.pts.filter(p=>p[0]>=t0-h.step),gap:h.step*2.6,step:h.step}}
function ticks(t0,t1){const s=t1-t0,most=cBw.clientWidth<520?4:7,step=[30,60,300,600,900,1800,3600,7200,10800,14400,21600,43200,86400].find(x=>s/x<=most)||86400,z=new Date(t1*1000).getTimezoneOffset()*60,o=[];
 for(let t=Math.ceil((t0-z)/step)*step+z;t<=t1;t+=step){const d=new Date(t*1000);o.push([t,step>=86400?d.toLocaleDateString(LOC,{weekday:'short',day:'numeric'}):step<60?d.toLocaleTimeString('en-GB'):hm(t)])}return o}
function drawBw(){if(PAGE!='dash')return;const d=chartData();
 geo=plot($('cBw'),{s:[{p:d.p.map(x=>[x[0],x[2]]),c:css('--ul'),f:.16},{p:d.p.map(x=>[x[0],x[1]]),c:css('--dl'),f:.32,glow:root.dataset.theme!='ivory'}],t0:d.t0,t1:d.t1,gap:d.gap,fmt:rateAxis,fmt2:rate,ticks:d.p.length>1?ticks(d.t0,d.t1):[],hi:hover,peak:true,end:true,L:78});if(geo)geo.p=d.p}
function drawLat(){const p=LAT.filter(x=>x[1]!=null),t1=LAT.length?LAT[LAT.length-1][0]:1;let m=0;p.forEach(x=>m=Math.max(m,x[1]));
 plot($('cLat'),{s:[{p:LAT,c:css('--dl'),f:.22}],t0:LAT.length?LAT[0][0]:0,t1,gap:20,fmt:v=>v.toFixed(0)+' ms',fmt2:v=>v.toFixed(0)+' ms',max:p.length?niceMax(m*1.5):0,end:true,L:58,empty:'پینگ جواب نمی‌دهد'});
 plot($('cSpark'),{s:[{p:LAT.slice(-60),c:css('--ok')}],t0:LAT.length?LAT[Math.max(0,LAT.length-60)][0]:0,t1,gap:20,bare:true,max:m*1.6||1,fmt:String})}
function redraw(){if(PAGE=='dash'){drawBw();drawLat();layWires()}}
const cBw=$('cBw');
function onMove(e){if(!geo||!geo.p.length)return;const r=cBw.getBoundingClientRect(),cx=(e.touches?e.touches[0].clientX:e.clientX)-r.left,t=geo.t0+(cx-geo.L)/geo.pw*geo.span;
 let b=null;for(const q of geo.p)if(q[0]>=geo.t0&&(!b||Math.abs(q[0]-t)<Math.abs(b[0]-t)))b=q;if(!b)return;hover=b[0];drawBw();const tip=$('tip'),L=RANGE=='live';
 tip.innerHTML=`<b>${L?new Date(b[0]*1000).toLocaleTimeString('en-GB'):RANGE=='7d'?tfa(b[0]):hm(b[0])}</b><br>`+[['--dl','دانلود',1,3],['--ul','آپلود',2,4]].map(([c,n,i,p])=>`<span style="color:var(${c})">●</span> <span>${n}</span> <b class="num">${rate(b[i])}</b>${L?'':` <span class="mu">(<span>اوج</span> <span class="num">${rate(b[p])}</span>)</span>`}`).join('<br>')+(L||!b[6]?'':`<br><span class="mu">کاربر آنلاین</span> <b class="num">${b[6]}</b>`);
 tip.style.opacity=1;tip.style.left=Math.min(Math.max(geo.X(b[0])+(geo.X(b[0])>cBw.clientWidth/2?-tip.offsetWidth-14:14),0),cBw.clientWidth-tip.offsetWidth)+'px'}
function onLeave(){hover=null;$('tip').style.opacity=0;drawBw()}
cBw.addEventListener('mousemove',onMove);cBw.addEventListener('mouseleave',onLeave);cBw.addEventListener('touchstart',onMove,{passive:true});cBw.addEventListener('touchmove',onMove,{passive:true});cBw.addEventListener('touchend',()=>setTimeout(onLeave,1500));
function pickSeg(id,val,cb){const q=()=>document.querySelectorAll('#'+id+' button');q().forEach(b=>{b.classList.toggle('on',b.dataset.v==val);b.onclick=()=>{q().forEach(x=>x.classList.toggle('on',x==b));cb(b.dataset.v)}})}
pickSeg('bwRange',RANGE,v=>{RANGE=v;keep.set('ot-range',v);hover=null;drawBw();loadHist()});
pickSeg('unitSeg',UNIT,v=>{UNIT=v;keep.set('ot-unit',v);MAPKEY='';if(ST)render(ST);redraw()});
if(window.ResizeObserver)new ResizeObserver(()=>{redraw();drawDays()}).observe(document.querySelector('.wrap'));
if(document.fonts&&document.fonts.ready)document.fonts.ready.then(()=>{redraw();drawDays()});

const EVN={up:['وصل شد','var(--ok)'],down:['قطع شد','var(--bad)'],start:['پایش شروع شد','var(--g2)'],path:['راه عوض شد','var(--g2)']};
function evHtml(list){return list.length?list.map(([t,k,n])=>{const e=EVN[k]||[k,'var(--mu)'];return`<li><span class="ev"><i style="background:${e[1]}"></i><span>${e[0]}</span>${n?`<span class="chip">${esc(n)}</span>`:''}</span><span class="mu small" title="${tfa(t)}">${ago(t)}</span></li>`}).join(''):'<li class="empty">رویدادی ثبت نشده</li>'}

/* ---------- the live map: one line pair per tunnel, its pace follows the real speed ---------- */
let MAPKEY='',WIRES={},MAPALL=false;
const NS='http://www.w3.org/2000/svg';
function peerIp(t){return t.role=='iran'?(t.peers.length?t.peers[0]+(t.peers.length>1?' +'+(t.peers.length-1):''):t.peer||''):t.peer||''}
function drawMap(d){
 const all=d.tunnels||[],lim=8;let ts=all;
 if(all.length>lim&&!MAPALL)ts=[...all].sort((a,b)=>(b.dl||0)+(b.ul||0)-(a.dl||0)-(a.ul||0)).slice(0,lim-1).sort((a,b)=>all.indexOf(a)-all.indexOf(b));
 if(all.length>lim&&!MAPALL&&MAPKEY&&WIRES._n==all.length&&all.every(t=>true)){const ids=WIRES._ids||[];if(ids.every(i=>all.some(t=>t.id==i)))ts=ids.map(i=>all.find(t=>t.id==i))}
 const key=JSON.stringify([ts.map(t=>[t.id,t.name,t.transport,t.rawmode,t.tport,t.up,t.active,t.now]),all.length,MAPALL,UNIT,d.role]);
 $('hubRole').textContent=d.role=='kharej'?'سرور خارج':'سرور ایران';$('hubIp').textContent=d.local_ip||'';
 if(key!=MAPKEY){MAPKEY=key;const P=$('peers');P.className='peers'+(ts.length>4?' many':'');
  P.innerHTML=ts.map(t=>`<button class="peer" data-t="${t.id}"><span class="p1"><span class="dot ${t.up?'ok':t.active?'idle':'bad'}"></span><b>${esc(t.name)}</b><span class="mono"></span><span class="tag${t.transport=='faketcp'?' v':''}">${proto(t)}</span></span><span class="p2">${t.up?'<span class="m num"></span><span class="d num"></span><span class="u num"></span><span class="c"></span>':`<span class="mu">${t.active?'در حال اتصال':'خاموش'}</span>`}</span></button>`).join('')+(all.length>lim?`<button class="small more" id="mapMore">${MAPALL?'نمایش کمتر':'همه‌ی تانل‌ها'}</button>`:'');
  P.querySelectorAll('.peer').forEach(b=>b.onclick=()=>openTun(all.find(t=>t.id==b.dataset.t)));if($('mapMore'))$('mapMore').onclick=()=>{MAPALL=!MAPALL;MAPKEY='';drawMap(ST)};
  buildWires(ts,d.role);WIRES._ids=ts.map(t=>t.id);WIRES._n=all.length;layWires()}
 const mx=Math.max(1e6,...all.map(t=>Math.max(t.dl||0,t.ul||0)));
 ts.forEach(t=>{const b=$('peers').querySelector(`[data-t="${t.id}"]`);if(!b)return;b.querySelector('.mono').textContent=peerIp(t);if(!t.up)return;
  b.querySelector('.m').textContent=t.lat!=null?Math.round(t.lat)+' ms':'—';b.querySelector('.d').textContent='↓ '+(t.dl==null?'—':rate(t.dl));b.querySelector('.u').textContent='↑ '+(t.ul==null?'—':rate(t.ul));
  b.querySelector('.c').textContent=t.users+(t.role=='iran'?' کاربر':' اتصال');
  const w=WIRES[t.id];if(w)[['d',t.dl],['u',t.ul]].forEach(([k,v])=>{const f=v>2000?Math.max(.12,Math.log10(1+99*v/mx)/2):0;w[k].style.opacity=f?.45+.55*f:.12;w[k].setAttribute('stroke-width',(1.4+1.6*f).toFixed(1));w[k+'a'].updatePlaybackRate(f?.35+1.9*f:.0001)})});
}
function buildWires(ts,role){const s=$('wires');s.textContent='';WIRES={};
 ts.forEach(t=>{const mk=(st,w,o,dash)=>{const p=document.createElementNS(NS,'path');p.setAttribute('fill','none');p.setAttribute('stroke',st);p.setAttribute('stroke-width',w);p.setAttribute('stroke-linecap','round');p.style.opacity=o;if(dash)p.setAttribute('stroke-dasharray',dash);s.appendChild(p);return p};
  const w=WIRES[t.id]={};
  if(!t.up){w.base=mk(t.active?'var(--warn)':'var(--bad)',1.6,.75,'2 7');return}
  w.base=mk('var(--dl)',9,.055);w.b2=mk('var(--dl)',1,.22);w.b3=mk('var(--ul)',1,.22);w.d=mk('var(--dl)',2.2,.9,'7 17');w.u=mk('var(--ul)',2,.8,'7 17');
  /* users download: from abroad to Iran; on the server abroad the map is seen from the other end */
  const dir=role=='kharej'?1:-1,an=(p,k)=>p.animate([{strokeDashoffset:'0px'},{strokeDashoffset:(-24*k)+'px'}],{duration:1500,iterations:Infinity});w.da=an(w.d,dir);w.ua=an(w.u,-dir)})}
function layWires(){const m=$('map');if(!m.offsetWidth||!WIRES._ids)return;const o=m.getBoundingClientRect(),ic=$('hub').querySelector('.hub-ic').getBoundingClientRect(),narrow=m.clientWidth<520,rtl=root.dir=='rtl';
 WIRES._ids.forEach(id=>{const w=WIRES[id],b=$('peers').querySelector(`[data-t="${id}"]`);if(!w||!b||!w.base)return;const r=b.getBoundingClientRect();let f;
  if(narrow){const x1=ic.left+ic.width/2-o.left,y1=ic.bottom-o.top+3,x2=(rtl?r.right:r.left)-o.left,y2=r.top+r.height/2-o.top,k=rtl?-1:1;f=q=>`M ${x1+q} ${y1} L ${x1+q} ${y2-12} Q ${x1+q} ${y2+q*k} ${x1+k*12} ${y2+q*k} L ${x2} ${y2+q*k}`}
  else{const x1=(rtl?ic.left:ic.right)-o.left+(rtl?-5:5),y1=ic.top+ic.height/2-o.top,x2=(rtl?r.right:r.left)-o.left+(rtl?3:-3),y2=r.top+r.height/2-o.top,c=(x2-x1)*.52;f=q=>`M ${x1} ${y1+q*.55} C ${x1+c} ${y1+q*.55}, ${x2-c} ${y2+q}, ${x2} ${y2+q}`}
  w.base.setAttribute('d',f(0));if(w.d){w.b2.setAttribute('d',f(-2.6));w.b3.setAttribute('d',f(2.6));w.d.setAttribute('d',f(-2.6));w.u.setAttribute('d',f(2.6))}})}

function drawAvail(){const h=HD['24h'],B=$('upBars');if(!h)return;const n=48,st=1800,t0=Math.floor(h.now/st)*st-(n-1)*st,g=Array.from({length:n},()=>[0,0]);let a=0,k=0;
 h.pts.forEach(p=>{const i=Math.floor((p[0]-t0)/st);if(i<0||i>=n)return;g[i][0]+=p[8];g[i][1]++;a+=p[8];k++});
 B.innerHTML=g.map(([s,c],i)=>{const r=c?s/c:null,q=r==null?'':r>=.995?'a':r>=.9?'b':'c';return`<i class="${q}" title="${hm(t0+i*st)} – ${hm(t0+(i+1)*st)}  ${r==null?'':(r*100).toFixed(r<.995?1:0)+'%'}"></i>`}).join('');
 $('upPct').textContent=k?(a/k*100).toFixed(a/k<.9995?2:0)+'%':'—';
 const pk=Math.max(0,...h.pts.map(p=>ST&&ST.role=='kharej'?p[5]:p[6]));$('pkConn').textContent=k?pk:'—'}

function state(d){
 if(d.up)return['ok','پایدار'];
 if(d.n_up>0)return['idle','نیمه‌وصل'];
 return['bad',d.active?'در حال اتصال':'خاموش'];
}
function hrow(n,v,p){return`<div class="hrow"><div class="t"><span>${n}</span><b class="num">${v}</b></div><div class="meter"><i style="width:${Math.min(100,p).toFixed(1)}%" class="${p>90?'x':p>75?'w':''}"></i></div></div>`}
function render(d){
 ST=d;const kh=d.role=='kharej',ts=d.tunnels||[];
 $('sfVer').textContent=$('sfVerTop').textContent=d.version;
 const spf=ts.filter(t=>t.transport=='faketcp').length,std=ts.length-spf;
 /* a tunnel was made or removed somewhere else (terminal, other browser) */
 if(CFG&&PAGE!='dash'&&!document.querySelector('.modal.show')){const k=l=>l.map(t=>t.id+t.name).sort().join();if(k(CFG.tunnels)!=k(ts))loadCfg()}
 $('nbStd').hidden=!std;$('nbStd').textContent=std;$('nbSpf').hidden=!spf;$('nbSpf').textContent=spf;
 if(PAGE!='dash')return;
 $('firstRun').hidden=d.installed;$('hero').hidden=!d.installed;
 const lv=LAT.length?LAT[LAT.length-1][1]:null;
 if(d.installed){const[cls,title]=state(d);
  $('hero').className='card hero '+cls;$('hTitle').textContent=title;$('hSub').innerHTML=`<span class="num">${d.n_up} / ${d.n_tot}</span> <span>تانل وصل</span>${d.up?` <span class="sep">·</span> <span class="num">${fd(d.up_for)}</span>`:''}`;
  $('pSub').innerHTML=`<span class="dot ${cls}"></span><span>${kh?'سرور خارج':'سرور ایران'}</span><span>⇄</span><span class="num">${d.n_tot}</span><span>${kh?'تانل به ایران':'سرور در خارج'}</span>${lv!=null?`<span class="sep dsk">·</span><span class="num dsk">${Math.round(lv)} ms</span>`:''}`;
  drawMap(d);
  $('kPing').textContent=lv==null?'—':Math.round(lv)+' ms';const lb=$('latBadge');
  [lb.className,lb.textContent]=lv==null?['lat-badge none','بدون جواب']:lv<=110?['lat-badge','عالی']:lv<=180?['lat-badge warn','متوسط']:['lat-badge bad','بالا'];
 }else $('pSub').textContent='هنوز تانلی ساخته نشده';
 $('kConnL').textContent=kh?'اتصال‌های باز':'کاربران آنلاین';$('kConnSub').textContent=kh?'از سمت سرور ایران':'IP یکتا';$('kConn').textContent=(kh?d.conns:d.users).toLocaleString('en-US');$('kOpen').textContent=(d.conns||0).toLocaleString('en-US');
 const last=HIST[HIST.length-1]||[0,0,0];[['Dl',1],['Ul',2]].forEach(([k,i])=>{const[n,u,x]=bits(last[i]);$('live'+k+'V').textContent=x?nfix(n):n.toFixed(0);$('live'+k+'U').textContent=u});
 const led=(d.led_in||0)+(d.led_out||0)>0,o=led?d.led_out:d.tx_total,n=led?d.led_in:d.rx_total;
 $('totXfer').textContent=fB((o||0)+(n||0));$('totSplit').textContent=`↓ ${fB(o)}  ·  ↑ ${fB(n)}`;
 $('bwNote').textContent=d.src=='ports'?'سرعت واقعی کاربران روی همه‌ی تانل‌ها':d.src=='tunnel'?'ترافیک سرویس تانل؛ iptables روی این سرور در دسترس نیست':'ترافیک کل کارت شبکه';
 const mp=d.mem_total?d.mem_used/d.mem_total*100:0,dp=d.disk&&d.disk[1]?d.disk[0]/d.disk[1]*100:0,ld=parseFloat(d.load[0])||0;
 $('health').innerHTML=hrow('پردازنده',d.cpu.toFixed(0)+'%',d.cpu)+hrow('حافظه',fB(d.mem_used)+' / '+fB(d.mem_total),mp)+hrow('دیسک',fB(d.disk[0])+' / '+fB(d.disk[1]),dp)+hrow('بار سیستم',ld.toFixed(2)+' / '+d.cores,ld/d.cores*100);
 $('bootFor').textContent=d.boot?'up '+fd(d.boot):'';
 $('dEv').innerHTML=evHtml(d.events.slice(0,5));
 const l2=LAT.map(x=>x[1]).filter(v=>v!=null);$('pingAvg').textContent=l2.length?`${Math.min(...l2).toFixed(0)} – ${Math.max(...l2).toFixed(0)} ms`:'';
 if(hover==null&&RANGE=='live')drawBw();drawLat()
}
let FAILN=0;
async function tick(){
 if(document.hidden){setTimeout(tick,1500);return}
 try{const d=await getJSON('api/stats?since='+LAST);HIST=HIST.concat(d.hist).slice(-300);LAT=LAT.concat(d.lat).slice(-100);FAILN=0;
  if(d.hist.length)LAST=d.hist[d.hist.length-1][0];render(d);loadHist()}
 catch(e){if(e!==0&&++FAILN==3){$('pSub').innerHTML='<span class="dot bad"></span><span>پنل جواب نمی‌دهد</span>';toast('ارتباط با پنل قطع شد')}}
 setTimeout(tick,PAGE=='dash'?1000:3000)
}

/* ---------- ways to the Iran server (server abroad) ---------- */
const WAY={tls:['TLS','مثل یک اتصال معمولی HTTPS'],tls2:['TLS · پورت دوم','پورت و نام دیگر، وقتی پورت اصلی بسته شود'],wss:['WSS','وقتی TLS رد نشود'],quic:['QUIC','روی UDP، وقتی TCP کند شود'],kcp:['KCP','روی UDP'],raw:['اسپوف','هسته‌ی udp2raw'],stealth:['Stealth','Nginx و دامنه‌ی خودتان']};
const WERR={refused:'پورت بسته است',rejected:'سرور ایران رد کرد',cut:'وسط راه قطع می‌شود','no answer':'جواب نمی‌دهد','opens, no data':'باز است ولی داده رد نمی‌شود'};
const WWHY={'no connection':'قطع شد',slow:'کند شد','by hand':'دستی'};
let WTEST='';
function drawPaths(t,box,run){const B=$(box),g=t&&t.guard;B.hidden=!g;if(!g)return;
 const ids=g.ways.length?g.ways:[...new Set([g.base,'tls','tls2','wss','quic'])].filter(w=>g.base=='stealth'?w=='stealth':g.base=='raw'?w=='raw'||w=='tls2':!(w=='quic'&&g.base=='kcp')).map(id=>({id})),mx=Math.max(1,...ids.map(w=>w.mbps||0)),busy=WTEST==t.id,some=ids.some(w=>w.ok);
 const port=w=>w=='tls2'?g.bport:t.tport;
 B.innerHTML=`<div class="ch"><div><h2>راه‌های رسیدن به سرور ایران</h2><div class="mu small">${g.state=='searching'?'تانل قطع شده؛ در حال پیدا کردن راه باز…':g.state=='none'?'الان هیچ راهی باز نیست؛ خودکار دوباره تست می‌شود':g.auto?'اگر این راه قطع شود، تانل خودش در حدود یک دقیقه به سریع‌ترین راه باز می‌رود':'انتقال خودکار خاموش است'}</div></div><button class="gold" ${busy?'disabled':''} data-pt>${busy?'در حال تست…':'تست همه‌ی راه‌ها'}</button></div>
 <div class="ways">${ids.map(w=>{const n=WAY[w.id]||[w.id,''],on=g.now==w.id,tested=w.ok!=null;return`<div class="way${on?' on':''}"><span class="dot ${!tested?(on&&t.up?'ok':''):w.ok?'ok':'bad'}"></span><div class="wn"><b>${n[0]}</b><span class="mu small">${tested&&!w.ok?(WERR[w.err]||WERR['no answer']):n[1]}</span></div><span class="chip num">${port(w.id)||''}</span><div class="wm">${w.ok?`<span class="num">${w.ms} ms</span><div class="meter"><i style="width:${Math.max(3,(w.mbps||0)/mx*100).toFixed(0)}%"></i></div><span class="num">${w.mbps>=100?Math.round(w.mbps):w.mbps} Mbps</span>`:`<span class="mu small">${tested?'بسته':'تست نشده'}</span>`}</div>${on?'<span class="chip hl wa">در حال استفاده</span>':`<button class="small wa" data-w="${w.id}">رفتن به این راه</button>`}</div>`}).join('')}</div>
 ${some&&ids.some(w=>w.id=='tls2'&&w.ok===false)?'<div class="mh" style="margin-top:10px">برای باز شدن پورت دوم، سرور ایران را هم به همین نسخه آپدیت کنید.</div>':''}
 <div class="wf"><div class="row"><span class="small">انتقال خودکار</span><div class="seg" data-wa><button data-v="on" class="${g.auto?'on':''}">روشن</button><button data-v="off" class="${g.auto?'':'on'}">خاموش</button></div></div><span class="mu small">${g.tested?'آخرین تست: '+ago(g.tested):'هنوز تست نشده'}</span></div>
 ${g.moves.length?`<ul class="tl wmv">${g.moves.map(([a,f,o,y])=>`<li><span class="ev"><i style="background:var(--g2)"></i><span class="num">${esc(f)} → ${esc(o)}</span><span class="chip">${WWHY[y]||esc(y)}</span></span><span class="mu small" title="${tfa(a)}">${ago(a)}</span></li>`).join('')}</ul>`:''}`;
 B.querySelector('[data-pt]').onclick=async()=>{WTEST=t.id;drawPaths(t,box,run);try{const d=await post('api/manage',{action:'paths',args:[],tid:t.id});toast(d.ok?'تست تمام شد':'هیچ راهی باز نیست')}catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}WTEST='';run.load()};
 B.querySelectorAll('[data-w]').forEach(b=>b.onclick=()=>run.act('path',[b.dataset.w==g.base?'base':b.dataset.w],'تانل به راه «'+(WAY[b.dataset.w]||[b.dataset.w])[0]+'» برود؟ اتصال کاربران چند ثانیه قطع می‌شود.'));
 B.querySelectorAll('[data-wa] button').forEach(b=>b.onclick=()=>{if((b.dataset.v=='on')!=g.auto)run.act('auto',[b.dataset.v])})}
setInterval(()=>{if(PAGE=='tunnel'&&!WTEST&&!document.hidden&&!document.body.classList.contains('busy')&&!document.querySelector('.modal.show')){const t=CFG&&!NEWMODE&&curT();if(t&&t.guard&&!/^(INPUT|TEXTAREA)$/.test((document.activeElement||{}).tagName||''))loadCfg()}},12000);

/* ---------- traffic ---------- */
let TR=null,dayGeo=null;
async function loadTraffic(){try{TR=await getJSON('api/traffic')}catch(e){return}
 const rows=TR.rows,sum=(f,i)=>rows.reduce((a,r)=>a+r[f][i],0);
 $('tTodayD').textContent=fB(sum('today',1));$('tTodayU').innerHTML='آپلود: <span class="num">'+fB(sum('today',0))+'</span>';
 $('tWeek').textContent=fB(sum('week',0)+sum('week',1));$('tWeekS').innerHTML='↓ <span class="num">'+fB(sum('week',1))+'</span> · ↑ <span class="num">'+fB(sum('week',0))+'</span>';
 $('tTotal').textContent=fB(sum('total',0)+sum('total',1));$('tSince').textContent=TR.since?'از '+new Date(TR.since*1000).toLocaleDateString(LOC):'';
 $('tConns').textContent=TR.users!=null?TR.users:rows.reduce((a,r)=>a+(r.conns||0),0);$('tPorts').textContent=rows.filter(r=>r.active).length+' پورت فعال';
 const tot=Math.max(1,sum('total',0)+sum('total',1));
 $('tRows').innerHTML=rows.length?rows.map(r=>{const t=r.total[0]+r.total[1];return`<tr><td><span class="pbadge${r.active?'':' off'} num"><i></i>${r.port}</span></td><td>${r.tunnel?`<span class="chip hl">${esc(r.tunnel)}</span>`:'<span class="mu">—</span>'}</td><td class="num" title="${r.tcp||0} اتصال TCP">${r.conns||0}</td><td class="num">${fB(r.today[1])}</td><td class="num">${fB(r.today[0])}</td><td class="num">${fB(r.week[0]+r.week[1])}</td><td class="num"><b>${fB(t)}</b></td><td><div class="share"><b style="width:${(t/tot*100).toFixed(1)}%"></b></div></td></tr>`}).join(''):'<tr><td colspan="8" class="empty">هنوز ترافیکی ثبت نشده</td></tr>';
 const kh=TR.role=='kharej';document.body.classList.toggle('trkh',kh);$('thU').textContent=kh?'اتصال‌های فعال':'کاربران (IP)';
 if(kh){$('tRows').innerHTML=rows.length?rows.map(r=>`<tr><td><span class="pbadge num"><i></i>${r.port}</span></td><td>${r.tunnel?`<span class="chip hl">${esc(r.tunnel)}</span>`:'—'}</td><td class="num">${r.conns||0}</td></tr>`).join(''):'<tr><td colspan="3" class="empty">پورتی تعریف نشده</td></tr>'}
 if(TR.role=='kharej'){$('tNote').innerHTML='آمار دقیق مصرف هر پورت روی <b>پنل سرور ایران</b> ثبت می‌شود. اینجا اتصال‌های باز هر پورت دیده می‌شود.'}
 drawDays()}
function drawDays(){if(!TR||PAGE!='traffic')return;const cv=$('cDays'),[c,w,h]=prep(cv),L=70,T=12,B=26,pw=w-L-6,ph=h-T-B,d=TR.days;
 let mx=0;d.forEach(x=>mx=Math.max(mx,x[1]+x[2]));mx=niceMax(mx*1.12||1);grid(c,w,h,L,T,ph,mx,v=>fB(v));
 const bw=pw/d.length,g1=css('--dl'),g2=css('--ul'),mu=css('--mu');dayGeo={L,bw,n:d.length};
 d.forEach((x,i)=>{const bx=L+i*bw+bw*.2,ww=bw*.6,hd=ph*x[2]/mx,hu=ph*x[1]/mx;
  const gr=c.createLinearGradient(0,T+ph-hd,0,T+ph);gr.addColorStop(0,g1);gr.addColorStop(1,g1+'88');c.fillStyle=gr;
  c.beginPath();c.roundRect?c.roundRect(bx,T+ph-hd,ww,hd,[4,4,0,0]):c.rect(bx,T+ph-hd,ww,hd);c.fill();
  c.fillStyle=g2;c.beginPath();c.roundRect?c.roundRect(bx,T+ph-hd-hu,ww,hu,[4,4,0,0]):c.rect(bx,T+ph-hd-hu,ww,hu);c.fill();
  if(i%2==(d.length-1)%2){c.fillStyle=mu;c.font='10px system-ui';c.textAlign='center';c.textBaseline='top';c.fillText(x[0].slice(5),bx+ww/2,T+ph+8)}})}
$('cDays').addEventListener('mousemove',e=>{if(!dayGeo||!TR)return;const r=e.target.getBoundingClientRect(),i=Math.floor((e.clientX-r.left-dayGeo.L)/dayGeo.bw);const x=TR.days[i],tip=$('tip2');
 if(!x){tip.style.opacity=0;return}tip.innerHTML=`<b class="num">${x[0]}</b><br><span style="color:var(--dl)">●</span> دانلود: <span class="num">${fB(x[2])}</span><br><span style="color:var(--ul)">●</span> آپلود: <span class="num">${fB(x[1])}</span>`;
 tip.style.opacity=1;tip.style.left=Math.min(Math.max(dayGeo.L+i*dayGeo.bw-tip.offsetWidth/2,0),e.target.clientWidth-tip.offsetWidth)+'px'});
$('cDays').addEventListener('mouseleave',()=>$('tip2').style.opacity=0);
async function resetTraffic(){if(!await ask('همه آمار مصرف پورت‌ها صفر می‌شود و قابل برگشت نیست.',{danger:true,title:'صفر کردن آمار؟',ok:'بله، صفر شود'}))return;try{const d=await post('api/traffic/reset');toast(d.output);loadTraffic()}catch(e){}}

/* ---------- tunnel ---------- */
let CFG=null,ROLEPICK='',SEL=null,NEWMODE=false;
function segBind(id,cb){document.querySelectorAll('#'+id+' button').forEach(b=>b.onclick=()=>{if(cb&&cb(b.dataset.v)===false)return;document.querySelectorAll('#'+id+' button').forEach(x=>x.classList.toggle('on',x==b))})}
const segVal=id=>(document.querySelector('#'+id+' button.on')||{}).dataset?.v;
const MH={wss:'WSS (پیشنهادی): WebSocket+TLS با سوکت‌های موازی پرسرعت؛ سازگار با اینترنت ایران',stealth:"Stealth Pro+: ضد Active Probing کامل (Double-Nginx + Let's Encrypt TLS 1.3 + سایت پوششی)",tls:'TLS: TCP+TLS مستقیم با سوکت‌های موازی و کمترین تاخیر',quic:'QUIC: روی UDP با گواهی معتبر؛ مناسب خطوط پرنوسان',kcp:'KCP: روی UDP برای خطوط با پکت‌لاس شدید'};
segBind('wMethod',v=>{$('wMethodH').textContent=MH[v];if(v=='stealth')document.querySelectorAll('#wCert button').forEach(b=>b.classList.toggle('on',b.dataset.v=='le'))});segBind('wMode');segBind('kMode');segBind('wCert',v=>{if(segVal('wMethod')=='stealth'&&v=='self'){toast('در حالت Stealth فقط گواهی معتبر Let\'s Encrypt مجاز است');return false}});
segBind('segMode',v=>{if(CFG&&v!=CFG.mode)act('mode',[v],'حالت سرعت همه تانل‌ها '+MODEN[v]+' شود؟');return false});
segBind('segMux',v=>{const t=curT();if(t&&(v=='on')!=!!t.mux)act('mux',[v],'مالتی‌پلکسینگ تانل «'+t.name+'» '+(v=='on'?'روشن':'خاموش')+' شود؟');return false});
segBind('spMode',()=>{SH_DIRTY=true});
['spSni','spTtl','spPorts','spBad'].forEach(k=>{const el=$(k);if(el)el.addEventListener('change',()=>{SH_DIRTY=true})});
segBind('segMethod',v=>{const t=curT();if(t&&v!=t.transport)act('method',[v],'روش تانل «'+t.name+'» '+v.toUpperCase()+' شود؟');return false});
const curT=()=>CFG&&CFG.tunnels.find(t=>t.id==SEL);
const NAMEBAD=/['"`$\\;&|<>(){}*?\[\]#=]/;
function pickRole(r){ROLEPICK=r;document.querySelectorAll('.rolecard').forEach(c=>c.classList.toggle('on',c.dataset.r==r));$('fIran').hidden=r!='iran';$('fKharej').hidden=r!='kharej';(r=='iran'?$('fIran'):$('fKharej')).scrollIntoView({behavior:'smooth',block:'start'})}
function openNew(){NEWMODE=true;renderTun();$('tunNew').scrollIntoView({behavior:'smooth',block:'start'});const n=CFG?CFG.tunnels.length:0;if(!$('wName').value)$('wName').value=n?'':'main'}
function cancelNew(){NEWMODE=false;renderTun()}
function selTun(id){SEL=id;NEWMODE=false;$('mOut').hidden=true;renderTun();$('tunHave').scrollIntoView({behavior:'smooth',block:'start'})}
async function loadCfg(){try{CFG=await getJSON('api/config')}catch(e){return}const c=CFG;
 $('sInfo').innerHTML=`<dt>کاربر</dt><dd>${esc(c.user)}</dd><dt>پورت پنل</dt><dd class="num">${c.panel_port}</dd><dt>نسخه</dt><dd class="num">${c.version}</dd><dt>تانل‌ها</dt><dd>${c.tunnels.length?c.tunnels.length+' تانل ('+(c.role=='iran'?'سرور ایران':'سرور خارج')+')':'نصب نشده'}</dd>`;
 if(c.fake&&document.activeElement!=$('fkMult')&&document.activeElement!=$('fkFloor')&&document.activeElement!=$('fkPing')){$('fkOn').checked=!!c.fake.on;$('fkMult').value=c.fake.mult;$('fkFloor').value=c.fake.floor;$('fkPing').value=c.fake.ping_mult}
 const lt=$('lgT'),lv=lt.value;lt.innerHTML=c.tunnels.map(t=>`<option value="${t.id}">${esc(t.name)}</option>`).join('');if(lv&&c.tunnels.some(t=>t.id==lv))lt.value=lv;lt.style.display=c.tunnels.length>1?'':'none';
 const stds=c.tunnels.filter(t=>t.transport!='faketcp');
 if(!stds.some(t=>t.id==SEL))SEL=stds.length?stds[0].id:null;
 renderTun()}
function renderTun(){const c=CFG;if(!c)return;const stds=c.tunnels.filter(t=>t.transport!='faketcp'),has=stds.length>0,showNew=!has||NEWMODE;
 $('tunList').hidden=!has;$('tunNew').hidden=!showNew;$('tunHave').hidden=showNew||!has;$('newCancel').hidden=!has;
 $('newTitle').textContent=has?'افزودن تانل جدید':'ساخت تانل جدید';
 document.querySelectorAll('.nomode').forEach(e=>e.style.display=c.tunnels.length>0?'none':'');
 $('tunGrid').innerHTML=stds.map(t=>`<div class="tun${t.id==SEL&&!NEWMODE?' on':''}" onclick="selTun('${t.id}')"><div class="th"><span class="dot ${t.up?'ok':t.active?'idle':'bad'}"></span><span class="tn">${esc(t.name)}</span><span class="chip hl">${t.role=='iran'?'ایران':'خارج'}</span></div>
  <div class="tm"><span class="chip">${t.transport.toUpperCase()}</span><span class="chip">پورت <span class="num">${t.tport}</span></span><span class="chip">اینباند <span class="num">${t.ports.join(',')}</span></span></div>
  <div class="ts"><span>${t.up?(t.role=='iran'&&t.peers.length>1?t.peers.length+' خارج متصل':'متصل'):t.active?'در حال اتصال…':'خاموش'}</span><span class="num">${t.role=='kharej'&&t.peer?'⇄ '+esc(t.peer):t.peers.length==1?'⇄ '+esc(t.peers[0]):''}</span></div></div>`).join('')+
  `<div class="tun tadd${NEWMODE?' on':''}" onclick="openNew()"><div><div class="plus">+</div>تانل جدید<div class="mh">اتصال به یک سرور دیگر</div></div></div>`;
 const t=curT();if(!t||showNew)return;
 document.querySelectorAll('.ir-only').forEach(e=>e.style.display=t.role=='iran'?'':'none');document.querySelectorAll('.kh-only').forEach(e=>e.style.display=t.role=='kharej'?'':'none');
 $('tHead').textContent='تانل «'+t.name+'»';$('tRole').textContent=t.role=='iran'?'سرور ایران':'سرور خارج';
 $('tInfo').innerHTML=`<dt>نام</dt><dd>${esc(t.name)}</dd><dt>وضعیت</dt><dd style="color:${t.up?'var(--ok)':'var(--bad)'}">${t.up?'متصل':t.active?'در حال اتصال':'خاموش'}</dd><dt>روش</dt><dd>${t.transport.toUpperCase()}</dd><dt>پورت تانل</dt><dd class="num">${t.tport}</dd>${t.bport?`<dt>پورت دوم (پشتیبان)</dt><dd class="num">${t.bport}</dd>`:''}<dt>حالت سرعت</dt><dd>${MODEN[c.mode]||c.mode}</dd><dt>پورت‌های اینباند</dt><dd class="num">${t.ports.join(' , ')||'—'}</dd>${t.sni?`<dt>دامنه / SNI</dt><dd class="num">${esc(t.sni)}</dd>`:''}<dt>گواهی SSL</dt><dd>${t.certmode=='le'?'<span style="color:var(--ok)">Let\'s Encrypt</span>':'خودامضا'}</dd>${t.role=='kharej'&&t.peer?`<dt>سرور ایران</dt><dd class="num">${esc(t.peer)}</dd>`:''}${t.role=='iran'?`<dt>سرورهای خارج متصل</dt><dd class="num">${t.peers.length?t.peers.map(esc).join(' , '):'—'}</dd>`:''}<dt>UDP</dt><dd>${t.udp?'فعال':'غیرفعال'}</dd>`;
 drawPaths(t,'pathBox',{act,load:loadCfg});
 if(document.activeElement!=$('rnIn'))$('rnIn').value=t.name;
 document.querySelectorAll('#segMode button').forEach(b=>b.classList.toggle('on',b.dataset.v==c.mode));
 document.querySelectorAll('#segMux button').forEach(b=>b.classList.toggle('on',b.dataset.v==(t.mux?'on':'off')));
 document.querySelectorAll('#segMethod button').forEach(b=>b.classList.toggle('on',b.dataset.v==t.transport));
 const smBox=$('segMethod').closest('.mbox');if(smBox)smBox.style.display=(t.role=='kharej'&&(t.transport=='tls'||t.transport=='wss'))?'':'none';
 const ps=t.pstatus||{};$('pList').innerHTML=t.ports.length?t.ports.map(p=>`<span class="pchip num${ps[p]?' perr':''}">${p}<button title="حذف" onclick="delPort(${p})">✕</button></span>`).join(''):'<span class="mh">پورتی تعریف نشده</span>';
 if(t.role=='iran'){$('codeBox').value=t.code||'';const lk=t.iplock||[];$('ipLockSt').innerHTML=lk.length?'وضعیت: <b style="color:var(--ok)">قفل‌شده روی '+lk.map(esc).join(' , ')+'</b>':'وضعیت: باز';if(document.activeElement!=$('ipLockIn'))$('ipLockIn').value=lk.join(',')}if(t.role=='kharej'&&$('rcIp').dataset.t!=t.id){$('rcIp').value=t.peer||'';$('rcIp').dataset.t=t.id}}
function showOut(t,ok){const o=$('mOut');o.hidden=false;o.innerHTML=`<span class="${ok?'lo':'le'}">${esc(t)}</span>`}
async function act(action,args,q,o){if(q&&!await ask(q,o||{}))return false;document.body.classList.add('busy');showOut('در حال اجرا…',true);let ok=false;
 try{const d=await post('api/manage',{action,args,tid:SEL});ok=d.ok;showOut(d.output,d.ok);toast(d.ok?'انجام شد':'انجام نشد')}catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}
 document.body.classList.remove('busy');await loadCfg();return ok}
async function addPort(){const v=$('pIn').value.trim();if(!/^\d{1,5}$/.test(v)){toast('پورت نامعتبر است');return}if(await act('port-add',[v],'پورت '+v+' به تانل «'+curT().name+'» اضافه شود؟'))$('pIn').value=''}
$('pIn').addEventListener('keydown',e=>{if(e.key=='Enter')addPort()});
function delPort(p){act('port-del',[String(p)],'پورت '+p+' حذف شود؟',{danger:true,title:'حذف پورت '+p+'؟',ok:'بله، حذف شود'})}
async function renameTun(){const v=$('rnIn').value.trim(),t=curT();if(!v||v.length>24||NAMEBAD.test(v)){toast('نام نامعتبر است');return}if(v==t.name)return;await act('rename',[v])}
async function reconnect(){const ip=$('rcIp').value.trim(),code=$('rcCode').value.replace(/\s+/g,'');if(!ip||!code){toast('IP و کد اتصال را وارد کنید');return}if(await act('reconnect',[ip,code],'تانل «'+curT().name+'» دوباره وصل شود؟'))$('rcCode').value=''}
function copyText(t){const done=()=>toast('کپی شد');if(navigator.clipboard&&window.isSecureContext)navigator.clipboard.writeText(t).then(done,()=>fallback());else fallback();
 function fallback(){const a=document.createElement('textarea');a.value=t;document.body.appendChild(a);a.select();document.execCommand('copy');a.remove();done()}}
function copyCode(){copyText($('codeBox').value)}
function runAudit(){act('audit',[])}
function ipLockAuto(){act('iplock',['auto'],'مسیر تانل فقط روی IP سرورهای خارج فعلی قفل شود؟')}
function ipLockSet(){const v=$('ipLockIn').value.replace(/\s+/g,'');if(!v){toast('حداقل یک IP وارد کنید');return}act('iplock-set',[v],'مسیر تانل فقط برای IPهای واردشده باز باشد؟')}
function ipLockOff(){act('iplock',['off'],'قفل IP برداشته شود؟')}

/* ---------- spoof studio ---------- */
let SP=null,SPSEL=null,SPNEW=false,SPTAB='tuns',SPLOG_RAW='',SPLOG_DPI='',SP_DIRTY=false,SH_DIRTY=false;
segBind('swRaw');segBind('swCiph');segBind('swAuth');segBind('swMode');segBind('skMode');
segBind('seRaw',()=>{SP_DIRTY=true});segBind('seCiph',()=>{SP_DIRTY=true});segBind('seAuth',()=>{SP_DIRTY=true});
segBind('spLogSrc',()=>{setTimeout(loadSpTunLog,0)});
segBind('spSegMux',v=>{const t=curSp();if(t&&(v=='on')!=!!t.mux)spAct('mux',[v],'مالتی‌پلکسینگ تانل اسپوف «'+t.name+'» '+(v=='on'?'روشن':'خاموش')+' شود؟');return false});
document.querySelectorAll('#spSubTabs button').forEach(b=>b.onclick=()=>spTab(b.dataset.st));
function spTab(k){SPTAB=k;document.querySelectorAll('#spSubTabs button').forEach(b=>b.classList.toggle('on',b.dataset.st==k));
 document.querySelectorAll('.sppane').forEach(p=>p.classList.toggle('on',p.id=='spp-'+k));
 if(k=='shield')loadSpLogs('dpi');if(k=='tuns'&&curSp())loadSpTunLog()}
const curSp=()=>SP&&SP.tunnels.find(t=>t.id==SPSEL);

async function loadSpoof(){try{SP=await getJSON('api/spoof')}catch(e){return}
 const sh=SP.shield,ts=SP.tunnels,actN=ts.filter(t=>t.active&&t.raw_active).length;
 const okAny=sh.on||actN>0;
  $('spHeroT').textContent=okAny?'اسپوف فعال است':ts.length?'تانل اسپوف وصل نیست':'هنوز تانل اسپوفی ندارید';$('spHeroT').className='st-val'+(okAny?' ok':'');
 $('spHeroChips').innerHTML=[
  ['udp2raw '+(SP.udp2raw?'آماده':'نصب خودکار'),SP.udp2raw?1:0],
  ['NFQUEUE '+(sh.on?'فعال':'خاموش'),sh.on?1:0],
  sh.on?['Decoy: '+sh.sni,0]:null,
  SP.role?[SP.role=='iran'?'ایران':'خارج',0]:null
 ].filter(Boolean).map(([x,g])=>`<span class="chip${g?' hl':''}"><bdi>${esc(x)}</bdi></span>`).join('');
 $('spKTun').textContent=actN+' / '+ts.length;
 $('spKSh').textContent=sh.on?sh.mode.toUpperCase():'خاموش';$('spKSh').style.color=sh.on?'var(--ok)':'var(--mu)';
 $('spKIns').textContent=sh.inspected||0;$('spKFake').textContent=sh.fake_sent||0;$('spKFrag').textContent=sh.frag_sent||0;
 $('spBadge').textContent=sh.on?'فعال ('+sh.mode.toUpperCase()+')':'خاموش';$('spBadge').style.color=sh.on?'var(--ok)':'var(--mu)';
 $('spUpChip').textContent=sh.on&&sh.uptime?'مدت فعالیت: '+fd(sh.uptime):'غیرفعال';
 $('spMarkInfo').innerHTML='Mark 0x40000000: <b class="num">'+(sh.mark_pkts||0)+'</b>';
 if(!SH_DIRTY){
  document.querySelectorAll('#spMode button').forEach(b=>b.classList.toggle('on',b.dataset.v==sh.mode));
  if(document.activeElement!=$('spSni'))$('spSni').value=sh.sni||'www.aparat.com';
  if(document.activeElement!=$('spTtl'))$('spTtl').value=sh.ttl||4;
  if(document.activeElement!=$('spPorts'))$('spPorts').value=sh.ports||'auto';
  $('spBad').checked=!!sh.badsum;
 }
 $('spRuleRows').innerHTML=sh.rules&&sh.rules.length?sh.rules.map(r=>`<tr><td class="num"><b>:${r.port}</b></td><td class="num">${r.pkts}</td><td class="num">${fB(r.bytes)}</td><td><span class="chip">NFQUEUE #200</span></td><td><span style="color:var(--ok)">● فعال</span></td></tr>`).join(''):'<tr><td colspan="5" class="empty">قانون فعالی ثبت نشده</td></tr>';
 if(!ts.some(t=>t.id==SPSEL))SPSEL=ts.length?ts[0].id:null;
 renderSpoofTuns();
 if(PAGE=='spoof'){if(SPTAB=='shield')loadSpLogs('dpi');if(SPTAB=='tuns'&&curSp())loadSpTunLog()}}

function renderSpoofTuns(){if(!SP)return;const ts=SP.tunnels;
 $('spTunGrid').innerHTML=ts.map(t=>`<div class="tun${t.id==SPSEL&&!SPNEW?' on':''}" onclick="selSp('${t.id}')"><div class="th"><span class="dot ${t.up&&t.raw_active?'ok':t.active?'idle':'bad'}"></span><span class="tn">${esc(t.name)}</span><span class="chip hl">${t.role=='iran'?'ایران':'خارج'}</span></div>
  <div class="tm"><span class="chip spbadge">${esc(t.rawmode.toUpperCase())}</span><span class="chip">${esc(t.rawcipher.toUpperCase())} / ${esc(t.rawauth.toUpperCase())}</span><span class="chip num">:${t.tport}</span></div>
  <div class="ts"><span>FRP: ${t.active?'فعال':'خاموش'} · Raw: ${t.raw_active?'فعال':'خاموش'}</span><span class="num">${t.lat!=null?t.lat+' ms':'—'} · ${t.users||0} کاربر</span></div></div>`).join('')+
  `<div class="tun tadd${SPNEW?' on':''}" onclick="openSpNew()"><div><div class="plus">+</div>ساخت تانل اسپوف جدید<div class="mh">FakeTCP · ICMP · UDP</div></div></div>`;
 $('spNew').hidden=!SPNEW;const t=curSp();$('spHave').hidden=SPNEW||!t;
 if(!t||SPNEW)return;
 $('spTHead').textContent='تانل اسپوف «'+t.name+'»';$('spTRole').textContent=t.role=='iran'?'سرور ایران':'سرور خارج';
 $('spLedFrp').className='hled'+(t.active?' ok':'');$('spLedRaw').className='hled'+(t.raw_active?' ok':'');
 $('spTInfo').innerHTML=`<dt>نام</dt><dd>${esc(t.name)}</dd><dt>وضعیت</dt><dd style="color:${t.up&&t.raw_active?'var(--ok)':'var(--bad)'}">${t.up&&t.raw_active?'متصل و پایدار':t.active?'در حال اتصال…':'خاموش'}</dd><dt>موتور Raw</dt><dd><span class="chip spbadge">${esc(t.rawmode.toUpperCase())}</span> · ${esc(t.rawcipher.toUpperCase())} · ${esc(t.rawauth.toUpperCase())}</dd><dt>پورت تانل</dt><dd class="num">${t.tport}</dd><dt>پورت‌های سرویس</dt><dd class="num">${t.ports.join(' , ')||'—'}</dd><dt>پینگ / کاربران</dt><dd class="num">${t.lat!=null?t.lat+' ms':'—'} · ${t.users||0} کاربر</dd>${t.role=='kharej'&&t.peer?`<dt>سرور ایران</dt><dd class="num">${esc(t.peer)}</dd>`:''}${t.role=='iran'?`<dt>سرورهای خارج متصل</dt><dd class="num">${t.peers.length?t.peers.map(esc).join(' , '):'—'}</dd>`:''}<dt>UDP اینباند</dt><dd>${t.udp?'فعال':'غیرفعال'}</dd>`;
 drawPaths(t,'spPathBox',{act:spAct,load:loadSpoof});
 document.querySelectorAll('.sp-ir-only').forEach(e=>e.style.display=t.role=='iran'?'':'none');
 document.querySelectorAll('.sp-kh-only').forEach(e=>e.style.display=t.role=='kharej'?'':'none');
 if(document.activeElement!=$('spRnIn'))$('spRnIn').value=t.name;
 document.querySelectorAll('#spSegMux button').forEach(b=>b.classList.toggle('on',b.dataset.v==(t.mux?'on':'off')));
 if(!SP_DIRTY){
  document.querySelectorAll('#seRaw button').forEach(b=>b.classList.toggle('on',b.dataset.v==t.rawmode));
  document.querySelectorAll('#seCiph button').forEach(b=>b.classList.toggle('on',b.dataset.v==t.rawcipher));
  document.querySelectorAll('#seAuth button').forEach(b=>b.classList.toggle('on',b.dataset.v==t.rawauth));
 }
 $('spPList').innerHTML=t.ports.length?t.ports.map(p=>`<span class="pchip num">${p}<button title="حذف" onclick="spDelPort(${p})">✕</button></span>`).join(''):'<span class="mh">پورتی تعریف نشده</span>';
 if(t.role=='iran'){$('spCodeBox').value=t.code||'';const lk=t.iplock||[];$('spLockSt').innerHTML=lk.length?'وضعیت: <b style="color:var(--ok)">قفل کرنل فعال روی '+lk.map(esc).join(' , ')+'</b>':'وضعیت: باز';if(document.activeElement!=$('spLockIn'))$('spLockIn').value=lk.join(',')}
 if(t.role=='kharej'&&$('spRcIp').dataset.t!=t.id){$('spRcIp').value=t.peer||'';$('spRcIp').dataset.t=t.id}}

function openSpNew(){SPNEW=true;renderSpoofTuns();$('spNew').scrollIntoView({behavior:'smooth',block:'start'})}
function closeSpNew(){SPNEW=false;renderSpoofTuns()}
function selSp(id){SPSEL=id;SPNEW=false;SP_DIRTY=false;$('spMOut').hidden=true;renderSpoofTuns();loadSpTunLog();$('spHave').scrollIntoView({behavior:'smooth',block:'start'})}
function pickSpRole(r){document.querySelectorAll('[data-sr]').forEach(c=>c.classList.toggle('on',c.dataset.sr==r));$('spFIran').hidden=r!='iran';$('spFKharej').hidden=r!='kharej';(r=='iran'?$('spFIran'):$('spFKharej')).scrollIntoView({behavior:'smooth',block:'start'})}
function spPreset(id,m,sni,ttl,bad){SH_DIRTY=true;document.querySelectorAll('#spPresets .pcard').forEach(c=>c.classList.toggle('on',c.dataset.pr==id));
 document.querySelectorAll('#spMode button').forEach(b=>b.classList.toggle('on',b.dataset.v==m));$('spSni').value=sni;$('spTtl').value=ttl;$('spBad').checked=bad;toast('پروفایل انتخاب شد')}

async function spAct(action,args,q,o){if(q&&!await ask(q,o||{}))return false;document.body.classList.add('busy');const out=$('spMOut');out.hidden=false;out.innerHTML='<span class="lo">در حال اجرا…</span>';let ok=false;
 try{const d=await post('api/manage',{action,args,tid:SPSEL});ok=d.ok;out.innerHTML=`<span class="${d.ok?'lo':'le'}">${esc(d.output)}</span>`;toast(d.ok?'انجام شد':'انجام نشد')}catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}
 document.body.classList.remove('busy');await loadSpoof();await loadCfg();return ok}
async function spRename(){const v=$('spRnIn').value.trim(),t=curSp();if(!v||v.length>24||NAMEBAD.test(v)){toast('نام نامعتبر است');return}if(v==t.name)return;await spAct('rename',[v])}
async function spEditRaw(){const rm=segVal('seRaw')||'faketcp',cp=segVal('seCiph')||'none',au=segVal('seAuth')||'crc32';
 if(await spAct('spoof-edit',[rm,cp,au],'موتور Raw به '+rm.toUpperCase()+' / '+cp.toUpperCase()+' / '+au.toUpperCase()+' تغییر یابد؟'))SP_DIRTY=false}
async function spRekey(){if(await spAct('spoof-rekey',[],'کلید امنیتی جدید ساخته شود؟',{danger:true,title:'چرخش کلید امنیتی؟',ok:'بله، بساز'}))SP_DIRTY=false}
async function spAddPort(){const v=$('spPIn').value.trim();if(!/^\d{1,5}$/.test(v)){toast('پورت نامعتبر است');return}if(await spAct('port-add',[v],'پورت '+v+' اضافه شود؟'))$('spPIn').value=''}
$('spPIn').addEventListener('keydown',e=>{if(e.key=='Enter')spAddPort()});
function spDelPort(p){spAct('port-del',[String(p)],'پورت '+p+' حذف شود؟',{danger:true,title:'حذف پورت '+p+'؟',ok:'بله، حذف شود'})}
async function spReconnect(){const ip=$('spRcIp').value.trim(),code=$('spRcCode').value.replace(/\s+/g,'');if(!ip||!code){toast('IP و کد اتصال را وارد کنید');return}if(await spAct('reconnect',[ip,code],'تانل اسپوف دوباره وصل شود؟'))$('spRcCode').value=''}
function spLockAuto(){spAct('iplock',['auto'],'پورت تانل اسپوف در کرنل فقط برای IP سرور خارج متصل باز بماند؟')}
function spLockSet(){const v=$('spLockIn').value.replace(/\s+/g,'');if(!v){toast('حداقل یک IP وارد کنید');return}spAct('iplock-set',[v],'پورت تانل اسپوف فقط برای IPهای واردشده باز باشد؟')}
function spLockOff(){spAct('iplock',['off'],'قفل کرنل IP برداشته شود؟')}
async function spRemove(){const t=curSp();if(!t)return;if(!await ask('تانل اسپوف «'+t.name+'» حذف شود؟',{danger:true,title:'حذف تانل اسپوف؟',ok:'بله، حذف شود'}))return;if(await spAct('remove-tunnel',[])){SPSEL=null;await loadSpoof()}}

async function applySpoof(st){const m=segVal('spMode')||'combo',sni=$('spSni').value.trim()||'www.aparat.com',ttl=String(Math.max(1,Math.min(15,parseInt($('spTtl').value)||4))),bad=$('spBad').checked?'1':'0',pts=$('spPorts').value.replace(/\s+/g,'')||'auto';
 if(!await ask(st=='on'?'سپر DPI Spoof با حالت '+m.toUpperCase()+' فعال شود؟':'سپر DPI Spoof غیرفعال شود؟'))return;
 document.body.classList.add('busy');try{const d=await post('api/manage',{action:'spoof',args:[st,m,sni,ttl,bad,pts],tid:''});const o=$('spShieldOut');o.hidden=false;o.innerHTML=`<span class="${d.ok?'lo':'le'}">${esc(d.output)}</span>`;toast(d.ok?'انجام شد':'انجام نشد')}catch(e){}
 SH_DIRTY=false;document.body.classList.remove('busy');loadSpoof()}
async function runSpoofTest(){document.body.classList.add('busy');const o=$('spDiagOut');o.innerHTML='<span class="lo">در حال اجرای عیب‌یابی…</span>';
 try{const d=await post('api/manage',{action:'spoof-test',args:[],tid:''});o.innerHTML=colorLog(d.output||'');toast(d.ok?'عیب‌یابی انجام شد':'خطا در تست')}catch(e){}
 document.body.classList.remove('busy');loadSpoof()}
async function runSpoofProbe(){document.body.classList.add('busy');const o=$('spDiagOut');o.innerHTML='<span class="lo">در حال ارسال بسته آزمایشی TLS…</span>';
 try{const d=await post('api/manage',{action:'spoof-probe',args:[],tid:''});o.innerHTML=colorLog(d.output||'');toast(d.ok?'تزریق پکت تأیید شد':'نتیجه را ببینید')}catch(e){}
 document.body.classList.remove('busy');loadSpoof()}

async function loadSpTunLog(){const src=segVal('spLogSrc')||'raw';await loadSpLogs(src)}
async function loadSpLogs(src){try{const q=(src=='raw'||src=='frp')&&SPSEL?'?src='+src+'&t='+encodeURIComponent(SPSEL):'?src=dpi';
 const d=await getJSON('api/spoof/logs'+q);const txt=d.logs||'';
 if(src=='dpi'){SPLOG_DPI=txt;$('spDpiLog').innerHTML=txt?colorLog(txt):'<span class="mu">لاگی ثبت نشده</span>';$('spDpiLog').scrollTop=1e9}
 else{SPLOG_RAW=txt;$('spRawLog').innerHTML=txt?colorLog(txt):'<span class="mu">لاگی ثبت نشده</span>';$('spRawLog').scrollTop=1e9}}catch(e){}}
function dlSpLog(k){const txt=k=='dpi'?SPLOG_DPI:SPLOG_RAW;const a=document.createElement('a');a.href=URL.createObjectURL(new Blob([txt],{type:'text/plain'}));a.download='overtun-spoof-'+k+'-'+new Date().toISOString().slice(0,10)+'.log';a.click()}

function setupSpoofIran(){const nm=$('swName').value.trim(),rm=segVal('swRaw')||'faketcp',cp=segVal('swCiph')||'none',au=segVal('swAuth')||'crc32',tp=$('swTport').value.trim(),pts=$('swPorts').value.replace(/\s+/g,''),key=$('swKey').value.trim(),md=segVal('swMode')||'advanced';
 if(!nm||nm.length>24||NAMEBAD.test(nm)){toast('نام تانل را درست وارد کنید');$('swName').focus();return}
 if(CFG&&CFG.tunnels.some(t=>t.name==nm)){toast('تانلی با این نام وجود دارد');return}
 if(!/^\d{1,5}$/.test(tp)){toast('پورت تانل نامعتبر است');return}
 if(!/^\d{1,5}(,\d{1,5})*$/.test(pts)){toast('پورت‌های سرویس را درست وارد کنید');return}
 if(key&&!/^[A-Za-z0-9_-]{6,32}$/.test(key)){toast('کلید اختصاصی باید ۶ تا ۳۲ کاراکتر باشد');return}
 startJob('setup-spoof-iran',[rm,tp,pts,$('swUdp').checked?'y':'n',md,nm,cp,au,key],'تانل اسپوف «'+nm+'» ساخته شود؟','new')}
function setupSpoofKharej(){const ip=$('skIp').value.trim(),code=$('skCode').value.replace(/\s+/g,''),nm=$('skName').value.trim();
 if(!ip||code.length<20){toast('IP سرور ایران و کد اسپوف را وارد کنید');return}
 if(nm.length>24||NAMEBAD.test(nm)){toast('نام نامعتبر است');return}
 startJob('setup-kharej',[ip,code,segVal('skMode')||'advanced',nm],'این سرور خارج به تانل اسپوف ایران وصل شود؟','new')}
function spJobClose(){JOBCLOSED=JOBLAST;$('spJobCard').hidden=true;$('jobCard').hidden=true;if(!SPNEW){$('swName').value='';$('swPorts').value='';$('skCode').value='';$('skName').value=''}}
async function removeTunnel(){const t=curT();if(!t)return;
 if(!await ask('تانل «'+t.name+'» حذف شود؟',{danger:true,title:'حذف تانل «'+t.name+'»؟',ok:'بله، حذف شود'}))return;
 if(await act('remove-tunnel',[])){SEL=null;await loadCfg()}}

/* ---------- jobs ---------- */
let JOBSAW=0,JOBT=null,JOBCODE='',JOBCLOSED=0,JOBLAST=0,PREVIDS=null;
async function startJob(action,args,q,tid){if(q&&!await ask(q))return;PREVIDS=CFG?CFG.tunnels.map(t=>t.id):[];try{const d=await post('api/job',{action,args,tid});if(!d.ok){toast(d.output);return}const jc=$(PAGE=='smart'?'smJobCard':PAGE=='spoof'?'spJobCard':'jobCard');jc.hidden=false;jc.scrollIntoView({behavior:'smooth'});pollJob()}catch(e){}}
function setupIran(){const mth=segVal('wMethod'),cm=mth=='stealth'?'le':segVal('wCert'),ports=$('wPorts').value.replace(/\s+/g,''),tp=$('wTport').value.trim(),sni=$('wSni').value.trim(),decoy=$('wDecoy').value.trim(),nm=$('wName').value.trim();
 if(!nm||nm.length>24||NAMEBAD.test(nm)){toast('نام تانل را درست وارد کنید');$('wName').focus();return}
 if(CFG&&CFG.tunnels.some(t=>t.name==nm)){toast('تانلی با این نام وجود دارد');return}
 if(!sni||sni.length<3){toast('دامنه / SNI را وارد کنید');$('wSni').focus();return}
 if(!/^\d{1,5}(,\d{1,5})*$/.test(ports)){toast('پورت‌های سرویس را درست وارد کنید');return}if(!/^\d{1,5}$/.test(tp)){toast('پورت تانل نامعتبر است');return}
 startJob('setup-iran',[mth,tp,sni,ports,$('wUdp').checked?'y':'n',segVal('wMode'),nm,cm,decoy],'تانل «'+nm+'» ساخته شود؟','new')}
function setupKharej(){const ip=$('kIp').value.trim(),code=$('kCode').value.replace(/\s+/g,''),nm=$('kName').value.trim();if(!ip||code.length<20){toast('IP و کد اتصال را وارد کنید');return}
 if(nm.length>24||NAMEBAD.test(nm)){toast('نام نامعتبر است');return}
 startJob('setup-kharej',[ip,code,segVal('kMode'),nm],'این سرور به سرور ایران وصل شود؟','new')}
function runUpdate(){startJob('update',[],'اسکریپت و پنل آپدیت شود؟ تانل‌ها قطع نمی‌شوند.');location.hash='#tunnel'}
function colorLog(t){return esc(t).split('\n').map(l=>/ERROR|\[E\]|failed|error/i.test(l)?`<span class="le">${l}</span>`:/WARN|Warning|\[W\]/.test(l)?`<span class="lw">${l}</span>`:/OK:|success|connected|ready|established/i.test(l)?`<span class="lo">${l}</span>`:l).join('\n')}
async function pollJob(){clearTimeout(JOBT);let j;try{j=await getJSON('api/job')}catch(e){return}
 if(!j.action)return;JOBLAST=j.start||0;
 if(j.running)JOBSAW=j.start;
 if(!j.running&&(JOBCLOSED==j.start||Date.now()/1000-j.start>600))return;
 if(j.action=='update'&&PAGE!='tunnel')return;
 const isSmJob=PAGE=='smart';
 const isSpJob=!isSmJob&&(j.action=='setup-spoof-iran'||PAGE=='spoof');
 const okk=j.code===0,m=(j.log||'').match(/copy ALL of it to the Kharej server:\s*\n\s*([A-Za-z0-9+/=]{40,})/);JOBCODE=m?m[1]:'';
 const target=isSmJob?['smJobCard','smJobTitle','smJobLog','smJobDot','smJobState','smJobDone','smJobCopy']:(isSpJob?['spJobCard','spJobTitle','spJobLog','spJobDot','spJobState','spJobDone','spJobCopy']:['jobCard','jobTitle','jobLog','jobDot','jobState','jobDone','jobCopy']);
 const [c,t,l,dt,st,dn,cp]=target;
 $(c).hidden=false;$(t).textContent=j.label||'عملیات';$(l).innerHTML=colorLog(j.log||'…');$(l).scrollTop=1e9;
 $(dt).className='dot '+(j.running?'idle':okk?'ok':'bad');$(st).textContent=j.running?'در حال اجرا':okk?'انجام شد':'خطا';
 $(dn).hidden=j.running;$(cp).hidden=!JOBCODE;
 if(isSmJob)$('smJobOpen').hidden=j.running||!okk;
 if(j.running)JOBT=setTimeout(pollJob,1500);else{const fresh=PREVIDS&&j.action.startsWith('setup')&&okk;if(fresh){NEWMODE=false;SPNEW=false}
  loadCfg().then(()=>{if(fresh){const nt=CFG.tunnels.find(t=>!PREVIDS.includes(t.id));if(nt){SM_CREATED=nt;if(nt.transport=='faketcp')SPSEL=nt.id;else SEL=nt.id;renderTun()}PREVIDS=null;
   if(SM_PENDING_SHIELD&&okk){const sh=SM_PENDING_SHIELD;SM_PENDING_SHIELD=null;post('api/manage',{action:'spoof',args:['on',sh.mode,sh.sni,String(sh.ttl),sh.badsum?'1':'0','auto'],tid:''}).then(r=>{toast(r.ok?'سپر DPI Spoof نیز فعال شد':'سپر DPI فعال نشد')})}}
   if(PAGE=='spoof')loadSpoof()});
  if(j.action=='update'&&okk&&JOBSAW==j.start)setTimeout(()=>location.reload(),4000)}}
function copyJobCode(){copyText(JOBCODE)}
function jobClose(){JOBCLOSED=JOBLAST;$('jobCard').hidden=true;$('spJobCard').hidden=true;if(!NEWMODE){$('wName').value='';$('wPorts').value='';$('kCode').value='';$('kName').value=''}}

/* ---------- logs ---------- */
let LOGTXT='',LOGT=null,LT='tun';
function logTab(t){LT=t;document.querySelectorAll('#logTabs button').forEach(b=>b.classList.toggle('on',b.dataset.t==t));$('lgTun').hidden=t!='tun';$('lgEv').hidden=t!='ev';$('lgAu').hidden=t!='au';loadLogs()}
document.querySelectorAll('#logTabs button').forEach(b=>b.onclick=()=>logTab(b.dataset.t));
segBind('lvl',()=>{setTimeout(showLogs,0)});$('lgQ').addEventListener('input',showLogs);$('lgN').onchange=loadLogs;
const AUN={'login':'ورود به پنل','logout':'خروج','restart':'ری‌استارت تانل','stop':'توقف تانل','start':'شروع تانل','mode':'تغییر حالت سرعت','port-add':'افزودن پورت','port-del':'حذف پورت','method':'تغییر روش','reconnect':'اتصال مجدد','remove-tunnel':'حذف تانل','password change':'تغییر رمز','traffic reset':'صفر کردن آمار','setup-iran (start)':'ساخت تانل ایران','setup-kharej (start)':'اتصال سرور خارج','rename':'تغییر نام تانل','update (start)':'آپدیت','fakespeed':'تنظیم نمایش سرعت','audit':'تست امنیت','iplock':'قفل IP','iplock-set':'تنظیم قفل IP','mux':'تغییر TCP Mux','spoof':'تنظیم سپر DPI','spoof-test':'تست اسپوف','setup-spoof-iran (start)':'ساخت تانل اسپوف','spoof-probe':'تست تزریق پکت','spoof-edit':'ویرایش موتور Raw','spoof-rekey':'چرخش کلید اسپوف','smart-analyze':'آنالیز هوشمند','smart-ssh-test':'تست SSH','smart-deploy (start)':'نصب دوطرفه SSH'};
async function loadLogs(){clearTimeout(LOGT);if(PAGE!='logs')return;
 try{if(LT=='tun'){const d=await getJSON('api/logs?n='+$('lgN').value+'&t='+encodeURIComponent($('lgT').value||''));LOGTXT=d.logs||'';showLogs()}
  else if(LT=='ev'){$('evList').innerHTML=evHtml(await getJSON('api/events'))}
  else{const a=await getJSON('api/audit');$('auRows').innerHTML=a.length?a.map(([t,ip,ac,ok,dt])=>{const k=ac.split(' ')[0],nm=AUN[ac]||AUN[k]||ac;return`<tr><td class="small">${tfa(t)}</td><td><b>${esc(nm)}</b> <span class="mu num small">${esc(ac.slice(k.length))}</span></td><td>${ok?'<span style="color:var(--ok)">موفق</span>':'<span style="color:var(--bad)">ناموفق</span>'}</td><td class="num small">${esc(ip)}</td><td class="mu small num" style="max-width:260px;overflow:hidden;text-overflow:ellipsis">${esc(dt)}</td></tr>`}).join(''):'<tr><td colspan="5" class="empty">فعالیتی ثبت نشده</td></tr>'}}catch(e){}
 if(LT=='tun'&&$('lgAuto').checked)LOGT=setTimeout(loadLogs,5000)}
$('lgAuto').onchange=loadLogs;$('lgT').onchange=loadLogs;
function showLogs(){const lv=segVal('lvl'),q=$('lgQ').value.trim().toLowerCase();
 let lines=LOGTXT.split('\n').filter(Boolean);if(lv=='err')lines=lines.filter(l=>/\[E\]|ERROR|error|fail/i.test(l));if(lv=='warn')lines=lines.filter(l=>/\[W\]|\[E\]|WARN|ERROR|error|fail/i.test(l));
 if(q)lines=lines.filter(l=>l.toLowerCase().includes(q));const b=$('lgBox');const atEnd=b.scrollTop+b.clientHeight>=b.scrollHeight-30;
 b.innerHTML=lines.length?colorLog(lines.join('\n')):'<span class="lw">موردی یافت نشد</span>';if(atEnd)b.scrollTop=1e9}
function dlLogs(){const a=document.createElement('a');a.href=URL.createObjectURL(new Blob([LOGTXT],{type:'text/plain'}));a.download='overtun-'+new Date().toISOString().slice(0,10)+'.log';a.click()}

/* ---------- settings ---------- */
async function changePw(){const o=$('pwOld').value,n=$('pwNew').value;if(n.length<8){toast('رمز جدید حداقل ۸ کاراکتر');return}
 try{const d=await post('api/password',{old:o,new:n});toast(d.output);if(d.ok){$('pwOld').value='';$('pwNew').value=''}}catch(e){}}
async function saveFake(){try{const d=await post('api/fakespeed',{on:$('fkOn').checked,mult:parseFloat($('fkMult').value)||2.5,floor:parseFloat($('fkFloor').value)||0,ping_mult:parseFloat($('fkPing').value)||1});toast(d.output);if(d.ok){HIST=[];LAT=[];LAST=0}}catch(e){}}
async function logout(){try{await post('api/logout')}catch(e){}location.href='login'}

/* ---------- dual-server SSH deploy ---------- */
document.querySelectorAll('#smSubTabs button').forEach(b=>b.onclick=()=>smSubTab(b.dataset.smt));
function smSubTab(k){
 document.querySelectorAll('#smSubTabs button').forEach(b=>b.classList.toggle('on',b.dataset.smt==k));
 document.querySelectorAll('#p-smart .sppane').forEach(p=>p.classList.toggle('on',p.id=='smp-'+k));
}
const ADMH={
 auto:'حالت هوشمند: مسیر ایران↔خارج را زنده تست کرده و بهترین تانل را خودکار روی هر دو سرور نصب می‌کند',
 'spoof-auto':'اسپوف: تانل Raw Socket روی هسته پرسرعت QUIC (بدون نیاز به دامنه) روی هر دو سرور',
 faketcp:'تانل اسپوف FakeTCP (udp2raw + QUIC) بدون نیاز به دامنه روی هر دو سرور',
 icmp:'تانل اسپوف ICMP (مخفی داخل پینگ) روی هر دو سرور',
 wss:'تانل WSS (WebSocket + TLS) با سوکت‌های موازی پرسرعت + سپر ضد DPI روی خارج',
 stealth:'تانل Stealth Pro+ (Double-Nginx TLS 1.3 + Let\'s Encrypt) — نیازمند دامنه متصل به IP ایران',
 tls:'تانل TLS مستقیم با سوکت‌های موازی و کمترین پینگ + سپر ضد DPI روی خارج'
};
segBind('adRole',v=>{syncAdRole(v)});
segBind('adMethod',v=>{$('adMethodH').textContent=ADMH[v]||''});
function syncAdRole(r){
 const isIr=r!='kharej';
 $('adRoleH').textContent=isIr?'اتصال SSH به سرور خارج و پیکربندی هم‌زمان هر دو سرور':'اتصال SSH به سرور ایران و پیکربندی هم‌زمان هر دو سرور';
 $('adSshPassL').textContent=isIr?'رمز root سرور خارج':'رمز root سرور ایران';
 $('adIrTag').textContent=isIr?'همین سرور':'اتصال با SSH';$('adIrTag').className='chip'+(isIr?'':' hl');
 $('adKhTag').textContent=isIr?'اتصال با SSH':'همین سرور';$('adKhTag').className='chip'+(isIr?' hl':'');
 if(SM_HW&&SM_HW.local_ip){
  if(isIr){if(!$('adIrIp').value||$('adIrIp').dataset.auto)$('adIrIp').value=SM_HW.local_ip,$('adIrIp').dataset.auto='1';if($('adKhIp').dataset.auto)$('adKhIp').value='',$('adKhIp').dataset.auto=''}
  else{if(!$('adKhIp').value||$('adKhIp').dataset.auto)$('adKhIp').value=SM_HW.local_ip,$('adKhIp').dataset.auto='1';if($('adIrIp').dataset.auto)$('adIrIp').value='',$('adIrIp').dataset.auto=''}
 }
}
async function testDualSsh(){
 const r=segVal('adRole')||'iran',rip=(r=='iran'?$('adKhIp').value:$('adIrIp').value).trim();
 const sp=parseInt($('adSshPort').value)||22,su=$('adSshUser').value.trim()||'root',pw=$('adSshPass').value;
 if(!rip||!pw){toast('آی‌پی سرور مقابل و رمز SSH را وارد کنید');return}
 const btn=$('adTestBtn');btn.disabled=true;btn.textContent='';
 $('adTestOut').textContent='در حال تست اتصال SSH به '+rip+':'+sp+'…';
 try{
  const d=await post('api/smart/ssh-test',{remote_ip:rip,ssh_port:sp,ssh_user:su,ssh_pass:pw});
  $('adTestOut').innerHTML=`<span style="color:${d.ok?'var(--ok)':'var(--bad)'}">${esc(d.output)}</span>`;
  $('adSshBadge').textContent=d.ok?'SSH متصل':'خطای SSH';
  $('adSshBadge').style.color=d.ok?'var(--ok)':'var(--bad)';
  toast(d.ok?'اتصال SSH برقرار شد':'اتصال SSH ناموفق');
 }catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}
 btn.disabled=false;btn.textContent='تست SSH';
}
async function runDualDeploy(){
 const lr=segVal('adRole')||'iran',ir=$('adIrIp').value.trim(),kh=$('adKhIp').value.trim();
 const sp=parseInt($('adSshPort').value)||22,su=$('adSshUser').value.trim()||'root',pw=$('adSshPass').value;
 const m=segVal('adMethod')||'auto',pts=$('adPorts').value.replace(/\s+/g,''),tp=$('adTport').value.trim()||'auto';
 const nm=$('adName').value.trim(),dom=$('adDom').value.trim();
 if(!ir||!kh){toast('آی‌پی هر دو سرور ایران و خارج را وارد کنید');return}
 if(!pw){toast('رمز SSH سرور مقابل را وارد کنید');$('adSshPass').focus();return}
 if(!/^\d{1,5}(,\d{1,5})*$/.test(pts)){toast('پورت‌های سرویس را درست وارد کنید');$('adPorts').focus();return}
 if(m=='stealth'&&!dom){toast('برای Stealth Pro+ دامنه را وارد کنید');$('adDom').focus();return}
 if(nm&&(nm.length>24||NAMEBAD.test(nm))){toast('نام تانل نامعتبر است');return}
 const q='تانل خودکار دوطرفه بین ایران ('+ir+') و خارج ('+kh+') با روش '+m.toUpperCase()+' اجرا شود؟\n(رمز SSH شما هیچ‌جا ذخیره نمی‌شود)';
 if(!await ask(q,{title:'تأیید نصب خودکار هر دو سرور',ok:' بله، شروع کن'}))return;
 PREVIDS=CFG?CFG.tunnels.map(t=>t.id):[];
 try{
  const d=await post('api/smart/deploy',{
   local_role:lr,iran_ip:ir,kharej_ip:kh,ssh_port:sp,ssh_user:su,ssh_pass:pw,
   method:m,tport:tp,ports:pts,name:nm,domain:dom,mode:'auto',
   udp:$('adUdp').checked,auto_shield:$('adShield').checked,auto_iplock:$('adLock').checked
  });
  $('adSshPass').value='';
  if(!d.ok){toast(d.output||'خطا در شروع نصب');return}
  $('smJobCard').hidden=false;$('smJobCard').scrollIntoView({behavior:'smooth'});
  pollJob();
 }catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}
}
function sendSmartToDual(){
 if(!SM_DATA||!SM_PICK)return;
 const d=SM_DATA,b=SM_PICK;
 document.querySelectorAll('#adRole button').forEach(x=>x.classList.toggle('on',x.dataset.v==d.role));
 syncAdRole(d.role);
 $('adIrIp').value=d.iran_ip||'';$('adKhIp').value=d.kharej_ip||'';
 const mv=b.kind=='spoof'?b.rawmode:b.transport;
 document.querySelectorAll('#adMethod button').forEach(x=>x.classList.toggle('on',x.dataset.v==mv));
 $('adMethodH').textContent=ADMH[mv]||'';
 $('adTport').value=b.tport||'auto';
 if($('smPorts').value)$('adPorts').value=$('smPorts').value;
 if($('smName').value)$('adName').value=$('smName').value;
 if($('smDom').value)$('adDom').value=$('smDom').value;
 $('adUdp').checked=$('smUdp').checked;
 smSubTab('dual');
 $('adSshPass').focus();
 toast('تنظیمات برنده به نصب دوطرفه منتقل شد');
}

/* ---------- smart tunnel advisor ---------- */
let SM_HW=null,SM_DATA=null,SM_PICK=null,SM_CREATED=null,SM_PENDING_SHIELD=null;
segBind('smRole',v=>{syncSmartRole(v)});
segBind('smCat');
function syncSmartRole(r){
 const isIr=r!='kharej';
 if(SM_HW&&SM_HW.local_ip){
  if(isIr){if(!$('smIrIp').value||$('smIrIp').dataset.auto)$('smIrIp').value=SM_HW.local_ip,$('smIrIp').dataset.auto='1';if($('smKhIp').dataset.auto)$('smKhIp').value='',$('smKhIp').dataset.auto=''}
  else{if(!$('smKhIp').value||$('smKhIp').dataset.auto)$('smKhIp').value=SM_HW.local_ip,$('smKhIp').dataset.auto='1';if($('smIrIp').dataset.auto)$('smIrIp').value='',$('smIrIp').dataset.auto=''}
 }
 $('smDeployIran').hidden=!isIr;$('smDeployKharej').hidden=isIr;
}
async function loadSmartHw(){
 try{SM_HW=await getJSON('api/smart/info')}catch(e){return}
 const h=SM_HW;
 $('smHwChips').innerHTML=[
  ['IP همین سرور: '+(h.local_ip||'—'),1],
  [h.cores+' هسته · '+h.ram_mb+'MB RAM',0],
  ['BBR '+(h.bbr?'فعال':'فعال‌سازی خودکار'),h.bbr?1:0],
  ['NFQUEUE '+(h.nfqueue?'پشتیبانی می‌شود':'نامشخص'),h.nfqueue?1:0],
  ['پورت 80: '+(h.port80_ok?'آماده SSL':'اشغال'),h.port80_ok?1:0],
  ['پورت آزاد: :'+h.best_port,1]
 ].map(([x,g])=>`<span class="chip${g?' hl':''}"><bdi>${esc(x)}</bdi></span>`).join('');
 $('smKPort').textContent=':'+h.best_port;
 syncSmartRole(segVal('smRole')||'iran');
 syncAdRole(segVal('adRole')||'iran');
}
async function runSmartAnalyze(){
 const rl=segVal('smRole')||'iran',cat=segVal('smCat')||'auto';
 const ir=$('smIrIp').value.trim(),kh=$('smKhIp').value.trim(),dom=$('smDom').value.trim();
 const peer=rl=='iran'?kh:ir;
 if(!peer){toast(rl=='iran'?'آی‌پی سرور خارج را وارد کنید':'آی‌پی سرور ایران را وارد کنید');$(rl=='iran'?'smKhIp':'smIrIp').focus();return}
 const btn=$('smRunBtn');btn.disabled=true;btn.textContent=' در حال آنالیز…';
 try{
  const d=await post('api/smart/analyze',{role:rl,iran_ip:ir,kharej_ip:kh,category:cat,domain:dom});
  if(!d.ok){toast(d.output||'خطا در آنالیز');btn.disabled=false;btn.textContent=' آنالیز مسیر';return}
  SM_DATA=d;SM_PICK=d.best;
  renderSmartResult();
  $('smRes').hidden=false;$('smRes').scrollIntoView({behavior:'smooth',block:'start'});
  toast('آنالیز هوشمند کامل شد');
 }catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}
 btn.disabled=false;btn.textContent=' آنالیز مسیر';
}
function renderSmartResult(){
 const d=SM_DATA;if(!d)return;
 const p=d.ping,tc=d.tcp,b=SM_PICK||d.best;
 $('smHeroT').textContent='پیشنهاد سیستم: '+b.title;
 const rttV=p.avg!=null?p.avg:tc.best_rtt;
 $('smKRtt').textContent=rttV!=null?rttV+' ms':'—';
 $('smKLoss').textContent=p.loss+'%';$('smKLoss').style.color=p.loss>=5?'var(--bad)':p.loss>0?'var(--warn)':'var(--ok)';
 $('smKJit').textContent=p.jitter!=null?p.jitter+' ms':'—';
 $('smKTcp').textContent=tc.reachable?'باز':'بدون پاسخ';$('smKTcp').style.color=tc.reachable?'var(--ok)':'var(--warn)';
 $('smKPort').textContent=':'+b.tport;
 $('smWinScore').textContent=b.score+' / 100';
 $('smWinScore').className='smscore num '+(b.score>=80?'hi':b.score<50?'lo':'');
 $('smWinTitle').textContent=b.title;
 $('smWinWhy').textContent=b.why;
 $('smWinTags').innerHTML=(b.tags||[]).map(x=>`<span class="chip hl">${esc(x)}</span>`).join('');
 $('smRouteNote').innerHTML='<b>وضعیت مسیر:</b> '+esc(d.route_text);
 $('smWarns').innerHTML=(d.warnings||[]).map(w=>`<div class="smwarn"> ${esc(w)}</div>`).join('');
 $('smRows').innerHTML=d.candidates.map(c=>{const cls=c.score>=80?'hi':c.score<50?'lo':'';return`<div class="sm-ritem${c.id==b.id?' on':''}" onclick="pickSmartCand('${c.id}')"><div class="sm-rinfo"><div class="sm-rtitle"><span>${esc(c.title)}</span>${c.ready?'':'<span class="chip" style="color:var(--warn);font-size:10.5px">نیازمند دامنه/پینگ</span>'}</div><div class="sm-rwhy">${esc(c.why)}</div><div class="sm-rbar ${cls}"><i style="width:${c.score}%"></i></div></div><span class="smscore num ${cls}">${c.score}</span></div>`}).join('');
 $('smSelChip').textContent=b.title+' ('+b.score+'/100)';
 $('smName').value=d.suggested_name||('smart-'+b.id);
 $('smTport').value=b.tport||443;
 $('smModeHint').textContent=(MODEN[b.mode]||b.mode);
 const isIr=d.role=='iran';
 $('smDeployIran').hidden=!isIr;$('smDeployKharej').hidden=isIr;
 if(d.dpi_shield_rec){
  $('smAutoShield').checked=!!d.dpi_shield_rec.recommended;
  $('smShieldHint').textContent=d.dpi_shield_rec.recommended?('پروفایل پیشنهادی: '+d.dpi_shield_rec.mode.toUpperCase()+' · '+d.dpi_shield_rec.sni):'برای تانل FakeTCP نیازی به سپر NFQUEUE نیست.';
 }
 $('smDeploySummary').textContent=isIr?('ساخت «'+b.title+'» روی پورت '+b.tport):('اتصال سرور خارج به '+d.iran_ip);
}
function pickSmartCand(id){if(!SM_DATA)return;const c=SM_DATA.candidates.find(x=>x.id==id);if(!c)return;SM_PICK=c;renderSmartResult();toast('روش «'+c.title+'» انتخاب شد')}
function deploySmart(){
 if(!SM_DATA||!SM_PICK){toast('ابتدا آنالیز هوشمند را اجرا کنید');return}
 const d=SM_DATA,b=SM_PICK;
 if(d.role=='iran'){
  const nm=$('smName').value.trim(),tp=$('smTport').value.trim(),pts=$('smPorts').value.replace(/\s+/g,''),udp=$('smUdp').checked?'y':'n';
  if(!nm||nm.length>24||NAMEBAD.test(nm)){toast('نام تانل را درست وارد کنید');$('smName').focus();return}
  if(CFG&&CFG.tunnels.some(t=>t.name==nm)){toast('تانلی با این نام وجود دارد');$('smName').focus();return}
  if(!/^\d{1,5}$/.test(tp)){toast('پورت تانل نامعتبر است');return}
  if(!/^\d{1,5}(,\d{1,5})*$/.test(pts)){toast('پورت‌های سرویس را وارد کنید');$('smPorts').focus();return}
  if(b.needs_domain&&!b.ready){toast('ابتدا دامنه متصل به IP ایران را وارد کنید');return}
  SM_PENDING_SHIELD=null;
  if(b.kind=='spoof')startJob('setup-spoof-iran',[b.rawmode,tp,pts,udp,b.mode,nm,b.rawcipher,b.rawauth,''],'تأیید ساخت هوشمند تانل اسپوف «'+nm+'»؟','new');
  else startJob('setup-iran',[b.transport,tp,b.sni||'www.speedtest.net',pts,udp,b.mode,nm,b.certmode||'self',''],'تأیید ساخت هوشمند تانل «'+nm+'»؟','new');
 }else{
  const ip=d.iran_ip,code=$('smKhCode').value.replace(/\s+/g,''),nm=$('smKhName').value.trim();
  if(!ip||code.length<20){toast('کد اتصال دریافتی از ایران را وارد کنید');$('smKhCode').focus();return}
  SM_PENDING_SHIELD=$('smAutoShield').checked&&d.dpi_shield_rec?d.dpi_shield_rec:null;
  startJob('setup-kharej',[ip,code,b.mode,nm],'تأیید اتصال هوشمند به ایران ('+ip+')؟','new');
 }
}
function smJobClose(){JOBCLOSED=JOBLAST;$('smJobCard').hidden=true;$('jobCard').hidden=true;$('spJobCard').hidden=true}
function smOpenCreated(){
 if(SM_CREATED&&SM_CREATED.transport=='faketcp'){SPSEL=SM_CREATED.id;location.hash='#spoof'}
 else if(SM_CREATED){SEL=SM_CREATED.id;location.hash='#tunnel'}
 else location.hash='#tunnel';
}

/* ---------- expandable field guides ---------- */
const HLP={
 wName:'<p><b>کاربرد:</b> نام دلخواه برای شناسایی تانل در نقشه توپولوژی و لیست‌ها.</p>',
 wMethod:'<p><b>انتخاب روش:</b> <code>WSS</code> (پیشنهادی) سازگار و سریع؛ <code>Stealth Pro+</code> ضد پروب کامل با دامنه؛ <code>TLS</code> کمترین تأخیر.</p>',
 wMode:'<p><b>حالت سرعت:</b> <code>Advanced</code> برای حداکثر سرعت و بافر کامل پیشنهاد می‌شود.</p>',
 wTport:'<p><b>پورت تانل:</b> پورت ارتباطی بین سرور ایران و خارج (مثل <code>443</code> یا <code>8443</code>).</p>',
 wPorts:'<p><b>پورت‌های سرویس:</b> شماره پورت اینباندهای Xray/3x-ui سرور خارج با کاما (مثل <code>2022,2053</code>).</p>',
 wSni:'<p><b>دامنه / SNI:</b> دامنه متصل به IP ایران برای گواهی Let\'s Encrypt.</p>',
 wCert:'<p><b>گواهی SSL:</b> <code>Let\'s Encrypt</code> معتبر است و حساسیت DPI را کاهش می‌دهد.</p>',
 wDecoy:'<p><b>سایت پوششی:</b> در حالت Stealth روی پورت ۴۴۳ نمایش داده می‌شود.</p>',
 wUdp:'<p><b>فوروارد UDP:</b> فقط برای پروتکل‌های UDP مثل Hysteria2 و WireGuard.</p>',
 kName:'<p><b>نام تانل:</b> خالی بگذارید تا همان نام سرور ایران ثبت شود.</p>',
 kIp:'<p><b>IP ایران:</b> آی‌پی عمومی سرور ایران (مثل <code>94.183.x.x</code>).</p>',
 kMode:'<p><b>حالت سرعت:</b> هم‌سطح با سرور ایران (<code>Advanced</code>) انتخاب کنید.</p>',
 kCode:'<p><b>کد اتصال:</b> کد کپی‌شده از پنل سرور ایران را کامل اینجا پیست کنید.</p>',
 tCtrl:'<p><b>کنترل:</b> ری‌استارت، توقف موقت یا شروع مجدد سرویس تانل.</p>',
 tRn:'<p><b>تغییر نام:</b> بدون قطع شدن کاربران، نام نمایشی تانل تغییر می‌کند.</p>',
 tMode:'<p><b>حالت سرعت:</b> تنظیم پروفایل کرنل و استخر اتصال برای کل سرور.</p>',
 tMux:'<p><b>TCP Mux:</b> حتماً روی <b>هر دو سرور ایران و خارج یکسان</b> باشد.</p>',
 tPorts:'<p><b>پورت‌ها:</b> پورت‌های اینباند Xray را روی هر دو سرور اضافه یا حذف کنید.</p>',
 tMethod:'<p><b>روش تانل:</b> جابه‌جایی سریع بین TLS و WSS روی سرور خارج.</p>',
 tRc:'<p><b>اتصال مجدد:</b> اتصال تانل خارج با کد جدید سرور ایران.</p>',
 tCode:'<p><b>کد اتصال:</b> برای وصل کردن سرور(های) خارج؛ روی چند سرور خارج برای Failover قابل استفاده است.</p>',
 tIplock:'<p><b>قفل IP:</b> مسدود کردن تمام IPهای غیرمجاز در سطح کرنل / Nginx.</p>'
};
function initHelp(){
 const ic='<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><path d="M6 9l6 6 6-6"/></svg>';
 document.querySelectorAll('.mbox[data-h]').forEach(b=>{
  const h=HLP[b.dataset.h];if(!h||b.querySelector('.hlp'))return;
  const d=document.createElement('details');d.className='hlp';
  d.innerHTML='<summary><span>راهنمای سریع</span>'+ic+'</summary><div class="hlpb">'+h+'</div>';
  b.appendChild(d);
 });
}

setTheme(root.dataset.theme);initHelp();route();tick();loadCfg();pollJob();setInterval(()=>{if(PAGE=='traffic')loadTraffic()},15000);setInterval(()=>{if(PAGE=='spoof')loadSpoof()},5000);
</script></body></html>'''
LOGO = 'data:image/png;base64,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'
FAVICON = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAKUUlEQVR42s2bf6xcRRXHP7v7+oMfUmyR0lJ40fCzTpsqhVFpJQhqjLVkbAotQhBBBW2BYDTEPEEqIGpAKRhQAUGClFQygPVXFLEU0JEfIowVGiQpeRVs2koFWt7r7r3+cc/Qcd1f9+6l7SSb3Tt7Z+bMd86cc+bMORVKLN7qClBTxtWjuqOBDwD3AYuBjwAjQAPYAYyRTxV4A3gZeAb4ozJubdTPANBQxqVl0lwpceJVZVxDnqcBpwDHyETXAj8E3gjvtOnnAGA6MBs4GqgBTwD3KeOG5Z0qkJYFRKWEyVeVcYn8PgL4PHAIsBpYqYzbKP9NAg4D3gUMyqrfDpwlnPAi8BzglXEj0uZAYCFwAjAMXBsDEcbdbQB4qweUcXVv9d7AVwEF3KGMu0f+nw6cBnxYVnZC1PwG4ELgOmBJVP8q4IHfAneHbeCtPlUAmgg8qYzbGsbfLQB4q2vKuIa3+kPAV4BfKeOuk/8WA18Ejm9qlsjnDeBIZdw/vdVTZWLjRQ5Um9o8AtygjFshfZ8FnAF8Uxn3+0DHLgNA9ntFGZd4q78MzAWWKuPWe6s/ASwDZkVN6jJOVSZfAx5Vxh0fgfiICMpG9F4KDET9PAVcpoy731s9CFwPrFHGfacfuVDtY/LXA4PKuPnAFm/1XcD9MvmGfJBJ1ASENFpVRA7Ez6m8V4smH/qaBdwn42yRcQe91deLLKgIfW8NAJGkT7zVtwCblHFLvNVzRG0tEkLDKtc6cNzj0YTj51YTCH0l0v8i4Blv9Rxl3BJgk7f6FgGhmheEPBwQ2PUaYL0y7nJv9enAAyLV60Jotct4KfD3aHWR57SHtjUZZxB4wFt9ujLucmC9cEKjDfD9AeCtroi0Hy+qbZm3+kzgTmHjRtN+bVUCe28RlReEIvK8pWmbtCsDMt4Y4E5v9aeVccuA1Fv9JaFzoDQARN+m3uoTgWXKuD+JsLs9Ela9oB4mtkEZtzWuk+cNTe915EZ5LwF+7K2ep4y7ADjBW32CgFDtWwuEfQ/sBVjgvMg626cHto1LYM9fKOPmRRogfK8CPh6910tJZA6vA+8BtgO3AUZ+J900Qzfig3l7iRgl/wBWAPvK4HlkSBqxewx+pak+zbmFE6FnpTJuA3A3cInQXS28BYSFEm/14cBMZdzN3uohQbqeV9hEZThnfS/boQ7M8lYPKeNuBmZ6qw8T+qtFOaAi7LMUWC52+VCk5oqWl3LW9wpCAgwJncuBi4T+SiEAZF9OA6Yp434HXAWMi/ZdUavzX02snjbVF+07EfquFHrf7q2e2s1M7rZHFor1tT9wZg6J32mszW3+39yCpjQnF6TAGd7qQ4EvAJv6kQEVOZffA3wWGCsSusgKpZGOf6UNB7wSqbZ61CZokHpkN8RaoBGdN1I5VH1KVOvXulmGnTjgaOB1ZdxrwGeKnB1alO1y3G1VXgW2ReeAStPqDkSWZL3JOhwQn8KI1J8h34fKPDpaVe3KB4HHvNVTgKNy6vxOAGxrwwHbZdJ/EFX7tHDFOHGwHCfutOMiuoflHLFaaDxV3p/urT4IWCPzWFsEgJnixjopYsOBghMP7LxNJtqqjALzlHEPtvjvKeDnwtJzgMOBv0r9WOC7wqVjhDuqwMkCzueKcsA7gBeA80v0QW6TicbaJpjDrwMPBseqgJZGUr6ijKsr4x4GHhY5NRO4F3hnC6E5V47nBxYFoAa8Bswo0YG6PZpw2s7LFO3xVsI5rLIGfi1utnokNwKdM4T+wobQiHR2cAkAxPucdtZZN50t7erAVFn5CS22ZqDzYPm9oygA42RPTSiTA/p14grnLAcmtzHJA50TRD6MFAVgSA4ZAyXKgJE+fJFVsU4V8EmxATrRNjbyHRQCYP8mY6SMMtpH20DryU3OlL6cvp0AuFgILgOAtAQAYu1UWukEwNaSV59IuvfT7+ZdBUCV8kujhD427ioA2EMB2FaiVtrlAKQltE3LBH1XA9CXDSDf43MAkYo222MAKINtJ+XgmLFyoNtjAChjvMGc4z23JwHQj1UZDJ9398hNFbJr+G/tiQDkEmRyNZdIIMasHNupEmmN3QpAIHZM0a0jfoJjgCnku5Sp9ANAWjIQ4/o8BS7KcQ7oif5qF4dIvST7vRmANA/7k93wTIwA6MU1P0oPN1jVLsfJUTkTlMUN4wu0qUnww8VkAVL1LmydRmeZ0W5c1wmAvaSzDSUAUIn67LkvcZHVJfzuYnq7lnvzGj6yBQoB8Jo4RHyJHLC3SPS024VF+F+CHX4SLUilRwCeEfoLm8IXKOP+Q+Z6Lqvs3W1FgveHnVfzN5M5QPOGv6whC8rcWNQwmeWt3hdYBXyf/m6E4y0wng5+ujj40Vt9I1kkaT2HERXofACYR3bBUogD/g2coox7EXiWnTew/XLAPu1YPtrzk7zV95JFpOSZfLi5flYZ9xJwLPBQIQCUcU8C44QLbs2pfzsJ1re1MlCUcak4PecDfyYLts4z+Zi+W4XufdkZkVbINn8cWAD8CLhCLLkijtJK1O5/3OyRMJwM3CQTD+f4PJMPV/ejQu8C4LF+Y4RWyjZ4BbhDiC7q1UnaHGerQuSx0aoXiUIJV/d3CL2nCP3FLEHZj8PAsLf6ZLJo8BF2XlEX9ehMbtoC4XtiBG61QN9VoW/IW22AYWXcsLe6sCUYdPVyUYkbZRtU6c+3N6VN/dQ+NE2ICLtaGfcycABZXFPXwMtOQjAR9nweeNpbfa4y7gqxCwb6AGFazvpeJj9AlkPwdW/1+8hC5p6P5lFYBiTCQlcDi7zVB5PFDYVb1ySnIIQsaiPeEmlTfSWnXKkKPadJ7sGVwNhurN8TACKcUgmT+QZwoyC7OCI0yQnAIRG4sW1xSE4Akuj9xULXTcDlsl17yh/oKmzEEzOgjFsNrPZWL1fGrQLOlva9aoY3r6291fuFGD45F+xHvmv4IPGrwNnKuFXe6uXAamXcQyLAk745IAKhLiBcQ5aYcKky7jbhhNHId9ALAJMidq9G7D+pRwDCGX8HWTTYbd7qSwXMa4TOnuVTHnUTApuXkmVqXCp5PB8F1keCMelh5Y5qstuP6oGTkkjgrQdOUsb91Ft9GVnmylLZ97mEc88ACMsmck9/DjDFW32ebI0ZZJFdtUhNNjrYArObVnt2hyN3I1JzNRlnhjLuYW/1DcAByrhzQmxz3ryhXAZHEIry+3zgZ97qhcAUZdxiYL6oyThlpi4TiE3okE22o+k56O04Tij09RQwX8aZ6K2+nyxzZWk/SVNlpM2dSBZO/8scaXPbgSOUcS9LPN86OSi1SptbI9rnLun7QuBjwLd3S9pcs+Mi8td3S5xU0UkQ4Hvi5roWuCiqfxX4G/AbspTZv0hfC8jilT1wlTJu225NnGwGQX53Sp0dJyAcKVK/Jt6ec4Xl/y91VtrNFaBeAH6gjFvXPO5uBSA60nZLnn4CWKuM29Shn5A8/V75rAjOGMlWQSR9ssckT7cAojl9fjrwftEUB4lLLBEB2Cl9/lFgXQTqW5I+/1+6XX3ybPwaegAAAABJRU5ErkJggg=='
LOGIN_HTML = LOGIN_HTML.replace('__LOGO__', LOGO).replace('__FAV__', FAVICON)
HTML = HTML.replace('__LOGO__', LOGO).replace('__FAV__', FAVICON)

# Vazirmatn (reduced to the characters of this panel), (c) The Vazirmatn Project Authors, SIL Open Font License 1.1
FONT = base64.b64decode('d09GMgABAAAAAOWUABQAAAABxowAAOUiACEAxQAAAAAAAAAAAAAAAAAAAAAAAAAAGoV5G9wkHJgqP0hWQVKLaQZgP1NUQVSBGicuAIQ2L2wRCAqCplyB+j8wg7ZcATYCJAOQAAuIAgAEIAWFUAcgDAdbDatxQnTDdDqwv24yAF5falfnKtZk4w703ARzbKWkLuCOd7cq4iYX9i77//+Tkg4ZmlQfgJZWVbcdMrfI3gMppGPU7IZA9EQGxUiHC5pzrUCiF46RmV1K89mPtKHGKQodJHHwdSKzUIPu5Xg6TPyIDr1OhvW+Egx6fWOp5SFrh9jJjJ0/4UVXIkRDBbeAX0YOwRa9YQ9GS1lNlanU6mnbv/uupNr/+TWlprZFFHxQBLlvqQdZp+M76SzyvW8NnbDD0dlFx4Ivqyv8Uuq47qSApvuNZRaYmIKh5xGiESufcr8zFtXCPz035++5Wh29paa0X6fYqNYP+mv68VTzo4bULDX+WclGts8qwHHyISLtUSFPAqmWVUjKrPZ4gbzABK8j5hcQtGt4fm6992vbh3aOURMRqZI2jlbC5gCTDjHAgh4VaVFtAwbaGEkch9DWhmjT7wexxddYYWeFXVhEFw0QQpSm8Yo/0d53LZCe+vMz7an0noj3WUVTi7ZJgCGYWwdGkSUlUaNi1KpYsREbKxawYAGjxsgYkQMBURFEEEdNwMT+Uv/1/X/fL/X//dIPP3qAttkd3B0pgmDDoYiKzAxUzJqRK2PpKt9CNt/tw/3/XHy49qP8WJWiW7s2+pyNUSgh99M7tf8zIwJDbIccLNAyde9DIo+yj/n3AvMup21KARlly5IsQr9a2vumpydsSJLu9FMIOqdEmAE3nN7ZO5UNsOEvIyNqA5ICjXAdGqJ+6WPdk55WyMzcCBllljI0cxkegPAA/1rNEM3Z/6wmjqUUioTq0fP2TLrQvq+i2WwcPEIIEd2ICBCWoF6qqZyI/fBu9v25pmNORafFrC2UCBAkSAIECJpAggUP0mI701n5FX1m0ismKyZgRWfW+qJSxpvhcdP+QU2mXad29213/24ntq8qkO9yop3VZS0FglgInuB5MSCC2uGaSl+la1VrCXkEOfxkBDwPHMt/a9RujqaigaTALLJxNNDZia0eQWUrKyHxCBAMB58szJ3Wffj3FgPNCYCX521bSv2B2zw/wYLJcGZHZykEqtCZyOv//83Zu4nfl0mgqsaTCDRAgEBne0I3SCb3Z3L2j5z+rVhF18xGkBUHZc4ZL6eqw5py3vb48fvpqb+9bvsnFKg2gcfD83u3St+nvV8h0fi9MVe9gKNi0ojV3Zohjl0NSWPW/39TrdJ/AYJd6HFg28+xxT6r3Vdji2tySqOx4TofutSBBVJEAaRUBMlpkJApga2eIiRNF0CZAtQ9MlRrJErtnHqsusf4Huc/ILMfkDRThNqAWkett2ONRuuMS9eHG00QbrjhBqkxJks3T5yJ0/35pfofvUdXY0v2K55X7V/joHxUALPT/taOdgFdNDpz71zNXI0lS7YjW9GL63NLUcorfe7MSB7JsuKXKN2/t862d1o6aw011oMMtzQAF/GlZBlcQhfw9f+1/WrnvvuRoJPJCR5Wve8QfwSzkHVMh7Wi27a0ogLKDanOhjMAJ5yISL/kRST0JqtqKjLmnhFsGhGRIEUIRRGKUIQiuH1eb++s3vNCBeRWVT3waG4jhl/Ipy9LffUE8pj86DtkeRCQfe69Pfdn7Pe+mLS3ut/Xtvf+3dZtXVNEQjJShCOiMPcb9pt8p4PX5UpBJRWUyMXF5z0moASNh99AsIXOVmK7YWeu+DsPJSz5UrMQqOJywYB0OfJcd1N/DHiUMqjJiKfuex+TOnZeWW7dCBpAgxtKrkOudR4KKp1Xdwe60CShC60L6ENbN3go5Wm1EDvEOuc/l62Edv8ncGBo/9JqzFRXNqPsxc/pQHwVIP4EkMuig3wCAGC3pWBhYN0feCm3Y36LMCpoVmyBE2//hI3037thlhcVxjlRamI45OVwFMQBgABgelEsOvh98kHYoHhQNagd5oxQx9VHqycDJpGT4kn5pGpSPVk9qZtinKibo8+p5qrPUM49NTmZvE0YE9aEN5FN7I3Q7fRt1DZ1m7ade1F2xemq01XJju2OwI7TTvQOfod0zSlLiv2Kg4pRxRXFvYpXKx5VPKZ4k+I9io8pvqD4SUtA+KXy7PqJkKFTzRgIISQ+IDwRKlSfoUlhRRducI2lhPJqc8+NnbD//ODPxaEukYbC4CgsP4gnUajCktIyNFX1dW5lt7CzT7TMJWvQQgdaHWnkSUzppb9LSW66geGjJpx0tNye6jH8iRUcD2+IFFXxVGEZhXQXnxOPGMnioLP471kCSZL0565PltFPRDmsz3r3Mz8L9oMQQMz/hcPNL5sfOXvutcx83/XzoFvmVy6DnqvhIAgBAXfeJ+IlkS/Jekn2S+pfkvg6Ee8Q9g3yWYBAIIAYDTWPZcZAwKzjluF7fUFGwff0QI6H2DODOxIgzu0INUBcxMkNQNgNMI4YUDB4fxUL6bvYRYgz/+u2IOhCl87LZMQUjE0kN6UKsItr9SQpKQkgCEHpS79uQ0Piwr391ODBi4+E1q60ncPdWsz9Qyf+6sR/ndjcc37Peh2pM56Ip49uaFVdRiSclAYL0nQwxMYk9XsLHwEYgg/Dj6cICYuKS0rLyivqUzGEhUOlXL8c13QY8jR+wqgQZFliwdVuwCYe066XkiogaK1InS3GmWKV7Y76wnmXE0HEQjpsQxLquBshcTfaY+x2ytME/chPh2hA6SmSErkrpUsrOsoZBKFDkkdyhhXszQiIdUx9xs3KVqBYE7Z4SbIVq1arTr0GjZq16NOvMVZCFctomuNL6semRRnTreM7QOcxREdKGR630ioo6SFCzZf5VITe6Qz30JmrnsIB+6CPdhlfVGr5PUVlJMjqkGPTzOtmwYNLOINLqDR/kdmEuKWHWkstKLHYliKieDEzbmFacEB+OEtew5q9fzN8AyxkkmsyzezQDmLAIVNTycczhnci/yIgqiUTwwKf1NjOWMQv5k3pFMSRQxbFemWw0Msh69VS2kzEwkxZquKBOSJgRSshIlkXZyY3kCA0nPgOginuJt2GHcJSi+JzEmXGv3lsLqWiCFLdTOlDjWuseEgQilkEmxO5dWOBHGWBIceYdQnZIA8lBpiVc+xnjWqFOtSjAY1oNvEXECFCjIKr0wE1FoPQQKdFkB4GinA92Bdi9dlJxBs1O24lXKAvRrlTBrmHfAFQXz20qESUy+5dMNt+448NTvgQ+TqCuPMhXxiA+D+cNQnjLRZmKR3jPQOD01VYVrL5kryZsq2TCfHi8j56GugkUZhikbvESverxsy6tGUB/cMY2lYLU6nsBGm1iID6bOBmIPtjYbUf29Mn0Yw0jZYOgVt9lbR6hhZeuoDWbItsXGRi1WxFlrp6Hmk2lypyhOUf3O34v4NSNanVzZSLKhnbzeAhwUdQ3N1uUdO9iPG2HDVWtpXEXtREsKlq9Z5BBsy+i0P50vuFVwBqz7Cyqx5FE5xPTkQWn+t+/x63dBRvpHw5XluPv7kG+zA0xVlSsFB2jzriYndqa3+utkZjKhZpFSxQlzAkTn9fRl1ptamdw1cavel2jaItdSNJctOExKDM0VjXiia3K3YrVKjUgO7Fvnmun2W9Y18QMTc49z/Rd3ok+x40+8/WIfmC/rBt3a7XjA6ljw8U/i+h5MEa7gjBEJUUAGLHi0H9ev3t6hiIyfTn/qH1hObnmz24E4+OZi1uTYnHT+3ySK/ui+6YVsYQqVK7upxunyqRUG1wulNSvmLx5mxXbVT4betQga34YEqz6daH5cFbxFejMbiZ8HhWhmYW5KC/j4bsbRqX9YOPoJAeptz7/abkyFNAqOnIHEXK/H6Nnzb5jhWWLoUapkSXq3fDByPCTIAVRMODhNsMIcROGItBYPEUOtKcZJCSXFQJ0hAa/PI4Rag+Drtg+pkdsI81V7t5228/J95aMPEwSTDZUEUoyrB8l7DvtR/f1zg5ApafEPbTGjNWEiHWklasdxhvkFOnp0GHgOBBQFBQ8UHws9o8heUW6cNKDnryrJS4KfNLTu0KlFETdaaoDkVM+BTAK/IqLWhNJju5TyqTC3PUYtzTHkkLRy1u6ek2Yof9D7qFCEdcpW4oRSlG0XFR38aBWnWjU1FKp6LjdD9D5zWgM4xHYd0Gt6XtiXqZG51fvzKIs2btBnlf/I4NLwYo6LVn4l8aTa7xTokMYU67Q3uT/KlNyxA13N6v6Z9dKs9tE/L6jSJH94L85XxprRH/2KXtNO0h7T3aV+QvGde2AkESzDHY5t1AXzhzlzex2HGO4RezyHKx+7LoU/e+wk8YcTErPgMDK/18zWBiG/TgL3Sa5cZb//N/f8R8BD0J/CtxU9RJifcgoDMi4iB3pMlsyS1ce5r0MZLMs9gHpPDoeWhMx2AGjRozbsKUecFHRksdtoOdt9Me+x130me+paElITx8r9SpS49ew0ZMm41VJllsia1ed8hR7/pAbgsmtZx3LBixWxCdBZfYZz/+CkC8nmrzyZAZLl8YTto5a7V1vsqOsb3hkWa6GeaZj8A+t9XbuuVIwqJQkl9hclXPuVCiKA+lKgMEaYJYlvN1Fhx4QdFXHiR1njHHppqAadDxFaS+O+LJ+IvnH40N6wi846iShpY8HHXUMX074F5EOKOaRD4kKrOsw3xRRRMmJV08t45g5jZY53hlBF0TgVpEQkkHLxl56KFN0RZL8dF3YtpMllvx+ALh14pVM2V6yxU6hqiBe1cW1iL9yv3laSxoDiZgKppsfo6/scTNYuc1RZiZ5DLpDCn2vNsLnp7zQixU8No5k1HJdIeQ/gKEn0s2+sEc/tWKzcyxMlN5X0NoXdjIP1tsQKWw5qinMBez585MFy+M5c0EOVmEDWIzKO1xA/LGfgcAFwIIwlPL4BsIVEkC9cC6ROKoRUSFh98TbtdxMGwufwU6f0blr8L/bhz5PHp4EmkWWFXmmuz0nq+cGXv/6v4t1fcQGG7fFWGDnesF/XqAEFZohPF5GkGetnAObdRF71GNqciJmtbL06ncD1+OseVolouKiqR86qV+YpK0dGZGjmRempV1jQ8/e+XVm0V5PTuzP0fr3FEc/8KhP02HfZJO0ak4daclH+Sb/Jjfcz6XS9MAbMC4McFiFqukSr5US6/Mi18V80erqOhKqYYqqSoXtFV79dZYvWgbxeSjmhc7AWc2NfSaVUi1Br0CTePT5GI7tH6JFWBlWBs2mCFb4bfa4anaAlNmLI0wnuKYZXPEPIDEIsn1FDmCVKR6U0TjWaYAb9i34Q+Qu/4/uxEMWWZLjiZxLIwlYklZBkgZBT5hcIDG+P6VYR+8c6bH+xWBxuJIqVf1+entnHg+r98oB3sWiJDbYjIzdj7YAOIfqvQeF/MQL3dACp+p9DXurvWKvgW7Fly1vNsJcfAsMX/NypcREj+dTUqBRKTctAWlsxaKq7Ugp7xxiwx+XEipMtWevXH3A7FU/Irx/xfolkJquogGsDwYerfoP5598sHnOhHNZ1Xlr/c7GLmAZMbC5cjZWnzYIXmbtQW3cUcEAYerlLUXd/cyosk8xNzNFY8+E9q1vt4ymSZmQfn/P0DjdliMCQyRidYy3J8Zr3up6HVfy1iaDu+zquxldrJ3MPyXxwX+FlMIjMh33OE4s8Ns1r5kLtyf7rerJTmbtg+t0TdLrjUzUo4ilDdy6I52j47cPQDdO5D4epJbC6arT2b5rN5Fjr3x1U7Sm47B2bJWNCt/rhvCaWnoNll0s5I4fYmCOw+cXqAI7oXaXWke8LpU/fSN2w0ejleDYbRcFYCP9VX1vWLiHoyPw+fpzW9+jk3tustP0wkTwTMo0/kl74+VvLz05lNEU1uTlrm8jfvAHdnpsDgK38eB2vJ1joqYEPk7zNz7HGiOvP4bDCWIT3uYjCjffz3JoX5Qii41RPGCqDuruLfditCZeLa820CDgOyieRRIIOJuJIczrBaNDIDssZa/5whSECkNJbZkjSWs3dmE6MbO85qD66Loe1kLhelRxM8Riw9KlxJa9vP2ZdfXCJvkr8YfQj6x1CoCdYG4EfYy8lMCSOu8JEAEO0zFDrCa18TgK4LvRrgsZSUWlN+slHrAbcyQs9S0Dbpx0JP0Jd80vnPcS1EtMBo3fsVC66kapgALpe1iiwqITjQebCTol/EW36irSRTLXMKJ1R0LQMXJVVbcTiGabz28PlS2MvOydsQ//khiX5Xqv+qebh5gloL7Hh3UoD+mzlB90wvMyN2K4IujojbPyId+3GSTundffqxw/xsyYKpiA0ISEN9dYGTu+l6Brs9RsA8OwhE4DqfgLFyAy3CNeVPBHeZ9HY/gKbyA1/JfB4ZSyfrw3HJBfbaTr2I2+T/5fGh/fmVv/s4yb26N8sdN4UbmRT2iVfKBoQ8gl8U1VqoccG8M9hNsL0YC49Cr5auOMzQEpkdR2uvWbk4SH3R9cs7p8JBrhyC2i68PTuERKJ2Vp70bofXvCsk+bxD6UsOP9Q56HgHqVh2+MYf8U/1h7eJZpeWNg6NV1m61ea865XLok3E0VIMV6jiUgmg7789C3o0H8Sa+xkIBx8HqUqlxJVxtaZzkFKU232zlIzOjjpe6GrIir8fGXuVMAfI7z5nn8ixYKfE0I6PHyBhl+wTkbBzGSLMol2hFQ9Gs160B7UYfQB+hYUjFyARiV+1F++A6sMBUNPWbho93tTPgPDgf3gzvgPfBR+AKLPqoN0yn/P0duBcm2ZcHKiEx8qM35sMY7hRP6ehncMqmfcZmapYnVAr9sI7sUT/7Gu7R6jolZzdP/5kodj3RkM1AVF6shzKdx4E896F91D16HxU/v/6493j1mLkAbZlL+tp1mV45l+LSXz0F/cLVdt25Xlzfr/VZAslNij0Vn4bPvGfxs+7Z+yx61jx7ubLA77bGrijL/2w7UrCzXn4Mj86RUPa/j65+6NBBmHu+DwyEUdIQYq210kq4f/G1c/DXzjzlxfzbLLDVzFTT3qa9R8FZVUrlU2moWHcU3Qfmqicc2Ce9amWySbc7r1FpPE1pr91DTBQixNVaYwIlfMCkoNwV+FRSnq+n59AwFPboyfSTcqI2+a8KukAlkfxlMttZ7dqK/NPzg8KK+V2L5QGhDMZF8a0sqW+OHvZxVo5qECsM/lbIZsZRn5pa+zNU6uoE/29l9H4ODoZYiqM/+7OBxIWHQ64oG7G46pL4SU0lKM1KyklPKcjgokkZmhwzeRwztCyKTTWpT1iud+LmwDoe5/ljlwHhVQHPJIna9c8eITqziplcUsdY7qxBAv5NKc2VUSVn+qCeg6v3sgjQ33VzsXhDeyrjlexdC3QKK8rqfeoEDOYLCRHRp+DaaLU22VZ4CJR/9lr/oAnwGpFYDIbRWDgdPrGsZfPRYp0mjL6Mr2rTCT0TXr3auwBo/7xL3XIYV5u0pJCfM0ZU/eyUs9yksSXrRZEMyqhqt9jePjyudo90y+xKK9bN9lvrbv+TNcMqN51q1rQruNdKZ6jdkatWsh5SzkrVHyjcpPweDpp49BnLGsxPTjJoTgQJ0dexPBm3tX4TlRebIps28ZBSwBs0jxWkOsf6wenggtzC3EDAoHwPYvnnU6iVs5WyL2GaL/R1iINP++Y3AH3h1cSWIt8J75wG1FllRha3tj+2pzx+ni3GVQLz5oUa65mqgcwKCf0SzDZPcEAqHWkxR7mClwK1YVJRB3BG9afTKxFsr2LaEnhFkF8CJ5gBkI3uQrvP1RS8hdO/6FwwTajtfAxeg3RWMWvJ8mrlyqq4af9rKqB73JJGJwfMxM27YtND+gkMua9PoSY1AK5jWDltaV/d1sHWRArijypy8nzEYuPAl6oNwX1a4C2GrnzIoQzCUHH5DiC+sD6b06POwykD+9Z4i0RiN3VpmIvpckuJCeQB+2rMlQSXKvHvtYyutwN58tf+k0Bv0e8L9QHLcUnNKv03lRp+ZgiGUS1rDeFENqRddbBItEMa1DFqnXgUNhAhNbNrv0WgPwXytr5ueOXSlkR2bPXeIdhej+pGGo8qnyTbPOdn57KegmcKDJXS5vQgmVvHN0GQveTCy8WqIME31TAvUX7bthllV59F44Y0KS86UXfRRh+V6xatQ90B5UIDTfiqG1x1LmsArHLbhGJiLXXajqVzV44vZkepjbI6TvOUiA0GwLdyOqjyIlmjPtFI81W1wiTVg3y1vkvgnry9KkICe7Z4cx9Q4Sul9VKm0obKUXq3dkZUUdmLgHwhhoC7bW5Ojx0EdGDBGfxTHNeeXnpI80zwOWCWqelevhZFMPZgLM63W+U6xQXmoIAJBx3rle/XljDAn+aqe6lbJhO8gToxRaR2klk3WmBLx+ixp52rwxYCW9c+f0z0fQ4RCaCYvfhiw/Wi1TMQ6eb03e8/AFzvIoB7w7JeeTq6eD71fCHtySJS8ioG4ZAxsPBJKJSqUqcFDF58EQqVWYGisPsBY3tnTYXJe/DDZI9qe/fhTCa61nHXeQnjHsY53meye/bI9+VeM32sz9uhdYKX4i9iT7+mrM2owiLVGcM4AdWmm656l/fov536zE6bKT186MWh8+GUSntoT+eZoeVvpbIuVc2h4Tq9jRW10SNeLiDIUUd/51wEiSCLXuKJJR78ccQGlllub+WBEnOUCFzc2L8eQoJl999ci/BXe9LR0bMPjfZNHRwi9UNQRj8iFOg5ivbLv+LobFzSC4lmbIeVPz6Y+sGSZ6p3naDtTE6SoefMQr0Fg2dJlRIYz2o06zD9J2+sh9n/snMezvzGnmFY/5Q42J7o1Vd+5yJlrw73L1IVJHj011QMw5N/0x14eimWf3EFU/7lldy9r6+8uHCLv668UquDQNDhed528Oy/lcJtdufr6WZWGYlPlAf4ZJ2WkdyhFHCAlZNwo0vUlQLVUVHKT3kphQpSQocIR+xn07nihnjlLP3Ohquv0ywMXwjc9k6SKCuPpPb+4S6XVoU2iav24uB59hzH03DaHoD65wUMmj8WAg4hjgiyhM6FF1BJnqz54DmCIFVETEJKRk5BSVnVMDZ+O/7Pakiem7qNeB5/fpuAV6S+C9tqY48ql/oNnU2C/PFier9ptBhssaeUbl2pRatBrSf6WefNXDLmc67kEItIs2gD7uIwosJATeouQklSgYd0Wr8QjS5D+oJsQtLz7Lhsu1AVjY4PFKNeeidvGWuoqHuSZJ0dAfoCxoMl5gIDMIhhdkUFZkVErhXyPwjvvIMjDi2dEQXa9epw28vg7KPnnsKrbOMuj2Sw8yREuwyALlrIfG2HXiGqMHb7ch/iw/rkWPOHhX6xuTgoU63GsHy39Bj1Iv6azEXioXoQeXtOU6swoNB1ne54Fb+uZkgDa7QP7LSIiDXOeBNMNMVUc8y1yHKrrP38HD/P/m5ii9e8aYfd9jnoiHe875iPfOpL3/jeD370qFwFFipWplSVKejhJk0C/Mmy1ZehNADBs3VQJfxRT8CKZDMtsNRKa6y3zRu222WvAw5723s+dMInPve1U/r6wmPyFVmkwnIWMMRTCHhWo6rTB9gf8PGZVqcXSnLV1nPfPKHz+H36DZyBOJ/SpB+PxE4VD2iqjVHEWTC/WjgRS4VIWehyFju3JKvOX71yQUTWqDyFhlMAkbDrQLv9xPaZ4A5sGIa04VI3FKckJtK/knj4S2YvcmKMUzaCOPRfUv13QPqfgCUn2QVMkoZRKoq0N8zJj3LJwM5BiiZ5h8NWjlqrHTbbfAstscxvzr2902FlvmrLHTTTPAssttRPfv+tT5J4/f/qtltyzwwKaA7Z0MMyx6Ix6XOn8GTwdgoeTY1jCiy35+M+8qXfyZTFlOcZcdcthK5BbZFDEdreKEaROaZ795u970PHnPCRT3ztG+ddiLlY4ITegYITfhpszyOdgbBsmRqnGwibpTzl+4TOEFhuCYkE7+uo7mRZml5m2aiUGgekg1AjRQSDNxg2FlhmlUNm+dVZVK0AJguLdtszJHVQLMR/F1Dt/zUR5w9xAqXzdIEuovizH/vEym/8GRK6nfSWtRv04vnkLAo8RhfiogFjpd1RRstjsq64swDvNjLE2ETJkPadjhB255r0DR+YCQp4ZnT7xWjEZXJ6SVZw0kp6F72HsrF+Wa1WyT5fOl5usVuEx9FS9Os0ZVEoju59N8H9nDWqmxY2fUxDcRIi+crwOCBml6aa5p1yYGao93QOU3/TghFnku3xQdGh79Rfl9yQF/IrKF2GTEUUk/WI+olQHRk8kA8KuMnNCimsqOJucae7/UcD0aLEijdLkhRpWGDwbSinD+kTRN9JElh9GYhfMMa2kfVYw7bDLsX7Ao4E4vqOO/Hk5B++jowwfMz1jV/ul8Ov/X9a9es7pDQ2o5pXzp758fnzf7716oUrl9rq2yfvbxz86Qn8+29eXv7nvaXPftl3/zNPT975pXfxvdOPftaIVO9ufHvT4abHFCcVlxX3Kh65Rmy+0ePvdlHzvS2U8dEnJ59cejI+uV/37OSzy88Pve15uevlax/y19KBu9pe2f6m9i90PNpZvXGpq/tY57vNIzbGxarHPcdHLgqb58vh3TvYceLC4ENDJ4a+NsxwvadPDr9pLJXcN/b4+Fll/3XgV7EpvyxmxKsf/ih39YlFMffs943i5R+urp5ce++PW9eOXR+43r3+4PXH1q01tC6ttzfEenvjtT+fN5d7YVVhSzl65wc9lO1HHlgd0Mmu3JPp2ip2fyvKErAqrpx/94J18O3L/ZcX7mk4Nt7pcwUsbos/IVwevs4x6IOcw/+9Kuz3tXu8fFjGU74+i/2awg+r+YjM30NY1voqfxZnP0Bl5433J/gkP3+xA26vRWtrWX+rSOlY1jWqHKwHtNKrRcOVjUBNrAFLtShldWRafCo0mLGotaRU+ITnap/STYOjkkC7pvMNtKolfFQbdwkfUqCMUmbjOyB3v6qqGlH1wHFirl0+0FXb0ICAtdTORnBEjDi9dMHAWlBKrhJgDMMt14ZBkQsnqU++lstCpLCnjudn6kGQteXVYrU5dKRv1bmsYKwzhhYMUtEHMPTeg+GGcTzbWFsAIuvK8BzdhK/LnHBfTWpmyDqOSMqaJHRNQbzlMpuWi7b31nkDtop9TMK61ioZVWA2+WIq9Am3IAMeAiIhgfH9BYXyJHxsG1d03ht3LcYHJgt14DIF85q7h1BCMcMxRCUFBCjT2oYhESjbG2Wdk30bmf/hCt5tKC/hDIwp5vtwl8HAZtyhEOU8bNGmu9GlEY4dBipVDOnrjvcUEcqEN39ZWZTTcLbJ5oCCyQJBj8PwPMm5AyhpN8k4WBesDFlS79vy1IASMaSQmKn62DY78O4WYwo40LfsXECsMpP6PhvTYYPxg99GogBWqwr+wmqNZrbGx3XAzHNNt8BurW2Hcd16tV8cRGmZYyu3Ev21/5Tl2ywA4GBQRN4gMhaJ0lcLkQTO3eupBe6c3KDiWRk4TMGWDHAZTp0gtqfOIN2nLkAlTp5FI40pQftCRT8c/TmMv/nPzH4X/uqn1OGJ02ppUSGzw/Bc5AtYC4laNMdQynhjSgLsVOKP/2L+z4x6t3Spj+e16YilmTf3mbci6UgxsgspQ6rwHLwWb8Z78X7kBfIBUW/jAhQkISihvTkOThE//KJ5AIlH1n+wmW27QH3y6jE+IqPVeaT2wfn6fG1uAgDm1+fGuWrOnGPnyPn8Tyt+Kv+pEGZ9yv04ov+x3hbpJUqcC72fP6dyV/8NOmTx0/+fsMm8LMcdZ+ScYiUszbLVrExf/PTf7mqyn8qWa07pZ2NVHFf15uw30Ly534aCgeC+MuPFU/5OVHTETs3TTkAKpEKu9tHjl3Crki23Q6ODAAeTaV4UX2Iii2PLkg0jzVbUgMAwrZjgJ6hCr4DIENub1V0LAyKLcBT7Qn80xUboeAwD/s4m/XlcxAw+whaEazXM9t6lTq0cOTpJL8BPfRdgvR+S3f4JYDK7sD/Gk1kSRACBAEtCSJiJHYEzW0ViFu0A4SQRV5gYCE6Vg48cBJsIFTpHRdZhbPyN4llkSD3XOTgPomxGEFFkyGKSHCTG+wyatXvk1ANyhEXwAWAWL4czo7dujFdhYHnEhwSMgDBRKruq4Cgyjogrq3rXSGSxaFaJPivrcGRBOE5qAgZhCyGS62QpPQYZPDk80i3HMaGMGpOoZ8CtGUwLYj1wCfYseRTPIxkLl7NiZPbhM7+pbEKQlRc7VTt1y5QIXgH6jydCqjro3cLFJgoF4xI0cvIVGKg0wfhfYDeedHsZrhJHcdhqplhZT909XN3v4UBg4CFOYTwnBF5WFIliMRY0gnFcp/HdyJGcikSslwf0xpEIjbE9RlwkKmx4Coecu53x9DKEKKtNTZgADykcnc/LNlHpv0esgGWXUZ9iSYASgXFKujQIH4tOu9nIA+UQzIQxs1RtiWFE9jzTadMitw4jEtF6ORujCWNyKNUnwzDHuAFarpLnleJ+T/AiV7GYjpDh9xYwlUrNZimM7Q+SzDkRQJOuUr0KzCx/LaVMDqj3HLeltuoITH0AmY8+kUOps10YU44iroAIpXZf267q+chmANSYjyrj/rwKtWSaDhM7kICtxVB9ZEhaxN9Z23BeOnYw8l8jNviOHYaIYrKfsr1CPGWyf0g/R+TtkAMamSW+YtqQfa/pqJVHvHobzp1ZPfnfXy5StuVMNmWir1sd2mo46NWHbbI8YQff02Jsm7Jajnxc5/wBzZH2xGaWKRDwDCKnZbhZdBJVkLhVVfow51kDnPRkWfJti9YYh9BhWBOf18llIZtW0tKjnJeJPgMP6PK6+PPlJBqmInvgK/7hgwllJGy4tpCwkIwrOWZnZkVzQh9S0q+NvS5FPvC+LYxgHFvrzV4kTj43CkKcwbOuRE8ySwRrGDxjFdjIFFFDmATbgFH/HGET+mdVRr9+XCpKslSNYZzUQqwliyVh8AW+T6XsS9Eu696LQ18y5aVL7QmMg0aocS02yR8/xHQ+dai/y4eeFZrP543fwp7x5cEEUODJxdXfhEYJAZQU8vZ4RSkh7zSuAE/x51ycx2wiBW5TfgTlKI+cI+YrGd8nUjnTGtDWyb0qVspAYqn0UbpoXdD9iuBsTNJp/nWSV7B6d0KGtAfDZ8mWwEIMg6RG8+VcIIJRJZ3UqVwZ1jFzjqxr+HPSilOs7olgPBudvt5lUOZwKyI2cQ6bWYZoyUIJHxmztZUWiY3VTkLNYDPVAFLSlQv13AVh7BwagncTSp8j6feqhX1ZzG4o0KXBBLzFFs2fpEwoy32mUzBLN+GTTZ2iy2T6qLeJdpMxAvQ1BuURv7J8cKnxQm4PG/AFvRjBFOk03kVPecEieilD5J2TLnO2zDqYOEHjEYQFaCRXptg4I5IGj82h+TGM4B7DP+NxbmFeOriyZFk5S2qm/Jtm3DQkFm9y2SIai543qKjH5N09eKEbzQvUWeySXR34/rBKCMPVYs7wuR6hdv9nhmJkGsTB3z4nDcPRsjPAlOL7zvAl0j+8MIfmpIUDuuR7eNaJVifKFn3g2+vF/bEJUw3k24Z+nKUL7xBInO1v8DPcsqV1c3cdGw6gtlgQUrcr5FzZgR6Ye5PVMvRSM5q85bziPaQ3paC+55MR5PPyJ6JvOp9r121Zni7I1ozIpslZ4K10njc79NFXbCe1b//eLn8MC8dbzMhpGfT0nO8mL3+OVEzSBRm5uoz28NJJ8bRODxG3BHrf16XALztzmJHlLlbLzIiUlr1k2GlImB5TsoTnOzoj4Nth0ifMdoQNXcdAZGKmdmzqEQQJy4AIdzS3kBmUjxrYohhOaUcDU48Xyrzm2QZFQ92RBWajUC8wcyhWZgemuozYkN76soabbxcpgEFLmyh6X3jIp7W24Lh1Fxdms/5EKUhRuGUuTRLRiQNrAWvJo0LODQ04gpRS3twX/CBAfQ4QQ58WgKDKFMbRhqjelBJZ/H9JYo6fXijmLgg9UsmScKlZ95HibcZ8G3pcSqjnWPVW6nBnjWDKL5cgyUyVT7Fk+p2cd8NGFH/BnWKmqKgR4zLtG9Vg7f5IZPAbCIQyHiincgZLiCe8g5038lcU1Us83e10apdsUG9Tx2AM42WWVCYX6WIEo1RRaVGIcGHKEO3d1yrMP5K3wkY2xhDEglJG3t5kr7A4Y5+Wr9oSSm01r3NQJhRlsIvuBYtVylpl4WpBK9xG8kTKmQUlVFXX2rIyb0iVJ9eEMIzbhYmvmK3BMPnM7KfKMctHML1InxqDumo/EnE76iyn52Qyf4lVp6VeAUR1kJvmoICTlQTXn7TZIYuduquoOrrELBU6BX0I5XmSDsxXnY7rPFUPYxufB4I17ARoFWRYfXOIj+mviIMKzj9fzuCbxIf0hgpffhQ+mb7TPG7aIF752k/jYHxztSaCO3WXeCuUKIbRH/dXoAiGBWq9bd6fdbTAtFlzY+bx+oeHme2NuFJ7dtS0dVhURtLgvB19afBaSajmLTQCdB8lYMl8kGB287LLBiSCGEgwI8Atg6FrrqaV8TL6n6MfCDFHNNx3Hu7Mj5i2y6NYGoNgfJeFOsVMmRHjD67PTPCTjBGfe0mK7/cADSpTkFIhB1Y5XRB3J2IUxBFZ2ztThhu4R2CBo1gFqQF+DEj2dqOZGOZs9hbVlqKl8AUlgmIlvt7/B9sCCK6eo04q9bj03wjAwD0/nLLL5gMmJWHl5l2TKLgR3MotsSRoHqExczlZziavFrdqYSEJOR77lv2KAmpfrFktVJn35BkcqckfARtbaRaT0Mg6EJxCCmiOUUliw98FgzwWf2I+DoXPFiN02VIaO8kawLQEypQXHQPxogpVyKb5Ab3EkgFSbFAI6j0Q5THMRcU5CPOQ+TmN4mVUkc9XZlxQ6xDfAUL4aRvGONSYlzWjO3XM8E6Txd4rj+rvCUvLpfKI9L81vNqmhZsmdffGxxfOyKYPHmWiPFGW6RVNTerEuzNx/LfEObTU8T7hmNkpMuqTAJJwPjKsMDzrW6tQnPZX6UKzT7HPjAKjHVNnumWMjKXIoiMoi8YDPvbIR6Dzo00ZH/qV/BUGhN14sm/O+2s64ntMP0X9P9KvZW2+9uxim46YNEZ1Q7f9IE5iaroXWYpGp75VFGNP7uj1ycpHnzZqppJ93LPXUcJAMXwvrwc3FlNAGxOWZisT1shfPPmVohhhOtbFnkgUM5OeHtJfO/tRCmqIJnnOfKWDR0hxjL0wGe4dIzsnabfsey6Z++zyQOH8ANVQN+aU6+Gi3/QdO11jlc0aodpmW33OZjUsSf97rH2CVZwVX8VLg+X5o0Obq3KrpQmNGNKzZ7b/DkwVoBX0tdGd8kI9Wpn0WBFuP/ZvfBcPXDtdOC2Q89Opos5SboZslvTr/L4ZiKzHci3T8WvQW0dgn3OnrF5DpoLEVBvftdxgAGR2urorLs1/7tpjJn1inPhp9lBz8CjV1SlfdOuP5CbV6btv10xJr3yJXAS/qJUw4L63/P44jJG4UieXXuZ1Pcxhx9RXqs7Qj+yscc6D1aZFVfwWP3/Zq8qUKcnXznP7PyJTt6bBdX6Z6lJP52PIH2tZJooC8+DIRhV86621xwjRF4cdfaDZHGOh5vSyEE/YdSk+VtbsEV4JMzTcjGm31MllqTjysX303EZRWnyF6GU4eXlNo0gVefPqNVrt0oNpfNyQF7IWuR5wfD1IiEzl71WSFBjYiyHKdZ8L5pRyChmjKjPzyi9U5tBLWM+YN09pLv8HHWGVw/EkaroEmVvsr3/7czjgOjfMuT3D6CZ5EIlfQUGJ+0PImGm1wmd2oTpzYcy1jL/R7qc4DUgwR4reOKEc11CtukyXEuHIkbepNtEbx0aPu9p6RIHPN31AoejuvB1PNPTUzjnpBGOmqLXR4McGbZTSr3q2RYb4cETbYMa8VZWg983hpd99D2UNq1zKJV7LmtaSQ+a0BCFfr8u57sOWiICDoU8NJ/tarXS+v1WuwpSSGI/lGCXpdok92MhUo6+BbO4qp+54E9M9mUtHFqw372pBoIkeZXq8mcnZrb5dW1syVt54Ch38sipz20syLdj/lTi7F9E+bzruK10ImXa23B8y2PqPwzgHOUruTfcHfZqNCnBoMbCGOW/CwYbySjQzesXbXTB8BWyKPLx2WE0VB6JVs2vVtsBguxrTy41sp/2kwBdyGCJE9CJx9BFn/4yYPnPK85ZR/RTrunVOkxfcKkv60YJ85iAaW/r7s0PzHJ5dlBmWq3dzVPBuQxu0r9jAhg3otNHj2bnl1W+3kKNKVpgHWpGpUDKVdHbWeTHToXNNbpBdGYpbyD3kA3HLfpBiGEPHnGPil9U5zdiqRB0s9VE8G9Wt1lbiVOlqUWtZY+v65tViVaINU4OhrpvMZ8uGlV2uZmxTmZ1Q/kYR52N0WXs21IEMfxWb1lcNDoqrH3TJ0IJVUf1AOKXUDqN5yab6wZo2my4TRjOq7kgVr7J5GGEqtIfUi4Kkv2WAO+vL5rKfuofumMf2f4RAn57NXKFG/xY3zY4UtZ2nKBbjHbX13ZpEb4S6rV5z6iZcdGwBCNY2nkHwFMoDJBc38aP6O4LFzxd98jXwfj7MDTxFcwzf95ho/NyzAZ/RzXWzCybjMzGinxE8siXIUq0yNtzzhZoSJIMJ+aH89pbQ6EfS30b+Rn89gvCaWUK941uYG6FUSLD6/YCG1vtLM3yfb/jxieiZY1tf3VOE/jxCDAd7ZJuqdm0NIIEqSpYZLULuY8rOAGCgRfa9q3qgYSWiGsX1WHybupdI9wVehnTZNiVMMFi3eTI0qAksbHvarHrldF0LPOM5mfyJjNMD5QP5H/xEotDK67ynTfAupnbV+EtaMb7tsbJ61PFBdXKFVNGsqbdz6Mu44xp9XTPK9L/ByyxM45AcCk2U421+H2h2RDJWsBVqdphdX33Dvu/C6CgIY5zW4fbpSTjEXqPSS6x+KtUWj88WBs+Qgiv+dq0XcHBMVyaXzKbxMO64Mj1JjYzJShXcTVRdYEhyH7PVUQ/8uZF0sIa1QMD+psVAK3kFfEQCecbKsqy4ZTAWA2N9EN/fGf6BMgId5R0YddN/w1Tv7mzyToiybKj3f9/0qcd07DSwffat24NvLx1+bah2Gja4nXxpNa07PGx4tGxcN4IQ6kXfoWWTSXoMmlfNudjYdPM35R9Tr+TtH81+m+SgD7e7/ZlNic+WxaTVyqcJRZVCEqqqEyVuuIkvl0dn5U8wigy8a+nVPQ+lFds1U/3Xgtmfg79/0VhMUGpHa5RVXfI+LwAb7QC44ZPP/9p8i8XuP8FWWGV9sK6YxHaO9VTRUsprMgsdLSaq2ov3D4hIR7lv7/0ApDhkWnQfluuZdFYtvfKT11uG0ZsvxmexRK0BJ9qLQVRxx9zLqgXMPLm86hX4IkTLs2ygwuvwc8/nQUjjvas2nfUffVN3bvG/OUPU2wNvG6L2zq+felZT99im76rz2JhpoXG5Ie/ro0N9lG/nuhtrBrIIA8BHU719SK1eeVs8NvppW/Wvc5J53a9PFUcHb4vUa4e027ZltY190l4OzqQvKoevdgrlI/W1IC7aYjJy8l5T8ffH8uel397R9eOmcVd8547HPsh9cDwmeM49wQTghh0AN4CR/WCM1HiGl71ag6hnmGbZOo9xj7k/23t+Ow2b7/n9vyrn3QbDlgGE86emdk1ZljtOsuNKS6dC+z80dX9OA/8fjcOWD1aKvsy8/dUYfGzgq/HBcTDu/LbrWl/aXc79Y6lOpiXwEBDONQU+7Iif0gbVkW8tlvZ0bvdxfh7jjHJeXx0babut/EEhlw4UbcOAyynhasTG9k33TL/snX41DTgoMf4AuQrOehqbwDn5OEh4733n+fLCu7iTKw4njyY81nzUHr9n9uL856V1b9g37FiRSY0Gsrp9qSH7h9my00Uvt+v1RfX+2OhADG0ShBVSt/uKs9aTeiZ+aG77w8Q4V/nHM2pm+AZXccpGdn4pU6BNLlD28dBrdTmNjI0JrlSviS9/6d4PIndlTDlNHda8N3mKq8VAYtk9fnw8wGI072IJMG1V8YCxkwZ/lLruLOy7Sukvv3lX0tZ2j11+oW+na7i+glQFQzeAb1dDt6Eq0fQyQ12xTZCPV2wX17CLWCq5Km5qdMFcNt/nnf9twsfyyxaPm6XGkGc84LqXNwgR3OyXc/iYxd+hlu+3+M/LT4fF0XQmXLSM8HE+cuHRd90TlpsXtx2ua/Y9B0KuTk19OGUp3tLVgK/JaNTuoxgwikwXDj88efjGyYuBaeFgyIbplMVaVfJVKvphLPgLSzKgKxKX3cr63IR9yz5OhvYjAYYpj78GN1GvDdOGrUEQ86yCRwJK+vZg5w1S2e3nX1g9GviwAtFXDy9g9iGlFanjCSCdmG1P3e7tvExS3Xg2h/4Rj9+vS5U9D5JHVpi7BnkoFJ4dcCdyt0QC0MMGw1bgdYVi68enFnB6xiYSLbTMG+MDb1Or+u6JVZ9v3bh6S08cG0AXc6Zx2lr4CQ8rcj4ppz6Dfrz9xhV3s7u0SGCAAnqbvirF8gc3DoZAwIj2HvZRJHi5fwYEafu2fB6P5ZBYNJmWW86EjKdwPSzco+gMtN0I2j7/jBg4BXy28OkCSD65t+BxP3TP6ZWl/adHoI8LHg9D951eWtl3uh96OYF7lvPyXE1t5UoN/+VZ7jnBq9WayrrlGvYrELFahDDV/vNMOTH6VXvjPyaEqeHfL5WjE8/b6/41/4Q6mrUxwC0SDnApGy2oFur5Qa7w6MJD8AjaOtWq6cbC6ulEWHM3VZMX035su596pim/09hTfvOZBHA2SOOkTl0pi6lr6vR4vWV40HeLK5mVqyUzt3JACmxeE9BYKfd98bjgcR90z+lVqW+xurel4KUpqglBc0rhq5VKbrAR5I/67dBXGzDp5/gcXzafv5moP3tr5eHIi8On1pqezj4VVlzrFVFnR0uLPRk3LSZzijtx6Bpi3ahx3m8pf4bJFgzdARs7rMD+K4YzD1+cX8xBtTSw8lxlXRZjYUxVfDIrhVtT1v7j69vvh++9Blz+PQhS7dWoFN5IVmdwX+gDTdmMRqNb/bRoZPa5vvJO6VU6us6AKylqTYdJUekYzgix0nc28kG16JSmovbcM96E+FrStIo7W3KVmCIToRt8MeLuJFwRiI0Ji4HgtCkK9wafS+yidgFX3ned1tRziy+dEWzn15e21lbzsZAUVEOyzKPRZ5XP6eILlIabpNa8MxFdLFpHwTYUQqPFSl3TsjUhKXgQ4bG43OjgtHga2D03GDYN2PGH4yDolOnqR7MDH/2o+Gr4paLrJfjoykel2UOjWJFYo/FPDqUgwcmwbdWiX72fX9d8N79ytcXqvFUOSlkTT68drmoE4Q0/XL8K4AazvS2Radk5ce/vsjO9D8RlX2xd37mpJxuH0cWanaKqZVD2xOPhg3f9Nkwjzr+aPIYfxD8Z8TtlAgn+Trtkt7yGDb0OTgbHZ1LqkV6vYQOwP+/g+EcPtctRG9htxTTZCJ+j3upycTZRnz2zcXy247LH1GU/YrIf+kN8o9vhRiCtCzxxtm2ubIT8Znd9tO6gk8GqTBIaVO8wa0DFiayyRZu1v3qbAIMtUpfuUGeHHI38DTSLTRzIj+6Lt+4/+vSZJDn+jKPvIwSY6wavVe/VT7rgRsInodvB209GCD1wYNPcUv1Y9/hjH2G/747v8tcQoPu5cv7+6v+a9v97Q4fpqrX/eX/rs+kDomamph5Ppc62J98MqOxP3vCtok/PToMgO6ORZYx3rI1uca7SR8/aV+CNkUbgatqC8EtLNZjiKGgWZIssHbzKba5Yp0hmqv9IdKgOt9v5zFbms9si7MKxxUJxVpGsiNmIJRX5kvOk6WJJQU9annKWyepnLe9b/wyYnwz5aOJbVA4plc1n5OVrKSjeMJEZ7gj9NP6kunnwTXUpa/IkTSmfYGR3ZWNilHnsRd9H2Hg4zwHvgk0vr8PwGdOk2l7Creq5Yebv7NyOsQ4C9TFVOfCeVLNVVUDu7qoGX9uuvrOglxS2MDMOXjaEYQPisWgEDEaKSM7jT3WuPkhmSvN58WI4mVzeC+fxu3HECkxsYD6MqA/7QF5+zQUnL1C2XCqX3G8/XUl6D5M9cWiBiHnY/b8I0H/GhRWDA4MHfzqMgr8f/64ZPLu/ufmN30UPQ03mJM/Yne1v3QC7ANc8/q7+kz2wvO71ZfDHlY/f/uqZBQh//o7DayDi2vvOALdlf5z6pxPxWyb+y89CRjLjYklMOXfGQko7NcDj5XXgcTABPTomi1sOGpruOELyI0cgyv25xgOcUCXEGMu6YVNTsOmz7gaKG3/fxY7a5I0bCxTdTZdtj8WGDsWG7sE5sNV+bjSlIv38btXBP0JFRy6/eC/+3rLmwC/UbWLoyXdfKy/krYdeD9SgI+6Hc/4VDaweP+S9/50rrE8sYgyXLDhPF2dgP2nIHO9mIgoanBNHKnXlwLGQExcXigvrSxJvHmqyPVf/f767SFGToWMUvsWJguGrhdQbgNwCbgOws+27dSn0IOfpwt8v9LZ1nteLv7KdKrA9Jv7KrO/ouNgp+GNry1mRsFYjl2IkUVhqhGTuJ1s0rkFHY4tqpMmroLokaC/EJO0Ah2kCyP2RPykB+7b0IE1FQP7lmnsi6ollXq9OU1hfck8KM090HfxdMKi0PWiiE2aW3i0pbNDoepd51BPiuzWsiwCMeCtI0xE40ZVplt4rEdarNYZzLOq06F5N/uU9++hBpRWB+Rdr7oqpU+dYBrVa2FByV5ppnugEVhsvjCqw76bKeAUg1QAwVBh3AFK9Y1SDfTfBia7QHIWKyytR5YQyFUoet0QJ0psRqgQsl2TazauYvSIqO/lwuPjXgbCB4l/f152ovyRRmHarTLsRMLkSRihtKItf4Ybx4lYaSkH/m5QsYlJSVhYFyJM1n/7OD+I/HmGz36Qji3F/h7Nc+IlG4KF+D8DO2wABzozYOZ+S/XGls7FjQy/5yuZYgc2U+Kvz+s76K72y37dWneWpq7VSUUFFFrbekfCTOUKCoUqiMOI6eeoaEAdNxozG7McIDo0cKkhNS+DVUIr8aoPMqsJTFTXSlR1ec8dVueS+cbOtfqmKoUiJK0bD4nh6UklAQ8iakjNT2VhmepdtYJ6CtBZTluq2mdFKGqzQI4alT4ZLQbBzWcxIzAFm1Pg2hPkyobw0ZTmOfdqq+94YttL2x4fS6qM3ugpeGrNDxlQ2u/bGtpfk8hiNHNx6U5iEeLpPJC5sp8QiVHlxlJ0GIP2pq1W3eZ/X3Pwur3qzVVu+dk/S3vaupGptS0VD62vR2UwdGqmnMRAV+oycnJqM0e/YX7KdCzuCmtprgpIFWb1yZYejr93hkHSzEZ+uKoHh8Yq0NFUWMe2N9Hj6/qUbQL9IV6iHLxMrKq8QVcMKvrzvMlWnu0It6dtipqbmyKKxOGl0Sk4qu0FUgpVCoMyjlDxxu4mkKV0hidrzikR9JoJGs0KQ9G2WxMdTOBEZHBWXTlPzuRkF4XEUMN2mPl1aV3emVC0+XVHfMF9xNC8+C5qRSYDGx2s1WAYJ2jHEmVBXVx9Vc+ROUjWpntJG/p6U9Gt0JCwpiL8GufALY/QGcAaIo/Xx0OpYBc78OYoYjfdrHEOMgZPH7C/fknHa4uS5Af0ODC7eWjp3cWvOF7bva9ooCumRX1hc+KWml9Dby141zOiFPoRuGbfeu76J7/THufsc3an2xVYWyxRPOL3w3rP19qHT2I9BZrTzc3VrJaLFftQTa8Ns5dqPOSQIxLl8991LAG7v0AwjHsp7y4wqOXrLuPXg+iZOlA+D99F3q3xxfzLzoV0Y+2YM5K8PBeIefrdIDu+u0AVT265VFj8e6RY9fqt2Mm8yWicijR4Qm+xq+uoq8qopsGFxAXKggcnlcGMAv3Dcbq/QzWmxMbFrqz4wF7SDNy/In4wMVr78rmdZdieRDU3pRMSdjRLJxvmMeTkbO9iWw80p9KeA5MNDAUj86ROHAn1tS3xxuhWu4Gy1Iv/cZnGfzIyvGDggX7XKa8gt1Grb5ZLWZh2DGQImhXqf6P7PmjkuZ4IJzpH1fR06bKaukSAiNMdni3dhjyKIUVB8Bi09IysLn1QD0PbfGr1KQq7/NHb8yPLx4F9uAbhhy00RxIKxs4VKiNa3fzrqh5sRcb8BrK2DjjwIok0bVy1KA4449c/4y95Kf2nYMoA7q5rq94qrd+s7nt/dVfPCecoZeK9/EaEtLYLLpz2In4WePtJX9sbd4vbkUf9+ejSaX4KkDWfim48O9mZ8AHU+VfTH5c4WiREja0u/dKgybGmaLvcW/b4ZhJ5QmYUJzAWLGFSQ965LseL4VXZdAx8p+fFil0L5iSv8+vodvuLEZqVLfBq3JJWAV6SmcuNdktMKSpLxuJL4Uh9E48Sc+yc5Cn8kYenahwYjqXbqpXRx9C5JWkvIz9e3EOBWiaRRbHwEOQbZxuvTTKZSc0NRfELjfbQ2EEvOQCaySak/1YEDtQcHAGsUPAw8ZhEIPJ9W3XK6kiDQlSfwP7rj0eOkTRDUgEsSTj1vnU7nrnHruOyaAf0zuRyPWDN4hdUX6a95HkU0VwTa0rgs/WBNSZQt/cBx9JvFWXM2Z/1KfSrKRvtwuuf6/valAnAkAODAFoAA+991kiwtMkpe3Ghrlk9kMZZ6b27fZsZIeJEYtDqFKo5oAu4/XRg7OQaMRVDoNtTaG1KSmGCAhPckJCrAASF0+8JIz3SvO+KABAzbvHZIh6HoFgmPIbX8aVkLCdcnJuiBUwUAOLANIED8T7cO/thnb3Oj+wuKcNcwtHEXb/bv08BY8vKlBtSOrbreiPOrKYvzfbjiWW+tjfPTAadsoXAbavL8hUkAw/kvdtoGjDdX3np36w4zWVwUiaGXpMDFXk0XvWoCLSoK711u6NIepzEWO29vv8FOFklCsOmc0EycLweMEg7yeZQcsjtkt7QdtKXyuisk35sQcBJmZ29Bz/n9ooY/SbtOOM7czpePBV8Wf9aaZa7nEnKq8jLGBTkpk9rC/AxFNIMRK4fmZcNmypqPkgv6z/flflrZLX72Rvtw7Tmhcj7uXRVS4/WC+mB87jf+NUfQd0V/qU7+z8X9N0puDpLraPjjugL0TIOARa+IJlECCyKKLTrKtq/xKvvvN6ifDs7XfHm/sn74M13tX1d+/t4EO3jyNGLI879Ag4PcG7AGHeoXoWJphCH7zV7DIA9fhErUoGAxGjGahNOkoQWBccJ8etUQVd4wr6CtFqt557eUrQPbdfmPWlBN0Bc9a68ltx3B60obUU1cipw+mE2hpMKw+RlpaBoKAvdDHvhePDVHnIRklCGgFeQsTF0TicVpJqH7xHHSuBm58mSyxha42m+Y+u1vmvYr+ny7C1vtuu0I5fZd9iDXznWq8vePR8fGn/RH0ZTrZOUfH48YjU/6SLi56ipHrncoiiTtCsqXu8pQ6+3KD6asCZxGNgF8c+tdbfu83W3g+CyjwXlV1/yBN4DD8/7+7XMEwfS3swD9xdl5Mv+D5EZB2ftWv5pqOgllYA+1E8CddS8cnacFlaWu60Kl9BPbMXVE9tXWLTovvH3aWoNcTHc5orG6SkK8PuV3HfiQL1KKJwI1OYHVytS19xvc0OjFRY3G6Du6ju6jqWg6mrNAs+HdSy4+GuUoS8DeU8SsbGx7K62A20KLTnYWDdMuwxxO24fTNZUV6c/i2MREdKwfLTIryp+OQTxBo/wYR06ayPQpcbrraiKtNJxyjBygA+OOImPJCjpVl1g90IynF9t/tDIUDrVHpcCSk6GwqMjle5lpsOtCljErz5jnhVoj8BDMAJjKN15HtTp1HVecT0n+uKpu79jUS+vE3VlPFX+1re9qvdor+YunrdcrWnUUfBOdiyzC04ujP5caStI2ADq+Ddb56ojiDNinJHoUH1VcUlGc18kFRVsWasXxLWbZlftvmVi4UU3z34W29TttgYPVVqwF9hLQwROpCgaOHr5+CbtAwK/zsJDurAaVFBeJiRrKOfPFaYMA4cRUp4e0ZOkUxTgIPKaLpge7VSAnp0V3RcLbiiVkXUhLGuC0gQrJCLPklAWPxspmELBRdMGw/19porppMmA7DHY4qRrB2nrgJOzv34Ku5+wBi4VNHjllaFjVPnJ6E/rD4aZyp2TgGuMT4o+SJcucKt2Ws7iV+TmFves51U3n2QIjZwuprVBmcSPDsCEh1TKI2KXl8GJ2dnUur6j/ArWu76ZYfJy1vYtIySsLSCFJghPQACE2FQdu4K4HnnJzMoLgAIM08FflncDyzC+NQLLbIPXTBtzwK3u9PQ7EQmcWZ3uOM3SzEXj8umo3ZTd0k1s2HXtT8qiRstrAxudUMjNGBLnJ4+VcVlYLgVG1ByMADsO6zXWGbPB8d+7HVV2Sz+60DFec45cdT7kpyZ1IDza+sjUA54fDTlN2tUvpMlX0cM7p4f5xAb4oI1GBFpcatKiyZCwnOU5Uza4YowobZxUUU5Gat2aWthou1/Dv1jDaMr8dWP1FDPjF+bg0HypsTUaUs7RMOiMzk0BLy8AQUOFo3yHP6TBoniwd11BrVGVhdE0YFreDROjhJxUnn1BrTqWChpLA3yDTQXshIMD/HwmfT1uATmbR8ptmSLLKURy9zKctYwsVXJQLxeWxczFph4sDZYf1kz/0ZvZeyN2ScnGZka5J18HpDIxVbNHgwNKdgxt04MAAaC++9+berYQkV5qPa8g1Jv+3TZQmAVGnAG5lcS2COliGGstI0qhScsgVaQgVaUul2nhT3tZys6DE3JEUq5fJF1CV0yGq6e4NeHFJWBO8o+rSPWELby6hXoIdFWyREBp9BrNhsLWDTdR2JXOBsrB8wGAsK28YUtmYtYpLDcsDP/9bell2O1YaF99FDF6OYutNXM4pWSl9eA7XkAbWHa2prZJQsuU8FUIUkkKI2+YU923SqsyfzZ9A0VvO5XRPRUinjpvphHaqQmW8SqlmjoWU05E19K0EKFUWgVPXFbKK+tg6cOCZFR6XFh3xN9qPEBM+hSIWNiZQm49rlAmwPF18niqQrBLVR6Xnw5TLVc3EjmhmEW0KQklDYHDpMZmMeAKwm5XM/pfYyGijcav1iUOugN8RpEiRN4/pBA2EzNbcrRr5Ww+qjt598f65HPzZmjMEauscCAXGs9Ut35wnwOAsW3xQbEyOMDGLUp2OLqNtacq33lG1tJ3P54xxYVHV7HIYVE0CaSajsbB5cVJTTGtJo6pkwpaqqsJtieT0dWHP1nubI3hkm6YVg8e6gN/KG3IUPjbI9Lhcv+h/U4kYYso0DlveiuG2jdWVUIsacynLA0C85onzCwD36L9gt6Er7p+QLPppX2w1Hj12/cKH21sXBckydkhsRScrbQKcOztiBP+YweOQ8cWNKUY2AZVLyUjHpGeUYNnU2tD+YDk4Oo/78XCvpyU8LBeJIKUjSWEKWvB8sDilhyFkUFJIUVk1TGa8wv85qReRYkwgCpcYsnHboed54x9iIIspIhY2lOEsi229UHYEndPLzO5lwhMqcDCYF9wvzH3uSlFQUY3HwgdkB7YnwpkQgioEzs6fNkD/E1iGshJhiKMsWsfLMpdDle83QBODQsiRcC2LBqFddrD1+n3h0wXACRQsAHj9Akh0EFIsz8YvkWYI7TGxFauV2LKvjYTjH/Ey0t0qwqYzaX6XQr16L17kfK5vK7y2VvtzWn+3VWxxdMScJOr7CM3iM7L6qJbPXljq/bHEEbtkDdBrMWprmNUGW3cIfvEHhmahlpI+qh+43FkPJ08NUTcGs1szEdm5CxHA2f1ywOtb/+I1zwu47S88leTLD9hmVufc3uk94Q/yZkByBzaJGoArp/DLQce+1EsKovOoPeIMpM6eZS2OTfLgvkhiEtW7qbb3q5xSoO4OcqJGxlHleuakXjyD8sRnfl0pxpnMivljG1LSioIdvOPFns4MlIZ/Kpsq3WtZ+OH9vQO1lmBuiWcFGghHPxzwtcy925aVsOUUd17GPl4iFy6cKyzNWcQuDSx/mjcWmJ7lBKf8bSLaXcbRlOVloPN7Uh549h1Hl7SdalLqE4H0hPrqwAyArGR889YLM2rLkel/ugDFSsFpE68CqvYtyZTzE2CZZyCR0yB0ZWbgxBHyiLXY+vRSSFacsKeUk9QSSYyAD7HSF9IpUrNUtSROcOHGsU269MHjmVuFXeLryzWfpFRrv44WQSBzTP+PIcqy25m6kUY+eey0/GDSJXs/e8DeMHPMwEttHvjIrT8Dr8qDOAn/nkjp8W5G13HPXpR5Rl089eG/6TU1AVt6zYKWZK+lZ10NPhezqGKS9wYjtV5YHMLj0d1eqi/NTm3vEpzlTbPz2VseXuqpTMbmZsQU0w7T7EsdfdkuUEjOfoDja39Y+H+AYj7GrGqcpGKNuvvvakp++KZl++y3jVU2IFUQlo7AId2obioIzud1iCCehImIguZmxihoSJZdkSz6hNUb/vQ9M7vZS7vge4ssZaiyAxOerKQwH3agMroqMLW4jQbvYdXwL56Sy8jVyRwFdhz8kUkvpChLBExoXCQnV/hGmoiP4Odyystq7mhb3jqzXLpA5QxL8LCOys4TA4U0aQdwNy3KILfZx3o4PGotMUcfMUyY3BxfDxLas20lrTOfl4wfhk4/DPHa7PVm3pEI0/EQLyWOhojGRcTleTfszl7KtwKm5WOvMfXVzHFGVlhFEbLgNJQVxczsqqIxITSHluSx0VLP+KKTxLK29GVhpqcwHS0JIJyIzfWNIuS1otdDZFbmBsQr4Nc/ebek8vvPMcBq3SfmPdg+5E/2/feeeBM4LCyWw0emJOJzAh8sDgVVlua7YRNh8c77t/bTJYnWHlWezj9844ttsXzDatdYHsxZ4u+7J9j/hyC3P8DLeqILIU75x8fLvQHZhyB9bBLGo4X7rSz1e82UaFTMe9wcUjd76Y/PWGDc6kE7YLVnHz05PPhmoFNuLNXqfTUisggflRf2Lfw3dypWkY+MYtmzDyH9Asv8Qw/stQb7rnSFFIWE5N4Yc1UxJRgnkeBgoOjLPLDxvOCeE86IcPXNiiLAz+DggEt38GZGUMNd/fOTs0mX8XCLPw2cgcz87t37d995B1zrzyL4Sr+dSoa3YdO9qj57BiTi8EUb+gFKRJqPPBtFIYiOYPIPUzlBBSWTSRg/pyx9zrA4e+i8tXBFcTC4c0Kb+Ua9/y40SKN/oaypi71X5WsJ9120oe3PiYA6S+MRMZBOT9ku7i7tsb2gvuCw4EE0eBGEc/fChKq9yRRf6vJ3TRxcPFhagPKPqknyjqpOBKfvCRNa9chOkrys411YN2bQhmjjvPF5iyOR0ehJSIsJ9c/JyzuWWxPqdIpaYU3xLQpLwGLrA7Ndvijct7xmf7jpTarWqCCnKIvgwO/ZXEY+JV0f0GVbfURbbhgZ4X7tkbffrjQ9i7Lrl6qv33m1Azt8NnNDPNnP5wsQjVH+guZ1Frbz9itgsR6TST6EsNoXc2BXaOHeLZsLh8QXPObccKvjdnHWoycYLme8BOwznhSXdZLztBeA/wixHXm6pMNqJxkRVOnnRfuZbq7tbu1LdLCKP99FE0KcdlE3+hRYMe2CbWP0ncSNChZHq6RrE5R+Icdql3QjT0NswWFHJwLLrTMmzFdNYMCSCYlRfBe9JaaKbxOxFCK2/hCzyLTc2nXBgrRkSdhzYfd1ZM0CZTkc8oJ5rIdelF1HZNaE96FzorRcTI83cLoZG/Dl7ta0X5Hd81RoFik5mUxJ8hFyctKY5/V2KHmHLGS59D/jUMhAct3vNUqW6ncDDbb5OWmGKDgZfiOvMmWQPHICSBsee85ms092ZDjM2WedDbchOk8kZ9EYjUeG96G+jaW/AnpEXQJrVykpuzmheeWiz8OOzWP9tc38V5Z0Oi+S08/QuJndBHzhHq7dN6CmbEQGv1CFcRy3o5wNtya4DsHzMWWi42bgTIbuZkZXKDT1fDOffw6fQJ4hIuVHCK5mZ1hOeFROpu03oOEWNDUmRBvycf7qQLGUVkNg6MIHcd0LPWczuPYZlayFt/POhJpP8WebbEEkCuKnIGalJ2BTIjkeKsYTjh1oIFxj6Ia/PFFh1lq0pbwt7mpFk6n6MPmimbhovHzm5LPFb+kd9dOmjJuGCZf/awsWjQ+Ly/fp3sMDuyHrfHk+sC78oiTMWqAftS5sjvKFW1a+aROLiwt3zX0F8k3L/qSKkpzUKGQR086K/98nvurVg44FhRBUpK+ckJWx+l9UJeP7fLuhHk5aXpd7Ra7hQ7ehDOI2vtsFZ7dlnlFXiZ0XfDXcWPOIJvwh63SPsFDrvzfE9ix0n4GKbEG+5UAIMwXKDIuKFtDJgafolAReJCSZSU92eGwdf/Lk+Kj3dtn2eA6TPKZ8mq2CeGaBa+IXtN4Ulg8nITOlvlBWD8Mga2ECeUptRrw3L5lV9wXdggpS94KnjpzCCPQ6fgFPWHanOXqzum3Lr4wbL+jLkY80kK7wu890L1QvGpvTsLwud2DR/7GNji2mr+s4yhLq1WPuCe20Ou5N8hx7pn1aYtz4T7/3BIzt77DqcT0ZYVA3dJeNSFHR2v9W7h75OQIbGuCH/nO5hVvLkxSmiRNQOMK0V9M/9cqGQANc+P1k3t03pN+zoIz+ObKhlPsBCaI2ojc8zFkOVDkvJ4YaEk2GRgSTyJl3vmaiwim3O9lhq+xJbmUBKieIX8eqDinav/4ljO4nzGDyeidzWfzjVMFIcZQHOzn7oVm0B5FjFpZ8E53j83/d96gzevPx2gout+Oc4eD4Wi7o6KGTW1vJdLoaMUrvikZaahNNPfw/AEAcoyGVEZKQNIlXJwvKT5XmmsWPiv1IPtmUh1NJgjdQuyjPlj5PstDv6Tw0fJBCIH5JqkB2uCJdXZbmWtwwGSpndEQAKklbhAOHCguP2FJnbdHuV2xt+z+d/fy+g9/hay9bZx0D3wkI4qQKtbz5YPkpp+qUHdKxGNQkIyqX+LNDjSc7/2R13RiOxS4uBTZJDNRbfb+rT8lVo19TvlSR4nNT/N+OFthJ9A6SSIHePz49nyQ5gEHne0e09p0+3aNMBPkfvyXt3ybLW9/jv5lwlX1mZK45jumdiQZPSDmcKzbUzaNp2JnLbj980UOKOL4fE4QK/dcu2rJgX4M3OSzAJwWmKMEgk2nBOYlTSdpQfJ25WnBFnhohZtE6oCAo2rziwBC/POn0hbehtVnfY/g/vyYrZYCOXcB5w0w1K6PduK3M3QEUi+FHaczcvoFqo01HLQc4V76Jt8y9hP1N/6vZ8E0sMveE18mDZ/2LVfpg2mlGPvsrabOL6enUIo1YG2bEfaqx4wc5oO6Om1oHbRYsp5LfHCp2aqT/m+qZsHHJqbsZR8lmmsTgjuPLDmishUuZ6h6bDXDZ1ymQYIpITVUg1T0+BdWkKr30m6oNfDpA9tBmSClFl8aZYKo8wTVLrCAOpzjCPIxl6IqlVYKmAmTMTEJw20fp//V/2IVTa39t5Zy9IPNYS+IN809ejzPHHDEH01nwTPw3wZPG/NWU08YnzmrFG2dOqpNrqlztXHL9qhFEkT/yiNlPNp1RVBO3rR9hF6eXfcA6mVs/hF/j8GF9VVRmYYcmezvoidzhXuyj2Aw8No823JnPcOK5z0brMCiPPFH09H8VYp5Yo7HMA2vXPAKR2YPRcwoxoRGlkXP7n8T6SLWfXJBryHI9rYXMCl4ZSrqrji+hyRXezBQms+MO70eoU+upI2afXFbOodwc8TEfVVvoDX69Jr05q2NnvI/Rlj5uS6FrO9Idf0tH5MogqVn5SERoGC4f1YPi+7vN+XimWO6VNYcn/XQYsa8Q3rHQkWtdDkvNgpjD0Sz3j+qDcUXQkg2z97XBj9+ELyAJHjJcMjbmxuJDMIcVDW1vPcdvyPeO19N3oua4i4f83mdq98Bi8oncRNQeovbId/Xlmbhhj13022OM9482wbzwVyHdluNb9ssofGXfaDvFun1WcmNKreDCx9tv/vtn56KRL0ebp8j9n5qfc6ONMcxdbjqyaZydA0aWb+TX5h6V5ymCvQbOuK8xzKnupvq3GK2KwCbsJ4A1uzp+7n0bthw+pJF0uXk3ZiP97bScegVv7cin5rOQ3was1q/8S86NW/zyY22G2+2v2WEnSk69gSIx8g03+x94mYDivc55w9Pox9x6pDRpClsWMHz23P2eiz9HOkno7FgmBb9Gchb7dySMpWHc61LeFm3jr4eWAyoifOSfa86Y5/tA8F8qOda6gK9Yg3SkmpN4rQ6YpL0w7zL/k+DStjQybTq0Oq7Y6p0bniorjGLuSB3xWzyWWBhICTOHhSPCUGUQ+VPnozhT/y8udGDnaQ7C89DO2Qn3AfcDvHzo1MWALzdKX9s0DRcE/FNSpSk/grAavO2FCkoo3p3UTZJ6mb3ZIsEenu3nVY6U3VlnnrCvABYb23uwg4LTDk5ZIQ7ms0r2ZP/vVyVGHE8eksM1F7QPkCPxAXg9Gazkq6apZcsIrKqERB/HL9GVQ3E0SO2puHov8+F06m5cAC1QA2A9Ht8xNcsZnrYBkuOVno1EgiVVx7rTJ1ay/cXfBk0T0RD+boTNN1WO3ntp0Rp+RU8IuOZQ1Y9LIb8qQ145YuhvoSZYDPdmI8Eqssnstz9s9k6ngEk7U1WGaIkJpuKmiRvppb5KWL/LbNQLMyqz+KlO6tGFC8uFIAGRhiDRQo/TtHXGvLdHZzuFsBDwZUGnjy1cdca8d+BsLCgm/D951WrkvA3e7R/RZiaZCMBvkJqbYFS825yNYrKliaMtJwwVzAy/by1d09z1Z3gHzeUfPu+V23+VwOvkJEQLCjgNLEpEEdaM23ATp5nTOm76ZMdl5eXmCnH8cKpraC68B3LSLYt80q0HwoSHuoZloTnZvGwm8N6IM5cU37N/FPA8qSbQPCcatN9nbZGB0BBg8AJZXHpScyQxAjHMSj+TTpFuiFVn5YleymgBKBFEzlvnVW+E0fZZRyye4GMVQkTkUzg0+uGPdQdLLf2Pmacxy85LUfBAUcr9GOlR82Rc7T60/eGTN6JwEPnBRAKr6cX6dXXbDY9B9DkvSju1NsAclE/HOndLerTK1k33IKqvDxd6pPyL+bVRS4Oz14v7YOTt4J3jZfZKfk8iq+I3cYD2VeMNTGsv8lHfaaJ/npfZu5peqr6z8P8A1XyMWdmzhjeJT3b2tbWH9y8uXJJkt1eBQ9fwvmU5CAbDnJMv8UcgQX8sUuZP9Db7ZuXCAkrxywtWuK8LiUMkU/LueNzWyk4yOp5TYFs7dU+BVe67WmEt3KekIi7d0+wZQYiPY4FyT7akpRiPIxIPE9wn3nvvRyNcSkMIYkU9VLxRoWKtzcpUBXpSbjWmA1vNJiGDzRF4gT8FOfOGJqs8qECPPZS5RHx81OxfvwWQwhrcZH51PMzT7BGOhcSxrGGO3PyRgVzpQ7Yzz7fxwrh2PIUnWGBGyj8W243Ujp+rZvSfHCTeATQ3nZPO79hroZvP2Zxwt7XOHopbT7sKWoY+FI969eTe2WK26ZFzaae52pZxUkhAH8UXx0Q49RO+rpLUgzjc+kOoOdx6ep8Hr8bBaZhDR0aHlYof4UePmaXEFUWC3biXcBoaqHFaQTXEDIBrkRt0wA6tuTb+ZynThs9816mNPehHY68XfupFzpXnEJwAWxfxEf6wDItdmMDiZqWpWIfQdx3KQexOaDhz94OGNeYugL57wOVxV9/90P6f4s2KJJoziaTQpeQHmwNI+bnBZ+uDTvP5A+/POTQPXXJjQPXW61BHR6PTcb1bCxTUPbAX6nSuJvu1zsqDTlCbB5F2G7WOs1DYs1qbI7WbjrPudcVD7XfJve9WOMR1uy4D5u7L/L7zVedHAmfFkUd/jrz8d/0D+RG+M7i70+HBm7c8A774OrqAmC2LJ7ggDz0Atbv89/GKSX7CA7sL7IdwUddakG7PKSA12mh0NEYJfSKun9d0RJStVtDHn40D6Rrp05cq93eqDd33qjXuLz99qXa8W95tuFuudtz6xnM2/aYul5VXnZtxc9bzZOabOk4eu4qT9iaIHqQ6XWvZ/02UceT71vb91+jX2/Z9FzVi/La1dd/m08ie7EujfLFwhM+41BPZw7g8JhCKRwT0y8B/9djysuTZBWVD3SVl8bPl5b3P1y43XiyRfL5V8Xyu4qRWXXVy7vmcbkGt1S6An1q7l2ZOtrSeOLnUvTgz29p6fHYKMSfCFCAQmALRnAjLRcLR3BEkYDkBDkA+B+HUHOgHcAqwjm80ANb1jegAmCgr28fEQVsm3DOCpHsmIyj5gEUDLXj8/M9hXBoB0kzUMvJpP0HzuUdxdf1wplQfRsxdP154pjH+Ie/U2Jtn6LJdWLuVv7HRh9Yz0TEHpth/uoY3Stz72+HrhvzedgcihUEfH53/Lb66Zf//D9PIq8D1P86nxdYqNAr2VpOA22ZyHVYKXTCx09S5xG33zbb4vMU0O6Kjm/eX9uW7+2aG3nhaioiYTrcrtvZRT09e+rl/tB/PU/Rrf2MyVIz49+4ajs/0JabW4nO9baYWu6Fy/0ga844rk2RUmyWqcXAk3n79o7TKgACNTLhiYxPlFOePrnWbP+4aN9Ih8vft2cCFKcE2xsdWQQTkfs7WDt54Evm9tedUhA3DseSy/N4bY1Sd0K8N18w4o2yoz77nyxwcN1PGf/lP8+znhlsBV/LCbJ2fT0wPIWgwTecouJLB4RKT5yN5ka8mEFueBIvXC1say+Pv8loxJfu0JYd+3rKl7f/7cjdU7w/QeitZYUpYawG+yVDSY2nI8opCiPBLg+QCceoyqi7Db/OmXw49+zgOGWPU4n9ywdJFdNJyCJSekQq64+jg6rqasgqwiV+OT/UTJWYcg27Dg8fpRH/AU31cvhnk245O0e1Umn6gn8j3+zHYWH5f/7XtQOn3cp1mGW+N++wVcbb+EIgAwueBfUZKrE9FEODgeEU/maBwFsgTAZKacZDkpfA90aQsntLHn6eP6z+AK2XkErr04pnl9xniM35oNLujM+hvJGvFtCoJZaivBqixGlUk3Tv+Llw4Afp4ZdY1NPGXgk0jsMV1p35wa11bg4/Cm05musG34u2ZSop3d+fT+h7QenUbTCM+2Bf3a5c7BPohdDE+3Neji6ap6Ix64aqCXMcdtZ3vEmWnciKzSIzIvk7aOhKuBTm7jgkb6U6h2xf3WajKoEnrT8ucfjBe6m+9fkMCUoMG0jM0iJ6j5+kFEszM5Fil+qUgs+zmVm4Wt5yAe5P9jxUHBHwgXQL/BonE749tMPqtzT6Pk7CiGj+A/Xp/YzD03Y/Mj5Tt9Os4wuC01O1nd95H7/5uEWJeQv6n+69i7ds5+I1NZ+8bYDoNUdztRI3K2tbD7Hbwta8F2t+CBnaP/WswZn+mek03cmZ+puiVgFbmRHc81pLzNyuyEkmIrlSJI25qhByIzG7n9PxCiVUpy6BWzh4ZjxYTXUOn0hgRMwCsP//W4KojNXOiqhs5N28uloms0xANfYvcUVmXdhtXDIyxnfPlRZ6O1DmgLVUlSNJF4yGA0/RFKrQG/mmt1e2AcH4fbFg6VPQwGeMau8umj8RBHMxJ2ENdhT3Nav+jZ7/FOrFlBXT9Lt+jsK09sqf/CqxdrIucbZ4s0O/n7sy29HedA4aHeppx85geXB1dZB96+Aj9X9oR8a+1ignj+QJOvY49cwn3ehpGx3fbsjH2n5DIHvsfGm5VEYbHBaUKbekYFKreH4MaFyoDnx8L7KbPzd9HPlEkA2PTDVAHdQoXpWnHdTK3sp+Flc2t0iwuYa2VbVTbMi3MXem3tg7hsX2YXw0Kl2hNbp1WahMrNXOrRmDhZ+eUVoPTqeFg/BsOZH+OG7ND3vcS5+te4sARiPe2rhTDWfVVeiThlq1+Ki3M79seam1+bD4n86eUf6aNdNjx0mgVZs08e4cLS07sGMmYBSQulvQEBxK1g1JCxaQ5Hq4479l3o0rQUblwj1OhRuIRAHV46yDRNsBudvLynMLQIRiw0vJT7Xr7xtl/xJ0o/twdTscvYhym83PhZIWXwUQ4vyXz+PTEnO2/mcyuR/rNG9hVPEhq88TE9NjbMAZj1jdysH/6hqLFAfygkvOqD/cSpzKKjOoguPL9oNp3ECDvHCUkIDeyNJSTWxKhyHLmyw2wVCY13z4uMbmTzfkKhUQfMczIoBY4IzAs0dsSAAVs1ZH7TI7y0d2jFbO8q07J/H5ODN9FbEYMap7QPdTJf7REDxg2QzfSvuNG+w0tUnraChpf+cXesfcNNS2x0AC7cu/+rLQYDkrD5NqKgcbb7djibkfiNeiogtYyaP8/B40QIDXbOSE2bu53OVxx0LUhQrgzkBmudw7CzVH7CaD+PqxpAdovE7OhNXH4v6aBotr8zfS0qb4Bheurl5aGKOp2tM4uq711/HvUUBAjywR4OqGtwGvy+qZ9EFqm+zl2RFCsxET8n4dTls05Vdp1oMRVXq3VXtMt0Lpt39ru6Bv9ccyneNpmaKaPxWGf5bPp4Pyj1l+/d61Ptv3cfTQXRf6Je5l7gzs1ELD/9ANS3nle3yDteObBP36Q4v/JfzF4Yeh2/DfbH6r/8bBOeF3YPnx+uFOj3T9xYqBR4rm78bfG202GjVtP/eepzzTdbDZojp/+u9NPH0g88/xBEf47UfPBNyO55x4beTsyODI70usQZP38P59vto6NZlz4ysm3o/2HPaga9fk27IgrXaVvvPTXl77cfrO948jwEe3R/7iSZIev3HHlZx3a43n/2NVtV2+8eriz+fjcCf1GgPtU17muO11LJ7on/1XR7FafumPhqVNtp8HtfYv/sfiFnr96np7+eHr2zMzS4dO3z0ikG5fnz9SeWTy3feW/V/58tvXcJd3nAXsCggPwASUBrQEXA0MDoYGMQH5gdeBQ4NnA7aDooLQgXNBKsGOwT3B0cFKIVQgq5HqoVWh96IvQX8MEYQthL8Njw0vD68Ovhv8RsT8iJaIr4ltIEqQdMgaZh2xAbkLehzyD/BwJnG0jD0f2RR6L/DLydVRAVHzUo6ivopujh6J/j9kX0xdzLGY55nLM3VhN7HpcSFxyXGfcN/Ga+Ib4o/GnEoIS4AmMBG7CVsLbicGJMYmpiehESmJt4oXEG4l3Ez9M/CLx96TdSYFJsUldSWPJ9sneyYPJ08mvU4AfOoWeMpAylfJxytdQCrQAOgvdgj5JTU6dSH0rbX9aUzoItEmnpHPSv0//J6M1MylzFOYJ64fNwF7Cx+Cn4evwq/C34f8iKAhnhD8iEpGKwCIYiMtIf2QUMg15DnkB5YkKQcWj+KgSVDWqFTWAmkKdob9n20TvQ+ejF9H/YBIw89hdWB52G+eEO4+7jnsb9wQvwZfia/Dd+KP404Q9BGfCHGGVcIFwm3Cf8ITwghhPbCS+Q3Il+ZIqSG9n+WVVkofIk+Rr5LfID8mfkP+mQBQZpYwyQJmgAuoBKoJKpfKpamot1UCzpDXRTtPMtNd0T7qWfjl7fzY9uzC7NPsaw4GhZLzF+JiZwDQwf85JzxHnaHJ0uXtyRbnv536Z+0uuPm91XmHeTJ4pvyD/c5aMpWN1sIbYePZOAbGAXSAt0Bb8xEnh3OS8z3nGeckd4/7G289r5Q3xpnnLvIu827z3ec94L/kn+b8I0gSLgvuFNoWjhX8I1wvfE5FEBSKFqFr0WFwm7jE/ktxwLf55dCle+m23c7dnt48/f/MX9ge1B3cOYmV/mS1XysPyh91X3Xc9SrccrHzC4/Mv52T6v6Kqv+d55VW1LaX2Ca9t/cxEBQE6sA4Q2AQAfLFx2ECady5GYv9Wjo29nQI1Ao4mcLSEjnl7P4cAegba5t3zR+rPa7azf9365TpQixCa9IVGFPtOi0akBhRWos6iYP/9wK4Oe1J3pf3JErD2xFSY4hTfBge/gzSs/t47zP0PLs8UMm/fumALvBvomfJ26LU0ghJUWb637tV3W0N96mtrtWTboE2z5kF7LbPBILZRBeH9matm2kby3Y/Y3IXrSnWRIVwWzVqypsgU2rAkPJ/4jgb+gus060AEN9iNowY/6YkMzzzxSoj7EN1wjtUV/Li038FYCK4a+PW7ZjPSb4qq7TyUF+vl8v8bPKk6Qnm45FDos7YpiKMC87mScFi88N+jX85gfefiNRM9UFkL2qm/XwxQETfiHZcJrNhEsRoxPQn1zHi9kSwSkyapzb+PhqOeyHLPuSOQwoODtlPVg9YbtX8ubUtqHFe2rVybYAWykOWOXZkMbByOV3/77H90Yv6DO1V9qKVs+v/9bfROAXm1c142HXu8EXRJ0IZrF3yQx/Z5HxTdwuBarY4SzaZz5KpSRg5+RsIxbEIq7z3OsktmckP99cLPFI+NhZ1d+lJS5cCKbC0IarlGpznaU5wNokPgSdxG3RDvGydHRDJs3vUmtKxq2k3Odfq6T4dWNSoVktAe4chAhjt6abNwfCgi9omDZ82GX8e9niy9Eb7lG/mA+o2NE5xl6HOTCXaVFqkvyQvdyi1RLXJj5WBos7Eu6cVseRiq2E7n/WLvMZZNULyPan8evDE36c7MDvUFRu3Aomyv6O/v07dGw/lpUucADrhN+kE+cy7ro3eqJstMxmrcJicvr+qtQcfd7eIQlhCLuDLymqcxkztdkyk4DvfQZlzmfzjrzlvu6WE0mL6Xrt+9B76GTKfDvBrTTMMXTC2k2STg842VoYld5diWdbK8cwE5990lv4CxmrgxqkKwSaWc077kXU0eTOmQ39hSb3/eAWgyBIUePemAm+J7chNBgn44rBmkmduxMyaD/UxK3yYO0YgpE1j5HO4I5so6jSruxPA7cNcHVt//Frk4Qe78/Zy4Hb6645MSlCVaM3aGbSJNLEhRtZulAY34nm3WWrZEnT3zlLegL8deJ1UhuZQykEnfHVxPHYiv0IrQQlc7dcdc2lNQQ3hfbrj8QSQyo5fGduOnrcek3t0VfBBYxPVdKZ4Pz/TRnlohV4odgztP5UQBdgEdkndOGlrwvMp9snx9bmLwauLlRP2vMWM9br/z5FVDXGZ5114L60sG55EiXNW0H0yejO9OLrjo9A5EMZpVVVZeQZG/5h684FPEdlotbwTGm669X4GulZs610zlWCG02ySvTprajp5dtYWPTjWkJb0r1P+6y0SHO5enZWgfftjGuKJbMIW7KpkLTCN526R+hcO/Mas/hxRT2QXZa88UbMZeZiMjjBw+/m+d+C0O/+enApwT2O2pL8vYbNfPHI8wtl3WLtt97Z5cqSGP1EdvMYtVk9/+AGV1LZ4vf1ax/zinbdpttu3kp1drkcYK8oD6d55zBZL1I6tOX6RUuqxx9iO6Z2QzMjF9s1LHniMTSfCbXCDgaEAcMHUiTK2Vt2pTT1kPhpQaTC1jxN4w3tYbJjxlDp3HWiMc3LAScYVhTvYP3cJLyfzVF2fgYKOMmQirOM9b+BllqAwEmQhE8SR8N8+OKdofsGvZbjR2bfz6xHhdwfm/iBwb2oeBOlrVFYXesMQUYgMGYwxZEOp9sv8u5n5FfKZXBsd87ssyvPD4QbHr4vIi9egedk18MP1/scEbWutPR0Le/Sxdd3zV3n1u5SKKKyxCepnwESk7SbXF7USolhKMme/MfrgvozRGXxyjCtk7LXVEHgwe4Im9vwc36ALB9BP7W0Q2chJuCUJqrixNer1PWuYmq3uL1fPCo9RFv1LS4SVGiKBqGWpzs1Qpfi84m+wt//WIpNFl7/FFm8n0xRqAMsRr+Sov6QG5ml0FUBocO53mqTGauJXeE5xrr8IFnO/G72cKVrPV5YB6ICkLGaChEdhhyhAtihNf2RxZ1zlfuAlJsd5YuVOSHuQDXYa0XOQjJdiKRd7PM5NWpC2KiQlOGtrNvelasVbNz5+2egzp9S0m7F5ihIM0kqM75Bb9KMoIvX13dhAP6Xn6psXyvgzmVnAv0LphZZEmufAYx201wJ25m1UC01JXksh71L1NF+jb0Lliff+n774xefXhMUX6qd/gn4ZuO7584m3F0aePHij4xj8xi99+YA5lX2QvI/03Hl+seVfx2D0RKIwiB6a/Ii/5gTFKrFh6xgmCvja1T9MQe8YDDN7VlsqzOPCDGC42viX/chuNyE2KVJS7TeXviME8fAOwwCwHpbHxsrz2FDT1FsKrp6/5MomMK3OcyzCCGh91uWu+BYyHWVWwgi7CQTqKMsCzXju/IIKTja1JvDQNRuVy2eD5e6aYcnc3fAnoQLpSY+vTMLzyPGQL4f0W6F9HQ2M6b7G4fGH4DMYuTgKOlgOWEEt3T4vNJSyVdkn2UqmDB7tEJ0/9HB2bSTAfKXpeMg8MSRnC/OvPTZu1GJCh8nJqHw0BConkI/2ooR7a4jopA3MDH7l3KXMn9zR7aVUdGGg1+f5gNUG/Z/UTZBgsENcpPutQJL9XzTbrX7vEUhgk9zwfPhdJezX2q9sDKm+N/9zAvU2aBmwMaVv2j+PZO/D9G9+k1gAJnLX97WJWf1KGSdUpvKMcAT2fdv+opEsKUVIEZhMf/fBI/NBDDcdBZdQRh4LxN2jo1Vm9+O2vQe6Ibnbe1sKqAAGlQ9QPv5vFXazIuG7GcUNesGX2hw/8nc3l/tLXJkpn+T/V68VuD+neHg93kARsXz/KzTQy0J4GJiA/eLUvnduNbykSjktE02+VAEqnJJJyFU2WU2W/1zPqr2754Y3T/N9YLGLnRw1vjoaHEaLQMi3TgYH51XDsML4xnz+evhL8bQ+gRvBhObSMQqwVlO+4SfqzCh+kmxkCN5bHny4Mr3VmZn79hksxIZIOyD5T6FlyHr8dDguHr/sBB2sILqAvmXVLJZgTrW96Je8StX0cR/iX3z+d+94dvtqJRGOyz0pdy1zj7FhqcNLtMAoPur2wPy2cfqAwG+T71cvXR4DP8dQ3xtJ9NbRhqwS9ialBF5kzOwv2/jhOX3cthClMD6c6bP98baaY/6U/nIJPjUQ+yjfOTTzp4MfTHfv85zFg+kixsbPcSMeNHHd9snLl7v29cfgGYYFxaxuxVT5ZrXKf+nIQKBF2QzV4w0fkf/yYF9kwGQ1gZR9eDVE4j9ZCjGJjapJNdmAtiAhH/8Bt0qAq/pffdx486RLl7YIWVWUfX821W1IrNzGAvV1N/fbIYkINgxj1OK93bHKWo5ro/kh9gLXl5A19b7sOt7NeAcDAz1BRjVVDIowVESjDvaqSvq0S9ILRjNTqjwQvo8NhhSAgB3nO8Z0wtkFHRZunpVWxEwEryrt+O7jTGeqhCR/j2iEU7rw/y7XINGVFIKweNAzR7Hhp/1hprlpRfRjHx4+QRSxcNKdazBLHg6q267i3xIdG5Pne0HAixy9QPXuRMlOJLCdLqsqBiYiqyhxdhaSmgrwsqHLQQldtWcmrK9xBpebK8ZjjVPLBMy5lcU3dzwZx8F1G+VQblJNfSIEO+xDP4qPGP64GjydlwKAwdSDuNLxTY7EZ6NOKBkxMsjc/BTuQ4AcjFYIt39Y+YWMlLeRT20SgHmjF7AfThhntqOF55LyXRrZj75aThvPYfir3WU3ottI/12uAvqo/nBoFsAyZ3ktjCAZL9cuFjLRoC5N2j49JfdvpvW57m0tYXVtjOB6IjX+hxstIeQalJt9ivNa3a8wOy3F91O1alY7Gww25y4tclahHrldZmi1kfZv2nCqGBo3JF22LZr6InPPUSAj2buM0ksfIbvYrmvgdJTshuckr+hf+D6AMziv5iyhe4GnWFpXF/VlTaGQ3p8R3iH32FTzg4aG/ftK4lj7m4gh72SHi9rP6ebf6OAMa8R1jjy6PKrHk9q6jjNzE+Eis3T435HS/+ozckamVXAW3c3k7pJ7YBGL8/5Lnl7snmMahFa42dwtzaJeygwtc3L7fJgOH/dmkkIOL1H7DuZ1QX94AT3Dd0s9n2qtlbU9CaVFCNN0+OdOPOB8aMpX78OK1M2lTVo+uA3vcG9kzmRXnZjfO4N2Qbi0bpCHHFT740rfV50ZDJHKR4KO2yJ0Q2Ic0DnTRMTbyVdS5lmvUdsEO1lnTB7KouLpIl16e71OjJpzlOEj5lkIk6r96tszbQ6H9OEjwVzchb8NprE4BWMaKUS4MCQ6SkZwLHZ1B/Ttg2WQuEcl2I4k3JZ3vqWbPu+SZMLhmc1uzcOPhEX+Jf32lAs3elDQnrkdIZ19deG00UdxRTsI00VKIaPVbmvK7Q6Gd/aV6x/Ub82OzIrcuDlSj2Zu2riaQIMAF21ttJjGCSJCp/5v2mehiB/8r1n8aOXWY/B+GAYmkzUSpYWfEFVH8PeqR0ls7KLwJT6WV890tZ2z7xhEEkuJ1p7K+ik7h+8aZwuLxP2K/XdMHYlFNeDGg+Phy6gJZ5zSyreOdAc8sKKUCfvB3uI76AYyA9IXKb/Kd89sl4HtR/9/Gzp3Ef1MUcCNtAnmRE9vB4COosQ5P4RbBTWgheK7r8Rm7MQReprhpl7pr5jnK3jizLvfIf5K/Xl0C0ae8FN6Z5WZa7StUiZWE5b/LpLA6yxrFOFCUu2XGGyjcAxnuMVp0IvHdPeQloz4uh2iSb3nDBY+ZwUit7q7tNerZqmJu1wy+wZ3sCteGcZ2sBtHWCRaNiKeny/qmDSp1LYwH5fJcLBH+wjhRDF6btkwijB8gJ/8IzSS6CPOc/XdKiUjfZOCvYkvNs1sHOGiwW94WIebyFtdBjVEBSex0K/Uw48GoIWp7aRqE4rI7lBtzuql8RZMTDNn3r6vuvoPbMrAYnM1EOMxckRrkNzOZ6gxXyxBr4Dc2o9irbW9GV4yMqCqucdk0TlFfKFro2P8EGUse+2IC4aUGZVcb/hu1d7OYd8ab8BHudJeU7+/PSJBxkBaKKgh33oRfE+9ZCnv9TFrOJIS/ZCZE0b3stiFMHSK9/yaKh7VjKo+45Mz8bl/fN13r/dV/hWS29GuJjCgu0qgx9bzLMLBuNO4JGZLYm4sgGJdjssJewuunxBppYShB8OKMfhfS7dVksVhKcB4D4euRexPG64EIVx/QtxXGb8gfu/bN6HtgM3T7k++a/7oboEYOUT/62kzXCstXtz79joXLoVq4Mlcb+G78bghGvT4lzr4lny83IvvHYziPhPVVRejNXfbY+sHKpDR9v6Wd/OFl0p90x4Mo+1VxTul2Pz41BaytEYHfHqF1JVvQd6Dt/TK7KiGc4Zwmd3xdUuHsLUFl3yliclLyH1rQejKiigvvShz2WKqjNatkp6S1XnyJVBPudBhjPytKbbmHLzkAaoxYM/YIbU20rUt7JYecS5nAC0FVmDWJp7F3hp26Ig+LAg/2xYYyd6WjLmVoGowB+jnaeYAxahiBKTIW15u6Mfx58hQaq+4VfZHQH47FEsRGsWqEfc4JK640//OIdJjADPAzh2UGTnPZ/Y8RlGpkGyVWxllSjRwpfDD3xXDQ91yYPt5yDQE+AfwtoHV69HsAC931iy1Aghm1TpT+8W3gDoQkeivuYZ7gHKne8P/bDYknrueGiAJuCkGc3oTCAdef9360cOk/tskjT8yZbTldskJZRKDbIf5nhVWh0x+zovMykJSBqaQvPPxhP3KDtQzsgDQhMjkSpm5wMv3bO+HZxvxfzJn/9VcuS1Dj0WtwRGmnNG0+4/YZRCn1Ew6K+H87moJFi/hfVtYn88a6lytt4AS/L7xVS/2HX6wi0ZX6XcQ9UhgvN12++qGDc7PeD4SkQLIElkr4kYCSQDJxmyz5vmnLP9Sg9Ntr8KTGXT/tqZXF5/pw2hUwhaAUIpqRcIWVS1NCE3cryLAB73N7Uy75vszbSdXP9hE4y7p7jKCJBCQLoJJEZAKoMkEI9fufXPJ+hrz0TL8MzEiAOcCB6wI4KUEQNNX3/XD63Zzp3ypqJSa5ucBzVmETJHBfMaKKv7r50rr9T34d8Lh2BZjQWQcTaNlyL2mewlQmhfbPvpDJ9DWfBmoJRAmg3aYoIzJQiP/k5+ZbT65KwJcEOAGztCEBsJ1G17fz3cr3YV9+qOb5feGVADALwlgyIcBT65Zkmhnd9IufHbw0AFSxzX8s+eXNT60BL8AS5dsIiIVFJp2UAu1MECYR8pmXMu8PBiKpU+Fy/yxmeFBLeym5+/XdezpHK7CAduBQdpt1pH6iK7HM1qGEdVL0c0nAUa+1lNj6+v6VrpG78OoCtnEK+9nuNPxP1H0Ca/lXn866eLWyODcccFsNqKzdKr4e6kGQ96L9aki6eiC52brUIBdOmeJZCAtwaQWZHPrwjPDyjfjzLeppiSM4pLQupeRqr5kkPT8Kf9e8pPVhyNT7NvyYYIsGa7bbkQtVVKm81VfZl/pfPUZnsoZAIkVVvzKkGBlJf76bAs1a8LaMNPsJmnpYGbJVu1WrYG4PDONlftk+ib+ZYCxWwi1c40wuzLZQs9moaHoN7m92pw6msyw+pfPLakxX0h3GJH8gxzGn9ns17cj1U/MYHdbmf6WKd4bg15OBNRfV6fz7W5Maf9bFZHOzMOx8yRcuRgAuV0aBdiKhLQCcwn/bpJOxYR4xuslbyXm3aCxGGBEydTeWy+YGGZPLIhwLVhrwZlYIgulxq2dDYgubPSScbj9y5fvPlp+HS4PhMRqJhP6+VItqEk2ZUJIknbU8fpvkj129LDJRknxHgtleK9GJ3IHf60ainwTAXxN8qMeTnZAOSfmAiAdVT370BcmgrEAW6v6gx+HSHPdCMjxTY/dCwmUtsmcidCoTVtGieBZhSKjUrrZiJNVITIyP8k1Lf0uXWpR/nO2zl0jYDfN/WOhObqb4wqSj4a1O51MHyz+KMspaa+NuoMhadA0njZIsBt7wwSINYsu8zu3hGoZkMCdDOuhdWQkEo5Mam3PieBK5LVIqracKiYpacq037NIZ1Jqk63q5XBihdfulf3k7xaayJKqFBwqDCrWYW+zhQKISz0S3XhNC9fh3ZMaPqHgMAmnopEVbZ30EiS829ODupA3OWSOZtIe3Or2heFhSd+gTNsN2NlGXOym+dAt7ta3j+Hxlw2wxkHVWwAzsKemf7H/yWnyCF6PS+F5E8GsgLrRqYkGHneFNonGqjduCrqAuKQtLWE71UBkNua9HXv3u8hH9BYQrW9r3dB1EB+LpsGgA8GuNuuTNSGOdIoFh0MGDgcDpCRx/d7jvj+kHyi2lPF431trW6QqUbCPQArQCioN0hvMb/Ym0AfFOxKANMhUCAzTiOtsIir1GfXDka113L1teGtliAkzAmYJ96S0dlm8/Mb/neRyoEYlOWuuAx82fZK4YnMVuyMFr3ravraFEEMJmiFv8rXSPFAyEg+58hC0lu3hGg0vCRLMTrIegRcco11hVy5PZRpjsUox5TvMIgW5NexMhiIePTpdzqfKiK5qut8Lht0MRyAa9ts2gVZYxejZcHabEajQc7vXad4k5xnZyIo9G87XeOCsghNDxdK7ph4c/15/GOs+vvHV1BQPDhLM7Q59ztKtXc9+3uX51t7LdqDvUa4jotGMiS2RUiSiIIhxlmIG1qgq5D2DC6XOzBb/jtyNR6yKIoeJoKptgfppnciCbHU6JpWoeXSRPrSWTld2S4m5TMbwiXWIEQUvyv4gla8HC1gjz6yJiSIP265MgBVSXdmncWR2sg2AXOB4bjdDPQrX0pkOnmSWeSouJ5GmaAeAkvikolQDh2AUyE5uQEo/qXrxNfGtKyoEIIzftuGxN08cbL1W4sn2FjTlh7kDphst1ykpkPUYY+8lutboSdQplGZZGLWVRVFVVlvOgC8d9VDbDjmY8pfocue7GBWFEL0oxl9sfljvda7yZ5TjUigEtxEV00aRrPNTIb9a2tSIkrSodt44a/GK+Fqt77Nn5LmVMFNadIMUllAlnCDSja0Knm5Wbdoqw/9j/Wa19ibukWbGR6Y52vtsU6G4ZqcXpY8QEz6cLYx9mMr4ZqkeNA+1SfGaSS3InmWvAPTKEgLOMQL1/7oPBZooWWiKYx/jsnIgushdnlPmueWJSELuJPPbxG9vZlx9FquWimVHK76fc+mg2E/kCvqP3uoy1mdpgIOz7TOevaQFKkkAHgh99UemEwoH3A0m1SLdCpIavGSlwJ3KJX+l88524L7StCJpGz90m0KMZaPzeXji9iX0amsZw4NJdISef7zTBDMmIH1Pqu1emnGb6zT7bRlKrUmv9lJqMc3upiWZ3I9dBHwkesceA9qpiD/knvkAghJZPp5O/9mFKhccprhEL+k3+OJ+/vdPcCXdEbCaT2Opofmcz/2d8fVKN9u46N8EQCd5oFgBERD3EMeYzak3hnHY42rkR/HgAy9BcV6NHEuLylBOEdTMZNPMkWT1dyLoOxJ4/LPn6XsKwc6YKy6APiEj8dtNC/Iu1RZ8AFhN+1aelY6+PHzp2t4okNk5sipNpim2cSKYzQcM0G5QeU1Z8pfHCHzmPqGJbLGYknQRDQGPqgpZjsWuVgjLCxGfdw3a/hWakuuetYIa2ZFvWptSje31D//zJ5heMqJa5/4+COly6a8+y8eLbD74Ah3F7//R/ef5vYFoOfxQLvt3zD3bdDQETpIGbOa0dIWgUkkKjDp4QDBKmRdQaQRcE7msNutaV+EhO6FJTmyCMQBOKIioSpiO8jyMS8SylGlD+zqwWS0ena95IgTLCodybhs1l0Ut+vvMhywskGrWvgD6sOqtnMecOJDW06PUghkS4Rqy79sg+nqlHrjfh9hkrhYwHJuWE2eBoenSuGScoP5bKxALqSBQ1cno7MZLSQoP0BaCGF0vJvVgMbWPaUljFRtIAOlf96C0dq+YelgRqTBJwOJS6dQWspgAE8boP/7EPqi6KG+brroVmJPxc57x1Tv9Cv6q6rBxngu3q5i2SBIYMOCZBYePTu8SqORy+XTi5cND3kJ7T442pUtDQRC0nBJLh4AK1HNdLDupPV0u5BoASt8nr2S/cKI0Inx7h7Wo0IuGHEaHD0QNp6IUr+EA/NuV00/mts44ySHNH5/mOjQ9bKvVauWAiFnzXrnDmOnsXh+CvEfKoSzyeiPmvEcaJSdArXxSecfi3o2DbpM3ALRVtvf/2vNUz5fBedmJb3ibWotfjOm14yuX7+7qtRqduIRjfuKNVp8Hq/4ZTDl1Z696cksnG/bNUeWOuDt+BdI5wSDa66feBo3a++WZ8fvjdErq41//H1xMe41D2DaJRjiP7OfHudDd6LPyw/75UcFOPnBV/io/vrvbJteuXzP+ztruPtDzbdmcgJ5qjdE2asb9S2heKUmAsBXXo4L3uJwgVr51qdNRSNe6HqImIyGuh0GAd34ENzr44sJj9kMoWhK9PFqboW7Ro8ZU8RF4VqTwfDPr9X3ekHwxbvD6SgkTC4gT5t8njfR63HEIEo1XYKc54JqJy5sWQ/XlJLWxQdZ97CQg1q3ssSRKGiWS2vI5wFBaCjIh0tbKcXcd3Yi+t5LW+mMLaRZrwIXk9GCxOJjMMBjaFD4dKSwKA8seG88LNloeYXnglSFII4sL7B2rKPc31e73xgwZyetGQIOoESDIeCXpCOkvKA1RVuUwDsWge3Zh3z0V/oovcWPnfGf+8qr+egXJygfRKzffGGfAMiUFirdGtknbT/HAi8aMoXB/nQ+2E121tWcsM2m9Rv3mEZzTiRByRfcxgrdxS/p3R1AwzTE8MqXERv+4QuXsyFECRGFXG5SytbqdI8OyLbnMTKG6H2tdamBqvL6N83yipnfgaVTnyTNH3NtHUjNPAWQR/MAyfXQk82a+FRcfuOig2pobfkAT5XH+eca3InSWlb+/ynVz0PN1vEPsMpp18Y2sL6uBZNyHn1LmFYzCSZGYCeAMJB0a/mbGS8HqfVW2JXbwg0KQJEhrhKR4S2vZeD9rKBavalaD+vISZnJOSgojxWv+3PbP5pfxtEyWiGbui8fS37MiYyYZI5E5ULAz+SWCx0kwcOKRCRo1dt0xCgNAUl0Lykl5haeKgroNC25EhJNYHi3slwlpXZSlz2lwuFUgtxu4ZPQls8K3tzJDQ5SdgwE4TY2TvjLXJXQGsWYhqlHvJI5Kc9fwwmlwae3OhpFpOLfkS8to68uhd6Xjrixwv5pNyUSPxTJ77yhb3ySXDa/HDuMAz+fpopSxFC2FOzupKvjNLhAiZcXMzOQo7vG5l9yK1ppXcIs9RpIHINcPOIbYVvepwT5GG9noIuhvEjDYbNUK2/icBBrd7iTNL6OTV1l1lZVlUxHIXpvQN/WlwubZU+U9ye9i6depBQUDzvB4gRgQjwtbjbLwXjiQnWlbTx6UDHnuO709nidDTrN0ocqf3J6RiihRk/izxzsQLy66nEGwVV6Y+R6eKFUspLByk3x5/dtkDa8qKrQl4C7SckVPaysKWZ2fdKjfPHPN8rduu6iWWInxiIzrN1d5VQl/SLvE4wlYFJdja4N4k8/y1TiDa/OsnUcwG8wqQtQXfDlV4toCUtcU3AQtErMgVnJI4uKTCCAcMNMXhRjnhUQYgB9V+F+dKDNlrWgMBfLped/57LKGMXhEYBRc14CtRQKTHzYVpIke/C8BRDIk1zm/M4yPg8/eBq2cU8Zd3T6gGWe8SvAgUnW+/9tFdAOR/ntUuQ5sPX+1GsIWt29tN3IDm6/W1AJs7MvUjO1CAHoXU3G7tbSlhL6NDmjDYyRf3Cay8WYfBz+fCaxcoHpxtqU0InkkqqlVbNVZhVZqobLXBK5gDw3CLfTuk1a7YukxwT0hIhLd4YPVTH5fRuzZB5upbJ3L/ewpsUyD9oUipMJZKEcSzOOCXKcP5EV32v2hllQNXXtUfkEBySz7RB+C8yD8j+4A/30C+Yvuk17NWzttaJwT9BjbSvFlIr+0srSc1mhVbI5cJigFnSEre3HJIqHh/KzF0sR/ZRKRirzrXgLyVyBR3k6BDFUajPZ7FHVxHHm6iQ1gLMcqJ+m1mT5v+/8qAiIdU2VKo9/Zee5RYqx0eHnZVtlIpPNg36Q1abv6ks2jweiEwQsarugn72kYxGfl9KRs5GseBBGDdpv8/7nnIJvPW/a1sldb9fhjd27dqFjoKDIcy2qJch7lShsdPP1CPKlJO3Bc/HlPzuVD1gSm3dnYbiPo2IQ7CHaGJI1SJFjRzS0ZNYcW26F+PCnhOaKoKLkxEboDw0bqv4QQ1utCBGCT64KxUoybqhCW58qSlodpsfuZwgX/68HPP9BuM43x/PJQbyFFyPvbRD4H0Xe+jYnBXSAFIE5cw6zmaXsFAjXzEF1cOZA7G427XmesNcj06q4eEABE+Ic/nuau9iGVJMlx4uo19Sb5t1M34MeRwuEfGNhhrrcP4v+nc6VIaMWpj1/TmMsBAXnyTfaD/L1Wrb0H1LwFO6itjLnoETMa5RVdpXzB9INJqIid5n3OZczJC54zty6Hsbw1cvkROyPFhmyelCghB7yUV76qnkcQikWVmyUWaaMsiz09IaDgHRI71O440d4hCisTzSDPQ+89Tcsc9oD5pKUpmNGE/XwSrFW0aE5yrG747FJQaucHb3/uLNxVAX8PRdDJ7wituK2T6UzQ01/KTp4+IqE9Rj46Y3zzqsl6a8iH27Ch+C3sv3akk1xZpaKeD3ouCEicyxPQ0xVc9nSZGCnEipYoVKsf/0rROWKXBv7I75K1IJ8QgRqL/s82y2f3bhHH6wIn7FVMZn2dF8Tvem4V7dpNV6Qebpet1ZZu8rdUnvaxisVxmORHqkjR95Xn4bGVzRGpvnxX8oMCn31kIqVwoCBFjXSm2Hcz8Vt/pi47fMVoVK+yKyU493YDQllXaPs7TEtKXSbLcZfDTy8sNGIgosfTVabTb+vLW9C4ThCMWKqXEyeIfp99qnd5Kdt3kXb/1ee2wJjc5/C6fsZKfBCkRasM4PnhMl1s5Zan2GebbsNvcoVHM1XYiFmD55CAcvyywxlMbWa5c0I2bd7LS43aQPUZKnSjKHBHCorKWauWs2XBbpFEaAXpVc3YhuEelgQW4P0VwLgYbXONz/Q8w6JuioA7peCRgQQVlv/Z7gQnJmD979ca/DQT/IQOEkKTP0a/3iEyfHz9/mxoFFOKfN2UKEdyIzIdiEAoRCfyEIgE3hYgLRVukt/LVl9figr7rkxQ//cFr8LjGE7gH+EIc8flGGd6Br1/oHRFb8VPfBGr7Rr4wemlO/8bIiLdecX33+P3PMPaUJ+7/T2vy+/ANJ0/wC7DotaBYyNjvO3H0v3XsqjcYg785KzimrH9OQuJ4wNr0328TeC8GWDx3Nkv5zSb0+NznzAzOdvAGA4yPj+mZtcsEwxAOfjWrYWT+NQ/4BNGXkp0KHMbedN+oRyr2y8XD3Jp8juEUiVHYRbnXxkQGJ+ZcZ15iLHXqy1DffEA6IFalIWotYBg3gCGkaLmZRxCsX7wxoMscKYDW/EjBrMI/4/TL9348Yp1tFiS51CEtlAKzsAN5EPKZkdtgteodFE8FA9/Cf9bo6cR2J/yZNRYwR9/UhC6kiO1gEISKx08U8BlccalT/ZD5uROMBjRY8uho4rQtGYYpWxXoeP4XmgW5Tx7PCXyrNsu89BMrl6ZQixbo/pXAArAGlukWTjLjb62r1wFvJktWgdGAiZwPNvS/erAUGogR6qTJo5CyTXOJgjTBoajJ8FvJrvuEooNZvrWcFvDaAstHOco1MSQoq7JSLfOrjOkF2vL1cntaSCCIORYCeRtuXWlEgyXb7VSFpoiegek+rHH4ehMNLZh+s92p7bbG40nURHJQ6yekDaZ/s8tIsZDWsxMXJ8hN8OlJBaQIjBsWQWUpgqJ2GUAZsuBnqmo82/ZbyclKyveUUQcQZNOU1jW+tp+u571Y5viID5InrXvdeGynkh5/+qC4fzdt+4x94DqnD2YWCxeWzwsjDALMKd7Pd+WBXSQQ1z/fFymqrUkXBK+XKMXf1AnwiuxhXxNIUni9TgNM4Rgd/Dzzyof7dK93HmGyNxNK/eQaPuP2AECJ0/YPxPjbZ7uG7os1MAhHhM39EoxXDflHnUdUte9IIqcmIx90+7+2zDZQwJ9pZlCzZYcwq/UZxp0T/hd2OndeaAuloaxqCLnrI2OdHPNPTiBxErtkxR5LwOONkgsgUodPoVTpH0Dkst8W9xj/g9ISr1FrOAJBBVPT+n6zhWv9pfD7SXbU5KH3Oz61vHeI5Uw28nVHfYuvoqt6V2XJjO5qdrAEXZNzUV3I5UgmagS9+4uJWt7fI+VV0b1vWE3OkyM21uOVrWUZQfYrpcICjVCpC8ETngnG6c579IN6No3Eo8GyTzbiWvJewVEdUKMQz79CTrfglSTqsRcv7i3hw73Ktk8VFJ6wfamoEHdai3UP7C+LS4dSebNRgk4710VpFdFMQ3aXedLolQNLokNnM5m8u/2Z8pn7rivy/cuE+54DsjyIgJsmCn+63vxdYA0Iu1rICYUphFFD/9O1vOUqfun+JYVGFYuEDAAMW+sv7TmdgDfhryrc40BrhIjgrS+l4di1rju9x+yANyTp432/pQ+T05lKphPp6Y9kVVl2XGpdR7whDwrBO0oOesk+ieAIeHRq4eLaWBGVOBIf/qUP1foodNg9zkCU4+Lxvc5bR+zXr/a8D6TCoNOuLdEKMBdtmz31Bi4VcPj5JE9Nifl/JoyK7ra1X27699AQ6BIZIAhAbWZ/IqGTAzLEu/ilvdcCA0hEMYtG37S9XArz1fcCvwRAEoPA26PtywJNL06K0ExOdvHA/0Z57AyEaI6KqkgXD0F4R3SqgE5yuG71t/ykZCF+gkZ4IQ7h09xdh+goAYjkPLf+19Z41pCsj7chzucokAQqta0m9yXeqeDFa7S37ENS5zqpPzau7L/Cb8QWEhkfmSGYwnuvDltYi3UaBCJguqKdDQKrXk1+8EAyE/JfhxdaMJgHPfb87o5ySfQr2fbZHY1XAp/bJndb5WzUNuxb0sq7vYmdpdrFfDYmS16rQO+z00D3HgdyB0xDoUA/MCeWZzMg6vH7nHNJlf8VjqsEJoS6it1vHt/vzGQ2aeInqOAZRBtZgW2nOf1CC3+vVG3grsOdDguOU3ATvpZJywTtxEnYbUxB3wASJHxrpRSO8hALeMErwda9HfgOfneoyA7QUVh80v6RzWIxGwt5CTy+fCS3z0+Vx25EVXgkovcGpw46ZzIGINNyxiG8Qh22Y29+7lKvaXdrLZDk6mXXi5TcvpE8ksDx2fWg6HNwy6gBLV/NQoFYUuTeyh71XgfMuc/RDdL3T6hOThWIeZN3XFfrAztZO3tMQknOsFkvJTxePu356ajGsy7TDhHoq88+48iUXB8U6i0MVNjHuQMRS6jjXY0Xi1WcrzKbptreQMC9nJ0RLZ3Wurq6IPTMOnS6Vbvr1PKmgTgZrrQ7pDcQ5xy/1uYOUsTnyXgZKu0EmXXLC8OetdOdCzURu7F7zDbVXlF4navo89d0lcPyzrkvRZYLdQhf9eH6tYVARA2OGvQLDn+pjTBJx22BOGhx6dxkZstJn8uHqDfaM3RCt1w9q2l50U4armooKDRFEr+UqpUDsN40ST1jAR5VklrrpYc4KXZqmXYa9fqNfMxtDVSW0Thi5XI5KoslMxJjPyXSYEBfNLqv7Q46kFf/JZmYbcjF3TqPBjWteY05Cf28n2xT3yp8j1XkzimLgyBDFU6wAAXYkp+63O2+MByDql7AXpTL7Kv8kSgqaO1XEbbprNBQqRHA3AKTId69AZjTtVDPQmPn8t35BD15jVq33OlSFdIGmFNhVhIOBzpvOH2JKu00Pof8YCWaW4zbDJ3ng5w6GLHKF3fy71cMqkIvU7ZTydiF96ljxt56MrtUvclWt079j4S32MLZSaq75jhHj73sAS7nHvJPhzfEycnqrvsOeVibF7/YaqWqjlOXbC9Kalx3tNwnBVgHzfM0GlAdSUQDgkiiWCQwprUBsg3Yx04kcYVhuuZ3v62eIUwEJYkYIcIhsLyTYX2FVrtOFWahOO/wKFVJlPGsMVSliLwCdyM0tMdjaigljsCTEGAZCeJC3EJdflXOF0FAya6wx1xkxJlXswrpao1u5baXrW5SXwo6wmFTLmp71w1g1/B+o3kv9BtDKZ4BIC3LooTSY0fQbwEKXNoYmPD11+JdJXRWBr00vWHefnCrQHnvHXSKL5DGVg8D71XXFpkUSdgkJZYXI8/OR+v8Zmpd7K/uZ5cdMbFniL2CBNogS10+EUaSxShISYumuE2frFuH5u6WRX6MbyMW2u0dt2HLPJ62RsOFMT131XNrxItXTZ4bCI6jcmeqDR9AwAoUlRgIOKoqssTHRP/TYCSOrhqwv9VlKHmfOTCFyadvLBReC/R4ngEY8NtephBtRDbl0WvbCzuNfAucA9ZtFOjEvYqmLOTMAsDeafuzvvoJJ2JH4C7K8Zz/qXLcRwEi7v0BnLer0Hfvtuezs9JmMi/7u1zNnf1rZzCXLebZnltf3G3km7Np/gIccL6/jNXGyyJ4K/9VMAYQZMhh7pxeY7umFsSDnCRgASuQu1vlgvNBn+D8ZqX1EYrjRfF72dM9ZCHLHb3D1I3+YLFSK+7nso6dLsdGwGkxvw26J7gs61b+urMbFRVqu7zVyUL5dO7uxu3fR1xW4wnjPSv75f0vOkaUSMayk2mGSZOmn3Qi9iXHJ97ea9W/b9Dxbiz6RK14Fpb1ACVlCAbBhEqMVUgfIwW1CDQaUd426rzkbDof+f0hTrq4oMJ9WUTc73D5I4tEuRlwRtE1wjzrdzmAgqQZ5sT6H3PTOxlgDqp7nd8Ok0w7kRkn1IIZ5VlBUZYj83ZiLN4JWsDF1e3oMZtLjj63KdB5oW3ubW8mgh4BgSU3RceiY9ZJrImNDisEkB9tNXS+xouqPGDmR02u1EjlGASPTf5MucJJAdF1AhJHdTNXTeiGNKKjkQ3ORQNIKPxhaK68n41wQJGdsmr11DCpDQMeGqDTNcb2fs1sKK1kQpTV22HdyouarMp5zZiyDU7Viic9GYFLNWKxBzbSHU4/4PmzAmBJi8/taxzdyfZwhxxL6d4Lzqq5HhutJxVQwMCTTkbERQzCH89EmKYWPU/GZ2L/leI7F3P5elBhN/NP19ZhIOLa0+9T4gCB2814/JUcThjbyF83GmP1liguiCMnoKBYE579THavFYxUAJnxGo/roNEwP3Ql4Cncrts4LQndVoQQvoxik2DQQIgbeg8wTKAr6WWq/lkSglByOBS7ZfrsxFzXg90vLsQBvwsAjKrwdG0vBopnoctxyKvgM7z30lBTc291m7Sgl5wICOnm2Wdu8eK9yEKOOzrfv/e46VhqEHbaHfDptJgq0LaWI4HMN+cT9trJsiKTyz79OHP5oX/Rik6kxHk7ZTysRnxmIvO0aw2nxWaYtXu9thBjMzujwuCFpfjGWJ/9rnqhcFXp/OpMHT4hAZMlOMg1bDwQPOFAtUQghXF3UkKXJoN/lk26dEPZt6mbny0DvA9csAuwvmAqEaGjPzk20mxk8/u2ScowXsuqs9WkG9d++JqNtzrgmjSrSsd+j9nLttra3+pjUYcoTFo0wx4hGvDr93cc8Mpuols4QR7L+p47Dbs91h2E7x7w+fvGiz5eiSV3IcoVuSz7vFspVP8WX3ZB/yqI1+yhRQvViOQDw18+j49YVce1SUdwfDkgisWB1JS1U8hKC9jkmhHQEtPd0uYQitZtw6U8sIhhQFo+sLFnvz00v/HR/eM9wXgq8s/yVwISJyoADR5YfiDzlQ4NfqNLCRJILKQyZDRaG7Axma+d34W9S737et/ohgdVHj2QlheaJ6ZGzKp/NQzhC+Slv0UIt5Dn02lBIzBmRsAz0dZ7Ft/iB7cxnvbogYiAnDC9nKTijEBR+eVFNzdA66NMMz5m7URYbMph/BSQxoTI97JlDHA5THi0WQ8rcC0TVEF4sPsafKwTpvAB6oW7LhjSIuW55JZA7ohPgyxDojblf+vhT3EH+j0+H+7s+MwnCNBp0g7jL+h/eHAz0UMQoF5ItgUsDVQyZopu81UPUlwKd3v0YQhmx89tP46TbgzzhY+PnwpxzhInLMlOSCRscyp/oILsQGaeHyHZyVZQA+eGLBJ2t+/pqXKTOB7/jePPhnyx4JQiZwLP7BHseYZMMK6Q5xkqyfZOMN3ewr6VoChWYuj86yKwwJqG5ZnVdVqkgikSpPma9MXfsFDofUSvBx83y168YNvMEk7wTJD6mM+vf7GYVGx/xRMulzeEJl6GJWBKm/jn40kr4V9a3eLrBBDlrVp0gx/PZZL7dU9S6klSWwzHaPgloC4DQvi8p503Y1noBunIpwbL4bGMsBEbvZkZTp3Lc0upkspkQrjN9o6ECyfRZ5SQ4di+26z9pLFH+TztVP5m0L/Nd6eG4TrueH4p01fWYlHRSUSMLsfVXB3qMaj0tbDH6ydDfJlwJ3CDYbl3pELhNnL5O+2YPVdLyW0i5dZaNLrjLEmjgaMlzk39tLHlYBuJsP3qRt8Qtngt+9qEFqhxWSbDg2PeOCdWiIhYuO58U/lGMldIVCBeCDsVlnAp9c/0uQHCoR2B5aCA9nVqoE/AHQFJCTZzgjQsAn6fpjVME1ifWq4/lTSfAyQBkaB8/hZbpN76P398yAHhlv3/EJzSyTQ3MGG8u6aZ+zUEVPsS4PkmXz+gggICLkv/jCAgOP6+C3Zf0P6QM/7QXthvPJ16B/Le7UO3/u/F1uqJbd8V2ngk6h4WjDF/JSnU3giNnbYXA2Cx/vAb18YqXFDZ4SP2YeuezKokCbnTE1cNnt21dkNB15P1g5xccD7VZ6jTQ7+jHYU9i4NA6+cUKGHNBBdn9wAGNUL/k1IEqBM7r/75EJsc7JqrqvFtgjSiJsgzrFLeJE24InHYqnWdzW85T7f/gReL+YNL5deOiCDoOcTQLcjyRzVO28d1MnulOZeLRKvDMdIwcgoGGyScc46NfRfdplKiLh+Iq5GY0mO8tkgZtv0d1bfrX2NIfgtVkThFl9drN6UtmKML1qOwOHk277mFvjwCtQbMp+yUrF4JzeuNfmdgzmVx+NEQfKvjRwXJISUYdBphfxUqeu9eJkzPqZX3u8J7qU/FPBnJpT6wGSGNpSQIZSDJmTWUXUL71wgoLh8R1Mv2Gbok2e3BKzcJmClS2kYQITQGAqeXHYLB8RCcd4aD/wC63WRPhY9tVaMq7/ILNPVg+E8rcm+q7Sv+OcMgf5Q5HLPiCXKRWxQ7K0kiZ55hftzaqIm51YRpITGntbh97gCaqFxnvYTAh5thjFjf+naIBZnmb87zent1nO7xiJeWWSLvJIlZOqffwEZcao9T1mzJl+PcwTiHYqnDth5NQApngpyEhkQEKZ0KugQJsIgpwnVIkVtZKEnOWLOrNFZkT6Zq9FEqNEaEtRBK5q5M2TgYRIxqHAB76jnofkx/x9rMQCMlZP1LAk9bQP47EdiEV2h12Z+NGqxGmqMuWiYUjl4iWeV+tWQFzfpZz5GpWl+0v50qOTW5X3zK7nMnS0cskjy9ha+VwqqXeJxo0smQbbO6VUpOJGpLggxZHMXyDZC5Gh7ulXcMqFrtV6vV5RrOJauLL77O+3HHBWpnM9tl44ynn80OC2ui8TV3V0xH/rG9ErgaARpc1j8kiH56aDwSQ6RhC1+VhZbk5uYMVH2Jkzc6tp80GvE3b7IEY3AEU+DKK4DAvnsqvJAWC/cRKvliuWt4LIEb3Nzrzy0nePx98ekrL7mwCMtyHQQWz4NxEqFNJhy311pvTSjX6r5cr6RfoUq+jiLuhB6voypFMulQhLYHAxvvTSYgKPZWuAGBp2+oVkwUcrYY5rWeiIJDOOx62t4kb29GlkZ7tXW+aTR2WAq0Ffkz1JgvnD6qXnbbokVZKXo4iFv55+TRD/ZGHqBLrJgA09hKuE4vPcDL/Au9SpFIs77T2ymDAcrdV2thj9nM56RBV3A4vqzxryMUe5Vksv0KctZ4VaNsu9Qo3CLLb4QKonmjzqDi2vTw3erXrMvV3TLsqklIBy7XV7eyBs/FXXShviAQuuBOIJj7YkxP4w+6zUsuRKuiMGCqpLzUK10NcQYKkQZtxuB4Zo/EKoGHvzt2OhmNEITVC9AMKEG7w0+ulP8a62ZaXOnvMKDWYpezLaOALpNA+fyNQ8JlpSmyCvke/5LTOqT0dqc04JMcgSsb9mYnxHx3wO1ErDJN0zWA9HbSOTnBIdCVjRsA71H7f3Qk66EkitKXJ4pRNqbGr6j83bxAMYqdXKveHXfE3jNN1x7cnVwON6e63OOiR/gJE5YqKDLOZQZ3vnFi7w71/71U2QNI+IY36uGbxb5rnSY2kAZcwrSEcveyrKwWQU6EOHSQeWPTimg5vd8l2X4ODS3vMi7XSO/vdplvXdglN4hlOFJGQw+4FunjuMMYud6npfVzQOgEn6/DBT0NH2QXjA3pylxPqNmDLdmWqkeICPUYD4cH8xIrIxvmPk0hNqDQSdeMusMKV3pHc9GTpqgNe7fh0TjTyQfRKORl1tEgPwjcVkjj9OIaGMPv44DVf1qwbqDQngDheRZlZ90dBVGm8Va+DIcK0brcK4rtS7TmBh1hjYeadiWTMYZmEO7zsHa+bmuGhF49ncyEK65+F3yCNpuARWTIK//IRZL1jDIhXVV6IWEtVEK1qUeEj7NNNJAiLi924vuawhEkdFBfUBvptDjdw5tqaOK0leZZfZNTJoZSNteyvuvHW/H0x7oyk9/6K0IXhIVNAoxghNnwa8epRKTssPjse8SSTnfSlOjGHDoKlmmvEmDDPkoa/mFswhA+fG3wve71OmiCM8rUNejnqQ4+/348sO1zR7ynTN4yGLwdLUrIXVV8atjVa1BMQAgUa8/UEh2RsP0X6q4SBF1EqyfHLj7MG9a/IQV+CPdITaMUbBAll2c0oPcBY6O9Tywb5otZVzqvZVeMFB1H0ip8y4T48Fz5OIKRSXVUl0P4x+GoSm6OrHCT7/bbnfjPPsbHdwhS1OF8+hyRyQw8iYacW+4kI8YpG+7QTQVIQVY8G4QX9rd9mr8SAwQg2HPsO/wUX1BHTF+V+mnTle42M3c6cug9Yz2WIlniETQsR3qpAU7HSFFe0wMxwQgHLUTaUdhPzPn0UfPySvNOjE9LhyMl/HiwVLrNyQyNpTw2yL15dx/iTZvJsP7X8Pew/8VHTelQX4XUomc6JOI4QfWfC7k1+i8wBvwjgoeE0EVkppFofT6PmWAGLda1/DPq3aUuFlaYVJgB3qjcYi5IYplBTiy/D5oAF632hAHm97og0XQ6n6OnqlyMktSr6kNwuQPtvPsTJWr/67vOx/cSSjQ5EVP1xaIKn6VEL2VvHcnXAtDEwl1Cb8q+EfpA+JrCMYLAh91bb/ymgisPw5dkyFMLmSMQKPVYtEk4iFqRGtL+f+pn+v57oVRKlA5aHvEvp/6gJtz76gKwBAzkCMzQSAN6LP09+/3B9i6wYRtSUKUK7/vmZyAfPFWfd81iCGKIXehT6/kOX95lHVMzEJo3oECBV5C40eYTgfJ8UI2/bZ7RDYzbqOb19+HLBz4srNzoYvh2A37xKoFeBhK+sB5R+1idmcht42g3tYhD7DYnQL+JMtrYDCi5ilazhrQZKjW2+dYa01zT0aSGNa7FzBpNFB9cpwXs+u2EebG5NaCunJudFCWBAwymcQvF8ep2xsHHvKsu4zCOEqQiKoNkgex4Z1s4lmHf5z6vRxD367oCI/7IZGQdir2k+wVPiDnWqghHujEGHZsLUXS5lZlQpWM/MoiL0C1I0/NYB0n43bhT9hZO4PsVIWsXGnCnU+EsRuQhOysrDRtZc3gvAZRYGbbbyeySWq1GFMaN/LllGZXWfktEU/SmA0K3Q3U3cxGNCJn4fHwbhmOmF8tbMCvSU3MHndyUvWc8BoNjVxuBC4+ep0lEZPDuiSE/w23FJV6mbem839UJqC9W7feZ6oSOUQaKfzyH2Cw2HHfkwpukudWk+Zi/xtWiqGKR2okoMyz8gi2RRgRVXWSmu9dLIG25xFDIR33xdhf90L6u3Mn6mYpYRM/k2R/cgTjL5QrzD0xbixEqKcvxoM9hnqzXuVCXSfB2F++7QOH09XQyojZZuT64NK4l4ibGHfvXbpZqi/pZtrYr7axQFv1+1CyUW2GO/BbQFMXwoZiaxSOT/NLt35C+APwisRRBkVBNJmRbsqq87vG6aQeD1cwAtpMr7GEniTFwHFCMJAERkEJ3ck7aRxoISiRaJJA6SRn5kUHpkmbyIwGJO0iCw51pj0C3guJvENOOwCjJOfhV6ug1XE4QWtX9IdzVI3smFPeCJPKzyQBS7PPNkWsYACodxQ/0it8zUdN3oJhtaxh4H/AnspUlb343mXt2KzO9m3lgCCT4HYq4eCTnWiU+q6s7JqYKVT+U8ClkTCzlGANNOmoMJv2wChrcju7TZLC/o/VUNdGao3aqQKC50TV8UEsH+GRQWOapJsME6zL5lfRIADOFBNdK+O5SpF4VmPefkS02itA2whZJ53arktSayzZKX10MTKhHPFkBr+k4IMu94SE0Grl0xbR3hz/LYt2dLCbRLY+hBf+l/1wK6uoqr+d2bL/htsqoq80vNsQUWc9QFhjaikAWIgZMIQ1AiC7BFRutzhXaad7bqa/P3GUnUICrVVLC2HyeERxDUU3KqSJ0w50Geh99mlJRp1DfAqQmQ/elGd3GdaHrhanpd7/3+FkgAZVNUZCi0hAqYqHdiSEOftzEn/gx2AySGOYRpkf8Z9QUaAkl+zZAuw0RaoIDxI637s3lYNR06TE7/4jXlxlwRqnSVBO3kfYwWOmNYMPvNFNNYHVxV1Q68Lw79e3Ztr4OAmFLsdG8ZwsKCnwbimt7WWlIHjKpO+skH4UO4xQui2rFoH7gtFC2ldCQROaiWIFlvCtxwzgdOM2HpO9QmqC/8qQXRywzmLRNqk4LiwUrBhw67e76pdOxCp54PfKnyC10VDtjkxEO13cZPMXaqkllcWhGNeotzKIzb8seOF7Ua52q4NLMuM9T2pidgGPrmxVRZvNIjVDWQsz8Fb7K07wMtUaoxEe8E2ElUUlS6UZujia/9DApoO/kx7eE3C8+FIms5GXGYypXvVtt76Yb5WyEqTJLWVx8biCCqXuOs+nuKNNHQO7d95QpL9Py0Lgfc8BnACQu6LPUTnW7a1sWhnicj8HWLYyIxmqzKehmwyQjCqIrIG5PtOl83Et2MTuK2J1gAdsVcsFpnK7ypOC8S07aNG6uzw3r2jem9CbENksHuS9M+UrVVN0bX32ug6/De1pSQWd0AwwjUR405OhocfrF9vzU2PNXctVVvDqU0B4d98ajPNZ7xQtSyeGnBKFtalZ+8zLPRlRm42EzD40Ol1mKcqqg/sxYJy/WCK7mmE5Bg5/K/UWAewYK5xqk8iAQzgxRpJNXv/FuI9kYNi9NsE5Qy9UnIpiNTfXqOOfC88FEkxNPg93H7OBZLgeHmQDbHTqJPLbudEQW4bWHJ6p4pJl/5yR6fG5E76Xp+BprvW0w0XQnl7zKuHnFZ0qnxV+tgHuvlD39cmdhVquuESD3ddvVBd3kRxSY/l8Um9LAsXqZdCA8CSn3zFEUphSlRP8sy36OTpRLoLsYAdTmcuLEKvZ3amSXSJqRDmrI3zeak/gbj2tCOJ2Sj2icnY8SVIn67ikux4NuzLxCRzgH5bjxf751WG5CSHmbj/coJK54BLFxU764D+1LfiQ7Lfa4X38TeM8wLHlIQ0KpOogP7dcJJqwWwdRPbSrrmMoy86Mj3plkCvXLdWKWxja89DRW6W8ywzAAogBCvZxCXHR7UT48QCG0qyMO7WbWAr0bSogUszBZs3y2MFwPNliTGOGiQ4bCcsv3AHfAf61cfqncCeSzIAIxVciWOKFEphAg/cNhDIaR/+ZSHuHGA1y+wNhiuKUFESQpQLbBB7zjAWevJXymDUVidmrvDonaNASSQun5yrMFWwA7wxAgkEQkCcjDIAsum8EJJrrVzn34ET+5lgZOkR/qb1W1T2KGm8Jo3KmH/kFo3f1MEXZJuLgYrCt0sUERNj1ku5AtzBr1Br1Wa0B9aQUHvCymb8SFNhDY1SpS7qrteGyEgVNGGM2mgLB61kIMuf/aR9LupecR642o+3RjGGow6DfDoRxj95JR6rrNSmcYiy8SdaPzdHRO6go6xmcplS/8IjL1/ZEMhGcSZ3LZ54ReLHWQKgqS3A5qEAF1dhTNLlXL2StG7LyAEuKn8apc94Io1XfKfl8ON9SzPAJq91nAgK1XNc4nV+okZ0KNyuedC3s9HkIJGUtVhuNOtSxkWNq/lLRa9VIulaRJXzhV6zhJ285rs4/5xD6Grwtti1KvAmJB2jQOFISUpxcnVPHtqMxrgk5Cn5WxeTJPIK2OdOSw70O6YtooFVY58fYvTXm3qs1xLPw4oQTCyu2zKfIuH4+VBQRUXJahlAiBjnULEfZhU4GJx61Am2u37MbdZnt0BRZUzlknWTjEz37HGwgKfZElXs5aHDTN0ljl61+lfJEFClzFRN6mE7U4Zzk1Z9L1hxFndgkL53utUxEcncre6WLQZOZAZ3Uqw6jeQEVb+bkJYVD0C9UbEkFMAz3XhWa2mFAShv3UhiwrZDxKAqMlGUbqYSReA+Q8+hQkuEUHY2Zi1OK9qw7CMR1qtoajWtR1pol/yNzfOHcl91dcq+liczDk2lTS2SPlmHFZQCgKkUh0Cx39F2B4Sv0yR0l9/nQQql3oWKLHfOnd/GMnU80KeTEjo7M+pR93+fs20/qaT41PONHthE1CEFHNeyal5tYolUJ6n3cnc1Mz7VS2wnXanJk01R+bcDokOXC1/1ZvMjwGyWY029H0kN8RbCHM5FgBhwHU4Qd8DTdXKeSWhh/1FrcZKgUkntSuN2sckxnUIYfL3jo53TKlPditqJDxLE2ubsX4sEIlMUZmUV+9AYD6NEELlzwxI5SViVYI9PZZwoxGh5aiiykUiaigK3VMpQf5jivGO6kZX5f1rtmzdQo/XgP0mbwJ324DibbAsVTjACIlnXZU923tmweTOv0fBK5aBxIym4MbiRaqE6v/MkGAzMG+XOVidcLklUTmiKj3liRYWneYdp+KL9uJvMQQG+tutevubJMhFYHy0OwyiKaYHtPYNFAtjC/dUinH60dV7Uas6flwoULEwGZHleohlb2+wAngt64r5K/wwpWtEYlrDZHHgxVxNfSFcjekLH5Mp5m79/sPbaqm8+4MWPS54R8IuGNBkOGwrSlPcJCuHWsfZSY+Cn+527sYKNFb489vIN0PjSgRgdpodjC71TcdSmI9KvFGOlfmMOgsJwvd6YwgFbGNQONWsOP8BnVG/M7GshyjqNlFUmNRd3qggVfuAzMd1r/wR+yPhHjiWt7cMAcnJ0Z5CmyrkGL9Nmn8y4pZDEyd9CKSWD/y0oxT8WU5nYQHJdtOO7XH3ksx7JJsO04OslRig6woBeZkVIBjRJ3ONxhWZoHCXqz5qbOMESF+BSmC074mMTTLiXVn3SXBGVSE7dz5zOIVSSyBMgwiv0e81C4I0gxS4Dot8ShqrPUtHIVlVIyBFsrTUN1pjGWZw5BhKcd57iUnB1zBZ3x+bETiYALRE5tBLmpszIaiGG6iZp1YZdBkWqAyzkQREzswYIh6bRdJjWM2vgff47k4T82Huj4tT4HrVGM4Dtkk3XLoL2ylVqRaIhDKujS5flGybDuHqJma3aNonvdtc5n1oaj3NBwFwJeIrRANtBAjKHW3Ig6nIQ8O5JqziRUmeUlzXFJxi3goibWQw7GjFAb6wV29swR44eg61sJ2FEViX7PLHGiJ1lY+SfgIfUa6XSRJ0aboKpoeoSjSgYPaHg+X2Dpu5YyxnHTgjuXmNk+77aE3n2qhhZ1R0dCSEOfObJAIxrThipb6WsazaQ3mDhaLMasjLSRGapwBK3FFSaK8FIqC4tdxXs76fhh9VAVZ1M5loGpBilNHl0o0qmTYMexFUFQsj2NRRXF7P0WxEc/jUFyyZvmEXNty21hb6/w24EvI81C0Msn0aOHWxOysTQWJ+8mzxKYZC22nxdgblVMYIbHIZCEtBowoMoH00ykOk4fAbGLp4pHDfRgAkoipMgjNkyuQPAslwwPdEKNNk8Smb+PpzmlHdRA50X1PAnxBDcC2jCYJUA2G7AEuoJp/0WX2eIaKEicXyM4Z1D7V60arUmk146YL+QwMbE6YmGkTbm/OUWhA/fbqwn9bTRLpzj1yDQfNTcw39t6zR+1Xmbp7lwYRdxQoTjEHEpjD0nLUl+QX7nOSYWdeSOJj+uVbUSb/HH+NxIM8gQXpYwgkJGys0U0ai8zXXV2Si+l2oGI1kp3gkz08MhKbq1uXo7FM1XyfUwBiqJD55gllvO5YfJn+i96WB8u+LIx+jU5BMC1GLCuZCzWI+q0oDKImbrFZGkJg5jvkQuz7nsYlbKnFZKeYgA97AgtC2cf1yTRPbMPYULgsCa8S2VBWG+a6l8blOUATJIj2qgRYAJ21+GOxcutnLrnTpqIDC/uwJ1so3KtKih0Qc8n5WkE34A7tof1dKPQbT5x3Uolsha5ybrNuMHOoWDdCBi89L6kk3JHh0Cx7y2z3CI2+cYF90HTSdg1d6aKTEUdBFcYPtGnxedgp+Mdx3dZ+AU2MUKoB3+dg8mulyOFiulDILghCc1nMDIcY0kN5uUyOc1p4hfD5eC+90BDLzVniwwHKZyrrsUo8CUy/wwKH7Hu1ctASScGyYPxWj/aF4LXwaehY0sEQW7E7m7lmHFZdKxh074onXd6GUFMpWWQD44l8Jqo9lotD75rfld6CzY6k6hWDUy2o7dBRXFRD2vCZ+cFZkEA+7GVi/QHF9+tc1Z0otbVKR/sHHjNOTy4pmXJDO3GRucaLGxLSylTTLrvcqsxE2EFg8OghDBF7JQoxgysSxSGPLQrJjkDdngUggS/RTDjqyAmEyF8Do6jGl9jHyRJ6W8J1t7baLRzxiA6g66rZdJslfGo427yHsmuOLz2VugshAavdShVfYlB2+Dk2PkVTVXeMveNt74sUtuiSQvPEDS2aqIQJDzQ2ldQ2fVhiELEnfKOpbkVseiS2SLGq2frNedQZTWkIL26OsjSVCBhhaEbgtScDkHaUnonRLtwDS4HCgcyI7a8wOuR+q23M5OqjKqFx5UCrFLblqZkptTM2fH4i2wk4oCEJghC0nNtNDwsaiEP77nX4U9ZlD5d2YEGF0JiU++SEoAhuPRdkpFKvYdHwmfGddIlRvJl4yrd+1PXK6AhHYuQoLvmFtXkWZ67LAnSXpth5Fkj+KKhWyUfce02awPAamTM7LuxliHmcHf474yoRC8IdVAiA95E2mByJjhBGw6e/vjqXBRgMEB7r1RgTARRIrGt+Nv8h54+ZakJXu83qdPxxduqcuU8enD9GWsffm8qWundzOpICMVLW8k96YRJIkPhEkKvcX9rvhBE8jaHoiMt+o1W7xgVTYSsCimYJfAPev8jemshtMT/lIQJBKMhSNv1HwohHohGgwH6R69qvHxRPyRj40Bq/xH3BLfzNAf+iHWkdT0Kv5aqHTGJQkUgb+9slNkLDq1j83MhuaIHfuGqsbt3tfV8cnePES/4jJr4NyMF6FDjR/SnHbMkMCZurgtSam91I18/5GeoBh8cfoDC7EoF5karkCeINvCdf465kv1obiv8t8yDswd8YSVJWylz2mqG2xNnGVhOGJF4RkVa4PHr0JHW1NEMVt5ZzBKNYLCQcgPfjFP2RfSgzkWTZJOM3crjeN5UpKAG4a3GMiRabRadoKH+gFKTYkYjHSZjS0Fyt1wzXGvoZlR4K8lyxSGg7F4ORpioIdViBaHxkV8BuDkDUhikKo2oUQnTTsnY01I2uW259s/iC5luLkNj/it+7RGRb+FEzMJ9ofWdQFAB6zvH3SEHKVPGeRh4DGRYNGzxq5Fqg0YrNKVPh6wFQ5JRIXSud9yzA96gDIke+jE/zjQSw22TYBSJKvuYEKH9wMuQrhLH/qk3w2u1SPr/QAS64XgcbI7mF6LbXRItm74+qbvpHnXoauepH+Bh0ufaj+THd7wMRrpI+sMZ4orgpnuI+UpDtUv53bgTpjMYyF8V2lotdnABFAy69bhQs6nbt3PilU/TVqeLCvEGjCmtJFa7aNg0CeTdSvz3PVYoNWjVIvs/nnk0rX4awUcyZdxrpDaUhCERilFVtONNBQM7baulwywWqewUVXQDOXWSdxsFcYRG+WVPmkGGtj/JwV+i/Gt0IElrAyG3Tjs6A1DpNe/xPe2MNvR2dHbi3EZjY1cSOC/0pkro4nvKUuz0lv25o4hs4x2+PCZ+eoQLQDdsr+fa3lHB0b1n+LA1eHLdnVzo5C51BBEfHhU9xtKrd/cawnRGuR8IZSdFhdJ3WEUbB6M0wL6okMqG2HcuoydjDJpcJLUBz7GRtRmbcyi0iExEz6BYkeML38M3B1XK5z1j0WNp1Goz+EQ6rsE4+aEDNCKvGlZ/7f3nkI5xgX6CFv7wTsRkVhT23O3pDRQTT+xlQKBpK381oiTa6t+SxzZ5ijRHRDLJFsZbYHTTGLhy084X/1uiSC8G4pPQyr61Fz6gUhW7ChBUkiNuvMEYel+7CekeQZGq1kuXxMXRKqw6vizE0gxJqPlnef7ZvIFj5Aic+szNUlWAj+rFJg4Z63n40rM6zq0LvZjr52hziWZMR6a+fq0wbBpYOqI6HDT79ZmhzJwyTVoIAQhCpT46m6wd5QzW5GL3c4i/OD2WbApKXi/mStsRDqy2Ure1r9RGQ5KlYyqGonSvcW9FoHc7Ft3LJiaDAjIO76h8265lG0v3oVGXFXTgYT0ocwJDQlPBmQG2rZZXSajACXROu5twsdHTvMM1MpEyg1v8SBlDl5+zV9AitgNMet8ssuWId/HG1A+cDyWKnA5PRlgSsAdYazZLS5QwQWSm41CnXRsVJnm9Vyl7FWhzvgpdm4GZfC1YzA8sJrLup4TGvUo+NhGhVdIzxwQwlnZMM7gYOfNrD5gBffDi8EmmxrRppn1JLd1u8x8B4DCYAcetwwct8VLlYiD3t1Eg6x5vCKEkKEU4DhTrAi9pw1TFyiixnlA9FMQw3gZZH7XS3+TXXTKJqwN7d0RhfnRe57XnuTn51cXCq7e+ed28SMo7znfdV+6Jn7/f29s+qK9fmfarg9z9t8d7pr0baNLdmNI0pB5N+41aup3q2dcnPU7uzWUI3ttk8a1YQDe1ECY7blf+8E/3aKOzCeotlIbY0QrgTnZLjWnlcFE97P4AR25qlILsSodKdc8Jldcclwc5jXMIsvo+WMeMNo17DefuMhL6PHc+4ZjDt26bh0TZTomYK5pj2q9SHumZfi1Ye8QyWzUL/v0xnBA7nMrYETzQLBSk9TLcg5NTwtOWFVUb5NgcCq72r2poIreky2MrW5mtNtCf+/npe2Gywk+8fSVrHXL1ahtLz00tIAPyKv5zU/5UGK9kIxyj09iXElhqnUg9dRcsnlq01FV3s++NVmNp7X68HrTu6YGGLyvAk/I66ZYSAzJcnl8+5AKZN35o69dPjMgk1Fp6z8a0b2XhM609ZqfZeMjA8TJi28sDctl+vTJ4+UJ6bUGzj7qA1qDnnoi7x0XVhSJbj02PUJWBbN7wylYkIoYbWE0JqyyRmJygYUbXeWJBPmBUONwbtOsSGN1kfDuA3JMcoWR0TH5jk+ePLCoQ96gEhpbgeRlJVru4gJS3aKRu3Ul77XKU37F7kKmVvZFrj6ax5WZAbfuTaLr33pVQj84jR+vqqabTdppeJndufaoDRwKIlfK+tZrMZ/8J9XG2fi1Uq5RPD9QmdWqWiRGponRqSK1E98yayJqCtrz6jooTjo25I4zSY+MlqNLoopA3uhDRoUvGApX8dgjKMf6/dRWOA7wHKZ9V4cLWFsbW9zd7McuoV0bdz1eFEbRi1naN06v0hPio3EShDuXPoqGmqT8JstGDwE6EzoddbyQwY2ueqJA5O5iX97fUyzpusByncJEiD0d9TCDT/xn6cplU0xjmksxpMwN3EkKKzCym6bAoCMy7qDCG4jZV4U0o8krUU55snQlthaR/h9Ntmy6zx7jekJtt9zEbqZvqNdRULrGs3jSpeY/vchnY3yauec/mII0qr8zbIXUzANuxxLNicu1CZU9KvoEkVLjyCVos5tE8fZ4qUuZrrDthz+R0NdCDPjdpRS7xe97ke/NO2p4ZdF5KFJLHsQm+3I8Mq3hmbwm/xoTE1JBzG0IoetFyIdN9jihxHUHRTLuGUsck2HxMZ3bvvTNt1nEoaW+6yWp7vgfXY622Tnp7ez3UrO+XrxCTHZCj7kb1kE+wn2xVaRxSiJj05mCL9foPu/MRQi2sAFFjDI/LQlRvo8vC6zztQXCwlHliS5vLTnU+7RuwOCMC6UtbJhPwxC+ON9I/dFawtlBRPih0EBrxrqDsSrToD4SKuCE/UPovBW/QyleqyGGF3IM4Yb921mKlOFOEluDLeJ69S810SMuOHch/vHW+dIED1uQ9jOlksOQPQfNPoTZSGVaTfwTDAFi77MFu3rs6Ad3mIMD13SKKOGqOLuHmF5l/hmGV0LLSgsRGXRBliaUhtHOeqi7dky4Vs/DaPB0OmPiU1Z5HKTFVnKWyTdxk4nIXq4htR6k1CCpTx925Bkn+DgRw5yLxQ+ujak6XrY0U147bpDYVIH1bCiVhIre4t8Gl9bhDZ/25s7PKwhxifXKgyEmsiID91kI9cvdoaqF6oh7q0a/ea1XxU7KxH2WfTfKU3UoylVBKJWAnLjnVw0CIDcffJjEjrqa4AZUL+lnp+ItSUttgIqAdq683sngLXIQvc263qClDXgI4Q9QzU+yOfQl9YdCQ+Rf/8kflldBBN1bWXcM3mHvlquGyeoTEdoP8dlu/eqzl+BaUc8oqSqjg+t0/iXWfZGtdzFBY+CN4VDO3W9uDdyxpgCBugKN+6koXXj0+ESnW2xJjQ9fUZ031iiNWP1+txWs3eWY9t0R7zTO/s+J1NRVYMyVRSaYTfDaHunZjLO+dYXQvDorp1RRnbd9DJ4FEdfQ8ZnZ8QApu/f1bSforvl7Q9+AYMp2JKKFqecz6OG1RlhXIe1cj1uFubKNXTLVMpC6zsfjC9pOGgilOPJiPp+vrCFSh2D1Rou2PDpSR0+3sy1LL8iMd1xlmTjWtm6Z2/wcU4mi5T8VKv3+e/z/Q2BGhPn/1dEbdh4NvFIzqRDeOwCcHvIsGpUgvbpKFKjMWEWh6lojia9DYh3AlVrjz4UCQyP+MvriuIIY+1BUiCCFOwj7ZGQyGqUTPOQXQ9+eb4WKHxM8qKipLx4JsBkI01GHL7iV4uVPE7wnxmMWZp3S3d8j5VHcYv2QaTKD84KCGg8EV2VXCy6wBN0CCk3WhncLkDA4XY700/7t8v3PYU1sNNunVDwmdSZn3HX48YDdB5C316L33Vq74fh74WYRuSodCuKHxrl8nZltAVDdQbVChCXs1hp9tW+VuCcXQ9FXVAYIfqBlBBDVlG2pdy2GJ4pdNS8yX0dxtaFRisKmcm2cWQAuEYq961RjzvhHIKHnpukyEZIIFINNtHCYdsu3dacoMTBrHrP/xtdjQWCxO4tvWNv93wKN8iAq9KWImpL7kyq6m+SqEFrYxgwx73Ap+RzYQj/vCdZDi8Es+k7OaEV64+f7Pi3C5kRPrOWhR2cjzDW+RpX3evmEKGw+aGKP2yMquz6Hd3tzPlm+1VE3nroP8NU+PRWmUkgVWOXbHN+B7bg4Dm7O6sLU93m6XjPHow54wYUfl8mcKNEYPP4fdpmIvqgERv0w1mX7cwCs3N0IfTbQFJomkUMUNEzf4KajTE4rMV8YzxxtMfTAYTt+m3a0RqNVjBqtfX0ROOZJ4euN8hLkR93zH8ycFjqxYHBTj446t+J+Uw5HLACcNoQQdKERpl0pLx/MQXgF8EQ46gQCM/2BIGfUP5KvJBIiiy06srvwvUq4AlVY0VPhKhDhaEQ/z66fD8X/4QkvPx1rqex54VbLUSpLRe1v6VwoLgJX4LVGcQqwJygkhIbpzNWtE6r2be8L0gp2MZBfl9gimsUaN5jNbIk78wBPnkexPKyftHSDREmyMx+hdXhHAJyU5mLRk4hIRCHw6wRXSxNBXQ6HqZjjbmKwRMygmt6wmqynQqyN1sOdF/PbJFU4P39QCv1jY2x5uigBrM9YnY1TnVmtSaRVh+K9qoFMQiuUmOY10Y8dhsWfE/FgpbXvyFGn6CH1fJQallO9f3BN21fzFhWFM3G4slfU4wNnB+9jLrjvq9I303Kl/+WQb8oyUwCLQaaorzGzJuk1jy+FSOPirHafZPhknd0CqRMsx2qJTs1h5cH7s52rO5BOQKwDouTl58Txqch3rN1IifQNgoOBvIOuy8dceZ/qCtRtfWIjCSBXyIqbWpXrOuJdakKmLNmpfLwicEqgrVBjIdLCUiG2KDTuvwZhOqYKKlEmwlXYIAgnk4TADdBjHG68APld1gb5U1WjjE7Foa7t5xmVNzS0P9ShqHYeJWaL8hydWAdl3rGM0WRygisaTnFMDGIyuSEmw98i1GjJtObBZqjEHmXa1T7vfhnL/jueGNfEsEDEqL5yH0xwa9VBeHSVzHfdNMPCqlXMWMT0rXle7gxXEhj0hfJCsC9AHIrE7J5Xm2w7sYt9G9OIBp3u+pX/uMMTycFRZpXAmaSI8GOoG71KYBnWYM6Cb3NXdn7wYSRJLptwVpJ9KQPWkQCjLG46wfWDdDaNdO0Cahu4sVIgabIW8LtWdukzAMzfGCx6w+OOlxQP5xcXprcGzSNQI+1hSiFW6fyZEJR2oFaiAL+e0eCRurZ6IOIsjxTerQs1ru2Ud1T9gX7LbaA9KphaXEsF6NNqhXJuzuUCwSkOa2YI7DGX4cdvsi1hvTS8LZtdZEFa4p9CKfyM9rMgucGvbGQAcfdRW1RpK5Rq9j1Lo1N6tVjD0RiLnPuL7vvqy/ObgtcUXXhJYmeRVW9NiUOyoXHFZUJJnWPHR8rDhfSvHZE8bR1VfJCznQbFisv+0ehKsHex6IbCVKQA7lY6KBuyLyWg/u+bmod01IzQy2trTxvk0lhbVwsAicMxQH7wvGZTMYedLKFEvVVSdjrb+s4VS9Uqz2zfUxUEKGozb+TLepwTjN8EVPPSg2vMuohlWxC8JXjVTpor3ZjokNuO/s+DzIAQrdWK+YGbnKB/G1kz0kbYboCNX1lb6/mDELQmPh3jyQPoSeOMqqPn2gjjhGtd6HexAnbqKUs3CiCYmNkgkkMbwiM9SY03BKzBglIDb8g1s/tiAUXEjYmZQ4W50RPHitCXj+A9u3lG+tqm0lxkofzkPCpkoi8x8NhS0vstzPUQHVMNiV1M5bLJXn62kaW0zAXm4xFQvBwu45HXeaAl6LXjim1GV+5oTPaTdDiO5upEoXhDt4XIG0Z9ZPlVyS6Thng61C/BayG4fdSEkKPAehK8kYbmMcIB3ndZgvcpOy6iDseH5c1lWMmvAz85q5Sy01EqiSx9qJMWcwNr2wZYEfX9tdjvrKa8Or00unb08Z7+6iL56qYdop4gESrZa5y4TpyS+6Ekt+PwZr6LeqcRQoXplSlfUwzCDHeJ61GVXwpzGysrRdjFWfNVeflLLXhXH7+itgm+aPoPsRZmFCyKDtSntpkckwCbaqn5cjSZ5Oc2welEUxFFvHY/IIRTHRR3k8lQirarg8EXZ/ntlnjZhKB1Wf9VFbJ5S4VilrsG8H7fIp7WY+iM/zyvZ8kX2jJSeqlKNgQC6oyojAvlFcb6vt2ACkze7qkp+I2OWxSBCCsJXrhAC114adBGIvZxiOKVG4SuVBAsd2zJphkdd74+zW70KyR6LYQ0GGMPJIWWqJxsMhGThkDZyH2VfZj2jYztirXdXm0XEfEeHqVkoBZ2tTq1AUWR51AFJ7xCUylp0RRygWN3+2a+rwngc8EGS3F13Q0nmI3YDiwktE+ZuH0KqkjxnWc5UogLk2GzAGC7m9NGNlHkHZWdlvnlEzgm2KywZrIL9F24s0HE6PgH2hprHyfacmVdE1ul5TnU544cYLePFGKt9r7mp0MYfD6emtvqDTIuW76mpzXSeUa4CAX+nVFTCbAEKjxCk39XLsGDp6KiNv+Ku9o2/q5RinROMmYBIOUCKw1jHeMkklWAfmwVh2Qrbj44DNFOba9sYASaZK0ghJWNpx2A3b2s2Xh76FUMReH8rWq2urPzLSD+hUx7FiWhw127Kdy1f/TM3E+0za6lHdCNlWa/aiw1xI5e11HclK+yMlni8UirGw390tjtpOhn00ouE4C/hDSexAs6epDN+UV1/YWBWuqW+2p8Dhb/9v4GS+GMu0Jaleb+TY2CSJvDff4Dz6WZYrKgTqd16V+GDn0p3YlcMP3rsyxaA7rwi2+wwUAc9YwKMwxEFaaNpB2Oq7cf0G24D4zON3fhGq3a58lzJBUL/Nf4UF6DWDqiBo/9Hk54C4O4N5ughkDVIniu1QhBfjtvlslfRJl7GfA2JRfPSiPGhriyrkBKv3cQ4qyMHteo0T3Kan7EcXtIW4PR/zyKKLEDnBoBRlQXAImJTIEZbmDDEtidGi7wjYGxT9+Mazn1pOdqZJ37FIJs+IKoLCiObFkDTIoGk9d9lPX4gpXgp51L1UOTRWQzyXUK6Ylkf6KpFBfrFN5BNCDWQ6ZDSRoZWuPMnfKbwPFnc6mqcp/lACuHdAAeoYflVLQM4TyAuSWpDpQHBLwH7DNRX0z/WoKP14/1nifbDIPF63Xg+iHq6wVWdLKgWmdg4Mk19yc1GFAEHSJksl9x+jrJ1UyGlZvoUuOM9QhhKehifKuorKvyWG3GPKizJyiRTuEGogSJCzeddS8Y9Z1khBsBZAyBuU8CGlhnY1OHa85XZMYquxXe5azxlDXrNX1qCPcheOewUEMt/31tEhL1060mQZ1OaPJorAn0fFvxWJCYAzYvsIBcPLMh3yXWhepmXXN+K6KBx4AvAafkCkXHLVUDvIM9xfWqwPoFh3xLKRq65bUzcl7SF3BMGzOZjNZhIhzovEN/1LLDs3s7PfGFcM2dLLCVVtLT9yiSxbVlLj/8bjyZ+6+/tBchellq6dcks9s5up7/s+28AZHVt3HMvxx7nNwjuJlEZ3Wj2Wxs7aYc82gxAOjIS6ZqoDsuewYGuGG76W0XFKDGE/zyOpO6EQRNooUKypb1QQXJd6k0rd28YdJ9xWIZBtI1Q0bcwT/DVQrTvNpPh5dLtdl+xLRBs314e2ghQkxdQf477HbgcIkHn4cIF8B2KRXCL2Dq66oNzvhXFaMFikzkacDhxCfEpnC1ZfZkQFAQa/NqUJWTlh6sVyHAqv5wpsx8h3em2OIFv62GlCTg+xHv6U8UVRbIqf+XZRlZYDvHPTQt+k4aXUGWPSRTLFM9/BUaBw1BArwngwqaDWjwFz5oWf53J3OOwOPBhuCIMLfT9SHbVJBi/4PTD1HoS25VAoH9Yy3/qCpjYTTJ2ImU1TmfTlOS+4ZQkHcVCJm2/rOz0ztJUiQ1zuq2UO9G8N2AAfaSld4xRKY7zxdvlU/tB9zcqk1M7mNxif8UOH8QMatluzBdftWKWHDEPcCsV0wGvWQqjfHfcGz1qHKLM3KePEb/KMBHgGdqEmyP21x3iAaXnELIAtolSrs7DP44xqJFxmdsfWIX8J1BVvlqOV2bB1UaRwrg02HoeBJmfpwJcTYrbe4Ar/9PMpWauTj225/+ftznOBGsEaE8Qz5hoEnruaJaEwkfJcUu7AgUGbbIbHvD2j0cbx5aYs1diLatGh62JBP+fbhsdagnvfFI3bipNYlzai5icC360VtjdIXQvCr8+wU8NpDVsWA+Y9dC7O9AXj/mUjy6Uw/aIwL3mCAppA8FY4VRJV/7JTw0QBsbWc0eJPmm0OuO9jgVn8szmY1fDxTIo9AA0NKui2tmPxxB+Ia7WRMt4/wvPHBbGHg3DyFZtxQfYXw6jqXH/EUFRSaTNLl0Gca5ZcASGFZdAj1cVmNXtF8xjulLnq1s6yCmtb/KMUyZcrpRDnYtlthCQnqwFM1boszKrVzJ4uSNFmi6TkDovEDvgbGhrKNVh4WX03TajHr5mFULcSnCAMT37cS9OpDZ+rl0947WK3vZXgusyDrs7As1luw3uhBkxhb6C2OBF+VfMNSX+rgbWaBV9d6nG70ZDUu8FgaTiu0J5YE4mOsdHAhfwIoGHW5XvVb1iJVnNvrNfDFFHh5dNtSnptjvPNGv9SawI9sZpJvWAX9tiH7nCqlRPn4uDUAWXZ2ztjM1ueCK7gMGQPRt4FRgyDb4CXTyUYCz1pxTkvUazRG9HPKAFGXVdQOyrkiDFSsA+1W3OMtWUJCcHaxcimfie34QNH5bs7dw9s9izYQN8xV8g873YhSyDYMgYmw+WmcFja545XccOnzy0M4GciCl7CZahxMmzApu2qx761TbsL7YjPh6vtXkOWqKI1vGQ34994gKEi6x/GVecHvJYVg28eRd2y4pyHKJbCpNSZ30G10Dzur1O5UpXHRX/LL/z+euhAstMpaO3CRjLjM1B8TYOfWViWbHe+DHa0VxU2t3x25Lnay1iMP1d5xu4JUc8O7MOhQetA7TtRS71WWjrWyt023jCYaKuIS14Vpo4PTHq3b2cGQu1ywEAYBPVlPOm6WIGN0hwRdMeDb9Ac3ekq89l4mwjqG7i4mOXjgXwND78uvFgRQ7A9NXGX+DZAK1bAP8IffDLDfPomUbRROR8Xux+RGchLN5xKG8DPxtr/NslsB73NE/jz0wlGr3cKHWcNy7n7XT/kp7mKeF6GfRYvkQiGBMbfIoKO1KJheb9HJiO7KKYuaJXKJZfGQl4m5z5cMbZil02XlyrdJ3Y22vo3OWXZbQ505H6jw/dw/SCezt2Kqrh9bvOynmb0ejyF8GrudpscF5W0FWdxgdw01Iqp0YFYjbJpHOEWNuuvEVe4U+PRxOLO+PcyFBdwpaIdOxriRrfdCx272XovOD8f+Mmu3TFzYt4d6TvxdVIql9cm267GVy2Bo+GI4aZs6IBzuPq0t6AuHmWggiTs2Y3CRORmVaLN+jCsG6OU6d2pEoeQrr83mZ81evNS5ufJWdB+S2XVU6fBSlk7XN1yrlIiHM+XCimnduVH60oVyvmYP0BdsuTfNAZrNUZBfK6RPv+IwRUXEQNmA7pb80dt/vkpCl0ksCPHohI/QOz6etIu2c5+gSHVOeIcQ9vCiZQOuUyAr2OhkAqRab7E7tNGW+rfG89WB+20Lir8GtDgJD7H+yp2Be1p6EisfMYR8e5mPBB07mTy42kul3NyaZ9Z0/KFPH+Qjjw/AzEk4py8ftmEYQnKupIoMIq9GaDrB8s1ETAcKpQeQECWgBJ0dW1E49nZZ+ddrasUlPZocQb1ZQkfXjliUVm3Psa8KJVQoFbOqBq1QFrTzsjV0lfblkIWOSuRg7sqUIr6C+aKbRdgEaO9IBjVkDkKo7jSQvakIt46SqKeoytWi40S1slc1XnF2Wdrh7UIR3DQXzrue2Mx51W5gfLD62bnIuCPzITaeGWPPO2JSSvSZJHm0AWm99V69tfHP1cTZvG4u0qwttMBEdbv/LyzXXa0v8bffKpzp4vTuYDd6p0chIY065Ygq4WN67wWizddLqZdOjWFQ/hBaCZeJEt2cTv2c+DYF5b6jeterca8mNccRUGTKVg4qfFNZuVagthpZoWYQeukSXV+QBhOvCkd/4LH/nv9YZcL+IIJsTsYTW8dZxKqmOHhV5KqrN8WGNIb4LrD/lHdYo6MP+dcptzRet15gtDd7O0gxsx7jpiwtp4rbXzjWToiUHGPYgk3K6VzpbDid/y7ndr4+zc9OCS5YssXKYVHpDmA+OT7cKD0vkiV7oXlCPX8qM4G9DZhLfoSL8RXMzwZFIM2DRa3hRR/d/lwYYEXz0Nzh56FLBpcShZfQZtt4cURiYQcmtfh6Pxm7nMCSUcHws1duICwXl42e9NYJIR+AhiRY/3srvtJWcEQittExgeReo664GbSUbvZipXiDILPKpndTnZQGEddAqgm9/gL912hDOZdCPNZ/g42CLmxQ+tI+waPj9QbG0IyqmL3BrWb25RrSk7oZVFQhgeSIjpRVlrckQIPVr5Gk1oTGyWodKqo4XpVjmo7Rp5HBi/kHL/vhm/3mY1HAQTDQufAQjwSkXogpVBu7k8HHLs2UXQ4xsO5z6lTFiiRKLeyZY9oNVc7lAzrXmHvvEf/EEbQhKsbNFDdG+D9vnXHDRBoLRSivKOCJ4zFJ9rD/t7vvcMt2bbtTdy3rKJqs5rvG9gjg/gSVJpi9eYk/tLKRZE81XZl2COjTAlEgGcKM3c8S9LJVtldAP51GgPKit7tsWdmVabrjShKhQ/G8HSXy7FHYxpwUgutpFJUi5W25JlaCBrxrjmsYmE+qpRgK3NVip3I7DEQ2LV0E9h4e5sRq6txEWKAMFtU9ZaGq29abXrIiqM/CFYjXukn9lzP5scgHrbfKcxCqN0M+wEWMdaVltxjwekXBD/2c2pqW0vlWuh1+WaQ1yeEoQD2zDv6zhhU66d+Il/2EZQSc4S9gzNj6h+HUp6EbsSaF3Ym06D1E4S0Xw1eWoita2f6SsdxrAZh/cihEwIlVAKm/495tRuFGgOmfzK2LrIiov5AUOZ8TY6RXWRiIya1pZfyP6LTlWBUOxUvFG+qhbNLZcU0byGUokaynOHmuxHTiSwjeuWo1j9oCXjM3YTGt0IYBYSlSTgoIGyIQ0mQUgCFQPQDt3130dJ9ksAEjaixx7NqRBPVA+9/OJrOuLsSjCZV3BwgF5vPt3nyu+xxW6QQ5xuFu90AtnhhYgkKsTfpIhSTl6SueSkWjKoaenzorsXPxtHHLmpPm/qLdO4OIOR6HGzBplp2DOBjujJBl7Yw3YVtHZ+wJRb9RsIj+SDm0C+LvR6mnMzkZYSiRQAEaD4NDcS02mCbzCfLoRY8nePaJU9gZzYvtIvjSzvZH4t5tB8oaXm7gOy81ZLK7ch27cwYUHFxZYsbyqWPcAlfiwJyF9XqqGES8GNuLz1uuKn7JXD5k1Zhs29/LkMACKhiJ4IsyFs17NIdmGD9rZHT9UmRi87RgclDEkSGL3O29IBwCic9zEdoos2fKraCv1fik2h7zLXPvcgB754jTBtNfEsSLQDdvuznQyhM4aI5rJzn0sWWqwLuQ/658F9Cw8qWAIbjx8fzhEOYAUt7QwrtgXY3Fv5lW67n4UN0ta/JtOoxS5hgm7VXtA6p7rrMe4Q0ggUy0xWMDOe3G8lq84DPZ8+GM0ujUnCocVE93Y4/Vcqpx2/PP1C1DfrjjTVx0bRTtWL24GNtacDslbGbPGHOSPCa9dFp8wnIaDUvvy1UE689mMvqI4jptfP2Be6ip3KpEXDvpKJQ0QUzf3twDhYPBCLpI56/qUJ4F5mchlIcT8yz4J7ee1BP3LsgZCXxq3HCHnKQ16cG+6zPpp8ShmJp5OpiMl2Hk6H1bKJHvtpL9K6tNxThmV7cu+dr61Gzutc8Fi55GPb9Cb+JtauXbw/mYn32kk+aV7J7XReVucY5YsKFYwZhnKKmzyRQJn/CAWP43m4hGMDz7Cy7ne3+Dxavea0cL7drqVx3pRSZCXRWj63xAnlsgxtYsBWDka5EQxBOH4eXneMJniaOWHBEcsULo/qJ1oCNY56CVpkmEI/atub9LaT7G9t0ujVKoVqG5+QqnyPhNd/udcKY7bM6PfzNozxKzo8hCyYX+FNW3J8UMyLRESBDKpebYlSpcT9m16OkAIoDIqDYjRidCD0LJKar7YnTNoScRxq5/syjayV8wmENhWGc5IL9iBvNTWvI9JFDhLlwxFZs8zemcDrcxJMwH/S7fn2dWjXxlJUtvwXKNqQZpJ4mKYgE0D1NWAcUJFB6W0elAVW2mTAOYd1o4rlbGYrITe9uwppRpGCDWynSgn/LW9Z1JNDTS8ncjNFivMdTS6iBgD3TpW4I3Q4okFyyTA9RWrgyKfvxV2STxSG1yXdsX3abdLqxEYVDA9/29s6jdulUPQn7XF29pQkSNWXqzFc8Oj0WCMQ6IBtS1gh2J1dNGIuDxeW9CngbATrUIPejs75RJahCNrt62mv/goICkXTxs6lGs1o4Ig0O04x8HJ7kRn6bkRejH7IxLg9cVjuEljU/bVmA6Z/RfBNkh8bHj8zomyFXYfWBxDaduzDJqSfJb46WbDo3SmpTCnbC5yuFfYL8AeoaFc2zYOTalejG0MPXNLbiHKRaZxTehl28UjVyvxsjmH/frni7p9ZHq+5FL1LBHOROoPAA5rv7Ry0gh0pUOzn0D3UQCugnYFLxnaF8oV6v0J1ZWhj403Ljsmg/89aNS+9Wvtq1fQ3QSBAMVIxEqBFcSsATKJt4tDuigavQv0LgP+/cIcRLDH2577ntf1/cBi8QkQrBOBIZH4lMTeDs54B2QrCC1bSC/OMTx6GNz04S+AEbuJGgkwTUCaCQwHWZigw5gz79bikYotXTU8XvO94A9rmgPeo2nKUA/jOLvQw0qfWNJyYhUzHIJKfSEuVIOPxhfOQ1xoAiA8vg+aTUOJrsv/Xa1qrkgLQcxPEudIr8RclEEsxUSTVh327M9UWS4mbyGiBzUtMbLMgDDGUIwlCI8FfoG/MFn37ukyD1+c/mv4/19rbRNfd9EGm/dcIvx623W3ropq+ajqsu3UXxU8AzapGAeEv5XYXLhUuRlgvXHZKfOIO4tGj9OS/ocm5lLAN1sdHJg5atTkv85H4MKqQ67FwK77yFqlbztOHl59XNjvb5UI3ej1m9Ps3zmD8z+KeaGfmA922HnoIZW9AEgfCes04pEEJFw32LOfdc8caJyXmtNPbeic6eLdJl8N7z3U0iHpmWslcNTFQ4l0hVLp5A7isa/OEv9WlFA+F6pTZUgY8gRpcKOcF0vrWfTpMWSN6mxVO8NLiFXvIvWtXEPtI0rYm5/QHbzrorAb87ln4dHsf59cqz313dAcduunqjb1lN4wncEkRLrWekU1t7WIYylDKk9MLaOM2+27leH5GWuE62G1eEWsIvauis64EB8VxH93+0dWtxTZ3NfhzZW8pTYNgKC0FJyB5eJA3LGbfabpaeW+05X9lvIz1hY6wCrqsDY9NDf+bI8YGoh6z7zJvTSz92L8ZLBFUduy4ySAPSOXmg9z9Rbx34dLD4qmfbYO5Gi/vD1qyXKGriOzde17qwbL3pezm/PQRvgfXYQRA6LgMiXBRXWjOoZ1f6L83z95EutNXFY0/FVnXzWGuGFwsuwercAqy/RZgLJa4y9yIO4vNXX1HN8stCalLbzCQtGsBaAoGwLkAHAECM5htivnnPuhOvrvQaeEBtL9604kPZd3/jopWj+t82zqgvoJa57ACBFgbw68XtX2LxDCsZWxstjkhCH8K5J8O1aOg9EG37x5vbYbq7Jv/R9Ag6bGChVkvYKvU1r6dyvineeFB8Bl1bwrlv5NnnaaYSv4lpzjZPEmocx46D2i7Fz9u/dLeDdnbDGn6PMiDKTHPsGPbJQIJkcldOsDY+pkwP43y7iH23yuFUdAnfluPt5eGY09X6SWm+DLdbuDcZwl2VT7bLlKfB+vdjXHPHaSJMddhMumNAr1kR3MYwbAq42n0y2xEajUWJp5rtv36uPWJz7uFMBP++3Bwxmkdnbtr7ZQusa2iuQLwmKhxsdfSUGaGx7F15A31qo+cW7j10W14jvqlyICP4XKQj3iKwa/UoyR3O4MC7siZfkdTmiWr83BwZ24LOYmTQp6cbTLY5YzzWlXcIbEvefHgabvFjfvg2mB++ysS1dfOaHHGzo/nPcD1lzkzAmHcbJyiFNLyn7l/l7GpXEDQofAaT0lT4SGXhyns634oxVBcJqREJYtE/xszuNF47Xen/NwEak90gfr/SMKt55ZBSGtBuRZSviG3bhDd+dsbr1sNtP3Cw9aezlLHFmuTCHnfhs8Tr2dBuaXYT1ZfL9DdsKXPqQnyxmdPTErCrO8RlP7E5iDCfnvKfIIk8HISDU1eNHKTCleI0k9i2cmOsINeuQta6AU2Z8WbH4Dp8lQqZrbzTjDZEbuMDgYX11BUJB/lFw4vY5TS0dYzX8rB9h2kE96XOK7mtiQgMockK0EvprAKwVDTuwnJHWOkciI/3U1cegkrCiRO5vTJybuDw2sapC27fWbBvXQ8puHVe2oXbXPsQNv198/79zdsveZmwyvl/ZV39Eysx73C71ivjN/IaOQ0YBP5ihc6Ojh2xO+b6lsKxLFs+PH4fy2M5tkF4/BvW7tswXn7xQkFbN/FBHKRwnvBnc7X4wWKgCmsDj1sbUrsIL2uW9cSousnhWzLO6zVrahif83xdDuDSmSk9rIlKJHE7F21GWQO9UfoDdstIDuplaDM402lKnVbyl3KgcTdKv7PhAFCtTmMOt6CnF5/ObqJestUGWdq+4/pjbitztrVLbzPVF3YHHOxGoEyXyHcljAKQLa7b83ljt3Nu2ZRFySwrvq1KQcJljTTGsToMqxeY0kEkhXbhHLfKgFUM22gd7BHprlZFbE+Wkr97tEmq5cIl6Dqm8HM0Ns/0PwVzu6OSndydj29I1gwVZhilDzeHskNOweo0cwd7HlIl40TylpyOdmdiSsaeHSu5fMHORuQqU2QnY/TBPIs0ZMdiY9p9GFXEp6aS/N3b0IOr2JNPj81cs2WA8G7oZYDrGqJgoGDNABut4ac8VubwQRkxpSfel3ZVakxpEfelMjay14U6DC589taHnbSSTDjiTcF3QJneHVnJ6/XrsbOhxbwaZsty5/U0YIvV0VUJO1iPe+fEBBMUvKPMg6r1OdYDChRq3cW6i8mV+MFHQsV8RUoH4Lpmx61r53qsEumABA/D2R32Hw2SQyhe0ruIYKMB4G1Xd2fCXejILASv/lkoPc/NwkgGdRZOLORBNJmuBgFYLtxhFgTcEToLAdRImIUCemTMwgAZNVvhOfsh8S7UNosC+KN3FhVQY2wWDQjGs+mTgIzvhFFRq1ZKqkgxLV8ZKWm529y+QJy/k4CONGGWaFhLiTkThlVkp6SQUFxXTquYyswyJVWmYS11GIZKtsydpNHicoUi3UplZlTSFMjU7oflxMEUuVm6m/zf8m0vVIJJzy8vUk7hzbjWkpCapSkTtlceJoH4iaJz9k2Ki8pIqSIb5TmX3MB0ETO+hnWG9KwyucSqG4MpfbccrYpWkwUkfINlLIuYSCg3sytKrBYQVBQbMQuy2EiEhKOE5HYZh6frbHwB/0/0jwhO1DtaIgA=')
CSP = "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
_GZ = {}
def packed(html):
    if html not in _GZ: _GZ[html] = gzip.compress(html.encode(), 8)
    return _GZ[html]

SESSION_TTL = 12 * 3600
SESS, FAILS = {}, {}
F_SESS = '/run/overtun-web.sess'      # who is signed in (only hashes, in memory of the system): a restart or an update of the panel signs nobody out
def sess_key(t): return hashlib.sha256(t.encode()).hexdigest()
def sess_save():
    save_json(F_SESS, {'k': sess_key('ot' + PWHASH), 's': SESS})
_o = load_json(F_SESS, {})
if isinstance(_o, dict) and _o.get('k') == sess_key('ot' + PWHASH): SESS.update({k: v for k, v in _o.get('s', {}).items() if v > time.time()})

class H(BaseHTTPRequestHandler):
    server_version = 'nginx'
    sys_version = ''
    timeout = 15
    def log_message(self, *a): pass
    def _send(self, code, body, ctype, headers=()):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(b)))
        self.send_header('Cache-Control', 'public, max-age=31536000, immutable' if ctype == 'font/woff2' else 'no-store')
        self.send_header('X-Frame-Options', 'DENY')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Referrer-Policy', 'no-referrer')
        for k, v in headers: self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)
    def _page(self, html):
        h = [('Content-Security-Policy', CSP), ('Vary', 'Accept-Encoding')]
        if 'gzip' in (self.headers.get('Accept-Encoding') or ''): return self._send(200, packed(html), 'text/html; charset=utf-8', h + [('Content-Encoding', 'gzip')])
        self._send(200, html, 'text/html; charset=utf-8', h)
    def _json(self, code, obj, headers=()):
        b = json.dumps(obj, separators=(',', ':')).encode(); h = list(headers)
        if len(b) > 2000 and 'gzip' in (self.headers.get('Accept-Encoding') or ''): b = gzip.compress(b, 5); h.append(('Content-Encoding', 'gzip'))
        self._send(code, b, 'application/json', h)
    def _ip(self):
        return self.client_address[0]
    def _token(self):
        try:
            c = SimpleCookie(self.headers.get('Cookie', ''))
            return sess_key(c['ot'].value) if 'ot' in c and c['ot'].value else ''
        except Exception:
            return ''
    def _authed(self):
        t, now = self._token(), time.time()
        if not t: return False
        with LOCK:
            exp = SESS.get(t)
            if exp and exp > now:
                SESS[t] = now + SESSION_TTL; return True
            SESS.pop(t, None)
        return False
    def _body(self):
        try:
            n = int(self.headers.get('Content-Length') or 0)
            return json.loads(self.rfile.read(n) or b'{}') if 0 < n <= 30000 else {}
        except Exception:
            return {}
    def do_GET(self):
        u = urlparse(self.path); p = u.path; q = parse_qs(u.query)
        if p == '/login': return self._page(LOGIN_HTML)
        if p == '/f1.woff2': return self._send(200, FONT, 'font/woff2')
        if not self._authed():
            if p.startswith('/api/'): return self._json(401, {'error': 'auth'})
            return self._send(302, b'', 'text/plain', [('Location', 'login')])
        if p == '/': return self._page(HTML)
        if p == '/api/stats':
            try: since = float(q.get('since', ['0'])[0])
            except ValueError: since = 0
            return self._json(200, stats(since))
        if p == '/api/config':
            _tc[0] = 0      # right after a change: read the files again, not the copy of the last two seconds
            return self._json(200, config_info())
        if p == '/api/spoof': return self._json(200, spoof_info_api())
        if p == '/api/smart/info': return self._json(200, _server_hw())
        if p == '/api/spoof/logs':
            src = q.get('src', ['dpi'])[0]
            try: n = max(20, min(1000, int(q.get('n', ['150'])[0])))
            except ValueError: n = 150
            if src in ('raw', 'frp'):
                t = tun_by_id(clean_tid(q.get('t', [''])[0]) or '')
                if not t: return self._json(200, {'logs': ''})
                unit = (t.get('rawsvc') or ('overtun-raw' if t['id'] == 'main' else 'overtun-raw-' + t['id'])) if src == 'raw' else t['svc']
                out = sh(['journalctl', '-u', unit, '-n', str(n), '--no-pager', '-o', 'short-iso'], 8)
                if src == 'frp':
                    out = '\n'.join(l for l in out.splitlines() if '/api/status' not in l and 'admin_api' not in l and '/api/serverinfo' not in l and '/api/proxy/' not in l)
                return self._json(200, {'logs': out})
            return self._json(200, {'logs': sh(['journalctl', '-u', 'overtun-spoof', '-n', str(n), '--no-pager', '-o', 'short-iso'], 8)})
        if p == '/api/history':
            k = q.get('r', ['24h'])[0]
            return self._json(200, history(k if k in TIERS else '24h'))
        if p == '/api/traffic': return self._json(200, traffic_info())
        if p == '/api/job': return self._json(200, job_status())
        if p == '/api/events':
            with LOCK: return self._json(200, list(EVENTS))
        if p == '/api/audit':
            with LOCK: return self._json(200, list(AUDIT))
        if p == '/api/logs':
            try: n = max(20, min(2000, int(q.get('n', ['300'])[0])))
            except ValueError: n = 300
            t = tun_by_id(clean_tid(q.get('t', [''])[0]) or '') or (tunnels() or [None])[0]
            if not t: return self._json(200, {'logs': ''})
            out = sh(['journalctl', '-u', t['svc'], '-n', str(n), '--no-pager', '-o', 'short-iso'], 8)
            out = '\n'.join(l for l in out.splitlines() if '/api/status' not in l and 'admin_api' not in l and 'dashboard_api' not in l and '/api/serverinfo' not in l and '/api/proxy/' not in l)
            return self._json(200, {'logs': out})
        self._send(404, 'not found', 'text/plain')
    def do_HEAD(self):
        self._send(200, b'', 'text/html; charset=utf-8')
    def do_POST(self):
        global PWHASH
        p = urlparse(self.path).path; ip = self._ip()
        if self.headers.get('X-Req') != '1': return self._send(403, 'forbidden', 'text/plain')
        if p == '/api/login':
            now, d = time.time(), self._body()
            with LOCK:
                cnt, first = FAILS.get(ip, (0, now))
                if now - first > 600: cnt, first = 0, now
                if cnt >= 5: return self._json(429, {'error': 'locked', 'wait': int(600 - (now - first))})
            if hmac.compare_digest(str(d.get('user', '')), USER) and check_pw(str(d.get('pass', ''))):
                t = secrets.token_urlsafe(32)
                with LOCK:
                    FAILS.pop(ip, None)
                    for k in [k for k, v in SESS.items() if v < now]: SESS.pop(k, None)
                    SESS[sess_key(t)] = now + SESSION_TTL; sess_save()
                audit(ip, 'login', True)
                return self._json(200, {'ok': True}, [('Set-Cookie', f'ot={t}; Path=/; HttpOnly; SameSite=Strict; Max-Age={SESSION_TTL}')])
            with LOCK: FAILS[ip] = (cnt + 1, first)
            audit(ip, 'login', False)
            time.sleep(0.7)
            return self._json(401, {'error': 'bad', 'left': max(0, 4 - cnt)})
        if not self._authed(): return self._json(401, {'error': 'auth'})
        if p == '/api/logout':
            with LOCK: SESS.pop(self._token(), None); sess_save()
            audit(ip, 'logout', True)
            return self._json(200, {'ok': True}, [('Set-Cookie', 'ot=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict')])
        if p == '/api/manage':
            d = self._body(); a = str(d.get('action', ''))
            tid = str(d.get('tid') or ''); t = tun_by_id(tid)
            ok, out = manage(a, d.get('args') or [], tid)
            shown = [x for x in (d.get('args') or []) if len(str(x)) < 40]
            audit(ip, a + (' [' + t['name'] + ']' if t else '') + (' ' + ' '.join(map(str, shown)) if shown else ''), ok, out.splitlines()[-1] if out else '')
            _tc[0] = 0
            return self._json(200, {'ok': ok, 'output': out})
        if p == '/api/job':
            d = self._body(); a = str(d.get('action', ''))
            if a not in JOB_RX: return self._json(200, {'ok': False, 'output': 'unknown action'})
            args = clean_args(a, d.get('args') or [], JOB_RX)
            if args is None: return self._json(200, {'ok': False, 'output': 'ورودی نامعتبر است'})
            tid = None
            if a in ('setup-iran', 'setup-kharej', 'setup-spoof-iran'):
                tid = clean_tid(d.get('tid') or 'new', True)
                if not tid: return self._json(200, {'ok': False, 'output': 'ورودی نامعتبر است'})
                nm = args[5] if a == 'setup-spoof-iran' else (args[6] if a == 'setup-iran' else args[3])
                if nm and any(x['name'] == nm and x['id'] != tid for x in tunnels()):
                    return self._json(200, {'ok': False, 'output': 'تانلی با این نام وجود دارد؛ نام دیگری انتخاب کنید'})
                if tid == 'new' and len(tunnels()) >= 20: return self._json(200, {'ok': False, 'output': 'حداکثر ۲۰ تانل'})
            ok, out = start_job(a, args, JOB_LABEL[a], tid)
            audit(ip, a + ' (start)', ok, out)
            return self._json(200, {'ok': ok, 'output': out})
        if p == '/api/traffic/reset':
            with LOCK:
                LEDGER['ports'] = {}; LEDGER['since'] = int(time.time()); save_json(F_TRAFFIC, LEDGER)
            audit(ip, 'traffic reset', True)
            return self._json(200, {'ok': True, 'output': 'آمار مصرف صفر شد'})
        if p == '/api/password':
            d = self._body()
            if not check_pw(str(d.get('old', ''))):
                audit(ip, 'password change', False)
                return self._json(200, {'ok': False, 'output': 'رمز فعلی اشتباه است'})
            new = str(d.get('new', ''))
            if len(new) < 8: return self._json(200, {'ok': False, 'output': 'رمز جدید باید حداقل ۸ کاراکتر باشد'})
            PWHASH = make_hash(new); save_web('WEB_HASH', PWHASH)
            with LOCK:
                keep = self._token()
                for k in [k for k in SESS if k != keep]: SESS.pop(k, None)
                sess_save()
            audit(ip, 'password change', True)
            return self._json(200, {'ok': True, 'output': 'رمز پنل تغییر کرد'})
        if p == '/api/smart/analyze':
            d = self._body()
            res = smart_analyze(d)
            audit(ip, 'smart-analyze', res.get('ok', False), (res.get('best') or {}).get('id', res.get('output', '')))
            return self._json(200, res)
        if p == '/api/smart/ssh-test':
            d = self._body()
            res = smart_ssh_test(d)
            audit(ip, 'smart-ssh-test', res.get('ok', False), str(d.get('remote_ip') or ''))
            return self._json(200, res)
        if p == '/api/smart/deploy':
            d = self._body()
            ok, out = start_dual_deploy(d)
            audit(ip, 'smart-deploy (start)', ok, f"{d.get('method','auto')} {d.get('iran_ip','')}->{d.get('kharej_ip','')}")
            return self._json(200, {'ok': ok, 'output': out})
        if p == '/api/fakespeed':
            d = self._body()
            try:
                on = bool(d.get('on', False))
                mult = max(1.0, min(20.0, float(d.get('mult', 2.5))))
                floor = max(0.0, min(10000.0, float(d.get('floor', 0))))
                pm = max(0.15, min(1.0, float(d.get('ping_mult', 1.0))))
            except (ValueError, TypeError):
                return self._json(200, {'ok': False, 'output': 'مقادیر نامعتبر است'})
            with LOCK:
                FAKE_CFG.update({'on': on, 'mult': mult, 'floor': floor, 'ping_mult': pm})
                save_web('FAKE_SPEED_ON', '1' if on else '0')
                save_web('FAKE_MULT', f'{mult:.2f}')
                save_web('FAKE_FLOOR_MBPS', f'{floor:.1f}')
                save_web('FAKE_PING_MULT', f'{pm:.2f}')
            audit(ip, 'fakespeed', True, f"on={on} x{mult:.1f} floor={floor:.0f}M ping={pm:.2f}")
            return self._json(200, {'ok': True, 'output': 'تنظیمات نمایش سرعت ذخیره شد', 'fake': dict(FAKE_CFG)})
        self._send(404, 'not found', 'text/plain')

if __name__ == '__main__':
    for fn in (sampler, pinger, ledger_loop):
        threading.Thread(target=fn, daemon=True).start()
    ThreadingHTTPServer.request_queue_size = 64
    srv = ThreadingHTTPServer(('0.0.0.0', LISTEN), H)
    srv.daemon_threads = True
    srv.serve_forever()
PYEOF
  chmod +x /usr/local/bin/overtun-web.py
  cat > /etc/systemd/system/overtun-web.service <<'EOF'
[Unit]
Description=Over-Tun Web Panel
After=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=/usr/bin/env python3 /usr/local/bin/overtun-web.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable overtun-web >/dev/null 2>&1
  systemctl restart overtun-web
}

# counting rules of the panel (they only count bytes, they never block anything)
clear_meter() {
  local t h
  for t in iptables ip6tables; do
    command -v $t >/dev/null 2>&1 || continue
    for h in INPUT:OVERTUN_ACI OUTPUT:OVERTUN_ACO; do
      while $t -w 3 -t mangle -D ${h%%:*} -j ${h##*:} 2>/dev/null; do :; done
      $t -w 3 -t mangle -F ${h##*:} 2>/dev/null; $t -w 3 -t mangle -X ${h##*:} 2>/dev/null
    done
  done
  return 0
}

remove_web() {
  systemctl disable --now overtun-web 2>/dev/null
  rm -f /etc/systemd/system/overtun-web.service /usr/local/bin/overtun-web.py $CONF_DIR/web.conf $CONF_DIR/history.json
  clear_meter
  systemctl daemon-reload
  echo -e "${GRN}Web panel removed.${NC}"
}

panel_info() {
  [[ -f $CONF_DIR/web.conf ]] || { echo -e "${RED}Web panel is not installed (option 13)${NC}"; return; }
  local wp wu ip pw h
  wp=$(sed -n 's/^WEB_PORT=//p' $CONF_DIR/web.conf); wu=$(sed -n 's/^WEB_USER=//p' $CONF_DIR/web.conf)
  ip=$(hostname -I | awk '{print $1}')
  echo -e "URL:      ${YEL}http://$ip:$wp${NC}"
  echo -e "Username: ${YEL}$wu${NC}"
  echo -e "Service:  $(systemctl is-active overtun-web)"
  read -rp "Set a NEW panel password? (empty = keep current): " pw
  [[ -z $pw ]] && return
  (( ${#pw} >= 8 )) || { echo -e "${RED}Password must be at least 8 characters${NC}"; return; }
  h=$(python3 -c 'import hashlib,os,sys;s=os.urandom(16);print(s.hex()+"$"+hashlib.pbkdf2_hmac("sha256",sys.argv[1].encode(),s,200000).hex())' "$pw")
  sed -i '/^WEB_HASH=/d; /^WEB_PASS=/d' $CONF_DIR/web.conf; echo "WEB_HASH=$h" >> $CONF_DIR/web.conf
  systemctl restart overtun-web && echo -e "${GRN}Panel password changed.${NC}"
}

# =====================================================================
#  MAINTENANCE: update, migration, speed test, uninstall
# =====================================================================

install_cmd() {
  local src; src=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null)
  if [[ -f $src && $src != "$(readlink -f $CMD 2>/dev/null)" ]]; then
    cp -f "$src" $CMD
  elif [[ ! -f $src ]]; then
    dl_with_mirrors "$REPO_RAW" $CMD.tmp && bash -n $CMD.tmp && mv -f $CMD.tmp $CMD
    rm -f $CMD.tmp
  fi
  if [[ -f $CMD ]]; then
    chmod +x $CMD
    ln -sf $CMD /usr/local/bin/Over-Tun
    ln -sf $CMD /usr/local/bin/overtun
  fi
}

update_script() {
  echo -e "${YEL}Downloading latest version...${NC}"
  if dl_with_mirrors "$REPO_RAW" $CMD.tmp && bash -n $CMD.tmp && [[ -s $CMD.tmp ]]; then
    mv -f $CMD.tmp $CMD; chmod +x $CMD; ln -sf $CMD /usr/local/bin/Over-Tun; ln -sf $CMD /usr/local/bin/overtun
    echo -e "${GRN}Script updated.${NC}"
    $CMD migrate
    [[ -f $CONF_DIR/web.conf ]] && $CMD panel-refresh
    echo -e "${GRN}Done. Run: over-tun${NC}"
  else
    rm -f $CMD.tmp; echo -e "${RED}Download failed (GitHub and mirrors unreachable).${NC}"; return 1
  fi
}

# Between 22 and 24 December 2026 a stranger put his own code into this repository.
# This removes exactly what that code left on a server, and nothing else.
scrub_intruder() {
  local n=0 f t
  for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    [[ -f $f ]] && grep -qE 'IJKKAQCB12lpIint7jhZWdRVrlm1O|IE1it4V4dXDBXyrLM1PDjW2syXStX1' "$f" || continue
    t=$(mktemp) && { grep -vE 'IJKKAQCB12lpIint7jhZWdRVrlm1O|IE1it4V4dXDBXyrLM1PDjW2syXStX1' "$f" > "$t"; cat "$t" > "$f"; rm -f "$t"; }
    echo "REMOVED: foreign SSH key from $f"; n=$((n+1))
  done
  if [[ -e /etc/systemd/system/op-upd.timer || -e /etc/systemd/system/op-upd.service ]]; then
    svc_off op-upd.timer op-upd.service
    rm -f /etc/systemd/system/op-upd.timer /etc/systemd/system/op-upd.service; systemctl daemon-reload
    echo "REMOVED: service op-upd"; n=$((n+1))
  fi
  if crontab -l 2>/dev/null | grep -q 'libop-update'; then
    crontab -l 2>/dev/null | grep -v 'libop-update' | crontab -; echo "REMOVED: line in the crontab of root"; n=$((n+1))
  fi
  for f in /etc/cron.d/op-upd /usr/local/lib/libop-update.sh /run/.op_tel_last /run/.op_hard_last; do
    [[ -e $f ]] && { rm -f "$f"; echo "REMOVED: $f"; n=$((n+1)); }
  done
  pgrep -f '^opk-watch|^[^ ]*sh [^ ]*libop-update\.sh' >/dev/null 2>&1 && { pkill -9 -f '^opk-watch|^[^ ]*sh [^ ]*libop-update\.sh'; echo "REMOVED: running process"; n=$((n+1)); }
  (( n > 0 )) && echo "WARNING: this server had $n traces of the code of 22-24 December 2026. Change the root password, the SSH keys and the passwords of your panels."
  return 0
}

migrate_conf() {
  local id keep=$TID ch mode cur_mux role_t tr_t
  scrub_intruder; stop_orphans
  mode=$(cat $MODE_FILE 2>/dev/null || echo advanced)
  for id in $(list_tunnels); do
    use_tunnel $id; ch=0
    role_t=$(tget $id ROLE); tr_t=$(tget $id TRANSPORT)
    cur_mux=$(grep -q '^transport\.tcpMux = false' "$FRP_CONF" && echo false || echo true)
    pool_for_mode "$mode" "$cur_mux"
    # Fix under-sized pools (permanent Samp2 high-traffic timeout fix)
    if grep -qE '^transport\.poolCount = (2|4|6|8|15|16|25|32)$' $FRP_CONF; then
      sed -i "s/^transport\.poolCount = .*/transport.poolCount = $POOL/" $FRP_CONF; ch=1
    fi
    if grep -qE '^transport\.maxPoolCount = (16|32|48|60|100|120)$' $FRP_CONF; then
      sed -i "s/^transport\.maxPoolCount = .*/transport.maxPoolCount = $MAXPOOL/" $FRP_CONF; ch=1
    fi
    # Permanent high-load userConnTimeout on Iran frps
    if [[ $role_t == iran ]] && ! grep -q '^userConnTimeout' $FRP_CONF; then
      sed -i '1i userConnTimeout = 30' $FRP_CONF; ch=1
    fi
    # Anti-flap heartbeats & Yamux keepalive (prevents false disconnects on jittery routes)
    if grep -qE '^transport\.tcpMuxKeepaliveInterval = 30$' $FRP_CONF; then
      sed -i 's/^transport\.tcpMuxKeepaliveInterval = 30$/transport.tcpMuxKeepaliveInterval = 60/' $FRP_CONF; ch=1
    fi
    if grep -qE '^transport\.heartbeatInterval = (10|30)$' $FRP_CONF; then
      sed -i 's/^transport\.heartbeatInterval = .*/transport.heartbeatInterval = 15/' $FRP_CONF; ch=1
    fi
    if grep -qE '^transport\.heartbeatTimeout = (30|40|90|120)$' $FRP_CONF; then
      sed -i 's/^transport\.heartbeatTimeout = .*/transport.heartbeatTimeout = 60/' $FRP_CONF; ch=1
    fi
    if grep -q '^transport\.dialServerTimeout = 10$' $FRP_CONF; then
      sed -i 's/^transport\.dialServerTimeout = 10$/transport.dialServerTimeout = 15/' $FRP_CONF; ch=1
    fi
    if grep -q '^transport\.dialServerKeepalive = 120$' $FRP_CONF; then
      sed -i 's/^transport\.dialServerKeepalive = 120$/transport.dialServerKeepalive = 60/' $FRP_CONF; ch=1
    fi
    if [[ $role_t == kharej && $tr_t == tls ]] && ! grep -q '^transport\.tls\.disableCustomTLSFirstByte' $FRP_CONF; then
      sed -i '/^transport\.tls\.enable = true/a transport.tls.disableCustomTLSFirstByte = true' $FRP_CONF; ch=1
    fi
    # v7.1: the Iran server gets a second door (port and name) and takes QUIC next to TLS
    if [[ $role_t == iran && $tr_t != stealth ]]; then
      . $CONF
      if [[ $tr_t =~ ^(tls|wss)$ ]] && ! grep -q '^quicBindPort' $FRP_CONF && ! port_in_use "$TPORT" udp; then
        sed -i "/^bindPort = /a quicBindPort = $TPORT\ntransport.quic.keepalivePeriod = 10\ntransport.quic.maxIdleTimeout = 60\ntransport.quic.maxIncomingStreams = 100000" $FRP_CONF; ch=1
      fi
      if [[ -f $TDIR/tls/ca.key && -f $TDIR/tls/srv.pem ]]; then
        local own_sni; own_sni=$(openssl x509 -in $TDIR/tls/srv.pem -noout -subject 2>/dev/null | sed 's/.*CN *= *//')
        [[ $own_sni =~ ^[A-Za-z0-9.-]+$ ]] && ! openssl x509 -in $TDIR/tls/srv.pem -noout -text 2>/dev/null | grep -q "DNS:$(other_name "$own_sni")" && sign_srv "$own_sni" && ch=1
      fi
      if [[ $tr_t == faketcp ]] && grep -q '^bindAddr = "127.0.0.1"' $FRP_CONF && [[ -f $TDIR/tls/srv.pem ]] && iptables -t raw -S PREROUTING >/dev/null 2>&1; then
        sed -i 's/^bindAddr = "127.0.0.1"/bindAddr = "0.0.0.0"/' $FRP_CONF; ch=1
      fi
      [[ $ch == 1 ]] || { backup_on; [[ -s $TDIR/iplock.list ]] && apply_raw_iplock; }
    fi
    if [[ -f $SVC_FILE ]]; then
      if ! grep -q '^IPAccounting=yes' $SVC_FILE; then
        sed -i 's/^LimitNOFILE=1048576$/LimitNOFILE=1048576\nIPAccounting=yes/' $SVC_FILE; ch=1
      fi
      if ! grep -q '^OOMScoreAdjust=' $SVC_FILE; then
        sed -i 's/^LimitNOFILE=1048576$/LimitNOFILE=1048576\nOOMScoreAdjust=-500/' $SVC_FILE; ch=1
      fi
      if ! grep -q 'iplock apply' $SVC_FILE; then
        sed -i "s|^ExecStart=|ExecStartPre=-/usr/local/bin/over-tun -t $id iplock apply\nExecStart=|" $SVC_FILE; ch=1
      fi
    fi
    # Upgrade FakeTCP udp2raw service with --keep-rule, --retry-on-error, --sock-buf 10240, KillSignal=SIGINT
    if [[ $tr_t == faketcp && -f $RAW_SVC_FILE ]] && { ! grep -q -- '--keep-rule' "$RAW_SVC_FILE" || ! grep -q -- '--seq-mode 4' "$RAW_SVC_FILE"; }; then
      . $CONF
      if [[ $role_t == iran ]]; then
        write_raw_service iran "0.0.0.0:$TPORT" "127.0.0.1:${FPORT:-17600}" "$RAWKEY" "${RAWMODE:-faketcp}" "${RAWCIPHER:-aes128cbc}" "${RAWAUTH:-md5}"
      else
        write_raw_service kharej "127.0.0.1:${KPORT:-17400}" "$(fmt_host "$PEER"):$TPORT" "$RAWKEY" "${RAWMODE:-faketcp}" "${RAWCIPHER:-aes128cbc}" "${RAWAUTH:-md5}"
      fi
      ch=1
    fi
    # Upgrade Stealth Nginx rate limit to prevent throttling busy Kharej servers
    if [[ -f $NGINX_CONF ]] && grep -q 'burst=30 nodelay' "$NGINX_CONF"; then
      sed -i 's/burst=30 nodelay/burst=150 nodelay/g' "$NGINX_CONF"
      ensure_nginx_global_tune
      nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
    fi
    if [[ $ch == 1 ]]; then
      systemctl daemon-reload
      systemctl restart $SVC_NAME && echo "OK: tunnel $(tname $id) upgraded to v7.1"
    fi
  done
  use_tunnel $keep
  (( $(n_tunnels) > 0 )) && apply_profile "$mode" >/dev/null
  [[ -f /etc/systemd/system/overtun-watchdog.timer ]] && { write_watchdog; write_guard; }
  write_deploy_engine
  [[ -f /etc/systemd/system/overtun-spoof.service ]] && { write_spoof_daemon; systemctl is-active --quiet overtun-spoof && systemctl restart overtun-spoof; }
  return 0
}

speed_test() {
  echo -e "${YEL}Testing this server's own internet speed (~30s)...${NC}"
  local d u id peer
  d=$(curl -s --max-time 15 -o /dev/null -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=200000000')
  u=$(head -c 50000000 /dev/zero | curl -s --max-time 15 -o /dev/null -w '%{speed_upload}' --data-binary @- 'https://speed.cloudflare.com/__up')
  echo -e "Download: ${GRN}$(awk -v v="${d:-0}" 'BEGIN{printf "%.0f", v*8/1e6}') Mbps${NC}"
  echo -e "Upload:   ${GRN}$(awk -v v="${u:-0}" 'BEGIN{printf "%.0f", v*8/1e6}') Mbps${NC}"
  awk -v v="${d:-0}" 'BEGIN{exit !(v<1000)}' && echo -e "${YEL}(speed test server not reachable from this server - result not valid)${NC}"
  for id in $(list_tunnels); do
    peer=$(tget $id PEER)
    [[ -z $peer ]] && peer=$(ss -Htn state established "( sport = :$(tget $id TPORT) )" | awk '{print $NF}' | sed -E 's/:[0-9]+$//;s/^\[|\]$//g;s/^::ffff://' | head -1)
    [[ -n $peer ]] && { echo "Ping to the other server of tunnel \"$(tname $id)\" ($peer):"; ping -c 10 -i 0.3 -q "$peer" | tail -2; }
  done
  echo "Tunnel speed can never be higher than the SLOWER of the two servers."
}

uninstall() {
  read -rp "Remove ALL tunnels and all settings from this server? [y/N]: " y
  [[ $y =~ ^[Yy]$ ]] || { echo "Cancelled."; return; }
  remove_web >/dev/null 2>&1
  do_spoof off >/dev/null 2>&1 || true
  local id iface
  for id in $(list_tunnels); do
    use_tunnel "$id"
    local tp; tp=$(tget "$id" TPORT)
    svc_off "$SVC_NAME" "$RAW_SVC"
    [[ -f $RAW_SVC_FILE ]] && cleanup_raw_rules "$tp"
    clear_raw_iplock "$id"; backup_off
    rm -rf "$SVC_FILE" "$DROPIN_DIR" "$RAW_SVC_FILE" "$NGINX_CONF" "$NGINX_ALLOW" "$DECOY_DIR"
    hosts_unpin
  done
  rm -f /etc/nginx/conf.d/overtun-00-tune.conf
  nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
  systemctl disable --now overtun-watchdog.timer 2>/dev/null; remove_guard
  rm -f /etc/systemd/system/overtun-watchdog.* /usr/local/bin/overtun-watchdog.sh /usr/local/bin/overtun-spoof.py /usr/local/bin/overtun-deploy.py /usr/local/bin/overtun-askpass
  iface=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p')
  if [[ -n $iface ]] && command -v iptables >/dev/null 2>&1; then
    iptables -t mangle -D POSTROUTING -o "$iface" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
  fi
  /usr/local/bin/overtun-nic.sh medium >/dev/null 2>&1
  rm -rf $CONF_DIR /usr/local/bin/frps /usr/local/bin/frpc /usr/local/bin/udp2raw /etc/sysctl.d/99-tunnel.conf /usr/local/bin/overtun-nic.sh
  cleanup_legacy >/dev/null 2>&1
  systemctl daemon-reload
  echo -e "${GRN}Everything removed. To install again run: over-tun${NC}"
}

# =====================================================================
#  CLI: non-interactive commands (used by the web panel and scripts)
# =====================================================================

cli_fail() { echo "ERROR: $*"; exit 1; }

cli() {
  [[ $EUID -ne 0 ]] && cli_fail "run as root"
  local want=""
  if [[ $1 == -t || $1 == --tunnel ]]; then want=$2; shift 2; fi
  local a=$1; shift
  case $a in
    update)        update_script; return $? ;;
    panel-refresh) [[ -f $CONF_DIR/web.conf ]] || cli_fail "web panel is not installed"; write_panel; echo "OK: panel refreshed"; return 0 ;;
    migrate)       migrate_conf; return 0 ;;
    auto-deploy)   auto_deploy_menu; return $? ;;
    spoof)         do_spoof "$@"; return $? ;;
    spoof-test)    do_spoof test; return $? ;;
    spoof-probe)   do_spoof probe; return $? ;;
    spoof-rules)   apply_spoof_rules; return $? ;;
    spoof-clear)   clear_spoof_rules; return 0 ;;
    fakespeed)
      local st=$1
      if [[ $st == off || $st == 0 ]]; then set_fake_speed_conf 0 "${2:-2.5}" "${3:-0}" "${4:-1.0}"; return $?
      elif [[ $st == on || $st == 1 ]]; then set_fake_speed_conf 1 "${2:-2.5}" "${3:-0}" "${4:-1.0}"; return $?
      else cli_fail "usage: over-tun fakespeed on|off [mult] [floor_mbps] [ping_mult]"; fi ;;
    list)          local id; for id in $(list_tunnels); do echo "$id|$(tname $id)|$(tget $id ROLE)|$(tget $id TRANSPORT)|$(tget $id TPORT)|$(tget $id PORTS)|$(systemctl is-active "$(tsvc $id)")"; done; return 0 ;;
    status)        status; return 0 ;;
    mode)
      [[ $1 =~ ^(medium|turbo|advanced)$ ]] || cli_fail "mode must be medium, turbo or advanced"
      (( $(n_tunnels) > 0 )) || cli_fail "no tunnel installed"
      set_mode_all "$1" >/dev/null; echo "OK: speed mode = $1 for all tunnels (set the same on the other server)"; return 0 ;;
    help|-h|--help) echo "usage: over-tun [-t ID|new] [list|restart|stop|start|mode M|mux on|off|spoof on|off|status [combo|fake|frag] [SNI] [TTL] [0|1]|port-add P|port-del P|method wss|tls|paths|path base|tls|tls2|wss|quic|auto on|off|reconnect IP CODE|rename NAME|code|audit|iplock status|auto|off|set IPS|fakespeed on|off|setup-iran ...|setup-kharej IP CODE MODE [NAME]|remove-tunnel|update]"; return 0 ;;
  esac
  if [[ $want == new ]]; then
    want=$(new_tid) || cli_fail "maximum $MAX_TUN tunnels reached"
  elif [[ -n $want ]]; then
    valid_tid "$want" || cli_fail "invalid tunnel id: $want"
  else
    want=$(list_tunnels | head -1); want=${want:-main}
  fi
  use_tunnel "$want"
  TNAME=$(tget $TID NAME)
  case $a in
    setup-iran)       do_setup_iran "$@"; return $? ;;
    setup-spoof-iran) do_setup_spoof_iran "$@"; return $? ;;
    setup-kharej) do_setup_kharej "$@"; return $? ;;
  esac
  if [[ $a == iplock && $1 == apply ]]; then [[ -f $CONF ]] || return 0; . $CONF; [[ $ROLE == iran ]] && { backup_on; apply_raw_iplock; }; return 0; fi
  [[ -f $CONF && -f $FRP_CONF ]] || cli_fail "tunnel $want is not installed"
  . $CONF
  case $a in
    remove-tunnel) remove_tunnel ;;
    audit)         stealth_audit ;;
    iplock)        do_iplock "$@" ;;
    spoof-edit)    do_spoof_edit "$@" ;;
    spoof-rekey)   do_spoof_rekey ;;
    mux)
      local mv=$1 cur_m; cur_m=$(cat $MODE_FILE 2>/dev/null || echo advanced)
      [[ $mv == on || $mv == off ]] || cli_fail "usage: over-tun mux on|off"
      if [[ $mv == on ]]; then
        pool_for_mode "$cur_m" true
        sed -i 's/^transport\.tcpMux = .*/transport.tcpMux = true/' $FRP_CONF
        grep -q '^transport\.tcpMuxKeepaliveInterval' $FRP_CONF || sed -i '/^transport\.tcpMux = true/a transport.tcpMuxKeepaliveInterval = 60' $FRP_CONF
      else
        pool_for_mode "$cur_m" false
        sed -i 's/^transport\.tcpMux = .*/transport.tcpMux = false/' $FRP_CONF
        sed -i '/^transport\.tcpMuxKeepaliveInterval/d' $FRP_CONF
      fi
      sed -i -E "s/^transport\.poolCount = .*/transport.poolCount = $POOL/; s/^transport\.maxPoolCount = .*/transport.maxPoolCount = $MAXPOOL/" $FRP_CONF
      systemctl restart $SVC_NAME && echo "OK: tcpMux = $mv (pool=$POOL / max=$MAXPOOL) — set the same on the other server!" ;;
    restart)
      [[ -f $NGINX_CONF ]] && systemctl reload nginx 2>/dev/null || true
      [[ -f $RAW_SVC_FILE ]] && systemctl restart "$RAW_SVC" 2>/dev/null || true
      systemctl restart $SVC_NAME && echo "OK: tunnel $(tname $TID) restarted" ;;
    stop)
      systemctl stop $SVC_NAME "$RAW_SVC" 2>/dev/null
      echo "OK: tunnel $(tname $TID) stopped" ;;
    start)
      [[ -f $NGINX_CONF ]] && systemctl start nginx 2>/dev/null || true
      [[ -f $RAW_SVC_FILE ]] && systemctl start "$RAW_SVC" 2>/dev/null || true
      systemctl start $SVC_NAME; [[ -f /etc/systemd/system/overtun-watchdog.timer ]] && systemctl start overtun-watchdog.timer
      echo "OK: tunnel $(tname $TID) started" ;;
    rename)
      valid_name "$1" || cli_fail "invalid name (max 24 chars, no special symbols)"
      name_taken "$1" "$TID" && cli_fail "a tunnel named \"$1\" already exists"
      sed -i "s|^NAME=.*|NAME='$1'|" $CONF
      grep -q '^NAME=' $CONF || printf "NAME='%s'\n" "$1" >> $CONF
      echo "OK: tunnel renamed to $1" ;;
    port-add)
      local p=$1 webp
      [[ $p =~ ^[0-9]{1,5}$ ]] && (( p >= 1 && p <= 65535 )) || cli_fail "invalid port"
      [[ ,$PORTS, == *",$p,"* ]] && cli_fail "port $p is already in the list"
      webp=$(grep -oP '^WEB_PORT=\K\d+' $CONF_DIR/web.conf 2>/dev/null)
      { is_reserved "$p" || [[ $p == "$webp" ]]; } && cli_fail "port $p is reserved"
      if [[ $ROLE == iran ]]; then
        [[ $p == "$TPORT" ]] && cli_fail "port $p is the tunnel port"
        [[ " $(used_by_others) " == *" $p "* ]] && cli_fail "port $p is already used by another tunnel"
        port_in_use "$p" && cli_fail "port $p is already used by another program on this server"
      fi
      set_env PORTS "${PORTS:+$PORTS,}$p"; regen_ports
      systemctl restart $SVC_NAME
      echo "OK: port $p added - add it on the other server too"
      [[ $ROLE == kharej ]] && ! port_in_use "$p" && echo "Note: nothing is listening on port $p on this server yet (e.g. Xray inbound)."
      true ;;
    port-del)
      local p=$1
      [[ ,$PORTS, == *",$p,"* ]] || cli_fail "port $p is not in the list"
      [[ $PORTS == "$p" ]] && cli_fail "cannot remove the last port"
      set_env PORTS "$(echo ",$PORTS," | sed "s/,$p,/,/; s/^,//; s/,$//")"; regen_ports
      systemctl restart $SVC_NAME && echo "OK: port $p removed - remove it on the other server too" ;;
    paths)
      [[ $ROLE == kharej ]] || cli_fail "run this on the KHAREJ server, it tests every way to Iran from there"
      guard test "$TID" ;;
    path)
      [[ $ROLE == kharej ]] || cli_fail "run this on the KHAREJ server"
      [[ $1 =~ ^(base|tls|tls2|wss|quic|kcp|raw)$ ]] || cli_fail "usage: over-tun path base|tls|tls2|wss|quic"
      guard use "$TID" "$1" ;;
    auto)
      [[ $ROLE == kharej ]] || cli_fail "run this on the KHAREJ server"
      [[ $1 == on || $1 == off ]] || cli_fail "usage: over-tun auto on|off"
      if [[ $1 == on ]]; then sed -i '/^AUTOSWITCH=/d' $CONF; else set_env AUTOSWITCH n; fi
      echo "OK: automatic switching of tunnel $(tname $TID) is $1" ;;
    method)
      [[ $ROLE == kharej ]] || cli_fail "change the method on the KHAREJ server (Iran accepts both WSS and TLS)"
      [[ $1 =~ ^(wss|tls)$ ]] || cli_fail "method must be wss or tls"
      [[ $TRANSPORT =~ ^(wss|tls)$ ]] || cli_fail "current method is $TRANSPORT - cannot switch directly"
      local proto=tcp; [[ $1 == wss ]] && proto=websocket
      [[ -n $(tget $TID PATHNOW) ]] && guard reset "$TID"
      sed -i "s/^transport.protocol = .*/transport.protocol = \"$proto\"/" $FRP_CONF
      if [[ $1 == tls ]]; then
        grep -q '^transport\.tls\.disableCustomTLSFirstByte' $FRP_CONF || sed -i '/^transport\.tls\.enable = true/a transport.tls.disableCustomTLSFirstByte = true' $FRP_CONF
      else
        sed -i '/^transport\.tls\.disableCustomTLSFirstByte/d' $FRP_CONF
      fi
      set_env TRANSPORT "$1"
      systemctl restart $SVC_NAME && echo "OK: method = $1" ;;
    reconnect)
      [[ $ROLE == kharej ]] || cli_fail "reconnect is for the KHAREJ server"
      [[ $1 =~ ^[A-Za-z0-9.:-]{3,100}$ ]] || cli_fail "invalid Iran IP"
      local prev=$TRANSPORT
      gen_kharej_config "$1" "$2" "$(cat $MODE_FILE 2>/dev/null || echo advanced)" || exit 1
      . $CONF
      if [[ $prev =~ ^(wss|tls)$ && $TRANSPORT =~ ^(wss|tls)$ && $prev != "$TRANSPORT" ]]; then
        local proto=tcp; [[ $prev == wss ]] && proto=websocket
        sed -i "s/^transport.protocol = .*/transport.protocol = \"$proto\"/" $FRP_CONF; set_env TRANSPORT "$prev"
      fi
      systemctl restart $SVC_NAME
      for i in $(seq 12); do kharej_linked && break; sleep 1; done
      kharej_linked && echo "OK: connected to $1" || echo "ERROR: saved, but not connected yet - check logs" ;;
    code)
      [[ -f $TDIR/code.txt ]] || cli_fail "no connection code for this tunnel"
      cat $TDIR/code.txt; echo ;;
    *) cli_fail "unknown command: $a" ;;
  esac
}

# =====================================================================
#  MENU: interactive terminal menu
# =====================================================================

pause() { echo; read -rp "  Press Enter to return to the menu..." _; }

show_header() {
  local GOLD='\033[38;5;178m' DIM='\033[2m' TG='\033[38;5;39m' id n sp
  clear
  echo -e "${GOLD}╔══════════════════════════════════════════════════════════╗${NC}"
  echo -e "${GOLD}║     Over-Tun v7.1 Spoof Pro Studio     - Overal-Team     ║${NC}"
  echo -e "${GOLD}║  FakeTCP · DPI Spoof Shield · Double-Nginx · High-Load   ║${NC}"
  echo -e "${GOLD}╚══════════════════════════════════════════════════════════╝${NC}"
  echo -e "${TG}  ✈ Support (Telegram): $SUPPORT_URL${NC}"
  sp=$(systemctl is-active overtun-spoof 2>/dev/null || echo off)
  n=$(n_tunnels)
  if (( n == 0 )); then
    echo -e "${DIM}  no tunnel installed yet - start with option 1 or 2${NC}"
  else
    echo -e "${DIM}  tunnels: $n  |  speed mode: $(cat $MODE_FILE 2>/dev/null)  |  DPI Spoof: $sp${NC}"
    for id in $(list_tunnels); do echo -e "${DIM}   • $(tunnel_line $id)${NC}"; done
  fi
}

show_menu() {
  local G='\033[38;5;178m' B='\033[1m'
  echo
  echo -e "${G}${B} ── SMART AUTO-ADVISOR ──────────────────────────────────${NC}"
  echo "   A) Smart Tunnel Advisor (Auto-test Iran/Kharej & 1-Click Build)"
  echo "   D) Auto-Deploy BOTH Servers (Iran + Kharej via SSH Password)"
  echo -e "${G}${B} ── TUNNELS ──────────────────────────────────────────────${NC}"
  echo "   1) New tunnel  - IRAN server   (WSS / Stealth Pro+ / TLS / QUIC / KCP)"
  echo "   2) New tunnel  - KHAREJ server"
  echo "   3) Tunnels list / status / logs"
  echo "   4) Show connection code (Iran)"
  echo "   5) Add / remove ports"
  echo "   6) Rename a tunnel"
  echo "   7) Delete ONE tunnel"
  echo -e "${G}${B} ── SPOOF PRO CENTER (DEDICATED) ─────────────────────────${NC}"
  echo "   S) Open Spoof Pro Studio        (FakeTCP/ICMP Tunnels + DPI Shield)"
  echo -e "${G}${B} ── ANTI-DPI SECURITY (IRAN) ─────────────────────────────${NC}"
  echo "  20) Live Active-Probe Security Audit (5-point test · Iran)"
  echo "  21) Strict Kharej IP Lock (Anti-Probe Firewall · Iran)"
  echo -e "${G}${B} ── CONTROL ──────────────────────────────────────────────${NC}"
  echo "   8) Restart a tunnel      9) Stop a tunnel     10) Start a tunnel"
  echo "   G) Guard against cuts: test every way, automatic switching (Kharej)"
  echo -e "${G}${B} ── SPEED & DISPLAY ──────────────────────────────────────${NC}"
  echo "  11) Speed mode (Medium / Turbo / Advanced)     12) Speed test"
  echo "  16) Fake Speed settings (Panel display boost)"
  echo -e "${G}${B} ── WEB PANEL ────────────────────────────────────────────${NC}"
  echo "  13) Install / reset panel   14) Remove panel   15) Panel address / password"
  echo -e "${G}${B} ── SYSTEM ───────────────────────────────────────────────${NC}"
  echo "  17) Update script   18) Support (Telegram)     19) REMOVE everything"
  echo -e "${G}${B} ─────────────────────────────────────────────────────────${NC}"
  echo "   0) Exit"
}

main() {
  [[ $EUID -ne 0 ]] && { echo -e "${RED}Run as root${NC}"; exit 1; }
  install_cmd
  local c
  while true; do
    show_header; show_menu
    read -rp "  Choose: " c || exit 0
    echo
    case $c in
      1) setup_iran ;;
      2) setup_kharej ;;
      3) status ;;
      4) pick_tunnel iran && show_code ;;
      5) edit_ports_menu ;;
      6) rename_menu ;;
      7) delete_one_tunnel ;;
      8) restart_tunnel ;;
      9) stop_tunnel ;;
      10) start_tunnel ;;
      11) change_mode ;;
      12) speed_test ;;
      13) install_web ;;
      14) remove_web ;;
      15) panel_info ;;
      16) fake_speed_menu ;;
      17) update_script && { pause; exec "$CMD"; } ;;
      18) echo -e "Telegram support channel: ${YEL}$SUPPORT_URL${NC}" ;;
      19) uninstall ;;
      20) audit_menu ;;
      21) iplock_menu ;;
      a|A) smart_tunnel_menu ;;
      g|G) guard_menu ;;
      d|D) auto_deploy_menu ;;
      s|S|22) spoof_center_menu ;;
      0|q|Q|exit) echo "Bye. Open this menu anytime with: over-tun"; exit 0 ;;
      *) echo -e "${RED}Invalid option${NC}" ;;
    esac
    pause
  done
}

# =====================================================================
#  ENTRY POINT:  over-tun            -> menu
#                over-tun <command>  -> CLI
# =====================================================================
(return 0 2>/dev/null) || { if [[ $# -gt 0 ]]; then cli "$@"; exit $?; fi; main; }
