[English](README.md) | [Japanese](README-ja.md)

# leanman

複数エージェントで Lean 4 の証明を並列に検査するための管理コマンドです。1 つの
コマンドで Lean ファイルを検査し、サンドボックス内でも通るバックエンドを自動で
選び、各ジョブに kill 用の短いハンドルを与えます。

スキル本体は [SKILL.md](SKILL.md)、ツールは [scripts/leanman](scripts/leanman)
です。このファイルは人間向けに、何をするもので、なぜこの形なのかを説明します。

## 解こうとしている問題

複数エージェントが同時に Lean の証明を進めると、性質の違う 6 つの壁に当たります。
各問題の直下に、leanman での解決法を示します。

1. **Q1. 同じ project への複数の `lake build` は並行実行できない。** 1 回の build
   内部では独立した module を並列に処理できますが、別々の build process を 2 本
   走らせると同じ `.lake` に書き込んで互いを壊します。kimina が並列化するのは検査
   であって build ではなく、外部の build 同士を調停する機能もありません。

   - **A1. build は直列化し、検査だけを並列化する。** `leanman build` / `setup` は
     排他ロック、`leanman check` は共有ロックを取ります。同じ project への build
     同士、および build と check は同時に走らず、書き込みのない check 同士だけが
     並走します。`setup` は排他ロック下で build した後、`LEAN_PATH` をキャッシュして
     project を記録します。

2. **Q2. Lean / Lake の終了コード 0 は、証明の完成を意味しない。** Lean はerrorが
   なければ成功終了しますが、`sorry` はwarningなので既定では終了コード0になり得ます。
   また、`lean` はgreenでも出力しないため、途中で打ち切られて出力がない場合と見た目
   だけでは区別できません。`lake build --wfail` なら全warningを失敗にできますが、
   `sorry` と無関係なwarningまで一括りになり、結果の種類も分かりません。

   - **A2. `sorry` を分離し、backend間でverdictを統一する。** Lean / Lakeもerrorなら
     nonzeroを返すので、「0だけを成功とする」こと自体はleanman固有ではありません。
     `leanman check` の違いは **0 green（errorもsorryもない）/ 1 sorry / 2 error /
     3 infra / 124 timeout / 130・137・143 killed** に分類し、direct `lean` とkiminaの
     どちらでも同じ意味の終了コードと明示的なverdictを返すことです。`sorry` は
     warningの文言ではなく、`lean --json` が返すmessageの種別（`hasSorry`）で判定します。

3. **Q3. 固まった検査を安全に名指しで止められない。** `pkill -f lean` は、狙った
   ジョブと一緒に他のエージェントや自分の shell まで巻き添えにします。手で `lean`
   や curl を起動すると、manager が追跡できる handle も残りません。

   - **A3. 全processをleanman-idで追跡する。** `leanman` が起動する process tree は
     同じleanman-idを環境変数に持ちます。`leanman ps` はサンドボックス内から起動した
     ジョブも一覧し、`leanman kill <leanman-id>` は一致するtreeだけを止めます。

4. **Q4. 別project用のkiminaでも検査が成功し得る。** kiminaは1 instance = 1 project
   なので、手動でendpointを選ぶと、別projectの環境に対して自信を持って間違った答え
   が返る可能性があります。

   - **A4. 選択したprojectとkiminaを自動で照合する。** `leanman check` は `-C`、
     `LEANMAN_PROJECT`、proof file、現在位置、共有既定値の順にprojectを解決し、その
     projectを提供するkiminaだけを `auto` の候補にします。一致しなければdirect
     `lean`へ切り替えます（照合を省く強制指定 `LEANMAN_KIMINA_URL` は除く）。また
     `setup` は、既存の共有既定値を `--set-default` なしで別projectへ変更することを
     拒否します。

