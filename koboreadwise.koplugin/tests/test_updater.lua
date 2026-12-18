local T = require("helper")
local Updater = require("koboreadwise.updater")
local FakeFs = require("fake_fs")
local FakeGithub = require("fake_github")
local codec = require("koboreadwise.jsoncodec")

local tests_dir = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local sha2 = FakeGithub.sha2
local github = FakeGithub.new
local release_files = FakeGithub.release_files
local META, API_PATH, ASSETS = FakeGithub.META, FakeGithub.API_PATH, FakeGithub.ASSETS
local LATEST_PATH = FakeGithub.LATEST_PATH

local ROOT = "/mnt/onboard/.adds/koreader"
local PLUGIN = ROOT .. "/plugins/koboreadwise.koplugin"
local WORK = ROOT .. "/koboreadwise-update"

-- A file system with the plugin of `version` installed (nil: a
-- development build).
local function installed(version)
    local fs = FakeFs.new()
    fs:add_file(PLUGIN .. "/main.lua", "-- main installed")
    fs:add_file(PLUGIN .. "/_meta.lua", META)
    fs:add_file(PLUGIN .. "/version.lua", version and ('return "' .. version .. '"\n') or "-- a checkout\nreturn nil\n")
    fs:add_file(PLUGIN .. "/icons/pen.svg", "<svg installed/>")
    return fs
end

local function context(fs, web)
    local list, extract = FakeFs.unzip(fs)
    return {
        net = web.net,
        fs = fs,
        sha256 = function() return sha2().sha256() end,
        list = list,
        extract = extract,
        plugin_dir = PLUGIN,
        cafile = "/test/ca.pem",
    }
end

-- Checks and installs; returns the install result (or the check's
-- failure) and the check.
local function update(fs, web, report)
    local ctx = context(fs, web)
    local check = Updater.check(ctx)
    if not check.ok then
        return check
    end
    return Updater.install(ctx, check.release, report), check
end

local INSTALLED = nil
local function remember(fs)
    INSTALLED = fs:listing(PLUGIN)
    return INSTALLED
end

local function unchanged(fs, label)
    T.eq(fs:listing(PLUGIN), INSTALLED, (label or "") .. ": the installed plugin changed")
    T.eq(fs.mode(WORK), nil, (label or "") .. ": the work folder stayed")
end

T.case("versions compare by their numbers: v0.10.0 is newer than v0.9.0", function()
    T.eq(Updater.compare("v0.10.0", "v0.9.0"), 1)
    T.eq(Updater.compare("v0.9.0", "v0.10.0"), -1)
    T.eq(Updater.compare("v0.9.0", "v0.9.0"), 0)
    T.eq(Updater.compare("v1.0", "v1.0.0"), 0)
    T.eq(Updater.compare("0.9.1", "v0.9.0"), 1)
    T.eq(Updater.compare("v2.0.0", "v10.0.0"), -1)
    T.eq(Updater.compare("v1.0.0-rc1", "v1.0.0"), -1)
    T.eq(Updater.compare("v1.0.0-rc.2", "v1.0.0-rc.10"), -1)
    T.eq(Updater.compare("v1.0.1-rc1", "v1.0.0"), 1)
    T.eq(Updater.compare(nil, "v1.0.0"), nil)
    T.eq(Updater.compare("main", "v1.0.0"), nil)
    T.eq(Updater.compare("v1..0", "v1.0.0"), nil)
    T.eq(Updater.compare("v1.0.", "v1.0.0"), nil)
    T.eq(Updater.compare("v1.0.0 beta", "v1.0.0"), nil)
end)

T.case("read_stamp reads the release workflow's stamp; return nil is a development build", function()
    T.eq(Updater.read_stamp('-- Stamped by the release workflow.\nreturn "v0.10.0"\n'), "v0.10.0")
    T.eq(Updater.read_stamp('return "v0.10.0"'), "v0.10.0")
    T.eq(Updater.read_stamp("-- a checkout\nreturn nil\n"), nil)
    T.eq(Updater.read_stamp('-- return "v9.9.9"\nreturn nil\n'), nil)
    T.eq(Updater.read_stamp('return "v1 && rm"'), nil)
    T.eq(Updater.read_stamp('return ""'), nil)
    T.eq(Updater.read_stamp(nil), nil)
    -- The file in the source tree.
    local f = assert(io.open(tests_dir .. "/../version.lua", "rb"))
    local text = f:read("*a")
    f:close()
    T.eq(Updater.read_stamp(text), nil, "a checkout is a development build")
end)

T.case("allowed_url: https on GitHub's hosts and port 443 only", function()
    for _, url in ipairs({
        "https://api.github.com/repos/glyphack-morph/kobo-readwise/releases/latest",
        "https://github.com/glyphack-morph/kobo-readwise/releases/download/v1.0.0/koboreadwise.koplugin.zip",
        "https://objects.githubusercontent.com/github-production-release-asset-2e65be/1?X=1",
        "https://release-assets.githubusercontent.com/github-production-release-asset/1/x?sp=r",
        "https://GitHub.com:443/x",
    }) do
        T.truthy(Updater.allowed_url(url), url)
    end
    for _, url in ipairs({
        "http://github.com/x",
        "https://github.com.evil.test/x",
        "https://evil.test/github.com",
        "https://raw.githubusercontent.com/x",
        "https://github.com:8443/x",
        "https://user@github.com/x",
        "file:///etc/passwd",
    }) do
        T.falsy(Updater.allowed_url(url), url)
    end
end)

