-- FlipExport / Logic/BBB.lua
-- BootyBayBroker's prices for your auction house: what its desktop app delivers (min buyout,
-- market value, auctions listed, sold per day with its low-high range and how sure that is,
-- 7-day trend) and its own scans in this client.
--
-- Read through BootyBayBroker's ItemPriceQuote, the call its tooltip and Market use. That call
-- is not part of its published API (API.md), so every read is guarded, and when it is gone or
-- fails the published BootyBayBrokerAPI.GetItemPrice is used instead (one value per item, no
-- sales). Outside the game (tests, the MCP server) BBB.SetSource hands in the quotes.

local _, ns = ...
local BBB = {}
ns.BBB = BBB

local cache = {}
local source, sourceIds -- function(id) -> quote (BBB.FromQuote's shape) or nil; function() -> ids. When set.

local function api()
	local a = BootyBayBrokerAPI
	return type(a) == "table" and type(a.GetItemPrice) == "function" and a or nil
end

local function addonObject()
	if not LibStub then return nil end
	local ok, ace = pcall(LibStub, "AceAddon-3.0", true)
	if not ok or type(ace) ~= "table" or type(ace.GetAddon) ~= "function" then return nil end
	local ok2, a = pcall(ace.GetAddon, ace, "BootyBayBroker", true)
	if ok2 and type(a) == "table" and type(a.ItemPriceQuote) == "function" then return a end
	return nil
end

local function positive(v) return type(v) == "number" and v == v and v > 0 and v < math.huge and v or nil end
local function count(v) return type(v) == "number" and v == v and v >= 0 and v < math.huge and v or nil end

--- BootyBayBroker's quote (ItemPriceQuote) as Forever Flips uses it, or nil:
--- { buyout = cheapest listing (copper), level = what it's worth when that listing is a bait far
---   under the usual level, market = market value, auctions = auctions listed, t = when seen,
---   soldPerDay, soldLow, soldHigh (per day), soldTier = how sure (1 low, 2 medium, 3 high),
---   trend7d = price now / a week ago, notListed = none listed in the newest scan }.
--- Another player's shared scan is left out (the "own" figures), as BootyBayBroker does when
--- money moves.
function BBB.FromQuote(q)
	if type(q) ~= "table" then return nil end
	local buyout, market = positive(q.ownBuyout), positive(q.market)
	if not (buyout or market) then return nil end
	local out = {
		buyout = buyout, market = market, auctions = count(q.auctions),
		level = q.ownBuyoutFarUnder and positive(q.ownBuyoutLevel) or nil,
		t = positive(q.ownAsOf) or positive(q.rowAsOf) or positive(q.marketAsOf),
		notListed = q.notListed == true or nil,
	}
	-- sold per day: hundredths of a unit, known only with a high end above 0 and the estimate
	-- inside its range (as BootyBayBroker's tooltip reads it); trends: permille of the price then
	local sold, low, high = count(q.soldPerDay), count(q.soldPerDayLow), count(q.soldPerDayHigh)
	if sold and low and high and high > 0 and low <= sold and sold <= high then
		out.soldPerDay, out.soldLow, out.soldHigh = sold / 100, low / 100, high / 100
		out.soldTier = count(q.soldPerDayTier)
	end
	if positive(q.trend7d) then out.trend7d = q.trend7d / 1000 end
	return out
end

local function read(id)
	if source then
		local ok, q = pcall(source, id)
		return ok and type(q) == "table" and q or nil
	end
	local a = addonObject()
	if a then
		local ok, q = pcall(a.ItemPriceQuote, a, id)
		if ok then return BBB.FromQuote(q) end
	end
	local p = api()
	if not p then return nil end
	local ok, copper, _, age = pcall(p.GetItemPrice, id)
	if not ok or not positive(copper) then return nil end
	return { buyout = copper, t = count(age) and (time() - age) or nil, limited = true }
end

--- Whether BootyBayBroker (or a source handed in) is there.
function BBB.Available()
	return source ~= nil or api() ~= nil or addonObject() ~= nil
end

--- Whether BootyBayBroker has read this realm's prices yet (until then every answer is "not yet").
function BBB.Ready()
	if source then return true end
	local p = api()
	if p and type(p.PricesReady) == "function" then
		local ok, r = pcall(p.PricesReady)
		return ok and r == true
	end
	return addonObject() ~= nil
end

--- An item's quote (see FromQuote), or nil.
function BBB.Quote(id)
	if not id then return nil end
	local v = cache[id]
	if v == nil then
		if not BBB.Ready() then return nil end -- "not yet": keep nothing
		v = read(id) or false
		cache[id] = v
	end
	return v or nil
end

--- Every item BootyBayBroker has a figure for on this realm (ids only), or an empty list.
function BBB.ItemIds()
	if source then
		local ok, ids = pcall(sourceIds or function() return {} end)
		return ok and type(ids) == "table" and ids or {}
	end
	local a = addonObject()
	if not a or type(a.PricedItemIds) ~= "function" or not BBB.Ready() then return {} end
	local ids = {}
	local ok = pcall(a.PricedItemIds, a, ids)
	return ok and ids or {}
end

function BBB.ResetCache() wipe(cache) end

--- Hands in the quotes (tests, the MCP server): fn(id) -> quote or nil, ids() -> every item it
--- has; nil goes back to the game's.
function BBB.SetSource(fn, ids)
	source, sourceIds = fn, ids
	wipe(cache)
end

-- In game: hear when BootyBayBroker's prices change (a delivery, a scan read, login).
if CreateFrame then
	local f = CreateFrame("Frame")
	f:RegisterEvent("PLAYER_LOGIN")
	f:SetScript("OnEvent", function()
		local p = api()
		if p and type(p.RegisterForPriceUpdate) == "function" then
			pcall(p.RegisterForPriceUpdate, "FlipExport", function()
				wipe(cache)
				if ns.App and ns.App.DataChanged then ns.App.DataChanged() end
			end)
		end
	end)
end
