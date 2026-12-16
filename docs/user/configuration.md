# 設定

設定ファイルは `~/.config/zrush/config.toml`(`$XDG_CONFIG_HOME` があればそちらを優先)。
ファイルがなくても全既定値で動作する。変更はプロンプト表示ごとに自動反映される
(リロード操作は不要)。不正な値があっても止まらず、その項目だけ既定値に
フォールバックして警告を表示する。

厳密な仕様(型・制約・検証規則)は `../internal/contracts/config-schema.md` を参照。

`delay-ms` は再利用できる候補がない通知に適用する。
同じ収集文字列と作業ディレクトリの候補を再利用できる間は、待たずに一覧を更新する。
最初の収集が未完了の場合や、`/`・`=` などで収集文字列が変わる場合は待ちが発生する。
行編集中に追加されたファイルなどは、候補を再収集するまで一覧に反映されない。

## 設定例

```toml
[display]
max-lines = 10        # 一覧の最大行数(通常補完の位置表示を含む。1 行では候補のみ)
delay-ms  = 30        # 候補を再利用できない通知の静穏期間(ms)
min-input = 0         # 一覧を出し始める現在語の最小文字数

[display.highlight]   # zsh の highlight 指定文字列。"" で装飾なし
selected = "standout" # 選択中セル
match    = "underline"# マッチ箇所
heading  = "bold"     # グループ見出し
history-number = "faint" # 履歴イベント番号

[matching]
mode = "typo"         # "prefix" / "substring" / "typo"(後ほど広く拾う)
smart-case = true     # クエリが全小文字なら大小無視
hide-leading-underscore = true # 名前の先頭に _ を打つまで _ 始まりの非ファイル候補を隠す

[insert]
tab = "menu"          # 下記「Tab の挙動」参照
trailing-space = true # 確定時に末尾スペースを付与

[history]
limit = 5000          # 履歴メニューが遡る履歴の最大件数(1〜20000)

[syntax]
enabled = true        # 入力行のシンタックスハイライト

[syntax.highlight]    # zsh の highlight 指定文字列。"" で装飾なし
command      = "fg=green"           # 実在する外部コマンド
reserved     = "fg=yellow"          # 予約語(if / for / [[ など)
alias        = "fg=green"           # エイリアス
function     = "fg=green"           # 関数
builtin      = "fg=green"           # ビルトイン
precommand   = "fg=green,underline" # command / exec / nohup / sudo
unknown      = "fg=red,bold"        # 見つからないコマンド
assignment   = ""                   # VAR=value
option       = ""                   # -a / --all
redirect     = ""                   # > / >> / < など
operator     = ""                   # ; / && / || / | など
comment      = "fg=black,bold"      # # から行末(interactive_comments 有効時)
single-quote = "fg=yellow"          # '...'
double-quote = "fg=yellow"          # "..."
dollar-quote = "fg=cyan"            # $'...'
escape       = "fg=cyan"            # \ とその次の 1 文字（通常の '...' 内を除く）
substitution = ""                   # $(...) / ${...}
path         = "underline"          # 実在するパス

[keybind]
select-next  = ["down", "ctrl-n"]
select-prev  = ["up", "ctrl-p"]
select-left  = ["left", "ctrl-b"]
select-right = ["right", "ctrl-f"]
confirm      = ["enter"]
dismiss      = ["ctrl-g"]
```

上の値はすべて既定値なので、変えたい項目だけ書けばよい。

## 履歴メニューの件数(`[history].limit`)

↑ で開く履歴メニューは、新しい方から `limit` 件までの履歴を対象に絞り込む
(同じコマンドは最新の 1 件だけが残るため、出る候補は `limit` 件より少なくなる)。
絞り込みは常駐ワーカーが持っている履歴に対して行うので、大きくするほど押してから出るまでの時間が延びる。

ワーカーが履歴をまとめて受け取るのは、そのワーカーで最初に履歴メニューを開いたときと、
他のシェルとの履歴共有などで食い違いを見つけたときだけで、以降のコマンドは 1 件ずつ渡す。
ワーカーが再起動した場合や zrush を re-source した場合は、次の履歴メニューでまとめて渡し直す。
まとめて渡すときの総バイト数には固定の上限(256 KiB)がある。
上限に達した場合は新しい方から入るところまでが対象になり、それより古い履歴は `limit` を上げても出てこない。
1 行が極端に長い履歴や、同じコマンドの繰り返しが多い履歴ほど、この上限に早く届く。
通常の履歴なら既定の 5000 件ぶんは上限に届かず、そのまま全件が対象になる。

## 入力行のシンタックスハイライト(`[syntax]`)

入力中のコマンドラインを、コマンド・予約語・クォート・パスなどの種別で色分けする。
既定で有効で、1 文字目から色が付く。実在しないコマンドは `unknown`(既定で赤太字)になるため、
Enter を押す前に打ち間違いに気づける。

色は `[syntax.highlight]` に zsh の highlight 指定文字列(`fg=green`、`underline`、
`fg=red,bold` など)をそのまま書く。`""` にした種別は装飾なしになる。
通常の引数は色分けの対象外で、常に装飾なし。

```toml
[syntax.highlight]
unknown = "fg=magenta"  # 見つからないコマンドの色を変える
path    = ""            # パスの下線をやめる
```

種別が重なった範囲(たとえば実在するパスをクォートで囲んだ語)は、後から決まる方が勝つ。
順番は「コマンドなどの意味 → クォートやエスケープ → パス」なので、上の例では `path` の装飾になる。

機能ごと止めたい場合は `[syntax] enabled = false`。
このとき zrush は解析そのものを行わない(全種別を `""` にした場合は解析は走り、色が付かないだけ)。

外部のシンタックスハイライトプラグインとの併用はサポートしない。
同じ場所を二重に装飾することになるため、どちらか一方だけを使うこと。

## Tab の挙動(`[insert].tab`)

- `"menu"`(既定): 選択メニューに入る。
- `"insert"`: 先頭候補を確定挿入する。
- `"common-prefix"`: 候補の共通接頭辞を挿入し、伸びなければ先頭候補を確定挿入する。

## キーバインドの注意

- 配列は既定リストの**置き換え**(マージではない)。`[]` でそのアクションを無効化できる。
- 記法は小文字で `ctrl-` / `alt-` を前置(`ctrl-n`、`alt-j` など)。
  特殊キーは `up` / `down` / `left` / `right` / `enter` / `space` / `escape` /
  `shift-tab` / `home` / `end` / `pgup` / `pgdn` / `delete`。
- Tab(`tab` / `ctrl-i`)はアクションに割り当てられない(Tab の挙動は `[insert].tab` で決める)。
- 選択キーが既定キーと重なっていても、キーを奪うのは基本的に**候補を選択している間だけ**。
  非選択時の ↓ / ctrl-n / ctrl-b / ctrl-f・← → は通常の動きのまま。
  例外は 3 つ: `select-prev`(既定 ↑ / ctrl-p)は選択していなければ履歴メニューを開き、
  一覧表示中の `select-next`(既定 ↓ / ctrl-n)は選択を開始し
  (複数行バッファの行移動・履歴の戻りはそれより優先)、
  一覧表示中の `dismiss`(既定 ctrl-g)は選択していなくても一覧を閉じる。
- ctrl-p を素の履歴移動(`up-line-or-history` など)のまま使いたい場合は、
  `select-prev` から外して ↑ だけを割り当てる。配列は置き換えなのでこの 1 行で足りる。

  ```toml
  [keybind]
  select-prev = ["up"]
  ```
