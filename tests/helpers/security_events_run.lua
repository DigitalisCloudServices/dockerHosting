-- Runs the real security-event Lua filter outside Fluent Bit.
--   luajit security_events_run.lua <filter.lua> < lines
-- Each line is "journal|identifier|_EXE|_UID|message", "fail2ban|line", "audit|line",
-- "heartbeat|", or "later|<seconds>" to move the clock on. An empty _EXE means the field is
-- missing. Prints one line per event: "DROPPED", or "<code> <timestamp>" and the sorted fields.
local clock = 1000000
local real_time = os.time
os.time = function(t) return t and real_time(t) or clock end
dofile(arg[1])

for line in io.lines() do
    local tag, rest = line:match("^(%w+)|(.*)$")
    if tag == "later" then
        clock = clock + tonumber(rest)
    else
        local record = { log = rest }
        if tag == "journal" then
            local ident, exe, uid, message = rest:match("^([^|]*)|([^|]*)|([^|]*)|(.*)$")
            record = { SYSLOG_IDENTIFIER = ident, _EXE = exe ~= "" and exe or nil, _UID = uid, MESSAGE = message }
        end
        local code, ts, out = security_event("security." .. tag, 5, record)
        if code == -1 then
            print("DROPPED")
        else
            local fields = {}
            for k, v in pairs(out) do fields[#fields + 1] = k .. "=" .. tostring(v) end
            table.sort(fields)
            print(code .. " " .. ts .. " " .. table.concat(fields, " "))
        end
    end
end
