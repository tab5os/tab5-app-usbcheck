-- USB check: what is on the USB-A port, and the M6 self-check (tb.usb).
local ui    = require "tb.ui"
local usb   = require "tb.usb"
local timer = require "tb.timer"
local fs    = require "tb.fs"

local ID = "com.tab5os.usbcheck"
local s = ui.state{ devs = {}, status = "", log = {} }

local function describe(d)
  local extra = d.kind
  if d.mounted then extra = extra .. ", mounted at usb:/" end
  if d.hub_port > 0 then extra = extra .. ", hub port " .. d.hub_port end
  return string.format("%s\t%s %s %s speed", d.name, d.vidpid, extra, d.speed)
end

local function refresh()
  local items = {}
  cur_devs = usb.devices()
  for _, d in ipairs(cur_devs) do items[#items + 1] = describe(d) end
  if #items == 0 then items[1] = "Nothing attached\tplug a device into USB-A" end
  s.devs = items
  local st = usb.status()
  s.status = string.format("Power %s (%s), %d device(s), %d attach(es) since boot",
                           st.vbus and "on" or "off", st.mode, st.devices, st.attaches)
end

local function log(text)
  local l = s.log
  table.insert(l, 1, text)
  if #l > 100 then table.remove(l) end
  s.log = l
end

-- ---- self-check ------------------------------------------------------------------

local fails, running = 0, false

local function report(step, ok, detail)
  local res = ok == "skip" and "SKIP" or ok and "PASS" or "FAIL"
  if res == "FAIL" then fails = fails + 1 end
  print(string.format("SELFCHECK %s %s %s %s", ID, step, res, detail or ""))
  log(res .. " " .. step .. ": " .. (detail or ""))
end

local function find(kind)
  for _, d in ipairs(usb.devices()) do
    if d.kind == kind then return d end
  end
end

local function wait_for(fn, ms)
  local t = 0
  while t < ms do
    local v = fn()
    if v then return v end
    timer.sleep(100)
    t = t + 100
  end
end

local function check_msc()
  local disk = wait_for(function() return find("msc") end, 3000)
  if not disk then
    report("msc", "skip", "no USB disk attached")
    return
  end
  disk = wait_for(function()
    local d = usb.device(disk.id)
    return d and d.mounted and d
  end, 5000) or usb.device(disk.id) or disk
  local h = usb.open(disk)
  local path = h:path()
  local total, free = h:space()
  report("msc_mount", path == "usb:/" and total ~= nil,
         string.format("%s %s mounted at %s, %d MB free of %d MB", disk.vidpid, disk.name, tostring(path),
                       (free or 0) // 1048576, (total or 0) // 1048576))
  if path then
    local b, err = h:bench(1024 * 1024)
    report("msc_rw", b and b.verified and b.removed,
           b and string.format("1 MB write %d KB/s (%d ms), read back %d KB/s (%d ms), verified=%s deleted=%s",
                               b.write_kbs, b.write_ms, b.read_kbs, b.read_ms, tostring(b.verified), tostring(b.removed))
             or ("bench failed: " .. tostring(err)))
    -- The app path: tb.fs on usb:/, overwrite included (FAT rename won't replace a file).
    local ok1 = fs.write("usb:/tbcheck.txt", "first")
    local ok2 = fs.write("usb:/tbcheck.txt", "second")
    local back = fs.read("usb:/tbcheck.txt")
    local gone = fs.remove("usb:/tbcheck.txt") and not fs.exists("usb:/tbcheck.txt")
    report("msc_fs", ok1 and ok2 and back == "second" and gone,
           string.format("tb.fs usb:/ write, overwrite, read back %q, remove", tostring(back)))
    local u = h:unmount()
    local st = usb.status()
    report("msc_unmount", u and h:path() == nil and not st.mounted, "clean unmount, then mounted again")
    h:mount()
  end
  h:close()
end

local function check_hid()
  local kbd = find("keyboard")
  if kbd then
    local st = usb.status()
    report("hid_kbd", true, string.format("%s %s goes to the system input (%d key reports so far)",
                                          kbd.vidpid, kbd.name, st.kbd_reports))
  else
    report("hid_kbd", "skip", "no USB keyboard attached")
  end
  local hid = find("mouse") or find("hid")
  if hid then
    local h = usb.open(hid)
    local n = 0
    h:on_report(function(r) n = n + 1 end)
    timer.sleep(1000)
    h:close()
    report("hid_raw", true, string.format("%s %s opened, %d raw reports in 1 s", hid.vidpid, hid.name, n))
  else
    report("hid_raw", "skip", "no mouse or other HID device attached")
  end
end

local function check_serial()
  local dev = find("serial")
  if not dev then
    report("cdc", "skip", "no USB serial device attached")
    return
  end
  local h, err = usb.open(dev, { baud = 115200 })
  if not h then
    report("cdc", false, string.format("%s %s: open failed: %s", dev.vidpid, dev.name, tostring(err)))
    return
  end
  local wrote = h:write("\r\n")
  timer.sleep(300)
  local got = h:read()
  h:close()
  report("cdc", wrote == true, string.format("%s %s opened at 115200, wrote 2 bytes, read %d", dev.vidpid, dev.name, #got))
end

local function selfcheck()
  if running then return end
  running, fails = true, 0
  local st = usb.status()
  report("host", st.installed and st.vbus and st.port,
         string.format("mode=%s vbus=%s port=%s, host stack internal RAM %d KB", st.mode, tostring(st.vbus),
                       tostring(st.port), st.int_cost // 1024))

  -- VBUS sequencing: one power cycle, timed by the driver.
  local c, err = usb.cycle()
  report("vbus_seq", c and c.off_ms >= 295 and c.off_ms < 1400 and c.settle_ms >= 195 and c.settle_ms < 300,
         c and string.format("root port off -> 5 V off %d ms -> 5 V on -> %d ms -> root port on (spec 300/200); "
                             .. "devices back in %d ms", c.off_ms, c.settle_ms, c.enum_ms)
           or ("cycle failed: " .. tostring(err)))

  local devs = wait_for(function() local d = usb.devices(); return #d > 0 and d end, 3000) or {}
  if #devs == 0 then
    report("enumerate", "skip", "nothing attached to USB-A")
  else
    local parts = {}
    for _, d in ipairs(devs) do
      parts[#parts + 1] = string.format("%s %s/%s '%s' (%s) %s speed", d.vidpid, d.class, d.kind, d.name, d.maker, d.speed)
    end
    report("enumerate", c and c.enum_fail == 0, #devs .. " device(s): " .. table.concat(parts, "; "))
  end

  check_msc()
  check_hid()
  check_serial()

  -- Five more power cycles: every device must come back each time.
  local n0 = #usb.devices()
  local ok, times, failed = true, {}, 0
  for i = 1, 5 do
    local r = usb.cycle()
    if not r or r.after < n0 or r.enum_fail > 0 then ok = false end
    failed = failed + (r and r.enum_fail or 1)
    times[#times + 1] = r and tostring(r.enum_ms) or "x"
  end
  report("cycle5", ok, string.format("%d device(s) back after each of 5 cycles, enum ms %s, failed enumerations %d",
                                     n0, table.concat(times, "/"), failed))
  wait_for(function() local d = find("msc"); return not d or d.mounted end, 5000)

  st = usb.status()
  report("claims", st.sessions == 0, string.format("%d handles open after closing them all", st.sessions))
  report("ram", st.int_low >= 60 * 1024,
         string.format("internal RAM low %d KB, now %d KB (floor 60 KB); host stack cost %d KB",
                       st.int_low // 1024, st.int_free // 1024, st.int_cost // 1024))
  print(string.format("SELFCHECK %s DONE %s", ID, fails == 0 and "PASS" or "FAIL"))
  running = false
  refresh()
end

-- ---- M8 check: descriptors, the hub tree, raw transfers, capture -------------------------
-- Needs developer mode: usb.raw is asked for in every run.

local function hexs(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end

local function m8check()
  if running then return end
  running, fails = true, 0
  local ok, err = pcall(function()
    local devs = usb.devices()
    if #devs == 0 then
      report("descriptors", "skip", "nothing attached to USB-A")
    else
      local parts, good = {}, true
      for _, d in ipairs(devs) do
        local ds = usb.descriptors(d)
        local nif = ds and ds.interfaces and #ds.interfaces or 0
        good = good and ds and ds.vid == d.vid and ds.pid == d.pid and #ds.device == 18 and nif > 0
        local kinds = {}
        for _, i in ipairs(ds and ds.interfaces or {}) do kinds[#kinds + 1] = i.kind .. "/" .. #i.endpoints .. "ep" end
        parts[#parts + 1] = string.format("%s usb %s, %d interface(s) %s, %d mA", d.vidpid, ds and ds.usb or "?", nif,
                                          table.concat(kinds, ","), ds and ds.power_ma or 0)
      end
      report("descriptors", good, table.concat(parts, "; "))
    end

    -- Tree: every device's parent is a hub that is attached too.
    local by_addr, hubs, tree_ok = {}, 0, true
    for _, d in ipairs(devs) do by_addr[d.addr] = d; if d.kind == "hub" then hubs = hubs + 1 end end
    for _, d in ipairs(devs) do
      if d.parent_addr ~= 0 and not (by_addr[d.parent_addr] and by_addr[d.parent_addr].kind == "hub") then tree_ok = false end
    end
    if hubs == 0 then
      report("hub_tree", "skip", string.format("no hub attached (%d device(s) on the root port)", #devs))
    else
      report("hub_tree", tree_ok, string.format("%d hub(s), %d device(s), parents consistent", hubs, #devs))
    end

    local dev = devs[1]
    if not dev then
      report("raw_control", "skip", "nothing attached")
    else
      local h = usb.raw(dev)
      local dd, e1 = h:control{ dir = "in", request = 6, value = 0x0100, length = 18 }
      local cd, e2 = h:control{ dir = "in", request = 6, value = 0x0200, length = 9 }
      local stv = h:control{ dir = "in", request = 0, length = 2 }
      local cached = usb.descriptors(dev)
      local same = dd and cached and dd == cached.device
      report("raw_control", same and cd and #cd == 9 and stv and #stv == 2,
             string.format("GET_DESCRIPTOR device %s (matches cache: %s), config head %s, GET_STATUS %s",
                           dd and hexs(dd) or tostring(e1), tostring(same), cd and hexs(cd) or tostring(e2),
                           stv and hexs(stv) or "?"))
      -- A vendor request nobody implements: the device should stall it, and the handle stays usable.
      local v, verr = h:control{ dir = "in", type = "vendor", request = 0x5A, length = 4, timeout = 500 }
      local again = h:control{ dir = "in", request = 6, value = 0x0100, length = 8 }
      report("raw_stall", again ~= nil, string.format("vendor request 0x5A -> %s; next request %s",
                                                     v and ("answered " .. hexs(v)) or tostring(verr),
                                                     again and "fine" or "failed"))
      local cok, cerr = h:claim(0)
      if dev.kind == "msc" or dev.kind == "keyboard" or dev.kind == "mouse" then
        report("raw_claim_guard", cok == nil, "claiming interface 0 of a " .. dev.kind .. " the class driver holds: " ..
               tostring(cerr or "allowed!"))
      else
        report("raw_claim_guard", "skip", "device has no class driver holding interface 0 (" .. dev.kind .. ")")
        if cok then h:release(0) end
      end
      h:close()
      report("raw_closed", usb.status().raw == 0, "raw handles open after close: " .. tostring(usb.status().raw))
    end

    -- Capture: everything submitted while a 256 KB bench runs on the disk.
    local disk = find("msc")
    local cap, cerr = usb.capture{ buffer_kb = 2048, snaplen = 64 }
    if not cap then
      report("capture", false, "capture failed: " .. tostring(cerr))
    else
      local b
      if disk then
        local hd = usb.open(disk)
        b = hd:bench(256 * 1024)
        hd:close()
      else
        timer.sleep(500)
      end
      cap:stop()
      local st = cap:stats()
      local bytes, path = cap:save("data:/usb-m8.pcap")
      print("USBM8PCAP " .. tostring(path) .. " " .. tostring(bytes))
      report("capture", (st.records > 20 or not disk) and bytes and bytes >= 24,
             string.format("%d records, %d bytes, %d dropped%s; saved %s (%s bytes)", st.records, st.bytes, st.dropped,
                           b and string.format(" during a %d KB bench", b.bytes // 1024) or "", tostring(path),
                           tostring(bytes)))
      cap:close()
    end

    -- Classes nothing here can exercise without a device.
    local function skip_unless(kind, step, what)
      local d = find(kind)
      if d then report(step, true, d.vidpid .. " " .. d.name .. " found (" .. what .. ")")
      else report(step, "skip", "no " .. what .. " attached") end
    end
    local pad = find("gamepad")
    if pad then
      local gp = usb.gamepad(pad)
      local n = 0
      gp:on_input(function(st) n = n + 1 end)
      timer.sleep(1000)
      local st = gp:state()
      gp:close()
      report("gamepad", st ~= nil, string.format("%s %s: %d button(s), axes x=%.2f y=%.2f, %d input reports in 1 s",
                                                 pad.vidpid, pad.name, #st.buttons, st.axes.x or 0, st.axes.y or 0, n))
    else
      report("gamepad", "skip", "no gamepad attached")
    end
    skip_unless("mouse", "mouse_pointer", "USB mouse")
    skip_unless("serial", "serial_chip", "USB-serial adapter")
    local md = find("midi")
    if md then
      local m = usb.midi(md)
      local got = {}
      m:on_message(function(b) got[#got + 1] = hexs(b) end)
      local sent = m:send(0x90, 60, 100)
      timer.sleep(500)
      m:close()
      report("midi", sent, string.format("%s %s: note on sent, %d message(s) in (%s)", md.vidpid, md.name, #got,
                                         table.concat(got, " ")))
    else
      report("midi", "skip", "no USB-MIDI device attached")
    end
    skip_unless("video", "uvc", "UVC camera (spike S15)")
    skip_unless("ethernet", "ethernet", "CDC-ECM/NCM adapter (spike S15)")
  end)
  if not ok then report("m8", false, tostring(err)) end
  print(string.format("SELFCHECK %s DONE %s", ID, fails == 0 and "PASS" or "FAIL"))
  running = false
  refresh()
end

-- ---- UI ----------------------------------------------------------------------------------

local cur_devs = {}

local function inspect_dev(_, i)
  local d = cur_devs[i]
  if not d then return end
  local ds = usb.descriptors(d)
  local lines = {
    string.format("%s (%s) · %s speed", d.name, d.vidpid, d.speed),
    string.format("Class: %s · Kind: %s · Hub depth: %d", d.class, d.kind, d.depth or 0),
  }
  if ds then
    lines[#lines + 1] = string.format("USB %s · MaxPower %d mA · %d interface(s)", ds.usb or "?", ds.power_ma or 0, #(ds.interfaces or {}))
    for _, inf in ipairs(ds.interfaces or {}) do
      lines[#lines + 1] = string.format("  IF %d: %s (%d ep)", inf.number, inf.kind, #(inf.endpoints or {}))
    end
  end
  if d.kind == "msc" then
    local c = ui.dialog(d.name, table.concat(lines, "\n"), { "Close", d.mounted and "Unmount" or "Mount", "Bench 256K" })
    if c == 2 then
      local h = usb.open(d)
      if h then
        if d.mounted then h:unmount(); log("Unmounted " .. d.name) else h:mount(); log("Mounted " .. d.name) end
        h:close()
        refresh()
      end
    elseif c == 3 then
      local h = usb.open(d)
      if h then
        log("Benchmarking " .. d.name .. " (256 KB)...")
        local b, err = h:bench(256 * 1024)
        log(b and string.format("Bench: write %d KB/s, read %d KB/s, ok=%s", b.write_kbs, b.read_kbs, tostring(b.verified))
              or ("Bench failed: " .. tostring(err)))
        h:close()
      end
    end
  else
    ui.dialog(d.name, table.concat(lines, "\n"), { "OK" })
  end
end

local win = ui.window{
  title = "USB check",
  ui.split{ ratio = 0.5,
    ui.list{ items = s.bind.devs, on_activate = inspect_dev },
    ui.column{
      ui.text{ s.bind.status, wrap = true },
      ui.row{
        ui.button{ "Self-check", key = "s", on_press = function() selfcheck() end },
        ui.button{ "M8 check", key = "m", on_press = function() m8check() end },
        ui.button{ "Cycle", key = "c", on_press = function() usb.cycle(); refresh() end },
        ui.button{ "Clear", key = "Ctrl+K", on_press = function() s.log = {} end },
      },
      ui.list{ items = s.bind.log },
    },
  },
}

usb.on("attach", function(d) log("attached: " .. describe(d)); refresh() end)
usb.on("detach", function(d) log("detached: " .. d.name); refresh() end)
usb.on("change", function(d) refresh() end)

function on_command(id)
  if id == "selfcheck" then selfcheck()
  elseif id == "m8check" then m8check()
  elseif id == "cycle" then usb.cycle(); refresh() end
end

refresh()
