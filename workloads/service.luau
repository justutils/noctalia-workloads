--!nonstrict
-- Backend of Workloads. One singleton collects containers (docker, podman),
-- libvirt VMs and Proxmox guests into a single list and runs the actions. The
-- widget and the panel only talk to it through noctalia.state.

local SNAPSHOT_KEY = "wl_snapshot"
local COMMAND_KEY = "wl_command"

local snapshot = {
  revision = 0,
  updatedAt = 0,
  loading = true,
  items = {},
  errors = {},
  running = 0,
  total = 0,
}

local sources = {} -- name -> { items = {...}, error = string? }
local refreshing = false
local fastUntilMs = 0
local cachedToken = ""
local tokenRetryAtMs = 0
local panelOpen = false
local lastRequestId = nil
local projects = {} -- compose projects found on disk: { name, dir, realDir }
local missingDirs = {} -- configured compose folders that do not exist
local scanGeneration = 0

local function trim(value)
  return noctalia.string.trim(tostring(value or ""))
end

local function cfgString(key, fallback)
  local value = noctalia.getConfig(key)
  if type(value) == "string" and trim(value) ~= "" then
    return trim(value)
  end
  return fallback
end

local function cfgBool(key, fallback)
  local value = noctalia.getConfig(key)
  if type(value) == "boolean" then
    return value
  end
  return fallback
end

local function shellQuote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function shellJoin(args)
  local quoted = {}
  for _, value in ipairs(args) do
    table.insert(quoted, shellQuote(value))
  end
  return table.concat(quoted, " ")
end

-- ── snapshot ────────────────────────────────────────────────────────────────

-- Projects on disk whose containers do not exist (never started, or after a
-- `down`). Only when docker answered: otherwise every project would look so.
local function idleProjects()
  local rows = {}
  if sources.docker == nil or not sources.docker.ok then
    return rows
  end
  local existing = {}
  for _, item in ipairs(sources.docker.items) do
    if item.stackDir ~= nil then
      existing[item.stackDir] = true
    end
  end
  for _, project in ipairs(projects) do
    if not existing[project.dir] and not existing[project.realDir] then
      table.insert(rows, {
        key = `compose:{project.dir}`,
        source = "compose",
        kind = "compose",
        id = project.dir,
        name = project.name,
        host = "locale",
        running = false,
        detail = project.dir,
      })
    end
  end
  return rows
end

local function publish()
  local items = {}
  local errors = {}
  for name, source in pairs(sources) do
    for _, item in ipairs(source.items or {}) do
      table.insert(items, item)
    end
    if source.error ~= nil and source.error ~= "" then
      errors[name] = source.error
    end
  end
  local total = #items -- a project without containers is not a workload yet
  for _, item in ipairs(idleProjects()) do
    table.insert(items, item)
  end
  if #missingDirs > 0 then
    errors.compose = noctalia.tr("errors.compose_dir_missing", { dirs = table.concat(missingDirs, ", ") })
  end
  -- "locale" first, then the other hosts alphabetically; by name inside a host,
  -- with the containers of a compose stack kept together under the stack name
  table.sort(items, function(a, b)
    if a.host ~= b.host then
      if a.host == "locale" then
        return true
      elseif b.host == "locale" then
        return false
      end
      return a.host < b.host
    end
    local stackA, stackB = a.stack or "", b.stack or ""
    if stackA ~= stackB then
      local groupA = string.lower(stackA ~= "" and stackA or a.name)
      local groupB = string.lower(stackB ~= "" and stackB or b.name)
      if groupA ~= groupB then
        return groupA < groupB
      end
      return stackA < stackB
    end
    return string.lower(a.name) < string.lower(b.name)
  end)
  local running = 0
  for _, item in ipairs(items) do
    if item.running then
      running += 1
    end
  end
  snapshot.items = items
  snapshot.errors = errors
  snapshot.running = running
  snapshot.total = total
  snapshot.loading = false
  snapshot.updatedAt = os.time()
  snapshot.revision += 1
  noctalia.state.set(SNAPSHOT_KEY, snapshot)
end

local function findItem(key)
  for _, item in ipairs(snapshot.items) do
    if item.key == key then
      return item
    end
  end
  return nil
end

-- ── helpers for sources that may be missing or switched off ────────────────

