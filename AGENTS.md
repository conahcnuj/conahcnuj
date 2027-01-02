# AGENTS.md

リポジトリ内でコード変更や調査を行う AI エージェント向けのルール。

## このリポジトリの目的

GitHub App「conahcnuj」のインストールトークンを発行し、`gh` CLI と opencode 内の git 操作を App 名義で行えるようにする。スクリプト・プラグイン・CI・配置スクリプトを管理する。

## 基本ルール

- 設定値（APP_ID / BOT_USER_ID / INSTALLATION_ID / APP_SLUG / PRIVATE_KEY_PATH / BASH_EXE）は**ハードコードしない**。必ず `gh-app/app.env`（または `app.env.example`）から読み取る。`BOT_USER_ID` は bot アカウント（`<slug>[bot]`）のユーザー ID。
- 秘密鍵（`.pem`）をリポジトリへコミットしない。`app.env` は `.gitignore` 済み。
- 変数展開はシェルスクリプト内で常にブレース付き `${var}` を使う。`$var` は使わない。
- Windows で `bash` の素コマンドは WSL（`C:\Windows\System32\bash.exe`）に解決されることがある。スクリプト・プラグインで bash を起動するときは必ず `BASH_EXE`（`C:/Program Files/Git/bin/bash.exe`）を使う。Windows 環境では PowerShell を使うこと（bash の素コマンドを直接呼ばない）。 Windows 以外の環境では `powershell` / `pwsh` を実行しないこと（存在しない）。bash または node/python を使うこと。
- 作業後に opencode を再起動しないとプラグイン変更は反映されない（プラグインは起動時ロード）。
- ドライバの整形ログ（`lib/opencode-render.sh`）は truncate しない。行数・桁数で省略せず、モデルが書いた行もコマンドが出力した行も全文が出る（`CONAHCNUJ_RENDER_MAX_LINES` / `CONAHCNUJ_RENDER_MAX_COLS` に相当する省略は行わない。両変数は廃止済み）。このログは run の唯一の記録で、異常終了時はその一部がバグ報告に載るため、省略は「モデルがそう言わなかったこと」と区別できない穴になる。
- コーディングエージェントへのプロンプトに指示を積み増さない。`opencode_agent_contract` が伝えるのは「この issue／PR を owner の Approve まで導く・エージェントの担当は作業ツリーの変更と `git vc` でのコミット、ブランチ・push・PR・レビュー依頼はドライバ」と「作業が終わったらツール呼び出しを伴わない短い最終応答でターンを終える」という終了方法だけにする（禁止コマンドの一覧や「これは成果物ではない」「やっても no work」といった注意は書かない）。実際に禁止と注意を並べた長い contract を入れたとき、エージェントがそれを任務と誤解してコミットメッセージだけ出して終わるので、_owner のレビューで「エージェントの仕事を邪魔している」と弾かれる_（`driver-tests/opencode.sh` がプロンプトに禁止コマンド列と「counts as no work」が現れないことを検証する）。決定論的に収集できる情報（issue／PR の本文・未解決レビュースレッド・必要なら `CONAHCNUJ_CONTEXT_FILES` で指定したファイル）は指示ではなく**材料**なので、契約とは別に `Collected context:` というデータのブロックとして同梱する。例外はレビュースレッドへの返信で、これだけはエージェント自身が行う（ドライバは投稿しない）。契約には足さず、フィードバック対応ラウンドの追加コンテキストで「修正を `git vc` でコミットし、push 後に CI の通過と conflict の無いことを確認してから各スレッドへ返信する」と comment id・返信エンドポイントを添える。
- **正常終了時には余計なメッセージやサマリを出さず、静かに終えること。** スクリプト自体は正常終了時に何も出力しない。opencode の非対話セッション（`opencode run --auto`）を動かすコーディングエージェントは、作業が終わったらツール呼び出しを伴わない短い最終応答を出してターンを終えること（それがセッションの終了条件。`true` などの no-op コマンドや空の応答を繰り返しても終わらない）。異常時のみ必要な診断を出す。本リポジトリおよびそれが使役するコーディングエージェント共々、一貫した指示にしてください（AGENTS.md）。

## 進捗の管理・共有（TODO.jsonl）

- リポジトリルートの **`TODO.jsonl`** で、いま取り組んでいる issue の進捗を管理・共有する。1 行 1 タスクの JSONL。**書式は問わない**。
- `TODO.jsonl` のライフサイクルは**ドライバが管理する**（初期プレースホルダの作成・draft 判定・空ファイルの削除・レビュー依頼）。コーディングエージェントはタスク行の更新を担う（エントリの追加・削除、完了時の空行化）。ファイルの作成はエージェントが行わないが、空になった `TODO.jsonl` は削除してよい（削除しなかった場合はドライバが空ファイルを削除する）。
- `TODO.jsonl` が空になるまで次を繰り返す:
  1. 先頭のエントリを取り上げる。
  2. そのエントリを解決する。必要なら `TODO.jsonl` に新しいタスクを追加する。
  3. 解決できたらそのエントリを削除する。
- `TODO.jsonl` が最終的に空になったら、行を空にするかファイルを削除し、コミットしてレビュアーにレビューを依頼する（削除・コミット・レビュー依頼はドライバが行う。エージェントが削除した場合はドライバは削除済みとして扱う）。
- 生存期間は **issue 毎**:
  - issue の着手で `TODO.jsonl` を作成する（未完了タスクを 1 行ずつ書く）。ドライバ駆動の実行ではドライバが初期プレースホルダを作成し、エージェントはタスク行を更新する。
  - 作業中は随時、完了したタスクの行を削除して `TODO.jsonl` を更新する。
  - 対応が完了し PR を ready to merge するときには `TODO.jsonl` を空にするか削除する（空（行が 1 行も無い状態）でもドライバは完了とみなし、main へ入らないよう空ファイルを削除する）。エージェントがファイルを削除してもよい; 削除しなかった場合はドライバが空ファイルを削除する。
- `TODO.jsonl` に 1 行でも残っている間は、ドライバは PR を **draft** として作成し、レビュー依頼をしない。`TODO.jsonl` が空（行が無い）になるとドライバが draft を解除してレビュー依頼する。つまり **`TODO.jsonl` に未完了タスクが残る限り、エージェント自身で draft を解除できない（draft でない PR を作成できない）**。逆に、空にし忘れると PR が draft のままレビュアーへ渡らず、ドライバはラウンドを重ねて空にするよう促す（時間予算まで）。
- ドライバは `TODO.jsonl` の行数で判定する（ファイルが無い、または 0 行 → 完了、1 行以上 → 未完了）。0 行でもファイルが残っていれば、main へ持ち込まないようドライバが削除コミットを作る。コミットに乗るので、更新も他の変更と同じくエージェントの作業ツリー変更として扱われる。
- `TODO.jsonl` は main ブランチに存在してはならない（work-in-progress の PR にのみ存在する）。

