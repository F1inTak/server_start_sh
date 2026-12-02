#!/usr/bin/env bash
#
# Базовая настройка/харденинг нового сервера (Debian 12+ / Ubuntu 22.04+)
# Запускать от root, лучше из консоли хостинга (VNC/SolusVM).
# Если запускаете по SSH — НЕ закрывайте текущую сессию, пока не проверите новую.

export DEBIAN_FRONTEND=noninteractive

info() { echo -e "\e[1;34m[+]\e[0m $*"; }
warn() { echo -e "\e[1;33m[!]\e[0m $*"; }
err()  { echo -e "\e[1;31m[x]\e[0m $*" >&2; }

yn() { # yn "вопрос" "y|n по умолчанию"
  local prompt="$1" default="${2:-n}" ans
  while true; do
    read -r -p "$prompt [y/n] (по умолчанию: $default): " ans
    ans="${ans:-$default}"
    case "$ans" in
      [yY]*) return 0 ;;
      [nN]*) return 1 ;;
      *) warn "Ответьте y или n" ;;
    esac
  done
}

[[ $EUID -eq 0 ]] || { err "Запустите скрипт от root (sudo ./setup.sh)"; exit 1; }
command -v apt-get >/dev/null 2>&1 || { err "Скрипт только для Debian/Ubuntu (apt)"; exit 1; }

# Флаги:  --debug  — пострасировать каждый шаг в лог (или DEBUG=1 ./setup.sh)
#         --check  — только обзор состояния машины, без изменений
#         -clean   — снести настроенное скриптом (панели, fail2ban, правила ufw, BBR)
#                    и развернуть заново по ответам на вопросы. Пользователей, их
#                    файлы и ssh-конфиг НЕ трогает (иначе есть риск отвалиться от SSH).
CHECK=no; CLEAN=no
for arg in "$@"; do
  case "$arg" in
    --debug)      DEBUG=1 ;;
    --check)      CHECK=yes ;;
    -clean|--clean) CLEAN=yes ;;
    *) warn "Неизвестный флаг: $arg" ;;
  esac
done

if [[ -n "${DEBUG:-}" ]]; then
  LOG=/root/server-setup-debug.log
  exec 2> >(tee "$LOG" >&2)
  PS4='+ $(date +%T) ${BASH_SOURCE##*/}:${LINENO}: '
  set -x
  info "Отладка включена, лог: $LOG"
fi

