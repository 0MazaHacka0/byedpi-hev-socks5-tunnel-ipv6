### [Pull from Docker Hub](https://hub.docker.com/r/atomicpowerman/byedpi-hev-socks5-tunnel-ipv6)

ByeDPI + hev-socks5-tunnel в одном контейнере: весь трафик, пришедший в контейнер, заворачивается в tun → SOCKS5 → ByeDPI. Поддерживаются **IPv4 и IPv6**.

Основное отличие от оригинального проекта [wiktorbgu/byedpi-hev-socks5-tunnel](https://github.com/wiktorbgu/byedpi-hev-socks5-tunnel) только в наличии поддержки IPv6

Подробная инструкция настройки Mikrotik: [habr.ru](https://habr.com/ru/articles/838452/) или [web.archive.org](https://web.archive.org/web/*/https://habr.com/ru/articles/838452/) (на обоих ресурсах доступно только из-за границы).

---

## Переменные окружения

| Переменная | По умолчанию | Описание |
|---|---|---|
| `IPV6_MODE` | `auto` | `auto` — IPv6 включается, если у `eth0` есть IPv6-шлюз; `on` — то же, но с предупреждением в логе, если шлюза нет; `off` — только IPv4 |
| `IPV6` | `fc00::1` | IPv6-адрес tun-интерфейса |
| `IPV4` | `198.18.0.1` | IPv4-адрес tun-интерфейса |
| `GATEWAY` / `GATEWAY6` | из маршрутов `eth0` | шлюз контейнера (обычно берётся из `gateway`/`gateway6` veth) |
| `EXCLUDE4` | `10.0.0.0/8 172.16.0.0/12 192.168.0.0/16` | сети IPv4 мимо туннеля |
| `EXCLUDE6` | `fc00::/7` | сети IPv6 мимо туннеля |
| `WAN_IF` | `eth0` | интерфейс контейнера |
| `TUN`, `MTU`, `MARK` | `tun0`, `9000`, `438` | параметры hev-socks5-tunnel |
| `SOCKS5_UDP_MODE` | `udp` | `udp` или `tcp` |
| `LOG_LEVEL` | `warn` | уровень логов hev-socks5-tunnel |
| `OTHER_ROUTE` | — | произвольные команды в конец `route.sh` (можно `ip -6 route ...`) |

Что делает `entrypoint.sh` для каждого семейства (IPv4 и, если есть шлюз, IPv6):

- исходящий трафик самого ByeDPI (uid 1000) идёт напрямую через `eth0` (таблица 110, с `unreachable` как страховкой от петли);
- ответы, вышедшие из `tun0`, возвращаются клиентам через `eth0` по правилу `iif tun0` (таблица 111) — это нужно для IPv6, где у клиентов глобальные адреса и исключениями их не покрыть;
- маршрут по умолчанию — в `tun0`, резервный — через шлюз;
- сети из `EXCLUDE4` / `EXCLUDE6` идут мимо туннеля;
- включается форвардинг (`ip_forward`, `ipv6/conf/all/forwarding`). Если записать sysctl не удалось, в логе будет `WARN`.

> ByeDPI по умолчанию открывает исходящие соединения с `::`, поэтому ходит и в IPv4, и в IPv6. Не указывайте в `cmd` IPv4-адрес в `-I/--conn-ip`, иначе IPv6-запросы будут отклоняться.

---

## Настройка Mikrotik (IPv4 + IPv6)

### 0. Включить контейнеры (один раз)

Должен быть установлен пакет `container`.

```
/system/device-mode/update container=yes
```
Подтвердите нажатием кнопки reset/mode или отключением питания, как попросит RouterOS.

### 1. Сеть для контейнера

Для IPv6 используется ULA-подсеть `fd00:254::/64`, наружу она уходит через NAT66 (шаг 5).

```
/interface/bridge add name=Bridge-Docker port-cost-mode=short
/ip/address add address=192.168.254.1/24 interface=Bridge-Docker
/ipv6/address add address=fd00:254::1/64 interface=Bridge-Docker advertise=no

/interface/veth add name=BYEDPI-TUN address=192.168.254.2/24,fd00:254::2/64 gateway=192.168.254.1 gateway6=fd00:254::1
/interface/bridge/port add bridge=Bridge-Docker interface=BYEDPI-TUN
```

> `Bridge-Docker` **не добавляйте** в список интерфейсов `LAN`: иначе трафик самого контейнера попадёт под mangle-правила и зациклится.

### 2. Контейнер

Замените `/usb1` на свой путь.

```
/container/config set tmpdir=/usb1/docker/pull

/container/add file=/usb1/byedpi-arm64.tar interface=BYEDPI-TUN cmd="--disorder 1 --auto=torst --tlsrec 1+s" root-dir=/usb1/docker/byedpi-hev-socks5-tunnel start-on-boot=yes logging=yes
```

Или готовый образ из Docker Hub, как раньше:

```
/container/config set registry-url=https://registry-1.docker.io tmpdir=/usb1/docker/pull
/container/add remote-image=wiktorbgu/byedpi-hev-socks5-tunnel:mikro interface=BYEDPI-TUN cmd="--disorder 1 --auto=torst --tlsrec 1+s" root-dir=/usb1/docker/byedpi-hev-socks5-tunnel-mikro start-on-boot=yes logging=yes
```

Переменные окружения не обязательны: при `gateway6` у veth IPv6 включится сам. Если нужно что-то поменять (например, выключить IPv6), задайте список переменных:

```
/container/envs add list=byedpi key=IPV6_MODE value=off
/container/set [find interface=BYEDPI-TUN] envlist=byedpi
```
(в некоторых версиях RouterOS имена параметров отличаются — проверьте `/container/envs add ?`).

### 3. Таблица маршрутизации

```
/routing/table add disabled=no fib name=dpi_mark

/ip/route add dst-address=0.0.0.0/0 gateway=192.168.254.2%Bridge-Docker routing-table=dpi_mark
/ipv6/route add dst-address=::/0 gateway=fd00:254::2%Bridge-Docker routing-table=dpi_mark
```

### 4. Заворачивание адрес-листа в туннель

```
/ip/firewall/mangle add action=mark-routing chain=prerouting comment="List DNS FWD route to byedpi tunnel" dst-address-list=za_dpi_FWD in-interface-list=LAN new-routing-mark=dpi_mark passthrough=no
/ipv6/firewall/mangle add action=mark-routing chain=prerouting comment="List DNS FWD route to byedpi tunnel" dst-address-list=za_dpi_FWD in-interface-list=LAN new-routing-mark=dpi_mark passthrough=no
```

Если адрес-лист заполняется через `/ip/dns/static` с `type=FWD` и `address-list=za_dpi_FWD`, IPv6-адреса из AAAA-ответов попадают в `/ipv6/firewall/address-list` с тем же именем. Проверка: `/ipv6/firewall/address-list print where list=za_dpi_FWD`. Если там пусто, убедитесь, что клиенты используют DNS роутера и по IPv6 (а не DNS провайдера из RA): `/ipv6/nd set [find default=yes] advertise-dns=yes` и/или `dns=` с адресом роутера.

### 5. IPv6: NAT66 и firewall

Контейнер выходит в интернет с ULA-адреса `fd00:254::2`, поэтому нужен masquerade:

```
/ipv6/firewall/nat add chain=srcnat action=masquerade src-address=fd00:254::/64 out-interface-list=WAN comment="byedpi container NAT66"
```

Стандартный IPv6-firewall (defconf) дропает forward не из `LAN`, поэтому разрешите выход контейнера в WAN перед этим правилом:

```
/ipv6/firewall/filter add chain=forward action=accept in-interface=Bridge-Docker out-interface-list=WAN comment="byedpi container -> WAN" place-before=[find comment="defconf: drop everything else not coming from LAN"]
```
Если такого правила нет, уберите `place-before=...`, но разместите правило выше ваших запрещающих правил в `forward`.

Для IPv4 ничего добавлять не нужно, если уже есть обычный masquerade на WAN.

### 6. Если включён FastTrack (необязательно)

Fasttrack-пакеты проходят мимо mangle, и часть соединений может уйти мимо туннеля. Надёжнее маркировать соединение и не fasttrack-ать его (вместо правила из шага 4; для `/ip` — аналогично):

```
/ipv6/firewall/mangle
add chain=prerouting action=mark-connection new-connection-mark=dpi_conn connection-state=new dst-address-list=za_dpi_FWD in-interface-list=LAN passthrough=yes
add chain=prerouting action=mark-routing new-routing-mark=dpi_mark connection-mark=dpi_conn in-interface-list=LAN passthrough=no
/ipv6/firewall/filter set [find action=fasttrack-connection] connection-mark=no-mark
```

### 7. Запуск и проверка

```
/container/start [find interface=BYEDPI-TUN]
/log print where topics~"container"
```

В логе должно быть:
```
IPv4: gw 192.168.254.1, tun 198.18.0.1
IPv6: gw fd00:254::1, tun fc00::1
```
Строка `IPv6: выключен` значит, что у veth не задан `gateway6`. `WARN: не удалось включить .../forwarding` значит, что IPv6-трафик через контейнер не пойдёт.

Маршруты внутри контейнера:
```
/container/shell [find interface=BYEDPI-TUN]
ip -6 rule
ip -6 route
ip -6 route show table 110
```

С клиента в LAN: `curl -6 -I https://<заблокированный-сайт>` и `curl -4 -I https://<заблокированный-сайт>`.