## ファイルガイド

| パス | 役割 | 注意 |
| ---- | ---- | ---- |
| `TODO.jsonl` | issue ごとの進捗ファイル（リポジトリルート、1 行 1 タスクの JSONL）。着手で作成・作業中に更新（完了タスクの行を削除）・完了（ready to merge）で削除する。ドライバは行数で PR の draft を切り替え、空ファイルは main へ入らないよう削除する | 生存期間は issue 毎。削除し忘れると PR が draft のままレビュアーへ渡らない。main ブランチには存在してはならない |
| `gh-app/get-token.sh` | JWT署名 → インストールトークン取得（`token.cache` キャッシュ付き） | `app.env` → 無ければ `app.env.example` を fallback |
| `gh-app/git-credential-helper.sh` | git credential helper（stdin を読み捨て stdout に username/password 出力） | |
| `gh-app/setup-git.sh` | リポジトリへ bot 向け git config を適用 | 設定は `app.env` から取得。別ユーザー所有で git が dubious ownership として拒否するリポジトリ（root コンテナ＋runner の checkout など）は `safe.directory` に追加してから `--local` を適用する（`--global` へ落とすだけでは git がリポジトリ自体を拒否し続けるため） |
| `gh-app/api-commit.sh` | GraphQL（`createCommitOnBranch`）で Verified コミットをブランチに作成。無印は staged、`-a` は tracked 変更をコミット、owner/repo/branch は自動検出。コミット後のローカル同期はマージ進行中（`MERGE_HEAD`）なら `git merge --quit` してから `git pull` する（コンフリクト解消後のコミットで `git pull` が「unfinished merge」で失敗し、成功済みコミットが失敗扱いになっていた。#250） | `curl`/`openssl`/`sed` が必要。Ubuntu / Windows（Git Bash）で動作 |
| `gh-app/bot-user-id.sh` | bot アカウントの user ID を出力（app.env 優先、無ければ公開 API から自動解決） | ネットワーク不要なのは app.env 設定済みの場合のみ |
| `gh-app/tests/run.sh` | offline モックテストのランナー（同ディレクトリの観点別テストを順に実行） | 秘密鍵・ネットワーク不要。CI の `mock-test` はこのファイルを実行する |
| `gh-app/app.env.example` | 設定テンプレート | プレースホルダ値のままにしてコミットする。`BOT_USER_ID` は書かない（公開 API から自動解決。手動上書き時のみ追加） |
| `gh-app/missing-models` | 永久に使えない（deprecated / 削除済み / 利用不可）モデルの記録（`provider/model` を 1 行ずつ、`#` コメント可）。ドライバがラウンド前に読み、モデル自体の消失で落ちたラウンドのモデルを追記する（`CONAHCNUJ_MISSING_MODELS_FILE` で変更可）。記録は実行のコミットに乗って次回へ持続する | 丸ごと消せばそのモデルを再び試す。`install.ps1` の `Deploy-GhApp` が gh-app と一緒に配備する（`*.sh` だけでは運ばれない） |
| `gh-app/tests/` | 観点別テスト（`get-token-cache` / `git-credential-helper` / `api-commit-args` / `api-commit-dryrun` / `api-commit-trailer` / `api-commit-merge` / `api-commit-uncommitted` / `api-commit-creates-branch` / `bot-user-id` / `setup-git`） | いずれも秘密鍵・ネットワーク不要（`setup-git` は `BASH_ENV` で `git` 関数を差し込み dubious ownership を再現する）（`api-commit-merge` / `api-commit-uncommitted` / `api-commit-creates-branch` は token/curl をスタブしローカル bare リポジトリで実走）。`run.sh` から実行 |
| `plugins/gh-app-token.ts` | opencode プラグイン。`shell.env` で `GH_TOKEN` と `GIT_CONFIG_*`（bot 名義 + `alias.vc`。配列生成）注入、`experimental.chat.system.transform` でコミット規則（`git vc` を使う）と GitHub 認証規則（`GH_TOKEN` はシェルへ注入済みなので自分で export しない）をシステムプロンプトへ常時注入、`tool.execute.before` で `git commit` をその場で `git vc` に書き換えて透過的に Verified コミット化し、`api-commit.sh` の直接実行はブロックして `git vc` へ誘導（`&&` や `bash -c` 越しも検知。sudo / env / nohup などのランチャー越しの実行も検知。引用符・前方代入・シェルラッパを鑑みたうえでコマンドワードだけで判定するため、`cat gh-app/api-commit.sh` は通す）。セッションの provider / model / effort を `provider (model/effort)` 形（例: `xai (grok-4.7/medium)`）にして `CONAHCNUJ_COMMIT_MODEL` へ入れる | `BASH_EXE` で get-token.sh を実行。`loadAppEnv()` で app.env をパース。`BOT_USER_ID` 未設定時は `bot-user-id.sh` で自動解決。`CONAHCNUJ_SESSION_MODEL`（`provider/model`）が設定されているときはそのモデルだけを記録する |
| `opencode/AGENTS.md` | opencode のグローバルルール（`git commit` ではなく `git vc` でコミット、`gh` は `GH_TOKEN` で認証済みなので自分で export しない）。`install.ps1` が `<!-- conahcnuj:begin -->` / `end` の管理ブロックとして `~/.config/opencode/AGENTS.md` へ配置し、既存ファイルは他の内容を保ったまま追記・更新する | グローバル AGENTS.md は全リポジトリへ効くため、conahcnuj の各リポジトリに同じ指示を個別に書かなくてよい。管理ブロックの外は保持される |
| `plugin-tests/smoke.sh`・`smoke-run.js` | プラグインの runtime smoke テスト（`install.ps1`→読込→env 契約・システムプロンプト規則・commit/api-commit.sh 誘導を検証。`plugins/` 外に置くのは opencode の自動ロード対象外にするため） | node/npm と pwsh が必要。CI の `plugin-smoke` で実行 |
| `plugin-tests/e2e-opencode.sh` | 実 opencode run で `git vc` が表面化することを検証（`plugins/` 外に置くのは opencode の自動ロード対象外にするため） | opencode 本体が必要。CI の `e2e-opencode` で実行 |
| `plugin-tests/unit.sh`・`unit-run.js` | プラグイン内部のユニットテスト（`git vc` 誘導のコマンド判定・`app.env` / token cache の解析・モデルラベル・フック配線）。`unit.sh` は本物の `plugins/gh-app-token.ts` を `plugins/tsconfig.unit.json` で `plugin-tests/.unit/` へコンパイルして使う | node/npm のみ（pwsh 不要）。CI の `plugin-unit` で実行。**プラグインの export は `GhAppTokenPlugin` だけ**（opencode のローダは全 export をプラグイン扱いする） |
| `plugins/lib/gh-app-commit.ts`・`gh-app-commit.test.ts` | `git commit` / `api-commit.sh` 直接実行のコマンド判定モジュールとそのユニットテスト（`plugin-tests/unit.sh` が実行） | opencode は `plugins/*.ts` の**トップレベルだけ**を自動ロードし全 export をプラグイン扱いするため、ヘルパーは `plugins/lib/` に置く（`install.ps1` が `<Destination>/plugins/lib/` へ配備し、旧配置の `plugins/gh-app-commit.ts` は削除）。CI の `install-test` は plugins 直下が `gh-app-token.ts` のみであることを検証 |
| `plugin-tests/`（`smoke.sh` / `smoke-run.js` / `e2e-opencode.sh`） | プラグインの runtime テスト。smoke は `install.ps1`→読込→env 契約と commit 誘導、e2e は実 opencode run で `git vc` が表面化することを検証（`plugins/` 外に置くのは opencode の自動ロード対象外にするため） | smoke は node/npm と pwsh、e2e は opencode 本体が必要。CI の `plugin-smoke` / `e2e-opencode` で実行 |
| `plugins/package.json`・`package-lock.json`・`tsconfig.json` | 型チェック基盤（`@types/node` と `@opencode-ai/plugin` は plugins/package.json＋lock から取得） | CI の `lint-ts` で実行。`node_modules/` は gitignore |
| `bin/conahcnuj.sh` | issue駆動自律開発ドライバ（issue→フィーチャーブランチ→PR→owner を reviewer にアサインしてレビュー依頼し、owner が Approve するまでポーリングする（制約が通ったら依頼 → 承認まで待機。新しいレビュー意見が来たらループで対応 → 再依頼）。新規 PR は制約（mergeable・status checks）を検証・修正してから依頼する。既に Approved なら ready to merge で終了。制約ポーリング中・モデルラウンドの区切り・レビュー依頼の直前のチェックポイントでもレビューを読み直し、fingerprint が変わった新規意見（Bot レビューを含む）は同じ run で対応してから依頼する。時間予算が承認待ちで尽きた場合は人間待ちとして正常終了する。再開でレビュー意見があれば、エージェントが該当スレッドへ返信し（ドライバは投稿しない）、制約再確認 → reviewer 再指定 → Approve までポーリング） | `lib/`・`driver-tests/` とセット。実行は `conahcnuj <issue番号>`（PR番号なら自動で再開）。ブランチ名・コミットメッセージはコーディングエージェントが決める（`.branch-name` / `.commit-msg`）。決定論的に収集できる情報（PR 再開時の未解決レビュースレッド・必要なら `CONAHCNUJ_CONTEXT_FILES` で指定したファイル）は checkout 後に `collect_initial_context` で 1 度だけ集め、全モデルラウンドのプロンプトへ同梱する（orientation ファイルは既定では同梱しない）。フィードバック対応ラウンドは `implement` の追加コンテキストで「各未解決スレッドへ返信し、必要なら修正する」と伝え、スレッドの comment id と返信エンドポイント（`/repos/<owner>/<repo>/pulls/<n>/comments/<id>/replies`）を添える。ドライバは「Addressed the review feedback」コメントを投稿せず、`request_review_from_owner` は `poll_conditions` で制約を再確認してから呼ぶ。既知のレビュー意見（未解決スレッド・requested changes）は制約（status checks・mergeable）のポーリングを待たずに先に対応する（未解決スレッドが残る PR はスレッドが片付くまで制約を満たせない。#219）。環境変数上書き・offline テストモードはヘッダーコメント参照。異常終了時はバグ報告 issue をドライバのリポジトリ（`conahcnuj/conahcnuj`）へ自動作成（`gh_api_create_issue`。本文の「Issue/PR」行は駆動対象のリポジトリと番号で出すので、cross-repo 実行の報告でも対象が一意に分かる。#306）。ブランチの fetch に失敗すると作業ツリーが古いまま進み、既コミットの実装を消しかねないため、`checkout_branch_head` はその場で停止する。`request_review_from_owner` は依頼 API の失敗を鵜呑みにせず、まず `request_review_with_retry` で 1 回だけ再試行し（同じ reviewer を二重登録しても GitHub 側に要求は残らないので冪等）、それでも失敗したら `gh_api_requested_reviewers` で PR を読み返す（GitHub が記録した後の通信エラーは拒否と区別できず、そのままだと完了した run が exit 1 でバグ報告される。#134 / #139）。**読み返しが「誰も依頼されていない」と答えたときだけ** run を失敗させ、読み返し自体が失敗した場合は PR は完成済みなので WARNING で終了する（`REVIEW_HANDOFF_CONFIRMED` が false のときは `log_review_handoff` が「依頼を確認できなかった」文言を出す。「読めなかった」を「誰も聞いていません」と読むと検証不能な引き渡しをバグ報告に 바꾸てしまう） |
| `bin/auto-drive-report.sh` | 週次自己研鑽用の auto-drive 実行ログ解析。ログのパス群（ディレクトリは `*.log` を再帰収集）から markdown レポートを stdout へ出力し、先頭に機械可読なメタ行 `<!-- auto-drive-report runs=N findings=N actionable=N -->` を書く | `--runs-url-prefix PREFIX` で `run-<id>.log` に実行 URL を付ける。`0` run でも exit 0（レポートは書く）。行頭のタイムスタンプ／job 名を無視する substring マッチでイベント抽出（行頭を仮定しない）。アウトカムの優先順位から finding を分類し、`environment-down` / `handoff-unconfirmed` / `models-without-round` は informational、`no-model-completed` / `time-budget-exhausted` / `bug-reported` / `unknown` / `no-driver-output` は actionable |
| `bin/auto-drive-workflow.sh` | 週次自己研鑽の実体。`gh` で直近 `--lookback-days`（既定 7）の `issue-driver.yml` 完了 run を集め、レポートをトラッキング issue「auto-drive weekly self-improvement log」へ投稿し、actionable > 0 のとき「auto-drive findings」issue を作成/更新して `self-improvement` ラベルを付ける | レポートは stdout・進捗は stderr（workflow は stdout を step summary へ）。テストはモック `gh` を PATH 先頭に置く（`MOCK_STATE` / `MOCK_RUN_LOGS_DIR`）。findings issue は `GH_APP_TOKEN`（App 名義）で作り、`issues: opened` がドライバを起動できる（`GITHUB_TOKEN` で作った issue は workflow を起動しない）。既存 findings issue にはコメントして `workflow_dispatch` で再試行する。トラッキング／findings issue は Projects V2 board の card として追加する（repository Projects API を App のインストールトークンで叩く。App に repository の Projects 権限が必要。`PROJECT_NUMBER` 指定か `PROJECT_TITLE` 検索/作成で board を解決し、無ければ最初の column に載せる。解決できなければ Project 組み込み auto-add にフォールバック）。ラベルは `issue-driver.yml` の bot 例外の目印。`0` run や actionable 0 でも公開は行う |
| `lib/` | ドライバ用ライブラリ（`gh-api.sh` / `opencode.sh` / `opencode-render.sh` / `rate-limit.sh`） | `opencode.sh` は失敗したモデルから `sessionID` と作業ツリーを次モデルへ引き継ぐ。provider の rate limit（`Rate limit exceeded. Please try again later.`）は opencode が自前の再試行バックオフで数分待つため、FIFO watchdog で stdout/stderr を監視して早期に検知し、ラウンドを打ち切って再試行を待たず次モデルへ移る（`opencode_round_is_rate_limited`。rate limit は環境エラーではないので provider は落とさない。#155）。アカウント単位の quota/billing 枯渇（`spending-limit` 等、OpenCode の無料枠 `Free usage limit reached.` を含む）は `opencode_round_is_quota_exhausted` で provider ごと落とす（#276 / #1072）。プロンプト（`opencode_agent_contract` が全ラウンド共通の契約）は 1 段落だけで、「この issue／PR を owner の Approve まで導く・エージェントの担当は作業ツリーの変更と `git vc` でのコミット、ブランチ名・push・PR の作成（タイトルと本文）・レビュー依頼はドライバ」を伝えるだけに留める。契約とは別に、`opencode_build_prompt` はドライバが集めた `Collected context:`（未解決レビュースレッド・orientation ファイル等のデータ）を issue 本文の直後に同梱できる。`opencode-render.sh` は opencode の JSON イベント列を実行中に整形して stderr へ出す（`jq`/node 不要・純 awk）。ストリーミングで整形する: text / reasoning / コマンド出力は part id 単位で**到着した分だけ**表示する（同じ part id の次スナップショットは前の内容の追加分だけ印刷し、コマンド完了時のみ ✅/❌️ の判定行を出す。実行中のコマンドには判定を出さない）。同じ part id の同じ内容が再送された場合（セッション再開・イベントストリーム再接続）は 1 度だけ表示する。コマンド実行は `$ <command>` 形を保つが、**コマンド実行以外のツール**（read / edit など）はプロンプト風に見せない: 成功 `✅ Read <filePath>`・失敗 `❌️ Read`（失敗理由は下に添える）の 1 行で報告し、edit の成功には tool の metadata.diff（無ければ oldString / newString から合成）を添える（#375）。出力はドライバの実行ログに入るので、異常終了時のバグ報告にもモデルの行動が残る。表示量は `CONAHCNUJ_OPENCODE_LOG_LEVEL`（既定 `warn`。`--print-logs` の既定 INFO はモデルごとに 30 行近い起動ログを出す）で調整する。`gh-api.sh` は `GH_API_TEST_MODE=1` で stdin からモック応答を 1 コール 1 行読み、ネットワーク I/O をしない。`gh_api_call` の HTTP ステータスは curl のヘッダダンプの**最後の**ステータス行から読む（複数ブロック時に 1 行目を読むと応答を取り違える）もので、2xx 以外はメソッド・URL・ステータス・レスポンス本文を stderr に出す（呼び出し側は stdout を捨てるため、理由がそこしか残らない）。REST の JSON は GraphQL と違って整形済み（`"login": "x"` のようにコロン後に空白）で返るので、REST 応答を絞る正規表現は空白を許容すること（コンパクトな綴りだけを前提にしたモックテープでは通っていても実応答では 1 件も見つからず、`gh_api_requested_reviewers` の読み戻しが「誰も依頼されていない」と答えて、PR 側は依頼済みでもレビュー引き渡しが失敗扱いになる #136）。`gh_api_fetch_pr_conditions` は `statusCheckRollup.contexts` を集計し、ドライバ自身の workflow（既定 `Issue auto-drive,Owner-approved auto-merge`。`CONAHCNUJ_OWN_WORKFLOWS` で変更可）の check を制約から除外する。自分の run と merge 待ちの job を待ち続けるデッドロックと、キャンセル済み run を「直せない制約」とみなすループを防ぐため。出力は `checks|mergeable|mergeStateStatus|pr_state` で、poll 中に merge 済みの PR は終了処理へ移る。`gh_api_review_fingerprint` は著者 login が `[bot]` のコメントを除外してからハッシュするので、エージェント自身のスレッド返信が新フィードバック扱いされない（`gh_api_review_summary` / `gh_api_unresolved_threads` は各コメントの `databaseId` と著者を出し、返信先を名指しできる） |
| `bin/conahcnuj.sh` | issue駆動自律開発ドライバ（issue→フィーチャーブランチ→PR→owner を reviewer にアサインしてレビュー依頼し、owner が Approve するまでポーリングする。新規 PR は制約（mergeable・status checks）を確認してから依頼する。既に Approved なら ready to merge で終了） | `lib/`・`driver-tests/` とセット。実行は `conahcnuj <issue番号>`（PR番号なら自動で再開）。ブランチ名・コミットメッセージはコーディングエージェントが決める（`.branch-name` / `.commit-msg`）。決定論的に収集できる情報（PR 再開時の未解決レビュースレッド・必要なら `CONAHCNUJ_CONTEXT_FILES` で指定したファイル）は checkout 後に `collect_initial_context` で 1 度だけ集め、全モデルラウンドのプロンプトへ同梱する（orientation ファイルは既定では同梱しない）。環境変数上書き・offline テストモードはヘッダーコメント参照。異常終了時はバグ報告 issue をドライバのリポジトリ（`conahcnuj/conahcnuj`）へ自動作成（`gh_api_create_issue`。本文の「Issue/PR」行は駆動対象のリポジトリと番号で出すので、cross-repo 実行の報告でも対象が一意に分かる。#306）。ブランチの fetch に失敗すると作業ツリーが古いまま進み、既コミットの実装を消しかねないため、`checkout_branch_head` はその場で停止する。`request_review_from_owner` は依頼 API の失敗を鵜呑みにせず、まず `request_review_with_retry` で 1 回だけ再試行し（同じ reviewer を二重登録しても GitHub 側に要求は残らないので冪等）、それでも失敗したら `gh_api_requested_reviewers` で PR を読み返す（GitHub が記録した後の通信エラーは拒否と区別できず、そのままだと完了した run が exit 1 でバグ報告される。#134 / #139）。**読み返しが「誰も依頼されていない」と答えたときだけ** run を失敗させ、読み返し自体が失敗した場合は PR は完成済みなので WARNING で終了する（`REVIEW_HANDOFF_CONFIRMED` が false のときは `log_review_handoff` が「依頼を確認できなかった」文言を出す。「読めなかった」を「誰も聞いていません」と読むと検証不能な引き渡しをバグ報告に 바꾸てしまう） |
| `bin/auto-drive-report.sh` | 週次自己研鑽用の auto-drive 実行ログ解析。ログのパス群（ディレクトリは `*.log` を再帰収集）から markdown レポートを stdout へ出力し、先頭に機械可読なメタ行 `<!-- auto-drive-report runs=N findings=N actionable=N -->` を書く | `--runs-url-prefix PREFIX` で `run-<id>.log` に実行 URL を付ける。`0` run でも exit 0（レポートは書く）。行頭のタイムスタンプ／job 名を無視する substring マッチでイベント抽出（行頭を仮定しない）。アウトカムの優先順位から finding を分類し、`environment-down` / `handoff-unconfirmed` / `models-without-round` は informational、`no-model-completed` / `time-budget-exhausted` / `bug-reported` / `unknown` / `no-driver-output` は actionable |
| `bin/auto-drive-workflow.sh` | 週次自己研鑽の実体。`gh` で直近 `--lookback-days`（既定 7）の `issue-driver.yml` 完了 run を集め、レポートをトラッキング issue「auto-drive weekly self-improvement log」へ投稿し、actionable > 0 のとき「auto-drive findings」issue を作成/更新して `self-improvement` ラベルを付ける | レポートは stdout・進捗は stderr（workflow は stdout を step summary へ）。テストはモック `gh` を PATH 先頭に置く（`MOCK_STATE` / `MOCK_RUN_LOGS_DIR`）。findings issue は `GH_APP_TOKEN`（App 名義）で作り、`issues: opened` がドライバを起動できる（`GITHUB_TOKEN` で作った issue は workflow を起動しない）。既存 findings issue にはコメントして `workflow_dispatch` で再試行する。トラッキング／findings issue は Projects V2 board の card として追加する（repository Projects API を App のインストールトークンで叩く。App に repository の Projects 権限が必要。`PROJECT_NUMBER` 指定か `PROJECT_TITLE` 検索/作成で board を解決し、無ければ最初の column に載せる。解決できなければ Project 組み込み auto-add にフォールバック）。ラベルは `issue-driver.yml` の bot 例外の目印。`0` run や actionable 0 でも公開は行う。GitHub の issue／コメント本文は 65536 文字上限なので、`BODY_MAX_BYTES`（60000 バイト）で行境界に分割し、トラッキング／findings とも本文が長い週は続きをコメントで投稿する（データを捨てない。バイト基準は文字数上限に対して安全側で、UTF-8 の文字は途中で切らない） |
| `lib/` | ドライバ用ライブラリ（`gh-api.sh` / `opencode.sh` / `opencode-render.sh` / `rate-limit.sh`） | `opencode.sh` は失敗したモデルから `sessionID` と作業ツリーを次モデルへ引き継ぐ。provider の rate limit（`Rate limit exceeded. Please try again later.`）は opencode が自前の再試行バックオフで数分待つため、FIFO watchdog で stdout/stderr を監視して早期に検知し、ラウンドを打ち切って再試行を待たず次モデルへ移る（`opencode_round_is_rate_limited`。rate limit は環境エラーではないので provider は落とさない。#155）。アカウント単位の quota/billing 枯渇（`spending-limit` 等、OpenCode の無料枠 `Free usage limit reached.` を含む）は `opencode_round_is_quota_exhausted` で provider ごと落とす（#276 / #1072）。プロンプト（`opencode_agent_contract` が全ラウンド共通の契約）は 1 段落だけで、「この issue／PR を owner の Approve まで導く・エージェントの担当は作業ツリーの変更、ブランチ名・コミット・push・PR の作成（タイトルと本文）・レビュー依頼はドライバ」を伝えるだけに留める。契約とは別に、`opencode_build_prompt` はドライバが集めた `Collected context:`（未解決レビュースレッド・orientation ファイル等のデータ）を issue 本文の直後に同梱できる。`opencode-render.sh` は opencode の JSON イベント列を実行中に整形して stderr へ出す（`jq`/node 不要・純 awk）。ストリーミングで整形する: text / reasoning / コマンド出力は part id 単位で**到着した分だけ**表示する（同じ part id の次スナップショットは前の内容の追加分だけ印刷し、コマンド完了時のみ ✅/❌️ の判定行を出す。実行中のコマンドには判定を出さない）。同じ part id の同じ内容が再送された場合（セッション再開・イベントストリーム再接続）は 1 度だけ表示する。コマンド実行は `$ <command>` 形を保つが、**コマンド実行以外のツール**（read / edit など）はプロンプト風に見せない: 成功 `✅ Read <filePath>`・失敗 `❌️ Read`（失敗理由は下に添える）の 1 行で報告し、edit の成功には tool の metadata.diff（無ければ oldString / newString から合成）を添える（#375）。出力はドライバの実行ログに入るので、異常終了時のバグ報告にもモデルの行動が残る。表示量は `CONAHCNUJ_OPENCODE_LOG_LEVEL`（既定 `warn`。`--print-logs` の既定 INFO はモデルごとに 30 行近い起動ログを出す）で調整する。`gh-api.sh` は `GH_API_TEST_MODE=1` で stdin からモック応答を 1 コール 1 行読み、ネットワーク I/O をしない。`gh_api_call` の HTTP ステータスは curl のヘッダダンプの**最後の**ステータス行から読む（複数ブロック時に 1 行目を読むと応答を取り違える）もので、2xx 以外はメソッド・URL・ステータス・レスポンス本文を stderr に出す（呼び出し側は stdout を捨てるため、理由がそこしか残らない）。REST の JSON は GraphQL と違って整形済み（`"login": "x"` のようにコロン後に空白）で返るので、REST 応答を絞る正規表現は空白を許容すること（コンパクトな綴りだけを前提にしたモックテープでは通っていても実応答では 1 件も見つからず、`gh_api_requested_reviewers` の読み戻しが「誰も依頼されていない」と答えて、PR 側は依頼済みでもレビュー引き渡しが失敗扱いになる #136）。`gh_api_fetch_pr_conditions` は `statusCheckRollup.contexts` を集計し、ドライバ自身の workflow（既定 `Issue auto-drive,Owner-approved auto-merge`。`CONAHCNUJ_OWN_WORKFLOWS` で変更可）の check を制約から除外する。自分の run と merge 待ちの job を待ち続けるデッドロックと、キャンセル済み run を「直せない制約」とみなすループを防ぐため。出力は `checks|mergeable|mergeStateStatus|pr_state` で、poll 中に merge 済みの PR は終了処理へ移る |
| `driver-tests/`（`run.sh` がランナー） | ドライバ（`bin/`・`lib/`）の offline モックテスト（モック API tape ＋ モック opencode でフロー検証。`auto-merge.sh` は workflow（`owner-approved-auto-merge.yml`）の run ブロックを抽出し、CI 待ち（sleep / `--watch` / rollup）が残っていないことと、モック `gh` で「即時マージ成功 / auto-merge 有効化（待たずに終了）/ 両方失敗 / head 変更スキップ / 既 merge スキップ / dispatch はマージ確認時のみ」の分岐を検証する。jq 不在時は skip） | 秘密鍵・ネットワーク不要。CI の `mock-test` で `driver-tests/run.sh` を実行。対象はドライバだけで、gh-app スクリプトは `gh-app/tests/`、プラグインの実ランタイムは `plugin-tests/` が担当。`conahcnuj-branch-head.sh` はローカルの bare リポジトリを origin にして、fetch 失敗時に古い head で続行せず停止することを検証。`conahcnuj-message-only.sh` は `.commit-msg` だけ書いたモデル（作業ツリーは無変更）を no work として次モデルへ引き継ぎ、その変更だけがブランチに乗ることを検証（`MOCK_OPENCODE_MESSAGE_ONLY` で再現可）。`conahcnuj-feedback-dirty-round.sh` はフィードバック対応ラウンドが途中で失敗して `.commit-msg` 無しの汚れた作業ツリーを残しても、コミットせずクラッシュせず（exit 0 でレビュアーへ引き渡し）走り切ることを検証（`MOCK_OPENCODE_ERROR` で再現可。#251）。`initial-context.sh` は `collect_initial_context` の収集内容（未解決スレッドだけが採用され・orientation ファイルの既定と `CONAHCNUJ_CONTEXT_FILES` の上書き・issue では API を呼ばない）を検証。`opencode.sh` は `opencode_round_is_rate_limited` の判定と `MOCK_OPENCODE_RATE_LIMIT` による早期打ち切りを検証。`auto-drive-report.sh` はレポートの meta 行・アウトカム分類・ログ冒頭のタイムスタンプ耐性を検証。`auto-drive-workflow.sh` はモック `gh`（`MOCK_STATE` / `MOCK_RUN_LOGS_DIR`）で収集→公開→findings の作成/更新（`self-improvement` ラベル付与・新規は dispatch しない・既存のみ再試行 dispatch）を検証する。`conahcnuj-already-resolved.sh` は reopen された issue をデフォルトブランチにマージ済みの PR が既に解決している場合に、ブランチ・PR・モデルラウンドを作らず正常終了することを検証する（#1069）。`conahcnuj-free-usage-limit.sh` は OpenCode の無料枠枯渇がアカウント単位の quota/billing 枯渇として provider ごと落ち、残りのモデルを試さず環境診断になること（かつ rate limit watchdog の早期打ち切りは保たれること）を検証する（#1072）。`conahcnuj-exhausted-provider-pool.sh` は直前の rate limit／未分類エラーと同じ provider の quota 枯渇で残りモデルがすべてスキップされたときに環境診断（`ENVIRONMENT_DOWN=1`）となり、まだ使える別 provider での未説明の失敗や rate limit のみでは環境診断にしないことを検証する（#1144）。`gh-api-quotes.sh` は JSON 文字列値内の `\"` などで issue／PR のタイトル・本文が途切れず、エスケープのデコードと送出側の JSON エスケープが往復一致することを検証する（#1101）。`conahcnuj-no-change-needed.sh` は実装済みの変更が無いブランチでモデルがエラー無し・作業ツリー無変更のまま終了したとき、早期 draft PR をクローズしてバグ報告無しに exit 0 すること（`gh_api_close_pr` と `branch_has_real_diff` を含む）を検証する（#1112） |
| `driver-tests/conahcnuj-env-failure.sh` | provider ごと環境エラーで落ちたラウンドのスキップ・診断・環境ダウン時にバグ報告を出さないこと（`report_bug_body` の環境向け文言は直接検証）と、環境エラーでない失敗では provider を落とさないことを検証。quota/billing 枯渇（#276）も provider ごと落とし、環境＋quota の全滅は環境診断として報告しバグ報告を出さないことを検証 | `MOCK_OPENCODE_ENV_ERROR` で再現可。判定は `lib/opencode.sh` の `opencode_round_is_environment`（失敗ラウンドの生 JSON イベント行と opencode の stderr の error 行を grep。テキストイベントは対象外、status が 0 以外のときだけ分類）。quota/billing 枯渇は `opencode_round_is_quota_exhausted`（`MOCK_OPENCODE_QUOTA`）で provider ごと落とす。全ラウンドが環境エラーだったときの `ENVIRONMENT_DOWN=1`、バグ報告の締めの文言切替、および `ENVIRONMENT_DOWN=1` のときはバグ報告を出さない判定は `bin/conahcnuj.sh`（#149, #1148） |
| `driver-tests/conahcnuj-rate-limit.sh` | 全モデル共通の rate limit 対応を検証。1 モデルが rate limit で打ち切られても provider は落ちず次モデルが完了して PR が作られ（exit 0）、全モデルが rate limit なら環境エラー扱いせず汎用のバグ報告になる（exit 1） | `MOCK_OPENCODE_RATE_LIMIT` で再現可（`MOCK_OPENCODE_MODELS` と併用）。判定は `lib/opencode.sh` の `opencode_round_is_rate_limited`（stdout の `"type":"error"` 行と opencode の stderr を grep。モデルのテキストは対象外）。`opencode_run` は watchdog で早期打ち切り、`bin/conahcnuj.sh` の `implement` は `OPENCODE_ROUND_RATE_LIMITED` で次モデルへ移る（#155） |
| `driver-tests/conahcnuj-message-only-resume.sh` | レビュー指摘対応ラウンドで既に実装コミットを持つブランチ（再開した PR）に `.commit-msg` だけ書いたモデルを「完了」として受け入れ、次モデルへ引き継がずレビュアーへ渡すことを検証（#273） | 秘密鍵・ネットワーク不要（`MOCK_OPENCODE_MESSAGE_ONLY` で再現可） |
| `driver-tests/review-checkpoint.sh` | `review_state_actionable` / `review_feedback_arrived` の判定（Bot レビューは拾い、自分の返信・approved は拾わない）と、制約ポーリング中に新フィードバックを見つけたとき `poll_conditions` が 2 を返すことを検証する（#1070） | 秘密鍵・ネットワーク不要。実行中のドライバがチェックポイントで新規レビューを取り込む動作をモック API tape で検証 |
| `driver-tests/issue-driver-bot-review.sh` | `workflow_call` で `number` が渡されても `pull_request_review` / `workflow_run` の Bot・approved・open・same-repo 条件を先に適用することと、呼び出しテンプレート側の同じガードを検証する（#1070） | 秘密鍵・ネットワーク不要 |
| `install.ps1` | `~/.config/opencode`（または `-Destination`）へ配置。加えて `conahcnuj` バイナリ（既定 `~/.local/bin`）と bin 側 `gh-app/`・`lib/` を配置 | gh-app は**2 箇所**へ配備（opencode 設定用とドライバ用）。実 `app.env` があればそれを、無ければ example から作成 |
| `plugin-tests/install-agents-md.ps1` | `Install-GlobalAgentsMd`（グローバル AGENTS.md への管理ブロック merge）のテスト。実物の `install.ps1` を一時 Destination＋InstallPath で実行し、新規作成・個人ルール保持・再実行の冪等性・未終端ブロックの書換・end マーカー後の個人ルール生存を検証 | pwsh のみ。CI の `install-test` が実行 |
| `Dockerfile` | conahcnuj 実行用の隔離イメージ（opencode・git・curl・openssl とドライバを同梱） | 秘密鍵・`app.env` は焼き込まない。`ENTRYPOINT` はドライバ |
| `docker-run.sh` | 上記イメージでドライバを実行するラッパー（対象リポジトリを `/work` へマウント、コンテナ用 `app.env` を生成し秘密鍵を読み取り専用マウント） | テストではなく**実走行**用（実キー・ネットワーク・opencode 設定が必要） |
| `docs/` | AI 向けリファレンス（設定・CLI・ドライバ・プラグイン・環境変数・ワークフロー・導入）。GitHub Pages で配信される | `.md` がソース。`docs/build.py` がリンク・index 目次・`llms.txt` 収録を検証して `_site/` へ HTML を生成（`--check` は検証のみ）。標準ライブラリだけで動く（サードパーティ依存なし）。インストール状態やリポジトリのホスト存在を前提にしない記述にする |
| `.github/dependabot.yml` | ピン留めした GitHub Actions（ワークフローと `.github/actions/` の composite action）の更新 PR を自動生成 | 週次。`github-actions` ecosystem。更新は regular な PR として入る |
| `.github/workflows/ci.yml` | 読み取り専用 CI（`permissions: contents: read`） | `actions/checkout` は full-length SHA でピン留め（リポジトリの Actions ポリシー準拠）。`lint-bash` / `mock-test` / `plugin-unit` / `plugin-smoke` は Ubuntu + Windows、`lint-ts` / `e2e-opencode` / `docs` は Ubuntu、`lint-ps` / `install-test` は Windows のみ |
| `.github/workflows/pages.yml` | `docs/` をビルドして GitHub Pages へデプロイ（push to main / 手動） | `upload-pages-artifact` / `deploy-pages` も full-length SHA でピン留め。必須チェックではない。初回のみ Settings → Pages → Source = GitHub Actions が必要 |
| `.github/actions/install-opencode/action.yml` | opencode を最新リリースで導入する composite action（authenticated リリース検索＋PATH 設定） | `ci.yml` は `uses: ./.github/actions/install-opencode` で共有。`issue-driver.yml` は same-repo 実行で同じローカル参照を使い、cross-repo 実行では `conahcnuj/conahcnuj/.github/actions/install-opencode@main` を参照する（driver の checkout が target checkout で消えても解決できるように）。未認証の `api.github.com` は共有ランナーでレート制限に当たりやすいためトークン付きで解決する |
| `.github/workflows/issue-driver.yml` | issue が open / reopen されたらドライバで自動対応を試みる（issue→PR まで。失敗時はバグ報告 issue）。`workflow_call` で他リポジトリからも再利用できる（`number` 必須・`repository` / `environment` 任意、secrets `APP_ID` / `INSTALLATION_ID` / `PRIVATE_KEY` 必須。checkout は呼び出し側ではなく `job.workflow_repository` / `job.workflow_sha`。対象がドライバのリポジトリと異なれば対象リポジトリをワーキングツリーのルートへ通常どおり checkout し、ドライバは `install.ps1` で `~/.local` へ配備して実行する（`driver/` のソースツリーは作業ツリーに入れない。`cd target` はしない）ので、git 操作もエージェントの編集も対象リポジトリに向く。cross-repo のドライバ source（`bin/` / `lib/` / `gh-app/` / `install.ps1`）も same-repo と同じく `job.workflow_repository` の `job.workflow_sha`（この workflow ファイル自身の immutable な commit SHA。caller が指定した ref を特権 run で実行しない / code scanning alert #43）から checkout する。対象の作業ツリーはドライバ起動前にジョブの global `safe.directory` へ登録する: `actions/checkout` の `safe.directory` は一時 HOME に書かれて次のステップへ残らず、root コンテナが runner 所有の checkout を触ると dubious ownership になり、ピン留めされた古い `setup-git.sh` の `git config --local` が `fatal: --local can only be used inside a git repository` で落ちる（#1053 / #1055 / #1063 / #1065） | タイムアウトは Actions 側で制御（`timeout-minutes: 60`）。`CONAHCNUJ_MAX_SECONDS=3540` でドライバが先に自己終了しバグ報告を残す。repo secrets `APP_ID` / `INSTALLATION_ID` / `APP_SLUG` / `PRIVATE_KEY`（PEM）が必要。bot 名義の issue は再帰防止のため `user.type` でスキップするが、`self-improvement` ラベル付きの週次 findings だけは例外として `issues: opened` から自己研鑽ループを起動できる（job レベルの `if` は `secrets` を参照できないため label で判定）。`GITHUB_TOKEN` は `contents: read` のみ（書き込みは全て App トークン） |
| `.github/workflows/weekly-self-improvement.yml` | 週次（月曜 01:17 UTC）で `bin/auto-drive-workflow.sh` を実行し、直近の auto-drive 実行ログを解析・公開して書き出した findings issue をドライバへ引き渡す | `schedule` のみ（人手の入力なし）。権限は `contents: read` / `actions: write` / `issues: write` に加え repo secrets `APP_ID` / `INSTALLATION_ID` / `APP_SLUG` / `PRIVATE_KEY`（findings issue だけ App 名義で作り `issues: opened` でドライバを起動するため。`GITHUB_TOKEN` で作った issue は workflow を起動しない）。Projects は Projects V2 board として repository Projects API を App トークンで操作する（App に repository の Projects 権限が必要）。`vars.PROJECT_NUMBER` / `vars.PROJECT_TITLE` で board を指定/検索する。既存 findings issue への追記時のみ `workflow_dispatch` で再試行。checkout は full-length SHA でピン留め |
| `.github/workflows/auto-merge.yml` | owner の PR 承認時に auto-merge を有効化 | 承認した head SHA と一致する場合だけ merge commit を要求。green 済みなら即時マージ。書き込みには `GITHUB_TOKEN` を使用 |
| `.github/workflows/owner-approved-auto-merge.yml` | owner 承認後の auto-merge を `workflow_call` で再利用する workflow | 利用側は `pull_request_review` を購読し、必要な権限を渡す。secret は不要。承認 head（`--match-head-commit`）に一致するときだけ即時マージを試し、拒否されたら `gh pr merge --auto` でネイティブ auto-merge を有効化してジョブを終える（CI の完了待ちは GitHub 側が行う。#269）。`post-merge-dispatch` は実際にマージされたと確認できたときだけ起動する |

