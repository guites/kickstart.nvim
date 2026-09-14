-- Markdown authoring: in-buffer rendering for everyday reading, browser preview
-- when a page has mermaid diagrams that need to actually be drawn.

---@module 'lazy'
---@type LazySpec
return {
  -- Renders headings, tables, callouts, code blocks and links directly in the
  -- buffer. Mermaid blocks are only styled here, not drawn -- use the browser
  -- preview below for those.
  {
    'MeanderingProgrammer/render-markdown.nvim',
    dependencies = {
      'nvim-treesitter/nvim-treesitter',
      { 'nvim-tree/nvim-web-devicons', enabled = vim.g.have_nerd_font },
    },
    ft = { 'markdown', 'codecompanion' },
    ---@module 'render-markdown'
    ---@type render.md.UserConfig
    opts = {
      -- Show the raw source of whatever line the cursor is on, so editing still
      -- works against real text instead of the rendered view.
      anti_conceal = { enabled = true },
      code = {
        width = 'block',
        right_pad = 2,
      },
      heading = {
        sign = false,
      },
      completions = { lsp = { enabled = true } },
    },
    keys = {
      {
        '<leader>mr',
        '<cmd>RenderMarkdown toggle<cr>',
        ft = 'markdown',
        desc = '[M]arkdown toggle [R]ender',
      },
    },
  },

  -- Browser preview with live sync. Bundles mermaid, so diagrams render for real.
  {
    'iamcco/markdown-preview.nvim',
    cmd = { 'MarkdownPreview', 'MarkdownPreviewStop', 'MarkdownPreviewToggle' },
    ft = { 'markdown' },
    -- Build from source rather than vim.fn['mkdp#util#install'](): the upstream
    -- prebuilt binary is a pkg snapshot of an old Node and segfaults against
    -- glibc 2.39, so the plugin falls back to `node app/index.js` instead.
    build = 'cd app && npm install',
    init = function()
      vim.g.mkdp_filetypes = { 'markdown' }
      -- Keep the browser tab open when switching buffers; closing it is explicit.
      vim.g.mkdp_auto_close = 0
      vim.g.mkdp_theme = 'dark'
    end,
    keys = {
      {
        '<leader>mp',
        '<cmd>MarkdownPreviewToggle<cr>',
        ft = 'markdown',
        desc = '[M]arkdown [P]review in browser',
      },
    },
  },
}
