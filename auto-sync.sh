#!/bin/sh
# auto-sync.sh
#
# 自动同步 upstream 并补全 season_id / video_sn，最后 git push
#
# Token 读取顺序：--token 参数 > 环境变量 GITHUB_TOKEN
#   > GITHUB_TOKEN_FILE 指向的文件；公共代理层的写操作另可由 git credential store 供给。
# GITHUB_TOKEN_FILE 在 auto-sync.conf 中配置，建议权限 600。
# --token 参数会留在 shell 历史里，仅用于测试。
#
# 用法：
#   sh auto-sync.sh                  # 普通运行
#   sh auto-sync.sh --force          # 跳过上游同步
#   sh auto-sync.sh --force-push     # 强制推送测试
#   sh auto-sync.sh --test-commit    # 创建测试提交
#   sh auto-sync.sh --test-full      # 测试完整流程
#   sh auto-sync.sh --publish        # 本机 npm publish
#   sh auto-sync.sh --dry-run        # 上游同步照常进行，补全只检测不写入数据
#
# cron 示例：
#   0 3 * * * sh /root/bangumi-data/helper/auto-sync.sh >> /root/bangumi-data/auto-sync.log 2>&1
#
set -e

# ── 配置 ─────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HELPER_DIR="$SCRIPT_DIR"
BANGUMI_DATA_DIR="../bangumi-data"
STATS_FILE="/tmp/auto-sync-stats.json"
LOG_PREFIX="[auto-sync $(date '+%Y-%m-%d %H:%M:%S')]"

