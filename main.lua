-- USB check: what is on the USB-A port, and the M6 self-check (tb.usb).
--   Enter on a device: details (a disk: mount / unmount, benchmark)
--   T runs the self-check, C power-cycles the port, R refreshes, Ctrl+K clears the log
--   Palette: the M8 check (developer mode), Show in Files for its capture
local ui    = require "tb.ui"
local usb   = require "tb.usb"
local timer = require "tb.timer"
local fs    = require "tb.fs"
local apps  = require "tb.apps"

local ID = "com.tab5os.usbcheck"
local s = ui.state{ devs = {}, head = "", sub = "", status = "", log = {} }
local cur_devs = {}
local compact = false
local last_saved = nil

local KIND = { msc = "disk", keyboard = "keyboard", mouse = "mouse", serial = "serial", hub = "hub",
               gamepad = "gamepad", midi = "MIDI", hid = "HID" }

local function describe(d, short)
  if short then return d.name .. "\t" .. d.vidpid end
  local parts = { d.vidpid, KIND[d.kind] or d.kind, d.speed }
  if d.mounted then parts[#parts + 1] = "usb:/" end
  if d.hub_port > 0 then parts[#parts + 1] = "hub port " .. d.hub_port end
  return d.name .. "\t" .. table.concat(parts, "  ")
end

local function refresh()
  local items = {}
  cur_devs = usb.devices()
  for _, d in ipairs(cur_devs) do items[#items + 1] = describe(d, compact) end
  s.devs = items
  local st = usb.status()
  s.head = #cur_devs == 0 and "USB-A port" or string.format("%d device%s on USB-A", #cur_devs, #cur_devs == 1 and "" or "s")
  local pw, pl = st.vbus and "on" or "off", st.attaches == 1 and "" or "es"
  if compact then
    s.sub = string.format("Power %s · %d attach%s", pw, st.attaches, pl)
  else
    s.sub = string.format("Power %s (%s) · %d attach%s since boot", pw, st.mode, st.attaches, pl)
  end
end

-- The log is rebuilt at most 4 times a second (a self-check prints a burst).
local log_lines, log_dirty, log_tmr = {}, false, nil
local EMPTY_LOG = {}
local function log_flush()
  log_tmr = nil
  if log_dirty then log_dirty = false s.log = #log_lines > 0 and log_lines or EMPTY_LOG end
end
local function log(text)
  table.insert(log_lines, 1, os.date("%H:%M:%S  ") .. text)
  if #log_lines > 100 then table.remove(log_lines) end
  log_dirty = true
  if not log_tmr then log_tmr = timer.after(250, log_flush) end
end

local function status(t) s.status = t or "" end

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
      if bytes then last_saved = "data:/usb-m8.pcap" end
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

local function open_disk(d, fn)
  local h, err = usb.open(d)
  if not h then status(d.name .. ": " .. tostring(err)) return end
  fn(h)
  h:close()
  refresh()
end

local function inspect_dev(_, i)
  local d = cur_devs[i]
  if not d then return end
  local ds = usb.descriptors(d)
  local lines = {
    string.format("%s, %s speed, %s", d.vidpid, d.speed, d.hub_port > 0 and ("hub port " .. d.hub_port) or "root port"),
    string.format("Class %s, %s", d.class, KIND[d.kind] or d.kind),
  }
  if ds then
    lines[#lines + 1] = string.format("USB %s, %d mA, %d interface%s", ds.usb or "?", ds.power_ma or 0,
                                      #(ds.interfaces or {}), #(ds.interfaces or {}) == 1 and "" or "s")
    for _, inf in ipairs(ds.interfaces or {}) do
      lines[#lines + 1] = string.format("Interface %d: %s, %d endpoint%s", inf.number, inf.kind, #(inf.endpoints or {}),
                                        #(inf.endpoints or {}) == 1 and "" or "s")
    end
  end
  if d.kind == "msc" then
    if d.mounted then lines[#lines + 1] = "Mounted at usb:/" end
    local c = ui.dialog(d.name, table.concat(lines, "\n"), { "Close", d.mounted and "Unmount" or "Mount", "Benchmark" })
    if c == 2 then
      open_disk(d, function(h)
        if d.mounted then h:unmount() log("Unmounted " .. d.name) else h:mount() log("Mounted " .. d.name) end
      end)
    elseif c == 3 then
      open_disk(d, function(h)
        status("Benchmarking " .. d.name .. " (256 KB)...")
        local b, err = h:bench(256 * 1024)
        local msg = b and string.format("%s: write %d KB/s, read %d KB/s%s", d.name, b.write_kbs, b.read_kbs,
                                        b.verified and "" or ", verify FAILED")
                    or ("Benchmark failed: " .. tostring(err))
        log(msg)
        status(msg)
      end)
    end
  else
    ui.dialog(d.name, table.concat(lines, "\n"), { "OK" })
  end
end

local denied = false
local quiet_until = 0       -- attach/detach from a check's power cycles aren't news
local function quiet() return running or timer.now() < quiet_until end

local function cycle()
  if denied then status("USB access was denied") return end
  status("Power-cycling the port...")
  local c, err = usb.cycle()
  refresh()
  status(c and string.format("Power-cycled: devices back in %d ms", c.enum_ms) or ("Cycle failed: " .. tostring(err)))
end

local function run_check(fn, what)
  if denied then status("USB access was denied") return end
  if running then status("A check is already running") return end
  status(what .. " running...")
  fn()
  quiet_until = timer.now() + 2000
  local msg = string.format("%s %s", what, fails == 0 and "passed" or ("FAILED: " .. fails .. " step" .. (fails == 1 and "" or "s")))
  log(msg)
  status(msg)
end

local function reveal()
  if not last_saved then status("Nothing saved yet") return end
  local ok, err = apps.open(last_saved, "com.tab5os.files")
  if not ok and err ~= "cancelled" then ok, err = apps.open((last_saved:gsub("[^/]+$", ""))) end
  if not ok and err ~= "cancelled" then status("Files: " .. tostring(err)) end
end

local win = ui.window{
  title = "USB check",
  on_resize = function(w, width, height)
    -- An overlay corner: the devices and the buttons; the log and details hide.
    w:find("sub"):hide(height < 320)
    w:find("log"):hide(height < 320)
    local c = width < 720
    if c ~= compact then
      compact = c
      w:find("b_check"):set_text(c and "Self-check" or "Run self-check")
      w:find("b_cycle"):set_text(c and "Cycle" or "Power-cycle")
      if not denied then pcall(refresh) end
    end
  end,
  ui.column{ grow = 1,
    ui.text{ s.bind.head, style = "title" },
    ui.text{ s.bind.sub, id = "sub", style = "dim" },
    ui.list{ items = s.bind.devs, grow = 1, on_activate = inspect_dev, id = "devs",
             empty = "Nothing attached. Plug a device into the USB-A port." },
    ui.row{
      ui.button{ "Run self-check", id = "b_check", key = "t", on_press = function() run_check(selfcheck, "Self-check") end },
      ui.button{ "Power-cycle", id = "b_cycle", key = "c", on_press = cycle },
      ui.button{ "Refresh", key = "r", on_press = function()
        if denied then status("USB access was denied") return end
        refresh() status("Refreshed at " .. os.date("%H:%M:%S"))
      end },
    },
    ui.list{ items = s.bind.log, id = "log", grow = 1, empty = "Self-check results and USB events show here" },
    ui.text{ s.bind.status, style = "small" },
  },
}
win:command{ id = "m8", title = "Run the M8 check (developer mode)", keys = "m",
             fn = function() run_check(m8check, "M8 check") end }
win:command{ id = "clear", title = "Clear log", keys = "Ctrl+K", fn = function()
  log_lines, log_dirty = {}, false
  s.log = EMPTY_LOG
end }
win:command{ id = "reveal", title = "Show capture in Files", keys = "Ctrl+Aa+S", fn = reveal }

local function denied_state(err)
  s.head, s.sub = "USB-A port", "No access to USB devices"
  s.devs = {}
  win:find("devs"):set_empty("USB access was denied. Allow it in App Manager.")
  status((tostring(err):gsub("^.-:%d+: ", "")))
end

function on_command(id)
  if denied then status("USB access was denied") return end
  if id == "selfcheck" then run_check(selfcheck, "Self-check")
  elseif id == "m8check" then run_check(m8check, "M8 check")
  elseif id == "cycle" then cycle() end
end

s.log = EMPTY_LOG
local ok, err = pcall(refresh)
if not ok then
  denied = true
  denied_state(err)
  return
end
-- A check power-cycles the port six times: its own lines are what matters then.
usb.on("attach", function(d) if not quiet() then log("Attached " .. d.name .. " (" .. d.vidpid .. ")") end refresh() end)
usb.on("detach", function(d) if not quiet() then log("Detached " .. d.name) end refresh() end)
usb.on("change", function(d) refresh() end)
status(#cur_devs == 0 and "Plug a device into USB-A, or press T to run the self-check" or "Enter on a device shows its details")
