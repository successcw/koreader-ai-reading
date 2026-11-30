-- Sends the current page and reading position to the iPhone companion.
--
-- Based on the hotspot-only version of 2026-11-22 (08e3576), which was stable.
-- Only one thing is added: when the Kindle is on another Wi-Fi network than
-- the iPhone hotspot, it finds the phone on that network.
--   * iPhone hotspot (Kindle address 172.20.10.x): always post to the phone at
--     172.20.10.1, exactly as before.
--   * Any other Wi-Fi: post to the address that last worked on that network;
--     if there is none or it fails, ask the phone with one UDP broadcast.
-- The phone app also sends a small "wake" packet when it comes to the
-- foreground, so the Kindle sends the current page without waiting.
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local Device = require("device")
local screen = Device.screen
local http = require("socket.http")
local ltn12 = require("ltn12")
local NetworkMgr = require("ui/network/manager")
local socketutil = require("socketutil")
local socket = require("socket")

-- KOReader's socketutil resets socket.http.TIMEOUT to 60s. Set it around
-- this request explicitly so an unreachable phone never freezes the UI.
local REQUEST_BLOCK_TIMEOUT = 1
local REQUEST_TOTAL_TIMEOUT = 3
local RETRY_SECONDS = 10
local WIFI_RESTORE_COOLDOWN = 30   -- never ask KOReader to restore Wi-Fi more often
local HOTSPOT_NET = "172.20.10"
local HOTSPOT_PHONE = "172.20.10.1"
local DISCOVERY_PORT = 8791
local DISCOVERY_REQUEST = "READING_COMPANION_DISCOVER_V1"
local WAKE_PORT = 8792
local WAKE_REQUEST = "READING_COMPANION_WAKE_V1"

local AiBridge = WidgetContainer:extend{
    name = "ai_bridge",
    is_doc_only = true,
}

local function loadConfig(path)
    local ok, config = pcall(dofile, (path or ".") .. "/config.lua")
    if ok and type(config) == "table" then return config end
    return {
        url = "http://172.20.10.1:8790/context",
        token = "change-me",
        max_chars = 4000,
    }
end

local function encode(value)
    local ok, json = pcall(require, "json")
    if not ok then
        ok, json = pcall(require, "rapidjson")
    end
    if ok and json and json.encode then
        return json.encode(value)
    end
    return nil
end

-- "192.168.1.23" -> "192.168.1"
local function netOf(ip)
    return type(ip) == "string" and ip:match("^(%d+%.%d+%.%d+)%.%d+$") or nil
end

-- Cut to at most n bytes without splitting a UTF-8 character: a broken
-- character makes the phone reject the whole page as invalid JSON.
local function utf8Cut(text, n)
    if #text <= n then return text end
    local cut = n
    while cut > 0 do
        local byte = text:byte(cut + 1)
        if not byte or byte < 0x80 or byte >= 0xC0 then break end
        cut = cut - 1
    end
    return text:sub(1, cut)
end

local function hostOf(url)
    return type(url) == "string" and url:match("^http://([%d%.]+)[:/]") or nil
end

-- The Kindle's own Wi-Fi address, or nil. Connecting a UDP socket only picks
-- a route; nothing is sent.
local function localIP()
    local ip
    pcall(function()
        local udp = socket.udp()
        udp:setpeername("192.0.2.1", 9)
        ip = udp:getsockname()
        udp:close()
    end)
    if netOf(ip) and ip ~= "0.0.0.0" and not ip:match("^127%.") then return ip end
    return nil
end

function AiBridge:init()
    self.config = loadConfig(self.path)
    self.port = tonumber(type(self.config.url) == "string" and self.config.url:match("^http://[^/:]+:(%d+)") or nil) or 8790
    self.last_sent = 0
    self.retry_scheduled = false
    self.retry_generation = 0
    self.suspended = false
    self.home = {}          -- network ("192.168.1") -> url that last worked there
    self.discovering = false
    self.discover_generation = 0
    self.closed = false
    self.pending_page = nil
    self.trailing_scheduled = false
    self.last_restore = 0
    self.wake_socket = nil
    self.wake_generation = 0
    pcall(function()
        local DataStorage = require("datastorage")
        local LuaSettings = require("luasettings")
        self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/ai_bridge.lua")
        local saved = self.settings:readSetting("home")
        if type(saved) == "table" then self.home = saved end
    end)
    -- Seed with the address written in config.lua, if it is not the hotspot.
    local host = hostOf(self.config.url)
    local net = netOf(host)
    if net and net ~= HOTSPOT_NET and not self.home[net] then
        self.home[net] = self.config.url
    end
end

function AiBridge:saveHome(net, url)
    if self.home[net] == url then return end
    self.home[net] = url
    pcall(function()
        if self.settings then
            self.settings:saveSetting("home", self.home)
            self.settings:flush()
        end
    end)
end

function AiBridge:onReaderReady()
    self.suspended = false
    self:startWakeListener()
    self:scheduleSend()
end

