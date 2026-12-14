-- FlipExport / Logic/Prices.lua
-- What's on the AH now, per item; the newest source wins:
--   1. the addon's own scans: the normal (browse) scan has each item's cheapest price and amount;
--      the full scan (/flip fullscan) and listing checks (a search per item) have the price
--      levels, so price = average of the cheapest few units and one bait listing can't set it;
--   2. Auctionator's price database (its scans and every search you make), when it saw the
--      item on a later day than the scan;
--   3. BootyBayBroker (Logic/BBB.lua): its desktop app's prices for your auction house and its
--      own scans, item by item, whenever it saw the item later than the scans above did.
-- BootyBayBroker also gives market value and sales at your auction house (sold per day).

local _, ns = ...
local Prices = {}
ns.Prices = Prices

--- Average unit price of the cheapest `depth` units, from the known price levels.
function Prices.AhPrice(min, levels, depth)
	if (depth or 1) <= 1 or not levels or #levels == 0 then return min end
	local units, total = 0, 0
	for _, lv in ipairs(levels) do
		local take = math.min(lv[2], depth - units)
		if take > 0 then
			total = total + take * lv[1]
			units = units + take
			if units >= depth then break end
		end
	end
	return units > 0 and math.floor(total / units + 0.5) or min
end

---------------------------------------------------------------------------
-- BootyBayBroker (optional): ns.BBB, Logic/BBB.lua
---------------------------------------------------------------------------

function Prices.BbbAvailable() return ns.BBB ~= nil and ns.BBB.Available() end

function Prices.ResetCache() if ns.BBB then ns.BBB.ResetCache() end end

--- Sales at your auction house, from BootyBayBroker: sold per day (soldLow-soldHigh, soldTier =
--- how sure, 1-3), market value, auctions listed, trend7d (price now / a week ago); or nil.
function Prices.Sales(id)
	local q = ns.BBB and ns.BBB.Quote(id)
	if not q or not (q.soldPerDay or q.market) then return nil end
	return {
		soldPerDay = q.soldPerDay, soldLow = q.soldLow, soldHigh = q.soldHigh, soldTier = q.soldTier,
		market = q.market, auctions = q.auctions, trend7d = q.trend7d,
	}
end

---------------------------------------------------------------------------
-- Auctionator: per item its last price (m) and daily highs/lows/quantities (h, l, a by day).
---------------------------------------------------------------------------

local function day0() return time({ year = 2020, month = 1, day = 1, hour = 0 }) end

--- Last day Auctionator saw the item, as {day number, key}.
local function lastDay(e)
	local last, lastKey = -1, nil
	if type(e.h) == "table" then
		for k in pairs(e.h) do
			local d = tonumber(k)
			if d and d > last then last, lastKey = d, k end
		end
	end
	return last, lastKey
end

