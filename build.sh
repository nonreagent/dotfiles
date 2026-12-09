#!/usr/bin/env bash
# Build the @nonreagent agent home from a subset of the upstream dotfiles + the
# overlay. Runs anywhere (mac or VM). Idempotent: re-running produces no git diff
# in home/.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_REPO="${SOURCE_REPO:-https://github.com/nonrational/dotfiles}"
OUT="$REPO/home"
OVERLAY="$REPO/overlay"
# The clean filter .gitattributes names for home/.claude/settings.json (see CLAUDE.md,
# Gotchas). Set here as well as in install.sh so a build-and-commit from any clone
# strips the model key the same way.
git -C "$REPO" config filter.strip-model.clean "jq --indent 2 'del(.model)'" 2>/dev/null || true

# Source the upstream dotfiles. Default: clone fresh from GitHub so the build is
# self-contained and reproducible on any host. Skills are symlinks into a
# submodule, so --recurse-submodules is required for the cp -RL deref below.
# Override with a local checkout (DOTFILES=~/.dotfiles ./build.sh) to build
# uncommitted edits during the mac edit->build loop.
if [ -n "${DOTFILES:-}" ]; then
  [ -d "$DOTFILES" ] || { echo "error: DOTFILES not found at $DOTFILES" >&2; exit 1; }
else
  DOTFILES="$(mktemp -d)"
  trap 'rm -rf "$DOTFILES"' EXIT
  echo "cloning $SOURCE_REPO -> $DOTFILES"
  git clone --depth 1 --recurse-submodules --shallow-submodules --quiet \
    "$SOURCE_REPO" "$DOTFILES"
fi

# The fresh clone above already recurses submodules, but a DOTFILES override
# points at someone's own checkout, which may predate the submodule or have it
# uninitialized. Run explicitly (idempotent no-op if already checked out) so the
# cp -RL deref below never derefs an empty submodule dir.
git -C "$DOTFILES" submodule update --init --recursive

# Rebuild from scratch so upstream deletions propagate and appends never double up.
rm -rf "$OUT"
mkdir -p "$OUT"

# 1. Selection resolved against placement. Read the upstream manifest (the
#    placement layer) into parallel arrays, then for each allowlist entry (the
#    selection layer) find the row that PLACES it and materialize its tracked
#    files at the manifest-declared target. Only GIT-TRACKED files are copied, so
#    ~/.claude runtime state never ships; symlinks into submodules are deref'd
#    (cp -RL) so the agent stays self-contained.
UPSTREAM_MANIFEST="$DOTFILES/manifest"
[ -f "$UPSTREAM_MANIFEST" ] || { echo "error: upstream manifest not found at $UPSTREAM_MANIFEST" >&2; exit 1; }

msrc=(); mtrg=(); mcond=()
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%%#*}"
  [ -z "${line//[[:space:]]/}" ] && continue
  read -r _s _t _c _rest <<<"$line"
  msrc+=("$_s"); mtrg+=("$_t"); mcond+=("$_c")
done < "$UPSTREAM_MANIFEST"

# Longest source that is the path itself or a directory-prefix of it. Echoes the
# array index, or nothing if no row places the path.
resolve_row() {
  local path="$1" best=-1 bestlen=-1 i s
  for i in "${!msrc[@]}"; do
    s="${msrc[$i]}"
    if [ "$s" = "$path" ] || [ "${path#"$s"/}" != "$path" ]; then
      if [ "${#s}" -gt "$bestlen" ]; then best="$i"; bestlen="${#s}"; fi
    fi
  done
  [ "$best" -ge 0 ] && printf '%s\n' "$best"
  return 0   # "no row" is the caller's error to report; a non-zero here would
             # trip set -e at the assignment and kill the build with no message
}

# "~/.claude" -> ".claude". VM only vendors under $HOME, so require the ~/ form.
home_rel() {
  case "$1" in
    "~/"*) printf '%s\n' "${1#\~/}" ;;
    *) echo "error: manifest target '$1' is not under ~/ (cannot vendor)" >&2; return 1 ;;
  esac
}

