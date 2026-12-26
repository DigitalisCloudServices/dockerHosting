-- Security-event filter for Fluent Bit (security-events.fluent-bit.conf).
-- Managed by dockerHosting - do not edit by hand.
--
-- Builds a new record from the few fields each event needs and drops every line it does not
-- recognise. A source line is never copied: no command arguments, and no name typed for an
-- account that does not exist (people type passwords there).
--
-- Each event name has its own budget, so a flood of failed logins cannot hide a successful one.
-- What a budget drops is counted and reported by the next heartbeat.

local BUDGET = 100 -- events of one name per window
local WINDOW = 300 -- seconds; the heartbeat interval in the .conf

local window_start, used, dropped = 0, {}, 0

-- Written by setup-audit.sh's rules. privilege_escalation is handled apart: see audit().
local AUDIT_KEYS = {
    identity = true, sshd_config = true, pam_config = true, user_management = true,
    group_management = true, kernel_modules = true, bootloader = true, systemd = true,
}
local AUDIT_TYPES = {
    ADD_USER = true, DEL_USER = true, ADD_GROUP = true, DEL_GROUP = true, USER_MGMT = true,
    USER_CHAUTHTOK = true, CONFIG_CHANGE = true, DAEMON_END = true, DAEMON_ABORT = true,
}
-- These carry privilege_escalation too, once per login and per sudo, which are events of their own.
local ROUTINE_SYSCALLS = {
    setuid = true, setgid = true, setreuid = true, setregid = true, execve = true,
}

-- An account name, or nil when the text does not look like one.
local function account(name)
    return name and #name <= 64 and name:match("^[%w._@$-]+$") or nil
end

local function address(text)
    return text and #text <= 45 and text:match("^[%x.:]+$") or nil
end

local function ssh(msg)
    local method, user, ip = msg:match("^Accepted (%S+) for (%S+) from (%S+) port %d+")
    if method then
        return {
            ["event.name"] = "ssh.login", ["event.outcome"] = "success", ["auth.method"] = method,
            ["user.name"] = account(user), ["client.address"] = address(ip),
            ["ssh.key_fingerprint"] = msg:match(" (SHA256:[%w+/=]+)"),
        }
    end
    -- LogLevel VERBOSE only. It tells a shell from a key's forced command, which can be routine.
    local kind
    kind, user, ip = msg:match("^Starting session: (%S+).* for (%S+) from (%S+) port %d+")
    if kind then
        return {
            ["event.name"] = "ssh.session", ["session.type"] = kind:match("^[%a-]+$"),
            ["user.name"] = account(user), ["client.address"] = address(ip),
        }
    end
    -- One event per attempt on an unknown account: its other lines are not matched below.
    ip = msg:match("^Invalid user .* from (%S+) port %d+$")
    if ip then
        return {
            ["event.name"] = "ssh.login_failed", ["event.outcome"] = "failure",
            ["event.reason"] = "unknown_account", ["client.address"] = address(ip),
        }
    end
    method, user, ip = msg:match("^Failed (%S+) for (%S+) from (%S+) port %d+")
    if method then
        return {
            ["event.name"] = "ssh.login_failed", ["event.outcome"] = "failure",
            ["event.reason"] = "rejected", ["auth.method"] = method,
            ["user.name"] = account(user), ["client.address"] = address(ip),
        }
    end
    -- Anchored: a name typed at the login prompt can hold any of these phrases.
    user, ip = msg:gsub("^Connection %l+ by ", ""):gsub("^Disconnected from ", "")
        :match("^authenticating user (%S+) (%S+) port %d+")
    if user then
        return {
            ["event.name"] = "ssh.login_failed", ["event.outcome"] = "failure",
            ["event.reason"] = "left_before_login",
            ["user.name"] = account(user), ["client.address"] = address(ip),
        }
    end
end

