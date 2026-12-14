-- FlipExport / Logic/Deals.lua
--  - Vendor flips: listings cheaper than what a vendor pays (guaranteed profit).
--  - Under market: listings well below the item's usual price, for items that sell. The usual
--    price is BootyBayBroker's market value for your auction house when it has one, else the
--    median of Auctionator's daily lows over two weeks.
-- Unit counts are what is known to be at the good price: every listing once the item's
-- listings were checked (a search per item, `checked`), else the cheapest few price levels of a
-- full scan, or just the cheapest listing. `more` marks counts that may go on past that.

local _, ns = ...
local Deals = {}
ns.Deals = Deals

local function levelsOf(ah)
	if ah.levels and #ah.levels > 0 then return ah.levels end
	return { { ah.min, 1 } }
end

--- Whether cheap units may go on past the known levels.
local function more(ah, levels, allBelow, units)
	if not allBelow or ah.complete then return false end
	if not (ah.partial or #levels >= 3) then return false end
	return (ah.qty or 0) == 0 or ah.qty > units
end

function Deals.VendorFlips(d, market)
	local out = {}
	for _, item in ipairs(market:Ids()) do
		local vendor = ns.Data.ItemSell(d, item)
		local ah = vendor > 0 and market:Ah(item)
		if ah and (ah.min or 0) > 0 and ah.min < vendor then
			local units, profit = 0, 0
			local levels = levelsOf(ah)
			local allBelow = true
			for _, lv in ipairs(levels) do
				if lv[1] >= vendor then allBelow = false break end
				units = units + lv[2]
				profit = profit + (vendor - lv[1]) * lv[2]
			end
			out[#out + 1] = { item = item, price = ah.min, vendor = vendor, units = units, profit = profit, more = more(ah, levels, allBelow, units), src = ah.src, checked = ah.src == "listings" or ah.complete == true, t = ah.t }
		end
	end
	table.sort(out, function(a, b) return a.profit > b.profit end)
	return out
end

--- @param opts { maxPct = 0.7, minSold = 1, minProfit = 10000, cut = 0.05, atr = Auctionator's price table }
function Deals.UnderMarket(d, market, opts)
	local out = {}
	for _, item in ipairs(market:Ids()) do
		local ah = market:Ah(item)
		if ah and (ah.min or 0) > 0 then
			local sales = ns.Prices.Sales(item)
			local reference, soldPerDay, refSrc
			if sales and (sales.market or 0) > 0 then
				reference, soldPerDay, refSrc = sales.market, sales.soldPerDay, "bbb"
			else
				reference, refSrc = ns.Prices.AtrMedian(opts.atr, item, 14, 5), "auctionator"
			end
			local sells = soldPerDay == nil or soldPerDay >= (opts.minSold or 0)
			if reference and reference > 0 and sells then
				local limit = reference * (opts.maxPct or 0.7)
				if ah.min <= limit then
					local net = reference * (1 - (opts.cut or 0.05))
					local units, profit, allBelow = 0, 0, true
					local levels = levelsOf(ah)
					for _, lv in ipairs(levels) do
						if lv[1] > limit then allBelow = false break end
						units = units + lv[2]
						profit = profit + (net - lv[1]) * lv[2]
					end
					if profit >= (opts.minProfit or 0) then
						out[#out + 1] = {
							item = item, price = ah.min, reference = reference, refSrc = refSrc, pct = ah.min / reference,
							profitEach = net - ah.min, units = units, profit = profit, soldPerDay = soldPerDay,
							more = more(ah, levels, allBelow, units), src = ah.src, checked = ah.src == "listings" or ah.complete == true, t = ah.t,
						}
					end
				end
			end
		end
	end
	table.sort(out, function(a, b) return a.profit > b.profit end)
	return out
end
