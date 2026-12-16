#!/bin/zsh -f
# Headless regression tests for zsh-side state transitions and helper contracts.
# Run with zsh -f tests/zsh/state.zsh. Uses isolated config and history, with
# no release binaries, interactive ZLE session, or golden corpus required.

emulate -L zsh
setopt extended_glob typeset_silent

typeset -g HERE=${${(%):-%N}:A:h}
typeset -g REPO=${HERE:h:h}

typeset -gi PASS=0 FAIL=0
out() { print -r -u2 -- "$@" }
ok()  { out "PASS: $1"; (( ++PASS )) }
ng()  { out "FAIL: $1"; (( ++FAIL )) }

typeset -g WORK
WORK=$(mktemp -d ${TMPDIR:-/tmp}/zrush-state.XXXXXX) || exit 1
TRAPEXIT() {
  [[ $WORK == */zrush-state.* ]] && command rm -rf -- $WORK
}
export HOME=$WORK/home XDG_CONFIG_HOME=$WORK/xdg HISTFILE=$WORK/histfile
unset ZDOTDIR

{
  mkdir -p -- $HOME $XDG_CONFIG_HOME || exit 1
  unset ZRUSH_BIN ZRUSH_LOG
  _zlog() { print -r -- 'user logger' }
  local user_logger=$functions[_zlog]
  typeset -g _ZRUSH_EXPECTED_BUILD_STAMP=deadbeef ZRUSH_NO_INIT=1
  source $REPO/zsh/zrush.zsh || { out "FATAL: cannot source zrush.zsh"; exit 1 }
  unset ZRUSH_NO_INIT
  if [[ $functions[_zlog] == "$user_logger" ]]; then
    ok "shell namespace: sourcing preserves a pre-existing _zlog function"
  else
    ng "shell namespace: sourcing replaced _zlog"
  fi
  local TEST_BUILD_STAMP=$_ZRUSH_EXPECTED_BUILD_STAMP
  (( $+functions[_zrush_history_snapshot_payload] )) || { out "FATAL: _zrush_history_snapshot_payload undefined after source"; exit 1 }
  (( $+functions[_zrush_history_append_payload] )) || { out "FATAL: _zrush_history_append_payload undefined after source"; exit 1 }
  (( _zrush_enabled )) && { out "FATAL: ZRUSH_NO_INIT did not suppress initialization"; exit 1 }


  zmodload zsh/system zsh/datetime || { out "FATAL: required zsh modules"; exit 1 }

  # ---------------- Current word ----------------
  () {
    local buf word keep query
    for buf word keep query in \
      'echo $' '$' '$' '' \
      'echo ${' '${' '${' '' \
      'cmd --opt=$__NAME' '--opt=$__NAME' '--opt=$' __NAME \
      'echo ${_NA' '${_NA' '${' _NA \
      'echo $HOME/_d' '$HOME/_d' '$HOME/' _d \
      'echo $(cmd)' '$(cmd)' '' '$(cmd)' \
      'ls ~/my\ docs/in' '~/my\ docs/in' '~/my\ docs/' in \
      'ls a\\ b/in' 'b/in' 'b/' in \
      'ls a\\\ b\ c/in' 'a\\\ b\ c/in' 'a\\\ b\ c/' in \
      'ls a\\ ' '' '' '' \
      'ls a\ ' 'a\ ' '' 'a\ ' \
      'cmd --out=my\ docs/あ' '--out=my\ docs/あ' '--out=my\ docs/' あ \
      $'ls a\\\tb/x' $'a\\\tb/x' $'a\\\tb/' x; do
      _zrush_widen "$buf"
      if [[ $REPLY_WORD != "$word" || $REPLY_KEEP != "$keep" || $REPLY_QUERY != "$query" ||
            $REPLY_WIDENED != "${buf[1,$#buf-$#query]}" ]]; then
        ng "widen: ${(qqqq)buf} -> word=${(qqqq)REPLY_WORD} keep=${(qqqq)REPLY_KEEP} query=${(qqqq)REPLY_QUERY}"
        return
      fi
    done
    ok "widen: only unescaped whitespace starts a new word"
  }

  # ---------------- Sequence allocation ----------------
  () {
    local -i _zrush_request_seq=0 _zrush_cand_gen_seq=10 _zrush_input_gen_seq=20
    local -i seq_ok=1 expected
    local counter label
    local -a calls=()
    local -A saved=(
      _zrush_worker_disable_policy "$functions[_zrush_worker_disable_policy]"
      _zrush_worker_shutdown "$functions[_zrush_worker_shutdown]"
      _zrush_teardown "$functions[_zrush_teardown]"
    )
    functions[_zrush_worker_disable_policy]='calls+=( "disable:$1" )'
    functions[_zrush_worker_shutdown]='calls+=( shutdown )'
    functions[_zrush_teardown]='calls+=( teardown )'
    {
      for counter label in \
        _zrush_request_seq request_id \
        _zrush_cand_gen_seq candidate_generation \
        _zrush_input_gen_seq input_generation; do
        expected=$(( ${(P)counter} + 1 ))
        _zrush_next_seq $counter $label || seq_ok=0
        [[ $REPLY == $expected && ${(P)counter} == $expected ]] || seq_ok=0
      done
      (( _zrush_request_seq == 1 && _zrush_cand_gen_seq == 11 && _zrush_input_gen_seq == 21 \
         && $#calls == 0 )) || seq_ok=0
      if (( seq_ok )); then
        ok "sequence allocation: independent counters increment and return their own value"
      else
        ng "sequence allocation: counter or returned value mismatch"
      fi

      for counter label in \
        _zrush_request_seq request_id \
        _zrush_cand_gen_seq candidate_generation \
        _zrush_input_gen_seq input_generation; do
        seq_ok=1 calls=()
        typeset -g "$counter=9223372036854775806"
        _zrush_next_seq $counter $label || seq_ok=0
        [[ $REPLY == 9223372036854775807 && ${(P)counter} == 9223372036854775807 \
           && $#calls == 0 ]] || seq_ok=0
        REPLY=unchanged
        _zrush_next_seq $counter $label
        (( $? == 1 )) || seq_ok=0
        [[ $REPLY == unchanged && ${(P)counter} == 9223372036854775807 \
           && "${(j: :)calls}" == "disable:$label exhausted shutdown teardown" ]] || seq_ok=0
        if (( seq_ok )); then
          ok "sequence allocation: $label reaches the maximum then disables without wrapping"
        else
          ng "sequence allocation: $label boundary or exhaustion mismatch"
        fi
      done
    } always {
      local fn
      for fn in ${(k)saved}; do functions[$fn]=$saved[$fn]; done
    }
  }

  # ---------------- Internal fd close ----------------
  # Preserve duplicates of the runner's stdio so the helper contract can be
  # checked without assuming those descriptors point at a terminal.
  local saved_fd_log=${ZRUSH_LOG:-}
  ZRUSH_LOG=$WORK/fd-close.log
  local -i saved_stdin saved_stdout saved_stderr read_fd write_fd
  exec {saved_stdin}<&0
  exec {saved_stdout}>&1
  exec {saved_stderr}>&2
  exec {read_fd}< /dev/null
  exec {write_fd}> /dev/null

  _zrush_close_internal_fd $read_fd
  _zrush_close_internal_fd $read_fd
  _zrush_close_internal_fd $write_fd
  _zrush_close_internal_fd -1
  _zrush_close_internal_fd 0
  _zrush_close_internal_fd 1
  _zrush_close_internal_fd 2

  local fd_close_log=$(<$ZRUSH_LOG)
  if [[ ! -e /dev/fd/$read_fd && ! -e /dev/fd/$write_fd \
        && /dev/fd/0 -ef /dev/fd/$saved_stdin \
        && /dev/fd/1 -ef /dev/fd/$saved_stdout \
        && /dev/fd/2 -ef /dev/fd/$saved_stderr \
        && $fd_close_log == *"fd: close failed fd=$read_fd status="* \
        && $fd_close_log == *'fd: refusing to close reserved fd=0'* \
        && $fd_close_log == *'fd: refusing to close reserved fd=1'* \
        && $fd_close_log == *'fd: refusing to close reserved fd=2'* ]]; then
    ok "fd lifecycle: internal close is idempotent and preserves fd 0/1/2"
  else
    ng "fd lifecycle: close/open state, stdio target, or diagnostic mismatch"
  fi

  local -i exit_rfd exit_wfd
  exec {exit_rfd}< /dev/null
  exec {exit_wfd}> /dev/null
  _zrush_rfd=$exit_rfd _zrush_wfd=$exit_wfd
  _zrush_pty=
  _zrush_worker_rfd=-1 _zrush_worker_wfd=-1 _zrush_worker_control_wfd=-1
  _zrush_worker_ack_fd=-1 _zrush_worker_drain_fd=-1
  _zrush_zshexit
  if (( _zrush_rfd == -1 && _zrush_wfd == -1 )) \
     && [[ ! -e /dev/fd/$exit_rfd \
           && ! -e /dev/fd/$exit_wfd \
           && /dev/fd/0 -ef /dev/fd/$saved_stdin \
           && /dev/fd/1 -ef /dev/fd/$saved_stdout \
           && /dev/fd/2 -ef /dev/fd/$saved_stderr ]]; then
    ok "fd lifecycle: zshexit closes owned descriptors and preserves fd 0/1/2"
  else
    ng "fd lifecycle: zshexit close/open state or stdio target mismatch"
  fi
  _zrush_close_internal_fd $saved_stdin
  _zrush_close_internal_fd $saved_stdout
  _zrush_close_internal_fd $saved_stderr
  ZRUSH_LOG=$saved_fd_log

  typeset -ga reply=( user 'two words' )
  if _zrush_key_seqs key:up && [[ $#reply == 2 && $reply[1] == user && $reply[2] == 'two words' ]]; then
    ok "shell namespace: resolving a symbolic key preserves the user's reply array"
  else
    ng "shell namespace: symbolic key resolution failed or changed reply=${(qqqq)reply}"
  fi

  # ---------------- Persistent-session framing ----------------
  # Exercise the same incremental loop as _zrush_worker_read without a process
  # or zle. Every byte boundary is tried, and two responses deliberately share
  # one stream so delivery cannot depend on read chunking.
  _zrush_encode_message ready "$TEST_BUILD_STAMP"
  local ready_frame=$REPLY
  _zrush_encode_message error 41 invalid-request
  local error_frame=$REPLY
  local response_stream=$ready_frame$error_frame
  local -i split framing_ok=1 st delivered
  local rx chunk message
  local -a got=()
  for (( split = 0; split <= $#response_stream; ++split )); do
    rx= got=() delivered=0
    for chunk in "${response_stream[1,split]}" "${response_stream[split+1,-1]}"; do
      rx+=$chunk
      while [[ -n $rx ]]; do
        _zrush_netstring_take "$rx"; st=$?
        if (( st == 0 )); then
          message=$REPLY rx=$REPLY_REST
          _zrush_decode_fields "$message" || { framing_ok=0; break 2 }
          got+=( "${(j:|:)REPLY_FIELDS}" )
          (( ++delivered ))
        elif (( st == 1 )); then
          break
        else
          framing_ok=0
          break 2
        fi
      done
    done
    [[ -z $rx && $delivered == 2 && $got[1] == "ready|$TEST_BUILD_STAMP" \
       && $got[2] == 'error|41|invalid-request' ]] || { framing_ok=0; break }
  done
  (( framing_ok )) \
    && ok "session framing: arbitrary response chunking and multiple frames" \
    || ng "session framing: split=$split delivered=$delivered rx=${(qqqq)rx} got=${(qqqq)got}"

  # A malformed later frame is fatal, but already-complete prefix frames must
  # have been surfaced first (the framing foundation's valid-prefix rule).
  rx=$response_stream'01:x,' got=() delivered=0 st=0
  while [[ -n $rx ]]; do
    _zrush_netstring_take "$rx"; st=$?
    if (( st == 0 )); then
      message=$REPLY rx=$REPLY_REST
      got+=( "$message" )
      (( ++delivered ))
    else
      break
    fi
  done
  if (( delivered == 2 && st == 2 )); then
    ok "session framing: valid prefix is delivered before later corruption"
  else
    ng "session framing: delivered=$delivered terminal-status=$st"
  fi

  # Length parsing stays lexical until the declaration is known to fit a zsh
  # integer. The maximum representable declaration is a valid (incomplete)
  # shape here; its successor, wider decimals, and leading-zero spellings are
  # malformed immediately rather than waiting forever for impossible bytes.
  _zrush_netstring_take '9223372036854775807:'; local -i max_length_st=$?
  _zrush_netstring_take '9223372036854775808:x,'; local -i overflow_length_st=$?
  _zrush_netstring_take '999999999999999999999999999999:x,'; local -i wide_length_st=$?
  _zrush_netstring_take '09223372036854775807:x,'; local -i leading_zero_st=$?
  if (( max_length_st == 1 && overflow_length_st == 2 \
        && wide_length_st == 2 && leading_zero_st == 2 )); then
    ok "session framing: representable maximum is incomplete; overflow/noncanonical lengths are malformed"
  else
    ng "session framing: length statuses max=$max_length_st overflow=$overflow_length_st wide=$wide_length_st leading-zero=$leading_zero_st"
  fi

  # The real reader must turn that malformed parser status into the fatal
  # outer-response path without attempting an OS read.
  local saved_session_fail=${functions[_zrush_worker_session_fail]}
  typeset -g _zrt_session_failure=
  functions[_zrush_worker_session_fail]='_zrt_session_failure=$1; return 0'
  _zrush_worker_rx='9223372036854775808:x,'
  _zrush_worker_read async; local -i overflow_reader_st=$?
  functions[_zrush_worker_session_fail]=$saved_session_fail
  if (( overflow_reader_st == 1 )) \
     && [[ $_zrt_session_failure == 'malformed outer response' ]]; then
    ok "session framing: overflow is fatal in the worker reader"
  else
    ng "session framing: overflow reader status=$overflow_reader_st failure=${_zrt_session_failure:-<none>}"
  fi
  unset _zrt_session_failure

  # A handshake alone is not a successful terminal response and therefore
  # must not reset the consecutive-session failure streak. A request-level
  # error is terminal, clears its pending request, and does reset the streak.
  _zrush_worker_ready=0 _zrush_worker_failures=1 _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=1
  _zrush_netstring_take "$ready_frame"
  _zrush_worker_handle_message "$REPLY"
  local -i ready_kept_failures=$(( _zrush_worker_ready == 1 && _zrush_worker_failures == 1 ))
  if [[ $#reply == 2 && $reply[1] == user && $reply[2] == 'two words' ]]; then
    ok "shell namespace: decoding and receiving worker messages preserve the user's reply array"
  else
    ng "shell namespace: worker fields leaked into reply=${(qqqq)reply}"
  fi
  typeset -gA _zrush_worker_pending=( 41 plan )
  _zrush_netstring_take "$error_frame"
  _zrush_worker_handle_message "$REPLY"
  if (( ready_kept_failures && _zrush_worker_failures == 0 \
        && ! ${+_zrush_worker_pending[41]} && !_zrush_disabled )); then
    ok "worker lifecycle: handshake keeps failure streak; terminal error resets it"
  else
    ng "worker lifecycle: ready=$ready_kept_failures failures=$_zrush_worker_failures pending=${+_zrush_worker_pending[41]} disabled=$_zrush_disabled"
  fi

  # Only the synchronous history exchange sends a plan, so a well-formed plan
  # response that is not the one it waits for is consumed and must leave the
  # current plan alone.
  local -a empty_plan_fields=( '' 0 0 0 '0 0 0' '' )
  local stale_plan="${(pj:\0:)empty_plan_fields}"$'\0'
  _zrush_worker_ready=1 _zrush_worker_failures=1 _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=1
  typeset -gA _zrush_worker_pending=( 41 plan )
  _zrush_sync_target=0
  _zrush_plan_text=sentinel _zrush_plan_cp=sentinel-cp _zrush_plan_kind=history
  _zrush_plan_nlines=7 _zrush_plan_npos=0
  _zrush_plan_hl=() _zrush_plan_cells=() _zrush_plan_nav=() _zrush_plan_insert=()
  _zrush_encode_message ok 41 "$stale_plan"
  local stale_frame=$REPLY
  _zrush_netstring_take "$stale_frame"
  _zrush_worker_handle_message "$REPLY"
  if [[ $_zrush_plan_text == sentinel && $_zrush_plan_cp == sentinel-cp \
        && $_zrush_plan_kind == history ]] && (( _zrush_plan_nlines == 7 \
        && ! ${+_zrush_worker_pending[41]} && _zrush_worker_failures == 0 )); then
    ok "worker lifecycle: stale well-formed success is discarded"
  else
    ng "worker lifecycle: stale response changed current plan or remained pending"
  fi

  # A store's terminal response is consumed on its own: it carries no body and
  # never touches the plan the worker will deliver as an event
  # (cli-protocol.md "Requests and Responses").
  _zrush_worker_ready=1 _zrush_worker_failures=1 _zrush_enabled=1
  typeset -gA _zrush_worker_pending=( 50 'store live 50 7' )
  _zrush_input_gen=7
  _zrush_plan_text=store-sentinel _zrush_plan_nlines=7
  _zrush_encode_message ok 50 ''
  _zrush_netstring_take "$REPLY"
  _zrush_worker_handle_message "$REPLY"; local -i store_ok_st=$?
  if (( store_ok_st == 0 && ! ${+_zrush_worker_pending[50]} \
        && _zrush_worker_failures == 0 && _zrush_plan_nlines == 7 )) \
     && [[ $_zrush_plan_text == store-sentinel ]]; then
    ok "worker lifecycle: an empty-bodied store ok is terminal and leaves the plan alone"
  else
    ng "worker lifecycle: store ok status=$store_ok_st pending=${+_zrush_worker_pending[50]} failures=$_zrush_worker_failures plan=${(qqqq)_zrush_plan_text}"
  fi
  _zrush_plan_text= _zrush_plan_nlines=0

  # unknown-generation is a normal terminal error: it never fails the session
  # and nothing is replayed (cli-protocol.md "Response Validation and zsh-Side Application (Normative)").
  # Only the history menu's synchronous exchange sends a plan, so that is where
  # it lands -- as an exchange failure that starts no collection and leaves the
  # empty-word cache's latch alone (behavior.md "History Menu").
  local saved_start_collection=$functions[_zrush_start_collection]
  typeset -gi _zrt_collections=0
  functions[_zrush_start_collection]='(( ++_zrt_collections )); return 0'
  _zrush_worker_ready=1 _zrush_worker_failures=0 _zrush_worker_stopping=0
  _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=1
  typeset -gA _zrush_worker_pending=( 53 plan )
  _zrush_sync_target=53 _zrush_sync_done=0 _zrush_sync_ok=0
  _zrush_cc_fp=fingerprint _zrush_cc_time=$EPOCHSECONDS _zrush_cc_cand_gen=9
  _zrush_encode_message error 53 unknown-generation
  _zrush_netstring_take "$REPLY"
  _zrush_worker_handle_message "$REPLY"; local -i unknown_st=$?
  local -i sync_failed=$(( unknown_st == 0 && _zrush_sync_done == 1 && _zrush_sync_ok == 0 \
    && _zrt_collections == 0 && _zrush_worker_failures == 0 && !_zrush_worker_stopping \
    && ! ${+_zrush_worker_pending[53]} && _zrush_cc_cand_gen == 9 ))
  functions[_zrush_start_collection]=$saved_start_collection
  _zrush_sync_target=0 _zrush_sync_done=0 _zrush_sync_ok=0 _zrush_cc_cand_gen=0 _zrush_cc_fp=
  if (( sync_failed )); then
    ok "worker lifecycle: unknown-generation fails the sync exchange without collecting or replaying"
  else
    ng "worker lifecycle: unknown-generation sync outcome done=$_zrush_sync_done ok=$_zrush_sync_ok collections=$_zrt_collections failures=$_zrush_worker_failures"
  fi
  unset _zrt_collections

  # A buffer change invalidates the current input_generation before its
  # successor exists. An event for the old one must be dropped, and a Tab
  # pressed in that window belongs to the newer query: the stale event may not
  # settle it, while the successor's event may.
  local saved_send_input=$functions[_zrush_send_input]
  typeset -gi _zrt_notifications=0
  functions[_zrush_send_input]='(( ++_zrt_notifications )); _zrush_input_gen=99 _zrush_input_wait=event; return 0'
  _zrush_worker_ready=1 _zrush_worker_stopping=0
  _zrush_enabled=1 _zrush_disabled=0 _zrush_disable_reason=
  _zrush_input_gen=41 _zrush_input_wait=event _zrush_input_latched=0
  _zrush_last_buffer=old _zrush_last_cursor=0
  BUFFER=new LBUFFER=new CURSOR=3
  _zrush_plan_kind=none _zrush_completion_actions=() _zrush_selected=0
  ZRUSH_CFG_MIN_INPUT=0
  _zrush_line_pre_redraw
  local -i renotified=$(( _zrt_notifications == 1 && _zrush_input_gen == 99 ))
  _zrush_completion_actions=( tab '' )
  _zrush_encode_message plan-ready 41 "$stale_plan"
  _zrush_netstring_take "$REPLY"
  _zrush_worker_handle_message "$REPLY"
  local -i old_stayed_stale=0
  [[ $_zrush_plan_kind == none && $_zrush_input_wait == event && $_zrush_completion_actions[1] == tab ]] &&
    old_stayed_stale=1
  _zrush_encode_message plan-ready 99 "$stale_plan"
  _zrush_netstring_take "$REPLY"
  _zrush_worker_handle_message "$REPLY"
  functions[_zrush_send_input]=$saved_send_input
  if (( renotified && old_stayed_stale && !$#_zrush_completion_actions )) &&
     [[ $_zrush_plan_kind == compsys && -z $_zrush_input_wait ]]; then
    ok "worker lifecycle: a buffer change strands the old generation's event; its successor settles the pending Tab"
  else
    ng "worker lifecycle: renotified=$renotified old-stale=$old_stayed_stale kind=$_zrush_plan_kind queued=$#_zrush_completion_actions"
  fi
  unset _zrt_notifications
  _zrush_input_gen=0 _zrush_input_wait=

  # A second mismatch while automatic re-source is already in progress hits
  # the one-attempt guard and disables only the stale loaded generation.
  # Populate every active endpoint slot needed by a healthy stop. stdout is
  # already at EOF, so shutdown must raw-drain it before finalizing.
  _zrush_worker_ready=0 _zrush_worker_failures=0 _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=1
  _zrush_worker_warned=0 _zrush_build_warned=0 _zrush_worker_stopping=0
  _zrush_build_following=1 _zrush_stale_disabled=0
  local -i mismatch_rfd mismatch_wfd mismatch_control_fd mismatch_drain_fd
  exec {mismatch_rfd}< /dev/null
  exec {mismatch_wfd}> /dev/null
  exec {mismatch_control_fd}> /dev/null
  exec {mismatch_drain_fd}< /dev/null
  _zrush_worker_rfd=$mismatch_rfd _zrush_worker_wfd=$mismatch_wfd
  _zrush_worker_control_wfd=$mismatch_control_fd
  _zrush_worker_ack_fd=-1 _zrush_worker_drain_fd=$mismatch_drain_fd
  _zrush_encode_message incompatible cafebabe
  local mismatch_frame=$REPLY
  _zrush_netstring_take "$mismatch_frame"
  _zrush_worker_handle_message "$REPLY" 2>/dev/null
  if (( !_zrush_disabled && _zrush_stale_disabled && !_zrush_enabled \
        && _zrush_worker_failures == 0 && _zrush_build_warned \
        && _zrush_worker_rfd == -1 && _zrush_worker_wfd == -1 \
        && _zrush_worker_control_wfd == -1 && _zrush_worker_ack_fd == -1 \
        && _zrush_worker_drain_fd == -1 )) \
     && [[ ! -e /dev/fd/$mismatch_rfd && ! -e /dev/fd/$mismatch_wfd \
           && ! -e /dev/fd/$mismatch_control_fd \
           && ! -e /dev/fd/$mismatch_drain_fd ]]; then
    ok "worker lifecycle: repeated build mismatch trips the one-shot guard and closes every transport fd"
  else
    ng "worker lifecycle: mismatch state enabled=$_zrush_enabled disabled=$_zrush_disabled stale=$_zrush_stale_disabled failures=$_zrush_worker_failures warned=$_zrush_build_warned fds=$_zrush_worker_rfd,$_zrush_worker_wfd,$_zrush_worker_control_wfd,$_zrush_worker_ack_fd,$_zrush_worker_drain_fd"
  fi
  _zrush_build_following=0 _zrush_stale_disabled=0
  _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=0 _zrush_worker_warned=0 _zrush_build_warned=0

  # Two failed sessions without an intervening terminal response open the
  # circuit breaker. The user-facing notice latch remains set after the first
  # failure, while detailed reasons continue to be logged for both sessions.
  local saved_log=${ZRUSH_LOG:-}
  ZRUSH_LOG=$WORK/lifecycle.log
  _zrush_worker_failures=0 _zrush_worker_warned=0 _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=1
  _zrush_worker_rfd=-1 _zrush_worker_wfd=-1 _zrush_worker_control_wfd=-1
  _zrush_worker_session_fail fixture-first 2>/dev/null
  local -i first_failure_ok=$(( _zrush_worker_failures == 1 && _zrush_worker_warned \
    && !_zrush_disabled && _zrush_enabled ))
  local first_notice=$_zrush_notice
  _zrush_enabled=1
  _zrush_worker_session_fail fixture-second 2>/dev/null
  local lifecycle_log="$(<$ZRUSH_LOG)"
  if (( first_failure_ok && _zrush_worker_failures == 2 && _zrush_disabled \
        && !_zrush_enabled && _zrush_worker_warned )) \
     && [[ $first_notice == 'zrush: worker transport failed; retrying once' \
           && $_zrush_disable_reason == session-failure \
           && $_zrush_notice == 'zrush: worker disabled after repeated failures; source <(zrush init zsh) to retry' ]] \
     && [[ $lifecycle_log == *'fixture-first'* && $lifecycle_log == *'fixture-second'* \
           && $lifecycle_log == *'circuit breaker opened'* ]]; then
    ok "worker lifecycle: second consecutive session failure disables; warning latches once"
  else
    ng "worker lifecycle: breaker state/log mismatch"
  fi
  ZRUSH_LOG=$saved_log
  _zrush_worker_failures=0 _zrush_worker_warned=0 _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=0

  # ---------------- Empty-word collection cache latch ----------------
  # The latch is the worker session's, not the shell's: a lost session drops it
  # and the entry misses even while fingerprint and TTL are still good
  # (behavior.md "Candidate Reuse" / "Worker Lifecycle").
  zmodload -F zsh/stat b:zstat 2>/dev/null
  ZRUSH_LOG=$WORK/cache.log
  local -i cache_ok=1
  _zrush_query=
  _zrush_cc_subject || cache_ok=0
  # A widened word keeps its prefix, so only a line-start empty word is the
  # cache's subject; `sudo ` and `git ` collections use the live slot.
  _zrush_query='sudo '
  _zrush_cc_subject && cache_ok=0
  _zrush_query=
  _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0 _zrush_cc_staged=()
  _zrush_cc_check && cache_ok=0
  # Staging alone is not a latch: only the store's ok turns it into one.
  _zrush_cc_stage 300
  (( _zrush_cc_cand_gen == 0 )) || cache_ok=0
  _zrush_cc_check && cache_ok=0
  _zrush_cc_commit 300 12
  (( _zrush_cc_cand_gen == 12 && $#_zrush_cc_staged == 0 )) || cache_ok=0
  _zrush_cc_check || cache_ok=0
  _zrush_worker_failures=0 _zrush_worker_warned=0 _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=1
  _zrush_worker_rfd=-1 _zrush_worker_wfd=-1 _zrush_worker_control_wfd=-1
  _zrush_cc_stage 301
  _zrush_worker_session_fail latch-fixture 2>/dev/null
  (( _zrush_cc_cand_gen == 0 && $#_zrush_cc_staged == 0 )) || cache_ok=0
  _zrush_cc_check && cache_ok=0
  [[ -z $_zrush_cc_fp ]] || cache_ok=0
  if (( cache_ok )); then
    ok "cache latch: a session failure drops the latch and turns a live entry into a miss"
  else
    ng "cache latch: subject/latch state fp=${(qqqq)_zrush_cc_fp} generation=$_zrush_cc_cand_gen"
  fi
  ZRUSH_LOG=$saved_log
  _zrush_query= _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0
  _zrush_worker_failures=0 _zrush_worker_warned=0 _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=0

  source $HERE/lib/worker-session.zsh || { out "FATAL: cannot load worker session fixture"; exit 1 }
  local -i wire_fd
  exec {wire_fd}< /dev/null || { out "FATAL: cannot open fixture fd"; exit 1 }
  {
    () {
      # ---------------- Request wiring (observed on the outbound queue) ----------------
      ZRUSH_CFG_MODE=prefix ZRUSH_CFG_SMART_CASE=false ZRUSH_CFG_MAX_LINES=10
      ZRUSH_CFG_TRAILING_SPACE=true ZRUSH_CFG_MIN_INPUT=0 ZRUSH_CFG_HISTORY_LIMIT=1234
      ZRUSH_CFG_DELAY_MS=30
      LINES=11 COLUMNS=80
      BUFFER=g LBUFFER=g RBUFFER= CURSOR=1
      local -a sf=() pf=() hf=()
      local store_id=

      # A cache hit collects nothing and stores nothing: it names the latched
      # generation on the notification and lets the worker answer from the slot it
      # already holds. A candidate_generation=0 regression here would recollect the
      # heaviest case on every prompt; a lost latched flag would leave a dead latch
      # in place and false-hit forever.
      wire_reset $wire_fd
      _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0 _zrush_cc_staged=()
      _zrush_cc_stage 400
      _zrush_cc_commit 400 7
      local -i hit_wire=1
      _zrush_notify_input 2>/dev/null
      (( $#_zrush_worker_txq == 1 )) || hit_wire=0
      if wire_fields "$_zrush_worker_txq[1]"; then
        hf=( "${(@)REPLY_FIELDS}" )
        (( $#hf == 14 )) || hit_wire=0
        [[ $hf[1] == input && $hf[3] == 7 && $hf[4] == 30 ]] || hit_wire=0
        (( $hf[2] == _zrush_input_gen )) || hit_wire=0
      else
        hit_wire=0
      fi
      [[ $_zrush_input_latched == 1 && $_zrush_input_wait == event ]] || hit_wire=0
      (( _zrush_cc_cand_gen == 7 && $#_zrush_cc_staged == 0 )) || hit_wire=0
      # A miss names the reserved 0 instead, and the notification is not latch-backed.
      _zrush_cc_invalidate
      wire_reset $wire_fd
      _zrush_notify_input 2>/dev/null
      if wire_fields "$_zrush_worker_txq[1]"; then
        hf=( "${(@)REPLY_FIELDS}" )
        [[ $hf[1] == input && $hf[3] == 0 ]] || hit_wire=0
      else
        hit_wire=0
      fi
      (( _zrush_input_latched == 0 )) || hit_wire=0
      if (( hit_wire )); then
        ok "request wiring: a cache hit names the latched generation on the notification and stores nothing"
      else
        ng "request wiring: cache notification queued ${#_zrush_worker_txq} frame(s) ${(qqqq)_zrush_worker_txq}"
      fi

      local -i store_wire=1
      # A finished empty-word capture: one store into the cache slot, bound to the
      # input_generation whose capture-required asked for it, with nothing pipelined
      # behind it -- the worker answers an accepted store with the plan-ready for
      # that same input. The latch follows only once that store answers ok.
      wire_reset $wire_fd
      _zrush_input_gen=7 _zrush_collect_gen=7
      _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0 _zrush_cc_staged=()
      _zrush_query= _zrush_fuzzy= _zrush_buf=$'b\1\0w\1ls\0'
      _zrush_finalize
      (( $#_zrush_worker_txq == 1 )) || store_wire=0
      wire_fields "$_zrush_worker_txq[1]" && sf=( "${(@)REPLY_FIELDS}" ) || store_wire=0
      (( $#sf == 6 )) || store_wire=0
      [[ $sf[1] == store && $sf[3] == cache && $sf[5] == 7 && $sf[6] == $'b\1\0w\1ls\0' ]] || store_wire=0
      store_id=$sf[2]
      [[ ${_zrush_worker_pending[$store_id]} == "store cache $sf[4] 7" ]] || store_wire=0
      (( ${+_zrush_cc_staged[$store_id]} && _zrush_cc_cand_gen == 0 )) || store_wire=0
      _zrush_encode_message ok $store_id ''
      _zrush_netstring_take "$REPLY"
      _zrush_worker_handle_message "$REPLY"
      (( _zrush_cc_cand_gen == $sf[4] && $#_zrush_cc_staged == 0 )) || store_wire=0

      # A capture answers the generation it was started for, not whatever is current
      # when it finishes. Once that generation is invalidated -- or replaced by a
      # newer one -- there is nothing left for it to answer and no store goes out at
      # all: every store carries a binding.
      wire_reset $wire_fd
      _zrush_collect_gen=7 _zrush_input_gen=0
      _zrush_query= _zrush_fuzzy= _zrush_buf=$'b\1\0w\1ls\0'
      _zrush_finalize
      (( $#_zrush_worker_txq == 0 && $#_zrush_cc_staged == 0 && _zrush_collect_gen == 0 )) || store_wire=0
      wire_reset $wire_fd
      _zrush_collect_gen=7 _zrush_input_gen=8
      _zrush_query= _zrush_fuzzy= _zrush_buf=$'b\1\0w\1ls\0'
      _zrush_finalize
      (( $#_zrush_worker_txq == 0 && $#_zrush_cc_staged == 0 )) || store_wire=0

      # A store that ends in error changed no slot, so no latch may appear.
      wire_reset $wire_fd
      _zrush_input_gen=7 _zrush_collect_gen=7
      _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0
      _zrush_query= _zrush_fuzzy= _zrush_buf=$'b\1\0w\1ls\0'
      _zrush_finalize
      wire_fields "$_zrush_worker_txq[1]" && sf=( "${(@)REPLY_FIELDS}" ) || store_wire=0
      _zrush_encode_message error $sf[2] invalid-payload
      _zrush_netstring_take "$REPLY"
      _zrush_worker_handle_message "$REPLY"
      (( _zrush_cc_cand_gen == 0 && $#_zrush_cc_staged == 0 )) || store_wire=0

      # A widened word that keeps a prefix is not the cache's subject, and neither
      # is a capture that came back empty: both take the live slot and leave an
      # existing latch alone.
      wire_reset $wire_fd
      _zrush_input_gen=7 _zrush_collect_gen=7
      _zrush_cc_cand_gen=5 _zrush_cc_fp=keep _zrush_cc_time=$EPOCHSECONDS
      _zrush_query='git ' _zrush_fuzzy=lo _zrush_buf=$'b\1\0w\1log\0'
      _zrush_finalize
      wire_fields "$_zrush_worker_txq[1]" && sf=( "${(@)REPLY_FIELDS}" ) || store_wire=0
      [[ $sf[1] == store && $sf[3] == live ]] || store_wire=0
      (( $#_zrush_cc_staged == 0 )) || store_wire=0
      _zrush_encode_message ok $sf[2] ''
      _zrush_netstring_take "$REPLY"
      _zrush_worker_handle_message "$REPLY"
      (( _zrush_cc_cand_gen == 5 )) || store_wire=0
      wire_reset $wire_fd
      _zrush_input_gen=7 _zrush_collect_gen=7
      _zrush_query= _zrush_fuzzy= _zrush_buf=
      _zrush_finalize
      wire_fields "$_zrush_worker_txq[1]" && sf=( "${(@)REPLY_FIELDS}" ) || store_wire=0
      [[ $sf[1] == store && $sf[3] == live && -z $sf[6] ]] || store_wire=0
      (( $#_zrush_cc_staged == 0 && _zrush_cc_cand_gen == 5 )) || store_wire=0
      if (( store_wire )); then
        ok "request wiring: the slot follows the cache's subject and only a store ok takes the latch"
      else
        ng "request wiring: finalize store/plan pair or latch commit mismatch"
      fi

      # See docs/internal/specs/behavior.md "Candidate Reuse".
      local outcome= reuse_id= reuse_generation=
      local -i reuse_wire=1
      for outcome in ok changed invalid-payload superseded; do
        wire_reset $wire_fd
        BUFFER='git che' LBUFFER=$BUFFER CURSOR=$#BUFFER
        _zrush_notify_input
        _zrush_worker_txq=()
        _zrush_collect_gen=$_zrush_input_gen _zrush_buf=
        _zrush_finalize
        wire_fields "$_zrush_worker_txq[1]" && sf=( "${(@)REPLY_FIELDS}" ) || reuse_wire=0
        reuse_id=$sf[2] reuse_generation=$sf[4]
        [[ $sf[3] == live && -z $sf[6] ]] || reuse_wire=0
        (( _zrush_reuse_gen == 0 && ${+_zrush_reuse_staged[$reuse_id]} )) || reuse_wire=0
        if [[ $outcome == changed ]]; then
          BUFFER='git checkout ' LBUFFER=$BUFFER CURSOR=$#BUFFER
          _zrush_notify_input
          BUFFER='git che' LBUFFER=$BUFFER CURSOR=$#BUFFER
          _zrush_notify_input
        fi
        if [[ $outcome == ok || $outcome == changed ]]; then
          _zrush_encode_message ok $reuse_id ''
        else
          _zrush_encode_message error $reuse_id $outcome
        fi
        _zrush_netstring_take "$REPLY"
        _zrush_worker_handle_message "$REPLY"
        _zrush_worker_txq=()
        BUFFER='git chec' LBUFFER=$BUFFER CURSOR=$#BUFFER
        _zrush_notify_input
        wire_fields "$_zrush_worker_txq[1]" && hf=( "${(@)REPLY_FIELDS}" ) || reuse_wire=0
        if [[ $outcome == ok ]]; then
          [[ $hf[3] == $reuse_generation ]] || reuse_wire=0
        else
          [[ $hf[3] == 0 ]] || reuse_wire=0
        fi
        (( $#_zrush_reuse_staged == 0 )) || reuse_wire=0
      done
      LBUFFER=
      if (( reuse_wire )); then
        ok "candidate reuse: empty live payload requires ok; a late ok cannot restore a departed key"
      else
        ng "candidate reuse: staged live generation or invalidation mismatch"
      fi

      # ---- History index requests, observed on the same outbound queue ----
      # The index is generation-addressed like a slot, but it is written by its own
      # two kinds and read by the history-only plan
      # (cli-protocol.md "Requests and Responses" / "history profile").
      local -i hist_wire=1
      local -i snap_gen=0 ev=0
      wire_reset $wire_fd
      _zrush_hist_reset
      _zrush_request_history history-snapshot $'b\1\0w\1ls\2n\17\0' || hist_wire=0
      snap_gen=$REPLY
      wire_fields "$_zrush_worker_txq[1]" && sf=( "${(@)REPLY_FIELDS}" ) || hist_wire=0
      (( $#sf == 4 )) || hist_wire=0
      [[ $sf[1] == history-snapshot && $sf[3] == $snap_gen && $sf[4] == $'b\1\0w\1ls\2n\17\0' ]] || hist_wire=0
      [[ ${_zrush_worker_pending[$sf[2]]} == "history-snapshot $snap_gen" ]] || hist_wire=0
      # The query behind it: the whole buffer as the query, the configured
      # history_limit, and the initial window and selection.
      _zrush_request_plan $snap_gen 'ls -l' 0 1 || hist_wire=0
      wire_fields "$_zrush_worker_txq[2]" && pf=( "${(@)REPLY_FIELDS}" ) || hist_wire=0
      (( $#pf == 11 )) || hist_wire=0
      [[ $pf[1] == plan && $pf[3] == $snap_gen && $pf[4] == 'ls -l' \
         && $pf[9] == 1234 && $pf[10] == 0 && $pf[11] == 1 ]] || hist_wire=0
      [[ ${_zrush_worker_pending[$pf[2]]} == plan ]] || hist_wire=0
      _zrush_request_plan $snap_gen 'ls -l' 3 5 || hist_wire=0
      wire_fields "$_zrush_worker_txq[3]" && pf=( "${(@)REPLY_FIELDS}" ) || hist_wire=0
      (( $#pf == 11 && pf[10] == 3 && pf[11] == 5 )) || hist_wire=0
      if (( hist_wire )); then
        ok "history wiring: a snapshot frame and the history plan that reads it back"
      else
        ng "history wiring: snapshot/query frames ${(qqqq)_zrush_worker_txq}"
      fi

      # The per-prompt update: one append for the event that follows the head, with
      # the latch and the Level B baseline moving optimistically with the enqueue.
      # `print -s` leaves its newest entry as the current event, so the second push
      # is what makes the first one the newest entry `$history` shows -- the one a
      # precmd would reconcile.
      print -sr -- 'echo wiring-event'
      print -sr -- 'echo wiring-current'
      local -i update_wire=1
      wire_reset $wire_fd
      ev=$(( HISTCMD - 1 ))
      _zrush_hist_latch 40 $(( ev - 1 )) 0 0
      _zrush_hist_unacked=0
      _zrush_hist_reconcile
      (( $#_zrush_worker_txq == 1 )) || update_wire=0
      wire_fields "$_zrush_worker_txq[1]" && sf=( "${(@)REPLY_FIELDS}" ) || update_wire=0
      (( $#sf == 4 )) || update_wire=0
      [[ $sf[1] == history-append && $sf[4] == b$'\1'$'\0'w$'\1'"$history[$ev]"$'\2'n$'\1'"$ev"$'\0' ]] ||
        update_wire=0
      [[ ${_zrush_worker_pending[$sf[2]]} == "history-append $sf[3]" ]] || update_wire=0
      (( _zrush_hist_gen == $sf[3] && _zrush_hist_head == ev && _zrush_hist_count == $#history \
         && _zrush_hist_tail == ev && _zrush_hist_unacked == 1 )) || update_wire=0
      # A prompt that added nothing sends nothing.
      _zrush_hist_reconcile
      (( $#_zrush_worker_txq == 1 )) || update_wire=0
      # The append's terminal response retires it from the unacked bound.
      _zrush_worker_ready=1
      _zrush_encode_message ok $sf[2] ''
      _zrush_netstring_take "$REPLY"
      _zrush_worker_handle_message "$REPLY"
      (( _zrush_hist_unacked == 0 && _zrush_hist_gen == $sf[3] )) || update_wire=0
      if (( update_wire )); then
        ok "history wiring: one append per new event, latched at enqueue"
      else
        ng "history wiring: append frames ${(qqqq)_zrush_worker_txq} gen=$_zrush_hist_gen head=$_zrush_hist_head unacked=$_zrush_hist_unacked"
      fi

      # What the update path refuses to do: send for a discontinuity, send past the
      # unacked bound, send without a worker (which would defeat lazy start), and
      # send for an event the sender excludes -- the last one still advancing head
      # and the baseline, so the exclusion is not a permanent discontinuity.
      local -i quiet_wire=1
      wire_reset $wire_fd
      _zrush_hist_latch 40 $(( HISTCMD - 5 )) 0 0
      _zrush_hist_reconcile
      (( $#_zrush_worker_txq == 0 && _zrush_hist_gen == 0 )) || quiet_wire=0
      wire_reset $wire_fd
      _zrush_hist_latch 41 $(( HISTCMD - 2 )) 0 0
      _zrush_hist_unacked=$_ZRUSH_HIST_MAX_UNACKED
      _zrush_hist_reconcile
      (( $#_zrush_worker_txq == 0 && _zrush_hist_gen == 0 )) || quiet_wire=0
      wire_reset $wire_fd
      _zrush_worker_rfd=-1
      _zrush_hist_latch 42 $(( HISTCMD - 2 )) 0 0
      _zrush_hist_unacked=0
      _zrush_hist_reconcile
      (( $#_zrush_worker_txq == 0 && _zrush_hist_gen == 42 && _zrush_hist_head == HISTCMD - 2 )) || quiet_wire=0
      print -sr -- $'ctl\1x'
      print -sr -- 'sentinel-after-ctl'
      wire_reset $wire_fd
      _zrush_hist_latch 43 $(( HISTCMD - 2 )) $(( $#history - 1 )) $ev
      _zrush_hist_unacked=0
      _zrush_hist_reconcile
      (( $#_zrush_worker_txq == 0 && _zrush_hist_gen == 43 && _zrush_hist_head == HISTCMD - 1 \
         && _zrush_hist_count == $#history && _zrush_hist_tail == ev && _zrush_hist_unacked == 0 )) || quiet_wire=0
      local -i prior_count
      for prior_count in $#history $(( $#history + 1 )); do
        _zrush_hist_latch 44 $(( HISTCMD - 2 )) $prior_count $ev
        _zrush_hist_reconcile
        (( $#_zrush_worker_txq == 0 && _zrush_hist_gen == 0 && _zrush_hist_tail == 0 )) || quiet_wire=0
      done
      if (( quiet_wire )); then
        ok "history wiring: no frame for a discontinuity, a deletion, a full queue, an absent worker or an excluded event"
      else
        ng "history wiring: silent-update cases queued ${#_zrush_worker_txq} frame(s) gen=$_zrush_hist_gen head=$_zrush_hist_head"
      fi

      # unknown-generation on either write kind or on the history plan drops the
      # index latch
      # (behavior.md "Worker Lifecycle").
      local -i unknown_wire=1
      local kind
      for kind in history-snapshot history-append plan; do
        wire_reset $wire_fd
        _zrush_worker_ready=1
        _zrush_hist_latch 50 5 5 1
        if [[ $kind == plan ]]; then
          _zrush_worker_pending=( 900 plan )
        else
          _zrush_worker_pending=( 900 "$kind 50" )
        fi
        _zrush_encode_message error 900 unknown-generation
        _zrush_netstring_take "$REPLY"
        _zrush_worker_handle_message "$REPLY"
        (( _zrush_hist_gen == 0 )) || unknown_wire=0
      done
      wire_reset $wire_fd
      _zrush_worker_ready=1
      _zrush_hist_latch 50 5 5 1
      _zrush_worker_pending=( 901 'store live 60 7' )
      _zrush_encode_message error 901 unknown-generation
      _zrush_netstring_take "$REPLY"
      _zrush_worker_handle_message "$REPLY"
      (( _zrush_hist_gen == 50 )) || unknown_wire=0
      if (( unknown_wire )); then
        ok "history wiring: unknown-generation on a history request or query drops the index latch, a store's does not"
      else
        ng "history wiring: index latch after unknown-generation gen=$_zrush_hist_gen"
      fi
      _zrush_hist_reset
    }

    () {
      # ---- Worker startup ----
      local saved_start_for_exhaustion=$functions[_zrush_worker_start]
      local saved_fail_for_exhaustion=$functions[_zrush_worker_session_fail]
      local -i saved_request_seq=$_zrush_request_seq
      typeset -gi _zrt_startup_session_failures=0
      functions[_zrush_worker_start]='_zrush_next_seq _zrush_request_seq request_id'
      functions[_zrush_worker_session_fail]='(( ++_zrt_startup_session_failures )); return 1'
      wire_reset $wire_fd
      _zrush_worker_rfd=-1 _zrush_request_seq=9223372036854775807
      _zrush_worker_ensure_session
      local -i exhaustion_st=$?
      local -i exhaustion_wire=1
      (( exhaustion_st == 1 && _zrush_disabled && _zrush_worker_failures == 0 \
         && _zrt_startup_session_failures == 0 )) || exhaustion_wire=0
      [[ $_zrush_disable_reason == policy ]] || exhaustion_wire=0
      functions[_zrush_worker_start]=$saved_start_for_exhaustion
      functions[_zrush_worker_session_fail]=$saved_fail_for_exhaustion
      _zrush_request_seq=$saved_request_seq
      unset _zrt_startup_session_failures
      if (( exhaustion_wire )); then
        ok "worker startup: bootstrap request-id exhaustion remains a policy disable"
      else
        ng "worker startup: bootstrap request-id exhaustion was reclassified as a session failure"
      fi
    }

    () {
      local saved_session_fail_ev=$functions[_zrush_worker_session_fail]
      local _zrt_event_failure=
      functions[_zrush_worker_session_fail]='_zrt_event_failure=$1; return 1'
      {
        # A decoration event updates the buffer highlight group without answering
        # the input it names. A malformed body ends the session only for the
        # current generation.
        local -i syn_event_wire=1
        wire_reset $wire_fd
        BUFFER=ls region_highlight=() _zrush_rh=() _zrush_rh_sel= _zrush_rh_syn=()
        _zrush_syn_hl=() _zrush_syn_gen=0 _zrush_hl_memo=
        ZRUSH_CFG_SYNTAX_HL_COMMAND=fg=green
        _zrush_input_gen=7 _zrush_input_wait=event
        _zrush_encode_message syntax-highlight 7 $'1\0command 0 2\0'
        event_deliver "$REPLY"; (( $? == 0 )) || syn_event_wire=0
        [[ "${(j:|:)_zrush_rh_syn}" == '0 2 fg=green' && -z $_zrt_event_failure ]] || syn_event_wire=0
        [[ $_zrush_syn_gen == 7 && $_zrush_input_wait == event ]] || syn_event_wire=0
        # Another generation's event is dropped before its body is parsed: bytes that
        # are fatal for the current generation change nothing here.
        _zrush_input_gen=8
        _zrush_encode_message syntax-highlight 7 'not a highlight body'
        event_deliver "$REPLY"; (( $? == 0 )) || syn_event_wire=0
        [[ -z $_zrt_event_failure && "${(j:|:)_zrush_rh_syn}" == '0 2 fg=green' ]] || syn_event_wire=0
        (( _zrush_syn_gen == 7 )) || syn_event_wire=0
        # The same bytes for the current generation are a session failure.
        _zrush_input_gen=7
        _zrush_encode_message syntax-highlight 7 'not a highlight body'
        event_deliver "$REPLY"
        [[ $_zrt_event_failure == 'malformed buffer highlight input_generation=7' ]] || syn_event_wire=0
        _zrt_event_failure=
        # And so is a shape violation, which has no in-band error either.
        _zrush_encode_message syntax-highlight 7
        event_deliver "$REPLY"
        [[ $_zrt_event_failure == 'invalid syntax-highlight field count' ]] || syn_event_wire=0
        _zrt_event_failure=
        if (( syn_event_wire )); then
          ok "buffer highlight events: applied without answering the input, stale dropped unparsed, malformed fatal"
        else
          ng "buffer highlight events: syn=${(qqqq)${(j:|:)_zrush_rh_syn}} gen=$_zrush_syn_gen wait=$_zrush_input_wait failure=${_zrt_event_failure:-<none>}"
        fi
        BUFFER= region_highlight=() _zrush_rh_syn=() _zrush_syn_hl=() _zrush_syn_gen=0
        ZRUSH_CFG_SYNTAX_HL_COMMAND=
      } always {
        functions[_zrush_worker_session_fail]=$saved_session_fail_ev
      }
    }

    () {
      local -a hf=()
      # Queue discipline: a newer notification replaces the notification frames the
      # older one left unhanded, invalidation removes them, and request frames are
      # never touched (behavior.md "Worker Lifecycle").
      local -i queue_wire=1
      wire_reset $wire_fd
      _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0 _zrush_cc_staged=()
      BUFFER=g LBUFFER=g CURSOR=1
      _zrush_query= _zrush_fuzzy=
      _zrush_request_store live $'b\1\0' 5 >/dev/null
      local request_frame=$_zrush_worker_txq[1]
      _zrush_notify_input 2>/dev/null
      local -i first_gen=$_zrush_input_gen
      _zrush_send_flush 2>/dev/null
      (( $#_zrush_worker_txq == 3 )) || queue_wire=0
      _zrush_notify_input 2>/dev/null
      (( $#_zrush_worker_txq == 2 && _zrush_input_gen == first_gen + 1 )) || queue_wire=0
      [[ $_zrush_worker_txq[1] == $request_frame ]] || queue_wire=0
      if wire_fields "$_zrush_worker_txq[2]"; then
        hf=( "${(@)REPLY_FIELDS}" )
        [[ $hf[1] == input && $hf[2] == $_zrush_input_gen ]] || queue_wire=0
      else
        queue_wire=0
      fi
      _zrush_input_invalidate
      (( $#_zrush_worker_txq == 1 && _zrush_input_gen == 0 && !$#_zrush_input_wait )) || queue_wire=0
      [[ $_zrush_worker_txq[1] == $request_frame ]] || queue_wire=0
      if (( queue_wire )); then
        ok "outbound queue: a newer notification replaces unhanded ones, invalidation removes them, requests stay"
      else
        ng "outbound queue: ${#_zrush_worker_txq} frame(s) left ${(qqqq)_zrush_worker_txq}"
      fi

      # The suppression rules are judged where the notification would be made: a
      # blank buffer, a current word under min-input, and unprocessed key input all
      # invalidate the current generation and produce no notification at all
      # (behavior.md "Candidate Collection"). Only the first two also clear the listing; input
      # pressure merely defers, so what is showing stays until a result replaces it.
      local -i suppress_wire=1
      _zrush_encode_message input 7 0 30 /tmp gi typo true 10 79 true gi false true
      local queued_input=$REPLY why=
      for why in blank min-input pressure; do
        wire_reset $wire_fd
        _zrush_enabled=1 _zrush_disabled=0 _zrush_disable_reason=
        _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0 _zrush_cc_staged=()
        ZRUSH_CFG_MIN_INPUT=0
        _zrush_plan_kind=compsys _zrush_plan_nlines=2 _zrush_plan_npos=1 _zrush_listing=1
        _zrush_last_buffer=old _zrush_last_cursor=0
        _zrush_input_gen=41 _zrush_input_wait=event
        _zrush_reuse_query='git ' _zrush_reuse_cwd=$PWD _zrush_reuse_gen=7
        _zrush_worker_txq=( "$queued_input" )   # the old generation's unhanded frame
        case $why in
          blank)     BUFFER='   ' LBUFFER='   ' CURSOR=3 ;;
          min-input) BUFFER=ab LBUFFER=ab CURSOR=2; ZRUSH_CFG_MIN_INPUT=3 ;;
          pressure)  BUFFER=ab LBUFFER=ab CURSOR=2; typeset -g PENDING=1 ;;
        esac
        _zrush_line_pre_redraw
        (( $#_zrush_worker_txq == 0 )) || suppress_wire=0
        (( _zrush_input_gen == 0 )) || suppress_wire=0
        (( _zrush_reuse_gen == 0 )) || suppress_wire=0
        if [[ $why == pressure ]]; then
          (( _zrush_plan_nlines == 2 && _zrush_listing == 1 )) || suppress_wire=0
          [[ $_zrush_plan_kind == compsys && $_zrush_input_wait == deferred ]] || suppress_wire=0
          _zrush_action_tab
          PENDING=0
          [[ $_zrush_input_wait == event && $_zrush_completion_actions[1] == tab ]] &&
            (( !_zrush_selected && $#_zrush_worker_txq == 2 )) &&
            wire_fields "$_zrush_worker_txq[1]" && [[ $REPLY_FIELDS[1] == input && $REPLY_FIELDS[6] == ab ]] &&
            wire_fields "$_zrush_worker_txq[2]" && [[ $REPLY_FIELDS[1] == flush && $REPLY_FIELDS[2] == $_zrush_input_gen ]] ||
            suppress_wire=0
        else
          (( _zrush_plan_nlines == 0 && _zrush_plan_npos == 0 && !_zrush_listing )) || suppress_wire=0
          [[ $_zrush_plan_kind == none && -z $_zrush_input_wait ]] || suppress_wire=0
        fi
      done
      # The same change with none of the three in the way does make one.
      wire_reset $wire_fd
      _zrush_enabled=1 ZRUSH_CFG_MIN_INPUT=0
      _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0
      _zrush_last_buffer=old _zrush_last_cursor=0
      BUFFER=ab LBUFFER=ab CURSOR=2
      _zrush_line_pre_redraw
      (( $#_zrush_worker_txq == 1 && _zrush_input_gen > 0 )) && [[ $_zrush_input_wait == event ]] ||
        suppress_wire=0
      if wire_fields "${_zrush_worker_txq[1]:-}"; then
        hf=( "${(@)REPLY_FIELDS}" )
        [[ $hf[1] == input && $hf[2] == $_zrush_input_gen ]] || suppress_wire=0
      else
        suppress_wire=0
      fi
      if (( suppress_wire )); then
        ok "suppression: only input pressure allows Tab to send the deferred input and flush"
      else
        ng "suppression: ${#_zrush_worker_txq} frame(s) queued gen=$_zrush_input_gen reuse=$_zrush_reuse_gen wait=$_zrush_input_wait L=$_zrush_plan_nlines kind=$_zrush_plan_kind"
      fi
      ZRUSH_CFG_MIN_INPUT=0

      # min-input with the decoration on is the one suppression that still
      # notifies: the listing goes as before, but a decoration-only notification is
      # made so colouring starts at the first character (behavior.md "Candidate
      # Collection"). It carries the whole buffer, names candidate_generation 0
      # without consulting the cache latch, and is never pending.
      local -i decor_wire=1
      wire_reset $wire_fd
      _zrush_enabled=1 _zrush_disabled=0 _zrush_disable_reason=
      _zrush_cc_fp=fingerprint _zrush_cc_time=$EPOCHSECONDS _zrush_cc_cand_gen=41
      ZRUSH_CFG_MIN_INPUT=3 ZRUSH_CFG_SYNTAX_ENABLED=true
      _zrush_plan_kind=compsys _zrush_plan_nlines=2 _zrush_plan_npos=1 _zrush_listing=1
      _zrush_last_buffer=old _zrush_last_cursor=0
      BUFFER=ab LBUFFER=ab CURSOR=2
      _zrush_line_pre_redraw
      ZRUSH_CFG_MIN_INPUT=0 ZRUSH_CFG_SYNTAX_ENABLED=
      (( $#_zrush_worker_txq == 1 && _zrush_input_gen > 0 )) || decor_wire=0
      (( _zrush_input_decor == 1 && !$#_zrush_input_wait && _zrush_input_latched == 0 )) ||
        decor_wire=0
      (( _zrush_plan_nlines == 0 && _zrush_plan_npos == 0 && !_zrush_listing )) || decor_wire=0
      [[ $_zrush_plan_kind == none ]] || decor_wire=0
      if wire_fields "${_zrush_worker_txq[1]:-}"; then
        hf=( "${(@)REPLY_FIELDS}" )
        [[ $hf[1] == input && $hf[2] == $_zrush_input_gen && $hf[3] == 0 && $hf[12] == ab ]] ||
          decor_wire=0
      else
        decor_wire=0
      fi
      (( _zrush_cc_cand_gen == 41 )) || decor_wire=0
      if (( decor_wire )); then
        ok "min-input with decoration on: a decoration-only notification carrying the buffer"
      else
        ng "min-input with decoration on: ${#_zrush_worker_txq} frame(s) queued gen=$_zrush_input_gen decor=$_zrush_input_decor wait=$_zrush_input_wait latch=$_zrush_cc_cand_gen kind=$_zrush_plan_kind"
      fi
      _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0

      # Exercise the direct send in behavior.md "Line-Finish Settle".
      wire_reset $wire_fd
      local saved_wait=$functions[_zrush_worker_wait]
      functions[_zrush_worker_wait]='return 1'
      {
        ZRUSH_CFG_SYNTAX_ENABLED=true
        BUFFER='ls dir/file' LBUFFER=$BUFFER CURSOR=$#BUFFER
        _zrush_syn_settle
        if (( $#_zrush_worker_txq == 1 && _zrush_input_decor && !$#_zrush_input_wait )) &&
            wire_fields "$_zrush_worker_txq[1]" &&
            [[ $REPLY_FIELDS[1] == input && $REPLY_FIELDS[3] == 0 && $REPLY_FIELDS[6] == file && $REPLY_FIELDS[12] == "$BUFFER" ]]; then
          ok "line finish: a deferred input uses the current query and buffer for decoration"
        else
          ng "line finish: missing or incorrect decoration-only input"
        fi
      } always {
        functions[_zrush_worker_wait]=$saved_wait
        ZRUSH_CFG_SYNTAX_ENABLED=
      }
    }
  } always {
    _zrush_worker_rfd=-1 _zrush_worker_ack_fd=-1
    exec {wire_fd}<&-
  }

  # ---------------- History snapshot sender ----------------
  # The bootstrap payload is the whole in-memory history, newest first, with no
  # dedup and no `[history].limit` slicing: both moved to the worker's query
  # (cli-protocol.md "history profile"). What the sender still owes is the
  # record shape, the newest-first order, the real event numbers, the wholesale
  # exclusion of empty/framing-byte lines, and the byte ceiling's record-boundary
  # cut.
  # `print -s` leaves its newest entry as the current event until another entry
  # is pushed, so the final sentinel makes "newest" visible without itself
  # entering the `$history` view the payload is built from.
  print -sr -- 'oldest'
  print -sr -- 'dup'
  print -sr -- 'dup'
  print -sr -- 'newest'
  print -sr -- $'bad\1line'
  print -sr -- 'sentinel-not-visible'
  # A limit small enough to slice the payload if anything still honored it.
  ZRUSH_CFG_HISTORY_LIMIT=1
  _zrush_history_snapshot_payload
  local history_payload=$REPLY
  local -i snap_head=$REPLY_HEAD snap_count=$REPLY_COUNT snap_tail=$REPLY_TAIL
  local -a history_records=( "${(@0)${history_payload%$'\0'}}" )
  local -i history_ok=1
  local -a lines=() events=()
  local record line event
  [[ $history_records[1] == b$'\1' ]] || history_ok=0
  for record in "${(@)history_records[2,-1]}"; do
    line=${record%%$'\2'*}
    event=${record#*$'\2'}
    [[ $line == w$'\1'* && $event == n$'\1'<-> ]] \
      || { history_ok=0; continue }
    lines+=( "${line#w$'\1'}" )
    events+=( "${event#n$'\1'}" )
  done
  # Every record pairs a real event number with the line stored under it, the
  # walk is newest first, the framing-byte and blank lines are gone whole, and
  # the duplicate is NOT collapsed.
  local -i i
  for (( i = 1; i <= $#lines; i++ )); do
    [[ $history[$events[i]] == "$lines[i]" ]] || history_ok=0
    (( i == 1 )) || (( events[i] < events[i-1] )) || history_ok=0
  done
  [[ ${(j:|:)lines[1,4]} == 'newest|dup|dup|oldest' ]] || history_ok=0
  # The head a snapshot establishes is HISTCMD - 1 as observed at synthesis --
  # not the newest event that reached the payload, which the sentinel and the
  # excluded line both push away from it.
  (( snap_head == HISTCMD - 1 && snap_head > events[1] )) || history_ok=0
  (( snap_count == $#history && snap_tail == events[-1] )) || history_ok=0
  if (( history_ok )); then
    ok "history snapshot: newest-first records with real event numbers, no dedup, no limit slicing"
  else
    ng "history snapshot: unexpected records (head=$snap_head count=$snap_count): ${(qqqq)history_payload}"
  fi

  # The exclusion rule itself: empty lines and lines carrying a framing byte go
  # whole; every other control byte travels raw and is the display's problem
  # (cli-protocol.md "history profile").
  local -i excl_ok=1
  _zrush_hist_excluded '' || excl_ok=0
  _zrush_hist_excluded $'a\0b' || excl_ok=0
  _zrush_hist_excluded $'a\1b' || excl_ok=0
  _zrush_hist_excluded $'a\2b' || excl_ok=0
  _zrush_hist_excluded 'plain line' && excl_ok=0
  _zrush_hist_excluded $'esc\e[0m tab\t cr\r' && excl_ok=0
  if (( excl_ok )); then
    ok "history exclusion: empty and framing-byte lines only"
  else
    ng "history exclusion: the sender's line filter does not match the profile"
  fi

  # The byte ceiling stops the walk at the record that would cross it, never
  # inside one, so the payload stays a newest-side prefix of the history.
  local -i saved_ceiling=$_ZRUSH_HISTORY_PAYLOAD_MAX_BYTES
  # Room for the framing (b\1 plus the trailing NUL) and the newest record
  # exactly: the second record cannot fit, and half of it must not be sent.
  _ZRUSH_HISTORY_PAYLOAD_MAX_BYTES=$(( 3 + ${#lines[1]} + ${#events[1]} + 6 ))
  _zrush_history_snapshot_payload
  local cut_payload=$REPLY
  _ZRUSH_HISTORY_PAYLOAD_MAX_BYTES=$saved_ceiling
  if [[ $cut_payload == b$'\1'$'\0'w$'\1'newest$'\2'n$'\1'$events[1]$'\0' ]] &&
      (( REPLY_TAIL == snap_tail )); then
    ok "history snapshot: the byte ceiling cuts at a record boundary"
  else
    ng "history snapshot: ceiling cut is not a whole-record prefix: ${(qqqq)cut_payload}"
  fi

  # ---------------- History append sender ----------------
  # One event, same stream shape: a header batch with no shared fields, then the
  # single candidate record (cli-protocol.md "history profile").
  _zrush_history_append_payload 42 'git status'
  if [[ $REPLY == b$'\1'$'\0'w$'\1'"git status"$'\2'n$'\1'42$'\0' ]]; then
    ok "history append: one header batch and one w/n record"
  else
    ng "history append: unexpected payload: ${(qqqq)REPLY}"
  fi

  # ---------------- Highlight role application ----------------
  BUFFER=
  region_highlight=()
  _zrush_rh=()
  _zrush_rh_sel=
  _zrush_hl_memo=
  _zrush_plan_nlines=1
  _zrush_plan_hl=( 'history-number 1 4 1' 'history-number 2 13 2' )
  _zrush_plan_cells=( '0 10' '11 10' )
  _zrush_selected=1
  ZRUSH_CFG_HL_SELECTED=standout
  ZRUSH_CFG_HL_HISTORY_NUMBER=faint
  _zrush_apply_highlights
  if [[ "${(j:|:)_zrush_rh}" == '14 16 faint|1 11 standout' \
        && $_zrush_rh_sel == '1 11 standout' ]]; then
    ok "history-number highlight: selected cell wins and other numbers use faint"
  else
    ng "history-number highlight: ledger=${(qqqq)_zrush_rh} selected=${(qqqq)_zrush_rh_sel}"
  fi
  _zrush_rh_clear
  _zrush_selected=0
  ZRUSH_CFG_HL_HISTORY_NUMBER=
  _zrush_apply_highlights
  if (( $#_zrush_rh == 0 )); then
    ok "history-number highlight: an empty spec emits no region_highlight entry"
  else
    ng "history-number highlight: empty spec left ledger=${(qqqq)_zrush_rh}"
  fi
  unset REPLY

  # ---------------- 5.8 listing-highlight removal ----------------
  # ZLE may rewrite an entry's offset after a buffer edit, so its new value no
  # longer matches the listing ledger. The 5.8 fallback also removes entries
  # starting in POSTDISPLAY; an entry still inside BUFFER must survive.
  local -i rh_remove_ok=1
  BUFFER=abc
  _zrush_hl_memo=
  _zrush_rh=( '4 5 bold' )
  _zrush_rh_sel='7 8 standout'
  region_highlight=( '0 2 fg=red' '3 4 bold' )
  _zrush_rh_clear
  [[ "${(j:|:)region_highlight}" == '0 2 fg=red' ]] || rh_remove_ok=0
  (( $#_zrush_rh == 0 )) && [[ -z $_zrush_rh_sel ]] || rh_remove_ok=0
  if (( rh_remove_ok )); then
    ok "region_highlight: 5.8 listing cleanup removes shifted POSTDISPLAY entries"
  else
    ng "region_highlight: 5.8 listing cleanup left rh=${(qqqq)region_highlight} ledger=${(qqqq)_zrush_rh} selected=${(qqqq)_zrush_rh_sel}"
  fi

  # ---------------- Buffer highlight body ----------------
  # cli-protocol.md "`syntax-highlight` body (Buffer Highlight Stream)": one
  # well-formed body is decoded in the order it arrives, and every acceptance
  # clause has a body that must be refused. `word` is not among the 18 roles --
  # the kind the lexer leaves undecorated is never delivered.
  local -i syn_wire=1
  BUFFER='ls -l fx'   # 8 characters, the bound every offset is checked against
  region_highlight=() _zrush_rh=() _zrush_rh_sel= _zrush_rh_syn=() _zrush_syn_hl=()
  _zrush_hl_memo=
  local good_body=$'4\0command 0 2\0option 3 2\0single-quote 6 2\0path 6 2\0'
  _zrush_parse_highlight "$good_body" || syn_wire=0
  [[ "${(j:|:)_zrush_syn_hl}" == 'command 0 2|option 3 2|single-quote 6 2|path 6 2' ]] ||
    syn_wire=0
  # No token at all is one field, not an empty byte string.
  _zrush_parse_highlight $'0\0' || syn_wire=0
  (( $#_zrush_syn_hl == 0 )) || syn_wire=0
  local -a reject_names=(
    'no final NUL'          'T is not a digit string'  'T does not count the fields'
    'tuple is not a triple' 'role outside the 18'      'noncanonical start'
    'negative length'       'entry reaches past the buffer'
  )
  local -a reject_bodies=(
    $'1\0command 0 2'   $'x\0command 0 2\0'  $'2\0command 0 2\0'
    $'1\0command 0\0'   $'1\0word 0 2\0'     $'1\0command 00 2\0'
    $'1\0command 0 -1\0' $'1\0command 6 3\0'
  )
  local -a accepted=()
  local -i ri
  for (( ri = 1; ri <= $#reject_bodies; ++ri )); do
    _zrush_parse_highlight "$reject_bodies[ri]" && accepted+=( "$reject_names[ri]" )
  done
  (( $#accepted )) && syn_wire=0

  # The applier: role -> `[syntax.highlight]` spec, an empty spec adding no
  # entry, and the body's own order kept so the later entry of an overlap wins
  # (config-schema.md "[syntax.highlight]"). Run once per memo regime, since
  # 5.8 tells the group apart by its ledger rather than by the tag.
  ZRUSH_CFG_SYNTAX_HL_COMMAND=fg=green
  ZRUSH_CFG_SYNTAX_HL_OPTION=
  ZRUSH_CFG_SYNTAX_HL_SINGLE_QUOTE=fg=yellow
  ZRUSH_CFG_SYNTAX_HL_PATH=underline
  ZRUSH_CFG_SYNTAX_HL_RESERVED=fg=magenta
  local memo want_syn want_listing
  for memo in '' ' memo=zrush'; do
    _zrush_hl_memo=$memo
    region_highlight=() _zrush_rh=() _zrush_rh_sel= _zrush_rh_syn=()
    _zrush_parse_highlight "$good_body" || syn_wire=0
    _zrush_apply_syntax
    want_syn="0 2 fg=green${memo:+ memo=zrush-syn}|6 8 fg=yellow${memo:+ memo=zrush-syn}|6 8 underline${memo:+ memo=zrush-syn}"
    [[ "${(j:|:)_zrush_rh_syn}" == "$want_syn" ]] || syn_wire=0
    [[ "${(j:|:)region_highlight}" == "$want_syn" ]] || syn_wire=0
    (( $#_zrush_rh == 0 )) || syn_wire=0
    # The next body replaces this group whole and leaves the listing group
    # alone, in both directions.
    want_listing="9 12 bold${memo:+ memo=zrush}"
    _zrush_rh=( "$want_listing" )
    region_highlight+=( "${(@)_zrush_rh}" )
    _zrush_parse_highlight $'1\0reserved 0 2\0' || syn_wire=0
    _zrush_apply_syntax
    want_syn="0 2 fg=magenta${memo:+ memo=zrush-syn}"
    [[ "${(j:|:)_zrush_rh_syn}" == "$want_syn" ]] || syn_wire=0
    [[ "${(j:|:)_zrush_rh}" == "$want_listing" ]] || syn_wire=0
    [[ "${(j:|:)region_highlight}" == "$want_listing|$want_syn" ]] || syn_wire=0
    _zrush_rh_clear
    [[ "${(j:|:)region_highlight}" == "$want_syn" ]] || syn_wire=0
    _zrush_rh_clear_syn
    (( $#region_highlight == 0 && $#_zrush_rh_syn == 0 )) || syn_wire=0
  done
  if (( syn_wire )); then
    ok "buffer highlight: the body's acceptance clauses, the role specs and the group's own replacement"
  else
    ng "buffer highlight: accepted=${(j:, :)accepted:-<none>} syn=${(qqqq)${(j:|:)_zrush_rh_syn}} listing=${(qqqq)${(j:|:)_zrush_rh}} rh=${(qqqq)${(j:|:)region_highlight}}"
  fi
  BUFFER= region_highlight=() _zrush_rh=() _zrush_rh_syn=() _zrush_syn_hl=()
  _zrush_hl_memo=
  ZRUSH_CFG_SYNTAX_HL_COMMAND= ZRUSH_CFG_SYNTAX_HL_SINGLE_QUOTE=
  ZRUSH_CFG_SYNTAX_HL_PATH= ZRUSH_CFG_SYNTAX_HL_RESERVED=

  out "SUMMARY: PASS=$PASS FAIL=$FAIL"
}
(( FAIL == 0 ))
