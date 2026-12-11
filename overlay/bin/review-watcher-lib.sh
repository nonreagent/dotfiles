# Pure helpers for the review watcher. Sourced by the scripts and the tests;
# never executed directly. No side effects at source time.

: "${RW_HOME:=$HOME/.review-watcher}"
: "${RW_BOT_LOGIN:=nonreagent}"
: "${RW_AUTH_TIMEOUT:=10}"

rw_load_config() {
  POLL_INTERVAL=45
  POLL_BACKOFF=300
  REVIEWER_ALLOWLIST="nonrational"
  MAX_CONCURRENT=2
  REACTION_TIMEOUT=1500
  [ -f "$RW_HOME/config" ] && . "$RW_HOME/config"
}

rw_seen_file() { # owner repo pr
  printf '%s/state/%s__%s__%s.seen' "$RW_HOME" "$1" "$2" "$3"
}

rw_is_seen() { # owner repo pr review_id
  local f; f="$(rw_seen_file "$1" "$2" "$3")"
  [ -f "$f" ] && [ "$(cat "$f")" = "$4" ]
}

rw_mark_seen() { # owner repo pr review_id
  local f; f="$(rw_seen_file "$1" "$2" "$3")"
  mkdir -p "$(dirname "$f")"
  printf '%s' "$4" > "$f"
}

# A reaction under an expired login burns a poll and reports nothing useful (the
# reactor's stderr dies with its detached tmux session). The first such failure
# blanks the stored tokens, so `claude auth status` reports logged out from then
# on and the watcher can hold instead of retrying every poll.
# Bounded: `claude auth status` makes a network call, and this runs inline in the
# poll loop, so a stall here would freeze every PR. An unanswered check holds
# reactions rather than dispatching one blind.
rw_logged_in() {
  timeout "$RW_AUTH_TIMEOUT" claude auth status 2>/dev/null \
    | jq -e '.loggedIn == true' >/dev/null 2>&1
}

rw_in_allowlist() { # login "space separated list"
  local login="$1" x
  for x in $2; do [ "$x" = "$login" ] && return 0; done
  return 1
}

rw_classify() { # reviewer state is_draft pr_author
  local reviewer="$1" state="$2" is_draft="$3"
  [ "$is_draft" = "true" ] && { echo SKIP; return; }
  [ "$reviewer" = "$RW_BOT_LOGIN" ] && { echo SKIP; return; }
  rw_in_allowlist "$reviewer" "$REVIEWER_ALLOWLIST" || { echo NOTIFY; return; }
  case "$state" in
    APPROVED)          echo REACT_APPROVED ;;
    CHANGES_REQUESTED) echo REACT_CHANGES ;;
    COMMENTED)         echo REACT_COMMENTED ;;
    *)                 echo SKIP ;;
  esac
}

# tmux rewrites "." and ":" in session names (foo.github.io becomes foo_github_io),
# so an exact has-session match on the raw repo name never finds the session.
rw_session_name() { # owner repo pr
  printf '%s-pr-%s' "${2//[.:]/_}" "$3"
}

rw_review_session_name() { # owner repo pr
  printf '%s-review-%s' "${2//[.:]/_}" "$3"
}

rw_render_playbook() { # template_file repo pr review_state reviewer [requester]
  sed -e "s|{{REPO}}|$2|g" -e "s|{{PR}}|$3|g" \
      -e "s|{{REVIEW_STATE}}|$4|g" -e "s|{{REVIEWER}}|$5|g" \
      -e "s|{{REQUESTER}}|${6:-}|g" "$1"
}

# gh's own failure message is two lines per call; one line, naming the search, is
# enough to see an outage or a rate limit in the journal.
rw_search_prs() { # gh search flags... — open PRs as TSV: owner repo pr is_draft author
  local json err
  err="$(mktemp)"
  if ! json="$(gh search prs "$@" --state open \
                 --json repository,number,isDraft,author --limit 100 2>"$err")"; then
    echo "search ($*) failed: $(head -n1 "$err" | cut -c1-160)" >&2
    rm -f "$err"; return 1
  fi
  rm -f "$err"
  jq -r '.[] | [(.repository.nameWithOwner|split("/")[0]),
                 (.repository.nameWithOwner|split("/")[1]),
                 (.number|tostring), (.isDraft|tostring), .author.login]
                | @tsv' <<<"$json"
}

rw_open_prs() { rw_search_prs --author "$RW_BOT_LOGIN"; }

rw_latest_review() { # owner repo pr — newest non-PENDING review, or empty
  gh api "repos/$1/$2/pulls/$3/reviews" --paginate \
   | jq -rs 'add | map(select(.state != "PENDING")) | sort_by(.submitted_at) | last
             | if . == null then empty else [(.id|tostring), .state, .user.login] | @tsv end'
}

