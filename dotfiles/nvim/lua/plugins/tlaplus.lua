-- TLA+ support.
--
-- The tools (tlc, tlasany, pcal, tlafmt) come from
-- modules/home-manager/tools/tlaplus.nix. Neovim detects *.tla as the `tla`
-- filetype natively, and nvim-treesitter maps that filetype to its `tlaplus`
-- parser, so highlighting needs only the parser installed.
--
-- There is no TLA+ language server to wire up: the tooling is the TLC and SANY
-- command line, run from a terminal.
return {
  {
    "nvim-treesitter/nvim-treesitter",
    opts = function(_, opts)
      if type(opts.ensure_installed) == "table" then
        vim.list_extend(opts.ensure_installed, { "tlaplus" })
      end
    end,
  },

  -- conform has no built-in tlafmt definition, so declare one. --stdin keeps
  -- it on conform's default stdin/stdout path rather than rewriting the file.
  {
    "stevearc/conform.nvim",
    opts = {
      formatters = {
        tlafmt = {
          command = "tlafmt",
          args = { "--stdin" },
        },
      },
      formatters_by_ft = {
        tla = { "tlafmt" },
      },
    },
  },
}
