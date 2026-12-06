local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not (vim.uv or vim.loop).fs_stat(lazypath) then
  local lazyrepo = "https://github.com/folke/lazy.nvim.git"
  local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "--branch=stable", lazyrepo, lazypath })
  if vim.v.shell_error ~= 0 then
    vim.api.nvim_echo({
      { "Failed to clone lazy.nvim:\n", "ErrorMsg" },
      { out, "WarningMsg" },
      { "\nPress any key to exit..." },
    }, true, {})
    vim.fn.getchar()
    os.exit(1)
  end
end
vim.opt.rtp:prepend(lazypath)

require("lazy").setup({
  spec = {
    -- add LazyVim and import its plugins
    { "LazyVim/LazyVim", import = "lazyvim.plugins" },
    -- import/override with your plugins
    { import = "plugins" },
  },
  defaults = {
    -- By default, only LazyVim plugins will be lazy-loaded. Your custom plugins will load during startup.
    -- If you know what you're doing, you can set this to `true` to have all your custom plugins lazy-loaded by default.
    lazy = false,
    -- It's recommended to leave version=false for now, since a lot the plugin that support versioning,
    -- have outdated releases, which may break your Neovim install.
    version = false, -- always use the latest git commit
    -- version = "*", -- try installing the latest stable version for plugins that support semver
  },
  -- Plugin lockfile ownership.
  --
  -- This repository owns lazy-lock.json: chezmoi installs it as
  -- ~/.config/nvim/lazy-lock.json. Ordinary startup must never write that
  -- file, or the next `chezmoi apply` would discard whatever startup recorded
  -- and the two owners would fight. `missing = false` stops lazy.nvim from
  -- installing missing plugins (and rewriting the lockfile) on its own.
  --
  -- First machine or newly added plugins: `dotfiles-nvim-lock restore`.
  -- Deliberate plugin updates: `:Lazy update`, then `dotfiles-nvim-lock sync`
  -- and commit the result (see docs/operations/nvim-plugins.md).
  install = {
    missing = false,
    colorscheme = { "tokyonight", "habamax" },
  },
  -- Check-only: git fetch and report. It never installs, updates, or writes
  -- the lockfile, so it cannot drift the managed file.
  checker = {
    enabled = true, -- check for plugin updates periodically
    notify = false, -- notify on update
  }, -- automatically check for plugin updates
  performance = {
    rtp = {
      -- disable some rtp plugins
      disabled_plugins = {
        "gzip",
        -- "matchit",
        -- "matchparen",
        -- "netrwPlugin",
        "tarPlugin",
        "tohtml",
        "tutor",
        "zipPlugin",
      },
    },
  },
})
