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

# DEBUG=1 ./setup.sh  или  ./setup.sh --debug  — пострасировать каждый шаг в лог
if [[ "${1:-}" == "--debug" || -n "${DEBUG:-}" ]]; then
  LOG=/root/server-setup-debug.log
  exec 2> >(tee "$LOG" >&2)
  PS4='+ $(date +%T) ${BASH_SOURCE##*/}:${LINENO}: '
  set -x
  info "Отладка включена, лог: $LOG"
fi

# ------------------------------- ВОПРОСЫ ------------------------------------

echo "=== Базовая настройка сервера ==="
read -r -p "Пользователи для создания (через запятую): " USERS_RAW
IFS=',' read -ra USERS <<< "$USERS_RAW"
for i in "${!USERS[@]}"; do
  USERS[i]="$(echo "${USERS[i]}" | xargs)" # trim пробелов
  [[ -z "${USERS[i]}" ]] && unset 'USERS[i]'
done
[[ ${#USERS[@]} -gt 0 ]] || { err "Не указано ни одного пользователя. Выйду."; exit 1; }

ADD_SUDO=no; yn "Добавить их в группу sudo?" "n" && ADD_SUDO=yes

read -r -p "SSH-порт [22]: " SSH_PORT
SSH_PORT="${SSH_PORT:-22}"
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

INSTALL_XUI=no; yn "Установить панель 3x-ui?" "n" && INSTALL_XUI=yes
UFW_ENABLE=no;  yn "Включить файрвол ufw?" "n" && UFW_ENABLE=yes

echo
info "Проверка:"
echo "  пользователи:   ${USERS[*]}"
echo "  группа sudo:    $ADD_SUDO"
echo "  ssh-порт:       $SSH_PORT"
echo "  ssh-ключи:      ${#SSH_KEYS[@]} шт."
echo "  откл. пароль:   $DISABLE_PW"
echo "  3x-ui:          $INSTALL_XUI"
echo "  ufw:            $UFW_ENABLE"
echo
yn "Начать?" "y" || { info "Отменено."; exit 0; }
echo

# ------------------------------- ПРИМЕНЕНИЕ ----------------------------------

info "Обновление пакетов..."
apt-get update -y
apt-get upgrade -y

info "Установка пакетов..."
apt-get install -y sudo curl git htop btop micro openssh-server ufw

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

if [[ "$INSTALL_XUI" == "yes" ]]; then
  info "Установка 3x-ui..."
  bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh)
  # актуальные инсталляторы дают панели случайный порт — берем реальный из слушающего сокета
  XUI_PORT="$(ss -tlnp 2>/dev/null | awk '/x-ui/ {print $4}' | grep -oE '[0-9]+$' | head -1)"
  XUI_PORT="${XUI_PORT:-20777}"
  info "Порт панели 3x-ui: $XUI_PORT"
  warn "Порты inbound-ов xray нужно открыть вручную: ufw allow <порт>/tcp"
fi

if [[ "$UFW_ENABLE" == "yes" ]]; then
  info "Настраиваю и включаю ufw..."
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow "$SSH_PORT"/tcp comment 'SSH'
  [[ "$INSTALL_XUI" == "yes" ]] && ufw allow "$XUI_PORT"/tcp comment '3x-ui panel'
  ufw --force enable
  ufw status verbose
fi

echo
info "Готово."
warn "ВАЖНО: не закрывайте текущую сессию. В НОВОМ терминале проверьте вход:"
warn "  ssh -p $SSH_PORT <user>@<ip_сервера>"
warn "Если вход работает — закрой старую сессию. fail2ban (если не ставил 3x-ui) рекомендуем доустановить."
