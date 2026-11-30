#!/bin/sh
# byedpi + hev-socks5-tunnel: entrypoint с поддержкой IPv4 и IPv6
#
# Переменные окружения:
#   TUN              имя tun-интерфейса                       (tun0)
#   MTU              MTU tun-интерфейса                       (9000)
#   IPV4             IPv4-адрес tun                           (198.18.0.1)
#   IPV6             IPv6-адрес tun                           (fc00::1, если IPv6 включён)
#   IPV6_MODE        auto | on | off                          (auto)
#                    auto - IPv6 включается, если у WAN_IF есть IPv6-шлюз
#                    on   - то же, но с предупреждением, если шлюза нет
#                    off  - IPv6 не используется
#   WAN_IF           интерфейс контейнера (veth)              (eth0)
#   GATEWAY          IPv4-шлюз                                (из default-маршрута WAN_IF)
#   GATEWAY6         IPv6-шлюз                                (из default-маршрута WAN_IF)
#   EXCLUDE4         IPv4-сети, которые не идут в туннель     (RFC1918)
#   EXCLUDE6         IPv6-сети, которые не идут в туннель     (fc00::/7 - ULA)
#   MARK             fwmark сокетов hev-socks5-tunnel         (438)
#   SOCKS5_UDP_MODE  udp | tcp                                (udp)
#   LOG_LEVEL        debug | info | warn | error              (warn)
#   OTHER_ROUTE      произвольные команды, дописываются в конец route.sh
#                    (можно указывать и "ip -6 route ..." )

TUN="${TUN:-tun0}"
MTU="${MTU:-9000}"
IPV4="${IPV4:-198.18.0.1}"
IPV6="${IPV6:-}"
IPV6_MODE="${IPV6_MODE:-auto}"

WAN_IF="${WAN_IF:-eth0}"
MARK="${MARK:-438}"

SOCKS5_UDP_MODE="${SOCKS5_UDP_MODE:-udp}"
OTHER_ROUTE="${OTHER_ROUTE:-}"
LOG_LEVEL="${LOG_LEVEL:-warn}"

EXCLUDE4="${EXCLUDE4:-10.0.0.0/8 172.16.0.0/12 192.168.0.0/16}"
EXCLUDE6="${EXCLUDE6:-fc00::/7}"

# uid процесса ciadpi: его исходящие соединения идут мимо туннеля
BYPASS_UID="${BYPASS_UID:-1000}"
# таблица для трафика самого ciadpi (в обход туннеля)
TABLE_BYPASS="${TABLE_BYPASS:-110}"
# таблица для ответов, вышедших из tun (обратно клиентам в LAN)
TABLE_REPLY="${TABLE_REPLY:-111}"

HS5T_CONF="${HS5T_CONF:-/hs5t.yml}"
ROUTE_SCRIPT="${ROUTE_SCRIPT:-/route.sh}"

# Первый "via" из default-маршрута указанного семейства на WAN_IF
default_gw() {
  ip "$1" route show default dev "$WAN_IF" 2>/dev/null |
    awk '{for (i = 1; i <= NF; i++) if ($i == "via") { print $(i + 1); exit }}'
}

GATEWAY="${GATEWAY:-$(default_gw -4)}"
GATEWAY6="${GATEWAY6:-$(default_gw -6)}"

ipv6_available() {
  [ -e /proc/net/if_inet6 ] || return 1
  [ "$(cat "/proc/sys/net/ipv6/conf/${WAN_IF}/disable_ipv6" 2>/dev/null)" = "1" ] && return 1
  return 0
}

# Решаем, включать ли IPv6. Без IPv6-шлюза включать нельзя:
# трафик ciadpi ушёл бы обратно в туннель и зациклился.
ENABLE6=0
case "$IPV6_MODE" in
  off|no|false|0) ;;
  *)
    if ! ipv6_available; then
      [ "$IPV6_MODE" = "on" ] && echo "WARN: IPv6 отключён в ядре/на ${WAN_IF}, IPv6 не используется"
    elif [ -z "$GATEWAY6" ]; then
      [ "$IPV6_MODE" = "on" ] && echo "WARN: нет IPv6-шлюза на ${WAN_IF} (задайте gateway6 у veth или GATEWAY6), IPv6 не используется"
    else
      ENABLE6=1
    fi
    ;;
esac

if [ "$ENABLE6" = "1" ]; then
  IPV6="${IPV6:-fc00::1}"
else
  IPV6=""
fi

# Контейнер работает как маршрутизатор: нужен форвардинг
enable_forwarding() {
  set_sysctl /proc/sys/net/ipv4/ip_forward
  [ "$ENABLE6" = "1" ] && set_sysctl /proc/sys/net/ipv6/conf/all/forwarding
}

