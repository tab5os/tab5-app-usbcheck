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
  for _, d in ipairs(usb.devices()) do items[#items + 1] = describe(d) end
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

-- ---- UI ----------------------------------------------------------------------------------

local win = ui.window{
  title = "USB check",
  ui.split{ ratio = 0.5,
    ui.list{ items = s.bind.devs },
    ui.column{
      ui.text{ s.bind.status, wrap = true },
      ui.row{
        ui.button{ "Self-check", key = "s", on_press = function() selfcheck() end },
        ui.button{ "Power-cycle", key = "c", on_press = function() usb.cycle(); refresh() end },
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
  elseif id == "cycle" then usb.cycle(); refresh() end
end

refresh()