T.case("parse_release finds the zip and its checksum, and says what is missing", function()
    local link = "https://github.com/glyphack-morph/kobo-readwise/releases/download/v0.10.0/"
    -- A release as GitHub's list holds it, through JSON and back.
    local function doc(assets, extra)
        local d = { tag_name = "v0.10.0", assets = assets }
        for k, v in pairs(extra or {}) do
            d[k] = v
        end
        return codec.decode(codec.encode(d))
    end
    local zip = { name = "koboreadwise.koplugin.zip", size = 282119, browser_download_url = link .. "koboreadwise.koplugin.zip" }
    local sum = { name = "koboreadwise.koplugin.zip.sha256", size = 89, browser_download_url = link .. "koboreadwise.koplugin.zip.sha256" }
    local r = Updater.parse_release(doc({ sum, zip }))
    T.same(r, { tag = "v0.10.0", zip = { url = zip.browser_download_url, size = 282119 },
        sum = { url = sum.browser_download_url, size = 89 } })
    local _, kind, detail, tag = Updater.parse_release(doc({ sum }))
    T.eq(kind, "no_zip")
    T.eq(detail, "koboreadwise.koplugin.zip")
    T.eq(tag, "v0.10.0")
    _, kind = Updater.parse_release(doc({ zip }))
    T.eq(kind, "no_checksum")
    _, kind = Updater.parse_release(doc({}))
    T.eq(kind, "no_zip")
    _, kind = Updater.parse_release(doc({ zip, sum }, { tag_name = codec.null }))
    T.eq(kind, "bad_json")
    _, kind = Updater.parse_release(doc({ zip, sum }, { tag_name = "v1; rm -rf" }))
    T.eq(kind, "bad_json")
    local off = { name = "koboreadwise.koplugin.zip", size = 1, browser_download_url = "https://evil.test/koboreadwise.koplugin.zip" }
    _, kind, detail = Updater.parse_release(doc({ off, sum }))
    T.eq(kind, "bad_url")
    T.eq(detail, "evil.test is not GitHub")
    local huge = { name = "koboreadwise.koplugin.zip", size = Updater.MAX_ZIP_BYTES + 1, browser_download_url = zip.browser_download_url }
    _, kind = Updater.parse_release(doc({ huge, sum }))
    T.eq(kind, "too_large")
    _, kind, detail, tag = Updater.parse_release(doc({ zip, sum }, { draft = true }))
    T.eq(kind, "no_release")
    T.eq(tag, "v0.10.0")
    _, kind = Updater.parse_release("v0.10.0")
    T.eq(kind, "bad_json")
    _, kind = Updater.parse_release(nil)
    T.eq(kind, "bad_json")
    -- A test version is a release like any other here.
    r = Updater.parse_release(doc({ zip, sum }, { tag_name = "v0.14.0-pdf.1", prerelease = true }))
    T.eq(r.tag, "v0.14.0-pdf.1")
end)

