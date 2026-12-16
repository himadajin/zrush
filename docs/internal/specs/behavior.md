# behavior: zrush Behavior Specification

zrush の挙動の規範。
コンポーネント境界の詳細は `../contracts/cli-protocol.md`(zsh ↔ Rust CLI)と
`../contracts/config-schema.md`(config.toml)が持ち、この文書はそれ以外の
観測可能な挙動を定義する。設定キー名は config-schema.md の表記に従う。

責務境界: Rust(`zrush` バイナリ)がマッチング・ランキング・レコード解析・
バッファの字句分類・コマンド解決・名前空間 snapshot の保持・グループ分割・グリッドレイアウト・
ハイライト計算・ナビゲーション表構築・挿入テキスト構築・config 解釈を担う。
zsh は zle 統合・compsys 呼び出しによる捕獲・zsh 名前空間 snapshot の採取と供給・プランと
バッファ装飾の適用(POSTDISPLAY/region_highlight への描画、BUFFER 編集、bindkey)を担う。
「zsh の意味論は zsh が計算し、データとして渡す」
(`${(Q)}` 復元・`${(q)}` クォート・`~` 展開・terminfo 解決は zsh 側)。
詳細な入出力仕様は `../contracts/cli-protocol.md`。
バッファ字句分類の意味論は `syntax.md`。

対象環境: zsh 5.8 以上(macOS / Linux)。
`KEYS_QUEUED_COUNT` は 5.9 追加のため、5.8 では入力圧の見送り(後述)が縮退する。

## Principles (Fixed in Code; Not Configurable)

- **勝手に何かをしない**: 明示操作なしに入力内容を書き換えない。
  `~` は入力中も確定時も展開しない。
  補完候補の確定はカーソル以降のテキスト(RBUFFER)に触らない。
  履歴候補の確定は行全体の置き換えを求める明示操作であり、RBUFFER も含めて置き換える
  (規範は `../contracts/cli-protocol.md`「Plan Application (zsh-Side Normative)」節)。
- **入力は決してブロックしない**: 候補収集もバッファ装飾も非同期で行う。
  収集が遅い場合も「一覧が遅れて出る」だけで、打鍵は常に即応する。
  この原則に対する同期的な例外は次の 3 つだけである:
  ユーザーが明示した履歴メニュー(後述)、
  process の重複・frame 途中の EOF・fd の取り違えを防ぐための worker lifecycle 停止、
  そして行の確定時にバッファ装飾を 1 回だけ確定させる line-finish settle(「Buffer Syntax Highlighting」節)。
  履歴メニューで worker が走査する履歴エントリ数は `[history].limit` 件までに、
  index を作り直すときに zsh が合成する payload は固定のバイト上限までに限り、worker 交換には
  固定の絶対 100ms deadline を置く。lifecycle 停止も後述の 1 本の絶対 100ms deadline 内だけ
  同期待機を許し、正常 shutdown から異常 abort へ移っても更新しない。超過後は入力へ戻して
  readiness-driven cleanup を続けるため、入力を無期限に止めない。
  line-finish settle も同じ 100ms の絶対 deadline を 1 本だけ持ち、超過時はベストエフォートで先へ進む。
  これらの待機時間は残り時間をセンチ秒単位で切り捨てる。残りが 10ms 未満なら追加待機せず、
  その用途の期限切れとして扱うため、100ms は上限であり 10ms 未満早く打ち切ることがある。
  残り時間を使い切るための busy loop は行わない。履歴メニューと line-finish settle は待機直後にも
  絶対 deadline を確認し、超過していたら応答を処理せず、それぞれの期限切れ処置へ進む。
- **確定は挿入のみ**: コマンドは実行しない(実行はもう一度 Enter)。
- zrush は compinit を実行しない。compsys 未初期化を検知したら警告のみ表示する。

## Worker Lifecycle

- zsh script の source generation ごとに、mode 0700 の private runtime directory を 1 個同期的に作り、
  その中に mode 0600 の request / response / abort-control FIFO を 1 個ずつ持つ。
  request は worker stdin、response は worker stdout、abort-control は watchdog の入力に使う。
  runtime directory と FIFO の path はその generation だけが所有し、設定項目にはしない。
  runtime の作成は source 時だけに行い、遅延 worker 起動は既存の path を開くだけで同期的な directory/FIFO 作成を
  行わない。通常の worker session 交換では taint されていない同じ directory を再利用し、re-source の handoff
  完了時または shell exit 時に所有する正確な path だけを unlink して directory を破棄する。
- runtime directory/FIFO の作成、worker spawn 前の各 endpoint fd 取得、cloexec の設定、active state の公開は
  transaction として行う。spawn 前の失敗は local な fd/path を rollback し、部分的な session を公開しない。
  未設定/割り当て失敗の fd を 0 と解釈せず、fd 0 / 1 / 2 を internal state へ格納したり stdin を監視したり、
  worker 起動/交換を部分的に active にしたりしない。source 時の同期 setup に失敗した generation は
  hook/keybind/worker transport を有効化しない。
- worker を spawn した後の parent endpoint allocation・cloexec・active-state 公開の失敗は、spawn 前の rollback には
  戻せない。local response/request/control fd を rollback 専用 state として公開して stopping gate を立て、control
  byte/EOF と request close で fail-closed abort を開始する。worker が ownership を持つ response stream の read fd は
  completion oracle として保持して raw drain し、response EOF と存在する writer gate の解決までは新しい worker を
  許可しないため、部分公開や worker overlap を起こさない。
- spawn 後の response watcher 登録に失敗した runtime は taint し、所有する 3 つの FIFO 名を直ちに unlink して
  既に開いた inode へ old worker/parent を閉じ込める。runtime directory/path の ownership ledger は source cleanup
  まで保持し、response EOF まで上記の rollback quarantine を続ける。readiness cleanup を保証できない場合は
  fail-closed のまま direct な明示 cleanup または shell exit に委ねてよい。EOF finalization 後も taint は残り、
  同じ source generation で worker を交換しない。
- worker は namespace 同期以外の最初の実メッセージ(要求または入力通知)が必要になったときに遅延起動し、
  対話シェルごとに高々 1 個とする。namespace の初回供給や `precmd` 更新だけを理由に起動しない。
  stdin/stdout は request/response FIFO に接続し、abort-control FIFO の read fd を
  `zrush worker --control-fd N` で渡す(詳細は `../contracts/cli-protocol.md`)。
  worker と短命な writer child は対話シェルの job table に登録せず、zsh は両者の numeric PID を
  lifecycle state に記録せず、signal / `wait` / exit status で終了を判定しない。supervisor process も設けない。
- worker は通常の request 処理より先に watchdog thread を起動する。zsh は正常 session 中、
  abort-control FIFO の write fd を open のまま保持する。watchdog は control byte を 1 個でも受けた場合、
  control EOF、または retry 不能な read error の場合に process 全体を `_exit(1)` させる。
  正常な frame 境界の request EOF だけは worker の通常 exit 0 を生じさせる。
  worker は response FIFO に接続した fd 1 を自身の lifetime 全体で所有し、起動時に cloexec を付けて
  descendant へ継承させない。したがって raw drain 後の response EOF だけを worker completion の oracle とし、
  control channel や request FIFO の EOF、job/exit status から完了を推測しない。
- request/response・入力通知・worker event の nested-netstring と `hello` / `ready` は
  `../contracts/cli-protocol.md` が定める。通常の補完経路は cold start・握手・event を同期的に待たず、
  response fd の `zle -F` callback で進める。同期的に応答を待てるのは履歴メニューと
  line-finish settle(「Buffer Syntax Highlighting」節)だけで、worker の起動まで同期的に待つのは
  履歴メニューだけである。
  履歴メニューの 1 本の絶対 100ms deadline に起動・握手・bootstrap の namespace request とその応答・先行 request・
  `history-snapshot` と `plan` の連送(index が同期済みなら `plan` だけ)・
  `plan` の終端応答をすべて含める。
- worker stdin への送信単位は完成済み frame 1 個で、outbound queue に send offset を持たない。
  対話シェル自身は request FIFO へ blocking write しない。session 開始時に、他の transport fd と同じ
  lifecycle で cloexec + nonblock 付きの request write fd をもう 1 本開く。writer child へ委譲中でないとき、
  queue 先頭の frame だけは、その nonblock fd への 1 回の `syswrite` で直接書いてよい。
  pipe/FIFO への PIPE_BUF 以下の write は all-or-nothing なので、成功した非 blocking write はそれ自体が
  full-frame delivery であり、ack を介さずその場で決着する(ack watcher も callback 往復も要らない)。
  したがって直接書けるのは frame の byte 長が request FIFO の PIPE_BUF 以下のときだけで、frame の kind では
  決めない。EAGAIN、および PIPE_BUF を超える frame は writer child へ委譲する。
  nonblock の open ができない zsh では、その session は直接 write の経路を持たず、
  すべての frame を writer child へ委譲する。
  委譲は cloexec 付きの blocking request write fd を fork した短命な writer child に渡す。fork した child は
  委譲された request write fd と通知以外の transport fd copy を直ちに閉じ、control/response EOF も
  nonblock request write fd も保持しない。writer は 1 回の `syswrite` で frame 全体を書き、
  直後に自身の request fd を閉じてから通知 pipe へ ack byte 1 個を書く。
  ack は full-frame delivery を証明し、その時点で writer の
  通知 watcher/fd、transport ownership、sole writer slot を解放するため、通常送信では writer process の
  通知 EOF を待たず次 frame を渡してよい。ack 前の通知 EOF は write failure であり、通常 session を失敗にする。
  停止中の unacked writer は ack または通知 EOF のどちらかを観測するまで replacement gate として残るが、
  numeric PID や writer process の消滅確認は必要としない。
