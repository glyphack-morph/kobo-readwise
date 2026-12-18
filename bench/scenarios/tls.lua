-- KOReader's own luasec talks to the stand-in: the certificate verifies with
-- the bench CA and is refused without it. GET /api/v2/auth/ answers 204.
-- bench: server=basic timeout=60
local B = ...
local socket = require("socket")
local ssl = require("ssl")

local host, port = B.server:match("^https://([^:/]+):(%d+)")
local function handshake(cafile)
    local tcp = socket.tcp()
    tcp:settimeout(5)
    assert(tcp:connect("127.0.0.1", tonumber(port)))
    local params = { mode = "client", protocol = "any", verify = "peer", options = "all", cafile = cafile }
    local conn, err = ssl.wrap(tcp, params)
    if not conn then tcp:close() return nil, err end
    conn:sni(host)
    local ok, herr = conn:dohandshake()
    if not ok then conn:close() return nil, herr end
    return conn
end

local conn, err = handshake(B.cafile)
B.check(conn, "handshake with the bench CA: " .. tostring(err))
conn:send("GET /api/v2/auth/ HTTP/1.1\r\nHost: localhost\r\nAuthorization: Token " .. B.token
    .. "\r\nConnection: close\r\n\r\n")
local status_line = conn:receive("*l")
conn:close()
B.fact("status_line", status_line)
B.check(status_line and status_line:match(" 204 "), "auth answers 204")

-- the system CAs do not include the bench CA
local none, err2 = handshake("/etc/ssl/certs/ca-certificates.crt")
B.fact("without_ca", { connected = none ~= nil, error = tostring(err2) })
B.check(not none, "refused without the bench CA")
