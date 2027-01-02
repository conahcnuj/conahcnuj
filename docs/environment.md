# 環境変数一覧

conahcnuj が読む環境変数の全量です。値の意味や設定ファイルとの関係は
[configuration.md](configuration.md)、使う場面は各ページを参照してください。

## GitHub App 設定

`gh-app/app.env` に書くキー（環境変数としても渡せるものがあります）。

| 変数 / キー | 既定 | 内容 |
| --- | --- | --- |
| `APP_ID` | -（必須） | GitHub App の ID |
| `INSTALLATION_ID` | -（必須） | インストール ID |
| `APP_SLUG` | -（必須） | App スラッグ（bot は `<slug>[bot]`） |
| `PRIVATE_KEY_PATH` | -（必須） | 秘密鍵 PEM のパス（`~` / WSL パス解決あり） |
| `BOT_USER_ID` | 自動解決 | bot ユーザー ID の手動上書き（シェル側のみ） |
| `GH_APP_API_BASE` | `https://api.github.com` | API ベース URL |
| `GH_APP_DIR` | `../gh-app` | ドライバが gh-app を探す場所 |

### `BASH_EXE` の解決順（消費側ごとに違う）

| 消費側 | 優先順位 |
| --- | --- |
| シェルスクリプト（`setup-git.sh` 等） | `app.env` の値（プレースホルダ含む）→ 未定義なら `C:/Program Files/Git/bin/bash.exe` |
| ドライバ | 環境変数 `BASH_EXE` → `app.env`（プレースホルダは未設定扱い）→ `C:/Program Files/Git/bin/bash.exe` |
| opencode プラグイン | `app.env` の値（不正値でも尊重）→ Windows 既定 `C:/Program Files/Git/bin/bash.exe`、それ以外は `bash` |

## ドライバ実行時