# --------------------------- ДИАГНОСТИКА МАШИНЫ ------------------------------
# Скрипт можно запускать повторно: сначала смотрим, что уже есть, и подстраиваем
# вопросы/дефолты. ./setup.sh --check — только этот обзор, без изменений.
HAS_XUI=no;     systemctl list-unit-files --no-legend 2>/dev/null | grep -q '^x-ui' && HAS_XUI=yes
HAS_HIDDIFY=no; { systemctl list-unit-files --no-legend 2>/dev/null | grep -q '^hiddify' || [[ -d /opt/hiddify-manager ]]; } && HAS_HIDDIFY=yes
HAS_F2B=no;     dpkg -s fail2ban &>/dev/null && HAS_F2B=yes
UFW_ACTIVE=no;  ufw status 2>/dev/null | grep -q '^Status: active' && UFW_ACTIVE=yes
BBR_ACTIVE=no;  [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" == "bbr" ]] && BBR_ACTIVE=yes
SSH_DROPIN=no;  [[ -f /etc/ssh/sshd_config.d/99-server-setup.conf ]] && SSH_DROPIN=yes

show_state() {
  info "Текущее состояние машины:"
  echo "  ssh drop-in скрипта: $( [[ $SSH_DROPIN  == yes ]] && echo "есть (перезапишется)" || echo нет )"
  echo "  ufw:                 $( [[ $UFW_ACTIVE  == yes ]] && echo включен || echo выключен )"
  echo "  3x-ui:               $( [[ $HAS_XUI     == yes ]] && echo установлен || echo не установлен )"
  echo "  Hiddify Manager:     $( [[ $HAS_HIDDIFY == yes ]] && echo установлен || echo не установлен )"
  echo "  fail2ban:            $( [[ $HAS_F2B     == yes ]] && echo установлен || echo не установлен )"
  echo "  BBR:                 $( [[ $BBR_ACTIVE  == yes ]] && echo включен || echo выключен )"
}
[[ "$CHECK" == "yes" ]] && { show_state; exit 0; }

# Сносит то, что умеет ставить скрипт, — для чистой переустановки (-clean).
# Всё терпимо к ошибкам: любой из компонентов может уже отсутствовать.
do_clean() {
  warn "РЕЖИМ CLEAN: удаляю настроенное скриптом..."
  if [[ -d /opt/hiddify-manager ]]; then
    info "Удаляю Hiddify Manager (штатный uninstall.sh с purge)..."
    # i.hiddify.com/uninstall сейчас битый, но скрипт лежит в самой установке
    bash /opt/hiddify-manager/scripts/uninstall.sh purge || {
      warn "Штатный uninstall не отработал — довожу вручную..."
      for s in $(systemctl list-unit-files --no-legend 2>/dev/null | awk '/^(hiddify|netdata)/ {print $1}'); do
        systemctl kill "$s" 2>/dev/null
        systemctl disable --now "$s" 2>/dev/null
      done
      rm -rf /opt/hiddify-manager /etc/cron.d/hiddify*
      rm -f /usr/bin/hiddify /etc/profile.d/hiddify.sh /etc/bash_completion.d/hiddify
    }
  fi
  if systemctl list-unit-files --no-legend 2>/dev/null | grep -q '^x-ui'; then
    info "Удаляю 3x-ui..."
    systemctl stop x-ui 2>/dev/null
    systemctl disable x-ui 2>/dev/null
    rm -rf /etc/systemd/system/x-ui.service.d /usr/local/x-ui
    rm -f /etc/systemd/system/x-ui.service /usr/bin/x-ui /usr/local/bin/x-ui
    # jail/filter из инсталлятора 3x-ui (наш 99-server-setup.conf снесём ниже с fail2ban)
    rm -f /etc/fail2ban/jail.d/x-ui* /etc/fail2ban/filter.d/x-ui*
    systemctl daemon-reload
  fi
  if dpkg -s fail2ban &>/dev/null; then
    info "Сношу fail2ban..."
    systemctl stop fail2ban 2>/dev/null
    apt-get purge -y fail2ban
    rm -f /etc/fail2ban/jail.d/99-server-setup.conf
  fi
  if command -v ufw &>/dev/null; then
    info "Сбрасываю ufw (ВСЕ правила, не только добавленные скриптом)..."
    ufw --force reset
  fi
  if [[ -f /etc/sysctl.d/99-bbr.conf ]]; then
    info "Отключаю BBR..."
    rm -f /etc/sysctl.d/99-bbr.conf /etc/modules-load.d/bbr.conf
    sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1
    sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1
  fi
  apt-get autoremove -y >/dev/null 2>&1
  warn "Пользователей, их файлы и ssh-конфиг не трогал; drop-in SSH ниже перезапишется по ответам."
}

# ------------------------------- ВОПРОСЫ ------------------------------------

echo "=== Базовая настройка сервера ==="
show_state
echo
read -r -p "Пользователи для создания (через запятую): " USERS_RAW
IFS=',' read -ra USERS <<< "$USERS_RAW"
for i in "${!USERS[@]}"; do
  USERS[i]="$(echo "${USERS[i]}" | xargs)" # trim пробелов
  [[ -z "${USERS[i]}" ]] && unset 'USERS[i]'
done
[[ ${#USERS[@]} -gt 0 ]] || { err "Не указано ни одного пользователя. Выйду."; exit 1; }

ADD_SUDO=no; yn "Добавить их в группу sudo?" "n" && ADD_SUDO=yes

# при повторном запуске дефолтом должен быть текущий порт, иначе Enter вернет всё на 22
CUR_SSH_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | head -1)"
DEF_SSH_PORT="${CUR_SSH_PORT:-22}"
read -r -p "SSH-порт [$DEF_SSH_PORT]: " SSH_PORT
SSH_PORT="${SSH_PORT:-$DEF_SSH_PORT}"
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) \
  || { err "Некорректный порт: $SSH_PORT"; exit 1; }

SSH_KEYS=()
ADD_KEYS=no
if yn "Прописать SSH-публичные ключи?" "n"; then
  ADD_KEYS=yes
  echo "Вставьте публичные ключи (по одному на строку, вида 'ssh-ed25519 AAAA... note')."
  echo "Пустая строка или Ctrl+D — закончить ввод."
  while IFS= read -r -p "ключ [$(( ${#SSH_KEYS[@]} + 1 ))]> " line || [[ -n "$line" ]]; do
    line="${line%$'\r'}" # на случай CRLF при копипасте
    line="$(echo "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [[ -z "$line" ]] && break
    if [[ ! "$line" =~ ^(ssh-(rsa|ed25519|dss)|ecdsa-[a-z0-9-]+|sk-(ssh-)?ed25519)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]; then
      warn "Строка не похожа на публичный ключ, пропускаю: ${line:0:40}..."
      continue
    fi
    SSH_KEYS+=("$line")
  done
  [[ ${#SSH_KEYS[@]} -eq 0 ]] && ADD_KEYS=no
fi

DISABLE_PW=no
if yn "Отключить авторизацию по паролю в SSH?" "n"; then
  if [[ ${#SSH_KEYS[@]} -eq 0 ]]; then
    warn "Ключей не добавлено — НЕ отключаю парольный вход, чтобы вы не потеряли доступ."
  else
    DISABLE_PW=yes
  fi
fi

# Выбор панели: 3x-ui и Hiddify Manager конфликтуют (Hiddify забирает 80/443
# и ломает другие панели на сервере), поэтому ставим не больше одной.
PANEL=none
echo "Какую панель установить?"
echo "  0 — не устанавливать"
echo "  1 — 3x-ui$( [[ $HAS_XUI == yes ]] && echo '      (уже установлен)' )"
echo "  2 — Hiddify Manager$( [[ $HAS_HIDDIFY == yes ]] && echo '   (уже установлен)' )"
while true; do
  read -r -p "Ваш выбор [0]: " PANEL_CHOICE
  case "${PANEL_CHOICE:-0}" in
    0) PANEL=none;    break ;;
    1) PANEL=xui;     break ;;
    2) PANEL=hiddify; break ;;
    *) warn "Выберите 0, 1 или 2" ;;
  esac
done
# переустановка живой панели = её рестарт и пересборка конфигов, делаем только по явному «y»
# (в режиме -clean панель всё равно будет снесена, поэтому не спрашиваем)
if [[ "$PANEL" == "xui" && "$HAS_XUI" == "yes" && "$CLEAN" == "no" ]]; then
  yn "3x-ui уже установлен — переустановить/обновить (панель рестартует)?" "n" || PANEL=none
fi
if [[ "$PANEL" == "hiddify" && "$HAS_HIDDIFY" == "yes" && "$CLEAN" == "no" ]]; then
  yn "Hiddify уже установлен — инсталлятор поверх обновит его (панель рестартует). Продолжить?" "n" || PANEL=none
fi
INSTALL_XUI=no;     [[ "$PANEL" == "xui"     ]] && INSTALL_XUI=yes
INSTALL_HIDDIFY=no; [[ "$PANEL" == "hiddify" ]] && INSTALL_HIDDIFY=yes

[[ "$UFW_ACTIVE" == "yes" ]] && warn "ufw уже включен — шаг только досвопит недостающие порты (дублей правил не будет)."
UFW_ENABLE=no;  yn "Применить настройки ufw?" "n" && UFW_ENABLE=yes

[[ "$HAS_F2B" == "yes" ]] && warn "fail2ban уже установлен — скрипт перезапишет лишь свой drop-in jail.d/99-server-setup.conf."
INSTALL_F2B=no; yn "Установить/настроить fail2ban (банить SSH-брутфорс)?" "$( [[ $HAS_F2B == yes ]] && echo n || echo y )" && INSTALL_F2B=yes

[[ "$BBR_ACTIVE" == "yes" ]] && warn "BBR уже включен."
ENABLE_BBR=no;  yn "Включить TCP-ботинку BBR?" "$( [[ $BBR_ACTIVE == yes ]] && echo n || echo y )" && ENABLE_BBR=yes

echo
info "Проверка:"
echo "  пользователи:   ${USERS[*]}"
echo "  группа sudo:    $ADD_SUDO"
echo "  ssh-порт:       $SSH_PORT"
echo "  ssh-ключи:      ${#SSH_KEYS[@]} шт."
echo "  откл. пароль:   $DISABLE_PW"
panel_name() { case "$1" in xui) echo "3x-ui" ;; hiddify) echo "Hiddify Manager" ;; *) echo "не ставится" ;; esac; }
echo "  панель:         $(panel_name "$PANEL")"
echo "  ufw:            $UFW_ENABLE"
echo "  fail2ban:       $INSTALL_F2B"
echo "  bbr:            $ENABLE_BBR"
echo "  clean:          $CLEAN"
echo
yn "Начать?" "y" || { info "Отменено."; exit 0; }
if [[ "$CLEAN" == "yes" ]]; then
  echo
  warn "ВНИМАНИЕ: clean-режим удалит панели ВМЕСТЕ с их настройками"
  warn "(inbound-ы, пользователи панелей, issued-ссылки), fail2ban, все правила ufw и BBR."
  read -r -p "Для продолжения введите DELETE: " CONFIRM
  [[ "$CONFIRM" == "DELETE" ]] || { info "Отменено."; exit 0; }
fi
echo

# ------------------------------- ПРИМЕНЕНИЕ ----------------------------------

info "Обновление пакетов..."
apt-get update -y
apt-get upgrade -y

info "Установка пакетов..."
apt-get install -y sudo curl git htop btop micro openssh-server ufw

# чистка старых компонентов — до установки новых, но после базовых пакетов
# (нужны systemctl/dpkg; apt уже обновлён выше)
[[ "$CLEAN" == "yes" ]] && do_clean

for user in "${USERS[@]}"; do
  if id "$user" &>/dev/null; then
    warn "Пользователь $user уже существует, пропускаю создание."
  else
    info "Создаю пользователя $user (adduser задаст пароль и данные)..."
    adduser "$user"
  fi
  if [[ "$ADD_SUDO" == "yes" ]]; then
    usermod -aG sudo "$user"
    info "Добавил $user в группу sudo."
  fi
done

if [[ ${#SSH_KEYS[@]} -gt 0 ]]; then
  for user in "${USERS[@]}" root; do
    home="$(getent passwd "$user" | cut -d: -f6)"
    [[ -n "$home" ]] || { warn "Нет домашней папки у $user, ключи не записаны."; continue; }
    install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
    touch "$home/.ssh/authorized_keys"
    for key in "${SSH_KEYS[@]}"; do
      grep -qxF "$key" "$home/.ssh/authorized_keys" || echo "$key" >> "$home/.ssh/authorized_keys"
    done
    chmod 600 "$home/.ssh/authorized_keys"
    chown -R "$user:$user" "$home/.ssh"
    info "Ключи записаны для $user."
  done
fi

info "Настройка SSH..."
mkdir -p /etc/ssh/sshd_config.d
# drop-in вместо правки /etc/ssh/sshd_config руками: он перечитывается первым
# и не ломает конфиг при следующих обновлениях openssh-server
PW_AUTH="yes"; [[ "$DISABLE_PW" == "yes" ]] && PW_AUTH="no"
cat > /etc/ssh/sshd_config.d/99-server-setup.conf <<EOF
Port $SSH_PORT
PubkeyAuthentication yes
PermitRootLogin prohibit-password
PasswordAuthentication $PW_AUTH
KbdInteractiveAuthentication no
ListenAddress 0.0.0.0
ListenAddress ::
EOF

if sshd -t 2>/dev/null; then
  # Ubuntu 24.04: ssh через ssh.socket (socket-activation) игнорирует Port и может
  # отдать только IPv6-сокет — переводим sshd в классический режим
  if systemctl is-active --quiet ssh.socket; then
    systemctl disable --now ssh.socket
    info "Отключил ssh.socket (socket-activation), sshd switching в классический режим."
  fi
  systemctl restart ssh 2>/dev/null || systemctl restart sshd
  info "SSH перезапущен на порту $SSH_PORT."
else
  err "sshd -t: ошибка в конфиге SSH, откатываю изменения и оставляю старый конфиг."
  rm -f /etc/ssh/sshd_config.d/99-server-setup.conf
  sshd -t || true
  systemctl restart ssh 2>/dev/null || systemctl restart sshd || true
fi

if [[ "$INSTALL_F2B" == "yes" ]]; then
  info "Установка fail2ban..."
  apt-get install -y fail2ban
  # свой drop-in в jail.d — не трогаем возможный пользовательский jail.local;
  # в отличие от инсталлятора 3x-ui, сам jail включаем сразу
  CLIENT_IP="${SSH_CLIENT%% *}" # если запускаем по SSH — адрес клиента, чтобы не забанить себя
  mkdir -p /etc/fail2ban/jail.d
  IGNOREIP="ignoreip = 127.0.0.1/8 ::1"
  [[ -n "$CLIENT_IP" ]] && IGNOREIP="ignoreip = 127.0.0.1/8 ::1 $CLIENT_IP"
  cat > /etc/fail2ban/jail.d/99-server-setup.conf <<EOF
[DEFAULT]
backend  = auto
$IGNOREIP

[sshd]
enabled  = true
port     = $SSH_PORT
maxretry = 5
findtime = 10m
bantime  = 24h
EOF
  systemctl enable --now fail2ban
  systemctl restart fail2ban
  info "fail2ban включен (бан после 5 неудач за 10 минут на 24ч)."
fi

if [[ "$ENABLE_BBR" == "yes" ]]; then
  info "Включение BBR..."
  modprobe tcp_bbr 2>/dev/null
  if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
    warn "В ядре нет BBR (нужен Linux 4.9+), пропускаю."
  else
    echo tcp_bbr > /etc/modules-load.d/bbr.conf # на случай модульного ядра — грузим на каждом буте
    # fq нужен для корректного pacing-а BBR
    cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    sysctl --system >/dev/null
    info "Текущий congestion control: $(sysctl -n net.ipv4.tcp_congestion_control)"
  fi
fi

if [[ "$INSTALL_XUI" == "yes" ]]; then
  info "Установка 3x-ui..."
  bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh)
  # актуальные инсталляторы дают панели случайный порт — берем реальный из слушающего сокета
  XUI_PORT="$(ss -tlnp 2>/dev/null | awk '/x-ui/ {print $4}' | grep -oE '[0-9]+$' | head -1)"
  XUI_PORT="${XUI_PORT:-20777}"
  info "Порт панели 3x-ui: $XUI_PORT"
  warn "Порты inbound-ов xray нужно открыть вручную: ufw allow <порт>/tcp"
fi

if [[ "$INSTALL_HIDDIFY" == "yes" ]]; then
  info "Установка Hiddify Manager..."
  warn "Hiddify перенастраивает сервер под себя и требует порты 80/443 — сайтам и другим панелям на этой машине будет конец."
  warn "Установка интерактивная: в конце инсталлятор покажет админ-ссылку — сохраните её."
  bash <(curl -Ls https://i.hiddify.com/release)
  # согласно докам, при утере ссылки её можно показать повторно командой hiddify admin
  warn "Если админ-ссылка потеряна: hiddify admin"
fi

if [[ "$UFW_ENABLE" == "yes" ]]; then
  info "Настраиваю и включаю ufw..."
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow "$SSH_PORT"/tcp comment 'SSH'
  [[ "$INSTALL_XUI" == "yes" ]] && ufw allow "$XUI_PORT"/tcp comment '3x-ui panel'
  if [[ "$INSTALL_HIDDIFY" == "yes" ]]; then
    # панель Hiddify и выпуск TLS-сертификатов работают на 80/443
    ufw allow 80/tcp  comment 'hiddify ssl-cert'
    ufw allow 443/tcp comment 'hiddify panel'
    warn "У Hiddify свой файрвол на iptables (без ufw). Включать его в настройках панели"
    warn "поверх ufw не советую: два менеджера правил + netfilter-persistent могут запутать"
    warn "порядок правил и их сохранение при загрузке. Либо ufw от скрипта, либо firewall панели."
  fi
  ufw --force enable
  ufw status verbose
fi

echo
info "Готово."
warn "ВАЖНО: не закрывайте текущую сессию. В НОВОМ терминале проверьте вход:"
warn "  ssh -p $SSH_PORT <user>@<ip_сервера>"
if [[ "$INSTALL_F2B" == "yes" ]]; then
  warn "Если вход работает — закрой старую сессию. Статус fail2ban: fail2ban-client status sshd"
else
  warn "Если вход работает — закрой старую сессию. Для защиты от SSH-ботов рекомендуем fail2ban."
fi
