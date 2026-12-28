local git = require("neo-tree.git")
local utils = require("neo-tree.utils")
local u = require("tests.utils")
local uv = vim.uv or vim.loop

local function git_cmd(repo, ...)
  local output = vim.fn.system(vim.list_extend({ "git", "-C", repo }, { ... }))
  assert(vim.v.shell_error == 0, output)
  return vim.trim(output)
end

local function commit(repo)
  git_cmd(repo, "add", "--all")
  -- Keep the fixture independent of the user's identity, signing and commit hooks.
  git_cmd(
    repo,
    "-c",
    "user.name=Neo-tree tests",
    "-c",
    "user.email=neo-tree@example.com",
    "-c",
    "commit.gpgsign=false",
    "-c",
    "core.hooksPath=" .. utils.path_join(repo, ".git", "disabled-hooks"),
    "commit",
    "--quiet",
    "-m",
    "test commit"
  )
end

describe("git status with a baseline", function()
  local repo, tracked_file, base

  before_each(function()
    require("neo-tree").setup({ filesystem = { use_libuv_file_watcher = false } })
    require("neo-tree").ensure_config()

    repo = utils.normalize_path(assert(uv.fs_realpath(u.fs.create_temp_dir())))
    git_cmd(repo, "init", "--quiet")
    tracked_file = utils.path_join(repo, "tracked.txt")
    u.fs.write_file(tracked_file, { "before" })
    commit(repo)
    base = git_cmd(repo, "rev-parse", "HEAD")
    u.fs.write_file(tracked_file, { "after" })
    commit(repo)
  end)

  after_each(function()
    u.clear_environment()
    u.fs.remove_dir(repo, true)
  end)

  -- Run each collector against a fresh worktree so a cache hit cannot
  -- conceal a parser failure in the other collector.
  for _, mode in ipairs({ "sync", "async" }) do
    it(
      "reports a lone merge conflict without changing the index or file (" .. mode .. ")",
      function()
        local other = git_cmd(repo, "rev-parse", "HEAD")
        git_cmd(repo, "checkout", "--quiet", "--detach", base)
        u.fs.write_file(tracked_file, { "ours" })
        commit(repo)
        local merge = vim.fn.system({
          "git",
          "-C",
          repo,
          "-c",
          "user.name=Neo-tree tests",
          "-c",
          "user.email=neo-tree@example.com",
          "-c",
          "rerere.enabled=false",
          "merge",
          "--no-commit",
          other,
        })
        assert.are.equal(1, vim.v.shell_error, merge)
        local entries = git_cmd(repo, "ls-files", "--stage")
        local contents = vim.fn.readfile(tracked_file, "b")
        local status
        if mode == "async" then
          git.status_async(repo, nil, { batch_size = 1 }, function(root)
            status = root and git.worktrees[root].status
          end)
          u.wait_for(function()
            return status ~= nil
          end)
        else
          status = git.status(repo)
        end
        assert.are.same({ [tracked_file] = "UU" }, status)
        assert.are.equal(entries, git_cmd(repo, "ls-files", "--stage"))
        assert.are.same(contents, vim.fn.readfile(tracked_file, "b"))
      end
    )
  end

  it("collapses ignored directories only when requested and keeps untracked files", function()
    local build = utils.path_join(repo, "build")
    local object = utils.path_join(build, "main.o")
    local source = utils.path_join(repo, "src", "main.cpp")
    u.fs.write_file(utils.path_join(repo, ".gitignore"), { "build/" })
    u.fs.write_file(object)
    u.fs.write_file(source)
    local bases = { [repo] = base }
    local compact, _, diff = git.status(repo, bases, false, {
      untracked_files = "all",
      ignored = "matching",
    })
    assert.are.equal("!", compact[build])
    assert.is_nil(compact[object])
    assert.are.equal("!", git.find_existing_status_code(object))
    assert.are.equal("?", compact[source])
    assert.are.equal("M.", diff[tracked_file])

    local detailed = git.status(repo, bases, false, { untracked_files = "all" })
    assert.are.equal("!", detailed[object])
    assert.are.equal("?", detailed[source])
  end)

  it("drops a removed worktree and reparses identical status after restoration", function()
    u.fs.write_file(tracked_file, { "changed" })
    local before = git.status(repo)
    assert.is_truthy(before[tracked_file])
    local metadata = utils.path_join(repo, ".git")
    local hidden = utils.path_join(repo, "saved-git")
    assert(uv.fs_rename(metadata, hidden))
    git.status(repo)
    assert.is_nil(git.worktrees[repo])
    assert.is_nil(git.find_existing_status_code(tracked_file))
    assert(uv.fs_rename(hidden, metadata))
    local restored = git.status(repo)
    assert.are.same(before, restored)
  end)

  it("does not reuse file-only status when directory markers are requested", function()
    local parent = utils.path_join(repo, "dir")
    u.fs.write_file(utils.path_join(parent, "added.txt"))
    git_cmd(repo, "add", "dir")
    local files = git.status(repo, nil, true)
    assert.is_nil(files[parent])
    local tree = git.status(repo, nil, false)
    assert.is_truthy(tree[parent])
  end)

  it("completes a cached asynchronous refresh without a baseline", function()
    u.fs.write_file(tracked_file, { "changed" })
    git.status(repo)
    local completed
    git.status_async(repo, nil, {}, function(root)
      completed = root
    end)
    assert(vim.wait(3000, function()
      return completed == repo
    end))
    assert.is_truthy(git.find_existing_status_code(tracked_file))
  end)

  it("preserves uncommitted changes on a cached asynchronous baseline diff", function()
    u.fs.write_file(tracked_file, { "changed" })
    local original = git.status(repo)
    local completed
    git.status_async(repo, { [repo] = base }, {}, function(root)
      completed = root
    end)
    assert(vim.wait(3000, function()
      return completed == repo
    end))
    assert.are.same(original, git.worktrees[repo].status)
    assert.are.equal("M.", git.worktrees[repo].status_diff[base][tracked_file])
  end)

  if not utils.is_windows then
    it("preserves embedded and trailing newlines in worktree paths", function()
      local child = utils.path_join(repo, "inside\nrepo\n")
      u.fs.create_dir(child)
      git_cmd(child, "init", "--quiet")
      local root, metadata, superproject = git.find_worktree_info(child)
      assert.are.equal(child, root)
      assert.are.equal(utils.path_join(child, ".git"), metadata)
      assert.is_nil(superproject)
    end)
  end

  it("returns committed changes on repeated requests with unchanged git status", function()
    local bases = { [repo] = base }
    local expected_diff = { [tracked_file] = "M." }
    local status, _, diff = git.status(repo, bases)
    assert.are.same({}, status)
    assert.are.same(expected_diff, diff)

    status, _, diff = git.status(repo, bases)
    assert.are.same({}, status)
    assert.are.same(expected_diff, diff)
    assert.are.equal("M.", git.find_existing_status_code(tracked_file, bases))
  end)

  it("compares against a new baseline even when git status is unchanged", function()
    git.status(repo, { [repo] = base })

    local bases = { [repo] = "HEAD" }
    local status, _, diff = git.status(repo, bases)
    assert.are.same({}, status)
    assert.are.same({}, diff)
    assert.is_nil(git.find_existing_status_code(tracked_file, bases))
  end)

  it("updates the diff after a commit leaves the working tree clean", function()
    local bases = { [repo] = base }
    git.status(repo, bases)

    local added_file = utils.path_join(repo, "added.txt")
    u.fs.write_file(added_file, { "new file" })
    commit(repo)

    local status, _, diff = git.status(repo, bases)
    assert.are.same({}, status)
    assert.are.same({ [tracked_file] = "M.", [added_file] = "A." }, diff)
    assert.are.equal("A.", git.find_existing_status_code(added_file, bases))
  end)
end)
