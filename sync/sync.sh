#!/bin/bash
set -euo pipefail

# スクリプトおよびリポジトリのルートパスを特定
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHARED_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SYNC_FILES_DIR="$SHARED_ROOT/sync/files"
REPOS_FILE="$SCRIPT_DIR/repos.txt"

# 同期するファイル（sync/files/ からの相対パス。同期先でも同じパスに置く）
SYNC_PATHS=(
  .gitattributes
  .markdownlint.json
  .github/dependabot.yml
  .github/workflows/verify-lockfile.yml
)

# デフォルト設定
OWNER="HighBridgeDragon"
BRANCH="shared-sync"
MODE="apply"
SRC_DIR=""
CUSTOM_REPOS=()

# ヘルプメッセージ
usage() {
  cat << 'EOF'
使用方法: sync.sh [options] [repo1 repo2 ...]

下流リポジトリに共通設定の原本（sync/files/）を同期します。
対象リポジトリの既定値と、リポジトリごとの除外ファイルは sync/repos.txt に書きます。

オプション:
  --dry-run              差分表示のみを行い、ブランチ作成・コミット・プッシュ・PR作成を行いません
  --no-push              --branch のブランチにコミットするだけで、プッシュと PR 作成を行いません
                         （ブランチが既にあればその上にコミットし、既存のコミットを残します）
  --src-dir <dir>        指定したローカル作業ディレクトリ配下のリポジトリを使用 (例: c:/SRC, /c/SRC)
  --branch <name>        同期用作業ブランチ名 (デフォルト: shared-sync)
  --owner <name>         GitHub オーナー/組織名 (デフォルト: HighBridgeDragon)
  -h, --help             本ヘルプメッセージを表示

環境変数:
  SYNC_LOCK_CMD          workflow が変わった時に実行するコマンド (デフォルト: gh actions-lock --no-interactive)

例:
  # 全リポジトリの差分を確認
  bash sync/sync.sh --dry-run

  # ローカルの c:/SRC ディレクトリを使用して差分確認
  bash sync/sync.sh --dry-run --src-dir c:/SRC

  # 作業中のブランチに同期だけを commit する
  bash sync/sync.sh --no-push --branch my-branch pinned-skill-gate
EOF
  exit 0
}

# 引数解析
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      MODE="dry-run"
      shift
      ;;
    --no-push)
      MODE="no-push"
      shift
      ;;
    --src-dir|--local-dir)
      SRC_DIR="$2"
      shift 2
      ;;
    --branch)
      BRANCH="$2"
      shift 2
      ;;
    --owner|--org)
      OWNER="$2"
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    -*)
      echo "不明なオプション: $1" >&2
      exit 1
      ;;
    *)
      CUSTOM_REPOS+=("$1")
      shift
      ;;
  esac
done

# repos.txt の読み込み（Windows で CRLF に変換されていても読めるよう CR を落とす）
repos_entries() { awk '{sub(/\r$/, "")} NF && $1 !~ /^#/' "$REPOS_FILE"; }
# 指定リポジトリの除外ファイル（カンマ区切り）
skip_list_of() {
  repos_entries | awk -v r="$1" '$1 == r {for (i = 2; i <= NF; i++) if ($i ~ /^skip=/) print substr($i, 6)}'
}

if [ ${#CUSTOM_REPOS[@]} -gt 0 ]; then
  TARGET_REPOS=("${CUSTOM_REPOS[@]}")
else
  mapfile -t TARGET_REPOS < <(repos_entries | awk '{print $1}')
fi

# パス正規化（Windows / WSL / Git Bash 互換）
normalize_path() {
  local p="$1"
  if command -v wslpath >/dev/null 2>&1 && [[ "$p" =~ ^[A-Za-z]: ]]; then
    wslpath -u "$p"
  elif command -v cygpath >/dev/null 2>&1 && [[ "$p" =~ ^[A-Za-z]: ]]; then
    cygpath -u "$p"
  elif [[ "$p" =~ ^([A-Za-z]):[/\\](.*) ]]; then
    local drive="${BASH_REMATCH[1]}"
    drive="$(echo "$drive" | tr '[:upper:]' '[:lower:]')"
    local rest="${BASH_REMATCH[2]//\\//}"
    if [ -d "/mnt/$drive" ]; then
      echo "/mnt/$drive/$rest"
    else
      echo "/$drive/$rest"
    fi
  else
    echo "$p"
  fi
}

[ -n "$SRC_DIR" ] && SRC_DIR="$(normalize_path "$SRC_DIR")"

echo "=========================================================="
echo "共通設定の同期スクリプト開始"
case "$MODE" in
  dry-run) echo "モード: DRY-RUN (差分確認のみ)" ;;
  no-push) echo "モード: NO-PUSH (コミットのみ)" ;;
  apply) echo "モード: APPLY (コミット・プッシュ・draft PR 作成)" ;;