T.case("parse_releases keeps the installable ones in GitHub's order and leaves out the others", function()
    local function rel(tag, o)
        o = o or {}
        local link = "https://github.com/glyphack-morph/kobo-readwise/releases/download/" .. tag .. "/"
        local assets = {}
        if not o.no_zip then
            assets[#assets + 1] = { name = "koboreadwise.koplugin.zip", size = o.size or 1000,
                browser_download_url = o.zip_url or (link .. "koboreadwise.koplugin.zip") }
        end
        if not o.no_sum then
            assets[#assets + 1] = { name = "koboreadwise.koplugin.zip.sha256", size = 89, browser_download_url = link .. "koboreadwise.koplugin.zip.sha256" }
        end
        return { tag_name = tag, draft = o.draft or false, assets = assets }
    end
    local function tags(list)
        local out = {}
        for i, r in ipairs(list) do
            out[i] = r.tag
        end
        return out
    end
    local list = Updater.parse_releases(codec.encode({
        rel("v0.14.0-pdf.2"),
        rel("v0.15.0", { draft = true }),
        rel("v0.13.1", { no_zip = true }),
        rel("v0.13.0"),
        rel("v0.14.0-pdf.1"),
        rel("v0.12.9", { no_sum = true }),
        rel("v0.12.8", { zip_url = "https://evil.test/koboreadwise.koplugin.zip" }),
        rel("v0.12.7", { size = Updater.MAX_ZIP_BYTES + 1 }),
        rel("v1; rm -rf"),
        "not a release",
        rel("v0.12.0"),
    }))
    T.same(tags(list), { "v0.14.0-pdf.2", "v0.13.0", "v0.14.0-pdf.1", "v0.12.0" })
    T.eq(list[2].zip.url, "https://github.com/glyphack-morph/kobo-readwise/releases/download/v0.13.0/koboreadwise.koplugin.zip")
    -- Not a list, an empty list, nothing installable: the first one's
    -- failure names it.
    local _, kind, detail, tag = Updater.parse_releases(codec.encode({ message = "Not Found" }))
    T.eq(kind, "bad_json")
    T.eq(detail, "the answer is not a list of releases")
    _, kind = Updater.parse_releases("<html>rate limited</html>")
    T.eq(kind, "bad_json")
    _, kind = Updater.parse_releases(nil)
    T.eq(kind, "bad_json")
    _, kind = Updater.parse_releases("[]")
    T.eq(kind, "no_release")
    _, kind, detail, tag = Updater.parse_releases(codec.encode({ rel("v0.13.1", { no_zip = true }), rel("v0.13.0", { no_sum = true }) }))
    T.eq(kind, "no_zip")
    T.eq(tag, "v0.13.1")
    _, kind = Updater.parse_releases(codec.encode({ rel("v0.15.0", { draft = true }) }))
    T.eq(kind, "no_release")
end)

T.case("test versions: the tag's pre-release part, its line without the counter", function()
    T.eq(Updater.is_test("v0.14.0-pdf.1"), true)
    T.eq(Updater.is_test("v0.14.0"), false)
    T.eq(Updater.is_test(nil), false)
    T.eq(Updater.is_test("nightly"), false)
    T.eq(Updater.line("v0.14.0-pdf.2"), "pdf")
    T.eq(Updater.line("v0.14.0-pdf.12"), "pdf")
    T.eq(Updater.line("v0.14.0-pdf-tools.3"), "pdf-tools")
    T.eq(Updater.line("v1.0.0-rc1"), "rc1")
    T.eq(Updater.line("v0.14.0"), nil)
    T.eq(Updater.compare("v0.14.0-pdf.10", "v0.14.0-pdf.9"), 1)
    T.eq(Updater.compare("v0.14.0-pdf.2", "v0.14.0"), -1)
    T.eq(Updater.compare("v0.14.0-pdf.2", "v0.13.0"), 1)
    T.eq(Updater.read_stamp('-- Stamped.\nreturn "v0.14.0-pdf.1"\n'), "v0.14.0-pdf.1")
end)

T.case("offered: the newest release, and the newest of its line on a device with a test version", function()
    local function list(...)
        local out = {}
        for i, tag in ipairs({ ... }) do
            out[i] = { tag = tag }
        end
        return out
    end
    local function offered(releases, installed)
        local r = Updater.offered(releases, installed)
        return r and r.tag
    end
    -- GitHub's order is not trusted: v0.13.0 is newer than v0.12.1.
    local mixed = list("v0.12.1", "v0.14.0-pdf.2", "v0.14.0-ink.1", "v0.13.0", "v0.14.0-pdf.1", "nightly")
    T.eq(offered(mixed, "v0.12.0"), "v0.13.0", "a release: never a test version")
    T.eq(offered(mixed, "v0.13.0"), "v0.13.0")
    T.eq(offered(mixed, nil), "v0.13.0", "a development build")
    T.eq(offered(mixed, "v0.14.0-pdf.1"), "v0.14.0-pdf.2", "the next one of its line, not ink")
    T.eq(offered(mixed, "v0.14.0-ink.1"), "v0.14.0-ink.1", "its own line")
    T.eq(offered(mixed, "v0.14.0-other.1"), "v0.13.0", "no test version of its line")
    local released = list("v0.14.0", "v0.14.0-pdf.2", "v0.14.0-pdf.1", "v0.13.0")
    T.eq(offered(released, "v0.14.0-pdf.1"), "v0.14.0", "the release of its line came out")
    T.eq(offered(list("v0.14.0-pdf.1"), "v0.13.0"), nil, "only test versions: none for a release")
    T.eq(offered({}, "v0.13.0"), nil)
end)

T.case("parse_checksum: sha256sum and shasum lines, or the hex alone", function()
    local hex = string.rep("ab", 32)
    T.eq(Updater.parse_checksum(hex .. "  koboreadwise.koplugin.zip\n"), hex)
    T.eq(Updater.parse_checksum(hex:upper() .. " *koboreadwise.koplugin.zip"), hex)
    T.eq(Updater.parse_checksum(hex .. "\n"), hex)
    T.eq(Updater.parse_checksum(hex .. "  other.zip\n"), nil)
    T.eq(Updater.parse_checksum(string.rep("ab", 31) .. "  koboreadwise.koplugin.zip"), nil)
    T.eq(Updater.parse_checksum("Not Found"), nil)
    T.eq(Updater.parse_checksum(""), nil)
end)

T.case("check_entries: files and folders inside koboreadwise.koplugin only", function()
    local function check(entries)
        local ok, why = Updater.check_entries(entries)
        return ok and "ok" or why
    end
    T.eq(check({ { path = "koboreadwise.koplugin/", mode = "directory" },
        { path = "koboreadwise.koplugin/main.lua", mode = "file", size = 10 } }), "ok")
    T.eq(check({}), "the archive is empty")
    T.eq(check({ { path = "../koboreadwise.koplugin/main.lua", mode = "file" } }), "a path that leaves its folder: ../koboreadwise.koplugin/main.lua")
    T.eq(check({ { path = "koboreadwise.koplugin/../../x", mode = "file" } }), "a path that leaves its folder: koboreadwise.koplugin/../../x")
    T.eq(check({ { path = "koboreadwise.koplugin//x", mode = "file" } }), "a path that leaves its folder: koboreadwise.koplugin//x")
    T.eq(check({ { path = "/etc/passwd", mode = "file" } }), "an absolute path: /etc/passwd")
    T.eq(check({ { path = "other.koplugin/main.lua", mode = "file" } }), "a file outside koboreadwise.koplugin: other.koplugin/main.lua")
    T.eq(check({ { path = "__MACOSX/x", mode = "file" } }), "a file outside koboreadwise.koplugin: __MACOSX/x")
    T.eq(check({ { path = "koboreadwise.koplugin/link", mode = "link" } }), "not a file or folder (link): koboreadwise.koplugin/link")
    T.eq(check({ { path = "koboreadwise.koplugin\\x", mode = "file" } }), "an entry with a bad name")
    T.eq(check({ { path = "koboreadwise.koplugin/a", mode = "file" }, { path = "koboreadwise.koplugin/a", mode = "file" } }),
        "an entry twice: koboreadwise.koplugin/a")
    T.eq(check({ { path = "koboreadwise.koplugin/big", mode = "file", size = Updater.MAX_UNPACKED_BYTES + 1 } }),
        "it unpacks to more than " .. Updater.MAX_UNPACKED_BYTES .. " bytes")
end)

T.case("paths: the work folder sits next to the plugins folder; elsewhere is refused", function()
    local p = Updater.paths("plugins/koboreadwise.koplugin", "/mnt/onboard/.adds/koreader")
    T.same(p, {
        plugin = PLUGIN,
        plugins = ROOT .. "/plugins",
        work = WORK,
        download = WORK .. "/koboreadwise.koplugin.zip",
        unpacked = WORK .. "/unpacked",
        new = WORK .. "/unpacked/koboreadwise.koplugin",
        old = WORK .. "/old",
    })
    T.eq(Updater.paths("./plugins/koboreadwise.koplugin/", ROOT .. "/").plugin, PLUGIN)
    T.eq(Updater.paths(PLUGIN, nil).work, WORK)
    T.falsy(Updater.paths("/home/me/kobo-readwise/koboreadwise.koplugin"), "a source checkout")
    T.falsy(Updater.paths(ROOT .. "/plugins/koboreadwise"), "not a .koplugin folder")
    T.falsy(Updater.paths("plugins/koboreadwise.koplugin", nil), "relative without a working folder")
    T.falsy(Updater.paths(nil))
end)

T.case("rate limits: Retry-After, else X-RateLimit-Reset against the answer's Date", function()
    T.eq(Updater.http_date("Thu, 10 Dec 2026 13:12:00 GMT"), 1796908320)
    T.eq(Updater.http_date("Thu, 01 Jan 1970 00:00:00 GMT"), 0)
    T.eq(Updater.http_date("Tue, 29 Feb 2028 23:59:59 GMT"), 1835481599)
    T.eq(Updater.http_date("yesterday"), nil)
    T.eq(Updater.rate_limit_wait({ ["retry-after"] = "120" }), 120)
    T.eq(Updater.rate_limit_wait({ ["x-ratelimit-reset"] = "1796909220", date = "Thu, 10 Dec 2026 13:12:00 GMT" }), 900)
    T.eq(Updater.rate_limit_wait({ ["x-ratelimit-reset"] = "1796909220" }), nil)
    T.eq(Updater.rate_limit_wait(nil), nil)
end)

T.case("check: the installed and the latest version and how they relate", function()
    local cases = {
        { "v0.9.0", "older" }, { "v0.10.0", "same" }, { "v0.11.0", "newer" }, { nil, "unknown" }, { "nightly", "unknown" },
    }
    for _, c in ipairs(cases) do
        local fs = installed(c[1])
        local web = github()
        local r = Updater.check(context(fs, web))
        T.truthy(r.ok, tostring(r.kind))
        T.eq(r.installed, c[1], tostring(c[1]))
        T.eq(r.relation, c[2], tostring(c[1]))
        T.eq(r.release.tag, "v0.10.0")
        T.eq(#r.releases, 1)
        T.eq(r.releases[1], r.release)
        T.eq(#web.requests, 1, "only the API was asked")
        T.eq(web.requests[1].path, API_PATH)
        T.eq(web.requests[1].headers["user-agent"], "kobo-readwise")
        T.eq(web.requests[1].headers.accept, "application/vnd.github+json")
        T.eq(fs.mode(WORK), nil, "a check writes nothing")
    end
end)

T.case("check failures: rate limit, no release, an answer that is not JSON, a refused certificate", function()
    local fs = installed("v0.9.0")
    local web = github({ api = { status = 403, headers = { ["X-RateLimit-Remaining"] = "0",
        ["X-RateLimit-Reset"] = "1796909220", Date = "Thu, 10 Dec 2026 13:12:00 GMT" }, body = "{}" } })
    local r = Updater.check(context(fs, web))
    T.eq(r.kind, "rate_limited")
    T.eq(r.wait, 900)
    T.eq(r.stage, "check")
    r = Updater.check(context(fs, github({ api = { status = 429, headers = { ["Retry-After"] = "60" } } })))
    T.eq(r.kind, "rate_limited")
    T.eq(r.wait, 60)
    r = Updater.check(context(fs, github({ api = { status = 403, body = "{}" } })))
    T.eq(r.kind, "status")
    T.eq(r.status, 403)
    r = Updater.check(context(fs, github({ api = { status = 404, body = "{}" } })))
    T.eq(r.kind, "no_release")
    r = Updater.check(context(fs, github({ api = { body = "<html></html>" } })))
    T.eq(r.kind, "bad_json")
    r = Updater.check(context(fs, github({ api = { body = "[]" } })))
    T.eq(r.kind, "no_release")
    -- Only a test version on GitHub: a device on a release is offered none.
    web = github({ tag = "v0.14.0-pdf.1" })
    r = Updater.check(context(fs, web))
    T.eq(r.kind, "no_release")
    T.eq(r.stage, "check")
    T.eq(web.requests[2].path, LATEST_PATH, "the latest release was asked for")
    r = Updater.check(context(fs, github({ sum = false })))
    T.eq(r.kind, "no_checksum")
    T.eq(r.tag, "v0.10.0")
    r = Updater.check(context(fs, github({ no_zip = true })))
    T.eq(r.kind, "no_zip")
    web = github()
    web.hosts["api.github.com"].verified = false
    r = Updater.check(context(fs, web))
    T.eq(r.kind, "cert")
    T.eq(#web.requests, 0, "nothing was sent")
    local ctx = context(fs, github())
    ctx.plugin_dir = "/home/me/kobo-readwise/koboreadwise.koplugin"
    r = Updater.check(ctx)
    T.eq(r.kind, "not_plugins")
end)

-- GitHub with a test version newest, a release, a release without its
-- zip and an older test version of the same line.
local MIXED = { releases = {
    { tag = "v0.14.0-pdf.2" },
    { tag = "v0.13.0" },
    { tag = "v0.13.1-broken", no_zip = true },
    { tag = "v0.14.0-pdf.1" },
} }

T.case("check: the list of every installable version and the one offered, by the installed version", function()
    for _, c in ipairs({
        { "v0.12.0", "v0.13.0", "older" },
        { nil, "v0.13.0", "unknown" },
        { "v0.14.0-pdf.1", "v0.14.0-pdf.2", "older" },
        { "v0.14.0-pdf.2", "v0.14.0-pdf.2", "same" },
        { "v0.14.0-ink.1", "v0.13.0", "newer" },
    }) do
        local web = github(MIXED)
        local r = Updater.check(context(installed(c[1]), web))
        T.truthy(r.ok, tostring(r.kind))
        T.eq(r.release.tag, c[2], tostring(c[1]))
        T.eq(r.relation, c[3], tostring(c[1]))
        local tags = {}
        for i, rel in ipairs(r.releases) do
            tags[i] = rel.tag
        end
        T.same(tags, { "v0.14.0-pdf.2", "v0.13.0", "v0.14.0-pdf.1" })
        T.eq(#web.requests, 1, "one request")
    end
end)

-- Twenty test versions can push every release out of the list.
local ONLY_TESTS = { releases = { { tag = "v0.14.0-pdf.3" }, { tag = "v0.14.0-pdf.2" }, { tag = "v0.14.0-pdf.1" } } }

T.case("check: a list of only test versions gets GitHub's latest release added last", function()
    local with_latest = { releases = ONLY_TESTS.releases, latest = { tag = "v0.13.0" } }
    for _, c in ipairs({
        { "v0.12.0", "v0.13.0", "older" },
        { nil, "v0.13.0", "unknown" },
        { "v0.14.0-pdf.1", "v0.14.0-pdf.3", "older" },
    }) do
        local web = github(with_latest)
        local r = Updater.check(context(installed(c[1]), web))
        T.truthy(r.ok, tostring(r.kind))
        T.eq(r.release.tag, c[2], tostring(c[1]))
        T.eq(r.relation, c[3], tostring(c[1]))
        T.eq(#r.releases, 4)
        T.eq(r.releases[4].tag, "v0.13.0", "the release comes last")
        T.eq(#web.requests, 2)
        T.eq(web.requests[1].path, API_PATH)
        T.eq(web.requests[2].path, LATEST_PATH)
        T.eq(web.requests[2].headers.accept, "application/vnd.github+json")
    end
    -- And it installs.
    local fs = installed("v0.12.0")
    local r = update(fs, github(with_latest))
    T.truthy(r.ok, tostring(r.kind))
    T.eq(fs.read(PLUGIN .. "/main.lua"), "-- main v0.13.0")
    -- A latest release that is a test version, or cannot be installed, is
    -- not added.
    r = Updater.check(context(installed("v0.12.0"), github({ releases = ONLY_TESTS.releases, latest = { tag = "v0.14.0-pdf.9" } })))
    T.eq(r.kind, "no_release")
    r = Updater.check(context(installed("v0.12.0"), github({ releases = ONLY_TESTS.releases, latest = { tag = "v0.13.0", no_zip = true } })))
    T.eq(r.kind, "no_release")
end)

T.case("check: only test versions and no latest release (404)", function()
    -- A device on their line: offered the newest, no failure.
    local web = github(ONLY_TESTS)
    local r = Updater.check(context(installed("v0.14.0-pdf.1"), web))
    T.truthy(r.ok, tostring(r.kind))
    T.eq(r.release.tag, "v0.14.0-pdf.3")
    T.eq(#r.releases, 3)
    T.eq(#web.requests, 2)
    -- A device on a release or a development build: none to offer.
    T.eq(Updater.check(context(installed("v0.13.0"), github(ONLY_TESTS))).kind, "no_release")
    T.eq(Updater.check(context(installed(nil), github(ONLY_TESTS))).kind, "no_release")
    -- Another failure of the second request is the check's failure.
    web = github(ONLY_TESTS)
    web.hosts["api.github.com"].routes[LATEST_PATH] = { status = 403, headers = { ["X-RateLimit-Remaining"] = "0", ["Retry-After"] = "60" } }
    r = Updater.check(context(installed("v0.14.0-pdf.1"), web))
    T.eq(r.kind, "rate_limited")
    T.eq(r.stage, "check")
    -- Nothing installable in the list and no latest: the list's reason.
    r = Updater.check(context(installed("v0.13.0"), github({ no_zip = true })))
    T.eq(r.kind, "no_zip")
    T.eq(r.tag, "v0.10.0")
end)

T.case("install: a test version from the list, end to end", function()
    local fs = installed("v0.13.0")
    local web = github(MIXED)
    local ctx = context(fs, web)
    local check = Updater.check(ctx)
    T.eq(check.release.tag, "v0.13.0", "a release is offered")
    local r = Updater.install(ctx, check.releases[1])
    T.truthy(r.ok, tostring(r.kind) .. " " .. tostring(r.error))
    T.eq(r.tag, "v0.14.0-pdf.2")
    T.eq(web.requests[#web.requests].path, "/github-production-release-asset/1/koboreadwise.koplugin.zip?sp=r&sig=abc")
    T.eq(fs.read(PLUGIN .. "/main.lua"), "-- main v0.14.0-pdf.2")
    T.eq(fs.read(PLUGIN .. "/version.lua"), '-- Stamped by the release workflow.\nreturn "v0.14.0-pdf.2"\n')
    T.eq(fs.mode(WORK), nil)
    -- On it now, the same is offered; then the release of its line.
    check = Updater.check(context(fs, github(MIXED)))
    T.eq(check.relation, "same")
    T.eq(check.release.tag, "v0.14.0-pdf.2")
    check = Updater.check(context(fs, github({ releases = { { tag = "v0.14.0" }, { tag = "v0.14.0-pdf.2" } } })))
    T.eq(check.release.tag, "v0.14.0")
    T.eq(check.relation, "older")
    -- Back to an older test version of the line, from the list.
    local older = github(MIXED)
    ctx = context(fs, older)
    r = Updater.install(ctx, Updater.check(ctx).releases[3])
    T.truthy(r.ok, tostring(r.kind))
    T.eq(fs.read(PLUGIN .. "/main.lua"), "-- main v0.14.0-pdf.1")
    T.eq(older.requests[#older.requests].path, "/github-production-release-asset/4/koboreadwise.koplugin.zip?sp=r&sig=abc")
    -- A zip stamped with another version than the test version's tag.
    fs = installed("v0.13.0")
    remember(fs)
    r = update(fs, github({ releases = { { tag = "v0.13.0-x.1" }, { tag = "v0.13.0", zip = FakeFs.zip(release_files("v0.13.0-x.1")) } } }))
    T.eq(r.kind, "version")
    T.eq(r.found, "v0.13.0-x.1")
    unchanged(fs, "a test version's zip as the release")
end)

T.case("install: checksum, then the zip through the redirect, checked, unpacked, swapped, cleaned up", function()
    local fs = installed("v0.9.0")
    local web = github()
    local seen = {}
    local stages = {}
    local r, check = update(fs, web, function(stage, bytes, total)
        if bytes then
            seen[#seen + 1] = { bytes, total }
        else
            stages[#stages + 1] = stage
        end
    end)
    T.truthy(r.ok, tostring(r.kind) .. " " .. tostring(r.error))
    T.eq(check.relation, "older")
    T.eq(r.tag, "v0.10.0")
    T.eq(r.leftover, nil)
    local paths = {}
    for _, req in ipairs(web.requests) do
        paths[#paths + 1] = req.host .. req.path
        T.eq(req.headers["user-agent"], "kobo-readwise")
        T.eq(req.headers.authorization, nil)
        T.eq(req.headers.cookie, nil)
    end
    T.same(paths, {
        "api.github.com" .. API_PATH,
        "github.com/glyphack-morph/kobo-readwise/releases/download/v0.10.0/koboreadwise.koplugin.zip.sha256",
        "release-assets.githubusercontent.com" .. ASSETS .. "koboreadwise.koplugin.zip.sha256?sp=r&sig=abc",
        "github.com/glyphack-morph/kobo-readwise/releases/download/v0.10.0/koboreadwise.koplugin.zip",
        "release-assets.githubusercontent.com" .. ASSETS .. "koboreadwise.koplugin.zip?sp=r&sig=abc",
    })
    T.eq(fs:listing(PLUGIN), table.concat({
        "_meta.lua=" .. META,
        "icons/",
        "icons/pen.svg=<svg v0.10.0/>",
        "main.lua=-- main v0.10.0",
        'version.lua=-- Stamped by the release workflow.\nreturn "v0.10.0"\n',
    }, "\n"))
    T.eq(fs.mode(WORK), nil, "the work folder and the old plugin are gone")
    T.eq(fs.synced, 1, "written to storage before the swap")
    T.same(stages, { "download", "unpack" })
    T.truthy(#seen >= 1)
    T.eq(seen[#seen][1], seen[#seen][2])
    -- Checked again, it is the latest now.
    T.eq(Updater.check(context(fs, github())).relation, "same")
end)

T.case("leftovers of an interrupted update are deleted first, at the next update", function()
    local fs = installed("v0.9.0")
    fs:add_file(WORK .. "/koboreadwise.koplugin.zip", "half a zip")
    fs:add_file(WORK .. "/unpacked/koboreadwise.koplugin/main.lua", "-- half")
    fs:add_file(WORK .. "/old/main.lua", "-- an old plugin")
    local r = update(fs, github())
    T.truthy(r.ok, tostring(r.kind))
    T.eq(fs.mode(WORK), nil)
    T.eq(fs.read(PLUGIN .. "/main.lua"), "-- main v0.10.0")
    -- And when the update fails afterwards.
    fs = installed("v0.9.0")
    remember(fs)
    fs:add_file(WORK .. "/old/main.lua", "-- an old plugin")
    r = update(fs, github({ sum = string.rep("0", 64) .. "  koboreadwise.koplugin.zip\n" }))
    T.eq(r.kind, "checksum")
    unchanged(fs, "checksum")
    -- Leftovers that cannot be deleted stop the update before it downloads.
    fs = installed("v0.9.0")
    remember(fs)
    fs:add_file(WORK .. "/old/main.lua", "-- an old plugin")
    fs:fail("remove_tree", 1, "Permission denied")
    local web = github()
    r = update(fs, web)
    T.eq(r.kind, "cleanup")
    T.eq(r.error, "Permission denied")
    T.eq(#web.requests, 1, "only the check")
    T.eq(fs:listing(PLUGIN), INSTALLED)
end)

T.case("the size cap: a zip larger than 30 MB is stopped; the plugin stays", function()
    local fs = installed("v0.9.0")
    remember(fs)
    local zip = FakeFs.zip(release_files("v0.10.0"))
    -- The API says the true size; the server sends more than the cap.
    local web = github({ zip = zip, zip_resp = { body = zip, headers = { ["Content-Length"] = tostring(Updater.MAX_ZIP_BYTES + 1) } } })
    local r = update(fs, web)
    T.eq(r.kind, "too_large")
    T.eq(r.stage, "download")
    unchanged(fs, "too large")
    -- The API already says it is too large: nothing is downloaded.
    web = github({ release = {} })
    local check = Updater.check(context(fs, web))
    T.truthy(check.ok)
    local doc = codec.decode(web.hosts["api.github.com"].routes[API_PATH].body)
    for _, a in ipairs(doc[1].assets) do
        if a.name == "koboreadwise.koplugin.zip" then
            a.size = Updater.MAX_ZIP_BYTES + 1
        end
    end
    web.hosts["api.github.com"].routes[API_PATH].body = codec.encode(doc)
    r = Updater.check(context(fs, web))
    T.eq(r.kind, "too_large")
    T.eq(r.stage, "check")
end)

T.case("a checksum mismatch, a truncated download and a checksum file without one", function()
    local fs = installed("v0.9.0")
    remember(fs)
    local r = update(fs, github({ sum = string.rep("0", 64) .. "  koboreadwise.koplugin.zip\n" }))
    T.eq(r.kind, "checksum")
    T.eq(r.expected, string.rep("0", 64))
    unchanged(fs, "mismatch")
    local zip = FakeFs.zip(release_files("v0.10.0"))
    r = update(fs, github({ zip = zip, zip_resp = { body = zip, cut = 100 } }))
    T.eq(r.kind, "lost")
    T.eq(r.stage, "download")
    unchanged(fs, "truncated")
    -- Truncated without the server saying how long: the checksum catches it.
    r = update(fs, github({ zip = zip, zip_resp = { body = zip:sub(1, 100), no_length = true } }))
    T.eq(r.kind, "checksum")
    unchanged(fs, "short")
    r = update(fs, github({ sum = "Not Found" }))
    T.eq(r.kind, "bad_checksum")
    unchanged(fs, "no checksum in it")
end)

T.case("a zip that does not unpack, or holds something else, leaves the plugin", function()
    local fs = installed("v0.9.0")
    remember(fs)
    local r = update(fs, github({ zip = "PK\3\4 broken" }))
    T.eq(r.kind, "unpack")
    T.eq(r.error, "Unrecognized archive format")
    unchanged(fs, "broken zip")
    local function with(files, label)
        local result = update(fs, github({ zip = FakeFs.zip(files) }))
        unchanged(fs, label)
        return result
    end
    -- Entries that must not be there are refused before anything is
    -- unpacked.
    local files = release_files("v0.10.0")
    files[#files + 1] = { path = "koboreadwise.koplugin/../escape.lua", data = "x" }
    r = with(files, "escape")
    T.eq(r.kind, "content")
    T.eq(r.error, "a path that leaves its folder: koboreadwise.koplugin/../escape.lua")
    files = release_files("v0.10.0")
    files[#files + 1] = { path = "koboreadwise.koplugin/link", mode = "link" }
    r = with(files, "link")
    T.eq(r.kind, "content")
    T.eq(fs.extracts, nil, "nothing was unpacked")
    files = release_files("v0.10.0")
    table.remove(files, 2)
    r = with(files, "no main.lua")
    T.eq(r.kind, "content")
    T.eq(r.error, "no main.lua")
    files = release_files("v0.10.0")
    files[3].data = 'return { name = "otherplugin" }'
    r = with(files, "another plugin")
    T.eq(r.kind, "content")
    T.eq(r.error, "_meta.lua is not Readwise's")
    r = with({ { path = "koboreadwise.koplugin/main.lua" } }, "only main.lua")
    T.eq(r.kind, "content")
    -- Stamped with another version than the release's tag.
    r = with(release_files("v0.9.5"), "version")
    T.eq(r.kind, "version")
    T.eq(r.found, "v0.9.5")
    files = release_files("v0.10.0")
    files[4].data = "return nil\n"
    r = with(files, "unstamped")
    T.eq(r.kind, "version")
    T.eq(r.found, "no version")
end)

T.case("a failed swap at each step leaves the installed plugin", function()
    -- The first rename (the plugin aside) fails: nothing moved.
    local fs = installed("v0.9.0")
    remember(fs)
    fs:fail("rename", 1, "Device or resource busy")
    local r = update(fs, github())
    T.eq(r.kind, "swap_aside")
    T.eq(r.error, "Device or resource busy")
    unchanged(fs, "aside")
    -- The second (the new one in place) fails: the plugin is put back.
    fs = installed("v0.9.0")
    fs:fail("rename", 2, "Input/output error")
    r = update(fs, github())
    T.eq(r.kind, "swap_in")
    unchanged(fs, "in")
    -- The second fails and putting it back too: the message says where it
    -- is and the work folder with it stays.
    fs = installed("v0.9.0")
    fs:fail("rename", 2, "Input/output error")
    fs:fail("rename", 3, "Read-only file system")
    r = update(fs, github())
    T.eq(r.kind, "swap_lost")
    T.eq(r.error, "Input/output error")
    T.eq(r.back_error, "Read-only file system")
    T.eq(r.path, PLUGIN)
    T.eq(r.old, WORK .. "/old")
    T.eq(fs.mode(PLUGIN), nil)
    T.eq(fs:listing(WORK .. "/old"), INSTALLED, "the installed plugin is in the work folder")
    -- The next update refuses and keeps that copy.
    r = Updater.install(context(fs, github()), Updater.check(context(fs, github())).release)
    T.eq(r.kind, "plugin_missing")
    T.eq(r.old, WORK .. "/old")
    T.eq(fs:listing(WORK .. "/old"), INSTALLED)
end)

T.case("after the swap, a work folder that cannot be deleted stays for the next update", function()
    local fs = installed("v0.9.0")
    fs:fail("remove_tree", 2, "Device or resource busy")
    local r = update(fs, github())
    T.truthy(r.ok)
    T.eq(r.leftover, WORK)
    T.eq(r.cleanup_error, "Device or resource busy")
    T.eq(fs.read(PLUGIN .. "/main.lua"), "-- main v0.10.0")
    T.eq(fs.mode(WORK .. "/old"), "directory")
    r = update(fs, github({ tag = "v0.11.0" }))
    T.truthy(r.ok)
    T.eq(fs.mode(WORK), nil)
    T.eq(fs.read(PLUGIN .. "/main.lua"), "-- main v0.11.0")
end)

T.case("the download cannot be written, closed or its folder made: the plugin stays", function()
    for _, c in ipairs({ { "write_open", 1 }, { "write", 1 }, { "close", 1 }, { "mkdir", 1 }, { "mkdir", 2 } }) do
        local fs = installed("v0.9.0")
        remember(fs)
        fs:fail(c[1], c[2], "No space left on device")
        local r = update(fs, github())
        T.eq(r.kind, c[1] == "mkdir" and "work" or "write", c[1])
        T.eq(r.error, "No space left on device", c[1])
        unchanged(fs, c[1])
    end
end)

T.case("a missing plugin folder or main.lua stops before anything is deleted", function()
    local fs = installed("v0.9.0")
    fs:add_file(WORK .. "/old/main.lua", "-- the only copy")
    fs.nodes[PLUGIN .. "/main.lua"] = nil
    local web = github()
    local r = Updater.install(context(fs, web), Updater.check(context(fs, web)).release)
    T.eq(r.kind, "plugin_missing")
    T.eq(fs.read(WORK .. "/old/main.lua"), "-- the only copy")
end)

T.case("nothing but the API is asked by a check, and the release's other files are never fetched", function()
    local fs = installed("v0.9.0")
    local web = github()
    update(fs, web)
    for _, req in ipairs(web.requests) do
        T.falsy(req.path:find("koboreadwise-extra", 1, true), "another asset was fetched")
    end
end)

T.case("real_fs on a temporary folder: links are deleted, not followed (needs LuaFileSystem)", function()
    local has_lfs, lfs = pcall(require, "lfs")
    if not has_lfs then
        io.write("  (skipped: no LuaFileSystem for this LuaJIT)\n")
        return
    end
    package.preload["libs/libkoreader-lfs"] = package.preload["libs/libkoreader-lfs"] or function() return lfs end
    local fs = Updater.real_fs()
    local base = os.tmpname()
    os.remove(base)
    T.truthy(fs.mkdir(base))
    T.truthy(fs.mkdir(base .. "/keep"))
    local f = assert(fs.write_open(base .. "/keep/file"))
    f:write("kept")
    T.truthy(f:close())
    T.truthy(fs.mkdir(base .. "/work"))
    T.truthy(fs.mkdir(base .. "/work/sub"))
    f = assert(fs.write_open(base .. "/work/sub/x"))
    f:write("x")
    f:close()
    os.execute("ln -s '" .. base .. "/keep' '" .. base .. "/work/link'")
    T.eq(fs.mode(base .. "/work/sub"), "directory")
    T.eq(fs.mode(base .. "/work/sub/x"), "file")
    T.eq(fs.read(base .. "/work/sub/x", 10), "x")
    T.truthy(fs.rename(base .. "/work/sub", base .. "/work/moved"))
    T.eq(fs.mode(base .. "/work/moved/x"), "file")
    local ok, err = fs.rename(base .. "/nothing", base .. "/else")
    T.falsy(ok)
    T.truthy(err)
    T.truthy(fs.remove_tree(base .. "/work"))
    T.eq(fs.mode(base .. "/work"), nil)
    T.eq(fs.read(base .. "/keep/file"), "kept", "the link's target is untouched")
    T.truthy(fs.remove_tree(base .. "/work"), "nothing to delete is fine")
    fs.sync()
    fs.sync_dir(base)
    T.truthy(fs.remove_tree(base))
    T.eq(fs.mode(base), nil)
end)

T.case("without KOReader's unzip, listing and unpacking say so instead of raising", function()
    local saved_loaded = package.loaded["ffi/archiver"]
    local saved_preload = package.preload["ffi/archiver"]
    package.loaded["ffi/archiver"] = nil
    package.preload["ffi/archiver"] = function() error("libarchive.so.13: cannot open shared object file") end
    local listed, lerr = Updater.list_zip("/nowhere/koboreadwise.koplugin.zip")
    package.loaded["ffi/archiver"] = nil
    local ok, err = Updater.extract_zip("/nowhere/koboreadwise.koplugin.zip", "/nowhere/unpacked")
    package.loaded["ffi/archiver"] = saved_loaded
    package.preload["ffi/archiver"] = saved_preload
    T.eq(listed, nil)
    T.eq(ok, nil)
    for _, e in ipairs({ lerr, err }) do
        T.truthy(e:find("KOReader's unzip cannot be loaded", 1, true), e)
        T.truthy(e:find("libarchive.so.13", 1, true), e)
    end
end)