## ローカル検証手順

```bash
# 構文チェック（Ubuntu で確認）
bash -n gh-app/*.sh gh-app/tests/*.sh bin/*.sh lib/*.sh driver-tests/*.sh
shellcheck -x gh-app/*.sh gh-app/tests/*.sh bin/*.sh lib/*.sh driver-tests/*.sh   # -x で app.env.example を追従（チェックは無効化しない）

# プラグイン型チェック（@types/node は plugins/package.json＋lock から取得）
(cd plugins && npm ci --no-audit --no-fund && ./node_modules/.bin/tsc -p ../plugins --noEmit)

# プラグインのテスト（node/npm のみ。smoke は pwsh も使う）
bash plugin-tests/unit.sh   # 内部ロジックのユニットテスト
bash plugin-tests/smoke.sh  # install.ps1 → 読込 → フック契約の runtime テスト

# offline モックテスト（秘密鍵・ネットワーク不要）
bash gh-app/tests/run.sh
bash driver-tests/run.sh   # ドライバの offline テスト（bin/・lib/）

# ドキュメントの検証（docs/ のリンク・index 目次・llms.txt 収録 + HTML 生成）
# 標準ライブラリだけで動く（サードパーティ依存なし）:
python3 docs/build.py           # 検証 + 生成
python3 docs/build.py --check   # 検証のみ

# install.ps1 のグローバル AGENTS.md merge テスト（pwsh のみ）
pwsh -NoProfile -File plugin-tests/install-agents-md.ps1

# e2e は CI の `e2e-opencode` ジョブで実行（手順は ci.yml に直接記載）。
# ローカルで流す場合は opencode 本体・node・pwsh を用意し、ジョブの手順をなぞる
#（opencode の無料モデルを使うため秘密鍵・課金不要）

# トークン取得の確認（実キーが app.env にある前提）
bash gh-app/get-token.sh

# 設定反映の確認
bash gh-app/setup-git.sh
git ls-remote https://github.com/<owner>/<repo>.git HEAD

# Verified コミット作成の確認（実キーとアクセス権がある前提）
bash gh-app/api-commit.sh <owner>/<repo> <branch> -m "message" --delete path/to/removed
bash gh-app/api-commit.sh -m "message" -a --dry-run   # owner/repo/branch 自動検出・API を呼ばず収集結果のみ表示
```