# Split the allowlist into selections and '!'-prefixed exclusions. Exclusions
# subtract from whatever the selections pull in, regardless of order — no
# gitignore-style re-inclusion, the list is small enough to stay unambiguous.
sel=(); excl=()
while IFS= read -r entry || [ -n "$entry" ]; do
  entry="${entry%%#*}"; entry="$(echo "$entry" | xargs)"
  [ -z "$entry" ] && continue
  case "$entry" in
    "!"*) e="${entry#!}"; excl+=("${e%/}") ;;          # tolerate gitignore-style trailing slash
    *)    sel+=("$entry") ;;
  esac
done < "$REPO/allowlist"
[ "${#sel[@]}" -gt 0 ] || { echo "error: allowlist selects nothing" >&2; exit 1; }

# Path itself or under it — the same prefix test resolve_row uses, except that an
# exclusion may carry shell globs ('*' also spans '/'), so one line can drop a
# per-skill directory like skills/*/evals. Records which exclusions fired so a
# stale/typo'd '!' entry fails the build below.
exclhit=()
excluded() {
  local path="$1" i e
  [ "${#excl[@]}" -gt 0 ] || return 1
  for i in "${!excl[@]}"; do
    e="${excl[$i]}"
    # shellcheck disable=SC2053  # $e is a glob on purpose
    if [[ "$path" == $e || "$path" == $e/* ]]; then
      exclhit[$i]=1
      return 0
    fi
  done
  return 1
}

symsrc=(); symdst=()                                    # symlinks, deferred to 1b
for entry in "${sel[@]}"; do
  idx="$(resolve_row "$entry")"
  [ -n "$idx" ] || { echo "error: allowlist '$entry': no upstream manifest row places it" >&2; exit 1; }
  cond="${mcond[$idx]}"
  case "$cond" in
    "" | os=Linux) ;;                                   # allowlist ∩ os=Linux
    tool=*) ;;                                          # deploy-time condition; the allowlist opted in, so vendor it
    *) echo "skip: $entry (upstream condition '$cond' doesn't match this build)" >&2; continue ;;
  esac
  S="${msrc[$idx]}"
  relbase="$(home_rel "${mtrg[$idx]}")" || exit 1
  n=0
  while IFS= read -r -d '' f; do
    mode="${f%% *}"; P="${f#*$'\t'}"                    # `ls-files -s` => "<mode> <sha> <stage>\t<path>"
    excluded "$P" && continue
    Prel="${P#"$S"/}"; [ "$Prel" = "$P" ] && Prel=""    # P == S (single-file source)
    dst="$OUT/$relbase${Prel:+/$Prel}"
    mkdir -p "$(dirname "$dst")"
    case "$mode" in
      120000) symsrc+=("$P"); symdst+=("$dst") ;;       # symlink -> settled in 1b
      160000) : ;;                                      # gitlink/submodule -> skip
      *)      cp "$DOTFILES/$P" "$dst" ;;
    esac
    n=$((n + 1))
  done < <(git -C "$DOTFILES" ls-files -s -z -- "$entry")
  [ "$n" -gt 0 ] || { echo "error: no tracked files for allowlist path: $entry" >&2; exit 1; }
done

# An exclusion that removed nothing is a typo or went stale upstream — fail loudly
# rather than let it linger as dead config.
if [ "${#excl[@]}" -gt 0 ]; then
  for i in "${!excl[@]}"; do
    [ "${exclhit[$i]:-0}" = "1" ] \
      || { echo "error: allowlist '!${excl[$i]}' excluded nothing" >&2; exit 1; }
  done
fi

# 1b. Symlinks, settled once every regular file has landed. Upstream's links are
#     relative and its home/ mirrors ~/ exactly as ours does, so a link whose
#     target we also vendor resolves inside OUT — keep it verbatim, and ~/.gemini's
#     antigravity-cli/rules then tracks OUR curated rule set for free. Deref'ing
#     those would be WRONG: cp -RL resolves against the UPSTREAM clone and would
#     drag in the rules the allowlist deliberately excludes. A link that escapes
#     the vendored tree (skills -> ../ext/<submodule>) has nothing to point at
#     here, so materialize it and keep the agent self-contained.
#     The -e test assumes a kept link never points at another deferred link;
#     upstream has no such chains, and one would simply be materialized instead.
if [ "${#symsrc[@]}" -gt 0 ]; then
  dotfiles_abs="$(cd "$DOTFILES" && pwd -P)"
  for i in "${!symsrc[@]}"; do
    dst="${symdst[$i]}"
    link="$(readlink "$DOTFILES/${symsrc[$i]}")"
    if [ -e "$(dirname "$dst")/$link" ]; then
      ln -s "$link" "$dst"
    else
      # The deref below resolves against the UPSTREAM clone, which still holds
      # everything the allowlist excluded — a link into an excluded subtree would
      # silently un-exclude its target (and the "excluded nothing" guard can't
      # see it). Resolve the target upstream and refuse: the allowlist is
      # contradictory, and only the human can say which side wins.
      tdir="$(cd "$(dirname "$DOTFILES/${symsrc[$i]}")" 2>/dev/null \
              && cd "$(dirname "$link")" 2>/dev/null && pwd -P || true)"
      case "$tdir" in
        "$dotfiles_abs" | "$dotfiles_abs"/*)
          rel="${tdir#"$dotfiles_abs"}"; rel="${rel#/}"
          if excluded "${rel:+$rel/}$(basename "$link")"; then
            echo "error: symlink ${symsrc[$i]} -> $link resolves into an excluded path; exclude the link too or drop the exclusion" >&2
            exit 1
          fi ;;
      esac
      cp -RL "$DOTFILES/${symsrc[$i]}" "$dst"
    fi
  done
fi

# 2. git identity split: vendor shared, strip the human's identity, overlay owns it.
shared="$OUT/.gitconfig.shared"
cp "$DOTFILES/home/.gitconfig" "$shared"
for key in user.name user.email github.user commit.gpgsign; do
  git config -f "$shared" --unset-all "$key" 2>/dev/null || true
done
cp "$OVERLAY/gitconfig" "$OUT/.gitconfig"

# 3. nonreagent overlay bin scripts (agent-only tools; e.g. the review watcher).
cp "$OVERLAY"/bin/* "$OUT/bin/"

# 3b. Agent-only skills from the overlay. Upstream owns the shared skill set; a
#     skill that exists only for @nonreagent lives in overlay/skills/<name>/ and
#     is vendored alongside it. Refuse to shadow an upstream skill — a name
#     collision means the skill graduated upstream and the overlay copy should be
#     deleted, not silently win.
if [ -d "$OVERLAY/skills" ]; then
  for d in "$OVERLAY"/skills/*/; do
    [ -d "$d" ] || continue
    name="$(basename "$d")"
    [ -e "$OUT/.agents/skills/$name" ] \
      && { echo "error: overlay skill '$name' also exists upstream; drop the overlay copy" >&2; exit 1; }
    cp -R "$d" "$OUT/.agents/skills/$name"
  done
fi

# 4. claude entrypoint + exe context + agent identity from the overlay (macos import dropped).
mkdir -p "$OUT/.claude"
cp "$OVERLAY/claude-CLAUDE.md" "$OUT/.claude/CLAUDE.md"
cp "$OVERLAY/exe.md"           "$OUT/.claude/exe.md"
cp "$OVERLAY/identity.md"      "$OUT/.claude/identity.md"

# 4b. Drop settings.json hook commands whose script the allowlist excluded, or
#     every event they fire on would report a missing file. Then prune the
#     groups and events left empty. Rewrite only when something is missing, so
#     an untouched file stays byte-identical to upstream.
settings="$OUT/.claude/settings.json"
missing="$(jq -r '.hooks[]?[]?.hooks[]?.command' "$settings" | while IFS= read -r cmd; do
  script="${cmd%% *}"
  case "$script" in "~/"*) [ -f "$OUT/${script#\~/}" ] || printf '%s\n' "$cmd" ;; esac
done | jq -R . | jq -s .)"
if [ "$missing" != "[]" ]; then
  jq --indent 2 --argjson missing "$missing" '
    .hooks |= (map_values(
      map(.hooks |= map(select(.command as $c | $missing | index($c) | not)))
      | map(select(.hooks | length > 0))
    ) | with_entries(select(.value | length > 0)))
  ' "$settings" > "$settings.tmp" && mv "$settings.tmp" "$settings"
fi

# 5. Append overlay: every file under overlay/append/ is appended verbatim (after
#    a blank-line separator) to the same-named vendored file. The content lives in
#    those files, not here — to change what the agent's shell or tmux gets, edit
#    overlay/append/*, never this script. Appending to a file upstream stopped
#    shipping is a build error, not a silent new file.
while IFS= read -r -d '' f; do
  rel="${f#"$OVERLAY/append/"}"
  [ -f "$OUT/$rel" ] || { echo "error: overlay/append/$rel: no vendored $rel to append to" >&2; exit 1; }
  { echo; cat "$f"; } >> "$OUT/$rel"
done < <(find "$OVERLAY/append" -type f -print0 | LC_ALL=C sort -z)

# 6. Silence "not added to PATH" noise: the checks run in .bash_profile at login,
#    before .bashrc.Linux, so patch the vendored copy directly — an append can't
#    reach it in time. Assert the knob still exists so upstream renaming it breaks
#    the build instead of silently shipping the noise.
grep -q '^BASH_REPORT_MISSING=true\b' "$OUT/.bash_profile" \
  || { echo "error: BASH_REPORT_MISSING=true not found in .bash_profile; upstream changed the knob" >&2; exit 1; }
perl -pi -e 's/^BASH_REPORT_MISSING=true\b/BASH_REPORT_MISSING=false/' "$OUT/.bash_profile"

# 7. Refuse to ship anything sensitive.
"$REPO/test/check-no-secrets.sh" "$OUT"

# 8. Vendor the shared placement engine and emit its manifest for home/. On the
#    VM, `deploy.sh apply` reconciles these into symlinks and `deploy.sh audit`
#    detects drift. File-level rows keep ~/.claude a real directory; the kept
#    links from 1b get a row of their own (find reports a link, never descends
#    into it), which is what keeps ~/.gemini a real directory too. Output is
#    sorted so re-builds are byte-identical (idempotency).
cp "$DOTFILES/deploy.sh" "$REPO/deploy.sh"
chmod +x "$REPO/deploy.sh"

# deploy.sh sources scripts/host-id.sh directly (it lives outside home/, so the
# manifest/allowlist machinery above never sees it) — vendor it alongside
# deploy.sh, or the VM's shell rc files and deploy.sh itself fail to source it.
mkdir -p "$REPO/scripts"
cp "$DOTFILES/scripts/host-id.sh" "$REPO/scripts/host-id.sh"

# setup.sh sources the shared step harness; like host-id.sh it lives outside
# home/, so vendor it by explicit copy.
cp "$DOTFILES/scripts/setup-lib.sh" "$REPO/scripts/setup-lib.sh"
chmod +x "$REPO/scripts/setup-lib.sh"

# deploy.sh and install.sh both whitespace-split the generated manifest, so a
# home/ path containing a space/tab would silently mis-split. Fail loudly here.
if ( cd "$OUT" && find . \( -type f -o -type l \) ) | grep -q '[[:space:]]'; then
  echo "error: a home/ path contains whitespace; the generated manifest is whitespace-delimited" >&2
  exit 1
fi

{
  echo "# GENERATED by build.sh — do not edit. Rebuild: ./build.sh"
  echo "# Consumed by ./deploy.sh (apply|audit) on the VM."
  ( cd "$OUT" && find . \( -type f -o -type l \) | LC_ALL=C sort ) | while IFS= read -r f; do
    rel="${f#./}"
    printf '%s\t%s\n' "home/$rel" "~/$rel"
  done
} > "$REPO/manifest"

echo "built $OUT"
