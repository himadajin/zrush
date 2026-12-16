#!/bin/zsh -f
# Golden-vector runner for the zsh side of the shared wire protocol.
# Covers capture encoding, plan decoding, and session messages.
#
#   zsh -f tests/zsh/vectors.zsh
#     Reads tests/vectors/ with isolated config and history. No worker or ZLE.
#   UPDATE_GOLDEN=1 zsh -f tests/zsh/vectors.zsh
#     Regenerates encode/<name>/expected, then fails listing changed files.
#
# Test inputs and their escaped text format are documented in tests/vectors/README.md.

emulate -L zsh
setopt extended_glob typeset_silent

typeset -g HERE=${${(%):-%N}:A:h}
typeset -g REPO=${HERE:h:h}
typeset -g VECTORS=$REPO/tests/vectors

typeset -gi PASS=0 FAIL=0
out() { print -r -u2 -- "$@" }
ok()  { out "PASS: $1"; (( ++PASS )) }
ng()  { out "FAIL: $1"; (( ++FAIL )) }

typeset -g WORK
WORK=$(mktemp -d ${TMPDIR:-/tmp}/zrush-vectors.XXXXXX) || exit 1
TRAPEXIT() {
  [[ $WORK == */zrush-vectors.* ]] && command rm -rf -- $WORK
}
export HOME=$WORK/home XDG_CONFIG_HOME=$WORK/xdg HISTFILE=$WORK/histfile
unset ZDOTDIR

