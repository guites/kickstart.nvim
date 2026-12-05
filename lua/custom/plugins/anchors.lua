-- Local module (lua/custom/anchors.lua), not a downloaded plugin: lazy.nvim
-- only imports this spec file, so set it up once the UI is ready.
vim.api.nvim_create_autocmd('VimEnter', {
  once = true,
  callback = function()
    require('custom.anchors').setup()
  end,
})

---@module 'lazy'
---@type LazySpec
return {}