local function sudo(msg)
    local user, rest = msg:match("^%s*(%S+) : (.*)$")
    local command = rest and rest:match("COMMAND=(%S+)")
    if not command then return nil end
    -- A refusal puts its reason before the KEY=value fields.
    local ok = rest:match("^%u+=") ~= nil
    return {
        ["event.name"] = "sudo.command", ["event.outcome"] = ok and "success" or "failure",
        ["user.name"] = account(user), ["user.target.name"] = account(rest:match("USER=(%S+)")),
        ["process.executable.path"] = command:sub(1, 200),
    }
end

-- _EXE comes from journald, not from the sender, so `logger -t sshd` cannot forge a login.
-- It is missing when the process ended before journald looked; only root's lines pass then.
local function journal(record)
    local msg, exe = record.MESSAGE, record._EXE
    if type(msg) ~= "string" or (exe == nil and record._UID ~= "0") then return nil end
    if record.SYSLOG_IDENTIFIER == "sudo" then
        return (exe == nil or exe:match("/sudo$")) and sudo(msg) or nil
    end
    return (exe == nil or exe:match("/sshd$") or exe:match("/sshd%-%a+$")) and ssh(msg) or nil
end

-- fail2ban writes the host's local time; the container mounts the host's /etc/localtime.
local function fail2ban(line)
    local y, mo, d, h, mi, s, jail, ip = line:match(
        "^(%d+)-(%d+)-(%d+) (%d+):(%d+):(%d+),%d+ .* NOTICE%s+%[([%w_.-]+)%] Ban (%S+)$")
    if not ip then return nil end
    return {
        ["event.name"] = "fail2ban.ban", ["fail2ban.jail"] = jail, ["client.address"] = address(ip),
    }, os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s })
end

local function audit(line)
    local kind, time, serial = line:gsub("^node=%S+ ", ""):match(
        "^type=([%u_]+) msg=audit%((%d+)%.%d+:(%d+)%)")
    if not kind then return nil end
    local name
    if AUDIT_TYPES[kind] then
        name = kind:lower()
    elseif kind == "SYSCALL" then
        local key, syscall = line:match(' key="([%w_]+)"'), line:match("%sSYSCALL=(%w+)")
            or line:match("\29SYSCALL=(%w+)")
        if AUDIT_KEYS[key] then
            name = key
        elseif key == "privilege_escalation" and syscall and not ROUTINE_SYSCALLS[syscall] then
            name = "sudoers"
        end
    end
    if not name then return nil end
    local result = line:match(" success=(%a+)") or line:match("[ ']res=(%w+)")
    return {
        ["event.name"] = "audit." .. name,
        ["event.outcome"] = (result == "yes" or result == "success" or result == "1") and "success" or "failure",
        -- The rest stays on the host: ausearch -a <id>.
        ["audit.id"] = serial,
        ["user.name"] = account(line:match('AUID="([^"]*)"')),
        ["user.target.name"] = account(line:match(' acct="([^"]*)"')),
        ["process.executable.path"] = line:match(' exe="([^"]*)"'),
    }, tonumber(time)
end

local function within_budget(name)
    local now = os.time()
    if now - window_start >= WINDOW then window_start, used = now, {} end
    used[name] = (used[name] or 0) + 1
    if used[name] <= BUDGET then return true end
    dropped = dropped + 1
    return false
end

local function build(tag, record)
    local event, time
    if tag == "security.heartbeat" then
        event, dropped = { ["event.name"] = "security_events.heartbeat", ["events.dropped"] = dropped }, 0
    elseif tag == "security.journal" then
        event = journal(record)
    elseif tag == "security.fail2ban" then
        event, time = fail2ban(record.log)
    elseif tag == "security.audit" then
        event, time = audit(record.log)
    end
    if not event or not within_budget(event["event.name"]) then return nil end
    event.message = event["event.name"]
    event["host.name"] = os.getenv("HOST_NAME")
    return event, time
end

function security_event(tag, timestamp, record)
    -- On a Lua error Fluent Bit would pass the source lines on untouched, so catch it and drop.
    local ok, event, time = pcall(build, tag, record)
    if not ok or not event then return -1, 0, 0 end
    if time then return 1, time, event end
    return 2, 0, event
end
