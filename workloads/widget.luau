--!nonstrict

local PANEL_ID = "justutils/workloads:manager"
local snapshot = noctalia.state.get("wl_snapshot") or { running = 0, total = 0, loading = true, errors = {} }
local requestId = 0

local function hasErrors()
  for _ in pairs(snapshot.errors or {}) do
    return true
  end
  return false
end

local function render()
  local running = tonumber(snapshot.running) or 0
  local total = tonumber(snapshot.total) or 0
  local children = {
    ui.glyph({
      name = "server-2",
      size = 16,
      color = hasErrors() and "error" or "on_surface",
    }),
    ui.label({
      text = snapshot.loading and "…" or tostring(running),
      fontWeight = "bold",
      color = "on_surface",
    }),
  }
  local container = barWidget.isVertical() and ui.column or ui.row
  barWidget.render(container({ gap = 5, align = "center" }, children))
  barWidget.setTooltip(noctalia.tr("widget.tooltip", { running = running, total = total }))
end

noctalia.state.watch("wl_snapshot", function(value)
  if type(value) == "table" then
    snapshot = value
    render()
  end
end)

noctalia.setUpdateInterval(10000)
render()

function update()
  render()
end

function onClick()
  noctalia.togglePanel(PANEL_ID)
end

function onRightClick()
  requestId += 1
  noctalia.state.set("wl_command", { action = "refresh", requestId = `widget-{requestId}` })
end