# ---------------- corpus text format ----------------
# Every file under tests/vectors/ stores its byte string as escaped text; a
# line break is layout, never data (tests/vectors/README.md).
# nomultibyte makes ${#s} a byte count and $s[i] a single byte.
enc_bytes() {  # $1=byte string -> REPLY=text
  emulate -L zsh
  setopt nomultibyte
  local s=$1 o= c
  local -i i b
  for (( i = 1; i <= $#s; i++ )); do
    c=$s[i]
    b=$(( #c ))
    case $b in
      0)  o+='\0'$'\n' ;;
      1)  o+='\1' ;;
      2)  o+='\2'$'\n' ;;
      9)  o+='\t' ;;
      10) o+='\n' ;;
      13) o+='\r' ;;
      92) o+='\\' ;;
      *)
        if (( b >= 32 && b <= 126 )); then
          o+=$c
        else
          o+='\x'${(L)${(l:2::0:)$(([##16]b))}}
        fi
        ;;
    esac
  done
  [[ -z $o || $o == *$'\n' ]] || o+=$'\n'
  typeset -g REPLY=$o
}

dec_bytes() {  # $1=text -> REPLY=byte string, or return 1 with REPLY=reason
  emulate -L zsh
  setopt nomultibyte
  local t=$1 o= c n h
  local -i i b
  for (( i = 1; i <= $#t; i++ )); do
    c=$t[i]
    b=$(( #c ))
    (( b == 10 )) && continue
    if (( b != 92 )); then
      if (( b < 32 || b > 126 )); then
        typeset -g REPLY="raw byte outside the escape alphabet at offset $i"
        return 1
      fi
      o+=$c
      continue
    fi
    (( ++i ))
    n=$t[i]
    case $n in
      0) o+=$'\0' ;;
      1) o+=$'\1' ;;
      2) o+=$'\2' ;;
      n) o+=$'\n' ;;
      r) o+=$'\r' ;;
      t) o+=$'\t' ;;
      x) h=$t[i+1,i+2]; (( i += 2 ))
         if [[ $h != [0-9a-fA-F][0-9a-fA-F] ]]; then
           typeset -g REPLY="bad \\x escape at offset $i"
           return 1
         fi
         o+=${(#)$((16#$h))} ;;
      '') typeset -g REPLY='trailing backslash'; return 1 ;;
      *)
        if (( $(( #n )) == 92 )); then
          o+='\'
        else
          typeset -g REPLY="unknown escape \\$n at offset $i"
          return 1
        fi
        ;;
    esac
  done
  typeset -g REPLY=$o
  return 0
}

# $(<file) strips every trailing newline, which would hide a non-canonical
# file from the corpus check below; read to the first NUL instead, and the
# corpus (being text) has none.
read_text() {  # $1=path -> REPLY=exact file contents, or return 1 with REPLY=reason
  emulate -L zsh
  [[ -e $1 ]] || { typeset -g REPLY="missing ${1:t}"; return 1 }
  typeset -g REPLY=
  IFS= read -rd '' REPLY < $1
  return 0
}

read_vector() {  # $1=path -> REPLY=byte string, or return 1 with REPLY=reason
  emulate -L zsh
  read_text $1 || return 1
  dec_bytes "$REPLY" || { typeset -g REPLY="${1:t}: $REPLY"; return 1 }
  return 0
}

# Single-line rendering for failure messages. Layout newlines are the only
# literal newlines enc_bytes emits, so dropping them collapses the escaped
# form onto one line without touching the escapes themselves.
dump_bytes() {  # $1=byte string -> REPLY
  emulate -L zsh
  enc_bytes "$1"
  typeset -g REPLY=${REPLY//$'\n'/}
}

# ---------------- encode/ ----------------
# Read one NUL-terminated list file.
read_nul() {  # $1=path -> reply=(elements), or return 1 with REPLY=reason
  emulate -L zsh
  typeset -ga reply=()
  read_vector $1 || return 1
  local s=$REPLY
  [[ -z $s ]] && return 0
  [[ $s == *$'\0' ]] || { typeset -g REPLY="${1:t} is not NUL-terminated"; return 1 }
  reply=( "${(@0)${s%$'\0'}}" )
  return 0
}

# Apply the vector's environment to this scope only -- IPREFIX, HOME and any
# parameter the -f real-directory expansion reads are restored on return -- and
# call the encoder.
encode_call() {  # $1=env file (may be absent), $2.. = compadd argv -> REPLY
  emulate -L zsh
  local envfile=$1; shift
  local IPREFIX=
  local line
  if [[ -e $envfile ]]; then
    for line in "${(@f)$(<$envfile)}"; do
      [[ -z $line ]] && continue
      [[ $line == *=* ]] || { typeset -g REPLY="env line without '=': $line"; return 1 }
      typeset -- "$line"
    done
  fi
  _zrush_encode_batch "$@"
}

encode_vector() {  # $1=vector directory -> REPLY=wire bytes, or return 1 with REPLY=reason
  emulate -L zsh
  local dir=$1
  read_nul $dir/argv || return 1
  local -a vargv=( "${(@)reply}" )
  read_nul $dir/hits || return 1
  typeset -ga _zrush_enc_hits=( "${(@)reply}" )
  read_nul $dir/dscr || return 1
  typeset -ga _zrush_enc_dscr=( "${(@)reply}" )
  encode_call $dir/env "${(@)vargv}"
}

# Re-serialize the parsed _zrush_plan_* state back into plan bytes, following
# the field order of cli-protocol.md "`plan` `ok` body (Render Plan Stream)".
# Fails (return 1, reason in REPLY) when _zrush_plan_text does not split back
# into exactly L rows -- that split is only reversible because display rows are
# guaranteed to contain no newline, so checking it tests that guarantee too.
reserialize_plan() {  # -> REPLY=bytes, or return 1 with REPLY=reason
  emulate -L zsh
  local -a rows=()
  if (( _zrush_plan_nlines > 0 )); then
    rows=( "${(@ps:\n:)_zrush_plan_text}" )
    if (( $#rows != _zrush_plan_nlines )); then
      typeset -g REPLY="display text splits into $#rows rows, expected L=$_zrush_plan_nlines"
      return 1
    fi
  elif [[ -n $_zrush_plan_text ]]; then
    typeset -g REPLY="L=0 but display text is non-empty"
    return 1
  fi

  local o= field
  for field in \
    "$_zrush_plan_cp" "$_zrush_plan_nlines" "$_zrush_plan_npos" \
    "${(@)rows}" "$#_zrush_plan_hl" \
    "${(@)_zrush_plan_hl}" "${(@)_zrush_plan_cells}" \
    "${(@)_zrush_plan_nav}" "${(@)_zrush_plan_insert}" \
    "$_zrush_plan_offset $_zrush_plan_total $_zrush_plan_selection" "${(pj:\n:)_zrush_plan_indicators}"
  do
    o+="$field"$'\0'
  done
  typeset -g REPLY=$o
  return 0
}

{
  mkdir -p -- $HOME $XDG_CONFIG_HOME || exit 1
  unset ZRUSH_BIN ZRUSH_LOG
  typeset -g _ZRUSH_EXPECTED_BUILD_STAMP=deadbeef ZRUSH_NO_INIT=1
  source $REPO/zsh/zrush.zsh || { out "FATAL: cannot source zrush.zsh"; exit 1 }
  unset ZRUSH_NO_INIT
  (( $+functions[_zrush_parse_plan] )) || { out "FATAL: _zrush_parse_plan undefined after source"; exit 1 }
  (( $+functions[_zrush_encode_batch] )) || { out "FATAL: _zrush_encode_batch undefined after source"; exit 1 }
  (( _zrush_enabled )) && { out "FATAL: ZRUSH_NO_INIT did not suppress initialization"; exit 1 }

  zmodload zsh/datetime || { out "FATAL: required zsh module zsh/datetime"; exit 1 }
  source $HERE/lib/worker-session.zsh || { out "FATAL: cannot load worker session fixture"; exit 1 }
  local -i wire_fd
  exec {wire_fd}< /dev/null || { out "FATAL: cannot open fixture fd"; exit 1 }
  {
    () {
      # ---- Namespace snapshot request and content identity ----
      local -i namespace_wire=1
      local saved_path=$PATH
      alias zrt_ns_b='ignored-b'
      alias zrt_ns_a='ignored-a'
      functions[zrt_ns_f_b]=':'
      functions[zrt_ns_f_a]=':'
      functions[_zrush_hidden_fixture]=':'
      PATH=/zrt/bin:/zrt/sbin
      _zrush_namespace_collect
      local namespace_first=$REPLY
      _zrush_decode_fields "$namespace_first" || namespace_wire=0
      local -a namespace_tuple=( "${(@)REPLY_FIELDS}" ) namespace_names=() namespace_sorted=()
      (( $#namespace_tuple == 5 )) || namespace_wire=0
      _zrush_decode_fields "$namespace_tuple[1]" || namespace_wire=0
      namespace_names=( "${(@)REPLY_FIELDS}" )
      () { local LC_ALL=C; namespace_sorted=( ${(o)namespace_names} ) }
      [[ "${(pj:\0:)namespace_names}" == "${(pj:\0:)namespace_sorted}" \
         && ${namespace_names[(Ie)zrt_ns_a]} -gt 0 && ${namespace_names[(Ie)zrt_ns_b]} -gt 0 ]] || namespace_wire=0
      _zrush_decode_fields "$namespace_tuple[2]" || namespace_wire=0
      namespace_names=( "${(@)REPLY_FIELDS}" )
      () { local LC_ALL=C; namespace_sorted=( ${(o)namespace_names} ) }
      [[ "${(pj:\0:)namespace_names}" == "${(pj:\0:)namespace_sorted}" \
         && ${namespace_names[(Ie)zrt_ns_f_a]} -gt 0 && ${namespace_names[(Ie)zrt_ns_f_b]} -gt 0 \
         && ${namespace_names[(Ie)_zrush_hidden_fixture]} -eq 0 ]] || namespace_wire=0
      _zrush_decode_fields "$namespace_tuple[3]" || namespace_wire=0
      namespace_names=( "${(@)REPLY_FIELDS}" )
      (( ${namespace_names[(Ie)echo]} > 0 )) || namespace_wire=0
      _zrush_decode_fields "$namespace_tuple[4]" || namespace_wire=0
      namespace_names=( "${(@)REPLY_FIELDS}" )
      (( ${namespace_names[(Ie)if]} > 0 )) || namespace_wire=0
      [[ $namespace_tuple[5] == /zrt/bin:/zrt/sbin ]] || namespace_wire=0
      _zrush_namespace_collect
      [[ $REPLY == "$namespace_first" ]] || namespace_wire=0
      unalias zrt_ns_b
      alias zrt_ns_c='ignored-c'
      _zrush_namespace_collect
      local namespace_changed=$REPLY
      [[ $namespace_changed != "$namespace_first" ]] || namespace_wire=0
      unalias zrt_ns_a zrt_ns_c
      unfunction zrt_ns_f_a zrt_ns_f_b _zrush_hidden_fixture
      PATH=$saved_path

      _zrush_namespace_name_stream a zed; local ns_alias=$REPLY
      _zrush_namespace_name_stream Fn foo; local ns_function=$REPLY
      _zrush_namespace_name_stream echo printf; local ns_builtin=$REPLY
      _zrush_namespace_name_stream if then; local ns_reserved=$REPLY
      local ns_payload= ns_field
      for ns_field in "$ns_alias" "$ns_function" "$ns_builtin" "$ns_reserved" /bin:/usr/bin; do
        _zrush_netstring "$ns_field"; ns_payload+=$REPLY
      done
      _zrush_encode_message namespace-snapshot 7 "$ns_payload"
      local ns_frame=$REPLY
      read_vector $VECTORS/message/namespace-snapshot/frame || { out "FATAL: $REPLY"; exit 1 }
      [[ $REPLY == "$ns_frame" ]] || namespace_wire=0

      wire_reset $wire_fd
      PATH='/same/*'
      _zrush_namespace_collect
      local namespace_glob_path=$REPLY
      _zrush_request_namespace "$namespace_glob_path" || namespace_wire=0
      PATH=/same/x
      _zrush_namespace_collect
      local namespace_literal_path=$REPLY
      (( ${#namespace_glob_path} == ${#namespace_literal_path} )) || namespace_wire=0
      _zrush_request_namespace "$namespace_literal_path" || namespace_wire=0
      (( $#_zrush_namespace_pending == 2 && $#_zrush_worker_txq == 2 )) || namespace_wire=0
      PATH=$saved_path

      wire_reset $wire_fd
      _zrush_worker_failures=1 _zrush_worker_warned=1 _zrush_notice=keep
      _zrush_request_namespace "$namespace_first" || namespace_wire=0
      _zrush_request_namespace "$namespace_first" || namespace_wire=0
      (( $#_zrush_namespace_pending == 1 && $#_zrush_worker_txq == 1 )) || namespace_wire=0
      _zrush_request_namespace "$namespace_changed" || namespace_wire=0
      _zrush_request_namespace "$namespace_first" || namespace_wire=0
      local -a ns_ids=( ${(onk)_zrush_namespace_pending} )
      (( $#ns_ids == 3 )) || namespace_wire=0
      _zrush_encode_message error $ns_ids[1] invalid-payload
      _zrush_netstring_take "$REPLY"; _zrush_worker_handle_message "$REPLY" || namespace_wire=0
      [[ $_zrush_namespace_queued == "$namespace_first" ]] || namespace_wire=0
      _zrush_encode_message error $ns_ids[2] invalid-payload
      _zrush_netstring_take "$REPLY"; _zrush_worker_handle_message "$REPLY" || namespace_wire=0
      [[ $_zrush_namespace_queued == "$namespace_first" ]] || namespace_wire=0
      _zrush_encode_message error $ns_ids[3] invalid-payload
      _zrush_netstring_take "$REPLY"; _zrush_worker_handle_message "$REPLY" || namespace_wire=0
      [[ -z $_zrush_namespace_queued ]] || namespace_wire=0
      _zrush_request_namespace "$namespace_changed" || namespace_wire=0
      ns_ids=( ${(onk)_zrush_namespace_pending} )
      _zrush_encode_message ok $ns_ids[-1] ''
      _zrush_netstring_take "$REPLY"; _zrush_worker_handle_message "$REPLY" || namespace_wire=0
      [[ $_zrush_namespace_acked == "$namespace_changed" && $_zrush_worker_failures == 1 \
         && $_zrush_worker_warned == 1 && $_zrush_notice == keep ]] || namespace_wire=0

      local saved_worker_start=$functions[_zrush_worker_start]
      typeset -gi _zrt_namespace_starts=0
      functions[_zrush_worker_start]='(( ++_zrt_namespace_starts )); return 1'
      wire_reset $wire_fd
      _zrush_worker_rfd=-1
      _zrush_namespace_refresh
      (( _zrt_namespace_starts == 0 && $#_zrush_worker_txq == 0 \
         && $#_zrush_namespace_pending == 0 )) || namespace_wire=0
      functions[_zrush_worker_start]=$saved_worker_start
      unset _zrt_namespace_starts

      local saved_ensure_session=$functions[_zrush_worker_ensure_session]
      functions[_zrush_worker_ensure_session]='
        _zrush_worker_rfd=$wire_fd _zrush_worker_ack_fd=$wire_fd
        _zrush_encode_message hello "$_ZRUSH_EXPECTED_BUILD_STAMP"
        _zrush_worker_txq=( "$REPLY" )
        _zrush_namespace_latch_drop
        _zrush_request_namespace "$ns_payload"
      '
      wire_reset $wire_fd
      _zrush_worker_rfd=-1
      _zrush_request_store live $'b\1\0' 7 || namespace_wire=0
      local -a bootstrap_kinds=() bootstrap_ids=()
      local bootstrap_frame
      for bootstrap_frame in "${(@)_zrush_worker_txq}"; do
        wire_fields "$bootstrap_frame" || namespace_wire=0
        bootstrap_kinds+=( "$REPLY_FIELDS[1]" )
        [[ $REPLY_FIELDS[1] == namespace-snapshot || $REPLY_FIELDS[1] == store ]] && bootstrap_ids+=( "$REPLY_FIELDS[2]" )
      done
      [[ "${(j: :)bootstrap_kinds}" == 'hello namespace-snapshot store' \
         && $bootstrap_ids[1] -lt $bootstrap_ids[2] ]] || namespace_wire=0
      functions[_zrush_worker_ensure_session]=$saved_ensure_session

      if (( namespace_wire )); then
        ok "namespace snapshot: canonical content, exact identity, golden frame and latest-response latch"
      else
        ng "namespace snapshot: content/frame/latch contract mismatch"
      fi
    }

    () {
      # ---- Notification and event frames (tests/vectors/message/) ----
      # cli-protocol.md "Input Notifications and Worker Events" spells six complete messages and
      # the corpus holds those bytes; both directions run against them here.
      local frame_input= frame_flush= frame_store= frame_capture=
      local frame_plan_ready= frame_superseded= vname=
      for vname in input-no-cache flush store-capture capture-required \
                   plan-ready-zero-match error-superseded; do
        read_vector $VECTORS/message/$vname/frame || { out "FATAL: $REPLY"; exit 1 }
        case $vname in
          input-no-cache)        frame_input=$REPLY ;;
          flush)                 frame_flush=$REPLY ;;
          store-capture)         frame_store=$REPLY ;;
          capture-required)      frame_capture=$REPLY ;;
          plan-ready-zero-match) frame_plan_ready=$REPLY ;;
          error-superseded)      frame_superseded=$REPLY ;;
        esac
      done

      # The sender: one notification, one flush, one bound store, byte for byte.
      local -i notify_wire=1
      local saved_pwd=$PWD
      wire_reset $wire_fd
      ZRUSH_CFG_DELAY_MS=30 ZRUSH_CFG_MODE=typo ZRUSH_CFG_SMART_CASE=true
      ZRUSH_CFG_HIDE_LEADING_UNDERSCORE=true
      ZRUSH_CFG_MAX_LINES=10 ZRUSH_CFG_TRAILING_SPACE=true
      LINES=11 COLUMNS=80
      _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0 _zrush_cc_staged=()
      _zrush_input_gen_seq=6
      ZRUSH_CFG_SYNTAX_ENABLED=true
      BUFFER=gi LBUFFER=gi RBUFFER= CURSOR=2
      builtin cd -q /tmp 2>/dev/null
      [[ $PWD == /tmp ]] || notify_wire=0
      _zrush_notify_input 2>/dev/null
      _zrush_send_flush 2>/dev/null
      ZRUSH_CFG_SYNTAX_ENABLED=
      builtin cd -q $saved_pwd
      local notify_frame=${_zrush_worker_txq[1]:-} flush_frame=${_zrush_worker_txq[2]:-}
      (( $#_zrush_worker_txq == 2 )) || notify_wire=0
      [[ $notify_frame == $frame_input ]] || notify_wire=0
      [[ $flush_frame == $frame_flush ]] || notify_wire=0
      [[ $_zrush_input_gen == 7 && $_zrush_input_wait == event && $_zrush_input_latched == 0 ]] ||
        notify_wire=0
      wire_reset $wire_fd
      _zrush_input_gen=7 _zrush_collect_gen=7
      _zrush_request_seq=11 _zrush_cand_gen_seq=40
      _zrush_query='sudo ' _zrush_fuzzy= _zrush_buf=$'b\1\0w\1ls\0'
      _zrush_finalize
      (( $#_zrush_worker_txq == 1 )) || notify_wire=0
      [[ $_zrush_worker_txq[1] == $frame_store ]] || notify_wire=0
      if (( notify_wire )); then
        ok "message frames: the notification, flush and bound store match the contract's bytes"
      else
        dump_bytes "$notify_frame";              local got_input=$REPLY
        dump_bytes "$flush_frame";               local got_flush=$REPLY
        dump_bytes "${_zrush_worker_txq[1]:-}";  local got_store=$REPLY
        ng "message frames: sender bytes differ
          input: $got_input
          flush: $got_flush
          store: $got_store"
      fi

      # The same notification with the buffer decoration switched off: only the
      # `buffer` field changes, and it goes out empty (config-schema.md "[syntax]").
      # The query keeps carrying the current word, so the listing side is untouched.
      local -i syn_off_wire=1
      wire_reset $wire_fd
      _zrush_cc_fp= _zrush_cc_time=0 _zrush_cc_cand_gen=0 _zrush_cc_staged=()
      _zrush_input_gen_seq=6
      ZRUSH_CFG_SYNTAX_ENABLED=false
      BUFFER=gi LBUFFER=gi RBUFFER= CURSOR=2
      builtin cd -q /tmp 2>/dev/null
      [[ $PWD == /tmp ]] || syn_off_wire=0
      _zrush_notify_input 2>/dev/null
      builtin cd -q $saved_pwd
      ZRUSH_CFG_SYNTAX_ENABLED=
      local -a golden_input=()
      wire_fields "$frame_input" && golden_input=( "${(@)REPLY_FIELDS}" ) || syn_off_wire=0
      if wire_fields "${_zrush_worker_txq[1]:-}"; then
        hf=( "${(@)REPLY_FIELDS}" )
        (( $#hf == $#golden_input )) || syn_off_wire=0
        local -i fi
        for (( fi = 1; fi <= $#golden_input; ++fi )); do
          if (( fi == 12 )); then
            [[ -z $hf[12] && -n $golden_input[12] ]] || syn_off_wire=0
          else
            [[ $hf[fi] == "$golden_input[fi]" ]] || syn_off_wire=0
          fi
        done
      else
        syn_off_wire=0
      fi
      if (( syn_off_wire )); then
        ok "notification buffer field: disabled decoration sends it empty and changes nothing else"
      else
        dump_bytes "${_zrush_worker_txq[1]:-}"
        ng "notification buffer field: unexpected frame with decoration disabled: $REPLY"
      fi

      # The receiver. A session failure is stubbed out so a wrong outcome is
      # reported rather than acted on, and so the reason itself can be checked.
      local saved_session_fail_ev=${functions[_zrush_worker_session_fail]}
      local saved_start_collection_ev=${functions[_zrush_start_collection]}
      local saved_tab_ev=${functions[_zrush_action_tab]}
      typeset -g _zrt_event_failure=
      typeset -gi _zrt_event_collections=0 _zrt_event_tabs=0
      functions[_zrush_worker_session_fail]='_zrt_event_failure=$1; return 1'
      functions[_zrush_start_collection]='(( ++_zrt_event_collections )); return 0'
      functions[_zrush_action_tab]='(( ++_zrt_event_tabs )); return 0'
      {
        # capture-required for the current generation: exactly one collection, and
        # the latch the notification named is dropped, because the worker has just
        # said it does not hold that generation.
        local -i event_wire=1
        wire_reset $wire_fd
        _zrush_input_gen=7 _zrush_input_wait=event _zrush_input_latched=1
        _zrush_cc_fp=fingerprint _zrush_cc_time=$EPOCHSECONDS _zrush_cc_cand_gen=41
        _zrush_worker_failures=1
        event_deliver "$frame_capture"; (( $? == 0 )) || event_wire=0
        [[ $_zrush_input_wait == plan ]] && (( _zrt_event_collections == 1 \
           && _zrush_input_latched == 0 && _zrush_cc_cand_gen == 0 \
           && _zrush_worker_failures == 0 )) || event_wire=0
        [[ -z $_zrt_event_failure ]] || event_wire=0
        # A stale one starts nothing and leaves the pending input alone.
        _zrush_input_gen=8 _zrush_input_wait=event
        event_deliver "$frame_capture"; (( $? == 0 )) || event_wire=0
        [[ $_zrt_event_collections == 1 && $_zrush_input_wait == event ]] || event_wire=0
        [[ -z $_zrt_event_failure ]] || event_wire=0

        # plan-ready for the current generation: applied like a plan response, kind
        # compsys, and it resolves a Tab pressed before the candidates arrived.
        wire_reset $wire_fd
        _zrush_input_gen=7 _zrush_input_wait=event
        _zrush_completion_actions=( tab '' ) _zrush_selected=0 _zrush_plan_kind=none
        BUFFER= POSTDISPLAY=sentinel region_highlight=() _zrush_rh=() _zrush_rh_sel=
        event_deliver "$frame_plan_ready"; (( $? == 0 )) || event_wire=0
        (( _zrush_plan_nlines == 0 && _zrush_plan_npos == 0 && _zrt_event_tabs == 0 \
           && !$#_zrush_completion_actions && !$#_zrush_input_wait )) || event_wire=0
        [[ $_zrush_plan_kind == compsys && -z $POSTDISPLAY && -z $_zrt_event_failure ]] || event_wire=0

        # The generation is matched before the body is looked at: a stale plan-ready
        # carrying bytes that are not a plan is dropped, not parsed and not fatal.
        _zrush_plan_text=kept _zrush_plan_nlines=3 _zrush_plan_kind=history
        _zrush_input_gen=8
        _zrush_encode_message plan-ready 7 'not a plan'
        event_deliver "$REPLY"; (( $? == 0 )) || event_wire=0
        [[ -z $_zrt_event_failure && $_zrush_plan_text == kept ]] || event_wire=0
        (( _zrush_plan_nlines == 3 )) || event_wire=0
        # The same bytes for the current generation are a session failure.
        _zrush_input_gen=7
        _zrush_encode_message plan-ready 7 'not a plan'
        event_deliver "$REPLY"
        [[ $_zrt_event_failure == 'malformed render plan input_generation=7' ]] || event_wire=0

        # Shape violations have no in-band error, so they end the session.
        _zrt_event_failure=
        _zrush_encode_message plan-ready 7
        event_deliver "$REPLY"
        [[ $_zrt_event_failure == 'invalid plan-ready field count' ]] || event_wire=0
        _zrt_event_failure=
        _zrush_encode_message capture-required 7 extra
        event_deliver "$REPLY"
        [[ $_zrt_event_failure == 'invalid capture-required field count' ]] || event_wire=0
        _zrt_event_failure=
        _zrush_encode_message capture-required 007
        event_deliver "$REPLY"
        [[ $_zrt_event_failure == 'noncanonical event input_generation' ]] || event_wire=0
        _zrt_event_failure=
        _zrush_encode_message plan-ready-ish 7 body
        event_deliver "$REPLY"
        [[ $_zrt_event_failure == 'invalid response kind' ]] || event_wire=0
        _zrt_event_failure=
        if (( event_wire )); then
          ok "worker events: the current generation is applied, a stale one is dropped unparsed, a broken shape is fatal"
        else
          ng "worker events: collections=$_zrt_event_collections tabs=$_zrt_event_tabs wait=$_zrush_input_wait kind=$_zrush_plan_kind failure=${_zrt_event_failure:-<none>}"
        fi

        # superseded is the normal terminal answer to a capture whose input is
        # already gone: no session failure, no latch, and the listing showing now
        # belongs to whatever replaced that input.
        local -i superseded_wire=1
        wire_reset $wire_fd
        _zrush_input_gen=7
        _zrush_worker_pending=( 12 'store cache 41 7' )
        _zrush_cc_staged=( 12 "$EPOCHSECONDS fingerprint" )
        _zrush_cc_cand_gen=0
        _zrush_worker_failures=1
        _zrush_plan_text=kept _zrush_plan_nlines=3 _zrush_plan_npos=1 _zrush_listing=1
        event_deliver "$frame_superseded"; (( $? == 0 )) || superseded_wire=0
        (( ! ${+_zrush_worker_pending[12]} && $#_zrush_cc_staged == 0 \
           && _zrush_cc_cand_gen == 0 && _zrush_worker_failures == 0 \
           && !_zrush_worker_stopping && _zrush_plan_nlines == 3 )) || superseded_wire=0
        [[ $_zrush_plan_text == kept && -z $_zrt_event_failure ]] || superseded_wire=0
        # Any other store failure leaves that input with no plan-ready coming, so its
        # listing goes.
        _zrush_worker_pending=( 13 'store live 42 7' )
        _zrush_encode_message error 13 invalid-payload
        event_deliver "$REPLY"; (( $? == 0 )) || superseded_wire=0
        (( _zrush_plan_nlines == 0 && _zrush_plan_npos == 0 && !_zrush_listing )) || superseded_wire=0
        [[ $_zrush_plan_kind == none && -z $_zrt_event_failure ]] || superseded_wire=0
        # A store bound to a generation that is no longer current changes nothing.
        _zrush_plan_text=kept _zrush_plan_nlines=3 _zrush_listing=1
        _zrush_worker_pending=( 14 'store live 43 6' )
        _zrush_encode_message error 14 invalid-payload
        event_deliver "$REPLY"
        (( _zrush_plan_nlines == 3 )) || superseded_wire=0
        if (( superseded_wire )); then
          ok "store errors: superseded keeps the listing, another failure clears the input's own"
        else
          ng "store errors: plan L=$_zrush_plan_nlines kind=$_zrush_plan_kind latch=$_zrush_cc_cand_gen failure=${_zrt_event_failure:-<none>}"
        fi
      } always {
        functions[_zrush_worker_session_fail]=$saved_session_fail_ev
        functions[_zrush_start_collection]=$saved_start_collection_ev
        functions[_zrush_action_tab]=$saved_tab_ev
        unset _zrt_event_failure _zrt_event_collections _zrt_event_tabs
      }
    }
  } always {
    _zrush_worker_rfd=-1 _zrush_worker_ack_fd=-1
    exec {wire_fd}<&-
  }

  # ---------------- Corpus is canonical text ----------------
  # Without this a dec_bytes bug could quietly map a vector onto some *other*
  # byte string -- a reject-plan/ vector mangled into a different malformed
  # plan is still rejected, and that check would pass while fixing nothing.
  # `env` holds zsh parameter assignments, not a wire byte string.
  typeset -a corpus=( $VECTORS/**/*(.N^-/) )
  corpus=( ${(@)corpus:#*/(env|README.md)} )
  (( $#corpus )) || { out "FATAL: no corpus files under $VECTORS"; exit 1 }
  typeset -a noncanonical=()
  local f text
  for f in "${(@)corpus}"; do
    read_text $f; text=$REPLY
    if ! dec_bytes "$text"; then
      noncanonical+=( "${f#$VECTORS/}: $REPLY" )
      continue
    fi
    enc_bytes "$REPLY"
    [[ $REPLY == $text ]] || noncanonical+=( "${f#$VECTORS/}" )
  done
  if (( $#noncanonical )); then
    ng "corpus files that are not canonical text:
      ${(pj:\n      :)noncanonical}"
  else
    ok "corpus: all $#corpus files are canonical escaped text"
  fi

  # ---------------- Encode ----------------
  typeset -a inputs=( $VECTORS/encode/*/argv(N) )
  (( $#inputs )) || { out "FATAL: no encode vectors under $VECTORS/encode"; exit 1 }
  typeset -a updated=()

  local g v dir goldenfile name expected actual REPLY
  for v in "${(@)inputs}"; do
    dir=${v:h}
    name=${dir:t}
    if ! encode_vector $dir; then
      ng "encode/$name: $REPLY"
      continue
    fi
    # Comparing in text space keeps a wrong enc_bytes from ever producing a
    # false pass: it can only make the two forms differ.
    enc_bytes "$REPLY"; actual=$REPLY
    goldenfile=$dir/expected
    if [[ $UPDATE_GOLDEN == 1 ]]; then
      if read_text $goldenfile && [[ $actual == $REPLY ]]; then
        ok "encode/$name: golden unchanged"
      else
        print -rn -- "$actual" >| $goldenfile
        updated+=( "encode/$name/expected" )
      fi
      continue
    fi
    if ! read_text $goldenfile; then
      ng "encode/$name: expected missing (run UPDATE_GOLDEN=1 and review the result)"
      continue
    fi
    expected=$REPLY
    if [[ $actual == $expected ]]; then
      ok "encode/$name: encodes to the golden bytes"
    else
      ng "encode/$name: encoded bytes differ
      expected: ${expected//$'\n'/}
      actual:   ${actual//$'\n'/}"
    fi
  done

  if (( $#updated )); then
    ng "updated golden files (review these diffs against cli-protocol.md, then rerun):
      ${(pj:\n      :)updated}"
  fi

  # ---------------- Encoder output reused as a decoder input ----------------
  # One byte string spans both directions: what the encoder emits for
  # encode/shared-tags-all is exactly the candidate payload used by plan/encoder-chain.
  if cmp -s $VECTORS/encode/shared-tags-all/expected $VECTORS/plan/encoder-chain/payload; then
    ok "chain: plan/encoder-chain/payload is encode/shared-tags-all/expected"
  else
    ng "chain: plan/encoder-chain/payload no longer matches encode/shared-tags-all/expected"
  fi

  # ---------------- Accept + round trip ----------------
  typeset -a golden=( $VECTORS/plan/*/expected(N) )
  (( $#golden )) || { out "FATAL: no plan vectors under $VECTORS/plan"; exit 1 }

  for g in "${(@)golden}"; do
    name=${${g:h}:t}
    if ! read_vector $g; then
      ng "plan/$name: $REPLY"
      continue
    fi
    expected=$REPLY
    if ! _zrush_parse_plan "$expected"; then
      dump_bytes "$expected"
      ng "plan/$name: _zrush_parse_plan rejected a golden plan: $REPLY"
      continue
    fi
    if ! reserialize_plan; then
      ng "plan/$name: cannot re-serialize the parsed state: $REPLY"
      continue
    fi
    actual=$REPLY
    if [[ $actual == $expected ]]; then
      ok "plan/$name: parses and round-trips byte for byte"
    else
      dump_bytes "$expected"; local want=$REPLY
      dump_bytes "$actual";   local got=$REPLY
      ng "plan/$name: round trip differs
      expected: $want
      actual:   $got"
    fi
  done

  # ---------------- Reject ----------------
  typeset -a bad=( $VECTORS/reject-plan/*/plan(N) )
  (( $#bad )) || { out "FATAL: no reject-plan vectors under $VECTORS/reject-plan"; exit 1 }

  for g in "${(@)bad}"; do
    name=${${g:h}:t}
    if ! read_vector $g; then
      ng "reject-plan/$name: $REPLY"
      continue
    fi
    expected=$REPLY
    if _zrush_parse_plan "$expected"; then
      dump_bytes "$expected"
      ng "reject-plan/$name: _zrush_parse_plan accepted a malformed plan: $REPLY"
    else
      ok "reject-plan/$name: rejected"
    fi
  done

  out "SUMMARY: PASS=$PASS FAIL=$FAIL"
}
(( FAIL == 0 ))