| 変数 | 既定 | 内容 |
| --- | --- | --- |
| `CONAHCNUJ_REPO` | origin から検出 | `owner/repo` |
| `CONAHCNUJ_REVIEWER` | リポジトリの admin コラボレーター | PR をレビュー依頼する相手（リポジトリ owner がユーザーでない場合に自動解決）。`owner` 形式のログイン |
| `CONAHCNUJ_MAX_SECONDS` | `259200`（72 h） | 1 実行の時間予算 |
| `CONAHCNUJ_HANDOFF_RETRY_SECONDS` | `15` | レビュー依頼リトライ前の待機秒（`0` で禁止） |
| `CONAHCNUJ_POLL_CONDITIONS_MIN` | `15` | 制約ポーリングの最短間隔（秒） |
| `CONAHCNUJ_POLL_CONDITIONS_MAX` | `60` | 制約ポーリングの最長間隔（秒） |
| `CONAHCNUJ_COMMIT_MODEL` | 未設定 | コミット trailer（`Co-Authored-By: <値>`。プラグインが `provider (model/effort)` を設定）。未設定なら trailer なし |
| `CONAHCNUJ_MAX_EFFORT` | 未設定 | 非空で max effort モード（opencode にモデル ID へ `#max` を付けて渡す (provider/model#max)）。`--max-effort` フラグでも有効 |
| `CONAHCNUJ_EFFORT` | 未設定 | `max` で max effort モードを有効にする（issue-driver の `effort` 入力から設定） |
| `CONAHCNUJ_OPENCODE_LOG_LEVEL` | `warn` | opencode の `--log-level` |
| `OPENCODE_CONFIG_CONTENT` | 未設定（子プロセスには `{"websearch":{"provider":"random"}}` をマージして渡す） | opencode への追加設定（インライン JSON）。v2（1.x/2.x）の各ラウンドでは子プロセスの環境だけに `websearch.provider="random"` をマージする（既存の他キーと明示された `websearch` 指定は保持。非対話 run で Web Search のプロバイダ選択フォームが開いてセッションが失敗するのを防ぐ。#1158）。ドライバ自身の環境変数や設定ファイルは書き換えない |
| `CONAHCNUJ_OWN_WORKFLOWS` | `Issue auto-drive,Owner-approved auto-merge` | 制約チェックから除外する自 workflow 名（カンマ区切り、空で無効）。issue driver の job 名（`Attempt to resolve issue`）と auto-merge の job 名（`enable`）も除外し、reusable workflow として他リポジトリから実行され workflow 名が呼び出し側になる場合も待たない |
| `CONAHCNUJ_CONTEXT_FILES` | 空（同梱しない） | 最初のプロンプトへ同梱する作業ツリーファイル（スペース区切り）。既定では同梱せず、`README.md AGENTS.md` など必要なファイルを明示したときだけ送る |
| `CONAHCNUJ_SETUP_GIT_VERBOSE` | `0` | `1` で `setup-git.sh` が設定内容の一覧を表示する（既定は何も出力しない） |
| `CONAHCNUJ_MISSING_MODELS_FILE` | `<gh-app>/missing-models` | 永久に使えない（deprecated / 削除済み）モデルの記録先。ラウンド前に読み、判明したモデルを追記する |
| `CONAHCNUJ_RATE_LIMIT_WATCH_SECONDS` | `1` | provider の rate limit を検知してラウンドを打ち切る監視間隔（秒）。再試行を待たず次モデルへ移る |
| `CONAHCNUJ_LOOP_REPEAT_LIMIT` | `6` | 同一ツール呼び出しがこの回数連続すると進捗なしのループとしてラウンドを停止（`0` で無効）。コミット済みなら完了扱い、未コミットなら次モデルへ引き継ぐ |
| `CONAHCNUJ_COMMIT_GRACE_SECONDS` | `5` | エージェントのコミット後にセッションが終わらないとき、最終回答を待ってからラウンドを停止する猶予（秒。負値で無効） |
| `GITHUB_ACTIONS` | - | `true` / `1` で CI モード: レビュー依頼（reviewer 設定）をもって正常終了し、承認待ちしない |
| `CONAHCNUJ_CI` | - | `true` / `1` で CI モードを明示的に有効化（`GITHUB_ACTIONS` が無い環境向け） |


## ドライバ ↔ プラグイン連携（自動設定）

| 変数 | 方向 | 内容 |
| --- | --- | --- |
| `CONAHCNUJ_SESSION_MODEL` | ドライバ → プラグイン | そのラウンドで選んだ `provider/model`。副作用モデルのラベル化を防ぐ |
| `CONAHCNUJ_MODEL_LABEL_FILE` | ドライバ → プラグイン | モデルラベルを書き込む先（temp 配下に限定） |

## Docker ラッパー（`docker-run.sh`）

| 変数 | 既定 | 内容 |
| --- | --- | --- |
| `CONAHCNUJ_IMAGE` | `conahcnuj-runner` | イメージタグ |
| `CONAHCNUJ_TARGET` | カレントディレクトリ | 対象リポジトリ（`/work` へマウント） |
| `CONAHCNUJ_APP_ENV` | `<このリポジトリ>/gh-app/app.env` | ホスト側 `app.env` |
| `CONAHCNUJ_BUILD` | `0` | `1` でイメージを強制リビルド |
| `CONAHCNUJ_DAEMON` | `0` | `1` で detached 実行（`docker logs` で追える） |
| `CONAHCNUJ_NAME` | `conahcnuj-<epoch>` | daemon 時のコンテナ名 |
| `OPENCODE_CONFIG_DIR` | `~/.config/opencode` | opencode 設定のホスト側パス（読み込み） |
| `OPENCODE_DATA_DIR` | `~/.local/share/opencode` | opencode データのホスト側パス（読み込み） |

`CONAHCNUJ_REPO` / `CONAHCNUJ_MAX_SECONDS` / `CONAHCNUJ_POLL_*` はそのまま
コンテナへ渡されます。詳細は [installation.md](installation.md)。

## GitHub Actions 内

| 変数 / secret | 使う workflow | 内容 |
| --- | --- | --- |
| `secrets.APP_ID` / `INSTALLATION_ID` / `APP_SLUG` / `PRIVATE_KEY` | issue-driver / weekly-self-improvement | App 認証情報（PEM は `$RUNNER_TEMP` へ書き出し）。weekly-self-improvement では findings issue の作成と Projects V2 board への item 追加（App に **Projects** 権限が必要）にも使う |
| `vars.PROJECT_NUMBER` | weekly-self-improvement | 追加先 Projects V2 board の番号 |
| `vars.PROJECT_OWNER` | weekly-self-improvement | Projects V2 board の owner login（未設定ならリポジトリ owner） |
| `CONAHCNUJ_INPUT` | issue-driver | issue / PR 番号（workflow 側の受け渡し用） |
| `CONAHCNUJ_MAX_SECONDS=3540` | issue-driver | `timeout-minutes: 60` より前に自己終了するための予算 |
| `OPENCODE_DISABLE_AUTOUPDATE` | issue-driver / e2e | opencode の自動更新を停止 |

## テスト専用（本番では触らない）

テストはドライバ全体を切り替えるモード変数を持たず、各ライブラリのフラグを
明示的に設定する。`GH_API_TEST_MODE=1` のときドライバは API 越しのコミット・
ブランチ作成・リポジトリ検証を行わず、ローカルのコミット／チェックアウトと
API リトライ待ちの省略に切り替える。

| 変数 | 内容 |
| --- | --- |
| `GH_API_TEST_MODE=1` | `lib/gh-api.sh` をオフライン化。API 1 コールごとに stdin から 1 行のモック応答を読む |
| `CONAHCNUJ_IMPORT=1` | `bin/conahcnuj.sh` を `main` 実行せずに source する（単体テスト用） |
| `OPENCODE_TEST_MODE=1` | `opencode` の代わりにモックを使う |
| `MOCK_OPENCODE_MODELS` | モックのモデル一覧（`provider/model` を 1 行ずつ） |
| `MOCK_OPENCODE_ERROR` | 指定モデルを環境エラーで失敗させる |
| `MOCK_OPENCODE_ENV_ERROR` | 各ラウンドを環境エラーで終了させる（`conahcnuj-env-failure` 再現） |
| `MOCK_OPENCODE_DEPRECATED` | 指定モデルを「モデル自体が消失（deprecated / 削除 / 利用不可）」で失敗させる（`conahcnuj-missing-models` 再現） |
| `MOCK_OPENCODE_RATE_LIMIT` | 指定モデルを provider の rate limit で打ち切る（`conahcnuj-rate-limit` 再現） |
| `MOCK_OPENCODE_QUOTA` | 指定モデルを provider の quota/billing 枯渇で失敗させる（`conahcnuj-env-failure` の scenario 3 再現。provider ごと落とす） |
| `MOCK_OPENCODE_FREE_USAGE_LIMIT`（別名 `MOCK_OPENCODE_FREE_LIMIT` / `MOCK_OPENCODE_FREE_USAGE`） | 指定モデルを OpenCode の無料枠枯渇（`Free usage limit reached.`）で失敗させる。アカウント単位の quota/billing 枯渇として provider ごと落とす（`conahcnuj-free-usage-limit` 再現。#1072） |
| `MOCK_OPENCODE_MESSAGE_ONLY` | 作業ツリー無変更 + `.commit-msg` のみのラウンドを再現 |
| `MOCK_OPENCODE_NOOP` | 指定モデルを no-op（実装を省略した振る舞い）にする |
| `MOCK_OPENCODE_SESSION_ID` | モックが返す `sessionID` |

通常の `OPENCODE_TEST_MODE=1` のモックは、実エージェントと同じように
`git vc` 相当のローカルコミットを作り、`.commit-msg` は残しません。
`MOCK_OPENCODE_MESSAGE_ONLY` のときだけ、作業ツリーを変えずに `.commit-msg`
だけを書くラウンドを再現します。

## 内部変数（実装詳細・上書きしない）

ドライバとライブラリが内部状態として扱う変数です。ユーザー設定ではありません。

`OPENCODE_SESSION_ID` / `OPENCODE_LAST_MODEL` / `OPENCODE_USED_MODELS` /
`OPENCODE_HANDOFFS` / `OPENCODE_ROUND_ENVIRONMENT`（ラウンド成否の分類）/
`OPENCODE_ROUND_MODEL_GONE`（モデル自体の消失。provider は落とさない）/
`OPENCODE_ROUND_RATE_LIMITED`（provider の rate limit による打ち切り。provider は落とさない）/
`OPENCODE_ROUND_QUOTA_EXHAUSTED`（provider の quota/billing 枯渇。provider ごと落とす）/
`OPENCODE_DEAD_MODELS` / `MISSING_MODELS_FILE`（永久に使えないモデルの記録）/
`CONAHCNUJ_RUN_TIMEOUT_SECONDS`（単発ラウンドのタイムアウト）/
`OPENCODE_LIB_DIR` / `OPENCODE_RENDER_SH`（ライブラリの場所）/
`GH_API_LAST_HTTP_CODE`（最後の HTTP ステータス）/
`PR_BODY_SYNCED_FILE`（プロセス内マーカー）/
`OPENCODE_ARGS_FILE`（テスト用モックが引数を受け取る経路）。

## 関連ページ

- [configuration.md](configuration.md) - `app.env` とキャッシュ
- [driver.md](driver.md) - ドライバの使い方
- [workflows.md](workflows.md) - Actions 上での変数の渡し方