5. **Q5. project ごとに Mathlib を丸ごと持ち、共有すると壊されやすい。** Mathlib
   を使う project は `.lake/packages` に 7〜11 GB を持ちます。あるマシンでは 24
   project が 22 コピー、計 131 GiB を持っていました。1 つにリンクすれば容量は
   減りますが、どれか 1 つの project で素の `lake clean`（ワークスペース内の全
   パッケージの build ディレクトリを空にする）や `lake update` を実行すると、
   他の全 project が使っているものが壊れます。

   - **A5. 共有物は読み取り専用のストアに置き、正規の手段を用意する。**
     `leanman share` は Mathlib とその manifest が固定するパッケージを
     `~/lean-shared/<toolchain>/<package>-<rev12>`（`chmod -R a-w`）へ移し、同じ
     revision の project をすべてそこへリンクします。守っているのは読み取り専用
     という権限です。素の `lake clean`、リンク越しの `rm -rf`、`lake update` は
     `permission denied` で失敗して何も消せず、`lake build` と `leanman check` は
     そこに何も書きません。コピーの同一性は Lake の内容ハッシュで判定し、ビルドの
     由来が違うもの（手元で再ビルドした Mathlib と `lake exe cache get` のもの）は
     別の版（variant）として格納するので、共有によって project が out-of-date に
     なることはありません。`leanman clean` はその project 自身の build だけを
     消し、Mathlib と共有パッケージは拒否します。Mathlib を更新するときは
     `leanman unshare` で書き込み可能なコピーに戻します。`leanman build` と
     `setup` は成功後に自動で share し、`check` は自前のコピーがあれば注意を
     出します（`LEANMAN_AUTO_SHARE=0` で両方とも止まります）。新しい git
     worktree では最初の build の前に `leanman share` を実行すれば、何も
     ダウンロードせずにストアへリンクされます。

6. **Q6. 複数の worktree の build が重なると、マシンごと止まる。** worktree は
   それぞれ別の project なのでロックも別です。Lake 4.30 には `-j` がなく、準備の
   できた module ごとに lean を起動し、`native_decide` を含む module は 1 本で数 GB
   に達します。2026-11-29 には 3 つの build が同時に走り、31 GB の WSL マシンで RAM
   27.5 GB と swap 6.7 GB を使いました。全体が 10〜20 倍遅くなったまま 2 時間続き、
   最後に VM が止まりました。

   - **A6. メモリの予算と、build の数・並列数の上限を leanman が持つ。** 直接実行
     する check、build、setup、`leanman exec` はすべて専用の cgroup scope で動き、
     その親の slice には `LEANMAN_TOTAL_MEMORY`（既定は RAM の 70%）の上限と swap
     禁止を設定します。leanman のジョブが上限に達すると、カーネルはマシンではなく
     ジョブの process を 1 つ止めます。build はさらに、マシン全体で
     `LEANMAN_BUILD_SLOTS`（既定 2）個の枠を 1 つ取り、空きメモリが
     `LEANMAN_BUILD_RESERVE`（既定 4 GB）以上になるまで待ち、同時に動かす lean を
     `-j`（既定 4）本に抑えます。Lake 4.30 に `-j` がないので、`LEAN_NUM_THREADS`
     で抑えます。cgroup が作れない場所（codex のサンドボックス）では watchdog が同じ
     上限を守り、メモリ圧力が続くと最大の build を止めます。メモリを理由に止めた
     ジョブは終了コード 137 で、どの上限に達したかを表示します。build は、lean が
     1 本止められてから 2 秒以内に残りを止めて終わります（Lake に任せると、結果が
     決まった build が何時間も続くためです。`--keep-going` で Lake に続けさせることも
     できます）。

## バックエンドの使い分け

既定は `auto` です。通常は何も付けず、`leanman check` に選ばせます。

| backend | 1 回の検査 | network | timeout / kill で計算が止まるか | 使える条件 |
|---|---|---|---|---|
| `incr` | 約 0.7 秒 | 不要 | 止まる | Lean 4.32 以上 |
| `kimina` | 約 0.2 秒 | 必要 | **止まらない** | その project を提供する server があるとき |
| `lean` | import にかかる時間（約 1.3〜3 秒） | 不要 | 止まる | 常に |

`incr` は `lean` と同じ検査器です。import 後の状態を保存した snapshot から `lean` を
起動し、小さな検査の時間の大半を占める import を省きます。Lean 4.32 以上では `auto` は
必ず `incr` を選び、kimina は使いません。それより古い toolchain では、kimina が到達可能
で project も一致するときだけ kimina を選び、それ以外は `lean` です。

| 状況 | 指定 | 理由 |
|---|---|---|
| 通常の証明反復 | `auto` | toolchain に応じて `incr`、kimina、`lean` のどれかを選ぶ |
| 終わらない可能性がある証明 | Lean 4.32 以上は指定不要。古い toolchain は `--backend lean` | timeout / kill で server の外に計算を残さない |
| build 直後、kimina 再起動前 | Lean 4.32 以上は指定不要。古い toolchain は `--backend lean` | disk 上の新しい `.olean` を使う |
| サンドボックス内 | `auto` | `incr` か `lean` になる。どちらも network 不要 |
| 一括実行で kimina の速度を前提にする | `--backend kimina` | 到達不能なら exit 3。黙って別の backend に切り替わらない |
| experimental な機能を通さない基準経路で確かめたい | `--backend lean` | snapshot を使わない |

