# skills-shared

Agent Skills のリポジトリ群が共通で使う Composite Actions と、同期する設定ファイルの原本を置くリポジトリです。

## 1. 概要と目的

本リポジトリは、以下のスキルリポジトリの CI/CD、仕様適合性の検証、共通設定と導入ガイドを一か所で管理します。

- [`HighBridgeDragon/jp-law-skill`](https://github.com/HighBridgeDragon/jp-law-skill)
- [`HighBridgeDragon/jp-diet-minutes-skill`](https://github.com/HighBridgeDragon/jp-diet-minutes-skill)
- [`HighBridgeDragon/jp-imperial-diet-minutes-skill`](https://github.com/HighBridgeDragon/jp-imperial-diet-minutes-skill)
- [`HighBridgeDragon/jp-court-cases-skill`](https://github.com/HighBridgeDragon/jp-court-cases-skill)
- [`HighBridgeDragon/pinned-skill-gate`](https://github.com/HighBridgeDragon/pinned-skill-gate)

### 主な役割

1. **パイプラインの共通化**: 検証・リリース・Markdown lint・Claude Code の処理を Composite Action にまとめ、下流のワークフローは呼び出しだけを書きます。
2. **依存の固定**: 下流は `actions.lock`（[gh actions-lock](https://github.com/github/gh-actions-lock)）で、本リポジトリの Action と、その中で使う Action の commit を固定します。Claude Code の実行前には Takumi Guard by GMO を適用します。
3. **Agent Skills 仕様の検証**: `SKILL.md` の Frontmatter、バージョン命名規則、LF 改行コードなどを検査します。
4. **設定原本の同期と共通導入ガイド**: `sync/files/` の設定ファイルを下流へ配り、クライアント別の導入ガイド（`docs/install-guide.md`）を提供します。

---

## 2. ディレクトリ構成

```text
skills-shared/
├── .github/
│   ├── dependabot.yml                 # GitHub Actions の週次更新設定
│   └── workflows/
│       ├── actions.lock               # gh actions-lock が生成する lockfile
│       ├── ci.yml                     # 単体テストと Composite Action の自己検証
│       └── verify-lockfile.yml        # actions.lock と workflow の一致を検査
├── actions/
│   ├── validate-skill/                # 仕様検証と version・tag の出力
│   ├── release-skill/                 # zip 作成と GitHub Release の公開
│   ├── markdown-lint/                 # markdownlint-cli2 による Markdown 検査
│   ├── claude-review/                 # Claude Code の PR レビュー（Takumi Guard 適用）
│   └── claude/                        # @claude への応答（Takumi Guard 適用）
├── docs/
│   └── install-guide.md               # AI クライアント別の共通導入ガイド
├── scripts/
│   ├── validate-skill.sh              # Agent Skills 仕様適合性検証スクリプト
│   └── skill-version.sh               # SKILL.md から semver を取り出すスクリプト
├── sync/
│   ├── files/                         # 下流へ同期する設定ファイルの原本
│   ├── repos.txt                      # 同期先リポジトリと除外ファイルの一覧
│   └── sync.sh                        # 下流リポジトリへの同期スクリプト
├── templates/
│   └── release-notes.md.tmpl          # release-skill が使うリリースノートの原本
├── tests/
│   ├── fixtures/                      # 仕様適合性テスト用の正常系・異常系
│   ├── run.sh                         # スクリプトの単体テスト
│   └── sync.sh                        # sync.sh のテスト
└── README.md
```

---

## 3. バージョニング

- 下流は Composite Action を完全な semver のタグで参照し、`actions.lock` で commit を固定します。

  ```yaml
  uses: HighBridgeDragon/skills-shared/actions/validate-skill@v2.0.0
  ```

- 公開した semver のタグは付け替えません。修正は新しいタグ（例: `v2.0.1`）で公開します。
- 下流の更新は Dependabot が出す PR で取り込みます。Dependabot は公開から 7 日待ってから PR を出します（`cooldown.default-days: 7`）。
- 各 Action はスクリプトとテンプレートを `${{ github.action_path }}` から読むため、参照した commit と同じ版のスクリプトが動きます。

---

## 4. Composite Actions のインターフェースと呼び出し例

`permissions` と checkout は呼び出し側の job に書きます。

### 4.1 Validate Skill (`actions/validate-skill`)

`SKILL.md` を Agent Skills 仕様に照らして検証し、`metadata.version` からリリースタグ名を出力します。

- **Inputs**:
  - `skill-dir`（**必須**）: スキルのディレクトリ。正規表現 `^[a-z0-9][a-z0-9-]*(/[a-z0-9][a-z0-9-]*)*$` に合わない値は、検証スクリプトを実行せずに失敗します。
  - `require-version`（任意、既定値 `'true'`）: `'true'` なら `metadata.version` を必須とします。`'false'` なら version を検査しません。
- **Outputs**: `version`（例: `1.0.0`）、`tag`（例: `v1.0.0`）。`require-version` が `'true'` の時だけ出力します。
- **必要な権限**: `contents: read`

### 4.2 Release Skill (`actions/release-skill`)

LICENSE を同梱した `<skill>.zip` を作り、まだ Release がないタグなら GitHub Release を公開します。

- **Inputs**:
  - `skill-dir`（**必須**）: スキルのディレクトリ。検証は validate-skill と同じです。
  - `tag`（**必須**）: リリースタグ名。validate-skill の出力 `tag` を渡します。`v<semver>` の形式でない値は失敗します。
  - `github-token`（任意、既定値 `github.token`）
  - `dry-run`（任意、既定値 `'false'`）: `'true'` なら zip とリリースノートの作成までで止めます。
- **Outputs**: `released`（`'true'` / `'false'`）
- **必要な権限**: `contents: write`

#### 下流での記述例 (`.github/workflows/release.yml`)

```yaml
name: Release

on:
  push:
    branches: [main]
  pull_request:

permissions: {}

jobs:
  validate:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    outputs:
      tag: ${{ steps.validate.outputs.tag }}
    steps:
      - uses: actions/checkout@v7.0.1
        with:
          persist-credentials: false
      - id: validate
        uses: HighBridgeDragon/skills-shared/actions/validate-skill@v2.0.0
        with:
          skill-dir: jp-law

  # main への push の時だけ、未公開の版なら Release を作る
  release:
    needs: validate
    if: github.event_name == 'push'
    runs-on: ubuntu-latest
    permissions:
      contents: write
    concurrency:
      group: skill-release
      cancel-in-progress: false
    steps:
      - uses: actions/checkout@v7.0.1
        with:
          persist-credentials: false
      - uses: HighBridgeDragon/skills-shared/actions/release-skill@v2.0.0
        with:
          skill-dir: jp-law
          tag: ${{ needs.validate.outputs.tag }}
```

### 4.3 Markdown Lint (`actions/markdown-lint`)

`DavidAnson/markdownlint-cli2-action` で Markdown を検査し、違反を annotation で報告します。下流の `.markdownlint.json` が適用されます。

- **Inputs**: `globs`（任意、既定値は `**/*.md` と `#node_modules`。改行区切りで、先頭が `#` のものは除外）
- **必要な権限**: `contents: read`

```yaml
jobs:
  lint:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@v7.0.1
        with:
          persist-credentials: false
      - uses: HighBridgeDragon/skills-shared/actions/markdown-lint@v2.0.0
```

### 4.4 Claude Code Review (`actions/claude-review`)

Takumi Guard を有効にしてから、Claude Code Action で Pull Request をレビューします。

- **Inputs**: `claude-code-oauth-token`（**必須**）
- **必要な権限**: `contents: read`、`pull-requests: write`、`id-token: write`

```yaml
on:
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review]

permissions: {}

jobs:
  review:
    if: github.event.pull_request.draft == false && github.event.pull_request.head.repo.full_name == github.repository
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pull-requests: write
      id-token: write
    steps:
      - uses: actions/checkout@v7.0.1
        with:
          fetch-depth: 1
          persist-credentials: ${{ github.event.repository.private }}
      - uses: HighBridgeDragon/skills-shared/actions/claude-review@v2.0.0
        with:
          claude-code-oauth-token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

### 4.5 Claude Code (`actions/claude`)

Issue や PR のコメントで `@claude` と呼ばれた時に、Takumi Guard を有効にしてから Claude Code を実行します。job の `if` 条件（`@claude` を含むか）は呼び出し側に書きます。

- **Inputs**: `claude-code-oauth-token`（**必須**）
- **必要な権限**: `contents: write`、`pull-requests: write`、`issues: read`、`id-token: write`、`actions: read`
- **checkout**: claude-review と同じく `persist-credentials: ${{ github.event.repository.private }}` を指定します。

---

## 5. 同期原本と同期スクリプト (`sync.sh`)

### 5.1 同期対象ファイル原本 (`sync/files/`)

- `.gitattributes`: シェルスクリプトの LF 改行の固定と、Download ZIP / Source code (zip) からの `SKILL.md` の除外。
- `.markdownlint.json`: 共通の markdownlint 設定。
- `.github/dependabot.yml`: GitHub Actions の週次更新（7 日の待機付き）。
- `.github/workflows/verify-lockfile.yml`: `actions.lock` と workflow の一致の検査。

同期先と、リポジトリごとに同期しないファイルは `sync/repos.txt` に書きます。

各 AI クライアントへの導入手順は [`docs/install-guide.md`](docs/install-guide.md) にまとめています。下流の `docs/install.md` には、共通ガイドへのリンクとスキル固有の制約・接続先ドメインだけを書きます。

### 5.2 同期スクリプト (`sync/sync.sh`) の使い方

```bash
# 差分の確認だけを行う（dry-run）
bash sync/sync.sh --dry-run

# ローカルの作業ディレクトリを使って差分を確認する
bash sync/sync.sh --dry-run --src-dir c:/SRC

# 作業中のブランチに同期だけを commit する（push と PR 作成はしない）
bash sync/sync.sh --no-push --branch my-branch pinned-skill-gate

# 同期して、ブランチ shared-sync の push と draft PR の作成まで行う
bash sync/sync.sh
```

workflow が変わったリポジトリでは、commit の前に `gh actions-lock --no-interactive` で `actions.lock` を更新します（環境変数 `SYNC_LOCK_CMD` で変更可能）。作業ツリーに未 commit の変更があるリポジトリは飛ばします。

| オプション | 引数 | 説明 | 既定値 |
| --- | --- | --- | --- |
| `--dry-run` | なし | 差分を表示するだけで、ブランチ作成・commit・push・PR 作成をしない | - |
| `--no-push` | なし | `--branch` のブランチに commit するだけで、push と PR 作成をしない | - |
| `--src-dir` | `<dir>` | 既存のローカルリポジトリを置いた親ディレクトリ | 本リポジトリの隣と `c:/SRC` を探し、なければ一時ディレクトリに clone |
| `--branch` | `<name>` | 同期用の作業ブランチ名 | `shared-sync` |
| `--owner` | `<name>` | GitHub のオーナー名 | `HighBridgeDragon` |
| `-h`, `--help` | なし | ヘルプを表示する | - |

---

## 6. セキュリティと設計原則

1. **最小権限**:
   下流の workflow は最上位で `permissions: {}` を宣言し、各 job で必要な権限だけを付けます。
2. **認証情報の扱い**:
   `actions/checkout` は `persist-credentials: false` を使います。例外は Claude 系 2 つの呼び出し側の checkout で、private リポジトリに限り資格情報を残します。claude-code-action が認証設定より前に `git fetch` するため、残さないと private では必ず失敗します（[anthropics/claude-code-action#1711](https://github.com/anthropics/claude-code-action/issues/1711)）。action は実行中に自身のトークンを `.git/config` へ書き込む（[#1818](https://github.com/anthropics/claude-code-action/issues/1818)）ため、残すことで増える露出は小さいと判断しています。public は匿名で fetch できるため残しません。Claude Code の実行前には Takumi Guard を実行します。
3. **入力の検証**:
   validate-skill と release-skill は、`skill-dir` を正規表現（`^[a-z0-9][a-z0-9-]*(/[a-z0-9][a-z0-9-]*)*$`）で検証し、シェルのメタ文字や親ディレクトリ（`..`）を含む値を受け付けません。
