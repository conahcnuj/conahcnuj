# ドライバ `conahcnuj`

issue（または PR）の解決を最後まで自律的に運ぶドライバです。実装は opencode の
コーディングエージェントが行い、ブランチ・Verified コミット・push・PR 作成・
レビュー依頼といった GitHub 側の操作はすべてドライバが行います。レビュースレッド
への返信だけはエージェント自身が行います（ドライバは代行コメントを投稿しません）。
**自動マージはしません**（マージは [workflows.md](workflows.md) の auto-merge 担当）。

## 使い方

```sh
conahcnuj <issue番号>                 # issue から開始
conahcnuj <PR番号>                    # PR なら自動で引き継いで再開
conahcnuj --max-effort <issue番号>    # max effort モード（モデルの最大 effort を使用）
bash bin/conahcnuj.sh <番号>          # インストールせずリポジトリ内から直接実行する場合
```

- 対象リポジトリは `origin` remote から自動検出。remote が無い場合は
  `CONAHCNUJ_REPO=owner/repo` を指定
- 引数が PR と判明した時点で PR 再開モードに入る（MERGED は「対応不要」で
  exit 0、CLOSED は exit 1、OPEN は続行）
- 依存: `opencode`（PATH 上）、`git`、`curl`、`openssl`、設定済みの
  `gh-app/app.env` + 秘密鍵
- Windows + WSL 上で起動された場合、設定済みの `BASH_EXE`（Git Bash）へ
  自動でリローンチしてから実行する。リローンチ先は `exec` せず**子プロセス**
  として立ち上げて待ち合わせる: PowerShell からの Ctrl-C は先にこの WSL
  シェルへ届くため、親が生き残って SIGINT を子へ SIGTERM として転送し、
  Git Bash を止められる（中断が無視されて「効かない」ように見えなくする。#203）

## 流れ

1. issue を読み、最新のデフォルトブランチからフィーチャーブランチを作る。
   PR 番号を最初から固定するため、実装前に空の初期コミットを作って **draft PR**
   を開く（空コミットは PR を開くためだけのもので、実装済みとはみなさない）。
   そのうえで opencode で実装。最初のモデルが失敗（rate limit 等）したら、同じ
   `sessionID` と作業ツリーを次のモデルへ引き継げて完了まで継続する
   （環境エラーで落ちた provider は切り分けられる）。モデル自体が
   deprecated / 削除 / 利用不可で落ちた場合は provider ではなくそのモデルだけを
   `gh-app/missing-models` に記録し、以後のラウンドと次回実行ではラウンドを
   消費せずスキップする（#209）。issue が reopen されていても、デフォルト
   ブランチにマージ済みの PR が既に解決している場合は、新しいブランチも PR も
   作らずに正常終了する（マージ済み PR を再開したときと同じ扱い。中身が base と
   同じブランチで全モデルが正しく何もしないままバグ報告になるのを防ぐ。#1069）。
   本当に新しい要求であれば新しい issue として扱う
2. エージェントが `git vc` で Verified コミットを作成する。コミットし忘れた
   変更がある場合だけ、ドライバが `.commit-msg` を安全網としてコミットする。
   issue の進捗ファイル `TODO.jsonl`（生存期間は issue 毎）に 1 行でも残っている間は
   PR を **draft** のままにし、レビュー依頼をしない。エージェントが作業中に完了
   タスクの行を削除して `TODO.jsonl` を更新し、空（行が 1 行も無い状態）になると、
   ドライバが draft を解除してレビュー依頼する。`TODO.jsonl` に未完了タスクが残る
   限りドライバはラウンドを重ねて実装を続けるので、エージェント自身で draft を
   解除できない（draft でない PR を作成できない）。1 行 1 タスクの JSONL。書式は問わない。
   `TODO.jsonl` は main ブランチには置かず、作業中の PR ブランチにだけ存在する。
   空になったファイルはエージェントが削除してもよく、残っていれば main へ入らないようドライバが削除コミットを作る。
   一方、ブランチに実装（`TODO.jsonl` 以外の差分）が無い状態でモデルのラウンドが
   すべてエラー無しに終了し、作業ツリーも無変更（コミット・`.commit-msg` 無し）の
   ままなら「コード変更不要」と判断して正常終了する（一時的な障害アラートが
   リポジトリ自身の自動回復で既に解消済みの場合など）。このとき早期に開いた
   空の draft PR はレビューへ出さずクローズし、バグ報告も作らない（#1112）。
   `TODO.jsonl` だけを空にする等してブランチの差分が `TODO.jsonl` のみになった
   場合も同様に扱う
