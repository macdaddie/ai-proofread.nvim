local limits = require("ai-proofread.limits")
local validator = require("ai-proofread.validate")

local M = {}

-- Spell suggestions are guesses, not model-verified corrections.
function M.find(buffer, chunk, options, accepted)
  local ok, candidates = pcall(vim.api.nvim_buf_call, buffer, function()
    local previous = vim.bo.spelllang
    vim.bo.spelllang = "en_gb"
    local checked, result = pcall(function()
      local found = {}
      for _, item in ipairs(vim.spell.check(chunk.review_text)) do
        if item[2] == "bad" and #found < limits.max_findings then
          local suggestion = vim.fn.spellsuggest(item[1], 1)[1]
          if suggestion and suggestion ~= item[1] then
            found[#found + 1] = {
              word = item[1],
              suggestion = suggestion,
              start_byte = item[3],
            }
          end
        end
      end
      return found
    end)
    vim.bo.spelllang = previous
    if not checked then error(result) end
    return result
  end)
  if not ok then
    return {}, candidates
  end

  local findings = {}
  for _, candidate in ipairs(candidates) do
    local offsets = {}
    for byte = 1, #candidate.word do
      offsets[byte] = chunk.offset_map[candidate.start_byte + byte - 1]
    end
    local word_chunk = {
      review_text = candidate.word,
      document_text = chunk.document_text,
      offset_map = offsets,
      protected_spans = chunk.protected_spans,
    }
    local finding = validator.validate_finding({
      type = "correction",
      category = "spelling",
      original = candidate.word,
      suggestion = candidate.suggestion,
      message = "Possible misspelling (dictionary guess; review before applying).",
    }, word_chunk, options)
    if finding then
      local covered = false
      for _, prior in ipairs(accepted) do
        if finding.source_start_byte <= prior.source_end_byte
          and finding.source_end_byte >= prior.source_start_byte
        then
          covered = true
          break
        end
      end
      if not covered then
        finding.manual_only = true
        findings[#findings + 1] = finding
      end
    end
  end
  return findings
end

return M
