-- The real readwise.io from the real KOReader, with a token that is not
-- one: the name resolves, the certificate checks out against KOReader's
-- own CA bundle, and Readwise's refusal is told as a refused token.
-- Needs the network. Sends nothing of the owner's.
-- bench: timeout=90
local B = ...
local UIManager = require("ui/uimanager")
local p = B.plugin("koboreadwise")
local entries = {}
p:addToMainMenu(entries)
entries.koboreadwise.sub_item_table_func()
local settings = p.shared.settings
B.eq(settings:get("api_base"), "https://readwise.io")
B.eq(settings:get("cafile"), nil, "KOReader's own CA bundle is used")
assert(settings:set("token", "not-a-real-token-from-the-bench"))
require("koboreadwise.menu").check_token(p)
local top = UIManager._window_stack[#UIManager._window_stack].widget
B.fact("said", top.text)
B.check(top.text:find("did not accept the access token", 1, true), "Readwise refused the token: " .. tostring(top.text))
B.fact("cafile", require("koboreadwise.verified_tls").find_cafile(require("ssl")))