- writer を spawn した後に notification fd の取得、watcher 登録、または slot 公開が失敗した場合は、frame が
  request FIFO へ部分的に届いた可能性を否定できないため、その 3-FIFO runtime generation 全体を taint する。
  所有する 3 つの FIFO 名を直ちに unlink して open 済み inode へ old writer/worker を閉じ込め、worker を異常 abort
  する。取得済みの notification fd があれば ack/EOF まで gate として保持し、response EOF まで raw drain する。
  runtime directory/path の ledger は source cleanup まで保持するが、taint された FIFO inode/runtime は replacement に
  再利用しない。cleanup 後も同じ source generation では worker を再開せず、新しい source generation の同期 runtime
  setup が成功した後だけ transport を再び有効化する。notification watcher 登録に失敗した場合は direct な明示
  cleanup まで fail-closed でよい。
- 要求の frame は coalesce・置換・除去せず request_id 順に直列送信する。cold path は worker session の
  bootstrap を先に行い、その中で namespace request の `request_id` を採番してから、起動契機となった要求の
  `request_id` を採番する。したがって wire 上の要求順と `request_id` 順は一致する。送信時に stale でも worker の
  終端応答まで読み、UI 適用だけを捨てる。backpressure を受けるのは writer の `syswrite` だけで、
  ZLE callback は ack を同期的に待たず busy loop もしない。
- queue 内で置換・除去してよいのは、まだ writer child へ委譲していない `input` / `flush` frame だけである。
  通知を取り消すとき(現在の `input_generation` の無効化)、および新しい通知で置き換えるときに、
  古い generation の未委譲 frame を取り除いてよい
  (worker 側でも静穏期間が同じ coalescing を行うため、これは送信量の削減であって正しさの条件ではない)。
  委譲済みの frame は他と同じく ack か session abort で決着する。
- response / writer-ack / drain の callback 登録ごとに同じ shell session 内で単調増加する compact generation を
  割り当て、callback は fd と generation が現在の登録に一致するときだけ state を変更する。response と ack の
  watcher は停止開始時にも登録を保ち、callback 自身が stopping gate を見て通常の parse/send ではなく raw drain /
  stop-progress へ分岐する。停止専用の別 callback kind へ登録し直さない。finalization・rollback は watcher より先に
  registration generation を無効化するため、snapshot 済み callback や numeric fd 再利用後の stale callback は
  何もしない。fd/watcher/generation/active state の公開と rollback も transaction とする。
- transport の停止には、健全な session を手放す **正常 shutdown** と、session を信用できない
  **異常 abort** がある。どちらも最初に stopping gate を立て、normal callback と新しい enqueue/send/start を止め、
  unhanded frame と session の未完了 request をすべて破棄し、現在の `input_generation` を無効化し、
  一覧を消して replay しない。
  zrush の disable policy は stop mode と別に決める。
- 静穏判定(デバウンス)と入力の coalescing は worker が持つ。
  zsh は **`input_generation`** を所有し、入力通知を作るバッファ変化ごとに 1 個採番する
  (`../contracts/cli-protocol.md`「Input Notifications and Worker Events」節)。
  値は shell session 内で単調増加し、再利用せず、worker の起動・交換・re-source でもリセットしない。
  枯渇は request_id / candidate_generation の枯渇と同じ disable reason になる。
- zsh は「いま有効な `input_generation`」を高々 1 個持つ。
  worker の event はこれと一致するときだけ適用し、一致しないものは捨てる。
  無効化点は次のとおりで、いずれも取り消しメッセージを worker へ送らない
  (worker は静穏期間の満了で event を送るが、zsh がそれを捨てるだけで足りる):
  バッファ変化、空バッファ / `min-input` による抑止
  (`[syntax].enabled = true` の `min-input` 抑止だけは、新しい generation を採番して
  **装飾専用の通知**を送る。「Candidate Collection」節)、入力圧による見送り、
  履歴メニューを開く操作、dismiss、確定(挿入)、行の確定と初期化
  (行の確定では line-finish settle の完了後に無効化する。「Buffer Syntax Highlighting」節)、
  worker の正常 shutdown・異常 abort・session failure・worker の交換・re-source。
- worker の current input と静穏期間は worker session に属し、session とともに失われる。
  zsh は失われた入力通知を replay せず、`capture-required` に答えるはずだった捕獲も作り直さない。
  次のバッファ変化が新しい `input_generation` を作るまで、その入力の一覧は更新されない。
- 解析済みの候補は worker がスロット(`live` / `cache`)ごとに candidate generation 単位で保持する
  (`../contracts/cli-protocol.md`「Requests and Responses」節)。
  zsh は再利用可能な鍵と generation を **candidate store latch** として持つ。
  `cache` は空語のプロンプトを跨ぐ保持、`live` はそれ以外の行編集中の保持に使う。
  有効範囲と検証は「Candidate Reuse」節が定める。
  candidate store は worker session に属するため、latch は worker の起動・正常 shutdown・異常 abort・
  session failure・worker の交換・re-source のたび、および latch の generation を名乗った入力通知が
  `capture-required` を受けたときに無効化する
  (worker がその generation を保持していないことの通知であり、error ではない)。
  装飾専用の通知は latch の generation を名乗らないため、その `capture-required` は無効化点ではない
  (「Candidate Collection」「Candidate Reuse」節)。
  latch を無効化した generation を payload の再送で復元することはせず、
  `error` / `superseded` で終端した `store` も replay しない。
  新しい generation を作るのは新しい収集だけである。
- worker はスロットとは別に、履歴候補の **history index** を 1 個保持する
  (`../contracts/cli-protocol.md`「Requests and Responses」節)。
  index も worker session に属し、worker の終了とともに失われる。zsh はそれを再構築させず、
  次の明示的な履歴メニュー操作が `history-snapshot` で作り直すまで未初期化のままにする。
  index の内容を zsh 側に複製して保持することもしない。
- zsh は「現 worker session の index がどの generation を保持しているか」を
  **history index latch** として持つ。latch が有効であることが履歴一覧を query だけで開ける条件であり、
  無効な間の履歴メニュー操作は `history-snapshot` から始める(「History Menu」節)。
  latch の無効化点は candidate store latch と同一の集合(worker の起動・正常 shutdown・異常 abort・
  session failure・worker の交換・re-source)に加えて、
  `history-snapshot` / `history-append` / 履歴の `plan` が `unknown-generation` を受けたときである。
  失敗した history 要求も replay しない。
- history index への書き込みは楽観的に latch へ反映する
  (`history-append` は終端応答を待たずに latch を進める)。
  frame が実際には届かなかった場合、次の query が `unknown-generation` を受けて latch が無効化されるため、
  同期の喪失は必ず顕在化する(古い index を黙って参照し続けることはない)。
- 正常 shutdown は unhanded frame を破棄し、unacked writer があれば full-frame ack を待つ。
  ack を受けると writer が既に自身の request fd を閉じているため、対話シェルの request write fd を閉じて
  frame 境界の EOF を作る。その後も abort-control write fd は閉じず、response FIFO を bytes のまま EOF まで
  raw drain する。drain 中の `ready` / `ok` / `error` と worker event は parse も UI 適用もしない。
  response EOF と、writer slot が ack または通知 EOF で解決して通知 watcher/fd も解放済みであることの
  両方で停止完了とする。
- 異常 abort は abort-control FIFO へ byte 1 個(値は任意)の送信を 1 回だけ試み、その write fd と
  対話シェルの request write fd を閉じる。byte を送れなくても control EOF が watchdog を停止させる。
  response FIFO は正常 shutdown と同じく raw drain し、response EOF を worker completion とする。
  unacked writer は ack または通知 EOF まで replacement gate に残す。abort は request を replay せず、
  response を通常応答として parse/apply しない。
- 1 回の lifecycle stop が入力を同期的に止めてよいのは、開始時に定めた **1 本の絶対 100ms deadline** 内だけである。
  正常 shutdown 中の ack failure や session failure は同じ deadline のまま abort へ遷移し、
  deadline を更新しない。deadline までに停止 predicates が揃わなければ control byte/EOF による abort を確実に開始して
  入力へ制御を戻し、runtime directory・endpoint・stopping gate を quarantine として保持する。
  以後は generation 検証付きの既存 ack/response callback が stopping branch で readiness-driven に writer gate の解決と
  raw response drain を続け、新しい deadline や同期 loop を開始しない。response EOF と writer gate 解決後にだけ
  finalization が fd/session state を解放し、代替 worker を許可する。
- 外側/nested framing の破損、通常処理中の response EOF/read error、ack なしの writer 通知 EOF、
  予期しない終了、要求と対応しない応答、仕様を満たさない `ok`、仕様を満たさない worker event
  (未知の kind、フィールド数違い、非 canonical な `input_generation`、現在の generation に一致する
  `plan-ready` の壊れたプラン、現在の generation に一致する `syntax-highlight` の壊れた body)、
  履歴交換の deadline 超過は
  **worker session failure** であり、異常 abort を開始する。
  line-finish settle の deadline 超過はこれに含まない(「Buffer Syntax Highlighting」節)。その session の未完了 request は
  queue/送信中/送信済みを区別せず破棄して replay しない。
  現在の `input_generation` も無効化し、入力通知を replay しない。