3. 実装が進んだら、まず **レビュアー以外の制約**（mergeable → status checks）を
   ポーリングして、失敗していれば直す。CI 失敗はその旨を伝えて修正させる。
   `mergeable=CONFLICTING` / `mergeStateStatus=DIRTY`（base ブランチとのコンフリクト）
   は CI 失敗とは区別し、base ブランチを最新に fetch したうえで「base を取り込み、
   競合を解消して conflict marker を残さない」ようエージェントへ具体的に伝える
   （汎用の「制約を直せ」だけでは、実体のない解消コミットが積まれて PR が
   merge できないままになった。#355）。制約が
   通って初めて **リポジトリ owner を reviewer にアサイン**してレビュー依頼する。
   レビュアーには「マージできる・CI が green の PR」だけを渡す。GitHub Actions 上
   （`GITHUB_ACTIONS=true`、または `CONAHCNUJ_CI=1` で明示）では **レビュー依頼を
   もって正常終了する**。CI で人間の承認を待つのは現実的でなく、次の
   `pull_request_review` 起動が続きを引き継ぐため。ローカル実行では依頼したら
   終わりではなく、そのまま **owner が Approve するまでポーリングする**。待っている
   間に新しいレビュー意見が来れば次段のループで対応して再依頼し、Approve されたら
   「ready to merge」で正常終了する。再開した PR も同じく、制約を確認してから依頼し、
   CI では依頼で終了、ローカルでは承認までポーリングする。PR が merge 済みの場合は
   終了処理へ移る。承認待ちのまま時間予算が尽きた場合は、人間待ちとしてバグ報告せず
   正常終了する（次の `pull_request_review` 起動が続きを引き継ぐ）。制約の
   ポーリング中やレビュー依頼の直前にも PR のレビューを読み直し、fingerprint が
   変わった新しい意見（CodeQL などの Bot レビューを含む）があれば、その run の
   まま対応ラウンドを追加してから依頼する（#1070）。
4. 再開実行で新しいレビュー意見（Comment / Request changes / 未解決スレッド）が
   あれば、モデルで対応して Verified コミット → **制約を再確認**（CI が green に
   戻って mergeable であること）→ owner へ再依頼 → CI では依頼で終了、ローカルでは
   承認までポーリング。既知の
   レビュー意見は制約のポーリングを待たずに**先に**対応する
   （未解決スレッドが残る PR は、スレッドが片付くまで制約を満たせないので、
    先に待つと時間予算を無駄にするだけ。#219）。レビュースレッドへの返信は
    エージェント自身が行う。エージェントは修正を `git vc` でコミットしてから
    **同じラウンドで**返信する（`git vc` は GitHub 上にコミットを作るので、
    先に「直しました」とコメントして未 push の修正をレビュアーに誤認させる
    ことはない。#485）。返信は bot 著者として fingerprint から除外されるので
    自分の返信でループしない
5. 異常終了時（タイムアウト・全モデル失敗・想定外エラー等、非 0 で終わる場合）は、
   対象リポジトリへバグ報告 issue を自動作成する（終了コード・対象番号・ブランチ・
   HEAD・実行ログ末尾を含む）。ただし **Ctrl-C 等による利用者からの中断**
   （終了コード 130 / 143）はドライバのバグではなく、バグ報告を作成せずに
   正常終了する（#203）

ポーリングは GitHub のレートリミット（`Retry-After` / `X-RateLimit-Reset`）と
ジッター付きスリープで調整されます。

provider の rate limit（`Rate limit exceeded. Please try again later.`）でモデルが
止まった場合は、opencode が自前の再試行バックオフで数分待つのを待たず、ドライバが
検知した時点でラウンドを打ち切って次モデルへ移ります（rate limit は provider の
障害ではなくクォータ枯渇なので provider は落としません。#155）。

アカウント単位の quota/billing 枯渇（`spending-limit`、out of credits 等）は
一過性の rate limit と違い、同じ provider の他モデルに切り替えても解消しないため、
その provider を残りのラウンドから外します。OpenCode の無料枠の枯渇
（`Free usage limit reached.`）もアカウント単位で全モデルに共通なので同じ扱いです
（#1072。メッセージは rate limit watchdog にも一致するため、opencode の再試行を
待たずにラウンドを打ち切る #653 の挙動は保たれます）。環境エラーと
quota/billing 枯渇だけで全ラウンドが潰えた場合は、ドライバのバグではなく環境側の
失敗としてバグ報告に記録します（#276）。

