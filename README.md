# nonreagent/dotfiles

Built agent home for **Agent Norton (@nonreagent)** on exe.dev VMs — a curated
subset of [`nonrational/dotfiles`](https://github.com/nonrational/dotfiles) plus
an agent-identity overlay.

## How it works

- `allowlist` (hand-edited — the selection layer) names which upstream paths the
  agent gets; `build.sh` reads each path's target + OS condition from
  `nonrational/dotfiles`'s `manifest` (the placement layer) and materializes it
  into `home/`. A `!path` line subtracts that path from the selection
  (gitignore-style, but exclusions always win — no re-inclusion).
- `build.sh` clones [`nonrational/dotfiles`](https://github.com/nonrational/dotfiles)
  fresh from GitHub, copies that subset into the committed `home/` tree, and
  applies the `@nonreagent` overlay (git identity + `gh` auth, a macOS-free
  `CLAUDE.md`, path-noise silencing, plus `overlay/append/*` blocks appended
  verbatim to same-named vendored files — shell env, tmux). Agent-only skills
  that don't exist upstream live in `overlay/skills/<name>/` and are vendored
  into `home/.agents/skills/`; a name that also exists upstream fails the build,
  so the overlay copy gets deleted rather than silently shadowing it. It runs
  anywhere. It also emits this repo's own `manifest` (generated — do not edit; one row per
  `home/` file) and vendors `deploy.sh`, the shared upstream placement engine.
- `install.sh` (run on the VM) is a thin pre-flight over `deploy.sh apply`,
  which symlinks every file under `home/` into `$HOME`. `~/.claude` stays a
  real directory, so Claude's runtime state never enters the repo, and
  `.config/`/`.codex/` are never touched.

## Build

    ./build.sh            # clones nonrational/dotfiles + overlay -> home/
    ./test/run.sh         # idempotency, secret hygiene, identity, base preservation
    git add home && git commit && git push

By default `build.sh` builds from the pushed state of `nonrational/dotfiles`, so
it reflects what's on GitHub — not uncommitted local edits. To build a local
checkout (the mac edit→build loop), point it at one:

    DOTFILES=~/.dotfiles ./build.sh   # build uncommitted edits

`SOURCE_REPO=<url> ./build.sh` overrides which repo gets cloned.

To see how an unmerged upstream PR (or branch) lands here before it merges:

    scripts/upstream-check.sh <PR number | branch>

It builds the change and its merge-base in a throwaway worktree, runs the `./test/run.sh` gate against the change, loads the built tmux config, and prints the diff the change makes to `home/` and `manifest`. It never touches the live checkout.

## Install (on an exe.dev VM)

    git clone https://github.com/nonreagent/dotfiles ~/.dotfiles
    cd ~/.dotfiles
    ./install.sh
    gh auth login                 # as @nonreagent
    ~/.claude/sync-plugins.sh     # install enabled Claude plugins

`./deploy.sh audit` reports drift (missing links, edited-in-place files) against
the manifest at any time.

### Review watcher (optional)

Autonomously react to PR reviews on @nonreagent's open PRs. One-time setup on the VM:

    ~/bin/setup-review-watcher     # creates ~/.review-watcher, installs + enables the systemd unit

Observe: `journalctl -u review-watcher -f` · attach reactions: `tmux -S ~/.review-watcher/tmux.sock attach`.
Pause: `touch ~/.review-watcher/PAUSED` or `sudo systemctl stop review-watcher`.

Reviews: request a review from @nonreagent on a PR by an allowlisted author and the watcher launches a reviewer session that approves or requests changes; re-request for another pass. While any watcher session works a PR, @nonreagent is its assignee, so `assignee:nonreagent` lists the PRs in flight. The sweep clears any @nonreagent assignment without a live session, including ones made by hand. After upgrading, run `~/bin/setup-review-watcher` to install the review playbook, then `sudo systemctl restart review-watcher` to load the new code (enabling a running service does not restart it; the restart kills in-flight sessions, whose traps unassign and whose work retries on the next poll).

Expired `claude` login: the watcher holds reactions and the journal names the fix (`claude auth login`); reactions resume on the next poll after you log in.
Design + plan: `docs/superpowers/specs/2026-07-08-review-watcher-design.md`, `docs/superpowers/plans/2026-07-08-review-watcher.md`, `docs/superpowers/specs/2026-10-14-review-watcher-reviewer-design.md`, `docs/superpowers/plans/2026-10-14-review-watcher-reviewer.md`.

### Clipboard bridge

`~/bin/wl-paste` is a shim, not Wayland. Claude Code on Linux falls back to `wl-paste` for ctrl+v image paste once `xclip` fails without a display; the shim answers by fetching the image from the mac over `127.0.0.1:2224`, a port the mac's ssh config reverse-forwards into every `*.exe.xyz` session. Nothing runs between pastes and only images cross. The mac half (launch agent, ssh include) lives in `nonrational/dotfiles`. Design: `docs/superpowers/specs/2026-09-07-clipboard-bridge-design.md`, plan: `docs/superpowers/plans/2026-09-07-clipboard-bridge.md`.

### Moshi hook auto-update (optional)

`~/bin/moshi-hook-update` runs `moshi-hook update` and restarts the `moshi-hook` user service only when the version changed, since a restart drops any approval in flight. A daily systemd user timer runs it. One-time setup on the VM:

    ~/bin/setup-moshi-update      # writes + enables moshi-hook-update.{service,timer} under ~/.config/systemd/user

Check: `systemctl --user list-timers moshi-hook-update.timer` · logs: `journalctl --user -u moshi-hook-update`. Run now: `systemctl --user start moshi-hook-update`.

## Sync

- **Source edits:** push to `nonrational/dotfiles`, then `./build.sh` here picks
  them up. To preview uncommitted edits, `DOTFILES=~/.dotfiles ./build.sh`.
- **VM:** `git pull` (symlinks make it live immediately). Re-run `./install.sh`
  when files were added, moved, or removed — it links new files via `deploy.sh
  apply` and prunes symlinks left dangling by a move/removal. `./deploy.sh
  audit` confirms no drift at any time.
