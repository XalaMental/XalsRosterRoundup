-- Roster.lua
-- Xal's Roster Roundup
--
-- Data model + CRUD for guild roster tracking. Supports multiple guilds
-- (tabs appear in the UI only when more than one exists) and a per-main
-- list of linked alts.
--
-- Schema (per guild):
-- {
--   name = "Guild Name",
--   members = {
--     [charName] = {
--       charName = "Playername",
--       nickname = "",
--       isMain = true/false,
--       confirmedMain = true/false, -- true only once explicitly locked via
--                                    -- the "Main" button - see ConfirmMain
--       linkedMain = "MainCharName", -- only set when isMain == false
--       profession1 = "", -- two separate fields since every character has
--       profession2 = "", -- up to two primary professions, each with its
--                          -- own independent Tab-autocomplete
--       reasons = { Raid = true, Dungeon = false, Achievements = false, Mounts = false },
--       reviewed = true/false, -- false only for a brand-new auto-synced
--                               -- member nobody has opened the profile of
--                               -- yet - see MarkReviewed
--       isOfficer = true/false, -- a label/color only, GRANTS NO extra
--                                -- addon permissions (confirmed 2026-08-12
--                                -- - only the Guild Master can edit)
--       notes = "", -- private GM-only notes, like WoW's own officer note -
--                    -- not shown to the member themselves or other players
--     },
--   },
-- }
XRR = XRR or {}
XRR.Roster = {}
local R = XRR.Roster

