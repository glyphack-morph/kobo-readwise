--[[
TLS connections to the hub through LuaSec. The hub's certificate is
self-signed, so certificate checks are off and certificates are pinned by
their SHA-256 fingerprint instead: right after the handshake, before
anything is sent, the fingerprint must belong to a paired Mac.

Connector opens one connection without ever blocking: a TCP connect polled
with select, then a TLS handshake polled with dohandshake, then the
fingerprint check. open() does the same steps blocking, with a timeout, for
the short connections that may hold the screen (the background picture and
the settings test).

LuaSocket and LuaSec come in as a `net` table { socket, ssl }, so tests can
pass fakes.
]]

local Tls = {}

-- Settings for ssl.wrap. verify is none because the certificate is checked
-- by its fingerprint after the handshake.
Tls.PARAMS = {
    mode = "client",
    protocol = "any",
    verify = "none",
    options = { "all", "no_sslv2", "no_sslv3" },
}

-- Seconds a non blocking connection may take from the TCP connect to a
-- checked certificate. The hub wants the first line within 5 seconds of the
-- TCP connect.
Tls.TIMEOUT = 5

-- Loads LuaSec. Returns the module, or nil and the load error when this
-- KOReader build has none.
function Tls.load_ssl()
    local ok, mod = pcall(require, "ssl")
    if ok and type(mod) == "table" and type(mod.wrap) == "function" then
        return mod
    end
    return nil, ok and "ssl has no wrap function" or tostring(mod)
end

-- The failure text of a certificate that belongs to no paired Mac.
local NO_PIN = "the certificate belongs to no paired Mac"

-- Errors that leave a socket usable: no data or no room right now.
local SOFT_ERRORS = { timeout = true, wantread = true, wantwrite = true }

-- True when a LuaSocket or LuaSec error means the connection is gone.
function Tls.is_fatal(err)
    return err ~= nil and not SOFT_ERRORS[err]
end

-- The failure kind of a socket error: lost when the connection is gone,
-- else timeout.
function Tls.io_kind(err)
    return Tls.is_fatal(err) and "lost" or "timeout"
end

-- A fingerprint as 64 lowercase hex characters, or nil when the text is
-- not one. Colons and upper case are accepted.
function Tls.normalize_fingerprint(text)
    if type(text) ~= "string" then
        return nil
    end
    local fp = (text:lower():gsub("[^0-9a-f]", ""))
    if #fp ~= 64 then
        return nil
    end
    return fp
end

-- SHA-256 fingerprint of the certificate the peer sent: the digest of its
-- DER form as 64 lowercase hex characters. Returns nil and an error when
-- there is none.
function Tls.peer_fingerprint(conn)
    local cert, err = conn:getpeercertificate()
    if not cert then
        return nil, err or "no certificate"
    end
    local hex, derr = cert:digest("sha256")
    if not hex then
        return nil, derr or "no certificate digest"
    end
    local fp = Tls.normalize_fingerprint(hex)
    if not fp then
        return nil, "unexpected certificate digest " .. tostring(hex)
    end
    return fp
end

-- True when the host is written as an IPv4 or IPv6 address.
function Tls.is_ip(host)
    return host:match("^%d+%.%d+%.%d+%.%d+$") ~= nil or host:find(":", 1, true) ~= nil
end

-- Turns a host name into an IP address. Blocks while a name is looked up;
-- an IP address comes back at once. Returns nil and an error when the name
-- is unknown.
function Tls.resolve(socket, host)
    if type(host) ~= "string" or host == "" then
        return nil, "no address"
    end
    if Tls.is_ip(host) then
        return host
    end
    local dns = socket.dns
    if not (dns and dns.toip) then
        return nil, "no resolver"
    end
    local ip, err = dns.toip(host)
    if not ip then
        return nil, err or "host not found"
    end
    return ip
end

--[[
Link is one open TLS connection. It offers the LuaSocket calls the callers
use (send, receive, settimeout, close), keeps the plain TCP socket object
the TLS connection was made from, for closing, and `match`, the paired Mac
whose certificate answered.
]]
local Link = {}
Link.__index = Link
Tls.Link = Link

function Link.new(conn, tcp, match)
    return setmetatable({ conn = conn, tcp = tcp, match = match }, Link)
end

function Link:send(data, i, j)
    return self.conn:send(data, i, j)
end

