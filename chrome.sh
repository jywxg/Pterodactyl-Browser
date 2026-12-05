#!/bin/bash
# 部署 Chrome（TigerVNC + Gost SOCKS5 代理中转）

# ============================================================
# 环境变量加载
# ============================================================
load_env() {
	shopt -s dotglob
	for f in ./.env ./*.env ./*/*.env ./*/*/*.env; do
		[ -f "$f" ] && ENV_FILE="$f" && break
	done
	shopt -u dotglob
	if [ -n "$ENV_FILE" ]; then
		echo "Loading environment variables from: $ENV_FILE"
		while IFS='=' read -r key value || [ -n "$key" ]; do
			case "$key" in ''|\#*) continue ;; esac
			export "$key=$value"
		done < "$ENV_FILE"
	else
		echo "No .env file found"
	fi
}

echo_env_vars() {
	export CM_ARGO_AUTH="${CM_ARGO_AUTH:-''}"
	export CM_PASS="${CM_PASS:-Ww112211}"
	export CM_PORT="${CM_PORT:-9020}"
	[ -n "$CM_ARGO_AUTH" ] && echo "  CM_ARGO_AUTH=$CM_ARGO_AUTH"
	[ -n "$CM_PORT" ]   && echo "  CM_PORT=$CM_PORT"
}

# ============================================================
# proot 环境初始化
# ============================================================
# proot 环境初始化：原先运行时从 gbjs.serv00.net 拉 alpineproot322.sh 再 source，
# 该站从部分节点连不上（新机器实测超时 135 秒），浏览器永远装不上；
# 现把该脚本逻辑内嵌于此，消除单点依赖——proot 与 rootfs 本身走
# GitHub 与 Alpine 官方 CDN，与原脚本保持一致（含 serv00 备用包兜底）。
init_alpine_proot() {
	export HISTFILE=/dev/null
	local WORKDIR="alpine"
	[ -n "$ALPINEDIR" ] && WORKDIR="$ALPINEDIR"
	local ARCH
	ARCH=$(uname -m)
	echo "📦 检测架构: $ARCH"
	if [ -f "$WORKDIR/proot" ]; then
		echo "✅ 目录 $WORKDIR 已存在，跳过初始化步骤。"
		cd "$WORKDIR" || return 1
	else
		mkdir -p "$WORKDIR" && cd "$WORKDIR" || return 1
		mkdir -p rootfs
		local PROOT_URL="" ROOTFS_URL=""
		case "$ARCH" in
			x86_64)
				PROOT_URL="https://github.com/proot-me/proot/releases/download/v5.3.0/proot-v5.3.0-x86_64-static"
				ROOTFS_URL="https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/x86_64/alpine-minirootfs-3.22.0-x86_64.tar.gz"
				;;
			aarch64)
				PROOT_URL="https://github.com/proot-me/proot/releases/download/v5.3.0/proot-v5.3.0-aarch64-static"
				ROOTFS_URL="https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/aarch64/alpine-minirootfs-3.22.0-aarch64.tar.gz"
				;;
			*)
				echo "❌ 不支持的架构: $ARCH"
				return 1
				;;
		esac
		echo "🔽 下载 proot 和 rootfs..."
		curl -sL --max-time 10 "$PROOT_URL" -o proot && chmod +x proot
		if ! curl -sL --max-time 10 "$ROOTFS_URL" | tar -xz -C rootfs || [ ! -f "proot" ]; then
			echo "⚠️ 主源下载失败"
			if [ "$ARCH" = "x86_64" ]; then
				echo "🧭 尝试使用备用源..."
				curl -sL --max-time 30 https://gbjs.serv00.net/tar/alpine322.tar.gz -o alpine.tar.gz
				tar -xzvf alpine.tar.gz
				rm -f alpine.tar.gz
			else
				echo "❌ 当前架构无备用源，初始化失败"
				return 1
			fi
		fi
		echo "export HISTFILE=/dev/null" >> ./rootfs/root/.profile
		echo "✅ 初始化完成"
	fi
	if [ -z "$PROOT_DIR" ]; then
		export PROOT_DIR="$(pwd)"
		[ -f ~/.bashrc ] || touch ~/.bashrc
		grep -q 'PROOT_DIR=' ~/.bashrc || echo "export PROOT_DIR=\"$(pwd)\"" >> ~/.bashrc
	fi
	if [ -z "$PROOT_TMP_DIR" ]; then
		export PROOT_TMP_DIR="$(pwd)/tmps"
		mkdir -p "$PROOT_TMP_DIR"
		[ -f ~/.bashrc ] || touch ~/.bashrc
		grep -q 'PROOT_TMP_DIR' ~/.bashrc || echo "export PROOT_TMP_DIR=\"$(pwd)/tmps\"" >> ~/.bashrc
	fi
	[ -d "$PROOT_TMP_DIR" ] || mkdir -p "$PROOT_TMP_DIR"
	if [ ! -f "$PROOT_TMP_DIR/hosts" ]; then
		cp /etc/hosts "$PROOT_TMP_DIR/hosts"
		chmod +w "$PROOT_TMP_DIR/hosts"
		echo "已复制 /etc/hosts 到 $PROOT_TMP_DIR/hosts 并赋予写权限"
	else
		echo "$PROOT_TMP_DIR/hosts 已存在，跳过操作"
	fi
	if [ -f "./proot" ]; then
		echo "发现 proot 文件，切换到上一级目录..."
		cd ..
	fi
}

setgamehostproot() {
	mkdir -p /home/container/.tmp
	cd /home/container/.tmp
	init_alpine_proot
}

