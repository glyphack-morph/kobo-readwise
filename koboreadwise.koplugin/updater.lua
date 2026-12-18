--[[
Self-update from GitHub, the logic without the dialogs (update_ui.lua has
those). Runs only when the owner taps Readwise > Update: nothing here runs at
plugin start or in the background.

check(): asks GitHub's API for the releases of the repository (the
newest 20, JSON with tag_name and the assets of each), keeps those that
can be installed (the plugin zip and its checksum file among the assets),
reads the installed version from version.lua in the plugin folder and
picks the version offered (offered()) to compare with it. When those 20
hold no release, only test versions, it also asks for GitHub's latest
release (releases/latest), so a release can always be offered and
installed.

A tag with a pre-release part (v0.14.0-pdf.2) is a test version, built
from a feature branch; a tag without one (v0.13.0) a release. The tag
alone says which (is_test()). The offered version is the newest release;
on a device with a test version installed, also the test versions of the
same line (pdf) count, so it gets the next one and then the release that
follows. Any other version from the list can be installed too.

install(): first removes what an earlier update that did not finish left
behind, then downloads the checksum file and the zip into a work folder
next to the plugins folder (the same file system), checks the SHA-256 of
the zip, unpacks it with KOReader's own unzip (ffi/archiver, libarchive)
after checking every entry, checks that it is this plugin with the
version of the release, and only then swaps: the installed folder is
renamed into the work folder, the new one renamed into its place, and the
work folder with the old plugin deleted. Until the first rename the
installed plugin is not touched, so any failure before it leaves it as it
was; when the second rename fails the first is undone.

Every download is HTTPS with the certificate and the host name checked
(https.lua, verified_tls.lua), and goes only to GitHub's hosts on
port 443, also after a redirect.

The release workflow (.github/workflows/release.yml) stamps the tag into
version.lua of the zip (return "v0.10.0") and publishes the SHA-256 of
the zip as koboreadwise.koplugin.zip.sha256. A source checkout has
return nil there: a development build, which cannot be compared.

Everything outside comes in through `ctx`, so tests can pass fakes:
  net         { socket, ssl }
  fs          file operations, see Updater.real_fs
  sha256()    a new SHA-256: feed(chunk) for each piece, feed() gives
              the hex digest (KOReader's ffi/sha2)
  list(zip)   the entries of the zip ({ path, mode, size } each), or nil
              and the error; install() checks them before extract runs
  extract(zip, dest)  unpacks the zip into dest: true, or nil and the error
  plugin_dir  the plugin folder (relative to cwd, as KOReader gives it, or
              absolute)
  cwd         the working directory, for a relative plugin_dir
  cafile      the CA bundle, for tests (default: the one KOReader uses)
]]

local Https = require("koboreadwise.https")
local codec = require("koboreadwise.jsoncodec")

local Updater = {}

Updater.REPO = "glyphack-morph/kobo-readwise"
Updater.API_URL = "https://api.github.com/repos/" .. Updater.REPO .. "/releases?per_page=20"
Updater.LATEST_URL = "https://api.github.com/repos/" .. Updater.REPO .. "/releases/latest"
-- The plugin's folder in the zip and on the device, the zip and its
-- checksum file among the release assets.
Updater.FOLDER = "koboreadwise.koplugin"
Updater.ZIP = "koboreadwise.koplugin.zip"
Updater.SUM = "koboreadwise.koplugin.zip.sha256"
-- The work folder, next to the plugins folder.
Updater.WORK = "koboreadwise-update"

-- Limits: the API answer, the checksum file, the zip, what the zip may
-- unpack to and how many entries it may hold.
Updater.MAX_JSON_BYTES = 1024 * 1024
Updater.MAX_SUM_BYTES = 4096
Updater.MAX_ZIP_BYTES = 30 * 1024 * 1024
Updater.MAX_UNPACKED_BYTES = 100 * 1024 * 1024
Updater.MAX_ENTRIES = 5000
-- Seconds each request of the check may take, and the download of the
-- zip.
Updater.CHECK_DEADLINE = 60
Updater.DOWNLOAD_DEADLINE = 600

-- Where downloads may come from: GitHub's API, github.com (the asset
-- links) and the hosts its downloads redirect to, https on port 443 only.
Updater.POLICY = {
    hosts = {
        ["api.github.com"] = true,
        ["github.com"] = true,
        ["objects.githubusercontent.com"] = true,
        ["release-assets.githubusercontent.com"] = true,
    },
    ports = { [443] = true },
}