--- Median of Auctionator's daily low prices over the last `days` days (needs `need` days), or nil.
function Prices.AtrMedian(atr, id, days, need)
	local e = atr and atr[tostring(id)]
	if type(e) ~= "table" or type(e.l) ~= "table" then return nil end
	local today = math.floor((time() - day0()) / 86400)
	local list = {}
	-- Auctionator keeps a day's lowest price in l only when it differs from the highest (h)
	for k, high in pairs(type(e.h) == "table" and e.h or e.l) do
		local d = tonumber(k)
		local v = e.l[k] or high
		if d and d > today - days and type(v) == "number" and v > 0 then list[#list + 1] = v end
	end
	if #list < (need or 5) then return nil end
	table.sort(list)
	local n = #list
	return n % 2 == 1 and list[(n + 1) / 2] or math.floor((list[n / 2] + list[n / 2 + 1]) / 2 + 0.5)
end

--- Price history, oldest day first: { { day, t = time at the start of that day, low, high, qty } }.
--- From Auctionator's database (each day's lowest and highest cheapest price, and the most seen
--- for sale; it keeps 21 days by default), plus today from the addon's own scan when that is newer.
function Prices.History(atr, id, row)
	local out, byDay = {}, {}
	local e = type(atr) == "table" and atr[tostring(id)] or nil
	if type(e) ~= "table" and type(atr) == "table" then
		-- gear is kept per item level: the variant seen most days
		local prefix, best = "g:" .. id .. ":", -1
		for k, v in pairs(atr) do
			if type(k) == "string" and k:sub(1, #prefix) == prefix and type(v) == "table" and type(v.h) == "table" then
				local n = 0
				for _ in pairs(v.h) do n = n + 1 end
				if n > best then e, best = v, n end
			end
		end
	end
	local base = day0()
	if type(e) == "table" and type(e.h) == "table" then
		for k, high in pairs(e.h) do
			local d = tonumber(k)
			if d and type(high) == "number" and high > 0 then
				local low = type(e.l) == "table" and e.l[k]
				local qty = type(e.a) == "table" and e.a[k]
				local p = { day = d, t = base + d * 86400, low = type(low) == "number" and low or high, high = high, qty = type(qty) == "number" and qty or nil }
				out[#out + 1] = p
				byDay[d] = p
			end
		end
	end
	-- today's scan
	if row and row.min and row.min > 0 and row.t and row.src ~= "bbb" then
		local d = math.floor((row.t - base) / 86400)
		local p = byDay[d]
		if p then
			p.low, p.high = math.min(p.low, row.min), math.max(p.high, row.min)
			if row.qty and row.qty > 0 then p.qty = math.max(p.qty or 0, row.qty) end
		else
			out[#out + 1] = { day = d, t = base + d * 86400, low = row.min, high = row.min, qty = row.qty }
		end
	end
	table.sort(out, function(a, b) return a.day < b.day end)
	return out
end

---------------------------------------------------------------------------
-- The market
---------------------------------------------------------------------------

local Market = {}
Market.__index = Market

--- AH row for an item: { min, qty, levels, price, src = "scan"|"listings"|"auctionator"|"bbb", t,
--- partial = only the cheapest price is known (levels = { { min, 1 } }), complete = every listing seen }, or nil.
--- BootyBayBroker's row wins when it saw the item later than the scan, Auctionator or a listing
--- check did (or when none of them has it); when it saw none listed after them, the item is gone.
--- Its qty is the auctions listed, not units.
function Market:Ah(id)
	local row = self.ah[id]
	local gone = self.gone[id]
	if self.useBbb then
		local cached = self.bbbRows[id]
		if cached == nil then
			cached = false
			local q = ns.BBB.Quote(id)
			if q and (q.notListed or q.auctions == 0) then
				cached = { gone = true, t = q.t or 0 }
			elseif q and q.buyout then
				-- a bait listing far under the usual level: BootyBayBroker's level is the price, unless
				-- the setting is "lowest listing" (depth 1)
				local price = (self.depth > 1 and q.level) or q.buyout
				cached = { min = q.buyout, qty = q.auctions or 0, levels = { { q.buyout, 1 } }, price = price, src = "bbb", t = q.t or 0, partial = true }
			end
			self.bbbRows[id] = cached
		end
		if cached and cached.gone then
			if row and cached.t > (row.t or 0) then return nil end
		elseif cached and (not row or cached.t > (row.t or 0)) and (not gone or cached.t > gone) then
			return cached
		end
	end
	if gone and not row then return nil end
	return row
end

--- Every item that may have an AH row: the scans', Auctionator's and BootyBayBroker's.
--- Read each with Ah(id), which has the newest.
function Market:Ids()
	local ids, seen = {}, {}
	for id in pairs(self.ah) do ids[#ids + 1] = id seen[id] = true end
	for id in pairs(self.gone) do if not seen[id] then ids[#ids + 1] = id seen[id] = true end end
	if self.useBbb then
		for _, id in ipairs(ns.BBB.ItemIds()) do if not seen[id] then ids[#ids + 1] = id seen[id] = true end end
	end
	return ids
end

--- @param d     game data (Data.Build)
--- @param opts  { scan = DB.ah, detail = DB.detail (listing checks), atr = Auctionator's price table, atrSeen = { [key] = time Auctionator recorded it }, depth = 3, learnedVendor = DB.vendor, useBbb = true }
function Prices.Build(d, opts)
	opts = opts or {}
	local depth = opts.depth or 3
	local m = setmetatable({ ah = {}, gone = {}, vendor = {}, bbbRows = {}, useBbb = opts.useBbb ~= false and Prices.BbbAvailable(), scanTime = 0, depth = depth }, Market)
	local scan = opts.scan
	if type(scan) == "table" and type(scan.i) == "table" then
		m.scanTime = scan.t or 0
		for _, r in ipairs(scan.i) do
			local id, min, qty, levels = r[1], r[2], r[3], r[4] or {}
			if id and min and min > 0 then
				-- the normal scan has no levels: only the cheapest price is known for sure
				local partial = #levels == 0
				if partial then levels = { { min, 1 } } end
				-- r[5]: the levels are every listing (kept from a listing check while unchanged)
				m.ah[id] = { min = min, qty = qty or 0, levels = levels, price = Prices.AhPrice(min, levels, depth), src = "scan", t = m.scanTime, partial = partial, complete = r[5] == true or nil }
			end
		end
	end
	local atr = opts.atr
	if type(atr) == "table" then
		-- when Auctionator saw each price: the time Forever Flips noted (opts.atrSeen), else the
		-- start of the last day it has (it keeps only days)
		local base = day0()
		local seen = opts.atrSeen or {}
		local best = {}
		for key, e in pairs(atr) do
			local id = type(key) == "string" and tonumber(key:match("^(%d+)$") or key:match("^g:(%d+):"))
			if id and type(e) == "table" and type(e.m) == "number" and e.m > 0 then
				local last, lastKey = lastDay(e)
				local t = seen[key] or (last >= 0 and base + last * 86400 or 0)
				local b = best[id]
				if not b or t > b.t or (t == b.t and e.m < b.e.m) then best[id] = { e = e, t = t, lastKey = lastKey } end
			end
		end
		m.atrCount = 0
		for id, b in pairs(best) do
			local have = m.ah[id]
			if not have or b.t > (have.t or 0) then
				local e = b.e
				local qty = (b.lastKey and type(e.a) == "table" and e.a[b.lastKey]) or (have and have.qty) or 0
				m.ah[id] = { min = e.m, qty = qty, levels = { { e.m, 1 } }, price = e.m, src = "auctionator", t = b.t, partial = true }
				m.atrCount = m.atrCount + 1
			end
		end
	end
	-- listing checks: every price level of an item, when newer than what the rest say
	for id, e in pairs(opts.detail or {}) do
		local have = m.ah[id]
		if type(id) == "number" and type(e) == "table" and type(e.levels) == "table" and (not have or (e.t or 0) >= (have.t or 0)) then
			if #e.levels == 0 then
				m.ah[id] = nil -- none listed now
				m.gone[id] = e.t or 0
			else
				local min = e.levels[1][1]
				m.ah[id] = { min = min, qty = e.qty or 0, levels = e.levels, price = Prices.AhPrice(min, e.levels, depth), src = "listings", t = e.t, complete = e.complete }
			end
		end
	end
	for _, id in ipairs(d.vendorReagents or {}) do
		local it = d.items[id]
		if it and (it.buy or 0) > 0 then m.vendor[id] = it.buy / math.max(1, it.vstack or 1) end
	end
	for id, v in pairs(opts.learnedVendor or {}) do
		if type(v) == "table" and type(v.p) == "number" then m.vendor[id] = v.p end
	end
	return m
end
