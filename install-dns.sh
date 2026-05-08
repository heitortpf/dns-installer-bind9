#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME="dns-installer-bind9"
CONF_DIR="/etc/bind"
BACKUP_ROOT="/root/dns-installer-backups"
LOG_FILE="/var/log/dns-installer.log"

RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
BLUE="\033[34m"
RESET="\033[0m"

log() {
  local msg="$1"
  printf '[%s] %s\n' "$(date '+%F %T')" "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

info() {
  printf "${BLUE}==>${RESET} %s\n" "$1"
  log "$1"
}

ok() {
  printf "${GREEN}OK:${RESET} %s\n" "$1"
  log "OK: $1"
}

warn() {
  printf "${YELLOW}AVISO:${RESET} %s\n" "$1"
  log "AVISO: $1"
}

fail() {
  printf "${RED}ERRO:${RESET} %s\n" "$1" >&2
  log "ERRO: $1"
  exit 1
}

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    fail "execute como root: sudo bash install-dns.sh"
  fi
}

detect_os() {
  if [[ ! -r /etc/os-release ]]; then
    fail "nao foi possivel detectar o sistema operacional"
  fi

  # shellcheck disable=SC1091
  source /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_VERSION="${VERSION_ID:-unknown}"

  case "$OS_ID:$OS_VERSION" in
    debian:12|debian:11|ubuntu:22.04|ubuntu:24.04)
      ok "sistema detectado: ${PRETTY_NAME:-$OS_ID $OS_VERSION}"
      ;;
    *)
      warn "sistema nao homologado: ${PRETTY_NAME:-$OS_ID $OS_VERSION}"
      warn "recomendado: Debian 12. Debian 11 e Ubuntu LTS tambem costumam funcionar."
      ;;
  esac
}

pause() {
  read -rp "Pressione ENTER para continuar..."
}

ask_default() {
  local prompt="$1"
  local default="$2"
  local value

  read -rp "$prompt [$default]: " value
  printf '%s' "${value:-$default}"
}

ask_yes_no() {
  local prompt="$1"
  local default="${2:-s}"
  local answer

  while true; do
    read -rp "$prompt [s/n] (padrao: $default): " answer
    answer="${answer:-$default}"
    case "$answer" in
      s|S|sim|SIM|y|Y|yes|YES) return 0 ;;
      n|N|nao|NAO|não|NÃO|no|NO) return 1 ;;
      *) echo "Responda s ou n." ;;
    esac
  done
}

backup_file() {
  local file="$1"
  local stamp
  stamp="$(date '+%Y%m%d-%H%M%S')"
  local dest="${BACKUP_ROOT}/${stamp}${file}"

  if [[ -e "$file" ]]; then
    mkdir -p "$(dirname "$dest")"
    cp -a "$file" "$dest"
    ok "backup criado: $dest"
  fi
}

write_file() {
  local file="$1"
  local mode="${2:-0644}"
  local tmp
  tmp="$(mktemp)"
  cat > "$tmp"
  backup_file "$file"
  install -m "$mode" -o root -g root "$tmp" "$file"
  rm -f "$tmp"
  ok "arquivo atualizado: $file"
}

install_packages() {
  info "atualizando indice de pacotes"
  apt-get update

  info "instalando dependencias principais"
  apt-get install -y \
    bind9 bind9-utils bind9-dnsutils dnsutils \
    curl ca-certificates lsb-release python3 \
    fail2ban nftables logrotate

  systemctl enable named || systemctl enable bind9 || true
  ok "pacotes instalados"
}

configure_limits() {
  local nofile
  nofile="$(ask_default "Limite de arquivos abertos para o BIND" "1048576")"

  mkdir -p /etc/systemd/system/named.service.d /etc/systemd/system/bind9.service.d

  write_file "/etc/systemd/system/named.service.d/override.conf" 0644 <<EOF
[Service]
LimitNOFILE=${nofile}
EOF

  write_file "/etc/systemd/system/bind9.service.d/override.conf" 0644 <<EOF
[Service]
LimitNOFILE=${nofile}
EOF

  write_file "/etc/sysctl.d/99-dns-installer.conf" 0644 <<'EOF'
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 250000
net.ipv4.ip_local_port_range = 1024 65000
net.ipv4.udp_mem = 65536 131072 262144
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
EOF

  sysctl --system >/dev/null || warn "nao foi possivel aplicar todos os parametros sysctl agora"
  systemctl daemon-reload
  ok "limites e sysctl aplicados"
}

