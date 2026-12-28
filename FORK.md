# Maintaining abhi-k9/neo-tree.nvim

This fork tracks [Neo-tree main](https://github.com/nvim-neo-tree/neo-tree.nvim).
The original project, license and contributor history are preserved.
[abhi-k9/nvim-config](https://github.com/abhi-k9/nvim-config) installs one
checkout named `neo-tree.nvim` from this fork. Update its lockfile only
after verifying the merged commit.

## Changes to retain when syncing

- [#2132](https://github.com/nvim-neo-tree/neo-tree.nvim/pull/2132) gives
  each filesystem tree its own search. Both Plenary variants can run the
  plugin. Neovim owns the job channel, and cancellation invalidates the
  request before stopping that channel. Never signal a remembered PID.
  A kept filter may finish in another tab. A dismissed filter may clear
  only its original tree. Recheck ownership before drawing and selecting.
- [#2137](https://github.com/nvim-neo-tree/neo-tree.nvim/pull/2137) by
  [medricz](https://github.com/medricz) recognizes a leading unmerged
  record. A conflict can be the only change. Keep the parent marker and
  both hash widths when updating the porcelain parser.
- [#2135](https://github.com/nvim-neo-tree/neo-tree.nvim/pull/2135) sets
  LuaLS to Lua 5.1. Preserve the literal fuzzy search, compact ignored
  directories, preview bounds and window cleanup from [fork PR #1](https://github.com/abhi-k9/neo-tree.nvim/pull/1)
  and the Windows search root handling from [fork PR #2](https://github.com/abhi-k9/neo-tree.nvim/pull/2).

- Keep [#2123](https://github.com/nvim-neo-tree/neo-tree.nvim/pull/2123)
  by MaxWang007 and [#2125](https://github.com/nvim-neo-tree/neo-tree.nvim/pull/2125)
  by Oikantik Basu. Wait for a reveal decision and preserve displayed editor
  buffers during redirection. Recheck the window before a queued refresh
  starts a scan. A closed tree must stay closed.
- Preserve loaded sibling branches when grouping a lazy directory
  ([#2099](https://github.com/nvim-neo-tree/neo-tree.nvim/issues/2099)).
  If a restored buffer owns the usual tree name, keep it intact
  ([#1365](https://github.com/nvim-neo-tree/neo-tree.nvim/issues/1365)).
  Do not infer ownership of a file from its name during cleanup.
- Keep literal punctuation in full-path words with fd and find. Preserve
  the separate fuzzy sorter and the default basename glob mode.
- File creation must preserve a concurrent writer. The native Linux trash
  fallback reserves its metadata before moving the source. Exercise both
  collision and failed-write cases in a disposable data directory.
- Keep suggested parent names literal when expanding braces. Check both
  add commands against the limits in `:help neo-tree-file-actions`.
- Keep Git status with its worktree and check parent markers after a cached
  refresh. A closed symbol tree must ignore late server replies.
- Universal clipboard saves replace a complete file. Watch the directory
  so later replacements from another editor are still detected.

## Before updating the host pin

1. Fetch both main branches. Review upstream changes and merge them on a
   topic branch. Check for equivalent fixes before carrying patches forward.
   Leave upstream PR branches intact.
2. Follow [CONTRIBUTING.md](CONTRIBUTING.md) for the test matrix, StyLua
   and LuaLS. Repeat the search tests with the host's locked NUI and Plenary.
   Run the Git status specs in disposable worktrees. Check that a single
   `u UU` entry marks the file and its ancestors with either collector.
3. Run the host's [integration checks](https://github.com/abhi-k9/nvim-config/blob/main/docs/development/integration-checks.md#verify-neo-tree-external-search)
   with an attached UI, including overlapping queries, Backspace on a kept
   filter and closing the prompt during a tab switch. Verify native fallbacks
   and rebuild the offline kit after updating the lock.

Use upstream Plenary for the older editor matrix. Repeat on 0.12 and 0.13
with the host's exact Plenary and NUI pins in `.dependencies`. Keep just
one Plenary checkout there at a time. Run the full test command in
[CONTRIBUTING.md](CONTRIBUTING.md) after each change. The host also
wraps `renderer.show_nodes` for Scoper. Verify nested files, mixed
directories and restoration after disabling the filter.

The install scripts and `release.sh` describe upstream. Avoid running
the release helper on this fork. Review workflow pins separately and
keep the LuaRocks key out of pull request tests.