# ============================================================
# Gost SOCKS5 代理中转
# ============================================================
run_gost_proxy() {
	local action="$1"

	if [ "$action" = "stop" ]; then
		if [ -f /tmp/gost.pid ]; then
			kill "$(cat /tmp/gost.pid)" 2>/dev/null && echo "✅ Gost 代理已停止"
			rm -f /tmp/gost.pid
		fi
		return 0
	fi

	if [ -z "$PROXY_IP" ] || [ -z "$PROXY_PORT" ] || \
	   [ -z "$PROXY_USER" ] || [ -z "$PROXY_PASS" ]; then
		echo "=> 未提供完整代理变量，跳过代理中转。"
		return 0
	fi

	echo "=> 检测到代理配置，正在准备 Gost SOCKS5 中转..."

	local GOST_BIN=/tmp/gost
	local GOST_PORT="${PROXY_LOCAL_PORT:-1080}"

	if [ ! -x "$GOST_BIN" ]; then
		echo "   正在下载 Gost 二进制..."
		local ARCH GOST_URL
		ARCH=$(uname -m)
		case "$ARCH" in
			x86_64)  GOST_URL="https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz" ;;
			aarch64) GOST_URL="https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-armv8-2.11.5.gz" ;;
			*)
				echo "   ⚠️  不支持的架构 $ARCH，跳过。"
				return 1
				;;
		esac
		curl -Ls "$GOST_URL" | gunzip > "$GOST_BIN"
		chmod +x "$GOST_BIN"
	fi

	[ -f /tmp/gost.pid ] && kill "$(cat /tmp/gost.pid)" 2>/dev/null && rm -f /tmp/gost.pid

	nohup "$GOST_BIN" \
		-L "socks5://:${GOST_PORT}" \
		-F "socks5://${PROXY_USER}:${PROXY_PASS}@${PROXY_IP}:${PROXY_PORT}" \
		> /tmp/gost.log 2>&1 &
	echo $! > /tmp/gost.pid

	sleep 1
	if kill -0 "$(cat /tmp/gost.pid)" 2>/dev/null; then
		echo -e "\033[32m✅ Gost SOCKS5 中转已就绪！监听端口：${GOST_PORT}\033[0m"
		echo "   协议: SOCKS5    地址: 127.0.0.1    端口: ${GOST_PORT}    密码: (留空)"
	else
		echo "⚠️  Gost 启动失败，请查看 /tmp/gost.log"
	fi
}

# ============================================================
# Cloudflare Tunnel
# ============================================================
runcftunnel() {
	[[ "$1" != "start" ]] && return 0
	[ -z "${CM_ARGO_AUTH}" ] && load_env
	echo_env_vars
	[ -z "${CM_ARGO_AUTH}" ] && { echo "❌ CM_ARGO_AUTH 未赋值"; return 1; }
	cd /tmp
	# 已在运行则跳过
	if pidof server1 >/dev/null 2>&1 || pgrep -x server1 >/dev/null 2>&1; then
		echo "✅ cloudflared(server1) 已在运行，跳过启动"
		return 0
	fi
	# 官方 cloudflared（改名 server1 沿用原伪装）；本地版本不对就重新下载
	# 每次启动查 GitHub 最新版；API 查不到（网络/限流）时回退写死版本，不耽误启动
	CF_VER=$(curl -s --max-time 15 "https://api.github.com/repos/cloudflare/cloudflared/releases/latest" | grep -o '"tag_name": *"[^"]*"' | head -1 | grep -o '[0-9][0-9.]*')
	[ -z "$CF_VER" ] && CF_VER="2026.11.2"
	if [ ! -x ./server1 ] || ! ./server1 --version 2>/dev/null | grep -q "$CF_VER"; then
		case "$(uname -m)" in
			x86_64|amd64) CF_BIN="cloudflared-linux-amd64" ;;
			aarch64|arm64|arm*) CF_BIN="cloudflared-linux-arm64" ;;
			*) echo "⚠️ 不支持的架构: $(uname -m)"; return 1 ;;
		esac
		echo "⬇️ 下载 cloudflared $CF_VER ($CF_BIN)..."
		if curl -L -o server1.tmp "https://github.com/cloudflare/cloudflared/releases/download/${CF_VER}/${CF_BIN}"; then
			mv server1.tmp ./server1
		else
			rm -f server1.tmp
			[ -x ./server1 ] && echo "⚠️ 新版下载失败，继续使用本地旧版" || { echo "⛔ cloudflared 下载失败且本地无可用旧版"; return 1; }
		fi
		chmod +x ./server1
	fi
	nohup ./server1 tunnel --edge-ip-version auto --no-autoupdate --protocol http2 run --token "${CM_ARGO_AUTH}" >/dev/null 2>&1 &
	echo "✅ cloudflared $CF_VER 已启动"
}

# ============================================================
# 主流程
# ============================================================
run_remote() {
	# 未设置 CM_ARGO_AUTH 时不部署 Chrome：不下载 rootfs/Chromium，也不启动
	if [ "$1" = "start" ]; then
		[ -z "${CM_ARGO_AUTH}" ] && load_env
		case "${CM_ARGO_AUTH}" in
			''|"''")
				echo "⏭️ CM_ARGO_AUTH 未设置，跳过 Chrome 部署"
				return 0
				;;
		esac
	fi
	if [ -z "${PROOT_DIR}" ]; then
		source /home/container/.bashrc 2>/dev/null || true
	fi
	if [ -z "${PROOT_DIR}" ] || [ ! -d "${PROOT_DIR}" ]; then
		setgamehostproot
	fi

	if [ "$1" = "start" ]; then
		run_gost_proxy start
	else
		run_gost_proxy stop
	fi

	runcftunnel "$1"
	cd "${PROOT_DIR}"

	# 解析分辨率（用 cut 兼容 busybox sh，避免 Bad substitution）
	_VNC_RES="${VNC_RESOLUTION:-1920x1080}"
	_VNC_W=$(echo "$_VNC_RES" | cut -d'x' -f1)
	_VNC_H=$(echo "$_VNC_RES" | cut -d'x' -f2)
	_VNC_DEPTH="${VNC_DEPTH:-16}"
	_CM_PORT="${CM_PORT:-9020}"
	_CM_PASS="${CM_PASS:-}"

	# 写入内嵌脚本到 proot /root/
	INNER_SCRIPT_PATH="${PROOT_DIR}/rootfs/root/runchrome_runit.sh"

	cat > "$INNER_SCRIPT_PATH" << INNEREOF
#!/bin/sh
set -eu

MODE="\$1"
CM_PORT="${_CM_PORT}"
CM_PASS="${_CM_PASS}"
VNC_W="${_VNC_W}"
VNC_H="${_VNC_H}"
VNC_DEPTH="${_VNC_DEPTH}"
VNC_RESOLUTION="\${VNC_W}x\${VNC_H}"

generate_caddy_config() {
  [ -z "\$CM_PASS" ] && echo "CM_PASS not set" && return 1
  HASH=\$(caddy hash-password --plaintext "\$CM_PASS")
  [ -z "\$HASH" ] && echo "hash failed" && return 1
  rm -rf \$1/Caddyfile
  cat > \$1/Caddyfile << EOF
:\$CM_PORT {
  @protected {
    not path /websockify*
  }
  basicauth @protected {
    chromium \$HASH
  }
  root * \$1/novnc
  file_server
  handle_path /websockify* {
    reverse_proxy localhost:5902
  }
}
EOF
  echo "✅ Caddyfile 已生成，端口 \$CM_PORT，用户名 chromium"
}