set_sysctl() {
  [ "$(cat "$1" 2>/dev/null)" = "1" ] && return 0
  echo 1 > "$1" 2>/dev/null
  [ "$(cat "$1" 2>/dev/null)" = "1" ] || echo "WARN: не удалось включить $1, форвардинг может не работать"
}

# Ждём окончания DAD, иначе первые IPv6-соединения ciadpi не уйдут
wait_dad() {
  i=0
  while [ $i -lt 10 ] && ip -6 addr show dev "$WAN_IF" tentative 2>/dev/null | grep -q inet6; do
    sleep 1
    i=$((i + 1))
  done
}

config_file() {
  {
    echo "misc:"
    echo "  log-level: '${LOG_LEVEL}'"
    echo "tunnel:"
    echo "  name: '${TUN}'"
    echo "  mtu: ${MTU}"
    echo "  ipv4: '${IPV4}'"
    [ -n "$IPV6" ] && echo "  ipv6: '${IPV6}'"
    echo "  post-up-script: '${ROUTE_SCRIPT}'"
    echo "socks5:"
    echo "  address: '127.0.0.1'"
    echo "  port: 1080"
    echo "  udp: '${SOCKS5_UDP_MODE}'"
    echo "  mark: ${MARK}"
  } > "$HS5T_CONF"
}

# Генерирует правила для одного семейства адресов.
# $1 - -4|-6, $2 - шлюз, $3 - маршрут по умолчанию в tun, $4 - исключения
route_family() {
  fam="$1"; gw="$2"; tun_default="$3"; excludes="$4"
  cat << EOF

# ---- ip ${fam} ----
# трафик ciadpi (uid ${BYPASS_UID}) идёт напрямую через ${WAN_IF}
ip ${fam} rule del pref 28000 2>/dev/null
ip ${fam} rule add from all uidrange ${BYPASS_UID}-${BYPASS_UID} lookup ${TABLE_BYPASS} pref 28000
ip ${fam} route flush table ${TABLE_BYPASS} 2>/dev/null
ip ${fam} route add default via ${gw} dev ${WAN_IF} metric 50 table ${TABLE_BYPASS}
# страховка: если шлюз пропадёт, ciadpi не должен уйти в туннель
ip ${fam} route add unreachable default metric 100 table ${TABLE_BYPASS}

# ответы, вышедшие из ${TUN}, возвращаем клиентам через ${WAN_IF}
# (для IPv6 клиенты обычно имеют глобальные адреса, исключениями их не покрыть)
ip ${fam} rule del pref 27000 2>/dev/null
ip ${fam} rule add iif ${TUN} lookup ${TABLE_REPLY} pref 27000
ip ${fam} route flush table ${TABLE_REPLY} 2>/dev/null
ip ${fam} route add default via ${gw} dev ${WAN_IF} table ${TABLE_REPLY}

# основной маршрут - в туннель, резервный - через шлюз
while ip ${fam} route del default 2>/dev/null; do :; done
ip ${fam} route add ${tun_default} metric 1
ip ${fam} route add default via ${gw} dev ${WAN_IF} metric 10
EOF
  echo "# локальные сети - мимо туннеля"
  for net in $excludes; do
    echo "ip ${fam} route add ${net} via ${gw} dev ${WAN_IF}"
  done
}

config_route() {
  {
    echo "#!/bin/sh"
    echo "# сгенерировано entrypoint.sh"
    route_family -4 "$GATEWAY" "default via ${IPV4} dev ${TUN}" "$EXCLUDE4"
    if [ "$ENABLE6" = "1" ]; then
      route_family -6 "$GATEWAY6" "default dev ${TUN}" "$EXCLUDE6"
    fi
    echo
    echo "# OTHER_ROUTE"
    echo "${OTHER_ROUTE}"
    echo
    echo "echo 1 > /success"
  } > "$ROUTE_SCRIPT"
  chmod +x "$ROUTE_SCRIPT"
}

run() {
  if [ -z "$GATEWAY" ]; then
    echo "ERROR: не найден IPv4-шлюз на ${WAN_IF} (задайте gateway у veth или GATEWAY)"
    return 1
  fi

  enable_forwarding
  [ "$ENABLE6" = "1" ] && wait_dad
  config_file
  config_route

  echo "ByeDPI v.$(ciadpi --version)"
  echo "hev-socks5-tunnel $(hev-socks5-tunnel --version | head -n 2 | tail -n 1)"
  echo "IPv4: gw ${GATEWAY}, tun ${IPV4}"
  if [ "$ENABLE6" = "1" ]; then
    echo "IPv6: gw ${GATEWAY6}, tun ${IPV6}"
  else
    echo "IPv6: выключен"
  fi

  hev-socks5-tunnel "$HS5T_CONF" &
  su - ciadpi -c "ciadpi $*"
}

run "$@" || exit 1