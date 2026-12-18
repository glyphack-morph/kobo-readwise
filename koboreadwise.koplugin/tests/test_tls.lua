local T = require("helper")
local Fakes = require("fakes")
local Tls = require("koboreadwise.tls")

local FP = Fakes.FINGERPRINT
local PINS = Fakes.macs()

local function net(socket_opts, ssl_opts)
    local sock, conn = Fakes.socket(socket_opts)
    local ssl = Fakes.ssl(ssl_opts)
    return { socket = sock, ssl = ssl }, conn
end

T.case("fingerprints are compared as 64 lowercase hex characters", function()
    local colons = FP:upper():gsub("(..)", "%1:"):sub(1, -2)
    T.eq(Tls.normalize_fingerprint(colons), FP)
    T.eq(Tls.normalize_fingerprint("abcd"), nil)
    T.eq(Tls.normalize_fingerprint(""), nil)
    T.eq(Tls.normalize_fingerprint(nil), nil)
end)

T.case("the peer fingerprint is the certificate's sha256 digest, lowercased", function()
    local asked
    local conn = {
        getpeercertificate = function()
            return { digest = function(__, alg) asked = alg; return FP:upper() end }
        end,
    }
    T.eq(Tls.peer_fingerprint(conn), FP)
    T.eq(asked, "sha256")
    local none = { getpeercertificate = function() return nil end }
    local fp, err = Tls.peer_fingerprint(none)
    T.eq(fp, nil)
    T.truthy(err)
end)

T.case("the connector polls connect and handshake, then checks the pin", function()
    local n, conn = net(nil, { handshake = { "wantread", "wantwrite", "wantread" } })
    local c = Tls.Connector.new{ net = n, ip = "10.0.0.2", port = 8788, pins = PINS }
    T.eq(c:step(0), "connect")
    T.eq(c:step(0.1), "handshake")
    T.eq(n.ssl.params.verify, "none")
    T.eq(n.ssl.params.mode, "client")
    T.eq(c:step(0.2), "handshake")
    T.eq(c:step(0.3), "handshake")
    T.eq(c:step(0.4), "open")
    T.eq(conn.handshakes, 4)
    T.eq(c.fingerprint, FP)
    T.eq(conn.timeout, 0)
    T.eq(c.match.hub, "Test Mac")
    local link = c:take()
    T.eq(link.conn, conn)
    T.eq(link.match.token, Fakes.TOKEN)
    T.eq(c.conn, nil)
end)

T.case("a certificate that is not the pinned one fails as pin and closes", function()
    local n, conn = net(nil, { fingerprint = Fakes.OTHER_FINGERPRINT })
    local c = Tls.Connector.new{ net = n, ip = "10.0.0.2", port = 8788, pins = PINS }
    c:step(0)
    T.eq(c:step(0.1), "failed")
    T.eq(c.failure.kind, "pin")
    T.truthy(conn.closed)
    T.eq(conn.sent, "")
end)

T.case("without paired Macs only pairing accepts the certificate", function()
    local n = net()
    local c = Tls.Connector.new{ net = n, ip = "10.0.0.2", port = 8788 }
    c:step(0)
    T.eq(c:step(0.1), "failed")
    T.eq(c.failure.kind, "pin")
    n = net(nil, { fingerprint = Fakes.OTHER_FINGERPRINT })
    c = Tls.Connector.new{ net = n, ip = "10.0.0.2", port = 8788, pairing = true }
    c:step(0)
    T.eq(c:step(0.1), "open")
    T.eq(c.fingerprint, Fakes.OTHER_FINGERPRINT)
end)

T.case("a refused connect fails as connect", function()
    local n, conn = net({ refuse = true })
    local c = Tls.Connector.new{ net = n, ip = "10.0.0.2", port = 8788, pins = PINS }
    c:step(0)
    T.eq(c:step(0.1), "failed")
    T.eq(c.failure.kind, "connect")
    T.truthy(conn.closed)
    T.eq(n.ssl.wraps, 0)
end)