非対話の `opencode run` で `websearch` ツールを呼ぶと、検索プロバイダ未選択の
環境では opencode が「Web Search」プロバイダ選択フォームを開きます。`--auto` は
権限確認しか自動承認しないため、そのフォームはキャンセルされ、モデルが最終回答を
書き終えていてもセッション全体が失敗（`Cancelled a request for input this run
cannot answer: Web Search` で exit 1）します。これを防ぐため、
ドライバは v2（1.x/2.x）の各ラウンドへ子プロセス限定の環境変数
`OPENCODE_CONFIG_CONTENT` で `{"websearch":{"provider":"random"}}` を渡します
（既存の `OPENCODE_CONFIG_CONTENT` の他キーとグローバル／プロジェクトの設定ファイルは
保持し、環境変数で明示された `websearch` 指定だけは尊重します。プロンプトへの
指示追加ではありません）。これで検索プロバイダ選択フォームは開かず、検索が実行される
か、失敗しても通常のツールエラーとしてモデルに返るだけになります（#1158）。

## エージェントとの契約

全ラウンド共通で、コーディングエージェントには次の一段落だけが伝えられます:

> This run takes the issue (or the pull request being resumed) to the owner's
> approval. Your part is the change in the working tree and the commit:
> implement it, run the repository's own validation, and commit with `git vc`.
> When you are done, end your turn with a short final message and no tool calls;
> that is what finishes the round and hands it back to the driver. The driver
> names the branch, creates the pull request and the review request once you
> are done.

「ツール呼び出しを伴わない最終応答」を明示するのは、作業を終えたモデルが
非対話セッションの終わらせ方を見失い、`true` などの no-op コマンドを繰り返して
クォータを使い切るのを防ぐため（#1136。ループ検知で止めるのではなく、
終了方法を指示で伝える）。グローバル `AGENTS.md` の「静かに終える」も同じ
終了条件を指す。

契約に足さない代わりに、決定論的に収集できる情報は **データとして** 別枠で
同梱されます（`Collected context:` ブロック。指示ではなく材料を渡すので、
1 段落の契約には入れません）:

- issue / PR の本文（`Issue:` ブロック。もともとプロンプトに入っている）
- PR を再開するときの未解決レビュースレッド（解決済みは対象外）
- 作業ツリーの orientation ファイル（既定では送らない。必要なら
  `CONAHCNUJ_CONTEXT_FILES` で指定、空文字で送らない）

収集はブランチの checkout の直後に 1 度だけ行い、実行ログにも
`Collected context up front: ...` として何が同梱されたかを残します。

唯一の例外がレビュースレッドへの返信です。これはドライバが代行せず、
フィードバック対応ラウンドで各スレッドの comment id と返信エンドポイント
（`POST /repos/<owner>/<repo>/pulls/<n>/comments/<id>/replies`）を添え、
エージェント自身が返信します。スレッドの最後のコメントが自身（bot）の
ものである場合は、新たなコメントを投稿せず、その最新コメントを修正する
（`PATCH /repos/<owner>/<repo>/pulls/comments/<id>`）形で応答します。
応答の作成中に reviewer から返信が来た場合は、編集ではなく新規投稿に
切り替えるよう注意します。返信は修正のコミット・push が済んだ後に
行います（先にコメントすると、まだ push されていない修正をレビュアーに
誤認させるため。#485）。返信は bot 著者のコメントとして fingerprint から
除外されるため、新規の reviewer 意見と誤認されません。

エージェントが決めるもの:

| ファイル | 内容 |
| --- | --- |
| `.commit-msg` | コミットし忘れた変更があるときだけ書くコミットメッセージ。**1 行・72 文字以内**。無い場合、ドライバは未コミット変更をコミットしない（`git vc` 済みなら不要） |
| `.branch-name` | フィーチャーブランチ名。無い場合はドライバが `conahcnuj/<番号>-<スラッグ>` で採番 |
| `TODO.jsonl` | issue ごとの進捗ファイル（1 行 1 タスクの JSONL）。着手で作成・作業中に更新（完了タスクの行を削除）・完了（ready to merge）で空にするか削除する。**書式は問わない**。行が残っていると PR が draft のままでレビュー依頼されない。空になったファイルはエージェントが削除してもよい（削除しなかった場合はドライバが削除する）。main ブランチには存在してはならない |

- レビュー指摘への対応ラウンドで、作業ツリーに変更が無くて `.commit-msg` だけ
  書かれた場合、ブランチが既に実装（base より先のコミット）を持っていれば
  「完了」として受け入れ、そのままレビュアーへ引き渡す（再開した実装済み PR で
  指摘が既に解消されているときなど。#273）。持っていなければ「no work」として
  次のモデルへ引き継ぐ。`.commit-msg` 自体はコミットされない。なお実装や制約修正
  のように変更が要るラウンドでは、この受け入れは行わない（メッセージだけの
  ラウンドは no work のまま）
