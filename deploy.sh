#!/usr/bin/env bash
# deploy.sh — быстрый цикл разработки: пересобрать пакет и накатить на staging-роутер.
#
#   1. инкрементальная сборка luci-app-xray в локальном buildroot;
#   2. заливка свежего .apk на роутер (один ssh-коннект);
#   3. apk add --force-reinstall;
#   4. обновление веб-морды: сброс кэша меню LuCI + rpcd reload (как в postinst luci.mk),
#      и перезапуск сервиса xray-app, если он включён.
#
# Первичная настройка — вручную, один раз:
#   * buildroot: фид xraysub + CONFIG_PACKAGE_luci-app-xray=m
#     (скрипт подскажет точные команды, если что-то из этого отсутствует);
#   * роутер: при первом apk add недостающие зависимости (xray-core, curl)
#     подтянутся из официальных фидов OpenWrt 25.12 автоматически.
#
# Использование:
#   ./deploy.sh          собрать + установить + обновить веб-морду
#   ./deploy.sh -n       без пересборки (накатить уже собранный .apk)
#   ./deploy.sh -b       только собрать, без деплоя
#   ./deploy.sh -R       не перезапускать сервис xray-app
#   ./deploy.sh -v       подробный вывод сборки (V=s)
#
# Переменные окружения:
#   ROUTER_HOST (192.168.1.1)   ROUTER_USER (root)   OPENWRT_DIR (../openwrt)
#   FEED_NAME (xraysub)         PKG_NAME (luci-app-xray)
#   SVC_NAME (xray-app)
set -euo pipefail

PKG_NAME="${PKG_NAME:-luci-app-xray}"
SVC_NAME="${SVC_NAME:-xray-app}"
FEED_NAME="${FEED_NAME:-xraysub}"
ROUTER_HOST="${ROUTER_HOST:-192.168.1.1}"
ROUTER_USER="${ROUTER_USER:-root}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENWRT_DIR="${OPENWRT_DIR:-$(dirname "$REPO_DIR")/openwrt}"
REMOTE_APK="/tmp/${PKG_NAME}.apk"

DO_BUILD=1 DO_DEPLOY=1 V_FLAG="" SKIP_SVC_RESTART=0
while getopts "nbRvh" opt; do
	case "$opt" in
		n) DO_BUILD=0 ;;
		b) DO_DEPLOY=0 ;;
		R) SKIP_SVC_RESTART=1 ;;
		v) V_FLAG="V=s" ;;
		h) grep '^#' "$0" | grep -v '^#!' | cut -c3-; exit 0 ;;
		*) echo "неизвестный флаг — см. ./deploy.sh -h" >&2; exit 2 ;;
	esac
done