-- docker and libvirt are socket-activated on many systems: polling them while
-- they are stopped would start them every few seconds. So they are only asked
-- when one of their units is already active; otherwise the source stays quiet.
local function anyUnitActive(units, callback)
  local index = 1
  local function try()
    local unit = units[index]
    if unit == nil then
      callback(false)
      return
    end
    index += 1
    local started = noctalia.runAsync({ "systemctl", "is-active", "--quiet", unit }, function(result)
      if result ~= nil and result.exitCode == 0 then
        callback(true)
      else
        try()
      end
    end, 3000)
    if not started then
      try()
    end
  end
  try()
end

-- ── docker / podman ─────────────────────────────────────────────────────────

-- The compose project a docker container belongs to. One-off containers
-- (`compose run`) are left out: compose start/stop does not touch them.
local function composeStack(bin, labels)
  if bin ~= "docker" or type(labels) ~= "string" then
    return nil
  end
  labels = "," .. labels
  if labels:find(",com.docker.compose.oneoff=True", 1, true) ~= nil then
    return nil
  end
  return labels:match(",com%.docker%.compose%.project=([^,]+)")
end

local function queryEngine(bin, done)
  local ok = false
  local started = noctalia.runAsync({ bin, "ps", "-a", "--format", "{{json .}}" }, function(result)
    local items = {}
    if result == nil or result.exitCode ~= 0 or result.timedOut then
      -- a daemon that is down or a missing permission is not an error worth
      -- a red icon: the source just has nothing to show
      noctalia.log(`workloads: {bin} ps failed: {trim(result and result.stderr or "")}`)
    else
      ok = true
      for line in (result.stdout .. "\n"):gmatch("(.-)\n") do
        line = trim(line)
        if line ~= "" then
          local row = noctalia.json.decode(line)
          if type(row) == "table" then
            local ports = tostring(row.Ports or "")
            local hostPort = ports:match(":(%d+)%->")
            local id = tostring(row.ID or row.Id or "")
            table.insert(items, {
              key = `{bin}:{id}`,
              source = bin,
              kind = bin,
              id = id,
              name = tostring(row.Names or id),
              host = "locale",
              running = tostring(row.State or "") == "running",
              detail = hostPort or tostring(row.Image or ""),
              stack = composeStack(bin, row.Labels),
              stackDir = composeStack(bin, row.Labels) ~= nil
                and ("," .. row.Labels):match(",com%.docker%.compose%.project%.working_dir=([^,]+)") or nil,
            })
          end
        end
      end
    end
    sources[bin] = { items = items, error = "", ok = ok }
    done()
  end, 10000)
  if not started then
    sources[bin] = { items = {}, error = "" }
    done()
  end
end

local function refreshEngine(bin, done)
  if not noctalia.commandExists(bin) then
    sources[bin] = { items = {}, error = "" }
    done()
    return
  end
  if bin == "docker" and noctalia.getenv("DOCKER_HOST") == nil then
    anyUnitActive({ "docker.service" }, function(active)
      if active then
        queryEngine(bin, done)
      else
        sources[bin] = { items = {}, error = "" }
        done()
      end
    end)
    return
  end
  queryEngine(bin, done)
end

-- ── compose projects on disk ────────────────────────────────────────────────

-- Hidden folders, node_modules and vendor are skipped: packages ship compose
-- files of their own. Prints: missing<TAB>dir, or
-- project<TAB>dir<TAB>real dir<TAB>COMPOSE_PROJECT_NAME<TAB>name from the file
local SCAN_SCRIPT = [=[
for r do
  if [ -d "$r" ]; then
    find -H "$r" -mindepth 1 -maxdepth 5 \( -name '.?*' -o -name node_modules -o -name vendor \) -prune \
      -o -type f \( -name compose.yaml -o -name compose.yml -o -name docker-compose.yaml -o -name docker-compose.yml \) \
      -print 2>/dev/null
  else
    printf 'missing\t%s\n' "$r"
  fi
done | head -n 500 | while IFS= read -r f; do
  case "$f" in missing*) printf '%s\n' "$f"; continue ;; esac
  d=${f%/*}
  real=$(cd "$d" 2>/dev/null && pwd -P) || continue
  env=$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$d/.env" 2>/dev/null | head -n 1)
  name=$(sed -n 's/^name:[[:space:]]*//p' "$f" 2>/dev/null | head -n 1)
  printf 'project\t%s\t%s\t%s\t%s\n' "$d" "$real" "$env" "$name"
done
]=]