function Link:receive(pattern, prefix)
    return self.conn:receive(pattern, prefix)
end

function Link:settimeout(t)
    return self.conn:settimeout(t)
end

-- Closes without waiting. LuaSec's close writes a close_notify on a
-- blocking socket, which hangs while the send buffer is full on a dead
-- link. Shutting the socket down first makes that write fail at once.
function Link:close()
    local conn, tcp = self.conn, self.tcp
    if not conn then
        return
    end
    self.conn = nil
    self.tcp = nil
    if tcp and tcp.setfd and tcp.getfd and tcp.shutdown and conn.getfd then
        local invalid = tcp:getfd()
        tcp:setfd(conn:getfd())
        pcall(tcp.shutdown, tcp, "both")
        tcp:setfd(invalid)
    end
    conn:close()
end

-- Wraps a connected TCP socket in TLS. Returns the LuaSec connection, or
-- nil and an error. After this the TLS connection owns the socket.
local function wrap(net, tcp)
    if tcp.setoption then
        -- Small writes leave at once instead of waiting to be merged.
        tcp:setoption("tcp-nodelay", true)
    end
    return net.ssl.wrap(tcp, Tls.PARAMS)
end

-- Reads until the link has no more data, at most rounds reads of size bytes
-- each, and passes every complete line to on_line, which returns true to
-- stop. LuaSec keeps decrypted bytes in its own buffer, so this never
-- relies on select to say data is waiting. Returns nil, or a failure kind
-- and its error: bad_line when reader refused a line, lost when the
-- connection broke.
function Tls.read_lines(link, reader, rounds, size, on_line)
    for __ = 1, rounds do
        local data, err, partial = link:receive(size)
        local chunk = data or partial
        if chunk and chunk ~= "" then
            local lines, lerr = reader:feed(chunk)
            if not lines then
                return "bad_line", lerr
            end
            for __, line in ipairs(lines) do
                if on_line(line) then
                    return nil
                end
            end
        end
        if Tls.is_fatal(err) then
            return "lost", err
        end
        if not data then
            return nil
        end
    end
    return nil
end

--[[
Outbox holds encoded lines waiting for a non blocking link, as a list of
chunks. pos is the next byte of the first chunk to write and bytes counts
what is left.
]]
local Outbox = {}
Outbox.__index = Outbox
Tls.Outbox = Outbox

function Outbox.new()
    return setmetatable({ chunks = {}, pos = 1, bytes = 0 }, Outbox)
end