configure_recursive() {
  local listen_v4 listen_v6 acl denied_acl networks self_addresses forwarders cache_size recursive_clients clients_per_query
  local fetches_per_server fetches_per_zone query_acl

  listen_v4="$(ask_default "IPv4 para escutar DNS" "any")"
  listen_v6="$(ask_default "IPv6 para escutar DNS" "any")"
  networks="$(ask_default "Redes autorizadas para recursao, separadas por ;" "127.0.0.1; ::1; 10.0.0.0/8; 172.16.0.0/12; 192.168.0.0/16; 2001:db8:abcd::/48")"
  self_addresses="$(ask_default "Enderecos/VIPs do proprio DNS para bloquear em respostas externas, separados por ;" "127.0.0.0/8; ::1/128")"
  forwarders="$(ask_default "Forwarders opcionais, separados por ; (vazio = sem forwarders)" "")"
  cache_size="$(ask_default "Tamanho maximo do cache" "1024m")"
  recursive_clients="$(ask_default "recursive-clients" "20000")"
  clients_per_query="$(ask_default "clients-per-query" "100")"
  fetches_per_server="$(ask_default "fetches-per-server" "1000")"
  fetches_per_zone="$(ask_default "fetches-per-zone" "1000")"

  if ask_yes_no "Este mesmo servidor tambem respondera zonas autoritativas publicas?" "n"; then
    query_acl="any"
  else
    query_acl="redes-confiaveis"
  fi

  acl=""
  IFS=';' read -ra nets <<< "$networks"
  for net in "${nets[@]}"; do
    net="$(echo "$net" | xargs)"
    [[ -n "$net" ]] && acl+="  ${net};"$'\n'
  done

  denied_acl=""
  IFS=';' read -ra self_ips <<< "$self_addresses"
  for self_ip in "${self_ips[@]}"; do
    self_ip="$(echo "$self_ip" | xargs)"
    [[ -n "$self_ip" ]] && denied_acl+="  ${self_ip};"$'\n'
  done

  local forwarders_block=""
  if [[ -n "$forwarders" ]]; then
    forwarders_block="forwarders {
"
    IFS=';' read -ra fws <<< "$forwarders"
    for fw in "${fws[@]}"; do
      fw="$(echo "$fw" | xargs)"
      [[ -n "$fw" ]] && forwarders_block+="    ${fw};
"
    done
    forwarders_block+="  };
  forward only;"
  fi

  write_file "${CONF_DIR}/named.conf.options" 0644 <<EOF
acl "redes-confiaveis" {
${acl}};

acl "enderecos-do-proprio-dns" {
${denied_acl}};

options {
  directory "/var/cache/bind";

  listen-on { ${listen_v4}; };
  listen-on-v6 { ${listen_v6}; };

  recursion yes;
  allow-recursion { redes-confiaveis; };
  allow-query { ${query_acl}; };
  allow-query-cache { redes-confiaveis; };
  allow-transfer { none; };

  dnssec-validation auto;
  auth-nxdomain no;
  minimal-responses yes;
  deny-answer-addresses { enderecos-do-proprio-dns; };
  edns-udp-size 1232;
  max-udp-size 1232;
  prefetch 2 9;
  rate-limit {
    responses-per-second 20;
    window 5;
  };

  max-cache-size ${cache_size};
  recursive-clients ${recursive_clients};
  clients-per-query ${clients_per_query};
  max-clients-per-query 500;
  fetches-per-server ${fetches_per_server} fail;
  fetches-per-zone ${fetches_per_zone} fail;

  version "DNS";
  hostname none;
  server-id none;

  ${forwarders_block}
};
EOF

  restart_bind
}