enable_autoconnect() {
  local file="\${1:-index.html}"
  if command -v perl >/dev/null 2>&1; then
    perl -i -pe 's/.*defaults\["autoconnect"\].*//g; \$_ = "defaults[\"autoconnect\"] = true;\n" if \$. == 85;' "\$file" 2>/dev/null || true
  fi
}

start_services() {
  echo "🚀 启动 Chromium + TigerVNC + Openbox..."

  if ! command -v chromium-browser >/dev/null 2>&1; then
    apk update
    apk add --no-cache chromium git bash curl wget \
      font-noto-emoji font-noto-cjk ttf-dejavu \
      mesa mesa-gl mesa-egl libx11 libxext libxrender \
      tigervnc openbox xdotool xdpyinfo pciutils-dev st \
      websockify
    fc-cache -fv
  else
    echo "✅ 软件包已存在，跳过安装"
  fi

  [ -d ~/.config/openbox ] || mkdir -p ~/.config/openbox
  cat > ~/.config/openbox/menu.xml <<'MENUEOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu xmlns="http://openbox.org/">
  <menu id="root-menu" label="Openbox Menu">
    
    <!-- ST 终端 -->
    <item label="Terminal">
      <action name="Execute">
        <command>st</command>
      </action>
    </item>
    
    <!-- chromium 浏览器 -->
    <item label="Chromium Browser">
        <action name="Execute">
            <command>sh -c "nohup chromium-browser --no-sandbox --start-maximized --window-size=1920,1080 --disable-dev-shm-usage --log-level=3
 &amp;"</command>
        </action>
    </item>
    
    <separator/>
    
    <!-- Alt+Tab 窗口切换 -->
    <item label="切换窗口 (Alt+Tab)">
      <action name="Execute">
        <command>xdotool key alt+Tab</command>
      </action>
    </item>
    
    <separator/>
    
    <!-- 桌面切换菜单 -->
    <menu id="desktop-menu" label="切换桌面">
      <item label="桌面 1">
        <action name="Execute">
          <command>xdotool set_desktop 0</command>
        </action>
      </item>
      <item label="桌面 2">
        <action name="Execute">
          <command>xdotool set_desktop 1</command>
        </action>
      </item>
      <item label="桌面 3">
        <action name="Execute">
          <command>xdotool set_desktop 2</command>
        </action>
      </item>
      <item label="桌面 4">
        <action name="Execute">
          <command>xdotool set_desktop 3</command>
        </action>
      </item>
    </menu>
    
  </menu>
</openbox_menu>
MENUEOF

  # 启动 TigerVNC（降低分辨率和色深提升流畅度）
  export SERVICECMD="Xvnc :1 -geometry \${VNC_RESOLUTION} -depth \${VNC_DEPTH} -SecurityTypes None"
  sh /root/cm-runit.sh start

  export DISPLAY=:1
  for i in \$(seq 1 15); do
    if xdpyinfo -display :1 > /dev/null 2>&1; then
      echo "✅ Xvnc 已就绪，启动 Openbox..."
      break
    fi
    echo "⏳ 等待 Xvnc 初始化... (\${i}/15)"
    sleep 1
  done

  # 启动 Openbox
  export SERVICECMD="openbox"
  sh /root/cm-runit.sh add
  sed -i "1a export DISPLAY=:1" /etc/service/openbox/run

  # 启动 Chromium（无 GPU 容器优化参数）
  export SERVICECMD="chromium-browser \
    --no-sandbox \
    --start-maximized \
    --window-size=\${VNC_W},\${VNC_H} \
    --disable-dev-shm-usage \
    --disable-gpu \
    --disable-software-rasterizer \
    --disable-background-networking \
    --js-flags=--max-old-space-size=1024"
  sh /root/cm-runit.sh add
  mkdir -p "\$PWD/.cache"
  sed -i "1a export TMPDIR=\$PWD/.cache" /etc/service/chromium-browser/run
  sed -i "1a export DISPLAY=:1" /etc/service/chromium-browser/run

  basedir=\$(pwd)

  # 下载 noVNC（已存在则跳过）
  if [ ! -d "./novnc" ]; then
    echo "📦 下载 noVNC..."
    if timeout 10s git clone --depth=1 https://github.com/novnc/noVNC.git ./novnc 2>/dev/null; then
      echo "✅ noVNC 克隆成功"
    else
      echo "⚠️ GitHub 超时，使用备用源..."
      wget -O noVNC.tar.gz https://github.com/novnc/noVNC/archive/refs/tags/v1.6.0.tar.gz
      mkdir -p novnc
      tar -xzf noVNC.tar.gz -C ./novnc --strip-components=1
      rm noVNC.tar.gz
    fi
  else
    echo "✅ noVNC 已存在，跳过下载"
  fi

  cd novnc || { echo "❌ 无法进入 novnc 目录"; exit 1; }
  if [ -f "vnc.html" ] && [ ! -f "index.html" ]; then
    mv vnc.html index.html
    enable_autoconnect index.html
  fi
  wwwdir=\$(pwd)

  if [ -z "\$CM_PASS" ]; then
    export SERVICECMD="websockify --web \${wwwdir} \${CM_PORT} localhost:5901"
    sh /root/cm-runit.sh add
    echo "✅ noVNC 已就绪，访问: http://0.0.0.0:\${CM_PORT}/index.html"
  else
    export SERVICECMD="websockify 5902 localhost:5901"
    sh /root/cm-runit.sh add
    apk add --no-cache caddy
    generate_caddy_config \$basedir
    export SERVICECMD="caddy run --config \${basedir}/Caddyfile"
    sh /root/cm-runit.sh add
    echo "✅ noVNC 已就绪，访问: http://0.0.0.0:\${CM_PORT}/index.html"
  fi
}

stop_services() {
  echo "🛑 停止所有服务..."
  sh /root/cm-runit.sh stop
  rm -rf /etc/service
  echo "✅ 所有进程已清理"
}

runit_status() {
  sh /root/cm-runit.sh list
}

case "\$MODE" in
  start)   start_services ;;
  stop)    stop_services ;;
  restart) stop_services; sleep 1; start_services ;;
  status)  runit_status ;;
  *) echo "用法: \$0 {start|stop|restart|status}"; exit 1 ;;
esac
INNEREOF

	chmod +x "$INNER_SCRIPT_PATH"

	# 服务管理脚本（原 gbjs.serv00.net/sh/runit.sh）逐字内嵌写入 rootfs，
	# 内部脚本改调本地 /root/cm-runit.sh，不再运行时远程拉取
	cat > "${PROOT_DIR}/rootfs/root/cm-runit.sh" <<'RUNITEOF'
