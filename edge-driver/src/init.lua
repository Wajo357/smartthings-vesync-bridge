local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local cosock = require "cosock"
local socket = require "cosock.socket"
local http = require "cosock.socket.http"
local ltn12 = require "ltn12"
local json = require "st.json"
local log = require "log"

local mist_cap = capabilities["yellowdrum27443.mistLevel"]
local target_hum_cap = capabilities["yellowdrum27443.targetHumidity"]
local mode_cap = capabilities["yellowdrum27443.humidifierMode"]
local tank_cap = capabilities["yellowdrum27443.waterTank"]

local PARENT_DNI = "wajo357-vesync-bridge"
local PARENT_PROFILE = "vesync-humidifier-parent-v4"
local CHILD_PROFILE = "vesync-humidifier-child-v4"
local UDP_PORT = 5069
local HTTP_TIMEOUT = 4
local CMD_HOLD_SEC = 8

local discovered_ip = nil
local sync_loop_started = false

local function emit_delta(device, key, cap_event)
  local raw_val = cap_event.value
  local val_str = type(raw_val) == "table" and tostring(raw_val.value) or tostring(raw_val)
  local field = "ev_" .. key
  if device:get_field(field) ~= val_str then
    device:set_field(field, val_str, { persist = false })
    device:emit_event(cap_event)
  end
end

local function clear_ev_fields(device)
  device:set_field("ev_switch", nil, { persist = false })
  device:set_field("ev_humidity", nil, { persist = false })
  device:set_field("ev_mist", nil, { persist = false })
  device:set_field("ev_target_hum", nil, { persist = false })
  device:set_field("ev_mode", nil, { persist = false })
  device:set_field("ev_water", nil, { persist = false })
end

local function set_cmd_hold(device, key)
  device:set_field("cmd_ts_" .. key, os.time(), { persist = false })
end

local function is_cmd_held(device, key)
  local ts = device:get_field("cmd_ts_" .. key)
  return ts ~= nil and (os.time() - ts) < CMD_HOLD_SEC
end

local function get_parent(driver)
  for _, dev in ipairs(driver:get_devices()) do
    if dev.device_network_id == PARENT_DNI then
      return dev
    end
  end
  return nil
end

local function get_bridge_url(parent)
  local prefs = (parent and parent.preferences) or {}
  local ip = prefs.bridgeIpOverride
  if not ip or ip == "" then
    ip = discovered_ip or (parent and parent:get_field("discovered_ip"))
  end
  if not ip or ip == "" then
    return nil
  end
  local port = tonumber(prefs.bridgePort) or 5068
  return string.format("http://%s:%d", ip, port)
end

local function discover_bridge_udp()
  local udp = socket.udp()
  udp:setoption("broadcast", true)
  udp:settimeout(2)
  udp:sendto("DISCOVER_VESYNC_BRIDGE", "255.255.255.255", UDP_PORT)
  local data, ip = udp:receivefrom()
  pcall(function() udp:close() end)
  if data and ip then
    local ok, parsed = pcall(json.decode, data)
    if ok and parsed and parsed.service == "vesync-bridge" then
      discovered_ip = ip
      log.info("Discovered VeSync Pi Bridge at " .. ip)
      return ip
    end
  end
  return nil
end

local function http_get_json(url)
  local resp_chunks = {}
  local _, code = http.request({
    url = url,
    method = "GET",
    sink = ltn12.sink.table(resp_chunks),
    timeout = HTTP_TIMEOUT,
  })
  if code == 200 then
    local ok, parsed = pcall(json.decode, table.concat(resp_chunks))
    if ok then return parsed end
  end
  return nil
end