function Outbox:push(chunk)
    if chunk == "" then
        return
    end
    self.chunks[#self.chunks + 1] = chunk
    self.bytes = self.bytes + #chunk
end

-- The number of chunks not yet fully written.
function Outbox:count()
    return #self.chunks
end

-- Writes as much as the link takes without waiting. Returns the error when
-- the connection broke, nil otherwise.
function Outbox:flush(link)
    while #self.chunks > 0 do
        local chunk = self.chunks[1]
        local last, err, partial = link:send(chunk, self.pos)
        local sent_to = last or partial
        if sent_to and sent_to >= self.pos then
            self.bytes = self.bytes - (sent_to - self.pos + 1)
            self.pos = sent_to + 1
        end
        if Tls.is_fatal(err) then
            return err
        end
        if self.pos <= #chunk then
            return nil
        end
        table.remove(self.chunks, 1)
        self.pos = 1
    end
    return nil
end

--[[
Connector opens one TLS connection without blocking. Call step(now) on
every pass of the main loop until it says open or failed.

stage: new, connect (TCP connect in flight), handshake, open or failed.
failure: { kind, error } once failed. kind is connect (no TCP connection),
tls (the handshake or certificate failed) or pin (the certificate belongs
to no paired Mac).
]]
local Connector = {}
Connector.__index = Connector
Tls.Connector = Connector

-- opts: net { socket, ssl }, ip, port, and either pins (any object whose
-- find(fingerprint) returns the paired Mac with that certificate, or nil)
-- or pairing = true (any certificate). The fingerprint seen is kept in
-- `fingerprint`, the paired Mac it belongs to in `match`.
function Connector.new(opts)
    return setmetatable({
        net = opts.net,
        ip = opts.ip,
        port = opts.port,
        pins = opts.pins,
        pairing = opts.pairing == true,
        stage = "new",
        started = 0,
        tcp = nil,
        conn = nil,
        fingerprint = nil,
        match = nil,
        failure = nil,
    }, Connector)
end

-- The paired Mac a certificate fingerprint belongs to, or nil.
local function find_pin(pins, fp)
    if not pins then
        return nil
    end
    return pins:find(fp)
end

-- Advances as far as possible without waiting and returns the stage.
function Connector:step(now)
    local stage = self.stage
    if stage == "new" then
        self:_start(now)
    elseif stage == "connect" then
        self:_poll_connect(now)
    elseif stage == "handshake" then
        self:_poll_handshake(now)
    end
    return self.stage
end

function Connector:_start(now)
    self.started = now
    local tcp = self.net.socket.tcp()
    self.tcp = tcp
    tcp:settimeout(0)
    local ok, err = tcp:connect(self.ip, self.port)
    if ok then
        self:_wrap(now)
        return
    end
    if err == "timeout" or (err and err:find("progress")) then
        self.stage = "connect"
        return
    end
    self:_fail("connect", err)
end

function Connector:_poll_connect(now)
    local __, writable = self.net.socket.select(nil, { self.tcp }, 0)
    if writable and (writable[self.tcp] or writable[1]) then
        if not self.tcp:getpeername() then
            self:_fail("connect", "connection refused")
            return
        end
        self:_wrap(now)
        return
    end
    self:_check_time(now, "connect", "connect timeout")
end

function Connector:_wrap(now)
    local conn, err = wrap(self.net, self.tcp)
    if not conn then
        self:_fail("tls", err)
        return
    end
    self.conn = conn
    conn:settimeout(0)
    self.stage = "handshake"
    self:_poll_handshake(now)
end

function Connector:_poll_handshake(now)
    local ok, err = self.conn:dohandshake()
    if ok then
        self:_check_certificate()
        return
    end
    if Tls.is_fatal(err) then
        self:_fail("tls", err)
        return
    end
    self:_check_time(now, "tls", "handshake timeout")
end

function Connector:_check_certificate()
    local fp, err = Tls.peer_fingerprint(self.conn)
    if not fp then
        self:_fail("tls", err)
        return
    end
    self.fingerprint = fp
    if self.pairing then
        self.stage = "open"
        return
    end
    self.match = find_pin(self.pins, fp)
    if not self.match then
        self:_fail("pin", NO_PIN)
        return
    end
    self.stage = "open"
end

function Connector:_check_time(now, kind, err)
    if now - self.started > Tls.TIMEOUT then
        self:_fail(kind, err)
    end
end

function Connector:_fail(kind, err)
    self:close()
    self.stage = "failed"
    self.failure = { kind = kind, error = tostring(err or kind) }
end

-- Closes whatever is open. Safe to call at any stage.
function Connector:close()
    local conn, tcp = self.conn, self.tcp
    self.conn = nil
    self.tcp = nil
    if conn then
        Link.new(conn, tcp):close()
        return
    end
    if tcp then
        tcp:close()
    end
end

-- Hands over the open connection as a Link; the connector forgets it.
function Connector:take()
    local link = Link.new(self.conn, self.tcp, self.match)
    self.conn = nil
    self.tcp = nil
    return link
end

-- Opens a TLS connection to a paired Mac and blocks while doing so, at
-- most about `timeout` seconds per step. `pins` is as for Connector.
-- Returns a Link whose `match` is the paired Mac that answered, or nil and
-- a failure { kind, error } like Connector's.
function Tls.open(net, host, port, pins, timeout)
    local tcp = net.socket.tcp()
    tcp:settimeout(timeout)
    local ok, err = tcp:connect(host, port)
    if not ok then
        tcp:close()
        return nil, { kind = "connect", error = tostring(err) }
    end
    local conn, werr = wrap(net, tcp)
    if not conn then
        tcp:close()
        return nil, { kind = "tls", error = tostring(werr) }
    end
    local link = Link.new(conn, tcp)
    local function fail(kind, e)
        link:close()
        return nil, { kind = kind, error = tostring(e) }
    end
    conn:settimeout(timeout)
    local hok, herr = conn:dohandshake()
    if not hok then
        return fail("tls", herr)
    end
    local fp, ferr = Tls.peer_fingerprint(conn)
    if not fp then
        return fail("tls", ferr)
    end
    local match = find_pin(pins, fp)
    if not match then
        return fail("pin", NO_PIN)
    end
    link.match = match
    return link
end

return Tls