local failure = Https.failure

-- Versions.

--[[
A version like v0.10.0 or 1.2 or v1.0.0-rc1 as { nums = { 0, 10, 0 },
pre = "rc1" or nil }; nil for anything else.
]]
function Updater.parse_version(text)
    if type(text) ~= "string" then
        return nil
    end
    local core, rest = text:match("^v?(%d[%d%.]*)(.*)$")
    if not core or core:find("%.%.") or core:sub(-1) == "." then
        return nil
    end
    local pre
    if rest ~= "" then
        pre = rest:match("^%-([%w%.%-]+)$")
        if not pre then
            return nil
        end
    end
    local nums = {}
    for n in core:gmatch("%d+") do
        nums[#nums + 1] = tonumber(n)
    end
    return { nums = nums, pre = pre }
end

local function compare_pre(a, b)
    if a == b then
        return 0
    end
    if not a then
        return 1
    end
    if not b then
        return -1
    end
    local ai, bi = {}, {}
    for p in a:gmatch("[^%.]+") do
        ai[#ai + 1] = p
    end
    for p in b:gmatch("[^%.]+") do
        bi[#bi + 1] = p
    end
    for i = 1, math.max(#ai, #bi) do
        local x, y = ai[i], bi[i]
        if not x then
            return -1
        end
        if not y then
            return 1
        end
        local nx, ny = tonumber(x), tonumber(y)
        if nx and ny then
            if nx ~= ny then
                return nx < ny and -1 or 1
            end
        elseif x ~= y then
            return x < y and -1 or 1
        end
    end
    return 0
end

-- -1, 0 or 1 as version a is older than, the same as or newer than b;
-- nil when either is not a version. A pre-release comes before its
-- release: v1.0.0-rc1 < v1.0.0.
function Updater.compare(a, b)
    local pa, pb = Updater.parse_version(a), Updater.parse_version(b)
    if not (pa and pb) then
        return nil
    end
    for i = 1, math.max(#pa.nums, #pb.nums) do
        local x, y = pa.nums[i] or 0, pb.nums[i] or 0
        if x ~= y then
            return x < y and -1 or 1
        end
    end
    return compare_pre(pa.pre, pb.pre)
end

-- The line of a test version: its pre-release part without a trailing
-- .<digits> (pdf for v0.14.0-pdf.2). nil for a release and for anything
-- that is not a version.
function Updater.line(tag)
    local v = Updater.parse_version(tag)
    return v and v.pre and (v.pre:gsub("%.%d+$", "")) or nil
end

-- True for a test version: a tag with a pre-release part.
function Updater.is_test(tag)
    return Updater.line(tag) ~= nil
end

-- True for a tag a version can be: letters, digits and . - + _, at most
-- 64 of them.
local function valid_tag(tag)
    return type(tag) == "string" and #tag <= 64 and tag:match("^[%w%.%-%+_]+$") ~= nil
end

-- The version stamped into a version.lua (comment lines, then return
-- "v0.10.0"), or nil for a development build (return nil) and anything
-- that is not a stamp.
function Updater.read_stamp(text)
    if type(text) ~= "string" then
        return nil
    end
    local value = ("\n" .. text):gsub("\n%s*%-%-[^\n]*", ""):match('^%s*return%s+"([^"]*)"%s*$')
    return valid_tag(value) and value or nil
end

-- The version stamped in a plugin folder, nil for a development build.
local function stamp_of(fs, dir)
    return Updater.read_stamp(fs.read(dir .. "/version.lua", 4096))
end

-- URLs and the release.

-- True when a URL, as Https.parse_url splits it, may be fetched: a
-- host and a port of the POLICY. Else false and why. Https.get asks it
-- for every URL and redirect.
function Updater.allowed(target)
    if not Updater.POLICY.hosts[target.host] then
        return false, target.host .. " is not GitHub"
    end
    if not Updater.POLICY.ports[target.port] then
        return false, "port " .. target.port
    end
    return true
end

-- The same for a URL as text, which must be https.
function Updater.allowed_url(url)
    local target, why = Https.parse_url(url)
    if not target then
        return false, why
    end
    return Updater.allowed(target)
end

--[[
Checks one release of GitHub's answer (decoded JSON): whether it can be
installed. Returns { tag, zip = { url, size }, sum = { url, size } }, or
nil, a failure kind and details: bad_json (not a release, or no usable
tag), no_release (a draft), no_zip, no_checksum, bad_url (an asset link
that is not on GitHub), too_large (the zip is over MAX_ZIP_BYTES). The tag
comes along with the failures after bad_json.
]]
function Updater.parse_release(doc)
    if type(doc) ~= "table" then
        return nil, "bad_json", "a release that is not an object"
    end
    local tag = doc.tag_name
    if not valid_tag(tag) then
        return nil, "bad_json", "the release has no usable tag"
    end
    if doc.draft == true then
        return nil, "no_release", "a draft", tag
    end
    local assets = type(doc.assets) == "table" and doc.assets or {}
    local zip, sum
    for _, a in ipairs(assets) do
        if type(a) == "table" and type(a.browser_download_url) == "string" and a.browser_download_url ~= "" then
            if a.name == Updater.ZIP then
                zip = { url = a.browser_download_url, size = tonumber(a.size) }
            elseif a.name == Updater.SUM then
                sum = { url = a.browser_download_url, size = tonumber(a.size) }
            end
        end
    end
    if not zip then
        return nil, "no_zip", Updater.ZIP, tag
    end
    if not sum then
        return nil, "no_checksum", Updater.SUM, tag
    end
    for _, asset in ipairs({ zip, sum }) do
        local ok, why = Updater.allowed_url(asset.url)
        if not ok then
            return nil, "bad_url", why, tag
        end
    end
    if zip.size and zip.size > Updater.MAX_ZIP_BYTES then
        return nil, "too_large", tostring(zip.size), tag
    end
    return { tag = tag, zip = zip, sum = sum }
end

--[[
Reads GitHub's list of releases: the ones that can be installed (see
parse_release), in GitHub's order (newest first); the others are left
out. When none can be installed the list is empty and comes with a
failure kind, details and tag that say why: no_release when it lists
none, else the failure of the first one, so the message names it. nil,
bad_json and details when the answer is not a list.
]]
function Updater.parse_releases(text)
    local doc = codec.decode(text or "")
    if type(doc) ~= "table" then
        return nil, "bad_json", "the answer is not JSON"
    end
    for k in pairs(doc) do
        if type(k) ~= "number" then
            return nil, "bad_json", "the answer is not a list of releases"
        end
    end
    local releases, first = {}, nil
    for _, item in ipairs(doc) do
        local release, kind, err, tag = Updater.parse_release(item)
        if release then
            releases[#releases + 1] = release
        else
            first = first or { kind, err, tag }
        end
    end
    if #releases > 0 then
        return releases
    end
    if first then
        return releases, first[1], first[2], first[3]
    end
    return releases, "no_release", "GitHub lists no release"
end

-- The version a device with `installed` is offered (nil: none): the
-- newest by compare() of the releases and, when a test version is
-- installed, the test versions of its line.
function Updater.offered(releases, installed)
    local line = Updater.line(installed)
    local best
    for _, r in ipairs(releases) do
        local l = Updater.line(r.tag)
        if Updater.parse_version(r.tag) and (l == nil or l == line)
            and (not best or Updater.compare(r.tag, best.tag) > 0) then
            best = r
        end
    end
    return best
end

-- The SHA-256 in a checksum file as sha256sum and shasum write it (hex,
-- then the file name), or as the hex alone. nil when there is none or it
-- names another file.
function Updater.parse_checksum(text)
    if type(text) ~= "string" then
        return nil
    end
    local hex, name = text:match("^%s*(%x+)%s*%*?([^%s]*)")
    if not hex or #hex ~= 64 then
        return nil
    end
    if name ~= "" and name ~= Updater.ZIP then
        return nil
    end
    return hex:lower()
end

-- The entries of the zip, before anything is unpacked: { path, mode,
-- size } each. Everything must sit in koboreadwise.koplugin/, be a file or a
-- folder (no links), have no empty, . or .. part, come once, and the
-- whole must stay within the limits. Returns true, or nil and why.
function Updater.check_entries(entries)
    if #entries == 0 then
        return nil, "the archive is empty"
    end
    if #entries > Updater.MAX_ENTRIES then
        return nil, "more than " .. Updater.MAX_ENTRIES .. " entries"
    end
    local total = 0
    local seen = {}
    for _, e in ipairs(entries) do
        local path = e.path
        if type(path) ~= "string" or path == "" or path:find("[%c\\]") then
            return nil, "an entry with a bad name"
        end
        path = path:gsub("/$", "")
        if seen[path] then
            return nil, "an entry twice: " .. path
        end
        seen[path] = true
        if path:sub(1, 1) == "/" then
            return nil, "an absolute path: " .. path
        end
        local first
        for part in (path .. "/"):gmatch("([^/]*)/") do
            if part == "" or part == "." or part == ".." then
                return nil, "a path that leaves its folder: " .. path
            end
            first = first or part
        end
        if first ~= Updater.FOLDER then
            return nil, "a file outside " .. Updater.FOLDER .. ": " .. path
        end
        if e.mode ~= "file" and e.mode ~= "directory" then
            return nil, "not a file or folder (" .. tostring(e.mode) .. "): " .. path
        end
        total = total + math.max(0, tonumber(e.size) or 0)
    end
    if total > Updater.MAX_UNPACKED_BYTES then
        return nil, "it unpacks to more than " .. Updater.MAX_UNPACKED_BYTES .. " bytes"
    end
    return true
end

--[[
The folders of an update, from the plugin folder: { plugin, plugins,
work, download, unpacked, new, old }, all absolute. nil and why when the
plugin is not a .koplugin folder inside a folder named plugins (so a
source checkout never replaces itself).
]]
function Updater.paths(plugin_dir, cwd)
    if type(plugin_dir) ~= "string" or plugin_dir == "" then
        return nil, "the plugin folder is unknown"
    end
    local dir = plugin_dir
    if dir:sub(1, 1) ~= "/" then
        if type(cwd) ~= "string" or cwd:sub(1, 1) ~= "/" then
            return nil, "the plugin folder is relative and the working folder unknown"
        end
        dir = cwd:gsub("/+$", "") .. "/" .. dir:gsub("^%./", "")
    end
    dir = dir:gsub("/+$", "")
    local plugins, name = dir:match("^(.*)/([^/]+)$")
    if not plugins or not name:match("%.koplugin$") then
        return nil, dir .. " is not a .koplugin folder"
    end
    local parent, plugins_name = plugins:match("^(.*)/([^/]+)$")
    if plugins_name ~= "plugins" then
        return nil, dir .. " is not in a plugins folder"
    end
    local work = parent .. "/" .. Updater.WORK
    return {
        plugin = dir,
        plugins = plugins,
        work = work,
        download = work .. "/" .. Updater.ZIP,
        unpacked = work .. "/unpacked",
        new = work .. "/unpacked/" .. Updater.FOLDER,
        old = work .. "/old",
    }
end

-- Seconds since 1970 of an HTTP date (Thu, 10 Dec 2026 13:12:00 GMT),
-- nil when it is not one.
local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }
function Updater.http_date(text)
    if type(text) ~= "string" then
        return nil
    end
    local d, mon, y, h, mi, s = text:match("^%a+, (%d%d?) (%a%a%a) (%d%d%d%d) (%d%d):(%d%d):(%d%d) GMT$")
    local m = MONTHS[mon or ""]
    if not m then
        return nil
    end
    y, m, d = tonumber(y), m, tonumber(d)
    -- Days from 1970-01-01 to the date (the proleptic Gregorian calendar).
    if m <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
end

-- Seconds until GitHub takes requests again after its limit for requests
-- without an account, from Retry-After or from X-RateLimit-Reset and the
-- answer's Date (the device's clock may be wrong). nil when unknown.
function Updater.rate_limit_wait(headers)
    headers = headers or {}
    local after = tonumber(headers["retry-after"])
    if after and after >= 0 then
        return after
    end
    local reset = tonumber(headers["x-ratelimit-reset"])
    local now = Updater.http_date(headers["date"])
    if reset and now then
        return math.max(0, reset - now)
    end
    return nil
end

-- A failed request as an update failure, at `stage` (check, checksum or
-- download).
local function net_failure(r, stage)
    if r.kind == "status" then
        local h = r.headers or {}
        if r.status == 429 or (r.status == 403 and h["x-ratelimit-remaining"] == "0") then
            return failure("rate_limited", { stage = stage, wait = Updater.rate_limit_wait(h), status = r.status })
        end
        if r.status == 404 and stage == "check" then
            return failure("no_release", { stage = stage, status = r.status })
        end
    end
    return failure(r.kind, { stage = stage, error = r.error, status = r.status, url = r.url, limit = r.limit })
end

local function get(ctx, fields)
    fields.net = ctx.net
    fields.allow = Updater.allowed
    fields.cafile = ctx.cafile
    return Https.get(fields)
end

--[[
Asks GitHub for the releases and compares the one offered with the
installed version. When the list holds no release (only test versions),
GitHub's latest release is asked for too and comes last in the list. Returns { ok = true, releases (every one that can be
installed, see parse_releases), release (the one offered, see offered()),
installed (nil for a development build), relation } where relation is
"older" (an update is there), "same", "newer" (the installed one is newer,
a development build or a release not yet published) or "unknown" (no
version to compare: a development build, or a tag that is not a
version). Or a failure { ok = false, kind, ... }: the kinds of
Https.get, rate_limited (wait = seconds or nil), no_release (also when
none is offered), not_plugins, and those of parse_releases.
]]
function Updater.check(ctx)
    local paths, why = Updater.paths(ctx.plugin_dir, ctx.cwd)
    if not paths then
        return failure("not_plugins", { error = why })
    end
    local function ask(url)
        return get(ctx, {
            url = url,
            accept = "application/vnd.github+json",
            max_bytes = Updater.MAX_JSON_BYTES,
            deadline = Updater.CHECK_DEADLINE,
        })
    end
    local r = ask(Updater.API_URL)
    if not r.ok then
        return net_failure(r, "check")
    end
    local releases, kind, err, tag = Updater.parse_releases(r.body)
    if not releases then
        return failure(kind, { stage = "check", error = err, tag = tag })
    end
    -- Test versions can fill the whole list; the latest release is older
    -- than all of them. A 404 means there is no release.
    local has_release = false
    for _, rel in ipairs(releases) do
        has_release = has_release or not Updater.is_test(rel.tag)
    end
    if not has_release then
        local latest = ask(Updater.LATEST_URL)
        if latest.ok then
            local release = Updater.parse_release(codec.decode(latest.body or ""))
            if release and not Updater.is_test(release.tag) then
                releases[#releases + 1] = release
            end
        elseif not (latest.kind == "status" and latest.status == 404) then
            return net_failure(latest, "check")
        end
    end
    if #releases == 0 then
        return failure(kind, { stage = "check", error = err, tag = tag })
    end
    local installed = stamp_of(ctx.fs, paths.plugin)
    local release = Updater.offered(releases, installed)
    if not release then
        return failure("no_release", { stage = "check", error = "no release to offer" })
    end
    local relation
    local order = Updater.compare(installed, release.tag)
    if order == nil then
        relation = "unknown"
    elseif order < 0 then
        relation = "older"
    elseif order == 0 then
        relation = "same"
    else
        relation = "newer"
    end
    return { ok = true, releases = releases, release = release, installed = installed, relation = relation }
end

-- Checks the unpacked folder: this plugin (main.lua, and _meta.lua with
-- name "koboreadwise") stamped with the release's tag. Returns true, or nil,
-- a kind (content or version) and details.
function Updater.check_folder(fs, dir, tag)
    if fs.mode(dir) ~= "directory" then
        return nil, "content", "no " .. Updater.FOLDER .. " folder"
    end
    if fs.mode(dir .. "/main.lua") ~= "file" then
        return nil, "content", "no main.lua"
    end
    local meta = fs.mode(dir .. "/_meta.lua") == "file" and fs.read(dir .. "/_meta.lua", 65536)
    if not meta then
        return nil, "content", "no _meta.lua"
    end
    if not meta:find('name%s*=%s*"koboreadwise"') then
        return nil, "content", "_meta.lua is not Readwise's"
    end
    local stamp = stamp_of(fs, dir)
    if stamp ~= tag then
        return nil, "version", stamp or "no version"
    end
    return true
end

-- Downloads, checks, unpacks and swaps, in the work folder made by
-- install().
local function fetch_and_swap(ctx, release, paths, report)
    local fs = ctx.fs
    local sum = get(ctx, { url = release.sum.url, max_bytes = Updater.MAX_SUM_BYTES, deadline = Updater.CHECK_DEADLINE })
    if not sum.ok then
        return net_failure(sum, "checksum")
    end
    local expected = Updater.parse_checksum(sum.body)
    if not expected then
        return failure("bad_checksum", { stage = "checksum" })
    end

    report("download")
    local file, ferr = fs.write_open(paths.download)
    if not file then
        return failure("write", { stage = "download", error = tostring(ferr), path = paths.download })
    end
    local hash = ctx.sha256()
    local r = get(ctx, {
        url = release.zip.url,
        max_bytes = Updater.MAX_ZIP_BYTES,
        deadline = Updater.DOWNLOAD_DEADLINE,
        sink = function(chunk)
            local ok, werr = file:write(chunk)
            if not ok then
                return nil, werr
            end
            hash(chunk)
            return true
        end,
        progress = function(bytes, total) report("download", bytes, total) end,
    })
    local closed, cerr = file:close()
    if not r.ok then
        if r.kind == "sink" then
            return failure("write", { stage = "download", error = r.error, path = paths.download })
        end
        return net_failure(r, "download")
    end
    if not closed then
        return failure("write", { stage = "download", error = tostring(cerr), path = paths.download })
    end
    local got = hash()
    if got ~= expected then
        return failure("checksum", { stage = "download", expected = expected, got = got, bytes = r.bytes })
    end

    report("unpack")
    local ok, err = fs.mkdir(paths.unpacked)
    if not ok then
        return failure("work", { stage = "unpack", error = tostring(err), path = paths.unpacked })
    end
    local entries, lerr = ctx.list(paths.download)
    if not entries then
        return failure("unpack", { stage = "unpack", error = tostring(lerr) })
    end
    local fine, why = Updater.check_entries(entries)
    if not fine then
        return failure("content", { stage = "unpack", error = why })
    end
    local unpacked, uerr = ctx.extract(paths.download, paths.unpacked)
    if not unpacked then
        return failure("unpack", { stage = "unpack", error = tostring(uerr) })
    end
    local good, kind, detail = Updater.check_folder(fs, paths.new, release.tag)
    if not good then
        return failure(kind, { stage = "unpack", error = detail, found = kind == "version" and detail or nil })
    end

    -- The swap. The new files go to storage first, so a power cut after
    -- it does not leave a half written plugin in place.
    fs.sync()
    ok, err = fs.rename(paths.plugin, paths.old)
    if not ok then
        return failure("swap_aside", { stage = "swap", error = tostring(err), path = paths.plugin })
    end
    ok, err = fs.rename(paths.new, paths.plugin)
    if not ok then
        local back, berr = fs.rename(paths.old, paths.plugin)
        if back then
            return failure("swap_in", { stage = "swap", error = tostring(err), path = paths.plugin })
        end
        return failure("swap_lost", { stage = "swap", error = tostring(err), back_error = tostring(berr),
            path = paths.plugin, old = paths.old })
    end
    fs.sync_dir(paths.plugins)
    local cleaned, clean_err = fs.remove_tree(paths.work)
    return { ok = true, tag = release.tag, leftover = not cleaned and paths.work or nil,
        cleanup_error = not cleaned and tostring(clean_err) or nil }
end

--[[
Installs a release from check() (the one offered or any of its list): see the top of this file. report(stage,
bytes, total), when given, hears what comes next: "download" (the zip),
again with bytes and total (nil when unknown) as it comes in, and
"unpack" (unpacking, checking and swapping). Returns { ok = true, tag,
leftover (the work folder when it could not be deleted; the next update
deletes it) }, or a failure { ok = false, kind, stage, error, ... }: the
kinds of Https.get, rate_limited, not_plugins, plugin_missing (the
installed folder is gone, `old` says where an earlier update left it),
cleanup (leftovers could not be deleted), work (no work folder),
bad_checksum (the checksum file holds none), write (the download could
not be saved), checksum (the zip does not match), unpack, content (not
this plugin, or entries it must not have), version (another version than
the release's: found), swap_aside, swap_in (the installed folder was put
back), swap_lost (neither folder in place: old says where the installed
one is). For every kind but swap_lost the installed plugin is as it was.
]]
function Updater.install(ctx, release, report)
    local paths, why = Updater.paths(ctx.plugin_dir, ctx.cwd)
    if not paths then
        return failure("not_plugins", { error = why })
    end
    local fs = ctx.fs
    if fs.mode(paths.plugin) ~= "directory" or fs.mode(paths.plugin .. "/main.lua") ~= "file" then
        -- An earlier update lost the folder in its swap: its copy is in
        -- the work folder, which must not be deleted now.
        return failure("plugin_missing", { path = paths.plugin, old = paths.old })
    end
    local ok, err = fs.remove_tree(paths.work)
    if not ok then
        return failure("cleanup", { error = tostring(err), path = paths.work })
    end
    ok, err = fs.mkdir(paths.work)
    if not ok then
        return failure("work", { error = tostring(err), path = paths.work })
    end
    local result = fetch_and_swap(ctx, release, paths, report or function() end)
    if not result.ok and result.kind ~= "swap_lost" then
        -- Best effort; whatever stays is deleted by the next update.
        fs.remove_tree(paths.work)
    end
    return result
end

-- File operations.

--[[
The file operations install() uses, on the real file system:
  mode(path)          "file", "directory" or nil (follows links)
  mkdir(path)         true, or nil and an error
  rename(from, to)    true, or nil and an error
  remove_tree(path)   deletes a file or a folder with everything in it,
                      links themselves and not what they point to; true
                      also when there is nothing, else nil and an error
  write_open(path)    a file opened for writing (io.open)
  read(path, max)     at most max bytes of a file, or nil
  sync()              everything written goes to storage
  sync_dir(path)      a folder's entries go to storage
]]
function Updater.real_fs()
    local lfs = require("libs/libkoreader-lfs")
    local link_attributes = lfs.symlinkattributes or lfs.attributes
    -- lfs.mkdir and os.rename already return true, or nil and an error.
    local fs = { mkdir = lfs.mkdir, rename = os.rename }
    function fs.mode(path)
        return lfs.attributes(path, "mode")
    end
    local function remove_tree(path)
        local mode = link_attributes(path, "mode")
        if not mode then
            return true
        end
        if mode == "directory" then
            local ok, iter, dir_obj = pcall(lfs.dir, path)
            if not ok then
                return nil, tostring(iter)
            end
            local names = {}
            for name in iter, dir_obj do
                if name ~= "." and name ~= ".." then
                    names[#names + 1] = name
                end
            end
            for _, name in ipairs(names) do
                local rok, rerr = remove_tree(path .. "/" .. name)
                if not rok then
                    return nil, rerr
                end
            end
        end
        return os.remove(path)
    end
    fs.remove_tree = remove_tree
    function fs.write_open(path)
        return io.open(path, "wb")
    end
    function fs.read(path, max)
        local f = io.open(path, "rb")
        if not f then
            return nil
        end
        local data = f:read(max or "*a")
        f:close()
        return data
    end
    function fs.sync()
        pcall(function()
            local ffi = require("ffi")
            pcall(ffi.cdef, "void sync(void);")
            ffi.C.sync()
        end)
    end
    -- In a pcall with the require: the swap is done by now, and a
    -- KOReader without this must not turn it into a failure.
    function fs.sync_dir(path)
        pcall(function() require("ffi/util").fsyncDirectory(path) end)
    end
    return fs
end

-- The zip opened with KOReader's unzip (ffi/archiver, libarchive), or nil
-- and why.
local function open_zip(zip)
    local loaded, Archiver = pcall(require, "ffi/archiver")
    if not loaded then
        return nil, "KOReader's unzip cannot be loaded: " .. tostring(Archiver)
    end
    local arc = Archiver.Reader:new()
    if not arc:open(zip) then
        return nil, arc.err or "the zip cannot be opened"
    end
    return arc
end

-- ctx.list: the entries of the zip, { path, mode, size } each, or nil and
-- the error.
function Updater.list_zip(zip)
    local arc, err = open_zip(zip)
    if not arc then
        return nil, err
    end
    local entries = {}
    for entry in arc:iterate() do
        entries[#entries + 1] = { path = entry.path, mode = entry.mode, size = tonumber(entry.size) }
    end
    err = arc.err
    arc:close()
    if err then
        return nil, err
    end
    return entries
end

-- ctx.extract: unpacks every entry of the zip to dest/<its path>. Runs
-- only after its entries passed check_entries. Returns true, or nil and
-- the error.
function Updater.extract_zip(zip, dest)
    local arc, err = open_zip(zip)
    if not arc then
        return nil, err
    end
    for entry in arc:iterate() do
        if not arc:extractToPath(entry.path, dest .. "/" .. entry.path) then
            err = arc.err or ("cannot unpack " .. entry.path)
            break
        end
    end
    err = err or arc.err
    arc:close()
    if err then
        return nil, err
    end
    return true
end

return Updater