- 連続 worker session failure 回数は、namespace request を除く正常に形成された終端 `ok` / `error` または
  正常に形成された worker event を受けたときだけ 0 に戻す。
  自動的な namespace bootstrap/update の終端応答は user operation の成功ではないため、`ok` / `error` の
  どちらでも failure counter と warning latch を戻さない。
  握手成功だけでは戻さない。1 回目の失敗を finalization した後は worker 不在のままとし、次の実メッセージで
  代替 worker を 1 個だけ遅延起動する。終端応答も event も無いままの 2 回目でその shell の zrush を無効化し、
  無限 respawn や one-shot fallback は行わない。ただし taint された runtime generation はこの通常の 1 回交換の
  対象外であり、cleanup 後も fresh re-source まで代替 worker を起動しない。
- 2 回目の session failure による circuit breaker は `session-failure` の disable reason を持つ。
  worker が健全に finalization された後、ユーザーが明示的に re-source した場合だけ、この reason と
  failure counter を 0 に戻して新しい worker 起動を許可する。
  request_id、candidate generation、input generation、callback generation、warning latch は戻さず、
  未完了 request の replay もしない。自動 build-stamp re-source はこの解除を行わない。
  invalid handshake、request_id / candidate_generation / input_generation の枯渇、runtime setup failure など
  別の disable reason はこの操作で解除しない。
- 正しい形の `incompatible`、stamp の異なる `ready`、source/config の build-stamp 不一致は stale build として
  失敗回数を介さず `$ZRUSH_BIN init zsh` の自動 re-source を 1 回だけ試みる。成功時は警告せず診断ログだけを残し、
  検出時点の未完了 request はすべて破棄して replay しない。re-source の失敗または re-source 中の再不一致だけが
  警告 1 回と無効化へ落ちる。正しい形の `incompatible` は worker session failure に数えず、連続失敗回数も進めない。
  worker は `incompatible` の後も request stream を読み捨てるため、hello の後ろに queue されていた frame は
  通常どおり書き込まれて破棄され、stale worker は re-source の正常 shutdown で停止する。
  旧 generation に worker がいた場合は replacement worker を直ちに起動して握手を検証し、
  worker が未起動なら lazy 状態を保つ。認識済み `incompatible` や local request_id 枯渇のように
  transport が健全なら正常 shutdown、壊れた handshake/session なら異常 abort を使う。
  stopping/quarantine 中の re-source・config reload・build-stamp 照合は fail fast し、新しい deadline や stop を
  自動開始せず、既存 generation の functions/hooks/runtime directory/endpoints/stopping gate を保持する。
- 同じ shell で re-source するときは、旧 generation の hook/keybind を外す前に正常 shutdown を開始する。
  同じ invocation の deadline 内に predicates が揃った場合だけ旧 fd/path/hook を finalization し、
  private runtime directory を破棄してから新 generation の同期 setup と hook/keybind 導入へ進む。
  deadline 超過時は re-source 自体を失敗させ、非同期 cleanup は旧 worker session の finalization だけを行う。
  新 generation の導入は cleanup 完了後の次の re-source invocation に任せる。
  旧 generation が quarantine 中の re-source は fail fast し、新旧 transport を重複させない。
  request_id と callback generation の単調性・警告済み状態は巻き戻さない。session-failure の disable reason と
  連続失敗回数だけは、旧 generation の停止が完了した後の明示的 re-source で新しい recovery epoch として
  巻き戻せる。自動 re-source、quarantine 中の re-source、その他の disable reason は巻き戻さない。
- `zshexit` も同じ停止を開始し、同期待ちは 100ms を超えない。deadline で未完了でも shell exit を妨げず、
  control/request/response を含む所有 fd を閉じ、所有する正確な FIFO path と runtime directory を unlink する。
  control EOF により worker watchdog は abort し、この経路も numeric PID・`wait`・exit status を使わない。
- worker 障害の user notice は同じ shell session で高々 1 回表示し、ZLE の status line を使う。
  最初の失敗では次の要求で 1 回だけ retry することを示し、circuit breaker が開いた後は
  `source <(zrush init zsh)` による recovery 方法を disable 中の status line に表示し続ける。
  `ZRUSH_LOG` が設定されていれば notice 抑止後も診断を追記する。worker stderr は端末へ流さない。
- worker の起動・正常 shutdown・異常 abort・交換・quarantine・re-source・disable・exit の全経路で、
  internal fd 操作は対話シェル自身の fd 0 / 1 / 2 の open/closed 状態と接続先を変えない。
  internal close error の抑止を shell stderr へ恒久適用しない。

## Namespace Snapshot Synchronization

worker が buffer syntax を分類するときに使う zsh 名前空間は、完全な snapshot として zsh から供給する。
wire の byte-exact な形と receiver の置換規則は
`../contracts/cli-protocol.md`「Requests and Responses」節が定める。

- snapshot は regular alias、`_zrush` 接頭辞を持たない function、enabled builtin、reserved word の名前集合と、
  raw `$PATH` だけからなる。`$commands`、PATH directory の mtime、`PWD`、`cwd`、
  `interactive_comments` は含めない。PATH directory の解決と cache は Rust の path resolver が担い、
  namespace session state には混ぜない。
- zsh は source 時の初期化と各 `precmd` で最新の snapshot payload を採取する。
  名前集合は `LC_ALL=C` の byte 順で整列し重複を除く。
  canonical payload 全体の byte 列をそのまま content identity とし、同一 payload は同一内容、
  1 byte でも異なる payload は異なる内容として扱う。したがって alias や function の個数が同じまま
  名前だけが置き換わった場合も、次の `precmd` で変化として検知する。
- worker が不在なら `precmd` は更新要求を作らず、起動せず、後のための frame も queue しない。
  active session では、採取した identity がその session へ最後に queue した identity と異なる場合だけ
  `namespace-snapshot` 要求を queue する。最新要求の終端応答を待つ間も同じ identity を重複送信しない。
- namespace の初回供給は shell 起動時ではなく worker session ごとに行う。
  新 session を起動するときは、その時点の最新 payload から要求を作り、
  `hello` → `namespace-snapshot` → 起動契機となった入力通知または要求、の順で queue する。
  namespace の終端応答は待たずに後続を pipeline してよい。worker が要求を受信順に処理するため、
  後続は snapshot の置換後に処理される。
- zsh は session ごとに、最後に queue した namespace identity と、その要求の終端状態を latch として持つ。
  最新 identity の `ok` だけがその供給を確認済みにする。最新 identity の `error` は latch を無効化し、
  次の `precmd` で同じ内容でも再試行できるようにする。より新しい更新を既に queue した後で届いた古い応答は、
  未完了要求の終端としてだけ処理し、最新 identity の latch を変更しない。
- namespace snapshot と latch は worker session に属する。worker の起動・正常 shutdown・異常 abort・
  session failure・交換・re-source では latch を無効化し、次 session へ同じ内容でも必ず再供給する。
  前 session の request や snapshot を replay または継承しない。
- namespace の `ok` / `error` は通常の終端応答として未完了要求表から取り除くが、
  worker session failure の連続回数と warning latch を戻さない。
  この例外により、bootstrap だけ成功して最初の user operation で毎回失敗する worker も、
  「Worker Lifecycle」の circuit breaker の対象になる。

## Candidate Collection

- バッファ変化の検知は `zle-line-pre-redraw`(前回の `BUFFER`/`CURSOR` との差分)。
  登録は `add-zle-hook-widget` 経由。
- バッファ変化はまず現在の `input_generation` を無効化する。
  変化が下の抑止規則を通り、かつ未処理のキー入力が無い(`KEYS_QUEUED_COUNT` と `PENDING` がいずれも 0)場合、
  新しい `input_generation` を採番して入力通知を自動で queue する。
  未処理のキー入力がある間は自動通知を見送り、次の変化で作り直す。
  その前に表示中の一覧で選択開始を求めた場合や Tab を押した場合は、その時点の入力を通知する。
  空バッファと `min-input` の抑止はこの場合にも適用する。
- 履歴メニューを最新位置から select-next で閉じる場合も、バッファ変化と同じ抑止規則で現在入力の通知を作る
  (「History Menu」節)。
- `[syntax].enabled = true` の間、`min-input` による抑止は通知そのものを止めず、
  その通知を**装飾専用の通知**にする(1 文字目から着色するため)。
  装飾専用の通知とはバッファ装飾のためだけに送る入力通知であり、一覧に一切関与しない。
  `min-input` 抑止のほか、line-finish settle が送る通知もこれである
  (「Buffer Syntax Highlighting」節)。次の 1 つの規則にまとめて従う。
  - `candidate_generation` は**常に `0`** とする。候補再利用のヒット判定は行わない。
    `min-input >= 1` で現在語が空になる入力(`ls ` のカーソル直後など)は
    空語収集キャッシュの対象と `min-input` 抑止が同時に成り立つが、この規則が唯一の答えである
    (「Candidate Reuse」節)。
  - 返る `plan-ready` / `capture-required` は捨てる。捕獲を開始せず、一覧を作らない
    (表示中の一覧があってもこの通知は触らない。消去が要るかどうかはその通知を作った操作が決める)。
  - latch の generation を名乗らないため、捨てた event は空語収集キャッシュの latch を変えない。
  - Tab の判定では「event 待ちの `input_generation`」に数えない。
    pending Tab の押下を受け取らず、`flush` の送出対象にもならない(「Tab」節)。
  `[syntax].enabled = false` のときは、`min-input` の抑止規則が通知そのものを止める。
