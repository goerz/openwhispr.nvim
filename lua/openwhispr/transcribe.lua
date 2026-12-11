-- Speech to text: OpenWhispr CLI, with parakeet-mlx as fallback.
local M = {}

local OPENWHISPR_UNREACHABLE = 2 -- exit code: desktop app (backend) not reachable

local function executable(exe)
  return type(exe) == "string" and vim.fn.executable(exe) == 1
end

local function first_line(s)
  s = vim.trim(s or "")
  return s:match("[^\n]*") or s
end

local function parakeet(opts, path, cb)
  local exe = opts.transcription.parakeet
  local outdir = vim.fn.tempname()
  vim.fn.mkdir(outdir, "p")
  local cmd = { exe, path, "--output-format", "txt", "--output-dir", outdir }
  if opts.transcription.parakeet_model then
    vim.list_extend(cmd, { "--model", opts.transcription.parakeet_model })
  end
  vim.system(cmd, { text = true, timeout = opts.transcription.timeout * 1000 }, function(res)
    vim.schedule(function()
      local stem = vim.fn.fnamemodify(path, ":t:r")
      local txt = vim.fs.joinpath(outdir, stem .. ".txt")
      local text
      if res.code == 0 and vim.uv.fs_stat(txt) then
        text = vim.trim(table.concat(vim.fn.readfile(txt), "\n"))
      end
      vim.fn.delete(outdir, "rf")
      if text then
        cb(nil, text, "parakeet-mlx")
      else
        cb(("parakeet-mlx failed (exit %d): %s"):format(res.code, first_line(res.stderr)))
      end
    end)
  end)
end

local function u32(n)
  return string.char(
    n % 256,
    math.floor(n / 0x100) % 256,
    math.floor(n / 0x10000) % 256,
    math.floor(n / 0x1000000) % 256
  )
end

---Write a copy of the PCM WAV file at `path` with `seconds` of silence at the
---end. Returns the path of the copy, or nil if the file has another format.
function M.pad(path, seconds)
  local f = io.open(path, "rb")
  local wav = f and f:read("*a")
  if f then
    f:close()
  end
  if not wav or wav:sub(1, 4) ~= "RIFF" or wav:sub(9, 12) ~= "WAVE" then
    return nil
  end
  local function int(pos, bytes)
    local n = 0
    for i = bytes - 1, 0, -1 do
      n = n * 256 + (wav:byte(pos + i) or 0)
    end
    return n
  end
  local pos, byte_rate, block = 13, nil, nil
  while pos + 8 <= #wav do
    local id, size = wav:sub(pos, pos + 3), int(pos + 4, 4)
    if id == "fmt " then
      -- Zero bytes are silence only in signed PCM (more than 8 bits).
      if int(pos + 8, 2) ~= 1 or int(pos + 22, 2) <= 8 then
        return nil
      end
      byte_rate, block = int(pos + 16, 4), int(pos + 20, 2)
    elseif id == "data" then
      if not byte_rate or block == 0 then
        return nil
      end
      local data = wav:sub(pos + 8, pos + 7 + size)
      local silence = ("\0"):rep(math.floor(seconds * byte_rate / block) * block)
      local head = wav:sub(13, pos - 1)
      local body = "WAVE" .. head .. "data" .. u32(#data + #silence) .. data .. silence
      local copy = vim.fn.tempname() .. ".wav"
      local out = io.open(copy, "wb")
      if not out then
        return nil
      end
      out:write("RIFF", u32(#body), body)
      out:close()
      return copy
    end
    pos = pos + 8 + size + size % 2
  end
  return nil
end

---Transcribe the WAV file at `path`. Calls `cb(err, text, backend)` on the
---main loop.
function M.run(opts, path, cb)
  local seconds = opts.transcription.trailing_silence
  local padded = seconds > 0 and M.pad(path, seconds) or nil
  if not padded then
    return M.transcribe(opts, path, cb)
  end
  M.transcribe(opts, padded, function(...)
    vim.fn.delete(padded)
    cb(...)
  end)
end

---Transcribe the file at `path` as it is.
function M.transcribe(opts, path, cb)
  local exe = opts.transcription.openwhispr
  local can_fallback = executable(opts.transcription.parakeet)
  if not executable(exe) then
    if can_fallback then
      return parakeet(opts, path, cb)
    end
    return cb("neither the openwhispr CLI nor parakeet-mlx is executable")
  end
  local cmd = { exe, "--local", "transcribe", path, "--format", "text" }
  if opts.transcription.model then
    vim.list_extend(cmd, { "--model", opts.transcription.model })
  end
  vim.system(cmd, { text = true, timeout = opts.transcription.timeout * 1000 }, function(res)
    vim.schedule(function()
      if res.code == 0 then
        cb(nil, vim.trim(res.stdout or ""), "openwhispr")
      elseif res.code == OPENWHISPR_UNREACHABLE and can_fallback then
        parakeet(opts, path, cb)
      else
        cb(("openwhispr failed (exit %d): %s"):format(res.code, first_line(res.stderr)))
      end
    end)
  end)
end

---Fetch the OpenWhispr dictionary. Calls `cb(words)` on the main loop with a
---(possibly empty) list of strings; failures are silent.
function M.dictionary(opts, cb)
  local exe = opts.transcription.openwhispr
  if not executable(exe) then
    return cb({})
  end
  vim.system(
    { exe, "--local", "dictionary", "list" },
    { text = true, timeout = 10000 },
    function(res)
      vim.schedule(function()
        local words = {}
        if res.code == 0 then
          local ok, data = pcall(vim.json.decode, res.stdout or "")
          if ok and type(data) == "table" then
            for _, item in ipairs(data) do
              local w = type(item) == "table" and item.word or item
              if type(w) == "string" and w ~= "" then
                table.insert(words, w)
              end
            end
          end
        end
        cb(words)
      end)
    end
  )
end

return M