-- Everything is stored account-wide (XRR_DB): one roster per guild, kept under
-- the guild's name, so an account with characters in different guilds simply
-- holds each guild side by side. (There used to be a per-character storage
-- switch; it was removed - it added nothing over this and cut the Guild
-- Master's linked alts off from the Guild Master tools.) XRR_CharDB is still
-- declared because the .toc lists it as a per-character saved variable; any
-- roster a character kept there is left untouched, just no longer read.
XRR_DB = XRR_DB or {}
XRR_CharDB = XRR_CharDB or {}
XRR_DB.storageScope = nil

local function ActiveStore()
    XRR_DB.guilds = XRR_DB.guilds or {}
    return XRR_DB.guilds
end

-- Lets other files (the new-member/rank-change alert icons) react the
-- instant something they care about changes, instead of only on the next
-- full roster sync - a member getting reviewed or a rank-change list
-- getting dismissed both happen without a real GUILD_ROSTER_UPDATE firing.
local syncCallbacks = {}
function R:OnSync(fn)
    table.insert(syncCallbacks, fn)
end
local function NotifySync(guild)
    for _, fn in ipairs(syncCallbacks) do fn(guild) end
end
R.notifyFn = NotifySync

function R:GetGuilds()
    return ActiveStore()
end

-- The guild you're ACTUALLY in right now - NOT just the first entry in the
-- store. Account-wide storage can hold more than one guild (different
-- characters on the same account, or just having tested on more than one
-- guild), so `R:GetGuilds()[1]` silently reads whichever guild happened to
-- be added first, not necessarily the one you're currently logged into.
-- This is what was showing a real, large guild's "350 new members" while
-- actually logged into a small test guild - both were sitting in the same
-- account-wide store, and every page was blindly reading index 1.
function R:GetCurrentGuild()
    if not IsInGuild() then return nil end
    local guildName = GetGuildInfo("player")
    if not guildName then return nil end
    for _, g in ipairs(ActiveStore()) do
        if g.name == guildName then
            return g
        end
    end
    return nil
end

function R:AddGuild(guildName)
    local guilds = ActiveStore()
    table.insert(guilds, { name = guildName, members = {} })
    return guilds[#guilds]
end

function R:GetGuild(index)
    return ActiveStore()[index]
end

function R:RemoveGuild(index)
    table.remove(ActiveStore(), index)
end

-- Officer tools ----------------------------------------------------------------
-- Personal officer preferences, kept account-wide (not per guild).
local OFFICER_DEFAULTS = {
    checkInMessage = "Hey {player}, haven't seen you in a while - everything okay? We'd love to have you back in {guild}.",
    inactiveDays = 30,
    syncEnabled = true,
}

function R:GetOfficerDB()
    XRR_DB.officer = XRR_DB.officer or {}
    for k, v in pairs(OFFICER_DEFAULTS) do
        if XRR_DB.officer[k] == nil then XRR_DB.officer[k] = v end
    end
    return XRR_DB.officer
end

function R:GetInactiveDays()
    return math.max(1, tonumber(R:GetOfficerDB().inactiveDays) or 30)
end

-- Lets other files (Sync.lua) tell the UI that something changed.
function R:NotifyChanged(guild)
    local fn = R.notifyFn
    if fn then fn(guild) end
end

-- Promotion rules: days in a rank before someone is ready for the next one.
-- guild.promotionRules[rankOrder] = days (no entry = off). Set by the Guild
-- Master (and shared with officers through Sync).
function R:SetPromotionRule(guild, rankOrder, days)
    guild.promotionRules = guild.promotionRules or {}
    days = tonumber(days) or 0
    guild.promotionRules[rankOrder] = (days > 0) and math.floor(days) or nil
    guild.promotionRulesAt = time()
    R:NotifyChanged(guild)
end

-- Members who've been in their rank long enough, and that this player can
-- actually promote (CanGuildPromote, and only up to a rank below their own).
function R:GetPromotionCandidates(guild)
    local out = {}
    if not guild or not (CanGuildPromote and CanGuildPromote()) then return out end
    local rules = guild.promotionRules or {}
    if next(rules) == nil then return out end
    local _, _, myRankIndex = GetGuildInfo("player")
    local myOrder = (myRankIndex or 0) + 1
    local nameByOrder = {}
    for _, rank in ipairs(R.GetGuildRankNames()) do nameByOrder[rank.order] = rank.name end
    for charName, m in pairs(guild.members) do
        local days = m.rankOrder and rules[m.rankOrder]
        if days and days > 0 and m.rankOrder > 1 and not R:IsOwnCharacter(charName) then
            local targetOrder = m.rankOrder - 1
            if myOrder == 1 or targetOrder > myOrder then
                local since = R:GetPromotedDate(guild, charName) or R:GetJoinDate(guild, charName)
                if since then
                    local inRank = math.floor((time() - since) / 86400)
                    if inRank >= days then
                        table.insert(out, {
                            charName = charName, rankName = m.rankName, targetOrder = targetOrder,
                            targetName = nameByOrder[targetOrder] or "?", days = inRank, rule = days,
                        })
                    end
                end
            end
        end
    end
    table.sort(out, function(a, b) return a.days > b.days end)
    return out
end

-- Strikes: a dated list of problems per member, kept apart from notes.
function R:AddStrike(guild, charName, text)
    local m = guild.members[charName]
    text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if not m or text == "" then return end
    m.strikes = m.strikes or {}
    table.insert(m.strikes, { at = time(), text = text:sub(1, 120) })
    R:AddLogEntry(guild, "note", charName .. " got a strike: " .. text:sub(1, 120))
end

function R:RemoveStrike(guild, charName, index)
    local m = guild.members[charName]
    if m and m.strikes and m.strikes[index] then
        table.remove(m.strikes, index)
    end
end

-- Online count, level split and online-by-class, from the live roster.
function R:GetOverview()
    local total = GetNumGuildMembers()
    local online, maxLevel, below = 0, 0, 0
    local cap = GetMaxLevelForPlayerExpansion and GetMaxLevelForPlayerExpansion() or (XRR.IsForever and 60 or 90)
    local byClass = {}
    for i = 1, total do
        local name, _, _, level, className, _, _, _, isOnline = GetGuildRosterInfo(i)
        if name then
            if level and level >= cap then maxLevel = maxLevel + 1 else below = below + 1 end
            if isOnline then
                online = online + 1
                if className then byClass[className] = (byClass[className] or 0) + 1 end
            end
        end
    end
    local classes = {}
    for cls, n in pairs(byClass) do table.insert(classes, { name = cls, n = n }) end
    table.sort(classes, function(a, b) if a.n ~= b.n then return a.n > b.n end return a.name < b.name end)
    return { total = total, online = online, maxLevel = maxLevel, below = below, classes = classes }
end

-- Login check -----------------------------------------------------------------
-- The first full roster read of a session (the "login pass") compares the
-- roster saved at logoff with the live one. Joins and rank changes it finds
-- there, and members who are gone and weren't seen this session, happened
-- while you were away: they wait in guild.awayChanges for you to review on
-- the Log page instead of going straight into the Log with today's date.
R.sessionStart = time()
local loginPassDone, awaySinceCaptured = {}, {}

function R:GetAwayChanges(guild)
    return (guild and guild.awayChanges) or {}
end

function R:AddAwayToLog(guild, index)
    local change = guild.awayChanges and guild.awayChanges[index]
    if not change then return end
    R:AddLogEntry(guild, change.category, change.text .. " (while you were away)", change.time)
    table.remove(guild.awayChanges, index)
end

function R:AddAllAwayToLog(guild)
    for _, change in ipairs(guild.awayChanges or {}) do
        R:AddLogEntry(guild, change.category, change.text .. " (while you were away)", change.time)
    end
    guild.awayChanges = {}
end

function R:ClearAway(guild)
    guild.awayChanges = {}
end

-- Members --------------------------------------------------------------

function R:AddMember(guild, charName)
    guild.members[charName] = {
        charName = charName,
        nickname = "",
        isMain = true,
        -- Everyone who joins is a main automatically; they only become an alt
        -- if someone links them to a main (see ConvertToAlt).
        confirmedMain = true,
        linkedMain = nil,
        profession1 = "",
        profession2 = "",
        reasons = {},
        reviewed = false,
        isOfficer = false,
        notes = "",
        officerNote = "",
        customNotes = "",
        -- The moment this addon first saw them - Blizzard's API has no real
        -- join-date field, so this is an approximation (their actual guild
        -- join date if they were added before this addon ever synced them).
        -- Drives the "Date Joined" stat on their profile card.
        firstSeenTime = time(),
    }
    return guild.members[charName]
end

function R:AddAlt(guild, charName, mainCharName)
    guild.members[charName] = {
        charName = charName,
        nickname = "",
        isMain = false,
        linkedMain = mainCharName,
        profession1 = "",
        profession2 = "",
        reasons = {},
        reviewed = false,
        isOfficer = false,
        notes = "",
        officerNote = "",
        customNotes = "",
        firstSeenTime = time(),
    }
    return guild.members[charName]
end

-- "27 Apr '25" style short date, used by the profile card's Date Joined/
-- Promoted stats. WoW's Lua sandbox exposes the standard `date` global
-- (same family as `time()`, already used elsewhere in this addon).
function R.FormatDate(unixTime)
    if not unixTime then return "-" end
    return date("%d %b '%y", unixTime)
end

-- ── Manual date overrides (Date Joined / Promoted / Birthday) ──────────
-- This addon can only ever auto-track a date from the moment it first
-- witnesses something (firstSeenTime for joining, guild.rankChanges for a
-- promotion) - anyone already in the guild before the addon started
-- tracking, or a rank change that happened while it wasn't running, has no
-- real recorded date at all. GRM solves this with a manual set/clear per
-- field (researched 2026-09-29, GRM_Core.lua's SetJoinDate/SetPromoDate/
-- SetBirthdayFrameLogic, real live install) - same shape here: an override
-- value that wins over the auto-tracked one when present, plus a separate
-- "explicitly marked unknown" flag so a GM can clear a wrong auto-guess
-- without a new one immediately reappearing on the next sync.
R.MONTH_NAMES = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local DAYS_IN_MONTH = { 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 } -- Feb=29, leap-checked separately

local function IsLeapYear(year)
    return (year % 4 == 0 and year % 100 ~= 0) or (year % 400 == 0)
end

-- year may be nil (Birthday has no tracked year) - Feb 29 is allowed either
-- way (treated as a leap year when no specific year is given, matching
-- GRM's own Birthday behavior of always allowing Feb 29).
function R.IsValidDate(day, month, year)
    if not day or not month then return false end
    if month < 1 or month > 12 then return false end
    local maxDay = DAYS_IN_MONTH[month]
    if month == 2 and year and not IsLeapYear(year) then
        maxDay = 28
    end
    return day >= 1 and day <= maxDay
end

function R:SetJoinDateOverride(guild, charName, day, month, year)
    local m = guild.members[charName]
    if not m or not R.IsValidDate(day, month, year) then return false end
    m.joinDateOverride = time({ year = year, month = month, day = day, hour = 12 })
    m.joinDateUnknown = false
    return true
end

function R:ClearJoinDateOverride(guild, charName, markUnknown)
    local m = guild.members[charName]
    if not m then return end
    m.joinDateOverride = nil
    m.joinDateUnknown = markUnknown and true or false
end

-- The override wins when set; otherwise falls back to the auto-tracked
-- firstSeenTime UNLESS it's been explicitly marked unknown (a GM clearing a
-- wrong auto-guess shouldn't just have it reappear).
function R:GetJoinDate(guild, charName)
    local m = guild.members[charName]
    if not m then return nil end
    if m.joinDateOverride then return m.joinDateOverride end
    if m.joinDateUnknown then return nil end
    return m.firstSeenTime
end

-- Same auto-vs-override split as Date Joined, but the "auto" side is
-- whatever's most recently recorded in guild.rankChanges for this member
-- (already tracked elsewhere for the activity log) rather than a field on
-- the member itself.
function R:GetAutoPromotedTime(guild, charName)
    local latest
    for _, change in ipairs(guild.rankChanges or {}) do
        if change.charName == charName and change.time then
            latest = change.time
        end
    end
    return latest
end

function R:SetPromotedOverride(guild, charName, day, month, year)
    local m = guild.members[charName]
    if not m or not R.IsValidDate(day, month, year) then return false end
    m.promotedOverride = time({ year = year, month = month, day = day, hour = 12 })
    m.promotedUnknown = false
    return true
end

function R:ClearPromotedOverride(guild, charName, markUnknown)
    local m = guild.members[charName]
    if not m then return end
    m.promotedOverride = nil
    m.promotedUnknown = markUnknown and true or false
end

function R:GetPromotedDate(guild, charName)
    local m = guild.members[charName]
    if not m then return nil end
    if m.promotedOverride then return m.promotedOverride end
    if m.promotedUnknown then return nil end
    return R:GetAutoPromotedTime(guild, charName)
end

-- Birthday has no real source at all (Blizzard tracks nothing like it) -
-- always manual, day/month only, same as GRM.
function R:SetBirthday(guild, charName, day, month)
    local m = guild.members[charName]
    if not m or not R.IsValidDate(day, month, nil) then return false end
    m.birthday = { day = day, month = month }
    return true
end

function R:ClearBirthday(guild, charName)
    local m = guild.members[charName]
    if not m then return end
    m.birthday = nil
end

-- A member nobody has touched yet: no nickname, notes, professions,
-- birthday or manual dates, and not linked as anyone's alt. The
-- Roster list marks these with an asterisk so you can see at a glance who
-- still needs filling in.
function R:IsUntouched(m)
    if not m then return false end
    local function Blank(s) return s == nil or s == "" end
    return Blank(m.nickname) and Blank(m.notes) and Blank(m.officerNote) and Blank(m.customNotes)
        and Blank(m.profession1) and Blank(m.profession2)
        and not m.birthday and not m.joinDateOverride and not m.joinDateUnknown
        and not m.promotedOverride and not m.linkedMain
end

function R:GetBirthday(guild, charName)
    local m = guild.members[charName]
    return m and m.birthday or nil
end

-- Birthdays and guild anniversaries coming up within daysAhead days (0 =
-- today), soonest first. A birthday is only ever what was typed in by hand.
-- An anniversary needs a join date that can be trusted: one set by hand, or
-- one the addon watched happen - a member who was already in the guild when
-- the addon first looked has no real join date, so none is guessed. The
-- first anniversary is one year after joining.
function R:GetUpcomingDates(guild, daysAhead)
    daysAhead = daysAhead or 7
    local now = date("*t")
    local today = time({ year = now.year, month = now.month, day = now.day, hour = 12 })
    local function IsLeap(y) return (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0 end
    -- Days until the next time this day/month comes round, and the year it
    -- falls in. A 29 Feb counts as 28 Feb in years without one.
    local function Next(day, month)
        local y = now.year
        for _ = 1, 2 do
            local d = day
            if month == 2 and d == 29 and not IsLeap(y) then d = 28 end
            local away = math.floor((time({ year = y, month = month, day = d, hour = 12 }) - today) / 86400 + 0.5)
            if away >= 0 then return away, y end
            y = y + 1
        end
    end
    local out = {}
    for name, m in pairs(guild.members) do
        local b = m.birthday
        if b and b.day and b.month then
            local away = Next(b.day, b.month)
            if away and away <= daysAhead then
                table.insert(out, { charName = name, kind = "birthday", daysAway = away,
                    day = b.day, month = b.month, className = m.className })
            end
        end
        if m.joinDateOverride or m.joinWitnessed then
            local joined = R:GetJoinDate(guild, name)
            if joined then
                local jd = date("*t", joined)
                local away, y = Next(jd.day, jd.month)
                local years = y and (y - jd.year)
                if away and away <= daysAhead and years and years >= 1 then
                    table.insert(out, { charName = name, kind = "anniversary", daysAway = away,
                        day = jd.day, month = jd.month, years = years, className = m.className })
                end
            end
        end
    end
    table.sort(out, function(a, b)
        if a.daysAway ~= b.daysAway then return a.daysAway < b.daysAway end
        return a.charName < b.charName
    end)
    return out
end

function R.FormatBirthday(day, month)
    if not day or not month then return "-" end
    return day .. " " .. (R.MONTH_NAMES[month] or "?")
end

-- Re-flags an EXISTING member (already synced in as a Main, per
-- SyncFromLiveGuild) as an alt linked to mainCharName - this is how "Add
-- Alt" actually works now, not creating a brand-new typed entry. Since this
-- is a guild roster, anyone eligible to be someone's alt is already a
-- tracked member by definition (confirmed 2026-08-12: "if they aren't in
-- the guild, they wouldn't be in the guild roster"). Their own profile data
-- (nickname/professions/reasons) is preserved, not wiped.
function R:ConvertToAlt(guild, charName, mainCharName)
    local m = guild.members[charName]
    if not m then return end
    m.isMain = false
    m.linkedMain = mainCharName
    m.confirmedMain = false
end

-- Breaks the link: they go straight back to being a main (everyone is a
-- main unless linked to one), free to be linked to someone else.
function R:UnlinkAlt(guild, charName)
    local m = guild.members[charName]
    if not m then return end
    m.isMain = true
    m.linkedMain = nil
    m.confirmedMain = true
end

-- What the "Main" button does - whether promoting an existing alt back, or
-- explicitly confirming a plain default-synced member. This EXPLICIT
-- confirmation is what permanently excludes them from ever showing up as
-- an alt candidate for anyone else, distinct from the default sync state
-- (confirmed 2026-08-12): a member who's simply sitting at the default
-- isMain=true from auto-sync is still a valid alt candidate for someone
-- else until an officer deliberately locks them in via this button.
--
-- If charName was someone's alt, this is a real SWAP, not just a promotion
-- - the character they were linked to becomes THEIR alt instead, rather
-- than being left standing alone as a second confirmed main. This is what
-- actually lets someone switch which character is "the main" over a season
-- (confirmed 2026-08-12: "there are certain people that start off a season
-- as a healer main and end up a tank main... they need to be able to
-- switch their mains").
function R:ConfirmMain(guild, charName)
    local m = guild.members[charName]
    if not m then return end
    local previousMain = m.linkedMain

    m.isMain = true
    m.linkedMain = nil
    m.confirmedMain = true

    if previousMain and previousMain ~= charName then
        local oldMain = guild.members[previousMain]
        if oldMain then
            oldMain.isMain = false
            oldMain.linkedMain = charName
            oldMain.confirmedMain = false
        end
    end
end

function R:RemoveMember(guild, charName)
    guild.members[charName] = nil
    -- Any alts pointing at this member as their main are orphaned - clear
    -- their link rather than leaving a dangling reference.
    for _, m in pairs(guild.members) do
        if m.linkedMain == charName then
            m.linkedMain = nil
        end
    end
end

-- Former members -------------------------------------------------------------
-- Someone who leaves keeps their whole record (notes, alt link, strikes and so
-- on) in guild.formerMembers, with room to write down why they left. If they
-- rejoin, the record is put back on them.
local MAX_FORMER = 500

-- What belongs to the person rather than to one stay in the guild. Join and
-- promotion dates are left out: a rejoin starts those again.
local KEPT_FIELDS = {
    "nickname", "notes", "officerNote", "customNotes", "profession1", "profession2",
    "reasons", "birthday", "strikes", "rankHistory", "pastStays",
    "isMain", "confirmedMain", "linkedMain", "_fv", "_ft",
}

function R:GetFormerStore(guild)
    if not guild.formerMembers then
        guild.formerMembers = {}
        -- Departures from before this list existed: only the basics survived.
        for _, l in ipairs(guild.leavers or {}) do
            if l.name and not guild.members[l.name] and not guild.formerMembers[l.name] then
                guild.formerMembers[l.name] = {
                    name = l.name, rank = l.rank, level = l.level, className = l.className,
                    joinedAt = l.joinedAt, leftAt = l.leftAt, reason = "",
                }
            end
        end
    end
    return guild.formerMembers
end

function R:RememberFormer(guild, m)
    local store = R:GetFormerStore(guild)
    local joinedAt = m.joinDateOverride
    if not joinedAt and not m.joinDateUnknown then joinedAt = m.firstSeenTime end
    store[m.charName] = {
        name = m.charName, rank = m.rankName, level = m.level, className = m.className,
        guid = m.guid, joinedAt = joinedAt, leftAt = time(), reason = "", record = m,
    }
    local count, oldestName, oldestAt = 0, nil, nil
    for name, entry in pairs(store) do
        count = count + 1
        if not oldestAt or (entry.leftAt or 0) < oldestAt then
            oldestName, oldestAt = name, entry.leftAt or 0
        end
    end
    if count > MAX_FORMER then store[oldestName] = nil end
end

-- Gives a newly added member their old record back. Matched by name, or by
-- GUID if they came back under a new name; a different character who only
-- shares the name is left alone. Returns true when something was restored.
function R:RestoreFormer(guild, m, guid)
    local store = R:GetFormerStore(guild)
    local key = m.charName
    local entry = store[key]
    if entry and entry.guid and guid and entry.guid ~= guid then entry = nil end
    if not entry and guid then
        for name, other in pairs(store) do
            if other.guid == guid then key, entry = name, other break end
        end
    end
    if not entry then return false end

    local old = entry.record
    if old then
        for _, field in ipairs(KEPT_FIELDS) do
            if old[field] ~= nil then m[field] = old[field] end
        end
        m.linkedMain = old.linkedMain
        -- Their main has been forgotten or never existed: they come back as a
        -- main instead of pointing at nobody.
        if m.linkedMain and not guild.members[m.linkedMain] and not store[m.linkedMain] then
            m.linkedMain, m.isMain, m.confirmedMain = nil, true, true
        end
        -- Officer sync treats these as untouched for the new stay.
        for _, key2 in ipairs({ "joinov", "joinunk", "promov" }) do
            if m._fv then m._fv[key2] = nil end
            if m._ft then m._ft[key2] = nil end
        end
    end
    m.pastStays = m.pastStays or {}
    table.insert(m.pastStays, { joinedAt = entry.joinedAt, leftAt = entry.leftAt, reason = entry.reason })
    while #m.pastStays > 5 do table.remove(m.pastStays, 1) end
    store[key] = nil
    return true
end

function R:SetFormerReason(guild, name, text)
    local entry = R:GetFormerStore(guild)[name]
    if entry then entry.reason = text or "" end
end

function R:ForgetFormer(guild, name)
    R:GetFormerStore(guild)[name] = nil
end

-- Newest departure first.
function R:GetFormerList(guild)
    local out = {}
    for _, entry in pairs(R:GetFormerStore(guild)) do table.insert(out, entry) end
    table.sort(out, function(a, b)
        if (a.leftAt or 0) ~= (b.leftAt or 0) then return (a.leftAt or 0) > (b.leftAt or 0) end
        return a.name < b.name
    end)
    return out
end

-- Alts of a former member: still in the guild, or gone as well.
function R:GetFormerAlts(guild, mainName)
    local out = {}
    for name, m in pairs(guild.members) do
        if m.linkedMain == mainName then table.insert(out, name) end
    end
    for name, entry in pairs(R:GetFormerStore(guild)) do
        if entry.record and entry.record.linkedMain == mainName then
            table.insert(out, name .. " (left)")
        end
    end
    table.sort(out)
    return out
end

-- Returns only Main entries, for the condensed left-column list. This
-- includes BOTH confirmed and unconfirmed Mains - the left list just shows
-- who's currently a Main, it isn't about alt-eligibility.
function R:GetMains(guild)
    local mains = {}
    for _, m in pairs(guild.members) do
        if m.isMain then
            table.insert(mains, m)
        end
    end
    -- Confirmed Mains sort to the top (2026-09-29 - "any character with a
    -- main should be on top of the list, so I don't have to keep scrolling
    -- down after I set a main"), alphabetical within each group.
    table.sort(mains, function(a, b)
        if a.confirmedMain ~= b.confirmedMain then
            return a.confirmedMain
        end
        return a.charName < b.charName
    end)
    return mains
end

-- Who can be offered as someone's alt: any main that has no alts of its
-- own (a main with alts would leave them dangling), other than the main
-- being edited.
function R:GetAltCandidates(guild, excludeCharName)
    local hasAlts = {}
    for _, m in pairs(guild.members) do
        if not m.isMain and m.linkedMain then hasAlts[m.linkedMain] = true end
    end
    local candidates = {}
    for _, m in pairs(guild.members) do
        if m.isMain and not hasAlts[m.charName] and m.charName ~= excludeCharName then
            table.insert(candidates, m)
        end
    end
    table.sort(candidates, function(a, b) return a.charName < b.charName end)
    return candidates
end

-- Finds-or-creates a guild entry matching the character's REAL current
-- guild, and adds any live guild-roster member who isn't already tracked -
-- without touching data already entered for members that exist. This is
-- what actually populates the left-column list from your real guild instead
-- of starting empty and requiring "+Add Member" once per person by hand
-- (caught 2026-08-12: the panel had no auto-population at all, which read
-- as "broken" since a fresh install just shows nothing).
-- Real, live-from-the-API officer status (2026-09-20) - NOT a manual label
-- anymore. Confirmed against Blizzard's own client source
-- (Blizzard_GuildControlUI.xml/.lua): the Rank Permissions panel's "Is
-- Officer" master checkbox is CheckButton id="22", and its OnShow handler
-- reads it straight off `flags[self.OfficerCheckbox:GetID()]` - i.e. flag
-- index 22 in whatever C_GuildInfo.GuildControlGetRankFlags(rankOrder)
-- returns. rankOrder is 1-based (rank 0 from GetGuildRosterInfo = rankOrder
-- 1), hence the +1.
local function IsOfficerRank(rankIndex)
    if not (C_GuildInfo and C_GuildInfo.GuildControlGetRankFlags) then return false end
    local ok, flags = pcall(C_GuildInfo.GuildControlGetRankFlags, rankIndex + 1)
    if not ok or not flags then return false end
    return flags[22] == true
end

-- Every real, editable guild rank in order, for the Roster page's rank
-- dropdown (confirmed 2026-09-21: promote/demote needs to be "pick a rank
-- from a list," not two single-step buttons - matches how GRM's own member
-- panel does it, and how Blizzard's real client-side rank rules actually
-- work: you can only move one step at a time, so jumping straight to a
-- rank several tiers away needs several Promote/Demote calls chained
-- together, which single-step buttons can't do in one click).
-- GuildControlGetRankName/GuildControlGetNumRanks are real, freely-callable
-- globals (not namespaced under C_GuildInfo) - confirmed against Blizzard's
-- own GuildRoster.lua and GuildControlUI.lua, which both call these with no
-- special permission check. rankOrder starts at 2 - order 1 is always the
-- Guild Master's own rank, which isn't a real "promote someone to" target
-- (that's a separate, much bigger "transfer guild leadership" action).
function R.GetGuildRankNames()
    local out = {}
    if not (GuildControlGetNumRanks and GuildControlGetRankName) then return out end
    local numRanks = GuildControlGetNumRanks()
    for order = 2, numRanks do
        table.insert(out, { order = order, name = GuildControlGetRankName(order) })
    end
    return out
end

-- Pure calculation only - NOT an execution function. Three straight wrong
-- attempts to actually perform a rank change from plain Lua all threw a
-- real ADDON_ACTION_FORBIDDEN (2026-09-21/22): chaining Promote/Demote
-- calls with a timer between them, chaining them with no delay at all, and
-- finally a single C_GuildInfo.SetGuildRankOrder call straight from a
-- StaticPopup's own OnAccept. All three are real user-triggered code paths
-- in the everyday sense, but none of them satisfy Blizzard's actual
-- "AllowedWhenUntainted" requirement for these functions - that apparently
-- needs a genuine secure-template click, not just any click handler.
-- GRM itself never calls C_GuildInfo.Promote/Demote/SetGuildRankOrder
-- directly either - GRM_Macro_Tool.lua builds real macros using the native
-- /gpromote and /gdemote slash commands and has the officer physically
-- click them. GuildPanel.lua does the same now: this function only works
-- out the direction and how many real clicks it'll take, the actual click
-- happens on a real secure macro button there.
function R:GetRankSteps(guild, charName, targetOrder)
    local m = guild.members[charName]
    if not m or not m.rankOrder then return nil end
    local diff = targetOrder - m.rankOrder
    if diff == 0 then return nil end
    return { direction = diff < 0 and "promote" or "demote", steps = math.abs(diff) }
end

function R:SyncFromLiveGuild()
    if not IsInGuild() then return nil end
    local guildName = GetGuildInfo("player")
    if not guildName then return nil end

    local guilds = ActiveStore()
    local guild
    for _, g in ipairs(guilds) do
        if g.name == guildName then
            guild = g
            break
        end
    end
    if not guild then
        guild = R:AddGuild(guildName)
    end

    -- "Sync" means the roster actually matches the live guild - added AND
    -- removed, not just added. Before this fix, a member who left (kicked,
    -- quit, or a stale test character) stayed in guild.members forever,
    -- which is exactly what was inflating "unreviewed" counts with people
    -- no longer even in the guild (confirmed via screenshot - a guild with
    -- a handful of real members was showing 350+ "new" members).
    -- Real WoW rank changes (someone got promoted/demoted by an officer),
    -- NOT this addon's own "isOfficer" flag - that flag is just a label the
    -- Guild Master types in on this addon's own Guild Master page, stored
    -- only in THIS player's own SavedVariables, with no connection to
    -- another officer's own separate copy of the addon or to the game's
    -- real rank system. It genuinely can't detect what another player did.
    -- Live rank names, read straight from GetGuildRosterInfo, are real
    -- shared server state every player's client can see - that's the only
    -- thing an addon can actually compare across logins to catch a change.
    if not guild.autoMainDone then
        for _, m in pairs(guild.members) do
            if m.isMain and not m.linkedMain then m.confirmedMain = true end
        end
        guild.autoMainDone = true
    end
    guild.rankChanges = guild.rankChanges or {}
    guild.bans = guild.bans or {}
    guild.bannedRejoins = guild.bannedRejoins or {}

    local isLoginPass = not loginPassDone[guild.name]
    if isLoginPass and not awaySinceCaptured[guild.name] then
        awaySinceCaptured[guild.name] = true
        guild.awaySince = guild.lastSyncAt
    end
    guild.awayChanges = guild.awayChanges or {}
    local function Away(category, text)
        table.insert(guild.awayChanges, { category = category, text = text, time = time() })
        while #guild.awayChanges > 200 do table.remove(guild.awayChanges, 1) end
    end

    local seen = {}
    local numMembers = GetNumGuildMembers()

    -- Forever's layering can hand back a roster that belongs to a different
    -- guild (or a mix). Blizzard's own club data for the guild you are in is
    -- the second opinion: if the two disagree on how many members there are,
    -- this read is not trusted at all - nothing is added, updated or logged
    -- from it - and it is tried again a few seconds later.
    if XRR.IsForever and C_Club and C_Club.GetGuildClubId and C_Club.GetClubMembers then
        local clubId = C_Club.GetGuildClubId()
        local clubList = clubId and C_Club.GetClubMembers(clubId)
        if not clubList or #clubList ~= numMembers then
            if not R.foreverRetryPending then
                R.foreverRetryPending = true
                C_Timer.After(5, function()
                    R.foreverRetryPending = false
                    if IsInGuild() then C_GuildInfo.GuildRoster() end
                end)
            end
            return guild
        end
    end

    -- Clear out placeholder entries an earlier version already saved.
    for key in pairs(guild.members) do
        if type(key) == "string" and key:find("|K", 1, true) then
            guild.members[key] = nil
            if guild.pendingLeave then guild.pendingLeave[key] = nil end
        end
    end

    -- First-ever sync for this guild (nothing tracked yet) is a silent
    -- baseline: everyone currently in the guild "joined" before this addon
    -- was watching, so logging them all as joins is just noise.
    local startCount = 0
    for _ in pairs(guild.members) do
        startCount = startCount + 1
    end
    local silentJoins = startCount == 0

    for i = 1, numMembers do
        -- Rank index 0 is ALWAYS the Guild Master - a hard rule of WoW's
        -- rank system, not something a guild can configure away, unlike
        -- "officer" which has no equivalent universal API flag (every guild
        -- names/structures its own ranks).
        -- 5th return is the LOCALIZED class name ("Druid"), not a file
        -- token - confirmed against the real API signature, not guessed
        -- (classFileName is a separate, later return this addon doesn't
        -- need since this string is already display-ready). 17th and last
        -- return is the member's real GUID (confirmed against the real API
        -- signature) - needed for C_GuildInfo.SetGuildRankOrder, the same
        -- function Blizzard's own rank dropdown uses.
        local name, rankName, rankIndex, level, className, _, _, _, _, _, _, _, _, _, _, _, guid = GetGuildRosterInfo(i)
        -- Forever can hand back hidden ("secret") names and GUIDs that show up
        -- as placeholders like "|Ks54|k". Those are not real names - storing
        -- them made garbage rows - so such a row is simply skipped.
        if issecretvalue and (issecretvalue(name) or issecretvalue(guid)) then
            name, guid = nil, nil
        elseif type(name) == "string" and name:find("|K", 1, true) then
            name, guid = nil, nil
        end
        -- Confirmed real Blizzard client bug (GRM's own code names it
        -- directly, GRM_ScanRoster.lua: "This started happening in 12.0.1
        -- shortly after logging in... subsequent scans seem to show the
        -- proper guild member") - the roster read right after login can
        -- come back with a real-looking entry count but a blank/wrong GUID
        -- on some rows, and that unreliability isn't limited to the GUID
        -- field alone. This was the actual cause of the mass "X joined the
        -- guild" burst on every login (confirmed via screenshot, ~70 false
        -- entries) - real existing members briefly not matching their own
        -- already-tracked record on that first bad pass. Skipping any
        -- entry with no real GUID this pass - not logging anything for it,
        -- not even marking it seen - means it just gets picked up cleanly
        -- on the next throttled pass once the client has real data, same
        -- as GRM's own guard.
        -- A row that exists counts as "still in the guild" even when its
        -- other data is bad this pass (blank GUID right after login).
        -- Skipping the row's UPDATE is right; treating it as ABSENT is what
        -- turned a bad login read into a wave of fake "left" entries
        -- followed by a wave of fake "joined" entries once real data came in.
        if name then
            seen[name:match("^([^-]+)") or name] = true
        end
        if name and guid and guid ~= "" then
            local shortName = name:match("^([^-]+)") or name
            local m = guild.members[shortName]
            if not m then
                -- Before treating this as a genuine new member: the same
                -- real person can already be tracked under a different key
                -- if their name string ever came back formatted
                -- differently between sessions (realm suffix present one
                -- login and not the next, etc.) - their GUID doesn't
                -- change, so a GUID match elsewhere in guild.members means
                -- "re-key this existing record," not "log a new join."
                local existingKey
                for key, existing in pairs(guild.members) do
                    if existing.guid and existing.guid == guid then
                        existingKey = key
                        break
                    end
                end
                if existingKey and existingKey ~= shortName then
                    m = guild.members[existingKey]
                    guild.members[existingKey] = nil
                    guild.members[shortName] = m
                    m.charName = shortName
                    m.rankName = rankName
                else
                    m = R:AddMember(guild, shortName)
                    local isReturning = R:RestoreFormer(guild, m, guid)
                    m.rankName = rankName
                    -- Seen joining, so the join date is real (not just "first
                    -- time this addon looked") and an anniversary can be trusted.
                    if not silentJoins then m.joinWitnessed = true end
                    -- A banned name showing up as a brand-new member is
                    -- exactly what the ban list exists to catch - same
                    -- shape as GRM's own ban feature (confirmed
                    -- 2026-09-20): banning never blocks a rejoin (no
                    -- Blizzard API for that), it just warns you when it
                    -- happens.
                    if not silentJoins then
                        if guild.bans[shortName] then
                            table.insert(guild.bannedRejoins, { charName = shortName, time = time() })
                            R:AddLogEntry(guild, "banrejoin", shortName .. " just rejoined the guild - they're on your ban list.")
                            print("|cffff3333[Roster Roundup]|r " .. shortName .. " just rejoined the guild - they're on your ban list.")
                        else
                            local joinText = isReturning
                                and (shortName .. " rejoined the guild - their saved record is back.")
                                or (shortName .. " joined the guild.")
                            if isLoginPass then
                                Away("join", joinText)
                            else
                                R:AddLogEntry(guild, "join", joinText)
                            end
                        end
                    end
                end
            elseif m.rankName and m.rankName ~= rankName then
                table.insert(guild.rankChanges,
                    { charName = shortName, from = m.rankName, to = rankName, time = time() })
                -- A permanent per-member history (the list above can be
                -- dismissed; this one stays with the member).
                m.rankHistory = m.rankHistory or {}
                table.insert(m.rankHistory, { from = m.rankName, to = rankName, time = time() })
                while #m.rankHistory > 20 do table.remove(m.rankHistory, 1) end
                -- Lower rankOrder = higher rank (the Guild Master is always
                -- 1) - m.rankOrder is still last sync's value here, it only
                -- gets updated below. No "by so-and-so" attribution: Blizzard
                -- gives no way to know who actually did it unless it went
                -- through this addon's own rank dropdown, and this same
                -- generic line covers both cases without guessing.
                local wasPromoted = (rankIndex + 1) < m.rankOrder
                local rankText = string.format("%s was %s from %s to %s.", shortName,
                    wasPromoted and "promoted" or "demoted", m.rankName, rankName)
                if isLoginPass then
                    Away(wasPromoted and "promote" or "demote", rankText)
                else
                    R:AddLogEntry(guild, wasPromoted and "promote" or "demote", rankText)
                end
                m.rankName = rankName
            elseif not m.rankName then
                -- First sync since this field existed - record the current
                -- rank without treating it as a "change" from nothing.
                m.rankName = rankName
            end
            -- Level/class refreshed on every sync (unlike firstSeenTime,
            -- these actually change over time) - drives the profile card's
            -- "Level 80 Troll Druid" line.
            if m.level and level and level > m.level then
                R:AddLogEntry(guild, "levelup", shortName .. " leveled up to " .. level .. ".")
            end
            -- A member who was gone for the inactive-days stretch and is
            -- online again gets a "returned" entry.
            local yrs, mos, dys = GetGuildRosterLastOnline(i)
            local isOnlineNow = (yrs == nil)
            local awayDays = isOnlineNow and 0 or (yrs * 365 + (mos or 0) * 30 + (dys or 0))
            if not silentJoins and isOnlineNow and (m.offlineDays or 0) >= R:GetInactiveDays() then
                R:AddLogEntry(guild, "return", shortName .. " is back after " .. m.offlineDays .. " days.")
            end
            m.offlineDays = awayDays
            m.level = level
            m.className = className
            m.guid = guid
            m.lastSeenAt = time()
            -- Officer status refreshed live from the real rank permission
            -- every sync, replacing the old manual Add/Remove Officer UI
            -- entirely (confirmed 2026-09-20: "it's in the guild ranks, is
            -- officer" - Blizzard already exposes this, no reason to make
            -- someone maintain a separate list by hand).
            m.isOfficer = IsOfficerRank(rankIndex)
            -- 1-based, matching GuildControlGetRankName/GetRankFlags'
            -- convention - drives the Roster page's rank dropdown and the
            -- step-by-step promote/demote walk above.
            m.rankOrder = rankIndex + 1
            if rankIndex == 0 then
                guild.masterName = shortName
            end
        end
    end

    -- Real, confirmed bug (2026-09-21), and it took three more attempts to
    -- actually kill it. First two were home-grown heuristics that both
    -- still let a bad login-window read through. Third was GRM's own real
    -- mechanism for this (Scan.RosterDiscrepancyPassed in
    -- GRM_ScanRoster.lua, read-only reference, no code copied) - a read
    -- only earns the right to prune anyone if it isn't empty AND isn't
    -- more than a 50% drop from what this addon already has tracked - but
    -- copied WITH GRM's own "give up after 3 tries and trust it anyway"
    -- escape hatch, which turned out to be exactly what kept wiping
    -- everyone: if the real roster genuinely takes longer than the ~15
    -- seconds those 3 tries cover (or the server just throttles the
    -- re-requests), it reliably gave up and trusted a bad read every
    -- single time. Fixed by dropping the escape hatch entirely - a
    -- suspicious read just skips pruning this round, full stop, no matter
    -- how many times in a row that happens. Real departures still get
    -- caught the moment a genuinely good read comes in; nothing forces
    -- this to resolve on any particular timer.
    local trackedCount = 0
    for _ in pairs(guild.members) do
        trackedCount = trackedCount + 1
    end
    local discrepancyPassed = numMembers > 0
        and (trackedCount == 0 or (numMembers / trackedCount) >= 0.5)
    -- A big drop is believable when Blizzard's own club data for this guild
    -- reports the same member count as the roster read: two independent
    -- sources agree, so it is not a partial read. This is what lets a
    -- guild that really is small (or got scrambled by Forever layering and
    -- then settled) clear out entries that were never real members.
    if not discrepancyPassed and numMembers > 0 and C_Club and C_Club.GetGuildClubId and C_Club.GetClubMembers then
        local clubId = C_Club.GetGuildClubId()
        local clubMembers = clubId and C_Club.GetClubMembers(clubId)
        if clubMembers and #clubMembers == numMembers then
            discrepancyPassed = true
        end
    end

    if not discrepancyPassed then
        C_Timer.After(5, function()
            if IsInGuild() then
                C_GuildInfo.GuildRoster()
            end
        end)
        return guild
    end

    -- A member is only removed (and logged as left) after being absent from
    -- reads for LEAVE_CONFIRM_SECONDS straight. One partial or odd read can
    -- no longer wipe someone and then re-add them as a "new" join a minute
    -- later; a real departure still lands, just two minutes late.
    local LEAVE_CONFIRM_SECONDS = 120
    guild.pendingLeave = guild.pendingLeave or {}
    for charName in pairs(guild.members) do
        if seen[charName] then
            guild.pendingLeave[charName] = nil
        else
            local firstMissing = guild.pendingLeave[charName]
            if not firstMissing then
                guild.pendingLeave[charName] = time()
            elseif time() - firstMissing >= LEAVE_CONFIRM_SECONDS then
                -- No way to tell kicked apart from quit-on-their-own from
                -- roster data alone - Blizzard doesn't expose that.
                -- Last seen before this session started = it happened while
                -- you were away; otherwise it just happened.
                local gone = guild.members[charName]
                -- Remembered for the Log page's recent-leavers list.
                if gone then
                    R:RememberFormer(guild, gone)
                    guild.leavers = guild.leavers or {}
                    table.insert(guild.leavers, 1, {
                        name = charName, joinedAt = gone.firstSeenTime, rank = gone.rankName,
                        level = gone.level, className = gone.className, leftAt = time(),
                    })
                    while #guild.leavers > 60 do table.remove(guild.leavers) end
                end
                if gone and (gone.lastSeenAt or 0) < R.sessionStart then
                    Away("left", charName .. " is no longer in the guild.")
                else
                    R:AddLogEntry(guild, "left", charName .. " left the guild.")
                end
                guild.members[charName] = nil
                guild.pendingLeave[charName] = nil
            end
        end
    end

    -- A full read went through: this is the moment the roster was last
    -- known good (used as "logged off at" next session), and the login
    -- pass is over.
    guild.lastSyncAt = time()
    loginPassDone[guild.name] = true
    return guild
end

-- Returns every alt linked to the given main's charName.
function R:GetAlts(guild, mainCharName)
    local alts = {}
    for _, m in pairs(guild.members) do
        if not m.isMain and m.linkedMain == mainCharName then
            table.insert(alts, m)
        end
    end
    table.sort(alts, function(a, b) return a.charName < b.charName end)
    return alts
end

-- Permission ---------------------------------------------------------------
-- Confirmed 2026-08-12: "to remain safe, the only one that can actually do
-- editing... should be the Guild Master." Officer is a color/label only
-- (see isOfficer in the schema above), grants no extra addon permissions.

function R:IsGuildMaster()
    if not IsInGuild() then return false end
    local _, _, rankIndex = GetGuildInfo("player")
    return rankIndex == 0
end

function R:IsOwnCharacter(charName)
    if not charName then return false end
    local myName = UnitName("player")
    return myName ~= nil and charName:lower() == myName:lower()
end

-- The Main/Alt group a member belongs to: themselves if they ARE the Main,
-- otherwise whoever they're linked to.
local function GroupAnchor(guild, charName)
    local m = guild.members[charName]
    if not m then return charName end
    if m.isMain then return charName end
    return m.linkedMain or charName
end

-- Account-wide GM data access: true for the real Guild Master (rank 0, via
-- R:IsGuildMaster), AND for any other character the GM has linked into the
-- same Main/Alt group in THIS guild - confirmed 2026-08-12: this reuses the
-- Main/Alt linking the GM already sets up (no separate account-detection
-- needed). A character in a different guild never appears in this guild's
-- roster at all, so it can never match here - that exclusion is automatic.
--
-- Only covers addon-only data (notes, nicknames, the Officer list). Real
-- guild actions (Promote/Demote/Kick) go through Blizzard's own API, which
-- the server itself gates on actual in-game GM rank - no addon can grant
-- those to an alt that doesn't hold the rank. Those stay behind
-- R:IsGuildMaster() alone, never this function.
function R:HasGMEditAccess(guild)
    if R:IsGuildMaster() then return true end
    if not guild or not guild.masterName then return false end
    local myName = UnitName("player")
    if not myName or not guild.members[myName] then return false end
    return GroupAnchor(guild, myName) == GroupAnchor(guild, guild.masterName)
end

-- Gate for the Officer page (2026-09-22) - anyone with real GM edit access,
-- OR any real officer (Blizzard's own "Is Officer" rank permission, same
-- flag R:IsOfficerRank checks during sync - not this addon's own label,
-- which is just descriptive and grants nothing). Uses the synced copy of
-- the viewer's own member record rather than re-deriving it, since sync
-- already refreshes isOfficer for every member, including yourself, every
-- time.
function R:HasOfficerAccess(guild)
    if R:HasGMEditAccess(guild) then return true end
    if not guild then return false end
    local myName = UnitName("player")
    local m = myName and guild.members[myName]
    return (m and m.isOfficer) or false
end

-- Is this member one of the Guild Master's own characters (the GM's Main,
-- or any alt linked into the GM's own Main/Alt group)? Drives the roster
-- list's red name color (confirmed 2026-09-20: "RED is guildmaster all MY
-- chars will appear red") - same group-membership check HasGMEditAccess
-- already uses for the logged-in player, just applied to an arbitrary
-- member instead of always "me".
function R:IsGuildMasterFamily(guild, charName)
    if not guild or not guild.masterName or not charName then return false end
    if not guild.members[charName] then return false end
    return GroupAnchor(guild, charName) == GroupAnchor(guild, guild.masterName)
end

-- New members ----------------------------------------------------------
-- A member counts as "reviewed" the moment their profile panel is opened -
-- no field-editing required (confirmed 2026-08-12: "reviewed as any, maybe
-- even just opening their panel").

function R:MarkReviewed(guild, charName)
    local m = guild.members[charName]
    if not m then return end
    m.reviewed = true
    NotifySync(guild)
end

-- Count/list of members nobody has looked at yet - this IS "how many new
-- members since last time you visited" (no separate timestamp needed,
-- since opening a profile is exactly what marks something reviewed).
function R:GetUnreviewedMembers(guild)
    local out = {}
    for _, m in pairs(guild.members) do
        if not m.reviewed then
            table.insert(out, m)
        end
    end
    table.sort(out, function(a, b) return a.charName < b.charName end)
    return out
end

-- Rank changes -------------------------------------------------------------
-- Real live WoW rank promotions/demotions caught since the last time this
-- was checked - see the comment in SyncFromLiveGuild for why this reads
-- actual game rank data instead of the addon's own "isOfficer" label.
function R:GetPendingRankChanges(guild)
    return guild.rankChanges or {}
end

function R:ClearRankChanges(guild)
    guild.rankChanges = {}
    NotifySync(guild)
end

-- Guild's own Discord invite link (2026-09-22) - GM-set, per-guild, stored
-- here rather than a hardcoded addon-wide constant. This addon is meant for
-- other guilds to use too, not just this one - baking one specific
-- Discord's URL into the addon itself would send every person who ever
-- installs it to the WRONG server. Empty/nil until the Guild Master
-- actually sets it - the sidebar logo link stays hidden until then.
function R:SetGuildDiscordUrl(guild, url)
    guild.discordUrl = url
    NotifySync(guild)
end

-- Ban list -----------------------------------------------------------------
-- Same shape as GRM's own ban feature (researched 2026-09-20, confirmed as
-- the model to build against): a blacklist flag + reason + a warning if the
-- name ever shows back up, NOT a real enforced ban - Blizzard has no API
-- for that at all, so this can never actually block a rejoin. Keyed by
-- charName rather than tied to a guild.members entry, since a banned
-- person may not currently be in the guild at all (that's the whole
-- point - most bans happen right after a kick, or for someone who's
-- already gone).
function R:AddBan(guild, charName, reason)
    if not charName or charName == "" then return end
    guild.bans = guild.bans or {}
    guild.bans[charName] = {
        reason = reason or "",
        bannedBy = UnitName("player") or "",
        bannedAt = time(),
    }
    NotifySync(guild)
end

function R:RemoveBan(guild, charName)
    if not guild.bans then return end
    guild.bans[charName] = nil
    NotifySync(guild)
end

function R:IsBanned(guild, charName)
    return guild.bans and guild.bans[charName] ~= nil
end

function R:GetBans(guild)
    local out = {}
    for charName, info in pairs(guild.bans or {}) do
        table.insert(out, { charName = charName, reason = info.reason, bannedBy = info.bannedBy, bannedAt = info.bannedAt })
    end
    table.sort(out, function(a, b) return a.charName < b.charName end)
    return out
end

-- Rejoin alerts - a banned name that actually showed back up in the guild,
-- caught during SyncFromLiveGuild.
function R:GetBannedRejoins(guild)
    return guild.bannedRejoins or {}
end

function R:ClearBannedRejoins(guild)
    guild.bannedRejoins = {}
    NotifySync(guild)
end

-- Activity log - same shape as GRM's own Log tab (researched 2026-09-21,
-- read-only reference, no code copied): one entry per real guild event,
-- newest first, with a category so the Log page can filter on it.
-- Capped so a long-lived guild's SavedVariables file can't grow forever.
local MAX_LOG_ENTRIES = 500

function R:AddLogEntry(guild, category, text, at)
    guild.log = guild.log or {}
    table.insert(guild.log, { category = category, text = text, time = at or time() })
    while #guild.log > MAX_LOG_ENTRIES do
        table.remove(guild.log, 1)
    end
    NotifySync(guild)
end

-- Newest first - callers don't have to know the storage order.
function R:GetLog(guild)
    local out = {}
    for i = #(guild.log or {}), 1, -1 do
        table.insert(out, guild.log[i])
    end
    return out
end

function R:ClearLog(guild)
    guild.log = {}
    NotifySync(guild)
end

function R:GetOfficers(guild)
    local out = {}
    for _, m in pairs(guild.members) do
        if m.isOfficer then
            table.insert(out, m)
        end
    end
    table.sort(out, function(a, b) return a.charName < b.charName end)
    return out
end

-- Keeps the roster synced even if the Guild Roster panel is never opened -
-- previously SyncFromLiveGuild only ever ran from inside GuildPanel.lua's
-- own event handling, so the new-members and rank-change alert icons would
-- have stayed permanently empty for anyone who never opened that panel.
--
-- Real, confirmed bug found 2026-09-22 after the discrepancy-check fix
-- above STILL let a mass wipe-and-recreate through: GUILD_ROSTER_UPDATE can
-- fire many times in rapid succession right after login, and this used to
-- run a full SyncFromLiveGuild pass - discrepancy check and all - on every
-- single one of them, no throttle at all. GRM never does that - it has its
-- own explicit flow control (Scan.NoLivecheck/CurrentlyScanning/
-- DefaultMinScanTime in GRM_ScanRoster.lua, read-only reference) capping a
-- real scan pass to once every 5 seconds, specifically because - in their
-- own words - "a mass stream of joins and quits... can trigger an
-- inconsistent result in the scanning." That's exactly this bug. Added the
-- same real throttle here: rapid bursts of the event collapse into a
-- single sync pass at most once every 5 seconds, always using whatever the
-- latest data is by the time that pass actually runs.
local MIN_SYNC_INTERVAL = 5
local lastSyncPass = 0
local syncPending = false

local function RunSync()
    syncPending = false
    lastSyncPass = time()
    local guild = R:SyncFromLiveGuild()
    if not guild then return end
    NotifySync(guild)
end

local syncFrame = CreateFrame("Frame")
syncFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
syncFrame:RegisterEvent("GUILD_ROSTER_UPDATE")
syncFrame:SetScript("OnEvent", function(_, event)
    if event == "PLAYER_ENTERING_WORLD" and IsInGuild() then
        -- Actively ask the server for a fresh roster the moment we log in,
        -- the same way Blizzard's own Guild & Communities window does,
        -- instead of just waiting on whatever GUILD_ROSTER_UPDATE happens
        -- to fire on its own - gets the real full data in sooner.
        C_GuildInfo.GuildRoster()
    end

    local elapsed = time() - lastSyncPass
    if elapsed >= MIN_SYNC_INTERVAL then
        RunSync()
    elseif not syncPending then
        syncPending = true
        C_Timer.After(MIN_SYNC_INTERVAL - elapsed, RunSync)
    end
end)

-- /rrroster: prints what the game's roster call returns right now, so a
-- roster that looks mixed between guilds can be told apart from stored data.
SLASH_XRRROSTER1 = "/rrroster"
SlashCmdList["XRRROSTER"] = function(msg)
    if msg and msg:lower():match("^%s*reset%s*$") then
        local cur = R:GetCurrentGuild()
        if not cur then print("|cffb84d00XRR roster|r you are not in a tracked guild.") return end
        cur.members = {}
        cur.pendingLeave = {}
        cur.log = {}
        cur.awayChanges = {}
        cur.rankChanges = {}
        R:SyncFromLiveGuild()
        local n = 0
        for _ in pairs(cur.members) do n = n + 1 end
        print("|cffb84d00XRR roster|r cleared and re-read " .. tostring(cur.name) .. ": " .. n .. " members now tracked.")
        if XRR.GuildPanel and XRR.GuildPanel.Refresh then XRR.GuildPanel:Refresh() end
        return
    end
    local name = GetGuildInfo("player")
    local total, online = GetNumGuildMembers()
    print("|cffb84d00XRR roster|r guild=" .. tostring(name) .. " rows=" .. tostring(total) .. " online=" .. tostring(online))
    local realms, ranks = {}, {}
    for i = 1, (total or 0) do
        local n, rankName, _, _, _, _, _, _, _, _, _, _, _, _, _, _, guid = GetGuildRosterInfo(i)
        if n then
            local realm = type(guid) == "string" and guid:match("^Player%-(%d+)%-") or "none"
            realms[realm] = (realms[realm] or 0) + 1
            ranks[tostring(rankName)] = (ranks[tostring(rankName)] or 0) + 1
        end
    end
    for k, v in pairs(realms) do print("  realm id " .. k .. ": " .. v) end
    for k, v in pairs(ranks) do print("  rank " .. k .. ": " .. v) end
    if C_Club and C_Club.GetGuildClubId then
        local id = C_Club.GetGuildClubId()
        local list = id and C_Club.GetClubMembers and C_Club.GetClubMembers(id)
        print("  club id " .. tostring(id) .. " members " .. tostring(list and #list or "n/a"))
    end
    local g = R:GetCurrentGuild()
    local stored = 0
    if g then for _ in pairs(g.members) do stored = stored + 1 end end
    print("  stored for this guild: " .. stored)
end