rw_merge_ready() { # owner repo pr — READY | PENDING | UNKNOWN | NOT_READY <reason>
  gh pr view "$3" --repo "$1/$2" --json reviewDecision,mergeable,statusCheckRollup \
   | jq -r '
       def is_red: (.conclusion // "") as $c | (.state // "") as $s |
         ($c == "FAILURE" or $c == "CANCELLED" or $c == "TIMED_OUT"
            or $c == "ACTION_REQUIRED" or $c == "STARTUP_FAILURE")
         or ($s == "FAILURE" or $s == "ERROR");
       def is_pending: (.status // "") as $st | (.state // "") as $s |
         ($st == "QUEUED" or $st == "IN_PROGRESS") or ($s == "PENDING");
       if .reviewDecision != "APPROVED" then "NOT_READY review decision is \(.reviewDecision // "none"), not APPROVED"
       elif (.statusCheckRollup | any(is_red)) then "NOT_READY a CI check is red"
       elif .mergeable == "UNKNOWN" then "UNKNOWN"
       elif .mergeable != "MERGEABLE" then "NOT_READY mergeable is \(.mergeable), not MERGEABLE"
       elif (.statusCheckRollup | any(is_pending)) then "PENDING"
       else "READY"
       end'
}

# `gh pr merge` and the synchronous REST merge both refuse stacked PRs; GitHub
# documents merge-async as the required route for them, and it serves any PR.
# For a stacked PR it also merges every open PR below it in the stack.
rw_merge_async() { # owner repo pr — prints the merge commit sha, or "queued"; fails with the reason on stderr
  local path="repos/$1/$2/pulls/$3/merge-async" res next status msg uuid err waited=0
  local step="${RW_MERGE_STEP:-5}" limit="${RW_MERGE_WAIT_SECS:-300}"
  # A 409 means a request is already pending; gh exits non-zero but its body
  # carries that request's uuid, so read the body either way. gh's stderr is the
  # only explanation when the body is empty or not JSON.
  err="$(mktemp)"
  res="$(gh api -X PUT "$path" -f merge_method=squash -f merge_action=direct_merge 2>"$err")"
  msg="$(head -n1 "$err" | cut -c1-200)"; rm -f "$err"
  while :; do
    status="$(jq -r '.status // empty' <<<"$res" 2>/dev/null)"
    case "$status" in
      merged)   jq -r '.details.sha // empty' <<<"$res"; return 0 ;;
      enqueued) echo "queued"; return 0 ;;
      pending)
        uuid="$(jq -r '.details.uuid // empty' <<<"$res")"
        if [ -z "$uuid" ] || [ "$waited" -ge "$limit" ]; then
          echo "merge request ${uuid:-without a uuid} still pending after ${waited}s" >&2; return 1
        fi
        sleep "$step"; waited=$((waited + step))
        # A poll that errors says nothing about the merge, which runs on regardless;
        # keep the last pending answer and ask again.
        next="$(gh api "$path/$uuid" 2>/dev/null)"
        jq -e '.status' <<<"$next" >/dev/null 2>&1 && res="$next" ;;
      *)
        msg="$(jq -r '.details.message // .message // empty' <<<"$res" 2>/dev/null || true)${msg:+ ($msg)}"
        echo "merge-async ${status:-refused}: ${msg:-no response from GitHub}" >&2; return 1 ;;
    esac
  done
}

# Merging a lower PR of a stack first splits it: GitHub retargets the PR above
# and leaves it to merge on its own. When an open PR higher in the same stack is
# approved too, its merge-async carries this one, so leave the merge to it.
rw_upstack_approved() { # owner repo pr — prints the approved open PR above this one, if any
  local stack n state above=0
  stack="$(gh api "repos/$1/$2/pulls/$3" --jq '.stack.number // empty' 2>/dev/null)" || return 0
  [ -n "$stack" ] || return 0
  # The stack lists its PRs bottom to top.
  while IFS=$'\t' read -r n state; do
    if [ "$n" = "$3" ]; then above=1; continue; fi
    [ "$above" = 1 ] && [ "$state" = open ] || continue
    if [ "$(gh pr view "$n" --repo "$1/$2" --json reviewDecision --jq .reviewDecision 2>/dev/null)" = APPROVED ]; then
      echo "$n"; return 0
    fi
  done < <(gh api "repos/$1/$2/stacks/$stack" --jq '.pull_requests[] | [.number, .state] | @tsv' 2>/dev/null)
}

rw_clone_dir() { # owner repo
  printf '%s/repos/%s/%s' "$RW_HOME" "$1" "$2"
}

rw_worktree_dir() { # repo kind pr
  printf '%s/worktrees/%s-%s-%s' "$RW_HOME" "$1" "$2" "$3"
}

