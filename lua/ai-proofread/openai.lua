-- AI Proofread: OpenAI-compatible chat backend
--
-- Talks to any server exposing the OpenAI v1/chat/completions API.
-- Unlike the local `ollama`/`fm` backends this sends reviewed text off the
-- machine, so it is strictly opt-in (backend = "openai" + an API key).
-- See docs/arch/adr.adoc for the privacy decision.

local limits = require("ai-proofread.limits")
local schema = require("ai-proofread.schema")

local M = {}

local function decode_json(value)
  local ok, decoded = pcall(vim.json.decode, value)
  if not ok then
    return nil, decoded
  end
  return decoded
end

-- Strip a leading/trailing Markdown code fence some models add around JSON.
local function strip_fence(text)
  local trimmed = vim.trim(text)
  local body = trimmed:match("^```[%w]*%s*\n(.-)\n```$")
  if body then
    return body
  end
  return trimmed
end

---Build the chat-completions endpoint from a base URL.
--
-- Accepts a bare host (https://api.openai.com), a versioned base
-- (https://host/v1) or a fully qualified endpoint.
function M.endpoint(url)
  local trimmed = (url or ""):gsub("/+$", "")
  if trimmed:match("/chat/completions$") then
    return trimmed
  end
  if trimmed:match("/v1$") then
    return trimmed .. "/chat/completions"
  end
  return trimmed .. "/v1/chat/completions"
end

-- OpenAI has no structured-output schema for older servers, so the required
-- JSON shape is described to the model in the system message instead of being
-- sent as `format`. The schema table doubles as an accurate description.
local function schema_hint(request_schema)
  local shape = request_schema or schema.general()
  local ok, encoded = pcall(vim.json.encode, shape)
  if not ok then
    return ""
  end
  return table.concat({
    "Return one JSON object only, of the form {\"findings\": [...]}.",
    "Each finding has string fields type, category, original, suggestion and message.",
    "Match this JSON schema exactly:",
    encoded,
  }, " ")
end

---Build an OpenAI chat-completions request.
--
-- Keeps the provider-shaped signature used by the controller:
--   build_request(model, prompt, system, keep_alive, format)
-- `keep_alive` is ignored (Ollama-only). `format` is the JSON schema used in
-- the review (schema.general()) or the rewrite (schema.rewrite()) pass.
function M.build_request(model, prompt, system, _keep_alive, format)
  local system_content = system .. " " .. schema_hint(format)
  return {
    model = model,
    temperature = 0,
    stream = false,
    response_format = { type = "json_object" },
    messages = {
      { role = "system", content = system_content },
      { role = "user", content = prompt },
    },
  }
end

---Decode an OpenAI chat-completions response body into a proofread document.
function M.decode_response(body)
  if type(body) ~= "string" or #body > limits.max_response_bytes then
    return nil, "response_too_large"
  end
  local envelope, transport_error = decode_json(body)
  if envelope == nil then
    return nil, "invalid_transport_json: " .. tostring(transport_error)
  end
  if type(envelope) ~= "table" then
    return nil, "invalid_transport_envelope"
  end
  if type(envelope.error) == "table" then
    local message = envelope.error.message or "request failed"
    return nil, "api_error: " .. tostring(message)
  end

  local choices = envelope.choices
  if type(choices) ~= "table" or type(choices[1]) ~= "table" then
    return nil, "empty_response"
  end
  local message = choices[1].message
  if type(message) ~= "table" then
    return nil, "empty_response"
  end

  local content = message.content
  -- Some servers return a structured content array; join text parts.
  if type(content) == "table" then
    local parts = {}
    for _, part in ipairs(content) do
      if type(part) == "table" and type(part.text) == "string" then
        parts[#parts + 1] = part.text
      end
    end
    content = table.concat(parts)
  end
  if type(content) ~= "string" or content == "" then
    return nil, "empty_response"
  end

  local document, document_error = decode_json(strip_fence(content))
  if document == nil then
    return nil, "invalid_model_json: " .. tostring(document_error)
  end
  -- Tolerate a model that wraps the document as a JSON string.
  if type(document) == "string" then
    document, document_error = decode_json(document)
    if document == nil then
      return nil, "invalid_nested_model_json: "
        .. tostring(document_error)
    end
  end
  if type(document) ~= "table" then
    return nil, "invalid_model_envelope"
  end
  return document
end

-- Resolve the API key from config or the configured environment variable.
local function resolve_key(config)
  if type(config.api_key) == "string" and config.api_key ~= "" then
    return config.api_key
  end
  local env_name = config.api_key_env or "OPENAI_API_KEY"
  local value = vim.env[env_name]
  if type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

-- Write the bearer header to a private, short-lived curl --config file so the
-- secret never appears in the process argument list.
local function write_header_config(key)
  local path = vim.fn.tempname()
  local handle = vim.uv.fs_open(path, "w", 384) -- 0600
  if not handle then
    return nil
  end
  local line = 'header = "Authorization: Bearer ' .. key .. '"\n'
  vim.uv.fs_write(handle, line, 0)
  vim.uv.fs_close(handle)
  return path
end

local function remove_quietly(path)
  if path then
    pcall(vim.uv.fs_unlink, path)
  end
end

local function request_command(config, timeout_ms, header_path)
  local command = {
    "curl",
    "--silent",
    "--show-error",
    "--fail-with-body",
    "--max-time",
    tostring(math.ceil(timeout_ms / 1000)),
    "--max-filesize",
    tostring(limits.max_response_bytes),
    "--header",
    "Content-Type: application/json",
    "--data-binary",
    "@-",
  }
  if header_path then
    vim.list_extend(command, { "--config", header_path })
  end
  command[#command + 1] = M.endpoint(config.url)
  return command
end

---Classify a failed curl invocation.
function M.classify_failure(result)
  local code = type(result) == "table" and result.code or nil
  if code == 28 or code == 124 then
    return "timeout", "the API did not respond before the timeout"
  end
  if code == 7 then
    return "connection_failed", "could not connect to the API endpoint"
  end
  -- 401/403/429 and other 4xx/5xx arrive as a nonzero curl code with the
  -- response body captured on stdout by --fail-with-body.
  if type(result) == "table" and type(result.stdout) == "string" then
    local err = decode_json(result.stdout)
    if type(err) == "table" and type(err.error) == "table" then
      return "api_error", tostring(err.error.message or err.error.type)
    end
  end
  if type(result) == "table" and type(result.stderr) == "string" then
    local detail = vim.trim(result.stderr)
    if detail ~= "" then
      return "transport_error", detail
    end
  end
  return "transport_error", nil
end

---Issue a chat-completions request and decode the proofread document.
function M.request(config, payload, callback)
  local key = resolve_key(config)
  if key == nil then
    callback("missing_api_key", nil, nil,
      "set openai.api_key or $" .. (config.api_key_env or "OPENAI_API_KEY"))
    return nil
  end
  local header_path = write_header_config(key)

  return vim.system(request_command(config, config.timeout_ms, header_path), {
    text = true,
    stdin = vim.json.encode(payload),
    timeout = config.timeout_ms,
  }, function(result)
    remove_quietly(header_path)
    vim.schedule(function()
      if result.code ~= 0 then
        local code, detail = M.classify_failure(result)
        callback(code, nil, result, detail)
        return
      end
      local document, err = M.decode_response(result.stdout)
      callback(err, document, result)
    end)
  end)
end

---Health check: confirm the endpoint answers an authenticated models probe.
function M.check(config)
  if not config.url or config.url == "" then
    return false, "openai.url is not configured"
  end
  local key = resolve_key(config)
  if key == nil then
    return false, "openai.api_key or $"
      .. (config.api_key_env or "OPENAI_API_KEY") .. " is not set"
  end

  local trimmed = (config.url or ""):gsub("/+$", ""):gsub("/chat/completions$", "")
  if not trimmed:match("/v1$") then
    trimmed = trimmed .. "/v1"
  end

  local header_path = write_header_config(key)
  local command = {
    "curl",
    "--silent",
    "--show-error",
    "--max-time",
    tostring(math.ceil((config.timeout_ms or 30000) / 1000)),
    "--config",
    header_path,
    trimmed .. "/models",
  }
  local result = vim.system(command, { text = true }):wait()
  remove_quietly(header_path)

  if result.code ~= 0 then
    local _, detail = M.classify_failure(result)
    return false, "OpenAI endpoint is not responding at " .. config.url
      .. (detail and (": " .. detail) or "")
  end
  return true
end

return M