configure_authoritative_zone() {
  local domain ns hostmaster ns_ip ns_ipv6 serial add_ipv6
  domain="$(ask_default "Dominio da zona autoritativa" "example.com")"
  ns="$(ask_default "Hostname do nameserver" "ns1.${domain}.")"
  hostmaster="$(ask_default "E-mail tecnico em formato DNS" "hostmaster.${domain}.")"
  ns_ip="$(ask_default "IPv4 do nameserver" "192.0.2.10")"
  ns_ipv6="$(ask_default "IPv6 do nameserver, vazio para nao criar AAAA" "2001:db8::10")"
  serial="$(date '+%Y%m%d01')"
  add_ipv6=""
  if [[ -n "$ns_ipv6" ]]; then
    add_ipv6="${ns} IN AAAA ${ns_ipv6}
@      IN AAAA ${ns_ipv6}
www    IN AAAA ${ns_ipv6}"
  fi

  mkdir -p "${CONF_DIR}/zones"

  if ! grep -q "zone \"${domain}\"" "${CONF_DIR}/named.conf.local" 2>/dev/null; then
    backup_file "${CONF_DIR}/named.conf.local"
    cat >> "${CONF_DIR}/named.conf.local" <<EOF

zone "${domain}" {
  type master;
  file "${CONF_DIR}/zones/db.${domain}";
  allow-transfer { none; };
};
EOF
    ok "zona adicionada em ${CONF_DIR}/named.conf.local"
  else
    warn "zona ${domain} ja existe em ${CONF_DIR}/named.conf.local"
  fi

  write_file "${CONF_DIR}/zones/db.${domain}" 0644 <<EOF
\$TTL 3600
@ IN SOA ${ns} ${hostmaster} (
  ${serial} ; serial
  3600       ; refresh
  900        ; retry
  1209600    ; expire
  300        ; negative cache
)

@      IN NS ${ns}
${ns} IN A  ${ns_ip}
@      IN A  ${ns_ip}
www    IN A  ${ns_ip}
${add_ipv6}
EOF

  named-checkzone "$domain" "${CONF_DIR}/zones/db.${domain}"
  restart_bind
}

configure_authoritative_only_options() {
  local listen_v4 listen_v6
  listen_v4="$(ask_default "IPv4 para escutar DNS autoritativo" "any")"
  listen_v6="$(ask_default "IPv6 para escutar DNS autoritativo" "any")"

  write_file "${CONF_DIR}/named.conf.options" 0644 <<EOF
options {
  directory "/var/cache/bind";

  listen-on { ${listen_v4}; };
  listen-on-v6 { ${listen_v6}; };

  recursion no;
  allow-query { any; };
  allow-query-cache { none; };
  allow-recursion { none; };
  allow-transfer { none; };

  minimal-responses yes;
  auth-nxdomain no;
  edns-udp-size 1232;
  max-udp-size 1232;
  rate-limit {
    responses-per-second 20;
    window 5;
  };

  version "DNS";
  hostname none;
  server-id none;
};
EOF

  restart_bind
}

configure_reverse_zone() {
  local reverse_zone ns hostmaster network_prefix start_host end_host ptr_domain serial zone_file
  reverse_zone="$(ask_default "Zona reversa IPv4 (ex: 2.0.192.in-addr.arpa para 192.0.2.0/24)" "2.0.192.in-addr.arpa")"
  ns="$(ask_default "Hostname do nameserver" "ns1.example.com.")"
  hostmaster="$(ask_default "E-mail tecnico em formato DNS" "hostmaster.example.com.")"
  network_prefix="$(ask_default "Prefixo IPv4 dos hosts, sem o ultimo octeto" "192.0.2")"
  start_host="$(ask_default "Primeiro ultimo-octeto para gerar PTR" "1")"
  end_host="$(ask_default "Ultimo ultimo-octeto para gerar PTR" "10")"
  ptr_domain="$(ask_default "Dominio base dos PTRs" "clientes.example.com")"
  serial="$(date '+%Y%m%d01')"
  zone_file="${CONF_DIR}/zones/db.${reverse_zone}"

  if ! [[ "$start_host" =~ ^[0-9]+$ && "$end_host" =~ ^[0-9]+$ ]]; then
    fail "inicio e fim precisam ser numeros entre 0 e 255"
  fi

  if (( start_host < 0 || start_host > 255 || end_host < 0 || end_host > 255 || start_host > end_host )); then
    fail "faixa invalida. Use valores de 0 a 255 e inicio menor ou igual ao fim"
  fi

  mkdir -p "${CONF_DIR}/zones"

  if ! grep -q "zone \"${reverse_zone}\"" "${CONF_DIR}/named.conf.local" 2>/dev/null; then
    backup_file "${CONF_DIR}/named.conf.local"
    cat >> "${CONF_DIR}/named.conf.local" <<EOF

zone "${reverse_zone}" {
  type master;
  file "${zone_file}";
  allow-transfer { none; };
};
EOF
    ok "zona reversa adicionada em ${CONF_DIR}/named.conf.local"
  else
    warn "zona reversa ${reverse_zone} ja existe em ${CONF_DIR}/named.conf.local"
  fi

  local tmp
  tmp="$(mktemp)"
  cat > "$tmp" <<EOF
\$TTL 3600
@ IN SOA ${ns} ${hostmaster} (
  ${serial} ; serial
  3600       ; refresh
  900        ; retry
  1209600    ; expire
  300        ; negative cache
)

@ IN NS ${ns}
EOF

  local i
  for (( i=start_host; i<=end_host; i++ )); do
    printf '%s IN PTR host-%s-%s.%s.\n' "$i" "${network_prefix//./-}" "$i" "$ptr_domain" >> "$tmp"
  done

  backup_file "$zone_file"
  install -m 0644 -o root -g root "$tmp" "$zone_file"
  rm -f "$tmp"

  named-checkzone "$reverse_zone" "$zone_file"
  restart_bind
}