- 空バッファの抑止は `[syntax].enabled` によらず通知そのものを止める。
  空バッファに置ける装飾範囲は存在せず、装飾ゼロという結果を zsh だけで決められるため、
  worker を起こしてまで往復する理由が無い(遅延起動の原則を保つ)。
  zsh はこの変化で自分のバッファ装飾エントリを取り除く(「Buffer Syntax Highlighting」節)。
- 自動通知を見送った場合、次の入力通知まで装飾も更新されない。
- 静穏判定(`delay-ms`、既定 30ms)は worker が持つ。zsh はタイマーを持たず、
  設定値は通知のフィールドとして運ぶ
  (`../contracts/cli-protocol.md`「Input Notifications and Worker Events」節)。
  worker は静穏期間中に届いた通知で前の通知を置き換え、満了時に残っていた最新の 1 個だけを採用して
  `plan-ready` か `capture-required` を返す。
  静穏期間が掛かるのは捕獲を要し得る通知だけである。
  通知の `candidate_generation` を worker が保持している(鍵付き再利用が実際に解決した)ときは、
  受理と同時に `plan-ready` が返る。この場合の一覧更新は打鍵ごとに 1 回で、`delay-ms` は待たない。
- 入力通知は、その時点の広げ規則が定めるクエリ・行数/桁数予算・マッチング設定・`cwd`・`delay-ms` と、
  鍵付き再利用が提供する candidate generation(提供が無ければ `0`)を運ぶ。
  加えてバッファ装飾のための per-call context として `BUFFER` 全体と `interactive_comments` を運ぶ
  (`[syntax].enabled = false` のときバッファは空で送る。「Buffer Syntax Highlighting」節)。
- 現在の `input_generation` に一致する `capture-required` を受けたときにだけ、compsys 捕獲を 1 回開始する。
  一致する `plan-ready` を受けたときは捕獲せず、そのプランをそのまま適用する。
  一致しない event は捨てる(捕獲も表示も起こさない)。
- **空バッファ(空白のみを含む)では収集も表示もしない**。
  `min-input` はこの抑止規則とは独立に現在語の長さで一律判定する。
  空の引数語も長さ 0 として扱うため、`min-input >= 1` なら `ls ` 直後の一覧は抑止される。
  この抑止規則と `min-input` が適用されるのは入力に追従する自動表示のみで、
  明示操作である履歴メニュー(後述)には適用しない。
- **広げ規則**: 現在語(カーソルまで)のうち、最後の `/` または `=` より後ろを
  空にした文字列で収集する。区切りがなく `-` で始まる語は先頭のダッシュ列を保持する。
  それ以外は語全体を空にする。ただし、次の変数名補完では接頭辞を残す。
- Rust に渡す fuzzy クエリは、現在語のうち最後の `/` または `=` より後ろ
  (区切りがなければ語全体)。この部分が `$` または `${` と変数名の途中まで(空も可)からなる場合、
  `$` または `${` は収集文字列に残し、変数名だけをクエリにする。
  これにより `$_` と `${_` はどちらも `_` 始まりの変数名を補完できる。
  ダッシュ列の保持はクエリには効かず、
  保持したランは収集文字列とクエリの両方に現れる。
  compsys はオプション候補をダッシュ込み(`-a`、`--all`)で返すため、
  ランをクエリから外すと common-prefix が保持したランと重なり、
  `tab = "common-prefix"` の挿入がダッシュを二重化する。
- 上の 2 規則により、現在語は常に「クエリにならなかった接頭辞 + クエリ」に分かれる。
  クエリだけを置き換える挿入(common-prefix)は、この接頭辞をそのまま前置する。
