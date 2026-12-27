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
