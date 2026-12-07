#!/usr/bin/env bash
# =============================================================================
#  install-hermes.sh — этап 2 модуля 4 «AI-агенты» (курс «ИИ для бухгалтера»)
#
#  Что делает:
#    1. Проверяет: вы root, система Ubuntu, Hermes ещё не стоит, модели
#       доступны из страны сервера (из Москвы — нет)
#    2. Ставит нужные пакеты
#    3. Создаёт пользователя hermes без прав администратора и папку /srv/hermes/workspace
#    4. Скачивает официальный установщик Hermes (Nous Research) и запускает его
#       от пользователя hermes
#    5. Создаёт службу hermes-gateway, включает автозапуск, но НЕ запускает её
#
#  Чего НЕ делает: не трогает SSH, не включает Telegram, не просит ключи и пароли,
#  ничего не удаляет. Если Hermes уже стоит — останавливается и ничего не меняет.
#
#  Запуск (на сервере, под root):
#    bash install-hermes.sh
# =============================================================================
set -euo pipefail

HERMES_USER="${HERMES_USER:-hermes}"
WORKSPACE="${WORKSPACE:-/srv/hermes/workspace}"
SERVICE="${SERVICE:-hermes-gateway}"
STATE_DIR="${STATE_DIR:-/var/lib/hermes-agent}"
OFFICIAL_URL="https://hermes-agent.nousresearch.com/install.sh"
GITHUB_URL="https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh"

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

# --- 1. Проверки ---------------------------------------------------------------
say "Проверяю сервер"

[[ ${EUID} -eq 0 ]] || die "Запускайте под root. Сначала войдите на сервер: ssh -i ~/.ssh/agent_key root@SERVER_IP"

if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || die "Скрипт написан для Ubuntu, а здесь: ${PRETTY_NAME:-неизвестно}"
  ok "Система: ${PRETTY_NAME}"
else
  die "Не удалось определить систему"
fi

if systemctl cat "${SERVICE}.service" >/dev/null 2>&1; then
  die "Служба ${SERVICE} уже есть. Похоже, Hermes уже установлен — ничего не меняю.
  Проверка: sudo -iu ${HERMES_USER} bash -lc 'hermes --version'"
fi