- 現在語はカーソルまでのバッファのうち、最後のエスケープされていない空白文字の直後から始まる。
  空白の直前に連続する `\` が奇数個なら空白も語に含め、偶数個(0 個を含む)なら区切りとする。
  収集・確定・common-prefix の挿入は同じ境界を使う。たとえば `ls my\ docs/` の現在語は `my\ docs/` である。
  一重・二重引用符の内外は判定しない。
- 収集は zpty(現在シェルの fork)内で compsys を駆動し、compadd フックが
  候補レコードを継承 pipe fd へ NUL 区切りで搬出する(終端 = EOF)。
  フレーミングに使う制御バイト(NUL、`\1`、`\2`)を含む候補は一覧に載らない。
  レコードのタグ構成(バッチヘッダ・`m` タグを含む)は
  `../contracts/cli-protocol.md`「`candidate_payload` (Candidate Record Stream)」の契約に従う。
  キャンセルは worker 自己申告 pid のプロセスグループへの SIGINT → `zpty -d`。
- 収集が完走したら、その payload を新しい candidate generation の `store` 要求で worker へ渡す。
  要求にはその収集を始めさせた `capture-required` の `input_generation` を載せる
  (`../contracts/cli-protocol.md`「Requests and Responses」節)。
  スロットは空語収集キャッシュの対象となる収集が `cache`、それ以外の収集が `live`。
  どの収集がキャッシュの対象かは「Candidate Reuse」節が定める。
  payload を zsh 側に保持することはせず、`plan` 要求も連送しない。
  worker はその `store` を受理すると同じ入力に対する `plan-ready` を返し、zsh はそれを適用する。
  入力が既に置き換えられていた場合の `store` は `superseded` で終端し、一覧は変わらない。
- 新しい `input_generation` の `capture-required` を受けたときは、進行中の収集をキャンセルしてから
  新しい収集を開始する。
  現在の `input_generation` を無効化するとき(「Worker Lifecycle」節の無効化点)も、
  その generation のために進行中の収集をキャンセルする。
  **キャンセルされた収集の結果は、その後に到着しても表示に使わない**
  (`zpty -d` 後に届く残留データは捨てる)。
- キャンセルされずに完走した収集の結果は、その収集のクエリに基づく表示として適用する
  (一覧はバッファ変化時に選択ハイライトのみ即解除され、一覧テキストは次のプランが届くまで残る
  という「Display」節の規範と整合する)。
- 一覧テキストを消すのは、一覧そのものを畳む操作のときだけである:
  空バッファ / `min-input` による抑止、dismiss、確定(挿入)、行の確定と初期化、
  履歴メニューを開く操作、worker session failure、捕獲の開始・読み取りの失敗、および
  いま有効な `input_generation` に束縛された `store` が `superseded` 以外の `error` で終端したとき
  (`../contracts/cli-protocol.md`「Response Validation and zsh-Side Application (Normative)」節)。
- fork 側の衛生(コードに固定): 継承フック(precmd / preexec / chpwd /
  zshaddhistory / periodic / zshexit)と zle-* フックを無効化し、`SAVEHIST=0` で
  実履歴を保護する。候補データは zpty の擬似端末を経由せず、
  リクエスト開始時に用意した匿名パイプへ `print -rn -u` で直接書き込む
  (`zpty -w` / `zpty -r` は使わない)ため、pty の行制御による改行注入は構造的に起こらない。
  `zpty -t` も使わない(無出力の子で数秒ブロックし得る)。
- fork 内では `globdots` を有効にし、ドットファイル候補も無条件に生成させる。
  stock compsys は補完接頭辞そのものが `.` で始まるときにしかドットファイル候補を生成しないため、広げた収集では取りこぼす。
  生成したドットファイル候補をクエリが `.` を打つまで一覧に出さない絞り込みは Rust 側の規則が担う(`../contracts/cli-protocol.md`「隠し候補の除外」)。
- compadd フックの pipe 書き込みは compadd 呼び出し単位のバッチで行う
  (レコード毎の書き込みは読み手の read 回数を増やし、大量候補で顕著に遅くなる)。
- compsys 初期化済みの検知は `$+functions[_main_complete]` による
  (zsh-autocomplete が compinit を代行する構成も検出できる)。

## Candidate Reuse

候補の再利用の鍵は、広げ結果(収集に使う文字列)と `$PWD` の組とする。
絞り込み用クエリを別途鍵に加えない。鍵が同じ間は、追加・削除やカーソル移動でクエリが変わっても
受理済みの候補を絞り込み直し、収集しない。

- zsh は `ok` で終端した `store` の鍵と generation を保持し、通知を作るときに照合する。
  `error` / `superseded` の結果を再利用せず、捕獲 payload も保持しない。
- 非空語(広げ結果が非空)の候補は `live` スロットに保持する。空 payload も再利用できる。
  有効範囲は同じ鍵が続く行の編集中だけとし、鍵の変化、`zle-line-init`、worker session の喪失で
  latch を捨てる。空バッファや `min-input` によって通知を抑止する変化でも鍵を追跡する。
  一度離れた鍵へ戻っても以前の非空語の候補は復活しない。
  無効化より前に送った `store` の `ok` が後着しても、非空語の latch を復活させない。
- 鍵が同じ間に外部要因で候補集合が変化しても(ファイルの追加など)、再収集まで反映しない。
  同じ語でも `/`・`=`・先頭ダッシュ列などで広げ結果が変われば別の鍵である。
- ヒット時は latch の generation を通知の `candidate_generation` に載せる。
  worker が保持していれば、収集・`store`・payload の転送や再解析なしで、
  静穏期間を待たず受理と同時に `plan-ready` が返る。
  worker が保持していなければ `capture-required` が返るため、名乗った latch を無効化して通常の収集へ落ちる。
  ミス時は `candidate_generation = 0` で通知し、通常どおり収集する。
  最初の収集が受理される前の入力は、同じ鍵でも再利用ヒットにはならない。
- 装飾専用の通知ではヒット判定をせず、常に `candidate_generation = 0` とする。
  その通知の event を捨てても latch は変えず、ヒットにもミスにも数えない。
  鍵の変化による非空語の無効化は、装飾専用かどうかによらない。

行頭のコマンド位置(広げ結果が空文字列)は、全コマンド名の収集を避けるため、
次の追加規則でプロンプトを跨いで保持する。

- 空語のうち payload が非空の収集だけを `cache` スロットに保存する。
  `sudo ` 後など広げ結果が非空の収集、および空 payload は `live` に保存する。
  空語の空 payload は再利用しない。
  `cache` は `live` の収集で上書きされず、別の鍵への移動や行の初期化でも残る。
- zsh は鍵・generation に加え、フィンガープリントと保存時刻を保持する。
  ヒットには `$PWD` の一致に加え、次の条件をすべて要求する。
  **フィンガープリント**(「Namespace Snapshot Synchronization」節の名前集合と
  `$PATH` 文字列からなる signature + PATH 各ディレクトリの mtime。
  `autocd` 有効または PATH に相対要素がある場合のみ `$PWD` を含める)の一致、
  **TTL 300 秒**(固定値)以内、latch が有効であること。
  signature は名前の個数ではなく名前の一覧そのものであり、
  個数が同じまま名前だけが置き換わった変化も不一致として捕まる。
  関数の一覧からは zrush 自身の名前空間(`_zrush` 接頭辞)を除く。
  zrush が定義・生成・削除する関数は候補集合の変化ではない。
  signature の算出は namespace snapshot と共有し、プロンプトごとの走査を 1 回にする。
  共有するのは算出だけで、保持と無効化はそれぞれの機構が独立に持つ
  (worker への供給状態はキャッシュの検証に影響せず、逆も同じ)。
- 現在のフィンガープリントはプロンプトごとに 1 回だけ算出し、行編集中は同じ値を使う。
  保存時刻・フィンガープリント・`$PWD` は `store` 送出時の値を保存し、`ok` で確定する。
  worker session を失った後は、フィンガープリントと TTL が有効でも再収集する。

## Matching

- 常駐 Rust worker のプラン計算(`plan` 要求の処理と入力通知の settle)が担う。ティア序列は
  **prefix > substring > edit(誤字許容)> fuzzy(部分列)** で、`mode` が
  どのティアまで拾うかの上限を決める。prefix / substring は literal、edit / fuzzy は
  approximate とする。`mode` が許す literal マッチが 1 件以上あれば approximate マッチを
  すべて除外し、literal マッチがなければ `mode` が許す approximate マッチを残す。
  この規則は補完一覧と履歴一覧の両方に適用する。`smart-case` はクエリが全小文字のとき大小を無視する。
  結果順を含む意味論の規範は cli-protocol.md「Matching and Ranking Semantics」節。
- `[matching].hide-leading-underscore` が有効なとき、クエリが `_` で始まるまで
  `_` 始まりの非ファイル補完候補を除外する。履歴一覧には適用しない。
- common-prefix は prefix 階層マッチの最長共通接頭辞。全件が有効な UTF-8 なら文字の途中では切らない。
  それ以外はバイト単位で求める(cli-protocol.md「common-prefix Semantics」節)。

## Display

- 候補一覧はプロンプト下に POSTDISPLAY + region_highlight で描画する。
- 更新は POSTDISPLAY の**置き換え**(消してから描かない。空白・点滅を見せない)。
  バッファ変化時は選択ハイライトのみ即解除し、一覧テキストは次の結果まで残す。
  残った一覧は表示専用とし、現在の入力に対するプランが届くまで選択や挿入には使わない。
- レイアウト(グループ分割・補完一覧の列優先グリッド・履歴一覧の単一列・見出しの省略・セル幅・ハイライト範囲・
  ナビゲーション表・挿入テキスト)の計算は Rust worker が行う。
  zsh は返った描画プランをそのまま POSTDISPLAY / region_highlight へ適用するだけで、
  行数・列数・装飾範囲を独自に計算しない。
  行数予算(`rows`)は zsh が `max(1, min(max-lines, $LINES - 1))` から、
  桁数予算(`width`)は `$COLUMNS - 1` から都度算出して渡す(cli-protocol.md)。
  zsh は収集を制限しない(compsys が返す候補をすべて捕獲する)。
  補完一覧は隠し候補除外・マッチ判定・approximate 抑止後の全一致候補を対象とする。
  ランキング後の初出順でグループを並べ、グループ内はランキング順とする。
  この候補順を固定した表示窓を持ち、列幅は各グループの全一致候補から決める。
  同じ候補集合・クエリ・端末幅では、窓の移動で順序・列幅を変えない。
  窓がグループ途中から始まっても元の見出しを使う。見出し省略・空列圧縮は
  cli-protocol.md「Display Row Contents」の規則に従う。
  位置表示なしで全行予算を使っても全候補が一度に収まらない場合だけ、
  一覧最下部の専用行に選択位置 / 総一致候補数を `n/N` で表示する。見出しは数えず、
  未選択時は専用行を空欄にし、選択開始・解除で候補の配置を変えない。
  選択中は末尾までスクロールしても表示する。
  全候補が収まる場合は窓を先頭に戻し、位置表示を省略する。0 件なら一覧全体を消す。
  位置表示も行予算に含めるが、予算 1 行では候補を優先して位置表示を省略する。
  履歴一覧では走査範囲のマッチを切り捨てず、移動先を含む `rows` 件までの窓をレイアウトする
  (cli-protocol.md「Requests and Responses」「Navigation」)。
- 補完一覧の入力通知は変化の検知と同時に、`store` 要求は収集完了後の非同期結果経路から worker へ送る。
  応答と worker event は worker stdout の `zle -F` コールバックで受け、キー入力を同期的に待たせない
  (「入力は決してブロックしない」原則)。
  例外は履歴メニュー(select-prev の押下時に同期実行する。「History Menu」節)と
  line-finish settle(「Buffer Syntax Highlighting」節)の 2 つで、
  バッファ装飾の通常の配送も `zle -F` の非同期経路である。
  ディレクトリ合成 `/` 判定のための stat(cli-protocol.md「Insertion Text」節)は
  表示位置として採用された候補数に有界であるため、この非同期実行を妨げない。
- ワイド文字の整列: プラン内のオフセット(ハイライト範囲・セル実テキスト範囲)は文字数、
  セルのパディング・切り詰めは表示幅(unicode-width)で計算済み(cli-protocol.md)。
  候補テキスト中の制御バイト(C0 と DEL)のスペース置換も Rust worker が行う正規化であり
  (改行が消えることで表示が 1 行化される。規範は cli-protocol.md「Display Row Contents」節)、
  挿入テキストは原文のまま返る。
- 端末リサイズ時: 描画プランは通知・要求の時点の `rows` / `width` に基づくスナップショットであり、
  リサイズ直後に自動で再計算されることはない。
  次のプランが届くまでのレイアウトのズレは仕様外として許容する。
  補完・履歴ともに次の再描画では最新サイズを使い、操作対象の候補を窓内に保つ。
- 装飾は `[display.highlight]` の 4 種(selected / match / heading / history-number)。
  match と history-number の装飾は選択中セルには適用しない
  (実現方法は cli-protocol.md「Highlights」節: 選択変更のたびに
  プランからエントリを再構築し、選択エントリへ差し替える)。空文字列は装飾なし。
- バッファ(入力行)自身の装飾は `[syntax.highlight]` が担い、一覧の装飾とは独立している
  (「Buffer Syntax Highlighting」節)。
- region_highlight の自エントリは帳簿で管理し、zsh 5.9+ では `memo=zrush` を付与して
  他の `region_highlight` 利用者のエントリと区別する。
  自エントリは 3 群に分かれ、memo のサフィックスで識別する:
  一覧本体が `memo=zrush`、選択セルが `memo=zrush-sel`、バッファ装飾が `memo=zrush-syn`。
  差し替えと消去は群ごとに独立して行い、一覧の更新・消去がバッファ装飾を落とすことも、
  その逆もない。
  zsh 5.8 では、一覧の帳簿にエントリがある場合、消去時に帳簿との値一致で削除した後、
  開始オフセットが `$#BUFFER` 以上のエントリも削除する。ZLE が編集後に一覧エントリの
  オフセットを書き換えると、帳簿の値では削除できないためである。この範囲にある他の
  利用者のエントリも削除される場合がある。
  5.8 では memo が使えないため、バッファ編集後の選択ハイライト解除が
  次の描画まで遅れる劣化を許容する。
  同じ理由で、5.8 のバッファ装飾エントリも帳簿の値一致による差分削除で取り除く。
  ZLE はバッファ編集のたびに `region_highlight` エントリのオフセットを書き換えるため、
  ずれたエントリは値一致で取り除けないことがある。
  その場合に古い装飾が次の event(または line-finish settle)まで残る劣化を、
  選択ハイライトと同じく許容する。