msg() { printf '==> %s\n' "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
now_ms() { date +%s%3N; }
took() { printf '    [%s ms] %s\n' "$(( $(now_ms) - $1 ))" "$2"; }

# --- окружение сборки (только проверки; ничего не меняем) -------------------
[ -d "$OPENWRT_DIR" ] || die "buildroot не найден: $OPENWRT_DIR (запустите с OPENWRT_DIR=/путь/к/openwrt)"
grep -qs "^src-link ${FEED_NAME} " "$OPENWRT_DIR/feeds.conf.default" || die "фид не подключён:
  echo 'src-link ${FEED_NAME} ${REPO_DIR}' >> ${OPENWRT_DIR}/feeds.conf.default
  cd ${OPENWRT_DIR} && ./scripts/feeds update ${FEED_NAME} && ./scripts/feeds install ${PKG_NAME}"
[ -e "$OPENWRT_DIR/feeds/${FEED_NAME}" ] || die "фид не обновлён:
  cd ${OPENWRT_DIR} && ./scripts/feeds update ${FEED_NAME} && ./scripts/feeds install ${PKG_NAME}"
grep -qs "^CONFIG_PACKAGE_${PKG_NAME}=m$" "$OPENWRT_DIR/.config" || die "пакет не включён в конфиг:
  echo 'CONFIG_PACKAGE_${PKG_NAME}=m' >> ${OPENWRT_DIR}/.config && cd ${OPENWRT_DIR} && make defconfig"

# --- сборка ------------------------------------------------------------------
T_ALL=$(now_ms)
if [ "$DO_BUILD" -eq 1 ]; then
	T0=$(now_ms)
	msg "сборка: make package/feeds/${FEED_NAME}/${PKG_NAME}/compile"
	# shellcheck disable=SC2086
	( cd "$OPENWRT_DIR" && make "package/feeds/${FEED_NAME}/${PKG_NAME}/compile" $V_FLAG )
	took "$T0" "сборка ok"
fi

APK="$(find "$OPENWRT_DIR/bin/packages" -name "${PKG_NAME}-*.apk" -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -n1 | cut -d' ' -f2-)"
[ -n "$APK" ] || die "в ${OPENWRT_DIR}/bin/packages нет ${PKG_NAME}-*.apk"
VERSION="$(basename "$APK" .apk)"; VERSION="${VERSION#"${PKG_NAME}-"}"
msg "артефакт: ${PKG_NAME}-${VERSION} ($(wc -c < "$APK") байт)"
[ "$DO_DEPLOY" -eq 1 ] || { msg "деплой пропущен (-b)"; exit 0; }

# --- деплой ------------------------------------------------------------------
ASKPASS="$(mktemp)"
printf '#!/bin/sh\necho ""\n' > "$ASKPASS"
chmod +x "$ASKPASS"
trap 'rm -f "$ASKPASS"' EXIT

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 -o ForwardX11=no)
AUTH=keys
remote() {
	if [ "$AUTH" = keys ]; then
		ssh "${SSH_OPTS[@]}" "${ROUTER_USER}@${ROUTER_HOST}" "$@"
	else
		# запасной вход: root без пароля (свежепрошитый staging), без sshpass
		SSH_ASKPASS="$ASKPASS" SSH_ASKPASS_REQUIRE=force DISPLAY=:0 \
			ssh "${SSH_OPTS[@]}" -o PubkeyAuthentication=no \
				-o PreferredAuthentications=password,keyboard-interactive \
				-o NumberOfPasswordPrompts=1 \
				"${ROUTER_USER}@${ROUTER_HOST}" "$@"
	fi
}

if [ "$SKIP_SVC_RESTART" -eq 1 ]; then
	SVC_BLOCK="echo 'перезапуск ${SVC_NAME} пропущен (-R)'"
else
	SVC_BLOCK="if [ -x /etc/init.d/${SVC_NAME} ] && /etc/init.d/${SVC_NAME} enabled; then
	/etc/init.d/${SVC_NAME} restart
else
	echo 'сервис ${SVC_NAME} не включён: /etc/init.d/${SVC_NAME} enable && /etc/init.d/${SVC_NAME} start'
fi"
fi

# один коннект: залить apk -> установить -> обновить веб-морду -> сервис -> версия
read -r -d '' REMOTE_SH <<EOF || true
set -e
cat > "${REMOTE_APK}"
apk add --allow-untrusted --force-reinstall --force-refresh "${REMOTE_APK}"
rm -f "${REMOTE_APK}"
rm -f /tmp/luci-indexcache.*
rm -rf /tmp/luci-modulecache
/etc/init.d/rpcd reload 2>/dev/null || true
${SVC_BLOCK}
apk list --installed "${PKG_NAME}" | head -n1
EOF

T1=$(now_ms)
msg "деплой на ${ROUTER_USER}@${ROUTER_HOST}: заливка + apk add + веб-морда"
RC=0
remote "$REMOTE_SH" < "$APK" || RC=$?
if [ "$RC" -eq 255 ] && [ "$AUTH" = keys ]; then
	msg "ключ не принят — повторяю вход с пустым паролем"
	AUTH=askpass
	RC=0
	remote "$REMOTE_SH" < "$APK" || RC=$?
fi
[ "$RC" -eq 0 ] || die "деплой не удался (rc=${RC}) — см. вывод ssh/apk выше"
took "$T1" "установлен ${PKG_NAME}-${VERSION}"
took "$T_ALL" "итого"