## 変更時の注意

- `install.ps1` や `plugins/` を変更したら、実機のグローバル設定（`~/.config/opencode/`）にも反映が必要：
  ```powershell
  pwsh -ExecutionPolicy Bypass -File install.ps1
  ```
  その後 opencode を再起動。CI（`install-test` / `lint-ps`）にも同じ検証がある。
  `bin/`・`lib/` を変更したら `conahcnuj` 本体（既定 `~/.local/bin/conahcnuj`）と
  bin 側 `gh-app/`・`lib/` の再配備も同じ install.ps1 で行われる。
- 再起動後は opencode 内のシェルで `gh auth status` が bot アカウントを示すことを確認する。
- secrets を使う実機検証（`get-token.sh` / `api-commit.sh`）は CI で行わず、ローカルで確認する。

## コミット運用

- コミット・push はユーザーが明示的に指示したときだけ行う。
- GitHub App の秘密鍵や `app.env`、`token.cache` をステージしない。
- **`git commit` は使わない**（プラグインが `commit.gpgsign=false` を注入するため unsigned になり、「Commits must have verified signatures」でブロックされる。`true` に変えても署名鍵が無いため `git commit` 自体が失敗する。opencode 上ではプラグインの `tool.execute.before` が `git commit` と `api-commit.sh` の直接実行を検知してエラーにし、`git vc` へ誘導する）。Verified コミットは `git vc` だけで作成する：
  ```bash
  git vc -m "message"              # staged の内容をコミット（git commit 相当）。どのリポジトリでも動く
  git vc -m "message" -a           # tracked の作業ツリー変更をコミット（git commit -a 相当）
  ```
  `CONAHCNUJ_COMMIT_MODEL` があれば `api-commit.sh` が本文へ `Co-Authored-By: <値>` trailer を足す（OpenCode ではプラグインが `provider (model/effort)` 形の値を入れ、ドライバのフォールバックは `provider/model` を同じ形に整形する）。未設定なら trailer は付かない。本文に既に `Co-Authored-By` があれば足さない。
  `git vc` はプラグインが注入する git alias（組み込みの上書きは不可のため新規名 `vc`）。**エージェントはコミット時に自然と `git vc` を選ぶこと**（`git commit` の代わりに `git vc` を使う）。
  owner/repo/branch は `git remote` と現在ブランチから自動検出される。
  `api-commit.sh` は `git vc` の実装詳細であり、**エージェントは直接実行しない**（`git vc` が正しい owner/repo/branch と App 名義を引き受ける）。下記の仕様は保守者向け。