## Buffer Syntax Highlighting

入力行そのものを字句分類に基づいて装飾する。既定で有効(`[syntax].enabled`)。
分類の意味論は `syntax.md`、ワイヤ形式と適用規則は
`../contracts/cli-protocol.md`「Input Notifications and Worker Events」
「`syntax-highlight` body (Buffer Highlight Stream)」が定める。

- **配送は非同期**: worker は入力通知を受理した時点で、静穏期間を待たずにバッファを字句解析し、
  `syntax-highlight` event を返す。一覧の静穏判定とは独立であり、打鍵ごとに 1 個返る。
- zsh はいま有効な `input_generation` に一致する event だけを適用し、一致しないものは捨てる。
  適用はバッファ領域(オフセット 0 から)への `region_highlight` エントリ群の差し替えで、
  一覧側のエントリには触れない(「Display」節)。
- **空バッファでは装飾を持たない**: 空バッファ(空白のみを含む)になる変化で、zsh は入力通知を送らずに
  自分のバッファ装飾エントリを取り除く(装飾すべき語が無いため、往復を待つ必要がない)。
- **消してから描かない**: 新しい event が届くまで直前の装飾を保持する。
  打鍵直後の 1 フレームだけ新しい入力が未着色に見えることは許容する
  (字句解析はバッファ長に比例する小さな純計算である)。
- role から装飾スペックへの写像は zsh が `[syntax.highlight]` を引いて行う。
  空スペックのエントリは追加しない。重なった範囲は event の並び順で後のエントリが勝つ。
- **`enabled = false`** のとき、zsh は入力通知のバッファを空で送る。
  worker はこの設定を知らないが、空の入力には token が無いため字句解析は起こらない。
  zsh はバッファ装飾のエントリを持たず、設定が有効から無効へ変わったときは
  次の描画で自分のバッファ装飾エントリを取り除く。
- worker が不在・停止中・quarantine 中の間は装飾を更新しない。
  worker session failure・交換・re-source の後は、次のバッファ変化の event が装飾を作り直す。
  失われた通知の replay はしない。
- コマンド語の分類は zsh のコマンドハッシュとの厳密一致を保証しない
  (`hash` の手動登録や rehash 直後のズレなど)。ズレの帰結は装飾が一時的に違うことだけであり、
  ベストエフォートとして仕様外にする。

### Line-Finish Settle

Enter で確定した行はスクロールバックへそのまま焼き付くため、
古い装飾を残さないよう `zle-line-finish` で 1 回だけ同期的に確定させる。

- 現在のバッファに対応する `syntax-highlight` を適用済みなら、待たずに終わる。
- 未適用なら、必要に応じて新しい `input_generation` の入力通知を 1 個送り
  (入力圧で通知を見送っていた場合)、その generation の `syntax-highlight` を同期的に待って適用する。
  この通知も**装飾専用の通知**であり(「Candidate Collection」節)、`candidate_generation = 0` で送って
  一覧側の帰結(`plan-ready` / `capture-required`)を捨てる。
  したがって空語収集キャッシュの latch も変えない。
- 同期待ちは開始時に定める **1 本の絶対 100ms deadline** に限る。
  値は固定方針であり設定項目にしない。
  待っている間に届いた他の応答・event は通常の規則で処理する(stale なら捨てる)。
- **超過時はベストエフォートで先へ進む**: 装飾を更新しないまま行を確定させ、通知の replay はしない。
  超過そのものは worker session failure ではない(履歴メニューと違い、
  応答が無くても行の確定は成立し、失われるのは装飾の鮮度だけである)。
  読み取り途中のバイトはそのまま残し、通常の非同期経路が次に引き取る。
- `enabled = false` のとき、空バッファのとき、および worker が不在・停止中・quarantine 中のときは、
  通知も送らず待たない(行の確定のために worker を起動することはない)。
- settle の後、行の確定として一覧を消し現在の `input_generation` を無効化するが、
  バッファ装飾のエントリは残す(これがスクロールバックへ焼き付く装飾である)。

## Selection and Keybindings

- 選択中と選択開始の保留中は zrush が移動・確定・dismiss を扱う。
  未選択時は一覧表示中の dismiss、下記の選択開始と履歴メニューの明示操作、および「Tab」節の操作を扱う。
  それ以外は zrush 適用前にそのキーへ束縛されていたウィジェット(前任者チェーン)へ委譲する。
- 非選択時の select-next(既定 ↓ / ctrl-n)は優先順位規則で解決する:
  ① 複数行バッファの途中行にカーソル → カーソル移動、
  ② 履歴移動中(`HISTNO != HISTCMD`)→ 履歴戻り、
  ③ 一覧表示中 → 選択開始、④ それ以外 → 前任者。
- 一覧更新中の選択開始は現在の入力に対して保留する。静穏期間中なら `flush` を送る。
  新しいプランが届いたら先頭を選択し、後続の移動・確定を押下順に処理する。
  待機中の編集・カーソル移動・dismiss・セッション終了で保留操作を取り消す。
  候補 0 件や失敗で選択できなかった場合、保留中の確定は挿入も行実行もしない。
  まだ確定を押していなければ、入力を変えずに続けて押した最初の確定も同様に消費する。
  キューから取り出した確定を前任者へ委譲することはない。
- 非選択時の select-prev(既定 ↑ / ctrl-p)も優先順位規則で解決する:
  ① `LBUFFER` に改行を含む(複数行バッファの先頭行以外にカーソル)→ カーソル移動、
  ② 履歴移動中(`HISTNO != HISTCMD`)→ 前任者(素の履歴移動を続ける)、
  ③ それ以外 → 履歴メニューを開く(「History Menu」節)。
  ① は select-next の複数行規則と対称で、どちらもカーソルが動くべき場面を優先する。
- 補完一覧の全体先頭候補での select-prev は選択を解除して通常状態に戻る(一覧テキストは残る)。
  そこでもう一度押すと、非選択時の規則に従って履歴メニューが開く。
- select-left / select-right は選択中のみ列ジャンプ(グリッド行数ぶん移動、
  グループ範囲でクランプ)。
- dismiss は一覧を閉じる(バッファには触らない)。
- 選択移動・列ジャンプの実現は、直前に適用したプランのナビゲーション表
  (位置ごとの next/prev/left/right。cli-protocol.md)を参照する。
  窓の中では再収集・再計算は伴わない。
  Rust が窓外の移動先・選択解除・履歴メニューの終了を決め、zsh は表が示す遷移を実行する。
  窓外への移動は、履歴一覧では同じ generation の `plan` を同期で、補完一覧では
  `completion` を非同期で再要求する。
  select-next / select-prev は画面上の位置によらず全体候補順の次 / 前の 1 件へ進む。
  全体末尾での select-next は停止する。窓内なら窓を動かさず、窓外なら対象が収まる
  最小量だけ先頭を動かす。サイズが変わらなければ同じグループ内では 1 候補分、グループ境界では見出しと候補を
  収めるために複数候補分を許す。ページ送りは行わない。左右は表示中の同じグループ内に留まる。
  補完一覧では select-next が `next`、select-prev が `prev` に対応する
  (履歴一覧での写像は「History Menu」節)。
- 通常補完の再描画は worker が保持する候補を使い、再収集・同期待機をしない。
  移動キーを取りこぼさず押下順に処理し、Enter と選択中の Tab は先行移動が終わった候補を挿入する。
  ブラウズ中は入力を変更しない。待機中の編集・カーソル移動・dismiss は保留移動と確定を取り消す。
  保留操作の実行中も、各操作で入力またはカーソルが変わった時点で現在の `input_generation` を無効化し、
  残りの保留操作を取り消す。
  入力変更後は先頭の窓・未選択で始める。入力変更・dismiss・確定・session 変更後の古い応答は
  一覧を復活させず、順序の逆転した応答で選択を巻き戻さない。
  有効な再描画要求の失敗時は一覧と保留操作を破棄し、入力は保つ。要求と確定を自動 replay しない。
- アクションと既定キー・記法・検証規則は config-schema.md の `[keybind]`。

## History Menu

現在の入力で絞り込んだ履歴を一覧表示し、選んで挿入するための明示操作。

- 一覧には種別があり、**補完一覧**か**履歴一覧**のどちらか一方である(両方が同時に存在することはない)。
  確定規則(cli-protocol.md「Plan Application (zsh-Side Normative)」節)とキーの写像は種別で決まる。
- **開く操作**は非選択時の select-prev(既定 ↑ / ctrl-p)。専用のアクションは設けない。
  補完一覧を表示中でも、非選択なら履歴メニューが開いて補完一覧を置き換える。
  ctrl-p も既定で同じ挙動になる。ctrl-p を素の履歴移動のまま使いたい場合は
  keybind 設定で select-prev から外す(config-schema.md `[keybind]`)。
- **開くときの遷移**は不可分に行う: 現在の `input_generation` を無効化し、
  未委譲の `input` / `flush` frame を queue から取り除き、進行中の収集をキャンセルし、
  現在の一覧とプランを破棄してから、index の同期確認・(必要なら)snapshot の合成・
  同期 worker 交換・履歴一覧としての表示・位置 1 の選択までを一度に確定させる。
  キャンセルされた収集の結果は後から届いても表示に使わない(「Candidate Collection」節)。
  無効化した generation の worker event も同じく捨てるため、
  同期区間の中で受け取った event を含め、遅れて到着した補完結果が履歴メニューを置き換えることはない。