fan-out する worker には、ファイルの先頭行（import と、その前や間にあるコメント）を全員
同じにさせます。Lean が snapshot を再利用するのは header が 1 バイトも違わないときだけ
で、違う header には別の snapshot（Mathlib なら約 15 秒、約 313 MB）が作られます。
project ごとに保持するのは `LEANMAN_SNAP_MAX`（既定 4）個までです。

また、エージェントには原則として毎回 `-C PROJECT` を渡します。共有の既定 project に
依存しなければ、「検査は通ったが別 project の環境だった」という最も発見しにくい
取り違えを避けられます。

## 設計メモ

**なぜ環境変数がレジストリなのか。** `isbman` と同じく、各ジョブに `LEANMAN_*` を
注入し、`/proc/<pid>/environ` を走査して自分のプロセスを見つけます。デーモンも
不要、古くなる PID ファイルもなく、サンドボックス内でも動きます（`/proc` の読み
取りと `kill` は許可されているため）。

**なぜ `~/.cache` ではなく `/tmp` なのか。** codex サンドボックスが書き込みを
許すのはワークスペースと `/tmp` だけです。`~/.cache` に状態を置くと、サンドボッ
クス内の作業エージェントが全滅します。`LEANMAN_HOME` の中身はすべて再生成可能
です。

**なぜ `LEAN_PATH` をキャッシュするのか。** `lake` の起動だけで約 1.2 秒かかり、
小さな証明ファイルの実際の elaboration は約 0.09 秒です。`LEAN_PATH` をキャッシュ
して `lean` を直接呼べば、検査 1 回あたりの時間の大半が消えます。

**なぜ kimina をプロジェクトと照合するのか。** kimina の 1 インスタンスは
`LEAN_SERVER_PROJECT_DIR` 1 つだけを提供します。別プロジェクトの環境に対して検査
すると、自信のある間違った答えが返ります。そのためディレクトリが一致するときだけ
kimina を使い、それ以外は黙って遅く確実な経路を選びます。

**なぜ一部のファイルを kimina に渡さないのか。** kimina はファイルをそのまま Lean に
渡しません。先頭に連続する `import` 行だけを header として扱うので、コメントの下にある
import は「位置が不正」として拒否されます。また `import Mathlib.X` をすべて
`import Mathlib` に置き換えるので、Mathlib 全体を build していない project では header
が失敗し、その失敗は報告されません。どちらも green のファイルを error にします（起動中
の server で実測）。leanman はこの 2 つの形を見分け、該当するファイルは `lean` で検査し、
`--backend kimina` の指定時は拒否します。

**なぜメモリの上限を Lake の外に置くのか。** Lake 4.30 にはジョブ数を制限する
手段がなく、project ごとのロックは複数の worktree を覆いません。そこで lean の
本数は外から決め（`LEAN_NUM_THREADS` が Lake 自身の task pool を制限します。準備の
できた module 12 個で、指定なしは 12 本同時、4 を指定すると 4 本でした）、build
の数はマシン全体の枠で、メモリは cgroup で抑えます。cgroup はユーザー空間の
process がすべて止まっていてもカーネルが守ります。本数や build 数だけでは足りず
（build 1 つで約 21 GB に達しました）、RSS で測るのも不十分です。RSS は mmap した
olean を process ごとに数え、swap に出た分を数えません。leanman は RssAnon +
VmSwap で測ります。

**なぜ snapshot に manifest を付けるのか。** `lean --incr-load` は、
`lean --incr-header-save` が保存した状態から検査を始めます。その状態は、作成時に
読んだ `.olean` の中を指しています。Lean は、それらが同じファイルのままかどうかを
確認しません。object の位置が変わる再 build の後に古い snapshot を読ませると SIGSEGV
で落ち、もっと小さな変更なら気付かれないまま進む可能性があります。そこで leanman は、
snapshot が依存する全ファイルの size、mtime、inode を記録し、読み込みのたびに全部を
比べます。この比較は `leanman build` を締め出す共有ロックの下で行います。比較に
通らない snapshot は作り直し、snapshot 使用中に Lean がファイルの error を報告せずに
異常終了した場合は、snapshot なしでやり直します。

**なぜ kimina より incr を優先するのか。** kimina は約 0.2 秒、incr は約 0.7 秒で
返ります。しかし常駐 REPL の中の検査は timeout も kill もできず（計算が残って他の
エージェントを遅くします）、REPL は読み込んだ `.olean` を再起動まで持ち続けます。
incr は disk を読む普通の process なので、すべての制限が効き、古くなることがありま
せん。そのため snapshot が使える toolchain では `auto` は kimina を使いません。
`--backend kimina` を明示すれば従来どおり使えます。