- `gh-app/api-commit.sh` の仕様:
  - 1 実行でブランチ先端に Verified コミットを **1 件だけ**作る（author は bot、committer は GitHub・署名付き）。`git add -A`＋`git commit -m` と収集内容は同じだが、作成場所（GitHub サーバー側）が違うため署名付きになる。
  - 無印は staged の内容を index（`git show :path`）から読む（`git commit` 相当。新規ファイルは `git add` でステージする）。`-a` は tracked の作業ツリー変更を読む（untracked 除外。`git commit -a` 相当。削除・リネーム対応）。
  - 注意: `-a` はコミット操作であり、ステージングでは無い。収集と Verified コミット作成を1実行で行う（中間ステージは作らない）。
  - `--delete <path>`（明示削除）、`--dry-run`（API を呼ばず収集結果のみ表示。token/network 不要）。リモートに無いブランチはデフォルトブランチ起点で自動作成される（`git switch -c <branch>` → `git vc -m "<message>"` の普通のフローでコミットできる）。
  - 既存ブランチへの追記のみ。履歴の書き換え・force-push はしない。unsigned コミットが既にあるブランチは、先に `git fetch` → `git reset --hard` で作り直してから使うこと。
- `git push` で unsigned コミットを送らない。`api-commit.sh` はコミットを直接リモートブランチに作成するため push 不要。ローカル同期は `git fetch origin` → `git reset --hard origin/<branch>`。
