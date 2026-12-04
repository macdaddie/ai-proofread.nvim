local M = {}

function M.check(config)
  local provider, provider_config
  if config.backend == "fm" then
    provider = require("ai-proofread.fm")
    provider_config = config.fm
  elseif config.backend == "openai" then
    provider = require("ai-proofread.openai")
    provider_config = config.openai
  else
    provider = require("ai-proofread.ollama")
    provider_config = config.ollama
  end
  local ok, message = provider.check(provider_config)
  if ok then
    local suffix = ""
    if config.backend == "ollama" then
      local loaded = provider.loaded_models(provider_config)
      if loaded and #loaded > 0 then
        suffix = " (loaded: " .. table.concat(loaded, ", ") .. ")"
      end
    end
    vim.notify(
      "AI Proofread: " .. config.backend .. " backend is available" .. suffix,
      vim.log.levels.INFO
    )
    return true
  end

  vim.notify("AI Proofread: " .. message, vim.log.levels.ERROR)
  return false, message
end

return M