local function http_post_json(url, body_tbl)
  local body_str = json.encode(body_tbl)
  local resp_chunks = {}
  local _, code = http.request({
    url = url,
    method = "POST",
    headers = {
      ["Content-Type"] = "application/json",
      ["Content-Length"] = tostring(#body_str),
    },
    source = ltn12.source.string(body_str),
    sink = ltn12.sink.table(resp_chunks),
    timeout = HTTP_TIMEOUT,
  })
  return code == 200
end

local function find_child(driver, vesync_id)
  local dni = "vesync-" .. tostring(vesync_id)
  for _, dev in ipairs(driver:get_devices()) do
    if dev.device_network_id == dni then
      return dev
    end
  end
  return nil
end

local function apply_item_state(device, item)
  if item.online then
    device:online()
  else
    device:offline()
  end

  if not is_cmd_held(device, "switch") then
    if item.switch == "on" then
      emit_delta(device, "switch", capabilities.switch.switch.on())
    else
      emit_delta(device, "switch", capabilities.switch.switch.off())
    end
  end

  if item.humidity ~= nil then
    emit_delta(device, "humidity", capabilities.relativeHumidityMeasurement.humidity(tonumber(item.humidity)))
  end

  if item.waterSensor == "dry" then
    emit_delta(device, "water", tank_cap.status({ value = "empty" }))
  else
    emit_delta(device, "water", tank_cap.status({ value = "ok" }))
  end

  if item.mistLevel ~= nil and not is_cmd_held(device, "mist") then
    emit_delta(device, "mist", mist_cap.level({ value = tonumber(item.mistLevel) }))
  end

  if item.targetHumidity ~= nil and not is_cmd_held(device, "target_hum") then
    emit_delta(device, "target_hum", target_hum_cap.humidity({ value = tonumber(item.targetHumidity), unit = "%" }))
  end

  if item.mode ~= nil and not is_cmd_held(device, "mode") then
    emit_delta(device, "mode", mode_cap.mode({ value = tostring(item.mode) }))
  end
end

local function sync_devices(driver, parent)
  local base_url = get_bridge_url(parent)
  if not base_url then
    discover_bridge_udp()
    base_url = get_bridge_url(parent)
    if not base_url then return end
  end

  local payload = http_get_json(base_url .. "/api/devices")
  if not payload or not payload.devices then
    return
  end

  for idx, item in ipairs(payload.devices) do
    if idx == 1 then
      parent:set_field("vesync_id", item.id, { persist = true })
      if parent:get_field("migrated_prof") ~= PARENT_PROFILE then
        parent:try_update_metadata({ profile = PARENT_PROFILE, label = item.name })
        parent:set_field("migrated_prof", PARENT_PROFILE, { persist = true })
        clear_ev_fields(parent)
      end
      if parent:get_field("labeled_name") ~= item.name then
        parent:try_update_metadata({ label = item.name })
        parent:set_field("labeled_name", item.name, { persist = true })
      end
      apply_item_state(parent, item)
    else
      local child = find_child(driver, item.id)
      if not child then
        local dni = "vesync-" .. tostring(item.id)
        log.info(string.format("Creating secondary Levoit humidifier: %s (%s)", item.name, dni))
        driver:try_create_device({
          type = "LAN",
          device_network_id = dni,
          label = item.name,
          profile = CHILD_PROFILE,
          manufacturer = "Levoit",
          model = item.model or "Levoit",
          parent_device_id = parent.id,
          vendor_provided_label = item.name,
        })
      else
        apply_item_state(child, item)
      end
    end
  end
end

local function start_sync_loop(driver, parent)
  if sync_loop_started then return end
  sync_loop_started = true

  cosock.spawn(function()
    while sync_loop_started do
      sync_devices(driver, parent)
      local interval = (parent.preferences and tonumber(parent.preferences.pollInterval)) or 15
      socket.sleep(math.max(5, interval))
    end
  end, "vesync_sync_loop")
end

local function get_vesync_id(device)
  if device.device_network_id == PARENT_DNI then
    return device:get_field("vesync_id")
  end
  return device.device_network_id:match("^vesync%-(.+)$")
end

local function dispatch_command(driver, device, command_name, value)
  local vesync_id = get_vesync_id(device)
  if not vesync_id then return end
  local parent = get_parent(driver)
  if not parent then return end

  cosock.spawn(function()
    local base_url = get_bridge_url(parent)
    if base_url then
      http_post_json(base_url .. "/api/command", {
        device_id = vesync_id,
        command = command_name,
        value = value,
      })
    end
  end, "vesync_cmd")
end

local function handle_on(driver, device)
  set_cmd_hold(device, "switch")
  emit_delta(device, "switch", capabilities.switch.switch.on())
  dispatch_command(driver, device, "on", nil)
end

local function handle_off(driver, device)
  set_cmd_hold(device, "switch")
  emit_delta(device, "switch", capabilities.switch.switch.off())
  dispatch_command(driver, device, "off", nil)
end

local function handle_set_mist(driver, device, cmd)
  local lvl = math.max(1, math.min(9, math.floor(tonumber(cmd.args.level) or 1)))
  set_cmd_hold(device, "mist")
  set_cmd_hold(device, "mode")
  emit_delta(device, "mist", mist_cap.level({ value = lvl }))
  emit_delta(device, "mode", mode_cap.mode({ value = "manual" }))
  dispatch_command(driver, device, "setMistLevel", lvl)
end

local function handle_set_target_hum(driver, device, cmd)
  local hum = math.max(30, math.min(80, math.floor(tonumber(cmd.args.humidity) or 50)))
  set_cmd_hold(device, "target_hum")
  emit_delta(device, "target_hum", target_hum_cap.humidity({ value = hum, unit = "%" }))
  dispatch_command(driver, device, "setTargetHumidity", hum)
end

local function handle_set_mode(driver, device, cmd)
  local mode = tostring(cmd.args.mode or "manual"):lower()
  set_cmd_hold(device, "mode")
  emit_delta(device, "mode", mode_cap.mode({ value = mode }))
  dispatch_command(driver, device, "setMode", mode)
end

local function handle_refresh(driver, device)
  clear_ev_fields(device)
  local parent = get_parent(driver)
  if parent then
    cosock.spawn(function()
      sync_devices(driver, parent)
    end, "vesync_refresh")
  end
end

local function discovery_handler(driver, _, should_continue)
  discover_bridge_udp()
  if not get_parent(driver) then
    driver:try_create_device({
      type = "LAN",
      device_network_id = PARENT_DNI,
      label = "Levoit Humidifier",
      profile = PARENT_PROFILE,
      manufacturer = "Wajo357",
      model = "VeSync LAN Bridge",
      vendor_provided_label = "Levoit Humidifier",
    })
  end
end

local function device_init(driver, device)
  if device.device_network_id == PARENT_DNI then
    device:try_update_metadata({ profile = PARENT_PROFILE })
    if discovered_ip then
      device:set_field("discovered_ip", discovered_ip, { persist = true })
    end
    clear_ev_fields(device)
    device:online()
    start_sync_loop(driver, device)
  else
    device:try_update_metadata({ profile = CHILD_PROFILE })
    clear_ev_fields(device)
    device:online()
  end
end

local function info_changed(driver, device, event, args)
  if device.device_network_id == PARENT_DNI then
    cosock.spawn(function()
      sync_devices(driver, device)
    end, "vesync_prefs_sync")
  end
end

local vesync_driver = Driver("vesync-driver", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    infoChanged = info_changed,
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = handle_on,
      [capabilities.switch.commands.off.NAME] = handle_off,
    },
    [mist_cap.ID] = {
      [mist_cap.commands.setLevel.NAME] = handle_set_mist,
    },
    [target_hum_cap.ID] = {
      [target_hum_cap.commands.setHumidity.NAME] = handle_set_target_hum,
    },
    [mode_cap.ID] = {
      [mode_cap.commands.setMode.NAME] = handle_set_mode,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = handle_refresh,
    },
  },
})

vesync_driver:run()
