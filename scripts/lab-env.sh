# shellcheck shell=bash
# このコピー専用の Compose プロジェクト名を決める（scripts/lab.sh・reproduce.sh・verify_fixed.sh が source する）。
#
# 名前は docker-compose.yml の name:（ブランチごとの基本名）に、このコピーの絶対パスの SHA-256 の先頭8桁を足したもの。
# 例：/home/me/labs/a で main なら jusnity-lab-b3-03-main-1a2b3c4d。別のディレクトリのコピーは別の名前になり、
# 同じブランチを複数コピーしても、コンテナ・ネットワーク・ボリュームを取り違えない。
#
# 名前を自分で決めたいときは LAB_COMPOSE_PROJECT を指定する。シェルに別の COMPOSE_PROJECT_NAME が残っているときは、
# 別のコピーの名前を引き継いだおそれがあるので止める。
# どの名前でも、そのプロジェクトのコンテナが別の作業ディレクトリから作られていたら止める（lab_check_owner）。
# コンテナが無くボリュームだけが残っているときは、Compose がボリュームに作業ディレクトリのラベルを付けないため、
# 名前がこのコピー既定の名前（パスのハッシュ付き）のときだけ自分の残りとみなし、それ以外（LAB_COMPOSE_PROJECT で
# 別の名前を指定したなど）は、別のコピーのボリュームを消したり再利用したりしないように止める。

LAB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
LAB_BASE="$(sed -n 's/^name:[[:space:]]*\([a-z0-9][a-z0-9_-]*\)[[:space:]]*$/\1/p' "${LAB_ROOT}/docker-compose.yml" | head -n 1)"
if [[ -z "$LAB_BASE" ]]; then
  echo "ERROR: could not read 'name:' from ${LAB_ROOT}/docker-compose.yml" >&2
  exit 1
fi
LAB_HASH="$(printf '%s' "$LAB_ROOT" | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:8])')"
LAB_DEFAULT_PROJECT="${LAB_BASE}-${LAB_HASH}"

if [[ -n "${LAB_COMPOSE_PROJECT:-}" ]]; then
  LAB_PROJECT="$LAB_COMPOSE_PROJECT"
elif [[ -n "${COMPOSE_PROJECT_NAME:-}" && "$COMPOSE_PROJECT_NAME" != "$LAB_DEFAULT_PROJECT" ]]; then
  echo "ERROR: COMPOSE_PROJECT_NAME='${COMPOSE_PROJECT_NAME}' is set in this shell, but this copy (${LAB_ROOT}) uses '${LAB_DEFAULT_PROJECT}'." >&2
  echo "       It may belong to another copy. Run 'unset COMPOSE_PROJECT_NAME', or set LAB_COMPOSE_PROJECT explicitly." >&2
  exit 1
else
  LAB_PROJECT="$LAB_DEFAULT_PROJECT"
fi
if [[ ! "$LAB_PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
  echo "ERROR: invalid compose project name '${LAB_PROJECT}' (use lowercase letters, digits, '-' and '_')" >&2
  exit 1
fi
export COMPOSE_PROJECT_NAME="$LAB_PROJECT"
# 追加の Compose ファイル（例：solution の compose.pool-check.yml）。ルートからの相対パスで1つだけ。
if [[ -n "${LAB_COMPOSE_OVERRIDE:-}" ]]; then
  if [[ ! -f "${LAB_ROOT}/${LAB_COMPOSE_OVERRIDE}" ]]; then
    echo "ERROR: LAB_COMPOSE_OVERRIDE file not found: ${LAB_COMPOSE_OVERRIDE}" >&2
    exit 1
  fi
  export COMPOSE_FILE="docker-compose.yml:${LAB_COMPOSE_OVERRIDE}"
fi

# このプロジェクト名のコンテナ（停止中を含む）が、すべてこのコピーのディレクトリから作られているか。
# 1つでも別のディレクトリのものがあれば、起動・削除・検査をせずに止める。
# あわせて、このプロジェクト名のボリュームを確かめる（Compose はボリュームに作業ディレクトリのラベルを付けない）。
#   - コンテナがあれば、ボリュームはそのコンテナ（このコピーのもの）と同じプロジェクトのものとして扱う
#   - コンテナが無くボリュームだけが残っている場合：
#       名前がこのコピー既定の名前なら、このコピーの前回の残り（down -v をしていない）として知らせて続ける
#       （up ではその DB をそのまま使うので、reproduce.sh・verify_fixed.sh は「起動直後ではない」と止まる）
#       別の名前（LAB_COMPOSE_PROJECT で指定）なら、どのコピーのものか確かめられないので止める
lab_check_owner() {
  local ids id wd vols
  ids="$(docker container ls -aq --filter "label=com.docker.compose.project=${LAB_PROJECT}")"
  for id in $ids; do
    wd="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$id")"
    if ! python3 -c 'import os, sys; sys.exit(0 if os.path.realpath(sys.argv[1]) == os.path.realpath(sys.argv[2]) else 1)' "${wd:-/nonexistent}" "$LAB_ROOT"; then
      echo "ERROR: compose project '${LAB_PROJECT}' has container ${id} created from '${wd}', not from this copy (${LAB_ROOT})." >&2
      echo "       Refusing to touch it. Use another LAB_COMPOSE_PROJECT, or stop it from its own directory." >&2
      return 1
    fi
  done
  vols="$(docker volume ls -q --filter "label=com.docker.compose.project=${LAB_PROJECT}")"
  if [[ -n "$vols" && -z "$ids" ]]; then
    if [[ "$LAB_PROJECT" != "$LAB_DEFAULT_PROJECT" ]]; then
      echo "ERROR: compose project '${LAB_PROJECT}' has volumes without containers: $(printf '%s ' $vols)" >&2
      echo "       Docker does not record which directory created a volume, so this copy (${LAB_ROOT}) cannot confirm they are its own." >&2
      echo "       Refusing to touch them. Unset LAB_COMPOSE_PROJECT to use this copy's own name '${LAB_DEFAULT_PROJECT}'," >&2
      echo "       or remove them from the copy that created them ('./scripts/lab.sh down' there)." >&2
      return 1
    fi
    echo "NOTE: volumes left from a previous run of this copy (no 'down -v'): $(printf '%s ' $vols)" >&2
  fi
  return 0
}

# サービスごとに、このプロジェクトの動いているコンテナがちょうど1つあり、このコピーのものか。
lab_require_running() {
  local svc cids
  lab_check_owner || return 1
  for svc in "$@"; do
    cids="$(docker container ls -q --filter "label=com.docker.compose.project=${LAB_PROJECT}" --filter "label=com.docker.compose.service=${svc}")"
    if [[ "$(printf '%s\n' "$cids" | grep -c .)" -ne 1 ]]; then
      echo "ERROR: expected exactly one running '${svc}' container in compose project '${LAB_PROJECT}', got '${cids}'." >&2
      echo "       Start this copy with './scripts/lab.sh up' first." >&2
      return 1
    fi
  done
  return 0
}