# 相对路径以脚本所在目录为基准，绝对路径原样使用
resolve_path() {
  case "$1" in
    /* | [A-Za-z]:/*) printf '%s\n' "$1" ;;
    *)
      local p="$SCRIPT_DIR/$1"
      (cd "$p" 2>/dev/null && pwd) || printf '%s\n' "$p"
      ;;
  esac
}

# 环境变量与命令行参数先于配置文件提供；配置文件不承载 token 值
GITHUB_TOKEN_ENV="${GITHUB_TOKEN:-}"
GITHUB_TOKEN_FROM_ARG=0

# ── 配置加载 ─────────────────────────────────────────────────────────
#
# 脚本只提供默认值，实际取值来自 auto-sync.conf。加载顺序为
# 默认值 → 配置文件 → 命令行参数，后者覆盖前者。
# 各字段含义与示例见 auto-sync.conf.example。

GITHUB_USER=""
GITHUB_TOKEN_FILE="$HOME/.github_token"

NETLIFY_PROXY=""
WRITE_PROXY_PATH=""
READ_PROXY_PATH=""
API_PROXY_PATH=""

WRITE_PROXY_PREFIX=""
READ_PROXY_PREFIX=""
API_PROXY_PREFIX=""

GITHUB_PROXIES=""
HTTP_PROXY_LIST=""

ORIGIN_BANGUMI_DATA=""
ORIGIN_HELPER=""
UPSTREAM_BANGUMI_DATA=""
UPSTREAM_HELPER=""

DINGTALK_PROXY_URL=""
ENABLE_DINGTALK_NOTIFY=1
NOTIFY_TIMEOUT=5

ENABLE_COMMIT_GUARD=1
GUARD_STATE_FILE="$SCRIPT_DIR/.sync-guard-state"

# 配置文件路径可由环境变量指定，默认与脚本同目录。
# 配置属于本机状态，不进入版本库；首次运行时按示例生成一份待填写。
CONFIG_FILE="${AUTO_SYNC_CONFIG:-$SCRIPT_DIR/auto-sync.conf}"
CONFIG_EXAMPLE="$(dirname "$CONFIG_FILE")/auto-sync.conf.example"
if [ ! -f "$CONFIG_FILE" ]; then
  if [ -f "$CONFIG_EXAMPLE" ]; then
    # 生成时去除回车，避免 Windows 换行在 sh 下破坏配置行
    if tr -d '\r' < "$CONFIG_EXAMPLE" > "$CONFIG_FILE" 2>/dev/null; then
      echo "$LOG_PREFIX: 已生成配置文件 $CONFIG_FILE，请填写其中的环境相关值后重新运行。" >&2
    else
      echo "$LOG_PREFIX ERROR: 无法写入配置文件 $CONFIG_FILE。" >&2
    fi
  else
    echo "$LOG_PREFIX ERROR: 配置文件 $CONFIG_FILE 与示例 $CONFIG_EXAMPLE 均不存在。" >&2
  fi
  exit 1
fi

# 配置可能由 Windows 编辑器写入 CRLF；按字节数判断，去除回车后再加载
CONFIG_BYTES=$(wc -c < "$CONFIG_FILE" 2>/dev/null | tr -d ' ')
CONFIG_BYTES_LF=$(tr -d '\r' < "$CONFIG_FILE" 2>/dev/null | wc -c | tr -d ' ')
if [ -n "$CONFIG_BYTES" ] && [ "$CONFIG_BYTES" != "$CONFIG_BYTES_LF" ]; then
  CONFIG_SOURCE="${TMPDIR:-/tmp}/auto-sync-conf.$$"
  if (umask 077; tr -d '\r' < "$CONFIG_FILE" > "$CONFIG_SOURCE") 2>/dev/null; then
    # shellcheck source=auto-sync.conf
    . "$CONFIG_SOURCE"
    rm -f "$CONFIG_SOURCE"
  else
    # shellcheck source=auto-sync.conf
    . "$CONFIG_FILE"
  fi
else
  # shellcheck source=auto-sync.conf
  . "$CONFIG_FILE"
fi

GITHUB_TOKEN="$GITHUB_TOKEN_ENV"
if [ -n "$GITHUB_TOKEN_FILE" ]; then
  GITHUB_TOKEN_FILE=$(resolve_path "$GITHUB_TOKEN_FILE")
fi
BANGUMI_DATA_DIR=$(resolve_path "$BANGUMI_DATA_DIR")
STATS_FILE=$(resolve_path "$STATS_FILE")
GUARD_STATE_FILE=$(resolve_path "$GUARD_STATE_FILE")

# 派生反代地址：上游路径确定后统一拼接，配置里只需提供路径片段
WRITE_PROXY="${NETLIFY_PROXY}${WRITE_PROXY_PATH}"
READ_PROXY="${NETLIFY_PROXY}${READ_PROXY_PATH}"
API_PROXY="${NETLIFY_PROXY}${API_PROXY_PATH}"

DO_PUBLISH=0
DRY_RUN=0
FORCE=0
FORCE_PUSH=0
TEST_COMMIT=0
TEST_FULL=0

# 守卫判定结果，推送阶段据此补推遗留提交
GUARD_SKIP=0
GUARD_PENDING_PUSH=0
GUARD_CURRENT_COMMIT=""
GUARD_SYNCED_COMMIT=""
GUARD_RECORD_STATE=1

# ── 参数解析 ─────────────────────────────────────────────────────────────

while [ $# -gt 0 ]; do
  case "$1" in
    --publish)      DO_PUBLISH=1; shift ;;
    --dry-run)      DRY_RUN=1; shift ;;
    --force)        FORCE=1; shift ;;
    --force-push)   FORCE_PUSH=1; shift ;;
    --test-commit)  TEST_COMMIT=1; shift ;;
    --test-full)    TEST_FULL=1; shift ;;
    --token)
      shift
      if [ -n "$1" ] && ! echo "$1" | grep -q "^-"; then
        GITHUB_TOKEN="$1"
        GITHUB_TOKEN_FROM_ARG=1
        echo "$LOG_PREFIX WARNING: --token 参数会将 token 留在 shell 历史里，建议使用 ~/.github_token 文件。" >&2
        shift
      fi
      ;;
    --user)
      shift
      if [ -n "$1" ] && ! echo "$1" | grep -q "^-"; then
        GITHUB_USER="$1"
        shift
      fi
      ;;
    --http-proxy)
      shift
      if [ -n "$1" ] && ! echo "$1" | grep -q "^-"; then
        HTTP_PROXY_LIST="$1"
        shift
      fi
      ;;
    -*) echo "未知参数: $1" >&2; exit 1 ;;
    *)  # 位置参数当作 token
      if [ -z "$GITHUB_TOKEN" ] && echo "$1" | grep -q "^ghp_"; then
        GITHUB_TOKEN="$1"
        GITHUB_TOKEN_FROM_ARG=1
        echo "$LOG_PREFIX WARNING: 位置参数传 token 会留在 shell 历史里，建议使用 ~/.github_token 文件。" >&2
      fi
      shift
      ;;
  esac
done

# ── Token 读取（优先级：参数 > 环境变量 > GITHUB_TOKEN_FILE） ──────────

if [ -n "$GITHUB_TOKEN" ]; then
  if [ "$GITHUB_TOKEN_FROM_ARG" = "1" ]; then
    GITHUB_TOKEN_SRC="命令行参数（不建议）"
  else
    GITHUB_TOKEN_SRC="环境变量 GITHUB_TOKEN"
  fi
elif [ -n "$GITHUB_TOKEN_FILE" ] && [ -f "$GITHUB_TOKEN_FILE" ]; then
  GITHUB_TOKEN="$(cat "$GITHUB_TOKEN_FILE" | tr -d ' \n\r')"
  GITHUB_TOKEN_SRC="$GITHUB_TOKEN_FILE 文件"
else
  GITHUB_TOKEN_SRC="未配置"
fi

# 检测 git credential store 是否登记了公共代理的凭据。
# 未配置 GITHUB_TOKEN 时，这是向公共代理完成写操作的唯一凭据来源。
CREDENTIAL_STORE_OK=0
if command -v git >/dev/null 2>&1; then
  if git config --global credential.helper 2>/dev/null | grep -q "store" && [ -f ~/.git-credentials ]; then
    if grep -q "gh-proxy" ~/.git-credentials 2>/dev/null; then
      CREDENTIAL_STORE_OK=1
    fi
  fi
fi

# --test-full 自动开启 test-commit + publish 模式
if [ "$TEST_FULL" = "1" ]; then
  TEST_COMMIT=1
  DO_PUBLISH=1
fi

# ── 工具函数 ─────────────────────────────────────────────────────────────

# 诊断信息走 stderr，stdout 留给 curl_github 与 git_ls_remote_with_proxy 的数据输出
log() {
  echo "$LOG_PREFIX $1" >&2
}

get_cst_time() {
  TZ='CST-8' date '+%Y年%m月%d日 %H:%M:%S'
}

# 获取上游 bangumi-data 最新 tag 信息
# 输出到全局变量：UPSTREAM_VER, UPSTREAM_TAG_DT, UPSTREAM_TAG_DT_CST
get_upstream_info() {
  # 通过 GitHub API 获取最新 tag（匿名，无 rate limit 问题）
  # 使用 curl_github 带代理回退，避免路由器上直连 api.github.com 不通
  local api_out
  api_out=$(curl_github "${API_PROXY_PREFIX}/tags?per_page=10" 10 || echo "[]")

  # 一次解析同时给出版本号与 commit 详情地址。
  # API 顺序按创建时间排列，不能据此认定最大版本，需在语义化版本中取最大值。
  # 从标准输入读取 JSON，不依赖平台特定的设备路径
  local tag_info
  tag_info=$(echo "$api_out" | node -e "
    let d=[];
    try { d=JSON.parse(require('fs').readFileSync(0,'utf8').trim()||'[]'); } catch(e){}
    if (!Array.isArray(d)) d=[];
    const vs = d.map(x => x && x.name ? String(x.name).replace(/^v/,'') : '')
                .filter(v => /^\d+\.\d+\.\d+$/.test(v));
    vs.sort((a, b) => {
      const pa = a.split('.').map(Number), pb = b.split('.').map(Number);
      for (let i = 0; i < 3; i++) { if (pa[i] !== pb[i]) return pa[i] - pb[i]; }
      return 0;
    });
    const ver = vs.length ? vs[vs.length - 1] : '';
    const t = d.find(x => x && String(x.name || '').replace(/^v/,'') === ver);
    console.log(ver);
    console.log(t && t.commit && t.commit.url ? t.commit.url : '');
  " 2>/dev/null)
  UPSTREAM_VER=$(printf '%s\n' "$tag_info" | sed -n '1p')
  local commit_url
  commit_url=$(printf '%s\n' "$tag_info" | sed -n '2p')

  UPSTREAM_TAG_DT=""
  UPSTREAM_TAG_DT_CST=""
  if [ -n "$commit_url" ]; then
    # 同样使用代理回退获取 commit 详情
    local commit_out
    commit_out=$(curl_github "$commit_url" 10 || echo "{}")
    UPSTREAM_TAG_DT=$(echo "$commit_out" | node -e "
      let d={};
      try { d=JSON.parse(require('fs').readFileSync(0,'utf8').trim()||'{}'); } catch(e){}
      if(d.committer && d.committer.date) console.log(d.committer.date);
      else if(d.commit && d.commit.committer && d.commit.committer.date) console.log(d.commit.committer.date);
    " 2>/dev/null)
    # 转成 CST
    if [ -n "$UPSTREAM_TAG_DT" ]; then
      UPSTREAM_TAG_DT_CST=$(TZ='CST-8' date -d "$UPSTREAM_TAG_DT" '+%Y-%m-%d %H:%M UTC+8' 2>/dev/null \
        || echo "$UPSTREAM_TAG_DT")
    fi
  fi

  # API 失败时回退用 ls-remote 只拿版本号（带代理回退）
  # 只纳入语义化版本标签，排除 delete 等非版本 tag：
  # 字母开头的引用经 sort -V 会排在数字之后，tail -1 会误取该引用为版本号
  if [ -z "$UPSTREAM_VER" ]; then
    UPSTREAM_VER=$(git_ls_remote_with_proxy --tags "$UPSTREAM_BANGUMI_DATA" \
      | grep -v '\^{}' | awk '{print $2}' \
      | sed -E 's|^refs/tags/v?||' \
      | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
  fi

  # 取不到版本时保持为空，由调用方决定跳过发布
  if [ -z "$UPSTREAM_TAG_DT_CST" ]; then
    UPSTREAM_TAG_DT_CST="未知时间"
  fi
}

# 计算下一个发布版本号
#
# 版本号乘数扩充法：发布的 Patch = 上游 Patch × 100 + 内部修订次数
#   主版本号和次版本号与上游保持一致，Patch 末尾两位用于内部发布。
#
#   上游 patch 升级（up > curUpstreamPatch）→ 对齐上游 × 100，内部重置：
#     示例：cur=0.3.21702, up=0.3.218 → 0.3.21800
#   上游未变（up == curUpstreamPatch）→ 内部修订 +1：
#     示例：cur=0.3.21700, up=0.3.217 → 0.3.21701
#   上游 major/minor 升级 → 跟随上游，内部重置：
#     示例：cur=0.3.21705, up=0.4.0 → 0.4.0
#
# 参数：$1=CUR_VER（当前版本字符串），$2=UP_VER（上游版本字符串）
# 以命令前置赋值把版本传入环境变量，避免把 shell 变量嵌进 JS 字符串
calc_next_version() {
  CUR_VER="$1" UP_VER="$2" node -e "
    const cur_raw = process.env.CUR_VER;
    const up_str  = process.env.UP_VER;

    function parseVer(s) {
      const m = String(s || '').trim().match(/^(\d+)\.(\d+)\.(\d+)$/);
      // 版本号不合法时直接失败，由调用方跳过发布，避免发布错误版本
      if (!m) { console.error('invalid version: ' + s); process.exit(1); }
      return [Number(m[1]), Number(m[2]), Number(m[3])];
    }

    const cur = parseVer(cur_raw);
    const up  = parseVer(up_str);

    // 从当前版本号提取上游追踪版本和内部修订次数
    const curUpstreamPatch = Math.floor(cur[2] / 100);
    const curInternal = cur[2] % 100;

    let next;
    if (up[0] > cur[0] || (up[0] === cur[0] && up[1] > cur[1])) {
      // 上游 major 或 minor 升级：跟随上游，内部重置
      next = [up[0], up[1], up[2] * 100];
    } else if (up[2] > curUpstreamPatch) {
      // 上游 patch 升级：对齐上游 × 100，内部重置
      next = [cur[0], cur[1], up[2] * 100];
    } else {
      // 上游未变：内部修订 +1
      next = [cur[0], cur[1], curUpstreamPatch * 100 + (curInternal + 1)];
    }

    console.log(next.join('.'));
  " 2>/dev/null
}

send_dingtalk_notification() {
  local title="$1"
  local message="$2"

  if [ "$ENABLE_DINGTALK_NOTIFY" != "1" ]; then return 0; fi
  if ! command -v curl >/dev/null 2>&1; then
    log "警告: curl 不可用，无法发送钉钉通知。"
    return 1
  fi

  local escaped_message=$(echo "$message" | sed 's/\\/\\\\/g' | sed 's/"/\\"/g' | sed ':a;N;$!ba;s/\n/\\n/g')
  local escaped_title=$(echo "$title" | sed 's/\\/\\\\/g' | sed 's/"/\\"/g')
  local json_data="{\"title\":\"${escaped_title}\",\"message\":\"${escaped_message}\"}"

  curl -s -X POST "$DINGTALK_PROXY_URL" \
    -H "Content-Type: application/json" \
    -d "$json_data" \
    -m "$NOTIFY_TIMEOUT" >/dev/null 2>&1 || true
}

die() {
  local detail="$1"
  echo "$LOG_PREFIX ERROR: $detail" >&2
  # 推送阶段已产生的各仓库结果一并带出，便于分辨「部分成功」的情形
  if [ -n "${PUSH_SUMMARY:-}" ]; then
    detail="$detail

🚀 **推送:**
${PUSH_SUMMARY}"
  fi
  send_dingtalk_notification "auto-sync 执行失败" "❌ 错误: $detail

时间: $(get_cst_time)
来自：bangumi data"
  exit 1
}

# ── Git 反代链路 ─────────────────────────────────────────────────────────────
#
# 主机到 GitHub 的通路按以下顺序递进，任一步成功即结束：
#
#   1. Netlify 边缘反代：三个专用路径按「URL 前缀整体替换」改写目标地址，
#      由 git 的 url.<base>/.insteadOf 完成。写操作需要凭据随链路抵达
#      GitHub，因此凭据放在反代 URL 的 userinfo 段，git 据此向反代主机发出
#      Basic Authorization，边缘函数以原请求头转发给 GitHub 完成鉴权。
#   2. 局域网 HTTP 隧道：HTTP CONNECT 转发，凭据对隧道透明，
#      仅在 HTTP_PROXY_LIST 非空且隧道可达时启用。
#   3. 直连：最后兜底。
#
# insteadOf 依赖 URL 前缀的精确匹配，因此 git 操作一律使用脚本内写明的
# GitHub 规范地址，不引用仓库里的 remote 别名。

# 把 GitHub 规范地址改写成对应的 Netlify 反代地址
# 未匹配到已知前缀时原样返回，交由调用方继续尝试隧道或直连
to_proxy_url() {
  case "$1" in
    "${WRITE_PROXY_PREFIX}"*) printf '%s\n' "${WRITE_PROXY}/${1#${WRITE_PROXY_PREFIX}}" ;;
    "${READ_PROXY_PREFIX}"*)  printf '%s\n' "${READ_PROXY}/${1#${READ_PROXY_PREFIX}}" ;;
    # API 前缀不带尾斜杠，剩余部分自带前导斜杠，直接相接以免多出一个斜杠
    "${API_PROXY_PREFIX}"*)   printf '%s\n' "${API_PROXY}${1#${API_PROXY_PREFIX}}" ;;
    *)                        printf '%s\n' "$1" ;;
  esac
}

# 装配 git 的 url.<base>/.insteadOf 重写参数
#
# $1 传 auth 时，把凭据放进自有仓库那条规则的 URL userinfo 段
# 结果写入 PROXY_ARG_* 三个变量，调用处不加引号展开即得 "-c" 与
# "url.<base>/.insteadOf=<prefix>" 两个词
set_proxy_args() {
  local write_base="$WRITE_PROXY"
  if [ "$1" = "auth" ] && [ -n "$GITHUB_TOKEN" ]; then
    write_base="https://${GITHUB_USER}:${GITHUB_TOKEN}@${WRITE_PROXY#https://}"
  fi
  PROXY_ARG_WRITE="-c url.${write_base}/.insteadOf=${WRITE_PROXY_PREFIX}"
  PROXY_ARG_READ="-c url.${READ_PROXY}/.insteadOf=${READ_PROXY_PREFIX}"
  PROXY_ARG_API="-c url.${API_PROXY}/.insteadOf=${API_PROXY_PREFIX}"
}

# 逐个尝试公共 GitHub 代理
#
# 这类代理把完整目标 URL 拼接在自己之后，形态与 Netlify 边缘反代不同，
# 因而每个节点都要独立构造一套重写规则：
#   https://github.com/<owner>/<repo>.git
#     → https://<代理>/https://github.com/<owner>/<repo>.git
#
# auth 模式把凭据放入代理 URL 的 userinfo 段；plain 模式下 git 自行向
# credential store 索取该代理主机的凭据，无凭据时以匿名身份请求。
#
# $1=操作  $2=仓库地址  $3=分支或 refspec  $4=仓库标签  $5=附加参数
# $6=auth|plain
try_public_proxies() {
  local action="$1"
  local repo="$2"
  local ref="$3"
  local repo_path="$4"
  local extra_args="$5"
  local mode="$6"

  [ -z "$GITHUB_PROXIES" ] && return 1

  local old_ifs="$IFS"
  local proxy target
  IFS=','
  for proxy in $GITHUB_PROXIES; do
    IFS="$old_ifs"
    [ -z "$proxy" ] && continue

    target="url.${proxy}/https://github.com/"
    if [ "$mode" = "auth" ] && [ -n "$GITHUB_TOKEN" ]; then
      target="url.https://${GITHUB_USER}:${GITHUB_TOKEN}@${proxy#https://}/https://github.com/"
    fi

    if git -c "${target}.insteadOf=https://github.com/" \
          $action "$repo" "$ref" $extra_args --quiet 2>/dev/null; then
      log "$action ($repo_path) 经公共代理 $proxy 完成"
      return 0
    fi
    log "$action ($repo_path) 公共代理 $proxy 失败"
    IFS=','
  done
  IFS="$old_ifs"
  return 1
}

# 经 Netlify 边缘反代执行 git 操作，逐层回退：
# 边缘反代 → 公共代理 → 局域网 HTTP 隧道 → 直连
#
# $1=操作(push/fetch/pull)  $2=仓库的 GitHub 规范地址  $3=分支或 refspec
# $4=日志中标识仓库的名称  $5=附加给 git 的参数
git_with_proxy() {
  local action="$1"
  local repo="$2"
  local ref="$3"
  local repo_path="$4"
  local extra_args="${5:-}"

  export GIT_TERMINAL_PROMPT=0

  # push 需要凭据随链路抵达 GitHub，其余操作走不带凭据的只读链路
  if [ "$action" = "push" ]; then
    set_proxy_args auth
  else
    set_proxy_args plain
  fi

  # 1. Netlify 边缘反代
  if git $PROXY_ARG_WRITE $PROXY_ARG_READ $PROXY_ARG_API \
        $action "$repo" "$ref" $extra_args --quiet 2>/dev/null; then
    log "$action ($repo_path) 经 Netlify 边缘反代完成"
    return 0
  fi
  log "$action ($repo_path) 边缘反代不可用，尝试公共代理..."

  # 2. 公共 GitHub 代理
  # 写操作把凭据嵌入代理 URL；没有 GITHUB_TOKEN 时交给 credential store 供给，
  # 两者皆无则该层完成不了写操作，跳过以免空跑一轮。
  if [ "$action" != "push" ] || [ -n "$GITHUB_TOKEN" ] || [ "$CREDENTIAL_STORE_OK" = "1" ]; then
    local public_mode="plain"
    if [ "$action" = "push" ] && [ -n "$GITHUB_TOKEN" ]; then
      public_mode="auth"
    fi
    if try_public_proxies "$action" "$repo" "$ref" "$repo_path" "$extra_args" "$public_mode"; then
      return 0
    fi
  else
    log "$action ($repo_path) 缺少公共代理凭据（无 GITHUB_TOKEN，credential store 未登记），跳过该层"
  fi

  # 3. 局域网 HTTP 隧道（HTTP CONNECT 转发，凭据对隧道透明）
  if [ -n "$HTTP_PROXY_LIST" ]; then
    local old_ifs="$IFS"
    IFS=','
    for hp in $HTTP_PROXY_LIST; do
      IFS="$old_ifs"
      if git -c "http.proxy=$hp" $action "$repo" "$ref" $extra_args --quiet 2>/dev/null; then
        log "$action ($repo_path) 经 HTTP 隧道 $hp 完成"
        return 0
      fi
      log "$action ($repo_path) HTTP 隧道 $hp 失败"
      IFS=','
    done
    IFS="$old_ifs"
  fi

  # 4. 直连
  log "$action ($repo_path) 隧道不可用，尝试直连..."
  if git $action "$repo" "$ref" $extra_args --quiet 2>/dev/null; then
    log "$action ($repo_path) 直连完成"
    return 0
  fi

  log "$action ($repo_path) 所有路径均失败，错误详情："
  local final_out
  final_out=$(git $action "$repo" "$ref" $extra_args 2>&1) || true
  echo "$final_out" | sed 's/^/  | /' >&2

  # 远端已含所推内容时 git 判定无需推送，网络层的断开不改变该结论
  if echo "$final_out" | grep -q "Everything up-to-date" \
    && ! echo "$final_out" | grep -qE "(send-pack: unexpected disconnect|the remote end hung up unexpectedly)"; then
    log "$action ($repo_path) 远端已是最新（Everything up-to-date）"
    return 0
  fi

  echo "$LOG_PREFIX ERROR: $action ($repo_path) 边缘反代、公共代理、HTTP 隧道与直连均失败（详情见上方）" >&2
  return 1
}

# GitHub HTTP API 请求（带反代回退）
# 用法：curl_github <url> [timeout]
# 尝试顺序与 git_with_proxy 一致：
# Netlify 边缘反代 → 公共代理 → 局域网 HTTP 隧道 → 直连
# 成功时输出响应到 stdout 并返回 0，失败返回 1
curl_github() {
  local url="$1"
  local timeout="${2:-10}"
  local out
  local proxied
  local old_ifs="$IFS"
  local hp
  local proxy

  proxied=$(to_proxy_url "$url")

  if out=$(curl -s -m "$timeout" "$proxied" 2>/dev/null) && [ -n "$out" ]; then
    log "curl ($url) 经 Netlify 边缘反代完成"
    echo "$out"
    return 0
  fi
  log "curl ($url) 边缘反代不可用，尝试公共代理..."

  IFS=','
  for proxy in $GITHUB_PROXIES; do
    IFS="$old_ifs"
    [ -z "$proxy" ] && continue
    if out=$(curl -s -m "$timeout" "${proxy}/${url}" 2>/dev/null) && [ -n "$out" ]; then
      log "curl ($url) 经公共代理 $proxy 完成"
      echo "$out"
      return 0
    fi
    IFS=','
  done
  IFS="$old_ifs"

  log "curl ($url) 公共代理不可用，尝试局域网 HTTP 隧道..."

  if [ -n "$HTTP_PROXY_LIST" ]; then
    IFS=','
    for hp in $HTTP_PROXY_LIST; do
      IFS="$old_ifs"
      if out=$(curl -s -m "$timeout" --proxy "$hp" "$url" 2>/dev/null) && [ -n "$out" ]; then
        log "curl ($url) 经 HTTP 隧道 $hp 完成"
        echo "$out"
        return 0
      fi
      IFS=','
    done
    IFS="$old_ifs"
  fi

  log "curl ($url) 隧道不可用，尝试直连..."
  if out=$(curl -s -m "$timeout" "$url" 2>/dev/null) && [ -n "$out" ]; then
    log "curl ($url) 直连完成"
    echo "$out"
    return 0
  fi

  log "curl ($url) 所有路径均失败"
  return 1
}

# git ls-remote（带反代回退）
# 用法：git_ls_remote_with_proxy <args...>（参数直接传递给 git ls-remote）
# 尝试顺序与 git_with_proxy 一致：
# Netlify 边缘反代 → 公共代理 → 局域网 HTTP 隧道 → 直连
# 成功时输出结果到 stdout 并返回 0，失败返回 1
git_ls_remote_with_proxy() {
  local out
  local old_ifs="$IFS"
  local hp
  local proxy

  set_proxy_args plain

  if out=$(GIT_TERMINAL_PROMPT=0 git $PROXY_ARG_WRITE $PROXY_ARG_READ $PROXY_ARG_API \
        ls-remote "$@" 2>/dev/null) && [ -n "$out" ]; then
    log "ls-remote 经 Netlify 边缘反代完成"
    echo "$out"
    return 0
  fi
  log "ls-remote 边缘反代不可用，尝试公共代理..."

  IFS=','
  for proxy in $GITHUB_PROXIES; do
    IFS="$old_ifs"
    [ -z "$proxy" ] && continue
    if out=$(GIT_TERMINAL_PROMPT=0 \
          git -c "url.${proxy}/https://github.com/.insteadOf=https://github.com/" \
          ls-remote "$@" 2>/dev/null) && [ -n "$out" ]; then
      log "ls-remote 经公共代理 $proxy 完成"
      echo "$out"
      return 0
    fi
    IFS=','
  done
  IFS="$old_ifs"

  log "ls-remote 公共代理不可用，尝试局域网 HTTP 隧道..."

  if [ -n "$HTTP_PROXY_LIST" ]; then
    IFS=','
    for hp in $HTTP_PROXY_LIST; do
      IFS="$old_ifs"
      if out=$(GIT_TERMINAL_PROMPT=0 git -c "http.proxy=$hp" -c "http.sslVerify=false" \
            ls-remote "$@" 2>/dev/null) && [ -n "$out" ]; then
        log "ls-remote 经 HTTP 隧道 $hp 完成"
        echo "$out"
        return 0
      fi
      IFS=','
    done
    IFS="$old_ifs"
  fi

  log "ls-remote 隧道不可用，尝试直连..."
  if out=$(GIT_TERMINAL_PROMPT=0 git ls-remote "$@" 2>/dev/null) && [ -n "$out" ]; then
    log "ls-remote 直连完成"
    echo "$out"
    return 0
  fi

  log "ls-remote 所有路径均失败"
  return 1
}

# ── 提交守卫 ─────────────────────────────────────────────────────────
#
# 状态文件记录上次运行时「上游 master 的提交 SHA」与「skip-list 内容指纹」。
# 两者均未变化则跳过本轮补全扫描，避免无数据变更时空跑。
#
# skip-list 指纹覆盖过期移出：条目过了 skipUntil 后由 isSkipped() 从文件中
# 移出，内容随之变化，指纹失配即触发补全。补全失败时不写入状态，下一轮
# 照常重跑。显式运行模式（--force / --force-push / --test-* / --publish /
# --dry-run）不走守卫，各自按原有语义执行。

# 计算 skip-list 内容指纹；文件不存在时返回固定空指纹。
# 以 git 的对象哈希作为内容摘要，脚本本身已依赖 git，不额外要求 cksum。
skip_list_fingerprint() {
  local f="$HELPER_DIR/skip-list.json"
  if [ ! -f "$f" ]; then
    echo "absent"
    return 0
  fi
  local fp
  fp=$(git -C "$HELPER_DIR" hash-object --no-filters -- "$f" 2>/dev/null)
  if [ -z "$fp" ]; then
    fp="size-$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
  fi
  printf '%s\n' "$fp"
}

# skip-list 存在已到期的条目时返回 0。
# 到期条目需要在扫描中释放并重试，守卫不能把它一起跳过。
skip_list_has_expired() {
  local f="$HELPER_DIR/skip-list.json"
  [ -f "$f" ] || return 1
  SKIP_PATH="$f" node -e "
    const fs = require('fs');
    let d = {};
    try { d = JSON.parse(fs.readFileSync(process.env.SKIP_PATH, 'utf8')); } catch (e) { process.exit(1); }
    const now = Date.now();
    for (const type of Object.keys(d || {})) {
      const group = d[type];
      if (!group || typeof group !== 'object') continue;
      for (const id of Object.keys(group)) {
        const entry = group[id];
        if (entry && entry.skipUntil && Date.parse(entry.skipUntil) <= now) process.exit(0);
      }
    }
    process.exit(1);
  "
}

# 读取指定仓库 master 的提交 SHA（复用代理链路）
remote_commit_sha() {
  git_ls_remote_with_proxy "$1" master 2>/dev/null | awk 'NR==1 {print $1}'
}

# 读取上游 bangumi-data master 的提交 SHA
upstream_commit_sha() {
  remote_commit_sha "$UPSTREAM_BANGUMI_DATA"
}

# 判断本轮 fetch 得到的上游提交是否已进入本地历史。
# merge 未完成时，上游 SHA 不能记为已补全，否则后续轮次会跳过该提交的数据。
upstream_is_merged() {
  local repo_path="$1"
  git -C "$repo_path" rev-parse -q --verify FETCH_HEAD >/dev/null 2>&1 || return 1
  git -C "$repo_path" merge-base --is-ancestor FETCH_HEAD HEAD 2>/dev/null
}

# 判断本地 HEAD 与自有远端 master 是否一致。
# 推送使用仓库 URL 而非 remote 别名，Git 不会维护 origin/master 跟踪引用，
# 因此以远端实际 SHA 作为依据。远端 SHA 取不到时按待推送处理。
has_unpushed_commits() {
  local repo_path="$1"
  local remote_url="$2"
  local local_sha remote_sha

  local_sha=$(git -C "$repo_path" rev-parse HEAD 2>/dev/null) || return 0
  remote_sha=$(remote_commit_sha "$remote_url")
  [ -n "$remote_sha" ] || return 0
  [ "$local_sha" != "$remote_sha" ]
}

# 状态文件格式：两行，第一行为 commit SHA，第二行为 skip-list 指纹
guard_state_read() {
  GUARD_LAST_COMMIT=""
  GUARD_LAST_FINGERPRINT=""
  if [ -f "$GUARD_STATE_FILE" ]; then
    GUARD_LAST_COMMIT="$(sed -n '1p' "$GUARD_STATE_FILE" 2>/dev/null | tr -d '\r')"
    GUARD_LAST_FINGERPRINT="$(sed -n '2p' "$GUARD_STATE_FILE" 2>/dev/null | tr -d '\r')"
  fi
}

guard_state_write() {
  local commit="$1"
  local fingerprint="$2"
  local dir
  dir=$(dirname "$GUARD_STATE_FILE")
  # 状态文件位于自定义子目录时，目录不存在会让写入静默失败
  [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || true
  printf '%s\n%s\n' "$commit" "$fingerprint" > "$GUARD_STATE_FILE" 2>/dev/null || true
}

# 读取补全失败总数。
# 补全成功且没有缺失项时不会生成统计文件，按 0 失败处理；
# 统计文件存在但不可解析时返回 -1，交由调用方保守处理。
fill_failure_count() {
  if [ ! -f "$STATS_FILE" ]; then
    echo "0"
    return 0
  fi
  local n
  n=$(STATS_PATH="$STATS_FILE" node -e "
    let s={};
    try { s=require(process.env.STATS_PATH); } catch(e){ console.log(-1); process.exit(0); }
    console.log(Number(s.season_id_failed||0)+Number(s.video_sn_failed||0)+Number(s.related_failed||0));
  " 2>/dev/null)
  case "$n" in
    '' | *[!0-9]*) echo "-1" ;;
    *) echo "$n" ;;
  esac
}

# 补全存在失败项时保留旧状态，下一轮继续重试；全部成功才记录本轮进度
guard_should_record_state() {
  [ "$GUARD_RECORD_STATE" = "1" ] \
    && [ -n "$GUARD_SYNCED_COMMIT" ] \
    && [ "$(fill_failure_count)" = "0" ]
}

# 判定是否跳过补全。结果写入 GUARD_SKIP（0=执行补全，1=跳过）
decide_guard() {
  GUARD_SKIP=0
  GUARD_PENDING_PUSH=0
  GUARD_RECORD_STATE=1
  # GUARD_CURRENT_COMMIT：远端当前 master，用于判定是否需要补全
  # GUARD_SYNCED_COMMIT：本轮实际合入本地历史的上游提交，用于写入状态
  GUARD_CURRENT_COMMIT=$(upstream_commit_sha)
  GUARD_SYNCED_COMMIT=""
  if [ "${UPSTREAM_FETCH_OK:-1}" = "1" ] && [ "${UPSTREAM_SYNC_OK:-1}" = "1" ]; then
    GUARD_SYNCED_COMMIT=$(git -C "$BANGUMI_DATA_DIR" rev-parse -q --verify FETCH_HEAD 2>/dev/null)
  fi

  if has_unpushed_commits "$BANGUMI_DATA_DIR" "$ORIGIN_BANGUMI_DATA" \
     || has_unpushed_commits "$HELPER_DIR" "$ORIGIN_HELPER"; then
    GUARD_PENDING_PUSH=1
  fi
  # 未同步上游或上游提交未合入时，上游 SHA 不能代表本地数据所基于的提交
  if [ "$FORCE" = "1" ] || [ "${UPSTREAM_FETCH_OK:-1}" = "0" ] \
     || [ "${UPSTREAM_SYNC_OK:-1}" = "0" ]; then
    GUARD_RECORD_STATE=0
  fi

  if [ "$ENABLE_COMMIT_GUARD" != "1" ]; then
    log "提交守卫已在配置中关闭。"
    return 0
  fi

  # 显式模式按各自语义执行，不受守卫影响
  if [ "$FORCE" = "1" ] || [ "$FORCE_PUSH" = "1" ] || [ "$TEST_COMMIT" = "1" ] \
     || [ "$TEST_FULL" = "1" ] || [ "$DO_PUBLISH" = "1" ] || [ "$DRY_RUN" = "1" ]; then
    log "显式运行模式，跳过守卫判定。"
    return 0
  fi

  # 上游同步阶段带来了新提交：必须补全
  if [ "$UPSTREAM_UPDATED" = "1" ]; then
    log "上游有新提交，执行补全。"
    return 0
  fi

  if [ "$GUARD_PENDING_PUSH" = "1" ]; then
    log "存在本地未推送提交，执行补全与推送。"
    return 0
  fi

  # 数据目录缺失时不能跳过，否则补全永远不会运行也不会报错
  if [ ! -d "$BANGUMI_DATA_DIR/data/items" ]; then
    log "数据目录不存在，执行补全以报告错误。"
    return 0
  fi

  # 本地有未提交的数据改动（含未跟踪文件）：必须完成本轮提交流程
  cd "$BANGUMI_DATA_DIR"
  if [ -n "$(git status --porcelain -- data/ 2>/dev/null)" ]; then
    log "本地数据有未提交改动，执行补全。"
    cd "$HELPER_DIR"
    return 0
  fi
  cd "$HELPER_DIR"

  local fingerprint
  fingerprint=$(skip_list_fingerprint)

  # 指纹计算失败时无法判定，保守执行且不写状态
  if [ -z "$fingerprint" ]; then
    GUARD_RECORD_STATE=0
    log "无法计算 skip-list 指纹，执行补全。"
    return 0
  fi

  # 取不到上游 SHA 时无法判定，保守执行
  if [ -z "$GUARD_CURRENT_COMMIT" ]; then
    GUARD_RECORD_STATE=0
    log "无法取得上游提交 SHA，执行补全。"
    return 0
  fi

  guard_state_read
  # 状态记录的提交必须已进入本地历史；仓库回退或状态文件迁移后不能据此跳过
  if [ -n "$GUARD_LAST_COMMIT" ] \
     && ! git -C "$BANGUMI_DATA_DIR" merge-base --is-ancestor "$GUARD_LAST_COMMIT" HEAD 2>/dev/null; then
    log "本地历史不包含状态记录的上游提交，执行补全。"
    return 0
  fi
  # 到期条目需要在下一次扫描中释放并重试
  if skip_list_has_expired; then
    log "skip-list 存在到期条目，执行补全。"
    return 0
  fi
  if [ "$GUARD_CURRENT_COMMIT" = "$GUARD_LAST_COMMIT" ] \
     && [ "$fingerprint" = "$GUARD_LAST_FINGERPRINT" ]; then
    GUARD_SKIP=1
    log "上游提交与 skip-list 均未变化，跳过补全扫描。"
  else
    log "上游提交或 skip-list 有变化，执行补全。"
  fi
}

# 清理上一次运行遗留的未解决合并冲突
cleanup_merge() {
  local repo_path="$1"
  (
    cd "$repo_path"
    if git ls-files --unmerged 2>/dev/null | grep -q .; then
      log "检测到未解决的合并冲突，正在中止并重置到 HEAD..."
      git merge --abort 2>/dev/null || true
      git reset --hard HEAD 2>/dev/null || true
      log "冲突已清理，仓库恢复到干净状态。"
    fi
  )
}

# 同步指定仓库的上游 master：合并 FETCH_HEAD 并自动解决 DU/UD 冲突。
# 结果写入 SYNC_FETCH_OK、SYNC_MERGED、SYNC_UPDATED 三个全局变量，
# 分别表示 fetch 是否成功、上游提交是否在本地历史、本轮是否带入上游提交。
# 合并 fetch 得到的 FETCH_HEAD，并自动解决 DU/UD 冲突。
# $1=仓库路径 $2=合并说明 $3=是否允许无关历史(0/1) $4=日志标签
merge_fetched_branch() {
  local repo_path="$1"
  local merge_msg="$2"
  local allow_unrelated="$3"
  local repo_label="$4"
  local f

  cd "$repo_path" || return 1
  if [ "$allow_unrelated" = "1" ]; then
    git merge FETCH_HEAD -X ours --allow-unrelated-histories -m "$merge_msg" 2>/dev/null || true
  else
    git merge FETCH_HEAD -X ours -m "$merge_msg" 2>/dev/null || true
  fi

  # merge 失败后，检测并自动解决冲突
  #   git ls-files --unmerged 无法检测 DU/UD（modify/delete）冲突，
  #   必须用 git status --porcelain 补检。
  #   冲突状态前缀：UU=内容冲突，DU=我们删了上游改了，UD=我们改了上游删了
  if git ls-files --unmerged 2>/dev/null | grep -q . \
      || git status --porcelain 2>/dev/null | grep -qE '^(UU|DU|UD)'; then
    log "$repo_label 检测到合并冲突，正在自动解决..."
    for f in $(git status --porcelain 2>/dev/null | grep '^DU ' | cut -c4-); do
      log "  冲突(DU) $f：本地无此文件，上游仍有内容，保留本地状态"
      git rm -f -- "$f" 2>/dev/null || true
    done
    for f in $(git status --porcelain 2>/dev/null | grep '^UD ' | cut -c4-); do
      log "  冲突(UD) $f：上游无此文件，本地仍有内容，保留本地版本"
      git checkout --ours -- "$f" 2>/dev/null || true
      git add -- "$f" 2>/dev/null || true
    done
    git -c user.name="auto-sync" -c user.email="auto-sync@localhost" \
      commit --no-edit 2>/dev/null || true
    log "$repo_label 冲突已自动解决，合并完成。"
  elif git status --porcelain 2>/dev/null | grep -qE '^(DU|UD|UU|AA)'; then
    log "$repo_label 无法自动解决的冲突，重置到 HEAD..."
    git merge --abort 2>/dev/null || true
    git reset --hard HEAD 2>/dev/null || true
  fi
}

sync_upstream() {
  local repo_path="$1"
  local upstream_url="$2"
  local repo_label="$3"
  local merge_msg="$4"
  local was_merged

  SYNC_FETCH_OK=0
  SYNC_MERGED=0
  SYNC_UPDATED=0

  cd "$repo_path" || return 0
  cleanup_merge "$repo_path"

  # fetch 失败时不合并 FETCH_HEAD，避免引入陈旧的引用
  if ! git_with_proxy fetch "$upstream_url" master "$repo_label"; then
    log "$repo_label fetch 失败，本轮保留本地内容。"
    return 0
  fi
  SYNC_FETCH_OK=1

  # 无法切换到 master 时不合并，避免把上游提交合入其他分支
  if ! git checkout master --quiet 2>/dev/null; then
    log "WARN: $repo_label 无法切换到 master，本轮跳过上游合并。"
    return 0
  fi
  was_merged=0
  if upstream_is_merged "$repo_path"; then
    was_merged=1
  fi
  # 合并说明显式给出：git 的默认标题会把 insteadOf 改写后的反代地址写进去
  merge_fetched_branch "$repo_path" "$merge_msg" 0 "$repo_label"

  if upstream_is_merged "$repo_path"; then
    SYNC_MERGED=1
  else
    log "WARN: $repo_label 上游提交未进入本地历史，本轮不更新守卫状态。"
  fi
  # 只有上游提交在本轮进入本地历史才算上游有更新；
  # 合并失败后产生的其他提交不应触发发版
  if [ "$was_merged" = "0" ] && [ "$SYNC_MERGED" = "1" ]; then
    SYNC_UPDATED=1
  fi
}

# HTTP 代理连通性测试（用 git 真实测试）
test_http_proxy() {
  local hp="$1"
  # 用 git ls-remote 测试：通过代理访问 GitHub，5 秒超时
  if GIT_TERMINAL_PROMPT=0 git -c "http.proxy=$hp" \
        -c "http.sslVerify=false" \
        ls-remote --heads "$ORIGIN_BANGUMI_DATA" 2>/dev/null \
        | head -1 | grep -q "refs/heads"; then
    return 0
  else
    return 1
  fi
}

# ── 检查依赖 ─────────────────────────────────────────────────────────────

command -v git  >/dev/null 2>&1 || die "git 未安装"
command -v node >/dev/null 2>&1 || die "node 未安装"

git -C "$HELPER_DIR" rev-parse --git-dir >/dev/null 2>&1 || die "helper 仓库路径无效: $HELPER_DIR"
git -C "$BANGUMI_DATA_DIR" rev-parse --git-dir >/dev/null 2>&1 \
  || die "bangumi-data 仓库路径无效: $BANGUMI_DATA_DIR"

log "=== 开始自动同步 ==="
log "helper:       $HELPER_DIR"
log "bangumi-data: $BANGUMI_DATA_DIR"
log "stats:        $STATS_FILE"
log "token:        ${GITHUB_TOKEN_SRC}"
if [ "$CREDENTIAL_STORE_OK" = "1" ]; then
  log "cred store:   ~/.git-credentials 已登记公共代理凭据"
fi

# ── HTTP 代理连通性测试（只保留可用的） ────────────────────────────────────

if [ -n "$HTTP_PROXY_LIST" ]; then
  log "测试 HTTP 代理连通性..."
  TESTED_LIST=""
  OLD_IFS="$IFS"
  IFS=','
  for hp in $HTTP_PROXY_LIST; do
    IFS="$OLD_IFS"
    if test_http_proxy "$hp"; then
      TESTED_LIST="${TESTED_LIST}${hp},"
      log "HTTP 代理可用: $hp"
    else
      log "HTTP 代理不可用（已跳过）: $hp"
    fi
    IFS=','
  done
  IFS="$OLD_IFS"
  HTTP_PROXY_LIST="$TESTED_LIST"
  if [ -z "$HTTP_PROXY_LIST" ]; then
    log "所有 HTTP 代理均不可用，已清空备选列表。"
  fi
fi

# ── 同步 bangumi-data 上游 ────────────────────────────────────────────────────

UPSTREAM_UPDATED=0  # 记录上游是否带来新提交（用于决定是否发布新版本）
UPSTREAM_FETCH_OK=1
UPSTREAM_SYNC_OK=0

if [ "$FORCE" = "1" ]; then
  log "--force 模式：跳过上游同步，直接进行补全..."
else
  log "同步 bangumi-data 上游..."
  sync_upstream "$BANGUMI_DATA_DIR" "$UPSTREAM_BANGUMI_DATA" \
    "bangumi-data/bangumi-data" "merge: 同步上游 bangumi-data"
  UPSTREAM_FETCH_OK="$SYNC_FETCH_OK"
  UPSTREAM_SYNC_OK="$SYNC_MERGED"
  UPSTREAM_UPDATED="$SYNC_UPDATED"

  if [ "$UPSTREAM_UPDATED" = "1" ]; then
    log "上游有新提交，将创建触发提交。"
  else
    log "上游无新提交。"
  fi
  log "bangumi-data 同步完成。"
fi

# ── 同步 helper 上游 ────────────────────────────────────────────────────

if [ "$FORCE" = "1" ]; then
  log "--force 模式：跳过 helper 上游同步。"
else
  log "同步 helper 上游..."
  sync_upstream "$HELPER_DIR" "$UPSTREAM_HELPER" \
    "bangumi-data/helper" "merge: 同步上游 helper"
  log "helper 同步完成。"
fi

# ── 运行 fill-missing-ids.js 补全缺失字段 ────────────────────────────────────

decide_guard

if [ "$GUARD_SKIP" = "1" ]; then
  # 无上游提交变化、无 skip-list 变化、无本地待提交数据时直接结束，
  # 不产生提交、不推送、不发送钉钉通知
  log "本轮无待处理内容，结束。"
  rm -f "$STATS_FILE"
  exit 0
fi

log "开始补全缺失的 season_id / video_sn..."
cd "$BANGUMI_DATA_DIR"

# 状态判定只使用本次补全生成的统计，运行前清除该文件
rm -f "$STATS_FILE" 2>/dev/null || true

if [ "$DRY_RUN" = "1" ]; then
  node "$HELPER_DIR/fill-missing-ids.js" --data-dir "$BANGUMI_DATA_DIR/data/items" --dry-run
  log "[dry-run] 完成，未写入文件。"
  exit 0
fi

if node "$HELPER_DIR/fill-missing-ids.js" --data-dir "$BANGUMI_DATA_DIR/data/items" --stats-file "$STATS_FILE"; then
  log "补全完成。"
  # 全部条目成功后才记录实际合入的上游提交与补全后的指纹；
  # 存在失败项时保留旧状态，保证下一轮继续重试
  if guard_should_record_state; then
    guard_state_write "$GUARD_SYNCED_COMMIT" "$(skip_list_fingerprint)"
  fi
else
  # 上游有更新时，即使补全失败也要继续发布（上游数据已有变化）
  if [ "$UPSTREAM_UPDATED" = "1" ]; then
    log "WARN: fill-missing-ids.js 失败，但上游有更新，继续创建触发提交..."
    send_dingtalk_notification "补全任务失败（仍将继续发布）" "⚠️ fill-missing-ids.js 执行失败，但上游有更新，将继续发布新版本\n\n时间: $(get_cst_time)\n来自：bangumi data"
  else
    send_dingtalk_notification "补全任务失败" "❌ fill-missing-ids.js 执行失败\n\n时间: $(get_cst_time)\n来自：bangumi data"
    die "fill-missing-ids.js 执行失败"
  fi
fi

# ── 提交数据变更 ──────────────────────────────────────────────────────────────

cd "$BANGUMI_DATA_DIR"

# 检查 data/ 目录是否有文件变更
if git diff --quiet data/ && git diff --cached --quiet data/; then
  if [ "$TEST_COMMIT" = "1" ]; then
    log "--test-commit：创建测试提交以验证推送链路..."
    echo "# test-commit $(date '+%Y-%m-%d %H:%M:%S')" >> .gitignore
    git add .gitignore
    git commit -m "test: 推送链路测试 [$(date '+%Y-%m-%d %H:%M:%S')]"
    DATA_COMMITTED=1
  elif [ "$UPSTREAM_UPDATED" = "1" ]; then
    # 上游有更新但补全后数据文件无变化：仍需一个提交以触发 GitHub Actions 发布
    log "上游有更新，补全后数据文件无变化，创建触发提交以触发 GitHub Actions 发布..."
    echo "# upstream-sync $(date '+%Y-%m-%d %H:%M:%S')" >> .gitignore
    git add .gitignore
    git commit -m "chore: 跟随上游更新 [$(date '+%Y-%m-%d')]"
    DATA_COMMITTED=1
  else
    log "数据文件无变化，跳过提交。"
    DATA_COMMITTED=0
  fi
else
  log "提交数据更新..."
  git add data/
  git commit -m "data: 自动同步并补全 season_id/video_sn [$(date '+%Y-%m-%d')]"
  DATA_COMMITTED=1
fi

# ── 可选：npm publish（建议改用 GitHub Actions）────────────────────────
#
# 版本号策略（乘数扩充法）：
#   测试模式 (--test-commit / --test-full)：
#     使用 0.3.200-test.1, 0.3.200-test.2 ... 格式
#     -test 后缀保证和正式版完全隔离，npm 不会冲突
#   正式模式：
#     发布 Patch = 上游 Patch × 100 + 内部修订次数（详见 calc_next_version 函数注释）
#     上游 patch 升级 → 对齐上游 × 100（如 0.3.21702 → 0.3.21800）
#     上游未变 → 内部修订 +1（如 0.3.21700 → 0.3.21701）
#
# 触发条件：上游有更新（UPSTREAM_UPDATED=1）或数据文件有补全提交（DATA_COMMITTED=1）
#
if [ "$DO_PUBLISH" = "1" ] && ([ "$UPSTREAM_UPDATED" = "1" ] || [ "$DATA_COMMITTED" = "1" ]); then
  if ! command -v npm >/dev/null 2>&1; then
    log "WARNING: npm 未安装，跳过发布。"
  else
    log "构建并发布到 npm... (DATA_COMMITTED=$DATA_COMMITTED, DO_PUBLISH=$DO_PUBLISH)"
    set +e

    # 获取上游版本信息（用于版本号计算和通知）
    log "正在获取上游版本信息..."
    get_upstream_info
    log "上游版本信息获取完成: UPSTREAM_VER=$UPSTREAM_VER"

    CURRENT_VER=$(node -e "console.log(require('./package.json').version)" 2>/dev/null)
    log "当前 package.json 版本: ${CURRENT_VER:-未知}"

    if [ "$TEST_COMMIT" = "1" ] || [ "$TEST_FULL" = "1" ]; then
      # 测试模式：0.3.200-test.1, 0.3.200-test.2, ...
      # 用本地文件记录测试序号，避免调用 npm view（路由器上会卡住）
      TEST_BASE="0.3.200-test"
      TEST_COUNTER_FILE="$HELPER_DIR/.test_version_counter"
      if [ -f "$TEST_COUNTER_FILE" ]; then
        LATEST_TEST=$(cat "$TEST_COUNTER_FILE" 2>/dev/null || echo "0")
      else
        LATEST_TEST="0"
      fi
      TEST_NUM=$((LATEST_TEST + 1))
      echo "$TEST_NUM" > "$TEST_COUNTER_FILE"
      NEXT_VER="${TEST_BASE}.${TEST_NUM}"
      log "测试模式：版本号 = $NEXT_VER (基于 0.3.200-test 序列)"
    else
      # 正式模式：根据当前版本与上游版本的关系计算下一版本号
      # 详见 calc_next_version 函数注释
      if [ -z "$UPSTREAM_VER" ]; then
        log "WARNING: 无法获取上游版本，跳过本地发布，由 GitHub Actions 处理。"
        PUBLISH_STATUS="⚠️ 无法获取上游版本，走 Actions"
        NEXT_VER=""
      elif [ -z "$CURRENT_VER" ]; then
        log "WARNING: 无法读取当前版本，跳过本地发布。"
        PUBLISH_STATUS="⚠️ 无法读取当前版本，走 Actions"
        NEXT_VER=""
      else
        NEXT_VER=$(calc_next_version "$CURRENT_VER" "$UPSTREAM_VER")
        if [ -n "$NEXT_VER" ]; then
          log "版本计算：当前版=$CURRENT_VER, 上游版=$UPSTREAM_VER, 下一个版=$NEXT_VER"
          log "上游 tag 时间: $UPSTREAM_TAG_DT_CST"
        else
          log "WARNING: 版本计算失败，跳过本地发布。"
          PUBLISH_STATUS="⚠️ 版本计算失败，走 Actions"
        fi
      fi
    fi

    if [ -n "$NEXT_VER" ]; then
      log "开始 npm run build..."
      npm run build
      BUILD_EXIT=$?
      log "npm run build 完成，退出码: $BUILD_EXIT"

      log "设置 package.json 版本: $NEXT_VER"
      npm pkg set version="$NEXT_VER"
      PKG_EXIT=$?
      log "npm pkg set 完成，退出码: $PKG_EXIT"

      log "提交版本变更..."
      git add package.json
      git commit -m "chore(release): $NEXT_VER [skip ci]"
      COMMIT_EXIT=$?
      log "git commit 完成，退出码: $COMMIT_EXIT"
      git tag -f "v$NEXT_VER" >/dev/null 2>&1
      log "git tag v$NEXT_VER 完成"

      log "开始 npm publish..."
      if npm publish --access public --tag latest 2>&1; then
        log "已发布 @wan0ge/bangumi-data@$NEXT_VER"
        PUBLISH_STATUS="✅ 已发布 v$NEXT_VER"
      else
        PUBLISH_EXIT=$?
        log "WARNING: npm publish 失败（可能未登录），退出码: $PUBLISH_EXIT，版本提交和 tag 将随推送一起提交，由 GitHub Actions 发布。"
        send_dingtalk_notification "npm publish 失败" "⚠️ npm publish 失败，版本提交已创建，将由 GitHub Actions 发布。

版本: v${NEXT_VER}
时间: $(get_cst_time)
来自：bangumi data" 2>/dev/null || true
        PUBLISH_STATUS="⚠️ 本地发布失败，走 Actions"
      fi
      log "npm publish 部分完成"
    else
      log "跳过本地版本发布，由 GitHub Actions 处理。"
    fi
    set -e
  fi
fi

# ── 推送到 GitHub ──────────────────────────────────────────────────────────────

if [ "$DATA_COMMITTED" = "1" ] || [ "$FORCE_PUSH" = "1" ] || [ "$GUARD_PENDING_PUSH" = "1" ]; then
  [ "$FORCE_PUSH" = "1" ] && log "--force-push 模式：即使无数据变更也测试推送链路..."
  [ "$GUARD_PENDING_PUSH" = "1" ] && log "存在本地未推送提交，执行推送..."

  # 逐仓库累计推送结果，失败通知据此区分「部分成功」的情形
  PUSH_SUMMARY=""

  # 推送 bangumi-data（含重试，先取回落再推）
  log "推送 bangumi-data 到 GitHub..."
  cd "$BANGUMI_DATA_DIR"
  PUSH_TRIES=0
  PUSH_OK=0
  while [ $PUSH_TRIES -lt 3 ]; do
    PUSH_TRIES=$((PUSH_TRIES + 1))
    cleanup_merge "$BANGUMI_DATA_DIR"
    # 先取回落后再合并。合并说明显式给出，避免默认标题写入反代地址
    # fetch 失败时不合并 FETCH_HEAD，避免引入陈旧或错位的引用
    if git_with_proxy fetch "$ORIGIN_BANGUMI_DATA" master "bangumi-data/bangumi-data"; then
      merge_fetched_branch "$BANGUMI_DATA_DIR" "merge: 同步远端 bangumi-data" 1 "bangumi-data/bangumi-data"
    else
      log "fetch 失败，跳过同步远程..."
    fi
    # 先推 master 分支（不含 tags）
    if git_with_proxy push "$ORIGIN_BANGUMI_DATA" master "bangumi-data/bangumi-data"; then
      PUSH_OK=1
      PUSH_SUMMARY="${PUSH_SUMMARY}* bangumi-data: ✅ 已推送
"
      log "bangumi-data master 推送成功。"
      break
    fi
    if [ $PUSH_TRIES -lt 3 ]; then
      log "bangumi-data 推送失败 (尝试 $PUSH_TRIES/3)，30秒后重试..."
      sleep 30
    fi
  done
  if [ $PUSH_OK -ne 1 ]; then
    PUSH_SUMMARY="${PUSH_SUMMARY}* bangumi-data: ❌ 推送失败
"
    die "bangumi-data 推送失败（master 分支），已重试3次"
  fi

  # 推 tags：用本次构建的 NEXT_VER，不重新读 package.json（避免在 helper 目录读到旧版本）
  log "推送 bangumi-data tags..."
  NEXT_VER_TAG="v$NEXT_VER"
  if [ -n "$NEXT_VER_TAG" ] && [ "$NEXT_VER_TAG" != "v" ]; then
    remote_ref="$(git_ls_remote_with_proxy --tags "$ORIGIN_BANGUMI_DATA" "refs/tags/$NEXT_VER_TAG" | awk '{print $1}')"
    local_ref="$(git rev-parse "$NEXT_VER_TAG" 2>/dev/null)"
    if [ -z "$remote_ref" ]; then
      log "tag $NEXT_VER_TAG 远端不存在，创建..."
      git tag -f "$NEXT_VER_TAG" >/dev/null 2>&1
      git_with_proxy push "$ORIGIN_BANGUMI_DATA" "refs/tags/$NEXT_VER_TAG" "bangumi-data/bangumi-data (tag $NEXT_VER_TAG)"
    elif [ "$local_ref" != "$remote_ref" ]; then
      log "tag $NEXT_VER_TAG 远端指向不同 commit ($remote_ref)，强制更新..."
      git tag -f "$NEXT_VER_TAG" >/dev/null 2>&1
      git_with_proxy push "$ORIGIN_BANGUMI_DATA" "refs/tags/$NEXT_VER_TAG" "bangumi-data/bangumi-data (tag $NEXT_VER_TAG)" "--force"
    else
      log "tag $NEXT_VER_TAG 远端已存在且相同，跳过。"
    fi
  else
    log "NEXT_VER 为空，跳过 tag 推送。"
  fi
  log "bangumi-data 推送完成。"

  # 推送 helper（含重试，先 pull 再 push）
  log "推送 helper 到 GitHub..."
  cd "$HELPER_DIR"
  PUSH_TRIES=0
  PUSH_OK=0
  while [ $PUSH_TRIES -lt 3 ]; do
    PUSH_TRIES=$((PUSH_TRIES + 1))
    cleanup_merge "$HELPER_DIR"
    # fetch 失败时不合并 FETCH_HEAD，避免引入陈旧或错位的引用
    if git_with_proxy fetch "$ORIGIN_HELPER" master "bangumi-data/helper"; then
      merge_fetched_branch "$HELPER_DIR" "merge: 同步远端 helper" 0 "bangumi-data/helper"
    else
      log "fetch 失败，跳过同步远程..."
    fi
    if git_with_proxy push "$ORIGIN_HELPER" master "bangumi-data/helper"; then
      PUSH_OK=1
      PUSH_SUMMARY="${PUSH_SUMMARY}* helper: ✅ 已推送
"
      break
    fi
    if [ $PUSH_TRIES -lt 3 ]; then
      log "helper 推送失败 (尝试 $PUSH_TRIES/3)，30秒后重试..."
      sleep 30
    fi
  done
  if [ $PUSH_OK -ne 1 ]; then
    PUSH_SUMMARY="${PUSH_SUMMARY}* helper: ❌ 推送失败
"
    die "helper 推送失败，已重试3次"
  fi
  log "helper 推送完成。"
else
  log "无数据变更，跳过推送。"
fi

log "=== 自动同步完成 ==="

# ── 钉钉通知（仅在有实际数据提交时发送）────────────────────────────
# 注意：无变更的静默运行不发送通知，避免每天刷屏
#
if [ "$DATA_COMMITTED" = "1" ]; then
  # 读取补全统计
  if [ -f "$STATS_FILE" ]; then
    SEASON_FILLED=$(node -e "console.log(require('$STATS_FILE').season_id_filled || 0)" 2>/dev/null || echo "0")
    SEASON_FAILED=$(node -e "console.log(require('$STATS_FILE').season_id_failed || 0)" 2>/dev/null || echo "0")
    VIDEO_FILLED=$(node -e "console.log(require('$STATS_FILE').video_sn_filled || 0)" 2>/dev/null || echo "0")
    VIDEO_FAILED=$(node -e "console.log(require('$STATS_FILE').video_sn_failed || 0)" 2>/dev/null || echo "0")
    FILES_MODIFIED=$(node -e "console.log(require('$STATS_FILE').files_modified || 0)" 2>/dev/null || echo "0")
    GAMER_LABEL=$(node -e "console.log(require('$STATS_FILE').gamer_url_label || '?')" 2>/dev/null || echo "?")
    SKIPPED=$(node -e "console.log(require('$STATS_FILE').skipped_count || 0)" 2>/dev/null || echo "0")
    SKIP_ACTIVE=$(node -e "console.log(require('$STATS_FILE').skip_list_active || 0)" 2>/dev/null || echo "0")
    SKIP_TOTAL=$(node -e "console.log(require('$STATS_FILE').skip_list_total || 0)" 2>/dev/null || echo "0")
    STATS_SECTION="
📊 **补全统计:**
* season_id: 补全 ${SEASON_FILLED} 条 / 失败 ${SEASON_FAILED} 条
* video_sn: 补全 ${VIDEO_FILLED} 条 / 失败 ${VIDEO_FAILED} 条
* 修改文件: ${FILES_MODIFIED} 个
* gamer 线路: ${GAMER_LABEL}

📋 **Skip-list:**
* 本次跳过: ${SKIPPED} 条
* 活跃跳过: ${SKIP_ACTIVE} 条 / 追踪 ${SKIP_TOTAL} 条"
    rm -f "$STATS_FILE"
  else
    STATS_SECTION=""
  fi

  # 确保有上游信息（正式模式时 get_upstream_info 已在 publish 部分调用过）
  if [ -z "$UPSTREAM_VER" ]; then
    get_upstream_info
  fi

  if [ -n "$NEXT_VER" ] && [ -n "${PUBLISH_STATUS:-}" ]; then
    VERSION_SECTION="
📦 **发布:**
* 我们的版本: v${NEXT_VER}
* 上游版本: v${UPSTREAM_VER:-未知} (${UPSTREAM_TAG_DT_CST})
* 状态: ${PUBLISH_STATUS}"
  elif [ -n "$NEXT_VER" ]; then
    VERSION_SECTION="
📦 **版本:** v${NEXT_VER}
* 基于上游: v${UPSTREAM_VER:-未知} (${UPSTREAM_TAG_DT_CST})"
  elif [ -n "${PUBLISH_STATUS:-}" ]; then
    VERSION_SECTION="
📦 **版本:**
* 状态: ${PUBLISH_STATUS}"
  else
    VERSION_SECTION="
* 上游版本: v${UPSTREAM_VER:-未知} (${UPSTREAM_TAG_DT_CST})"
  fi

  # 判断是数据补全还是测试提交
  if [ "$TEST_COMMIT" = "1" ] || [ "$FORCE_PUSH" = "1" ]; then
    RUN_MODE="🧪 **测试模式**"
  else
    RUN_MODE=""
  fi

  send_dingtalk_notification "auto-sync 执行成功" "✅ 自动同步任务已完成。${RUN_MODE}
${VERSION_SECTION}
${STATS_SECTION}

🚀 **推送:**
${PUSH_SUMMARY}

时间: $(get_cst_time)
来自：bangumi data"
else
  log "无数据变更，跳过钉钉通知。"

  # 清理 stats 文件（有数据但无变更时也可能存在）
  [ -f "$STATS_FILE" ] && rm -f "$STATS_FILE"
fi
