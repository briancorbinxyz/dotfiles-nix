-- Lean 4 support.
--
-- The toolchain, and therefore the `lean --server` language server this talks
-- to, comes from elan (modules/home-manager/tools/lean.nix). There is no
-- separate LSP package: lean.nvim starts the server shipped with whichever
-- toolchain the project's lean-toolchain file selects.
--
-- A new file rather than an addition to briancorbinxyz.lua, which is still the
-- stock LazyVim example spec and short-circuits with `if true then return {} end`.
--
-- Lazy-loading on ft is safe here: Neovim detects *.lean natively, so the
-- filetype fires without this plugin being loaded first.
return {
  {
    "Julian/lean.nvim",
    ft = "lean",
    dependencies = {
      "neovim/nvim-lspconfig",
      "nvim-lua/plenary.nvim",
    },
    opts = {
      -- Empty table means "use the defaults", which is what starts the Lean
      -- LSP. Omitting the key entirely would leave the server unconfigured.
      lsp = {},

      -- <LocalLeader> mappings in Lean buffers, and the infoview showing the
      -- goal state at the cursor — the thing that makes interactive proving
      -- workable at all.
      mappings = true,
      infoview = {
        autoopen = true,
      },

      -- Type \alpha, \to, \forall and get the actual characters. Lean source is
      -- full of them and Mathlib is unreadable without this.
      abbreviations = {
        enable = true,
      },
    },
  },

  -- Highlighting for Lean. Guarded against ensure_installed = "all", which is a
  -- string rather than a list and would break list_extend.
  {
    "nvim-treesitter/nvim-treesitter",
    opts = function(_, opts)
      if type(opts.ensure_installed) == "table" then
        vim.list_extend(opts.ensure_installed, { "lean" })
      end
    end,
  },
}