- 履歴候補は worker が保持する history index から得る(「Worker Lifecycle」節)。
  開く操作は同期区間の入口で index の同期状態を判定し、2 つの経路のどちらかを取る。
  - **cold**(latch が無効、または index が dirty): zsh がメモリ上の履歴から snapshot payload を合成し
    (fork も compsys も介さない。合成規則は cli-protocol.md「history profile」)、
    新しい candidate generation の `history-snapshot` 要求で送り、
    続けて同じ generation を参照する `plan` 要求を連送する。
  - **warm**(latch が有効かつ dirty でない): payload の合成も送信もせず、
    latch が指す generation を参照する `plan` 要求だけを送る。
  worker との要求/応答を同期的に待つのはこの経路だけである。
- index の同期状態は 2 段のフィンガープリントで判定する。どちらも zsh 側だけで完結し、
  worker へ送ることはない。
  - **Level A**(プロンプト表示ごと): `HISTCMD - 1` を最新イベント番号とし、
    index へ伝えた最新イベント番号(**head**)との連続性を見る。
    等しければ件数を調べず何もしない。1 つ進んだら、履歴件数と最古のイベント番号で追記の可否を判定する。
    それ以外の不連続(2 以上の飛び・巻き戻し・`fc -p` / `fc -P` による履歴スタックの切り替え)は **dirty** とする。
  - 件数が 1 件増えた場合は追記できる。件数が同じ場合も、前回の最古のイベントが消え、
    その次の番号のイベントが残っていれば、最古の 1 件が押し出されたものとして追記できる。
    最古の番号は snapshot 合成時に `$history` のキーから記録し、押し出されたら 1 つ進める。
    空の履歴への最初の追記ではそのイベント番号を使う。プロンプト表示時に履歴の一括展開は行わない。
  - 追記で説明できない変化は **dirty** とし、次のメニュー操作で index を作り直す。
    たとえば `HIST_IGNORE_ALL_DUPS` で途中の行が消えると、追記だけでは消えた行が走査枠を消費してしまう。
    最古の行が消えて次の番号が欠番の場合も、新しい最古の番号を確定できないため作り直す。
  - 追記できる場合は head を `HISTCMD - 1` へ進める。
    そのイベントが送信側の除外規則(制御バイトを含む行・空行。cli-protocol.md「history profile」)に
    当たる場合は要求を送らないが、head と Level B の基準値だけは同じように進める
    (snapshot でも同じ行は除外されるため、送らないことで index の内容はずれない)。
    この扱いにより、除外されたイベントが恒久的な不連続として残ることはない。
  - snapshot を送った直後の head は、合成時に観測した `HISTCMD - 1` とする
    (payload に載った `n` の最大値ではない。
    最新側のイベントが除外規則で落ちても head は進む)。
  - **Level B**(明示的なメニュー操作の同期区間の入口): `(HISTCMD, ${#history})` を
    最後に受理された同期時点の値と比べ、一致しなければ dirty とする。
    ここでの「受理」は zsh 側の送信(楽観的な latch 更新)の時点であり、
    追記を送るたびに基準値も同時に更新する。
    送った frame が実際には届かなかった場合は、後続の query が `unknown-generation` を受けて
    dirty になる(fail-closed の経路であり、Level B が肩代わりするわけではない)。
    Level A の後に起きる変化(`share_history` による他シェルの履歴の取り込み、
    `HISTSIZE` 変更や `fc -R` による一括入れ替え)は、
    `(HISTCMD, ${#history})` に現れるかぎりここで捕まえる。
  - イベント番号と件数が変わらない履歴の書き換えは検出しない。
    古い端から押し出された行は、次に dirty になるまで index の末尾に残り得る。
  - `share_history` の環境では他シェルの履歴が取り込まれるたびに `(HISTCMD, ${#history})` が動き、
    Level B がそれを検出するため、履歴メニューは取り込みのあるたびに cold 経路になる。
    結果は正しく、コストは index を持たない場合と等しい。
- **更新経路**: index への追記は zrush が登録している `precmd` フックで行い、
  直前のイベント `$history[$((HISTCMD-1))]` の実イベント番号と実格納テキストを読んで
  `history-append` 1 件として送る。確定直後のフック(`zshaddhistory`)は使わない
  (その時点では格納の可否とテキストが確定しておらず、予測は恒久的にずれるため)。
  - 更新は新しい candidate generation を採番して送り、latch はその値へ楽観的に進める
    (「Worker Lifecycle」節)。
  - 追記は snapshot に課すバイト上限(後述)の対象外である
    (deadline の外側で 1 イベントぶんだけを運ぶため。cli-protocol.md「history profile」)。
  - 更新は worker を起動しない(遅延起動の原則を保つ)。
    worker が不在、latch が無効、または dirty の間は更新を作らず、送信待ちも溜めない。
    復旧は次の明示的なメニュー操作の cold 経路が行う。
  - 未確認の更新数には小さな固定上限(内部定数。設定項目にしない)を置き、超えた時点で dirty へ倒す
    (送信が詰まっても一覧の正しさは snapshot での作り直しで回復する)。
- 合成する snapshot payload の総バイト数には**固定の上限 262144 バイト(256 KiB)**を置く。
  新しい方から走査し、次の候補レコードを加えると上限を超える時点で走査を打ち切る。
  そのレコードとそれより古い履歴行は送らず、レコードの途中で切ることもしない。
  この上限は、同期経路が扱うバイト量を有界にして下記の deadline を満たせる状態に保つためにあり、
  deadline と同じく固定方針であって設定項目にしない。
  合成では重複除去も `[history].limit` による絞り込みもしない
  (どちらも query 時に worker が行う。cli-protocol.md「history profile」)。
  重複した履歴行もこのバイト上限を消費するため、重複が多い履歴ほど
  上限内に収まる相異なる行の数は少なくなる。
  index の作り直しは worker session ごとに最初の履歴メニュー操作で 1 回起き、
  その後は dirty になるまで起きない(以降の操作は warm 経路になる)。
  最も新しい候補レコード 1 件だけで上限を超える場合は index が 0 件になり、後述の「Zero Matches」に従う。
- 同期区間の開始(cold なら snapshot の合成が完了した直後)から、`plan` 要求の完全な終端応答を
  受け取るまでを **1 本の絶対 100ms deadline**で制限する。worker が未起動なら、その起動・
  `hello` / `ready` 握手・bootstrap の `namespace-snapshot` の送信と終端応答の消費・
  要求の送信・その他の先行要求の終端応答の消費・完全な `plan` 応答の受信を
  すべて同じ 100ms に含める。cold でも deadline を 2 本に分けたり延長したりしない。
  deadline は固定方針であり設定項目にしない。
  環境変数 `ZRUSH_HISTORY_DEADLINE_MS`(ミリ秒、未設定時は 100)で deadline を上書きできるが、これは `zsh/zrush.zsh` の `ZRUSH_BIN` と `ZRUSH_NO_INIT` に倣ったテストドライバ専用の seam である。
  payload 合成と同期判定に費やす時間はこの deadline に含めない。
- `plan` 要求の完全な終端応答を受信した時点で同期待ちは終了する
  (先行する `namespace-snapshot` と `history-snapshot` の終端応答はその途中で消費する)。
  受信済みで未処理の後続応答は同期待ちの中では処理せず、非同期経路が引き取る。
- 同期待ちの間に先行する非同期要求の応答を受けた場合も通常どおり終端まで読み、stale なら破棄して
  `plan` 要求の request_id を待ち続ける。
  同期区間に入る前に現在の `input_generation` を無効化しているため、
  この間に届く worker event はすべて generation 不一致として捨てる
  (プランの解析も捕獲の開始もしない)。
  先行要求の outbound queue 送信と直列処理に費やす時間も同じ deadline を消費する。
  deadline を要求ごと・write/read ごとに延長しない。超過時は worker プロセスを終了させて消滅を確認し、
  watcher を解除して pipe fd を閉じてから、その session の未完了要求をすべて破棄する。自動 replay しない
  (連続失敗の扱いは「Worker Lifecycle」)。
- クエリは `BUFFER` 全体。`min-input` と空バッファ抑止規則は適用しないため、
  空バッファの ↑ は全履歴の一覧を出す。
- 一覧の対象になるのは、index の新しい側から `[history].limit` 件までを走査した範囲である
  (走査と重複除去の規則は cli-protocol.md「history profile」)。
  重複が走査枠を消費するため、対象になる行数は走査件数より少なくなり得る。
- 並びは新しい順のままで、位置 1 はマッチした候補のうち最も新しい履歴行
  (クエリにマッチしない履歴行は一覧に含まれないため、必ずしも履歴全体の最新行ではない)。
  マッチングのティア(prefix > substring > edit > fuzzy)と smart-case は、
  候補を一覧に含めるかの判定とハイライトにのみ効く(cli-protocol.md「Matching and Ranking Semantics」節)。