configure_ipv6_reverse_zone() {
  local prefix ns hostmaster ptr_entries serial reverse_zone zone_file tmp

  if ! command -v python3 >/dev/null 2>&1; then
    fail "python3 e necessario para calcular zona reversa IPv6 com seguranca. Rode a instalacao de dependencias primeiro."
  fi

  prefix="$(ask_default "Prefixo IPv6 delegado (ex: 2001:db8:abcd::/48)" "2001:db8:abcd::/48")"
  ns="$(ask_default "Hostname do nameserver" "ns1.example.com.")"
  hostmaster="$(ask_default "E-mail tecnico em formato DNS" "hostmaster.example.com.")"
  ptr_entries="$(ask_default "PTRs IPv6 separados por ; no formato IPv6=hostname." "2001:db8:abcd::10=host-10.example.com.; 2001:db8:abcd::20=host-20.example.com.")"
  serial="$(date '+%Y%m%d01')"

  reverse_zone="$(python3 - "$prefix" <<'PY'
import ipaddress
import sys

net = ipaddress.IPv6Network(sys.argv[1], strict=False)
if net.prefixlen % 4:
    raise SystemExit("ERRO: prefixo IPv6 precisa estar em fronteira de nibble: /32, /36, /40, /44, /48, /52, /56, /60, /64...")
nibbles = net.network_address.exploded.replace(":", "")[: net.prefixlen // 4]
print(".".join(reversed(nibbles)) + ".ip6.arpa")
PY
)"

  zone_file="${CONF_DIR}/zones/db.${reverse_zone}"
  mkdir -p "${CONF_DIR}/zones"

  if ! grep -q "zone \"${reverse_zone}\"" "${CONF_DIR}/named.conf.local" 2>/dev/null; then
    backup_file "${CONF_DIR}/named.conf.local"
    cat >> "${CONF_DIR}/named.conf.local" <<EOF

zone "${reverse_zone}" {
  type master;
  file "${zone_file}";
  allow-transfer { none; };
};
EOF
    ok "zona reversa IPv6 adicionada em ${CONF_DIR}/named.conf.local"
  else
    warn "zona reversa IPv6 ${reverse_zone} ja existe em ${CONF_DIR}/named.conf.local"
  fi

  tmp="$(mktemp)"
  cat > "$tmp" <<EOF
\$TTL 3600
@ IN SOA ${ns} ${hostmaster} (
  ${serial} ; serial
  3600       ; refresh
  900        ; retry
  1209600    ; expire
  300        ; negative cache
)

@ IN NS ${ns}
EOF

  python3 - "$prefix" "$reverse_zone" "$ptr_entries" >> "$tmp" <<'PY'
import ipaddress
import sys

net = ipaddress.IPv6Network(sys.argv[1], strict=False)
zone = sys.argv[2].rstrip(".")
entries = sys.argv[3]

for raw in entries.split(";"):
    raw = raw.strip()
    if not raw:
        continue
    if "=" not in raw:
        raise SystemExit(f"entrada invalida: {raw}. Use IPv6=hostname.")
    addr_text, host = [part.strip() for part in raw.split("=", 1)]
    addr = ipaddress.IPv6Address(addr_text)
    if addr not in net:
        raise SystemExit(f"{addr} nao pertence ao prefixo {net}")
    if not host.endswith("."):
        host += "."
    full = ".".join(reversed(addr.exploded.replace(":", ""))) + ".ip6.arpa"
    suffix = "." + zone
    owner = full[:-len(suffix)] if full.endswith(suffix) else full
    owner = owner.rstrip(".") or "@"
    print(f"{owner} IN PTR {host}")
PY

  backup_file "$zone_file"
  install -m 0644 -o root -g root "$tmp" "$zone_file"
  rm -f "$tmp"

  named-checkzone "$reverse_zone" "$zone_file"
  restart_bind
}