-- Same precedence as compose: .env, then `name:` in the file, then the folder.
local function projectName(dir, envName, fileName)
  for _, raw in ipairs({ envName, fileName }) do
    local name = trim((raw:gsub("%s+#.*$", ""))):gsub("^[\"'](.*)[\"']$", "%1")
    if name:match("^[a-z0-9][a-z0-9_-]*$") ~= nil then
      return name
    end
  end
  local base = dir:match("([^/]+)/*$") or dir
  local name = string.lower(base):gsub("[^a-z0-9_-]", ""):gsub("^[_-]+", "")
  return name ~= "" and name or base
end

local function scanProjects()
  scanGeneration += 1
  local generation = scanGeneration
  local argv = { "sh", "-c", SCAN_SCRIPT, "sh" }
  local configured = noctalia.getConfig("compose_dirs")
  if type(configured) == "table" then
    for _, dir in ipairs(configured) do
      dir = trim(dir)
      if dir ~= "" then
        dir = noctalia.expandPath(dir)
        table.insert(argv, #dir > 1 and (dir:gsub("/+$", "")) or dir)
      end
    end
  end
  if #argv == 4 or not cfgBool("local_docker", true) or not noctalia.commandExists("docker") then
    projects = {}
    missingDirs = {}
    return
  end
  noctalia.runAsync(argv, function(result)
    if generation ~= scanGeneration then
      return
    end
    if result == nil or result.exitCode ~= 0 or result.timedOut then
      noctalia.log(`workloads: compose scan failed: {trim(result and result.stderr or "")}`)
      return
    end
    local found, missing, seen = {}, {}, {}
    for line in result.stdout:gmatch("[^\n]+") do
      local dir, realDir, envName, fileName = line:match("^project\t([^\t]+)\t([^\t]+)\t([^\t]*)\t(.*)$")
      if dir ~= nil then
        if not seen[realDir] then
          seen[realDir] = true
          table.insert(found, { name = projectName(dir, envName, fileName), dir = dir, realDir = realDir })
        end
      else
        table.insert(missing, line:match("^missing\t(.*)$"))
      end
    end
    projects = found
    missingDirs = missing
    if not refreshing then
      publish()
    end
  end, 20000)
end

-- ── libvirt ─────────────────────────────────────────────────────────────────

local function libvirtUri()
  return cfgString("libvirt_uri", "qemu:///system")
end

local function queryLibvirt(done)
  local started = noctalia.runAsync({ "virsh", "-c", libvirtUri(), "list", "--all" }, function(result)
    local items = {}
    if result == nil or result.exitCode ~= 0 or result.timedOut then
      noctalia.log(`workloads: virsh list failed: {trim(result and result.stderr or "")}`)
    else
      for line in (result.stdout .. "\n"):gmatch("(.-)\n") do
        local id, name, state = line:match("^%s*([%-%d]+)%s+(%S+)%s+(.-)%s*$")
        if id ~= nil and name ~= nil then
          table.insert(items, {
            key = `libvirt:{name}`,
            source = "libvirt",
            kind = "vm",
            id = name,
            name = name,
            host = "locale",
            running = state == "running",
            detail = "",
          })
        end
      end
    end
    sources.libvirt = { items = items, error = "" }
    done()
  end, 10000)
  if not started then
    sources.libvirt = { items = {}, error = "" }
    done()
  end
end

local function refreshLibvirt(done)
  if not noctalia.commandExists("virsh") then
    sources.libvirt = { items = {}, error = "" }
    done()
    return
  end
  -- only the system connection is socket-activated; a session one is just asked
  if libvirtUri():find("/system", 1, true) == nil then
    queryLibvirt(done)
    return
  end
  anyUnitActive({ "libvirtd.service", "virtqemud.service" }, function(active)
    if active then
      queryLibvirt(done)
    else
      sources.libvirt = { items = {}, error = "" }
      done()
    end
  end)
end

-- ── Proxmox ─────────────────────────────────────────────────────────────────

local function proxmoxBase()
  if not cfgBool("proxmox_enabled", true) then
    return nil
  end
  local url = cfgString("proxmox_url", "")
  if url == "" then
    return nil
  end
  return (url:gsub("/+$", ""))
end

-- The token comes from a command the user configures (pass, secret-tool...):
-- it never sits in the config or in the repo, and is kept in memory only.
local function withToken(callback)
  if cachedToken ~= "" then
    callback(cachedToken, nil)
    return
  end
  local command = cfgString("proxmox_token_command", "")
  if command == "" then
    callback(nil, "proxmox_token_command is not set")
    return
  end
  -- a failing command (locked password store, missing tool) is not retried at
  -- every poll: that would pop a passphrase prompt every few seconds
  if noctalia.nowMs() < tokenRetryAtMs then
    callback(nil, "the token command failed, retrying later")
    return
  end
  local started = noctalia.runAsync(command, function(result)
    local token = trim(result and result.stdout or "")
    if result == nil or result.exitCode ~= 0 or token == "" then
      tokenRetryAtMs = noctalia.nowMs() + 60000
      callback(nil, "the token command failed")
      return
    end
    cachedToken = token
    callback(token, nil)
  end, 15000)
  if not started then
    tokenRetryAtMs = noctalia.nowMs() + 60000
    callback(nil, "could not run the token command")
  end
end

local function proxmoxRequest(method, path, callback)
  local base = proxmoxBase()
  if base == nil then
    callback(false, 0, nil)
    return
  end
  withToken(function(token, err)
    if token == nil then
      callback(false, 0, err)
      return
    end
    local sent = noctalia.http({
      url = base .. "/api2/json" .. path,
      method = method,
      headers = { "Authorization: PVEAPIToken=" .. token },
      allow_insecure_tls = cfgBool("proxmox_insecure", false),
    }, function(response)
      if response.status == 401 or response.status == 403 then
        cachedToken = "" -- reread the token next time: it may have been rotated
      end
      callback(response.ok and response.status >= 200 and response.status < 300, response.status, response.body)
    end)
    if not sent then
      callback(false, 0, "request not sent")
    end
  end)
end

local function refreshProxmox(done)
  if proxmoxBase() == nil then
    sources.proxmox = { items = {}, error = "" }
    done()
    return
  end
  proxmoxRequest("GET", "/cluster/resources?type=vm", function(ok, status, body)
    local items = {}
    local err = ""
    if not ok then
      err = status == 0 and tostring(body or "Proxmox not reachable") or `Proxmox answered {status}`
    else
      local decoded = noctalia.json.decode(body)
      local rows = type(decoded) == "table" and decoded.data or nil
      if type(rows) ~= "table" then
        err = "unexpected Proxmox answer"
      else
        for _, r in ipairs(rows) do
          if (r.type == "qemu" or r.type == "lxc") and r.template ~= 1 then
            local vmid = tonumber(r.vmid) or 0
            table.insert(items, {
              key = `pve:{r.type}/{vmid}`,
              source = "proxmox",
              kind = r.type == "qemu" and "vm" or "lxc",
              id = tostring(vmid),
              name = tostring(r.name or `{r.type}-{vmid}`),
              host = tostring(r.node or "proxmox"),
              node = tostring(r.node or ""),
              ptype = tostring(r.type),
              running = r.status == "running",
              detail = `#{vmid}`,
            })
          end
        end
      end
    end
    sources.proxmox = { items = items, error = err }
    done()
  end)
end

local function firstIpv4(decoded, ptype)
  local function usable(ip)
    return ip ~= nil and ip ~= "" and ip:sub(1, 4) ~= "127." and ip:sub(1, 8) ~= "169.254."
  end
  local data = type(decoded) == "table" and decoded.data or nil
  if type(data) ~= "table" then
    return nil
  end
  if ptype == "lxc" then
    for _, iface in ipairs(data) do
      local ip = tostring(iface.inet or ""):match("^([%d%.]+)")
      if iface.name ~= "lo" and usable(ip) then
        return ip
      end
    end
  else
    for _, iface in ipairs(data.result or {}) do
      if iface.name ~= "lo" then
        for _, addr in ipairs(iface["ip-addresses"] or {}) do
          if addr["ip-address-type"] == "ipv4" and usable(addr["ip-address"]) then
            return addr["ip-address"]
          end
        end
      end
    end
  end
  return nil
end

-- ── refresh loop ────────────────────────────────────────────────────────────

local function refreshAll()
  if refreshing then
    return
  end
  refreshing = true
  local jobs = {}
  if cfgBool("local_docker", true) then
    table.insert(jobs, function(done) refreshEngine("docker", done) end)
  end
  if cfgBool("local_podman", true) then
    table.insert(jobs, function(done) refreshEngine("podman", done) end)
  end
  if cfgBool("local_libvirt", true) then
    table.insert(jobs, refreshLibvirt)
  end
  table.insert(jobs, refreshProxmox)

  -- a disabled source must not keep showing its old rows
  local active = {}
  if cfgBool("local_docker", true) then active.docker = true end
  if cfgBool("local_podman", true) then active.podman = true end
  if cfgBool("local_libvirt", true) then active.libvirt = true end
  if proxmoxBase() ~= nil then active.proxmox = true end
  for name in pairs(sources) do
    if not active[name] then
      sources[name] = nil
    end
  end

  local remaining = #jobs
  local function oneDone()
    remaining -= 1
    if remaining == 0 then
      refreshing = false
      publish()
    end
  end
  for _, job in ipairs(jobs) do
    job(oneDone)
  end
end

-- The list is only read in full while the panel is open (or just after an
-- action); with the panel closed the bar counter gets by with a slow poll.
local function intervalMs()
  if noctalia.nowMs() < fastUntilMs then
    return 2000
  end
  local key = panelOpen and "refresh_interval" or "idle_refresh_interval"
  local seconds = tonumber(noctalia.getConfig(key)) or (panelOpen and 5 or 30)
  return math.max(2, seconds) * 1000
end

-- ── actions ─────────────────────────────────────────────────────────────────

-- A toast only has room for a few lines and docker puts the actual cause last:
-- drop its boilerplate so the cause is not the part that gets cut.
local function shortError(err)
  local lines = {}
  for line in (tostring(err or "") .. "\n"):gmatch("(.-)\n") do
    line = trim(line)
    line = line:gsub("^Error response from daemon: ", "")
    line = line:gsub("^failed to set up container networking: ", "")
    line = line:gsub("^failed to create endpoint %S+ on network %S+: ", "")
    line = line:gsub("^driver failed programming external connectivity on endpoint %S+ %(%x+%): ", "")
    if line ~= "" and line:match("^Error: failed to start containers:") == nil
      and line:match("^failed to start containers:") == nil then
      table.insert(lines, line)
    end
  end
  return #lines > 0 and table.concat(lines, "\n") or "failed"
end

local function afterAction(ok, what, err)
  if not ok then
    noctalia.log(`workloads: {what} failed: {trim(err)}`)
    noctalia.notifyError("Workloads", `{what}: {shortError(err)}`)
  end
  -- states change over a few seconds: poll faster for a while
  fastUntilMs = noctalia.nowMs() + 12000
  noctalia.setUpdateInterval(intervalMs())
  refreshAll()
end

local function runTerminal(command)
  if not noctalia.runInTerminal(command) then
    noctalia.notifyError("Workloads", "could not open a terminal")
  end
end

local function sshTo(ip)
  if not noctalia.commandExists("ssh") then
    noctalia.notifyError("Workloads", "ssh is not installed")
    return
  end
  runTerminal(shellJoin({ "ssh", `{cfgString("ssh_user", "root")}@{ip}` }))
end

local function doTerminal(item)
  if item.source == "docker" or item.source == "podman" then
    runTerminal(shellJoin({
      item.source, "exec", "-it", item.id, "sh", "-c",
      "command -v bash >/dev/null 2>&1 && exec bash || exec sh",
    }))
  elseif item.source == "libvirt" then
    if not noctalia.commandExists("ssh") and not noctalia.commandExists("virsh") then
      noctalia.notifyError("Workloads", "neither ssh nor virsh is installed")
      return
    end
    local uri = libvirtUri()
    local script = table.concat({
      `ip=$(virsh -c {shellQuote(uri)} domifaddr {shellQuote(item.id)} 2>/dev/null`,
      " | awk '/ipv4/{split($4,a,\"/\");print a[1];exit}');",
      ` if [ -n "$ip" ]; then exec ssh {shellQuote(cfgString("ssh_user", "root"))}@"$ip";`,
      ` else exec virsh -c {shellQuote(uri)} console {shellQuote(item.id)}; fi`,
    })
    runTerminal(shellJoin({ "sh", "-c", script }))
  elseif item.source == "proxmox" then
    local path
    if item.ptype == "lxc" then
      path = `/nodes/{item.node}/lxc/{item.id}/interfaces`
    else
      path = `/nodes/{item.node}/qemu/{item.id}/agent/network-get-interfaces`
    end
    proxmoxRequest("GET", path, function(ok, _status, body)
      local ip = nil
      if ok then
        ip = firstIpv4(noctalia.json.decode(body), item.ptype)
      end
      if ip == nil then
        noctalia.notifyError("Workloads", `no IP address for {item.name}`)
        return
      end
      sshTo(ip)
    end)
  end
end

local function doPower(item, start)
  local verb = start and "start" or "stop"
  if item.source == "docker" or item.source == "podman" then
    noctalia.runAsync({ item.source, verb, item.id }, function(result)
      afterAction(result ~= nil and result.exitCode == 0, `{verb} {item.name}`, result and result.stderr or "")
    end, 60000)
  elseif item.source == "libvirt" then
    local virVerb = start and "start" or "shutdown"
    noctalia.runAsync({ "virsh", "-c", libvirtUri(), virVerb, item.id }, function(result)
      afterAction(result ~= nil and result.exitCode == 0, `{verb} {item.name}`, result and result.stderr or "")
    end, 60000)
  elseif item.source == "proxmox" then
    local action = start and "start" or "shutdown"
    proxmoxRequest("POST", `/nodes/{item.node}/{item.ptype}/{item.id}/status/{action}`, function(ok, status, body)
      afterAction(ok, `{verb} {item.name}`, ok and "" or `Proxmox answered {status}`)
    end)
  end
end

-- Compose finds the containers by project name, so the compose file is not
-- needed, and it follows depends_on for the order.
local function doStackPower(stack, start)
  local known = false
  for _, item in ipairs(snapshot.items) do
    if item.stack == stack then
      known = true
      break
    end
  end
  if not known then
    return
  end
  local verb = start and "start" or "stop"
  local started = noctalia.runAsync({ "docker", "compose", "--progress", "quiet", "-p", stack, verb }, function(result)
    afterAction(result ~= nil and result.exitCode == 0, `{verb} {stack}`, result and result.stderr or "")
  end, 60000) -- the longest the shell allows
  if not started then
    afterAction(false, `{verb} {stack}`, "could not run docker compose")
  end
end

-- The first `up` may pull, build or fail on a missing .env: it runs in a
-- terminal, where all of that is visible.
local function doComposeUp(item)
  -- compose tells projects apart by name only: a second one with the same name
  -- would replace the containers of the first
  for _, other in ipairs(snapshot.items) do
    if other.stack == item.name then
      noctalia.notifyError("Workloads", noctalia.tr("errors.compose_name_taken", { name = item.name, dir = other.stackDir or "?" }))
      return
    end
  end
  runTerminal(shellJoin({
    "sh", "-c",
    'cd "$1" && docker compose up -d; printf "\\n%s" "$2"; read -r _',
    "sh", item.id, noctalia.tr("panel.press_enter"),
  }))
end

local function executeCommand(command)
  if type(command) ~= "table" then
    return
  end
  -- the same request can arrive twice (state watchers fire on re-set)
  if command.requestId ~= nil and command.requestId == lastRequestId then
    return
  end
  lastRequestId = command.requestId
  if command.action == "refresh" then
    scanProjects()
    refreshAll()
    return
  end
  if command.action == "stack_start" or command.action == "stack_stop" then
    doStackPower(tostring(command.key or ""), command.action == "stack_start")
    return
  end
  local item = findItem(tostring(command.key or ""))
  if item == nil then
    return
  end
  if command.action == "compose_up" and item.source == "compose" then
    doComposeUp(item)
  elseif command.action == "start" then
    doPower(item, true)
  elseif command.action == "stop" then
    doPower(item, false)
  elseif command.action == "terminal" then
    doTerminal(item)
  end
end

noctalia.state.watch(COMMAND_KEY, executeCommand)
noctalia.state.watch("wl_panel_open", function(value)
  panelOpen = value == true
  noctalia.setUpdateInterval(intervalMs())
  if panelOpen then
    scanProjects()
    refreshAll() -- fresh data the moment the panel shows
  end
end)
noctalia.setUpdateInterval(intervalMs())
noctalia.state.set(SNAPSHOT_KEY, snapshot)
refreshAll()

function update()
  noctalia.setUpdateInterval(intervalMs())
  refreshAll()
end

function onConfigChanged()
  cachedToken = ""
  tokenRetryAtMs = 0
  scanProjects()
  noctalia.setUpdateInterval(intervalMs())
  refreshAll()
end

function onIpc(event, _payload)
  if event == "refresh" then
    refreshAll()
  end
end