- 履歴一覧は単一列で、スクロールバックのように上へ伸びる。表示は行予算 `rows` の窓であり、
  位置 1 は窓内の最新(最下行)、最終位置は窓内の最古(最上行)である。
  位置番号が大きくなるほど古い履歴として 1 行ずつ上へ配置する。
  走査範囲に窓より多くのマッチがあるとき、最古の表示行での select-prev は窓を 1 行過去側へずらす。
  窓がずれているとき、最新の表示行での select-next は窓を 1 行新しい側へ戻す。
  この 1 行ずつの移動は同じ行予算での動作である。リサイズ後の再描画でも、押したキーの方向で
  隣接する候補を選ぶ。最古の一致候補での select-prev は停止する。
  端越えはメニューを開き直す操作ではなく、開いたままの再レイアウトである
  (warm な `plan` だけを、既存の同期例外と 100ms deadline の中で送る)。
- 各表示セルの先頭には、その履歴行のイベント番号(`$history` のキー)を右寄せした番号欄と
  空白 2 個を表示する。番号は `[display.highlight].history-number` で装飾し、
  選択中はセル全体の selected 装飾を優先する。番号と表示用の空白は確定時の挿入に含めない。
- 履歴メニューは開いた時点で位置 1 を選択済みであり、**非選択の履歴メニューは存在しない**。
  選択が外れる遷移はすべて履歴メニュー全体の消去になる。
- キーの写像(履歴はスクロールバックのように上へ伸び、矢印は画面上の向きに選択を動かす):
  - select-prev(既定 ↑ / ctrl-p)= 1 つ古い履歴へ(ナビゲーション表の `next`)。
  - select-next(既定 ↓ / ctrl-n)= 1 つ新しい履歴へ(ナビゲーション表の `prev`)。
  - 位置 1 かつ窓先頭(`offset = 0`)での select-next は履歴メニュー全体を閉じ、バッファとカーソル位置を保つ。
    現在入力に通常補完の表示条件を満たす場合は、先頭の表示窓・未選択で通常補完を再開する
    (「Candidate Collection」節)。
  - select-left は一致したうち最も新しい履歴へ移る。窓がずれていれば全体位置 1 を選ぶ再要求になる。
  - select-right は表示中の最も古い履歴へ移る(窓内。再要求しない)。
- ブラウズ中は `BUFFER` に触らない(移動のたびに挿入することはしない)。
- confirm(既定 Enter)は行全体の置き換えで挿入する(実行はしない。「Confirmation (Insertion)」節)。
  選択中の Tab も同じく確定。確定後は通常のバッファ変化として補完へ戻り、履歴一覧は残らない。
  鍵が変わらず候補を再利用できる場合は、再収集せず一覧を更新する(「Candidate Reuse」節)。
- dismiss(既定 ctrl-g)は履歴メニューを閉じる(バッファは変えず、通常補完も再開しない)。
- 履歴メニューを消して通常状態へ戻る条件:
  - **マッチ 0 件**(履歴が 0 件の場合を含む)→ メニューは開かず(既存の一覧があれば消し)、
    キーは消費してバッファは変えない。素の履歴移動へのフォールバックはしない。
  - **同期 worker 交換の失敗**(`history-snapshot` または `plan` の `error` 応答、
    worker セッション失敗、deadline 超過、または仕様を満たさない `ok`)→ 一覧と種別を破棄し、
    バッファは変えない(cli-protocol.md「Response Validation and zsh-Side Application (Normative)」)。
    deadline 超過は worker session failure であるため index も失われ、
    次の履歴メニュー操作は cold 経路から始まる。要求の replay はしない。
  - **zrush のアクション以外の要因による `BUFFER` / `CURSOR` の変化**
    (文字入力・編集・カーソル移動・他ウィジェット)→ 履歴メニューを全消去して通常フローへ戻る。
    補完一覧のように一覧テキストを残すことはしない。
- 履歴行が複数行コマンドの場合、表示は 1 行化され(「Display」節)、
  確定で入る `BUFFER` は改行を含む原文になる。

## Tab

`^I` は固定の Tab フックに束縛され、挙動は `[insert].tab` に従う。

- `menu`: 選択開始。
- `insert`: 先頭候補を確定挿入。
- `common-prefix`: クエリが common-prefix の真の接頭辞なら共通部分を挿入する
  (確定ではない。挿入後は通常フローで、候補の再利用または再収集により一覧を更新する)。
  伸びない場合は先頭候補を確定挿入する(insert と同じ確定動作)。
- 保留した Tab の結果が候補 0 件なら何もしない。選択中の Tab は確定。
- 候補未着時の Tab は押下を記録し、結果到着時に上記の挙動を適用する。
  素の compsys への同期フォールバックはしない。
  - 現在の `input_generation` の worker event をまだ受けていない(静穏期間中の)場合は、
    その generation の `flush` を送って静穏期間を打ち切らせる。
    worker は直ちに settle し、候補を保持していれば `plan-ready` を、
    必要なら待たずに `capture-required` を返す(cli-protocol.md「Input Notifications and Worker Events」節)。
  - `capture-required` を受けてから `plan-ready` が届くまでは、押下の記録だけを行う。
    収集終了から `store` の応答を経てプランが届くまでの間も同じ扱いとする。
- 一覧がなく、現在の入力の候補を待っていない静止状態の Tab は、
  前任者チェーン(素の補完など)へフォールバックする
  (候補 0 件の結果を受け取った後もこの静止状態である)。
- **装飾専用の通知の generation は、この判定において「event 待ちの `input_generation`」に数えない**
  (その event は捨てられ、一覧にならないため。「Candidate Collection」節)。
  したがって `min-input` で一覧が抑止されている間の Tab は静止状態として前任者チェーンへ落ち、
  押下の記録も `flush` の送出も行わない。

## Confirmation (Insertion)

- 各位置の挿入テキストは Rust worker が構築済みで返す
  (`IPREFIX + ipre + apre + hpre + word + hsuf + asuf + isuf` の連結、
  `-f` 候補のディレクトリ合成 `/`、`trailing-space` の焼き込みまで含む。
  構築規則は cli-protocol.md「Insertion Text」節)。
- 補完候補の確定は**単一規則**: `LBUFFER` を `pre + 挿入テキスト` で置き換える
  (`pre` = `LBUFFER` から現在語を除いた前半部分。`RBUFFER` は変更しない。
  適用規則は cli-protocol.md「Plan Application (zsh-Side Normative)」節)。
  候補の捕獲接頭辞(IPREFIX + hpre)が広げ規則の保持末尾と一致する場合、
  この置換は結果的に末尾のみの置換とバイト同一になり、as-typed の `~` などが保たれる。
  一致しない場合(部分パス略記の展開など)も同じ規則で置換する。
- 履歴候補の確定は行全体の置き換え: `BUFFER` を挿入テキストで置き換え、`CURSOR` を末尾に置く
  (適用規則は cli-protocol.md「Plan Application (zsh-Side Normative)」節)。
- 確定後は一覧をいったん消去し、確定による挿入も通常のバッファ変化として扱って
  新しい入力通知を送る。候補再利用と静穏期間の規則は通常の入力と同じとする。
  挿入前後で `BUFFER` / `CURSOR` が同一でも通知する。trailing-space 付き確定なら次の引数位置、
  `/` 合成なら当該ディレクトリ内容の候補が非同期で表示される。

## Configuration Application and Warnings

- 設定はプロンプト表示ごとに config.toml の mtime を確認して自動反映する
  (明示リロードなし。検証・フォールバック規則は config-schema.md)。
- 設定警告は config を(再)読み込みしたプロンプトで stderr に 1 行ずつ表示する
  (再読み込みは mtime 変化時のみのため、変化のないプロンプトで再表示されない)。
- zsh スクリプトとバイナリの build stamp が不一致の場合は自動 re-source を 1 回試みる。
  成功時は警告せず、ガード失敗時だけ警告を 1 回表示して zrush を無効化する。

## Plugin Coexistence

- zrush が親シェルに定義する関数・widget・グローバル変数には `zrush` または `ZRUSH` の接頭辞を付ける
  (先頭の `_` は任意)。戻り値用の `REPLY` と `REPLY_*` は例外とする。
  読み込み・キー割り当て・worker 応答の処理で、他の関数や変数を上書きしない。
- キーのフォールバックは前任者チェーン(builtin 直呼びはしない)。
  config リロードでの再適用時に自分自身を前任者として捕まえない。
- config リロードまたは re-source で不要になった dispatch layer は、キーと widget の両方を
  zrush が直接所有している場合に限り、キーを前任者へ戻して function/widget 登録を解放する。
  第三者の binding または wrapper が上にある layer は上書きも解放もせず、非 active な
  dispatcher として前任者へ委譲させ、第三者を含む既存チェーンを維持する。
- `zle-line-pre-redraw` は `add-zle-hook-widget` で登録する。
- fork 内で候補を収集するときは、他プラグイン(zsh-autosuggestions など)が定義した
  compadd ラッパーを除去してから compsys を呼ぶ。この変更は fork 内に限られ、
  親の対話シェルの状態には影響しない。
- 保証範囲は作者環境の zsh-abbr のみ。
- 外部シンタックスハイライトプラグインとの併用はサポートせず、挙動は仕様外とする。
  併用の検出・警告は行わない。
  一般のプラグイン互換性は保証しない。
- 自動テストが検証するのは上記の共存規則そのもの、すなわち第三者の前任者 widget・
  pre-redraw フック・compadd ラッパーという形に耐えることであって、特定のプラグインではない。
  配布されている実物との突き合わせはドッグフーディングによる。
