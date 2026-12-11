local M = {}
function M.rainbow_delimiters()
  local highlight = require("configs.ui.color").get_rainbow_highlights()
  local rainbow_delimiters = require("rainbow-delimiters")
  vim.g.rainbow_delimiters = {
    strategy = {
      [''] = rainbow_delimiters.strategy['global'],
      vim = rainbow_delimiters.strategy['local'],
    },
    query = {
      [''] = 'rainbow-delimiters',
      latex = 'rainbow-blocks',
      lua = 'rainbow-blocks',
    },
    highlight = highlight,
  }
end

return M
