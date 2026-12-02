#!/usr/bin/env bash
# =====================================================================
#  Over-Tun v10.3 Spoof Pro Studio : Dedicated Anti-DPI & Spoof Architecture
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
Over-Tun v10.3 Zero-Touch Dual-Server SSH Auto-Deploy Engine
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
        'output': f'اتصال SSH برقرار شد ✅ ({kv.get("OS") or "Linux"} · {kv.get("CORES", "?")} هسته · {kv.get("RAM", "?")}MB RAM)',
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
    return 'wss', '', '', cm

def get_free_port(is_remote, ssh=None):
    cmd = r"python3 -c 'import subprocess,re,glob; u=set(); [u.add(int(m.group(1))) for s in (\"ss -Hltn\",\"ss -Hlun\") for l in subprocess.getoutput(s).splitlines() for m in [re.search(r\":(\d+)$\", (l.split()[3] if len(l.split())>=4 else \"\"))] if m]; [u.add(int(x)) for p in [\"/etc/overtun/tunnel.env\"]+glob.glob(\"/etc/overtun/tunnels/*/tunnel.env\") for l in (open(p).read().splitlines() if __import__(\"os\").path.isfile(p) else []) if l.startswith((\"TPORT=\",\"PORTS=\")) for x in l.split(\"=\",1)[1].split(\",\") if x.strip().isdigit()]; c=[p for p in (443,8443,2053,2096,4433,2083,2087,8880,9443,10443) if p not in u]; print(c[0] if c else 14443)'"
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
    log('[STEP 2/6] Syncing Over-Tun v10.3 engine & binaries between Iran and Kharej...')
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
    log('  Over-Tun v10.3 — Zero-Touch Dual-Server Auto-Deploy')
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
            tport = get_free_port(iran_is_remote, ssh)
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
            sni = domain if (domain and certmode == 'le') else (domain or 'www.speedtest.net')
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
Over-Tun v10.3 Built-in Anti-DPI Packet Spoof Shield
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

    print(f"[OK] Over-Tun DPI Spoof Shield v10.3 started: queue=#{qnum} mode={mode} decoy_sni={sni} ttl={ttl} badsum={badsum} fail_open=ON", flush=True)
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
      echo "=== Over-Tun v10.3 Spoof Pro Live Diagnostics ==="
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
      echo "=== Over-Tun v10.3 Live Packet Injection Probe ==="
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
    echo "# Over-Tun v10.3 safe global tuning"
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
  if [[ $TRANSPORT == faketcp && ${RAWMODE:-faketcp} == icmp ]]; then
    iptables -t raw -I PREROUTING 1 -p icmp --icmp-type echo-request -j "$ch"
  elif [[ ($TRANSPORT == faketcp && ${RAWMODE:-faketcp} == udp) || $TRANSPORT == quic || $TRANSPORT == kcp ]]; then
    iptables -t raw -I PREROUTING 1 -p udp --dport "$TPORT" -j "$ch"
  else
    iptables -t raw -I PREROUTING 1 -p tcp --dport "$TPORT" -j "$ch"
  fi
  return 0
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
      if [[ $TRANSPORT == faketcp ]]; then
        ips=$(journalctl -u "$RAW_SVC" -n 60 --no-pager 2>/dev/null | grep -oE '\[[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+\]' | tr -d '[]' | cut -d: -f1 | grep -Ev '^127\.' | sort -u)
      else
        ips=$(ss -Htn state established "( sport = :$TPORT )" 2>/dev/null | awk '{print $NF}' | sed -E 's/:[0-9]+$//;s/^\[|\]$//g;s/^::ffff://' | grep -Ev '^(127\.|::1|$)' | sort -u)
      fi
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
  echo "=== Over-Tun v10.3 Live Anti-DPI & Active-Probe Audit (\"$(tname $TID)\") ==="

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
# over-tun v10.3 - speed mode: $mode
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
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$d/srv.key" -out "$d/srv.csr" -subj "/CN=$sni" >/dev/null 2>&1 &&
  printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$sni" > "$d/ext.cnf" &&
  openssl x509 -req -in "$d/srv.csr" -CA "$d/ca.pem" -CAkey "$d/ca.key" -CAcreateserial \
    -out "$d/srv.pem" -days 3650 -extfile "$d/ext.cnf" >/dev/null 2>&1 ||
    { echo -e "${RED}TLS certificate generation failed${NC}"; return 1; }
  rm -f "$d/srv.csr" "$d/ext.cnf"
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
      printf 'bindAddr = "127.0.0.1"\nbindPort = %s\nquicBindPort = %s\nproxyBindAddr = "0.0.0.0"\n' "$FPORT" "$FPORT"
      printf 'auth.method = "token"\nauth.token = "%s"\n' "$token"
      printf 'userConnTimeout = 30\ntransport.maxPoolCount = %s\ntransport.tcpMux = true\ntransport.tcpMuxKeepaliveInterval = 60\ntransport.heartbeatTimeout = 120\n' "$MAXPOOL"
      printf 'transport.quic.keepalivePeriod = 10\ntransport.quic.maxIdleTimeout = 60\ntransport.quic.maxIncomingStreams = 100000\n'
      printf 'transport.tls.force = false\ntransport.tls.certFile = "%s"\ntransport.tls.keyFile = "%s"\n' "$cert_file" "$key_file"
    elif [[ $tr == stealth ]]; then
      printf 'bindAddr = "127.0.0.1"\nbindPort = %s\nproxyBindAddr = "0.0.0.0"\n' "$IPORT"
      printf 'auth.method = "token"\nauth.token = "%s"\n' "$token"
      printf 'userConnTimeout = 30\ntransport.maxPoolCount = %s\ntransport.tcpMux = true\ntransport.tcpMuxKeepaliveInterval = 60\ntransport.heartbeatTimeout = 120\n' "$MAXPOOL"
      printf 'transport.tls.force = false\n'
    else
      printf 'bindAddr = "0.0.0.0"\nbindPort = %s\nproxyBindAddr = "0.0.0.0"\n' "$tport"
      [[ $tr == kcp ]]  && printf 'kcpBindPort = %s\n' "$tport"
      [[ $tr == quic ]] && printf 'quicBindPort = %s\ntransport.quic.keepalivePeriod = 10\ntransport.quic.maxIdleTimeout = 60\ntransport.quic.maxIncomingStreams = 100000\n' "$tport"
      printf 'auth.method = "token"\nauth.token = "%s"\n' "$token"
      printf 'userConnTimeout = 30\ntransport.maxPoolCount = %s\ntransport.tcpMux = %s\ntransport.heartbeatTimeout = 120\n' "$MAXPOOL" "$use_mux"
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
    printf 'transport.heartbeatInterval = 15\ntransport.heartbeatTimeout = 120\n'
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
  write_watchdog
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
  echo "  1) WSS          - WebSocket+TLS, HTTPS-like, high-load safe               [RECOMMENDED]"
  echo "  2) STEALTH Pro+ - Double-Nginx TLS 1.3 + Secret Path/Header + Let's Encrypt + Decoy"
  echo "  3) TLS          - Direct TCP+TLS (No 0x17 byte) + Let's Encrypt"
  echo "  4) QUIC         - UDP (great on lossy lines; UDP must be open)"
  echo "  5) KCP          - UDP for extreme packet loss"
  echo -e "  ${YEL}(For Spoof FakeTCP / ICMP tunnels, use 'S' -> Spoof Pro Center in the main menu)${NC}"
  read -rp "Choose [1]: " t
  case ${t:-1} in
    2) TRANSPORT=stealth ;;
    3) TRANSPORT=tls ;;
    4) TRANSPORT=quic ;;
    5) TRANSPORT=kcp ;;
    *) TRANSPORT=wss ;;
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
      read -rp "TLS domain / SNI [www.speedtest.net]: " SNI; SNI=${SNI:-www.speedtest.net}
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
      kharej_linked && echo -e "${GRN}CONNECTED${NC} -> $PEER" || echo -e "${RED}NOT connected${NC}"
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
    echo -e "${GOLD}║       Over-Tun v10.3 — DEDICATED SPOOF PRO STUDIO         ║${NC}"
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
  echo -e "${GOLD}║     Over-Tun v10.3 — ZERO-TOUCH DUAL-SERVER DEPLOY        ║${NC}"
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
  echo -e "${GOLD}║       Over-Tun v10.3 — SMART TUNNEL AUTO-ADVISOR          ║${NC}"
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
cands.append(('wss', 'WSS (WebSocket+TLS) + DPI Spoof Shield', s_ws, True, 'std', 'wss', '', '', ws_cm))
s_tl = max(15, min(95, 80 + (7 if cat=='standard' else 0) + (9 if loss==0 and (jit or 0)<10 and (rtt or 999)<95 else 0) - (12 if loss>=3 else 0) - (18 if not tcp_ok and icmp_ok else 0)))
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
      local eff_sni=${dom:-www.speedtest.net}
      [[ $b_cm == self ]] && eff_sni=${dom:-www.speedtest.net}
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