- ブランチ名とコミットメッセージはエージェントの担当なので、ドライバ側で
  上書きしない

## 終了コード

| コード | 意味 |
| --- | --- |
| `0` | owner の承認（ready to merge）/ 承認待ちのまま時間予算切れ（人間待ち）/ PR は merge 済み / コード変更が不要と判断（空の draft PR はクローズ、バグ報告なし） |
| `1` | 異常終了（バグ報告 issue が作られる） |

引き渡しは依頼 API を 1 回だけ再試行し、PR を読み返して「本当に誰かに依頼されたか」
を確認します。読み返しが「誰も依頼されていない」と答えたときだけ失敗扱いにし、
読み返し自体が読めなかった場合は WARNING で終了します（#134 / #139）。

## 環境変数（ドライバ）

| 変数 | 既定 | 内容 |
| --- | --- | --- |
| `CONAHCNUJ_REPO` | origin から検出 | `owner/repo` |
| `CONAHCNUJ_MAX_SECONDS` | `259200`（72 h） | 1 実行全体の時間予算（各 opencode ラウンドには残り時間をそのまま渡す。予備 30 秒を引いて 1 秒に切り上げない） |
| `CONAHCNUJ_HANDOFF_RETRY_SECONDS` | `15` | レビュー依頼リトライ前の待機（`0` で禁止） |
| `CONAHCNUJ_POLL_CONDITIONS_MIN` / `_MAX` | `15` / `60` | 制約ポーリングの間隔幅（秒・ジッター付き） |
| `CONAHCNUJ_COMMIT_MODEL` | 未設定 | コミット trailer（`Co-Authored-By: <値>`。プラグインが `provider (model/effort)` を設定する） |
| `CONAHCNUJ_MAX_EFFORT` | 未設定 | 非空で max effort モード（opencode にモデル ID へ `#max` を付けて渡す (provider/model#max)）。`--max-effort` フラグまたは `CONAHCNUJ_EFFORT=max` でも有効 |
| `CONAHCNUJ_OPENCODE_LOG_LEVEL` | `warn` | opencode の `--log-level`（デバッグは `debug`） |
| `CONAHCNUJ_OWN_WORKFLOWS` | `Issue auto-drive,Owner-approved auto-merge` | 制約チェックから除外する自 workflow（デッドロック防止）。空で無効。issue driver の job 名（`Attempt to resolve issue`）と auto-merge の job 名（`enable`）も除外し、reusable workflow として他リポジトリから呼ばれ workflow 名が呼び出し側になる場合も待たない |
| `CONAHCNUJ_CONTEXT_FILES` | 空（同梱しない） | プロンプトへ同梱する作業ツリーファイル（スペース区切り。既定では送らず、明示したときだけ送る） |
| `CONAHCNUJ_MISSING_MODELS_FILE` | `<gh-app>/missing-models` | 永久に使えないモデルの記録先（ラウンド前に読み、判明したモデルを追記） |
| `CONAHCNUJ_RATE_LIMIT_WATCH_SECONDS` | `1` | provider の rate limit を検知してラウンドを打ち切る監視間隔（秒） |

全量は [environment.md](environment.md) を参照。

## ログ

opencode の JSON イベントは実行中に整形して stderr へ出て、そのままドライバの
実行ログになります（整形は省略をしない＝モデルが書いた行もコマンドが出した行も
全文）。コマンド実行は成功を `✅`、失敗を `❌️` で示し、ツールのタイムアウトで
打ち切られたコマンドは成功にせず `❌️ <command> (timed out)` と表示します。
表示量は `CONAHCNUJ_OPENCODE_LOG_LEVEL` で調整します。バグ報告 issue には
このログの末尾が添付されます。

この実行ログは週次で `weekly-self-improvement.yml` が解析し、次の週の改善 issue
（バグ報告・全モデル失敗・時間予算枯渇などの actionable な finding）として
ドライバへ引き渡します。解析対象のログ内容は
[self-improvement.md](self-improvement.md) を参照してください。

## 関連ページ

- [cli.md](cli.md) - ドライバが使う `api-commit.sh` / `setup-git.sh` の仕様
- [environment.md](environment.md) - 環境変数の全量（テスト用を含む）
- [workflows.md](workflows.md) - Actions 上での実行（issue-driver.yml）と auto-merge
