-- FlipExport / FlipExport.lua
-- Collects AH prices, bags, bank, known recipes, vendor prices and your AH mail. The Forever
-- Flips window (UI/Main.lua) works with them in game; /flip export still makes the copy-paste
-- string for the website.
--
-- Commands:  /flip         open the Forever Flips window
--            /flip scan    full AH scan (Auction House must be open)
--            /flip export  open the export window (for the website)
--            /flip status  what has been captured so far

local ADDON, ns = ...
local Core = ns.Core
local LibDeflate = LibStub and LibStub:GetLibrary("LibDeflate", true)

local DB            -- FlipExportDB, set on ADDON_LOADED
local charKey       -- "Name-Realm"
local ahOpen = false
local scanPending = false
local SCAN_COOLDOWN = 15 * 60 -- Blizzard throttles full scans to one per 15 min per account

local function now() return GetServerTime and GetServerTime() or time() end

local function say(msg, ...)
	print("|cff4fc3f7FlipExport|r: " .. (select("#", ...) > 0 and msg:format(...) or msg))
end

-- WoW Forever has rulesets, not realms: GetRealmName() is empty there (it gave a name before),
-- so the key is "Name-" now and "Name-Realm" for data saved earlier. Those are merged on load.
local function currentKey() return (UnitName("player") or "?") .. "-" .. (GetRealmName() or "") end

local function charData()
	charKey = charKey or currentKey()
	DB.chars[charKey] = DB.chars[charKey] or { profs = {} }
	return DB.chars[charKey]
end

