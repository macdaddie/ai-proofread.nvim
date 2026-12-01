-- Optional local quality check: nvim --headless -u tests/minimal_init.lua
--   -i NONE -l tests/fm_benchmark.lua
local adapters = require("ai-proofread.adapters")
local fm = require("ai-proofread.fm")
local prompt = require("ai-proofread.prompt")
local validator = require("ai-proofread.validate")
local config = require("ai-proofread.config").merge({ backend = "fm" })

local cases = {
  {
    file = "001-spelling.adoc",
    expected = { "speling", "auter", "recieved", "definetly", "agenst" },
    clean = { "colour", "organise" },
  },
  {
    file = "002-grammar.adoc",
    expected = { "She don't", "Him and I" },
    clean = { "The team are", "Whom did you invite" },
  },
  {
    file = "003-punctuation.adoc",
    expected = { "Its a beautiful day", "The cats tail", "lets go" },
    clean = { "He, she, and I went shopping" },
  },
}

-- Thirty-seven short, labelled passages plus the three document fixtures.
local short_cases = {
  { "Teh parcel arrived on Tuesday.", "Teh" },
  { "The report seperate the costs by month.", "seperate" },
  { "An error occured during the meeting.", "occured" },
  { "Please accomodate the late arrival.", "accomodate" },
  { "The enviroment affects the outcome.", "enviroment" },
  { "That was a wierd coincidence.", "wierd" },
  { "Wait untill the next train.", "untill" },
  { "Put the date on the calender.", "calender" },
  { "The goverment announced the result.", "goverment" },
  { "The event was sucessful.", "sucessful" },
  { "Check the adress before posting.", "adress" },
  { "My freind lives nearby.", "freind" },
  { "She don't enjoy the delay.", "She don't" },
  { "They was ready for the visit.", "They was" },
  { "He have the right documents.", "He have" },
  { "I has already sent the form.", "I has" },
  { "There is many reasons to wait.", "There is many" },
  { "Those document need checking.", "Those document" },
  { "We was on time yesterday.", "We was" },
  { "It don't look right to me.", "It don't" },
  { "She were at the meeting.", "She were" },
  { "These idea sound promising.", "These idea" },
  { "They has finished the report.", "They has" },
  { "I am agree with the decision.", "am agree" },
  { "Its raining outside.", "Its" },
  { "Dont worry about the delay.", "Dont" },
  { "We cant leave before noon.", "cant" },
  { "The childrens toys are upstairs.", "childrens" },
  { "Where are you going", "Where are you going" },
  { "Lets begin the review.", "Lets" },
  { "I didnt see the message.", "didnt" },
  { "Theyre ready to leave.", "Theyre" },
  { "The dogs bowl is empty.", "dogs" },
  { "The team are working on the draft.", nil },
  { "Whom did you invite to the meeting?", nil },
  { "The colour is lovely and the plans are organised.", nil },
  { "He, she, and I went shopping.", nil },
}
for index, entry in ipairs(short_cases) do
  cases[#cases + 1] = {
    name = string.format("passage-%02d", index),
    text = entry[1],
    expected = entry[2] and { entry[2] } or {},
    clean = entry[2] and {} or { entry[1] },
  }
end
assert(#cases == 40)

local total_found, total_expected, total_clean_changed = 0, 0, 0
for _, case in ipairs(cases) do
  local name = case.file or case.name
  local text = case.text or table.concat(vim.fn.readfile(
    "tests/fixtures/review_corpus/" .. case.file
  ), "\n")
  for _, phrase in ipairs(case.expected) do
    assert(text:find(phrase, 1, true), name .. ": missing label " .. phrase)
  end
  for _, phrase in ipairs(case.clean) do
    assert(text:find(phrase, 1, true), name .. ": missing clean label " .. phrase)
  end
  local chunks = adapters.prepare(
    case.file and "asciidoc" or "text", text, config.fm.chunk_size
  )
  local found, rejected, clean_changed = {}, {}, {}
  local raw_categories, broad_corrections = {}, 0
  local started = vim.uv.hrtime()
  for _, chunk in ipairs(chunks) do
    local finished, err, document = false
    local handle = fm.request(config.fm, fm.build_request(
      prompt.build(chunk.review_text, config.checks, config.long_sentence),
      prompt.system
    ), function(failure, result)
      err, document, finished = failure, result, true
    end)
    if not vim.wait(config.fm.timeout_ms + 1000, function()
      return finished
    end) then
      handle:kill(15)
      error(name .. ": fm timed out")
    end
    if err then error(name .. ": " .. err) end
    local findings = assert(validator.validate_document(document))
    for _, finding in ipairs(findings) do
      local category = finding.category or "unknown"
      raw_categories[category] = (raw_categories[category] or 0) + 1
    end
    local checked = validator.validate_findings(findings, chunk, config)
    for _, entry in ipairs(checked.rejected) do
      rejected[entry.reason] = (rejected[entry.reason] or 0) + 1
    end
    for _, finding in ipairs(checked.valid) do
      if #case.expected == 0 then
        clean_changed[finding.source_start_byte] = true
      end
      if finding.type == "correction"
        and #finding.original >= 20
        and finding.original:match("[%.!?]$")
      then
        broad_corrections = broad_corrections + 1
      end
      for _, phrase in ipairs(case.expected) do
        if finding.source_text:find(phrase, 1, true) then
          found[phrase] = true
        end
      end
      for _, phrase in ipairs(case.clean) do
        if finding.source_text:find(phrase, 1, true) then
          clean_changed[phrase] = true
        end
      end
    end
  end
  local hits, false_positives = 0, 0
  for _, phrase in ipairs(case.expected) do
    if found[phrase] then hits = hits + 1 end
  end
  for _ in pairs(clean_changed) do
    false_positives = false_positives + 1
  end
  total_found = total_found + hits
  total_expected = total_expected + #case.expected
  total_clean_changed = total_clean_changed + false_positives
  print(string.format(
    "%s: %d/%d expected found, %d clean changed, %d broad corrections, %.1fs",
    name, hits, #case.expected, false_positives, broad_corrections,
    (vim.uv.hrtime() - started) / 1e9
  ))
  print("  raw by category: " .. vim.inspect(raw_categories))
  print("  rejected by reason: " .. vim.inspect(rejected))
end
print(string.format(
  "Total: %d/%d expected found, %d clean changed (40 passages)",
  total_found, total_expected, total_clean_changed
))
