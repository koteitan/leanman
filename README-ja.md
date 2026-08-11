[English](README.md) | [Japanese](README-ja.md)

# leanman

複数エージェントで Lean 4 の証明を並列に検査するための管理コマンドです。1 つの
コマンドで Lean ファイルを検査し、サンドボックス内でも通るバックエンドを自動で
選び、各ジョブに kill 用の短いハンドルを与えます。

スキル本体は [SKILL.md](SKILL.md)、ツールは [scripts/leanman](scripts/leanman)
です。このファイルは人間向けに、何をするもので、なぜこの形なのかを説明します。

## 解こうとしている問題

複数エージェントが同時に Lean の証明を進めると、性質の違う 4 つの壁に当たります。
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
     どちらでも同じ意味の終了コードと明示的なverdictを返すことです。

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

## バックエンドの使い分け

既定は `auto` です。通常は何も付けず、`leanman check` に到達可能性と project の一致を
判定させます。短い断片や、収束すると分かっている証明の反復では、約 0.2 秒で返る
kimina の速さが効きます。

| 状況 | 指定 | 理由 |
|---|---|---|
| 通常の証明反復 | `auto` | kimina が到達可能で project も一致するときだけ選び、それ以外は `lean` に落とす |
| 終わらない可能性がある証明 | `--backend lean` | timeout / kill で server の外に計算を残さない |
| build 直後、kimina 再起動前 | `--backend lean` | disk 上の新しい `.olean` を使う |
| サンドボックス内 | `auto` または `--backend lean` | `auto` でも `lean` に落ちる。backend を固定したければ明示する |
| 一括実行で kimina の速度を前提にする | `--backend kimina` | 到達不能なら exit 3。黙って遅い `lean` に切り替わらない |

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

## 実測値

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

## isbman との関係

[`isbman`](https://github.com/koteitan/isbman) は Isabelle/HOL 向けの同じ発想の
ツールで、leanman は その id ベースの reaping をそのまま借りています。違いは Lean
由来です。heap の隔離が不要（検査は何も書かないので隔離する store が無く、`gc`
サブコマンドも要らない）で、バックエンドが 1 つではなく 2 つある（常駐 REPL が
存在し、届くことがあるため）点です。