if [[ -d "$WORKSPACE" ]] && [[ -n "$(find "$WORKSPACE" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
  die "Папка $WORKSPACE не пустая. Разберитесь с ней вручную — скрипт ничего не перезаписывает."
fi

mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
if (( mem_mb < 3500 )); then
  warn "Памяти ${mem_mb} МБ. Для агента с голосом нужно от 4 ГБ — может не хватить."
else
  ok "Память: ${mem_mb} МБ"
fi

# Модель из России недоступна: проверяем заранее, чтобы не тратить 20 минут зря
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 https://api.openai.com/v1/models || echo "000")
if [[ "$code" == "403" && "${SKIP_REGION_CHECK:-}" != "1" ]]; then
  warn "OpenAI ответил 403 — похоже, сервер в России. Модели ChatGPT и Claude отсюда работать не будут."
  warn "Нужен сервер в Нидерландах, Финляндии или Германии. См. блок «Уже взяли сервер в Москве?» в уроке 4.2."
  if [[ -t 0 ]]; then
    read -r -p "    Всё равно продолжить установку? Введите yes: " answer
    [[ "$answer" == "yes" ]] || die "Остановлено. Ничего не изменено."
  else
    die "Остановлено. Ничего не изменено."
  fi
else
  ok "Доступ к моделям из этой страны есть"
fi

# --- 2. Пакеты -----------------------------------------------------------------
say "Ставлю пакеты (1–3 минуты)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y >/dev/null
apt-get install -y --no-install-recommends \
  ca-certificates curl ffmpeg git jq python3 python3-pip python3-venv ripgrep rsync sudo libatomic1 >/dev/null
ok "Пакеты установлены"

# --- 3. Пользователь и папки ---------------------------------------------------
say "Создаю пользователя ${HERMES_USER} и рабочую папку"
if id "$HERMES_USER" >/dev/null 2>&1; then
  ok "Пользователь ${HERMES_USER} уже есть"
else
  adduser --disabled-password --gecos "Hermes Agent" "$HERMES_USER" >/dev/null
  ok "Пользователь ${HERMES_USER} создан"
fi
install -d -o "$HERMES_USER" -g "$HERMES_USER" -m 700 "/home/$HERMES_USER/.hermes"
install -d -o "$HERMES_USER" -g "$HERMES_USER" -m 750 "$(dirname "$WORKSPACE")"
install -d -o "$HERMES_USER" -g "$HERMES_USER" -m 750 "$WORKSPACE"
install -d -o root -g root -m 700 "$STATE_DIR"
ok "Папка $WORKSPACE готова, права 750"

# --- 4. Установщик Hermes ------------------------------------------------------
say "Скачиваю официальный установщик Hermes"
installer="$(mktemp /tmp/hermes-install.XXXXXX.sh)"
trap 'rm -f "$installer"' EXIT

if curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 "$OFFICIAL_URL" -o "$installer" 2>/dev/null; then
  ok "Скачан с сайта Nous Research"
elif curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 "$GITHUB_URL" -o "$installer"; then
  warn "Сайт Nous Research недоступен, скачан тот же файл из их GitHub"
else
  die "Не удалось скачать установщик ни с сайта, ни с GitHub. Проверьте интернет на сервере."
fi

# Пользователь hermes должен суметь прочитать файл — без этого установка падает
chmod 644 "$installer"
sha256sum "$installer" | awk '{print $1}' > "$STATE_DIR/hermes-installer.sha256"
ok "Контрольная сумма: $(cut -c1-16 "$STATE_DIR/hermes-installer.sha256")…  (полная — в $STATE_DIR)"

if [[ -t 0 ]]; then
  read -r -p "    Посмотреть установщик перед запуском? Выход из просмотра — клавиша q. [y/N]: " look
  [[ "$look" =~ ^[YyДд] ]] && less "$installer"
fi

say "Устанавливаю Hermes (10–20 минут, дольше всего «Installing Python dependencies» — не прерывайте)"
cd /tmp
sudo -u "$HERMES_USER" -H bash "$installer" </dev/null

version="$(sudo -iu "$HERMES_USER" bash -lc 'hermes --version' 2>/dev/null | head -1 || true)"
[[ -n "$version" ]] || die "Hermes не отвечает на hermes --version. Пролистайте вывод выше и найдите первую ошибку."
echo "$version" > "$STATE_DIR/hermes-version.txt"
date -u +'%Y-%m-%dT%H:%M:%SZ' > "$STATE_DIR/installed-at.utc"
ok "$version"

# --- 5. Служба -----------------------------------------------------------------
say "Создаю службу ${SERVICE}"
cat > "/etc/systemd/system/${SERVICE}.service" <<UNIT
[Unit]
Description=Hermes Gateway
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${HERMES_USER}
Group=${HERMES_USER}
WorkingDirectory=${WORKSPACE}
ExecStart=/home/${HERMES_USER}/.local/bin/hermes gateway run
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=read-only
ReadWritePaths=/home/${HERMES_USER}/.hermes /home/${HERMES_USER}/.local /home/${HERMES_USER}/.cache ${WORKSPACE}
ProtectKernelTunables=true
ProtectControlGroups=true
LockPersonality=true
RestrictSUIDSGID=true

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable "${SERVICE}.service" >/dev/null 2>&1
ok "Служба создана и включена в автозапуск, но пока не запущена"

# --- Итог ----------------------------------------------------------------------
say "Этап 2 готов"
cat <<DONE
    Hermes:        $version
    Пользователь:  $HERMES_USER
    Рабочая папка: $WORKSPACE
    Служба:        ${SERVICE} — создана, не запущена

    Дальше — этап 3 в уроке 4.2: подключить модель (hermes model),
    затем запустить службу и задать первый вопрос.
DONE