configure_rpz() {
  local zone_file="${CONF_DIR}/zones/db.rpz.local"
  mkdir -p "${CONF_DIR}/zones"

  if ! grep -q 'zone "rpz.local"' "${CONF_DIR}/named.conf.local" 2>/dev/null; then
    backup_file "${CONF_DIR}/named.conf.local"
    cat >> "${CONF_DIR}/named.conf.local" <<EOF

zone "rpz.local" {
  type master;
  file "${zone_file}";
  allow-query { none; };
};
EOF
    ok "zona RPZ adicionada"
  fi

  if [[ -f "${CONF_DIR}/named.conf.options" ]] && ! grep -q "response-policy" "${CONF_DIR}/named.conf.options" 2>/dev/null; then
    backup_file "${CONF_DIR}/named.conf.options"
    perl -0pi -e 's/\n};\s*$/\n  response-policy { zone "rpz.local"; };\n};\n/' "${CONF_DIR}/named.conf.options" \
      || warn "nao foi possivel ativar response-policy automaticamente em ${CONF_DIR}/named.conf.options"
    ok "response-policy ativada em ${CONF_DIR}/named.conf.options"
  fi

  write_file "$zone_file" 0644 <<'EOF'
$TTL 300
@ IN SOA localhost. root.localhost. (
  2026050801 ; serial
  300        ; refresh
  300        ; retry
  604800     ; expire
  300        ; minimum
)
@ IN NS localhost.

; Exemplos:
; dominio-bloqueado.com CNAME .
; *.dominio-bloqueado.com CNAME .
EOF

  named-checkzone rpz.local "$zone_file"
  restart_bind
}

configure_fail2ban() {
  write_file "/etc/fail2ban/filter.d/bind-dns-installer.conf" 0644 <<'EOF'
[Definition]
failregex = ^.*client @.* <HOST>#.* query \(cache\) denied.*$
            ^.*client @.* <HOST>#.* denied.*$
ignoreregex =
EOF

  write_file "/etc/fail2ban/jail.d/bind-dns-installer.local" 0644 <<'EOF'
[bind-dns-installer]
enabled = true
filter = bind-dns-installer
logpath = /var/log/syslog
maxretry = 30
findtime = 600
bantime = 3600
backend = systemd
EOF

  systemctl enable fail2ban
  systemctl restart fail2ban
  ok "fail2ban configurado"
}

configure_firewall() {
  local ssh_port allow_admin allow_admin_v6
  ssh_port="$(ask_default "Porta SSH para manter liberada" "22")"
  allow_admin="$(ask_default "Rede administrativa IPv4 para SSH" "0.0.0.0/0")"
  allow_admin_v6="$(ask_default "Rede administrativa IPv6 para SSH" "::/0")"

  write_file "/etc/nftables.conf" 0755 <<EOF
#!/usr/sbin/nft -f
flush ruleset

table inet filter {
  chain input {
    type filter hook input priority 0;
    policy drop;

    ct state established,related accept
    iif lo accept
    ip protocol icmp accept
    ip6 nexthdr icmpv6 accept

    tcp dport ${ssh_port} ip saddr ${allow_admin} accept
    tcp dport ${ssh_port} ip6 saddr ${allow_admin_v6} accept
    udp dport 53 accept
    tcp dport 53 accept

    counter drop
  }

  chain forward {
    type filter hook forward priority 0;
    policy drop;
  }

  chain output {
    type filter hook output priority 0;
    policy accept;
  }
}
EOF

  nft -c -f /etc/nftables.conf
  systemctl enable nftables
  systemctl restart nftables
  ok "nftables configurado"
}