function AiBridge:stopTimers()
    self.retry_generation = (self.retry_generation or 0) + 1
    self.retry_scheduled = false
    self.discover_generation = (self.discover_generation or 0) + 1
    self:stopWakeListener()
end

function AiBridge:onSuspend()
    self.suspended = true
    self:stopTimers()
end

function AiBridge:onResume()
    self.suspended = false
    self:startWakeListener()
    -- Give the Kindle a moment to bring Wi-Fi back by itself first.
    UIManager:scheduleIn(2, function()
        if not self.suspended and not self.closed then self:scheduleSend(nil, true) end
    end)
end

function AiBridge:onNetworkConnected()
    logger.info("ai_bridge: network connected")
    self:scheduleSend(nil, true)
end

function AiBridge:onNetworkDisconnected()
    logger.info("ai_bridge: network disconnected, will retry")
    self:scheduleRetry()
end

function AiBridge:onCloseDocument()
    self.closed = true
    self:stopTimers()
end

-- ---------------------------------------------------------------- wake packets

function AiBridge:startWakeListener()
    if self.suspended or self.wake_socket then return end
    if self.closed then return end
    local udp = socket.udp()
    if not udp then return end
    -- LuaSocket reports errors by return value, not by raising.
    local ok, bound = pcall(function()
        pcall(function() udp:setoption("reuseaddr", true) end)
        local res = udp:setsockname("*", WAKE_PORT)
        udp:settimeout(0)
        return res
    end)
    if not ok or not bound then
        logger.warn("ai_bridge: wake listener not started", tostring(bound))
        pcall(function() udp:close() end)
        return
    end
    self.wake_socket = udp
    self.wake_generation = (self.wake_generation or 0) + 1
    local generation = self.wake_generation
    local function poll()
        if generation ~= self.wake_generation or not self.wake_socket then return end
        -- Read everything that is queued: the phone sends several copies.
        -- Keep the newest address and send once.
        local woke, url = false, nil
        for _ = 1, 50 do
            local ok_recv, data = pcall(function() return self.wake_socket:receivefrom() end)
            if not ok_recv or type(data) ~= "string" then break end
            if data:sub(1, #WAKE_REQUEST) == WAKE_REQUEST then
                woke = true
                url = data:match("|(http://[^|]+)$") or url
            end
        end
        if woke then
            logger.info("ai_bridge: wake from phone", tostring(url))
            local net = netOf(localIP())
            if url and net and net ~= HOTSPOT_NET and netOf(hostOf(url)) == net then
                self:saveHome(net, url)
            end
            self:scheduleSend(nil, true)
        end
        UIManager:scheduleIn(2, poll)
    end
    poll()
end

function AiBridge:stopWakeListener()
    self.wake_generation = (self.wake_generation or 0) + 1
    if self.wake_socket then
        pcall(function() self.wake_socket:close() end)
        self.wake_socket = nil
    end
end

-- ---------------------------------------------------------------- home Wi-Fi discovery

-- One UDP broadcast on the current network; the phone app answers with its
-- address on that network. Listens for up to 3 seconds without blocking.
function AiBridge:discover(net)
    if self.discovering or self.suspended or self.closed then return end
    local udp = socket.udp()
    if not udp then return end
    local ok, sent = pcall(function()
        udp:setsockname("*", 0)
        udp:settimeout(0)
        udp:setoption("broadcast", true)
        local a = udp:sendto(DISCOVERY_REQUEST, net .. ".255", DISCOVERY_PORT)
        local b = udp:sendto(DISCOVERY_REQUEST, "255.255.255.255", DISCOVERY_PORT)
        return a or b
    end)
    if not ok or not sent then
        pcall(function() udp:close() end)
        return
    end
    logger.info("ai_bridge: looking for phone on", net)
    self.discovering = true
    self.discover_generation = (self.discover_generation or 0) + 1
    local generation = self.discover_generation
    local attempts = 0
    local function poll()
        if generation ~= self.discover_generation then
            pcall(function() udp:close() end)
            self.discovering = false
            return
        end
        attempts = attempts + 1
        local ok_recv, data = pcall(function() return udp:receivefrom() end)
        local url = ok_recv and type(data) == "string" and data:match('"url"%s*:%s*"([^"]+)"') or nil
        if url and netOf(hostOf(url)) == net then
            logger.info("ai_bridge: found phone", url)
            pcall(function() udp:close() end)
            self.discovering = false
            local changed = self.home[net] ~= url
            self:saveHome(net, url)
            -- Send at once only if the address is new; the same address that
            -- just failed is left to the normal 10 s retry.
            if changed then self:scheduleSend(nil, true) end
            return
        end
        if attempts < 15 and not self.suspended then
            UIManager:scheduleIn(0.2, poll)
        else
            pcall(function() udp:close() end)
            self.discovering = false
        end
    end
    poll()
end

-- ---------------------------------------------------------------- sending

function AiBridge:scheduleRetry()
    if self.suspended or self.closed or self.retry_scheduled then return end
    self.retry_scheduled = true
    self.retry_generation = (self.retry_generation or 0) + 1
    local generation = self.retry_generation
    UIManager:scheduleIn(RETRY_SECONDS, function()
        if generation ~= self.retry_generation then return end
        self.retry_scheduled = false
        if self.ui and self.ui.document then
            self:sendContext()
        end
    end)
end

function AiBridge:onPageUpdate(pageno)
    self:scheduleSend(pageno)
end

function AiBridge:onPosUpdate(pos, pageno)
    self:scheduleSend(pageno)
end

function AiBridge:scheduleSend(pageno, force)
    if self.suspended or self.closed then return end
    local now = os.time()
    if not force and now - (self.last_sent or 0) < 1 then
        -- Too soon after the last send: send the page the reader ends up on
        -- a moment later instead of dropping it.
        self.pending_page = pageno or self.pending_page
        if not self.trailing_scheduled then
            self.trailing_scheduled = true
            UIManager:scheduleIn(1.1, function()
                self.trailing_scheduled = false
                local page = self.pending_page
                self.pending_page = nil
                self:scheduleSend(page, true)
            end)
        end
        return
    end
    self.pending_page = nil
    self.last_sent = now
    UIManager:scheduleIn(0.1, function()
        self:sendContext(pageno)
    end)
end

function AiBridge:sendContext(pageno)
    if self.suspended or self.closed then return end
    if not self.ui or not self.ui.document then return end
    local doc = self.ui.document
    local page = pageno or (self.ui.view and self.ui.view.footer and self.ui.view.footer.pageno) or 1
    local page_count = 1
    pcall(function() page_count = doc:getPageCount() or 1 end)

    local text = ""
    -- CRE documents do not implement Document:getPageText(); use the visible
    -- text selection API instead.
    pcall(function()
        local result = doc:getTextFromPositions(
            { x = 0, y = 0, page = page },
            { x = screen:getWidth(), y = screen:getHeight(), page = page },
            true
        )
        if result and result.text then text = result.text end
    end)
    if text == "" then
        pcall(function() text = doc:getPageText(page) or "" end)
    end
    text = utf8Cut(text, self.config.max_chars or 4000)

    local props = self.ui.doc_props or {}
    local book = props.title or ""
    local chapter = ""
    pcall(function()
        if self.ui.toc and self.ui.toc.getTocTitleOfCurrentPage then
            chapter = self.ui.toc:getTocTitleOfCurrentPage() or ""
        end
    end)

    local payload = {
        book = book,
        chapter = chapter,
        page = page,
        progress = (page_count > 0) and (page / page_count * 100) or 0,
        text = text,
        updatedAt = os.time(),
    }
    local encoded, body = pcall(encode, payload)
    if not encoded then body = nil end
    if not body then
        logger.warn("ai_bridge: no JSON encoder")
        return
    end

    -- Cheap network check: when Wi-Fi is still off, retry later instead of
    -- blocking on a socket connect (which is what made the old flow wait for
    -- the next page turn).
    local connected = true
    pcall(function()
        if NetworkMgr and NetworkMgr.isConnected and not NetworkMgr:isConnected() then
            connected = false
        end
    end)
    if not connected then
        local now = os.time()
        if now - (self.last_restore or 0) >= WIFI_RESTORE_COOLDOWN then
            self.last_restore = now
            logger.info("ai_bridge: no network, requesting Wi-Fi restore")
            pcall(function()
                if NetworkMgr and NetworkMgr.restoreWifiAsync then
                    NetworkMgr:restoreWifiAsync()
                end
            end)
        end
        self:scheduleRetry()
        return
    end

    -- Pick the phone's address for the network the Kindle is on.
    local net = netOf(localIP())
    local url
    if net == nil then
        -- Connected, but the route is not set up yet: try again shortly.
        self:scheduleRetry()
        return
    elseif net == HOTSPOT_NET then
        url = string.format("http://%s:%d/context", HOTSPOT_PHONE, self.port)
    else
        url = self.home[net]
        if not url then
            self:discover(net)
            self:scheduleRetry()
            return
        end
    end

    local response = {}
    socketutil:set_timeout(REQUEST_BLOCK_TIMEOUT, REQUEST_TOTAL_TIMEOUT)
    local request_ok, ok, code = pcall(http.request, {
        url = url,
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
            ["X-Companion-Token"] = self.config.token or "",
        },
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(response),
    })
    socketutil:reset_timeout()
    if not request_ok then
        code = tostring(ok)
        ok = nil
    end
    logger.info("ai_bridge: response", url, tostring(ok), tostring(code), "chars", #body)
    if not ok or (type(code) == "number" and code >= 400) then
        logger.warn("ai_bridge: send failed", tostring(code))
        -- On home Wi-Fi the phone may have a new address: ask again, but
        -- only when nothing answered at that address (an HTTP error means
        -- the phone app is there).
        if net ~= HOTSPOT_NET and type(code) ~= "number" then self:discover(net) end
        self:scheduleRetry()
    else
        -- Invalidate any retry that was queued before this successful send.
        self.retry_generation = (self.retry_generation or 0) + 1
        self.retry_scheduled = false
    end
end

return AiBridge