--- Spell ids of both lists, each once (a recipe once learned stays learned).
local function unionSpells(a, b)
	local seen, out = {}, {}
	for _, list in ipairs({ a or {}, b or {} }) do
		for _, s in ipairs(list) do
			if not seen[s] then seen[s] = true out[#out + 1] = s end
		end
	end
	return out
end

local function newer(a, b)
	if type(a) ~= "table" then return b end
	if type(b) ~= "table" then return a end
	return (b.t or 0) > (a.t or 0) and b or a
end

--- Moves `from` (the same character under another key) into `into`: the newer of each part,
--- recipes and the ledger from both.
local function mergeChar(into, from)
	into.profs = into.profs or {}
	for name, p in pairs(from.profs or {}) do
		local q = into.profs[name]
		if q then
			local keep = newer(q, p)
			keep.s = unionSpells(q.s, p.s)
			into.profs[name] = keep
		else
			into.profs[name] = p
		end
	end
	for _, part in ipairs({ "bags", "bank", "info" }) do into[part] = newer(into[part], from[part]) end
	for prof, tr in pairs(from.trainers or {}) do
		into.trainers = into.trainers or {}
		into.trainers[prof] = newer(into.trainers[prof], tr)
	end
	if type(from.ledger) == "table" then
		into.ledger = into.ledger or {}
		for _, k in ipairs({ "mail", "auctions", "crafts" }) do
			if type(from.ledger[k]) == "table" then
				local dst = into.ledger[k] or {}
				into.ledger[k] = dst
				for id, e in pairs(from.ledger[k]) do
					if type(e) == "number" and type(dst[id]) == "number" then dst[id] = dst[id] + e
					elseif dst[id] == nil then dst[id] = e end
				end
			end
		end
	end
	into.skills = into.skills or from.skills
	into.queue = into.queue or from.queue
end

--- One bucket per character: "Name-" and "Name-Realm" are the same character.
local function mergeSameCharacter()
	local name = UnitName("player")
	if not name then return end
	local realm = GetRealmName() or ""
	local merged = 0
	for key, c in pairs(DB.chars) do
		local n, r = key:match("^(.-)%-(.*)$")
		if key ~= charKey and n == name and (r == "" or realm == "") and type(c) == "table" then
			mergeChar(charData(), c)
			DB.chars[key] = nil
			merged = merged + 1
		end
	end
	return merged
end

---------------------------------------------------------------------------
-- Containers (bags and bank)
---------------------------------------------------------------------------

local function numSlots(bag)
	local ok, n
	if C_Container and C_Container.GetContainerNumSlots then
		ok, n = pcall(C_Container.GetContainerNumSlots, bag)
	elseif GetContainerNumSlots then
		ok, n = pcall(GetContainerNumSlots, bag)
	end
	return (ok and n) or 0
end

local function readContainer(bag, counts)
	for slot = 1, numSlots(bag) do
		local id, count
		if C_Container and C_Container.GetContainerItemInfo then
			local info = C_Container.GetContainerItemInfo(bag, slot)
			if info then id, count = info.itemID, info.stackCount end
		elseif GetContainerItemInfo then
			local _, c, _, _, _, _, _, _, _, iid = GetContainerItemInfo(bag, slot)
			id, count = iid, c
		end
		if id then counts[id] = (counts[id] or 0) + (count or 1) end
	end
end

--- The bags you carry: backpack, the 4 bag slots and the reagent bag (bag 5) where there is one.
local function playerBagIDs()
	local ids = {}
	local inv = Constants and Constants.InventoryConstants
	local last = NUM_TOTAL_EQUIPPED_BAG_SLOTS or ((NUM_BAG_SLOTS or 4) + (inv and inv.NumReagentBagSlots or 0))
	for bag = 0, last do ids[#ids + 1] = bag end
	local reagent = Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag
	if reagent and reagent > last then ids[#ids + 1] = reagent end
	return ids
end

local function readBagCounts()
	local counts = {}
	for _, bag in ipairs(playerBagIDs()) do readContainer(bag, counts) end
	return counts
end

local function readBags()
	return Core.CountsToList(readBagCounts())
end

--- The bank: its main slots, bank bags (after the reagent bag) and a reagent bank if any.
local function bankBagIDs()
	local ids, seen, lastCarried = {}, {}, 0
	for _, bag in ipairs(playerBagIDs()) do seen[bag] = true lastCarried = math.max(lastCarried, bag) end
	local function add(id)
		if id and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
	end
	add(BANK_CONTAINER or -1)
	local first = lastCarried + 1
	local inv = Constants and Constants.InventoryConstants
	for id = first, first + ((inv and inv.NumCharacterBankSlots) or NUM_BANKBAGSLOTS or 7) - 1 do add(id) end
	if Enum and Enum.BagIndex then
		for name, id in pairs(Enum.BagIndex) do
			if type(name) == "string" and name:lower():find("bank") and not name:find("Account") then add(id) end
		end
	end
	if REAGENTBANK_CONTAINER then add(REAGENTBANK_CONTAINER) end
	return ids
end

local function captureBank()
	local counts = {}
	for _, bag in ipairs(bankBagIDs()) do readContainer(bag, counts) end
	charData().bank = { t = now(), i = Core.CountsToList(counts) }
end

---------------------------------------------------------------------------
-- Professions: known recipe spell IDs per profession
---------------------------------------------------------------------------

-- The open profession window and its recipes, for "Craft next" (open the right one first).
local tradeOpen, openRecipes = false, {}
local readSkills -- the skill list (below)

--- The open profession window is someone else's: a profession link from chat, a guild member's.
local function othersProfession()
	local api = C_TradeSkillUI or {}
	local checks = {
		api.IsTradeSkillLinked or false, api.IsTradeSkillGuild or false, api.IsTradeSkillGuildMember or false,
		api.IsNPCCrafting or false, IsTradeSkillLinked or false, IsTradeSkillGuild or false,
	}
	for _, fn in ipairs(checks) do
		if fn then
			local ok, yes = pcall(fn)
			if ok and yes then return true end
		end
	end
	return false
end

--- Your own rank and bonus in a profession from the skill list; nil when you don't have it,
--- false when the skill list can't be read (then the window counts as yours).
local function ownSkill(name)
	local ok, skills = pcall(readSkills)
	if not ok or type(skills) ~= "table" or #skills == 0 then return false end
	for _, s in ipairs(skills) do
		if s[1] == name then return s[2] or 0, s[4] or 0 end
	end
	return nil
end

--- Your saved professions, without ones your skill list says you don't have.
local function ownProfs(c)
	if ns.Data and ns.Data.OwnProfs then return ns.Data.OwnProfs(c) end
	return c.profs or {}
end

local notSaved = {}
local function storeProfession(name, rank, max, spells)
	if not name or name == "" or name == "UNKNOWN" or #spells == 0 then return end
	local function skip(why)
		if not notSaved[name] then say("%s %d/%d not saved: %s.", name, rank or 0, max or 0, why) end
		notSaved[name] = true
	end
	if othersProfession() then return skip("someone else's recipes (a link?)") end
	local own, bonus = ownSkill(name)
	if own == nil then return skip("not one of your professions (a link from chat?)") end
	-- (a skill-up can show in the window a moment before the skill list: a few points of slack)
	if own and rank and math.abs(rank - own) > 5 and math.abs(rank - own - bonus) > 5 then
		return skip(("your skill is %d, so these are someone else's recipes"):format(own))
	end
	notSaved[name] = nil
	-- what the window lists depends on its filters and closed headers: add to what's known
	local c = charData()
	local old = c.profs[name]
	c.profs[name] = { n = name, r = rank or 0, m = max or 0, t = now(), s = unionSpells(old and old.s, spells) }
	if ns.App then ns.App.DataChanged() end
end

-- Recipes learned while the window is shut (trainer, schematic) are added right away.
local learnIndex
local function learnLookup()
	if learnIndex then return learnIndex end
	learnIndex = { prof = {}, byName = {} }
	local raw = ns.GameData or {}
	for _, t in ipairs(raw.recipes or {}) do
		local prof = raw.skills and raw.skills[t[3]]
		if prof then
			learnIndex.prof[t[1]] = prof
			local list = learnIndex.byName[t[2]] or {}
			list[#list + 1] = t[1]
			learnIndex.byName[t[2]] = list
		end
	end
	return learnIndex
end

local function addLearned(spell)
	local prof = learnLookup().prof[spell]
	local p = prof and charData().profs[prof]
	if not p then return false end
	for _, s in ipairs(p.s or {}) do
		if s == spell then return false end
	end
	p.s = p.s or {}
	p.s[#p.s + 1] = spell
	if ns.App then ns.App.DataChanged() end
	return true
end

-- "Auction expired: %s" -> "^Auction expired: (.+)$"
local function subjectPattern(fmt)
	if type(fmt) ~= "string" or fmt == "" then return nil end
	local p = fmt:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
	p = p:gsub("%%s", "(.+)")
	return "^" .. p .. "$"
end

local function learnedFromMessage(msg)
	if type(msg) ~= "string" then return end
	local id = tonumber(msg:match("|H[a-z]*:(%d+)"))
	for _, fmt in ipairs({ ERR_LEARN_RECIPE_S or false, ERR_LEARN_SPELL_S or false, ERR_LEARN_ABILITY_S or false }) do
		local pattern = subjectPattern(fmt) -- "You have learned how to create a new item: %s."
		local name = pattern and msg:match(pattern)
		if name then
			if id and addLearned(id) then return end
			name = name:match("%[(.-)%]") or name
			for _, spell in ipairs(learnLookup().byName[name] or {}) do addLearned(spell) end
			return
		end
	end
end

local function captureTradeSkill()
	-- Modern client API
	if C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs then
		local ok, ids = pcall(C_TradeSkillUI.GetAllRecipeIDs)
		if not ok or not ids then return end
		local name, rank, max
		if C_TradeSkillUI.GetBaseProfessionInfo then
			local info = C_TradeSkillUI.GetBaseProfessionInfo()
			if info then name, rank, max = info.professionName, info.skillLevel, info.maxSkillLevel end
		end
		if not name and C_TradeSkillUI.GetTradeSkillLine then
			local _, n, r, m = C_TradeSkillUI.GetTradeSkillLine()
			name, rank, max = n, r, m
		end
		local spells = {}
		wipe(openRecipes)
		for _, id in ipairs(ids) do
			local info = C_TradeSkillUI.GetRecipeInfo(id)
			if info and info.learned then spells[#spells + 1] = id openRecipes[id] = true end
		end
		storeProfession(name, rank, max, spells)
		return
	end
	-- Classic-style API
	if GetNumTradeSkills and GetTradeSkillLine then
		local name, rank, max = GetTradeSkillLine()
		local spells = {}
		for i = 1, GetNumTradeSkills() do
			local _, kind = GetTradeSkillInfo(i)
			if kind ~= "header" and kind ~= "subheader" and GetTradeSkillRecipeLink then
				local link = GetTradeSkillRecipeLink(i)
				local spellID = link and tonumber(link:match("enchant:(%d+)"))
				if spellID then spells[#spells + 1] = spellID end
			end
		end
		wipe(openRecipes)
		for _, id in ipairs(spells) do openRecipes[id] = true end
		storeProfession(name, rank, max, spells)
	end
end

local function captureCraft() -- classic Enchanting window
	if not (GetNumCrafts and GetCraftDisplaySkillLine) then return end
	local name, rank, max = GetCraftDisplaySkillLine()
	local spells = {}
	for i = 1, GetNumCrafts() do
		local _, _, kind = GetCraftInfo(i)
		if kind ~= "header" and GetCraftItemLink then
			local link = GetCraftItemLink(i)
			local spellID = link and tonumber(link:match("enchant:(%d+)"))
			if spellID then spells[#spells + 1] = spellID end
		end
	end
	wipe(openRecipes)
	for _, id in ipairs(spells) do openRecipes[id] = true end
	storeProfession(name, rank, max, spells)
end

---------------------------------------------------------------------------
-- Vendors: remember unlimited-supply items and their unit price
---------------------------------------------------------------------------

local function captureMerchant()
	if not GetMerchantNumItems then return end
	local t = now()
	for i = 1, GetMerchantNumItems() do
		local id = GetMerchantItemID and GetMerchantItemID(i)
		local price, quantity, available, extendedCost
		if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
			local info = C_MerchantFrame.GetItemInfo(i)
			if info then
				price, quantity, available, extendedCost = info.price, info.stackCount, info.numAvailable, info.hasExtendedCost
			end
		else
			-- Classic returns 7 values (extendedCost 7th), newer clients 8+ (extendedCost 8th).
			local r = { GetMerchantItemInfo(i) }
			local n = select("#", GetMerchantItemInfo(i))
			price, quantity, available = r[3], r[4], r[5]
			if n >= 8 then extendedCost = r[8] else extendedCost = r[7] end
		end
		if id and price and price > 0 and not extendedCost and (available == nil or available < 0) then
			DB.vendor[id] = { p = price / math.max(1, quantity or 1), t = t }
		end
	end
end

---------------------------------------------------------------------------
-- Auction House full scan
---------------------------------------------------------------------------

local function finishScan(agg, total)
	DB.ah = { t = now(), n = total, i = agg:Result(3), kind = "full" }
	say("scanned %d auctions, %d different items.", total, #DB.ah.i)
	if ns.App then ns.App.DataChanged() end
end

local function processReplicate()
	local total = C_AuctionHouse.GetNumReplicateItems()
	local agg = Core.NewAggregator()
	local index = 0
	local function step()
		local stop = math.min(index + 1000, total)
		for i = index, stop - 1 do
			local _, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, itemID = C_AuctionHouse.GetReplicateItemInfo(i)
			if itemID and buyout and buyout > 0 and count and count > 0 then
				agg:Add(itemID, math.floor(buyout / count), count)
			end
		end
		index = stop
		if index < total then C_Timer.After(0, step) else finishScan(agg, total) end
	end
	step()
end

local function startScan()
	if not ahOpen then return say("open the Auction House first.") end
	if not (C_AuctionHouse and C_AuctionHouse.ReplicateItems) then
		return say("this client has no full-scan API, sorry.")
	end
	local wait = SCAN_COOLDOWN - (now() - (DB.lastScanRequest or 0))
	if wait > 0 then
		say("Blizzard allows one full scan per 15 min. Trying anyway; if nothing happens, retry in %d min (or use the normal scan: /flip scan).", math.ceil(wait / 60))
	end
	DB.lastScanRequest = now()
	scanPending = true
	C_AuctionHouse.ReplicateItems()
	say("full scan of the Auction House... keep it open for a few seconds.")
end

---------------------------------------------------------------------------
-- Export window
---------------------------------------------------------------------------

local exportFrame
local function showExport(text, rawSize)
	if not exportFrame then
		local f = CreateFrame("Frame", "FlipExportFrame", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
		f:SetSize(620, 420)
		f:SetPoint("CENTER")
		f:SetFrameStrata("DIALOG")
		f:SetMovable(true)
		f:EnableMouse(true)
		f:RegisterForDrag("LeftButton")
		f:SetScript("OnDragStart", f.StartMoving)
		f:SetScript("OnDragStop", f.StopMovingOrSizing)
		if f.SetBackdrop then
			f:SetBackdrop({
				bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
				edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
				tile = true, tileSize = 32, edgeSize = 32,
				insets = { left = 11, right = 12, top = 12, bottom = 11 },
			})
		end
		f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
		f.title:SetPoint("TOP", 0, -16)
		f.title:SetText("FlipExport")
		f.info = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		f.info:SetPoint("TOP", f.title, "BOTTOM", 0, -6)
		local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
		close:SetPoint("TOPRIGHT", -6, -6)
		local scroll = CreateFrame("ScrollFrame", "FlipExportScroll", f, "UIPanelScrollFrameTemplate")
		scroll:SetPoint("TOPLEFT", 20, -56)
		scroll:SetPoint("BOTTOMRIGHT", -40, 20)
		local edit = CreateFrame("EditBox", nil, scroll)
		edit:SetMultiLine(true)
		edit:SetMaxLetters(0)
		edit:SetAutoFocus(false)
		edit:SetFontObject(ChatFontNormal)
		edit:SetWidth(540)
		edit:SetScript("OnEscapePressed", function() f:Hide() end)
		scroll:SetScrollChild(edit)
		f.edit = edit
		tinsert(UISpecialFrames, "FlipExportFrame")
		exportFrame = f
	end
	exportFrame.info:SetText(("Press Ctrl+C, then paste into Forever Flips.  (%d KB, %d KB uncompressed)"):format(
		math.ceil(#text / 1024), math.ceil((rawSize or 0) / 1024)))
	exportFrame.edit:SetText(text)
	exportFrame:Show()
	exportFrame.edit:SetFocus()
	exportFrame.edit:HighlightText()
end

---------------------------------------------------------------------------
-- Ledger: your own sales, purchases, expired and cancelled auctions (from the
-- AH mails, read when you open the mailbox), your listings, and your crafts.
---------------------------------------------------------------------------

local LEDGER_DAYS = 60
local getInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant

local function ledger()
	local c = charData()
	c.ledger = c.ledger or {}
	local L = c.ledger
	L.mail = L.mail or {}
	L.auctions = L.auctions or {}
	L.crafts = L.crafts or {}
	return L
end

local function idFromLink(link)
	return type(link) == "string" and tonumber(link:match("item:(%d+)")) or 0
end

local function idFromName(name)
	if not getInstant or not name then return 0 end
	local ok, id = pcall(getInstant, name)
	return ok and tonumber(id) or 0
end

local mailKinds
local function getMailKinds()
	if not mailKinds then
		mailKinds = {}
		local subjects = {
			sold = AUCTION_SOLD_MAIL_SUBJECT, won = AUCTION_WON_MAIL_SUBJECT,
			expired = AUCTION_EXPIRED_MAIL_SUBJECT, cancelled = AUCTION_REMOVED_MAIL_SUBJECT,
		}
		for kind, fmt in pairs(subjects) do
			local pat = subjectPattern(fmt)
			if pat then mailKinds[#mailKinds + 1] = { kind, pat } end
		end
	end
	return mailKinds
end

-- Reads every AH mail in the inbox. Mails stay up to 30 days, so the same mail is seen many
-- times: each gets a key from its contents and the time it was sent (rounded to 5 minutes).
local function scanMail()
	if not GetInboxNumItems or not GetInboxHeaderInfo then return 0 end
	local L = ledger()
	local t = now()
	local seen, added = {}, 0
	for i = 1, GetInboxNumItems() do
		local _, _, _, subject, _, _, daysLeft, hasItem = GetInboxHeaderInfo(i)
		if type(subject) == "string" and daysLeft then
			local kind, name
			for _, kp in ipairs(getMailKinds()) do
				local m = subject:match(kp[2])
				if m then kind, name = kp[1], m break end
			end
			if kind then
				local count = 1
				local base, n = name:match("^(.-) %((%d+)%)$")
				if base then name, count = base, tonumber(n) end
				local price, cut, deposit = 0, 0, 0
				if (kind == "sold" or kind == "won") and GetInboxInvoiceInfo then
					local _, itemName, _, bid, buyout, dep, consignment, _, _, invCount = GetInboxInvoiceInfo(i)
					if type(itemName) == "string" and itemName ~= "" then name = itemName end
					price = bid or buyout or 0
					cut = consignment or 0
					deposit = dep or 0
					if invCount and invCount > 0 then count = invCount end
				end
				local id = 0
				if hasItem and GetInboxItemLink then id = idFromLink(GetInboxItemLink(i, 1)) end
				if id == 0 then id = idFromName(name) end
				local sent = t - math.floor((30 - daysLeft) * 86400 + 0.5)
				sent = sent - sent % 300
				local baseKey = table.concat({ kind, name, price, count, sent }, "|")
				seen[baseKey] = (seen[baseKey] or 0) + 1
				local key = baseKey .. "|" .. seen[baseKey]
				if not L.mail[key] then
					L.mail[key] = { k = kind, n = name, i = id, c = count, p = price, f = cut, d = deposit, t = sent }
					added = added + 1
				end
			end
		end
	end
	for key, m in pairs(L.mail) do
		if m.t < t - LEDGER_DAYS * 86400 then L.mail[key] = nil end
	end
	return added
end

-- Your own listings, while the AH is open.
local function captureOwned()
	if not (C_AuctionHouse and C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetOwnedAuctionInfo) then return end
	local L = ledger()
	local t = now()
	for i = 1, C_AuctionHouse.GetNumOwnedAuctions() do
		local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
		if a and a.auctionID then
			local e = L.auctions[a.auctionID]
			if not e then
				local id = (a.itemKey and a.itemKey.itemID) or idFromLink(a.itemLink)
				e = { i = id, q = a.quantity or 1, b = a.buyoutAmount or 0, f = t }
				L.auctions[a.auctionID] = e
			end
			e.l = t
			e.s = a.status or 0
		end
	end
	for aid, e in pairs(L.auctions) do
		if (e.l or e.f) < t - LEDGER_DAYS * 86400 then L.auctions[aid] = nil end
	end
end

local function queryOwned()
	if C_AuctionHouse and C_AuctionHouse.QueryOwnedAuctions then pcall(C_AuctionHouse.QueryOwnedAuctions, {}) end
end

-- Crafts, counted per recipe and hour.
local function isRecipe(spell)
	for _, p in pairs(charData().profs) do
		for _, s in ipairs(p.s or {}) do
			if s == spell then return true end
		end
	end
	return false
end

local function recordCast(unit, spellID)
	if unit ~= "player" or type(spellID) ~= "number" or not isRecipe(spellID) then return end
	local L = ledger()
	local t = now()
	local key = spellID .. "|" .. (t - t % 3600)
	L.crafts[key] = (L.crafts[key] or 0) + 1
	-- one less to make in the craft queue
	local q = charData().queue
	if q and q[spellID] then
		q[spellID] = q[spellID] - 1
		if q[spellID] <= 0 then q[spellID] = nil end
		if ns.App then ns.App.DataChanged() end
	end
end

local function exportLedger()
	local L = ledger()
	local cutoff = now() - LEDGER_DAYS * 86400
	local mail, auctions, crafts = {}, {}, {}
	for key, m in pairs(L.mail) do
		if m.t >= cutoff then mail[#mail + 1] = { key, m.k, m.n, m.i, m.c, m.p, m.f, m.d, m.t } end
	end
	for aid, a in pairs(L.auctions) do
		auctions[#auctions + 1] = { aid, a.i, a.q, a.b, a.s or 0, a.f, a.l or a.f }
	end
	for key, n in pairs(L.crafts) do
		local spell, hour = key:match("^(%d+)|(%d+)$")
		if spell and tonumber(hour) >= cutoff then crafts[#crafts + 1] = { tonumber(spell), tonumber(hour), n } end
	end
	return { m = mail, a = auctions, c = crafts }
end

---------------------------------------------------------------------------
-- Auctionator: its price database (filled by its summary scans and every
-- search you make), read directly, so no scan of ours is needed. Per item:
-- last price, quantity listed on the last day seen, and daily history.
-- Day numbers count from 2020-01-01 like Auctionator's own.
---------------------------------------------------------------------------

local ATR_HISTORY_DAYS = 21

local function auctionatorDB()
	if type(Auctionator) ~= "table" then return nil end
	local db = Auctionator.Database and Auctionator.Database.db
	if type(db) ~= "table" and type(AUCTIONATOR_PRICE_DATABASE) == "table" and Auctionator.State then
		db = AUCTIONATOR_PRICE_DATABASE[Auctionator.State.CurrentRealm]
	end
	return type(db) == "table" and db or nil
end

local function readAuctionator()
	local db = auctionatorDB()
	if not db then return nil end
	local day0 = time({ year = 2020, month = 1, day = 1, hour = 0 })
	local today = math.floor((time() - day0) / 86400)
	local items = {}
	for key, e in pairs(db) do
		local id = type(key) == "string" and key:match("^%d+$") and tonumber(key) -- plain item keys; skip "g:…" and pets
		if id and type(e) == "table" and type(e.m) == "number" and e.m > 0 then
			local hist, last, lastKey = {}, -1, nil
			for day, high in pairs(type(e.h) == "table" and e.h or {}) do
				local d = tonumber(day)
				if d then
					if d > last then last, lastKey = d, day end
					if d >= today - ATR_HISTORY_DAYS then
						local low = type(e.l) == "table" and e.l[day] or nil
						local avail = type(e.a) == "table" and e.a[day] or nil
						hist[#hist + 1] = { d, high, low or 0, avail or 0 }
					end
				end
			end
			table.sort(hist, function(a, b) return a[1] < b[1] end)
			local avail = (lastKey and type(e.a) == "table" and e.a[lastKey]) or 0
			items[#items + 1] = { id, e.m, avail, last, hist }
		end
	end
	table.sort(items, function(a, b) return a[1] < b[1] end)
	-- What you posted with Auctionator: { itemId, unit price, quantity, time }
	local posts = {}
	local cutoff = now() - LEDGER_DAYS * 86400
	if type(AUCTIONATOR_POSTING_HISTORY) == "table" then
		for key, list in pairs(AUCTIONATOR_POSTING_HISTORY) do
			local id = tonumber(key)
			if id and type(list) == "table" then
				for _, p in ipairs(list) do
					if type(p) == "table" and (p.time or 0) >= cutoff then posts[#posts + 1] = { id, p.price or 0, p.quantity or 0, p.time or 0 } end
				end
			end
		end
	end
	return { d0 = day0, t = today, i = items, p = posts }
end

---------------------------------------------------------------------------
-- Profession trainers: every recipe they teach, with the skill it needs and
-- its cost (the game data has no learn level for trainer recipes).
---------------------------------------------------------------------------

local capturingTrainer = false

local function captureTrainer()
	if capturingTrainer or not GetNumTrainerServices or not GetTrainerServiceInfo then return end
	capturingTrainer = true
	-- show every service (learnable, too high, already known), then put the filters back
	local types = { "available", "unavailable", "used" }
	local saved = {}
	if GetTrainerServiceTypeFilter and SetTrainerServiceTypeFilter then
		for _, kind in ipairs(types) do
			local ok, on = pcall(GetTrainerServiceTypeFilter, kind)
			saved[kind] = ok and on
			pcall(SetTrainerServiceTypeFilter, kind, 1)
		end
	end
	local byProf = {}
	for i = 1, GetNumTrainerServices() do
		-- clients order the returns differently (Forever: name, subtext, icon, kind…): find the kind by value
		local info = { GetTrainerServiceInfo(i) }
		local name, category = info[1], ""
		for k = 2, #info do
			local v = info[k]
			if v == "header" or v == "available" or v == "unavailable" or v == "used" then category = v break end
		end
		if name and category ~= "header" then
			local skillName, rank = nil, 0
			if GetTrainerServiceSkillReq then
				local ok, sn, r = pcall(GetTrainerServiceSkillReq, i)
				if ok then skillName, rank = sn, r end
			end
			if skillName and skillName ~= "" then
				local cost = 0
				if GetTrainerServiceCost then
					local ok, c = pcall(GetTrainerServiceCost, i)
					cost = ok and c or 0
				end
				local item = 0
				if GetTrainerServiceItemLink then
					local ok, link = pcall(GetTrainerServiceItemLink, i)
					item = ok and idFromLink(link) or 0
				end
				byProf[skillName] = byProf[skillName] or {}
				local list = byProf[skillName]
				list[#list + 1] = { name, rank or 0, cost or 0, category or "", item }
			end
		end
	end
	if SetTrainerServiceTypeFilter then
		for _, kind in ipairs(types) do
			if saved[kind] ~= nil then pcall(SetTrainerServiceTypeFilter, kind, saved[kind] and 1 or 0) end
		end
	end
	local c = charData()
	c.trainers = c.trainers or {}
	local t, n = now(), 0
	for prof, list in pairs(byProf) do
		c.trainers[prof] = { t = t, l = list }
		n = n + #list
	end
	if n > 0 then say("remembered %d trainer recipes (skill needed and cost).", n) end
	capturingTrainer = false
end

local function exportTrainers()
	local out = {}
	for prof, tr in pairs(charData().trainers or {}) do out[#out + 1] = { prof, tr.t, tr.l } end
	return out
end

---------------------------------------------------------------------------
-- Skill levels (gathering professions like Fishing, Herbalism and Skinning
-- have no recipe window, so their level is read from the skill list)
---------------------------------------------------------------------------

function readSkills()
	local out = {}
	if GetNumSkillLines and GetSkillLineInfo then
		-- collapsed headers hide their lines: expand them first
		for _ = 1, 10 do
			local expanded = false
			for i = 1, GetNumSkillLines() do
				local _, isHeader, isExpanded = GetSkillLineInfo(i)
				if isHeader and not isExpanded and ExpandSkillHeader then
					ExpandSkillHeader(i)
					expanded = true
					break
				end
			end
			if not expanded then break end
		end
		for i = 1, GetNumSkillLines() do
			local name, isHeader, _, rank, _, mod, max = GetSkillLineInfo(i)
			if name and not isHeader and max and max > 1 then out[#out + 1] = { name, rank or 0, max, mod or 0 } end
		end
	elseif GetProfessions and GetProfessionInfo then
		local list = { GetProfessions() }
		for k = 1, 6 do
			if list[k] then
				local name, _, rank, max = GetProfessionInfo(list[k])
				if name then out[#out + 1] = { name, rank or 0, max or 0 } end
			end
		end
	end
	return out
end

-- An error's first line, with where it happened ("FlipExport.lua:123: attempt to…").
local function errorText(e)
	return (tostring(e):gsub("^.-([%w_]+%.lua:%d+:)", "%1"))
end

local function buildPayload()
	local c = charData()
	local _, classFile = UnitClass("player")
	local payload = {
		v = 1,
		t = now(),
		build = (GetBuildInfo()),
		char = {
			n = UnitName("player"), r = GetRealmName(), f = UnitFactionGroup("player"),
			c = classFile, l = UnitLevel("player"), g = GetMoney(),
		},
		ah = DB.ah,
		bank = c.bank,
	}
	-- Each part on its own: one that fails is left out (and named) instead of stopping the export.
	local failed = {}
	local function part(key, label, fn)
		local ok, v = xpcall(fn, errorText)
		if ok then payload[key] = v else failed[#failed + 1] = ("%s (%s)"):format(label, v) end
	end
	part("bags", "bags", readBags)
	part("skills", "skill levels", readSkills)
	if payload.skills and #payload.skills > 0 then c.skills = payload.skills end
	part("profs", "professions", function()
		local profs = {}
		for _, p in pairs(ownProfs(c)) do profs[#profs + 1] = p end
		return profs
	end)
	part("vend", "vendor prices", function()
		local vend = {}
		for id, v in pairs(DB.vendor) do vend[#vend + 1] = { id, v.p, v.t } end
		return vend
	end)
	part("ledger", "sales ledger", exportLedger)
	part("train", "trainer lists", exportTrainers)
	part("atr", "Auctionator prices", readAuctionator)
	return payload, failed
end

local function export()
	if not LibDeflate then return say("LibDeflate failed to load; the addon files may be incomplete.") end
	local ok, err = xpcall(function()
		local payload, failed = buildPayload()
		local text, rawSize = Core.Encode(payload, LibDeflate, 3)
		showExport(text, rawSize)
		for _, f in ipairs(failed) do say("|cffff8040left out|r %s", f) end
	end, errorText)
	if not ok then say("|cffff4040export failed:|r %s", err) end
end

local function status()
	local c = charData()
	local t = now()
	local function age(ts) return ts and ("%d min ago"):format(math.floor((t - ts) / 60)) or "never" end
	say("AH scan: %s%s", age(DB.ah and DB.ah.t), DB.ah and (" (%d items)"):format(#DB.ah.i) or "")
	say("bank: %s", age(c.bank and c.bank.t))
	local n = 0
	local ok, skills = pcall(readSkills)
	if ok and #skills > 0 then c.skills = skills end
	for name, p in pairs(ownProfs(c)) do
		n = n + 1
		say("profession %s %d/%d: %d recipes, %s", name, p.r, p.m, #p.s, age(p.t))
	end
	if n == 0 then say("professions: none yet, open each profession window once.") end
	local L = ledger()
	local mails, sold = 0, 0
	for _, m in pairs(L.mail) do
		mails = mails + 1
		if m.k == "sold" then sold = sold + 1 end
	end
	local listings = 0
	for _ in pairs(L.auctions) do listings = listings + 1 end
	say("ledger: %d auction mails (%d sales), %d of your listings seen.", mails, sold, listings)
	local adb = auctionatorDB()
	local atrCount = 0
	if adb then for _ in pairs(adb) do atrCount = atrCount + 1 end end
	say("Auctionator: %s", adb and ("%d items in its price database, exported with history"):format(atrCount) or "not found")
	local v = 0
	for _ in pairs(DB.vendor) do v = v + 1 end
	say("vendor prices remembered: %d items", v)
end

---------------------------------------------------------------------------
-- For the Forever Flips window (UI/Main.lua)
---------------------------------------------------------------------------

ns.Say = say
ns.GetDB = function() return DB end
ns.CharData = charData
ns.ReadSkills = readSkills
ns.AuctionatorDB = auctionatorDB
ns.Now = now
--- The AH scan: the browse scan (no 15-minute limit) when the client has it, else the full scan.
ns.StartScan = function()
	if ns.Scan and C_AuctionHouse and C_AuctionHouse.SendBrowseQuery then ns.Scan.Summary() else startScan() end
end
ns.StartFullScan = function() startScan() end
ns.IsAuctionHouseOpen = function() return ahOpen end
--- Whether the open profession window has this recipe (so it can be crafted now).
ns.ProfessionOpenFor = function(spell) return tradeOpen and openRecipes[spell] == true end
--- Crafts `count` of a recipe through the open profession window (the click that calls this is
--- the hardware event crafting needs). Returns true, or false and why not.
ns.CraftRecipe = function(spell, count)
	if C_TradeSkillUI and C_TradeSkillUI.CraftRecipe and C_TradeSkillUI.GetAllRecipeIDs then
		local ok, err = pcall(C_TradeSkillUI.CraftRecipe, spell, count)
		if ok then return true end
		return false, tostring(err)
	end
	if GetNumTradeSkills and DoTradeSkill and GetTradeSkillRecipeLink then
		for i = 1, GetNumTradeSkills() do
			local link = GetTradeSkillRecipeLink(i)
			if link and tonumber(link:match("enchant:(%d+)")) == spell then
				DoTradeSkill(i, count)
				return true
			end
		end
	end
	if GetNumCrafts and DoCraft and GetCraftItemLink then
		for i = 1, GetNumCrafts() do
			local link = GetCraftItemLink(i)
			if link and tonumber(link:match("enchant:(%d+)")) == spell then
				DoCraft(i)
				return true
			end
		end
	end
	return false, "open the profession window for it first"
end

--- Searches the open Auction House for an item: Auctionator's exact search when it is
--- installed, else Blizzard's search box.
ns.SearchAH = function(name)
	if not ahOpen or type(name) ~= "string" or name == "" then return false end
	if Auctionator and Auctionator.API and Auctionator.API.v1 and Auctionator.API.v1.MultiSearchExact then
		if pcall(Auctionator.API.v1.MultiSearchExact, "Forever Flips", { name }) then return true end
	end
	local bar = AuctionHouseFrame and AuctionHouseFrame.SearchBar
	if bar and bar.SearchBox then
		bar.SearchBox:SetText(name)
		if bar.StartSearch then bar:StartSearch() elseif bar.SearchButton then bar.SearchButton:Click() end
		return true
	end
	if BrowseName and AuctionFrameBrowse_Search then
		BrowseName:SetText(name)
		AuctionFrameBrowse_Search()
		return true
	end
	return false
end

--- Puts a shopping list into Auctionator ({ { name, quantity }, ... }); returns the list name.
ns.AuctionatorShoppingList = function(items)
	local api = Auctionator and Auctionator.API and Auctionator.API.v1
	if not (api and api.CreateShoppingList and api.ConvertToSearchString) then return nil, "Auctionator is not loaded" end
	local strings = {}
	for _, it in ipairs(items) do
		local ok, str = pcall(api.ConvertToSearchString, "Forever Flips", { searchString = it[1], isExact = true, quantity = it[2] })
		strings[#strings + 1] = ok and str or ('"' .. it[1] .. '"')
	end
	local ok, err = pcall(api.CreateShoppingList, "Forever Flips", "Forever Flips", strings)
	if not ok then return nil, tostring(err) end
	return "Forever Flips"
end

-- Auctionator keeps only the day it saw a price. To know which is newer, its scans and searches
-- or our scan or TSM's, note the time of every price it records (saved, so it lasts).
local watchedAtr
local function watchAuctionator()
	local adb = Auctionator and Auctionator.Database
	if type(adb) ~= "table" or watchedAtr == adb or type(adb.SetPrice) ~= "function" or not hooksecurefunc then return end
	watchedAtr = adb
	hooksecurefunc(adb, "SetPrice", function(_, key)
		if type(key) ~= "string" or not DB then return end
		DB.atrSeen = DB.atrSeen or {}
		DB.atrSeen[key] = now()
		if ns.App then ns.App.DataChanged() end
	end)
end
ns.WatchAuctionator = watchAuctionator

ns.ReadBagCounts = function() return Core.CountsToList(readBagCounts()) end

---------------------------------------------------------------------------
-- Events and slash command
---------------------------------------------------------------------------

local frame = CreateFrame("Frame")
local handlers = {}

function handlers.ADDON_LOADED(name)
	if name ~= ADDON then return end
	FlipExportDB = FlipExportDB or {}
	DB = FlipExportDB
	DB.chars = DB.chars or {}
	DB.vendor = DB.vendor or {}
	charKey = currentKey()
	local merged = mergeSameCharacter()
	local cutoff = now() - 8 * 86400
	for k, t in pairs(DB.atrSeen or {}) do if t < cutoff then DB.atrSeen[k] = nil end end
	local oldListings = now() - 3 * 86400
	for id, e in pairs(DB.detail or {}) do if type(e) ~= "table" or (e.t or 0) < oldListings then DB.detail[id] = nil end end
	if merged and merged > 0 then say("joined your character's data saved under the old realm name.") end
	if ns.App then
		local ok, err = pcall(ns.App.Init, DB)
		if not ok then say("|cffff4040window failed to start:|r %s", tostring(err)) end
	end
end

function handlers.PLAYER_LOGIN() C_Timer.After(1, watchAuctionator) end

function handlers.AUCTION_HOUSE_SHOW()
	ahOpen = true
	watchAuctionator()
	C_Timer.After(1, queryOwned)
	if ns.App then ns.App.DataChanged() end
end
function handlers.AUCTION_HOUSE_CLOSED()
	ahOpen = false
	-- Auctionator's searches while the AH was open update its prices
	if ns.App then ns.App.DataChanged() end
end
function handlers.OWNED_AUCTIONS_UPDATED() captureOwned() end
function handlers.AUCTION_HOUSE_AUCTION_CREATED() C_Timer.After(0.5, queryOwned) end

local mailPending = false
function handlers.MAIL_INBOX_UPDATE()
	if mailPending then return end
	mailPending = true
	C_Timer.After(1, function()
		mailPending = false
		local ok, added = pcall(scanMail)
		if ok and added and added > 0 then
			say("recorded %d auction mail%s (sales, purchases, expired).", added, added > 1 and "s" or "")
			if ns.App then ns.App.DataChanged() end
		end
	end)
end
function handlers.MAIL_SHOW() handlers.MAIL_INBOX_UPDATE() end

function handlers.UNIT_SPELLCAST_SUCCEEDED(unit, _, spellID)
	pcall(recordCast, unit, spellID)
end

function handlers.REPLICATE_ITEM_LIST_UPDATE()
	if not scanPending then return end
	scanPending = false
	processReplicate()
end

function handlers.BANKFRAME_OPENED() captureBank() end
function handlers.PLAYERBANKSLOTS_CHANGED() if BankFrame and BankFrame:IsShown() then captureBank() end end
function handlers.BANKFRAME_CLOSED() end

local function professionChanged() if ns.App and ns.App.CraftButtonChanged then ns.App.CraftButtonChanged() end end
local function captureThen(fn) return function() fn() professionChanged() end end
function handlers.TRADE_SKILL_SHOW() tradeOpen = true wipe(openRecipes) C_Timer.After(0.5, captureThen(captureTradeSkill)) end
function handlers.TRADE_SKILL_LIST_UPDATE() captureTradeSkill() professionChanged() end
function handlers.TRADE_SKILL_UPDATE() if tradeOpen then captureTradeSkill() professionChanged() end end
function handlers.NEW_RECIPE_LEARNED(recipeID) addLearned(recipeID) end
function handlers.CHAT_MSG_SYSTEM(msg) learnedFromMessage(msg) end
function handlers.TRADE_SKILL_DATA_SOURCE_CHANGED() C_Timer.After(0.5, captureThen(captureTradeSkill)) end
function handlers.TRADE_SKILL_CLOSE() tradeOpen = false wipe(openRecipes) professionChanged() end
function handlers.CRAFT_SHOW() tradeOpen = true wipe(openRecipes) C_Timer.After(0.5, captureThen(captureCraft)) end
function handlers.CRAFT_UPDATE() captureCraft() professionChanged() end
function handlers.CRAFT_CLOSE() tradeOpen = false wipe(openRecipes) professionChanged() end
function handlers.BAG_UPDATE_DELAYED() professionChanged() end

-- On logout and /reload (when the game writes the saved variables): what you carry and who you
-- are, so tools outside the game (the Forever Flips MCP for Claude) see it too.
function handlers.PLAYER_LOGOUT()
	local c = charData()
	local _, classFile = UnitClass("player")
	c.bags = { t = now(), i = readBags() }
	c.info = { t = now(), n = UnitName("player"), r = GetRealmName(), f = UnitFactionGroup("player"), c = classFile, l = UnitLevel("player"), g = GetMoney() }
end

function handlers.MERCHANT_SHOW() C_Timer.After(0.3, captureMerchant) end
function handlers.TRAINER_SHOW() C_Timer.After(0.5, captureTrainer) end
function handlers.MERCHANT_UPDATE() captureMerchant() end

frame:SetScript("OnEvent", function(_, event, ...)
	if event ~= "ADDON_LOADED" and not DB then return end
	local h = handlers[event]
	if h then h(...) end
end)
for event in pairs(handlers) do
	pcall(frame.RegisterEvent, frame, event) -- some events only exist on some clients
end

SLASH_FLIPEXPORT1 = "/flip"
SLASH_FLIPEXPORT2 = "/flipexport"
SlashCmdList.FLIPEXPORT = function(msg)
	local cmd = (msg or ""):lower():match("^%s*(%S*)")
	if cmd == "scan" then ns.StartScan()
	elseif cmd == "fullscan" then startScan()
	elseif cmd == "graph" and ns.App then ns.App.GraphCommand((msg or ""):match("^%s*%S+%s*(.*)$"))
	elseif cmd == "export" then export()
	elseif cmd == "status" then status()
	elseif cmd == "" and ns.App then ns.App.Toggle()
	elseif cmd == "tsm" then
		DB.ui = DB.ui or {}
		DB.ui.quietTsm = DB.ui.quietTsm == false
		say(DB.ui.quietTsm and "TSM stays out of sight (its windows, tooltips and minimap icon off). Applies from the next /reload." or "TSM is left as it is from now on. Turn its windows and tooltips back on in TSM's own settings (/tsm).")
	else
		say("|cffffff00/flip|r opens Forever Flips; |cffffff00/flip scan|r (AH open; no limit), |cffffff00/flip fullscan|r (price levels of everything; once per 15 min), |cffffff00/flip graph <item>|r (price history; or alt-click an item), |cffffff00/flip export|r (for the website), |cffffff00/flip status|r")
		say("Open your bank, each profession window and your profession trainers once so they're included.")
	end
end