#!/bin/sh

ALPINEDIR="${PROOT_DIR:-$(pwd)/alpine}"
warned=false
pdirwarned=false
if grep -qi "alpine" /etc/os-release 2>/dev/null; then
  #alpine系统直接执行脚本
  export PROOT_STARTED=1
fi
proot_warn(){
    if [ "$warned" = false ]; then
        echo "❌ 未检测到 proot 环境标识"
        warned=true
    fi
}
warn(){
    if [ "$warned" = false ]; then
        echo "✅ 正在 Alpine 环境中"
        warned=true
    fi
}
pn(){
    sleep 2
    printf "\n"
}
cdalpine(){
    # 检查当前目录是否存在 proot 文件
    if [ -f "./proot" ]; then
        if [ "$pdirwarned" = false ]; then
            echo "✅ 当前目录下已存在 proot"
            pdirwarned=true
        fi
    else
        echo "⚠️ 未找到 proot，切换到 ALPINEDIR：$ALPINEDIR"
        cd "$ALPINEDIR" || {
            echo "❌ 切换目录失败：$ALPINEDIR 不存在或无法访问"
            exit 1
        }
    fi
}
# 获取服务名函数（支持行号或服务名）
get_service_name() {
    case "$1" in
        *[!0-9]*)  # 服务名模式
            echo "$1"
            ;;
        *)          # 行号模式
            services_list=$(list | grep -E '^[[:space:]]*[0-9]+' | tr -s ' ')
            if [ "$1" -gt 0 ] && [ "$1" -le $(echo "$services_list" | wc -l) ]; then
                echo "$services_list" | awk -v line="$1" 'NR==line {print $2}'
            else
                echo "❌ 无效的行号: $1 (可用范围: 1-$(echo "$services_list" | wc -l))" >&2
                return 1
            fi
            ;;
    esac
}
# 启动服务
run() {
    service_name=$(get_service_name "$1") || exit 1
    if [ "$PROOT_STARTED" = "1" ]; then
        warn
        sys_run
    else
        proot_warn
        proot_run
    fi
}
sys_run(){
        # 检查服务目录是否存在
        if [ ! -f "/etc/service/${service_name}/run" ]; then
        echo "❌ 服务 ${service_name} 不存在" >&2
        exit 1
        fi

        if [ -f "/etc/service/${service_name}/down" ]; then
            rm -f "/etc/service/${service_name}/down"
            echo "🗑️ 已删除 down 文件，允许服务启动"
        fi

        if ! pgrep -x runsvdir >/dev/null; then
            echo "⚠️ 错误：runsv 守护进程未运行" >&2
            echo "请先执行以下命令启动守护进程：" >&2
            echo " (curl -LsS https://gbjs.serv00.net/sh/runit.sh)|sh -s start" >&2
            exit 1
        fi

        if sv status "/etc/service/${service_name}" | grep -q '^run:'; then
            echo "ℹ️ 服务 ${service_name} 已在运行中"
        else
            sv start "/etc/service/${service_name}"
            echo "✅ 已启动服务 ${service_name}"
        fi
}
proot_run(){
    cdalpine
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c "
        # 检查服务目录是否存在
        if [ ! -f \"/etc/service/${service_name}/run\" ]; then
            echo \"❌ 服务 ${service_name} 不存在\" >&2
            exit 1
        fi

        # 删除 down 文件以允许服务启动
        if [ -f \"/etc/service/${service_name}/down\" ]; then
            rm -f \"/etc/service/${service_name}/down\"
            echo \"🗑️ 已删除 down 文件，允许服务启动\"
        fi

        # 检查 runsvdir 是否在运行
        if ! pgrep -x runsvdir >/dev/null; then
            echo \"⚠️ 错误：runsv 守护进程未运行\" >&2
            echo \"请先执行以下命令启动守护进程：\" >&2
            echo \" (curl -LsS https://gbjs.serv00.net/sh/runit.sh)|sh -s start\" >&2
            exit 1
        fi

        # 检查服务是否已在运行
        if sv status \"/etc/service/${service_name}\" | grep -q '^run:'; then
            echo \"ℹ️ 服务 ${service_name} 已在运行中\"
        else
            sv start \"/etc/service/${service_name}\"
            echo \"✅ 已启动服务 ${service_name}\"
        fi
    "
}

# 停止服务
end() {
    service_name=$(get_service_name "$1") || exit 1
    if [ "$PROOT_STARTED" = "1" ]; then
        warn
        sys_end
    else
        proot_warn
        proot_end
    fi
}
sys_end(){
    if ! pgrep -x runsvdir >/dev/null; then
        echo "⚠️ 错误：runsv 守护进程未运行" >&2
        echo "请先执行以下命令启动守护进程：" >&2
        echo "  (curl -LsS https://gbjs.serv00.net/sh/runit.sh) | sh -s start" >&2
        exit 1
    fi

    # 检查服务是否存在并停止服务
    if [ -f "/etc/service/${service_name}/run" ]; then
        sv stop "/etc/service/${service_name}"
        echo "✅ 已停止服务 ${service_name}"

        touch "/etc/service/${service_name}/down"
        echo "📛 已创建 down 文件，服务将保持停止状态"
    else
        echo "❌ 服务 ${service_name} 不存在" >&2
        exit 1
    fi
}
proot_end(){
    cdalpine
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c "
        # 检查 runsvdir 是否在运行
        if ! pgrep -x runsvdir >/dev/null; then
            echo \"⚠️ 错误：runsv 守护进程未运行\" >&2
            echo \"请先执行以下命令启动守护进程：\" >&2
            echo \" (curl -LsS https://gbjs.serv00.net/sh/runit.sh)|sh -s start\" >&2
            exit 1
        fi

        # 检查服务是否存在
        if [ -f \"/etc/service/${service_name}/run\" ]; then
            sv stop \"/etc/service/${service_name}\"
            echo \"✅ 已停止服务 ${service_name}\"

            # 创建 down 文件以阻止自动重启
            touch \"/etc/service/${service_name}/down\"
            echo \"📛 已创建 down 文件，服务将保持停止状态\"
        else
            echo \"❌ 服务 ${service_name} 不存在\" >&2
            exit 1
        fi
    "
}

add (){
    # 1. 检查命令是否为空
    if [ -z "$SERVICECMD" ]; then
        echo "⚠️ 没有新增服务" >&2
        return 1
    fi
    bin=$(printf "%s" "$SERVICECMD" | sed -e 's/^"//' -e 's/".*//' | awk '{print $1}') 
    cmd=$(basename "$bin")
    # 2. 如果传入了 $1，就用它作为服务名；否则用命令的第一个单词
    if [ -n "$1" ]; then
        svc_name="$1"
    else
        svc_name=$cmd
    fi

    # 3. 配置 runit 服务
    if [ "$PROOT_STARTED" = "1" ]; then
        warn
        sys_add "$svc_name"
    else
        proot_warn
        # 设置 Alpine 环境
        (curl -Ls https://gbjs.serv00.net/sh/alpineproot322.sh) | sh
        cdalpine
        proot_add "$svc_name"
    fi

    if [ $? -ne 0 ]; then
        echo "错误: 可执行文件不存在：$SERVICECMD 或命令 $svc_name 不在环境变量中" >&2
        exit 1
    fi
}

sys_add(){
    local svc_name="$1"

    if [ ! -f "$bin" ] && ! command -v "$cmd" >/dev/null 2>&1; then
        echo "❌ 未找到命令或文件: $bin" >&2
        exit 1
    fi

    if ! command -v runsvdir >/dev/null 2>&1; then
        echo "📦 未检测到 runit，开始安装..."
        apk update && apk add --no-cache runit tini
    fi

    echo "🧩 命令: $SERVICECMD"
    echo "🧩 服务名: $svc_name"

    # 创建服务目录及日志目录
    mkdir -p "/etc/service/${svc_name}/log"

    # 写入服务启动脚本
    printf '#!/bin/sh\nexec 2>&1\nexec %s\n' "$SERVICECMD" > "/etc/service/${svc_name}/run"
    printf '#!/bin/sh\nexec svlogd -tt /var/log/%s\n' "$svc_name" > "/etc/service/${svc_name}/log/run"

    # 校验文件是否创建成功
    if [ -f "/etc/service/${svc_name}/run" ]; then
        echo "✅ 配置服务 $SERVICECMD 成功"
    else
        echo "❌ 服务文件不存在" >&2
        exit 1
    fi

    # 设置执行权限
    chmod +x "/etc/service/${svc_name}/run"
    chmod +x "/etc/service/${svc_name}/log/run"

    # 创建日志目录
    mkdir -p "/var/log/${svc_name}"
    chmod 700 "/var/log/${svc_name}"
}

proot_add(){
    local svc_name="$1"

    echo "$SERVICECMD"
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c "
        echo \"🧩 命令: $SERVICECMD\"
        echo \"🧩 服务名: $svc_name\"
        if [ ! -f '$bin' ] && ! command -v '$cmd' >/dev/null 2>&1 && ! busybox | grep -qw '$cmd'; then
            exit 1
        fi
        if ! command -v runsvdir >/dev/null 2>&1; then
            echo 📦 未检测到 runit，开始安装...
            apk update
            apk add --no-cache runit tini
        else
            echo ✅ runit 已安装，跳过安装
        fi

        # 创建服务目录
        mkdir -p /etc/service/${svc_name}/log
        printf '#!/bin/sh\nexec 2>&1\nexec ${SERVICECMD}' > /etc/service/${svc_name}/run
        printf '#!/bin/sh\nexec svlogd -tt /var/log/${svc_name}' > /etc/service/${svc_name}/log/run

        if [ -f \"/etc/service/${svc_name}/run\" ]; then
            echo \"✅ 配置服务 ${SERVICECMD} 成功\"
        else
            echo \"❌ 服务文件不存在\"
            exit 1
        fi
        chmod +x /etc/service/${svc_name}/run
        chmod +x /etc/service/${svc_name}/log/run

        mkdir -p /var/log/${svc_name}
        chmod 700 /var/log/${svc_name}
    "
}

start() {
    add
    
    if [ "$PROOT_STARTED" = "1" ]; then
        warn
        sys_start
    else
        proot_warn
        proot_start
    fi
}

sys_start(){
    # 检查是否已运行
    if ps aux | grep -v grep | grep -w runsvdir >/dev/null 2>&1; then
        echo "🟢 服务守护进程 runsvdir 已启动."
        return 0
    fi
    echo "✅ 启动 runsvdir..."
    setsid nohup  /sbin/tini -s -- runsvdir /etc/service  >/dev/null 2>&1 &
    return 1
}
proot_start(){
    cdalpine
    # 启动服务
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c '
        # 防止重复启动
        if ps aux | grep -v grep | grep -w runsvdir >/dev/null 2>&1; then
            echo "🟢 服务守护进程runsvdir已启动."
            exit 0
        fi
        # 设置信号处理（TERM/INT 会触发子进程清理）
        trap "
            echo \"🛑 收到终止信号，清理子进程...\";
            pkill -P $$;
            sleep 1;
            pkill -9 -P $$;
        " TERM INT

        # 启动 tini 并替换当前进程
        echo "✅ 启动runsvdir进程"
        /sbin/tini -s -- runsvdir /etc/service
    ' & 
}
stop() {
    if [ "$PROOT_STARTED" = "1" ]; then
        warn
        sys_stop
    else
        proot_warn
        proot_stop
    fi
}
sys_stop(){
    # 停止所有 runit 服务
    for svc in /etc/service/*/; do
        sv stop "$svc" >/dev/null 2>&1 || true
    done

    # 等待服务彻底终止
    sleep 5

    # 清理守护进程
    pkill -x runsvdir >/dev/null 2>&1 || true
    pkill -x runsv     >/dev/null 2>&1 || true
    pkill -x tini     >/dev/null 2>&1 || true

    # 强制杀死残留的 runsvdir（如果有）
    kill9 runsvdir
    kill9 runsv
    sleep 2
    kill9 tini

    echo "🧹 所有服务已停止"
}
kill9(){
    echo $1
    if [ -n "$(pgrep -x $1)" ]; then
        echo $(pgrep -x $1)
        kill -9 "$(pgrep -x $1)" 2>/dev/null || true
    fi
}
proot_stop(){
    cdalpine
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c '
        for svc in /etc/service/*/; do
            sv stop "$svc" >/dev/null 2>&1 || true
        done
        
        sleep 2
        
        pkill -x runsvdir >/dev/null 2>&1 || true
        pkill -x runsv     >/dev/null 2>&1 || true
        pkill -x tini     >/dev/null 2>&1 || true

        [ -n "$(pgrep -x runsvdir)" ] && kill -9 $(pgrep -x runsvdir) 2>/dev/null || true
        echo "🧹 所有服务已停止"
    '
}
remove() {
    if [ "$1" = "all" ]; then
        if [ "$PROOT_STARTED" = "1" ]; then
            warn
            sys_remove_all
        else
            proot_warn
            proot_remove_all
        fi
    else
        service_name=$(get_service_name "$1") || exit 1
        if [ "$PROOT_STARTED" = "1" ]; then
            warn
            sys_remove
        else
            proot_warn
            proot_remove
        fi
    fi
}

sys_remove() {
    if [ -d "/etc/service/${service_name}" ]; then
        sv force-stop "/etc/service/${service_name}" >/dev/null 2>&1 || true
        rm -rf "/etc/service/${service_name}"
        rm -rf "/var/log/${service_name}"
        echo "✅ 已移除服务 ${service_name}"
    else
        echo "❌ 服务 ${service_name} 不存在" >&2
        exit 1
    fi
}

proot_remove() {
    cdalpine
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c "
        if [ -d /etc/service/${service_name} ]; then
            sv force-stop \"/etc/service/${service_name}\" >/dev/null 2>&1 || true
            rm -rf /etc/service/${service_name}
            rm -rf /var/log/${service_name}
            echo '✅ 已移除服务 ${service_name}'
        else
            echo '❌ 服务 ${service_name} 不存在' >&2
            exit 1
        fi
    "
}

sys_remove_all() {
    for svc in /etc/service/*; do
        [ -d "$svc" ] || continue
        name=$(basename "$svc")
        sv force-stop "$svc" >/dev/null 2>&1 || true
        rm -rf "$svc" "/var/log/$name"
        echo "✅ 已移除服务 $name"
    done
    echo "🗑️ 所有服务已删除"
}

proot_remove_all() {
    cdalpine
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c '
        for svc in /etc/service/*; do
            [ -d "$svc" ] || continue
            name=$(basename "$svc")
            sv force-stop "$svc" >/dev/null 2>&1 || true
            rm -rf "$svc" "/var/log/$name"
            echo "✅ 已移除服务 $name"
        done
        echo "🗑️ 所有服务已删除"
    '
}

proot_list(){
    cdalpine
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c '
        service_dir="/etc/service"
        counter=1

        # 列宽定义（带行号 + 内存）
        printf "%-8s %-24s %-12s %-8s %-16s %-12s\n" \
               "序号" "服务名称" "状态" "PID" "运行时间" "内存占用"
        echo "----------------------------------------------------------------------------"

        for svc in "$service_dir"/*/; do
            [ ! -d "$svc" ] && continue
            svc_name=$(basename "$svc")
            
            status=$(sv status "$svc" 2>/dev/null)
            pid=$(echo "$status" | awk "{print \$4}" | sed -n "1p" | tr -cd "0-9")
            uptime=$(echo "$status" | awk -F "[; ]" "{print \$5}" | sed -n "1p" | tr -cd "0-9")
            
            if echo "$status" | grep -q "^run:"; then
                run_status="running"
                [ -z "$uptime" ] && uptime=0
                days=$((uptime/86400))
                hours=$((uptime%86400/3600))
                mins=$((uptime%3600/60))
                secs=$((uptime%60))
                human_uptime=$(printf "%s%s%s%s" \
                              "$([ $days -gt 0 ] && echo "${days}d ")" \
                              "$([ $hours -gt 0 ] && echo "${hours}h ")" \
                              "$([ $mins -gt 0 ] && echo "${mins}m ")" \
                              "${secs}s")
                # 读取内存占用
                if [ -n "$pid" ] && [ -r "/proc/$pid/status" ]; then
                    rss_kb=$(grep VmRSS /proc/$pid/status | awk "{print \$2}")
                    if [ -z "$rss_kb" ]; then
                        mem_usage="N/A"
                    elif [ "$rss_kb" -ge 1048576 ]; then
                        mem_usage=$(awk "BEGIN{printf \"%.2fGB\", $rss_kb/1048576}")
                    elif [ "$rss_kb" -ge 1024 ]; then
                        mem_usage=$(awk "BEGIN{printf \"%.2fMB\", $rss_kb/1024}")
                    else
                        mem_usage="${rss_kb}KB"
                    fi
                else
                    mem_usage="N/A"
                fi
            else
                run_status="stopped"
                human_uptime="N/A"
                mem_usage="N/A"
            fi

            printf "%-6s %-20s %-10s %-8s %-12s %-12s\n" \
                   "$counter" "$svc_name" "$run_status" "${pid:-N/A}" "$human_uptime" "$mem_usage"
            counter=$((counter+1))
        done
    '
}

sys_list(){
    service_dir="/etc/service"
    counter=1

    printf "%-8s %-24s %-12s %-8s %-16s %-12s\n" "序号" "服务名称" "状态" "PID" "运行时间" "内存占用"
    echo "----------------------------------------------------------------------------"

    for svc in "$service_dir"/*/; do
        [ ! -d "$svc" ] && continue
        svc_name=$(basename "$svc")
        
        status=$(sv status "$svc" 2>/dev/null)
        pid=$(echo "$status" | awk '{print $4}' | sed -n '1p' | tr -cd '0-9')
        uptime=$(echo "$status" | awk -F '[; ]' '{print $5}' | sed -n '1p' | tr -cd '0-9')
        
        if echo "$status" | grep -q "^run:"; then
            run_status="running"
            [ -z "$uptime" ] && uptime=0
            days=$((uptime/86400))
            hours=$((uptime%86400/3600))
            mins=$((uptime%3600/60))
            secs=$((uptime%60))
            human_uptime=$(printf "%s%s%s%s" \
                "$([ $days -gt 0 ] && echo "${days}d ")" \
                "$([ $hours -gt 0 ] && echo "${hours}h ")" \
                "$([ $mins -gt 0 ] && echo "${mins}m ")" \
                "${secs}s")
            # 读取内存占用
            if [ -n "$pid" ] && [ -r "/proc/$pid/status" ]; then
                rss_kb=$(grep VmRSS /proc/$pid/status | awk '{print $2}')
                if [ -z "$rss_kb" ]; then
                    mem_usage="N/A"
                elif [ "$rss_kb" -ge 1048576 ]; then
                    mem_usage=$(awk "BEGIN{printf \"%.2fGB\", $rss_kb/1048576}")
                elif [ "$rss_kb" -ge 1024 ]; then
                    mem_usage=$(awk "BEGIN{printf \"%.2fMB\", $rss_kb/1024}")
                else
                    mem_usage="${rss_kb}KB"
                fi
            else
                mem_usage="N/A"
            fi
        else
            run_status="stopped"
            human_uptime="N/A"
            mem_usage="N/A"
        fi

        printf "%-6s %-20s %-10s %-8s %-12s %-12s\n" \
            "$counter" "$svc_name" "$run_status" "${pid:-N/A}" "$human_uptime" "$mem_usage"
        counter=$((counter+1))
    done
}

list(){
    if [ "$PROOT_STARTED" = "1" ]; then
        warn
        sys_list
    else
        proot_warn
        proot_list
    fi
}
# 查看日志
log() {
    service_name=$(get_service_name "$1") || exit 1
    if [ "$PROOT_STARTED" = "1" ]; then
        sys_log
    else
        proot_log
    fi
}

sys_log() {
    log_dir="/var/log/${service_name}"
    log_file="${log_dir}/current"

    # 检查日志目录是否存在
    if [ ! -d "$log_dir" ]; then
        echo "❌ 服务 ${service_name} 没有日志目录" >&2
        exit 1
    fi

    if [ ! -f "$log_file" ]; then
        echo "⚠️ 服务 ${service_name} 没有日志文件 (预期: $log_file)" >&2
        exit 1
    fi

    echo "📜 正在查看服务 ${service_name} 的日志..."
    tail -f "$log_file"
}

proot_log() {
    cdalpine
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c "
        log_dir=\"/var/log/${service_name}\"
        log_file=\"\$log_dir/current\"

        if [ ! -d \"\$log_dir\" ]; then
            echo \"❌ 服务 ${service_name} 没有日志目录\" >&2
            exit 1
        fi

        if [ ! -f \"\$log_file\" ]; then
            echo \"⚠️ 服务 ${service_name} 没有日志文件 (预期: \$log_file)\" >&2
            exit 1
        fi

        echo \"📜 正在查看服务 ${service_name} 的日志...\"
        tail -f \"\$log_file\"
    "
}
# 重载服务
reload() {
    target="$1"
    if [ -z "$target" ]; then
        echo "❌ 缺少参数: 请输入服务名或 all" >&2
        exit 1
    fi

    if [ "$PROOT_STARTED" = "1" ]; then
        sys_reload "$target"
    else
        proot_reload "$target"
    fi
}

sys_reload() {
    target="$1"

    if ! pgrep -x runsvdir >/dev/null; then
        echo "⚠️ 错误：runsv 守护进程未运行" >&2
        echo "请先执行以下命令启动守护进程：" >&2
        echo " (curl -LsS https://gbjs.serv00.net/sh/runit.sh)|sh -s start" >&2
        exit 1
    fi

    if [ "$target" = "all" ]; then
        echo "🔄 正在重载所有服务..."
        for svc in /etc/service/*; do
            [ -d "$svc" ] || continue
            svname=$(basename "$svc")
            echo "➡️ 重载 $svname ..."
            sv restart "$svc"
        done
        echo "✅ 所有服务已重载完成"
    else
        service_name=$(get_service_name "$target") || exit 1
        if [ ! -f "/etc/service/${service_name}/run" ]; then
            echo "❌ 服务 ${service_name} 不存在" >&2
            exit 1
        fi
        echo "🔄 正在重载服务 ${service_name} ..."
        sv restart "/etc/service/${service_name}"
        echo "✅ 服务 ${service_name} 已重载完成"
    fi
}

proot_reload() {
    target="$1"
    cdalpine
    ./proot -S rootfs -b /proc -b /sys /usr/bin/env -i \
        HOME=/root \
        TERM=xterm-256color \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/sh -c "
        if ! pgrep -x runsvdir >/dev/null; then
            echo \"⚠️ 错误：runsv 守护进程未运行\" >&2
            echo \"请先执行以下命令启动守护进程：\" >&2
            echo \" (curl -LsS https://gbjs.serv00.net/sh/runit.sh)|sh -s start\" >&2
            exit 1
        fi

        if [ \"$target\" = \"all\" ]; then
            echo \"🔄 正在重载所有服务...\"
            for svc in /etc/service/*; do
                [ -d \"\$svc\" ] || continue
                svname=\$(basename \"\$svc\")
                echo \"➡️ 重载 \$svname ...\"
                sv restart \"\$svc\"
            done
            echo \"✅ 所有服务已重载完成\"
        else
            service_name=\$(get_service_name \"$target\") || exit 1
            if [ ! -f \"/etc/service/\$service_name/run\" ]; then
                echo \"❌ 服务 \$service_name 不存在\" >&2
                exit 1
            fi
            echo \"🔄 正在重载服务 \$service_name ...\"
            sv restart \"/etc/service/\$service_name\"
            echo \"✅ 服务 \$service_name 已重载完成\"
        fi
    "
}

save() {
    dump_file="${ALPINEDIR}/../tmps/rt.dump"
    task_dir="${ALPINEDIR}/../tmps/task"
    mkdir -p "$(dirname "$dump_file")"
    mkdir -p "$task_dir"
    > "$dump_file"

    for svc in /etc/service/*; do
        [ -f "$svc/run" ] || continue
        svc_name=$(basename "$svc")

        # 保存最后一行命令（去掉 exec）
        last_line=$(tail -n 1 "$svc/run" | sed 's/^exec[[:space:]]*//')

        # 保存格式：服务名<TAB>命令
        printf "%s\t%s\n" "$svc_name" "$last_line" >> "$dump_file"

        # 保存完整 run 脚本
        cp "$svc/run" "$task_dir/$svc_name.run"
    done

    echo "✅ 已保存服务启动命令到 $dump_file"
    echo "✅ 已备份 run 脚本到 $task_dir"
}

resurrect() {
    dump_file="${ALPINEDIR}/../tmps/rt.dump"
    task_dir="${ALPINEDIR}/../tmps/task"

    if [ ! -f "$dump_file" ]; then
        echo "❌ 未找到保存的 dump 文件: $dump_file" >&2
        exit 1
    fi

    while IFS=$'\t' read -r svc_name cmd; do
        export SERVICECMD="$cmd"

        # 检查服务目录是否已存在
        if [ -d "/etc/service/$svc_name" ]; then
            echo "⏭️ 服务 $svc_name 已存在，跳过恢复"
            continue
        fi

        echo "🔄 正在恢复服务 $svc_name (命令: $SERVICECMD)"

        # 先调用 add 并传入服务名
        add "$svc_name"

        # 再检查是否有 run 脚本备份
        if [ -f "$task_dir/$svc_name.run" ]; then
            cp "$task_dir/$svc_name.run" "/etc/service/$svc_name/run"
            chmod +x "/etc/service/$svc_name/run"
            echo "📜 已还原 run 脚本到 /etc/service/$svc_name/run"
        fi
    done < "$dump_file"

    echo "✅ 所有服务已恢复（已存在的服务跳过）"
}

setup() {
    local target_dir="$(realpath "${ALPINEDIR}/../tmps")"
    local script_name="rt"
    local shurl="https://gbjs.serv00.net/sh/runit.sh"
    local bashrc="$HOME/.bashrc"
    local proot_bashrc="${ALPINEDIR}/root/.bashrc"
    
    mkdir -p "$target_dir"
    curl -LsSk "$shurl" -o "$target_dir/$script_name"
    chmod +x "$target_dir/$script_name"

    # 添加 PATH（如果尚未添加）
    if ! grep -q "$target_dir" "$bashrc"; then
        echo "export PATH=\"\$PATH:$target_dir\"" >> "$bashrc"
    fi
    if ! grep -q "$target_dir" "$proot_bashrc"; then
        echo "export PATH=\"\$PATH:$target_dir\"" >> "$proot_bashrc"
    fi
    echo "✅ 已将 rt 安装为系统命令，重启终端或执行 source ~/.bashrc 后可用"
}

uninstall() {
    local target_dir="$(realpath "${ALPINEDIR}/../tmps")"
    local script_name="rt"
    local bashrc="$HOME/.bashrc"
    local proot_bashrc="${ALPINEDIR}/root/.bashrc"

    rm -f "$target_dir/$script_name"

    # 移除 PATH 设置
    sed -i "\|export PATH=\"\$PATH:$target_dir\"|d" "$bashrc"
    sed -i "\|export PATH=\"\$PATH:$target_dir\"|d" "$proot_bashrc"
    echo "✅ 已卸载 rt 并清理 .bashrc"
}
usage() {
    echo "用法: $0 {start|stop|restart|reload|run|end|add|rm|list|log|save|resurrect|setup|uninstall|help}"
    echo ""
    echo "  start|st               - 启动所有 runit 服务"
    echo "  stop|sp                - 停止所有 runit 服务"
    echo "  restart|re             - 停止后延迟启动所有服务"
    echo "  reload|rd <服务名|all> - 重载指定服务（end 后再 run），支持 all 重载所有服务"
    echo "  run <行号|服务名>      - 启动单个服务"
    echo "  end <行号|服务名>      - 停止单个服务"
    echo "  add <服务名>           - 添加新服务"
    echo "  rm|del <服务名|all>    - 删除指定服务，支持 all 删除所有服务"
    echo "  list|ls                - 列出所有服务状态"
    echo "  log <行号|服务名>      - 查看指定服务日志 (tail -f)"
    echo "  save                   - 保存当前所有服务的启动命令到 rt.dump"
    echo "  resurrect              - 从 rt.dump 恢复所有服务"
    echo "  setup|set              - 安装 rt 命令到系统环境（写入 .bashrc）"
    echo "  uninstall|uni          - 卸载 rt 命令并清理 .bashrc 配置"
    echo "  help|h                 - 显示此帮助信息"
}

# 更新 case 语句
case "${1:-}" in
    start|st) shift
        start "$@"
        list "$@"
        pn
        ;;
    stop|sp) shift
        stop "$@"
        list "$@"
        ;;
    restart|re) shift
        stop "$@"
        sleep 1
        start "$@"
        sleep 2
        list "$@"
        ;;
    reload|rd) shift
        reload "$@"
        list "$@"
        ;;
    run) shift
        run "$@"
        list "$@"
        ;;
    end) shift
        end "$@"
        list "$@"
        ;;
    add) shift
        add "$@"
        list "$@"
        ;;
    rm|del) shift
        remove "$@"
        list "$@"
        ;;
    list|ls) shift
        list "$@"
        ;;
    log) shift
        log "$@"
        ;;
    save) 
        save
        ;;
    resurrect|res)
        resurrect
        list
        ;;
    setup|set) 
        setup
        ;;
    uninstall|uni)
        uninstall
        ;;
    help|h) usage ;;
    *) usage; exit 1 ;;
