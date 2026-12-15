# A dummy response/ack fd makes the session look alive and keeps writes queued.
# Tests can inspect the outbound queue or pass frames to the real receiver.
# The caller owns the fd and any stubs used by its scenario.

wire_fields() {  # $1=frame -> REPLY_FIELDS=(fields)
  emulate -L zsh
  _zrush_netstring_take "$1" || return 1
  _zrush_decode_fields "$REPLY"
}

wire_reset() {  # $1=response/ack fixture fd
  emulate -L zsh
  _zrush_worker_rfd=$1 _zrush_worker_ack_fd=$1
  _zrush_worker_wfd=-1 _zrush_worker_control_wfd=-1 _zrush_worker_drain_fd=-1
  _zrush_worker_ready=1 _zrush_worker_stopping=0 _zrush_worker_runtime_tainted=0
  _zrush_worker_failures=0 _zrush_disabled=0 _zrush_disable_reason= _zrush_enabled=1
  _zrush_worker_txq=() _zrush_worker_pending=() _zrush_cc_staged=()
  _zrush_cc_staged_cwd=() _zrush_reuse_staged=()
  _zrush_reuse_drop
  _zrush_namespace_payload= _zrush_namespace_queued= _zrush_namespace_acked=
  _zrush_namespace_pending=()
  _zrush_namespace_latest_id=0
  _zrush_sync_target=0 _zrush_sync_done=0 _zrush_sync_ok=0
  _zrush_completion_reset
  _zrush_input_gen=0 _zrush_input_latched=0 _zrush_input_decor=0 _zrush_confirm_guard=0
  _zrush_collect_gen=0
  _zrush_buf= _zrush_pty= _zrush_rfd=-1 _zrush_wfd=-1
}

event_deliver() {  # $1=outer frame
  emulate -L zsh
  _zrush_netstring_take "$1" || return 1
  _zrush_worker_handle_message "$REPLY"
}