# One worktree per session: sessions on different PRs in one repo used to share
# the clone's working tree and reset it under each other.
rw_prepare_worktree() { # owner repo pr kind — prints the worktree path
  local clone wt
  clone="$(rw_clone_dir "$1" "$2")"; wt="$(rw_worktree_dir "$2" "$4" "$3")"
  mkdir -p "$(dirname "$clone")" "$RW_HOME/worktrees" || return 1
  if [ -d "$clone/.git" ]; then
    git -C "$clone" fetch --quiet origin || return 1
  else
    gh repo clone "$1/$2" "$clone" -- --quiet >&2 || return 1
  fi
  # Sessions before worktrees checked PR branches out in the clone itself, and a
  # branch held there blocks `gh pr checkout` in every worktree.
  git -C "$clone" checkout --quiet --detach || return 1
  # A wrapper killed outright (reboot) leaves its worktree behind.
  git -C "$clone" worktree remove --force "$wt" >/dev/null 2>&1 || true
  rm -rf "$wt"
  git -C "$clone" worktree prune
  # Concurrent sessions share the clone and FETCH_HEAD is per-clone, so fetch into
  # a per-PR ref rather than reading back whatever fetch ran last.
  git -C "$clone" fetch --quiet origin "+pull/$3/head:refs/rw/pull/$3" || return 1
  git -C "$clone" worktree add --quiet --detach "$wt" "refs/rw/pull/$3" >&2 || return 1
  printf '%s' "$wt"
}

rw_remove_worktree() { # owner repo worktree_path
  local clone; clone="$(rw_clone_dir "$1" "$2")"
  git -C "$clone" worktree remove --force "$3" >/dev/null 2>&1 || rm -rf "$3"
  git -C "$clone" worktree prune
}

# Assignment is a status light for the operator: the bot is assigned exactly while
# a watcher session works the PR. Best-effort, so it never blocks the work.
rw_assign() { # owner repo pr
  gh pr edit "$3" --repo "$1/$2" --add-assignee "$RW_BOT_LOGIN" >/dev/null 2>&1 \
    || echo "could not assign @$RW_BOT_LOGIN to $1/$2#$3" >&2
  return 0
}

rw_unassign() { # owner repo pr
  gh pr edit "$3" --repo "$1/$2" --remove-assignee "$RW_BOT_LOGIN" >/dev/null 2>&1 \
    || echo "could not unassign @$RW_BOT_LOGIN from $1/$2#$3" >&2
  return 0
}

rw_review_requests() { rw_search_prs --review-requested "$RW_BOT_LOGIN"; }

# The event id is the dedup key: GitHub clears the request when the bot reviews, and
# a re-request mints a new event, so "review it again" needs no extra state.
rw_latest_review_request() { # owner repo pr — event_id requester created_at, or empty
  gh api "repos/$1/$2/issues/$3/timeline" --paginate \
   | jq -rs --arg me "$RW_BOT_LOGIN" '
       (add // []) | map(select(.event == "review_requested"
                                and (.requested_reviewer.login? // "") == $me))
       | sort_by(.created_at) | last
       | if . == null then empty
         else [(.id|tostring), .review_requester.login, .created_at] | @tsv end'
}

# Both ends must be trusted: the session runs with bypassPermissions over the PR's
# code, so an untrusted author could steer it as surely as an untrusted requester.
rw_classify_request() { # author requester is_draft
  [ "$3" = "true" ] && { echo SKIP; return; }
  if rw_in_allowlist "$1" "$REVIEWER_ALLOWLIST" && rw_in_allowlist "$2" "$REVIEWER_ALLOWLIST"; then
    echo REVIEW
  else
    echo NOTIFY
  fi
}

rw_request_seen_file() { # owner repo pr
  printf '%s/state/%s__%s__%s.review-req' "$RW_HOME" "$1" "$2" "$3"
}

rw_is_request_seen() { # owner repo pr event_id
  local f; f="$(rw_request_seen_file "$1" "$2" "$3")"
  [ -f "$f" ] && [ "$(cat "$f")" = "$4" ]
}

rw_mark_request_seen() { # owner repo pr event_id
  local f; f="$(rw_request_seen_file "$1" "$2" "$3")"
  mkdir -p "$(dirname "$f")"
  printf '%s' "$4" > "$f"
}

rw_review_landed() { # owner repo pr since — did the bot submit a verdict after `since`?
  gh api "repos/$1/$2/pulls/$3/reviews" --paginate \
   | jq -es --arg me "$RW_BOT_LOGIN" --arg since "$4" '
       (add // []) | any(.user.login == $me
                         and (.state == "APPROVED" or .state == "CHANGES_REQUESTED")
                         and .submitted_at > $since)' >/dev/null
}
