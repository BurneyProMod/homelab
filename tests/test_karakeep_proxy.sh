#!/usr/bin/env bash
# iac/docker/archives/karakeep/proxy.py (real process, fake upstream on 127.0.0.1).

proxy() { # scenario [PROXY_ENV json]
  rm -f "$SANDBOX"/p.jsonl*
  PROXY_ENV="${2:-{\}}" python3 "$REPO_DIR/tests/fixtures/karakeep_proxy_check.py" "$1" "$SANDBOX" \
    > "$SANDBOX/r.json" 2> "$SANDBOX/r.err" || fail "checker crashed: $(cat "$SANDBOX/r.err")"
}
r() { python3 -c "import json,sys; v=json.load(open('$SANDBOX/r.json'))$1; print(v if not isinstance(v,(list,dict,bool)) else json.dumps(v))"; }

test_chat_is_forwarded_with_reasoning_effort_none_and_stats_only() {
  proxy ok
  assert_eq "$(r '["status"]')" 200 "$(cat "$SANDBOX/r.json")"
  assert_eq "$(r '["upstream_saw_effort"]')" '["none"]'
  assert_file_lacks "$SANDBOX/r.json" "SECRET-PAGE-TEXT"
  assert_file_contains "$SANDBOX/r.json" 'prompt_chars'
}

test_full_logging_only_when_asked() {
  proxy ok '{"PROXY_LOG_PROMPTS": "full"}'
  assert_file_contains "$SANDBOX/r.json" "SECRET-PAGE-TEXT"
  proxy ok '{"PROXY_LOG_PROMPTS": "off"}'
  assert_eq "$(r '["logs"]')" '[]'
}

test_bad_log_mode_refuses_to_start() {
  proxy ok '{"PROXY_LOG_PROMPTS": "everything"}'
  assert_file_contains "$SANDBOX/r.json" "startup_exit"
}

test_upstream_down_is_502_and_proxy_survives() {
  proxy down
  assert_eq "$(r '["status"]')" 502
  assert_eq "$(r '["alive"]')" true
}

test_upstream_timeout_is_504() {
  proxy slow
  assert_eq "$(r '["status"]')" 504
  assert_eq "$(r '["alive"]')" true
}

test_oversized_body_is_413() {
  proxy big
  assert_eq "$(r '["status"]')" 413
  assert_eq "$(r '["upstream_saw_effort"]')" '[]'
}

test_bad_content_length_is_400() {
  proxy badlen
  assert_eq "$(r '["status"]')" 400
}

test_concurrent_requests_log_whole_lines_and_rotate() {
  proxy many
  assert_eq "$(r '["status"]')" 200
  assert_eq "$(r '["log_lines_valid"]')" true
  assert_eq "$(r '["logs"]')" '["p.jsonl", "p.jsonl.1"]'
}