## 実測値

Lean 4.33 + Mathlib のプロジェクトで、`import Mathlib` から始まるファイルでの計測。

| | 通常の `lean` | `incr` |
|---|---|---|
| 検査 1 回 | 3.1s | 0.7s |
| 8 並列検査の実時間 | 5.1s | 1.9s |
| 検査 process の常駐メモリ | 6.7 GB | 2.4 GB |
| snapshot の作成（header ごとに 1 回） | — | 12〜15s、313 MB |

pss-proof の Lean プロジェクト（Lean 4.30 + Mathlib）、28 コア / 31 GB での計測。

| | |
|---|---|
| `lake env lean`（lake 経由） | 1.81s |
| `lean`（`LEAN_PATH` キャッシュ済み） | 1.29s |
| kimina（常駐 REPL） | 0.07s |
| ファイルの純粋な elaboration | 0.09s |
| 8 並列検査の合計 | 1.79s |
| 並列 1 本あたりの限界メモリ | 約 330 MB |
| サンドボックス内での kimina 探査失敗 | 3ms |

## 本家 Lean との関係

Lean 4.36.0-rc2（2026 年 11 月）と比べた結果です。leanman は本家にあるものは使い、
ないものを補います。

| 本家 | 状態 | leanman での扱い |
|---|---|---|
| `lean --json`、message の種別 `hasSorry` | 4.8 / 4.15 から | verdict の判定に使う |
| `lean -E hasSorry` | sorry も error も終了コード 1。4.31 より前は 0 のまま | 3 値の verdict には使えない |
| `lean -M` | kernel の確認点でしか判定されない | 常駐メモリを監視する watchdog を持つ |
| 実時間の timeout | なし（`-T` はメモリ確保回数） | `LEANMAN_TIMEOUT` |
| `lean --incr-header-save` / `--incr-load` | 4.32、experimental、有効性の確認なし | `incr` backend。有効性の確認を追加 |
| `lake build` 同士のロック | `lake.lock` は 2023 年から無効 | 共有 / 排他ロック |
| ジョブの handle、ps、kill | なし | leanman-id |
| `lake check`、`lake comparator` | 4.35。project 全体を kernel で再検査し、公理を監査する | 補完関係。最終的な受け入れ確認に使う |
| [Lean Beam](https://github.com/leanprover/lean-beam)（4.36 から同梱） | エージェント向けの常駐言語サーバー。goal の表示、その場でのタクティク試行 | 補完関係。project 内のファイル編集に使う |

このうち 2 つは、leanman の代わりではなく併用する価値があります。`leanman check` は
公理を見ないので、独自の `axiom` を宣言したファイルも green になります。project 全体
について「証明済みか、どの公理に依存するか」に答えるのは `lake check` です。Lean Beam
は、1 つのエージェントが project 内のファイルを編集する作業に向いています。verdict は
返さず（sorry が残っていても `save_ready` は true）、ファイルが workspace 内にある必要
があり、CLI は loopback TCP を使うので、socket が禁止されたサンドボックスでは動きま
せん。

## テスト

`tests/run.sh` は、インストール済みの toolchain ごとに使い捨ての project を build し、
専用の `LEANMAN_HOME` で回帰テストを実行します。対象は verdict、テキスト出力と JSON
出力、timeout、メモリ上限、kill、および incr backend の作成、再利用、並行実行、
追い出し、古い snapshot と壊れた snapshot の扱い、さらにメモリの上限として
`-j`、build の枠、開始前の空きメモリ待ち、cgroup の予算、cgroup がない場合の
watchdog、圧力による停止、`exec` です（テスト専用の cgroup slice で実行します）。kimina の client は小さな
スタブ server に対して実行し、worker は bubblewrap（project は読み取り専用、network
なし）で再現します。toolchain 1 つにつき約 30 秒かかります。共有ストアは、Mathlib
の代わりのローカル git リポジトリで検査します。対象は share、variant、ダウンロード
前のリンク、共有コピーに対する `lake clean` と `rm -rf`、`leanman clean` の拒否、
unshare、書き込みを拒否されたときの unshare 案内です。

## isbman との関係

[`isbman`](https://github.com/koteitan/isbman) は Isabelle/HOL 向けの同じ発想の
ツールで、leanman は その id ベースの reaping をそのまま借りています。違いは Lean
由来です。heap の隔離が不要（検査は project に何も書かないので隔離する store が
無く、`gc` サブコマンドも要らない）で、バックエンドが 1 つではない（常駐 REPL が
存在して届くことがあり、新しい toolchain では snapshot から検査を始められるため）
点です。