esac
echo "対象リポジトリ: ${TARGET_REPOS[*]}"
echo "同期先ブランチ: $BRANCH"
echo "=========================================================="

# 一時ディレクトリ追跡（クリーンアップ用）
TEMP_DIRS=()
cleanup() {
  rm -rf "${TEMP_DIRS[@]}" 2>/dev/null || true
}
trap cleanup EXIT

TOTAL_COUNT=0
DIFF_COUNT=0
SYNCED_COUNT=0
FAILED_COUNT=0

for repo in "${TARGET_REPOS[@]}"; do
  TOTAL_COUNT=$((TOTAL_COUNT + 1))
  repo_full="${OWNER}/${repo}"

  echo ""
  echo ">>> [${TOTAL_COUNT}/${#TARGET_REPOS[@]}] 処理中: ${repo}"

  # 作業ディレクトリの決定
  work_dir=""
  is_temp=false

  # 1. --src-dir で明示指定された場合
  if [ -n "$SRC_DIR" ]; then
    if [ -d "$SRC_DIR/$repo" ]; then
      work_dir="$SRC_DIR/$repo"
    else
      echo "ERROR: 指定されたディレクトリにリポジトリが見つかりません: $SRC_DIR/$repo" >&2
      continue
    fi
  # 2. 自動ローカル探索（親ディレクトリまたは既知のパス）
  elif [ -e "$SHARED_ROOT/../$repo/.git" ]; then
    work_dir="$(cd "$SHARED_ROOT/../$repo" && pwd)"
  elif [ -e "/mnt/c/SRC/$repo/.git" ]; then
    work_dir="/mnt/c/SRC/$repo"
  elif [ -e "/c/SRC/$repo/.git" ]; then
    work_dir="/c/SRC/$repo"
  elif [ -e "c:/SRC/$repo/.git" ]; then
    work_dir="c:/SRC/$repo"
  # 3. ローカルにない場合は一時ディレクトリに clone
  else
    temp_dir="$(mktemp -d -t "sync-${repo}-XXXXXX")"
    TEMP_DIRS+=("$temp_dir")
    is_temp=true
    echo "  リポジトリを一時ディレクトリに clone しています: https://github.com/${repo_full}.git"
    if ! git clone "https://github.com/${repo_full}.git" "$temp_dir" --quiet; then
      echo "ERROR: リポジトリの clone に失敗しました: ${repo_full}" >&2
      continue
    fi
    work_dir="$temp_dir"
  fi

  echo "  作業ディレクトリ: $work_dir"

  # 同期するファイル（repos.txt の skip= で指定したものを除く）
  skip_list="$(skip_list_of "$repo")"
  paths=()
  for p in "${SYNC_PATHS[@]}"; do
    if [[ ",${skip_list}," == *",${p},"* ]]; then
      echo "  除外: $p"
      continue
    fi
    paths+=("$p")
  done

  pushd "$work_dir" > /dev/null

  if [ "$MODE" = "dry-run" ]; then
    # 同期先の作業ツリーは書き換えず、原本との差分だけを表示する。
    # autocrlf で作業ツリーが CRLF になる環境があるため、行末の CR は無視して比べる
    changed=()
    for p in "${paths[@]}"; do
      if [ ! -f "$p" ] || ! diff -q --strip-trailing-cr "$p" "$SYNC_FILES_DIR/$p" >/dev/null; then
        changed+=("$p")
      fi
    done
    if [ ${#changed[@]} -eq 0 ]; then
      echo "  [同期済み] 差分はありません。"
      SYNCED_COUNT=$((SYNCED_COUNT + 1))
      popd > /dev/null
      continue
    fi
    DIFF_COUNT=$((DIFF_COUNT + 1))
    echo "  --- [DRY-RUN 差分出力: ${repo}] ---"
    for p in "${changed[@]}"; do
      old="$p"
      [ -f "$p" ] || old=/dev/null
      diff -u --strip-trailing-cr --label "a/$p" --label "b/$p" "$old" "$SYNC_FILES_DIR/$p" || true
      if [[ "$p" == .github/workflows/* ]]; then
        echo "  dry-run のため gh actions-lock は実行しない（$p）"
      fi
    done
    echo "  --- [DRY-RUN 終了] ---"
    popd > /dev/null
    continue
  fi

  # 未コミットの変更があると、ブランチの切り替えで混ざるため飛ばす
  if [ -n "$(git status --porcelain)" ]; then
    echo "ERROR: 作業ツリーに未コミットの変更があるため飛ばします: $work_dir" >&2
    popd > /dev/null
    continue
  fi

  # 既存のブランチ（ローカルまたは origin）があればその上に積み、既存の commit を残す
  orig_branch="$(git branch --show-current)"
  if git rev-parse --verify -q "refs/heads/$BRANCH" >/dev/null ||
     git rev-parse --verify -q "refs/remotes/origin/$BRANCH" >/dev/null; then
    git checkout -q "$BRANCH"
    created=false
  else
    git checkout -q -b "$BRANCH"
    created=true
  fi

  for p in "${paths[@]}"; do
    mkdir -p "$(dirname "$p")"
    cp "$SYNC_FILES_DIR/$p" "$p"
  done

  changed_files="$(git status --porcelain -- "${paths[@]}")"
  if [ -z "$changed_files" ]; then
    echo "  [同期済み] 差分はありません。"
    SYNCED_COUNT=$((SYNCED_COUNT + 1))
    # 差分の無いブランチを残すと、次回はそれを古い基点として使ってしまう
    if [ "$created" = true ]; then
      git checkout -q -
      git branch -q -D "$BRANCH"
    fi
  else
    DIFF_COUNT=$((DIFF_COUNT + 1))
    echo "  [差分あり] 変更対象ファイル:"
    echo "$changed_files" | sed 's/^/    /'
    git add -- "${paths[@]}"

    # workflow が変わったら lockfile も作り直し、同じ commit に含める
    if [ -n "$(git status --porcelain -- .github/workflows)" ]; then
      bash -c "${SYNC_LOCK_CMD:-gh actions-lock --no-interactive}"
      if [ -f .github/workflows/actions.lock ]; then
        git add .github/workflows/actions.lock
      fi
    fi

    git commit -q -m "chore: 共通設定の同期"

    if [ "$MODE" = "no-push" ]; then
      echo "  [コミットのみ] ブランチ $BRANCH にコミットしました。"
    else
      echo "  リモートへプッシュ中: origin $BRANCH"
      # force しない。origin だけにある commit がある時は push が拒否される
      if ! git push -u origin "$BRANCH"; then
        echo "ERROR: push に失敗しました。origin にだけある commit を取り込んでから再実行してください: $repo_full" >&2
        FAILED_COUNT=$((FAILED_COUNT + 1))
      elif ! existing_pr=$(gh pr list --repo "$repo_full" --head "$BRANCH" --json url -q '.[0].url'); then
        echo "ERROR: 既存の PR の確認に失敗しました: $repo_full" >&2
        FAILED_COUNT=$((FAILED_COUNT + 1))
      elif [ -n "$existing_pr" ]; then
        echo "  [PR] 既存の PR が更新されました: $existing_pr"
      else
        body_file="$(mktemp)"
        {
          echo "共通設定の原本からの同期です。"
          echo ""
          printf -- '- `%s`\n' "${paths[@]}"
        } > "$body_file"
        if pr_url=$(gh pr create --draft \
          --repo "$repo_full" \
          --base main \
          --head "$BRANCH" \
          --title "chore: 共通設定の同期" \
          --body-file "$body_file"); then
          echo "  [draft PR 作成完了] ${pr_url}"
        else
          echo "ERROR: draft PR の作成に失敗しました: $repo_full" >&2
          FAILED_COUNT=$((FAILED_COUNT + 1))
        fi
        rm -f "$body_file"
      fi
    fi
  fi

  # 元のブランチに戻る（コミットの無いブランチだった場合はそのまま）
  if [ "$is_temp" = false ] && [ -n "$orig_branch" ] && [ "$orig_branch" != "$BRANCH" ] &&
     git rev-parse --verify -q "refs/heads/$orig_branch" >/dev/null; then
    git checkout -q "$orig_branch"
  fi

  popd > /dev/null
done

echo ""
echo "=========================================================="
echo "同期処理完了サマリ"
echo "総リポジトリ数: $TOTAL_COUNT"
echo "差分なし (同期済み): $SYNCED_COUNT"
echo "差分あり: $DIFF_COUNT"
echo "失敗: $FAILED_COUNT"
echo "=========================================================="
[ "$FAILED_COUNT" -eq 0 ]
