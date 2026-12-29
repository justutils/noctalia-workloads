--!nonstrict

local snapshot = noctalia.state.get("wl_snapshot") or { items = {}, errors = {}, loading = true }
local query = ""
local requestCounter = 0

-- One small icon per kind, in the kind's color; the name shows on hover.
-- Tabler has no podman or LXC logo: a generic container / box stands in.
local BADGE = {
  docker = { label = "docker", glyph = "brand-docker", color = "#5aa0d8" },
  podman = { label = "podman", glyph = "container", color = "#b48ad8" },
  lxc = { label = "lxc", glyph = "box", color = "#e0a85a" },
  compose = { label = "compose", glyph = "stack-2", color = "outline" },
  vm = { label = "vm", glyph = "device-desktop", color = "primary" },
}

local render

local function send(action, key)
  requestCounter += 1
  noctalia.state.set("wl_command", {
    action = action,
    key = key,
    requestId = `panel-{requestCounter}-{noctalia.nowMs()}`,
  })
end

local HOME = noctalia.expandPath("~")

local function shortPath(path)
  if path == HOME or path:sub(1, #HOME + 1) == HOME .. "/" then
    return "~" .. path:sub(#HOME + 1)
  end
  return path
end

local function matches(item)
  if query == "" then
    return true
  end
  local needle = string.lower(query)
  return string.find(string.lower(item.name), needle, 1, true) ~= nil
    or string.find(string.lower(item.host), needle, 1, true) ~= nil
    or string.find(string.lower(item.kind), needle, 1, true) ~= nil
    or string.find(string.lower(item.stack or ""), needle, 1, true) ~= nil
    or string.find(string.lower(item.stackDir or ""), needle, 1, true) ~= nil
    or (item.kind == "compose" and string.find(string.lower(item.detail), needle, 1, true) ~= nil)
end

local function badge(kind)
  local spec = BADGE[kind] or BADGE.vm
  return ui.row({ width = 24, height = 24, align = "center", justify = "center", tooltip = spec.label }, {
    ui.glyph({ name = spec.glyph, size = 18, color = spec.color }),
  })
end

local function itemRow(item)
  local buttons = {}
  local isProject = item.kind == "compose" -- on disk only, no containers yet
  local detail = item.detail or ""
  if isProject then
    detail = `{noctalia.tr("panel.not_started")} · {shortPath(detail)}`
  end
  if item.running then
    table.insert(buttons, ui.button({
      key = `t-{item.key}`,
      glyph = "terminal-2",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("panel.terminal"),
      onClick = function() send("terminal", item.key) end,
    }))
  end
  table.insert(buttons, ui.button({
    key = `p-{item.key}`,
    glyph = item.running and "player-stop" or "player-play",
    variant = "ghost",
    controlSize = "sm",
    tooltip = noctalia.tr(isProject and "panel.compose_up" or item.running and "panel.stop" or "panel.start"),
    onClick = function() send(isProject and "compose_up" or item.running and "stop" or "start", item.key) end,
  }))

  return ui.row({
    key = item.key,
    gap = 10,
    paddingH = item.stack ~= nil and 24 or 12,
    paddingV = 8,
    radius = 12,
    align = "center",
    fill = item.running and "surface_container_high/0.6" or "surface_container_high/0.25",
  }, {
    ui.box({ width = 8, height = 8, radius = 4, fill = item.running and "primary" or "outline" }),
    ui.column({ flexGrow = 1, gap = 1 }, {
      ui.label({
        text = item.name,
        fontWeight = "semibold",
        color = item.running and "on_surface" or "on_surface_variant",
        maxLines = 1,
      }),
      ui.label({ text = detail, fontSize = 11, color = "outline", maxLines = 1, visible = detail ~= "" }),
    }),
    badge(item.kind),
    ui.row({ gap = 2, align = "center" }, buttons),
  })
end

-- Header of a compose stack: the counts cover the whole stack, also when the
-- search hides some of its containers.
local function stackRow(stack)
  local running, total = 0, 0
  local dir = ""
  for _, item in ipairs(snapshot.items or {}) do
    if item.stack == stack then
      total += 1
      dir = item.stackDir or dir
      if item.running then
        running += 1
      end
    end
  end
  local buttons = {}
  if running < total then
    table.insert(buttons, ui.button({
      key = `sp-{stack}`,
      glyph = "player-play",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("panel.stack_start"),
      onClick = function() send("stack_start", stack) end,
    }))
  end
  if running > 0 then
    table.insert(buttons, ui.button({
      key = `ss-{stack}`,
      glyph = "player-stop",
      variant = "ghost",
      controlSize = "sm",
      tooltip = noctalia.tr("panel.stack_stop"),
      onClick = function() send("stack_stop", stack) end,
    }))
  end
  return ui.row({ key = `s-{stack}`, gap = 10, paddingH = 12, paddingV = 4, align = "center" }, {
    ui.glyph({ name = "stack-2", size = 18, color = running > 0 and "primary" or "outline" }),
    ui.column({ flexGrow = 1, gap = 1 }, {
      ui.label({ text = stack, fontWeight = "bold", color = "on_surface", maxLines = 1 }),
      ui.label({ text = shortPath(dir), fontSize = 11, color = "outline", maxLines = 1, visible = dir ~= "" }),
    }),
    ui.label({ text = noctalia.tr("panel.count", { running = running, total = total }), fontSize = 11, color = "outline" }),
    ui.row({ gap = 2, align = "center" }, buttons),
  })
end

local function list()
  local children = {}
  local lastHost = nil
  local lastStack = nil
  local shown = 0
  for _, item in ipairs(snapshot.items or {}) do
    if matches(item) then
      shown += 1
      if item.host ~= lastHost then
        lastHost = item.host
        table.insert(children, ui.label({
          key = `h-{item.host}`,
          text = string.upper(item.host == "locale" and noctalia.tr("panel.local") or item.host),
          fontSize = 11,
          fontWeight = "bold",
          color = "outline",
        }))
      end
      if item.stack ~= nil and item.stack ~= lastStack then
        table.insert(children, stackRow(item.stack))
      end
      lastStack = item.stack
      table.insert(children, itemRow(item))
    end
  end
  if shown == 0 then
    table.insert(children, ui.label({
      text = snapshot.loading and noctalia.tr("panel.loading") or noctalia.tr("panel.empty"),
      color = "on_surface_variant",
    }))
  end
  return ui.scroll({ flexGrow = 1, gap = 6 }, children)
end

local function errorRows()
  local rows = {}
  for source, message in pairs(snapshot.errors or {}) do
    table.insert(rows, ui.label({
      key = `e-{source}`,
      text = `{source}: {message}`,
      fontSize = 11,
      color = "error",
      maxLines = 2,
    }))
  end
  return rows
end

render = function()
  local running = tonumber(snapshot.running) or 0
  local total = tonumber(snapshot.total) or 0
  local children = {
    ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = noctalia.tr("title"), fontSize = 17, fontWeight = "bold", flexGrow = 1 }),
      ui.label({ text = noctalia.tr("panel.count", { running = running, total = total }), color = "primary", fontSize = 12 }),
      ui.button({ glyph = "refresh", variant = "ghost", controlSize = "sm", tooltip = noctalia.tr("panel.refresh"), onClick = function() send("refresh", "") end }),
      ui.button({ glyph = "settings", variant = "ghost", controlSize = "sm", tooltip = noctalia.tr("panel.settings"), onClick = function() noctalia.openSettings() end }),
    }),
    ui.input({
      key = "query",
      value = query,
      placeholder = noctalia.tr("panel.search"),
      controlSize = "sm",
      onChange = function(value)
        query = value
        render()
      end,
    }),
  }
  for _, row in ipairs(errorRows()) do
    table.insert(children, row)
  end
  table.insert(children, list())
  panel.render(ui.column({ flexGrow = 1, gap = 10, padding = 4 }, children))
end

noctalia.state.watch("wl_snapshot", function(value)
  if type(value) == "table" then
    snapshot = value
    render()
  end
end)

render()

function onOpen(_context)
  noctalia.state.set("wl_panel_open", true)
end

function onClose()
  query = ""
  noctalia.state.set("wl_panel_open", false)
end