remove_tunnel() {
  local nm tp; nm=$(tname $TID); tp=$(tget $TID TPORT)
  systemctl disable --now $SVC_NAME "$RAW_SVC" 2>/dev/null
  [[ -f $RAW_SVC_FILE ]] && cleanup_raw_rules "$tp"
  clear_raw_iplock "$TID"
  rm -rf $SVC_FILE $DROPIN_DIR "$RAW_SVC_FILE"
  if [[ -f $NGINX_CONF || -f $NGINX_ALLOW ]]; then
    rm -f "$NGINX_CONF" "$NGINX_ALLOW"
    rm -rf "$DECOY_DIR"
    nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
  fi
  hosts_unpin
  if [[ $TID == main ]]; then rm -rf $CONF_DIR/frp.toml $CONF_DIR/tunnel.env $CONF_DIR/tls $CONF_DIR/code.txt $CONF_DIR/iplock.list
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

install_web() {
  command -v python3 >/dev/null || { apt install -y python3 >/dev/null 2>&1 || yum install -y python3 >/dev/null 2>&1; }
  command -v python3 >/dev/null || { echo -e "${RED}python3 not available${NC}"; return; }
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
import json, math, os, re, socket, subprocess, threading, time, hashlib, hmac, secrets, urllib.request, shlex
from datetime import datetime, timedelta
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from http.cookies import SimpleCookie
from urllib.parse import urlparse, parse_qs
from collections import deque

VERSION = '10.3'
SUPPORT = 'https://t.me/OveralTeam'
CONF_DIR = '/etc/overtun'
CMD = '/usr/local/bin/over-tun'
F_TRAFFIC, F_EVENTS, F_AUDIT = CONF_DIR + '/traffic.json', CONF_DIR + '/events.json', CONF_DIR + '/audit.json'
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
        out.append({'id': tid, 'dir': d, 'name': e.get('NAME') or tid, 'role': r, 'transport': e.get('TRANSPORT', ''), 'certmode': e.get('CERTMODE', 'self'), 'decoy': e.get('DECOY', ''), 'wspath': e.get('WSPATH', ''), 'mux': mux_on, 'rawmode': e.get('RAWMODE', 'faketcp'), 'rawcipher': e.get('RAWCIPHER', 'none'), 'rawauth': e.get('RAWAUTH', 'crc32'), 'rawsvc': e.get('RAWSVC', ''),
                    'tport': tp, 'ports': sorted({int(p) for p in e.get('PORTS', '').split(',') if p.strip().isdigit()}),
                    'udp': e.get('UDP') == 'y', 'sni': e.get('SNI', ''), 'peer': e.get('PEER', ''),
                    'api': api_p or ((7500 if r == 'iran' else 7400) + n - 1),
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

_rpc = {}
def raw_peers(rsvc):
    """Extract connected Kharej IP(s) for udp2raw FakeTCP tunnels (since raw sockets don't appear in /proc/net/tcp)."""
    now = time.time()
    c = _rpc.get(rsvc)
    if c and now - c[0] < 12:
        return c[1]
    out = sh(['journalctl', '-u', rsvc, '-n', '40', '--no-pager'], 3)
    ips = []
    for l in reversed(out.splitlines()):
        m2 = re.search(r'\[(\d+\.\d+\.\d+\.\d+):\d+\]', l)
        if m2 and not m2.group(1).startswith('127.'):
            if m2.group(1) not in ips:
                ips.append(m2.group(1))
            if len(ips) >= 4:
                break
    _rpc[rsvc] = (now, ips)
    return ips

USERS = [0]          # unique user IPs on all Iran service ports (last count)
def conns():
    """per tunnel: (peer ips on the tunnel port, {service port: users})
    Iran: users = UNIQUE client IPs (one phone opens many TCP connections, so connections != users).
    Kharej: users are not visible there (everything arrives from 127.0.0.1) -> open connections."""
    ts = tunnels(); res = {}; allip = set()
    est = established()
    for t in ts:
        tun = []; tp = t['tport']
        if t['role'] == 'iran':
            ips = {p: set() for p in t['ports']}
            for lh, lp, ph, pp in est:
                if lp == tp: tun.append(ph)
                elif lp in ips and not ph.startswith('127.') and ph != '::1': ips[lp].add(ph)
            if not tun and t['transport'] == 'faketcp':
                rsvc = t.get('rawsvc') or ('overtun-raw' if t['id'] == 'main' else 'overtun-raw-' + t['id'])
                tun = raw_peers(rsvc)
            for v in ips.values(): allip |= v
            res[t['id']] = (tun, {p: len(v) for p, v in ips.items()})
        else:
            per = {p: 0 for p in t['ports']}
            for lh, lp, ph, pp in est:
                if pp == tp and ph == t['peer']: tun.append(ph)
                elif pp in per and ph in ('127.0.0.1', '::1'): per[pp] += 1
            res[t['id']] = (tun, per)
    USERS[0] = len(allip)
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
S = {'hist': deque(maxlen=150), 'lat': deque(maxlen=120), 'cpu': 0.0, 'up': None,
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

def sampler():
    rx0, tx0 = net(); i0, t0 = cpu_times(); last = time.time(); n = 0; act = {}; sb0 = None; sig0 = ''; last_rxr = 0; last_txr = 0; last_sb_t = last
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
            if n % 2 == 0 or not ts:
                sb = svc_bytes(ts); sig = ','.join(t['svc'] for t in ts)
                sdt = max(now - last_sb_t, 0.001); last_sb_t = now
                if sb is not None and sb0 is not None and sig == sig0:
                    last_rxr, last_txr = max(0, sb[0] - sb0[0]) * 8 / sdt, max(0, sb[1] - sb0[1]) * 8 / sdt; S['src'] = 'tunnel'
                elif sb is not None:
                    last_rxr = last_txr = 0; S['src'] = 'tunnel'
                else:
                    last_rxr, last_txr = nrx, ntx; S['src'] = 'nic'
                sb0, sig0 = sb, sig
            rxr, txr = (last_rxr, last_txr) if S['src'] == 'tunnel' else (nrx, ntx)
            if n % 4 == 0: act = svc_states(ts)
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
                        if lat is None and t['role'] == 'kharej': lat = tcp_rtt(peer, t['tport'])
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
          'rename': [NAME_RX], 'restart': [], 'stop': [], 'start': [], 'remove-tunnel': [], 'audit': [], 'iplock': [r'^(auto|off|status)$'], 'iplock-set': [r'^[0-9a-fA-F.:,/ ]{3,300}$'], 'mux': [r'^(on|off)$'], 'spoof': [r'^(on|off)$', r'^(combo|fake|frag)$', r'^[A-Za-z0-9.-]{3,100}$', r'^[0-9]{1,2}$', r'^[01]$', r'^(auto|[0-9]{1,5}(,[0-9]{1,5}){0,15})$'], 'spoof-test': [], 'spoof-probe': [], 'spoof-edit': [r'^(faketcp|icmp|udp)$', r'^(aes128cbc|xor|none)$', r'^(md5|hmac_sha1|crc32|none)$'], 'spoof-rekey': []}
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
    s_ws = max(15, min(97, s_ws))
    ws_cm = 'le' if (dom and dns_info['matches_iran'] and hw['port80_ok']) else 'self'
    cands.append({
        'id': 'wss', 'title': 'WSS (WebSocket+TLS)' + (' + سپر DPI Spoof' if hw['nfqueue'] else ''), 'kind': 'standard',
        'transport': 'wss', 'certmode': ws_cm, 'sni': dom if ws_cm == 'le' else 'www.speedtest.net',
        'tport': best_port, 'mode': rec_mode, 'dpi_shield': hw['nfqueue'],
        'score': s_ws, 'needs_domain': False, 'ready': True,
        'why': f'پایدار، پرسرعت و سازگار با اکثر اینترنت‌های ایران بدون نیاز به دامنه' + ('؛ همراه با سپر ضد DPI (Fake ClientHello + SNI Fragment) روی سرور خارج.' if hw['nfqueue'] else '.'),
        'tags': ['پیشنهادی عمومی', 'سازگار با ایران', 'سپر DPI آماده' if hw['nfqueue'] else 'بدون دامنه']
    })

    # Candidate E: Direct TLS
    s_tl = 80
    if cat == 'standard': s_tl += 7
    if loss == 0 and jitter < 10 and (rtt is not None and rtt < 95): s_tl += 9
    if loss >= 3: s_tl -= 12
    if not tcp_ok and icmp_ok: s_tl -= 18
    s_tl = max(15, min(95, s_tl))
    cands.append({
        'id': 'tls', 'title': 'TLS مستقیم (کمترین پینگ)', 'kind': 'standard',
        'transport': 'tls', 'certmode': ws_cm, 'sni': dom if ws_cm == 'le' else 'www.speedtest.net',
        'tport': best_port, 'mode': rec_mode, 'dpi_shield': hw['nfqueue'],
        'score': s_tl, 'needs_domain': False, 'ready': True,
        'why': 'حذف کامل سربار WebSocket و کمترین تأخیر ممکن روی مسیرهای کاملاً تمیز و بدون پکت‌لاس.',
        'tags': ['کمترین پینگ', 'حداکثر سرعت', 'بدون بایت 0x17']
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
        'transport': 'quic', 'certmode': ws_cm, 'sni': dom if ws_cm == 'le' else 'www.speedtest.net',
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
            'users': sum(pp.values()), 'lat': lat_val,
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

def config_info():
    ts = tunnels(); act = svc_states(ts); out = []; cn = conns()
    for t in ts:
        d = {k: t[k] for k in ('id', 'name', 'role', 'transport', 'tport', 'ports', 'udp', 'sni', 'peer', 'certmode', 'decoy', 'wspath', 'mux', 'rawmode', 'rawcipher', 'rawauth', 'rawsvc')}
        d.update({'code': '', 'pstatus': {}, 'active': bool(act.get(t['id'])), 'up': bool((S['tun'].get(t['id']) or {}).get('up')), 'peers': []})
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
    tl = []
    for t in ts:
        st = S['tun'].get(t['id']) or {}
        tun, pp = cn.get(t['id'], ([], {}))
        tl.append({'id': t['id'], 'name': t['name'], 'role': t['role'], 'transport': t['transport'], 'tport': t['tport'],
                   'ports': t['ports'], 'peer': t['peer'] or (tun[0] if tun else ''), 'up': bool(st.get('up')),
                   'active': bool(st.get('active')), 'since': st.get('since', now), 'users': sum(pp.values()),
                   'lat': latt.get(t['id']), 'peers': sorted(set(tun)) if t['role'] == 'iran' else []})
    f = tl[0] if tl else {}
    return {'installed': bool(ts), 'role': role(), 'mode': cur_mode(), 'transport': f.get('transport', ''), 'tport': f.get('tport', 0),
            'peer': f.get('peer', ''), 'up': bool(S['up']), 'active': any(x['active'] for x in tl), 'ports': per,
            'tunnels': tl, 'n_up': sum(1 for x in tl if x['up']), 'n_tot': len(tl),
            'restarts': restarts, 'up_for': (now - S['up_since']) if S['up'] else 0, 'total_down': down,
            'hist': hist, 'lat': lat, 'cpu': S['cpu'], 'cores': os.cpu_count() or 1, 'load': (open('/proc/loadavg').read().split()[:3] if os.path.exists('/proc/loadavg') else ['0','0','0']),
            'mem_total': mi.get('MemTotal', 0), 'mem_used': mi.get('MemTotal', 0) - mi.get('MemAvailable', 0),
            'rx_total': rx, 'tx_total': tx, 'link_mbps': LINK_MBPS, 'events': ev, 'iface': IFACE, 'now': now, 'version': VERSION,
            'src': S.get('src', 'nic'), 'users': USERS[0]}

# ---------------------------------------------------------------- pages
LOGIN_HTML = r'''<!doctype html><html lang="fa" dir="rtl"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Over-Tun · Sign in</title><link rel="icon" href="__FAV__">
<style>
.lgm{display:block;width:62%;height:78%;background:currentColor;-webkit-mask:url(__LOGO__) center/contain no-repeat;mask:url(__LOGO__) center/contain no-repeat}
:root{--bg:#07070a;--card:rgba(20,18,14,.82);--bd:rgba(212,175,55,.20);--tx:#f4ecd6;--mu:#a59a80;--in:#0c0b09;
--g1:#f7e08a;--g2:#d4af37;--g3:#a67c1b;--bad:#f87171;--sh:0 30px 80px rgba(0,0,0,.6),0 0 60px rgba(212,175,55,.10)}
:root[data-theme=light]{--bg:#faf7ef;--card:rgba(255,255,255,.9);--bd:rgba(166,124,27,.22);--tx:#2b2416;--mu:#85795f;--in:#fffdf8;
--g1:#e6c35c;--g2:#b8860b;--g3:#8a6410;--sh:0 30px 70px rgba(120,90,20,.16),0 0 50px rgba(212,175,55,.12)}
*{box-sizing:border-box}html,body{margin:0;min-height:100%}
body{background:radial-gradient(900px 500px at 80% -10%,rgba(212,175,55,.20),transparent 60%),radial-gradient(800px 500px at 0% 110%,rgba(212,175,55,.12),transparent 60%),var(--bg);
color:var(--tx);font:14px/1.7 Vazirmatn,"IRANSansX",Tahoma,system-ui,sans-serif;display:grid;place-items:center;padding:16px;min-height:100vh}
.box{width:100%;max-width:400px;background:var(--card);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);border:1px solid var(--bd);border-radius:26px;box-shadow:var(--sh);padding:34px 28px;position:relative;overflow:hidden}
.box::before{content:"";position:absolute;inset:0 0 auto 0;height:2px;background:linear-gradient(90deg,transparent,var(--g1),var(--g2),transparent)}
.logo{width:66px;height:66px;margin:0 auto 16px;border-radius:20px;display:grid;place-items:center;color:#1a1406;
background:linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3));box-shadow:0 10px 30px rgba(212,175,55,.45),inset 0 1px 0 rgba(255,255,255,.5);animation:float 4s ease-in-out infinite}
@keyframes float{50%{transform:translateY(-4px)}}
h1{font-size:24px;text-align:center;margin:0;font-weight:900;letter-spacing:.5px;direction:ltr;background:linear-gradient(135deg,var(--g1),var(--g2) 50%,var(--g3));-webkit-background-clip:text;background-clip:text;color:transparent}
.sub{text-align:center;color:var(--mu);font-size:12.5px;margin:2px 0 24px;letter-spacing:2px;direction:ltr}
label{display:block;font-size:12.5px;color:var(--mu);margin:14px 0 7px}
input{font:inherit;width:100%;background:var(--in);color:var(--tx);border:1px solid var(--bd);border-radius:14px;padding:12px 14px;outline:none;direction:ltr;text-align:left;transition:border-color .2s,box-shadow .2s}
input:focus{border-color:var(--g2);box-shadow:0 0 0 4px rgba(212,175,55,.15)}
button{font:inherit;width:100%;margin-top:24px;border:0;border-radius:14px;padding:13px;font-weight:900;cursor:pointer;color:#1a1406;
background:linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3));box-shadow:0 10px 26px rgba(212,175,55,.35);transition:transform .1s,filter .2s}
button:hover{filter:brightness(1.07)}button:active{transform:scale(.98)}button:disabled{opacity:.6;cursor:wait}
.err{min-height:24px;margin-top:14px;color:var(--bad);font-size:12.5px;text-align:center}
.foot{text-align:center;color:var(--mu);font-size:11px;margin-top:6px;direction:ltr;letter-spacing:1px}

.orbs{position:fixed;inset:0;z-index:-1;overflow:hidden;pointer-events:none}
.orbs i{position:absolute;border-radius:50%;filter:blur(70px);opacity:.6;animation:drift 24s ease-in-out infinite alternate}
.orbs i:nth-child(1){width:480px;height:480px;top:-120px;right:-60px;background:radial-gradient(circle,#d4af37,transparent 70%)}
.orbs i:nth-child(2){width:440px;height:440px;bottom:-150px;left:-100px;background:radial-gradient(circle,#b8860b,transparent 70%);animation-duration:30s}
.orbs i:nth-child(3){width:320px;height:320px;top:45%;left:45%;background:radial-gradient(circle,#f7e08a,transparent 70%);opacity:.3;animation-duration:36s}
@keyframes drift{0%{transform:translate(0,0) scale(1)}50%{transform:translate(50px,30px) scale(1.1)}100%{transform:translate(-40px,60px) scale(.95)}}
body{background:var(--bg)}
.box{background:linear-gradient(145deg,rgba(255,255,255,.09),rgba(255,255,255,.025));border:1px solid rgba(255,255,255,.12);backdrop-filter:blur(26px) saturate(160%);-webkit-backdrop-filter:blur(26px) saturate(160%);
 box-shadow:inset 0 1px 0 rgba(255,255,255,.14),0 30px 80px rgba(0,0,0,.55)}
:root[data-theme=light] .box{background:linear-gradient(145deg,rgba(255,255,255,.75),rgba(255,255,255,.4));border-color:rgba(255,255,255,.8);box-shadow:inset 0 1px 0 #fff,0 30px 70px rgba(140,100,20,.16)}
input{background:rgba(0,0,0,.28);border-color:rgba(255,255,255,.12)}:root[data-theme=light] input{background:rgba(255,255,255,.6);border-color:rgba(166,124,27,.2)}
button{position:relative;overflow:hidden;color:#1a1406;border:1px solid rgba(255,240,190,.55);
 background:linear-gradient(180deg,rgba(255,255,255,.35),rgba(255,255,255,0) 48%),linear-gradient(135deg,#fbe9a2,#e6c35c 30%,#d4af37 55%,#a67c1b);
 box-shadow:inset 0 1px 0 rgba(255,255,255,.75),inset 0 -3px 8px rgba(120,80,0,.35),0 10px 28px rgba(212,175,55,.4);transition:transform .18s,filter .2s,box-shadow .25s}
button:hover{transform:translateY(-2px);box-shadow:inset 0 1px 0 rgba(255,255,255,.8),inset 0 -3px 8px rgba(120,80,0,.35),0 16px 36px rgba(212,175,55,.55)}
button::before{content:"";position:absolute;top:0;bottom:0;left:-75%;width:45%;background:linear-gradient(100deg,transparent,rgba(255,255,255,.7),transparent);transform:skewX(-20deg);transition:left .7s}
button:hover::before{left:130%}
</style></head><body>
<div class="orbs"><i></i><i></i><i></i></div>
<form class="box" id="f" autocomplete="on">
 <div class="logo"><i class="lgm"></i></div>
 <h1>Over-Tun</h1><div class="sub">OVERAL-TEAM</div>
 <label for="u">نام کاربری</label><input id="u" name="username" autocomplete="username" required>
 <label for="p">رمز عبور</label><input id="p" name="password" type="password" autocomplete="current-password" required>
 <button id="b" type="submit">ورود به پنل</button>
 <div class="err" id="e"></div>
 <div class="foot">secure tunnel panel</div>
</form>
<script>
let th=null;try{th=localStorage.getItem('ot-theme')}catch(e){}
document.documentElement.dataset.theme=th||'dark';
const $=id=>document.getElementById(id);$('u').focus();
$('f').onsubmit=async ev=>{ev.preventDefault();$('b').disabled=true;$('e').textContent='';
 try{const r=await fetch('api/login',{method:'POST',headers:{'X-Req':'1','Content-Type':'application/json'},body:JSON.stringify({user:$('u').value.trim(),pass:$('p').value})});
  const d=await r.json().catch(()=>({}));
  if(r.ok){location.href='./';return}
  if(r.status==429)$('e').textContent='به دلیل تلاش‌های ناموفق، ورود تا '+Math.ceil((d.wait||600)/60)+' دقیقه قفل است.';
  else $('e').textContent='نام کاربری یا رمز اشتباه است'+(d.left!=null?' ('+d.left+' تلاش باقی‌مانده)':'');
 }catch(e){$('e').textContent='ارتباط با سرور برقرار نشد'}
 $('b').disabled=false;$('p').value='';$('p').focus()};
</script></body></html>'''
HTML = r'''<!doctype html><html lang="fa" dir="rtl"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Over-Tun</title><link rel="icon" href="__FAV__">
<style>
.lgm{display:block;width:62%;height:78%;background:currentColor;-webkit-mask:url(__LOGO__) center/contain no-repeat;mask:url(__LOGO__) center/contain no-repeat}
:root{--bg:#07070a;--side:rgba(12,11,8,.86);--card:rgba(20,18,14,.74);--card2:rgba(30,27,20,.6);--in:#0c0b09;
--bd:rgba(212,175,55,.15);--bd2:rgba(212,175,55,.34);--tx:#f4ecd6;--mu:#a59a80;--mu2:#6f6754;--track:rgba(212,175,55,.10);
--g1:#f7e08a;--g2:#d4af37;--g3:#a67c1b;--ok:#34d399;--bad:#f87171;--warn:#fbbf24;--dl:#f2c94c;--ul:#c9d3e3;
--sh:0 0 0 1px rgba(212,175,55,.04),0 14px 40px rgba(0,0,0,.5),0 0 40px rgba(212,175,55,.05);--glowc:rgba(212,175,55,.55);--onG:#1a1406;
--bgimg:radial-gradient(1100px 600px at 90% -10%,rgba(212,175,55,.17),transparent 60%),radial-gradient(900px 600px at -10% 110%,rgba(212,175,55,.10),transparent 60%)}
:root[data-theme=light]{--bg:#f8f4ea;--side:rgba(255,253,247,.9);--card:rgba(255,255,255,.82);--card2:rgba(250,245,232,.8);--in:#fffdf8;
--bd:rgba(166,124,27,.16);--bd2:rgba(166,124,27,.40);--tx:#2b2416;--mu:#85795f;--mu2:#b3a88e;--track:rgba(166,124,27,.10);
--g1:#e6c35c;--g2:#b8860b;--g3:#8a6410;--dl:#c99a1e;--ul:#5f6f8a;--sh:0 1px 0 rgba(255,255,255,.8) inset,0 12px 34px rgba(120,90,20,.10);--glowc:rgba(184,134,11,.35);
--bgimg:radial-gradient(1100px 600px at 90% -10%,rgba(230,195,92,.30),transparent 60%),radial-gradient(900px 600px at -10% 110%,rgba(230,195,92,.18),transparent 60%)}
*{box-sizing:border-box}html,body{margin:0}
body{background:var(--bgimg),var(--bg);background-attachment:fixed;color:var(--tx);font:14px/1.7 Vazirmatn,"IRANSansX",Tahoma,system-ui,-apple-system,"Segoe UI",sans-serif;-webkit-font-smoothing:antialiased;min-height:100vh}
.num{font-variant-numeric:tabular-nums;direction:ltr;unicode-bidi:isolate}
.gt{background:linear-gradient(135deg,var(--g1),var(--g2) 50%,var(--g3));-webkit-background-clip:text;background-clip:text;color:transparent}
.app{display:grid;grid-template-columns:250px 1fr;min-height:100vh}
/* sidebar */
.side{position:sticky;top:0;height:100vh;background:var(--side);backdrop-filter:blur(18px);-webkit-backdrop-filter:blur(18px);border-inline-end:1px solid var(--bd);display:flex;flex-direction:column;padding:22px 16px}
.brand{display:flex;align-items:center;gap:12px;padding:4px 8px 22px;border-bottom:1px solid var(--bd);margin-bottom:16px}
.logo{flex:none;width:46px;height:46px;border-radius:14px;display:grid;place-items:center;color:var(--onG);background:linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3));box-shadow:0 8px 24px var(--glowc),inset 0 1px 0 rgba(255,255,255,.5)}
.bname{font-size:20px;font-weight:900;letter-spacing:.4px;direction:ltr;text-align:right;line-height:1.1}
.bteam{font-size:10.5px;color:var(--mu);letter-spacing:2.4px;direction:ltr;text-align:right;margin-top:3px}
nav.menu{display:flex;flex-direction:column;gap:4px}
nav.menu a{display:flex;align-items:center;gap:12px;padding:11px 14px;border-radius:13px;color:var(--mu);text-decoration:none;font-weight:700;position:relative;transition:background .2s,color .2s}
nav.menu a svg{flex:none;opacity:.85}
nav.menu a:hover{color:var(--tx);background:var(--track)}
nav.menu a.on{color:var(--g1);background:linear-gradient(270deg,rgba(212,175,55,.20),rgba(212,175,55,.02))}
:root[data-theme=light] nav.menu a.on{color:var(--g3)}
nav.menu a.on::before{content:"";position:absolute;inset-inline-start:-16px;top:9px;bottom:9px;width:3px;border-radius:3px;background:linear-gradient(var(--g1),var(--g3));box-shadow:0 0 12px var(--glowc)}
.side-foot{margin-top:auto;padding:14px;border:1px solid var(--bd);border-radius:16px;background:var(--card2);font-size:12px}
.side-foot .row{display:flex;justify-content:space-between;gap:8px;color:var(--mu)}
.side-foot b{color:var(--tx)}
/* main */
.main{min-width:0;padding:22px 26px 40px}
.top{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:20px}
.ptitle{font-size:22px;font-weight:900;margin:0}.psub{color:var(--mu);font-size:12.5px}
.tools{display:flex;gap:8px;align-items:center}
.pill{display:inline-flex;align-items:center;gap:8px;padding:7px 14px;border-radius:99px;border:1px solid var(--bd);background:var(--card);font-size:12.5px;font-weight:700;white-space:nowrap}
.dot{width:9px;height:9px;border-radius:50%;background:var(--mu2);flex:none}
.dot.ok{background:var(--ok);box-shadow:0 0 10px var(--ok)}.dot.bad{background:var(--bad);box-shadow:0 0 10px var(--bad)}.dot.idle{background:var(--warn);box-shadow:0 0 10px var(--warn)}
button,.btn{font:inherit;cursor:pointer;border:1px solid var(--bd);background:var(--card);color:var(--tx);border-radius:12px;padding:8px 14px;white-space:nowrap;transition:transform .1s,border-color .2s,filter .2s,background .2s}
button:hover{border-color:var(--bd2)}button:active{transform:scale(.97)}button:disabled{opacity:.55;cursor:wait}
.gold{border:0;color:var(--onG);font-weight:800;background:linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3));box-shadow:0 6px 18px rgba(212,175,55,.30)}
:root[data-theme=light] .gold{color:#fff}
.gold:hover{filter:brightness(1.08)}
.danger{border-color:rgba(248,113,113,.4);color:var(--bad);background:rgba(248,113,113,.08)}
.icon{display:grid;place-items:center;padding:8px 10px}
.page{display:none;flex-direction:column;gap:18px;animation:fade .35s ease}
.page.on{display:flex}
@keyframes fade{from{opacity:0;transform:translateY(6px)}to{opacity:1;transform:none}}
.card{background:var(--card);backdrop-filter:blur(14px);-webkit-backdrop-filter:blur(14px);border:1px solid var(--bd);border-radius:22px;box-shadow:var(--sh);padding:20px 22px;position:relative;min-width:0}
.card.glowtop::before{content:"";position:absolute;inset:0 22px auto;height:1px;background:linear-gradient(90deg,transparent,var(--g2),transparent);opacity:.7}
h2{font-size:15px;margin:0;font-weight:900}
.ch{display:flex;align-items:center;justify-content:space-between;gap:10px;margin-bottom:14px;flex-wrap:wrap}
.mu{color:var(--mu)}.small{font-size:12px}
.grid2{display:grid;grid-template-columns:1fr 1fr;gap:18px}
.grid4{display:grid;grid-template-columns:repeat(4,1fr);gap:18px}
/* hero */
.hero{display:flex;align-items:center;justify-content:space-between;gap:20px 34px;flex-wrap:wrap;overflow:hidden}
.hero::after{content:"";position:absolute;width:420px;height:420px;inset-inline-start:-140px;top:-220px;background:radial-gradient(circle,rgba(212,175,55,.16),transparent 65%);pointer-events:none}
.orbw{display:flex;align-items:center;gap:18px;position:relative;z-index:1}
.orb{flex:none;width:62px;height:62px;border-radius:50%;display:grid;place-items:center;background:radial-gradient(circle at 35% 30%,rgba(255,255,255,.35),transparent 45%),var(--mu2);position:relative}
.orb::after{content:"";position:absolute;inset:-8px;border-radius:50%;border:2px solid currentColor;opacity:0;animation:ring 2.2s ease-out infinite}
.orb.ok{background:radial-gradient(circle at 35% 30%,rgba(255,255,255,.45),transparent 45%),linear-gradient(135deg,#6ee7b7,#059669);color:var(--ok);box-shadow:0 0 30px rgba(52,211,153,.45)}
.orb.bad{background:radial-gradient(circle at 35% 30%,rgba(255,255,255,.45),transparent 45%),linear-gradient(135deg,#fca5a5,#dc2626);color:var(--bad);box-shadow:0 0 30px rgba(248,113,113,.45)}
.orb.idle{background:radial-gradient(circle at 35% 30%,rgba(255,255,255,.45),transparent 45%),linear-gradient(135deg,var(--g1),var(--g3));color:var(--g2);box-shadow:0 0 30px var(--glowc)}
@keyframes ring{0%{transform:scale(.8);opacity:.9}100%{transform:scale(1.35);opacity:0}}
.htitle{font-size:20px;font-weight:900}.hsub{color:var(--mu);font-size:12.5px}
.chips{display:flex;flex-wrap:wrap;gap:6px;margin-top:8px}
.chip{font-size:11.5px;padding:2px 10px;border-radius:99px;border:1px solid var(--bd);color:var(--mu);background:var(--card2)}
.chip.hl{color:var(--g1);border-color:var(--bd2)}:root[data-theme=light] .chip.hl{color:var(--g3)}
.kpis{display:grid;grid-template-columns:repeat(5,auto);gap:10px 30px;position:relative;z-index:1}
.kpi .l{font-size:11.5px;color:var(--mu)}.kpi .v{font-size:19px;font-weight:900}
/* gauges */
.gauge{display:flex;flex-direction:column;align-items:center;padding:22px 12px 18px}
.gw{position:relative;width:160px;height:160px}
.g{width:100%;height:100%;display:block;overflow:visible}
.g circle{fill:none;stroke-width:9;stroke-linecap:round}
.g .trk{stroke:var(--track)}
.g .val{transition:stroke-dashoffset .9s cubic-bezier(.2,.8,.2,1);filter:drop-shadow(0 0 6px var(--glowc))}
.gc{position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding-bottom:6px}
.gv{font-size:30px;font-weight:900;line-height:1.1}.gu{font-size:12px;color:var(--mu);font-weight:700}
.gl{margin-top:-8px;font-weight:900}.gs{font-size:11.5px;color:var(--mu);margin-top:2px;text-align:center}
/* charts */
.legend{display:flex;gap:14px;font-size:12px;color:var(--mu);align-items:center;flex-wrap:wrap}
.legend i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-inline-end:6px;vertical-align:-1px}
.live{display:inline-flex;align-items:center;gap:6px;font-size:11px;color:var(--g1);font-weight:800;letter-spacing:1px}
:root[data-theme=light] .live{color:var(--g3)}
.live::before{content:"";width:7px;height:7px;border-radius:50%;background:var(--g2);box-shadow:0 0 8px var(--g2);animation:blink 1.4s infinite}
@keyframes blink{50%{opacity:.25}}
.cbox{position:relative;direction:ltr}canvas{display:block;width:100%}
#cBw{height:260px}#cLat{height:180px}#cDays{height:240px}
.tip{position:absolute;top:4px;pointer-events:none;background:var(--card);backdrop-filter:blur(10px);border:1px solid var(--bd2);color:var(--tx);font-size:12px;line-height:1.8;padding:8px 12px;border-radius:12px;opacity:0;transition:opacity .15s;white-space:nowrap;direction:rtl;box-shadow:var(--sh);z-index:2}
/* lists */
.tl{list-style:none;margin:0;padding:0;max-height:300px;overflow:auto}
.tl li{display:flex;justify-content:space-between;gap:10px;padding:10px 2px;border-bottom:1px dashed var(--bd);font-size:13px}
.tl li:last-child{border:0}
.ev{display:flex;align-items:center;gap:9px;font-weight:800}.ev i{width:9px;height:9px;border-radius:50%}
.empty{color:var(--mu);font-size:13px;padding:14px 0;text-align:center}
/* stat cards */
.stat .l{color:var(--mu);font-size:12px}.stat .v{font-size:23px;font-weight:900;margin-top:4px}.stat .s{font-size:12px;color:var(--mu);margin-top:2px}
.stat .ic{position:absolute;inset-inline-end:18px;top:18px;width:38px;height:38px;border-radius:12px;display:grid;place-items:center;background:var(--track);color:var(--g2)}
/* table */
.tbl{width:100%;border-collapse:separate;border-spacing:0;font-size:13px}
.tbl th{color:var(--mu);font-weight:700;font-size:12px;text-align:start;padding:10px 12px;border-bottom:1px solid var(--bd);white-space:nowrap}
.tbl td{padding:12px;border-bottom:1px dashed var(--bd);white-space:nowrap}
.tbl tr:last-child td{border-bottom:0}.tbl tbody tr:hover td{background:var(--track)}
.pbadge{display:inline-flex;align-items:center;gap:7px;font-weight:900}
.pbadge i{width:8px;height:8px;border-radius:50%;background:var(--ok);box-shadow:0 0 8px var(--ok)}
.pbadge.off i{background:var(--mu2);box-shadow:none}
.share{height:7px;min-width:90px;background:var(--track);border-radius:99px;overflow:hidden}
.share b{display:block;height:100%;background:linear-gradient(270deg,var(--g1),var(--g3));border-radius:99px;box-shadow:0 0 10px var(--glowc)}
.tw{overflow-x:auto;margin:0 -6px;padding:0 6px}
.note{display:flex;gap:12px;align-items:flex-start;padding:14px 16px;border-radius:16px;border:1px solid var(--bd);background:var(--card2);font-size:12.5px;color:var(--mu)}
.note b{color:var(--tx)}
/* forms / manage */
.mgrid{display:grid;grid-template-columns:repeat(3,1fr);gap:16px}
.mbox{border:1px solid var(--bd);border-radius:18px;padding:16px;display:flex;flex-direction:column;gap:11px;min-width:0;background:var(--card2)}
.mbox.wide{grid-column:span 2}.mbox.full{grid-column:1/-1}
.mt{font-weight:900;font-size:13.5px;display:flex;align-items:center;gap:8px}.mt svg{color:var(--g2)}
.mh{font-size:11.5px;color:var(--mu)}
.row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}.row .inp{flex:1;min-width:110px}
.inp{font:inherit;width:100%;background:var(--in);color:var(--tx);border:1px solid var(--bd);border-radius:12px;padding:9px 12px;outline:none;transition:border-color .2s,box-shadow .2s}
.inp:focus{border-color:var(--g2);box-shadow:0 0 0 4px rgba(212,175,55,.13)}
textarea.inp{resize:vertical;font-size:11px;direction:ltr;word-break:break-all}
select.inp{appearance:none;cursor:pointer}
.seg{display:flex;border:1px solid var(--bd);border-radius:13px;overflow:hidden;background:var(--in)}
.seg button{flex:1;border:0;border-radius:0;background:transparent;padding:9px 6px;color:var(--mu);font-weight:700}
.seg button+button{border-inline-start:1px solid var(--bd)}
.seg button.on{background:linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3));color:var(--onG)}
:root[data-theme=light] .seg button.on{color:#fff}
.plist{display:flex;flex-wrap:wrap;gap:7px}
.pchip{display:inline-flex;align-items:center;gap:4px;background:var(--track);border:1px solid var(--bd);border-radius:99px;padding:3px 13px 3px 5px;font-weight:900;font-size:13px}
.pchip.perr{background:rgba(248,113,113,.12);color:var(--bad);border-color:rgba(248,113,113,.35)}
.pchip button{border:0;background:transparent;padding:0 6px;color:var(--bad);font-size:13px;line-height:1.5}
.lbl{font-size:12px;color:var(--mu);margin-bottom:-4px}
.switch{display:inline-flex;align-items:center;gap:10px;cursor:pointer;user-select:none;font-size:13px}
.switch input{display:none}.switch span{width:40px;height:22px;border-radius:99px;background:var(--track);border:1px solid var(--bd);position:relative;transition:.2s}
.switch span::after{content:"";position:absolute;top:2px;inset-inline-start:2px;width:16px;height:16px;border-radius:50%;background:var(--mu);transition:.2s}
.switch input:checked+span{background:linear-gradient(135deg,var(--g1),var(--g3));border-color:transparent}
.switch input:checked+span::after{inset-inline-start:20px;background:#fff}
/* wizard */
.roles{display:grid;grid-template-columns:1fr 1fr;gap:18px}
.rolecard{cursor:pointer;text-align:center;padding:30px 20px;border:1px solid var(--bd);border-radius:22px;background:var(--card2);transition:transform .2s,border-color .2s,box-shadow .2s}
.rolecard:hover{transform:translateY(-3px);border-color:var(--bd2);box-shadow:0 0 34px rgba(212,175,55,.14)}
.rolecard.on{border-color:var(--g2);box-shadow:0 0 0 1px var(--g2),0 0 40px rgba(212,175,55,.2)}
.rolecard .ri{width:64px;height:64px;margin:0 auto 12px;border-radius:20px;display:grid;place-items:center;color:var(--onG);background:linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3));box-shadow:0 8px 24px var(--glowc)}
.rolecard h3{margin:0 0 4px;font-size:17px}.rolecard p{margin:0;color:var(--mu);font-size:12.5px}
pre.console{margin:0;background:#050504;color:#e8dfc6;border:1px solid var(--bd);border-radius:16px;padding:14px;max-height:340px;overflow:auto;direction:ltr;text-align:left;font:11.5px/1.65 ui-monospace,Menlo,Consolas,monospace;white-space:pre-wrap;word-break:break-all}
.le{color:#f87171}.lw{color:#fbbf24}.lo{color:#4ade80}.lg{color:#f2c94c}
.tabs{display:flex;gap:6px;flex-wrap:wrap}
.tabs button{border-radius:99px;padding:7px 16px;color:var(--mu);font-weight:700}
.tabs button.on{color:var(--onG);border-color:transparent;background:linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3))}
:root[data-theme=light] .tabs button.on{color:#fff}
.themes{display:grid;grid-template-columns:1fr 1fr;gap:14px}
.tcard{cursor:pointer;border-radius:18px;border:1px solid var(--bd);padding:12px;background:var(--card2);transition:border-color .2s,box-shadow .2s}
.tcard.on{border-color:var(--g2);box-shadow:0 0 0 1px var(--g2),0 0 26px rgba(212,175,55,.18)}
.tprev{height:86px;border-radius:12px;margin-bottom:10px;position:relative;overflow:hidden}
.tprev.d{background:radial-gradient(200px 90px at 85% 0,rgba(212,175,55,.35),transparent 70%),#0a0907}
.tprev.l{background:radial-gradient(200px 90px at 85% 0,rgba(230,195,92,.55),transparent 70%),#f8f4ea;border:1px solid rgba(166,124,27,.18)}
.tprev i{position:absolute;bottom:12px;inset-inline-start:12px;width:58%;height:10px;border-radius:99px;background:linear-gradient(90deg,#f7e08a,#d4af37,#a67c1b);box-shadow:0 0 12px rgba(212,175,55,.6)}
.tprev u{position:absolute;top:14px;inset-inline-start:12px;width:30px;height:30px;border-radius:9px;background:linear-gradient(135deg,#f7e08a,#a67c1b)}
.info{display:grid;grid-template-columns:auto 1fr;gap:8px 18px;font-size:13px}.info dt{color:var(--mu)}.info dd{margin:0;font-weight:800;text-align:right}
.toast{position:fixed;bottom:24px;left:50%;transform:translate(-50%,20px);background:var(--card);backdrop-filter:blur(12px);border:1px solid var(--bd2);color:var(--tx);padding:11px 20px;border-radius:14px;font-size:13px;font-weight:700;opacity:0;transition:.25s;pointer-events:none;z-index:50;box-shadow:var(--sh)}
.toast.show{opacity:1;transform:translate(-50%,0)}
.busy .mbox button,.busy .rolecard{pointer-events:none;opacity:.55}
.bnav{display:none}
@media(max-width:1100px){.grid4{grid-template-columns:repeat(2,1fr)}.mgrid{grid-template-columns:1fr 1fr}.kpis{grid-template-columns:repeat(3,auto)}}
@media(max-width:900px){
 .app{grid-template-columns:1fr}.side{display:none}.main{padding:16px 14px 96px}
 .bnav{display:flex;position:fixed;bottom:0;left:0;right:0;z-index:40;background:var(--side);backdrop-filter:blur(18px);-webkit-backdrop-filter:blur(18px);border-top:1px solid var(--bd);padding:6px 6px calc(6px + env(safe-area-inset-bottom))}
 .bnav a{flex:1;display:flex;flex-direction:column;align-items:center;gap:2px;padding:6px 2px;color:var(--mu);text-decoration:none;font-size:9.5px;font-weight:700;border-radius:12px}
 .bnav a.on{color:var(--g1);background:var(--track)}:root[data-theme=light] .bnav a.on{color:var(--g3)}
 .grid2,.roles{grid-template-columns:1fr}.mbox.wide{grid-column:auto}
 .mobrand{display:flex!important}
}
@media(max-width:560px){.grid4{gap:12px}.gw{width:132px;height:132px}.gv{font-size:24px}.kpis{grid-template-columns:repeat(2,1fr);width:100%}
 .mgrid{grid-template-columns:1fr}.card{padding:16px}.ptitle{font-size:18px}#cBw{height:220px}.hide-sm{display:none}.themes{grid-template-columns:1fr 1fr}}
.mobrand{display:none;align-items:center;gap:10px}.mobrand .logo{width:38px;height:38px;border-radius:12px}

/* ================= GLASS THEME ================= */
:root{--glass:linear-gradient(145deg,rgba(255,255,255,.085),rgba(255,255,255,.025));--glass2:linear-gradient(145deg,rgba(255,255,255,.06),rgba(255,255,255,.015));
--gbd:rgba(255,255,255,.10);--gin:inset 0 1px 0 rgba(255,255,255,.10),inset 0 0 0 1px rgba(255,255,255,.02);
--gsh:0 24px 60px rgba(0,0,0,.50),0 0 50px rgba(212,175,55,.05);--edge:rgba(247,224,138,.55);--in:rgba(0,0,0,.28);--side:rgba(14,12,9,.42)}
:root[data-theme=light]{--glass:linear-gradient(145deg,rgba(255,255,255,.72),rgba(255,255,255,.38));--glass2:linear-gradient(145deg,rgba(255,255,255,.62),rgba(255,255,255,.28));
--gbd:rgba(255,255,255,.75);--gin:inset 0 1px 0 rgba(255,255,255,.95),inset 0 0 0 1px rgba(255,255,255,.35);
--gsh:0 20px 50px rgba(140,100,20,.14),0 0 40px rgba(230,195,92,.12);--edge:rgba(184,134,11,.55);--in:rgba(255,255,255,.55);--side:rgba(255,252,243,.45)}
/* floating gold lights behind the glass */
.orbs{position:fixed;inset:0;z-index:-1;overflow:hidden;pointer-events:none}
.orbs i{position:absolute;border-radius:50%;filter:blur(70px);opacity:.55;animation:drift 26s ease-in-out infinite alternate}
.orbs i:nth-child(1){width:520px;height:520px;top:-140px;right:-80px;background:radial-gradient(circle,#d4af37,transparent 70%)}
.orbs i:nth-child(2){width:460px;height:460px;bottom:-160px;left:-120px;background:radial-gradient(circle,#b8860b,transparent 70%);animation-duration:32s}
.orbs i:nth-child(3){width:380px;height:380px;top:40%;left:38%;background:radial-gradient(circle,#f7e08a,transparent 70%);opacity:.22;animation-duration:38s}
.orbs i:nth-child(4){width:300px;height:300px;top:12%;left:8%;background:radial-gradient(circle,#e9a23b,transparent 70%);opacity:.25;animation-duration:29s}
:root[data-theme=light] .orbs i{opacity:.45}:root[data-theme=light] .orbs i:nth-child(3){opacity:.35}
@keyframes drift{0%{transform:translate(0,0) scale(1)}50%{transform:translate(60px,40px) scale(1.12)}100%{transform:translate(-50px,70px) scale(.95)}}
@media (prefers-reduced-motion:reduce){.orbs i{animation:none}}
body{background:var(--bg)}
/* glass surfaces */
.card,.side-foot,.mbox,.rolecard,.tcard,.note,.pill{background:var(--glass);border:1px solid var(--gbd);box-shadow:var(--gin),var(--gsh);
 backdrop-filter:blur(22px) saturate(160%);-webkit-backdrop-filter:blur(22px) saturate(160%)}
.mbox,.note,.pill,.side-foot{background:var(--glass2);box-shadow:var(--gin)}
.card{border-radius:24px}
.card::after{content:"";position:absolute;inset:0;width:auto;height:auto;border-radius:inherit;padding:1px;pointer-events:none;
 background:linear-gradient(140deg,var(--edge),rgba(255,255,255,.10) 28%,transparent 55%,rgba(212,175,55,.22));
 -webkit-mask:linear-gradient(#000 0 0) content-box,linear-gradient(#000 0 0);-webkit-mask-composite:xor;mask-composite:exclude}
.card.glowtop::before{inset:0 30px auto;height:1px;opacity:1;background:linear-gradient(90deg,transparent,var(--g1),transparent)}
.side{background:var(--side);backdrop-filter:blur(26px) saturate(160%);-webkit-backdrop-filter:blur(26px) saturate(160%);border-inline-end:1px solid var(--gbd);box-shadow:inset 1px 0 0 rgba(255,255,255,.04)}
.bnav{background:var(--side)!important;backdrop-filter:blur(26px) saturate(160%)!important}
nav.menu a.on{background:var(--glass);box-shadow:var(--gin);border:1px solid var(--gbd)}
nav.menu a{border:1px solid transparent}
.rolecard:hover,.tcard:hover{box-shadow:var(--gin),0 0 0 1px var(--edge),0 18px 50px rgba(212,175,55,.18)}
pre.console{background:rgba(0,0,0,.55);backdrop-filter:blur(10px);border-color:var(--gbd);box-shadow:inset 0 2px 12px rgba(0,0,0,.35)}
:root[data-theme=light] pre.console{background:rgba(26,22,14,.86)}
.tbl tbody tr:hover td{background:rgba(212,175,55,.07)}
/* glass inputs */
.inp,select.inp{background:var(--in);border:1px solid var(--gbd);box-shadow:inset 0 1px 3px rgba(0,0,0,.18);backdrop-filter:blur(8px)}
.inp:focus{border-color:var(--g2);box-shadow:0 0 0 4px rgba(212,175,55,.16),inset 0 1px 3px rgba(0,0,0,.18)}
/* glass buttons */
button,.btn{position:relative;overflow:hidden;border-radius:14px;background:var(--glass);border:1px solid var(--gbd);
 box-shadow:var(--gin),0 4px 14px rgba(0,0,0,.18);backdrop-filter:blur(12px);-webkit-backdrop-filter:blur(12px);font-weight:700;
 transition:transform .18s cubic-bezier(.2,.8,.2,1),box-shadow .25s,border-color .25s,filter .25s}
button:hover{transform:translateY(-2px);border-color:var(--edge);box-shadow:var(--gin),0 10px 26px rgba(0,0,0,.25),0 0 22px rgba(212,175,55,.18)}
button:active{transform:translateY(0) scale(.97)}
button::before{content:"";position:absolute;top:0;bottom:0;left:-75%;width:45%;pointer-events:none;
 background:linear-gradient(100deg,transparent,rgba(255,255,255,.28),transparent);transform:skewX(-20deg);transition:left .7s ease}
button:hover::before{left:130%}
.gold{border:1px solid rgba(255,240,190,.55)!important;color:#1a1406!important;
 background:linear-gradient(180deg,rgba(255,255,255,.35),rgba(255,255,255,0) 48%),linear-gradient(135deg,#fbe9a2,#e6c35c 30%,#d4af37 55%,#a67c1b)!important;
 box-shadow:inset 0 1px 0 rgba(255,255,255,.75),inset 0 -3px 8px rgba(120,80,0,.35),0 8px 24px rgba(212,175,55,.38)!important;text-shadow:0 1px 0 rgba(255,255,255,.35)}
.gold:hover{filter:brightness(1.06) saturate(1.1);box-shadow:inset 0 1px 0 rgba(255,255,255,.8),inset 0 -3px 8px rgba(120,80,0,.35),0 14px 34px rgba(212,175,55,.5)!important}
.gold::before{background:linear-gradient(100deg,transparent,rgba(255,255,255,.7),transparent)}
.danger{background:linear-gradient(145deg,rgba(248,113,113,.16),rgba(248,113,113,.05))!important;border-color:rgba(248,113,113,.35)!important;color:var(--bad)!important}
.danger:hover{box-shadow:var(--gin),0 0 24px rgba(248,113,113,.25)!important;border-color:rgba(248,113,113,.6)!important}
.icon{width:42px;height:42px;padding:0;border-radius:14px}
/* glass segmented controls & tabs */
.seg{background:var(--in);border:1px solid var(--gbd);border-radius:15px;padding:4px;gap:4px;box-shadow:inset 0 1px 3px rgba(0,0,0,.2)}
.seg button{border:0!important;border-radius:11px!important;background:transparent;box-shadow:none;backdrop-filter:none;padding:8px 6px}
.seg button+button{border-inline-start:0!important}
.seg button:hover{transform:none;box-shadow:none;background:rgba(212,175,55,.08)}
.seg button.on,.tabs button.on{color:#1a1406!important;background:linear-gradient(180deg,rgba(255,255,255,.35),rgba(255,255,255,0) 50%),linear-gradient(135deg,#fbe9a2,#e6c35c 30%,#d4af37 60%,#a67c1b)!important;
 box-shadow:inset 0 1px 0 rgba(255,255,255,.7),0 4px 14px rgba(212,175,55,.35)!important}
.tabs button{border-radius:99px}
.pchip{background:var(--glass);border:1px solid var(--gbd);box-shadow:var(--gin);backdrop-filter:blur(8px)}
.pchip button{box-shadow:none;backdrop-filter:none;background:transparent;border:0;border-radius:99px}
.pchip button:hover{transform:none;box-shadow:none;background:rgba(248,113,113,.15)}
.switch span{background:var(--in);border-color:var(--gbd);box-shadow:inset 0 1px 3px rgba(0,0,0,.25)}
.switch input:checked+span{background:linear-gradient(135deg,#fbe9a2,#d4af37,#a67c1b);box-shadow:0 0 14px rgba(212,175,55,.45)}
.logo{box-shadow:inset 0 1px 0 rgba(255,255,255,.7),inset 0 -3px 8px rgba(120,80,0,.3),0 10px 28px var(--glowc)}
.stat .ic{background:var(--glass);border:1px solid var(--gbd);box-shadow:var(--gin)}
.toast{background:var(--glass);border:1px solid var(--edge);backdrop-filter:blur(20px)}
.tip{background:var(--glass);border:1px solid var(--edge);backdrop-filter:blur(18px)}

/* ================= SUPPORT / MODAL / TUNNELS ================= */
.support{display:flex;align-items:center;gap:12px;margin:0 0 12px;padding:12px 14px;border-radius:18px;text-decoration:none;color:var(--tx);
 background:linear-gradient(145deg,rgba(42,171,238,.20),rgba(42,171,238,.05));border:1px solid rgba(42,171,238,.35);
 box-shadow:inset 0 1px 0 rgba(255,255,255,.12),0 8px 24px rgba(42,171,238,.12);backdrop-filter:blur(16px);transition:transform .2s,box-shadow .25s,border-color .25s}
.support:hover{transform:translateY(-2px);border-color:rgba(42,171,238,.7);box-shadow:inset 0 1px 0 rgba(255,255,255,.18),0 12px 30px rgba(42,171,238,.28)}
.tgi{flex:none;width:40px;height:40px;border-radius:50%;display:grid;place-items:center;color:#fff;
 background:radial-gradient(circle at 30% 25%,rgba(255,255,255,.35),transparent 45%),linear-gradient(160deg,#37aee2,#1e96c8);box-shadow:0 6px 18px rgba(30,150,200,.45),inset 0 1px 0 rgba(255,255,255,.4)}
.support b{display:block;font-size:13.5px}.support small{display:block;color:var(--mu);font-size:11px;direction:ltr;text-align:right;letter-spacing:.5px}
.support .arr{margin-inline-start:auto;color:#37aee2;font-weight:900}
.tgbtn{color:#fff!important;background:linear-gradient(160deg,#37aee2,#1e96c8)!important;border-color:rgba(255,255,255,.25)!important;display:none!important}
@media(max-width:900px){.tgbtn{display:grid!important}}
/* in-page confirm dialog */
.modal{position:fixed;inset:0;z-index:100;display:grid;place-items:center;padding:18px;background:rgba(5,4,2,.55);backdrop-filter:blur(8px);-webkit-backdrop-filter:blur(8px);opacity:0;pointer-events:none;transition:opacity .2s}
:root[data-theme=light] .modal{background:rgba(60,45,10,.25)}
.modal.show{opacity:1;pointer-events:auto}
.mdl{width:100%;max-width:420px;text-align:center;padding:28px 24px 22px;transform:translateY(14px) scale(.96);transition:transform .25s cubic-bezier(.2,.8,.2,1)}
.modal.show .mdl{transform:none}
.mdl .mic{width:62px;height:62px;margin:0 auto 14px;border-radius:50%;display:grid;place-items:center;color:var(--onG);
 background:radial-gradient(circle at 30% 25%,rgba(255,255,255,.45),transparent 45%),linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3));box-shadow:0 10px 30px var(--glowc)}
.mdl.dng .mic{color:#fff;background:radial-gradient(circle at 30% 25%,rgba(255,255,255,.45),transparent 45%),linear-gradient(135deg,#fca5a5,#dc2626);box-shadow:0 10px 30px rgba(220,38,38,.45)}
.mdl h3{margin:0 0 6px;font-size:17px;font-weight:900}.mdl p{margin:0 0 20px;color:var(--mu);font-size:13px;line-height:1.9}
.mdl .row{justify-content:center}.mdl .row button{min-width:120px}
.mdl.dng #mdlOk{color:#fff!important;border-color:rgba(255,200,200,.5)!important;text-shadow:none;
 background:linear-gradient(180deg,rgba(255,255,255,.25),rgba(255,255,255,0) 50%),linear-gradient(135deg,#f87171,#dc2626)!important;box-shadow:inset 0 1px 0 rgba(255,255,255,.45),0 8px 22px rgba(220,38,38,.4)!important}
/* tunnel cards */
.tgrid{display:grid;grid-template-columns:repeat(auto-fill,minmax(250px,1fr));gap:14px}
.tun{cursor:pointer;border-radius:20px;padding:16px;background:var(--glass2);border:1px solid var(--gbd);box-shadow:var(--gin);backdrop-filter:blur(18px);transition:transform .2s,border-color .2s,box-shadow .25s;position:relative;min-width:0}
.tun:hover{transform:translateY(-2px);border-color:var(--edge)}
.tun.on{border-color:var(--g2);box-shadow:var(--gin),0 0 0 1px var(--g2),0 0 34px rgba(212,175,55,.18)}
.tun .th{display:flex;align-items:center;gap:10px;margin-bottom:10px}
.tun .tn{font-weight:900;font-size:15px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1}
.tun .tm{display:flex;flex-wrap:wrap;gap:6px}
.tun .ts{display:flex;justify-content:space-between;margin-top:10px;font-size:11.5px;color:var(--mu)}
.tadd{display:grid;place-items:center;text-align:center;border-style:dashed;color:var(--mu);font-weight:800;min-height:118px}
.tadd .plus{width:42px;height:42px;margin:0 auto 6px;border-radius:14px;display:grid;place-items:center;font-size:24px;color:var(--onG);background:linear-gradient(135deg,var(--g1),var(--g2) 55%,var(--g3));box-shadow:0 6px 18px var(--glowc)}
.dtl{list-style:none;margin:0;padding:0}
.dtl li{display:flex;align-items:center;gap:10px;padding:10px 2px;border-bottom:1px dashed var(--bd);font-size:13px}
.dtl li:last-child{border:0}.dtl .nm{font-weight:900;flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.tsel{max-width:200px}
body.trkh .tbl th:nth-child(n+4),body.trkh #trStats,body.trkh #trDays{display:none}
.presets{display:grid;grid-template-columns:repeat(4,1fr);gap:10px;margin-bottom:16px}
.pcard{cursor:pointer;text-align:right;padding:13px 15px;border-radius:16px;background:var(--glass2);border:1px solid var(--gbd);transition:border-color .2s,transform .15s,box-shadow .2s}
.pcard:hover{border-color:var(--edge);transform:translateY(-2px)}.pcard.on{border-color:var(--g2);box-shadow:0 0 0 1px var(--g2),0 8px 26px rgba(212,175,55,.16)}
.pcard b{display:block;font-size:12.5px;margin-bottom:3px}.pcard small{color:var(--mu);font-size:11px;display:block}
.sptabs{display:flex;gap:8px;flex-wrap:wrap;padding:6px;border-radius:18px;background:var(--glass2);border:1px solid var(--gbd);box-shadow:var(--gin)}
.sptabs button{flex:1;min-width:150px;border:0!important;border-radius:13px!important;background:transparent;box-shadow:none;backdrop-filter:none;padding:10px 14px;color:var(--mu);font-weight:800;display:inline-flex;align-items:center;justify-content:center;gap:8px}
.sptabs button:hover{transform:none;box-shadow:none;background:rgba(212,175,55,.08);color:var(--tx)}
.sptabs button.on{color:#1a1406!important;background:linear-gradient(180deg,rgba(255,255,255,.35),rgba(255,255,255,0) 50%),linear-gradient(135deg,#fbe9a2,#e6c35c 30%,#d4af37 60%,#a67c1b)!important;box-shadow:inset 0 1px 0 rgba(255,255,255,.7),0 6px 18px rgba(212,175,55,.32)!important}
.sppane{display:none;flex-direction:column;gap:18px;animation:fade .25s ease}.sppane.on{display:flex}
.hled{display:inline-flex;align-items:center;gap:6px;font-size:11.5px;font-weight:800;padding:3px 10px;border-radius:99px;border:1px solid var(--bd);background:var(--card2)}
.hled i{width:7px;height:7px;border-radius:50%;background:var(--bad)}.hled.ok i{background:var(--ok);box-shadow:0 0 8px var(--ok)}
.spbadge{background:linear-gradient(135deg,rgba(247,224,138,.22),rgba(166,124,27,.14));color:var(--g1);border:1px solid var(--bd2)}
:root[data-theme=light] .spbadge{color:var(--g3)}
.dtl li.clk{cursor:pointer;border-radius:10px;padding:10px 8px;transition:background .15s}.dtl li.clk:hover{background:var(--track)}
@media(max-width:900px){.presets{grid-template-columns:1fr 1fr}.sptabs button{min-width:110px;font-size:12px}}
/* expandable field guides (downward arrow under each section) */
.hlp{margin-top:auto;padding-top:8px;border-top:1px dashed var(--bd)}
.hlp summary{list-style:none;cursor:pointer;display:flex;align-items:center;justify-content:center;gap:6px;padding:5px 10px;border-radius:10px;
 color:var(--mu);font-size:11.5px;font-weight:700;user-select:none;transition:background .2s,color .2s}
.hlp summary::-webkit-details-marker{display:none}
.hlp summary:hover,.hlp[open] summary{color:var(--g1);background:rgba(212,175,55,.09)}
:root[data-theme=light] .hlp summary:hover,:root[data-theme=light] .hlp[open] summary{color:var(--g3)}
.hlp summary svg{flex:none;transition:transform .25s cubic-bezier(.2,.8,.2,1);opacity:.85}
.hlp[open] summary svg{transform:rotate(180deg);opacity:1}
.hlpb{margin-top:8px;padding:10px 12px;border-radius:12px;background:rgba(212,175,55,.055);border:1px solid var(--bd);
 font-size:11.8px;line-height:1.85;color:var(--tx);animation:hlpIn .22s ease}
:root[data-theme=light] .hlpb{background:rgba(184,134,11,.06)}
.hlpb p{margin:0 0 5px}.hlpb p:last-child{margin:0}
.hlpb b{color:var(--g1);font-weight:800}:root[data-theme=light] .hlpb b{color:var(--g3)}
.hlpb code{font-family:ui-monospace,Menlo,Consolas,monospace;font-size:11px;padding:1px 5px;border-radius:6px;background:rgba(0,0,0,.28);color:var(--g1);direction:ltr;unicode-bidi:isolate}
:root[data-theme=light] .hlpb code{background:rgba(166,124,27,.12);color:var(--g3)}
@keyframes hlpIn{from{opacity:0;transform:translateY(-4px)}to{opacity:1;transform:none}}
/* smart tunnel studio (v9.7 clean pro) */
.sm-topbar{display:flex;align-items:center;justify-content:space-between;gap:16px;flex-wrap:wrap;padding:18px 22px}
.sm-tleft{display:flex;align-items:center;gap:14px;min-width:0}
.sm-tleft .orb{width:46px;height:46px}
.sm-title{font-size:18px;font-weight:900;margin:0;line-height:1.3}
.sm-sub{font-size:12px;color:var(--mu);margin-top:2px}
.sm-sw{display:inline-flex;gap:4px;padding:4px;border-radius:14px;background:var(--in);border:1px solid var(--gbd);box-shadow:inset 0 1px 3px rgba(0,0,0,.22)}
.sm-sw button{border:0!important;border-radius:10px!important;background:transparent;box-shadow:none;backdrop-filter:none;padding:8px 16px;font-size:12.5px;color:var(--mu);font-weight:800}
.sm-sw button:hover{transform:none;box-shadow:none;color:var(--tx);background:rgba(212,175,55,.08)}
.sm-sw button.on{color:#1a1406!important;background:linear-gradient(180deg,rgba(255,255,255,.35),rgba(255,255,255,0) 50%),linear-gradient(135deg,#fbe9a2,#e6c35c 35%,#d4af37 65%,#a67c1b)!important;box-shadow:inset 0 1px 0 rgba(255,255,255,.7),0 4px 14px rgba(212,175,55,.35)!important}
.sm-meta{display:flex;align-items:center;flex-wrap:wrap;gap:8px;padding-top:14px;margin-top:14px;border-top:1px dashed var(--bd)}
.sm-sec{display:flex;flex-direction:column;gap:16px}
.sm-bridge{display:grid;grid-template-columns:1fr auto 1fr;gap:14px;align-items:center}
.sm-node{padding:16px 18px;border-radius:18px;background:var(--glass2);border:1px solid var(--gbd);box-shadow:var(--gin);display:flex;flex-direction:column;gap:10px;transition:border-color .2s}
.sm-node:focus-within{border-color:var(--edge)}
.sm-nh{display:flex;align-items:center;justify-content:space-between;gap:8px}
.sm-nt{display:flex;align-items:center;gap:9px;font-weight:900;font-size:13.5px}
.sm-nic{width:30px;height:30px;border-radius:10px;display:grid;place-items:center;background:rgba(212,175,55,.14);color:var(--g1);border:1px solid var(--bd2)}
:root[data-theme=light] .sm-nic{color:var(--g3)}
.sm-arrow{width:38px;height:38px;border-radius:50%;display:grid;place-items:center;color:var(--g1);background:var(--glass2);border:1px solid var(--bd2);font-size:16px;font-weight:900;flex:none}
:root[data-theme=light] .sm-arrow{color:var(--g3)}
.sm-sshbar{padding:14px 18px;border-radius:18px;background:rgba(212,175,55,.045);border:1px solid var(--bd);display:flex;flex-direction:column;gap:10px}
.sm-sshgrid{display:grid;grid-template-columns:100px 120px 1fr auto;gap:10px;align-items:end}
.sm-f{display:flex;flex-direction:column;gap:6px;min-width:0}
.sm-f label{font-size:11.5px;color:var(--mu);font-weight:700}
.sm-sshfoot{display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;font-size:11.8px;color:var(--mu)}
.sm-secbadge{display:inline-flex;align-items:center;gap:6px;color:var(--mu);font-size:11.5px}
.sm-secbadge svg{color:var(--ok);flex:none}
.sm-methods{display:flex;flex-wrap:wrap;gap:8px}
.sm-methods button{padding:9px 15px;border-radius:12px;font-size:12.5px;font-weight:800;color:var(--mu);background:var(--in);border:1px solid var(--gbd);box-shadow:none;backdrop-filter:none}
.sm-methods button:hover{color:var(--tx);border-color:var(--edge);transform:translateY(-1px)}
.sm-methods button.on{color:#1a1406!important;border-color:rgba(255,240,190,.6)!important;background:linear-gradient(180deg,rgba(255,255,255,.35),rgba(255,255,255,0) 50%),linear-gradient(135deg,#fbe9a2,#e6c35c 35%,#d4af37 65%,#a67c1b)!important;box-shadow:inset 0 1px 0 rgba(255,255,255,.7),0 4px 14px rgba(212,175,55,.32)!important}
.sm-mhint{font-size:12px;color:var(--mu);padding:8px 12px;border-radius:12px;background:var(--in);border:1px solid var(--bd)}
.sm-fields{display:grid;grid-template-columns:repeat(4,1fr);gap:12px}
.sm-fields3{display:grid;grid-template-columns:repeat(3,1fr);gap:12px}
.sm-toggles{display:flex;flex-wrap:wrap;gap:10px;padding-top:4px}
.sm-tpill{display:inline-flex;align-items:center;gap:8px;padding:7px 13px;border-radius:99px;background:var(--in);border:1px solid var(--bd);font-size:12px;cursor:pointer;user-select:none;transition:border-color .2s}
.sm-tpill:hover{border-color:var(--bd2)}
.sm-tpill input{accent-color:var(--g2);width:15px;height:15px;margin:0;cursor:pointer}
.sm-cta{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;padding-top:14px;border-top:1px dashed var(--bd)}
.sm-krow{display:grid;grid-template-columns:repeat(5,1fr);gap:10px}
.sm-kp{padding:12px 14px;border-radius:16px;background:var(--glass2);border:1px solid var(--gbd);text-align:center}
.sm-kp .l{font-size:11px;color:var(--mu)}.sm-kp .v{font-size:17px;font-weight:900;margin-top:2px}
.sm-help{margin-top:4px}.sm-help summary{justify-content:flex-start;display:inline-flex;padding:4px 10px}
@media(max-width:960px){.sm-bridge{grid-template-columns:1fr}.sm-arrow{margin:0 auto;transform:rotate(90deg)}.sm-sshgrid{grid-template-columns:1fr 1fr}.sm-fields{grid-template-columns:1fr 1fr}.sm-fields3{grid-template-columns:1fr}.sm-krow{grid-template-columns:repeat(2,1fr)}}
@media(max-width:560px){.sm-sshgrid,.sm-fields{grid-template-columns:1fr}}
.sm-advbar{display:grid;grid-template-columns:1fr auto 1fr 1fr auto;gap:10px;align-items:end}
.sm-resgrid{display:grid;grid-template-columns:1.25fr 1fr;gap:16px;align-items:start}
.sm-tel{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 4px}
.sm-tel .chip{font-size:11.5px;padding:3px 10px}
.sm-div{height:1px;border:0;border-top:1px dashed var(--bd);margin:14px 0}
.sm-rank{display:flex;flex-direction:column;gap:8px}
.sm-ritem{display:flex;align-items:center;gap:12px;padding:12px 14px;border-radius:15px;background:var(--in);border:1px solid var(--gbd);cursor:pointer;transition:border-color .18s,background .18s,transform .15s}
.sm-ritem:hover{border-color:var(--edge);transform:translateX(-2px)}
.sm-ritem.on{border-color:var(--g2);background:rgba(212,175,55,.11);box-shadow:0 0 0 1px var(--g2)}
.sm-rinfo{flex:1;min-width:0}
.sm-rtitle{font-weight:800;font-size:13px;display:flex;align-items:center;gap:6px;flex-wrap:wrap}
.sm-rwhy{font-size:11.5px;color:var(--mu);margin-top:3px;line-height:1.5;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
.sm-rbar{height:4px;border-radius:99px;background:var(--track);overflow:hidden;margin-top:7px}
.sm-rbar i{display:block;height:100%;border-radius:99px;background:linear-gradient(90deg,var(--g3),var(--g1))}
.sm-rbar.hi i{background:linear-gradient(90deg,#059669,#34d399)}
.sm-rbar.lo i{background:linear-gradient(90deg,#dc2626,#f87171)}
.sm-fields2{display:grid;grid-template-columns:1fr 1fr;gap:10px}
@media(max-width:1050px){.sm-advbar{grid-template-columns:1fr 1fr}.sm-advbar .sm-arrow{display:none}.sm-resgrid{grid-template-columns:1fr}}
@media(max-width:560px){.sm-advbar,.sm-fields2{grid-template-columns:1fr}}
/* smart tunnel studio */
.smscore{display:inline-flex;align-items:center;justify-content:center;min-width:54px;padding:4px 10px;border-radius:99px;font-weight:900;font-size:13px;background:var(--track);color:var(--g1);border:1px solid var(--bd2)}
:root[data-theme=light] .smscore{color:var(--g3)}
.smscore.hi{background:rgba(52,211,153,.14);color:var(--ok);border-color:rgba(52,211,153,.4)}
.smscore.lo{background:rgba(248,113,113,.12);color:var(--bad);border-color:rgba(248,113,113,.35)}
.smwin{border:1px solid var(--g2)!important;box-shadow:var(--gin),0 0 0 1px var(--g2),0 18px 50px rgba(212,175,55,.18)!important}
.smrow{cursor:pointer;transition:background .15s}.smrow.on td{background:rgba(212,175,55,.14)!important}
.smwarn{padding:10px 14px;border-radius:14px;background:rgba(251,191,36,.10);border:1px solid rgba(251,191,36,.32);color:var(--warn);font-size:12.5px;margin-top:8px}
</style></head><body>
<div class="orbs"><i></i><i></i><i></i><i></i></div>
<div class="app">
<aside class="side">
 <div class="brand">
  <div class="logo"><i class="lgm"></i></div>
  <div><div class="bname gt">Over-Tun</div><div class="bteam">OVERAL-TEAM</div></div>
 </div>
 <nav class="menu" id="menu"></nav>
 <a class="support" href="https://t.me/OveralTeam" target="_blank" rel="noopener" style="margin:16px 0 14px"><span class="tgi"><svg width="22" height="22" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M9.04 15.47 8.9 19.4c.38 0 .55-.17.75-.36l1.8-1.72 3.73 2.73c.68.38 1.17.18 1.35-.63l2.45-11.47c.25-1.01-.37-1.41-1.03-1.17L3.5 11.24c-.98.39-.97.94-.17 1.18l3.69 1.15 8.56-5.4c.4-.27.77-.12.47.15z"/></svg></span><span><b>پشتیبانی تلگرام</b><small>@OveralTeam</small></span><span class="arr">‹</span></a>
 <div class="side-foot">
  <div class="row"><span>وضعیت</span><b id="sfState">—</b></div>
  <div class="row"><span>سرور</span><b id="sfRole">—</b></div>
  <div class="row"><span>نسخه</span><b class="num" id="sfVer">—</b></div>
 </div>
</aside>
<div class="main">
 <header class="top">
  <div class="mobrand"><div class="logo"><i class="lgm"></i></div></div>
  <div style="min-width:0;flex:1"><h1 class="ptitle" id="pTitle">داشبورد</h1><div class="psub" id="pSub"></div></div>
  <div class="tools">
   <span class="pill"><span class="dot" id="hdDot"></span><span id="hdTxt">…</span></span>
   <a class="icon btn tgbtn" href="https://t.me/OveralTeam" target="_blank" rel="noopener" title="پشتیبانی تلگرام" aria-label="پشتیبانی تلگرام"><svg width="20" height="20" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M9.04 15.47 8.9 19.4c.38 0 .55-.17.75-.36l1.8-1.72 3.73 2.73c.68.38 1.17.18 1.35-.63l2.45-11.47c.25-1.01-.37-1.41-1.03-1.17L3.5 11.24c-.98.39-.97.94-.17 1.18l3.69 1.15 8.56-5.4c.4-.27.77-.12.47.15z"/></svg></a>
   <button class="icon" id="thBtn" title="تغییر تم" aria-label="تغییر تم"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg></button>
   <button class="icon" onclick="logout()" title="خروج" aria-label="خروج"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4M16 17l5-5-5-5M21 12H9"/></svg></button>
  </div>
 </header>

 <!-- ===================== DASHBOARD ===================== -->
 <section class="page" id="p-dash">
  <div class="card hero glowtop">
   <div class="orbw"><div class="orb" id="orb"></div>
    <div><div class="htitle" id="hTitle">در حال بارگذاری…</div><div class="hsub" id="hSub"></div><div class="chips" id="hChips"></div></div></div>
   <div class="kpis">
    <div class="kpi"><div class="l">پینگ</div><div class="v num" id="kPing">—</div></div>
    <div class="kpi"><div class="l">مدت اتصال</div><div class="v num" id="kUp">—</div></div>
    <div class="kpi"><div class="l" id="kConnL">کاربران فعال</div><div class="v num" id="kConn">—</div></div>
    <div class="kpi"><div class="l">ری‌استارت</div><div class="v num" id="kRs">—</div></div>
    <div class="kpi"><div class="l">کل قطعی</div><div class="v num" id="kDown">—</div></div>
   </div>
  </div>
  <div class="card" id="dTunCard" hidden><div class="ch"><h2>تانل‌ها</h2><a href="#tunnel" class="mu small">مدیریت ←</a></div><ul class="dtl" id="dTun"></ul></div>
  <div class="grid4" id="gauges"></div>
  <div class="card">
   <div class="ch"><h2 id="bwTitle">ترافیک زنده تانل</h2><div class="legend"><span><i style="background:var(--dl)"></i>دریافت</span><span><i style="background:var(--ul)"></i>ارسال</span><span class="live">LIVE</span></div></div>
   <div class="cbox"><canvas id="cBw"></canvas><div class="tip" id="tip"></div></div>
  </div>
  <div class="grid2">
   <div class="card"><div class="ch"><h2>پینگ تا سرور مقابل</h2><span class="mu small num" id="pingAvg"></span></div><div class="cbox"><canvas id="cLat"></canvas></div></div>
   <div class="card"><div class="ch"><h2>آخرین رویدادها</h2><a href="#logs" onclick="setTimeout(()=>logTab('ev'),50)" class="mu small">همه ←</a></div><ul class="tl" id="dEv"></ul></div>
  </div>
 </section>

 <!-- ===================== TRAFFIC ===================== -->
 <section class="page" id="p-traffic">
  <div class="grid4" id="trStats">
   <div class="card stat"><div class="ic"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M12 4v13M6 11l6 6 6-6M5 20h14"/></svg></div><div class="l">دانلود کاربران امروز</div><div class="v num gt" id="tTodayD">—</div><div class="s" id="tTodayU"></div></div>
   <div class="card stat"><div class="ic"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><rect x="3" y="5" width="18" height="16" rx="3"/><path d="M3 10h18M8 3v4M16 3v4"/></svg></div><div class="l">۷ روز اخیر</div><div class="v num" id="tWeek">—</div><div class="s" id="tWeekS"></div></div>
   <div class="card stat"><div class="ic"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M3 3v18h18M7 15l4-4 3 3 5-6"/></svg></div><div class="l">کل مصرف</div><div class="v num" id="tTotal">—</div><div class="s" id="tSince"></div></div>
   <div class="card stat"><div class="ic"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><circle cx="9" cy="8" r="3.5"/><path d="M2.5 20a6.5 6.5 0 0 1 13 0M16 4.5a3.5 3.5 0 0 1 0 7M18 14a6 6 0 0 1 3.5 6"/></svg></div><div class="l">کاربران فعال الان (IP یکتا)</div><div class="v num" id="tConns">—</div><div class="s" id="tPorts"></div></div>
  </div>
  <div class="card" id="trDays">
   <div class="ch"><h2>مصرف ۱۴ روز اخیر</h2><div class="legend"><span><i style="background:var(--dl)"></i>دانلود کاربران</span><span><i style="background:var(--ul)"></i>آپلود کاربران</span></div></div>
   <div class="cbox"><canvas id="cDays"></canvas><div class="tip" id="tip2"></div></div>
  </div>
  <div class="card">
   <div class="ch"><h2>مصرف هر پورت (اینباند)</h2><button class="small danger" onclick="resetTraffic()">صفر کردن آمار</button></div>
   <div class="tw"><table class="tbl"><thead><tr><th>پورت</th><th>تانل</th><th id="thU">کاربران (IP)</th><th>امروز ↓</th><th>امروز ↑</th><th>۷ روز</th><th>کل</th><th>سهم مصرف</th></tr></thead><tbody id="tRows"></tbody></table></div>
  </div>
  <div class="note"><svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" style="flex:none;color:var(--g2)"><circle cx="12" cy="12" r="9"/><path d="M12 8v5M12 16.5v.5"/></svg>
   <div id="tNote">«کاربران» یعنی تعداد IP یکتای وصل‌شده (هر گوشی ده‌ها اتصال TCP باز می‌کند، پس اتصال‌ها کاربر حساب نمی‌شوند؛ چند نفر پشت یک مودم یک IP حساب می‌شوند). این اعداد <b>ترافیک واقعی کاربران</b> روی هر پورت است؛ همان عددی که پنل x-ui نشان می‌دهد. سربار خود تانل روی دانلودهای بزرگ حدود <b>۰.۱۵٪</b> است و تانل مصرف جداگانه‌ای ندارد. توجه: چون سرور ایران واسطه است، شرکت سرور ممکن است ورود و خروج را جدا حساب کند.</div></div>
 </section>

 <!-- ===================== TUNNEL ===================== -->
 <section class="page" id="p-tunnel">
  <div class="card glowtop" id="tunList" hidden>
   <div class="ch"><h2>تانل‌های این سرور</h2><span class="mu small">روی هر تانل بزنید تا مدیریتش باز شود</span></div>
   <div class="tgrid" id="tunGrid"></div>
  </div>
  <div id="tunNew" hidden>
   <div class="card glowtop">
    <div class="ch"><h2 id="newTitle">ساخت تانل جدید</h2><div class="row"><span class="mu small">اول روی سرور ایران بسازید، بعد کد را روی سرور خارج وارد کنید</span><button class="small" id="newCancel" onclick="cancelNew()">انصراف</button></div></div>
    <div class="roles">
     <div class="rolecard" data-r="iran" onclick="pickRole('iran')"><div class="ri"><svg width="28" height="28" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="3" y="4" width="18" height="7" rx="2"/><rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 7.5h.01M7 16.5h.01"/></svg></div><h3>سرور ایران</h3><p>کاربران به این سرور وصل می‌شوند</p></div>
     <div class="rolecard" data-r="kharej" onclick="pickRole('kharej')"><div class="ri"><svg width="28" height="28" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/></svg></div><h3>سرور خارج</h3><p>با کد اتصال به سرور ایران وصل می‌شود</p></div>
    </div>
   </div>
   <div class="card" id="fIran" hidden>
    <div class="ch"><h2>تنظیمات سرور ایران</h2></div>
    <div class="mgrid">
     <div class="mbox" data-h="wName"><div class="lbl">نام تانل</div><input class="inp" id="wName" maxlength="24" placeholder="مثلاً ابراهیم"><div class="mh">برای شناختن تانل؛ مثلاً اسم مشتری یا سرور خارج</div></div>
     <div class="mbox wide" data-h="wMethod"><div class="lbl">روش تانل</div><div class="seg" id="wMethod"><button data-v="wss" class="on">WSS (پیشنهادی)</button><button data-v="stealth">Stealth Pro+</button><button data-v="tls">TLS</button><button data-v="quic">QUIC</button><button data-v="kcp">KCP</button></div><div class="mh" id="wMethodH">WSS (پیشنهادی): WebSocket+TLS پایدار و پرسرعت؛ سازگار با اکثر شبکه‌های ایران</div></div>
     <div class="mbox nomode" data-h="wMode"><div class="lbl">حالت سرعت</div><div class="seg" id="wMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced" class="on">Advanced</button></div><div class="mh">Advanced برای سرورهای ۲ هسته به بالا</div></div>
     <div class="mbox" data-h="wTport"><div class="lbl">پورت تانل</div><input class="inp num" id="wTport" value="443" inputmode="numeric"><div class="mh">۴۴۳ طبیعی‌ترین پورت است</div></div>
     <div class="mbox" data-h="wPorts"><div class="lbl">پورت‌های سرویس (با کاما)</div><input class="inp num" id="wPorts" placeholder="2022,2053"><div class="mh">پورت اینباندهای x-ui روی سرور خارج</div></div>
     <div class="mbox" data-h="wSni"><div class="lbl">دامنه شما (A-Record متصل به ایران)</div><input class="inp num" id="wSni" placeholder="cdn.yourdomain.com"><div class="mh">برای گواهی معتبر Let's Encrypt، دامنه را به IP همین سرور ایران وصل کنید</div></div>
     <div class="mbox" data-h="wCert"><div class="lbl">نوع گواهی SSL</div><div class="seg" id="wCert"><button data-v="le" class="on">Let's Encrypt (معتبر)</button><button data-v="self">خودامضا</button></div><div class="mh">در حالت Stealth گواهی معتبر Let's Encrypt الزامی و خودکار است</div></div>
     <div class="mbox" data-h="wDecoy"><div class="lbl">سایت پوششی Fallback (اختیاری)</div><input class="inp num" id="wDecoy" placeholder="خالی = سایت شرکتی آماده"><div class="mh">در حالت Stealth اگر خالی بگذارید یک سایت واقعی آماده روی پورت ۴۴۳ نمایش داده می‌شود</div></div>
     <div class="mbox" data-h="wUdp"><div class="lbl">UDP</div><label class="switch"><input type="checkbox" id="wUdp"><span></span>انتقال UDP هم انجام شود</label><div class="mh">فقط برای Hysteria / TUIC / WireGuard</div></div>
    </div>
    <div class="row" style="margin-top:16px"><button class="gold" onclick="setupIran()">ساخت تانل</button></div>
   </div>
   <div class="card" id="fKharej" hidden>
    <div class="ch"><h2>اتصال سرور خارج</h2></div>
    <div class="mgrid">
     <div class="mbox" data-h="kName"><div class="lbl">نام تانل (اختیاری)</div><input class="inp" id="kName" maxlength="24" placeholder="خالی = همان نام سرور ایران"></div>
     <div class="mbox" data-h="kIp"><div class="lbl">IP سرور ایران</div><input class="inp num" id="kIp" placeholder="1.2.3.4"></div>
     <div class="mbox nomode" data-h="kMode"><div class="lbl">حالت سرعت</div><div class="seg" id="kMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced" class="on">Advanced</button></div></div>
     <div class="mbox full" data-h="kCode"><div class="lbl">کد اتصال (از پنل سرور ایران)</div><textarea class="inp num" id="kCode" rows="4"></textarea></div>
    </div>
    <div class="row" style="margin-top:16px"><button class="gold" onclick="setupKharej()">اتصال</button></div>
   </div>
  </div>

  <div id="tunHave" hidden>
   <div class="card glowtop">
    <div class="ch"><h2 id="tHead">مشخصات تانل</h2><span class="chip hl" id="tRole"></span></div>
    <dl class="info" id="tInfo"></dl>
   </div>
   <div class="card">
    <div class="ch"><h2>ویرایش تانل</h2></div>
    <div class="mgrid">
     <div class="mbox" data-h="tCtrl"><div class="mt">کنترل تانل</div>
      <div class="row"><button onclick="act('restart',[],'تانل ری‌استارت شود؟')">⟳ ری‌استارت</button><button onclick="act('stop',[],'تانل متوقف شود؟ همه کاربران قطع می‌شوند.')">■ توقف</button><button class="gold" onclick="act('start',[])">▶ شروع</button></div>
      <div class="mh">توقف موقت است و با «شروع» دوباره وصل می‌شود.</div></div>
     <div class="mbox" data-h="tRn"><div class="mt">نام تانل</div>
      <div class="row"><input id="rnIn" class="inp" maxlength="24"><button class="gold" onclick="renameTun()">ذخیره</button></div>
      <div class="mh">فقط برای نمایش است؛ اتصال تغییری نمی‌کند.</div></div>
     <div class="mbox" data-h="tMode"><div class="mt">حالت سرعت</div>
      <div class="seg" id="segMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced">Advanced</button></div>
      <div class="mh">برای همه تانل‌های این سرور اعمال می‌شود؛ روی سرور مقابل هم همین را بزنید.</div></div>
     <div class="mbox" data-h="tMux"><div class="mt">مالتی‌پلکسینگ (TCP Mux)</div>
      <div class="seg" id="segMux"><button data-v="on">روشن (پیشنهادی · سرور شلوغ)</button><button data-v="off">خاموش (سوکت موازی)</button></div>
      <div class="mh">روی <b>هر دو سرور</b> یکسان تنظیم کنید. حالت روشن از تایم‌اوت سرورهای پرکاربر جلوگیری می‌کند.</div></div>
     <div class="mbox" data-h="tPorts"><div class="mt">پورت‌های تانل</div>
      <div class="plist" id="pList"></div>
      <div class="row"><input id="pIn" class="inp num" inputmode="numeric" placeholder="مثلاً 2053"><button class="gold" onclick="addPort()">+ افزودن</button></div>
      <div class="mh">پورت را روی <b>هر دو سرور</b> اضافه یا حذف کنید.</div></div>
     <div class="mbox kh-only" data-h="tMethod"><div class="mt">روش تانل</div>
      <div class="seg" id="segMethod"><button data-v="tls">TLS · سریع</button><button data-v="wss">WSS</button></div>
      <div class="mh">سرور ایران هر دو را می‌پذیرد. اگر یک روش ~۳ دقیقه وصل نشود، تانل خودکار روی روش دیگر می‌رود.</div></div>
     <div class="mbox kh-only wide" data-h="tRc"><div class="mt">اتصال مجدد با کد جدید</div>
      <input id="rcIp" class="inp num" placeholder="IP سرور ایران">
      <textarea id="rcCode" class="inp num" rows="3" placeholder="کد اتصال از سرور ایران"></textarea>
      <div class="row"><button class="gold" onclick="reconnect()">اتصال</button></div></div>
     <div class="mbox ir-only wide" data-h="tCode"><div class="mt">کد اتصال (برای سرور خارج)</div>
      <textarea id="codeBox" class="inp num" rows="3" readonly></textarea>
      <div class="row"><button class="gold" onclick="copyCode()">کپی کد</button><button onclick="runAudit()">🛡 تست امنیت و ضد پروب</button></div>
      <div class="mh">این کد مثل رمز تانل است؛ جای عمومی نفرستید. با دکمه «تست امنیت» مقاومت واقعی سرور در برابر Active Probing را بسنجید.</div>
      <div class="mh" style="color:var(--g2)">🛡 ضد اکسس: همین کد را روی <b>۲ یا چند سرور خارج</b> وارد کنید. ترافیک بین آن‌ها پخش می‌شود و اگر IP یکی بسته شد، بقیه خودکار ادامه می‌دهند.</div></div>
     <div class="mbox ir-only" data-h="tIplock"><div class="mt">قفل IP ضد پروب (IP Lock)</div>
      <div class="mh" id="ipLockSt">وضعیت: باز (محافظت با مسیر و هدر مخفی)</div>
      <input id="ipLockIn" class="inp num" placeholder="مثلاً 1.2.3.4,5.6.7.8">
      <div class="row"><button class="gold" onclick="ipLockAuto()">🔒 قفل روی خارج‌های متصل</button><button onclick="ipLockSet()">ثبت دستی</button><button class="danger" onclick="ipLockOff()">باز کردن</button></div>
      <div class="mh">وقتی قفل باشد، مسیر تانل فقط از IP سرورهای خارج شما پاسخ می‌دهد و برای هر IP دیگری (حتی DPI) خطای 404 برمی‌گرداند.</div></div>
    </div>
    <pre class="console" id="mOut" hidden style="margin-top:16px"></pre>
   </div>
   <div class="card" style="border-color:rgba(248,113,113,.3)">
    <div class="ch"><h2 style="color:var(--bad)">حذف تانل</h2></div>
    <div class="row" style="justify-content:space-between"><span class="mu small">فقط همین تانل و تنظیماتش حذف می‌شود؛ تانل‌های دیگر، پنل و آمار مصرف باقی می‌مانند.</span><button class="danger" onclick="removeTunnel()">حذف این تانل</button></div>
   </div>
  </div>

  <div class="card" id="jobCard" hidden>
   <div class="ch"><h2 id="jobTitle">در حال اجرا…</h2><span class="pill"><span class="dot idle" id="jobDot"></span><span id="jobState">در حال اجرا</span></span></div>
   <pre class="console" id="jobLog"></pre>
   <div class="row" id="jobDone" hidden style="margin-top:14px"><button class="gold" onclick="jobClose()">بستن</button><button id="jobCopy" onclick="copyJobCode()" hidden>کپی کد اتصال</button></div>
  </div>
 </section>


 <!-- ===================== SPOOF PRO STUDIO ===================== -->
 <section class="page" id="p-spoof">
  <!-- Executive Telemetry Hero -->
  <div class="card hero glowtop">
   <div class="orbw"><div class="orb idle" id="spOrb"></div>
    <div>
     <div class="htitle" id="spHeroT">استودیو مدیریت تانل اسپوف</div>
     <div class="hsub" id="spHeroS">مدیریت حرفه‌ای تانل‌های Raw Socket (FakeTCP / ICMP / UDP) و سپر ضد DPI</div>
     <div class="chips" id="spHeroChips"></div>
    </div>
   </div>
   <div class="kpis">
    <div class="kpi"><div class="l">تانل‌های اسپوف</div><div class="v num" id="spKTun">0 / 0</div></div>
    <div class="kpi"><div class="l">سپر ضد DPI</div><div class="v" id="spKSh">خاموش</div></div>
    <div class="kpi"><div class="l">هندشیک اسکن‌شده</div><div class="v num" id="spKIns">0</div></div>
    <div class="kpi"><div class="l">بسته جعلی</div><div class="v num gt" id="spKFake">0</div></div>
    <div class="kpi"><div class="l">Fragment</div><div class="v num gt" id="spKFrag">0</div></div>
   </div>
  </div>

  <!-- Sub-Navigation Tabs -->
  <div class="sptabs" id="spSubTabs">
   <button data-st="tuns" class="on">⚡ تانل‌های اسپوف (Raw Socket)</button>
   <button data-st="shield">🛡 سپر ضد DPI (NFQUEUE)</button>
   <button data-st="diag">🔬 تست و عیب‌یابی زنده</button>
  </div>

  <!-- ==================== SUB-TAB 1: SPOOF TUNNELS ==================== -->
  <div class="sppane on" id="spp-tuns">
   <div class="card glowtop">
    <div class="ch"><h2>⚡ تانل‌های اسپوف این سرور</h2><span class="mu small">بدون نیاز به دامنه یا SSL · عبور ترافیک با هدر جعلی TCP / ICMP</span></div>
    <div class="tgrid" id="spTunGrid"></div>
   </div>

   <!-- Wizard: Create Spoof Tunnel -->
   <div id="spNew" hidden>
    <div class="card glowtop">
     <div class="ch"><h2>ساخت تانل اسپوف جدید</h2><div class="row"><span class="mu small">ابتدا روی سرور ایران بسازید، سپس کد را روی سرور خارج وارد کنید</span><button class="small" onclick="closeSpNew()">انصراف</button></div></div>
     <div class="roles">
      <div class="rolecard" data-sr="iran" onclick="pickSpRole('iran')"><div class="ri"><svg width="28" height="28" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/><path d="M13 7l-3 5h4l-3 5"/></svg></div><h3>سرور ایران (اسپوف)</h3><p>ساخت تانل Raw Socket با FakeTCP / ICMP و رمزنگاری اختصاصی</p></div>
      <div class="rolecard" data-sr="kharej" onclick="pickSpRole('kharej')"><div class="ri"><svg width="28" height="28" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/></svg></div><h3>سرور خارج (اسپوف)</h3><p>اتصال مستقیم با کد اسپوف دریافتی از سرور ایران</p></div>
     </div>
    </div>
    <div class="card" id="spFIran" hidden>
     <div class="ch"><h2>پیکربندی حرفه‌ای تانل اسپوف (ایران)</h2></div>
     <div class="mgrid">
      <div class="mbox" data-h="swName"><div class="lbl">نام تانل اسپوف</div><input class="inp" id="swName" maxlength="24" placeholder="مثلاً spoof-de1"><div class="mh">یک نام یکتا برای شناسایی سریع</div></div>
      <div class="mbox" data-h="swRaw"><div class="lbl">حالت جعل پکت (Raw Mode)</div><div class="seg" id="swRaw"><button data-v="faketcp" class="on">FakeTCP (پیشنهادی)</button><button data-v="icmp">ICMP</button><button data-v="udp">UDP Raw</button></div><div class="mh">FakeTCP بسته‌ها را با هدر و هندشیک جعلی TCP عبور می‌دهد</div></div>
      <div class="mbox" data-h="swCiph"><div class="lbl">رمزنگاری Raw</div><div class="seg" id="swCiph"><button data-v="none" class="on">بدون رمز (QUIC TLS)</button><button data-v="xor">XOR</button><button data-v="aes128cbc">AES-128</button></div><div class="mh">هسته داخلی اسپوف از QUIC TLS 1.3 رمزنگاری‌شده استفاده می‌کند؛ حالت پیش‌فرض بدون رمزنگاری تکراری بالاترین سرعت را می‌دهد</div></div>
      <div class="mbox" data-h="swAuth"><div class="lbl">احراز هویت پکت (Auth)</div><div class="seg" id="swAuth"><button data-v="crc32" class="on">CRC32 (پیشنهادی)</button><button data-v="md5">MD5</button><button data-v="hmac_sha1">HMAC-SHA1</button></div><div class="mh">تأیید سریع پکت‌ها و محافظت کلید هندشیک در برابر Active Probing</div></div>
      <div class="mbox" data-h="swTport"><div class="lbl">پورت تانل اسپوف</div><input class="inp num" id="swTport" value="443" inputmode="numeric"><div class="mh">پورت ۴۴۳ یا ۸۴۴۳ طبیعی‌ترین گزینه برای FakeTCP است</div></div>
      <div class="mbox" data-h="swPorts"><div class="lbl">پورت‌های سرویس (با کاما)</div><input class="inp num" id="swPorts" placeholder="2022,2053"><div class="mh">پورت اینباندهای Xray / 3x-ui روی سرور خارج</div></div>
      <div class="mbox" data-h="swKey"><div class="lbl">کلید امنیتی اختصاصی (اختیاری)</div><input class="inp num" id="swKey" maxlength="32" placeholder="خالی = تولید خودکار ۲۴ کاراکتری"><div class="mh">در صورت تمایل کلید دلخواه (۶ تا ۳۲ کاراکتر) وارد کنید</div></div>
      <div class="mbox nomode" data-h="swMode"><div class="lbl">حالت سرعت</div><div class="seg" id="swMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced" class="on">Advanced</button></div><div class="mh">تنظیم کرنل BBR/FQ و بافرهای شبکه</div></div>
      <div class="mbox" data-h="swUdp"><div class="lbl">UDP اینباند</div><label class="switch"><input type="checkbox" id="swUdp"><span></span>فوروارد UDP روی پورت‌های سرویس</label><div class="mh">برای Hysteria / TUIC / WireGuard</div></div>
     </div>
     <div class="row" style="margin-top:16px"><button class="gold" onclick="setupSpoofIran()">⚡ ساخت تانل اسپوف</button></div>
    </div>
    <div class="card" id="spFKharej" hidden>
     <div class="ch"><h2>اتصال سرور خارج به تانل اسپوف</h2></div>
     <div class="mgrid">
      <div class="mbox" data-h="skName"><div class="lbl">نام تانل (اختیاری)</div><input class="inp" id="skName" maxlength="24" placeholder="خالی = همان نام سرور ایران"></div>
      <div class="mbox" data-h="skIp"><div class="lbl">IP سرور ایران</div><input class="inp num" id="skIp" placeholder="1.2.3.4"></div>
      <div class="mbox nomode" data-h="skMode"><div class="lbl">حالت سرعت</div><div class="seg" id="skMode"><button data-v="medium">Medium</button><button data-v="turbo">Turbo</button><button data-v="advanced" class="on">Advanced</button></div></div>
      <div class="mbox full" data-h="skCode"><div class="lbl">کد اتصال اسپوف (کپی‌شده از سرور ایران)</div><textarea class="inp num" id="skCode" rows="4"></textarea></div>
     </div>
     <div class="row" style="margin-top:16px"><button class="gold" onclick="setupSpoofKharej()">⚡ اتصال سرور خارج</button></div>
    </div>
   </div>

   <!-- Live Job Console -->
   <div class="card" id="spJobCard" hidden>
    <div class="ch"><h2 id="spJobTitle">در حال اجرا…</h2><span class="pill"><span class="dot idle" id="spJobDot"></span><span id="spJobState">در حال اجرا</span></span></div>
    <pre class="console" id="spJobLog"></pre>
    <div class="row" id="spJobDone" hidden style="margin-top:14px"><button class="gold" onclick="spJobClose()">بستن</button><button id="spJobCopy" onclick="copyJobCode()" hidden>کپی کد اتصال</button></div>
   </div>

   <!-- Selected Spoof Tunnel Pro Manager -->
   <div id="spHave" hidden>
    <div class="card glowtop">
     <div class="ch">
      <h2 id="spTHead">مدیریت تانل اسپوف</h2>
      <div class="row"><span class="chip hl" id="spTRole"></span><span class="hled" id="spLedFrp"><i></i>FRP</span><span class="hled" id="spLedRaw"><i></i>udp2raw</span></div>
     </div>
     <dl class="info" id="spTInfo"></dl>
    </div>

    <div class="card">
     <div class="ch"><h2>تنظیمات و کنترل تانل اسپوف</h2></div>
     <div class="mgrid">
      <div class="mbox" data-h="spCtrl"><div class="mt">کنترل هم‌زمان سرویس‌ها</div>
       <div class="row"><button onclick="spAct('restart',[],'تانل اسپوف و موتور udp2raw ری‌استارت شود؟')">⟳ ری‌استارت</button><button onclick="spAct('stop',[],'تانل اسپوف متوقف شود؟')">■ توقف</button><button class="gold" onclick="spAct('start',[])">▶ شروع</button></div>
       <div class="mh">هر دو سرویس FRP و udp2raw هم‌زمان مدیریت می‌شوند.</div></div>

      <div class="mbox" data-h="spRn"><div class="mt">تغییر نام تانل</div>
       <div class="row"><input id="spRnIn" class="inp" maxlength="24"><button class="gold" onclick="spRename()">ذخیره</button></div>
       <div class="mh">فقط نام نمایشی تغییر می‌کند؛ اتصال قطع نمی‌شود.</div></div>

      <div class="mbox" data-h="spMux"><div class="mt">مالتی‌پلکسینگ (TCP Mux)</div>
       <div class="seg" id="spSegMux"><button data-v="on">روشن (پیشنهادی)</button><button data-v="off">خاموش</button></div>
       <div class="mh">روی هر دو سرور ایران و خارج یکسان تنظیم شود.</div></div>

      <div class="mbox" data-h="spPorts"><div class="mt">پورت‌های سرویس (اینباند)</div>
       <div class="plist" id="spPList"></div>
       <div class="row"><input id="spPIn" class="inp num" inputmode="numeric" placeholder="مثلاً 2053"><button class="gold" onclick="spAddPort()">+ افزودن</button></div>
       <div class="mh">پورت را روی هر دو سرور اضافه یا حذف کنید.</div></div>

      <div class="mbox sp-ir-only wide" data-h="spEditRaw"><div class="mt">ویرایش زنده موتور Raw (بدون نصب مجدد)</div>
       <div class="row">
        <div style="flex:1;min-width:140px"><div class="lbl" style="margin-bottom:4px">حالت جعل</div><div class="seg" id="seRaw"><button data-v="faketcp">FakeTCP</button><button data-v="icmp">ICMP</button><button data-v="udp">UDP</button></div></div>
        <div style="flex:1;min-width:140px"><div class="lbl" style="margin-bottom:4px">رمزنگاری</div><div class="seg" id="seCiph"><button data-v="aes128cbc">AES-128</button><button data-v="xor">XOR</button><button data-v="none">None</button></div></div>
        <div style="flex:1;min-width:140px"><div class="lbl" style="margin-bottom:4px">احراز هویت</div><div class="seg" id="seAuth"><button data-v="md5">MD5</button><button data-v="hmac_sha1">SHA1</button><button data-v="crc32">CRC32</button></div></div>
       </div>
       <div class="row"><button class="gold" onclick="spEditRaw()">اعمال تغییرات موتور Raw</button><button onclick="spRekey()">🔄 چرخش کلید امنیتی (Rekey)</button></div>
       <div class="mh">پس از تغییر حالت/رمز یا چرخش کلید، کد اتصال جدید پایین صفحه به‌روز می‌شود و کافی است روی سرور خارج «اتصال مجدد» بزنید.</div></div>

      <div class="mbox sp-ir-only" data-h="spIplock"><div class="mt">🛡 قفل IP ضد اتک و ضد پروب (Kernel Lock)</div>
       <div class="mh" id="spLockSt">وضعیت: باز (محافظت با امضای رمزنگاری)</div>
       <input id="spLockIn" class="inp num" placeholder="IP سرور خارج، مثلاً 91.107.x.x">
       <div class="row"><button class="gold" onclick="spLockAuto()">🔒 قفل روی خارج متصل</button><button onclick="spLockSet()">ثبت دستی</button><button class="danger" onclick="spLockOff()">باز کردن</button></div>
       <div class="mh">هر اتک، اسکن یا پروب از IPهای ناشناس را در لایه کرنل (قبل از udp2raw و conntrack) با مصرف CPU نزدیک به صفر مسدود می‌کند.</div></div>

      <div class="mbox sp-ir-only full" data-h="spCode"><div class="mt">کد اتصال اسپوف (برای سرور خارج)</div>
       <textarea id="spCodeBox" class="inp num" rows="3" readonly></textarea>
       <div class="row"><button class="gold" onclick="copyText($('spCodeBox').value)">کپی کد اسپوف</button><span class="mh" style="color:var(--g2)">🛡 ضد اکسس: همین کد را روی چند سرور خارج وارد کنید تا Failover خودکار فعال شود.</span></div></div>

      <div class="mbox sp-kh-only full" data-h="spRc"><div class="mt">اتصال مجدد سرور خارج با کد جدید</div>
       <div class="row"><input id="spRcIp" class="inp num" placeholder="IP سرور ایران"><button class="gold" onclick="spReconnect()">اتصال مجدد</button></div>
       <textarea id="spRcCode" class="inp num" rows="3" placeholder="کد اتصال اسپوف جدید را اینجا پیست کنید"></textarea></div>
     </div>
     <pre class="console" id="spMOut" hidden style="margin-top:14px"></pre>
    </div>

    <!-- Dual Live Log Viewer -->
    <div class="card">
     <div class="ch">
      <h2>لاگ زنده تانل اسپوف</h2>
      <div class="row">
       <div class="seg" id="spLogSrc" style="min-width:210px"><button data-v="raw" class="on">موتور udp2raw</button><button data-v="frp">هسته FRP</button></div>
       <button class="small" onclick="loadSpTunLog()">⟳ بروزرسانی</button>
       <button class="small" onclick="dlSpLog('tun')">دانلود</button>
      </div>
     </div>
     <pre class="console" id="spRawLog" style="max-height:280px;min-height:140px"></pre>
    </div>

    <div class="card" style="border-color:rgba(248,113,113,.3)">
     <div class="ch"><h2 style="color:var(--bad)">حذف تانل اسپوف</h2></div>
     <div class="row" style="justify-content:space-between"><span class="mu small">فقط همین تانل اسپوف و سرویس udp2raw اختصاصی آن حذف می‌شود.</span><button class="danger" onclick="spRemove()">🗑 حذف این تانل اسپوف</button></div>
    </div>
   </div>
  </div>

  <!-- ==================== SUB-TAB 2: DPI SPOOF SHIELD ==================== -->
  <div class="sppane" id="spp-shield">
   <div class="note" id="spRoleNote">
    <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" style="flex:none;color:var(--g2)"><circle cx="12" cy="12" r="9"/><path d="M12 8v5M12 16.5v.5"/></svg>
    <div id="spRoleHint">سپر ضد DPI (NFQUEUE) فقط روی ۵ بسته اول هر اتصال خروجی TLS/WSS/Stealth عمل می‌کند (۰٪ افت سرعت) و با <code>--queue-bypass</code> حتی هنگام توقف سرویس مانع قطعی تانل می‌شود.</div>
   </div>

   <div class="card glowtop">
    <div class="ch"><h2>🛡 تنظیمات سپر اسپوف ضد DPI (Fake ClientHello + SNI Fragment)</h2><div class="row"><span class="chip" id="spUpChip">مدت فعالیت: —</span><span class="chip hl" id="spBadge">خاموش</span></div></div>
    <div class="presets" id="spPresets">
     <div class="pcard" data-pr="mci" onclick="spPreset('mci','combo','www.aparat.com',4,true)"><b>🇮🇷 ایرانسل / همراه اول</b><small>ترکیبی · aparat.com · TTL=4 · BadSum</small></div>
     <div class="pcard" data-pr="tci" onclick="spPreset('tci','combo','shaparak.ir',3,true)"><b>🏢 مخابرات / ADSL</b><small>ترکیبی · shaparak.ir · TTL=3 · BadSum</small></div>
     <div class="pcard" data-pr="frag" onclick="spPreset('frag','frag','www.aparat.com',4,false)"><b>✂️ فقط Fragment (امن)</b><small>تکه‌تکه کردن SNI بدون بسته جعلی</small></div>
     <div class="pcard" data-pr="fake" onclick="spPreset('fake','fake','www.digikala.com',5,false)"><b>🎭 Fake TTL خالص</b><small>بسته جعلی digikala.com · TTL=5</small></div>
    </div>
    <div class="mgrid">
     <div class="mbox" data-h="shMode"><div class="lbl">حالت عملکرد</div><div class="seg" id="spMode"><button data-v="combo" class="on">ترکیبی (پیشنهادی)</button><button data-v="fake">Fake TTL</button><button data-v="frag">Fragment</button></div><div class="mh">ترکیب Fake ClientHello و SNI Split بیشترین مقاومت را در برابر DPI دارد</div></div>
     <div class="mbox" data-h="shSni"><div class="lbl">دامنه سفید جعلی (Decoy SNI)</div><input id="spSni" class="inp num" value="www.aparat.com" placeholder="www.aparat.com"><div class="mh">دامنه‌ای که تجهیزات DPI در بسته جعلی مشاهده می‌کنند</div></div>
     <div class="mbox" data-h="shTtl"><div class="lbl">TTL بسته جعلی (۱ تا ۱۵)</div><input id="spTtl" type="number" min="1" max="15" class="inp num" value="4"><label class="switch"><input type="checkbox" id="spBad" checked><span></span>چک‌سام جعلی (BadSum · امن‌تر)</label></div>
     <div class="mbox wide" data-h="shPorts"><div class="lbl">پورت‌های تحت پوشش</div><input id="spPorts" class="inp num" value="auto" placeholder="auto یا مثلاً 443,8443"><div class="mh"><code>auto</code> = تشخیص خودکار پورت همه تانل‌های WSS / TLS / Stealth این سرور · یا لیست دستی پورت با کاما</div></div>
     <div class="mbox" data-h="shAct"><div class="lbl">عملیات</div>
      <div class="row"><button class="gold" onclick="applySpoof('on')" style="flex:1">⚡ فعال‌سازی / ذخیره</button><button class="danger" onclick="applySpoof('off')">خاموش</button></div>
      <div class="mh" id="spMarkInfo">بسته‌های تزریق‌شده (Mark): 0</div></div>
    </div>
    <pre class="console" id="spShieldOut" hidden style="margin-top:14px"></pre>
   </div>

   <!-- Live iptables Rule Telemetry Table -->
   <div class="card">
    <div class="ch"><h2>جدول زنده قوانین Netfilter (iptables NFQUEUE #200)</h2><button class="small" onclick="loadSpoof()">⟳ بروزرسانی</button></div>
    <div class="tw"><table class="tbl"><thead><tr><th>پورت هدف</th><th>بسته‌های اسکن‌شده</th><th>حجم اسکن‌شده</th><th>حالت صف</th><th>وضعیت</th></tr></thead><tbody id="spRuleRows"></tbody></table></div>
   </div>

   <div class="card">
    <div class="ch"><h2>لاگ زنده سرویس DPI Spoof</h2><div class="row"><button class="small" onclick="loadSpLogs('dpi')">⟳ بروزرسانی</button><button class="small" onclick="dlSpLog('dpi')">دانلود</button></div></div>
    <pre class="console" id="spDpiLog" style="max-height:220px;min-height:100px"></pre>
   </div>
  </div>

  <!-- ==================== SUB-TAB 3: LIVE DIAGNOSTICS ==================== -->
  <div class="sppane" id="spp-diag">
   <div class="grid2">
    <div class="card glowtop">
     <div class="ch"><h2>🛡 عیب‌یابی ۵ مرحله‌ای مرکز اسپوف</h2></div>
     <p class="mu small" style="margin-top:0">بررسی کامل وضعیت <code>iptables</code>، نصب موتور <code>udp2raw</code>، وضعیت تانل‌های اسپوف، سرویس <code>overtun-spoof</code> و قوانین زنجیره <code>OVERTUN_SPOOF</code>.</p>
     <button class="gold" onclick="runSpoofTest()">اجرای عیب‌یابی ۵ مرحله‌ای</button>
    </div>
    <div class="card glowtop">
     <div class="ch"><h2>⚡ تست زنده تزریق پکت (Live Injection Probe)</h2></div>
     <p class="mu small" style="margin-top:0">ارسال یک درخواست TLS واقعی از طریق کرنل و سنجش افزایش لحظه‌ای شمارنده‌های <code>NFQUEUE</code> و <code>mark 0x40000000</code> برای اثبات عملی عملکرد سپر ضد DPI.</p>
     <button class="gold" onclick="runSpoofProbe()">اجرای تست تزریق زنده</button>
    </div>
   </div>
   <div class="card">
    <div class="ch"><h2>خروجی تست و عیب‌یابی</h2><button class="small" onclick="$('spDiagOut').innerHTML=''">پاک کردن</button></div>
    <pre class="console" id="spDiagOut" style="min-height:220px;max-height:460px"><span class="mu">برای شروع، یکی از تست‌های بالا را اجرا کنید…</span></pre>
   </div>
  </div>
 </section>


 <!-- ===================== SMART TUNNEL ADVISOR ===================== -->
 <section class="page" id="p-smart">
  <!-- Sleek Studio Header + Inline Switcher -->
  <div class="card glowtop sm-topbar">
   <div style="width:100%">
    <div style="display:flex;align-items:center;justify-content:space-between;gap:14px;flex-wrap:wrap">
     <div class="sm-tleft">
      <div class="orb idle" id="smOrb"></div>
      <div>
       <div class="sm-title" id="smHeroT">استقرار خودکار و تانل هوشمند</div>
       <div class="sm-sub" id="smHeroS">اتصال هم‌زمان سرور ایران و خارج با یک کلیک — بدون نیاز به کپی دستی کد</div>
      </div>
     </div>
     <div class="sm-sw" id="smSubTabs">
      <button data-smt="dual" class="on">🚀 نصب دوطرفه (SSH)</button>
      <button data-smt="adv">🧠 آنالیز هوشمند مسیر</button>
     </div>
    </div>
    <div class="sm-meta" id="smHwChips"></div>
   </div>
  </div>

  <!-- ==================== TAB 1: DUAL-SERVER SSH AUTO-DEPLOY ==================== -->
  <div class="sppane on" id="smp-dual">
   <!-- Card 1: Clean Visual Server Bridge + SSH Credentials -->
   <div class="card glowtop sm-sec">
    <div class="ch" style="margin-bottom:0">
     <div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">
      <h2>۱. اتصال سرور ایران و خارج</h2>
      <span class="chip hl" id="adSshBadge">آماده تست SSH</span>
     </div>
     <div class="seg" id="adRole" style="min-width:250px">
      <button data-v="iran" class="on">همین سرور = ایران</button>
      <button data-v="kharej">همین سرور = خارج</button>
     </div>
    </div>

    <!-- Visual Iran <-> Kharej Topology -->
    <div class="sm-bridge">
     <div class="sm-node">
      <div class="sm-nh">
       <div class="sm-nt"><span class="sm-nic">🇮🇷</span><span>سرور ایران</span></div>
       <span class="chip" id="adIrTag">همین سرور</span>
      </div>
      <input class="inp num" id="adIrIp" placeholder="94.183.x.x">
     </div>

     <div class="sm-arrow" title="مسیر تانل">⇄</div>

     <div class="sm-node">
      <div class="sm-nh">
       <div class="sm-nt"><span class="sm-nic">🌍</span><span>سرور خارج</span></div>
       <span class="chip hl" id="adKhTag">اتصال با SSH</span>
      </div>
      <input class="inp num" id="adKhIp" placeholder="91.107.x.x">
     </div>
    </div>

    <!-- Compact SSH Auth Bar -->
    <div class="sm-sshbar">
     <div class="sm-sshgrid">
      <div class="sm-f">
       <label id="adSshPortL">پورت SSH</label>
       <input class="inp num" id="adSshPort" value="22" inputmode="numeric">
      </div>
      <div class="sm-f">
       <label>کاربر SSH</label>
       <input class="inp num" id="adSshUser" value="root">
      </div>
      <div class="sm-f">
       <label id="adSshPassL">رمز root سرور خارج</label>
       <input class="inp num" id="adSshPass" type="password" autocomplete="off" placeholder="رمز عبور SSH سرور مقابل را وارد کنید">
      </div>
      <button id="adTestBtn" onclick="testDualSsh()" style="height:41px;padding:0 18px">تست SSH</button>
     </div>
     <div class="sm-sshfoot">
      <span id="adTestOut">برای اطمینان از دسترسی قبل از نصب، روی «تست SSH» بزنید</span>
      <span class="sm-secbadge">
       <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/><path d="M9 12l2 2 4-4"/></svg>
       رمز SSH فقط در RAM مصرف و بلافاصله پاک می‌شود
      </span>
     </div>
    </div>
   </div>

   <!-- Card 2: Clean Tunnel Configuration -->
   <div class="card glowtop sm-sec">
    <div class="ch" style="margin-bottom:0">
     <h2>۲. نوع و تنظیمات تانل</h2>
     <span class="mu small" id="adRoleH">انتخاب خودکار بهترین پورت آزاد، حالت سرعت و امنیت دوطرفه</span>
    </div>

    <!-- Non-Clipping Protocol Chips -->
    <div class="sm-methods" id="adMethod">
     <button data-v="auto" class="on">🧠 هوشمند</button>
     <button data-v="spoof-auto">⚡ اسپوف</button>
     <button data-v="faketcp">FakeTCP</button>
     <button data-v="icmp">ICMP</button>
     <button data-v="wss">WSS</button>
     <button data-v="tls">TLS</button>
     <button data-v="stealth">Stealth Pro+</button>
    </div>
    <div class="sm-mhint" id="adMethodH">حالت هوشمند: مسیر ایران↔خارج را زنده تست کرده و بهترین تانل پاسخگو را خودکار روی هر دو سرور نصب می‌کند</div>

    <!-- Clean 4-Column Flat Inputs -->
    <div class="sm-fields">
     <div class="sm-f">
      <label>پورت‌های سرویس (اینباند x-ui)</label>
      <input class="inp num" id="adPorts" placeholder="مثلاً 2022,2053">
     </div>
     <div class="sm-f">
      <label>پورت تانل روی ایران</label>
      <input class="inp num" id="adTport" value="auto" placeholder="auto یا 443">
     </div>
     <div class="sm-f">
      <label>نام تانل (اختیاری)</label>
      <input class="inp" id="adName" maxlength="24" placeholder="خالی = نام‌گذاری خودکار">
     </div>
     <div class="sm-f">
      <label>دامنه متصل به ایران (اختیاری)</label>
      <input class="inp num" id="adDom" placeholder="فقط برای Stealth یا SSL">
     </div>
    </div>

    <!-- Compact Optimization Pills -->
    <div class="sm-toggles">
     <label class="sm-tpill"><input type="checkbox" id="adShield" checked><span>🛡 سپر ضد DPI روی خارج (WSS / TLS / Stealth)</span></label>
     <label class="sm-tpill"><input type="checkbox" id="adLock" checked><span>🔒 قفل IP کرنلی ضد اتک روی ایران</span></label>
     <label class="sm-tpill"><input type="checkbox" id="adUdp"><span>فوروارد UDP (Hysteria / WireGuard)</span></label>
    </div>

    <!-- Clean CTA Footer + Single Collapsible Help -->
    <div class="sm-cta">
     <details class="hlp sm-help" style="border:0;padding:0;margin:0">
      <summary><span>راهنمای سریع فیلدها</span><svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><path d="M6 9l6 6 6-6"/></svg></summary>
      <div class="hlpb" style="max-width:680px">
       <p><b>پورت‌های سرویس:</b> شماره پورت اینباندهای Xray/3x-ui سرور خارج (چند پورت را با کاما جدا کنید، مثل <code>2022,2053</code>).</p>
       <p><b>پورت تانل:</b> روی <code>auto</code> بگذارید تا سیستم بهترین پورت آزاد (۴۴۳، ۸۴۴۳ و...) را انتخاب کند.</p>
       <p><b>امنیت و سینک:</b> فایل <code>over-tun</code> و باینری‌ها مستقیم بین دو سرور کپی می‌شوند (حتی بدون دسترسی گیت‌هاب) و قفل IP کرنلی هرگونه اتک روی پورت تانل را مسدود می‌کند.</p>
      </div>
     </details>
     <button class="gold" onclick="runDualDeploy()" style="padding:11px 24px">🚀 شروع تانل خودکار روی هر دو سرور</button>
    </div>
   </div>
  </div>

  <!-- ==================== TAB 2: SMART ROUTE ADVISOR ==================== -->
  <div class="sppane" id="smp-adv">
   <!-- Compact Probe Bar -->
   <div class="card glowtop sm-sec">
    <div class="ch" style="margin-bottom:0">
     <div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">
      <h2>آنالیز زنده مسیر ایران ⇄ خارج</h2>
      <div class="sm-methods" id="smCat" style="gap:6px">
       <button data-v="auto" class="on" style="padding:6px 12px;font-size:12px">🧠 همه روش‌ها</button>
       <button data-v="spoof" style="padding:6px 12px;font-size:12px">⚡ اسپوف</button>
       <button data-v="standard" style="padding:6px 12px;font-size:12px">🚀 استاندارد</button>
       <button data-v="stealth" style="padding:6px 12px;font-size:12px">🛡 Stealth</button>
      </div>
     </div>
     <div class="seg" id="smRole" style="min-width:190px">
      <button data-v="iran" class="on">ایران</button>
      <button data-v="kharej">خارج</button>
     </div>
    </div>

    <div class="sm-advbar">
     <div class="sm-f"><label>آی‌پی سرور ایران</label><input class="inp num" id="smIrIp" placeholder="94.183.x.x"></div>
     <div class="sm-arrow" style="margin-bottom:2px">⇄</div>
     <div class="sm-f"><label>آی‌پی سرور خارج</label><input class="inp num" id="smKhIp" placeholder="91.107.x.x"></div>
     <div class="sm-f"><label>دامنه (اختیاری)</label><input class="inp num" id="smDom" placeholder="خالی = بدون دامنه"></div>
     <button class="gold" id="smRunBtn" onclick="runSmartAnalyze()" style="height:41px;padding:0 20px">🧠 آنالیز مسیر</button>
    </div>
   </div>

   <!-- Unified 2-Column Results + Instant Deploy -->
   <div id="smRes" hidden class="sm-resgrid">
    <!-- Primary Column: Winner + Live Telemetry + Direct Deploy -->
    <div class="card smwin glowtop sm-sec">
     <div>
      <div class="ch" style="margin-bottom:8px">
       <span class="chip hl" id="smSelChip">پیشنهاد برتر</span>
       <span class="smscore hi num" id="smWinScore">95 / 100</span>
      </div>
      <div class="htitle gt" id="smWinTitle" style="font-size:18px;margin-bottom:4px">—</div>
      <p class="mu" id="smWinWhy" style="margin:0;font-size:12.5px;line-height:1.7"></p>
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

     <!-- Inline Deploy Controls -->
     <div id="smDeployIran" class="sm-sec" style="gap:10px">
      <div class="sm-fields2">
       <div class="sm-f"><label>پورت‌های سرویس (x-ui)</label><input class="inp num" id="smPorts" placeholder="2022,2053"></div>
       <div class="sm-f"><label>پورت تانل روی ایران</label><input class="inp num" id="smTport" value="443" inputmode="numeric"></div>
       <div class="sm-f"><label>نام تانل</label><input class="inp" id="smName" maxlength="24" placeholder="smart-spoof1"></div>
       <div class="sm-f" style="justify-content:flex-end">
        <label class="sm-tpill" style="height:41px"><input type="checkbox" id="smUdp"><span>فوروارد UDP</span></label>
        <span id="smModeHint" hidden></span>
       </div>
      </div>
     </div>

     <div id="smDeployKharej" hidden class="sm-sec" style="gap:10px">
      <div class="sm-fields2">
       <div class="sm-f"><label>نام تانل (اختیاری)</label><input class="inp" id="smKhName" maxlength="24" placeholder="خالی = همان نام ایران"></div>
       <div class="sm-f" style="justify-content:flex-end"><label class="sm-tpill" style="height:41px"><input type="checkbox" id="smAutoShield" checked><span>🛡 سپر ضد DPI خودکار</span></label></div>
      </div>
      <div class="sm-f"><label>کد اتصال از سرور ایران</label><textarea class="inp num" id="smKhCode" rows="2" placeholder="کد اتصال ساخته‌شده در سرور ایران را اینجا پیست کنید"></textarea></div>
      <div class="mh" id="smShieldHint"></div>
     </div>

     <div class="sm-cta" style="padding-top:12px">
      <span class="mu small" id="smDeploySummary">آماده اجرا</span>
      <div class="row">
       <button onclick="sendSmartToDual()">🚀 نصب دوطرفه (SSH)</button>
       <button class="gold" onclick="deploySmart()">✅ ساخت روی همین سرور</button>
      </div>
     </div>
    </div>

    <!-- Secondary Column: Sleek Selectable Ranked Cards -->
    <div class="card sm-sec" style="gap:12px">
     <div class="ch" style="margin-bottom:0">
      <h2>رتبه‌بندی ۶ روش تانل</h2>
      <span class="mu small">برای تغییر کلیک کنید</span>
     </div>
     <div class="sm-rank" id="smRows"></div>
    </div>
   </div>
  </div>

  <!-- Live Job Console -->
  <div class="card" id="smJobCard" hidden>
   <div class="ch"><h2 id="smJobTitle">در حال اجرا…</h2><span class="pill"><span class="dot idle" id="smJobDot"></span><span id="smJobState">در حال اجرا</span></span></div>
   <pre class="console" id="smJobLog"></pre>
   <div class="row" id="smJobDone" hidden style="margin-top:14px">
    <button class="gold" onclick="smJobClose()">بستن</button>
    <button id="smJobCopy" onclick="copyJobCode()" hidden>کپی کد اتصال (برای سرور خارج)</button>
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
     <div class="seg" id="lvl" style="min-width:230px"><button data-v="all" class="on">همه</button><button data-v="warn">هشدارها</button><button data-v="err">خطاها</button></div>
     <input class="inp" id="lgQ" placeholder="جستجو در لاگ…" style="max-width:260px">
     <select class="inp tsel" id="lgT" title="تانل"></select>
     <select class="inp" id="lgN" style="max-width:110px"><option>100</option><option selected>300</option><option>1000</option></select>
     <label class="switch"><input type="checkbox" id="lgAuto" checked><span></span>بروزرسانی خودکار</label>
     <button onclick="loadLogs()">⟳</button><button onclick="dlLogs()">دانلود</button>
    </div>
    <pre class="console" id="lgBox" style="max-height:560px;min-height:300px"></pre>
   </div>
   <div id="lgEv" hidden><ul class="tl" id="evList" style="max-height:600px"></ul></div>
   <div id="lgAu" hidden><div class="tw"><table class="tbl"><thead><tr><th>زمان</th><th>عملیات</th><th>نتیجه</th><th>IP</th><th>جزئیات</th></tr></thead><tbody id="auRows"></tbody></table></div></div>
  </div>
 </section>

 <!-- ===================== SETTINGS ===================== -->
 <section class="page" id="p-settings">
  <div class="grid2">
   <div class="card"><div class="ch"><h2>تم پنل</h2></div>
    <div class="themes">
     <div class="tcard" data-th="dark" onclick="setTheme('dark')"><div class="tprev d"><u></u><i></i></div><b>طلایی مشکی</b><div class="mh">Black Gold</div></div>
     <div class="tcard" data-th="light" onclick="setTheme('light')"><div class="tprev l"><u></u><i></i></div><b>طلایی سفید</b><div class="mh">White Gold</div></div>
    </div></div>
   <div class="card"><div class="ch"><h2>تغییر رمز پنل</h2></div>
    <div class="mbox" style="background:none;border:0;padding:0">
     <input id="pwOld" type="password" class="inp" placeholder="رمز فعلی" autocomplete="current-password">
     <input id="pwNew" type="password" class="inp" placeholder="رمز جدید (حداقل ۸ کاراکتر)" autocomplete="new-password">
     <div class="row"><button class="gold" onclick="changePw()">ذخیره رمز</button></div></div></div>
  </div>
  <div class="grid2">
   <div class="card"><div class="ch"><h2>اطلاعات پنل</h2></div><dl class="info" id="sInfo"></dl>
    <a class="support" href="https://t.me/OveralTeam" target="_blank" rel="noopener" style="margin:16px 0 0"><span class="tgi"><svg width="22" height="22" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M9.04 15.47 8.9 19.4c.38 0 .55-.17.75-.36l1.8-1.72 3.73 2.73c.68.38 1.17.18 1.35-.63l2.45-11.47c.25-1.01-.37-1.41-1.03-1.17L3.5 11.24c-.98.39-.97.94-.17 1.18l3.69 1.15 8.56-5.4c.4-.27.77-.12.47.15z"/></svg></span><span><b>پشتیبانی و اطلاع‌رسانی</b><small>t.me/OveralTeam</small></span><span class="arr">‹</span></a></div>
   <div class="card"><div class="ch"><h2>آپدیت</h2></div>
    <p class="mu small" style="margin-top:0">آخرین نسخه اسکریپت و پنل از گیت‌هاب دریافت می‌شود. تانل قطع نمی‌شود؛ فقط پنل چند ثانیه ری‌استارت می‌شود.</p>
    <div class="row"><button class="gold" onclick="runUpdate()">آپدیت اسکریپت و پنل</button><button class="danger" onclick="logout()">خروج از پنل</button></div></div>
  </div>
  <div class="card glowtop">
   <div class="ch"><h2>نمایش سرعت و پینگ (Fake Speed)</h2><label class="switch"><input type="checkbox" id="fkOn"><span></span>فعال‌سازی</label></div>
   <div class="mgrid">
    <div class="mbox" data-h="fkMult"><div class="lbl">ضریب افزایش سرعت نمایشی (1 تا 20 برابر)</div><input id="fkMult" type="number" step="0.5" min="1" max="20" class="inp num" value="2.5"><div class="mh">سرعت لحظه‌ای روی گیج‌ها و نمودار داشبورد در این عدد ضرب می‌شود</div></div>
    <div class="mbox" data-h="fkFloor"><div class="lbl">حداقل سرعت پایه نمایشی (Mbps)</div><input id="fkFloor" type="number" step="10" min="0" max="10000" class="inp num" value="0"><div class="mh">۰ = فقط ضرب روی ترافیک واقعی؛ مثلاً 250 = نمایش نوسان طبیعی حوالی 250Mbps</div></div>
    <div class="mbox" data-h="fkPing"><div class="lbl">ضریب پینگ نمایشی (0.15 تا 1.0)</div><input id="fkPing" type="number" step="0.05" min="0.15" max="1" class="inp num" value="1.0"><div class="mh">مثلاً 0.5 پینگ 80ms را حدود 40ms با نوسان طبیعی نشان می‌دهد (حداقل 8ms)</div></div>
   </div>
   <div class="row" style="margin-top:14px;justify-content:space-between"><span class="mu small">فقط نمایش داشبورد تغییر می‌کند؛ آمار واقعی مصرف پورت‌ها (گیگابایت) کاملاً دقیق باقی می‌ماند.</span><button class="gold" onclick="saveFake()">ذخیره تنظیمات نمایش</button></div>
  </div>
 </section>
 <div class="mu small" style="text-align:center;margin-top:26px;direction:ltr;letter-spacing:1.5px">OVER-TUN · OVERAL-TEAM</div>
</div>
</div>
<nav class="bnav" id="bnav"></nav>
<div class="toast" id="toast"></div>
<div class="modal" id="mdl" role="dialog" aria-modal="true" aria-labelledby="mdlT"><div class="card mdl" id="mdlBox">
 <div class="mic" id="mdlIc"></div><h3 id="mdlT"></h3><p id="mdlM"></p>
 <div class="row"><button id="mdlNo">انصراف</button><button class="gold" id="mdlOk">تأیید</button></div></div></div>
<script>
const $=id=>document.getElementById(id),root=document.documentElement;
const esc=s=>String(s).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const css=v=>getComputedStyle(root).getPropertyValue(v).trim();
let th=null;try{th=localStorage.getItem('ot-theme')}catch(e){}
root.dataset.theme=th||'dark';
function setTheme(t){root.dataset.theme=t;try{localStorage.setItem('ot-theme',t)}catch(e){}document.querySelectorAll('.tcard').forEach(c=>c.classList.toggle('on',c.dataset.th==t));redraw();drawDays()}
$('thBtn').onclick=()=>setTheme(root.dataset.theme=='dark'?'light':'dark');

/* ---------- navigation ---------- */
const I={dash:'<path d="M3 13h8V3H3zM13 21h8V11h-8zM3 21h8v-6H3zM13 3v6h8V3z"/>',traffic:'<path d="M3 3v18h18M7 15l4-4 3 3 5-6"/>',
 tunnel:'<path d="M12 2l8.5 5v10L12 22l-8.5-5V7z"/><path d="M8 12h8M13 9l3 3-3 3"/>',spoof:'<path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/><path d="M13 7l-3 5h4l-3 5"/>',smart:'<path d="M12 2l2.4 7.2L22 12l-7.6 2.8L12 22l-2.4-7.2L2 12l7.6-2.8z"/>',logs:'<path d="M14 3H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9z"/><path d="M14 3v6h6M8 13h8M8 17h5"/>',
 settings:'<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z"/>'};
const PAGES=[['dash','داشبورد','وضعیت لحظه‌ای تانل و سرور'],['traffic','مصرف پورت‌ها','ترافیک واقعی هر اینباند'],['tunnel','تانل','تانل‌های استاندارد (WSS / Stealth / TLS / QUIC)'],['spoof','تانل اسپوف','استودیو اختصاصی FakeTCP / ICMP و سپر ضد DPI'],['smart','تانل هوشمند','تشخیص خودکار بهترین تانل و ساخت با یک کلیک'],['logs','لاگ‌ها','لاگ تانل، رویدادها و فعالیت پنل'],['settings','تنظیمات','تم، رمز و آپدیت']];
const ico=k=>`<svg width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">${I[k]}</svg>`;
$('menu').innerHTML=PAGES.map(([k,t])=>`<a href="#${k}" data-p="${k}">${ico(k)}<span>${t}</span></a>`).join('');
$('bnav').innerHTML=PAGES.map(([k,t])=>`<a href="#${k}" data-p="${k}">${ico(k)}<span>${t}</span></a>`).join('');
let PAGE='dash';
function route(){const h=(location.hash||'#dash').slice(1);PAGE=PAGES.some(p=>p[0]==h)?h:'dash';
 document.querySelectorAll('.page').forEach(p=>p.classList.toggle('on',p.id=='p-'+PAGE));
 document.querySelectorAll('[data-p]').forEach(a=>a.classList.toggle('on',a.dataset.p==PAGE));
 const pg=PAGES.find(p=>p[0]==PAGE);$('pTitle').textContent=pg[1];$('pSub').textContent=pg[2];
 if(PAGE=='traffic')loadTraffic();if(PAGE=='tunnel'){loadCfg();pollJob()}if(PAGE=='spoof'){loadSpoof();pollJob()}if(PAGE=='smart'){loadSmartHw();pollJob()}if(PAGE=='logs'){loadCfg().then(loadLogs)}if(PAGE=='settings'){loadCfg();setTheme(root.dataset.theme)}
 if(PAGE=='dash')setTimeout(redraw,30);window.scrollTo({top:0})}
addEventListener('hashchange',route);

/* ---------- format ---------- */
function bits(v){const u=['bps','Kbps','Mbps','Gbps'];let i=0;v=Math.max(0,v||0);while(v>=1000&&i<3){v/=1000;i++}return[v,u[i]]}
const nfix=v=>v.toFixed(v<10?2:v<100?1:0);
const bitsStr=v=>{const[n,u]=bits(v);return(u=='bps'?n.toFixed(0):nfix(n))+' '+u};
const fB=v=>{const u=['B','KB','MB','GB','TB'];let i=0;v=v||0;while(v>=1024&&i<4){v/=1024;i++}return(i?v.toFixed(v<10?2:1):v.toFixed(0))+' '+u[i]};
const fd=s=>{s=Math.floor(s);const d=Math.floor(s/86400),h=Math.floor(s%86400/3600),m=Math.floor(s%3600/60),x=s%60;return d?d+'d '+h+'h':h?h+'h '+m+'m':m?m+'m '+x+'s':x+'s'};
const ago=t=>{const s=Math.max(0,Date.now()/1000-t);return s<60?'همین الان':s<3600?Math.floor(s/60)+' دقیقه پیش':s<86400?Math.floor(s/3600)+' ساعت پیش':Math.floor(s/86400)+' روز پیش'};
const tfa=t=>new Date(t*1000).toLocaleString('fa-IR',{dateStyle:'short',timeStyle:'short'});
const MODEN={medium:'Medium',turbo:'Turbo ⚡',advanced:'Advanced 🚀'};
/* ---------- in-page confirm dialog (instead of the browser's confirm box) ---------- */
const ICW='<svg width="30" height="30" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 9v4M12 17h.01M10.3 3.9 1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z"/></svg>';
const ICQ='<svg width="30" height="30" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M9.1 9a3 3 0 0 1 5.8 1c0 2-3 3-3 3M12 17h.01"/></svg>';
const ICD='<svg width="28" height="28" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18M8 6V4h8v2M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6M10 11v6M14 11v6"/></svg>';
function ask(msg,o={}){return new Promise(res=>{const m=$('mdl'),b=$('mdlBox');
 b.classList.toggle('dng',!!o.danger);$('mdlIc').innerHTML=o.icon||(o.danger?ICW:ICQ);$('mdlT').textContent=o.title||(o.danger?'مطمئن هستید؟':'تأیید');
 $('mdlM').textContent=msg;$('mdlOk').textContent=o.ok||(o.danger?'بله، حذف شود':'تأیید');m.classList.add('show');setTimeout(()=>$('mdlNo').focus(),50);
 const done=v=>{m.classList.remove('show');$('mdlOk').onclick=$('mdlNo').onclick=m.onclick=null;document.removeEventListener('keydown',kd);res(v)};
 const kd=e=>{if(e.key=='Escape')done(false);if(e.key=='Enter'&&document.activeElement!=$('mdlNo'))done(true)};
 $('mdlOk').onclick=()=>done(true);$('mdlNo').onclick=()=>done(false);m.onclick=e=>{if(e.target==m)done(false)};document.addEventListener('keydown',kd)})}
function toast(m){const t=$('toast');t.textContent=m;t.classList.add('show');clearTimeout(t._h);t._h=setTimeout(()=>t.classList.remove('show'),2600)}

/* ---------- gauges ---------- */
const C=2*Math.PI*50,A=C*.75;
const GA=[['cpu','پردازنده (CPU)'],['ram','حافظه (RAM)'],['dl','دریافت'],['ul','ارسال']];
$('gauges').innerHTML=GA.map(([k,t])=>`<div class="card gauge"><div class="gw"><svg class="g" viewBox="0 0 120 120"><defs><linearGradient id="gg${k}" x1="0" y1="1" x2="1" y2="0"><stop offset="0" style="stop-color:var(--g3)"/><stop offset=".55" style="stop-color:var(--g2)"/><stop offset="1" style="stop-color:var(--g1)"/></linearGradient></defs>
<circle class="trk" cx="60" cy="60" r="50" stroke-dasharray="${A} ${C}" transform="rotate(135 60 60)"/>
<circle class="val" id="${k}A" cx="60" cy="60" r="50" stroke="url(#gg${k})" stroke-dasharray="${A} ${C}" stroke-dashoffset="${A}" transform="rotate(135 60 60)"/></svg>
<div class="gc"><div class="gv num gt" id="${k}V">0</div><div class="gu num" id="${k}U">&nbsp;</div></div></div><div class="gl" id="${k}L">${t}</div><div class="gs" id="${k}S">&nbsp;</div></div>`).join('');
const clamp=p=>Math.max(0,Math.min(1,p||0));
function arc(k,p,warn){const e=$(k+'A');e.style.strokeDashoffset=A*(1-clamp(p));e.style.stroke=warn?(p>.85?css('--bad'):css('--warn')):`url(#gg${k})`}
const cur={},raf={};
function tween(k,to,fn){const from=cur[k]??to,t0=performance.now();cancelAnimationFrame(raf[k]);
 const st=n=>{const p=Math.min((n-t0)/800,1),v=from+(to-from)*(1-Math.pow(1-p,3));cur[k]=v;fn(v);if(p<1)raf[k]=requestAnimationFrame(st)};raf[k]=requestAnimationFrame(st)}

/* ---------- charts ---------- */
function niceMax(v){if(!(v>0))return 1;const e=Math.pow(10,Math.floor(Math.log10(v))),m=v/e;return(m<=1?1:m<=2?2:m<=2.5?2.5:m<=5?5:10)*e}
function prep(cv){const dpr=window.devicePixelRatio||1,w=cv.clientWidth,h=cv.clientHeight;if(cv.width!=Math.round(w*dpr)||cv.height!=Math.round(h*dpr)){cv.width=Math.round(w*dpr);cv.height=Math.round(h*dpr)}const c=cv.getContext('2d');c.setTransform(dpr,0,0,dpr,0,0);c.clearRect(0,0,w,h);return[c,w,h]}
function grid(c,w,h,L,T,ph,mx,fmt){const g=css('--bd'),mu=css('--mu');c.font='11px system-ui,sans-serif';c.textBaseline='middle';c.textAlign='right';
 for(let i=0;i<=4;i++){const y=T+ph-ph*i/4;c.strokeStyle=g;c.lineWidth=1;c.setLineDash(i?[3,6]:[]);c.beginPath();c.moveTo(L,y);c.lineTo(w-6,y);c.stroke();c.setLineDash([]);c.fillStyle=mu;c.fillText(fmt(mx*i/4),L-10,y)}}
function area(cv,series,colors,fmtY,hi){
 const[c,w,h]=prep(cv),L=70,T=12,B=8,pw=w-L-6,ph=h-T-B;
 let mx=0;series.forEach(s=>s.forEach(v=>{if(v!=null&&v>mx)mx=v}));mx=niceMax(mx*1.12);
 grid(c,w,h,L,T,ph,mx,fmtY);
 const n=Math.max(2,...series.map(s=>s.length)),X=i=>L+pw*(i/(n-1)),Y=v=>T+ph-ph*v/mx;
 series.forEach((s,k)=>{const col=colors[k],segs=[];let sg=[];const off=n-s.length;
  s.forEach((v,i)=>{if(v==null){if(sg.length)segs.push(sg);sg=[]}else sg.push([X(i+off),Y(v)])});if(sg.length)segs.push(sg);
  segs.forEach(sg=>{const p=new Path2D();p.moveTo(sg[0][0],sg[0][1]);
   for(let i=1;i<sg.length;i++){const[x0,y0]=sg[i-1],[x1,y1]=sg[i],m=(x0+x1)/2;p.bezierCurveTo(m,y0,m,y1,x1,y1)}
   const f=new Path2D(p);f.lineTo(sg[sg.length-1][0],T+ph);f.lineTo(sg[0][0],T+ph);f.closePath();
   const gr=c.createLinearGradient(0,T,0,T+ph);gr.addColorStop(0,col+'55');gr.addColorStop(1,col+'00');c.fillStyle=gr;c.fill(f);
   c.save();c.shadowColor=col;c.shadowBlur=10;c.strokeStyle=col;c.lineWidth=2.3;c.lineJoin='round';c.stroke(p);c.restore()});
  const lv=s[s.length-1];if(lv!=null&&hi==null){c.save();c.shadowColor=col;c.shadowBlur=14;c.fillStyle=col;c.beginPath();c.arc(X(n-1),Y(lv),4,0,7);c.fill();c.restore()}});
 if(series.every(s=>!s.some(v=>v!=null))){c.textAlign='center';c.fillStyle=css('--mu');c.font='13px Tahoma,system-ui';c.fillText('داده‌ای برای نمایش نیست',L+pw/2,T+ph/2)}
 if(hi!=null){const x=X(hi);c.strokeStyle=css('--g2');c.setLineDash([4,4]);c.beginPath();c.moveTo(x,T);c.lineTo(x,T+ph);c.stroke();c.setLineDash([]);
  series.forEach((s,k)=>{const v=s[hi-(n-s.length)];if(v==null)return;c.fillStyle=css('--bg');c.strokeStyle=colors[k];c.lineWidth=2.5;c.beginPath();c.arc(x,Y(v),5,0,7);c.fill();c.stroke()})}
 return{X,n,L,pw}}

/* ---------- live stats ---------- */
let HIST=[],LAT=[],LAST=0,ST=null,hover=null,geo=null;
async function getJSON(u){const r=await fetch(u,{cache:'no-store'});if(r.status==401){location.href='login';throw 0}return r.json()}
async function post(u,b){const r=await fetch(u,{method:'POST',headers:{'X-Req':'1','Content-Type':'application/json'},body:JSON.stringify(b||{})});if(r.status==401){location.href='login';throw 0}return r.json()}
function drawBw(){geo=area($('cBw'),[HIST.map(x=>x[1]),HIST.map(x=>x[2])],[css('--dl'),css('--ul')],bitsStr,hover)}
function drawLat(){area($('cLat'),[LAT.map(x=>x[1])],[css('--g2')],v=>v.toFixed(v<10?1:0)+' ms',null)}
function redraw(){if(PAGE=='dash'){drawBw();drawLat()}}
const cBw=$('cBw');
function onMove(e){if(!geo||!HIST.length)return;const r=cBw.getBoundingClientRect(),cx=(e.touches?e.touches[0].clientX:e.clientX)-r.left;
 hover=Math.max(0,Math.min(geo.n-1,Math.round((cx-geo.L)/geo.pw*(geo.n-1))));drawBw();const p=HIST[hover-(geo.n-HIST.length)];if(!p)return;const tip=$('tip');
 tip.innerHTML=`<b>${new Date(p[0]*1000).toLocaleTimeString('fa-IR')}</b><br><span style="color:var(--dl)">●</span> دریافت: <span class="num">${bitsStr(p[1])}</span><br><span style="color:var(--ul)">●</span> ارسال: <span class="num">${bitsStr(p[2])}</span>`;
 tip.style.opacity=1;tip.style.left=Math.min(Math.max(geo.X(hover)-tip.offsetWidth/2,0),cBw.clientWidth-tip.offsetWidth)+'px'}
function onLeave(){hover=null;$('tip').style.opacity=0;drawBw()}
cBw.addEventListener('mousemove',onMove);cBw.addEventListener('mouseleave',onLeave);cBw.addEventListener('touchstart',onMove,{passive:true});cBw.addEventListener('touchmove',onMove,{passive:true});cBw.addEventListener('touchend',()=>setTimeout(onLeave,1500));
if(window.ResizeObserver)new ResizeObserver(()=>{redraw();drawDays()}).observe(document.querySelector('.main'));
const EVN={up:['وصل شد','var(--ok)'],down:['قطع شد','var(--bad)'],start:['پایش شروع شد','var(--g2)']};
function evHtml(list){return list.length?list.map(([t,k,n])=>{const e=EVN[k]||[k,'var(--mu)'];return`<li><span class="ev"><i style="background:${e[1]};box-shadow:0 0 8px ${e[1]}"></i>${e[0]}${n?` <span class="chip hl">${esc(n)}</span>`:''}</span><span class="mu small">${ago(t)} · ${tfa(t)}</span></li>`}).join(''):'<li class="empty">رویدادی ثبت نشده</li>'}
function state(d){if(!d.installed)return['idle','تانل نصب نشده','از بخش «تانل» بسازید'];const many=d.n_tot>1;
 if(d.up)return['ok',many?'همه '+d.n_tot+' تانل متصل و پایدارند':'تانل متصل و پایدار است','وصل از '+new Date(Date.now()-d.up_for*1000).toLocaleString('fa-IR')];
 if(many&&d.n_up>0)return['idle',d.n_up+' از '+d.n_tot+' تانل متصل است','تانل‌های قطع: '+d.tunnels.filter(t=>!t.up).map(t=>t.name).join('، ')];
 return['bad',d.active?(many?'همه تانل‌ها قطع‌اند — در حال اتصال مجدد…':'تانل قطع است — در حال اتصال مجدد…'):'سرویس تانل خاموش است','']}
function render(d){
 ST=d;const[cls,title,sub]=state(d);
 $('hdDot').className='dot '+cls;$('hdTxt').textContent=!d.installed?'نصب نشده':cls=='ok'?'متصل':cls=='idle'?'نیمه‌متصل':'قطع';
 $('sfState').textContent=$('hdTxt').textContent;$('sfRole').textContent=d.role=='iran'?'ایران':d.role=='kharej'?'خارج':'—';$('sfVer').textContent=d.version;
 if(PAGE!='dash')return;
 $('orb').className='orb '+cls;$('hTitle').textContent=title;$('hSub').textContent=sub;
 $('hChips').innerHTML=[d.role?[d.role=='iran'?'سرور ایران':'سرور خارج',1]:null,d.mode&&d.installed?[MODEN[d.mode]||d.mode,1]:null,d.n_tot>1?[d.n_tot+' تانل',1]:null,d.n_tot==1&&d.transport?[d.transport.toUpperCase(),0]:null,d.n_tot==1&&d.tport?['Tunnel :'+d.tport,0]:null,d.n_tot==1&&d.peer?['⇄ '+d.peer,0]:null,[d.iface,0]].filter(Boolean).map(([x,g])=>`<span class="chip${g?' hl':''}"><bdi>${esc(x)}</bdi></span>`).join('');
 const lv=LAT.length?LAT[LAT.length-1][1]:null;const pe=$('kPing');pe.textContent=lv==null?'—':lv.toFixed(lv<10?1:0)+' ms';pe.style.color=lv==null?'':lv>150?'var(--warn)':'var(--ok)';
 $('kUp').textContent=d.up?fd(d.up_for):'—';$('kConn').textContent=d.role=='iran'?d.users:Object.values(d.ports).reduce((a,b)=>a+b,0);$('kConnL').textContent=d.role=='kharej'?'اتصال‌های فعال':'کاربران فعال (IP)';
 $('bwTitle').textContent=d.src=='tunnel'?'ترافیک زنده تانل':'ترافیک زنده سرور (کل کارت شبکه)';
 $('dlL').textContent=d.src=='tunnel'?'دریافت تانل':'دریافت سرور';$('ulL').textContent=d.src=='tunnel'?'ارسال تانل':'ارسال سرور';$('kRs').textContent=d.restarts;$('kDown').textContent=fd(d.total_down);
 tween('cpu',d.cpu,v=>$('cpuV').textContent=v.toFixed(0));$('cpuU').textContent='%';arc('cpu',d.cpu/100,d.cpu>60);$('cpuS').innerHTML=`${d.cores} هسته · Load <span class="num">${d.load[0]}</span>`;
 const rp=d.mem_total?d.mem_used/d.mem_total*100:0;tween('ram',rp,v=>$('ramV').textContent=v.toFixed(0));$('ramU').textContent='%';arc('ram',rp/100,rp>60);$('ramS').innerHTML=`<span class="num">${fB(d.mem_used)} / ${fB(d.mem_total)}</span>`;
 const last=HIST[HIST.length-1]||[0,0,0];let pk=[0,0];HIST.forEach(x=>{pk[0]=Math.max(pk[0],x[1]);pk[1]=Math.max(pk[1],x[2])});
 const scale=d.link_mbps>0?d.link_mbps*1e6:Math.max(niceMax(Math.max(...pk)*1.1),10e6);
 [['dl',1,0],['ul',2,1]].forEach(([k,i,j])=>{tween(k,last[i],v=>{const[n,u]=bits(v);$(k+'V').textContent=u=='bps'?n.toFixed(0):nfix(n);$(k+'U').textContent=u});arc(k,last[i]/scale,false);
  $(k+'S').innerHTML=(d.link_mbps>0?'ظرفیت ':'پیک ۲.۵ دقیقه: ')+`<span class="num">${bitsStr(d.link_mbps>0?scale:pk[j])}</span>`});
 $('dEv').innerHTML=evHtml(d.events.slice(0,8));
 $('dTunCard').hidden=d.n_tot<1;if(d.n_tot>=1)$('dTun').innerHTML=d.tunnels.map(t=>{const sp=t.transport=='faketcp';return`<li class="clk" onclick="${sp?`SPSEL='${t.id}';location.hash='#spoof'`:`SEL='${t.id}';location.hash='#tunnel'`}" title="باز کردن مدیریت"><span class="dot ${t.up?'ok':t.active?'idle':'bad'}"></span><span class="nm">${esc(t.name)}</span><span class="chip${sp?' spbadge':''}" dir="ltr">${sp?'SPOOF':'STD'} · ${t.transport.toUpperCase()} :${t.tport}</span><span class="chip hide-sm num">${t.ports.join(',')}</span><span class="mu small num" style="min-width:58px;text-align:left">${t.lat!=null?t.lat+' ms':'—'}</span><span class="mu small" style="min-width:64px;text-align:left"><span class="num">${t.users}</span> کاربر</span></li>`}).join('');
 const lv2=LAT.map(x=>x[1]).filter(v=>v!=null);$('pingAvg').textContent=lv2.length?'avg '+(lv2.reduce((a,b)=>a+b,0)/lv2.length).toFixed(1)+' ms':'';
 if(hover==null)drawBw();drawLat()}
async function tick(){
 try{const d=await getJSON('api/stats?since='+LAST);HIST=HIST.concat(d.hist).slice(-150);LAT=LAT.concat(d.lat).slice(-100);
  if(d.hist.length)LAST=d.hist[d.hist.length-1][0];render(d)}
 catch(e){if(e!==0){$('hdDot').className='dot bad';$('hdTxt').textContent='پنل در دسترس نیست'}}
 setTimeout(tick,PAGE=='dash'?1000:3000)}

/* ---------- traffic ---------- */
let TR=null,dayGeo=null;
async function loadTraffic(){try{TR=await getJSON('api/traffic')}catch(e){return}
 const rows=TR.rows,sum=(f,i)=>rows.reduce((a,r)=>a+r[f][i],0);
 $('tTodayD').textContent=fB(sum('today',1));$('tTodayU').innerHTML='آپلود: <span class="num">'+fB(sum('today',0))+'</span>';
 $('tWeek').textContent=fB(sum('week',0)+sum('week',1));$('tWeekS').innerHTML='↓ <span class="num">'+fB(sum('week',1))+'</span> · ↑ <span class="num">'+fB(sum('week',0))+'</span>';
 $('tTotal').textContent=fB(sum('total',0)+sum('total',1));$('tSince').textContent=TR.since?'از '+new Date(TR.since*1000).toLocaleDateString('fa-IR'):'';
 $('tConns').textContent=TR.users!=null?TR.users:rows.reduce((a,r)=>a+(r.conns||0),0);$('tPorts').textContent=rows.filter(r=>r.active).length+' پورت فعال';
 const tot=Math.max(1,sum('total',0)+sum('total',1));
 $('tRows').innerHTML=rows.length?rows.map(r=>{const t=r.total[0]+r.total[1];return`<tr><td><span class="pbadge${r.active?'':' off'} num"><i></i>${r.port}</span></td><td>${r.tunnel?`<span class="chip hl">${esc(r.tunnel)}</span>`:'<span class="mu">—</span>'}</td><td class="num" title="${r.tcp||0} اتصال TCP">${r.conns||0}</td><td class="num">${fB(r.today[1])}</td><td class="num">${fB(r.today[0])}</td><td class="num">${fB(r.week[0]+r.week[1])}</td><td class="num"><b>${fB(t)}</b></td><td><div class="share"><b style="width:${(t/tot*100).toFixed(1)}%"></b></div></td></tr>`}).join(''):'<tr><td colspan="8" class="empty">هنوز ترافیکی ثبت نشده</td></tr>';
 const kh=TR.role=='kharej';document.body.classList.toggle('trkh',kh);$('thU').textContent=kh?'اتصال‌های فعال':'کاربران (IP)';
 if(kh){$('tRows').innerHTML=rows.length?rows.map(r=>`<tr><td><span class="pbadge num"><i></i>${r.port}</span></td><td>${r.tunnel?`<span class="chip hl">${esc(r.tunnel)}</span>`:'—'}</td><td class="num">${r.conns||0}</td></tr>`).join(''):'<tr><td colspan="3" class="empty">پورتی تعریف نشده</td></tr>'}
 if(TR.role=='kharej'){$('tNote').innerHTML='آمار دقیق مصرف هر پورت روی <b>پنل سرور ایران</b> ثبت می‌شود (همان‌جا که کاربران وصل می‌شوند). اینجا فقط اتصال‌های باز هر پورت دیده می‌شود.'}
 drawDays()}
function drawDays(){if(!TR||PAGE!='traffic')return;const cv=$('cDays'),[c,w,h]=prep(cv),L=70,T=12,B=26,pw=w-L-6,ph=h-T-B,d=TR.days;
 let mx=0;d.forEach(x=>mx=Math.max(mx,x[1]+x[2]));mx=niceMax(mx*1.12||1);grid(c,w,h,L,T,ph,mx,v=>fB(v));
 const bw=pw/d.length,g1=css('--dl'),g2=css('--ul'),mu=css('--mu');dayGeo={L,bw,n:d.length};
 d.forEach((x,i)=>{const bx=L+i*bw+bw*.2,ww=bw*.6,hd=ph*x[2]/mx,hu=ph*x[1]/mx;
  c.save();c.shadowColor=g1;c.shadowBlur=x[2]?10:0;const gr=c.createLinearGradient(0,T+ph-hd,0,T+ph);gr.addColorStop(0,g1);gr.addColorStop(1,g1+'88');c.fillStyle=gr;
  c.beginPath();c.roundRect?c.roundRect(bx,T+ph-hd,ww,hd,[5,5,0,0]):c.rect(bx,T+ph-hd,ww,hd);c.fill();c.restore();
  c.fillStyle=g2;c.beginPath();c.roundRect?c.roundRect(bx,T+ph-hd-hu,ww,hu,[5,5,0,0]):c.rect(bx,T+ph-hd-hu,ww,hu);c.fill();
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
const MH={wss:'WSS (پیشنهادی): WebSocket+TLS با سوکت‌های موازی پرسرعت (بدون محدودیت Yamux)؛ سازگار با اینترنت ایران',stealth:"Stealth Pro+: ضد Active Probing کامل (Double-Nginx + مسیر و هدر مخفی تصادفی + Let's Encrypt TLS 1.3 + سایت پوششی واقعی)",tls:'TLS: TCP+TLS مستقیم با سوکت‌های موازی و کمترین تاخیر؛ با Let\'s Encrypt بسیار سریع و امن',quic:'QUIC: روی UDP با گواهی معتبر؛ مناسب خطوط پرنوسان',kcp:'KCP: روی UDP برای خطوط با پکت‌لاس شدید'};
segBind('wMethod',v=>{$('wMethodH').textContent=MH[v];if(v=='stealth')document.querySelectorAll('#wCert button').forEach(b=>b.classList.toggle('on',b.dataset.v=='le'))});segBind('wMode');segBind('kMode');segBind('wCert',v=>{if(segVal('wMethod')=='stealth'&&v=='self'){toast('در حالت Stealth فقط گواهی معتبر Let\'s Encrypt مجاز است');return false}});
segBind('segMode',v=>{if(CFG&&v!=CFG.mode)act('mode',[v],'حالت سرعت همه تانل‌ها '+MODEN[v]+' شود؟ تانل‌ها حدود ۱ ثانیه قطع و وصل می‌شوند.');return false});
segBind('segMux',v=>{const t=curT();if(t&&(v=='on')!=!!t.mux)act('mux',[v],'مالتی‌پلکسینگ تانل «'+t.name+'» '+(v=='on'?'روشن':'خاموش')+' شود؟ (روی سرور مقابل هم همین تنظیم را بزنید)');return false});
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
  <div class="tm"><span class="chip">${t.transport.toUpperCase()}</span><span class="chip">پورت تانل <span class="num">${t.tport}</span></span><span class="chip">اینباند <span class="num">${t.ports.join(',')}</span></span></div>
  <div class="ts"><span>${t.up?(t.role=='iran'&&t.peers.length>1?t.peers.length+' سرور خارج متصل':'متصل'):t.active?'در حال اتصال…':'خاموش'}</span><span class="num">${t.role=='kharej'&&t.peer?'⇄ '+esc(t.peer):t.peers.length==1?'⇄ '+esc(t.peers[0]):''}</span></div></div>`).join('')+
  `<div class="tun tadd${NEWMODE?' on':''}" onclick="openNew()"><div><div class="plus">+</div>تانل جدید<div class="mh">مثلاً اتصال این سرور به یک سرور خارج دیگر</div></div></div>`;
 const t=curT();if(!t||showNew)return;
 document.querySelectorAll('.ir-only').forEach(e=>e.style.display=t.role=='iran'?'':'none');document.querySelectorAll('.kh-only').forEach(e=>e.style.display=t.role=='kharej'?'':'none');
 document.querySelectorAll('.stealth-only').forEach(e=>e.style.display=(t.role=='iran'&&t.transport=='stealth')?'':'none');
 $('tHead').textContent='تانل «'+t.name+'»';$('tRole').textContent=t.role=='iran'?'سرور ایران':'سرور خارج';
 $('tInfo').innerHTML=`<dt>نام</dt><dd>${esc(t.name)}</dd><dt>وضعیت</dt><dd style="color:${t.up?'var(--ok)':'var(--bad)'}">${t.up?'متصل':t.active?'در حال اتصال':'خاموش'}</dd><dt>روش</dt><dd>${t.transport.toUpperCase()}</dd><dt>پورت تانل</dt><dd class="num">${t.tport}</dd><dt>حالت سرعت</dt><dd>${MODEN[c.mode]||c.mode}</dd><dt>پورت‌های اینباند</dt><dd class="num">${t.ports.join(' , ')||'—'}</dd>${t.sni?`<dt>دامنه / SNI</dt><dd class="num">${esc(t.sni)}</dd>`:''}<dt>گواهی SSL</dt><dd>${t.certmode=='le'?'<span style="color:var(--ok)">Let\'s Encrypt (معتبر)</span>':'خودامضا'}</dd>${t.role=='kharej'&&t.peer?`<dt>سرور ایران</dt><dd class="num">${esc(t.peer)}</dd>`:''}${t.role=='iran'?`<dt>سرورهای خارج متصل</dt><dd class="num">${t.peers.length?t.peers.map(esc).join(' , '):'—'}</dd>`:''}<dt>UDP</dt><dd>${t.udp?'فعال':'غیرفعال'}</dd>`;
 if(document.activeElement!=$('rnIn'))$('rnIn').value=t.name;
 document.querySelectorAll('#segMode button').forEach(b=>b.classList.toggle('on',b.dataset.v==c.mode));
 document.querySelectorAll('#segMux button').forEach(b=>b.classList.toggle('on',b.dataset.v==(t.mux?'on':'off')));

 document.querySelectorAll('#segMethod button').forEach(b=>b.classList.toggle('on',b.dataset.v==t.transport));
 const smBox=$('segMethod').closest('.mbox');if(smBox)smBox.style.display=(t.role=='kharej'&&(t.transport=='tls'||t.transport=='wss'))?'':'none';
 const ps=t.pstatus||{};$('pList').innerHTML=t.ports.length?t.ports.map(p=>`<span class="pchip num${ps[p]?' perr':''}" title="${ps[p]?esc(ps[p]=='port not allowed'?'این پورت روی سرور ایران اضافه نشده':ps[p]):'فعال'}">${p}<button title="حذف" onclick="delPort(${p})">✕</button></span>`).join(''):'<span class="mh">پورتی تعریف نشده</span>';
 if(t.role=='iran'){$('codeBox').value=t.code||'';const lk=t.iplock||[];$('ipLockSt').innerHTML=lk.length?'وضعیت: <b style="color:var(--ok)">قفل‌شده روی '+lk.map(esc).join(' , ')+'</b>':'وضعیت: باز (محافظت با مسیر و هدر مخفی)';if(document.activeElement!=$('ipLockIn'))$('ipLockIn').value=lk.join(',')}if(t.role=='kharej'&&$('rcIp').dataset.t!=t.id){$('rcIp').value=t.peer||'';$('rcIp').dataset.t=t.id}}
function showOut(t,ok){const o=$('mOut');o.hidden=false;o.innerHTML=`<span class="${ok?'lo':'le'}">${esc(t)}</span>`}
async function act(action,args,q,o){if(q&&!await ask(q,o||{}))return false;document.body.classList.add('busy');showOut('در حال اجرا…',true);let ok=false;
 try{const d=await post('api/manage',{action,args,tid:SEL});ok=d.ok;showOut(d.output,d.ok);toast(d.ok?'انجام شد ✅':'انجام نشد ❌')}catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}
 document.body.classList.remove('busy');await loadCfg();return ok}
async function addPort(){const v=$('pIn').value.trim();if(!/^\d{1,5}$/.test(v)){toast('پورت نامعتبر است');return}if(await act('port-add',[v],'پورت '+v+' به تانل «'+curT().name+'» اضافه شود؟'))$('pIn').value=''}
$('pIn').addEventListener('keydown',e=>{if(e.key=='Enter')addPort()});
function delPort(p){act('port-del',[String(p)],'پورت '+p+' از تانل «'+curT().name+'» حذف شود؟ کاربرانی که از این پورت استفاده می‌کنند قطع می‌شوند.',{danger:true,title:'حذف پورت '+p+'؟',ok:'بله، حذف شود'})}
async function renameTun(){const v=$('rnIn').value.trim(),t=curT();if(!v||v.length>24||NAMEBAD.test(v)){toast('نام نامعتبر است (حداکثر ۲۴ حرف، بدون علامت‌های خاص)');return}if(v==t.name)return;await act('rename',[v])}
async function reconnect(){const ip=$('rcIp').value.trim(),code=$('rcCode').value.replace(/\s+/g,'');if(!ip||!code){toast('IP و کد اتصال را وارد کنید');return}if(await act('reconnect',[ip,code],'تانل «'+curT().name+'» با این کد دوباره وصل شود؟'))$('rcCode').value=''}
function copyText(t){const done=()=>toast('کپی شد ✅');if(navigator.clipboard&&window.isSecureContext)navigator.clipboard.writeText(t).then(done,()=>fallback());else fallback();
 function fallback(){const a=document.createElement('textarea');a.value=t;document.body.appendChild(a);a.select();document.execCommand('copy');a.remove();done()}}
function copyCode(){copyText($('codeBox').value)}
function runAudit(){act('audit',[])}
function ipLockAuto(){act('iplock',['auto'],'مسیر تانل فقط روی IP سرورهای خارج فعلی قفل شود؟ (سرور خارج جدید را بعداً می‌توانید دستی اضافه کنید)')}
function ipLockSet(){const v=$('ipLockIn').value.replace(/\s+/g,'');if(!v){toast('حداقل یک IP وارد کنید');return}act('iplock-set',[v],'مسیر تانل فقط برای IPهای واردشده باز باشد؟')}
function ipLockOff(){act('iplock',['off'],'قفل IP برداشته شود؟ (محافظت مسیر و هدر مخفی همچنان فعال می‌ماند)')}
/* ---------- dedicated spoof pro studio (v7.0) ---------- */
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
 $('spOrb').className='orb '+(okAny?'ok':'idle');
 $('spHeroT').textContent=okAny?'استودیو اسپوف فعال و عملیاتی است':'استودیو مدیریت تانل اسپوف';
 $('spHeroChips').innerHTML=[
  ['udp2raw '+(SP.udp2raw?'آماده':'نصب خودکار'),SP.udp2raw?1:0],
  ['NFQUEUE '+(sh.on?'فعال':'خاموش'),sh.on?1:0],
  sh.on?['Decoy: '+sh.sni,0]:null,
  sh.on?['TTL='+sh.ttl+(sh.badsum?' · BadSum':''),0]:null,
  SP.role?[SP.role=='iran'?'نقش سرور: ایران':'نقش سرور: خارج',0]:null
 ].filter(Boolean).map(([x,g])=>`<span class="chip${g?' hl':''}"><bdi>${esc(x)}</bdi></span>`).join('');
 $('spKTun').textContent=actN+' / '+ts.length;
 $('spKSh').textContent=sh.on?sh.mode.toUpperCase():'خاموش';$('spKSh').style.color=sh.on?'var(--ok)':'var(--mu)';
 $('spKIns').textContent=sh.inspected||0;$('spKFake').textContent=sh.fake_sent||0;$('spKFrag').textContent=sh.frag_sent||0;
 $('spBadge').textContent=sh.on?'فعال ('+sh.mode.toUpperCase()+')':'خاموش';$('spBadge').style.color=sh.on?'var(--ok)':'var(--mu)';
 $('spUpChip').textContent=sh.on&&sh.uptime?'مدت فعالیت: '+fd(sh.uptime):'غیرفعال';
 $('spMarkInfo').innerHTML='بسته‌های تزریق‌شده (Mark 0x40000000): <b class="num">'+(sh.mark_pkts||0)+'</b>';
 if(SP.role=='iran'){
  $('spRoleHint').innerHTML='<b>نکته مهم برای سرور ایران:</b> سپر ضد DPI روی <b>بسته‌های خروجی (TLS ClientHello)</b> عمل می‌کند. برای اسپوف کردن هندشیک تانل‌های WSS/TLS/Stealth، بهتر است این سپر را روی <b>سرور خارج</b> فعال کنید. برای ضد DPI دوطرفه بدون نیاز به دامنه، از تب «تانل‌های اسپوف (FakeTCP / ICMP)» استفاده کنید.';
 }else{
  $('spRoleHint').innerHTML='<b>سپر ضد DPI آماده اجرا:</b> فقط روی ۵ بسته اول هر اتصال خروجی TLS/WSS/Stealth عمل می‌کند (۰٪ افت سرعت) و با <code>--queue-bypass</code> حتی هنگام توقف سرویس مانع قطعی تانل می‌شود.';
 }
 if(!SH_DIRTY){
  document.querySelectorAll('#spMode button').forEach(b=>b.classList.toggle('on',b.dataset.v==sh.mode));
  if(document.activeElement!=$('spSni'))$('spSni').value=sh.sni||'www.aparat.com';
  if(document.activeElement!=$('spTtl'))$('spTtl').value=sh.ttl||4;
  if(document.activeElement!=$('spPorts'))$('spPorts').value=sh.ports||'auto';
  $('spBad').checked=!!sh.badsum;
 }
 $('spRuleRows').innerHTML=sh.rules&&sh.rules.length?sh.rules.map(r=>`<tr><td class="num"><b>:${r.port}</b></td><td class="num">${r.pkts}</td><td class="num">${fB(r.bytes)}</td><td><span class="chip">NFQUEUE #200 · Fail-Open</span></td><td><span style="color:var(--ok)">● فعال</span></td></tr>`).join(''):'<tr><td colspan="5" class="empty">قانون فعالی ثبت نشده — برای شروع، یکی از پروفایل‌ها را انتخاب و «فعال‌سازی» بزنید</td></tr>';
 if(!ts.some(t=>t.id==SPSEL))SPSEL=ts.length?ts[0].id:null;
 renderSpoofTuns();
 if(PAGE=='spoof'){if(SPTAB=='shield')loadSpLogs('dpi');if(SPTAB=='tuns'&&curSp())loadSpTunLog()}}

function renderSpoofTuns(){if(!SP)return;const ts=SP.tunnels;
 $('spTunGrid').innerHTML=ts.map(t=>`<div class="tun${t.id==SPSEL&&!SPNEW?' on':''}" onclick="selSp('${t.id}')"><div class="th"><span class="dot ${t.up&&t.raw_active?'ok':t.active?'idle':'bad'}"></span><span class="tn">${esc(t.name)}</span><span class="chip hl">${t.role=='iran'?'ایران':'خارج'}</span></div>
  <div class="tm"><span class="chip spbadge">${esc(t.rawmode.toUpperCase())}</span><span class="chip">${esc(t.rawcipher.toUpperCase())} / ${esc(t.rawauth.toUpperCase())}</span><span class="chip num">:${t.tport}</span></div>
  <div class="ts"><span>FRP: ${t.active?'فعال':'خاموش'} · Raw: ${t.raw_active?'فعال':'خاموش'}</span><span class="num">${t.lat!=null?t.lat+' ms':'—'} · ${t.users||0} کاربر</span></div></div>`).join('')+
  `<div class="tun tadd${SPNEW?' on':''}" onclick="openSpNew()"><div><div class="plus">+</div>ساخت تانل اسپوف جدید<div class="mh">FakeTCP · ICMP · UDP Raw</div></div></div>`;
 $('spNew').hidden=!SPNEW;const t=curSp();$('spHave').hidden=SPNEW||!t;
 if(!t||SPNEW)return;
 $('spTHead').textContent='تانل اسپوف «'+t.name+'»';$('spTRole').textContent=t.role=='iran'?'سرور ایران':'سرور خارج';
 $('spLedFrp').className='hled'+(t.active?' ok':'');$('spLedRaw').className='hled'+(t.raw_active?' ok':'');
 $('spTInfo').innerHTML=`<dt>نام</dt><dd>${esc(t.name)}</dd><dt>وضعیت اتصال</dt><dd style="color:${t.up&&t.raw_active?'var(--ok)':'var(--bad)'}">${t.up&&t.raw_active?'متصل و پایدار':t.active?'در حال اتصال…':'خاموش'}</dd><dt>موتور Raw</dt><dd><span class="chip spbadge">${esc(t.rawmode.toUpperCase())}</span> · ${esc(t.rawcipher.toUpperCase())} · ${esc(t.rawauth.toUpperCase())}</dd><dt>پورت تانل</dt><dd class="num">${t.tport}</dd><dt>پورت‌های سرویس</dt><dd class="num">${t.ports.join(' , ')||'—'}</dd><dt>پینگ / کاربران</dt><dd class="num">${t.lat!=null?t.lat+' ms':'—'} · ${t.users||0} کاربر</dd>${t.role=='kharej'&&t.peer?`<dt>سرور ایران</dt><dd class="num">${esc(t.peer)}</dd>`:''}${t.role=='iran'?`<dt>سرورهای خارج متصل</dt><dd class="num">${t.peers.length?t.peers.map(esc).join(' , '):'—'}</dd>`:''}<dt>UDP اینباند</dt><dd>${t.udp?'فعال':'غیرفعال'}</dd>`;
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
 if(t.role=='iran'){$('spCodeBox').value=t.code||'';const lk=t.iplock||[];$('spLockSt').innerHTML=lk.length?'وضعیت: <b style="color:var(--ok)">قفل کرنل فعال روی '+lk.map(esc).join(' , ')+'</b>':'وضعیت: باز (محافظت با امضای رمزنگاری)';if(document.activeElement!=$('spLockIn'))$('spLockIn').value=lk.join(',')}
 if(t.role=='kharej'&&$('spRcIp').dataset.t!=t.id){$('spRcIp').value=t.peer||'';$('spRcIp').dataset.t=t.id}}

function openSpNew(){SPNEW=true;renderSpoofTuns();$('spNew').scrollIntoView({behavior:'smooth',block:'start'})}
function closeSpNew(){SPNEW=false;renderSpoofTuns()}
function selSp(id){SPSEL=id;SPNEW=false;SP_DIRTY=false;$('spMOut').hidden=true;renderSpoofTuns();loadSpTunLog();$('spHave').scrollIntoView({behavior:'smooth',block:'start'})}
function pickSpRole(r){document.querySelectorAll('[data-sr]').forEach(c=>c.classList.toggle('on',c.dataset.sr==r));$('spFIran').hidden=r!='iran';$('spFKharej').hidden=r!='kharej';(r=='iran'?$('spFIran'):$('spFKharej')).scrollIntoView({behavior:'smooth',block:'start'})}
function spPreset(id,m,sni,ttl,bad){SH_DIRTY=true;document.querySelectorAll('#spPresets .pcard').forEach(c=>c.classList.toggle('on',c.dataset.pr==id));
 document.querySelectorAll('#spMode button').forEach(b=>b.classList.toggle('on',b.dataset.v==m));$('spSni').value=sni;$('spTtl').value=ttl;$('spBad').checked=bad;toast('پروفایل انتخاب شد — روی «فعال‌سازی / ذخیره» بزنید')}

async function spAct(action,args,q,o){if(q&&!await ask(q,o||{}))return false;document.body.classList.add('busy');const out=$('spMOut');out.hidden=false;out.innerHTML='<span class="lo">در حال اجرا…</span>';let ok=false;
 try{const d=await post('api/manage',{action,args,tid:SPSEL});ok=d.ok;out.innerHTML=`<span class="${d.ok?'lo':'le'}">${esc(d.output)}</span>`;toast(d.ok?'انجام شد ✅':'انجام نشد ❌')}catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}
 document.body.classList.remove('busy');await loadSpoof();await loadCfg();return ok}
async function spRename(){const v=$('spRnIn').value.trim(),t=curSp();if(!v||v.length>24||NAMEBAD.test(v)){toast('نام نامعتبر است');return}if(v==t.name)return;await spAct('rename',[v])}
async function spEditRaw(){const rm=segVal('seRaw')||'faketcp',cp=segVal('seCiph')||'none',au=segVal('seAuth')||'crc32';
 if(await spAct('spoof-edit',[rm,cp,au],'موتور Raw به '+rm.toUpperCase()+' / '+cp.toUpperCase()+' / '+au.toUpperCase()+' تغییر یابد؟ پس از تغییر، کد جدید را روی سرور خارج وارد کنید.'))SP_DIRTY=false}
async function spRekey(){if(await spAct('spoof-rekey',[],'کلید امنیتی جدید ساخته شود؟ سرور خارج تا وارد کردن کد جدید موقتاً قطع می‌شود.',{danger:true,title:'چرخش کلید امنیتی؟',ok:'بله، کلید جدید بساز'}))SP_DIRTY=false}
async function spAddPort(){const v=$('spPIn').value.trim();if(!/^\d{1,5}$/.test(v)){toast('پورت نامعتبر است');return}if(await spAct('port-add',[v],'پورت '+v+' به تانل اسپوف اضافه شود؟'))$('spPIn').value=''}
$('spPIn').addEventListener('keydown',e=>{if(e.key=='Enter')spAddPort()});
function spDelPort(p){spAct('port-del',[String(p)],'پورت '+p+' حذف شود؟',{danger:true,title:'حذف پورت '+p+'؟',ok:'بله، حذف شود'})}
async function spReconnect(){const ip=$('spRcIp').value.trim(),code=$('spRcCode').value.replace(/\s+/g,'');if(!ip||!code){toast('IP و کد اتصال را وارد کنید');return}if(await spAct('reconnect',[ip,code],'تانل اسپوف با کد جدید دوباره وصل شود؟'))$('spRcCode').value=''}
function spLockAuto(){spAct('iplock',['auto'],'پورت تانل اسپوف در لایه کرنل (raw PREROUTING) فقط برای IP سرور خارج متصل باز بماند و هر اتک یا پروب دیگر مسدود شود؟')}
function spLockSet(){const v=$('spLockIn').value.replace(/\s+/g,'');if(!v){toast('حداقل یک IP سرور خارج وارد کنید');return}spAct('iplock-set',[v],'پورت تانل اسپوف فقط برای IPهای واردشده باز باشد؟')}
function spLockOff(){spAct('iplock',['off'],'قفل کرنل IP برداشته شود؟')}
async function spRemove(){const t=curSp();if(!t)return;if(!await ask('تانل اسپوف «'+t.name+'» و سرویس udp2raw آن حذف شود؟',{danger:true,title:'حذف تانل اسپوف؟',icon:ICD,ok:'بله، حذف شود'}))return;if(await spAct('remove-tunnel',[])){SPSEL=null;await loadSpoof()}}

async function applySpoof(st){const m=segVal('spMode')||'combo',sni=$('spSni').value.trim()||'www.aparat.com',ttl=String(Math.max(1,Math.min(15,parseInt($('spTtl').value)||4))),bad=$('spBad').checked?'1':'0',pts=$('spPorts').value.replace(/\s+/g,'')||'auto';
 if(!await ask(st=='on'?'سپر DPI Spoof با حالت '+m.toUpperCase()+' و دامنه '+sni+' روی پورت‌های '+pts+' فعال شود؟':'سپر DPI Spoof غیرفعال شود؟'))return;
 document.body.classList.add('busy');try{const d=await post('api/manage',{action:'spoof',args:[st,m,sni,ttl,bad,pts],tid:''});const o=$('spShieldOut');o.hidden=false;o.innerHTML=`<span class="${d.ok?'lo':'le'}">${esc(d.output)}</span>`;toast(d.ok?'انجام شد ✅':'انجام نشد ❌')}catch(e){}
 SH_DIRTY=false;document.body.classList.remove('busy');loadSpoof()}
async function runSpoofTest(){document.body.classList.add('busy');const o=$('spDiagOut');o.innerHTML='<span class="lo">در حال اجرای عیب‌یابی ۵ مرحله‌ای…</span>';
 try{const d=await post('api/manage',{action:'spoof-test',args:[],tid:''});o.innerHTML=colorLog(d.output||'');toast(d.ok?'عیب‌یابی انجام شد ✅':'خطا در تست')}catch(e){}
 document.body.classList.remove('busy');loadSpoof()}
async function runSpoofProbe(){document.body.classList.add('busy');const o=$('spDiagOut');o.innerHTML='<span class="lo">در حال ارسال بسته آزمایشی TLS و بررسی تزریق NFQUEUE…</span>';
 try{const d=await post('api/manage',{action:'spoof-probe',args:[],tid:''});o.innerHTML=colorLog(d.output||'');toast(d.ok?'تزریق پکت تأیید شد ✅':'نتیجه را در کنسول ببینید')}catch(e){}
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
 if(key&&!/^[A-Za-z0-9_-]{6,32}$/.test(key)){toast('کلید اختصاصی باید ۶ تا ۳۲ حرف انگلیسی/عدد باشد');return}
 startJob('setup-spoof-iran',[rm,tp,pts,$('swUdp').checked?'y':'n',md,nm,cp,au,key],'تانل اسپوف «'+nm+'» با حالت '+rm.toUpperCase()+' ('+cp+'/'+au+') روی پورت '+tp+' ساخته شود؟','new')}
function setupSpoofKharej(){const ip=$('skIp').value.trim(),code=$('skCode').value.replace(/\s+/g,''),nm=$('skName').value.trim();
 if(!ip||code.length<20){toast('IP سرور ایران و کد اسپوف را وارد کنید');return}
 if(nm.length>24||NAMEBAD.test(nm)){toast('نام نامعتبر است');return}
 startJob('setup-kharej',[ip,code,segVal('skMode')||'advanced',nm],'این سرور خارج به تانل اسپوف ایران وصل شود؟','new')}
function spJobClose(){JOBCLOSED=JOBLAST;$('spJobCard').hidden=true;$('jobCard').hidden=true;if(!SPNEW){$('swName').value='';$('swPorts').value='';$('skCode').value='';$('skName').value=''}}
async function removeTunnel(){const t=curT();if(!t)return;
 if(!await ask('تانل «'+t.name+'» (پورت '+t.tport+'، اینباند '+t.ports.join(',')+') از این سرور حذف می‌شود و کاربرانش قطع می‌شوند. این کار قابل بازگشت نیست.',{danger:true,title:'حذف تانل «'+t.name+'»؟',icon:ICD,ok:'بله، حذف شود'}))return;
 if(await act('remove-tunnel',[])){SEL=null;await loadCfg()}}
/* jobs */
let JOBT=null,JOBCODE='',JOBCLOSED=0,JOBLAST=0;
let PREVIDS=null;async function startJob(action,args,q,tid){if(q&&!await ask(q))return;PREVIDS=CFG?CFG.tunnels.map(t=>t.id):[];try{const d=await post('api/job',{action,args,tid});if(!d.ok){toast(d.output);return}const jc=$(PAGE=='smart'?'smJobCard':PAGE=='spoof'?'spJobCard':'jobCard');jc.hidden=false;jc.scrollIntoView({behavior:'smooth'});pollJob()}catch(e){}}
function setupIran(){const mth=segVal('wMethod'),cm=mth=='stealth'?'le':segVal('wCert'),ports=$('wPorts').value.replace(/\s+/g,''),tp=$('wTport').value.trim(),sni=$('wSni').value.trim(),decoy=$('wDecoy').value.trim(),nm=$('wName').value.trim();
 if(!nm||nm.length>24||NAMEBAD.test(nm)){toast('یک نام برای تانل بنویسید (حداکثر ۲۴ حرف، بدون علامت‌های خاص)');$('wName').focus();return}
 if(CFG&&CFG.tunnels.some(t=>t.name==nm)){toast('تانلی با این نام وجود دارد');return}
 if(!sni||sni.length<3){toast(cm=='le'?'دامنه متصل به IP سرور ایران را وارد کنید':'دامنه SNI را وارد کنید');$('wSni').focus();return}
 if(!/^\d{1,5}(,\d{1,5})*$/.test(ports)){toast('پورت‌های سرویس را درست وارد کنید');return}if(!/^\d{1,5}$/.test(tp)){toast('پورت تانل نامعتبر است');return}
 startJob('setup-iran',[mth,tp,sni,ports,$('wUdp').checked?'y':'n',segVal('wMode'),nm,cm,decoy],'تانل «'+nm+'» با روش '+mth.toUpperCase()+' ('+(cm=='le'?"Let's Encrypt":'Self-Signed')+') روی پورت '+tp+' ساخته شود؟','new')}
function setupKharej(){const ip=$('kIp').value.trim(),code=$('kCode').value.replace(/\s+/g,''),nm=$('kName').value.trim();if(!ip||code.length<20){toast('IP و کد اتصال را وارد کنید');return}
 if(nm.length>24||NAMEBAD.test(nm)){toast('نام نامعتبر است');return}
 startJob('setup-kharej',[ip,code,segVal('kMode'),nm],'این سرور با کد اتصال به سرور ایران وصل شود؟','new')}
function runUpdate(){startJob('update',[],'اسکریپت و پنل آپدیت شود؟ تانل‌ها قطع نمی‌شوند.');location.hash='#tunnel'}
function colorLog(t){return esc(t).split('\n').map(l=>/ERROR|\[E\]|failed|error/i.test(l)?`<span class="le">${l}</span>`:/WARN|Warning|\[W\]/.test(l)?`<span class="lw">${l}</span>`:/OK:|success|connected|ready|established/i.test(l)?`<span class="lo">${l}</span>`:l).join('\n')}
async function pollJob(){clearTimeout(JOBT);let j;try{j=await getJSON('api/job')}catch(e){return}
 if(!j.action){return}JOBLAST=j.start||0;
 if(!j.running&&(JOBCLOSED==j.start||Date.now()/1000-j.start>600))return;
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
   if(SM_PENDING_SHIELD&&okk){const sh=SM_PENDING_SHIELD;SM_PENDING_SHIELD=null;post('api/manage',{action:'spoof',args:['on',sh.mode,sh.sni,String(sh.ttl),sh.badsum?'1':'0','auto'],tid:''}).then(r=>{toast(r.ok?'سپر DPI Spoof نیز خودکار فعال شد 🛡':'سپر DPI فعال نشد')})}}
   if(PAGE=='spoof')loadSpoof()});
  if(j.action=='update'&&okk)setTimeout(()=>location.reload(),4000)}}
function copyJobCode(){copyText(JOBCODE)}
function jobClose(){JOBCLOSED=JOBLAST;$('jobCard').hidden=true;$('spJobCard').hidden=true;if(!NEWMODE){$('wName').value='';$('wPorts').value='';$('kCode').value='';$('kName').value=''}}

/* ---------- logs ---------- */
let LOGTXT='',LOGT=null,LT='tun';
function logTab(t){LT=t;document.querySelectorAll('#logTabs button').forEach(b=>b.classList.toggle('on',b.dataset.t==t));$('lgTun').hidden=t!='tun';$('lgEv').hidden=t!='ev';$('lgAu').hidden=t!='au';loadLogs()}
document.querySelectorAll('#logTabs button').forEach(b=>b.onclick=()=>logTab(b.dataset.t));
segBind('lvl',()=>{setTimeout(showLogs,0)});$('lgQ').addEventListener('input',showLogs);$('lgN').onchange=loadLogs;
const AUN={'login':'ورود به پنل','logout':'خروج','restart':'ری‌استارت تانل','stop':'توقف تانل','start':'شروع تانل','mode':'تغییر حالت سرعت','port-add':'افزودن پورت','port-del':'حذف پورت','method':'تغییر روش','reconnect':'اتصال مجدد','remove-tunnel':'حذف تانل','password change':'تغییر رمز','traffic reset':'صفر کردن آمار','setup-iran (start)':'ساخت تانل ایران','setup-kharej (start)':'اتصال سرور خارج','rename':'تغییر نام تانل','update (start)':'آپدیت','fakespeed':'تنظیم نمایش سرعت','audit':'تست امنیت ضد پروب','iplock':'قفل IP ضد پروب','iplock-set':'تنظیم قفل IP','mux':'تغییر TCP Mux','spoof':'تنظیم سپر DPI Spoof','spoof-test':'تست سلامت اسپوف','setup-spoof-iran (start)':'ساخت تانل اسپوف ایران','spoof-probe':'تست زنده تزریق پکت','spoof-edit':'ویرایش موتور Raw اسپوف','spoof-rekey':'چرخش کلید امنیتی اسپوف','smart-analyze':'آنالیز تانل هوشمند','smart-ssh-test':'تست SSH سرور مقابل','smart-deploy (start)':'تانل خودکار دوطرفه (SSH)'};
async function loadLogs(){clearTimeout(LOGT);if(PAGE!='logs')return;
 try{if(LT=='tun'){const d=await getJSON('api/logs?n='+$('lgN').value+'&t='+encodeURIComponent($('lgT').value||''));LOGTXT=d.logs||'';showLogs()}
  else if(LT=='ev'){$('evList').innerHTML=evHtml(await getJSON('api/events'))}
  else{const a=await getJSON('api/audit');$('auRows').innerHTML=a.length?a.map(([t,ip,ac,ok,dt])=>{const k=ac.split(' ')[0],nm=AUN[ac]||AUN[k]||ac;return`<tr><td class="small">${tfa(t)}</td><td><b>${esc(nm)}</b> <span class="mu num small">${esc(ac.slice(k.length))}</span></td><td>${ok?'<span style="color:var(--ok)">موفق</span>':'<span style="color:var(--bad)">ناموفق</span>'}</td><td class="num small">${esc(ip)}</td><td class="mu small num" style="max-width:280px;overflow:hidden;text-overflow:ellipsis">${esc(dt)}</td></tr>`}).join(''):'<tr><td colspan="5" class="empty">فعالیتی ثبت نشده</td></tr>'}}catch(e){}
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




/* ---------- dual-server zero-touch SSH auto-deploy (v9.0) ---------- */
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
 wss:'تانل WSS (WebSocket + TLS) با سوکت‌های موازی پرسرعت (بدون محدودیت Yamux) + سپر ضد DPI روی خارج',
 stealth:'تانل Stealth Pro+ (Double-Nginx TLS 1.3 + Let\'s Encrypt) — نیازمند دامنه متصل به IP ایران',
 tls:'تانل TLS مستقیم با سوکت‌های موازی و کمترین پینگ + سپر ضد DPI روی خارج'
};
segBind('adRole',v=>{syncAdRole(v)});
segBind('adMethod',v=>{$('adMethodH').textContent=ADMH[v]||''});
function syncAdRole(r){
 const isIr=r!='kharej';
 $('adRoleH').textContent=isIr?'اتصال SSH به سرور خارج و پیکربندی هم‌زمان هر دو سرور':'اتصال SSH به سرور ایران و پیکربندی هم‌زمان هر دو سرور';
 $('adSshPortL').textContent='پورت SSH';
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
 const btn=$('adTestBtn');btn.disabled=true;btn.textContent='⏳…';
 $('adTestOut').textContent='در حال تست اتصال SSH به '+rip+':'+sp+'…';
 try{
  const d=await post('api/smart/ssh-test',{remote_ip:rip,ssh_port:sp,ssh_user:su,ssh_pass:pw});
  $('adTestOut').innerHTML=`<span style="color:${d.ok?'var(--ok)':'var(--bad)'}">${esc(d.output)}</span>`;
  $('adSshBadge').textContent=d.ok?'SSH متصل ✅':'خطای SSH ❌';
  $('adSshBadge').style.color=d.ok?'var(--ok)':'var(--bad)';
  toast(d.ok?'اتصال SSH برقرار شد ✅':'اتصال SSH ناموفق ❌');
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
 if(!/^\d{1,5}(,\d{1,5})*$/.test(pts)){toast('پورت‌های سرویس (مثل 2022,2053) را درست وارد کنید');$('adPorts').focus();return}
 if(m=='stealth'&&!dom){toast('برای Stealth Pro+ باید دامنه متصل به IP ایران را وارد کنید');$('adDom').focus();return}
 if(nm&&(nm.length>24||NAMEBAD.test(nm))){toast('نام تانل نامعتبر است');return}
 const q='تانل خودکار دوطرفه بین ایران ('+ir+') و خارج ('+kh+') با روش '+m.toUpperCase()+' روی پورت‌های '+pts+' اجرا شود؟\n(رمز SSH شما هیچ‌جا ذخیره نمی‌شود)';
 if(!await ask(q,{title:'تأیید نصب خودکار هر دو سرور',ok:'🚀 بله، شروع کن'}))return;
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
 toast('تنظیمات برنده به نصب دوطرفه منتقل شد — رمز SSH را بزنید و شروع کنید 🚀');
}

/* ---------- smart tunnel advisor (v8.5) ---------- */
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
  ['پورت آزاد پیشنهادی: :'+h.best_port,1]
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
 const btn=$('smRunBtn');btn.disabled=true;btn.textContent='⏳ در حال آنالیز زنده مسیر و سرور…';
 $('smOrb').className='orb idle';
 try{
  const d=await post('api/smart/analyze',{role:rl,iran_ip:ir,kharej_ip:kh,category:cat,domain:dom});
  if(!d.ok){toast(d.output||'خطا در آنالیز');btn.disabled=false;btn.textContent='🧠 آنالیز مسیر';return}
  SM_DATA=d;SM_PICK=d.best;
  renderSmartResult();
  $('smRes').hidden=false;$('smRes').scrollIntoView({behavior:'smooth',block:'start'});
  toast('آنالیز هوشمند کامل شد ✅');
 }catch(e){if(e!==0)toast('خطا در ارتباط با پنل')}
 btn.disabled=false;btn.textContent='🧠 آنالیز مسیر';
}
function renderSmartResult(){
 const d=SM_DATA;if(!d)return;
 const p=d.ping,tc=d.tcp,b=SM_PICK||d.best;
 $('smOrb').className='orb '+(d.route_grade=='blocked'?'bad':d.route_grade=='poor'?'idle':'ok');
 $('smHeroT').textContent='پیشنهاد سیستم: '+b.title;
 const rttV=p.avg!=null?p.avg:tc.best_rtt;
 $('smKRtt').textContent=rttV!=null?rttV+' ms':'—';
 $('smKLoss').textContent=p.loss+'%';$('smKLoss').style.color=p.loss>=5?'var(--bad)':p.loss>0?'var(--warn)':'var(--ok)';
 $('smKJit').textContent=p.jitter!=null?p.jitter+' ms':'—';
 $('smKTcp').textContent=tc.reachable?'باز ✅':'بدون پاسخ ⚠️';$('smKTcp').style.color=tc.reachable?'var(--ok)':'var(--warn)';
 $('smKPort').textContent=':'+b.tport;
 $('smWinScore').textContent=b.score+' / 100';
 $('smWinScore').className='smscore num '+(b.score>=80?'hi':b.score<50?'lo':'');
 $('smWinTitle').textContent=b.title;
 $('smWinWhy').textContent=b.why;
 $('smWinTags').innerHTML=(b.tags||[]).map(x=>`<span class="chip hl">${esc(x)}</span>`).join('');
 $('smRouteNote').innerHTML='<b>وضعیت مسیر:</b> '+esc(d.route_text);
 $('smWarns').innerHTML=(d.warnings||[]).map(w=>`<div class="smwarn">⚠️ ${esc(w)}</div>`).join('');
 $('smRows').innerHTML=d.candidates.map(c=>{const cls=c.score>=80?'hi':c.score<50?'lo':'';return`<div class="sm-ritem${c.id==b.id?' on':''}" onclick="pickSmartCand('${c.id}')"><div class="sm-rinfo"><div class="sm-rtitle"><span>${esc(c.title)}</span>${c.ready?'':'<span class="chip" style="color:var(--warn);font-size:10.5px">نیازمند دامنه/پینگ</span>'}</div><div class="sm-rwhy">${esc(c.why)}</div><div class="sm-rbar ${cls}"><i style="width:${c.score}%"></i></div></div><span class="smscore num ${cls}">${c.score}</span></div>`}).join('');
 $('smSelChip').textContent=b.title+' ('+b.score+'/100)';
 $('smName').value=d.suggested_name||('smart-'+b.id);
 $('smTport').value=b.tport||443;
 $('smModeHint').textContent='حالت سرعت پیشنهادی سیستم: '+(MODEN[b.mode]||b.mode)+(b.kind=='spoof'?' · '+b.rawcipher.toUpperCase()+'/'+b.rawauth.toUpperCase():'');
 const isIr=d.role=='iran';
 $('smDeployIran').hidden=!isIr;$('smDeployKharej').hidden=isIr;
 if(d.dpi_shield_rec){
  $('smAutoShield').checked=!!d.dpi_shield_rec.recommended;
  $('smShieldHint').textContent=d.dpi_shield_rec.recommended?('پروفایل پیشنهادی: '+d.dpi_shield_rec.mode.toUpperCase()+' · '+d.dpi_shield_rec.sni+' · TTL='+d.dpi_shield_rec.ttl+' · BadSum'):'برای تانل FakeTCP نیازی به سپر NFQUEUE نیست (خاموش پیشنهادی).';
 }
 $('smDeploySummary').textContent=isIr?('ساخت خودکار «'+b.title+'» روی پورت '+b.tport+' با حالت سرعت '+b.mode.toUpperCase()):('اتصال این سرور خارج به '+d.iran_ip+' با حالت سرعت '+b.mode.toUpperCase());
}
function pickSmartCand(id){
 if(!SM_DATA)return;
 const c=SM_DATA.candidates.find(x=>x.id==id);if(!c)return;
 SM_PICK=c;renderSmartResult();toast('روش «'+c.title+'» انتخاب شد');
}
function deploySmart(){
 if(!SM_DATA||!SM_PICK){toast('ابتدا آنالیز هوشمند را اجرا کنید');return}
 const d=SM_DATA,b=SM_PICK;
 if(d.role=='iran'){
  const nm=$('smName').value.trim(),tp=$('smTport').value.trim(),pts=$('smPorts').value.replace(/\s+/g,''),udp=$('smUdp').checked?'y':'n';
  if(!nm||nm.length>24||NAMEBAD.test(nm)){toast('نام تانل را درست وارد کنید');$('smName').focus();return}
  if(CFG&&CFG.tunnels.some(t=>t.name==nm)){toast('تانلی با این نام وجود دارد؛ نام دیگری بزنید');$('smName').focus();return}
  if(!/^\d{1,5}$/.test(tp)){toast('پورت تانل نامعتبر است');return}
  if(!/^\d{1,5}(,\d{1,5})*$/.test(pts)){toast('پورت‌های سرویس (مثل 2022,2053) را وارد کنید');$('smPorts').focus();return}
  if(b.needs_domain&&!b.ready){toast('برای Stealth Pro+ ابتدا دامنه متصل به IP سرور ایران را در مرحله ۱ وارد کنید یا روش دیگری را از جدول انتخاب کنید');return}
  SM_PENDING_SHIELD=null;
  if(b.kind=='spoof'){
   startJob('setup-spoof-iran',[b.rawmode,tp,pts,udp,b.mode,nm,b.rawcipher,b.rawauth,''],'تأیید ساخت هوشمند تانل اسپوف «'+nm+'» ('+b.rawmode.toUpperCase()+' · '+b.rawcipher.toUpperCase()+') روی پورت '+tp+'؟','new');
  }else{
   const sni=b.sni||'www.speedtest.net',cm=b.certmode||'self';
   startJob('setup-iran',[b.transport,tp,sni,pts,udp,b.mode,nm,cm,''],'تأیید ساخت هوشمند تانل «'+nm+'» ('+b.transport.toUpperCase()+') روی پورت '+tp+'؟','new');
  }
 }else{
  const ip=d.iran_ip,code=$('smKhCode').value.replace(/\s+/g,''),nm=$('smKhName').value.trim();
  if(!ip||code.length<20){toast('کد اتصال دریافتی از سرور ایران را وارد کنید');$('smKhCode').focus();return}
  if(nm.length>24||NAMEBAD.test(nm)){toast('نام نامعتبر است');return}
  SM_PENDING_SHIELD=$('smAutoShield').checked&&d.dpi_shield_rec?d.dpi_shield_rec:null;
  startJob('setup-kharej',[ip,code,b.mode,nm],'تأیید اتصال هوشمند این سرور خارج به سرور ایران ('+ip+')؟','new');
 }
}
function smJobClose(){JOBCLOSED=JOBLAST;$('smJobCard').hidden=true;$('jobCard').hidden=true;$('spJobCard').hidden=true}
function smOpenCreated(){
 if(SM_CREATED&&SM_CREATED.transport=='faketcp'){SPSEL=SM_CREATED.id;location.hash='#spoof'}
 else if(SM_CREATED){SEL=SM_CREATED.id;location.hash='#tunnel'}
 else location.hash='#tunnel';
}

/* ---------- expandable field guides (downward arrow) ---------- */
const HLP={
 swName:'<p><b>چیکار می‌کنه:</b> یک اسم دلخواه برای شناسایی این تانل اسپوف در داشبورد، لاگ‌ها و آمار مصرف.</p><p><b>چی وارد کنید:</b> هر نام ساده انگلیسی یا فارسی تا ۲۴ حرف (مثل <code>spoof-de1</code> یا <code>آلمان-اسپوف</code>) بدون علامت‌های خاص مثل <code>$</code> یا <code>/</code>.</p>',
 swRaw:'<p><b>چیکار می‌کنه:</b> تعیین می‌کند بسته‌های تانل در لایه شبکه به چه شکلی جعل (Spoof) شوند تا از فایروال و محدودیت UDP عبور کنند.</p><p><b>تفاوت گزینه‌ها:</b> <code>FakeTCP</code> ترافیک را با هدر و هندشیک جعلی TCP می‌فرستد (پایدارترین و سریع‌ترین)؛ <code>ICMP</code> بسته‌ها را داخل پکت پینگ مخفی می‌کند (برای زمانی که TCP هم شدیداً تراتل است)؛ <code>UDP Raw</code> برای خطوط آزاد UDP است.</p><p><b>پیشنهاد:</b> <code>FakeTCP</code>.</p>',
 swCiph:'<p><b>چیکار می‌کنه:</b> الگوریتم رمزنگاری بسته‌های بین سرور ایران و خارج در موتور <code>udp2raw</code>.</p><p><b>تفاوت گزینه‌ها:</b> <code>AES-128</code> امنیت کامل و سرعت عالی دارد؛ <code>XOR</code> مصرف CPU را به حداقل می‌رساند (مناسب سرورهای ۱ هسته‌ای)؛ <code>بدون رمز</code> فقط وقتی استفاده کنید که ترافیک داخلش (مثل Xray TLS) خودش رمزنگاری شده باشد.</p><p><b>پیشنهاد:</b> <code>AES-128</code>.</p>',
 swAuth:'<p><b>چیکار می‌کنه:</b> امضای امنیتی هر بسته برای جلوگیری از شناسایی توسط اسکنرهای فعال (Active Probing)؛ پکت‌های ناشناس بدون پاسخ دور انداخته می‌شوند.</p><p><b>پیشنهاد:</b> <code>MD5</code> بهترین تعادل بین سرعت و امنیت را دارد (یا <code>HMAC-SHA1</code> برای سخت‌گیری بیشتر).</p>',
 swTport:'<p><b>چیکار می‌کنه:</b> پورت ارتباطی بین سرور ایران و سرور خارج (کاربران به این پورت وصل <b>نمی‌شوند</b>).</p><p><b>چی وارد کنید:</b> یک پورت آزاد روی سرور ایران که برنامه دیگری (مثل Nginx یا Xray) آن را اشغال نکرده باشد. برای طبیعی بودن ترافیک FakeTCP، پورت‌های <code>443</code>، <code>8443</code> یا <code>2053</code> عالی هستند.</p><p><b>نکته:</b> مطمئن شوید این پورت در فایروال سرور ایران باز است.</p>',
 swPorts:'<p><b>چیکار می‌کنه:</b> پورت‌هایی که کاربران به IP سرور ایران وصل می‌شوند و ترافیکشان به همان پورت روی سرور خارج منتقل می‌شود.</p><p><b>از کجا بیارید:</b> وارد پنل <code>3x-ui / x-ui</code> روی <b>سرور خارج</b> شوید، به بخش <code>Inbounds</code> بروید و شماره ستون <code>Port</code> را دقیقاً اینجا بنویسید. اگر چند پورت دارید با کاما جدا کنید (مثل <code>2022,8443,2096</code>).</p>',
 swKey:'<p><b>چیکار می‌کنه:</b> رمز مشترک بین موتور <code>udp2raw</code> سرور ایران و خارج برای رمزنگاری و احراز هویت بسته‌ها.</p><p><b>چی وارد کنید:</b> بهتر است <b>خالی بگذارید</b> تا سیستم به‌صورت خودکار یک کلید تصادفی ۲۴ کاراکتری امن بسازد و داخل کد اتصال قرار دهد (در صورت نیاز می‌توانید کلید دلخواه ۶ تا ۳۲ حرفی بنویسید).</p>',
 swMode:'<p><b>چیکار می‌کنه:</b> تنظیمات کرنل لینوکس (BBR، بافرهای شبکه، اندازه استخر اتصال و صف کارت شبکه) را متناسب با قدرت سرور بهینه می‌کند.</p><p><b>پیشنهاد:</b> <code>Medium</code> برای سرورهای ۱ هسته/۵۱۲ مگ، <code>Turbo</code> برای اکثر سرورها، و <code>Advanced</code> برای سرورهای ۲ هسته به بالا و پرکاربر.</p>',
 swUdp:'<p><b>چیکار می‌کنه:</b> علاوه بر TCP، ترافیک UDP کاربران را هم روی پورت‌های سرویس به سرور خارج فوروارد می‌کند.</p><p><b>کی روشن کنید:</b> فقط اگر روی سرور خارج از پروتکل‌های UDP مثل <code>Hysteria2</code>، <code>TUIC</code> یا <code>WireGuard</code> استفاده می‌کنید. برای VLESS / VMess / Trojan معمولی خاموش بگذارید.</p>',
 skName:'<p><b>چیکار می‌کنه:</b> نام نمایشی تانل روی سرور خارج.</p><p><b>چی وارد کنید:</b> اگر خالی بگذارید، به‌صورت خودکار دقیقاً همان نامی که روی سرور ایران انتخاب کردید ثبت می‌شود.</p>',
 skIp:'<p><b>چیکار می‌کنه:</b> آدرس سرور ایران که تانل اسپوف باید به آن متصل شود.</p><p><b>از کجا بیارید:</b> IPv4 عمومی سرور ایران خود را (همان آی‌پی که از دیتاسنتر ایران تحویل گرفتید، مثلاً <code>94.183.x.x</code>) بدون پورت و بدون <code>http://</code> اینجا وارد کنید.</p>',
 skMode:'<p><b>چیکار می‌کنه:</b> پروفایل سرعت و تنظیمات کرنل سرور خارج را مشخص می‌کند.</p><p><b>پیشنهاد:</b> دقیقاً همان حالتی (<code>Turbo</code> یا <code>Advanced</code>) را انتخاب کنید که روی سرور ایران گذاشتید تا هر دو سمت هماهنگ باشند.</p>',
 skCode:'<p><b>چیکار می‌کنه:</b> تمام اطلاعات تانل (توکن، کلید Raw، نوع رمزنگاری، پورت تانل و لیست پورت‌های سرویس) به‌صورت کدگذاری‌شده داخل این متن است.</p><p><b>از کجا بیارید:</b> در پنل <b>سرور ایران</b> ← تب <code>تانل اسپوف</code> ← روی تانل ساخته‌شده کلیک کنید و از کادر «کد اتصال اسپوف» دکمه <b>کپی کد اسپوف</b> را بزنید و کامل اینجا پیست کنید.</p>',
 spCtrl:'<p><b>چیکار می‌کنه:</b> هر دو سرویس <code>FRP</code> و موتور <code>udp2raw</code> این تانل را هم‌زمان ری‌استارت، متوقف یا اجرا می‌کند.</p><p><b>کاربرد:</b> اگر اتصال موقتاً گیر کرد «ری‌استارت» بزنید؛ برای قطع موقت کاربران بدون حذف تنظیمات «توقف» را بزنید.</p>',
 spRn:'<p><b>چیکار می‌کنه:</b> فقط نام نمایشی این تانل را در پنل و ترمینال عوض می‌کند.</p><p><b>نکته:</b> باعث قطعی کاربران یا تغییر کد اتصال نمی‌شود.</p>',
 spMux:'<p><b>چیکار می‌کنه:</b> با روشن بودن <code>TCP Mux</code>، صدها اتصال کاربران داخل چند مسیر آماده مالتی‌پلکس می‌شوند و از خطای تایم‌اوت روی سرورهای شلوغ جلوگیری می‌شود.</p><p><b>نکته مهم:</b> این گزینه حتماً باید روی <b>هر دو سرور ایران و خارج یکسان</b> باشد؛ در غیر این صورت تانل وصل نمی‌شود.</p>',
 spPorts:'<p><b>چیکار می‌کنه:</b> اضافه یا حذف کردن پورت‌های اینباند Xray بدون نیاز به نصب مجدد تانل.</p><p><b>از کجا بیارید:</b> شماره پورت اینباند جدید را از پنل <code>3x-ui</code> سرور خارج بردارید و <b>هم روی سرور ایران و هم روی سرور خارج</b> اضافه کنید.</p>',
 spEditRaw:'<p><b>چیکار می‌کنه:</b> اجازه می‌دهد نوع جعل پکت (<code>FakeTCP / ICMP / UDP</code>)، رمزنگاری یا احراز هویت را بدون پاک کردن تانل عوض کنید یا با <code>Rekey</code> کلید امنیتی را عوض نمایید.</p><p><b>نکته مهم:</b> بعد از اعمال تغییر روی سرور ایران، <b>کد اتصال اسپوف</b> پایین صفحه خودکار آپدیت می‌شود؛ آن را کپی کرده و روی سرور خارج در بخش «اتصال مجدد» وارد کنید.</p>',
 spIplock:'<p><b>چیکار می‌کنه:</b> دسترسی به پورت تانل اسپوف را در پایین‌ترین لایه کرنل لینوکس (<code>iptables raw PREROUTING</code>) فقط به IP سرور(های) خارج شما محدود می‌کند.</p><p><b>چرا مهمه:</b> اگر کسی روی پورت تانل شما اتک DDoS یا اسکن Active Probing بزند، بسته‌ها قبل از رسیدن به <code>udp2raw</code> و جدول <code>conntrack</code> در کرنل نابود می‌شوند و CPU و رم سرور بالا نمی‌رود.</p><p><b>چطور فعال کنید:</b> بعد از وصل شدن سرور خارج، دکمه <b>قفل روی خارج متصل</b> را بزنید یا IP سرور خارج را دستی وارد کنید.</p>',
 spCode:'<p><b>چیکار می‌کنه:</b> کلید اصلی اتصال سرور(های) خارج به این تانل اسپوف است.</p><p><b>کجا استفاده کنید:</b> این کد را کپی کنید و در پنل یا ترمینال <b>سرور خارج</b> (بخش تانل اسپوف ← سرور خارج) وارد نمایید. می‌توانید همین کد را روی چند سرور خارج بزنید تا ضد اکسس (Failover) فعال شود.</p>',
 spRc:'<p><b>چیکار می‌کنه:</b> اگر روی سرور ایران کلید امنیتی، حالت Raw یا IP سرور ایران تغییر کرده، بدون حذف تانل می‌توانید سرور خارج را دوباره متصل کنید.</p><p><b>از کجا بیارید:</b> IP جدید سرور ایران و «کد اتصال اسپوف» را از پنل سرور ایران کپی و اینجا پیست کنید.</p>',
 shMode:'<p><b>چیکار می‌کنه:</b> روی ۵ بسته اول هر اتصال خروجی تانل‌های <code>WSS / TLS / Stealth</code> عمل کرده و سیستم DPI را فریب می‌دهد (روی سرعت دانلود هیچ تأثیری ندارد).</p><p><b>تفاوت گزینه‌ها:</b> <code>ترکیبی</code> هم بسته جعلی با SNI سفید می‌فرستد و هم بسته واقعی را وسط دامنه دو تکه می‌کند (قوی‌ترین)؛ <code>Fake TTL</code> فقط بسته جعلی می‌فرستد؛ <code>Fragment</code> فقط بسته واقعی را دو تکه می‌کند.</p><p><b>کجا فعال شود:</b> بهترین اثر روی <b>سرور خارج</b> است.</p>',
 shSni:'<p><b>چیکار می‌کنه:</b> نام دامنه‌ای که داخل بسته جعلی قرار می‌گیرد تا تجهیزات DPI تصور کنند اتصال به سمت یک سایت مجاز و داخلی است.</p><p><b>چی وارد کنید:</b> یک دامنه معتبر داخلی یا سفید مثل <code>www.aparat.com</code>، <code>shaparak.ir</code>، <code>www.digikala.com</code> یا <code>varzesh3.com</code> (فقط نام دامنه، بدون <code>https://</code>).</p>',
 shTtl:'<p><b>چیکار می‌کنه:</b> <code>TTL</code> تعیین می‌کند بسته جعلی بعد از چند روتر در شبکه حذف شود تا DPI آن را ببیند ولی به سرور مقصد نرسد. گزینه <code>BadSum</code> چک‌سام TCP بسته جعلی را خراب می‌کند تا حتی اگر به مقصد رسید توسط سیستم‌عامل مقصد نادیده گرفته شود.</p><p><b>پیشنهاد:</b> <code>TTL=4</code> (یا <code>3</code> روی مخابرات) همراه با <code>BadSum</code> روشن.</p>',
 shPorts:'<p><b>چیکار می‌کنه:</b> مشخص می‌کند سپر ضد DPI روی کدام پورت‌های خروجی اعمال شود.</p><p><b>چی وارد کنید:</b> عبارت <code>auto</code> بگذارید تا به‌صورت خودکار پورت همه تانل‌های WSS / TLS / Stealth این سرور را پوشش دهد؛ یا اگر می‌خواهید روی پورت خاصی (مثلاً <code>443,8443</code>) تست کنید، شماره‌ها را با کاما بنویسید.</p>',
 shAct:'<p><b>چیکار می‌کنه:</b> سرویس <code>overtun-spoof</code> و قوانین کرنل <code>iptables NFQUEUE</code> را فعال یا غیرفعال می‌کند.</p><p><b>نشانه کارکرد صحیح:</b> عدد <code>Mark 0x40000000</code> نشان‌دهنده تعداد واقعی بسته‌های جعلی و تکه‌تکه‌شده‌ای است که کرنل تزریق کرده است. برای اطمینان قطعی، از تب «تست و عیب‌یابی زنده» دکمه تست تزریق را بزنید.</p>',
 wName:'<p><b>چیکار می‌کنه:</b> یک نام دلخواه برای تشخیص این تانل بین تانل‌های سرور.</p><p><b>چی وارد کنید:</b> مثلاً نام لوکیشن سرور خارج یا نام مشتری (مثل <code>germany1</code> یا <code>آلمان</code>) حداکثر ۲۴ کاراکتر.</p>',
 wMethod:'<p><b>چیکار می‌کنه:</b> پروتکل انتقال ترافیک بین سرور ایران و خارج را مشخص می‌کند.</p><p><b>راهنمای انتخاب:</b> <code>WSS</code> (پیشنهادی) شبیه ترافیک وب است و روی اکثر شبکه‌ها عالی کار می‌کند؛ <code>Stealth Pro+</code> تانل را پشت وب‌سایت واقعی Nginx و گواهی Let\'s Encrypt مخفی می‌کند (ضد Active Probing کامل، نیازمند دامنه)؛ <code>TLS</code> سریع‌ترین روش مستقیم؛ <code>QUIC/KCP</code> مبتنی بر UDP برای خطوط پرنوسان.</p>',
 wMode:'<p><b>چیکار می‌کنه:</b> پروفایل کرنل لینوکس (BBR، بافرها و استخر اتصال) را برای کل این سرور تنظیم می‌کند.</p><p><b>پیشنهاد:</b> <code>Turbo</code> برای اغلب سرورها؛ <code>Advanced</code> برای سرورهای قوی (۲ هسته به بالا)؛ <code>Medium</code> برای سرورهای خیلی ضعیف.</p>',
 wTport:'<p><b>چیکار می‌کنه:</b> پورت اصلی ارتباط بین سرور ایران و خارج (این پورت کانفیگ کاربران نیست).</p><p><b>چی وارد کنید:</b> پورت <code>443</code> طبیعی‌ترین انتخاب است. اگر روی همین سرور تانل دیگری روی ۴۴۳ دارید (به‌جز Stealth با دامنه‌های متفاوت)، یک پورت آزاد مثل <code>8443</code> یا <code>2053</code> بزنید.</p>',
 wPorts:'<p><b>چیکار می‌کنه:</b> پورت‌هایی که کاربران به سرور ایران متصل می‌شوند و به سرور خارج فوروارد می‌شوند.</p><p><b>از کجا بیارید:</b> وارد پنل <code>3x-ui / x-ui</code> سرور خارج شوید ← منوی <code>Inbounds</code> ← شماره ستون <code>Port</code> را دقیقاً اینجا بنویسید (چند پورت را با کاما جدا کنید، مثل <code>2022,2053</code>).</p>',
 wSni:'<p><b>چیکار می‌کنه:</b> دامنه گواهی SSL و هدر TLS تانل شماست.</p><p><b>از کجا بیارید:</b> اگر گواهی <code>Let\'s Encrypt</code> یا حالت <code>Stealth Pro+</code> انتخاب کرده‌اید، در پنل DNS دامنه خود (مثل کلودفلر با ابر خاموش / DNS Only) یک رکورد <code>A</code> به IP همین سرور ایران بسازید و نام آن ساب‌دامین (مثلاً <code>cdn.example.com</code>) را وارد کنید. در حالت خودامضا یک دامنه مثل <code>www.speedtest.net</code> کافیست.</p>',
 wCert:'<p><b>چیکار می‌کنه:</b> نوع گواهی SSL برای رمزنگاری تانل را تعیین می‌کند.</p><p><b>پیشنهاد:</b> <code>Let\'s Encrypt (معتبر)</code> گواهی واقعی و رایگان می‌گیرد و حساسیت DPI را به‌شدت کم می‌کند (نیازمند دامنه متصل به IP ایران و باز بودن پورت ۸۰). اگر دامنه ندارید <code>خودامضا</code> را بزنید.</p>',
 wDecoy:'<p><b>چیکار می‌کنه:</b> فقط در حالت <code>Stealth Pro+</code> کاربرد دارد؛ اگر سیستم فیلترینگ یا مرورگر آدرس دامنه شما را روی پورت ۴۴۳ باز کند، این وب‌سایت نمایش داده می‌شود.</p><p><b>چی وارد کنید:</b> خالی بگذارید تا یک سایت شرکتی چندصفحه‌ای آماده روی سرور ساخته شود، یا آدرس کامل یک سایت (مثل <code>https://example.com</code>) برای Reverse Proxy وارد کنید.</p>',
 wUdp:'<p><b>چیکار می‌کنه:</b> فوروارد ترافیک UDP روی پورت‌های سرویس را فعال می‌کند.</p><p><b>کی روشن کنید:</b> فقط اگر روی سرور خارج کانفیگ‌های مبتنی بر UDP مثل <code>Hysteria2</code>، <code>TUIC</code> یا <code>WireGuard</code> دارید.</p>',
 kName:'<p><b>چیکار می‌کنه:</b> نام نمایشی این تانل روی سرور خارج.</p><p><b>چی وارد کنید:</b> خالی بگذارید تا همان نام سرور ایران به‌طور خودکار ثبت شود.</p>',
 kIp:'<p><b>چیکار می‌کنه:</b> آدرس سرور ایران که این سرور خارج باید به آن وصل شود.</p><p><b>از کجا بیارید:</b> IPv4 عمومی سرور ایران خود را (مثلاً <code>94.183.x.x</code>) بدون پورت اینجا بنویسید.</p>',
 kMode:'<p><b>چیکار می‌کنه:</b> تنظیمات کرنل و ظرفیت اتصال سرور خارج را مشخص می‌کند.</p><p><b>پیشنهاد:</b> هم‌سطح با حالت سرعت سرور ایران (<code>Turbo</code> یا <code>Advanced</code>) انتخاب کنید.</p>',
 kCode:'<p><b>چیکار می‌کنه:</b> کلید رمزنگاری‌شده حاوی توکن، پورت‌ها و تنظیمات اتصال به سرور ایران است.</p><p><b>از کجا بیارید:</b> از پنل <b>سرور ایران</b> (صفحه تانل ← دکمه «کپی کد») یا در ترمینال ایران با دستور <code>over-tun code</code> بردارید و تمام متن را کامل اینجا پیست کنید.</p>',
 tCtrl:'<p><b>چیکار می‌کنه:</b> ری‌استارت، توقف موقت یا شروع مجدد سرویس این تانل بدون تغییر تنظیمات.</p>',
 tRn:'<p><b>چیکار می‌کنه:</b> تغییر نام نمایشی تانل در لیست‌ها و نمودارها بدون قطع شدن اتصال کاربران.</p>',
 tMode:'<p><b>چیکار می‌کنه:</b> تغییر آنی تنظیمات کرنل و اندازه استخر اتصال برای همه تانل‌های این سرور.</p><p><b>نکته:</b> بعد از تغییر، روی سرور مقابل هم همین حالت را انتخاب کنید.</p>',
 tMux:'<p><b>چیکار می‌کنه:</b> روشن بودن <code>TCP Mux</code> اتصال‌های کاربران را در چند سوکت آماده تجمیع می‌کند و روی سرورهای پرکاربر مانع ارور تایم‌اوت می‌شود. خاموش کردن آن برای هر جریان سوکت موازی باز می‌کند.</p><p><b>نکته مهم:</b> حتماً روی <b>هر دو سرور ایران و خارج یکسان</b> تنظیم شود.</p>',
 tPorts:'<p><b>چیکار می‌کنه:</b> مدیریت پورت‌های فورواردشده به Xray/3x-ui بدون ساخت مجدد تانل.</p><p><b>از کجا بیارید:</b> شماره پورت را از بخش <code>Inbounds</code> پنل x-ui سرور خارج بردارید و در <b>هر دو سرور ایران و خارج</b> اضافه کنید.</p>',
 tMethod:'<p><b>چیکار می‌کنه:</b> جابه‌جایی سریع بین <code>TLS</code> (کمترین تأخیر) و <code>WSS</code> (شبیه HTTPS) بدون نیاز به تغییر روی سرور ایران.</p><p><b>نکته:</b> اگر روی یکی اختلال بود، با یک کلیک روی دیگری بروید.</p>',
 tRc:'<p><b>چیکار می‌کنه:</b> اتصال مجدد همین تانل خارج به IP جدید یا کد اتصال جدید سرور ایران بدون نیاز به حذف و نصب مجدد.</p><p><b>از کجا بیارید:</b> کد اتصال را از پنل سرور ایران کپی کنید و اینجا قرار دهید.</p>',
 tCode:'<p><b>چیکار می‌کنه:</b> کد اتصال اختصاصی این تانل برای وصل کردن یک یا چند سرور خارج به ایران.</p><p><b>ضد اکسس:</b> همین کد را روی ۲ یا چند سرور خارج بزنید تا در صورت فیلتر یا قطعی یکی، بقیه خودکار سرویس دهند. با دکمه «تست امنیت» مقاومت واقعی سرور برابر پروب را بررسی کنید.</p>',
 tIplock:'<p><b>چیکار می‌کنه:</b> دسترسی به مسیر مخفی تانل Stealth را در سطح Nginx فقط برای IP سرور(های) خارج شما باز می‌گذارد و به هر درخواست دیگر خطای عادی <code>404</code> می‌دهد.</p><p><b>چطور استفاده کنید:</b> بعد از وصل شدن سرور خارج، دکمه <b>قفل روی خارج‌های متصل</b> را بزنید (یا IP سرورهای خارج را با کاما دستی وارد کنید).</p>',
 fkMult:'<p><b>چیکار می‌کنه:</b> عدد سرعت لحظه‌ای دریافت/ارسال روی گیج‌ها و نمودار داشبورد را در این ضریب ضرب می‌کند (فقط جنبه نمایشی دارد).</p><p><b>چی وارد کنید:</b> عددی بین <code>1</code> تا <code>20</code> (مثلاً <code>2.5</code> سرعت واقعی را ۲.۵ برابر نشان می‌دهد).</p>',
 fkFloor:'<p><b>چیکار می‌کنه:</b> یک حداقل سرعت پایه (بر حسب مگابیت بر ثانیه) با نوسان طبیعی سینوسی روی داشبورد نمایش می‌دهد؛ حتی زمانی که ترافیک کم است.</p><p><b>چی وارد کنید:</b> <code>0</code> برای غیرفعال کردن پایه ثابت، یا عددی مثل <code>250</code> برای نمایش نوسان طبیعی اطراف 250Mbps.</p>',
 fkPing:'<p><b>چیکار می‌کنه:</b> عدد پینگ نمایش‌داده‌شده در داشبورد و نمودار پینگ را در این ضریب ضرب می‌کند (با نوسان طبیعی و حداقل 8ms).</p><p><b>چی وارد کنید:</b> <code>1</code> = پینگ واقعی؛ مثلاً <code>0.5</code> پینگ ۸۰ms را حدود ۴۰ms نمایش می‌دهد.</p>'
};
function initHelp(){
 const ic='<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M6 9l6 6 6-6"/></svg>';
 document.querySelectorAll('.mbox[data-h]').forEach(b=>{
  const h=HLP[b.dataset.h];if(!h||b.querySelector('.hlp'))return;
  const d=document.createElement('details');d.className='hlp';
  d.innerHTML='<summary><span>راهنما و توضیحات</span>'+ic+'</summary><div class="hlpb">'+h+'</div>';
  b.appendChild(d);
 });
}

initHelp();route();tick();loadCfg();pollJob();setInterval(()=>{if(PAGE=='traffic')loadTraffic()},15000);setInterval(()=>{if(PAGE=='spoof')loadSpoof()},5000);
</script></body></html>'''

# Overal-Team logo (mask) and favicon
LOGO = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAH8AAACgCAQAAACP3HtiAAAWCklEQVR42uWdeZBV1Z3HP/fc+15DN83SII0byGILLjBqjLgOKBono6MGlTCBmMGJU4YER1MuUzOZuE7yR7TGLbEmJtG4pEqTGlEnhduIQQJTU4kGy5ChG7DFEBto6G4aQvPevd/54553+73mve633NuBynlFFX2Xc3/f33Z+Z/05IqFiMAjf/uUgTuFTtDCDyUxiPI0FT++lk09oZzOb2MQWOqI7Lg4BQTJEOkoGuE9Y8UhOZSb/xW7q2UYTAL10soce9tNHgKGOBhoZx3hG2RpEG7/il6znA/Zb9rlJMCFe+A4GWSKncTFXMI9G4G94GZfLGMlmOuiykAaWesYyiROYxRxOZ4bVitW8zBtstYx1CNDhCN/BJQvAZK5kMecAsI7XeZs1ZAcQ7difcJD9FZZmTuMCLonq+Qkr+QgAL9Kt2ovi+DnyhJCny7VSktSr53StJhU85SmttNJKyZMrp+B9V55Seff7703StfqJeiVJK3V59CUnDsrjgz5OK9QqSXpZ12iMvWuUUlqe3KLvNiqtxqJ3QmakZOzfY3WNXpYktWqFmhSP2GpWfhcfmMBN3MpYOvgeT7PF3jFAEPl+aGYKUzmB42imiQbG8DDPsIQVdLOP3XTwMR+ylfYCv59fy3SWcBPNdPEgj7Ebp2YjqIF3RkaoQberS9JGLVNDJPF+uTVorm7Ws9qgbhWWl4RcoZcGXO/WBj2rmzXX1ldY4yjdoI2SdqtJjoylYtiVP1T5xfpQ0iYtiWyyX9GnaJme17Y8YIGyythft44RSgkdo+7oalZB3vPb9LyWaYqtz5Vnv+Lq7/SQRkS0uMML38gROlWvSdqjr6ough46pIm6Qausu5ICZZSRnwcsI+mHloWe0A/ttdzzvjLKRM/3apVu0MTI03iR10EP6lWdLORUpwPVyt3oTknSI5asfqLO1RPaaQnPKitfhxZf0nly5Aq5cnSevXboc1ll7f936gmdG1GQ07K7JEl3ykT6mCj8kORZWiPpXZ1vick1Y1fpzTzggYoXX1JrXtPlyFNrCQbkTCbHhDd1VR4djtB5ek/SGs2yrEwQfqj016tP0r1KC7lyreUt1PqI2FLA+1X/kTxpeUKPFKh/KSaE9a7XQmvxocqnda+kPl1fuRFUAt4VSulRSe2ab6+E0OdpdaSsQ5espCvyHJYrdIW9PvS7oY6s1rwCCuarXdKjSlXmCCuz+KO1WtKLOkrIs03O8XqygLChSiBpr5qt6uZc2ETttfeGLjkmP6njbfPrCR2lFyWt1jGVeIFKwM/RVkl3F3D9Ru20illuyUpalwc+x4B1Zco/V0sgaaduLKDmbklbNad8BpQPfr56JC3N4/dkG7BkVEnJSHpoAIGe0ENV1SS9pMl5urhUUo8uKpcB5YK/Qln16OK8D31OHVJe61wJ0V8oAv8LFcMPIwqpQ5/LE8rF6lFWV5THgPLAXy2pQ2da8Ah9K1JkVUxyoNmiwEMbodkKKmZlPw3fsvV4QmeqQ9LV5TCgPMlL23WKbeHROL0SWV/l4KVPNKqI7Y/SJ2U7v0ObROkVjbOBMTpF223r4tUC3wjNU0YdFrwnNF3vV6Gm+bJ6ZwD4HAPeqVKfcib1vqZHVJ6iDmU0bygGDBXknKEu9eiMqNoztb0G8OGb3y9ClCf0/Zpr3m4N1BM6Qz3q0mmDxwGDwU8J/ViyPPSEzldXDRLKEXlLCfi31AQ/pKtL50fUXiRfW9Q8wM+UCd8IOTpWcyKXcoH21gg+fPuzRSTiCn02ltr36oKIAUskvX3I0FoZ8J08CRm5Qmepe5BuSSWOalYReRihWVU5vkO7U906K2LAvZIeK+0BSkf3S/WRTpJjvX2LdtQsm9Cv79KYEq5vjHZV6fsHasAOtUStwEuSlpTyAKXUfob2aYeOliNXjiaoNQbwoWw2lOyUOtoQi35lJbVqghx5ctSkdvVqRnEPYIqM1zsYnqKehfwBFzC8wAyyuDGMqsM2VLQmF7HNPlPr8GuWGbyAQbjsZikNPIXBwRl6qNMVukPS/ZH9PCbpoOIomUEsMfelTCxfOhh9yRO6X9IdxQygWFvfoj5tUMrazhdjIyms57ZB4N8W87e+aCPVlDaoTy2HDoYUk/0bks627X6LeqsMb0uRtGgQ+ItihB8oq161WBxnS3rjUPkfCv4aSd+1XHMr7IWX4/rOL+GFXaHzY3F9hSMLrtXi70q6ZuC3Cz2v0Ui1q1NNMkoJ/VOM0gibtKxOLBGFGaETlY2h6SvUtn8SSsmoSZ1q10g7XlkEvif0dUnLhdJCM3UgRsUPYe1WU5FWP9fyN2l3rPADZXVAMy2e5ZK+Xmh6+Z93NFa7tVlpG+S+Hqvih2rdJm8Q+J7aYlX/kP7X7ThFWpu1W2Pl9H/fFLS7yxnHNzhIiiwLWYAfQ1tf2OrvIltiYlI4ZNkVS8tfOAW7gIVkSXGQbzCO5QVxR57sG9WpNjuYNUJtCmKVQyiJlwbpgOamO7OxftVXoDaNsINhbepUY7/8TZ7sl9LE/WRJE/BlphMUiQlrlX4HFIm9cvFmeD/e5UaGgOl8mYA0Wf6NJpbmyT9vommLdqheRkaj9HHssg/98H2DjL94QvfF2tb0y/9jjZKRUb12qk0jcvI3drWMuIipPM5+0gQs49jYZR+WHTXer1b+x7KMgDT7+R7TOTFCnmd1vqYIGdVpcwKyD6W6eAjpL05A+qH8N6tORo4a9RnV5SIPAxh8juaveJN20gRcxbREZG9gUM8ue98kIv9pXEWAy15epS+3QtDYf1fh8R+WhOUks9TTAfYM8cyeQVxjrY53ORBgcJlKs/2ODTfXaZ9GyxE6rWAdhmKN+fySIW9/2OvHGvepYM1Ibtz3Q60Lv2cwBBzH2fycHtLAUkzeaqx4y356hlD+nhIrPmsvPoalgAe8y1yOI8AYDHAJDi/gkCXNwkSsLyz72FfxEyIgwMcnKLL2c2iVD/I8z0LSZIHngEsAYxBwJQGrET5zE3J7oWx7+eMQT/2RXvus8MkS4GAwuLh2uCogiz/E4mYRkCWLcCIsofubiw+8TcCVgDx86pjPu+wgRYYrrXtIpuzFH0L5ffZa6K6NzPazi24OYKhnLONJRy22jxlAqQgQDm4Eu43tzGE04BBguJJfkGIH73IRdfR5wMmMZhUgDJcmpvoC9lopDNZA7cXH4OCzllWso41dHLD3GziKqfwF53A2k/EAHzBR981YlmXZzAZWs5aZ3Ey99fIGuJRQ31dxJrN4D6GbFOhSIXRSzN2NgR2eV4ZYeZPr9OzVw5o9oDtc2Elu0Dz9u7YO+EaX1ukhfV4nqU6oTo8VoeIkIXSpAt0U9vefltQshJYlEnP1x3zPDTHj6gq9qNfUEvVD3LzRGUeOjNy8daMNWqS3lNU2vaJ/0QKLIvz9rTpsc1dIwzK7Tlx6OoS/Ue12ndyPEob/+BDwHaFTbABshlxfmKupJVr7ixyNEBqtHxRddpOR9CO7JK5dvxOGJmbwawQ4nJFgowfQU4Z/+AAwZIf07T5Z6+Q2sQ8XDxcHlwPM4R2W4SO8ImH3GTba+zXTaTJMw+M3gE8zMxILOXOev5z43Cl7z47wkXWUWXxcslzDO5xGFrcIEgeYQTM+8B4e0wwtwG8BaKGeIFH4vWU8U/lendwbHllu4QVG4R8i9xz8gHpaANgItITwPwRgJiS1YawC+NUWjyx38yB+iTnEHKtCnCHmFsN04A8AnEjSZV+i4O/iX8lihtTfEOcfgOmGyfTZbujURKE7Fr4SAv9VvlnC4geWqbZr3cdkwyQ6bS/rmEQdnwNDRvzVT2gv4JGywDsWJ+ynk0mG8XQRAC4TEvb7ycA3iIk8Y1uAcoQwARcI6GK8odE2R/W2Y5Ck9A8kUm/AwzTjlxWxOMBo6m0zPNrgWn880l5MEn5f7Lbv4jOPRSWbumKlnpFW/VMm6liOIJ0g+LAH35dIvXdV+E6aEQAcBI+/pxUHkaqAf9UONx2M3en5nMGFBBXNRXqkcjGAxw+s+zAJuz3IkknAoBbhlGn3/W+Z/E7AcJUQvmLVJ7ioFodt+BH/gIYJfjZm2YsmZtQiRMOXWDxM8P2YB9AdYCJjapN+NtGOSKH0458/qK9tF7fBGxb7VwLSD1laU6g2nK4vCfjdHKzFnQ4v/CB2jeocctL0MIIfv4vdx54jRfpB7NJ30KCTpocZ/Lil71De8OlhBF8xw99/pMBPJrjqO1KUPxn4/p+39DlS4CdTvD9v+CNq6/IcyUUQnfFXTUvkDyd8JxH41Y9PN+B6RzD8cIRyXNXvv8OII1v6MIamKms2fINzhhN+OJjqxMrOiTTWUqc3zPDjDnmn4FS55UZMY9LwSz9e+DOrDqfEQ6wdTvhuAs3s7JoCJh3J8H1gTg2xS4AzvPDdWE1JHMPMGhyfM3xRnxO79B3gU4zEP1JGeuOVvgMsqLUfOZzwvVibWR+39gXYRyp8F3EGJxU9fuOwVf5UbFGfA1wHtU6cmLxmQIlLPxWb3fuM4Loqxde/wSXayAaZmKefi8FPx6j6lzO5wmUNuZJbZmFC6CFRB2JfejJQWZ3Y4AfAiqrfPmhXmKXBkLEruv6Y2Bay/qGJulhs3yXgAi6ocEVPf9lv1xfWkzH02CwZ+2ubLioL/ojYavtmlbTm7xVspMfQyTgM4Md+csKhZWQsdu9zKRdX3c2FXXYD1Dg6DZ/QZNV/e+LSr4/Fh3g8UDWdsjihniY+MXxEnc2YsjXxlr++Ztt38bmVU6u2+36cTdTxkaENmARAa+Kur6HmXl6WmdxVZYOXKyHOScBmQys+kwH4XeJR4KgaFd/B5SlG1qBDxuKEE4BNhlZczgJgE/vtHsfDE76Hz3f4dA1H5wnDfjYBcHII/wN+zm8Alw7aEvb9jTW8myLDF/lHsjV0nAS00YELzCHLFo/9/LVVLPFrZie4gTmckalW8hnm8USNBykFmLw9i5vZbfL4AmsS9vyjqwaf5XT+E6/oiYuVlTWEexYn87+hK2jkn5mKD6ytaFtA5S326KqMyyPLbFYxttbePR4+awGYjfhlCH8q93EjwqOVjSS5l68a+CmynM0bTKzZLANgI614wIU4rA/hb2IPlxDuinktMfiOdX2q6B2XDFfwBkfF4JMC4DW7T/Uy9vJbMLgc4BecTjMZYGWibX8jLirbel2Ezy28xKhYHLKx+DJM5HT+mz7ccOJpJYa/xMFlPVsGPV+hNumPKrvT4+DhM4Yf8yBBzTaf8/pbWI+LwzwMKwEnhPo64lqEx0F+lqD1N5TZ6XERWeaxnqVkY/D2OdX/GQfxENchXicc4BvGY4uymj7YeelRth00Rg9UkfejnGOLHI3WPq3PHVsU2sSPqecSRIr3WQsJLD13EC5jh3zORyzmV9yKCGJrhsNm/X1SiEup5ymL20rjaGX0qj3Sc1HsJyb2n9W5YNDDSxy5WqC3YpZ77uCURRbfa8ro6BD3cB5Ylx3kkOL8PCDlpziq/MA6NEV+/5GZJvLKj2K4AUjTx0Mxr8PoD6yPGuKZqYi+2KfChcND9JEGbsDwaNRlLnFY5e8TOqzyniGkf09Ch1X+Pu+wyi392eD6jyrN8gBHsYiANL18OxH5Q3ON96uV/bfpJU3A55nAd/JGDPKOBBqt3YkfVPviEAfVvvinOahWuPTwANO5joAUB7gjEflPHCSoCuz9+GV/BwdIEbCQ6TzIXtwI2TAfUt0aZVEsdmKTO2hWxtoOqXY0QrvUU+qQauHSxf1M48u2g/G1mI8bcICmQYc8Rle9RrN0W9PH16Jk1//DbXQVjGcO+wH10wc5oH56QgfU5+flcf506QkCSecOkp7g3FjB96cncITGRomTS2Zm8XH5KW9yE2eTxeBzfaxn7QTAsSXU27H3ghgVfx/X42MQn6aN6w4dNTBF/ORXOMj3SRHgsYmv2DzbcZE0eZD7k2NktY/LV9iER0CKJxjP/xVh7rAnpnl4kNQkDyeYmOb2chLThL0uo7WSLow8wFsxkTXYCf1xns6fkfRWlJTkQklrZYolJiudlKpX7WqyiZ3iTEr13iDt/nvDnZSqdPi5xEoq7pRkOzS6REqy0dpxOKQky08RdU9kP3ElpPN1UomEdCfFcD73wIR096iKhHS5o0DftpzzYktH6Ev6TIl0hJ+pmb2xpSMM5dGsLfI1P+ZklCtKJKNcoXiTUc6vJRllKJHT1KXumFORPl4C/uOKNxVpd22pSEOi4k9E+3YJ239btSainVGQiPZgbYlok0hD7EvarvoiaYhHanuVtp9YGuIkklBLvk4ukoT65CrdXkjDt5NJQn1oCnJjk/pVm4K82HC3V+XswjCkIO9PQN8taakcGTk1JqB/oAj8BxRfAvr5cSagzxE4Wx+r1Z6Sbqw/vVE7I+srX/priij/moqkH3qenbrRtlEhNfdI2qo55YIvH37YfEzQcXl/h/w+Xk9WNDMTSOrW+Dzn5wiNV3fZEZ9v2fSkjs9T+qP0oqTVOrp88JXA75fXTK3URQVcn6fVBYQN7f0vy2uPXaHLyvT6OSav1rwCCuarXdKjSg2RAKEG+Ng+1KckSfcpbT8ffm6h1kfNUFCR9Zdn+f31rtfCCLonlNa9kvp0vR2vJCn4OVWdqTWS3tV5lvxcTH213oykVJoJvqQP8uJwR64+GET6gbKRVr2pqwekJzhP70pao1kDhjQTgh8agdGdkqRHNNGyICfLc/WEduYxwS8KKNBZNiOEK0dnKSjKLD8P+E49oXMjfQm/NlGPSJLulKnE4muDj82XcapelbRHy1UXERVyv1k3aJV681rnTMGakfxszIdmXw7kK5MXUfRqlW6weTecCHqdlmuPpNd0auVKXxt8Il4v1oeSNmmJ/dvLSxwyRcv0vLYNUOOMMjqojDo13tYyXp32WmaAyWzT81qmKZGL9KKvLNEmSe1anEfLsMLPjZqP0m3qkrRRy2yKEKOUUpE0GjRXN+tZbVD3ANV+xmZIfmbA9W5t0LO6WXOjlCOmf0paDVqmjZK6dLtGFRu7r+Tn1DiuHA6CT+AmbmUsHXyPp9li7xggyBskb2YKUzmB42imiQZGczc/5Rq+SQ/72E0HH/MhW2mnI6/+cAVOmM1pCl/iJprp4kEeZ2f0/VqG3mv8OVb1xmmFWiVJL+sajYnkllJaqRLq2ShHjSVMK3zP5H1nop0kXaEm+4xTK/W1w89ngafLtdK6q+d0rSYdAihtmeEO6PC6A+7332vWQn1Xc4RG6HZdZT1LDNDjUP7C9bdZO1dzJYs5B4B1vM4a3s9T5/6NKU4086oiqeaaOY0LWWDruZafRqtNvfhO/XRiXcHgYKINwtO4mCuYZ3dwtPEuv2EjH/IJe0pkaahnLJM4gVnM4XRmANDLW7zMG2zFQXg251p8BCewgMdgIvnUcwpzOZczmRFNbPbSyR562E8fAYY66hnNOMZHe31EG7/il6zng2S31jqJbd0xGOuxc8o8jRZamMFkJjF+wL6evXTyCe1sZhOb2FLg+53Yz3iNyv8DXImWTIHWdocAAAAASUVORK5CYII='
FAVICON = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAKUUlEQVR42s2bf6xcRRXHP7v7+oMfUmyR0lJ40fCzTpsqhVFpJQhqjLVkbAotQhBBBW2BYDTEPEEqIGpAKRhQAUGClFQygPVXFLEU0JEfIowVGiQpeRVs2koFWt7r7r3+cc/Qcd1f9+6l7SSb3Tt7Z+bMd86cc+bMORVKLN7qClBTxtWjuqOBDwD3AYuBjwAjQAPYAYyRTxV4A3gZeAb4ozJubdTPANBQxqVl0lwpceJVZVxDnqcBpwDHyETXAj8E3gjvtOnnAGA6MBs4GqgBTwD3KeOG5Z0qkJYFRKWEyVeVcYn8PgL4PHAIsBpYqYzbKP9NAg4D3gUMyqrfDpwlnPAi8BzglXEj0uZAYCFwAjAMXBsDEcbdbQB4qweUcXVv9d7AVwEF3KGMu0f+nw6cBnxYVnZC1PwG4ELgOmBJVP8q4IHfAneHbeCtPlUAmgg8qYzbGsbfLQB4q2vKuIa3+kPAV4BfKeOuk/8WA18Ejm9qlsjnDeBIZdw/vdVTZWLjRQ5Um9o8AtygjFshfZ8FnAF8Uxn3+0DHLgNA9ntFGZd4q78MzAWWKuPWe6s/ASwDZkVN6jJOVSZfAx5Vxh0fgfiICMpG9F4KDET9PAVcpoy731s9CFwPrFHGfacfuVDtY/LXA4PKuPnAFm/1XcD9MvmGfJBJ1ASENFpVRA7Ez6m8V4smH/qaBdwn42yRcQe91deLLKgIfW8NAJGkT7zVtwCblHFLvNVzRG0tEkLDKtc6cNzj0YTj51YTCH0l0v8i4Blv9Rxl3BJgk7f6FgGhmheEPBwQ2PUaYL0y7nJv9enAAyLV60Jotct4KfD3aHWR57SHtjUZZxB4wFt9ujLucmC9cEKjDfD9AeCtroi0Hy+qbZm3+kzgTmHjRtN+bVUCe28RlReEIvK8pWmbtCsDMt4Y4E5v9aeVccuA1Fv9JaFzoDQARN+m3uoTgWXKuD+JsLs9Ela9oB4mtkEZtzWuk+cNTe915EZ5LwF+7K2ep4y7ADjBW32CgFDtWwuEfQ/sBVjgvMg626cHto1LYM9fKOPmRRogfK8CPh6910tJZA6vA+8BtgO3AUZ+J900Qzfig3l7iRgl/wBWAPvK4HlkSBqxewx+pak+zbmFE6FnpTJuA3A3cInQXS28BYSFEm/14cBMZdzN3uohQbqeV9hEZThnfS/boQ7M8lYPKeNuBmZ6qw8T+qtFOaAi7LMUWC52+VCk5oqWl3LW9wpCAgwJncuBi4T+SiEAZF9OA6Yp434HXAWMi/ZdUavzX02snjbVF+07EfquFHrf7q2e2s1M7rZHFor1tT9wZg6J32mszW3+39yCpjQnF6TAGd7qQ4EvAJv6kQEVOZffA3wWGCsSusgKpZGOf6UNB7wSqbZ61CZokHpkN8RaoBGdN1I5VH1KVOvXulmGnTjgaOB1ZdxrwGeKnB1alO1y3G1VXgW2ReeAStPqDkSWZL3JOhwQn8KI1J8h34fKPDpaVe3KB4HHvNVTgKNy6vxOAGxrwwHbZdJ/EFX7tHDFOHGwHCfutOMiuoflHLFaaDxV3p/urT4IWCPzWFsEgJnixjopYsOBghMP7LxNJtqqjALzlHEPtvjvKeDnwtJzgMOBv0r9WOC7wqVjhDuqwMkCzueKcsA7gBeA80v0QW6TicbaJpjDrwMPBseqgJZGUr6ijKsr4x4GHhY5NRO4F3hnC6E5V47nBxYFoAa8Bswo0YG6PZpw2s7LFO3xVsI5rLIGfi1utnokNwKdM4T+wobQiHR2cAkAxPucdtZZN50t7erAVFn5CS22ZqDzYPm9oygA42RPTSiTA/p14grnLAcmtzHJA50TRD6MFAVgSA4ZAyXKgJE+fJFVsU4V8EmxATrRNjbyHRQCYP8mY6SMMtpH20DryU3OlL6cvp0AuFgILgOAtAQAYu1UWukEwNaSV59IuvfT7+ZdBUCV8kujhD427ioA2EMB2FaiVtrlAKQltE3LBH1XA9CXDSDf43MAkYo222MAKINtJ+XgmLFyoNtjAChjvMGc4z23JwHQj1UZDJ9398hNFbJr+G/tiQDkEmRyNZdIIMasHNupEmmN3QpAIHZM0a0jfoJjgCnku5Sp9ANAWjIQ4/o8BS7KcQ7oif5qF4dIvST7vRmANA/7k93wTIwA6MU1P0oPN1jVLsfJUTkTlMUN4wu0qUnww8VkAVL1LmydRmeZ0W5c1wmAvaSzDSUAUIn67LkvcZHVJfzuYnq7lnvzGj6yBQoB8Jo4RHyJHLC3SPS024VF+F+CHX4SLUilRwCeEfoLm8IXKOP+Q+Z6Lqvs3W1FgveHnVfzN5M5QPOGv6whC8rcWNQwmeWt3hdYBXyf/m6E4y0wng5+ujj40Vt9I1kkaT2HERXofACYR3bBUogD/g2coox7EXiWnTew/XLAPu1YPtrzk7zV95JFpOSZfLi5flYZ9xJwLPBQIQCUcU8C44QLbs2pfzsJ1re1MlCUcak4PecDfyYLts4z+Zi+W4XufdkZkVbINn8cWAD8CLhCLLkijtJK1O5/3OyRMJwM3CQTD+f4PJMPV/ejQu8C4LF+Y4RWyjZ4BbhDiC7q1UnaHGerQuSx0aoXiUIJV/d3CL2nCP3FLEHZj8PAsLf6ZLJo8BF2XlEX9ehMbtoC4XtiBG61QN9VoW/IW22AYWXcsLe6sCUYdPVyUYkbZRtU6c+3N6VN/dQ+NE2ICLtaGfcycABZXFPXwMtOQjAR9nweeNpbfa4y7gqxCwb6AGFazvpeJj9AlkPwdW/1+8hC5p6P5lFYBiTCQlcDi7zVB5PFDYVb1ySnIIQsaiPeEmlTfSWnXKkKPadJ7sGVwNhurN8TACKcUgmT+QZwoyC7OCI0yQnAIRG4sW1xSE4Akuj9xULXTcDlsl17yh/oKmzEEzOgjFsNrPZWL1fGrQLOlva9aoY3r6291fuFGD45F+xHvmv4IPGrwNnKuFXe6uXAamXcQyLAk745IAKhLiBcQ5aYcKky7jbhhNHId9ALAJMidq9G7D+pRwDCGX8HWTTYbd7qSwXMa4TOnuVTHnUTApuXkmVqXCp5PB8F1keCMelh5Y5qstuP6oGTkkjgrQdOUsb91Ft9GVnmylLZ97mEc88ACMsmck9/DjDFW32ebI0ZZJFdtUhNNjrYArObVnt2hyN3I1JzNRlnhjLuYW/1DcAByrhzQmxz3ryhXAZHEIry+3zgZ97qhcAUZdxiYL6oyThlpi4TiE3okE22o+k56O04Tij09RQwX8aZ6K2+nyxzZWk/SVNlpM2dSBZO/8scaXPbgSOUcS9LPN86OSi1SptbI9rnLun7QuBjwLd3S9pcs+Mi8td3S5xU0UkQ4Hvi5roWuCiqfxX4G/AbspTZv0hfC8jilT1wlTJu225NnGwGQX53Sp0dJyAcKVK/Jt6ec4Xl/y91VtrNFaBeAH6gjFvXPO5uBSA60nZLnn4CWKuM29Shn5A8/V75rAjOGMlWQSR9ssckT7cAojl9fjrwftEUB4lLLBEB2Cl9/lFgXQTqW5I+/1+6XX3ybPwaegAAAABJRU5ErkJggg=='
LOGIN_HTML = LOGIN_HTML.replace('__LOGO__', LOGO).replace('__FAV__', FAVICON)
HTML = HTML.replace('__LOGO__', LOGO).replace('__FAV__', FAVICON)

SESSION_TTL = 12 * 3600
SESS, FAILS = {}, {}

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
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Frame-Options', 'DENY')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Referrer-Policy', 'no-referrer')
        for k, v in headers: self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)
    def _json(self, code, obj, headers=()):
        self._send(code, json.dumps(obj, separators=(',', ':')), 'application/json', headers)
    def _ip(self):
        return self.client_address[0]
    def _token(self):
        try:
            c = SimpleCookie(self.headers.get('Cookie', ''))
            return c['ot'].value if 'ot' in c else ''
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
        if p == '/login': return self._send(200, LOGIN_HTML, 'text/html; charset=utf-8')
        if not self._authed():
            if p.startswith('/api/'): return self._json(401, {'error': 'auth'})
            return self._send(302, b'', 'text/plain', [('Location', 'login')])
        if p == '/': return self._send(200, HTML, 'text/html; charset=utf-8')
        if p == '/api/stats':
            try: since = float(q.get('since', ['0'])[0])
            except ValueError: since = 0
            return self._json(200, stats(since))
        if p == '/api/config': return self._json(200, config_info())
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
                    SESS[t] = now + SESSION_TTL
                audit(ip, 'login', True)
                return self._json(200, {'ok': True}, [('Set-Cookie', f'ot={t}; Path=/; HttpOnly; SameSite=Strict; Max-Age={SESSION_TTL}')])
            with LOCK: FAILS[ip] = (cnt + 1, first)
            audit(ip, 'login', False)
            time.sleep(0.7)
            return self._json(401, {'error': 'bad', 'left': max(0, 4 - cnt)})
        if not self._authed(): return self._json(401, {'error': 'auth'})
        if p == '/api/logout':
            with LOCK: SESS.pop(self._token(), None)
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
            return self._json(200, {'ok': True, 'output': 'تنظیمات نمایش سرعت ذخیره شد ✅', 'fake': dict(FAKE_CFG)})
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

remove_web() {
  systemctl disable --now overtun-web 2>/dev/null
  rm -f /etc/systemd/system/overtun-web.service /usr/local/bin/overtun-web.py $CONF_DIR/web.conf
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

migrate_conf() {
  local id keep=$TID ch mode cur_mux role_t tr_t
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
    if grep -qE '^transport\.heartbeatTimeout = (30|40|90)$' $FRP_CONF; then
      sed -i 's/^transport\.heartbeatTimeout = .*/transport.heartbeatTimeout = 120/' $FRP_CONF; ch=1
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
      systemctl restart $SVC_NAME && echo "OK: tunnel $(tname $id) upgraded to v10.3"
    fi
  done
  use_tunnel $keep
  (( $(n_tunnels) > 0 )) && apply_profile "$mode" >/dev/null
  [[ -f /etc/systemd/system/overtun-watchdog.timer ]] && write_watchdog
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
    systemctl disable --now "$SVC_NAME" "$RAW_SVC" 2>/dev/null
    [[ -f $RAW_SVC_FILE ]] && cleanup_raw_rules "$tp"
    clear_raw_iplock "$id"
    rm -rf "$SVC_FILE" "$DROPIN_DIR" "$RAW_SVC_FILE" "$NGINX_CONF" "$NGINX_ALLOW" "$DECOY_DIR"
    hosts_unpin
  done
  rm -f /etc/nginx/conf.d/overtun-00-tune.conf
  nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
  systemctl disable --now overtun-watchdog.timer 2>/dev/null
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
    help|-h|--help) echo "usage: over-tun [-t ID|new] [list|restart|stop|start|mode M|mux on|off|spoof on|off|status [combo|fake|frag] [SNI] [TTL] [0|1]|port-add P|port-del P|method wss|tls|reconnect IP CODE|rename NAME|code|audit|iplock status|auto|off|set IPS|fakespeed on|off|setup-iran ...|setup-kharej IP CODE MODE [NAME]|remove-tunnel|update]"; return 0 ;;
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
  if [[ $a == iplock && $1 == apply ]]; then [[ -f $CONF ]] || return 0; . $CONF; [[ $ROLE == iran ]] && apply_raw_iplock; return 0; fi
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
    method)
      [[ $ROLE == kharej ]] || cli_fail "change the method on the KHAREJ server (Iran accepts both WSS and TLS)"
      [[ $1 =~ ^(wss|tls)$ ]] || cli_fail "method must be wss or tls"
      [[ $TRANSPORT =~ ^(wss|tls)$ ]] || cli_fail "current method is $TRANSPORT - cannot switch directly"
      local proto=tcp; [[ $1 == wss ]] && proto=websocket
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
  echo -e "${GOLD}║     Over-Tun v10.3 Spoof Pro Studio     - Overal-Team     ║${NC}"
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