configure_zabbix_agent() {
  if ! command -v zabbix_agentd >/dev/null 2>&1; then
    warn "zabbix-agent nao esta instalado. Instale pelo repositorio oficial da sua versao do Debian/Ubuntu."
    return
  fi

  write_file "/etc/zabbix/zabbix_agentd.d/bind9.conf" 0644 <<'EOF'
UserParameter=bind9.status,systemctl is-active named || systemctl is-active bind9
UserParameter=bind9.version,named -v
UserParameter=bind9.stats[*],rndc stats >/dev/null 2>&1 && grep -m1 "$1" /var/cache/bind/named.stats
EOF

  systemctl restart zabbix-agent || systemctl restart zabbix-agent2 || true
  ok "parametros do Zabbix criados"
}

validate_bind() {
  named-checkconf

  if systemctl list-unit-files | grep -q '^named.service'; then
    systemctl status named --no-pager
  else
    systemctl status bind9 --no-pager
  fi
}

restart_bind() {
  named-checkconf
  if systemctl list-unit-files | grep -q '^named.service'; then
    systemctl restart named
    systemctl enable named
  else
    systemctl restart bind9
    systemctl enable bind9
  fi
  ok "BIND reiniciado e validado"
}

show_status() {
  echo
  echo "Servico:"
  if systemctl list-unit-files | grep -q '^named.service'; then
    systemctl --no-pager --full status named || true
  else
    systemctl --no-pager --full status bind9 || true
  fi

  echo
  echo "Teste local:"
  dig @127.0.0.1 google.com +short || true
}

full_install_wizard() {
  install_packages
  configure_limits

  if ask_yes_no "Configurar DNS recursivo/cache?" "s"; then
    configure_recursive
  fi

  if ask_yes_no "Aplicar perfil autoritativo-only com recursao desativada?" "n"; then
    configure_authoritative_only_options
  fi

  if ask_yes_no "Criar uma zona autoritativa exemplo/real?" "n"; then
    configure_authoritative_zone
  fi

  if ask_yes_no "Criar uma zona reversa IPv4?" "n"; then
    configure_reverse_zone
  fi

  if ask_yes_no "Criar uma zona reversa IPv6?" "n"; then
    configure_ipv6_reverse_zone
  fi

  if ask_yes_no "Criar zona RPZ para bloqueios?" "n"; then
    configure_rpz
  fi

  if ask_yes_no "Configurar Fail2ban?" "s"; then
    configure_fail2ban
  fi

  if ask_yes_no "Configurar nftables liberando DNS?" "s"; then
    configure_firewall
  fi

  if ask_yes_no "Adicionar parametros para Zabbix Agent, se instalado?" "n"; then
    configure_zabbix_agent
  fi

  show_status
}

menu() {
  while true; do
    clear
    cat <<'EOF'
Instalador interativo de DNS com BIND9

1) Instalacao completa guiada
2) Instalar dependencias
3) Configurar DNS recursivo/cache
4) Aplicar perfil autoritativo-only
5) Criar zona autoritativa
6) Criar zona reversa IPv4
7) Criar zona reversa IPv6
8) Criar zona RPZ
9) Aplicar limites e sysctl
10) Configurar Fail2ban
11) Configurar nftables
12) Configurar Zabbix Agent
13) Validar configuracao
14) Mostrar status/teste
0) Sair
EOF
    echo
    read -rp "Escolha uma opcao: " opt
    case "$opt" in
      1) full_install_wizard; pause ;;
      2) install_packages; pause ;;
      3) configure_recursive; pause ;;
      4) configure_authoritative_only_options; pause ;;
      5) configure_authoritative_zone; pause ;;
      6) configure_reverse_zone; pause ;;
      7) configure_ipv6_reverse_zone; pause ;;
      8) configure_rpz; pause ;;
      9) configure_limits; pause ;;
      10) configure_fail2ban; pause ;;
      11) configure_firewall; pause ;;
      12) configure_zabbix_agent; pause ;;
      13) validate_bind; pause ;;
      14) show_status; pause ;;
      0) exit 0 ;;
      *) echo "Opcao invalida"; sleep 1 ;;
    esac
  done
}

main() {
  need_root
  touch "$LOG_FILE"
  chmod 0600 "$LOG_FILE"
  detect_os
  menu
}

main "$@"