T.case("a handshake error or a stuck handshake fails as tls", function()
    local n, conn = net(nil, { handshake_error = "certificate verify failed" })
    local c = Tls.Connector.new{ net = n, ip = "10.0.0.2", port = 8788, pins = PINS }
    c:step(0)
    T.eq(c:step(0.1), "failed")
    T.eq(c.failure.kind, "tls")
    T.eq(c.failure.error, "certificate verify failed")
    T.truthy(conn.closed)

    n, conn = net(nil, { stuck = true })
    c = Tls.Connector.new{ net = n, ip = "10.0.0.2", port = 8788, pins = PINS }
    c:step(0)
    T.eq(c:step(1), "handshake")
    T.eq(c:step(Tls.TIMEOUT), "handshake")
    T.eq(c:step(Tls.TIMEOUT + 0.1), "failed")
    T.eq(c.failure.kind, "tls")
    T.truthy(conn.closed)
end)

T.case("a wrap error fails as tls and closes the plain socket", function()
    local n, conn = net(nil, { wrap_error = "no context" })
    local c = Tls.Connector.new{ net = n, ip = "10.0.0.2", port = 8788, pins = PINS }
    c:step(0)
    T.eq(c:step(0.1), "failed")
    T.eq(c.failure.kind, "tls")
    T.truthy(conn.closed)
end)

T.case("closing a link shuts the socket down before LuaSec's close", function()
    local order = {}
    local tcp = { fd = -1 }
    function tcp:getfd() return self.fd end
    function tcp:setfd(fd) order[#order + 1] = "setfd " .. fd; self.fd = fd end
    function tcp:shutdown(how) order[#order + 1] = "shutdown " .. how .. " on " .. self.fd end
    local conn = {}
    function conn:getfd() return 7 end
    function conn:close() order[#order + 1] = "close" end
    local link = Tls.Link.new(conn, tcp)
    link:close()
    link:close()
    T.same(order, { "setfd 7", "shutdown both on 7", "setfd -1", "close" })
end)

T.case("open blocks through the handshake and checks the pin", function()
    local n, conn = net()
    local link, failure = Tls.open(n, "10.0.0.2", 8788, PINS, 3)
    T.eq(failure, nil)
    T.eq(link.conn, conn)
    T.eq(link.match.hub, "Test Mac")
    T.eq(conn.timeout, 3)

    n, conn = net(nil, { fingerprint = Fakes.OTHER_FINGERPRINT })
    link, failure = Tls.open(n, "10.0.0.2", 8788, PINS, 3)
    T.eq(link, nil)
    T.eq(failure.kind, "pin")
    T.truthy(conn.closed)

    n = net({ refuse = true })
    link, failure = Tls.open(n, "10.0.0.2", 8788, PINS, 3)
    T.eq(failure.kind, "connect")
end)

T.case("a host name is looked up, an IP address is used as it is", function()
    local sock = Fakes.socket()
    T.eq(Tls.resolve(sock, "10.0.0.9"), "10.0.0.9")
    T.eq(Tls.resolve(sock, "fe80::1"), "fe80::1")
    T.eq(sock.lookups, 0)
    T.eq(Tls.resolve(sock, "hub.lan"), "10.0.0.2")
    T.eq(sock.lookups, 1)
    local ip, err = Tls.resolve(sock, "nowhere.lan")
    T.eq(ip, nil)
    T.eq(err, "host not found")
    T.eq(Tls.resolve(sock, ""), nil)
end)

T.case("a KOReader without LuaSec gets nil and the load error, not a crash", function()
    local saved_loaded, saved_preload = package.loaded.ssl, package.preload.ssl
    package.loaded.ssl = nil
    package.preload.ssl = function() error("module 'ssl' not found") end
    local ssl, err = Tls.load_ssl()
    package.loaded.ssl, package.preload.ssl = saved_loaded, saved_preload
    T.eq(ssl, nil)
    T.truthy(tostring(err):find("not found", 1, true))
end)

T.case("soft socket errors keep the connection", function()
    T.falsy(Tls.is_fatal(nil))
    T.falsy(Tls.is_fatal("wantread"))
    T.falsy(Tls.is_fatal("wantwrite"))
    T.falsy(Tls.is_fatal("timeout"))
    T.truthy(Tls.is_fatal("closed"))
    T.truthy(Tls.is_fatal("Socket is not connected"))
end)
