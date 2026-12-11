#!/usr/bin/env bash
# このコピー専用の Compose プロジェクト名で起動・停止する（名前の決め方は scripts/lab-env.sh）。
#
#   ./scripts/lab.sh up      起動（docker compose up -d --build）
#   ./scripts/lab.sh down    このコピーのコンテナ・ネットワーク・ボリュームを消す（docker compose down -v）
#   ./scripts/lab.sh ps      状態を見る
#   ./scripts/lab.sh logs [サービス名]
#   ./scripts/lab.sh name    このコピーのプロジェクト名を出す
#   ./scripts/lab.sh env     docker compose を直接使うときのための export 文を出す（eval "$(./scripts/lab.sh env)"）
#
# up・down の前に、同じプロジェクト名のコンテナが別のディレクトリから作られていないかを確かめ、そうなら何もせずに止める。
set -euo pipefail

# shellcheck source=scripts/lab-env.sh
source "$(dirname "$0")/lab-env.sh"
cd "$LAB_ROOT"

compose() {
  docker compose -p "$LAB_PROJECT" "$@"
}

cmd="${1:-}"
[[ $# -gt 0 ]] && shift
case "$cmd" in
  up)
    lab_check_owner
    echo "compose project: ${LAB_PROJECT} (${LAB_ROOT})"
    compose up -d --build "$@"
    ;;
  down)
    lab_check_owner
    echo "compose project: ${LAB_PROJECT} (${LAB_ROOT})"
    compose down -v --remove-orphans "$@"
    ;;
  ps)
    compose ps "$@"
    ;;
  logs)
    compose logs "$@"
    ;;
  name)
    echo "$LAB_PROJECT"
    ;;
  env)
    printf 'export COMPOSE_PROJECT_NAME=%q\n' "$LAB_PROJECT"
    if [[ -n "${COMPOSE_FILE:-}" ]]; then
      printf 'export COMPOSE_FILE=%q\n' "$COMPOSE_FILE"
    fi
    ;;
  *)
    echo "usage: $0 up|down|ps|logs [service]|name|env" >&2
    exit 2
    ;;
esac