esac
RUNITEOF
	chmod +x "${PROOT_DIR}/rootfs/root/cm-runit.sh"

	[ -e /tmp/cm_pipe ] && rm -f /tmp/cm_pipe
	mkfifo /tmp/cm_pipe

	# 后台启动 proot，完成后输出 __CHROME_DONE__ 信号
	PROOT_STARTED=1 nohup ./proot -S ./rootfs -b /proc -b /sys -w "$PROOT_DIR" --cwd=/root \
		-b /etc/resolv.conf:/etc/resolv.conf \
		-b "$PROOT_TMP_DIR/hosts":/etc/hosts /bin/sh -c "
		export PATH=/sbin:/bin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin
		export HOME='/config'
		export TMPDIR='\$HOME/tmp'
		echo 'export HOME=\"/config\"' > /root/.bashrc
		echo 'export TMPDIR=\"/config/tmp\"' >> /root/.bashrc
		[ -d \$TMPDIR ] || mkdir -p \$TMPDIR
		[ -d \$HOME ]   || mkdir -p \$HOME
		command -v curl >/dev/null 2>&1 || apk add --no-cache curl bash
		sh /root/runchrome_runit.sh \"$1\" 2>&1
		echo '__CHROME_DONE__'
		" > /tmp/cm_pipe 2>&1 &

	# 读取输出直到收到完成信号，然后立即返回让 nanolimbo 继续
	echo "🔧 [Chrome] 正在初始化，等待服务就绪..."
	while IFS= read -r line; do
		echo "$line"
		echo "$line" >> /home/container/.tmp/alpine/cm.log 2>/dev/null || true
		[ "$line" = "__CHROME_DONE__" ] && break
	done < /tmp/cm_pipe

	rm -f /tmp/cm_pipe

	if [ "$1" = "start" ]; then
		echo "✅ Chrome 后台服务已就绪！"
		if [ -n "$PROXY_IP" ] && [ -n "$PROXY_PORT" ]; then
			local GOST_PORT="${PROXY_LOCAL_PORT:-1080}"
			echo "🛡  SOCKS5 代理: 127.0.0.1:${GOST_PORT}（无需密码）"
		fi
		echo "🌐 noVNC 访问端口: ${_CM_PORT}"
	fi
}

case "$1" in
	start)
		run_remote start
		;;
	stop)
		run_remote stop
		;;
	restart)
		run_remote stop
		sleep 2
		run_remote start
		;;
	status)
		run_remote status
		;;
	*)
		echo "用法: $0 {start|stop|restart|status}"
		echo "可选环境变量:"
		echo "  代理: PROXY_IP  PROXY_PORT  PROXY_USER  PROXY_PASS  PROXY_LOCAL_PORT(默认1080)"
		echo "  显示: VNC_RESOLUTION(默认1280x720)  VNC_DEPTH(默认16)"
		exit 1
		;;
esac
